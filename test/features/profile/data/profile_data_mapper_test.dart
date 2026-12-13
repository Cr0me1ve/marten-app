import 'package:flutter_test/flutter_test.dart';
import 'package:marten/core/db/db.dart';
import 'package:marten/features/profile/data/profile_data_mapper.dart';
import 'package:marten/features/profile/model/profile_entity.dart';

void main() {
  final cases = <({String name, DateTime? expiresAt})>[
    (name: 'finite expiration', expiresAt: DateTime.utc(2026, 8, 14, 18, 45)),
    (name: 'no expiration', expiresAt: null),
  ];

  for (final testCase in cases) {
    test('persists and restores ${testCase.name} without inventing traffic metadata', () {
      final original = ProfileEntity.remote(
        id: 'profile-${testCase.name.replaceAll(' ', '-')}',
        active: true,
        name: 'Family VPN',
        url: 'https://edge.example.test/subscription',
        lastUpdate: DateTime.utc(2026, 7, 14, 10, 30),
        expiresAt: testCase.expiresAt,
      );

      final stored = original.toInsertEntry();
      final restored =
          ProfileEntry(
                id: 'profile-${testCase.name.replaceAll(' ', '-')}',
                type: ProfileType.remote,
                active: true,
                name: 'Family VPN',
                url: 'https://edge.example.test/subscription',
                lastUpdate: DateTime.utc(2026, 7, 14, 10, 30),
                revision: 0,
                expire: stored.expire.value,
              ).toEntity()
              as RemoteProfileEntity;

      expect(stored.expire.value, testCase.expiresAt);
      expect(restored.expiresAt, testCase.expiresAt);
      expect(stored.upload.value, isNull);
      expect(stored.download.value, isNull);
      expect(stored.total.value, isNull);
      expect(restored.subInfo, isNull);
    });
  }
}
