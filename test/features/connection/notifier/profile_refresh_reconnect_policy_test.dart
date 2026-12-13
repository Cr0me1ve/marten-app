import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:marten/features/connection/notifier/connection_notifier.dart';
import 'package:marten/features/home/data/local_outbounds_provider.dart';
import 'package:marten/features/profile/data/profile_parser.dart';
import 'package:marten/features/profile/model/profile_entity.dart';

ProfileEntity _profile({
  String id = 'profile-1',
  String name = 'Work',
  String? profileOverride = 'route: direct',
  UserOverride? userOverride,
  DateTime? lastUpdate,
  SubscriptionInfo? subInfo,
}) => ProfileEntity.remote(
  id: id,
  active: true,
  name: name,
  url: 'https://example.invalid/subscription',
  lastUpdate: lastUpdate ?? DateTime.utc(2025),
  profileOverride: profileOverride,
  userOverride: userOverride,
  subInfo: subInfo,
);

void main() {
  group('refresh reconnect policy', () {
    final original = _profile(
      subInfo: SubscriptionInfo(upload: 10, download: 20, total: 100, expire: DateTime.utc(2025, 2)),
    );
    final cases = <({String name, ProfileEntity? previous, ProfileEntity? next, bool preserve})>[
      (name: 'same effective profile', previous: original, next: original, preserve: true),
      (
        name: 'quota, expiry and timestamp only',
        previous: original,
        next: _profile(
          lastUpdate: DateTime.utc(2025, 1, 2),
          subInfo: SubscriptionInfo(upload: 50, download: 60, total: 200, expire: DateTime.utc(2025, 3)),
        ),
        preserve: true,
      ),
      (
        name: 'refresh schedule only',
        previous: _profile(userOverride: const UserOverride(updateInterval: 2)),
        next: _profile(userOverride: const UserOverride(isAutoUpdateDisable: true, updateInterval: 6)),
        preserve: true,
      ),
      (name: 'profile identity replaced', previous: original, next: _profile(id: 'profile-2'), preserve: false),
      (
        name: 'effective override changed',
        previous: original,
        next: _profile(profileOverride: 'route: proxy'),
        preserve: false,
      ),
      (name: 'effective override removed', previous: original, next: _profile(profileOverride: null), preserve: false),
      (name: 'display name changed', previous: original, next: _profile(name: 'Personal'), preserve: true),
      (name: 'profile deactivated', previous: original, next: original.copyWith(active: false), preserve: false),
      (name: 'previous profile absent', previous: null, next: original, preserve: false),
      (name: 'next profile absent', previous: original, next: null, preserve: false),
      (name: 'both profiles absent', previous: null, next: null, preserve: false),
    ];
    for (final scenario in cases) {
      for (final runtimeMatches in [true, false]) {
        test('${scenario.name}; runtime matches=$runtimeMatches', () {
          expect(
            shouldPreserveConnectedSessionAfterProfileChange(
              previous: scenario.previous,
              next: scenario.next,
              activeRuntimeConfigMatches: runtimeMatches,
            ),
            scenario.preserve && runtimeMatches,
          );
        });
      }
    }

    test('metadata-only refresh keeps the connection only after native runtime confirmation', () {
      final refreshed = _profile(
        lastUpdate: DateTime.utc(2025, 1, 2),
        subInfo: SubscriptionInfo(upload: 50, download: 60, total: 200, expire: DateTime.utc(2025, 3)),
      );

      expect(
        shouldPreserveConnectedSessionAfterProfileChange(
          previous: original,
          next: refreshed,
          activeRuntimeConfigMatches: true,
        ),
        isTrue,
        reason: 'quota and timestamp changes do not require a reconnect when the active runtime still matches',
      );
      expect(
        shouldPreserveConnectedSessionAfterProfileChange(
          previous: original,
          next: refreshed,
          activeRuntimeConfigMatches: false,
        ),
        isFalse,
        reason:
            'an unknown or changed native runtime identity must trigger a reconnect even for metadata-only refreshes',
      );
    });

    test('a selected route or effective option change reported by native state requires reconnect', () {
      expect(
        shouldPreserveConnectedSessionAfterProfileChange(
          previous: original,
          next: _profile(lastUpdate: DateTime.utc(2025, 1, 2)),
          activeRuntimeConfigMatches: false,
        ),
        isFalse,
        reason:
            'the profile fields can remain equal while the prepared route digest detects a selected-tag or option change',
      );
      expect(
        shouldPreserveConnectedSessionAfterProfileChange(
          previous: original,
          next: _profile(profileOverride: 'route: proxy'),
          activeRuntimeConfigMatches: true,
        ),
        isFalse,
        reason: 'runtime-relevant profile changes require reconnect even if a stale native snapshot appears to match',
      );
    });

    test('JSON profile override key ordering does not require reconnect', () {
      final previous = _profile(profileOverride: '{"route":{"final":"direct"},"dns":{"strategy":"ipv4_only"}}');
      final refreshed = _profile(profileOverride: '{"dns":{"strategy":"ipv4_only"},"route":{"final":"direct"}}');

      expect(
        shouldPreserveConnectedSessionAfterProfileChange(
          previous: previous,
          next: refreshed,
          activeRuntimeConfigMatches: true,
        ),
        isTrue,
        reason: 'JSON object ordering does not change the effective settings or selected runtime',
      );
    });

    test('a real effective profile option change requires reconnect', () {
      final previous = _profile(profileOverride: '{"route":{"final":"direct"},"dns":{"strategy":"ipv4_only"}}');
      final changed = _profile(profileOverride: '{"route":{"final":"proxy"},"dns":{"strategy":"ipv4_only"}}');

      expect(
        shouldPreserveConnectedSessionAfterProfileChange(
          previous: previous,
          next: changed,
          activeRuntimeConfigMatches: true,
        ),
        isFalse,
        reason: 'changing the effective final route changes the runtime options even if a stale snapshot matches',
      );
    });
  });

  test('subscription metadata is removed before outbound preparation, while endpoint changes remain', () {
    String prepare(String server, int upload) {
      final source = jsonEncode({
        'outbounds': [
          {'type': 'vless', 'tag': 'Chosen', 'server': server, 'server_port': 443, 'uuid': 'client-id'},
          {'type': 'direct', 'tag': 'direct'},
        ],
        'subscription': {'upload': upload, 'download': 20, 'total': 100, 'expires': '2025-02-01T00:00:00Z'},
      });
      final core = ProfileParser.stripMartenSubscriptionMetadata(source);
      return ProfileParser.stripMartenSubscriptionMetadata(prepareConfigForSelectedOutbound(core, 'Chosen'));
    }

    final original = prepare('edge.example.test', 10);
    final metadataRefreshed = prepare('edge.example.test', 900);
    final endpointChanged = prepare('new-edge.example.test', 10);

    expect(jsonDecode(metadataRefreshed), equals(jsonDecode(original)));
    expect(jsonDecode(endpointChanged), isNot(equals(jsonDecode(original))));
  });
}
