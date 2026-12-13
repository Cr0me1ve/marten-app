import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:marten/core/localization/translations.dart';
import 'package:marten/features/per_app_proxy/data/android_private_dns.dart';
import 'package:marten/features/per_app_proxy/model/per_app_proxy_mode.dart';
import 'package:marten/features/per_app_proxy/widget/per_app_proxy_mode_menu.dart';

void main() {
  test('native Private DNS modes are decoded conservatively', () {
    expect(PrivateDnsMode.fromNative('hostname'), PrivateDnsMode.hostname);
    expect(PrivateDnsMode.fromNative('automatic'), PrivateDnsMode.automatic);
    expect(PrivateDnsMode.fromNative('off'), PrivateDnsMode.off);
    expect(PrivateDnsMode.fromNative('unsupported'), PrivateDnsMode.unsupported);
    expect(PrivateDnsMode.fromNative(null), PrivateDnsMode.unknown);
    expect(PrivateDnsMode.fromNative('unexpected'), PrivateDnsMode.unknown);
    expect(PrivateDnsMode.fromNative(1), PrivateDnsMode.unknown);
  });

  testWidgets('entering include applies the selection and shows one localized hostname warning', (tester) async {
    var reads = 0;
    final translations = Translations();
    await tester.pumpWidget(
      _testApp(
        readMode: () async {
          reads++;
          return PrivateDnsMode.hostname;
        },
      ),
    );

    expect(reads, 0);
    await _selectMode(tester, PerAppProxyMode.include);

    final host = tester.state<_MenuHostState>(find.byType(_MenuHost));
    expect(host.mode, PerAppProxyMode.include);
    expect(host.changes, [PerAppProxyMode.include]);
    expect(reads, 1);
    expect(find.text(translations.pages.settings.routing.perAppProxy.privateDnsWarningTitle), findsOneWidget);
    expect(find.text(translations.pages.settings.routing.perAppProxy.privateDnsWarningMessage), findsOneWidget);
    expect(find.text(translations.common.ok), findsOneWidget);
    expect(find.byType(TextButton), findsOneWidget);

    await tester.tap(find.text(translations.common.ok));
    await tester.pumpAndSettle();
    expect(find.text(translations.pages.settings.routing.perAppProxy.privateDnsWarningTitle), findsNothing);
    expect(reads, 1);
  });

  for (final result in [
    PrivateDnsMode.automatic,
    PrivateDnsMode.off,
    PrivateDnsMode.unsupported,
    PrivateDnsMode.unknown,
  ]) {
    testWidgets('entering include does not warn when Private DNS is $result', (tester) async {
      var reads = 0;
      final translations = Translations();
      await tester.pumpWidget(
        _testApp(
          readMode: () async {
            reads++;
            return result;
          },
        ),
      );

      await _selectMode(tester, PerAppProxyMode.include);

      expect(tester.state<_MenuHostState>(find.byType(_MenuHost)).mode, PerAppProxyMode.include);
      expect(reads, 1);
      expect(find.text(translations.pages.settings.routing.perAppProxy.privateDnsWarningTitle), findsNothing);
    });
  }

  testWidgets('a Private DNS read failure does not block the mode change', (tester) async {
    final translations = Translations();
    await tester.pumpWidget(
      _testApp(
        readMode: () async => throw StateError('settings unavailable'),
      ),
    );

    await _selectMode(tester, PerAppProxyMode.include);

    expect(tester.state<_MenuHostState>(find.byType(_MenuHost)).mode, PerAppProxyMode.include);
    expect(find.text(translations.pages.settings.routing.perAppProxy.privateDnsWarningTitle), findsNothing);
  });

  testWidgets('Private DNS is read only for an actual transition into include', (tester) async {
    var reads = 0;
    await tester.pumpWidget(
      _testApp(
        initialMode: PerAppProxyMode.include,
        readMode: () async {
          reads++;
          return PrivateDnsMode.hostname;
        },
      ),
    );

    await _selectMode(tester, PerAppProxyMode.include);
    expect(reads, 0);
    expect(tester.state<_MenuHostState>(find.byType(_MenuHost)).changes, isEmpty);

    await tester.pumpWidget(
      _testApp(
        initialMode: PerAppProxyMode.off,
        readMode: () async {
          reads++;
          return PrivateDnsMode.hostname;
        },
      ),
    );
    await _selectMode(tester, PerAppProxyMode.exclude);
    expect(reads, 0);
    expect(tester.state<_MenuHostState>(find.byType(_MenuHost)).mode, PerAppProxyMode.exclude);
  });
}

Widget _testApp({
  PerAppProxyMode initialMode = PerAppProxyMode.off,
  required Future<PrivateDnsMode> Function() readMode,
}) {
  return ProviderScope(
    overrides: [
      translationsProvider.overrideWith((_) => Translations()),
      privateDnsModeReaderProvider.overrideWithValue(readMode),
    ],
    child: MaterialApp(home: Scaffold(body: _MenuHost(initialMode: initialMode))),
  );
}

Future<void> _selectMode(WidgetTester tester, PerAppProxyMode mode) async {
  await tester.tap(find.byType(PopupMenuButton<PerAppProxyMode>));
  await tester.pumpAndSettle();
  await tester.tap(
    find.byWidgetPredicate(
      (widget) => widget is PopupMenuItem<PerAppProxyMode> && widget.value == mode,
    ),
  );
  await tester.pumpAndSettle();
}

class _MenuHost extends StatefulWidget {
  const _MenuHost({required this.initialMode});

  final PerAppProxyMode initialMode;

  @override
  State<_MenuHost> createState() => _MenuHostState();
}

class _MenuHostState extends State<_MenuHost> {
  late PerAppProxyMode mode = widget.initialMode;
  final changes = <PerAppProxyMode>[];

  Future<void> _changeMode(PerAppProxyMode nextMode) async {
    changes.add(nextMode);
    setState(() => mode = nextMode);
  }

  @override
  Widget build(BuildContext context) => PerAppProxyModeMenu(mode: mode, onChanged: _changeMode);
}
