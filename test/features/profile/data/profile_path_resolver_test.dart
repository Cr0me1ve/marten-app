import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:marten/features/profile/data/profile_path_resolver.dart';
import 'package:path/path.dart' as p;

void main() {
  for (final isIOS in [true, false]) {
    test('${isIOS ? 'iOS' : 'non-iOS'} profiles keep canonical and scratch files in their assigned roots', () async {
      final root = await Directory.systemTemp.createTemp('marten-profile-paths-');
      addTearDown(() async {
        if (await root.exists()) await root.delete(recursive: true);
      });

      final base = Directory(p.join(root.path, 'shared-container'));
      final working = Directory(p.join(root.path, 'cache', 'Working'));
      final unusedTemp = Directory(p.join(root.path, 'cache', 'Temporary'));
      final directories = (baseDir: base, workingDir: working, tempDir: unusedTemp);
      final resolver = ProfilePathResolver.forDirectories(directories, isIOS: isIOS);
      const profileId = 'profile-42';
      final canonicalRoot = isIOS
          ? p.join(base.path, 'Library', 'Application Support', 'Marten', 'configs')
          : p.join(working.path, 'configs');
      final scratchRoot = p.join(working.path, 'configs');

      expect(resolver.directory.path, canonicalRoot);
      expect(resolver.file(profileId).path, p.join(canonicalRoot, '$profileId.json'));
      expect(resolver.backupFile(profileId).path, '${p.join(canonicalRoot, '$profileId.json')}.last-good');

      final scratchFiles = [resolver.tempFile(profileId), resolver.tempFile(profileId)];
      expect(scratchFiles.map((file) => p.dirname(file.path)), orderedEquals([scratchRoot, scratchRoot]));
      expect(
        scratchFiles.map((file) => p.basename(file.path)),
        everyElement(matches(RegExp(r'^profile-42\.[0-9a-f-]{36}\.tmp\.json$'))),
      );
      expect(scratchFiles[0].path, isNot(scratchFiles[1].path));
      expect(scratchFiles.any((file) => file.path == resolver.file(profileId).path), isFalse);
    });
  }
}
