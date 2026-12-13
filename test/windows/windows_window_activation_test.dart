import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yaml/yaml.dart';

void main() {
  test('Windows tray activation is intercepted before Flutter plugin dispatch', () {
    final lock = loadYaml(File('pubspec.lock').readAsStringSync()) as YamlMap;
    final packages = lock['packages'] as YamlMap;
    final trayManager = packages['tray_manager'] as YamlMap;
    expect(trayManager['version'], '0.5.0');

    final cmake = File('windows/runner/CMakeLists.txt').readAsStringSync();
    expect(cmake, contains('"window_activation.cpp"'));

    final activation = File('windows/runner/window_activation.cpp').readAsStringSync();
    expect(
      RegExp(r'message\s*!=\s*WM_USER\s*\+\s*1\s*\|\|\s*event\s*!=\s*WM_LBUTTONUP').hasMatch(activation),
      isTrue,
      reason: 'tray_manager 0.5.0 left-click callback must match the native tray protocol',
    );

    final flutterWindow = File('windows/runner/flutter_window.cpp').readAsStringSync();
    const trayInterception = 'marten::HandleTrayWindowActivation(hwnd, message, lparam)';
    const pluginDispatch = 'flutter_controller_->HandleTopLevelWindowProc';
    final interceptionOffset = flutterWindow.indexOf(trayInterception);
    final pluginDispatchOffset = flutterWindow.indexOf(pluginDispatch);

    expect(interceptionOffset, isNonNegative);
    expect(pluginDispatchOffset, isNonNegative);
    if (interceptionOffset < 0 || pluginDispatchOffset < 0) return;

    expect(pluginDispatchOffset, greaterThan(interceptionOffset));
    expect(
      flutterWindow.substring(interceptionOffset, pluginDispatchOffset),
      contains('return 0;'),
      reason: 'matching tray activation must be consumed before plugin dispatch',
    );
  });

  test('existing-window shortcut requests activation before delivering an app link', () {
    final source = File('windows/runner/main.cpp').readAsStringSync();
    final activation = _sourceSection(source, 'bool ActivateRunningMarten()', '}  // namespace');
    final activationRequest = activation.indexOf('marten::RequestWindowActivation(window)');
    final appLinkDelivery = activation.indexOf('SendAppLink(window)');

    expect(activation, isNotEmpty);
    expect(activationRequest, isNonNegative);
    expect(appLinkDelivery, greaterThan(activationRequest));
  });

  test('Dart tray icon callback shows Windows without waiting on network futures', () {
    final source = File('lib/features/system_tray/notifier/system_tray_notifier.dart').readAsStringSync();
    final callback = _sourceSection(
      source,
      'Future<void> onTrayIconMouseDown()',
      'Future<void> onTrayIconRightMouseDown()',
    );
    final activeCallback = callback.split('\n').map((line) => line.replaceFirst(RegExp(r'//.*$'), '')).join('\n');
    final awaitedExpressions = RegExp(
      r'await\s+([^;]+);',
    ).allMatches(activeCallback).map((match) => match.group(1)!.trim()).toList();
    const windowsCondition = 'if (PlatformUtils.isWindows) {';
    final windowsConditionOffset = activeCallback.indexOf(windowsCondition);
    final windowsShowOffset = activeCallback.indexOf('await window.show();');
    final windowsReturnOffset = activeCallback.indexOf('return;', windowsShowOffset);
    final otherPlatformToggleOffset = activeCallback.indexOf('await window.showOrHide();', windowsReturnOffset);

    expect(callback, isNotEmpty);
    expect(awaitedExpressions, ['window.show()', 'window.showOrHide()']);
    expect(windowsConditionOffset, isNonNegative);
    expect(windowsShowOffset, greaterThan(windowsConditionOffset));
    expect(windowsReturnOffset, greaterThan(windowsShowOffset));
    expect(otherPlatformToggleOffset, greaterThan(windowsReturnOffset));
    expect(activeCallback, isNot(contains('connectionNotifierProvider')));
    expect(activeCallback, isNot(contains('activeProxyNotifierProvider')));
    expect(activeCallback, isNot(contains('toggleConnection')));
    expect(activeCallback, isNot(contains('.timeout(')));
  });
}

String _sourceSection(String source, String startMarker, String endMarker) {
  final start = source.indexOf(startMarker);
  final end = source.indexOf(endMarker, start < 0 ? 0 : start + startMarker.length);
  if (start < 0 || end < 0) return '';
  return source.substring(start, end);
}
