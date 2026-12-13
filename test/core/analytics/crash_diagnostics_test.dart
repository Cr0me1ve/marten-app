import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marten/core/analytics/crash_diagnostics.dart';

void main() {
  const channel = MethodChannel('app.marten.client/platform');

  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
  });

  test('combines native coverage, local reporter status, and the last admitted phase', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'get_crash_diagnostics');
      return 'MARTEN_CRASH_DIAGNOSTICS schema=1 collection=enabled history_status=available count=0';
    });
    await CrashDiagnostics.notePhase('export_test_phase');

    final snapshot = await CrashDiagnostics.snapshot(isAndroid: true);

    expect(snapshot, contains('MARTEN_CRASH_DIAGNOSTICS schema=1'));
    expect(snapshot, contains('MARTEN_FLUTTER_REPORTING'));
    expect(snapshot, contains('delivery_scope=sdk_acceptance'));
    expect(snapshot, contains('server_receipt=unknown'));
    expect(snapshot, contains('MARTEN_REPORTING_ATTEMPT phase=export_test_phase'));
    expect(snapshot, contains('timestamp_ms='));
  });

  test('redacts private native fields before the snapshot is exportable', () async {
    const privateValues = <String>[
      'crash.private.example',
      'private-token',
      'private-access-token',
      'authorization=Bearer-private-token',
      'person@example.com',
      '192.0.2.10',
      '550e8400-e29b-41d4-a716-446655440000',
    ];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'get_crash_diagnostics');
      return 'MARTEN_CRASH_DIAGNOSTICS schema=1 history_status=available '
          'endpoint=https://crash.private.example/sub/private-token?access_token=private-access-token '
          'authorization=Bearer-private-token person@example.com 192.0.2.10 '
          '550e8400-e29b-41d4-a716-446655440000';
    });

    final snapshot = await CrashDiagnostics.snapshot(isAndroid: true);

    for (final privateValue in privateValues) {
      expect(snapshot, isNot(contains(privateValue)), reason: privateValue);
    }
    expect(snapshot, contains('MARTEN_CRASH_DIAGNOSTICS schema=1 history_status=available'));
    expect(snapshot, contains('[redacted]'));
  });

  test('uses privacy-safe fallback when native snapshot is unavailable', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) {
      throw PlatformException(
        code: 'unavailable',
        message:
            'https://secret.example.com/sub/private-token?access_token=private-access-token '
            'person@example.com 198.51.100.7 exception=https://error.private.example/private-message',
      );
    });

    final snapshot = await CrashDiagnostics.snapshot(isAndroid: true);

    expect(snapshot, contains('MARTEN_CRASH_DIAGNOSTICS schema=1 history_status=unavailable'));
    expect(snapshot, contains('MARTEN_FLUTTER_REPORTING'));
    expect(snapshot, isNot(contains('secret.example.com')));
    expect(snapshot, isNot(contains('private-token')));
    expect(snapshot, isNot(contains('private-access-token')));
    expect(snapshot, isNot(contains('person@example.com')));
    expect(snapshot, isNot(contains('198.51.100.7')));
    expect(snapshot, isNot(contains('error.private.example')));
    expect(snapshot, isNot(contains('private-message')));
  });

  test('snapshot failures stay inside diagnostics and the local phase remains available', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) {
      throw PlatformException(
        code: 'diagnostic-write-failed',
        message: 'https://native.private.example/device/private-id?token=private-token',
      );
    });

    await expectLater(CrashDiagnostics.notePhase('startup_complete'), completes);
    final snapshot = await CrashDiagnostics.snapshot(isAndroid: true);

    expect(snapshot, contains('history_status=unavailable'));
    expect(snapshot, contains('phase=startup_complete'));
    expect(snapshot, isNot(contains('native.private.example')));
    expect(snapshot, isNot(contains('private-id')));
    expect(snapshot, isNot(contains('private-token')));
  });

  test('returns no native diagnostics for other platforms', () async {
    var invoked = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      invoked = true;
      return 'should not be read';
    });

    expect(await CrashDiagnostics.snapshot(isAndroid: false), isEmpty);
    expect(invoked, isFalse);
  });
}
