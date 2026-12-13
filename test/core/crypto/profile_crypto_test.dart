import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:marten/core/crypto/profile_crypto.dart';

void main() {
  late Directory sandbox;

  setUp(() async {
    sandbox = await Directory.systemTemp.createTemp('marten-profile-crypto-');
    addTearDown(() async {
      if (await sandbox.exists()) await sandbox.delete(recursive: true);
    });
  });

  File canonicalProfile() => File('${sandbox.path}/profiles/profile.json');

  group('encrypted canonical profile storage', () {
    test('writes only an encrypted canonical value and removes staging files', () async {
      final file = canonicalProfile();
      const plaintext = '{"outbounds":[{"type":"vless","uuid":"private-uuid"}]}';

      await ProfileCrypto.encryptContentToFile(file, plaintext, 'client-secret');

      final persisted = await file.readAsString();
      expect(ProfileCrypto.isEncrypted(persisted), isTrue);
      expect(persisted, startsWith('MARTEN_ENC_V1:'));
      expect(persisted, isNot(contains('private-uuid')));
      expect(await ProfileCrypto.decrypt(persisted, 'client-secret'), plaintext);
      expect(await file.parent.list().toList(), hasLength(1));
      expect((await file.parent.list().toList()).single.path, file.path);
    });

    test('replaces an existing canonical profile with the newly encrypted version', () async {
      final file = canonicalProfile();
      await ProfileCrypto.encryptContentToFile(file, '{"version":1}', 'client-secret');
      final oldCiphertext = await file.readAsString();

      await ProfileCrypto.encryptContentToFile(file, '{"version":2}', 'client-secret');

      final newCiphertext = await file.readAsString();
      expect(newCiphertext, isNot(oldCiphertext));
      expect(ProfileCrypto.isEncrypted(newCiphertext), isTrue);
      expect(await ProfileCrypto.decryptFile(file, 'client-secret'), '{"version":2}');
      expect(await file.parent.list().toList(), hasLength(1));
      expect((await file.parent.list().toList()).single.path, file.path);
    });

    test('leaves legacy plaintext reads unchanged', () async {
      const legacy = '{"outbounds":[{"tag":"legacy"}]}';

      expect(ProfileCrypto.isEncrypted(legacy), isFalse);
      expect(await ProfileCrypto.decrypt(legacy, 'client-secret'), legacy);
    });

    test('rejects a wrong client secret and authenticated ciphertext tampering', () async {
      const plaintext = '{"outbounds":[{"tag":"authenticated"}]}';
      final encrypted = await ProfileCrypto.encrypt(plaintext, 'right-secret');
      final encodedParts = encrypted.split(':');
      final combined = base64Decode(encodedParts.last);
      combined[combined.length - 1] ^= 1;
      final tampered = '${encodedParts[0]}:${encodedParts[1]}:${base64Encode(combined)}';

      await expectLater(ProfileCrypto.decrypt(encrypted, 'wrong-secret'), throwsA(anything));
      await expectLater(ProfileCrypto.decrypt(tampered, 'right-secret'), throwsA(anything));
    });
  });

  group('bounded encrypted-file reads', () {
    test('decryptFile tolerates the short replacement window during refresh', () async {
      final file = File('${sandbox.path}/refresh/profile.json');
      await file.parent.create(recursive: true);
      const plaintext = '{"outbounds":[{"tag":"transient"}]}';
      final ciphertext = await ProfileCrypto.encrypt(plaintext, 'client-secret');
      final createReplacement = Future<void>.delayed(
        const Duration(milliseconds: 30),
        () => file.writeAsString(ciphertext, flush: true),
      );

      final decrypted = await ProfileCrypto.decryptFile(file, 'client-secret');
      await createReplacement;

      expect(decrypted, plaintext);
    });

    test('decryptToTemp waits for replacement and writes only decoded content to its destination', () async {
      final encryptedFile = File('${sandbox.path}/profile.json');
      final plaintextFile = File('${sandbox.path}/profile.dec.json');
      const plaintext = '{"outbounds":[{"tag":"temporary"}]}';
      final ciphertext = await ProfileCrypto.encrypt(plaintext, 'client-secret');
      final createReplacement = Future<void>.delayed(
        const Duration(milliseconds: 30),
        () => encryptedFile.writeAsString(ciphertext, flush: true),
      );

      final decryptedFile = await ProfileCrypto.decryptToTemp(encryptedFile, plaintextFile, 'client-secret');
      await createReplacement;

      expect(decryptedFile.path, plaintextFile.path);
      expect(await decryptedFile.readAsString(), plaintext);
      expect(await encryptedFile.readAsString(), ciphertext);
    });

    test('keeps a permanently missing canonical file fail-closed', () async {
      final missingFile = File('${sandbox.path}/missing/profile.json');

      await expectLater(
        ProfileCrypto.decryptFile(missingFile, 'client-secret'),
        throwsA(
          isA<FileSystemException>().having(ProfileCrypto.isMissingFileError, 'missing-file classification', isTrue),
        ),
      );
      expect(await missingFile.exists(), isFalse);
    });

    test('classifies missing-file errors without treating unrelated errors as absence', () {
      expect(ProfileCrypto.isMissingFileError(const PathNotFoundException('/missing', OSError('missing', 2))), isTrue);
      expect(ProfileCrypto.isMissingFileError(const FileSystemException('permission denied')), isFalse);
      expect(ProfileCrypto.isMissingFileError(ArgumentError('not a file error')), isFalse);
    });
  });
}
