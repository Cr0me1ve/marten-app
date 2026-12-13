import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:marten/core/analytics/analytics_controller.dart';
import 'package:marten/core/localization/translations.dart';
import 'package:marten/core/preferences/preferences_provider.dart';
import 'package:marten/core/preferences/privacy_consent.dart';
import 'package:marten/features/intro/widget/intro_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('iOS exposes Firebase choices only when the build opts in', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final preferences = await SharedPreferences.getInstance();
    await _pumpIntroPage(tester, preferences, platform: TargetPlatform.iOS);

    expect(_optionalSwitches(tester), hasLength(iosFirebaseEnabled ? 2 : 0));
    expect(find.byKey(const Key('intro-diagnostics')), iosFirebaseEnabled ? findsOneWidget : findsNothing);
    expect(find.byKey(const Key('intro-push')), iosFirebaseEnabled ? findsOneWidget : findsNothing);
    expect(find.text('Your connection. Your data. Your choice.'), findsOneWidget);
    expect(find.byKey(const Key('intro-acknowledgement')), findsOneWidget);
    expect(_startButton(tester).onPressed, isNull);
    expect(preferences.getInt(privacyDisclosureVersionPrefKey), isNull);
    if (!iosFirebaseEnabled) {
      expect(find.textContaining('Firebase'), findsNothing);
    }

    await _tapDisclosureAcknowledgement(tester);

    expect(_startButton(tester).onPressed, isNotNull);
    expect(preferences.getInt(privacyDisclosureVersionPrefKey), isNull, reason: 'privacy is saved only on Start');
  });

  testWidgets('optional choices start off and Start stays disabled until acknowledgement', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final preferences = await SharedPreferences.getInstance();
    await _pumpIntroPage(tester, preferences);

    final switches = _optionalSwitches(tester);
    expect(switches, hasLength(2));
    expect(switches.map((tile) => tile.value), everyElement(isFalse));
    expect(_startButton(tester).onPressed, isNull);
    expect(preferences.getInt(privacyDisclosureVersionPrefKey), isNull);
    expect(preferences.getInt(crashReportingConsentVersionPrefKey), isNull);
    expect(preferences.getBool(subscriptionPushConsentPrefKey), isNull);

    await _tapDisclosureAcknowledgement(tester);

    expect(_startButton(tester).onPressed, isNotNull);
    expect(preferences.getInt(privacyDisclosureVersionPrefKey), isNull, reason: 'choices are saved only on Start');
    expect(preferences.getBool(subscriptionPushConsentPrefKey), isNull, reason: 'choices are saved only on Start');
  });

  testWidgets('Start persists diagnostics consent for the next launch', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final preferences = await SharedPreferences.getInstance();
    await _pumpIntroPage(tester, preferences);

    await _tapKey(tester, 'intro-diagnostics');
    await tester.pump();
    await _tapDisclosureAcknowledgement(tester);
    expect(preferences.getInt(privacyDisclosureVersionPrefKey), isNull);
    expect(preferences.getBool(subscriptionPushConsentPrefKey), isNull);

    await _tapKey(tester, 'intro-start');
    await tester.pumpAndSettle();

    expect(preferences.getBool('intro_completed'), isTrue);
    expect(preferences.getInt(privacyDisclosureVersionPrefKey), privacyDisclosureVersion);
    expect(preferences.getInt(crashReportingConsentVersionPrefKey), privacyDisclosureVersion);
    expect(preferences.getBool('enable_analytics'), isTrue);
    expect(preferences.getBool(subscriptionPushConsentPrefKey), isFalse);
    expect(hasCrashReportingConsent(preferences), isTrue);
    expect(hasSubscriptionPushConsent(preferences), isFalse);
  });

  testWidgets('Start persists subscription-push consent without enabling diagnostics', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final preferences = await SharedPreferences.getInstance();
    await _pumpIntroPage(tester, preferences);

    await _tapKey(tester, 'intro-push');
    await tester.pump();
    await _tapDisclosureAcknowledgement(tester);
    await _tapKey(tester, 'intro-start');
    await tester.pumpAndSettle();

    expect(preferences.getInt(privacyDisclosureVersionPrefKey), privacyDisclosureVersion);
    expect(readCrashReportingEnabledPreference(preferences), isFalse);
    expect(preferences.getInt(crashReportingConsentVersionPrefKey), isNull);
    expect(preferences.getBool(subscriptionPushConsentPrefKey), isTrue);
  });

  testWidgets('Start persists explicit opt-outs as disabled', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final preferences = await SharedPreferences.getInstance();
    await _pumpIntroPage(tester, preferences);
    await _tapDisclosureAcknowledgement(tester);

    await _tapKey(tester, 'intro-start');
    await tester.pumpAndSettle();

    expect(preferences.getInt(privacyDisclosureVersionPrefKey), privacyDisclosureVersion);
    expect(readCrashReportingEnabledPreference(preferences), isFalse);
    expect(preferences.getInt(crashReportingConsentVersionPrefKey), isNull);
    expect(preferences.getBool(subscriptionPushConsentPrefKey), isFalse);
  });
}

Future<void> _pumpIntroPage(
  WidgetTester tester,
  SharedPreferences preferences, {
  TargetPlatform platform = TargetPlatform.android,
}) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        translationsProvider.overrideWith((_) => Translations()),
        sharedPreferencesProvider.overrideWith((_) => preferences),
        analyticsControllerProvider.overrideWith(_TestAnalyticsController.new),
      ],
      child: MaterialApp(
        theme: ThemeData(platform: platform),
        home: const IntroPage(),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

List<SwitchListTile> _optionalSwitches(WidgetTester tester) =>
    tester.widgetList<SwitchListTile>(find.byType(SwitchListTile)).toList(growable: false);

FilledButton _startButton(WidgetTester tester) => tester.widget<FilledButton>(find.byKey(const Key('intro-start')));

Future<void> _tapDisclosureAcknowledgement(WidgetTester tester) async {
  final checkbox = find.byKey(const Key('intro-acknowledgement'));
  expect(checkbox, findsOneWidget);
  await tester.ensureVisible(checkbox);
  await tester.tap(checkbox);
  await tester.pump();
}

Future<void> _tapKey(WidgetTester tester, String key) async {
  final finder = find.byKey(Key(key));
  expect(finder, findsOneWidget);
  await tester.ensureVisible(finder);
  await tester.tap(finder);
  await tester.pump();
}

final class _TestAnalyticsController extends AnalyticsController {
  @override
  Future<bool> build() async => false;

  @override
  Future<void> disableAnalytics() async {
    await ref.read(sharedPreferencesProvider).requireValue.setBool(enableAnalyticsPrefKey, false);
  }

  @override
  Future<void> ensureInitialized({bool refreshNativeReports = false}) async {}
}
