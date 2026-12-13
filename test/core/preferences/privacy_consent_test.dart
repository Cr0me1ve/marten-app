import 'package:flutter_test/flutter_test.dart';
import 'package:marten/core/analytics/analytics_controller.dart';
import 'package:marten/core/preferences/privacy_consent.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('privacy disclosure consent', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    test('requires acknowledgement of the current disclosure version', () async {
      final preferences = await SharedPreferences.getInstance();

      expect(privacyDisclosureVersion, 1);
      expect(hasAcceptedPrivacyDisclosure(preferences), isFalse);

      await preferences.setInt(privacyDisclosureVersionPrefKey, privacyDisclosureVersion);

      expect(hasAcceptedPrivacyDisclosure(preferences), isTrue);
    });

    test('does not accept stale or future disclosure versions', () async {
      SharedPreferences.setMockInitialValues({privacyDisclosureVersionPrefKey: privacyDisclosureVersion - 1});
      var preferences = await SharedPreferences.getInstance();
      expect(hasAcceptedPrivacyDisclosure(preferences), isFalse);

      SharedPreferences.setMockInitialValues({privacyDisclosureVersionPrefKey: privacyDisclosureVersion + 1});
      preferences = await SharedPreferences.getInstance();
      expect(hasAcceptedPrivacyDisclosure(preferences), isFalse);
    });

    test('fails closed when the stored disclosure version has the wrong type', () async {
      SharedPreferences.setMockInitialValues({privacyDisclosureVersionPrefKey: '1'});
      final preferences = await SharedPreferences.getInstance();

      expect(hasAcceptedPrivacyDisclosure(preferences), isFalse);
    });
  });

  group('optional diagnostics consent', () {
    test('requires current disclosure, explicit versioned consent, and enabled preference', () async {
      SharedPreferences.setMockInitialValues({enableAnalyticsPrefKey: true});
      final preferences = await SharedPreferences.getInstance();
      expect(hasCrashReportingConsent(preferences), isFalse, reason: 'legacy opt-in alone is not consent');

      await preferences.setInt(privacyDisclosureVersionPrefKey, privacyDisclosureVersion);
      expect(hasCrashReportingConsent(preferences), isFalse, reason: 'the current crash-reporting choice is required');

      await preferences.setInt(crashReportingConsentVersionPrefKey, privacyDisclosureVersion);
      expect(hasCrashReportingConsent(preferences), isTrue);

      await preferences.setBool(enableAnalyticsPrefKey, false);
      expect(hasCrashReportingConsent(preferences), isFalse, reason: 'an explicit opt-out remains authoritative');
    });

    test('rejects stale consent even when the legacy setting is enabled', () async {
      SharedPreferences.setMockInitialValues({
        privacyDisclosureVersionPrefKey: privacyDisclosureVersion,
        crashReportingConsentVersionPrefKey: privacyDisclosureVersion - 1,
        enableAnalyticsPrefKey: true,
      });
      final preferences = await SharedPreferences.getInstance();

      expect(hasCrashReportingConsent(preferences), isFalse);
    });

    test('fails closed for malformed consent values', () async {
      SharedPreferences.setMockInitialValues({
        privacyDisclosureVersionPrefKey: privacyDisclosureVersion,
        crashReportingConsentVersionPrefKey: '1',
        enableAnalyticsPrefKey: 'true',
      });
      final preferences = await SharedPreferences.getInstance();

      expect(hasCrashReportingConsent(preferences), isFalse);
    });
  });

  group('subscription push consent', () {
    test('requires current disclosure and an explicit enabled choice', () async {
      SharedPreferences.setMockInitialValues({subscriptionPushConsentPrefKey: true});
      final preferences = await SharedPreferences.getInstance();
      expect(hasSubscriptionPushConsent(preferences), isFalse, reason: 'push is not enabled before disclosure');

      await preferences.setInt(privacyDisclosureVersionPrefKey, privacyDisclosureVersion);
      expect(hasSubscriptionPushConsent(preferences), isTrue);

      await preferences.setBool(subscriptionPushConsentPrefKey, false);
      expect(hasSubscriptionPushConsent(preferences), isFalse);
    });

    test('defaults to off for a clean install and for legacy preference state', () async {
      SharedPreferences.setMockInitialValues({});
      var preferences = await SharedPreferences.getInstance();
      expect(hasSubscriptionPushConsent(preferences), isFalse);

      SharedPreferences.setMockInitialValues({enableAnalyticsPrefKey: true});
      preferences = await SharedPreferences.getInstance();
      expect(hasSubscriptionPushConsent(preferences), isFalse);
    });

    test('fails closed when the stored push choice has the wrong type', () async {
      SharedPreferences.setMockInitialValues({
        privacyDisclosureVersionPrefKey: privacyDisclosureVersion,
        subscriptionPushConsentPrefKey: 'true',
      });
      final preferences = await SharedPreferences.getInstance();

      expect(hasSubscriptionPushConsent(preferences), isFalse);
    });
  });
}
