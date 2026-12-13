import 'dart:async';
import 'dart:io';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:marten/core/directories/directories_provider.dart';
import 'package:marten/core/haptic/haptic_service.dart';
import 'package:marten/core/localization/translations.dart';
import 'package:marten/core/model/directories.dart';
import 'package:marten/core/preferences/general_preferences.dart';
import 'package:marten/core/preferences/preferences_provider.dart';
import 'package:marten/features/auto_start/notifier/desktop_startup_route.dart';
import 'package:marten/features/connection/data/connection_data_providers.dart';
import 'package:marten/features/connection/data/connection_repository.dart';
import 'package:marten/features/connection/model/connection_failure.dart';
import 'package:marten/features/connection/model/connection_status.dart';
import 'package:marten/features/connection/notifier/connection_notifier.dart';
import 'package:marten/features/profile/model/profile_entity.dart';
import 'package:marten/features/profile/notifier/active_profile_notifier.dart';
import 'package:marten/martencore/core_interface/core_interface.dart';
import 'package:marten/martencore/marten_core_service.dart';
import 'package:marten/martencore/marten_core_service_provider.dart';
import 'package:marten/singbox/model/singbox_config_option.dart';
import 'package:rxdart/rxdart.dart';
import 'package:shared_preferences/shared_preferences.dart';

final _profile = ProfileEntity.local(
  id: 'windows-recovery-profile',
  active: true,
  name: 'Windows recovery profile',
  lastUpdate: DateTime.utc(2026, 11, 26),
);

const _startupFailure = ConnectionFailure.unexpected('simulated Windows start failure');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('verified Windows session retries indefinitely every second and retains protection', () async {
    final fixture = await _RecoveryFixture.create(initialStatus: const Connected(), failuresBeforeSuccess: 20);
    addTearDown(fixture.dispose);

    fakeAsync((async) {
      fixture.start();
      async.flushMicrotasks();
      expect(fixture.notifier.state.valueOrNull, const Connected());

      fixture.repository.emit(const Disconnected());
      async.flushMicrotasks();

      expect(fixture.repository.connectCalls, 0);
      async.elapse(const Duration(milliseconds: 999));
      async.flushMicrotasks();
      expect(fixture.repository.connectCalls, 0, reason: 'Windows must wait for the full one-second delay');

      const retryDelay = Duration(seconds: 1);
      const retryCount = 20;
      for (var attempt = 0; attempt < retryCount; attempt++) {
        async.elapse(attempt == 0 ? const Duration(milliseconds: 1) : retryDelay);
        async.flushMicrotasks();

        expect(
          fixture.repository.connectCalls,
          attempt + 1,
          reason: 'Windows must continue after automatic failure $attempt instead of exhausting a retry limit',
        );
        expect(fixture.repository.profilesUsed, everyElement(same(_profile)));
        expect(fixture.preferences.getBool('started_by_user'), isTrue);
        expect(fixture.coreService.releaseCalls, 0, reason: 'failed automatic recovery must retain WFP protection');
        expect(
          fixture.repository.stopCountAtConnect,
          everyElement(greaterThan(0)),
          reason: 'every Windows retry must first confirm native Stop',
        );
      }
    });
  });

  test('a verified recovery success cancels later automatic attempts', () async {
    final fixture = await _RecoveryFixture.create(initialStatus: const Connected(), failuresBeforeSuccess: 1);
    addTearDown(fixture.dispose);

    fakeAsync((async) {
      fixture.start();
      async.flushMicrotasks();
      fixture.repository.emit(const Disconnected());
      async.flushMicrotasks();

      async.elapse(const Duration(milliseconds: 999));
      async.flushMicrotasks();
      expect(fixture.repository.connectCalls, 0);
      async.elapse(const Duration(milliseconds: 1));
      async.flushMicrotasks();
      expect(fixture.repository.connectCalls, 1);

      async.elapse(const Duration(seconds: 1));
      async.flushMicrotasks();
      expect(fixture.repository.connectCalls, 2);
      expect(fixture.notifier.state.valueOrNull, const Connected());
      expect(fixture.preferences.getBool('started_by_user'), isTrue);
      expect(fixture.coreService.releaseCalls, 0);

      // Advance past several retry intervals; a stale recovery timer would
      // attempt another start.
      async.elapse(const Duration(seconds: 10));
      async.flushMicrotasks();
      expect(fixture.repository.connectCalls, 2);
    });
  });

  test('a Windows route watchdog failure starts recovery without a Disconnected event', () async {
    final fixture = await _RecoveryFixture.create(
      initialStatus: const Connected(),
      failuresBeforeSuccess: 20,
      routeVerificationSucceeds: false,
    );
    addTearDown(fixture.dispose);

    fakeAsync((async) {
      fixture.start();
      async.flushMicrotasks();
      expect(fixture.notifier.state.valueOrNull, const Connected());

      // Match the host watchdog's selected delay so only its first scheduled
      // health check runs before the expected retry threshold is exercised.
      final lifecycleState = WidgetsBinding.instance.lifecycleState;
      final macosBackground = lifecycleState == AppLifecycleState.hidden || lifecycleState == AppLifecycleState.paused;
      final initialWatchdogDelay = Platform.isMacOS
          ? macosBackground
                ? const Duration(minutes: 30)
                : const Duration(minutes: 5)
          : const Duration(seconds: 5);
      async.elapse(initialWatchdogDelay);
      async.flushMicrotasks();
      expect(fixture.repository.routeVerificationCalls, 1);
      expect(fixture.repository.connectCalls, 0);

      final failuresUntilRecovery = Platform.isMacOS ? 2 : 3;
      for (var failure = 1; failure < failuresUntilRecovery; failure++) {
        async.elapse(const Duration(seconds: 10));
        async.flushMicrotasks();
      }
      async.elapse(const Duration(milliseconds: 999));
      async.flushMicrotasks();
      expect(fixture.repository.connectCalls, 0);
      async.elapse(const Duration(milliseconds: 1));
      async.flushMicrotasks();

      expect(fixture.repository.routeVerificationCalls, failuresUntilRecovery);
      expect(fixture.repository.connectCalls, 1, reason: 'watchdog failure alone must enter Windows recovery');
      expect(fixture.preferences.getBool('started_by_user'), isTrue);
      expect(fixture.coreService.releaseCalls, 0);

      async.elapse(const Duration(seconds: 1));
      async.flushMicrotasks();
      expect(fixture.repository.connectCalls, 2);
      expect(fixture.preferences.getBool('started_by_user'), isTrue);

      async.elapse(const Duration(seconds: 1));
      async.flushMicrotasks();
      expect(fixture.repository.connectCalls, 3);
      expect(fixture.preferences.getBool('started_by_user'), isTrue);
      expect(fixture.coreService.releaseCalls, 0);
    });
  });

  test('manual Stop during the retry wait confirms native Stop before releasing protection', () async {
    final fixture = await _RecoveryFixture.create(initialStatus: const Connected(), failuresBeforeSuccess: 20);
    addTearDown(fixture.dispose);

    fakeAsync((async) {
      fixture.start();
      async.flushMicrotasks();
      fixture.repository.emit(const Disconnected());
      async.flushMicrotasks();
      async.elapse(const Duration(milliseconds: 999));
      async.flushMicrotasks();
      expect(fixture.repository.connectCalls, 0);
      async.elapse(const Duration(milliseconds: 1));
      async.flushMicrotasks();

      expect(fixture.repository.connectCalls, 1);
      expect(fixture.notifier.state.valueOrNull, const Connecting());
      fixture.actions.clear();

      var stopFinished = false;
      fixture.notifier.abortConnection().then((_) => stopFinished = true);
      async.flushMicrotasks();
      expect(fixture.actions, containsAllInOrder(['native-stop', 'release-wfp']));

      async.elapse(manualDisconnectInputSettleDelay);
      async.flushMicrotasks();
      expect(stopFinished, isTrue);
      expect(fixture.preferences.getBool('started_by_user'), isFalse);
      expect(fixture.coreService.releaseCalls, 1);

      async.elapse(const Duration(minutes: 3));
      async.flushMicrotasks();
      expect(fixture.repository.connectCalls, 1, reason: 'manual Stop cancels every pending retry');
      expect(fixture.actions, ['native-stop', 'release-wfp']);
    });
  });

  test('manual Stop waits for a held Windows start and stops its late success before WFP release', () async {
    final fixture = await _RecoveryFixture.create(initialStatus: const Connected());
    addTearDown(fixture.dispose);

    fakeAsync((async) {
      fixture.repository.connectGate = Completer<void>();
      fixture.start();
      async.flushMicrotasks();
      fixture.repository.emit(const Disconnected());
      async.flushMicrotasks();
      async.elapse(const Duration(milliseconds: 999));
      async.flushMicrotasks();
      expect(fixture.repository.connectCalls, 0);
      async.elapse(const Duration(milliseconds: 1));
      async.flushMicrotasks();

      expect(fixture.repository.connectCalls, 1);
      expect(fixture.repository.connectGate!.isCompleted, isFalse);
      final priorStopCount = fixture.repository.stopCalls;
      var stopFinished = false;
      fixture.notifier.abortConnection().then((_) => stopFinished = true);
      async.flushMicrotasks();

      expect(fixture.coreService.releaseCalls, 0, reason: 'protection stays armed while the start is still in flight');
      fixture.repository.connectGate!.complete();
      async.flushMicrotasks();

      expect(fixture.repository.stateIsCoreStarted, isFalse);
      expect(fixture.notifier.state.valueOrNull, isNot(const Connected()));
      final connectEvent = fixture.actions.indexOf('connect');
      final finalStopEvent = fixture.actions.lastIndexOf('native-stop');
      final releaseEvent = fixture.actions.lastIndexOf('release-wfp');
      expect(connectEvent, isNonNegative);
      expect(finalStopEvent, greaterThan(connectEvent));
      expect(releaseEvent, greaterThan(finalStopEvent));
      expect(fixture.repository.stopCalls, greaterThan(priorStopCount + 1));

      async.elapse(manualDisconnectInputSettleDelay);
      async.flushMicrotasks();
      expect(stopFinished, isTrue);
      async.elapse(const Duration(minutes: 3));
      async.flushMicrotasks();
      expect(fixture.repository.connectCalls, 1);
    });
  });

  test('manual Stop releases retained protection while already Disconnected', () async {
    final fixture = await _RecoveryFixture.create(initialStatus: const Connected(), failuresBeforeSuccess: 20);
    addTearDown(fixture.dispose);

    fakeAsync((async) {
      fixture.start();
      async.flushMicrotasks();

      fixture.container.read(Preferences.startedByUser.notifier).update(false);
      async.flushMicrotasks();
      fixture.repository.emit(const Disconnected());
      async.flushMicrotasks();

      expect(fixture.notifier.state.valueOrNull, const Disconnected());
      expect(fixture.repository.connectCalls, 0);
      fixture.actions.clear();

      var stopFinished = false;
      fixture.notifier.abortConnection().then((_) => stopFinished = true);
      async.flushMicrotasks();
      expect(fixture.actions, containsAllInOrder(['native-stop', 'release-wfp']));
      async.elapse(manualDisconnectInputSettleDelay);
      async.flushMicrotasks();

      expect(stopFinished, isTrue);
      expect(fixture.repository.stopCalls, 1);
      expect(fixture.coreService.releaseCalls, 1);
      expect(fixture.preferences.getBool('started_by_user'), isFalse);
    });
  });

  test('saved startedByUser alone does not trigger cold Windows recovery', () async {
    final fixture = await _RecoveryFixture.create(initialStatus: const Disconnected());
    addTearDown(fixture.dispose);

    fakeAsync((async) {
      fixture.start();
      async.flushMicrotasks();
      expect(fixture.preferences.getBool('started_by_user'), isTrue);

      async.elapse(const Duration(minutes: 3));
      async.flushMicrotasks();

      expect(fixture.notifier.state.valueOrNull, const Disconnected());
      expect(fixture.repository.connectCalls, 0);
      expect(fixture.coreService.releaseCalls, 0);
    });
  });

  test('a failed manual Windows start retries its exact prepared route beyond ten attempts', () async {
    const preparedRoute = DesktopStartupRoute(
      'windows-recovery-profile',
      'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
      stableCatalog: true,
    );
    const previouslyVerifiedRoute = DesktopStartupRoute(
      'windows-recovery-profile',
      'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
      stableCatalog: true,
    );
    final fixture = await _RecoveryFixture.create(
      initialStatus: const Disconnected(),
      failuresBeforeSuccess: 11,
      startedByUser: false,
      preparedDesktopRoute: preparedRoute,
    );
    addTearDown(fixture.dispose);
    await fixture.preferences.setStringList(lastDesktopRoutePreference, previouslyVerifiedRoute.toPreference());
    expect(fixture.preferences.getStringList(lastDesktopRoutePreference), previouslyVerifiedRoute.toPreference());

    fakeAsync((async) {
      fixture.start();
      async.flushMicrotasks();
      expect(fixture.notifier.state.valueOrNull, const Disconnected());
      expect(fixture.preferences.getBool('started_by_user'), isFalse);

      var manualConnectFinished = false;
      fixture.notifier.mayConnect().then((_) => manualConnectFinished = true);
      async.flushMicrotasks();

      final repository = fixture.repository as _RecordingDesktopConnectionRepository;
      expect(manualConnectFinished, isTrue);
      expect(repository.connectCalls, 1, reason: 'the first manual attempt must run once before its automatic retries');
      expect(repository.preparedRoutes, hasLength(1));
      expect(repository.preparedRoutes.single, same(preparedRoute));
      expect(repository.desktopRecoveryRoutes, hasLength(1));
      expect(repository.desktopRecoveryRoutes.first, isNull);
      expect(fixture.notifier.state.valueOrNull, const Connecting());
      expect(fixture.preferences.getBool('started_by_user'), isTrue);
      expect(fixture.coreService.releaseCalls, 0);

      const retryCount = 11;
      for (var retry = 1; retry <= retryCount; retry++) {
        async.elapse(const Duration(seconds: 1));
        async.flushMicrotasks();

        expect(repository.connectCalls, retry + 1, reason: 'retry $retry must use one-second desktop cadence');
        expect(repository.desktopRecoveryRoutes, hasLength(retry + 1));
        expect(repository.desktopRecoveryRoutes.first, isNull);
        expect(
          repository.desktopRecoveryRoutes.skip(1),
          everyElement(same(preparedRoute)),
          reason: 'retry $retry must retain the exact route prepared by the failed manual start',
        );
        expect(fixture.preferences.getBool('started_by_user'), isTrue);
        expect(fixture.coreService.releaseCalls, 0, reason: 'automatic retries must retain Windows protection');
        expect(fixture.notifier.state.valueOrNull, retry == retryCount ? const Connected() : const Connecting());
      }

      expect(repository.connectCalls, 12, reason: 'recovery must continue beyond the former ten-attempt ceiling');
    });
  });
}

final class _WindowsRecoveryNotifier extends ConnectionNotifier {
  @override
  bool get usesWindowsVpnLifecycle => true;
}

final class _RecoveryActiveProfileNotifier extends ActiveProfile {
  @override
  Stream<ProfileEntity?> build() => Stream.value(_profile);
}

final class _DisabledHapticService extends HapticService {
  @override
  bool build() => false;
}

final class _TestAppDirectories extends AppDirectories {
  @override
  Future<Directories> build() async {
    final directory = Directory.systemTemp;
    return (baseDir: directory, workingDir: directory, tempDir: directory);
  }
}

class _RecordingConnectionRepository implements ConnectionRepository {
  _RecordingConnectionRepository({
    required ConnectionStatus initialStatus,
    required this.actions,
    required int failuresBeforeSuccess,
    this.routeVerificationSucceeds = true,
  }) : _status = BehaviorSubject<ConnectionStatus>.seeded(initialStatus, sync: true),
       _coreStarted = initialStatus is Connected,
       _remainingFailures = failuresBeforeSuccess;

  final BehaviorSubject<ConnectionStatus> _status;
  final List<String> actions;
  final List<ProfileEntity> profilesUsed = [];
  final List<int> stopCountAtConnect = [];
  bool routeVerificationSucceeds;
  int connectCalls = 0;
  int stopCalls = 0;
  int routeVerificationCalls = 0;
  Completer<void>? connectGate;
  int _remainingFailures;
  bool _coreStarted;

  bool get stateIsCoreStarted => _coreStarted;

  @override
  SingboxConfigOption? get configOptionsSnapshot => null;

  @override
  bool get isCoreStartedSnapshot => _coreStarted;

  @override
  bool get nativePlatformRecoveryInProgress => false;

  @override
  Stream<ConnectionStatus> watchConnectionStatus() => _status.stream;

  void emit(ConnectionStatus status) {
    _coreStarted = status is Connected;
    _status.add(status);
  }

  @override
  TaskEither<ConnectionFailure, int?> beginVpnStartAdmission({
    int? explicitStartLease,
    bool nativeHandoffClaim = false,
  }) => TaskEither<ConnectionFailure, int?>.right(null);

  @override
  TaskEither<ConnectionFailure, Unit> connect(
    ProfileEntity activeProfile,
    bool disableMemoryLimit, {
    int? androidVpnStartEpoch,
  }) {
    return TaskEither(() async {
      connectCalls++;
      profilesUsed.add(activeProfile);
      stopCountAtConnect.add(stopCalls);
      actions.add('connect');
      emit(const Connecting());
      await connectGate?.future;
      if (_remainingFailures > 0) {
        _remainingFailures--;
        return left(_startupFailure);
      }
      emit(const Connected());
      return right(unit);
    });
  }

  @override
  TaskEither<ConnectionFailure, Unit> disconnect() {
    return TaskEither(() async {
      stopCalls++;
      actions.add('native-stop');
      emit(const Disconnected());
      return right(unit);
    });
  }

  @override
  TaskEither<ConnectionFailure, Unit> verifyConnectedRoute({bool holdStartupRouteReady = false}) {
    routeVerificationCalls++;
    return routeVerificationSucceeds
        ? TaskEither.right(unit)
        : TaskEither<ConnectionFailure, Unit>.left(_startupFailure);
  }

  Future<void> close() => _status.close();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _RecordingDesktopConnectionRepository extends _RecordingConnectionRepository
    implements ConnectionRepositoryImpl {
  _RecordingDesktopConnectionRepository({
    required ConnectionStatus initialStatus,
    required List<String> actions,
    required int failuresBeforeSuccess,
    required this.preparedDesktopRoute,
    bool routeVerificationSucceeds = true,
  }) : super(
         initialStatus: initialStatus,
         actions: actions,
         failuresBeforeSuccess: failuresBeforeSuccess,
         routeVerificationSucceeds: routeVerificationSucceeds,
       );

  final DesktopStartupRoute preparedDesktopRoute;
  final List<DesktopStartupRoute> preparedRoutes = [];
  final List<DesktopStartupRoute?> desktopRecoveryRoutes = [];

  @override
  bool get hasVerifiedRuntime => stateIsCoreStarted;

  @override
  TaskEither<ConnectionFailure, Unit> connect(
    ProfileEntity activeProfile,
    bool disableMemoryLimit, {
    int? androidVpnStartEpoch,
    DesktopStartupRoute? desktopStartupRoute,
    DesktopStartupRoute? desktopRecoveryRoute,
    void Function(DesktopStartupRoute)? onPreparedDesktopRoute,
  }) {
    desktopRecoveryRoutes.add(desktopRecoveryRoute);
    final callback = onPreparedDesktopRoute;
    if (callback != null) {
      preparedRoutes.add(preparedDesktopRoute);
      callback(preparedDesktopRoute);
    }
    return super.connect(activeProfile, disableMemoryLimit, androidVpnStartEpoch: androidVpnStartEpoch);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _RecordingMartenCoreService extends MartenCoreService {
  _RecordingMartenCoreService(super.ref, this.actions) : super(core: CoreInterface());

  final List<String> actions;
  int releaseCalls = 0;

  @override
  Future<bool> releaseVpnProtection() async {
    releaseCalls++;
    actions.add('release-wfp');
    return true;
  }
}

final class _RecoveryFixture {
  _RecoveryFixture({required this.preferences, required this.repository, required this.actions}) {
    container = ProviderContainer(
      overrides: [
        connectionNotifierProvider.overrideWith(_WindowsRecoveryNotifier.new),
        connectionRepositoryProvider.overrideWith((_) => repository),
        activeProfileProvider.overrideWith(_RecoveryActiveProfileNotifier.new),
        appDirectoriesProvider.overrideWith(_TestAppDirectories.new),
        sharedPreferencesProvider.overrideWith((_) => Future.value(preferences)),
        translationsProvider.overrideWith((_) => Future.value(Translations())),
        hapticServiceProvider.overrideWith(_DisabledHapticService.new),
        martenCoreServiceProvider.overrideWith((ref) {
          return coreService = _RecordingMartenCoreService(ref, actions);
        }),
      ],
    );
  }

  final SharedPreferences preferences;
  final _RecordingConnectionRepository repository;
  final List<String> actions;
  late final ProviderContainer container;
  late final _RecordingMartenCoreService coreService;
  ProviderSubscription<AsyncValue<ConnectionStatus>>? _subscription;
  late _WindowsRecoveryNotifier notifier;

  static Future<_RecoveryFixture> create({
    required ConnectionStatus initialStatus,
    int failuresBeforeSuccess = 0,
    bool startedByUser = true,
    bool routeVerificationSucceeds = true,
    DesktopStartupRoute? preparedDesktopRoute,
  }) async {
    SharedPreferences.setMockInitialValues({'started_by_user': startedByUser, 'haptic_feedback': false});
    final preferences = await SharedPreferences.getInstance();
    final actions = <String>[];
    final fixture = _RecoveryFixture(
      preferences: preferences,
      repository: preparedDesktopRoute == null
          ? _RecordingConnectionRepository(
              initialStatus: initialStatus,
              actions: actions,
              failuresBeforeSuccess: failuresBeforeSuccess,
              routeVerificationSucceeds: routeVerificationSucceeds,
            )
          : _RecordingDesktopConnectionRepository(
              initialStatus: initialStatus,
              actions: actions,
              failuresBeforeSuccess: failuresBeforeSuccess,
              routeVerificationSucceeds: routeVerificationSucceeds,
              preparedDesktopRoute: preparedDesktopRoute,
            ),
      actions: actions,
    );
    await fixture.container.read(appDirectoriesProvider.future);
    await fixture.container.read(sharedPreferencesProvider.future);
    return fixture;
  }

  void start() {
    _subscription = container.listen(connectionNotifierProvider, (_, _) {});
    notifier = container.read(connectionNotifierProvider.notifier) as _WindowsRecoveryNotifier;
  }

  Future<void> dispose() async {
    _subscription?.close();
    container.dispose();
    await repository.close();
    await coreService.dispose();
  }
}
