import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:marten/core/localization/translations.dart';
import 'package:marten/core/preferences/general_preferences.dart';
import 'package:marten/core/preferences/preferences_provider.dart';
import 'package:marten/core/preferences/privacy_consent.dart';
import 'package:marten/features/common/general_pref_tiles.dart';
import 'package:marten/features/profile/notifier/subscription_push_refresh.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('push preference updates persist and notify the refresh service', (tester) async {
    SharedPreferences.setMockInitialValues({
      privacyDisclosureVersionPrefKey: privacyDisclosureVersion,
      subscriptionPushConsentPrefKey: false,
    });
    final preferences = await SharedPreferences.getInstance();
    final messaging = _RecordingMessaging();
    var initializerCalls = 0;
    SubscriptionPushRefreshService? service;

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          translationsProvider.overrideWith((_) => Translations()),
          sharedPreferencesProvider.overrideWith((_) => preferences),
          subscriptionPushRefreshServiceProvider.overrideWith((ref) {
            final created = SubscriptionPushRefreshService(
              ref,
              messaging: messaging,
              firebaseInitializer: ({bool debug = false}) async {
                initializerCalls++;
                return false;
              },
              isMobile: true,
              isIOS: false,
            );
            service = created;
            ref.listen(Preferences.subscriptionPushConsent, (_, _) => created.applyConsent());
            ref.listen(Preferences.privacyDisclosure, (_, _) => created.applyConsent());
            ref.onDispose(created.dispose);
            return created;
          }),
        ],
        child: const MaterialApp(home: Scaffold(body: SubscriptionPushConsentPrefTile())),
      ),
    );
    await tester.pumpAndSettle();

    SwitchListTile tile() => tester.widget<SwitchListTile>(find.byType(SwitchListTile));

    expect(tile().value, isFalse);
    expect(service, isNull, reason: 'the service is constructed only when a preference changes');

    await tester.tap(find.byType(SwitchListTile));
    await tester.pumpAndSettle();

    expect(preferences.getBool(subscriptionPushConsentPrefKey), isTrue);
    expect(tile().value, isTrue);
    expect(service, isNotNull);
    expect(initializerCalls, 1, reason: 'granting consent asks the service to initialize');
    expect(messaging.configureCalls, 0, reason: 'Firebase readiness was declined by the fake initializer');

    await tester.tap(find.byType(SwitchListTile));
    await tester.pumpAndSettle();

    expect(preferences.getBool(subscriptionPushConsentPrefKey), isFalse);
    expect(tile().value, isFalse);
    expect(messaging.disableCalls, 1, reason: 'revoking consent disables messaging');
  });
}

final class _RecordingMessaging implements SubscriptionPushMessaging {
  int configureCalls = 0;
  int disableCalls = 0;

  @override
  Future<void> configure({required bool isIOS}) async {
    configureCalls++;
  }

  @override
  Future<void> disable() async {
    disableCalls++;
  }

  @override
  Future<String?> getToken() async => null;

  @override
  Stream<RemoteMessage> get messages => const Stream<RemoteMessage>.empty();

  @override
  Stream<String> get tokens => const Stream<String>.empty();
}
