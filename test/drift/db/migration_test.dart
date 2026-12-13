import 'package:drift/drift.dart';
import 'package:drift_dev/api/migrations_native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marten/core/db/db.dart';
import 'package:marten/features/profile/model/profile_entity.dart';

import 'generated/schema.dart';
import 'generated/schema_v1.dart' as v1;
import 'generated/schema_v2.dart' as v2;
import 'generated/schema_v3.dart' as v3;
import 'generated/schema_v4.dart' as v4;
import 'generated/schema_v6.dart' as v6;

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  late SchemaVerifier verifier;

  setUpAll(() {
    verifier = SchemaVerifier(GeneratedHelper());
  });

  group('schema upgrade paths', () {
    const versions = GeneratedHelper.versions;

    for (final (index, fromVersion) in versions.indexed) {
      for (final toVersion in versions.skip(index + 1)) {
        test('migrates v$fromVersion to v$toVersion and validates the target schema', () async {
          final schema = await verifier.schemaAt(fromVersion);
          addTearDown(() => schema.rawDatabase.dispose());
          final database = Db(schema.newConnection());

          try {
            await verifier.migrateAndValidate(database, toVersion);
          } finally {
            await database.close();
          }
        });
      }
    }
  });

  test('v1 to v2 adds the remote profile type without changing profile data', () async {
    final lastUpdate = DateTime.utc(2026, 1, 2, 3, 4, 5);
    final expire = DateTime.utc(2027, 1, 2, 3, 4, 5);
    final oldProfiles = <v1.ProfileEntriesData>[
      v1.ProfileEntriesData(
        id: 'remote-profile',
        active: true,
        name: 'Remote profile',
        url: 'https://edge.example/sub/stable-token',
        lastUpdate: lastUpdate,
        updateInterval: 60,
        upload: 11,
        download: 22,
        total: 1000,
        expire: expire,
        webPageUrl: 'https://support.example/profile',
        supportUrl: 'https://support.example/help',
      ),
    ];
    final expectedProfiles = <v2.ProfileEntriesData>[
      v2.ProfileEntriesData(
        id: 'remote-profile',
        type: 'remote',
        active: true,
        name: 'Remote profile',
        url: 'https://edge.example/sub/stable-token',
        lastUpdate: lastUpdate,
        updateInterval: 60,
        upload: 11,
        download: 22,
        total: 1000,
        expire: expire,
        webPageUrl: 'https://support.example/profile',
        supportUrl: 'https://support.example/help',
      ),
    ];

    await verifier.testWithDataIntegrity(
      oldVersion: 1,
      newVersion: 2,
      createOld: v1.DatabaseAtV1.new,
      createNew: v2.DatabaseAtV2.new,
      openTestedDatabase: Db.new,
      createItems: (batch, oldDb) {
        batch.insertAll(oldDb.profileEntries, oldProfiles);
      },
      validateItems: (newDb) async {
        expect(await newDb.select(newDb.profileEntries).get(), expectedProfiles);
      },
    );
  });

  test('v6 to v7 preserves existing profiles and initializes the revision to zero', () async {
    final lastUpdate = DateTime.utc(2026, 10, 15, 12, 34, 56);
    final schema = await verifier.schemaAt(6);
    addTearDown(() => schema.rawDatabase.dispose());

    final oldDatabase = v6.DatabaseAtV6(schema.newConnection());
    try {
      await oldDatabase
          .into(oldDatabase.profileEntries)
          .insert(
            v6.ProfileEntriesCompanion.insert(
              id: 'existing-remote',
              type: 'remote',
              active: true,
              name: 'Existing profile',
              url: const Value('https://edge.example/sub/preserved-token'),
              lastUpdate: lastUpdate,
            ),
          );
    } finally {
      await oldDatabase.close();
    }

    final migratedDatabase = Db(schema.newConnection());
    try {
      final rows = await migratedDatabase.select(migratedDatabase.profileEntries).get();

      expect(rows, hasLength(1));
      expect(rows.single.id, 'existing-remote');
      expect(rows.single.type, ProfileType.remote);
      expect(rows.single.active, isTrue);
      expect(rows.single.name, 'Existing profile');
      expect(rows.single.url, 'https://edge.example/sub/preserved-token');
      expect(rows.single.lastUpdate, lastUpdate);
      expect(rows.single.revision, 0);
    } finally {
      await migratedDatabase.close();
    }
  });

  group('column-presence-aware v3 to v4 migration', () {
    test('adds test_url when the v3 database does not contain it', () async {
      final schema = await verifier.schemaAt(3);
      addTearDown(() => schema.rawDatabase.dispose());

      final oldDatabase = v3.DatabaseAtV3(schema.newConnection());
      try {
        final columns = await oldDatabase.customSelect('PRAGMA table_info(profile_entries);').get();
        expect(columns.where((row) => row.data['name'] == 'test_url'), isEmpty);
      } finally {
        await oldDatabase.close();
      }

      final migratedDatabase = Db(schema.newConnection());
      try {
        await verifier.migrateAndValidate(migratedDatabase, 4);
      } finally {
        await migratedDatabase.close();
      }

      final newDatabase = v4.DatabaseAtV4(schema.newConnection());
      try {
        final columns = await newDatabase.customSelect('PRAGMA table_info(profile_entries);').get();
        expect(columns.where((row) => row.data['name'] == 'test_url'), hasLength(1));
      } finally {
        await newDatabase.close();
      }
    });

    test('does not add a duplicate test_url column when it already exists', () async {
      final schema = await verifier.schemaAt(3);
      addTearDown(() => schema.rawDatabase.dispose());
      schema.rawDatabase.execute('ALTER TABLE profile_entries ADD COLUMN test_url TEXT NULL;');

      final migratedDatabase = Db(schema.newConnection());
      try {
        await verifier.migrateAndValidate(migratedDatabase, 4);
      } finally {
        await migratedDatabase.close();
      }

      final newDatabase = v4.DatabaseAtV4(schema.newConnection());
      try {
        final columns = await newDatabase.customSelect('PRAGMA table_info(profile_entries);').get();
        expect(columns.where((row) => row.data['name'] == 'test_url'), hasLength(1));
      } finally {
        await newDatabase.close();
      }
    });
  });
}
