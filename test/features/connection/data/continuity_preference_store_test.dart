import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:marten/features/connection/data/continuity_config.dart';
import 'package:marten/features/connection/data/continuity_preference_store.dart';
import 'package:marten/features/profile/data/profile_path_resolver.dart';

File _preferenceFile(ProfilePathResolver paths) => File('${paths.directory.path}/.continuity-preference.json');

void main() {
  late Directory root;
  late ProfilePathResolver paths;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('continuity-preference-test-');
    paths = ProfilePathResolver(root);
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  group('continuity preference store', () {
    test('defaults OFF without persisting a preference', () async {
      final store = ContinuityPreferenceStore(paths);

      final initial = await store.read();
      expect(initial.enabled, isFalse);
      expect(initial.revision, 'initial');
      expect(await _preferenceFile(paths).exists(), isFalse);
    });

    test('migrates a persisted legacy ON preference to OFF on first read', () async {
      const legacyRevision = '9e107d9d-372b-4f6c-8c0a-5d891b650d42';
      final preferenceFile = _preferenceFile(paths);
      await preferenceFile.parent.create(recursive: true);
      await preferenceFile.writeAsString(
        jsonEncode({'version': 1, 'enabled': true, 'revision': legacyRevision}),
      );
      const legacyOn = ContinuityPreference(enabled: true, revision: legacyRevision);

      final migrated = await ContinuityPreferenceStore(paths).read();
      final persisted = jsonDecode(await preferenceFile.readAsString()) as Map<String, dynamic>;

      expect(migrated.enabled, isFalse);
      expect(migrated.revision, legacyRevision);
      expect(migrated.matches(legacyOn), isFalse);
      expect((await ContinuityPreferenceStore(paths).read()).matches(migrated), isTrue);
      expect(persisted, {'version': 1, 'enabled': false, 'revision': legacyRevision});
      expect(await paths.directory.list().where((entry) => entry.path.endsWith('.tmp')).toList(), isEmpty);
    });

    test('OFF-to-OFF updates do not invoke the callback or change the revision', () async {
      final store = ContinuityPreferenceStore(paths);
      final initial = await store.read();
      var beforeCommitCalls = 0;

      final unchanged = await store.update(
        false,
        beforeCommit: () async {
          beforeCommitCalls++;
        },
      );

      expect(beforeCommitCalls, 0);
      expect(unchanged.matches(initial), isTrue);
      expect(await _preferenceFile(paths).exists(), isFalse);
    });

    test('a failed pre-commit action leaves the default OFF preference unchanged', () async {
      final store = ContinuityPreferenceStore(paths);

      await expectLater(
        store.update(true, beforeCommit: () async => throw StateError('native snapshot clear failed')),
        throwsStateError,
      );

      final afterFailure = await store.read();
      expect(afterFailure.enabled, isFalse);
      expect(afterFailure.revision, 'initial');
      expect(await _preferenceFile(paths).exists(), isFalse);
      expect(await paths.directory.list().where((entry) => entry.path.endsWith('.tmp')).toList(), isEmpty);
    });

    test('fails closed when the persisted preference is corrupt', () async {
      final preferenceFile = _preferenceFile(paths);
      await preferenceFile.parent.create(recursive: true);
      await preferenceFile.writeAsString('{"version":1,"enabled":false,"revision":"bad"}');

      await expectLater(ContinuityPreferenceStore(paths).read(), throwsA(isA<ContinuityUnavailableException>()));
    });
  });
}
