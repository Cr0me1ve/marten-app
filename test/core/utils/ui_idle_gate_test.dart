import 'dart:async';

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marten/core/utils/ui_idle_gate.dart';

void main() {
  group('idle UI work admission', () {
    testWidgets('admits asynchronously when the scheduler is idle without timers or new frames', (tester) async {
      final binding = tester.binding;
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();

      var timerCount = 0;
      late UiIdleGate gate;
      runZoned(
        () => gate = UiIdleGate(debugLabel: 'idle admission'),
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
            timerCount++;
            return parent.createTimer(zone, duration, callback);
          },
        ),
      );
      addTearDown(gate.cancel);

      var admitted = false;
      gate.ready.then((value) => admitted = value);
      expect(admitted, isFalse);

      await tester.idle();

      expect(admitted, isTrue);
      expect(binding.hasScheduledFrame, isFalse);
      expect(timerCount, 0);
    });

    testWidgets('waits for the next real idle frame while an animation callback is pending', (tester) async {
      final binding = tester.binding;
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      final callback = binding.scheduleFrameCallback((_) {});
      addTearDown(() => binding.cancelFrameCallbackWithId(callback));

      final gate = UiIdleGate(debugLabel: 'pending animation');
      addTearDown(gate.cancel);
      bool? admitted;
      gate.ready.then((value) => admitted = value);

      await tester.idle();
      expect(admitted, isNull);

      await tester.pump();
      await tester.idle();

      expect(admitted, isTrue);
    });
  });

  group('paused lifecycle and owner cancellation', () {
    testWidgets('remains passive while paused and admits after resume reaches idle', (tester) async {
      final binding = tester.binding;
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      final callback = binding.scheduleFrameCallback((_) {});
      addTearDown(() => binding.cancelFrameCallbackWithId(callback));
      binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);

      var timerCount = 0;
      late UiIdleGate gate;
      runZoned(
        () => gate = UiIdleGate(debugLabel: 'paused animation'),
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
            timerCount++;
            return parent.createTimer(zone, duration, callback);
          },
        ),
      );
      addTearDown(gate.cancel);

      bool? admitted;
      gate.ready.then((value) => admitted = value);
      await tester.idle();
      await tester.pump(const Duration(minutes: 10));

      expect(admitted, isNull);
      expect(timerCount, 0);

      binding.cancelFrameCallbackWithId(callback);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      await tester.idle();

      expect(admitted, isTrue);
      expect(timerCount, 0);
    });

    testWidgets('cancelled owners complete once and never resume deferred work', (tester) async {
      final binding = tester.binding;
      binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      final gate = UiIdleGate(debugLabel: 'cancelled owner');
      addTearDown(gate.cancel);

      var completionCount = 0;
      bool? admitted;
      gate.ready.then((value) {
        completionCount++;
        admitted = value;
      });

      await tester.idle();
      gate.cancel();
      gate.cancel();
      await tester.idle();

      expect(admitted, isFalse);
      expect(completionCount, 1);

      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();

      expect(admitted, isFalse);
      expect(completionCount, 1);
    });
  });
}
