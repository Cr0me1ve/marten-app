import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('persistent desktop protection releases only after explicit cleanup succeeds', () {
    final source = File('lib/features/connection/notifier/connection_notifier.dart').readAsStringSync();
    final manualDisconnect = _sourceSection(
      source,
      'Future<void> _disconnectFromManualCommand() async {',
      '\n  Future<void> _settleManualDisconnectInput()',
    );
    final abortCleanup = _sourceSection(
      source,
      'Future<void> _disconnectAfterAbort(int token) async {',
      '\n  Future<void> _handleTurncoatConnectTimeout()',
    );
    final protectionDisconnect = _sourceSection(
      source,
      'Future<void> disconnectDesktopProtection() async {',
      '\n  Future<bool> _releaseDesktopProtectionAfterUserStop()',
    );

    final manualStopResult = manualDisconnect.indexOf('disconnectSucceeded = await _disconnect();');
    final manualRelease = manualDisconnect.indexOf(
      'if (disconnectSucceeded) disconnectSucceeded = await _releaseDesktopProtectionAfterUserStop();',
      manualStopResult,
    );
    expect(manualStopResult, greaterThanOrEqualTo(0));
    expect(
      manualRelease,
      greaterThan(manualStopResult),
      reason: 'a core stop failure must keep the persistent deny policy armed',
    );
    expect(protectionDisconnect, contains('if (usesWindowsVpnLifecycle) {'));
    expect(protectionDisconnect, contains('await _stopWindowsSession();'));
    expect(protectionDisconnect, contains('await _disconnectFromManualCommand();'));

    final abortStopResult = abortCleanup.indexOf('var disconnectSucceeded = await _disconnect(showError: false)');
    final awaitStartingRequest = abortCleanup.indexOf('await _singleStart.waitForCurrent();', abortStopResult);
    final currentAbortCheck = abortCleanup.indexOf('if (_abortToken != token) return;', awaitStartingRequest);
    final abortRelease = abortCleanup.indexOf('_releaseDesktopProtectionAfterUserStop()', currentAbortCheck);
    expect(abortStopResult, greaterThanOrEqualTo(0));
    expect(awaitStartingRequest, greaterThan(abortStopResult));
    expect(currentAbortCheck, greaterThan(awaitStartingRequest));
    expect(
      abortRelease,
      greaterThan(currentAbortCheck),
      reason: 'an explicit abort must wait for stale start work to finish and release only for the current stop intent',
    );

    final releaseCallCount = RegExp(r'await _releaseDesktopProtectionAfterUserStop\(\)').allMatches(source).length;
    expect(
      releaseCallCount,
      3,
      reason: 'automatic restart/crash cleanup must preserve persistent protection for an explicit user release',
    );
  });

  test('an explicit disable remains available after a failed or missing profile', () {
    final source = File('lib/features/connection/notifier/connection_notifier.dart').readAsStringSync();
    final abort = _sourceSection(
      source,
      'Future<void> abortConnection() async {',
      '\n  /// Also available after a crash/failed Connect',
    );
    final explicitDisable = _sourceSection(
      source,
      'Future<void> disconnectDesktopProtection() async {',
      '\n  Future<bool> _releaseDesktopProtectionAfterUserStop()',
    );

    expect(
      abort,
      contains(
        'if (windowsVpnProtection.requiresProxy || macosVpnProtection.canDisableProtection) {\n'
        '        await disconnectDesktopProtection();\n'
        '      }',
      ),
    );
    expect(explicitDisable, contains('if (usesWindowsVpnLifecycle) {'));
    expect(explicitDisable, contains('await _stopWindowsSession();'));
    expect(explicitDisable, contains('} else if (Platform.isMacOS) {'));
    expect(explicitDisable, contains('await _disconnectFromManualCommand();'));
  });

  test('a failed desktop protection release keeps terminal failure visible and shows localized recovery guidance', () {
    final source = File('lib/features/connection/notifier/connection_notifier.dart').readAsStringSync();
    final release = _sourceSection(
      source,
      'Future<bool> _releaseDesktopProtectionAfterUserStop() async {',
      '\n  final _singleStart = SingleCall();',
    );

    final failureBranch = release.indexOf('if (!released)');
    final terminalFailure = release.indexOf("state = const AsyncData(", failureBranch);
    final alert = release.indexOf(
      'dialog.showCustomAlert(message: t.connection.protectionReleaseFailed)',
      terminalFailure,
    );

    expect(failureBranch, greaterThanOrEqualTo(0));
    expect(terminalFailure, greaterThan(failureBranch));
    expect(
      release.indexOf("ConnectionFailure.unexpected('VPN protection could not be released')", terminalFailure),
      greaterThan(terminalFailure),
    );
    expect(alert, greaterThan(terminalFailure));
    expect(release, contains('return released;'));
  });
}

String _sourceSection(String source, String startMarker, String endMarker) {
  final start = source.indexOf(startMarker);
  final end = source.indexOf(endMarker, start < 0 ? 0 : start + startMarker.length);
  if (start < 0 || end < 0) return '';
  return source.substring(start, end);
}
