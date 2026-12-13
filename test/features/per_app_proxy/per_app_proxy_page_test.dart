import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:marten/core/localization/translations.dart';
import 'package:marten/core/preferences/preferences_provider.dart';
import 'package:marten/features/per_app_proxy/data/installed_app_catalog.dart';
import 'package:marten/features/per_app_proxy/model/app_package_info.dart';
import 'package:marten/features/per_app_proxy/model/per_app_proxy_mode.dart';
import 'package:marten/features/per_app_proxy/model/pkg_flag.dart';
import 'package:marten/features/per_app_proxy/overview/per_app_proxy_notifier.dart';
import 'package:marten/features/per_app_proxy/overview/per_app_proxy_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('installed app icon cache coalesces requests and reuses revisited icons', () async {
    const channel = MethodChannel('app.marten.client/platform');
    final response = Completer<Uint8List?>();
    var iconRequests = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) {
      expect(call.method, 'get_package_icon');
      expect(call.arguments, {'packageName': 'com.example.icon'});
      iconRequests++;
      return response.future;
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
    });

    final cache = InstalledAppIconCache();
    final firstRequest = cache.load('com.example.icon');
    final concurrentRequest = cache.load('com.example.icon');
    await Future<void>.delayed(Duration.zero);
    expect(iconRequests, 1, reason: 'rows requesting one icon concurrently share the channel fetch');

    final icon = Uint8List.fromList([1, 2, 3]);
    response.complete(icon);
    expect(await firstRequest, orderedEquals(icon));
    expect(await concurrentRequest, orderedEquals(icon));
    expect(await cache.load('com.example.icon'), orderedEquals(icon));
    expect(iconRequests, 1, reason: 'a revisited row uses its cached icon');
  });

  test('split tunneling localization strings are explicit for en and ru source locales', () {
    final en = _localeSource('en');
    final ru = _localeSource('ru');

    expect(_valueAt(en, const ['pages', 'settings', 'routing', 'perAppProxy', 'title']), equals('Split tunneling'));
    expect(
      _valueAt(ru, const ['pages', 'settings', 'routing', 'perAppProxy', 'title']),
      equals('Раздельное туннелирование'),
    );

    expect(_valueAt(en, const ['pages', 'settings', 'routing', 'perAppProxy', 'currentMode']), equals('Current mode'));
    expect(_valueAt(ru, const ['pages', 'settings', 'routing', 'perAppProxy', 'currentMode']), equals('Текущий режим'));

    expect(_valueAt(en, const ['pages', 'settings', 'routing', 'perAppProxy', 'modes', 'all']), equals('All apps'));
    expect(
      _valueAt(ru, const ['pages', 'settings', 'routing', 'perAppProxy', 'modes', 'all']),
      equals('Все приложения'),
    );
    expect(
      _valueAt(en, const ['pages', 'settings', 'routing', 'perAppProxy', 'modes', 'proxy']),
      equals('Selected apps only'),
    );
    expect(
      _valueAt(ru, const ['pages', 'settings', 'routing', 'perAppProxy', 'modes', 'proxy']),
      equals('Только выбранные'),
    );
    expect(
      _valueAt(en, const ['pages', 'settings', 'routing', 'perAppProxy', 'modes', 'bypass']),
      equals('All except selected'),
    );
    expect(
      _valueAt(ru, const ['pages', 'settings', 'routing', 'perAppProxy', 'modes', 'bypass']),
      equals('Кроме выбранных'),
    );

    expect(
      _valueAt(en, const ['pages', 'settings', 'routing', 'perAppProxy', 'modes', 'allMsg']),
      equals('All apps use the VPN.'),
    );
    expect(
      _valueAt(en, const ['pages', 'settings', 'routing', 'perAppProxy', 'modes', 'proxyMsg']),
      equals('Selected apps use the VPN. Other apps connect without a VPN.'),
    );
    expect(
      _valueAt(en, const ['pages', 'settings', 'routing', 'perAppProxy', 'modes', 'bypassMsg']),
      equals('Selected apps connect without a VPN. Other apps use the VPN.'),
    );
    expect(
      _valueAt(ru, const ['pages', 'settings', 'routing', 'perAppProxy', 'modes', 'allMsg']),
      equals('Все приложения используют VPN.'),
    );
    expect(
      _valueAt(ru, const ['pages', 'settings', 'routing', 'perAppProxy', 'modes', 'proxyMsg']),
      equals('Выбранные приложения используют VPN. Остальные подключаются без VPN.'),
    );
    expect(
      _valueAt(ru, const ['pages', 'settings', 'routing', 'perAppProxy', 'modes', 'bypassMsg']),
      equals('Выбранные приложения подключаются без VPN. Остальные используют VPN.'),
    );
  });

  test('app visibility defaults to launcher apps and opts into system and non-launcher apps', () {
    const launcher = AppPackageInfo(
      packageName: 'com.example.launcher',
      name: 'Launcher',
      isSystemApp: false,
      hasLauncher: true,
    );
    const systemLauncher = AppPackageInfo(
      packageName: 'com.example.system',
      name: 'System app',
      isSystemApp: true,
      hasLauncher: true,
    );
    const nonLauncher = AppPackageInfo(
      packageName: 'com.example.service',
      name: 'Background service',
      isSystemApp: false,
      hasLauncher: false,
    );

    expect(launcher.isVisible(showAll: false), isTrue);
    expect(systemLauncher.isVisible(showAll: false), isFalse);
    expect(nonLauncher.isVisible(showAll: false), isFalse);
    expect(systemLauncher.isVisible(showAll: true), isTrue);
    expect(nonLauncher.isVisible(showAll: true), isTrue);
  });

  testWidgets('visibility toggle preserves search and selection while reusing metadata and loading row icons lazily', (
    tester,
  ) async {
    const channel = MethodChannel('app.marten.client/platform');
    const installedApps = [
      {'package-name': 'com.example.selected', 'name': 'Selected app', 'is-system-app': false, 'has-launcher': true},
      {'package-name': 'com.example.system', 'name': 'System utility', 'is-system-app': true, 'has-launcher': true},
      {'package-name': 'com.example.service', 'name': 'Hidden service', 'is-system-app': false, 'has-launcher': false},
    ];
    final iconBytes = Uint8List.fromList(
      base64.decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jvS4AAAAASUVORK5CYII='),
    );
    final methodCalls = <MethodCall>[];
    final iconPackages = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      methodCalls.add(call);
      switch (call.method) {
        case 'get_installed_packages':
          return jsonEncode(installedApps);
        case 'get_package_icon':
          final arguments = call.arguments as Map<Object?, Object?>;
          final packageName = arguments['packageName']! as String;
          iconPackages.add(packageName);
          return iconBytes;
        default:
          throw MissingPluginException('unexpected platform method: ${call.method}');
      }
    });

    SharedPreferences.setMockInitialValues({'per_app_proxy_mode': 'exclude'});
    final preferences = await SharedPreferences.getInstance();
    final container = ProviderContainer(
      overrides: [
        sharedPreferencesProvider.overrideWith((_) => Future.value(preferences)),
        translationsProvider.overrideWith((_) => Translations()),
        PerAppProxyProvider(
          AppProxyMode.exclude,
        ).overrideWith(() => _FixedPerAppProxyNotifier({'com.example.selected': PkgFlag.userSelection.value})),
      ],
    );
    await container.read(sharedPreferencesProvider.future);
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
      container.dispose();
    });

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: PerAppProxyPage()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Selected app'), findsOneWidget);
    expect(find.text('System utility'), findsNothing);
    expect(find.text('Hidden service'), findsNothing);
    expect(iconPackages, ['com.example.selected']);
    expect(methodCalls.where((call) => call.method == 'get_installed_packages'), hasLength(1));
    expect(await container.read(installedAppCatalogProvider.future), hasLength(installedApps.length));
    expect(methodCalls.where((call) => call.method == 'get_installed_packages'), hasLength(1));

    await tester.tap(find.byIcon(FluentIcons.search_24_regular));
    await tester.pumpAndSettle();
    final searchField = find.byType(TextFormField);
    await tester.enterText(searchField, 'System utility');
    await tester.pumpAndSettle();
    final systemRow = find.byKey(const ValueKey('com.example.system'));
    expect(systemRow, findsNothing);

    await tester.tap(find.byType(ChoiceChip));
    await tester.pumpAndSettle();
    expect(systemRow, findsOneWidget);
    expect(iconPackages, contains('com.example.system'));
    expect(
      find.text('Hidden service'),
      findsNothing,
      reason: 'the search query remains applied after widening visibility',
    );

    await tester.enterText(searchField, '');
    await tester.pumpAndSettle();
    final selectedTile = find.ancestor(of: find.text('Selected app'), matching: find.byType(CheckboxListTile));
    expect(tester.widget<CheckboxListTile>(selectedTile).value, isTrue);
    expect(find.text('Hidden service'), findsOneWidget);
    expect(iconPackages, contains('com.example.service'));
    expect(methodCalls.where((call) => call.method == 'get_installed_packages'), hasLength(1));
  });

  test('per-app proxy page shows a visible current-mode summary', () {
    final source = File('lib/features/per_app_proxy/overview/per_app_proxy_page.dart').readAsStringSync();
    final bodySummary = _bodyBetween(source, 'body: Column(', 'child: displayedApps.when(');

    expect(
      bodySummary.contains('currentMode.present(t).title'),
      isTrue,
      reason: 'summary should expose current mode title',
    );
    expect(
      bodySummary.contains('currentMode.present(t).message'),
      isTrue,
      reason: 'current mode summary should include the persistent message in the body',
    );
  });

  test('settings split tunneling tile shows current mode as ListTile subtitle', () {
    final source = File('lib/features/settings/overview/settings_page.dart').readAsStringSync();
    final androidTile = _bodyBetween(
      source,
      'if (PlatformUtils.isAndroid)',
      'SettingsSection(\n              title: t.pages.settings.dns.title,',
    );

    expect(androidTile, contains('subtitle:'));
    expect(androidTile, contains('present(t).message'));
  });
}

Map<String, Object?> _localeSource(String locale) {
  final decoded = jsonDecode(File('assets/translations/$locale.i18n.json').readAsStringSync());
  if (decoded is! Map<String, Object?>) {
    fail('locale source is not a valid map: $locale');
  }
  return decoded;
}

String _valueAt(Map<String, Object?> source, List<String> keys) {
  Object? cursor = source;
  for (final key in keys) {
    if (cursor is! Map<String, Object?>) {
      fail('path missing node $key');
    }
    cursor = cursor[key];
  }
  if (cursor is! String) {
    fail('path is not localized string: ${keys.join('.')}');
  }
  return cursor;
}

String _bodyBetween(String source, String startMarker, String endMarker) {
  final start = source.indexOf(startMarker);
  expect(start, isNonNegative, reason: 'missing body start marker $startMarker');
  final end = source.indexOf(endMarker, start + startMarker.length);
  expect(end, isNonNegative, reason: 'missing body end marker $endMarker');
  return source.substring(start, end);
}

class _FixedPerAppProxyNotifier extends PerAppProxy {
  _FixedPerAppProxyNotifier(this.packages);

  final Map<String, int> packages;

  @override
  Stream<Map<String, int>> build(AppProxyMode? mode) => Stream.value(packages);
}
