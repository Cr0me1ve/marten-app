import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:marten/core/haptic/haptic_service.dart';
import 'package:marten/features/connection/data/connection_data_providers.dart';
import 'package:marten/features/connection/data/connection_repository.dart';
import 'package:marten/features/connection/model/connection_failure.dart';
import 'package:marten/features/connection/model/connection_status.dart';
import 'package:marten/features/connection/notifier/connection_notifier.dart';
import 'package:marten/features/home/data/local_outbounds_provider.dart';
import 'package:marten/features/profile/model/profile_entity.dart';
import 'package:marten/features/profile/notifier/active_profile_notifier.dart';
import 'package:marten/features/proxy/active/active_proxy_notifier.dart';
import 'package:marten/features/proxy/data/proxy_data_providers.dart';
import 'package:marten/features/proxy/data/proxy_repository.dart';
import 'package:marten/features/proxy/model/proxy_failure.dart';
import 'package:marten/features/proxy/overview/proxies_overview_notifier.dart';
import 'package:marten/martencore/core_interface/core_interface.dart';
import 'package:marten/martencore/generated/v2/hcore/hcore.pb.dart';
import 'package:marten/martencore/marten_core_service.dart';
import 'package:marten/martencore/marten_core_service_provider.dart';

const _profileId = 'connected-route-profile';
const _groupTag = 'select';
const _outboundTag = 'selected-turncoat';

final _profile = ProfileEntity.local(
  id: _profileId,
  active: true,
  name: 'Connected route profile',
  lastUpdate: DateTime.utc(2026),
);

const _outbound = LocalOutbound(
  tag: _outboundTag,
  type: 'vless',
  server: 'example.invalid',
  serverPort: 443,
  usesTurncoat: true,
);

final _selectedInfo = OutboundInfo(tag: _outboundTag, type: 'vless', isSelected: true);
final _group = OutboundGroup(tag: _groupTag, type: 'selector', selected: _selectedInfo, items: [_selectedInfo]);

class _MeasurementRepository implements ConnectionRepository {
  final entered = Completer<void>();
  final result = Completer<Either<ConnectionFailure, int>>();

  @override
  TaskEither<ConnectionFailure, int> measureConnectedRouteDelay() => TaskEither(() {
    if (!entered.isCompleted) entered.complete();
    return result.future;
  });

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _StubProxyRepository implements ProxyRepository {
  @override
  Stream<Either<ProxyFailure, OutboundGroup?>> watchProxies() => Stream.value(right(_group));

  @override
  Stream<Either<ProxyFailure, List<OutboundGroup>>> watchActiveProxies() => Stream.value(right([_group]));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ConnectedNotifier extends ConnectionNotifier {
  @override
  Stream<ConnectionStatus> build() {
    state = const AsyncData(Connected());
    return Stream.value(const Connected());
  }
}

class _ActiveProfileNotifier extends ActiveProfile {
  @override
  Stream<ProfileEntity?> build() => Stream.value(_profile);
}

class _DisabledHapticService extends HapticService {
  @override
  bool build() => false;
}

class _FrontAttachedCoreService extends MartenCoreService {
  _FrontAttachedCoreService(super.ref) : super(core: CoreInterface());
}

class _RecordingLocalPingNotifier extends LocalPingNotifier {
  final fallbackFinished = Completer<void>();
  int fallbackCalls = 0;

  @override
  Map<String, Map<String, int>> build() => const {
    _profileId: {_outboundTag: 73},
  };

  @override
  Future<void> pingAll(
    String profileId,
    List<LocalOutbound> outbounds, {
    LocalPingMode mode = LocalPingMode.preConnect,
  }) async {
    fallbackCalls++;
    if (!fallbackFinished.isCompleted) fallbackFinished.complete();
  }
}

class _Fixture {
  _Fixture(this.kind, this.repository) : ping = _RecordingLocalPingNotifier() {
    container = ProviderContainer(
      overrides: [
        serviceRunningProvider.overrideWith((ref) => true),
        proxyRepositoryProvider.overrideWith((ref) => _StubProxyRepository()),
        connectionNotifierProvider.overrideWith(() => _ConnectedNotifier()),
        activeProfileProvider.overrideWith(() => _ActiveProfileNotifier()),
        localOutboundsProvider.overrideWith((ref) => [_outbound]),
        connectionRepositoryProvider.overrideWith((ref) => repository),
        hapticServiceProvider.overrideWith(() => _DisabledHapticService()),
        localPingProvider.overrideWith(() => ping),
        martenCoreServiceProvider.overrideWith((ref) => _FrontAttachedCoreService(ref)),
      ],
    );
  }

  final String kind;
  final _MeasurementRepository repository;
  final _RecordingLocalPingNotifier ping;
  late final ProviderContainer container;

  Future<void> initialize() async {
    if (kind == 'overview') {
      await container.read(proxiesOverviewNotifierProvider.future);
    } else {
      await container.read(activeProxyNotifierProvider.future);
    }
    await Future.wait([
      container.read(connectionNotifierProvider.future),
      container.read(activeProfileProvider.future),
      container.read(localOutboundsProvider.future),
    ]);
    container.read(localPingProvider.notifier);
  }

  Future<void> testRoute() async {
    if (kind == 'overview') {
      await container.read(proxiesOverviewNotifierProvider.notifier).urlTest(_groupTag);
    } else {
      await container.read(activeProxyNotifierProvider.notifier).urlTest(_groupTag);
    }
  }

  void dispose() => container.dispose();
}

void main() {
  for (final kind in ['overview', 'active']) {
    test('$kind connected route ping skips endpoint fallback and stale latency after cancellation', () async {
      final repository = _MeasurementRepository();
      final fixture = _Fixture(kind, repository);
      addTearDown(fixture.dispose);
      await fixture.initialize();

      final routeTest = fixture.testRoute();
      await repository.entered.future.timeout(const Duration(seconds: 2));
      repository.result.complete(left(const ConnectionFailure.unexpected(coreOperationCancelledMessage)));
      await routeTest;
      await _waitForPendingToClear(fixture.ping);

      expect(fixture.ping.fallbackCalls, 0);
      expect(fixture.ping.state[_profileId]?[_outboundTag], isNull);
    });

    test('$kind connected route ping keeps endpoint fallback for a current measurement failure', () async {
      final repository = _MeasurementRepository();
      final fixture = _Fixture(kind, repository);
      addTearDown(fixture.dispose);
      await fixture.initialize();

      final routeTest = fixture.testRoute();
      await repository.entered.future.timeout(const Duration(seconds: 2));
      repository.result.complete(left(const ConnectionFailure.unexpected('current route probe failed')));
      await routeTest;
      await fixture.ping.fallbackFinished.future.timeout(const Duration(seconds: 2));
      await _waitForPendingToClear(fixture.ping);

      expect(fixture.ping.fallbackCalls, 1);
    });
  }
}

Future<void> _waitForPendingToClear(_RecordingLocalPingNotifier ping) async {
  final deadline = DateTime.now().add(const Duration(seconds: 2));
  while (ping.state[_profileId]?.containsValue(0) ?? false) {
    if (DateTime.now().isAfter(deadline)) fail('connected route pending state did not clear');
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
}
