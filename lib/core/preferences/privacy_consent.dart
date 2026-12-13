import 'package:marten/utils/platform_utils.dart';
import 'package:shared_preferences/shared_preferences.dart';

const iosFirebaseEnabled = bool.fromEnvironment('MARTEN_IOS_FIREBASE');

bool get isFirebaseDisabledOnIOS => PlatformUtils.isIOS && !iosFirebaseEnabled;

const privacyDisclosureVersion = 1;
const privacyDisclosureVersionPrefKey = 'privacy_disclosure_version';
const crashReportingConsentVersionPrefKey = 'crash_reporting_consent_version';
const subscriptionPushConsentPrefKey = 'subscription_push_consent';

bool hasAcceptedPrivacyDisclosure(SharedPreferences preferences) =>
    preferences.get(privacyDisclosureVersionPrefKey) == privacyDisclosureVersion;

// The legacy default-on flag is never evidence of informed consent.
bool hasCrashReportingConsent(SharedPreferences preferences) =>
    !isFirebaseDisabledOnIOS &&
    hasAcceptedPrivacyDisclosure(preferences) &&
    preferences.get(crashReportingConsentVersionPrefKey) == privacyDisclosureVersion &&
    preferences.get('enable_analytics') == true;

bool hasSubscriptionPushConsent(SharedPreferences preferences) =>
    !isFirebaseDisabledOnIOS &&
    hasAcceptedPrivacyDisclosure(preferences) &&
    preferences.get(subscriptionPushConsentPrefKey) == true;
