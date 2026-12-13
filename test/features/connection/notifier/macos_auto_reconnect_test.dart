import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:marten/features/connection/model/connection_failure.dart';
import 'package:marten/features/connection/model/connection_status.dart';
import 'package:marten/features/connection/notifier/connection_notifier.dart';
import 'package:marten/martencore/core_operation_cancellation.dart';

String _extractBlock(String source, String marker) {
  final markerIndex = source.indexOf(marker);
  if (markerIndex < 0) return '';

  final open = source.indexOf('{', markerIndex + marker.length - 1);
  if (open < 0) return '';

  var depth = 0;
  for (var index = open; index < source.length; index++) {
    if (source[index] == '{') depth++;
    if (source[index] == '}') {
      depth--;
      if (depth == 0) return source.substring(open + 1, index);
    }
  }
  return '';
}

String _readNotifier() => File('lib/features/connection/notifier/connection_notifier.dart').readAsStringSync();

void main() {
  group('desktop automatic connection recovery', () {
    const startupFailure = ConnectionFailure.unexpected('selected route failed startup connectivity check');

    test('classifies retryable desktop failures without an attempt limit', () {
      expect(isRetryableDesktopConnectionFailure(startupFailure), isTrue);
      expect(isRetryableDesktopConnectionFailure(const ConnectionFailure.backgroundCoreNotAvailable()), isTrue);
      expect(
        isRetryableDesktopConnectionFailure(null),
        isTrue,
        reason: 'a missing failure is still eligible for watchdog recovery',
      );

      final terminalFailures = [
        const ConnectionFailure.unexpected(coreOperationCancelledMessage),
        const ConnectionFailure.invalidConfig(),
        const ConnectionFailure.invalidConfigOption(),
        const ConnectionFailure.missingVpnPermission(),
        const ConnectionFailure.missingPrivilege(),
        const ConnectionFailure.unexpected(MacosVpnComponentUnavailable('missing helper')),
      ];
      for (final failure in terminalFailures) {
        expect(
          isRetryableDesktopConnectionFailure(failure),
          isFalse,
          reason: '$failure is terminal for the first desktop startup attempt',
        );
      }
    });

    test('retains the iOS 0, 5, 10, 20, 30, and 60 second backoff', () {
      const expected = [
        Duration.zero,
        Duration(seconds: 5),
        Duration(seconds: 10),
        Duration(seconds: 20),
        Duration(seconds: 30),
        Duration(minutes: 1),
      ];

      for (var attempt = 0; attempt < expected.length; attempt++) {
        expect(autoReconnectDelayForAttempt(attempt, isAndroid: false), expected[attempt]);
      }
      expect(autoReconnectDelayForAttempt(6, isAndroid: false), expected.last);
      expect(autoReconnectDelayForAttempt(99, isAndroid: false), expected.last);
    });

    test('uses a fixed one-second delay for every desktop retry attempt', () {
      for (final attempt in [0, 1, 10, 99, 1_000, 1_000_000]) {
        expect(
          autoReconnectDelayForAttempt(attempt, isAndroid: false, isDesktop: true),
          const Duration(seconds: 1),
          reason: 'desktop retry $attempt must keep the fixed delay',
        );
      }
    });

    test('resumes macOS automatic recovery only when every recovery gate allows it', () {
      bool shouldResume({
        bool pending = true,
        bool networkUsable = true,
        bool cleanupPending = false,
        bool startedByUser = true,
        bool manualDisconnectRequested = false,
      }) => shouldResumeMacosAutomaticConnection(
        pending: pending,
        networkUsable: networkUsable,
        cleanupPending: cleanupPending,
        startedByUser: startedByUser,
        manualDisconnectRequested: manualDisconnectRequested,
      );

      expect(shouldResume(), isTrue);
      expect(shouldResume(pending: false), isFalse, reason: 'recovery must still be pending');
      expect(shouldResume(networkUsable: false), isFalse, reason: 'the macOS route must be usable');
      expect(shouldResume(cleanupPending: true), isFalse, reason: 'failed-start cleanup must finish first');
      expect(shouldResume(startedByUser: false), isFalse, reason: 'the connection intent must remain accepted');
      expect(shouldResume(manualDisconnectRequested: true), isFalse, reason: 'manual Stop is terminal');
    });

    test('a failed desktop attempt can retry, then a verified success is shown as Connected', () {
      expect(isRetryableDesktopConnectionFailure(startupFailure), isTrue);
      expect(
        visibleStatusDuringAutoReconnect(
          const Disconnected(startupFailure),
          autoReconnectActive: true,
          startedByUser: true,
          manualDisconnectRequested: false,
        ),
        const Connecting(),
        reason: 'a desktop status event during an accepted retry must not look terminal',
      );
      expect(
        shouldContinueAutoReconnectAfterAttempt(
          const Connected(),
          startedByUser: true,
          manualDisconnectRequested: false,
        ),
        isFalse,
      );
      expect(
        visibleStatusDuringAutoReconnect(
          const Connected(),
          autoReconnectActive: true,
          startedByUser: true,
          manualDisconnectRequested: false,
        ),
        const Connected(),
      );

      final source = _readNotifier();
      final connectedTransition = _extractBlock(source, 'void _handleAutoReconnectTransition(');
      expect(connectedTransition, contains('if (nextStatus is Connected)'));
      expect(connectedTransition, contains('_resetAutoReconnect();'));
    });

    test('first manual desktop failure retries the exact prepared route', () {
      final source = _readNotifier();
      final connectStart = source.indexOf('Future<bool> _connectThrottled({');
      final connectEnd = source.indexOf('Future<void> _presentConnectionFailure(', connectStart);
      expect(connectStart, isNonNegative);
      expect(connectEnd, greaterThan(connectStart));
      final connect = source.substring(connectStart, connectEnd);
      final normalizedConnect = connect.replaceAll(RegExp(r'\s+'), ' ');

      expect(connect, contains('final exactDesktop = usesWindowsVpnLifecycle || Platform.isMacOS;'));
      expect(normalizedConnect, contains('onPreparedDesktopRoute: silent || !exactDesktop ? null : (route) {'));
      expect(connect, contains('_pendingDesktopConnect = (route: route, atStartup: desktopStartupRoute != null);'));

      final retryDecisionStart = connect.indexOf('final retryInitialDesktopConnect =');
      final terminalHandlingStart = connect.indexOf(
        'if (Platform.isMacOS || usesWindowsVpnLifecycle) _cancelAutoReconnect();',
        retryDecisionStart,
      );
      expect(retryDecisionStart, isNonNegative);
      expect(terminalHandlingStart, greaterThan(retryDecisionStart));
      final retryDecision = connect.substring(retryDecisionStart, terminalHandlingStart);
      expect(retryDecision, contains('_pendingDesktopConnect != null && isRetryableDesktopConnectionFailure(err)'));
      expect(retryDecision, contains('retryInitialDesktopConnect || retryMacosRecovery || retryWindowsRecovery'));
      expect(retryDecision, contains('if (!silent) {\n              _scheduleAutoReconnect();'));
      expect(retryDecision, isNot(contains('startedByUserNotifier.update(false)')));
      final schedule = _extractBlock(source, 'void _scheduleAutoReconnect()');
      expect(schedule, contains('final visible = usesWindowsVpnLifecycle'));
      expect(schedule, contains('? const Connecting()'));

      final reconnectStart = source.indexOf('Future<void> _runAutoReconnect() async {');
      final reconnectEnd = source.indexOf('void _resetAutoReconnect()', reconnectStart);
      expect(reconnectStart, isNonNegative);
      expect(reconnectEnd, greaterThan(reconnectStart));
      final reconnect = source.substring(reconnectStart, reconnectEnd);
      final pendingRoute = reconnect.indexOf('final pending = _pendingDesktopConnect;');
      final exactRouteSelection = reconnect.indexOf('pending?.route ?? _readVerifiedDesktopRoute()', pendingRoute);
      expect(pendingRoute, isNonNegative);
      expect(
        exactRouteSelection,
        greaterThan(pendingRoute),
        reason: 'the first manual retry uses its prepared route before any previously verified route',
      );
      expect(reconnect, contains('desktopStartupRoute: pending?.atStartup == true ? recoveryRoute : null,'));

      final buildStart = source.indexOf('Stream<ConnectionStatus> build() async* {');
      final buildEnd = source.indexOf('\n  ConnectionRepository get _connectionRepo', buildStart);
      expect(buildStart, isNonNegative);
      expect(buildEnd, greaterThan(buildStart));
      final build = source.substring(buildStart, buildEnd);
      expect(
        build,
        contains('.map(_visibleConnectionStatus).doOnData((event) {'),
        reason: 'the recovery mask must run before desktop status handling can clear accepted intent',
      );
    });

    test('failed native Disconnected statuses do not erase macOS accepted intent', () {
      final source = _readNotifier();
      final buildStart = source.indexOf('Stream<ConnectionStatus> build() async* {');
      final buildEnd = source.indexOf('\n  ConnectionRepository get _connectionRepo', buildStart);
      expect(buildStart, isNonNegative);
      expect(buildEnd, greaterThan(buildStart));
      final build = source.substring(buildStart, buildEnd);
      final statusListener = _extractBlock(build, '.doOnData((event) {');
      final clearIntent = statusListener.indexOf('startedByUser.notifier).update(false)');
      expect(clearIntent, isNonNegative);
      final disconnectGuardStart = statusListener.lastIndexOf('if (event case Disconnected', clearIntent);
      expect(disconnectGuardStart, isNonNegative);
      expect(
        statusListener.substring(disconnectGuardStart, clearIntent),
        contains('!Platform.isMacOS'),
        reason: 'macOS recovery owns whether a failed native status clears accepted intent',
      );
    });

    test('manual Stop cancels any pending automatic retry', () {
      final source = _readNotifier();
      final markManualStop = _extractBlock(source, 'void _markManualDisconnect()');
      final cancelRetry = _extractBlock(source, 'void _cancelAutoReconnect()');

      expect(markManualStop, contains('_cancelAutoReconnect();'));
      expect(cancelRetry, contains('_autoReconnectTimer?.cancel();'));
      expect(cancelRetry, contains('_autoReconnectPending = false;'));
      expect(cancelRetry, contains('_pendingDesktopConnect = null;'));
    });

    test('macOS network and cleanup events preserve accepted recovery intent', () {
      final source = _readNotifier();
      final networkAvailability = _extractBlock(source, 'void _handleMacosNetworkAvailability(');
      final listener = _extractBlock(source, 'void _listenForMacosRecovery()');
      final signalRecovery = _extractBlock(source, 'void _signalMacosRecovery()');
      final parkRecovery = _extractBlock(source, 'void _parkMacosRecovery(');
      final resumeRecovery = _extractBlock(source, 'void _resumeMacosRecovery(');
      final runRecovery = _extractBlock(source, 'Future<void> _runAutoReconnect() async');

      expect(networkAvailability, isNotEmpty);
      expect(networkAvailability, contains('_macosNetworkUsable = usable;'));
      expect(
        networkAvailability,
        contains('_manualDisconnectRequested || !ref.read(Preferences.startedByUser)'),
        reason: 'a network event must keep recovery subordinate to the accepted user intent',
      );
      expect(networkAvailability, contains('_parkMacosRecovery();'));
      expect(networkAvailability, contains('_macosPathRecheckPending || (connected && (!usable || previous != null))'));
      expect(networkAvailability, contains('_stopRouteWatchdog();'));
      expect(networkAvailability, contains('_signalMacosRecovery();'));
      expect(parkRecovery, contains('_autoReconnectTimer?.cancel();'));
      expect(parkRecovery, contains('_macosRecoveryWaiting = true;'));
      expect(parkRecovery, isNot(contains('startedByUserNotifier.update(false)')));
      expect(listener, contains('macosCleanupCompleted.listen((_) {'));
      expect(listener, contains('_signalMacosRecovery();'));
      expect(runRecovery, contains('final macosRecovery = Platform.isMacOS;'));
      expect(
        runRecovery,
        contains('if (macosRecovery && (_macosNetworkUsable == false || _macosCleanupPending))'),
        reason: 'macOS must remain parked while networking is unavailable or cleanup is still in flight',
      );
      expect(signalRecovery, contains('_manualDisconnectRequested || !ref.read(Preferences.startedByUser)'));
      expect(signalRecovery, contains('_macosRecoverySignalled = true;'));
      expect(signalRecovery, contains('_resumeMacosRecovery();'));
      expect(resumeRecovery, contains('shouldResumeMacosAutomaticConnection('));
      final signalGate = resumeRecovery.indexOf('_macosRecoverySignalled');
      final singleStartGate = resumeRecovery.indexOf('_singleStart.isRunning');
      final consumeSignal = resumeRecovery.indexOf('_macosRecoverySignalled = false;');
      expect(signalGate, isNonNegative);
      expect(resumeRecovery, contains('_autoReconnectRunning'));
      expect(singleStartGate, greaterThan(signalGate));
      expect(consumeSignal, greaterThan(singleStartGate));
      expect(resumeRecovery, contains('cleanupPending: _macosCleanupPending,'));
      expect(resumeRecovery, contains('startedByUser: ref.read(Preferences.startedByUser),'));
    });

    test('path or wake invalidates native proof and both watchdog paths reject stale results', () {
      final networkSource = File('macos/Runner/MartenNetworkDiagnostics.swift').readAsStringSync();
      final bridgeSource = File('macos/Runner/MartenTunBridge.swift').readAsStringSync();
      final notifierSource = _readNotifier();

      final sleep = _extractBlock(networkSource, 'NSWorkspace.willSleepNotification');
      final wake = _extractBlock(networkSource, 'NSWorkspace.didWakeNotification');
      final pathPublication = _extractBlock(networkSource, 'func publishAvailability(_ available: Bool)');
      expect(sleep, contains('MartenTunBridge.shared.invalidateRouteProof()'));
      expect(wake, contains('MartenTunBridge.shared.invalidateRouteProof()'));
      expect(pathPublication, contains('MartenTunBridge.shared.invalidateRouteProof()'));

      final verify = _extractBlock(bridgeSource, 'func verify(result: @escaping FlutterResult)');
      expect(verify, contains('self.proof === proof'));
      expect(verify, contains('self.leases[token] == lease'));

      final desktopRecovery = _extractBlock(notifierSource, 'Future<void> _runDesktopRouteRecoveryCheck(');
      final desktopCurrentStart = desktopRecovery.indexOf('bool isCurrent() =>');
      final desktopCurrentEnd = desktopRecovery.indexOf('_routeWatchdogRunning = true;', desktopCurrentStart);
      final desktopCurrent = desktopRecovery.substring(desktopCurrentStart, desktopCurrentEnd);
      final recoveryResult = desktopRecovery.indexOf('final result = await recoverDesktopRouteOnce(');
      final recoveryCurrentGuard = desktopRecovery.indexOf('if (!isCurrent()) return;', recoveryResult);
      final recoveryResultHandling = desktopRecovery.indexOf('switch (result)', recoveryCurrentGuard);

      expect(desktopRecovery, contains('final revision = _routeWatchdogRevision;'));
      expect(desktopCurrent, contains('_desktopRouteRecoveryGeneration == generation'));
      expect(desktopCurrent, contains('revision == _routeWatchdogRevision'));
      expect(desktopCurrent, contains('intent == _connectIntentGeneration'));
      expect(desktopCurrent, contains('abortToken == _abortToken'));
      expect(desktopCurrent, contains('_shouldRunRouteWatchdog'));
      expect(desktopRecovery, contains('isCurrent: isCurrent,'));
      expect(recoveryResult, isNonNegative);
      expect(recoveryCurrentGuard, greaterThan(recoveryResult));
      expect(
        recoveryResultHandling,
        greaterThan(recoveryCurrentGuard),
        reason:
            'the in-place route proof must recheck its exact generation and watchdog status before applying its result',
      );

      final routeWatchdog = _extractBlock(notifierSource, 'Future<void> _runRouteWatchdogCheck() async');
      final stopRouteWatchdog = _extractBlock(notifierSource, 'void _stopRouteWatchdog()');
      final manualStop = _extractBlock(notifierSource, 'void _markManualDisconnect()');
      final wasSuperseded = _extractBlock(routeWatchdog, 'bool wasSuperseded()');
      final verification = routeWatchdog.indexOf('final result = await operation.run();');
      final staleResult = routeWatchdog.indexOf('wasSuperseded()) return;', verification);
      final failureHandling = routeWatchdog.indexOf('if (!_shouldManageRouteWatchdogFailure) return;', staleResult);
      final resultHandling = routeWatchdog.indexOf('await result.match(', failureHandling);
      final currentRevisionCheck = wasSuperseded.indexOf(
        'if (watchdogRevision == _routeWatchdogRevision) return false;',
      );
      final wakeRecheck = wasSuperseded.indexOf(
        '_scheduleRouteWatchdogCheck(Duration.zero, requireFreshRoute: true);',
        currentRevisionCheck,
      );
      final supersededReturn = wasSuperseded.indexOf('return true;', wakeRecheck);

      expect(stopRouteWatchdog, contains('_routeWatchdogRevision++;'));
      expect(stopRouteWatchdog, contains('_desktopRouteRecoveryGeneration = null;'));
      expect(manualStop.indexOf('_manualDisconnectRequested = true;'), isNonNegative);
      expect(
        manualStop.indexOf('_stopRouteWatchdog()'),
        greaterThan(manualStop.indexOf('_manualDisconnectRequested = true;')),
      );
      expect(currentRevisionCheck, isNonNegative);
      expect(wakeRecheck, greaterThan(currentRevisionCheck));
      expect(supersededReturn, greaterThan(wakeRecheck));
      expect(verification, isNonNegative);
      expect(staleResult, greaterThan(verification));
      expect(failureHandling, greaterThan(staleResult));
      expect(
        resultHandling,
        greaterThan(failureHandling),
        reason:
            'the ordinary route proof must pass both its revision and connection-intent guards before applying its result',
      );
    });
  });
}
