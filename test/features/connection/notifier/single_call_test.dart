import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:marten/features/connection/model/connection_failure.dart';
import 'package:marten/features/connection/model/connection_status.dart';
import 'package:marten/features/connection/notifier/connection_notifier.dart';

String _extractFunctionBlock(String source, String signature) {
  final marker = source.indexOf(signature);
  if (marker < 0) return '';

  int? open;
  final lineEnd = source.indexOf('\n', marker);
  final signatureTail = lineEnd < 0 ? source.substring(marker) : source.substring(marker, lineEnd);
  final asyncSignature = RegExp(r'\)\s*async\*?\s*\{').firstMatch(signatureTail);
  if (asyncSignature != null) {
    open = marker + asyncSignature.start + asyncSignature.group(0)!.lastIndexOf('{');
  }

  var parenDepth = 0;
  if (open == null) {
    for (var index = marker; index < source.length; index++) {
      final char = source[index];
      if (char == '(') parenDepth++;
      if (char == ')') parenDepth--;
      if (char == '{' && parenDepth == 0) {
        open = index;
        break;
      }
      if (parenDepth < 0) parenDepth = 0;
    }
  }

  open ??= source.indexOf('{', marker);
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

int _countOccurrences(String source, String needle) {
  var count = 0;
  var start = 0;
  while (true) {
    final index = source.indexOf(needle, start);
    if (index < 0) return count;
    count++;
    start = index + needle.length;
  }
}

void main() {
  test('native satisfied-connect wire result distinguishes authoritative outcomes and legacy booleans', () {
    expect(nativeSatisfiedConnectResolutionFromPlatform('satisfied'), NativeSatisfiedConnectResolution.satisfied);
    expect(
      nativeSatisfiedConnectResolutionFromPlatform('connect_required'),
      NativeSatisfiedConnectResolution.connectRequired,
    );
    expect(nativeSatisfiedConnectResolutionFromPlatform('cancelled'), NativeSatisfiedConnectResolution.cancelled);
    expect(nativeSatisfiedConnectResolutionFromPlatform(true), NativeSatisfiedConnectResolution.satisfied);
    expect(nativeSatisfiedConnectResolutionFromPlatform(false), NativeSatisfiedConnectResolution.cancelled);
    expect(nativeSatisfiedConnectResolutionFromPlatform(null), NativeSatisfiedConnectResolution.transportFailure);
    expect(
      nativeSatisfiedConnectResolutionFromPlatform('unexpected'),
      NativeSatisfiedConnectResolution.transportFailure,
    );
    expect(nativeSatisfiedConnectResolutionFromPlatform(17), NativeSatisfiedConnectResolution.transportFailure);
  });

  test('post-release input settle keeps Connect semantically unavailable for 750ms', () {
    expect(manualDisconnectInputSettleDelay, const Duration(milliseconds: 750));

    final settlingStatus = visibleStatusDuringManualButtonDisconnect(const Disconnected(), disconnectInProgress: true);
    expect(settlingStatus, const Disconnecting());
    final capturedDuringSettle = manualConnectionCommandForStatus(settlingStatus);
    expect(capturedDuringSettle, ManualConnectionCommand.disconnect);
    expect(canExecuteManualConnectionCommand(capturedDuringSettle, settlingStatus), isFalse);

    final releasedStatus = visibleStatusDuringManualButtonDisconnect(const Disconnected(), disconnectInProgress: false);
    expect(releasedStatus, const Disconnected());
    expect(canExecuteManualConnectionCommand(manualConnectionCommandForStatus(releasedStatus), releasedStatus), isTrue);
  });

  test('stop while connecting is presented as abort and routes through abort cleanup', () {
    expect(manualConnectionCommandForStatus(const Connecting()), ManualConnectionCommand.abort);
    expect(canExecuteManualConnectionCommand(ManualConnectionCommand.disconnect, const Connecting()), isTrue);
    expect(canExecuteManualConnectionCommand(ManualConnectionCommand.abort, const Connecting()), isTrue);

    final source = File('lib/features/connection/notifier/connection_notifier.dart').readAsStringSync();
    final stopFromManual = _extractFunctionBlock(
      source,
      'Future<void> _stopFromManualCommand(ConnectionStatus? currentStatus) async {',
    );
    expect(stopFromManual, isNotEmpty);
    expect(stopFromManual, contains('case Connecting():'));
    expect(stopFromManual, contains('await _abortConnectionImmediately();'));
  });

  test('Android cold-attach avoids startup verification from raw build stream', () {
    final source = File('lib/features/connection/notifier/connection_notifier.dart').readAsStringSync();
    final build = _extractFunctionBlock(source, 'Stream<ConnectionStatus> build() async* {');
    final listenSelf = _extractFunctionBlock(source, 'listenSelf((previous, next) async {');
    final startupVerification = _extractFunctionBlock(
      source,
      'void _handleStartupRouteVerification(ConnectionStatus? nextStatus) {',
    );

    expect(build, isNotEmpty);
    expect(listenSelf, isNotEmpty);
    expect(startupVerification, isNotEmpty);

    final statusStream = build.indexOf('yield* _connectionRepo');
    final doOnData = build.indexOf('.doOnData((event) {', statusStream);
    final deduplication = build.indexOf('.distinct()', doOnData);

    expect(statusStream, isNonNegative);
    expect(doOnData, greaterThan(statusStream));
    expect(deduplication, greaterThan(doOnData));
    expect(
      build.substring(doOnData, deduplication),
      isNot(contains('_handleStartupRouteVerification')),
      reason: 'startup verification must stay on notifier-state transitions, not raw build events',
    );

    expect(startupVerification, contains('if (nextStatus is! Connecting) {'));
    expect(listenSelf, contains('_handleStartupRouteVerification(nextStatus);'));

    final routeVerificationInListenSelf = listenSelf.indexOf('_handleStartupRouteVerification(nextStatus);');
    expect(routeVerificationInListenSelf, isNonNegative);
    expect(deduplication, greaterThan(doOnData), reason: 'stream remains distinct() after doOnData');
  });

  test(
    'normal disconnect and abort publish terminal Disconnected after authoritative stop despite delayed stream status',
    () {
      final source = File('lib/features/connection/notifier/connection_notifier.dart').readAsStringSync();
      final normalDisconnect = _extractFunctionBlock(source, 'Future<void> _disconnectFromManualCommand() async {');
      final abortCleanup = _extractFunctionBlock(source, 'Future<void> _disconnectAfterAbort(int token) async {');
      final visibleStream = _extractFunctionBlock(
        source,
        'ConnectionStatus _visibleConnectionStatus(ConnectionStatus event) {',
      );

      expect(normalDisconnect, isNotEmpty);
      expect(abortCleanup, isNotEmpty);
      expect(visibleStream, isNotEmpty);

      final settleInput = _extractFunctionBlock(source, 'Future<void> _settleManualDisconnectInput() async {');
      final normalSettle = normalDisconnect.indexOf('await _settleManualDisconnectInput();');
      final normalReleased = normalDisconnect.indexOf('manual disconnect fully released; reconnect is available');
      final terminalDisconnected = settleInput.indexOf('state = const AsyncData(Disconnected());');
      expect(settleInput, isNotEmpty);
      expect(terminalDisconnected, isNonNegative);
      expect(normalSettle, isNonNegative);
      expect(normalReleased, greaterThan(normalSettle));

      final abortLeaseRelease = abortCleanup.indexOf('_manualButtonDisconnectInProgress = false;');
      final abortSettle = abortCleanup.indexOf('await _settleManualDisconnectInput();');
      final abortReleased = abortCleanup.indexOf('aborted connection cleanup fully released; reconnect is available');
      expect(abortLeaseRelease, isNonNegative);
      expect(abortSettle, greaterThan(abortLeaseRelease));
      expect(abortReleased, greaterThan(abortSettle));

      expect(
        visibleStream,
        contains('disconnectInProgress: _manualButtonDisconnectInProgress || _manualDisconnectInputSettling'),
      );
    },
  );

  test('a captured disconnect intent cannot become a connect after terminal stop', () {
    final capturedCommand = manualConnectionCommandForStatus(const Connected());

    expect(capturedCommand, ManualConnectionCommand.disconnect);
    expect(canExecuteManualConnectionCommand(capturedCommand, const Connected()), isTrue);
    expect(
      canExecuteManualConnectionCommand(capturedCommand, const Disconnected()),
      isFalse,
      reason: 'a late disconnect tap must be ignored after STOPPED, never reinterpreted as Connect',
    );
    expect(
      manualConnectionCommandForStatus(const Disconnected()),
      ManualConnectionCommand.connect,
      reason: 'only a fresh tap rendered while idle may request a new connection',
    );
  });

  test(
    'manual connection command mapping preserves the rendered intent and every active-state tap is a stop intent',
    () {
      expect(manualConnectionCommandForStatus(const Disconnected()), ManualConnectionCommand.connect);
      expect(manualConnectionCommandForStatus(const Connected()), ManualConnectionCommand.disconnect);
      expect(manualConnectionCommandForStatus(const Connecting()), ManualConnectionCommand.abort);
      expect(manualConnectionCommandForStatus(const Disconnecting()), ManualConnectionCommand.disconnect);

      expect(canExecuteManualConnectionCommand(ManualConnectionCommand.connect, const Connected()), isFalse);
      expect(canExecuteManualConnectionCommand(ManualConnectionCommand.disconnect, const Disconnecting()), isFalse);
      expect(canExecuteManualConnectionCommand(ManualConnectionCommand.abort, const Disconnected()), isFalse);

      for (final status in const <ConnectionStatus>[Connecting(), Connected()]) {
        expect(
          canExecuteManualConnectionCommand(ManualConnectionCommand.disconnect, status),
          isTrue,
          reason: 'a captured disconnect tap must remain a stop while Connecting and Connected race',
        );
        expect(
          canExecuteManualConnectionCommand(ManualConnectionCommand.abort, status),
          isTrue,
          reason: 'a captured abort tap must remain a stop while Connecting and Connected race',
        );
      }
    },
  );

  test('abort reads the current retained status so a Connecting-to-Connected race still stops', () {
    final source = File('lib/features/connection/notifier/connection_notifier.dart').readAsStringSync();
    final abort = _extractFunctionBlock(source, 'Future<void> abortConnection() async {');

    expect(abort, isNotEmpty);
    expect(abort, contains('final currentStatus = state.valueOrNull;'));
    expect(abort, contains('if (currentStatus is! Connected && currentStatus is! Connecting) {'));
    expect(
      abort,
      contains(
        'if (windowsVpnProtection.requiresProxy || macosVpnProtection.canDisableProtection) {\n'
        '        await disconnectDesktopProtection();\n'
        '      }',
      ),
    );
    expect(abort, contains('return;'));
    expect(abort, contains('await _stopFromManualCommand(currentStatus);'));
    expect(abort, isNot(contains('if (state case AsyncData')));
  });

  test('manual haptic feedback is dispatched without delaying lifecycle commands', () {
    final source = File('lib/features/connection/notifier/connection_notifier.dart').readAsStringSync();
    final commandStart = source.indexOf('Future<void> executeManualCommand(');
    final commandEnd = source.indexOf('\n  Future<void> _stopFromManualCommand', commandStart);
    final commandBlock = commandStart < 0 || commandEnd < 0 ? '' : source.substring(commandStart, commandEnd);
    final hapticBlock = _extractFunctionBlock(source, 'void _sendManualHaptic(Future<void> feedback) {');

    expect(commandBlock, isNotEmpty);
    expect(hapticBlock, isNotEmpty);
    expect(commandBlock, contains('ManualConnectionCommand command, {'));
    expect(commandBlock, isNot(contains('await haptic.')));
    final connectHaptic = commandBlock.indexOf('_sendManualHaptic(haptic.lightImpact())');
    final connect = commandBlock.indexOf('await _connect(');
    final firstStopHaptic = commandBlock.indexOf('_sendManualHaptic(haptic.mediumImpact())');
    final firstStop = commandBlock.indexOf('await _stopFromManualCommand(currentStatus);');
    final lastStopHaptic = commandBlock.lastIndexOf('_sendManualHaptic(haptic.mediumImpact())');
    final lastStop = commandBlock.lastIndexOf('await _stopFromManualCommand(currentStatus);');
    expect(connectHaptic, isNonNegative);
    expect(connect, isNonNegative);
    expect(firstStopHaptic, isNonNegative);
    expect(firstStop, isNonNegative);
    expect(connectHaptic, lessThan(connect));
    expect(firstStopHaptic, lessThan(firstStop));
    expect(lastStopHaptic, lessThan(lastStop));
    expect(hapticBlock, contains('unawaited('));
    expect(hapticBlock, contains('feedback.catchError'));
  });

  test('manual connect is not queued behind an occupied lifecycle gate', () async {
    final gate = SingleCall();
    final releaseRunningOperation = Completer<void>();
    final operationStarted = Completer<void>();
    addTearDown(() async {
      if (!releaseRunningOperation.isCompleted) releaseRunningOperation.complete();
      await gate.waitForCurrent();
    });
    var admittedOperations = 0;

    final runningOperation = gate.run(() async {
      admittedOperations++;
      operationStarted.complete();
      await releaseRunningOperation.future;
    }, onIgnored: () {});
    await operationStarted.future;

    final command = manualConnectionCommandForStatus(const Disconnected());
    expect(command, ManualConnectionCommand.connect);
    final lateConnect = await gate.run(() async {
      admittedOperations++;
    }, onIgnored: () {});

    expect(lateConnect, isFalse);
    expect(admittedOperations, 1, reason: 'the intent must not survive as queued work');
    releaseRunningOperation.complete();
    expect(await runningOperation, isTrue);
  });

  test('notifier admits manual connect inside the gate and does not request queued execution', () {
    final source = File('lib/features/connection/notifier/connection_notifier.dart').readAsStringSync();
    final connectStart = source.indexOf('Future<bool> _connect({');
    final connectEnd = source.indexOf('Future<bool> _connectThrottled', connectStart);
    final connectBlock = connectStart < 0 || connectEnd < 0 ? '' : source.substring(connectStart, connectEnd);
    final commandStart = source.indexOf('Future<void> executeManualCommand(');
    final commandEnd = source.indexOf('\n  Future<void> _stopFromManualCommand', commandStart);
    final commandBlock = commandStart < 0 || commandEnd < 0 ? '' : source.substring(commandStart, commandEnd);

    expect(connectBlock, isNotEmpty);
    expect(commandBlock, isNotEmpty);
    expect(connectBlock, contains('final lifecycleCompleted = await _singleStart.run('));
    expect(connectBlock, contains('return lifecycleCompleted;'));
    expect(connectBlock, contains('bool queueAfterCurrentOperation = false'));
    expect(connectBlock, contains('waitForCurrent: queueAfterCurrentOperation'));
    expect(connectBlock, contains('supersedeQueued: queueAfterCurrentOperation'));
    expect(
      connectBlock.indexOf('() async {'),
      lessThan(connectBlock.indexOf('state = const AsyncData(Connecting());')),
    );
    expect(commandBlock, contains('bool queueConnectAfterCurrentOperation = false'));
    expect(commandBlock, contains('canExecuteManualConnectionCommand(command, currentStatus)'));
    expect(commandBlock, contains(r'stale manual $command ignored'));
  });

  test('a completed startup failure releases the lifecycle gate before its dialog and never leaves an async error', () {
    final source = File('lib/features/connection/notifier/connection_notifier.dart').readAsStringSync();
    final connectStart = source.indexOf('Future<bool> _connect({');
    final throttledStart = source.indexOf('Future<bool> _connectThrottled({');
    final connect = connectStart < 0 || throttledStart < 0 ? '' : source.substring(connectStart, throttledStart);
    final throttled = _extractFunctionBlock(source, 'Future<bool> _connectThrottled({');

    expect(connectStart, isNonNegative);
    expect(throttledStart, isNonNegative);
    expect(throttled, isNotEmpty);
    expect(
      throttled,
      isNot(contains('.mapLeft((\n      ConnectionFailure err,\n    ) async')),
      reason: 'TaskEither.mapLeft cannot await an async failure handler',
    );
    expect(throttled, contains("_sealAndroidOrdinaryNetworking('manual or automatic Connect')"));
    expect(throttled, contains('await startedByUserNotifier.update(true);'));
    expect(
      throttled,
      isNot(contains('DialogNotifier')),
      reason: 'dialog dependencies belong to asynchronous presentation, never to the lifecycle gate',
    );
    expect(
      throttled,
      isNot(contains('translationsFuture')),
      reason: 'waiting for translated UI text must not retain the lifecycle gate',
    );
    final admittedIntent = throttled.indexOf('await startedByUserNotifier.update(true);');
    final epochConnect = throttled.indexOf(
      'connectionRepo.connect(activeProfile, disableMemoryLimit, androidVpnStartEpoch: admissionEpoch)',
      admittedIntent,
    );
    expect(
      epochConnect,
      greaterThan(admittedIntent),
      reason:
          'the repository connect must remain chained after successful VPN admission and intent publication, carrying its exact epoch',
    );
    expect(throttled, contains('.run();'));
    expect(
      throttled,
      isNot(contains('ref.read(')),
      reason: 'all lifecycle dependencies must be captured before the connection await',
    );

    final clearIntent = throttled.indexOf('await startedByUserNotifier.update(false);');
    final terminalState = throttled.indexOf('state = AsyncData(Disconnected(err));');
    expect(clearIntent, isNonNegative);
    expect(terminalState, greaterThan(clearIntent), reason: 'cleanup completion clears user intent first');
    expect(
      throttled,
      isNot(contains('showCustomAlertFromErr')),
      reason: 'an invisible, blocked, or unclosed dialog must not keep _singleStart running',
    );
    expect(
      throttled,
      isNot(contains('state = AsyncError(err, StackTrace.current);')),
      reason: 'AsyncError can preserve the previous Connecting value in Riverpod',
    );

    expect(
      connect,
      contains('_manualConnectPending = false;'),
      reason: 'every awaited connect completion must release the transient Connecting mask',
    );
    final lifecycleCompletion = connect.indexOf('await _singleStart.run(');
    final asynchronousPresentation = connect.indexOf('unawaited(');
    expect(lifecycleCompletion, isNonNegative);
    expect(
      asynchronousPresentation,
      greaterThan(lifecycleCompletion),
      reason: 'failure presentation must begin only after the lifecycle future has completed and released _singleStart',
    );
    expect(
      source,
      contains('showCustomAlertFromErr'),
      reason: 'the failure remains user-visible, but outside the lifecycle critical section',
    );
  });

  group('SingleCall ownership and cancellation', () {
    late SingleCall gate;
    late _GateTask owner;
    late List<String> events;

    setUp(() {
      gate = SingleCall();
      events = [];
      owner = _GateTask('owner', events);
      addTearDown(() async {
        owner.release();
        await gate.waitForCurrent();
      });
    });

    test('cancel retains the running owner until its finally completes', () async {
      var ignored = 0;
      final running = gate.run(owner.run, onIgnored: () => fail('first owner rejected'));
      await owner.started.future;
      gate.cancel();
      var settled = false;
      final settledFuture = gate.waitForCurrent().then((_) => settled = true);

      expect(gate.isRunning, isTrue);
      expect(settled, isFalse);
      expect(await gate.run(() async => fail('overlapping owner'), onIgnored: () => ignored++), isFalse);
      expect(ignored, 1);
      expect(events, ['owner:start']);

      owner.release();
      expect(await running, isTrue);
      await settledFuture;
      expect(settled, isTrue);
      expect(gate.isRunning, isFalse);
      expect(events, ['owner:start', 'owner:finally']);
      expect(await gate.run(() async => events.add('retry'), onIgnored: () => fail('retry rejected')), isTrue);
      expect(events.last, 'retry');
    });

    test('an occupied gate rejects a new caller before and after cancellation', () async {
      var ignored = 0;
      final running = gate.run(owner.run, onIgnored: () => fail('owner rejected'));
      await owner.started.future;
      for (final cancel in [false, true]) {
        if (cancel) gate.cancel();
        expect(await gate.run(() async => fail('rejected work ran'), onIgnored: () => ignored++), isFalse);
        expect(gate.isRunning, isTrue);
      }
      expect(ignored, 2);
      owner.release();
      expect(await running, isTrue);
      expect(await gate.run(() async {}, onIgnored: () => fail('retry rejected')), isTrue);
    });

    test('queued replacements enter in order after exact predecessor cleanup', () async {
      final next = _GateTask('next', events);
      addTearDown(next.release);
      final first = gate.run(owner.run, onIgnored: () => fail('owner rejected'));
      await owner.started.future;
      final second = gate.run(next.run, waitForCurrent: true, onIgnored: () => fail('replacement rejected'));
      final third = gate.run(
        () async => events.add('third'),
        waitForCurrent: true,
        onIgnored: () => fail('third rejected'),
      );
      expect(events, ['owner:start']);
      owner.release();
      expect(await first, isTrue);
      await next.started.future;
      expect(events, ['owner:start', 'owner:finally', 'next:start']);
      expect(gate.isRunning, isTrue);
      next.release();
      expect(await second, isTrue);
      expect(await third, isTrue);
      expect(events, ['owner:start', 'owner:finally', 'next:start', 'next:finally', 'third']);
    });

    test('the newest superseding waiter wins and each discarded waiter is notified once', () async {
      final running = gate.run(owner.run, onIgnored: () => fail('owner rejected'));
      await owner.started.future;
      final superseded = <int>[];
      final waiters = [
        for (var i = 0; i < 4; i++)
          gate.run(
            () async => events.add('waiter:$i'),
            waitForCurrent: true,
            supersedeQueued: true,
            onSuperseded: () => superseded.add(i),
            onIgnored: () => fail('queued caller was ignored'),
          ),
      ];
      owner.release();
      expect(await running, isTrue);
      expect(await Future.wait(waiters), [false, false, false, true]);
      expect(superseded, [0, 1, 2]);
      expect(events, ['owner:start', 'owner:finally', 'waiter:3']);
    });

    test('cancel invalidates queued superseding work without cancelling the owner', () async {
      final running = gate.run(owner.run, onIgnored: () => fail('owner rejected'));
      await owner.started.future;
      var superseded = 0;
      final queued = gate.run(
        () async => fail('cancelled queued work ran'),
        waitForCurrent: true,
        supersedeQueued: true,
        onSuperseded: () => superseded++,
        onIgnored: () => fail('queued work was ignored'),
      );
      gate.cancel();
      expect(gate.isRunning, isTrue);
      owner.release();
      expect(await running, isTrue);
      expect(await queued, isFalse);
      expect(superseded, 1);
      expect(gate.isRunning, isFalse);
    });

    test('a failed owner releases the gate and wakes its queued successor', () async {
      final failure = StateError('owner failed');
      final running = gate.run(() async {
        await owner.run();
        throw failure;
      }, onIgnored: () => fail('owner rejected'));
      final failureObserved = expectLater(running, throwsA(same(failure)));
      await owner.started.future;
      final successor = gate.run(
        () async => events.add('successor'),
        waitForCurrent: true,
        onIgnored: () => fail('successor rejected'),
      );
      owner.release();
      await failureObserved;
      expect(await successor, isTrue);
      await gate.waitForCurrent();
      expect(gate.isRunning, isFalse);
      expect(events, ['owner:start', 'owner:finally', 'successor']);
    });

    test('a rejected disconnect cannot release the accepted visibility lease', () async {
      final visibility = <bool>[];
      var ignored = 0;
      final running = runExclusiveManualDisconnect(
        gate: gate,
        task: owner.run,
        setInProgress: visibility.add,
        onIgnored: () => fail('owner rejected'),
      );
      await owner.started.future;
      expect(visibility, [true]);
      expect(
        await runExclusiveManualDisconnect(
          gate: gate,
          task: () async => fail('overlap ran'),
          setInProgress: visibility.add,
          onIgnored: () => ignored++,
        ),
        isFalse,
      );
      expect(ignored, 1);
      expect(visibility, [true]);
      owner.release();
      expect(await running, isTrue);
      expect(visibility, [true, false]);
    });

    test('disconnect failure releases its visibility lease and permits retry', () async {
      final visibility = <bool>[];
      final failure = StateError('stop failed');
      await expectLater(
        runExclusiveManualDisconnect(
          gate: gate,
          task: () async => throw failure,
          setInProgress: visibility.add,
          onIgnored: () => fail('owner rejected'),
        ),
        throwsA(same(failure)),
      );
      expect(visibility, [true, false]);
      expect(gate.isRunning, isFalse);
      expect(
        await runExclusiveManualDisconnect(
          gate: gate,
          task: () async {},
          setInProgress: visibility.add,
          onIgnored: () => fail('retry rejected'),
        ),
        isTrue,
      );
      expect(visibility, [true, false, true, false]);
    });
  });

  test('auto reconnect is not scheduled after an initial connecting attempt drops', () {
    expect(
      shouldScheduleAutoReconnectForTransition(const Connecting(), const Disconnected(), operationInProgress: false),
      isFalse,
    );
  });

  test('auto reconnect can be scheduled after an established connection fails', () {
    expect(
      shouldScheduleAutoReconnectForTransition(
        const Connected(),
        const Disconnected(ConnectionFailure.unexpected('connection lost')),
        operationInProgress: false,
      ),
      isTrue,
    );
  });

  test('auto reconnect is not scheduled after a passive disconnected status', () {
    expect(
      shouldScheduleAutoReconnectForTransition(const Connected(), const Disconnected(), operationInProgress: false),
      isFalse,
    );
  });

  test('auto reconnect is not scheduled while a connection operation is running', () {
    expect(
      shouldScheduleAutoReconnectForTransition(const Connected(), const Disconnected(), operationInProgress: true),
      isFalse,
    );
  });

  test('auto reconnect delay is capped and gives Android cleanup time', () {
    expect(autoReconnectDelayForAttempt(0, isAndroid: false), Duration.zero);
    expect(autoReconnectDelayForAttempt(0, isAndroid: true), const Duration(seconds: 2));
    expect(autoReconnectDelayForAttempt(1, isAndroid: true), const Duration(seconds: 5));
    expect(autoReconnectDelayForAttempt(99, isAndroid: true), const Duration(minutes: 1));
  });

  test('auto reconnect keeps retrying after failed silent attempts while user intent remains active', () {
    expect(
      shouldContinueAutoReconnectAfterAttempt(
        const Disconnected(ConnectionFailure.unexpected('connection timed out while starting core')),
        startedByUser: true,
        manualDisconnectRequested: false,
      ),
      isTrue,
    );
    expect(
      shouldContinueAutoReconnectAfterAttempt(null, startedByUser: true, manualDisconnectRequested: false),
      isTrue,
    );
    expect(
      shouldContinueAutoReconnectAfterAttempt(const Connected(), startedByUser: true, manualDisconnectRequested: false),
      isFalse,
    );
    expect(
      shouldContinueAutoReconnectAfterAttempt(
        const Connecting(),
        startedByUser: true,
        manualDisconnectRequested: false,
      ),
      isFalse,
    );
    expect(
      shouldContinueAutoReconnectAfterAttempt(
        const Disconnected(ConnectionFailure.unexpected('failed')),
        startedByUser: false,
        manualDisconnectRequested: false,
      ),
      isFalse,
    );
    expect(
      shouldContinueAutoReconnectAfterAttempt(
        const Disconnected(ConnectionFailure.unexpected('failed')),
        startedByUser: true,
        manualDisconnectRequested: true,
      ),
      isFalse,
    );
  });

  test('auto reconnect keeps the visible status connecting between attempts', () {
    const failure = ConnectionFailure.unexpected('connection lost');

    expect(
      visibleStatusDuringAutoReconnect(
        const Disconnected(failure),
        autoReconnectActive: true,
        startedByUser: true,
        manualDisconnectRequested: false,
      ),
      const Connecting(),
    );
    expect(
      visibleStatusDuringAutoReconnect(
        const Disconnected(failure),
        autoReconnectActive: false,
        startedByUser: true,
        manualDisconnectRequested: false,
      ),
      const Disconnected(failure),
    );
    expect(
      visibleStatusDuringAutoReconnect(
        const Disconnected(failure),
        autoReconnectActive: true,
        startedByUser: true,
        manualDisconnectRequested: true,
      ),
      const Disconnected(failure),
    );
  });

  test('Disconnecting maps to Connecting while auto reconnect remains active and user intent is preserved', () {
    expect(
      visibleStatusDuringAutoReconnect(
        const Disconnecting(),
        autoReconnectActive: true,
        startedByUser: true,
        manualDisconnectRequested: false,
      ),
      const Connecting(),
    );
  });

  test('Disconnecting remains Disconnecting when auto-reconnect continuation is disabled', () {
    expect(
      visibleStatusDuringAutoReconnect(
        const Disconnecting(),
        autoReconnectActive: false,
        startedByUser: true,
        manualDisconnectRequested: false,
      ),
      const Disconnecting(),
    );
    expect(
      visibleStatusDuringAutoReconnect(
        const Disconnecting(),
        autoReconnectActive: true,
        startedByUser: false,
        manualDisconnectRequested: false,
      ),
      const Disconnecting(),
    );
    expect(
      visibleStatusDuringAutoReconnect(
        const Disconnecting(),
        autoReconnectActive: true,
        startedByUser: true,
        manualDisconnectRequested: true,
      ),
      const Disconnecting(),
    );
  });

  test('manual connect pending keeps visible status connecting during transient disconnect', () {
    const failure = ConnectionFailure.unexpected('manual connect attempt in progress');

    expect(
      visibleStatusDuringAutoReconnect(
        const Disconnected(failure),
        autoReconnectActive: true,
        startedByUser: true,
        manualDisconnectRequested: false,
      ),
      const Connecting(),
    );
  });

  test('abort cleanup keeps transient core statuses visually disconnected', () {
    expect(visibleStatusAfterAbort(const Connecting(), showIdleDuringAbort: true), const Disconnected());
    expect(visibleStatusAfterAbort(const Disconnecting(), showIdleDuringAbort: true), const Disconnected());
    expect(visibleStatusAfterAbort(const Connected(), showIdleDuringAbort: true), const Disconnected());
    expect(visibleStatusAfterAbort(const Connecting(), showIdleDuringAbort: false), const Connecting());
  });

  test('connecting abort remains fail closed until the platform stop succeeds', () {
    final prematureRepositoryDisconnect = visibleStatusAfterAbort(const Disconnected(), showIdleDuringAbort: true);
    expect(
      visibleStatusDuringManualButtonDisconnect(prematureRepositoryDisconnect, disconnectInProgress: true),
      const Disconnecting(),
      reason: 'a repository Disconnected event must not expose Connect during abort cleanup',
    );

    final source = File('lib/features/connection/notifier/connection_notifier.dart').readAsStringSync();
    final abortBlock = _extractFunctionBlock(source, 'Future<void> _abortConnectionImmediately() {');
    final cleanupBlock = _extractFunctionBlock(source, 'Future<void> _disconnectAfterAbort(int token) async {');
    final macosIncompleteCleanup = _extractFunctionBlock(
      cleanupBlock,
      'if (Platform.isMacOS && !disconnectSucceeded) {',
    );
    expect(abortBlock, isNotEmpty);
    expect(cleanupBlock, isNotEmpty);
    expect(macosIncompleteCleanup, isNotEmpty);

    final manualQueueCancelled = abortBlock.indexOf('_manualConnectPending = false;');
    final disconnectLeaseAcquired = abortBlock.indexOf('_manualButtonDisconnectInProgress = true;');
    final immediateDisconnecting = abortBlock.indexOf('state = const AsyncData(Disconnecting());');
    final cleanupStarted = abortBlock.indexOf('return _disconnectAfterAbort(token);');
    expect(manualQueueCancelled, isNonNegative);
    expect(disconnectLeaseAcquired, greaterThan(manualQueueCancelled));
    expect(immediateDisconnecting, greaterThan(disconnectLeaseAcquired));
    expect(cleanupStarted, greaterThan(immediateDisconnecting));
    expect(abortBlock, isNot(contains('Connecting')));

    final platformStop = cleanupBlock.indexOf('await _disconnect(showError: false)');
    final platformStopFailure = cleanupBlock.indexOf('return false;', platformStop);
    final waitForCurrent = cleanupBlock.indexOf('await _singleStart.waitForCurrent();');
    final macosIncompleteCleanupStart = cleanupBlock.indexOf('if (Platform.isMacOS && !disconnectSucceeded) {');
    final failedStopGuard = cleanupBlock.indexOf('if (!disconnectSucceeded) {');
    final releaseProtection = cleanupBlock.indexOf('if (!await _releaseDesktopProtectionAfterUserStop()) return;');
    final resetIdle = cleanupBlock.lastIndexOf('_showIdleDuringAbort = false;');
    final releaseLease = cleanupBlock.lastIndexOf('_manualButtonDisconnectInProgress = false;');
    final settleInput = cleanupBlock.indexOf('await _settleManualDisconnectInput();');
    expect(platformStop, isNonNegative);
    expect(platformStopFailure, greaterThan(platformStop));
    expect(waitForCurrent, greaterThan(platformStop));
    expect(macosIncompleteCleanupStart, greaterThan(waitForCurrent));
    expect(failedStopGuard, greaterThan(platformStop));
    expect(failedStopGuard, greaterThan(platformStopFailure));
    expect(releaseProtection, greaterThan(failedStopGuard));
    expect(resetIdle, greaterThan(releaseProtection));
    expect(releaseLease, greaterThan(resetIdle));
    expect(settleInput, greaterThan(releaseLease));
    expect(_countOccurrences(cleanupBlock, '_showIdleDuringAbort = false;'), 2);
    expect(_countOccurrences(cleanupBlock, '_manualButtonDisconnectInProgress = false;'), 2);
    expect(macosIncompleteCleanup, contains('Disconnected(ConnectionFailure.unexpected('));
    expect(macosIncompleteCleanup, contains('return;'));
    expect(macosIncompleteCleanup, isNot(contains('_releaseDesktopProtectionAfterUserStop')));
    expect(macosIncompleteCleanup, isNot(contains('_settleManualDisconnectInput')));

    final failureBlock = _extractFunctionBlock(cleanupBlock, 'if (!disconnectSucceeded) {');
    final secondFailureGuardStart = cleanupBlock.lastIndexOf('if (!disconnectSucceeded) {');
    expect(secondFailureGuardStart, isNonNegative);
    final secondFailureBlock = secondFailureGuardStart < 0
        ? ''
        : _extractFunctionBlock(cleanupBlock.substring(secondFailureGuardStart), 'if (!disconnectSucceeded) {');
    expect(secondFailureBlock, contains('return;'));
    expect(secondFailureBlock, isNot(contains('_manualButtonDisconnectInProgress = false;')));
    expect(
      failureBlock,
      isNot(contains('_settleManualDisconnectInput')),
      reason: 'first failure branch must defer settle/reconnect',
    );
    expect(failureBlock, isNot(contains('_connect(')));
    expect(cleanupBlock, isNot(contains('_connect(')));
  });

  test('_disconnect returns success only after both repository disconnect and egress release', () {
    final source = File('lib/features/connection/notifier/connection_notifier.dart').readAsStringSync();
    final disconnectBlock = _extractFunctionBlock(
      source,
      'Future<bool> _disconnect({bool showError = true, ConnectionRepository? repository}) async {',
    );

    expect(disconnectBlock, isNotEmpty);
    expect(disconnectBlock, contains('var egressReleased = !Platform.isAndroid;'));
    expect(
      disconnectBlock,
      contains(
        'egressReleased = await _tryReleaseAndroidOrdinaryNetworkingAfterTerminalDisconnect(expectedEpoch: egressEpoch);',
      ),
    );
    expect(disconnectBlock, contains('return result.isRight() && egressReleased;'));
    expect(disconnectBlock, isNot(contains('return result.isRight();')));
    expect(disconnectBlock, isNot(contains('return egressReleased;')));
  });

  test(
    'terminal native gate rejection stays distinct from a Dart epoch supersession and abort retry reaches the same release',
    () {
      final source = File('lib/features/connection/notifier/connection_notifier.dart').readAsStringSync();
      final releaseBlock = _extractFunctionBlock(
        source,
        'Future<bool> _tryReleaseAndroidOrdinaryNetworkingAfterTerminalDisconnect({int? expectedEpoch}) async {',
      );
      final abortCleanup = _extractFunctionBlock(source, 'Future<void> _disconnectAfterAbort(int token) async {');

      final releaseGate = releaseBlock.indexOf('strictVpnEgressGate.releaseAfterTerminalDisconnect();');
      final nativeRejected = releaseBlock.indexOf('if (!released) {', releaseGate);
      final nativeRejectedLog = releaseBlock.indexOf(
        'terminal ordinary-network release was rejected by native gate',
        nativeRejected,
      );
      final nativeRejectedReturn = releaseBlock.indexOf('return false;', nativeRejectedLog);
      final dartSuperseded = releaseBlock.indexOf('if (releaseEpoch != _androidEgressEpoch) {', nativeRejectedReturn);
      final dartSupersededLog = releaseBlock.indexOf(
        'terminal ordinary-network release was superseded',
        dartSuperseded,
      );
      final retry = abortCleanup.indexOf(
        '_tryReleaseAndroidOrdinaryNetworkingAfterTerminalDisconnect(expectedEpoch: _androidEgressEpoch)',
      );

      expect(releaseBlock, isNotEmpty);
      expect(abortCleanup, isNotEmpty);
      expect(releaseGate, isNonNegative);
      expect(nativeRejected, greaterThan(releaseGate));
      expect(nativeRejectedLog, greaterThan(nativeRejected));
      expect(nativeRejectedReturn, greaterThan(nativeRejectedLog));
      expect(
        dartSuperseded,
        greaterThan(nativeRejectedReturn),
        reason: 'a successful native release is required before Dart may call the transition superseded',
      );
      expect(dartSupersededLog, greaterThan(dartSuperseded));
      expect(
        releaseBlock,
        isNot(contains('if (!released || releaseEpoch != _androidEgressEpoch)')),
        reason: 'a native rejection must never be logged as a Dart-epoch supersession',
      );
      expect(
        retry,
        isNonNegative,
        reason: 'an aborted start retries the exact terminal release path after the active start unwinds',
      );
    },
  );

  test(
    'abort cleanup waits for the active _singleStart gate before retrying release and only then publishes reconnect',
    () {
      final source = File('lib/features/connection/notifier/connection_notifier.dart').readAsStringSync();
      final cleanupBlock = _extractFunctionBlock(source, 'Future<void> _disconnectAfterAbort(int token) async {');
      final firstDisconnect = cleanupBlock.indexOf('await _disconnect(showError: false)');
      final waitForCurrent = cleanupBlock.indexOf('await _singleStart.waitForCurrent();');
      final retryRelease = cleanupBlock.indexOf(
        '_tryReleaseAndroidOrdinaryNetworkingAfterTerminalDisconnect(expectedEpoch: _androidEgressEpoch)',
      );
      final firstFailureGuard = cleanupBlock.indexOf('if (!disconnectSucceeded) {');
      final secondFailureGuard = cleanupBlock.indexOf('if (!disconnectSucceeded) {', firstFailureGuard + 1);
      final finalFailureReturn = cleanupBlock.indexOf('return;', secondFailureGuard);
      final settleInput = cleanupBlock.indexOf('await _settleManualDisconnectInput();');
      final reconnectAvailable = cleanupBlock.indexOf('reconnect is available');
      final releaseProtection = cleanupBlock.indexOf('if (!await _releaseDesktopProtectionAfterUserStop()) return;');
      final resetIdle = cleanupBlock.lastIndexOf('_showIdleDuringAbort = false;');
      final releaseLease = cleanupBlock.lastIndexOf('_manualButtonDisconnectInProgress = false;');

      expect(cleanupBlock, isNotEmpty);
      expect(firstDisconnect, isNonNegative);
      expect(waitForCurrent, isNonNegative);
      expect(retryRelease, isNonNegative);
      expect(firstFailureGuard, isNonNegative);
      expect(secondFailureGuard, isNonNegative);
      expect(finalFailureReturn, isNonNegative);
      expect(settleInput, isNonNegative);
      expect(reconnectAvailable, isNonNegative);
      expect(waitForCurrent, greaterThan(firstDisconnect));
      expect(retryRelease, greaterThan(waitForCurrent));
      expect(secondFailureGuard, greaterThan(retryRelease));
      expect(finalFailureReturn, greaterThan(secondFailureGuard));
      expect(releaseProtection, greaterThan(finalFailureReturn));
      expect(resetIdle, greaterThan(releaseProtection));
      expect(releaseLease, greaterThan(resetIdle));
      expect(settleInput, greaterThan(releaseLease));
      expect(reconnectAvailable, greaterThan(settleInput));
      expect(_countOccurrences(cleanupBlock, 'if (!disconnectSucceeded) {'), 2);
      expect(_countOccurrences(cleanupBlock, '_showIdleDuringAbort = false;'), 2);
      expect(_countOccurrences(cleanupBlock, '_manualButtonDisconnectInProgress = false;'), 2);
    },
  );

  test('abort egress retry is event-driven and does not use timer/polling retry', () {
    final source = File('lib/features/connection/notifier/connection_notifier.dart').readAsStringSync();
    final cleanupBlock = _extractFunctionBlock(source, 'Future<void> _disconnectAfterAbort(int token) async {');

    expect(cleanupBlock, isNotEmpty);
    expect(cleanupBlock, isNot(contains('Timer(')));
    expect(cleanupBlock, isNot(contains('Timer.periodic')));
    expect(cleanupBlock, isNot(contains('Future.delayed(')));
    expect(cleanupBlock, isNot(contains('while (')));
    expect(cleanupBlock, isNot(contains('.retry(')));
  });

  test(
    'manual button disconnect keeps a premature disconnected event visibly disconnecting until cleanup completes',
    () {
      expect(
        visibleStatusDuringManualButtonDisconnect(const Disconnected(), disconnectInProgress: true),
        const Disconnecting(),
      );
      expect(
        visibleStatusDuringManualButtonDisconnect(const Disconnected(), disconnectInProgress: false),
        const Disconnected(),
      );
      expect(
        visibleStatusDuringManualButtonDisconnect(const Connected(), disconnectInProgress: true),
        const Connected(),
      );
    },
  );

  test('successful authoritative manual disconnect releases independently of a delayed stream status', () {
    expect(shouldPublishManualDisconnectReleased(operationCompleted: true, disconnectSucceeded: true), isTrue);
    expect(shouldPublishManualDisconnectReleased(operationCompleted: false, disconnectSucceeded: true), isFalse);
    expect(
      shouldPublishManualDisconnectReleased(operationCompleted: true, disconnectSucceeded: false),
      isFalse,
      reason: 'a false authoritative platform stop must not publish the release',
    );

    final source = File('lib/features/connection/notifier/connection_notifier.dart').readAsStringSync();
    final normalDisconnect = _extractFunctionBlock(source, 'Future<void> _disconnectFromManualCommand() async {');
    final settleInput = _extractFunctionBlock(source, 'Future<void> _settleManualDisconnectInput() async {');
    expect(normalDisconnect, isNot(contains('visibleStatus:')));
    expect(settleInput, contains('state = const AsyncData(Disconnected());'));
  });

  test('route watchdog waits for repeated failed health checks before reconnecting', () {
    final failures = nextRouteWatchdogFailureCount(0, routeHealthy: false);
    expect(failures, 1);
    expect(shouldReconnectAfterRouteWatchdogFailures(failures), isFalse);
    expect(shouldReconnectAfterRouteWatchdogFailures(3), isTrue);
  });

  test('route watchdog can preserve long-lived TURNcoat routes across transient failures', () {
    expect(shouldReconnectAfterRouteWatchdogFailures(1, preserveLongLivedRoute: true, isIOS: true), isFalse);
    expect(shouldReconnectAfterRouteWatchdogFailures(2, preserveLongLivedRoute: true, isIOS: true), isTrue);
    expect(shouldReconnectAfterRouteWatchdogFailures(99, preserveLongLivedRoute: true), isFalse);
    expect(shouldReconnectAfterRouteWatchdogFailures(99, preserveLongLivedRoute: true), isFalse);
  });

  test('cold attach retries a live TURNcoat route before restarting the carrier', () {
    expect(
      shouldRetryExistingTurncoatRouteWithoutRestart(
        turncoatInUse: true,
        turncoatLive: true,
        turncoatTimedOut: false,
        consecutiveFailures: 1,
        maxFailures: 6,
      ),
      isTrue,
    );
    expect(
      shouldRetryExistingTurncoatRouteWithoutRestart(
        turncoatInUse: true,
        turncoatLive: true,
        turncoatTimedOut: false,
        consecutiveFailures: 6,
        maxFailures: 6,
      ),
      isFalse,
    );
  });

  test('reconnect error path uses explicit async match and awaits cleanup before terminal state', () {
    final source = File('lib/features/connection/notifier/connection_notifier.dart').readAsStringSync();
    final reconnectStart = source.indexOf('  Future<void> reconnect(\n');
    final reconnectEnd = source.indexOf('\n  Future<void> _synchronizeAndroidTerminalUserIntent', reconnectStart);
    final reconnectBlock = reconnectStart < 0 || reconnectEnd < 0 ? '' : source.substring(reconnectStart, reconnectEnd);
    expect(reconnectBlock, isNotEmpty);
    final normalizedReconnectBlock = reconnectBlock.replaceAll(RegExp(r'\s+'), ' ');

    expect(normalizedReconnectBlock, contains('ConnectionRepository? repository,'));
    expect(normalizedReconnectBlock, contains('final connectionRepo = repository ?? _connectionRepo;'));
    expect(normalizedReconnectBlock, contains('final reload = switch (connectionRepo) {'));
    expect(
      normalizedReconnectBlock,
      contains('ConnectionRepositoryImpl() when Platform.isMacOS => connectionRepo.reconnect('),
    );
    expect(
      normalizedReconnectBlock,
      contains('ConnectionRepositoryImpl() when windowsProfileReload => connectionRepo.reconnect('),
    );
    expect(normalizedReconnectBlock, contains('_ => connectionRepo.reconnect(profile, disableMemoryLimit),'));
    expect(normalizedReconnectBlock, contains('final result = await reload.run();'));
    expect(normalizedReconnectBlock, contains('await result.match((err) async {'));
    expect(normalizedReconnectBlock, isNot(contains('result.match((err) =>')));
    expect(normalizedReconnectBlock, isNot(contains('result.mapLeft(')));
    expect(normalizedReconnectBlock, contains('final cleanup = await connectionRepo.disconnect().run();'));
    expect(normalizedReconnectBlock, contains('cleanup.match('));
    expect(normalizedReconnectBlock, contains('state = AsyncError(err, StackTrace.current);'));

    final lifecycleAwait = normalizedReconnectBlock.indexOf('await _singleStart.run(');
    final reloadSwitch = normalizedReconnectBlock.indexOf('final reload = switch (connectionRepo) {');
    final reloadRun = normalizedReconnectBlock.indexOf('final result = await reload.run();');
    final awaitedMatch = normalizedReconnectBlock.indexOf('await result.match((err) async {');
    final cleanup = normalizedReconnectBlock.indexOf('final cleanup = await connectionRepo.disconnect().run();');
    final cleanupMatch = normalizedReconnectBlock.indexOf('cleanup.match(', cleanup);
    final terminalState = normalizedReconnectBlock.indexOf('state = AsyncError(err, StackTrace.current);');
    final successfulCleanupOwnership = normalizedReconnectBlock.indexOf(
      'releaseAfterRestartLease = true;',
      cleanupMatch,
    );
    final endRestartLease = normalizedReconnectBlock.indexOf(
      'await connectionRepo.endFlutterRestart(restartLease);',
      terminalState,
    );
    final androidRelease = normalizedReconnectBlock.indexOf('if (releaseAfterRestartLease && Platform.isAndroid)');
    expect(lifecycleAwait, isNonNegative);
    expect(reloadSwitch, greaterThan(lifecycleAwait));
    expect(reloadRun, greaterThan(reloadSwitch));
    expect(awaitedMatch, greaterThan(reloadRun));
    expect(cleanup, isNonNegative);
    expect(cleanupMatch, greaterThan(cleanup));
    expect(successfulCleanupOwnership, greaterThan(cleanupMatch));
    expect(terminalState, isNonNegative);
    expect(terminalState, greaterThan(cleanupMatch));
    expect(endRestartLease, greaterThan(terminalState));
    expect(androidRelease, greaterThan(endRestartLease));
    expect(
      normalizedReconnectBlock.substring(lifecycleAwait),
      isNot(contains('ref.read(')),
      reason: 'reconnect must use captured dependencies after the lifecycle operation begins',
    );
  });

  test('connection_notifier.dart no longer contains removed cold-attach helpers or verification flag', () {
    final source = File('lib/features/connection/notifier/connection_notifier.dart').readAsStringSync();
    expect(source, isNot(contains('visibleStatusForColdAttach')));
    expect(source, isNot(contains('_coldAttachStatusPending')));
    expect(source, isNot(contains('existingSessionVerification: true')));
  });

  test(
    'visible status reductions keep ordinary Connecting actionable after abort/auto-reconnect/manual-disconnect paths',
    () {
      final afterAbort = visibleStatusAfterAbort(const Connecting(), showIdleDuringAbort: false);
      final duringAutoReconnect = visibleStatusDuringAutoReconnect(
        afterAbort,
        autoReconnectActive: true,
        startedByUser: true,
        manualDisconnectRequested: false,
      );
      final afterManualDisconnect = visibleStatusDuringManualButtonDisconnect(
        duringAutoReconnect,
        disconnectInProgress: false,
      );

      expect(afterAbort, const Connecting());
      expect(duringAutoReconnect, const Connecting());
      expect(afterManualDisconnect, const Connecting());
      expect(manualConnectionCommandForStatus(afterManualDisconnect), ManualConnectionCommand.abort);
      expect(canExecuteManualConnectionCommand(ManualConnectionCommand.abort, afterManualDisconnect), isTrue);
    },
  );

  test('cold attach does not preserve an unverified or timed-out TURNcoat carrier', () {
    expect(
      shouldRetryExistingTurncoatRouteWithoutRestart(
        turncoatInUse: true,
        turncoatLive: false,
        turncoatTimedOut: false,
        consecutiveFailures: 1,
        maxFailures: 6,
      ),
      isFalse,
    );
    expect(
      shouldRetryExistingTurncoatRouteWithoutRestart(
        turncoatInUse: true,
        turncoatLive: true,
        turncoatTimedOut: true,
        consecutiveFailures: 1,
        maxFailures: 6,
      ),
      isFalse,
    );
  });

  test('fresh route failure is strict without reconnecting immediately', () {
    expect(nextRouteWatchdogFailureCount(0, routeHealthy: false, requireFreshRoute: true), 1);
    expect(nextRouteWatchdogFailureCount(1, routeHealthy: false, requireFreshRoute: true), 3);
    expect(
      nextRouteWatchdogFailureCount(0, routeHealthy: false, requireFreshRoute: true, preserveLongLivedRoute: true),
      1,
    );
  });

  test('route watchdog clears failure count after a healthy check', () {
    final failures = nextRouteWatchdogFailureCount(1, routeHealthy: true);
    expect(failures, 0);
  });

  test('transient connection features stay armed during a managed reconnect', () {
    expect(
      shouldResetTransientConnectionFeatures(
        const Connected(),
        const Disconnecting(),
        operationInProgress: true,
        manualDisconnectRequested: false,
        showIdleDuringAbort: false,
      ),
      isFalse,
    );
    expect(
      shouldResetTransientConnectionFeatures(
        const Connected(),
        const Disconnected(ConnectionFailure.unexpected('native restart')),
        operationInProgress: true,
        manualDisconnectRequested: false,
        showIdleDuringAbort: false,
      ),
      isFalse,
    );
  });

  test('transient connection features reset on deliberate disconnects', () {
    expect(
      shouldResetTransientConnectionFeatures(
        const Connected(),
        const Disconnecting(),
        operationInProgress: true,
        manualDisconnectRequested: true,
        showIdleDuringAbort: false,
      ),
      isTrue,
    );
    expect(
      shouldResetTransientConnectionFeatures(
        const Connected(),
        const Disconnected(),
        operationInProgress: true,
        manualDisconnectRequested: false,
        showIdleDuringAbort: true,
      ),
      isTrue,
    );
  });

  test('initial connecting drop does not clear startup watchers before repository handles it', () {
    expect(
      shouldResetTransientConnectionFeatures(
        const Connecting(),
        const Disconnected(ConnectionFailure.unexpected('startup failed')),
        operationInProgress: false,
        manualDisconnectRequested: false,
        showIdleDuringAbort: false,
      ),
      isFalse,
    );
  });

  test('resume verifies a stale connecting status from an already started core', () {
    expect(
      shouldVerifyRouteAfterResume(
        const Connecting(),
        startedByUser: true,
        canAdoptPlatformSession: true,
        operationInProgress: false,
        verificationRunning: false,
        coreStarted: true,
      ),
      isTrue,
    );
    expect(
      shouldVerifyRouteAfterResume(
        const Connected(),
        startedByUser: true,
        canAdoptPlatformSession: true,
        operationInProgress: false,
        verificationRunning: false,
        coreStarted: true,
      ),
      isFalse,
    );
    expect(
      shouldVerifyRouteAfterResume(
        const Connecting(),
        startedByUser: false,
        canAdoptPlatformSession: true,
        operationInProgress: false,
        verificationRunning: false,
        coreStarted: true,
      ),
      isTrue,
    );
    expect(
      shouldVerifyRouteAfterResume(
        const Connecting(),
        startedByUser: true,
        canAdoptPlatformSession: true,
        operationInProgress: true,
        verificationRunning: false,
        coreStarted: true,
      ),
      isFalse,
    );
    expect(
      shouldVerifyRouteAfterResume(
        const Connecting(),
        startedByUser: true,
        canAdoptPlatformSession: true,
        operationInProgress: false,
        verificationRunning: true,
        coreStarted: true,
      ),
      isFalse,
    );
    expect(
      shouldVerifyRouteAfterResume(
        const Connecting(),
        startedByUser: true,
        canAdoptPlatformSession: true,
        operationInProgress: false,
        verificationRunning: false,
        coreStarted: false,
      ),
      isFalse,
    );

    expect(
      shouldVerifyRouteAfterResume(
        const Connecting(),
        startedByUser: false,
        canAdoptPlatformSession: false,
        operationInProgress: false,
        verificationRunning: false,
        coreStarted: true,
      ),
      isFalse,
    );
  });

  test('native user-session intent is authoritative during Android cold attach', () {
    expect(existingStartedSessionIsOwned(flutterStartedByUser: false, platformStartedByUser: true), isTrue);
    expect(existingStartedSessionIsOwned(flutterStartedByUser: true, platformStartedByUser: false), isFalse);
    expect(existingStartedSessionIsOwned(flutterStartedByUser: true, platformStartedByUser: null), isTrue);
  });

  test('automatic connection recovery owner on Android resolves to androidService', () {
    expect(
      automaticConnectionRecoveryOwnerForPlatform(isAndroid: true),
      AutomaticConnectionRecoveryOwner.androidService,
    );
  });

  test('automatic connection recovery owner on non-Android resolves to flutter', () {
    expect(automaticConnectionRecoveryOwnerForPlatform(isAndroid: false), AutomaticConnectionRecoveryOwner.flutter);
  });

  test('newer exact Connect suppresses stale rejected cleanup while its native handoff remains reserved', () {
    expect(isCurrentConnectIntent(attemptGeneration: 71, currentGeneration: 72), isFalse);
    expect(isCurrentConnectIntent(attemptGeneration: 72, currentGeneration: 72), isTrue);

    final source = File('lib/features/connection/notifier/connection_notifier.dart').readAsStringSync();
    final connect = _extractFunctionBlock(source, 'Future<bool> _connectThrottled({');
    final pending = _extractFunctionBlock(
      source,
      'void _tryExecutePendingNativeConnectRequest(ConnectionStatus? status) {',
    );
    final reserve = _extractFunctionBlock(source, 'int _reserveNativeConnectIntent(int handoffId) {');
    final execute = _extractFunctionBlock(source, 'void _executePendingNativeConnectRequest(int handoffId');

    final rejected = connect.indexOf('await result.match(');
    final staleIntent = connect.indexOf('if (!intentIsCurrent()) {', rejected);
    final staleReturn = connect.indexOf('return;', staleIntent);
    final cleanup = connect.indexOf('final cleanup = await connectionRepo.disconnect().run();', staleReturn);
    final terminalState = connect.indexOf('state = AsyncData(Disconnected(err));', cleanup);
    final failurePresentation = connect.indexOf('onUserVisibleFailure(err);', terminalState);
    expect(rejected, isNonNegative);
    expect(staleIntent, greaterThan(rejected));
    expect(staleReturn, greaterThan(staleIntent));
    expect(
      cleanup,
      greaterThan(staleReturn),
      reason: 'an older rejected Connect must return before terminal cleanup can cancel the newer handoff',
    );
    expect(
      terminalState,
      greaterThan(staleReturn),
      reason: 'a stale rejection must not publish Disconnected(error) over the newer Connect',
    );
    expect(
      failurePresentation,
      greaterThan(terminalState),
      reason: 'a stale rejection must not publish an error or schedule its dialog',
    );

    final terminalStatus = pending.indexOf('if (status is Disconnected || state is AsyncError<ConnectionStatus>) {');
    final reserveBeforeAttempt = pending.indexOf('_reserveNativeConnectIntent(handoffId);', terminalStatus);
    final activeAttempt = pending.indexOf(
      'if (_nativeConnectRequestAttemptHandoffId != null) return;',
      reserveBeforeAttempt,
    );
    expect(
      reserveBeforeAttempt,
      greaterThan(terminalStatus),
      reason: 'a retained native handoff must mint its newest intent before the older attempt finishes unwinding',
    );
    expect(activeAttempt, greaterThan(reserveBeforeAttempt));
    expect(reserve, contains('_nativeConnectRequestIntentGeneration ??= ++_connectIntentGeneration'));

    final attemptAssigned = execute.indexOf('_nativeConnectRequestAttemptHandoffId = handoffId;');
    final completion = execute.indexOf('execution.whenComplete(() {', attemptAssigned);
    final clearExactAttempt = execute.indexOf('if (_nativeConnectRequestAttemptHandoffId == handoffId)', completion);
    final completionBlock = completion < 0 ? '' : execute.substring(completion);
    expect(attemptAssigned, isNonNegative);
    expect(completion, greaterThan(attemptAssigned));
    expect(clearExactAttempt, greaterThan(completion));
    expect(
      completionBlock,
      isNot(contains('_nativeConnectRequestIntentGeneration = null')),
      reason: 'old completion may release only its attempt marker, never the reserved newer intent generation',
    );
  });

  test('startup data-plane failure is terminal only after the awaited native cleanup', () {
    final source = File('lib/features/connection/notifier/connection_notifier.dart').readAsStringSync();
    final connectStart = source.indexOf('  Future<bool> _connectThrottled({');
    expect(connectStart, isNonNegative);
    final nextConnectFn = source.indexOf('\n  Future<bool> _disconnect', connectStart);
    expect(nextConnectFn, isNonNegative);
    final connectThrottled = source.substring(connectStart, nextConnectFn);

    expect(
      connectThrottled,
      isNot(contains('shouldDelegateFailedConnectionToAndroidRecovery')),
      reason: 'a failed Android startup probe must stop/close instead of remaining indefinitely in Connecting',
    );

    final resultPipeline = connectThrottled.indexOf('final result = await connectionRepo');
    final connectionStep = connectThrottled.indexOf(
      'connectionRepo.connect(activeProfile, disableMemoryLimit, androidVpnStartEpoch: admissionEpoch)',
      resultPipeline,
    );
    final connectionRun = connectThrottled.indexOf('.run();', connectionStep);
    final cleanup = connectThrottled.indexOf('final cleanup = await connectionRepo.disconnect().run();', connectionRun);
    final clearUserIntent = connectThrottled.indexOf('await startedByUserNotifier.update(false)', cleanup);
    final dialog = connectThrottled.indexOf('showCustomAlertFromErr', clearUserIntent);
    final terminalState = connectThrottled.indexOf('state = AsyncData(Disconnected(err));', clearUserIntent);
    expect(resultPipeline, isNonNegative);
    expect(connectionStep, greaterThan(resultPipeline));
    expect(connectionRun, greaterThan(connectionStep));
    expect(cleanup, greaterThan(connectionRun));
    expect(clearUserIntent, isNonNegative);
    expect(clearUserIntent, greaterThan(connectionRun));
    expect(terminalState, greaterThan(clearUserIntent));
    expect(dialog, greaterThan(terminalState));
    expect(connectThrottled, isNot(contains('state = AsyncError(err, StackTrace.current);')));
    expect(connectThrottled, isNot(contains('ref.read(')));
  });
}

final class _GateTask {
  _GateTask(this.label, this.events);

  final String label;
  final List<String> events;
  final started = Completer<void>();
  final _released = Completer<void>();

  Future<void> run() async {
    events.add('$label:start');
    started.complete();
    try {
      await _released.future;
    } finally {
      events.add('$label:finally');
    }
  }

  void release() {
    if (!_released.isCompleted) _released.complete();
  }
}
