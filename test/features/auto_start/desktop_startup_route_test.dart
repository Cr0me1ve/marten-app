import 'package:flutter_test/flutter_test.dart';
import 'package:marten/features/auto_start/notifier/desktop_startup_route.dart';
import 'package:marten/features/home/data/local_outbounds_provider.dart';

void main() {
  group('DesktopStartupRoute preference format', () {
    test('round trips the profile ID and verified route fingerprint', () {
      final fingerprint = 'a' * 64;
      final route = DesktopStartupRoute('local-profile-id', fingerprint);

      expect(route.toPreference(), ['local-profile-id', fingerprint]);
      expect(
        DesktopStartupRoute.fromPreference(route.toPreference()),
        isA<DesktopStartupRoute>()
            .having((value) => value.profileId, 'profileId', 'local-profile-id')
            .having((value) => value.fingerprint, 'fingerprint', fingerprint),
      );
    });

    test('round trips stable catalog preferences while retaining legacy reads', () {
      final fingerprint = 'b' * 64;
      final stableRoute = DesktopStartupRoute('local-profile-id', fingerprint, stableCatalog: true);

      expect(stableRoute.toPreference(), ['local-profile-id', fingerprint, 'stable-v2']);
      expect(
        DesktopStartupRoute.fromPreference(stableRoute.toPreference()),
        isA<DesktopStartupRoute>()
            .having((value) => value.profileId, 'profileId', 'local-profile-id')
            .having((value) => value.fingerprint, 'fingerprint', fingerprint)
            .having((value) => value.stableCatalog, 'stableCatalog', isTrue),
      );

      final legacyRoute = DesktopStartupRoute.fromPreference(['local-profile-id', fingerprint]);
      expect(legacyRoute, isNotNull);
      expect(legacyRoute!.stableCatalog, isFalse);
      expect(legacyRoute.toPreference(), ['local-profile-id', fingerprint]);
    });

    test('rejects missing, malformed, or incomplete preferences', () {
      expect(DesktopStartupRoute.fromPreference(null), isNull);
      expect(DesktopStartupRoute.fromPreference(const []), isNull);
      expect(DesktopStartupRoute.fromPreference(const ['profile']), isNull);
      expect(DesktopStartupRoute.fromPreference(['', 'a' * 64]), isNull);
      expect(DesktopStartupRoute.fromPreference(['profile', 'a' * 63]), isNull);
      expect(DesktopStartupRoute.fromPreference(['profile', 'g' * 64]), isNull);
      expect(DesktopStartupRoute.fromPreference(['profile', 'A' * 64]), isNull);
      expect(DesktopStartupRoute.fromPreference(['profile', 'a' * 64, 'extra']), isNull);
      expect(DesktopStartupRoute.fromPreference(['profile', 'a' * 64, 'stable-v1']), isNull);
      expect(DesktopStartupRoute.fromPreference(['profile', 'a' * 64, 'stable-v2', 'extra']), isNull);
    });
  });

  group('DesktopStartupRoute selection', () {
    const origin = 'subscription-origin-1';
    final routes = [
      _outbound('route-alpha', source: 'source-alpha', security: 'security-alpha'),
      _outbound('route-beta', source: 'source-beta', security: 'security-beta'),
    ];

    test('selects only the exact remembered profile, origin, and route security identity', () {
      final fingerprint = DesktopStartupRoute.fingerprintFor(routes[1], routes, origin);
      expect(fingerprint, isNotNull);
      final remembered = DesktopStartupRoute('profile-alpha', fingerprint!);

      expect(remembered.select('profile-alpha', routes, origin), 'route-beta');
      expect(remembered.select('another-profile', routes, origin), isNull);
      expect(remembered.select('profile-alpha', routes, 'different-origin'), isNull);

      final changedSecurity = [
        routes[0],
        _outbound('route-beta', source: 'source-beta', security: 'changed-security-beta'),
      ];
      expect(remembered.select('profile-alpha', changedSecurity, origin), isNull);

      final changedSource = [
        routes[0],
        _outbound('route-beta', source: 'changed-source-beta', security: 'security-beta'),
      ];
      expect(remembered.select('profile-alpha', changedSource, origin), isNull);
    });

    test('stable catalog identity survives sibling changes and display tag changes', () {
      final fingerprint = DesktopStartupRoute.fingerprintFor(routes[1], routes, origin, stableCatalog: true);
      expect(fingerprint, isNotNull);
      final remembered = DesktopStartupRoute('profile-alpha', fingerprint!, stableCatalog: true);

      expect(remembered.select('profile-alpha', routes, origin), 'route-beta');
      expect(remembered.select('another-profile', routes, origin), isNull);
      expect(remembered.select('profile-alpha', routes, 'different-origin'), isNull);

      final withAddedSibling = [
        routes[0],
        routes[1],
        _outbound('route-gamma', source: 'source-gamma', security: 'security-gamma'),
      ];
      expect(remembered.select('profile-alpha', withAddedSibling, origin), 'route-beta');

      expect(remembered.select('profile-alpha', [routes[1]], origin), 'route-beta');
      expect(remembered.select('profile-alpha', [routes[1], routes[0]], origin), 'route-beta');

      final displayTagChanged = [_outbound('updated-display-tag', source: 'source-beta', security: 'security-beta')];
      expect(remembered.select('profile-alpha', displayTagChanged, origin), 'updated-display-tag');

      final changedSecurity = [_outbound('route-beta', source: 'source-beta', security: 'changed-security-beta')];
      expect(remembered.select('profile-alpha', changedSecurity, origin), isNull);

      final changedSource = [_outbound('route-beta', source: 'changed-source-beta', security: 'security-beta')];
      expect(remembered.select('profile-alpha', changedSource, origin), isNull);
    });

    test('legacy catalog identity remains sensitive to sibling additions, removals, and order', () {
      final fingerprint = DesktopStartupRoute.fingerprintFor(routes[1], routes, origin);
      expect(fingerprint, isNotNull);
      final remembered = DesktopStartupRoute('profile-alpha', fingerprint!);

      expect(remembered.select('profile-alpha', routes, origin), 'route-beta');
      expect(remembered.select('profile-alpha', [routes[1]], origin), isNull);
      expect(remembered.select('profile-alpha', [routes[1], routes[0]], origin), isNull);
      expect(
        remembered.select('profile-alpha', [
          ...routes,
          _outbound('route-gamma', source: 'source-gamma', security: 'security-gamma'),
        ], origin),
        isNull,
      );
    });

    test('does not select routes with missing, ambiguous, or duplicate identities', () {
      final noSecurity = _outbound('no-security', source: 'source-no-security');
      expect(DesktopStartupRoute.fingerprintFor(noSecurity, [noSecurity], origin), isNull);

      final markedAmbiguous = _outbound(
        'ambiguous-route',
        source: 'source-ambiguous',
        security: 'security-ambiguous',
        ambiguous: true,
      );
      expect(DesktopStartupRoute.fingerprintFor(markedAmbiguous, [markedAmbiguous], origin), isNull);
      expect(
        DesktopStartupRoute.fingerprintFor(markedAmbiguous, [markedAmbiguous], origin, stableCatalog: true),
        isNull,
      );

      final repeatedTag = _outbound('duplicate-tag', source: 'source-a', security: 'security-a');
      final repeatedTagAgain = _outbound('duplicate-tag', source: 'source-b', security: 'security-b');
      expect(DesktopStartupRoute.fingerprintFor(repeatedTag, [repeatedTag, repeatedTagAgain], origin), isNull);

      final repeatedSource = [
        _outbound('source-route-a', source: 'same-source', security: 'security-a'),
        _outbound('source-route-b', source: 'same-source', security: 'security-b'),
      ];
      expect(
        DesktopStartupRoute.fingerprintFor(repeatedSource.first, repeatedSource, origin, stableCatalog: true),
        isNull,
      );
    });

    test('fails closed when distinct tags have the same route identity', () {
      final indistinguishable = [
        _outbound('first-tag', source: 'same-source', security: 'same-security'),
        _outbound('second-tag', source: 'same-source', security: 'same-security'),
      ];
      final fingerprint = DesktopStartupRoute.fingerprintFor(indistinguishable.first, indistinguishable, origin);
      expect(fingerprint, isNotNull);

      expect(
        DesktopStartupRoute('profile-alpha', fingerprint!).select('profile-alpha', indistinguishable, origin),
        isNull,
      );
    });
  });
}

LocalOutbound _outbound(String tag, {required String source, String? security, bool ambiguous = false}) =>
    LocalOutbound(
      tag: tag,
      type: 'vless',
      server: '$tag.example.test',
      serverPort: 443,
      selectionSourceIdentity: source,
      selectionIdentity: security,
      selectionAmbiguous: ambiguous,
    );
