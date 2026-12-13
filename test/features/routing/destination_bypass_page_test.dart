import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:marten/core/localization/translations.dart';
import 'package:marten/core/preferences/preferences_provider.dart';
import 'package:marten/features/profile/model/profile_entity.dart';
import 'package:marten/features/profile/overview/profiles_notifier.dart';
import 'package:marten/features/routing/overview/destination_bypass_page.dart';
import 'package:marten/features/settings/data/config_option_repository.dart';
import 'package:shared_preferences/shared_preferences.dart';

final class _FixedProfilesNotifier extends ProfilesNotifier {
  _FixedProfilesNotifier(this.profiles);

  final List<ProfileEntity> profiles;

  @override
  Stream<List<ProfileEntity>> build() {
    state = AsyncData(profiles);
    return Stream.value(profiles);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late SharedPreferences preferences;
  late ProviderContainer pageContainer;

  setUp(() async {
    SharedPreferences.setMockInitialValues({'bypass-domains': 'local.example', 'bypass-ip-cidrs': '192.0.2.1/24'});
    preferences = await SharedPreferences.getInstance();
  });

  ProfileEntity subscriptionProfile() => ProfileEntity.remote(
    id: 'subscription-profile',
    active: true,
    name: 'Subscription profile',
    url: 'https://example.test/profile',
    lastUpdate: DateTime.utc(2026),
    profileOverride: jsonEncode({
      'bypass-domains': ['locked.example', '*.locked.example.org'],
      'bypass-ip-cidrs': ['198.51.100.7'],
    }),
  );

  Future<void> pumpPage(WidgetTester tester, {List<ProfileEntity> profiles = const []}) async {
    pageContainer = ProviderContainer(
      overrides: [
        sharedPreferencesProvider.overrideWith((_) => Future.value(preferences)),
        translationsProvider.overrideWith((_) => Translations()),
        profilesNotifierProvider.overrideWith(() => _FixedProfilesNotifier(profiles)),
      ],
    );
    await pageContainer.read(sharedPreferencesProvider.future);
    addTearDown(pageContainer.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: pageContainer,
        child: const MaterialApp(home: DestinationBypassPage()),
      ),
    );
    await tester.pumpAndSettle();
  }

  ListTile tileFor(WidgetTester tester, String title) {
    final finder = find.ancestor(of: find.text(title), matching: find.byType(ListTile));
    expect(finder, findsOneWidget, reason: 'expected one ListTile titled "$title"');
    return tester.widget<ListTile>(finder);
  }

  testWidgets('local lists are editable while selected subscription entries stay locked', (tester) async {
    final labels = Translations().pages.settings.routing.destinationBypass;
    await pumpPage(tester, profiles: [subscriptionProfile()]);

    expect(tileFor(tester, labels.domains).onTap, isNotNull);
    expect(tileFor(tester, labels.ipCidrs).onTap, isNotNull);

    final lockedDomain = find.text('locked.example');
    await tester.scrollUntilVisible(lockedDomain, 120, scrollable: find.byType(Scrollable).first);
    final lockedTile = tileFor(tester, 'locked.example');
    expect(lockedTile.onTap, isNull);
    expect(
      find.descendant(
        of: find.ancestor(of: lockedDomain, matching: find.byType(ListTile)),
        matching: find.byIcon(Icons.lock_outline),
      ),
      findsOneWidget,
    );

    final lockedIp = find.text('198.51.100.7');
    await tester.scrollUntilVisible(lockedIp, 120, scrollable: find.byType(Scrollable).first);
    expect(tileFor(tester, '198.51.100.7').onTap, isNull);
    expect(preferences.getString('bypass-domains'), 'local.example');
    expect(preferences.getString('bypass-ip-cidrs'), '192.0.2.1/24');
  });

  testWidgets('editing local domains and IP networks persists only local canonical values', (tester) async {
    final labels = Translations().pages.settings.routing.destinationBypass;
    await pumpPage(tester, profiles: [subscriptionProfile()]);

    await tester.tap(find.text(labels.domains));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField), 'https://bad.example');
    await tester.tap(find.text(Translations().common.save));
    await tester.pumpAndSettle();
    expect(find.text(labels.invalidEntry), findsOneWidget);
    expect(preferences.getString('bypass-domains'), 'local.example');

    await tester.enterText(find.byType(TextFormField), 'New.Example.\n*.sub.example.org');
    await tester.tap(find.text(Translations().common.save));
    await tester.pumpAndSettle();
    expect(preferences.getString('bypass-domains'), 'new.example;*.sub.example.org');

    await tester.tap(find.text(labels.ipCidrs));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField), '192.0.2.129/24\n2001:DB8::1234/64');
    await tester.tap(find.text(Translations().common.save));
    await tester.pumpAndSettle();

    expect(preferences.getString('bypass-ip-cidrs'), '192.0.2.0/24;2001:db8::/64');
    final localDomains = pageContainer.read(ConfigOptions.bypassDomains);
    expect(localDomains, ['new.example', '*.sub.example.org']);

    final lockedDomain = find.text('locked.example');
    await tester.scrollUntilVisible(lockedDomain, 120, scrollable: find.byType(Scrollable).first);
    expect(tileFor(tester, 'locked.example').onTap, isNull);
    expect(preferences.getString('bypass-domains'), isNot(contains('locked.example')));
  });
}
