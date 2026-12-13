import 'package:flutter_test/flutter_test.dart';
import 'package:marten/features/profile/model/profile_entity.dart';
import 'package:marten/features/profile/notifier/subscription_push_refresh.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('pushTokenRegistrationUrlFor', () {
    test('derives the device endpoint from a two-segment subscription URL', () {
      final cases = <(String input, String expected)>[
        (
          'https://edge.example.test/sub/profile-token',
          'https://edge.example.test/sub/profile-token/device/push-token',
        ),
        (
          'http://edge.example.test:8443/sub/profile-token',
          'http://edge.example.test:8443/sub/profile-token/device/push-token',
        ),
        (
          '  https://edge.example.test/sub/profile-token  ',
          'https://edge.example.test/sub/profile-token/device/push-token',
        ),
      ];

      for (final (input, expected) in cases) {
        expect(pushTokenRegistrationUrlFor(input)?.toString(), expected, reason: input);
      }
    });

    test('ignores URLs that are not supported subscription endpoints', () {
      for (final input in [
        'https://edge.example.test/other/profile-token',
        'https://edge.example.test/sub/',
        'https://edge.example.test/sub/profile-token/extra',
        'ftp://edge.example.test/sub/profile-token',
        'marten://import?url=https%3A%2F%2Fedge.example.test%2Fsub%2Ftoken',
        'not a URL',
      ]) {
        expect(pushTokenRegistrationUrlFor(input), isNull, reason: input);
      }
    });
  });

  group('readPushBindingId', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    test('does not create a binding when lookup is read-only', () async {
      final preferences = await SharedPreferences.getInstance();

      expect(await readPushBindingId(preferences, 'profile-a', create: false), isNull);
      expect(preferences.getKeys(), isEmpty);
    });

    test('creates and reuses a stable binding scoped to one profile', () async {
      final preferences = await SharedPreferences.getInstance();

      final firstA = await readPushBindingId(preferences, 'profile-a', create: true);
      final secondA = await readPushBindingId(preferences, 'profile-a', create: true);
      final firstB = await readPushBindingId(preferences, 'profile-b', create: true);

      expect(firstA, isNotNull);
      expect(secondA, firstA);
      expect(firstB, isNotNull);
      expect(firstB, isNot(firstA));
      expect(
        preferences.getKeys(),
        containsAll(['subscription_push_binding.profile-a', 'subscription_push_binding.profile-b']),
      );
    });

    test('does not replace a stored binding with a blank value', () async {
      SharedPreferences.setMockInitialValues({'subscription_push_binding.profile-a': 'saved-binding'});
      final preferences = await SharedPreferences.getInstance();

      expect(await readPushBindingId(preferences, 'profile-a', create: true), 'saved-binding');
    });
  });

  group('externalPushTokenRegistrationUrl', () {
    test('accepts clean HTTPS endpoint URLs after trimming whitespace', () {
      expect(
        externalPushTokenRegistrationUrl('  https://push.example.test/device/registration  ')?.toString(),
        'https://push.example.test/device/registration',
      );
    });

    test('rejects insecure or ambiguous endpoint values', () {
      for (final input in <String?>[
        null,
        '',
        '   ',
        'http://push.example.test/device/registration',
        'https:///device/registration',
        'https://user:password@push.example.test/device/registration',
        'https://push.example.test/device/registration?token=private',
        'https://push.example.test/device/registration#fragment',
        'not a URL',
      ]) {
        expect(externalPushTokenRegistrationUrl(input), isNull, reason: '$input');
      }
    });
  });

  group('pushTokenRegistrationUrlsFor', () {
    test('tries a valid explicit endpoint before the derived subscription endpoint', () {
      final profile = _remoteProfile(
        'profile-a',
        url: 'https://edge.example.test/sub/profile-token',
        pushEndpoint: 'https://push.example.test/device/registration',
      );

      expect(
        pushTokenRegistrationUrlsFor(profile).map((url) => url.toString()),
        orderedEquals([
          'https://push.example.test/device/registration',
          'https://edge.example.test/sub/profile-token/device/push-token',
        ]),
      );
    });

    test('deduplicates an explicit endpoint that matches the derived URL', () {
      final profile = _remoteProfile(
        'profile-a',
        url: 'https://edge.example.test/sub/profile-token',
        pushEndpoint: 'https://edge.example.test/sub/profile-token/device/push-token',
      );

      expect(pushTokenRegistrationUrlsFor(profile).map((url) => url.toString()), [
        'https://edge.example.test/sub/profile-token/device/push-token',
      ]);
    });

    test('ignores an invalid explicit override and keeps a valid derived candidate', () {
      final profile = _remoteProfile(
        'profile-a',
        url: 'https://edge.example.test/sub/profile-token',
        pushEndpoint: 'http://push.example.test/device/registration',
      );

      expect(pushTokenRegistrationUrlsFor(profile).map((url) => url.toString()), [
        'https://edge.example.test/sub/profile-token/device/push-token',
      ]);
    });

    test('returns no candidate for a profile without an endpoint', () {
      final profile = _remoteProfile('local-shape', url: 'https://edge.example.test/profile/local');

      expect(pushTokenRegistrationUrlsFor(profile), isEmpty);
    });
  });
}

RemoteProfileEntity _remoteProfile(String id, {required String url, String? pushEndpoint}) => RemoteProfileEntity(
  id: id,
  active: false,
  name: id,
  url: url,
  lastUpdate: DateTime.utc(2026, 8, 18),
  userOverride: pushEndpoint == null ? null : UserOverride(pushEndpoint: pushEndpoint),
);
