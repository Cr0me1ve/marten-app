import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:marten/martencore/core_interface/core_interface_mobile.dart';

void main() {
  group('IosVpnPermissionGate', () {
    test('keeps the caller pending until the user paced permission result arrives', () async {
      final gate = IosVpnPermissionGate();
      final permission = Completer<bool?>();
      var completed = false;

      final result = gate.prepare(() => permission.future)..then((_) => completed = true);
      await _expectPending(result);
      expect(completed, isFalse, reason: 'the permission gate must not invent a startup timeout');

      permission.complete(true);
      await expectLater(result, completion(isTrue));
      expect(completed, isTrue);
    });

    test('maps explicit denial and an empty platform answer to false', () async {
      final gate = IosVpnPermissionGate();

      expect(await gate.prepare(() async => false), isFalse);
      expect(await gate.prepare(() async => null), isFalse);
    });

    test('preserves synchronous and asynchronous permission request errors', () async {
      final gate = IosVpnPermissionGate();
      final synchronousFailure = StateError('permission request threw');
      final asynchronousFailure = StateError('permission request failed');

      await expectLater(gate.prepare(() => throw synchronousFailure), throwsA(same(synchronousFailure)));

      final permission = Completer<bool?>();
      final result = gate.prepare(() => permission.future);
      permission.completeError(asynchronousFailure);
      await expectLater(result, throwsA(same(asynchronousFailure)));
    });

    test('cancellation resolves the current waiter without stopping the VPN owner', () async {
      final gate = IosVpnPermissionGate();
      final permission = Completer<bool?>();
      final result = gate.prepare(() => permission.future);

      gate.cancel();
      expect(await result, isFalse);
      expect(permission.isCompleted, isFalse, reason: 'the gate cancels its wait, not the platform request');

      gate.cancel();
      expect(permission.isCompleted, isFalse, reason: 'repeated cancellation is harmless');
    });

    test('late permission success cannot revive a cancelled attempt', () async {
      final gate = IosVpnPermissionGate();
      final permission = Completer<bool?>();
      final result = gate.prepare(() => permission.future);

      gate.cancel();
      expect(await result, isFalse);

      permission.complete(true);
      await Future<void>.value();
      expect(await result, isFalse);
    });

    test('late permission error is consumed after cancellation', () async {
      final gate = IosVpnPermissionGate();
      final permission = Completer<bool?>();
      final result = gate.prepare(() => permission.future);

      gate.cancel();
      expect(await result, isFalse);

      permission.completeError(StateError('late permission error'));
      await Future<void>.value();
      expect(await result, isFalse);
    });

    test('replacing a permission waiter rejects only the stale attempt', () async {
      final gate = IosVpnPermissionGate();
      final oldPermission = Completer<bool?>();
      final currentPermission = Completer<bool?>();

      final oldResult = gate.prepare(() => oldPermission.future);
      final currentResult = gate.prepare(() => currentPermission.future);

      expect(await oldResult, isFalse);
      await _expectPending(currentResult);
      oldPermission.complete(true);
      currentPermission.complete(true);

      expect(await oldResult, isFalse);
      expect(await currentResult, isTrue);
    });

    test('cancelling an old waiter after replacement leaves the new waiter owned', () async {
      final gate = IosVpnPermissionGate();
      final oldPermission = Completer<bool?>();
      final currentPermission = Completer<bool?>();

      final oldResult = gate.prepare(() => oldPermission.future);
      final currentResult = gate.prepare(() => currentPermission.future);
      gate.cancel();

      expect(await oldResult, isFalse);
      expect(await currentResult, isFalse);
      oldPermission.complete(true);
      currentPermission.complete(true);
      await Future<void>.value();

      expect(await oldResult, isFalse);
      expect(await currentResult, isFalse);
    });
  });
}

Future<void> _expectPending<T>(Future<T> future) async {
  var completed = false;
  unawaited(future.then<void>((_) => completed = true));
  await Future<void>.value();
  expect(completed, isFalse, reason: 'the permission future must remain pending until its owner decides');
}
