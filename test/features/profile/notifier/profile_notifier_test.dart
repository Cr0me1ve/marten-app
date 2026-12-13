import 'package:flutter_test/flutter_test.dart';
import 'package:marten/features/connection/model/connection_status.dart';
import 'package:marten/features/profile/data/profile_auto_update_service.dart';
import 'package:marten/features/profile/data/profile_parser.dart';
import 'package:marten/features/profile/model/profile_entity.dart';
import 'package:marten/features/profile/notifier/profile_notifier.dart';

void main() {
  group('shouldActivateImportedProfile', () {
    test('the first imported profile becomes active even when the preference is off', () {
      expect(
        shouldActivateImportedProfile(
          activeProfile: null,
          connectionStatus: const Connected(),
          markNewProfileActive: false,
        ),
        isTrue,
      );
    });

    test('an existing active profile follows the preference while disconnected', () {
      final activeProfile = _localProfile();

      expect(
        shouldActivateImportedProfile(
          activeProfile: activeProfile,
          connectionStatus: const Disconnected(),
          markNewProfileActive: false,
        ),
        isFalse,
      );
      expect(
        shouldActivateImportedProfile(
          activeProfile: activeProfile,
          connectionStatus: const Disconnected(),
          markNewProfileActive: true,
        ),
        isTrue,
      );
    });

    test('an import never changes the active profile during a connection transition', () {
      final activeProfile = _localProfile();

      for (final status in <ConnectionStatus>[const Connecting(), const Connected(), const Disconnecting()]) {
        expect(
          shouldActivateImportedProfile(
            activeProfile: activeProfile,
            connectionStatus: status,
            markNewProfileActive: true,
          ),
          isFalse,
          reason: status.format(),
        );
      }
    });
  });

  group('ProfileAutoUpdateService update interval', () {
    final now = DateTime.utc(2026, 5, 25, 12);

    test('the default subscription interval is one hour with an inclusive due boundary', () {
      const interval = ProfileParser.defaultUpdateInterval;
      expect(interval, const Duration(hours: 1));
      expect(ProfileAutoUpdateService.effectiveUpdateInterval(_remoteProfile(now)), interval);

      for (final testCase in <({DateTime lastUpdate, bool due, String description})>[
        (
          lastUpdate: now.subtract(const Duration(minutes: 59, seconds: 59)),
          due: false,
          description: 'one second before the hour',
        ),
        (lastUpdate: now.subtract(interval), due: true, description: 'exactly one hour old'),
        (lastUpdate: now.subtract(const Duration(hours: 1, seconds: 1)), due: true, description: 'older than one hour'),
        (lastUpdate: now.add(const Duration(seconds: 1)), due: false, description: 'future timestamp'),
      ]) {
        expect(
          ProfileAutoUpdateService.shouldUpdateProfile(_remoteProfile(testCase.lastUpdate), now: now),
          testCase.due,
          reason: testCase.description,
        );
      }
    });

    test('a valid per-profile interval replaces the default and nonpositive values fall back', () {
      final twoHoursAgo = now.subtract(const Duration(hours: 2));

      final custom = _remoteProfile(twoHoursAgo, interval: const Duration(hours: 3));
      expect(ProfileAutoUpdateService.effectiveUpdateInterval(custom), const Duration(hours: 3));
      expect(ProfileAutoUpdateService.shouldUpdateProfile(custom, now: now), isFalse);
      expect(
        ProfileAutoUpdateService.shouldUpdateProfile(
          _remoteProfile(now.subtract(const Duration(hours: 4)), interval: const Duration(hours: 3)),
          now: now,
        ),
        isTrue,
      );

      for (final invalidInterval in [Duration.zero, const Duration(seconds: -1)]) {
        expect(
          ProfileAutoUpdateService.effectiveUpdateInterval(_remoteProfile(twoHoursAgo, interval: invalidInterval)),
          const Duration(hours: 1),
          reason: '$invalidInterval falls back to the default',
        );
      }
    });

    test('disabled automatic updates stay skipped unless the caller forces a refresh', () {
      final disabled = _remoteProfile(now.subtract(const Duration(days: 30)), disabled: true);

      expect(ProfileAutoUpdateService.shouldUpdateProfile(disabled, now: now), isFalse);
      expect(ProfileAutoUpdateService.shouldUpdateProfile(disabled, now: now, force: true), isTrue);
    });
  });

  group('profile refresh request coalescing', () {
    final firstTime = DateTime.utc(2026, 7, 10, 10);
    final laterTime = DateTime.utc(2026, 7, 10, 11);

    test('an in-flight request covers only work no stronger than its own requirements', () {
      const running = (force: true, now: null, validate: true);
      const weaker = (force: false, now: null, validate: false);
      expect(profileRefreshRequestCovers(running, weaker), isTrue);

      expect(
        profileRefreshRequestCovers(
          (force: false, now: null, validate: false),
          (force: true, now: null, validate: false),
        ),
        isFalse,
        reason: 'a weaker in-flight request cannot cover a forced refresh',
      );
      expect(
        profileRefreshRequestCovers(
          (force: true, now: firstTime, validate: true),
          (force: false, now: laterTime, validate: false),
        ),
        isFalse,
        reason: 'a request for another evaluation time needs a follow-up',
      );
    });

    test('a queued follow-up combines force and validation and keeps the newest explicit time', () {
      final merged = mergeProfileRefreshRequests(
        (force: true, now: firstTime, validate: false),
        (force: false, now: laterTime, validate: true),
      );

      expect(merged, (force: true, now: laterTime, validate: true));
    });

    test('a request without a supplied time does not erase a queued evaluation time', () {
      expect(
        mergeProfileRefreshRequests(
          (force: false, now: firstTime, validate: false),
          (force: false, now: null, validate: false),
        ),
        (force: false, now: firstTime, validate: false),
      );
    });
  });
}

ProfileEntity _localProfile() =>
    ProfileEntity.local(id: 'active-profile', active: true, name: 'Active profile', lastUpdate: DateTime.utc(2026));

RemoteProfileEntity _remoteProfile(DateTime lastUpdate, {Duration? interval, bool disabled = false}) =>
    RemoteProfileEntity(
      id: 'remote-profile',
      active: true,
      name: 'Remote profile',
      url: 'https://edge.example.test/sub/profile-token',
      lastUpdate: lastUpdate,
      options: interval == null ? null : ProfileOptions(updateInterval: interval),
      userOverride: disabled ? const UserOverride(isAutoUpdateDisable: true) : null,
    );
