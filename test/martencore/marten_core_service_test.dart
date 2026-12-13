import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:grpc/grpc.dart';
import 'package:marten/martencore/marten_core_service.dart';
import 'package:marten/singbox/model/core_status.dart';

String _extractFunctionBlock(String source, String signature) {
  final marker = source.indexOf(signature);
  if (marker < 0) return '';

  var parenthesisDepth = 0;
  var open = -1;
  for (var index = marker; index < source.length; index++) {
    switch (source[index]) {
      case '(':
        parenthesisDepth++;
      case ')':
        parenthesisDepth--;
      case '{' when parenthesisDepth == 0:
        open = index;
    }
    if (open >= 0) break;
  }
  if (open < 0) return '';

  var depth = 0;
  for (var index = open; index < source.length; index++) {
    final char = source[index];
    if (char == '{') depth++;
    if (char == '}') {
      depth--;
      if (depth == 0) {
        return source.substring(open + 1, index);
      }
    }
  }

  return '';
}

void main() {
  group('Android detached foreground control', () {
    test('profile option changes use the service-owned background control path while the foreground is paused', () {
      final source = File('lib/martencore/marten_core_service.dart').readAsStringSync();
      final changeOptions = _extractFunctionBlock(
        source,
        'TaskEither<String, Unit> changeOptions(SingboxConfigOption options)',
      );

      expect(changeOptions, isNotEmpty);
      final serviceOwnedPolicy = changeOptions.indexOf('final useServiceOwnedBackgroundControl =');
      final policyEnd = changeOptions.indexOf(';', serviceOwnedPolicy);
      expect(serviceOwnedPolicy, isNonNegative);
      expect(policyEnd, greaterThan(serviceOwnedPolicy));
      final policy = changeOptions.substring(serviceOwnedPolicy, policyEnd);
      expect(
        policy,
        contains('PlatformUtils.isAndroid && !_frontAttached'),
        reason: 'a paused Android Activity must not issue configuration RPCs on its foreground transport',
      );
      expect(
        policy,
        contains('currentState is CoreStarted'),
        reason:
            'only a stable started service may own a paused-Activity setting update; other states must restore foreground control',
      );

      final detachedPath = changeOptions.indexOf('if (useServiceOwnedBackgroundControl)');
      final foregroundRecovery = changeOptions.indexOf('await _ensureForegroundControlReady()');
      final foregroundUpdate = changeOptions.indexOf('core.fgClient.changeMartenSettings');
      expect(detachedPath, isNonNegative);
      expect(foregroundRecovery, greaterThan(detachedPath));
      expect(foregroundUpdate, greaterThan(foregroundRecovery));

      final detachedSection = changeOptions.substring(detachedPath, foregroundRecovery);
      expect(detachedSection, contains('await _shouldUpdateBackgroundSettings()'));
      expect(detachedSection, contains('core.backgroundControlClient.changeMartenSettings'));
      expect(
        detachedSection,
        isNot(contains('core.fgClient.changeMartenSettings')),
        reason: 'a detached foreground channel can be terminally paused or already closed',
      );
    });

    test('ordinary foreground Connect restores a live foreground control channel after terminal stop', () {
      final source = File('lib/martencore/marten_core_service.dart').readAsStringSync();
      final ensureForeground = _extractFunctionBlock(
        source,
        'Future<Either<String, Unit>> _ensureForegroundControlReady() async',
      );
      final resumeFront = _extractFunctionBlock(source, 'Future<void> resumeFront() async');
      final changeOptions = _extractFunctionBlock(
        source,
        'TaskEither<String, Unit> changeOptions(SingboxConfigOption options)',
      );

      expect(ensureForeground, isNotEmpty);
      final healthCheck = ensureForeground.indexOf('await core.isActiveFg()');
      final reSetup = ensureForeground.indexOf('await setup().run()', healthCheck);
      expect(healthCheck, isNonNegative);
      expect(
        reSetup,
        greaterThan(healthCheck),
        reason: 'a stale foreground transport must be rebuilt before Connect can reuse it',
      );

      expect(resumeFront, contains('await _ensureForegroundControlReady();'));
      final foregroundRecovery = changeOptions.indexOf('await _ensureForegroundControlReady()');
      final foregroundUpdate = changeOptions.indexOf('core.fgClient.changeMartenSettings', foregroundRecovery);
      expect(foregroundRecovery, isNonNegative);
      expect(foregroundUpdate, greaterThan(foregroundRecovery));
    });
  });

  group('front-channel shutdown', () {
    test('always releases the background log listener when closing the front channel', () {
      final source = File('lib/martencore/marten_core_service.dart').readAsStringSync();
      final closeFront = _extractFunctionBlock(source, 'Future<void> closeFront() async');
      final stopListeningLogs = _extractFunctionBlock(source, 'Future<void> stopListeningLogs(String role) async');

      expect(closeFront, isNotEmpty);
      expect(closeFront, contains('_frontAttached = false;'));
      expect(closeFront, contains('_stopNativeRecoveryLogBridge();'));
      expect(closeFront, contains('await stopListeningLogs("bg");'));
      expect(stopListeningLogs, contains('coreLogListenerKey(isAndroid: PlatformUtils.isAndroid, role: role)'));
    });
  });

  group('Android CAPTCHA recovery log bridge', () {
    test('filters superseded Android background log generations without filtering foreground or desktop logs', () {
      expect(acceptsBackgroundLogGeneration(isAndroid: true, listenerGeneration: 41, currentGeneration: 42), isFalse);
      expect(acceptsBackgroundLogGeneration(isAndroid: true, listenerGeneration: 42, currentGeneration: 42), isTrue);
      expect(acceptsBackgroundLogGeneration(isAndroid: true, listenerGeneration: null, currentGeneration: 42), isTrue);
      expect(acceptsBackgroundLogGeneration(isAndroid: false, listenerGeneration: 41, currentGeneration: 42), isTrue);
    });

    test('does not deduplicate unresolved CAPTCHA control-plane replay across a listener replacement', () {
      final source = File('lib/martencore/marten_core_service.dart').readAsStringSync();
      final start = source.indexOf('Future<void> startListeningLogs(String key, CoreClient cc) async {');
      final end = source.indexOf('\n  Future<void> stopListenSingle', start);
      final listener = start < 0 || end < 0 ? '' : source.substring(start, end);

      expect(listener, isNotEmpty);
      final captchaMarker = listener.indexOf("event.message.contains('MARTEN_TURNCOAT_CAPTCHA')");
      final deduplicator = listener.indexOf('!isCaptchaControlEvent && !_coreLogDeduplicator.shouldAccept(event)');
      expect(captchaMarker, isNonNegative);
      expect(deduplicator, greaterThan(captchaMarker));
      expect(
        listener,
        isNot(contains('if (!_coreLogDeduplicator.shouldAccept(event)) return event;')),
        reason: 'a recovered listener must receive a still-unresolved CAPTCHA replay',
      );
    });
  });

  group('platform bootstrap helpers', () {
    test('startup markers and deferred work keep the first interaction path lean', () {
      final bootstrap = File('lib/bootstrap.dart').readAsStringSync();
      final bootstrapStart = bootstrap.indexOf('Future<void> lazyBootstrap');
      final warmUpStart = bootstrap.indexOf('Future<void> _warmUpAfterFirstFrame', bootstrapStart);
      final profileDeferredStart = bootstrap.indexOf('Future<void> _warmUpDeferredProfileServices', warmUpStart);
      final platformDeferredStart = bootstrap.indexOf(
        'Future<void> _warmUpDeferredPlatformServices',
        profileDeferredStart,
      );
      expect(bootstrapStart, isNonNegative);
      expect(warmUpStart, isNonNegative);
      expect(profileDeferredStart, isNonNegative);
      expect(platformDeferredStart, isNonNegative);

      final launch = bootstrap.substring(bootstrapStart, warmUpStart);
      final deferredProfile = bootstrap.substring(profileDeferredStart, platformDeferredStart);
      expect(launch, contains('startup phase=bootstrap_prerequisites_ready'));
      expect(launch, contains('startup phase=first_post_frame'));
      expect(launch, contains('startup phase=first_frame_timing'));
      expect(launch.indexOf('bootstrap_prerequisites_ready'), lessThan(launch.indexOf('runApp(')));
      expect(launch.indexOf('first_post_frame'), greaterThan(launch.indexOf('runApp(')));

      expect(deferredProfile, contains('Duration(seconds: 30)'));
      expect(deferredProfile, contains('subscriptionPushRefreshServiceProvider'));
      expect(deferredProfile, isNot(contains('profileRepositoryProvider')));
    });

    test('Android authoritative VPN status is awaited before UI bootstrap release', () {
      final bootstrap = File('lib/bootstrap.dart').readAsStringSync();
      final bootstrapBlock = _extractFunctionBlock(bootstrap, 'Future<void> lazyBootstrap');
      expect(bootstrapBlock, isNotEmpty);

      final preserve = bootstrapBlock.indexOf('FlutterNativeSplash.preserve');
      final awaitedStatus = bootstrapBlock.indexOf('await _init("authoritative Android VPN status"');
      final androidIf = bootstrapBlock.lastIndexOf('if (PlatformUtils.isAndroid) {', awaitedStatus);
      final launchReady = bootstrapBlock.indexOf('startup phase=bootstrap_prerequisites_ready');
      final runApp = bootstrapBlock.indexOf('runApp(');
      final removeSplash = bootstrapBlock.indexOf('FlutterNativeSplash.remove()');

      expect(preserve, isNonNegative);
      expect(androidIf, isNonNegative);
      expect(awaitedStatus, isNonNegative);
      expect(launchReady, isNonNegative);
      expect(runApp, isNonNegative);
      expect(removeSplash, isNonNegative);

      expect(preserve, lessThan(androidIf));
      expect(androidIf, lessThan(awaitedStatus));
      expect(awaitedStatus, lessThan(launchReady));
      expect(awaitedStatus, lessThan(runApp));
      expect(awaitedStatus, lessThan(removeSplash));
    });

    test('authoritative Android VPN bootstrap is confined to Android and does not hold non-Android startup', () {
      final bootstrap = File('lib/bootstrap.dart').readAsStringSync();
      final bootstrapBlock = _extractFunctionBlock(bootstrap, 'Future<void> lazyBootstrap');
      expect(bootstrapBlock, isNotEmpty);

      final awaitedStatus = bootstrapBlock.indexOf('await _init("authoritative Android VPN status"');
      expect(awaitedStatus, isNonNegative);
      final androidIf = bootstrapBlock.lastIndexOf('if (PlatformUtils.isAndroid) {', awaitedStatus);
      expect(androidIf, isNonNegative);

      final conditionalBlock = _extractFunctionBlock(
        bootstrapBlock.substring(androidIf),
        'if (PlatformUtils.isAndroid) {',
      );
      expect(conditionalBlock, isNotEmpty);
      expect(
        conditionalBlock,
        contains(
          'await _init("authoritative Android VPN status", () => container.read(connectionNotifierProvider.future));',
        ),
      );
      expect(bootstrapBlock.substring(0, androidIf), isNot(contains('authoritative Android VPN status')));
      expect(conditionalBlock, isNot(contains('runApp(')));
      expect(conditionalBlock, isNot(contains('FlutterNativeSplash.remove()')));
    });

    test('authoritative Android VPN bootstrap keeps startup strict with no timeout/disconnected fallback', () {
      final bootstrap = File('lib/bootstrap.dart').readAsStringSync();
      final awaitStart = bootstrap.indexOf('await _init("authoritative Android VPN status"');
      expect(awaitStart, isNonNegative);
      final awaitEnd = bootstrap.indexOf('\n', awaitStart);
      final awaitedLine = awaitEnd < 0 ? bootstrap.substring(awaitStart) : bootstrap.substring(awaitStart, awaitEnd);

      expect(awaitedLine, contains('_init("authoritative Android VPN status"'));
      expect(awaitedLine, isNot(contains('timeout:')));
      expect(awaitedLine, isNot(contains('_safeInit')));
      expect(awaitedLine, isNot(contains('CoreStatus.stopped')));
      expect(awaitedLine, isNot(contains('Disconnected()')));
    });

    test('foreground profile scheduler waits for startup delay while manual triggers stay available', () {
      final source = File('lib/features/profile/notifier/profiles_update_notifier.dart').readAsStringSync();
      final buildStart = source.indexOf('Stream<ProfileUpdateStatus?> build()');
      final fieldsStart = source.indexOf('\n  NeatPeriodicTaskScheduler?', buildStart);
      expect(buildStart, isNonNegative);
      expect(fieldsStart, isNonNegative);
      final build = source.substring(buildStart, fieldsStart);

      expect(source, contains('initialStartupDelay = Duration(seconds: 10)'));
      expect(build, contains('Timer(initialStartupDelay'));
      expect(build, contains('_initialStartTimer?.cancel()'));
      expect(build, isNot(contains('checkDueNow(')));
      expect(build.indexOf('Timer(initialStartupDelay'), lessThan(build.indexOf('scheduler.start()')));

      final triggerStart = source.indexOf('Future<void> trigger()');
      final dueStart = source.indexOf('Future<void> checkDueNow()');
      expect(triggerStart, isNonNegative);
      expect(dueStart, isNonNegative);
      expect(source.substring(triggerStart, dueStart), contains('_scheduler!.trigger()'));
      expect(source.substring(dueStart), contains('_scheduler!.trigger()'));
    });

    test('per-app package enumeration is delayed and fails closed after dispose', () {
      final source = File('lib/features/per_app_proxy/overview/per_app_proxy_service_notifier.dart').readAsStringSync();
      final buildStart = source.indexOf('Future<void> build() async');
      final updateStart = source.indexOf('\n  Future<void> _autoSelectionUpdate()', buildStart);
      expect(buildStart, isNonNegative);
      expect(updateStart, isNonNegative);
      final build = source.substring(buildStart, updateStart);
      final delay = build.indexOf('delayed(initialStartupDelay)');
      final platformCall = build.indexOf('InstalledApps.getInstalledApps');
      final disposedAfterDelay = build.indexOf('if (disposed) return;', delay);

      expect(source, contains('initialStartupDelay = Duration(seconds: 60)'));
      expect(delay, isNonNegative);
      expect(platformCall, greaterThan(delay));
      expect(disposedAfterDelay, greaterThan(delay));
      expect(disposedAfterDelay, lessThan(platformCall));
      expect(build, contains('_timer?.cancel()'));
    });

    test('post-frame startup defers profile, refresh, and Android display work', () {
      final source = File('lib/bootstrap.dart').readAsStringSync();
      final warmUpStart = source.indexOf('Future<void> _warmUpAfterFirstFrame');
      final profileDeferredStart = source.indexOf('Future<void> _warmUpDeferredProfileServices', warmUpStart);
      final platformDeferredStart = source.indexOf(
        'Future<void> _warmUpDeferredPlatformServices',
        profileDeferredStart,
      );
      final initStart = source.indexOf('Future<T> _init', platformDeferredStart);
      expect(warmUpStart, isNonNegative);
      expect(profileDeferredStart, isNonNegative);
      expect(platformDeferredStart, isNonNegative);
      expect(initStart, isNonNegative);

      final warmUp = source.substring(warmUpStart, profileDeferredStart);
      final deferredProfile = source.substring(profileDeferredStart, platformDeferredStart);
      final deferredPlatform = source.substring(platformDeferredStart, initStart);

      expect(warmUp, isNot(contains('activeProfileProvider')));
      expect(warmUp, isNot(contains('initializeProfilesBackgroundRefresh')));
      expect(warmUp, isNot(contains('FlutterDisplayMode.setHighRefreshRate')));
      expect(warmUp, contains('unawaited(_warmUpDeferredProfileServices'));
      expect(warmUp, contains('unawaited(_warmUpDeferredPlatformServices'));

      expect(deferredProfile, isNot(contains('profileRepositoryProvider')));
      expect(deferredProfile, contains('subscriptionPushRefreshServiceProvider'));
      expect(deferredPlatform, contains('initializeProfilesBackgroundRefresh'));
      expect(deferredPlatform, contains('FlutterDisplayMode.setHighRefreshRate'));
      expect(deferredPlatform, contains('PlatformUtils.isAndroid'));
    });

    test('Android warm-up defers full core setup to the authoritative platform-status path', () {
      final bootstrap = File('lib/bootstrap.dart').readAsStringSync();
      final warmUpStart = bootstrap.indexOf('Future<void> _warmUpAfterFirstFrame');
      final warmUpEnd = bootstrap.indexOf('Future<void> _warmUpDeferredProfileServices', warmUpStart);
      expect(warmUpStart, isNonNegative);
      expect(warmUpEnd, isNonNegative);
      final warmUp = bootstrap.substring(warmUpStart, warmUpEnd);

      expect(
        warmUp,
        contains(
          'final martenCoreWarmUp = PlatformUtils.isAndroid\n'
          '      ? Future<void>.value()\n'
          '      : _safeInit("marten-core", () => container.read(martenCoreServiceProvider).init());',
        ),
      );

      final notifier = File('lib/features/connection/notifier/connection_notifier.dart').readAsStringSync();
      final buildStart = notifier.indexOf('Stream<ConnectionStatus> build() async*');
      final buildEnd = notifier.indexOf('\n  ConnectionRepository get _connectionRepo', buildStart);
      expect(buildStart, isNonNegative);
      expect(buildEnd, isNonNegative);
      final build = notifier.substring(buildStart, buildEnd);
      expect(build, contains('Platform.isAndroid && await _connectionRepo.initializePassivePlatformStatus()'));
      expect(build, contains('if (!platformBootstrapHandled)'));
    });

    test('uses lightweight bootstrap for Android passive platform states only', () {
      final cases = [
        (isAndroid: true, platformStatus: const CoreStatus.stopped(), expected: true),
        (isAndroid: true, platformStatus: const CoreStatus.starting(), expected: true),
        (isAndroid: true, platformStatus: const CoreStatus.stopping(), expected: true),
        (isAndroid: false, platformStatus: const CoreStatus.stopped(), expected: false),
        (isAndroid: true, platformStatus: null, expected: false),
        (isAndroid: true, platformStatus: const CoreStatus.started(), expected: false),
      ];

      for (final testCase in cases) {
        expect(
          shouldUseLightweightPlatformBootstrap(isAndroid: testCase.isAndroid, platformStatus: testCase.platformStatus),
          testCase.expected,
        );
      }
    });

    test('background core attach skips only an already stopped Android service', () {
      final cases = [
        (isAndroid: true, platformStatus: const CoreStatus.stopped(), expected: false),
        (isAndroid: true, platformStatus: const CoreStatus.starting(), expected: true),
        (isAndroid: true, platformStatus: const CoreStatus.started(), expected: true),
        (isAndroid: true, platformStatus: null, expected: true),
        (isAndroid: false, platformStatus: const CoreStatus.stopped(), expected: true),
      ];

      for (final testCase in cases) {
        expect(
          shouldAttachBackgroundCoreDuringSetup(isAndroid: testCase.isAndroid, platformStatus: testCase.platformStatus),
          testCase.expected,
        );
      }
    });

    test(
      'Android foreground and background logs share one listener while other platforms keep their roles separate',
      () {
        final androidForeground = coreLogListenerKey(isAndroid: true, role: 'fg');
        final androidBackground = coreLogListenerKey(isAndroid: true, role: 'bg');
        expect(androidForeground, androidBackground);
        expect(androidForeground, 'androidCoreLogListener');

        final desktopForeground = coreLogListenerKey(isAndroid: false, role: 'fg');
        final desktopBackground = coreLogListenerKey(isAndroid: false, role: 'bg');
        expect(desktopForeground, 'fgLogListener');
        expect(desktopBackground, 'bgLogListener');
        expect(desktopForeground, isNot(desktopBackground));
      },
    );

    test('deferred maintenance waits for idle after its existing delay without a periodic cadence', () {
      final bootstrap = File('lib/bootstrap.dart').readAsStringSync();
      final idleGateStart = bootstrap.indexOf('Future<void> _waitForUiIdle');
      final initStart = bootstrap.indexOf('Future<T> _init', idleGateStart);
      final profileStart = bootstrap.indexOf('Future<void> _warmUpDeferredProfileServices');
      final platformStart = bootstrap.indexOf('Future<void> _warmUpDeferredPlatformServices', profileStart);
      expect(idleGateStart, isNonNegative);
      expect(initStart, isNonNegative);
      expect(profileStart, isNonNegative);
      expect(platformStart, isNonNegative);

      final idleGate = bootstrap.substring(idleGateStart, initStart);
      final deferredProfile = bootstrap.substring(profileStart, platformStart);
      final deferredPlatform = bootstrap.substring(platformStart, idleGateStart);
      expect(idleGate, contains('UiIdleGate'));
      expect(bootstrap, isNot(contains('scheduleTask')));
      expect(deferredProfile.indexOf('Duration(seconds: 30)'), isNonNegative);
      expect(deferredProfile.indexOf('_waitForUiIdle'), greaterThan(deferredProfile.indexOf('Duration(seconds: 30)')));
      expect(deferredPlatform.indexOf('Duration(seconds: 10)'), isNonNegative);
      expect(
        deferredPlatform.indexOf('_waitForUiIdle'),
        greaterThan(deferredPlatform.indexOf('Duration(seconds: 10)')),
      );
      expect(deferredProfile, isNot(contains('Timer.periodic')));
      expect(deferredPlatform, isNot(contains('Timer.periodic')));

      final foreground = File('lib/features/profile/notifier/profiles_update_notifier.dart').readAsStringSync();
      final foregroundBuild = _extractFunctionBlock(foreground, 'Stream<ProfileUpdateStatus?> build()');
      expect(foregroundBuild, isNotEmpty);
      expect(foregroundBuild.indexOf('Timer(initialStartupDelay'), isNonNegative);
      expect(
        foregroundBuild.indexOf('UiIdleGate(debugLabel:'),
        greaterThan(foregroundBuild.indexOf('Timer(initialStartupDelay')),
      );
      expect(foregroundBuild, contains('startupIdle?.cancel()'));
      expect(foregroundBuild, isNot(contains('scheduleTask')));
      expect(foregroundBuild, isNot(contains('Timer.periodic')));

      final perApp = File('lib/features/per_app_proxy/overview/per_app_proxy_service_notifier.dart').readAsStringSync();
      final perAppBuild = _extractFunctionBlock(perApp, 'Future<void> build() async');
      expect(perAppBuild, isNotEmpty);
      final delay = perAppBuild.indexOf('delayed(initialStartupDelay)');
      final idleTask = perAppBuild.indexOf('UiIdleGate(debugLabel:');
      final enumerate = perAppBuild.indexOf('InstalledApps.getInstalledApps');
      expect(delay, isNonNegative);
      expect(idleTask, greaterThan(delay));
      expect(enumerate, greaterThan(idleTask));
      expect(perAppBuild, contains('startupIdle?.cancel()'));
      expect(perAppBuild, isNot(contains('scheduleTask')));
      expect(
        RegExp(r'Timer\.periodic').allMatches(perAppBuild),
        hasLength(1),
        reason: 'the pre-existing daily refresh remains the only periodic cadence',
      );
    });

    test('initializes an uninitialized foreground core only after the platform has started', () {
      final cases = [
        (platformStatus: const CoreStatus.started(), coreInitialized: false, expected: true),
        (platformStatus: const CoreStatus.started(), coreInitialized: true, expected: false),
        (platformStatus: const CoreStatus.stopped(), coreInitialized: false, expected: false),
        (platformStatus: const CoreStatus.starting(), coreInitialized: false, expected: false),
        (platformStatus: const CoreStatus.stopping(), coreInitialized: false, expected: false),
      ];

      for (final testCase in cases) {
        expect(
          shouldInitializeCoreForPlatformEvent(testCase.platformStatus, coreInitialized: testCase.coreInitialized),
          testCase.expected,
        );
      }
    });
  });

  group('platform service status merge', () {
    test('passive Android bootstrap covers transitional states and terminal platform events end recovery bridge', () {
      final source = File('lib/martencore/marten_core_service.dart').readAsStringSync();
      final passive = _extractFunctionBlock(source, 'Future<bool> initializePassivePlatformStatus() async');
      final apply = _extractFunctionBlock(source, 'void _applyPlatformServiceStatus(CoreStatus event)');

      expect(
        passive,
        contains('shouldUseLightweightPlatformBootstrap(isAndroid: true, platformStatus: platformStatus)'),
      );
      expect(passive, contains('_applyPlatformServiceStatus(platformStatus!)'));
      expect(passive, contains('await startListeningPlatformStatus()'));

      final terminal = apply.indexOf('if (event is CoreStopping || event is CoreStopped)');
      expect(terminal, isNonNegative);
      final terminalBlock = apply.substring(terminal);
      expect(terminalBlock, contains('_nativePlatformRecoveryInProgress = false'));
      expect(terminalBlock, contains('_stopNativeRecoveryLogBridge()'));
      expect(apply, contains('if (event case CoreStopped(alert: final alert?))'));
      expect(apply, contains('Preferences.startedByUser.notifier).update(false)'));
    });

    test('direct platform status reads are cached for late listener seeding', () {
      final source = File('lib/martencore/marten_core_service.dart').readAsStringSync();
      final readStart = source.indexOf('Future<CoreStatus?> readPlatformServiceStatus() async {');
      final readEnd = source.indexOf('\n  Stream<CoreStatus> watchPlatformServiceStatus()', readStart);
      expect(readStart, isNonNegative);
      expect(readEnd, greaterThan(readStart));

      final readBlock = source.substring(readStart, readEnd);
      expect(readBlock, contains('final status = await core.readPlatformServiceStatus();'));
      final cache = readBlock.indexOf('if (status != null) _latestPlatformServiceStatus = status;');
      final returnStatus = readBlock.indexOf('return status;', cache);
      expect(cache, isNonNegative);
      expect(returnStatus, isNonNegative);
      expect(cache, lessThan(returnStatus));
    });

    group('runtime events cannot publish an unverified native recovery', () {
      final statuses = <CoreStatus>[
        const CoreStatus.stopped(),
        const CoreStatus.starting(),
        const CoreStatus.started(),
        const CoreStatus.stopping(),
      ];
      for (var previousIndex = 0; previousIndex < statuses.length; previousIndex++) {
        for (var nextIndex = 0; nextIndex < statuses.length; nextIndex++) {
          final previous = statuses[previousIndex];
          final next = statuses[nextIndex];
          test('recovery ownership $previous -> $next', () {
            expect(startsNativePlatformRecovery(previous, next), previousIndex == 2 && nextIndex == 1);
          });
        }
      }
      for (final runtime in statuses) {
        test('unverified recovery masks runtime $runtime but preserves normal events', () {
          expect(coreStatusAfterRuntimeEvent(runtime, nativeRecoveryInProgress: true), const CoreStatus.starting());
          expect(coreStatusAfterRuntimeEvent(runtime, nativeRecoveryInProgress: false), runtime);
        });
      }
      test('a terminal runtime error remains visible during recovery', () {
        const failed = CoreStatus.stopped(alert: CoreAlert.startService, message: 'failed');
        expect(coreStatusAfterRuntimeEvent(failed, nativeRecoveryInProgress: true), failed);
      });
    });

    test('manual stop clears native recovery before coalesced stop checks', () {
      final source = File('lib/martencore/marten_core_service.dart').readAsStringSync();
      const stopSignature = 'TaskEither<String, Unit> stop({bool forcePlatformCleanup = false})';
      final signatureIndex = source.indexOf(stopSignature);
      expect(signatureIndex, isNonNegative);
      final bodyOpen = source.indexOf('}) {', signatureIndex);
      expect(bodyOpen, isNonNegative);
      var depth = 0;
      var bodyClose = -1;
      for (var index = bodyOpen + 2; index < source.length; index++) {
        final char = source[index];
        if (char == '{') depth++;
        if (char == '}') {
          depth--;
          if (depth == 0) {
            bodyClose = index;
            break;
          }
        }
      }

      expect(bodyClose, isNonNegative);
      final stopBlock = source.substring(bodyOpen + 3, bodyClose);
      expect(stopBlock, isNotEmpty);

      final clearRecovery = stopBlock.indexOf('_nativePlatformRecoveryInProgress = false');
      final joinCheck = stopBlock.indexOf('if (runningStop != null)');
      final redundantStopCondition = stopBlock.indexOf(
        'isRedundantCoreStop(currentState, _latestPlatformServiceStatus)',
      );
      final forcePlatformCleanupGuard = stopBlock.indexOf('if (!forcePlatformCleanup &&');
      final stopOnce = stopBlock.indexOf('final stopFuture = _stopOnce()');

      expect(clearRecovery, isNonNegative);
      expect(joinCheck, isNonNegative);
      expect(redundantStopCondition, isNonNegative);
      expect(forcePlatformCleanupGuard, isNonNegative);
      expect(stopOnce, isNonNegative);
      expect(clearRecovery, lessThan(joinCheck));
      expect(clearRecovery, lessThan(redundantStopCondition));
      expect(forcePlatformCleanupGuard, lessThan(redundantStopCondition));
      expect(clearRecovery, lessThan(stopOnce));
    });

    test('promotes native recovery only after Android route-verified started', () {
      expect(
        coreStatusAfterPlatformEvent(
          const CoreStatus.starting(),
          const CoreStatus.started(),
          nativeRecoveryInProgress: true,
        ),
        const CoreStatus.started(),
      );
      expect(
        coreStatusAfterPlatformEvent(
          const CoreStatus.starting(),
          const CoreStatus.stopped(),
          nativeRecoveryInProgress: true,
        ),
        const CoreStatus.starting(),
      );
    });

    test('promotes retained Android route-verified started over stale local startup snapshots', () {
      expect(
        coreStatusAfterPlatformEvent(const CoreStatus.starting(), const CoreStatus.started()),
        const CoreStatus.started(),
      );
      expect(
        coreStatusAfterPlatformEvent(const CoreStatus.stopped(), const CoreStatus.started()),
        const CoreStatus.started(),
      );
      expect(
        coreStatusAfterPlatformEvent(const CoreStatus.stopping(), const CoreStatus.started()),
        const CoreStatus.stopping(),
        reason: 'a delayed retained callback must not cancel a manual stop',
      );
    });

    test('allows platform stop statuses to clear stale core state', () {
      expect(
        coreStatusAfterPlatformEvent(const CoreStatus.started(), const CoreStatus.stopping()),
        const CoreStatus.stopping(),
      );
      expect(
        coreStatusAfterPlatformEvent(const CoreStatus.stopping(), const CoreStatus.stopped()),
        const CoreStatus.stopped(),
      );
    });

    test('does not let a stale shell stopped status cancel an in-flight start', () {
      expect(
        coreStatusAfterPlatformEvent(const CoreStatus.starting(), const CoreStatus.stopped()),
        const CoreStatus.starting(),
      );
    });

    test('does not let a stale shell stopped status hide a running core', () {
      expect(
        coreStatusAfterPlatformEvent(const CoreStatus.started(), const CoreStatus.stopped()),
        const CoreStatus.started(),
      );
    });

    test('keeps alert-bearing stopped status during an in-flight start', () {
      expect(
        coreStatusAfterPlatformEvent(
          const CoreStatus.starting(),
          const CoreStatus.stopped(alert: CoreAlert.startService, message: 'failed'),
        ),
        const CoreStatus.stopped(alert: CoreAlert.startService, message: 'failed'),
      );
    });

    test('vpn revoke stop overrides a stale started core state', () {
      expect(
        coreStatusAfterPlatformEvent(const CoreStatus.started(), const CoreStatus.stopped(alert: CoreAlert.vpnRevoked)),
        const CoreStatus.stopped(alert: CoreAlert.vpnRevoked),
      );
    });

    group('duplicate Stop admission', () {
      final statuses = <CoreStatus?>[
        null,
        const CoreStatus.stopped(),
        const CoreStatus.starting(),
        const CoreStatus.started(),
        const CoreStatus.stopping(),
      ];
      for (final runtime in statuses.whereType<CoreStatus>()) {
        for (final platform in statuses) {
          test('runtime=$runtime, platform=$platform', () {
            expect(
              isRedundantCoreStop(runtime, platform),
              runtime is CoreStopped && platform is CoreStopped,
              reason: 'both owners must have completed teardown before Stop may coalesce',
            );
          });
        }
      }
    });

    test('Android, Windows, and macOS use the authoritative native stop', () {
      expect(shouldAttemptGracefulGrpcStop(isAndroid: true), isFalse);
      expect(shouldAttemptGracefulGrpcStop(isAndroid: false), isTrue);
      expect(shouldAttemptGracefulGrpcStop(isAndroid: false, isWindows: true), isFalse);
      expect(shouldAttemptGracefulGrpcStop(isAndroid: false, isMacOS: true), isFalse);
    });

    test('macOS stop bypasses the gRPC pre-stop and always reaches platform cleanup', () {
      final source = File('lib/martencore/marten_core_service.dart').readAsStringSync();
      final stopBlock = _extractFunctionBlock(source, 'Future<Either<String, Unit>> _stopOnce() async');
      expect(stopBlock, isNotEmpty);

      final macosPolicy = stopBlock.indexOf('isMacOS: Platform.isMacOS,');
      final grpcPreStop = stopBlock.indexOf('await core.bgClient.stop(');
      final nativeOwnerLog = stopBlock.indexOf('loggy.debug("platform owns authoritative core stop");');
      final platformStop = stopBlock.indexOf('final platformStopped = await core.stop().timeout(');

      expect(macosPolicy, isNonNegative);
      expect(grpcPreStop, greaterThan(macosPolicy));
      expect(nativeOwnerLog, greaterThan(grpcPreStop));
      expect(platformStop, greaterThan(nativeOwnerLog));
    });
  });

  group('restart settlement', () {
    test('macOS and Windows restart use native Stop and abandon superseded work before fresh Start', () {
      final source = File('lib/martencore/marten_core_service.dart').readAsStringSync();
      final restartBlock = _extractFunctionBlock(source, 'TaskEither<String, Unit> restart(');
      expect(restartBlock, isNotEmpty);

      final desktopBranch = restartBlock.indexOf('if (Platform.isMacOS || Platform.isWindows) {');
      final nativeStop = restartBlock.indexOf('await stop(forcePlatformCleanup: true).run();', desktopBranch);
      final staleCheck = restartBlock.indexOf('if (isCurrent?.call() == false)', nativeStop);
      final cleanupCheck = restartBlock.indexOf('if (cleanup.isLeft()) return cleanup;', staleCheck);
      final start = restartBlock.indexOf('return (await start(', cleanupCheck);
      final currentCallback = restartBlock.indexOf('isCurrent: isCurrent,', start);

      expect(desktopBranch, isNonNegative);
      expect(nativeStop, greaterThan(desktopBranch));
      expect(staleCheck, greaterThan(nativeStop));
      expect(cleanupCheck, greaterThan(staleCheck));
      expect(start, greaterThan(cleanupCheck));
      expect(currentCallback, greaterThan(start));
      expect(restartBlock, contains('failure.isCancellation ? coreOperationCancelledMessage : failure.toString()'));
    });

    test('restart settles restart transport shutdown by waiting for runtime start before success', () {
      final source = File('lib/martencore/marten_core_service.dart').readAsStringSync();
      final restartBlock = _extractFunctionBlock(source, 'TaskEither<String, Unit> restart(');
      final recoveryBlock = _extractFunctionBlock(
        source,
        'Future<Either<String, Unit>> _recoverPreparedAndroidRestart(',
      );
      expect(restartBlock, isNotEmpty);
      expect(recoveryBlock, isNotEmpty);

      final nativeRecoveryPath = restartBlock.indexOf('isIncompleteCoreStopError(e)');
      final nativeRecoveryCall = restartBlock.indexOf(
        'return _recoverPreparedAndroidRestart(restartToken, isCurrentRestart);',
        nativeRecoveryPath,
      );
      final nativeRecovery = recoveryBlock.indexOf('await core.recoverFlutterRestart(token)');
      final nativeSuccessSignal = recoveryBlock.indexOf(
        'coreRestartSignalProvider.notifier).restart();',
        nativeRecovery,
      );
      final nativeSuccessReturn = recoveryBlock.indexOf('return right(unit);', nativeSuccessSignal);
      final nativeFailureCancellation = recoveryBlock.indexOf(
        'return left(coreOperationCancelledMessage);',
        nativeSuccessReturn,
      );
      final refreshPath = restartBlock.indexOf(
        'if (recoverAndroidRefresh) return _recoverPreparedAndroidRestart(restartToken, isCurrentRestart);',
      );
      final prepare = restartBlock.indexOf('core.prepareFlutterRestart(restartToken, path, name, disableMemoryLimit)');
      final shutdownPath = restartBlock.indexOf('_isExpectedRestartTransportShutdown(e)');
      final waitForShutdownRestart = restartBlock.indexOf('await _waitForRestartedBackgroundCore()', shutdownPath);
      final shutdownSuccessSignal = restartBlock.indexOf(
        'coreRestartSignalProvider.notifier).restart();',
        waitForShutdownRestart,
      );
      final transportFailureState = restartBlock.indexOf(
        'background core did not settle after restart',
        waitForShutdownRestart,
      );
      final ordinaryRuntimeWait = restartBlock.indexOf('final restarted = await _waitForRestartedBackgroundCore();');
      final successRestartSignal = restartBlock.indexOf(
        'coreRestartSignalProvider.notifier).restart();',
        ordinaryRuntimeWait,
      );
      final startFailureState = restartBlock.indexOf('background core did not start after restart');
      final timeoutWait = restartBlock.indexOf('connection timed out while restarting core');

      expect(nativeRecoveryPath, isNonNegative);
      expect(nativeRecoveryCall, greaterThan(nativeRecoveryPath));
      expect(nativeRecovery, isNonNegative);
      expect(nativeSuccessSignal, greaterThan(nativeRecovery));
      expect(nativeSuccessReturn, greaterThan(nativeSuccessSignal));
      expect(nativeFailureCancellation, greaterThan(nativeSuccessReturn));
      expect(
        restartBlock.substring(nativeRecoveryPath, shutdownPath),
        contains('return _recoverPreparedAndroidRestart(restartToken, isCurrentRestart);'),
        reason:
            'the incomplete-stop branch must transfer the same restart lease to the shared native recovery helper',
      );
      expect(
        recoveryBlock,
        contains('return left(coreOperationCancelledMessage);'),
        reason: 'native recovery failure or a superseding Stop must return cancellation without Flutter terminal cleanup',
      );
      expect(prepare, isNonNegative);
      expect(refreshPath, greaterThan(prepare));
      final grpcRestart = restartBlock.indexOf('core.backgroundControlClient.restart(');
      expect(refreshPath, lessThan(grpcRestart));
      expect(
        restartBlock.substring(refreshPath, grpcRestart),
        contains('return _recoverPreparedAndroidRestart(restartToken, isCurrentRestart);'),
        reason: 'Android refresh must transfer the already staged exact config before any gRPC restart request',
      );
      expect(shutdownPath, isNonNegative);
      expect(waitForShutdownRestart, greaterThan(shutdownPath));
      expect(shutdownSuccessSignal, greaterThan(waitForShutdownRestart));
      expect(transportFailureState, greaterThan(waitForShutdownRestart));
      expect(
        restartBlock.indexOf(
          'if (!await isCurrentRestart()) return left(coreOperationCancelledMessage);',
          waitForShutdownRestart,
        ),
        greaterThan(waitForShutdownRestart),
      );

      expect(ordinaryRuntimeWait, greaterThan(shutdownPath));
      expect(successRestartSignal, isNonNegative);
      expect(successRestartSignal, greaterThan(ordinaryRuntimeWait));
      expect(startFailureState, isNonNegative);
      expect(timeoutWait, isNonNegative);
      expect(startFailureState, greaterThan(ordinaryRuntimeWait));
    });

    test('restart settles by waiting for runtime-started background state', () {
      final source = File('lib/martencore/marten_core_service.dart').readAsStringSync();
      final settleBlock = _extractFunctionBlock(source, 'Future<bool> _waitForRestartedBackgroundCore()');
      expect(settleBlock, isNotEmpty);

      expect(settleBlock, contains('waitForRestartedCoreRuntime('));
      expect(
        settleBlock,
        contains('readStatus: () => _refreshBackgroundCoreStatusSnapshot(reason: "restart settle", emit: true)'),
      );
      expect(settleBlock, contains('_restartSettleTimeout'));
      expect(settleBlock, contains('_restartSettlePollInterval'));
    });

    test('failed restart settlement is done only via _settleFailedRestart', () {
      final source = File('lib/martencore/marten_core_service.dart').readAsStringSync();
      final settleBlock = _extractFunctionBlock(source, 'Future<Either<String, Unit>> _settleFailedRestart(');
      expect(settleBlock, isNotEmpty);

      final stop = settleBlock.indexOf('await stop().run()');
      final stopped = settleBlock.indexOf('currentState = CoreStatus.stopped');
      final published = settleBlock.indexOf('statusController.add(currentState);');
      final failureReturn = settleBlock.indexOf('return left(message);');

      expect(stop, isNonNegative);
      expect(stopped, isNonNegative);
      expect(published, isNonNegative);
      expect(failureReturn, isNonNegative);
      expect(stop, lessThan(stopped));
      expect(stopped, lessThan(published));
      expect(published, lessThan(failureReturn));
    });

    test('restart terminal failures all delegate to _settleFailedRestart', () {
      final source = File('lib/martencore/marten_core_service.dart').readAsStringSync();
      final restartBlock = _extractFunctionBlock(source, 'TaskEither<String, Unit> restart(');
      expect(restartBlock, isNotEmpty);

      expect(restartBlock, contains(r'return _settleFailedRestart("${res.messageType} ${res.message}");'));
      expect(restartBlock, contains('_isExpectedRestartTransportShutdown(e)'));
      expect(restartBlock, contains('return _settleFailedRestart("background core did not settle after restart");'));
      expect(restartBlock, contains('return _settleFailedRestart("connection timed out while restarting core");'));
      expect(restartBlock, contains('return _settleFailedRestart(message);'));
      expect(restartBlock, contains('return _settleFailedRestart("failed to restart background core");'));
      expect(restartBlock, contains('return _settleFailedRestart("background core did not start after restart");'));
      expect(restartBlock, isNot(contains('return left("background core did not settle after restart");')));
      expect(restartBlock, isNot(contains('return left("connection timed out while restarting core");')));
      expect(restartBlock, isNot(contains('return left("failed to restart background core");')));
      expect(restartBlock, isNot(contains('return left("background core did not start after restart");')));
    });

    test('restart can still recover from non-terminal restart transport error when runtime becomes started', () {
      final source = File('lib/martencore/marten_core_service.dart').readAsStringSync();
      final restartBlock = _extractFunctionBlock(source, 'TaskEither<String, Unit> restart(');
      expect(restartBlock, isNotEmpty);
      expect(restartBlock, contains('ref.read(coreRestartSignalProvider.notifier).restart();'));

      final branchStart = restartBlock.indexOf('if (_isExpectedRestartTransportShutdown(e))');
      final branchSuccess = restartBlock.indexOf('return right(unit);', branchStart);
      final branchFailure = restartBlock.indexOf(
        'return _settleFailedRestart("background core did not settle after restart");',
        branchStart,
      );

      expect(branchStart, isNonNegative);
      expect(branchSuccess, isNonNegative);
      expect(branchFailure, isNonNegative);
      expect(branchSuccess, lessThan(branchFailure));
    });

    test('waits for the runtime instead of accepting an available gRPC shell', () async {
      final statuses = <CoreStatus?>[
        const CoreStatus.starting(),
        const CoreStatus.stopped(),
        const CoreStatus.starting(),
        const CoreStatus.started(),
      ];
      var reads = 0;

      final ready = await waitForRestartedCoreRuntime(
        readStatus: () async => statuses[reads++],
        timeout: const Duration(seconds: 1),
        pollInterval: Duration.zero,
      );

      expect(ready, isTrue);
      expect(reads, statuses.length);
    });

    test('stops waiting after an authoritative runtime failure', () async {
      var reads = 0;

      final ready = await waitForRestartedCoreRuntime(
        readStatus: () async {
          reads++;
          return const CoreStatus.stopped(alert: CoreAlert.startFailed, message: 'tun failed');
        },
        timeout: const Duration(seconds: 1),
        pollInterval: Duration.zero,
      );

      expect(ready, isFalse);
      expect(reads, 1);
    });
  });

  group('post-start local control-channel recovery', () {
    const localTransportShutdown = GrpcError.unknown('HTTP/2 stream forcefully terminated');

    test('refreshes immediately and replays SelectOutbound once for the current Started generation', () async {
      final events = <String>[];
      var replayCalls = 0;

      final result = await recoverPostStartSelectOutboundTransport(
        error: localTransportShutdown,
        expectedGeneration: 41,
        currentGeneration: () => 41,
        isStarted: () => true,
        refresh: (generation) async {
          events.add('refresh:$generation');
          return const CoreStatus.started();
        },
        replay: () async {
          replayCalls++;
          events.add('replay');
          return true;
        },
      );

      expect(result, PostStartSelectRecovery.recovered);
      expect(events, ['refresh:41', 'replay']);
      expect(replayCalls, 1);
    });

    test('fails closed without refreshing when the Start generation is already stale', () async {
      var refreshCalls = 0;
      var replayCalls = 0;

      final result = await recoverPostStartSelectOutboundTransport(
        error: localTransportShutdown,
        expectedGeneration: 41,
        currentGeneration: () => 42,
        isStarted: () => true,
        refresh: (_) async {
          refreshCalls++;
          return const CoreStatus.started();
        },
        replay: () async {
          replayCalls++;
          return true;
        },
      );

      expect(result, PostStartSelectRecovery.failed);
      expect(refreshCalls, 0);
      expect(replayCalls, 0);
    });

    test('fails closed when lifecycle generation changes while refreshing the local control channel', () async {
      final events = <String>[];
      var generation = 41;

      final result = await recoverPostStartSelectOutboundTransport(
        error: localTransportShutdown,
        expectedGeneration: 41,
        currentGeneration: () => generation,
        isStarted: () => true,
        refresh: (_) async {
          events.add('refresh');
          generation = 42;
          return const CoreStatus.started();
        },
        replay: () async {
          events.add('replay');
          return true;
        },
      );

      expect(result, PostStartSelectRecovery.failed);
      expect(events, ['refresh']);
    });

    test('fails closed when the generation and Started state become stale inside the one replay', () async {
      var generation = 41;
      var started = true;
      var replayCalls = 0;

      final result = await recoverPostStartSelectOutboundTransport(
        error: localTransportShutdown,
        expectedGeneration: 41,
        currentGeneration: () => generation,
        isStarted: () => started,
        refresh: (_) async => const CoreStatus.started(),
        replay: () async {
          replayCalls++;
          generation = 42;
          started = false;
          return true;
        },
      );

      expect(result, PostStartSelectRecovery.failed);
      expect(replayCalls, 1);
    });

    test('does not recover non-local transport failures', () async {
      var refreshCalls = 0;
      var replayCalls = 0;

      final result = await recoverPostStartSelectOutboundTransport(
        error: StateError('remote server rejected SelectOutbound'),
        expectedGeneration: 41,
        currentGeneration: () => 41,
        isStarted: () => true,
        refresh: (_) async {
          refreshCalls++;
          return const CoreStatus.started();
        },
        replay: () async {
          replayCalls++;
          return true;
        },
      );

      expect(result, PostStartSelectRecovery.notApplicable);
      expect(refreshCalls, 0);
      expect(replayCalls, 0);
    });

    test('recognizes the observed local HTTP/2 termination but not unrelated UNKNOWN failures', () {
      expect(
        isExpectedLocalPostStartTransportShutdown(
          const GrpcError.unknown('HTTP/2 connection error: Connection is being forcefully terminated. (errorCode: 1)'),
        ),
        isTrue,
      );
      expect(
        isExpectedLocalPostStartTransportShutdown(
          const GrpcError.unknown('remote upstream returned an unknown failure'),
        ),
        isFalse,
      );
    });

    test('does not replay after a failed refresh or a failed replay', () async {
      var refreshFailureReplayCalls = 0;
      final refreshFailure = await recoverPostStartSelectOutboundTransport(
        error: localTransportShutdown,
        expectedGeneration: 41,
        currentGeneration: () => 41,
        isStarted: () => true,
        refresh: (_) async => const CoreStatus.starting(),
        replay: () async {
          refreshFailureReplayCalls++;
          return true;
        },
      );

      var replayCalls = 0;
      final replayFailure = await recoverPostStartSelectOutboundTransport(
        error: localTransportShutdown,
        expectedGeneration: 41,
        currentGeneration: () => 41,
        isStarted: () => true,
        refresh: (_) async => const CoreStatus.started(),
        replay: () async {
          replayCalls++;
          return false;
        },
      );

      expect(refreshFailure, PostStartSelectRecovery.failed);
      expect(refreshFailureReplayCalls, 0);
      expect(replayFailure, PostStartSelectRecovery.failed);
      expect(replayCalls, 1);
    });

    test('fails closed when refresh or its one replay throws', () async {
      var refreshThrowReplayCalls = 0;
      final refreshThrow = await recoverPostStartSelectOutboundTransport(
        error: localTransportShutdown,
        expectedGeneration: 41,
        currentGeneration: () => 41,
        isStarted: () => true,
        refresh: (_) async => throw StateError('refresh failed'),
        replay: () async {
          refreshThrowReplayCalls++;
          return true;
        },
      );

      var replayThrowCalls = 0;
      final replayThrow = await recoverPostStartSelectOutboundTransport(
        error: localTransportShutdown,
        expectedGeneration: 41,
        currentGeneration: () => 41,
        isStarted: () => true,
        refresh: (_) async => const CoreStatus.started(),
        replay: () {
          replayThrowCalls++;
          return Future<bool>.error(StateError('replay failed'));
        },
      );

      expect(refreshThrow, PostStartSelectRecovery.failed);
      expect(refreshThrowReplayCalls, 0);
      expect(replayThrow, PostStartSelectRecovery.failed);
      expect(replayThrowCalls, 1);
    });
  });

  group('start settlement', () {
    test('failed start terminal paths are handled through awaited cleanup and no unawaited stop', () {
      final source = File('lib/martencore/marten_core_service.dart').readAsStringSync();
      final startBlock = _extractFunctionBlock(source, 'TaskEither<ConnectionFailure, Unit> start(');
      expect(startBlock, isNotEmpty);
      expect(startBlock, contains('return _settleFailedStart('));
      expect(startBlock, isNot(contains('unawaited(stop().run())')));

      final localPortStart = startBlock.indexOf('if (!Platform.isMacOS && !await _waitForCoreLocalPortsRelease())');
      final localPortStop = startBlock.indexOf(
        'await stop(forcePlatformCleanup: PlatformUtils.isAndroid).run();',
        localPortStart,
      );
      final localPortReturn = startBlock.indexOf('return left(', localPortStart);
      expect(localPortStart, isNonNegative);
      expect(localPortStop, isNonNegative);
      expect(localPortReturn, isNonNegative);
      expect(localPortStop, lessThan(localPortReturn));
      expect(
        startBlock,
        contains('if (!Platform.isMacOS && !await _waitForCoreLocalPortsRelease())'),
        reason: 'macOS must skip Dart TCP port probes while the native cleanup barrier is active',
      );
      final compactStartBlock = startBlock.replaceAll(RegExp(r'\s+'), '');
      expect(
        compactStartBlock,
        contains(
          'boolstartSuperseded()=>isCurrent?.call()==false||(Platform.isMacOS&&core.backgroundLifecycleGeneration!=backgroundGeneration);',
        ),
        reason: 'start results must be rejected after the caller intent or macOS lifecycle becomes stale',
      );
      expect(
        compactStartBlock,
        contains('if(startSuperseded())returnleft(constConnectionFailure.unexpected(coreOperationCancelledMessage));'),
      );

      final stopOnceBlock = _extractFunctionBlock(source, 'Future<Either<String, Unit>> _stopOnce() async {');
      final cancelMacosStart = stopOnceBlock.indexOf('if (Platform.isMacOS) unawaited(_macosStartCall?.cancel());');
      final platformStop = stopOnceBlock.indexOf('final platformStopped = await core.stop()');
      expect(cancelMacosStart, isNonNegative);
      expect(platformStop, isNonNegative);
      expect(
        cancelMacosStart,
        lessThan(platformStop),
        reason: 'Stop owns stale macOS Start RPC cancellation before awaiting authoritative platform cleanup',
      );

      final settleBlock = _extractFunctionBlock(source, 'Future<Either<ConnectionFailure, Unit>> _settleFailedStart(');
      expect(settleBlock, isNotEmpty);

      final cleanupStop = settleBlock.indexOf(
        'await stop(forcePlatformCleanup: PlatformUtils.isAndroid || Platform.isMacOS).run()',
      );
      final terminalReturn = settleBlock.indexOf('return left(failure);');

      expect(cleanupStop, isNonNegative);
      expect(terminalReturn, isNonNegative);
      expect(cleanupStop, lessThan(terminalReturn));
    });

    test('existing attached background core skips port release, forced stop and duplicate bgClient.start', () {
      final source = File('lib/martencore/marten_core_service.dart').readAsStringSync();
      final startBlock = _extractFunctionBlock(source, 'TaskEither<ConnectionFailure, Unit> start(');
      expect(startBlock, isNotEmpty);

      final setupResultIdx = startBlock.indexOf(
        'final background = await core.setupBackground(path, name, androidVpnStartEpoch: androidVpnStartEpoch);',
      );
      final attachedBranchIdx = startBlock.indexOf('if (background case BackgroundCoreAttached(:final status)) {');
      final attachedReturnIdx = startBlock.indexOf('return right(unit);', attachedBranchIdx);
      final portReleaseIdx = startBlock.indexOf('await _waitForCoreLocalPortsRelease()');
      final forcedStopIdx = startBlock.indexOf('await stop(forcePlatformCleanup: PlatformUtils.isAndroid).run();');
      final bgStartIdx = startBlock.indexOf('core.bgClient.start(');

      expect(setupResultIdx, isNonNegative);
      expect(
        startBlock.indexOf('androidVpnStartEpoch: androidVpnStartEpoch'),
        greaterThanOrEqualTo(setupResultIdx),
        reason: 'the exact Android terminal-session epoch must reach native background setup',
      );
      expect(attachedBranchIdx, isNonNegative);
      expect(attachedReturnIdx, isNonNegative);
      expect(startBlock, contains('if (background case BackgroundCoreAttached(:final status)) {'));
      expect(
        startBlock,
        contains('adopted existing background core; skipping fresh-start cleanup and duplicate start RPC'),
      );
      expect(portReleaseIdx, isNonNegative);
      expect(forcedStopIdx, isNonNegative);
      expect(bgStartIdx, isNonNegative);
      expect(attachedBranchIdx, lessThan(portReleaseIdx));
      expect(attachedReturnIdx, lessThan(portReleaseIdx));

      final attachedBranch = startBlock.substring(attachedBranchIdx, attachedReturnIdx);
      expect(attachedBranch, isNot(contains('await _waitForCoreLocalPortsRelease()')));
      expect(attachedBranch, isNot(contains('await stop(forcePlatformCleanup: PlatformUtils.isAndroid).run();')));
      expect(attachedBranch, isNot(contains('core.bgClient.start(')));
      expect(
        startBlock,
        isNot(contains('if (background != const CoreStatus.started())')),
        reason: 'old "attach only when not CoreStatus.started" gate is too narrow for race-safe attach',
      );

      expect(
        attachedBranch,
        isNot(contains('force-stopping previous core before retrying local ports')),
        reason: 'attach branch should not execute forced cleanup',
      );
    });

    test('fresh-start port probes are skipped on macOS and retained for other platforms', () {
      final source = File('lib/martencore/marten_core_service.dart').readAsStringSync();
      final startBlock = _extractFunctionBlock(source, 'TaskEither<ConnectionFailure, Unit> start(');
      expect(startBlock, isNotEmpty);

      const portReleaseGate = 'if (!Platform.isMacOS && !await _waitForCoreLocalPortsRelease())';
      const portReleaseRetryCondition = 'if (!await _waitForCoreLocalPortsRelease())';
      final portReleaseStart = startBlock.indexOf(portReleaseGate);
      final portReleaseRetry = startBlock.indexOf(portReleaseRetryCondition, portReleaseStart + portReleaseGate.length);
      final forcedStop = startBlock.indexOf('await stop(forcePlatformCleanup: PlatformUtils.isAndroid).run();');
      final bgStart = startBlock.indexOf('core.bgClient.start(');

      expect(portReleaseStart, isNonNegative);
      expect(startBlock, contains('if (!Platform.isMacOS && !await _waitForCoreLocalPortsRelease())'));
      expect(forcedStop, isNonNegative);
      expect(bgStart, isNonNegative);
      expect(portReleaseStart, lessThan(forcedStop));
      expect(portReleaseRetry, isNonNegative, reason: 'busy-port retry branch should remain for fresh starts');
      expect(forcedStop, lessThan(portReleaseRetry));
      expect(portReleaseRetry, lessThan(bgStart));
    });
  });

  group('stale background status work', () {
    test('background inactivity result cannot overwrite a newer started status', () {
      expect(
        shouldApplyBackgroundInactiveResult(
          requestRevision: 4,
          currentRevision: 5,
          nativeRecoveryInProgress: false,
          backgroundActive: false,
        ),
        isFalse,
      );
      expect(
        shouldApplyBackgroundInactiveResult(
          requestRevision: 5,
          currentRevision: 5,
          nativeRecoveryInProgress: true,
          backgroundActive: false,
        ),
        isFalse,
      );
      expect(
        shouldApplyBackgroundInactiveResult(
          requestRevision: 5,
          currentRevision: 5,
          nativeRecoveryInProgress: false,
          backgroundActive: true,
        ),
        isFalse,
      );
    });

    test('native recovery reattach snapshot applies only to its live started session', () {
      expect(
        shouldApplyNativeRecoverySnapshot(
          requestRevision: 4,
          currentRevision: 5,
          currentStatus: const CoreStatus.started(),
        ),
        isFalse,
      );
      expect(
        shouldApplyNativeRecoverySnapshot(
          requestRevision: 5,
          currentRevision: 5,
          currentStatus: const CoreStatus.stopping(),
        ),
        isFalse,
      );
      expect(
        shouldApplyNativeRecoverySnapshot(
          requestRevision: 5,
          currentRevision: 5,
          currentStatus: const CoreStatus.started(),
        ),
        isTrue,
      );
    });

    test('native recovery CAPTCHA bridge uses the capped cancellable exponential backoff', () {
      expect(nativeRecoveryLogBridgeRetryDelay(-1), const Duration(seconds: 2));
      expect(nativeRecoveryLogBridgeRetryDelay(0), const Duration(seconds: 2));
      expect(nativeRecoveryLogBridgeRetryDelay(1), const Duration(seconds: 4));
      expect(nativeRecoveryLogBridgeRetryDelay(2), const Duration(seconds: 8));
      expect(nativeRecoveryLogBridgeRetryDelay(3), const Duration(seconds: 16));
      expect(nativeRecoveryLogBridgeRetryDelay(4), const Duration(seconds: 32));
      expect(nativeRecoveryLogBridgeRetryDelay(5), const Duration(seconds: 60));
      expect(nativeRecoveryLogBridgeRetryDelay(99), const Duration(seconds: 60));
    });

    test(
      'native recovery maintains the background CAPTCHA log bridge by exact removal events before route verification',
      () {
        final source = File('lib/martencore/marten_core_service.dart').readAsStringSync();
        final apply = _extractFunctionBlock(source, 'void _applyPlatformServiceStatus(CoreStatus event)');
        final bridge = _extractFunctionBlock(
          source,
          'Future<void> _maintainNativeRecoveryLogBridge(int generation, Completer<void> stopSignal) async',
        );
        final stopBridge = _extractFunctionBlock(source, 'void _stopNativeRecoveryLogBridge()');
        final retryWait = _extractFunctionBlock(
          source,
          'Future<void> _waitForNativeRecoveryLogBridgeRetry(Duration delay)',
        );
        final logs = _extractFunctionBlock(source, 'Future<void> startListeningLogs(String key, CoreClient cc) async');

        expect(apply, isNotEmpty);
        expect(bridge, isNotEmpty);
        expect(stopBridge, isNotEmpty);
        expect(retryWait, isNotEmpty);
        expect(logs, isNotEmpty);

        final recoveryStart = apply.indexOf('if (startsNativePlatformRecovery(currentState, event))');
        final bridgeStart = apply.indexOf('_startNativeRecoveryLogBridge();');
        final recoveryCompleted = apply.indexOf(
          'final recoveryCompleted = recoveryInProgress && event is CoreStarted;',
        );
        expect(recoveryStart, isNonNegative);
        expect(bridgeStart, greaterThan(recoveryStart));
        expect(bridgeStart, lessThan(recoveryCompleted));

        expect(bridge, contains('while (_ownsNativeRecoveryLogBridge(generation))'));
        expect(
          bridge,
          contains('final logListenerKey = coreLogListenerKey(isAndroid: PlatformUtils.isAndroid, role: "bg")'),
        );
        expect(bridge, contains('if (subscriptions[logListenerKey] != null)'));
        expect(
          bridge,
          contains('await _subscriptionRegistry.waitUntilRemoved(logListenerKey, cancelSignal: stopSignal.future)'),
        );
        expect(bridge, contains('await startListeningLogs("bg", core.bgClient)'));
        expect(
          bridge,
          contains(
            'await _waitForNativeRecoveryLogBridgeRetry(nativeRecoveryLogBridgeRetryDelay(consecutiveFailures++))',
          ),
        );
        expect(bridge, isNot(contains('Future.delayed')));
        expect(bridge, isNot(contains('_nativeRecoveryLogBridgePollInterval')));
        expect(bridge, isNot(contains('Duration(milliseconds: 400)')));
        expect(bridge, isNot(contains('stopListenSingle("bg")')));

        expect(stopBridge, contains('_nativeRecoveryLogBridgeRetryTimer?.cancel();'));
        expect(stopBridge, contains('if (retryWaiter != null && !retryWaiter.isCompleted) retryWaiter.complete();'));
        expect(retryWait, contains('final timer = Timer(delay, () {'));

        expect(apply, contains('_stopNativeRecoveryLogBridge();'));
        expect(apply.lastIndexOf('_stopNativeRecoveryLogBridge();'), greaterThan(recoveryCompleted));
        expect(logs, contains("event.message.contains('MARTEN_TURNCOAT_CAPTCHA')"));
        expect(
          logs,
          contains('if (!isCaptchaControlEvent && !_coreLogDeduplicator.shouldAccept(event)) return event;'),
        );
      },
    );
  });

  group('core log hot-path retention and snapshots', () {
    test('bounded snapshot retains only the newest requested entries and is immutable', () {
      final source = List<int>.generate(1005, (index) => index);

      final defaultSnapshot = boundedCoreLogSnapshot(source);
      final customSnapshot = boundedCoreLogSnapshot(source, limit: 3);

      expect(defaultSnapshot, hasLength(1000));
      expect(defaultSnapshot.first, 5);
      expect(defaultSnapshot.last, 1004);
      expect(customSnapshot, <int>[1002, 1003, 1004]);
      expect(() => defaultSnapshot.add(1005), throwsUnsupportedError);
      expect(() => customSnapshot[0] = 0, throwsUnsupportedError);
      expect(source, hasLength(1005), reason: 'taking a UI snapshot must not mutate the rolling buffer');
    });

    test('retention sweep runs initially and no more often than once per minute', () {
      final startedAt = DateTime.utc(2026, 9, 7, 12);

      expect(shouldSweepCoreLogRetention(lastSweepAt: null, now: startedAt), isTrue);
      expect(
        shouldSweepCoreLogRetention(lastSweepAt: startedAt, now: startedAt.add(const Duration(seconds: 59))),
        isFalse,
      );
      expect(
        shouldSweepCoreLogRetention(lastSweepAt: startedAt, now: startedAt.add(const Duration(minutes: 1))),
        isTrue,
      );
    });

    test('log listener emits immutable singleton deltas and avoids release debug/info line splitting', () {
      final source = File('lib/martencore/marten_core_service.dart').readAsStringSync();
      final listener = _extractFunctionBlock(
        source,
        'Future<void> startListeningLogs(String key, CoreClient cc) async',
      );

      expect(listener, isNotEmpty);
      expect(listener, contains('runtimeLogController.add(List<LogMessage>.unmodifiable([event]))'));
      expect(listener, contains('logController.add(List<LogMessage>.unmodifiable([safeEvent]))'));
      expect(listener, isNot(contains('List.unmodifiable(runtimeLogBuffer)')));
      expect(listener, isNot(contains('List.unmodifiable(logBuffer)')));
      expect(listener, isNot(contains('List<LogMessage>.unmodifiable(runtimeLogBuffer)')));
      expect(listener, isNot(contains('List<LogMessage>.unmodifiable(logBuffer)')));

      final diagnosticLevel = listener.indexOf('final diagnosticLevel = getLogLevel(event.level);');
      final releaseFilter = listener.indexOf(
        'shouldForwardCoreLogToDiagnosticPrinters(diagnosticLevel, debugBuild: kDebugMode)',
      );
      final split = listener.indexOf("safeEvent.message.split('\\n')");
      expect(diagnosticLevel, isNonNegative);
      expect(releaseFilter, greaterThan(diagnosticLevel));
      expect(
        split,
        greaterThan(releaseFilter),
        reason: 'release DEBUG/INFO logs must be rejected before line splitting',
      );
    });

    test('log watcher throttles incremental signals before producing a bounded snapshot', () {
      final source = File('lib/martencore/marten_core_service.dart').readAsStringSync();
      final watcher = _extractFunctionBlock(source, 'Stream<List<LogMessage>> watchLogs(String path) async*');

      expect(watcher, isNotEmpty);
      final stream = watcher.indexOf('logController.stream');
      final throttle = watcher.indexOf('.throttleTime(_logUiSnapshotInterval, leading: false, trailing: true)', stream);
      final snapshot = watcher.indexOf('.map((_) => boundedCoreLogSnapshot(logBuffer))');
      expect(stream, isNonNegative);
      expect(throttle, greaterThan(stream));
      expect(snapshot, greaterThan(throttle));
    });
  });
}
