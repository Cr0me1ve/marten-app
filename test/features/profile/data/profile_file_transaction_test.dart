import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart';
import 'package:marten/features/profile/data/profile_file_transaction.dart';
import 'package:marten/features/profile/model/profile_failure.dart';

Future<Set<String>> _filesIn(Directory directory) async => {
  for (final entity in await directory.list().toList())
    if (entity is File) entity.path,
};

void main() {
  late Directory transactionRoot;

  setUp(() async {
    transactionRoot = await Directory.systemTemp.createTemp('marten-profile-transaction-');
  });

  tearDown(() async {
    if (await transactionRoot.exists()) await transactionRoot.delete(recursive: true);
  });

  test('restores the encrypted last-good bytes when a later operation returns Left', () async {
    final destination = File('${transactionRoot.path}/profile.json');
    const lastGood = 'MARTEN_ENC_V1:previous-ciphertext';
    const candidate = 'MARTEN_ENC_V1:candidate-ciphertext';
    await destination.writeAsString(lastGood, flush: true);

    final result = await withProfileFileRollback<String>(
      destination,
      () => TaskEither.tryCatch(() async {
        await destination.writeAsString(candidate, flush: true);
        throw const ProfileFailure.unexpected('database commit failed');
      }, (error, stackTrace) => error is ProfileFailure ? error : ProfileFailure.unexpected(error, stackTrace)),
    ).run();

    expect(result.isLeft(), isTrue);
    expect(await destination.readAsString(), lastGood);
    expect(await _filesIn(transactionRoot), {destination.path});
  });

  test('restores the prior bytes when the operation throws before producing a task result', () async {
    final destination = File('${transactionRoot.path}/profile.json');
    const lastGood = 'MARTEN_ENC_V1:prior-generation';
    await destination.writeAsString(lastGood, flush: true);

    final result = await withProfileFileRollback<void>(
      destination,
      () => throw StateError('database adapter failed to create its task'),
    ).run();

    expect(result.isLeft(), isTrue);
    expect(await destination.readAsString(), lastGood);
    expect(await _filesIn(transactionRoot), {destination.path});
  });

  test('removes a new candidate file when insertion returns Left', () async {
    final destination = File('${transactionRoot.path}/profile.json');

    final result = await withProfileFileRollback<Unit>(
      destination,
      () => TaskEither.tryCatch(() async {
        await destination.writeAsString('MARTEN_ENC_V1:new-profile', flush: true);
        throw StateError('insert failed');
      }, ProfileFailure.unexpected),
    ).run();

    expect(result.isLeft(), isTrue);
    expect(await destination.exists(), isFalse);
    expect(await _filesIn(transactionRoot), isEmpty);
  });

  test('keeps the replacement only after the complete operation succeeds', () async {
    final destination = File('${transactionRoot.path}/profile.json');
    const previous = 'MARTEN_ENC_V1:old';
    const committed = 'MARTEN_ENC_V1:committed';
    await destination.writeAsString(previous, flush: true);

    final result = await withProfileFileRollback<Unit>(
      destination,
      () => TaskEither<ProfileFailure, Unit>.tryCatch(() async {
        await destination.writeAsString(committed, flush: true);
        return unit;
      }, ProfileFailure.unexpected),
    ).run();

    expect(result.isRight(), isTrue);
    expect(await destination.readAsString(), committed);
    expect(await _filesIn(transactionRoot), {destination.path});
  });

  test('concurrent readers see only the old or candidate encrypted file during rollback', () async {
    final destination = File('${transactionRoot.path}/profile.json');
    const previous = 'MARTEN_ENC_V1:previous-generation';
    const replacement = 'MARTEN_ENC_V1:replacement-generation';
    await destination.writeAsString(previous, flush: true);
    final stagedCandidate = File('${destination.path}.candidate');

    final candidateVisible = Completer<void>();
    final replacementRead = Completer<void>();
    final previousRead = Completer<void>();
    final allowRollback = Completer<void>();
    var keepReading = true;
    var sawMissingPath = false;
    final observedValues = <String>{};
    addTearDown(() {
      keepReading = false;
      if (!allowRollback.isCompleted) allowRollback.complete();
    });

    final transaction = withProfileFileRollback<Unit>(
      destination,
      () => TaskEither.tryCatch(() async {
        await stagedCandidate.writeAsString(replacement, flush: true);
        await stagedCandidate.rename(destination.path);
        candidateVisible.complete();
        await allowRollback.future;
        throw const ProfileFailure.unexpected('later database write failed');
      }, (error, stackTrace) => error is ProfileFailure ? error : ProfileFailure.unexpected(error, stackTrace)),
    );
    final transactionResult = transaction.run();
    await candidateVisible.future.timeout(const Duration(seconds: 5));

    final concurrentReader = () async {
      while (keepReading) {
        try {
          final value = await destination.readAsString();
          observedValues.add(value);
          if (value == replacement && !replacementRead.isCompleted) replacementRead.complete();
          if (value == previous && !previousRead.isCompleted) previousRead.complete();
        } on FileSystemException catch (error) {
          if (error is PathNotFoundException || error.osError?.errorCode == 2) {
            sawMissingPath = true;
          } else {
            rethrow;
          }
        }
      }
    }();
    await replacementRead.future.timeout(const Duration(seconds: 5));
    allowRollback.complete();
    await previousRead.future.timeout(const Duration(seconds: 5));
    final result = await transactionResult.timeout(const Duration(seconds: 5));
    keepReading = false;
    await concurrentReader.timeout(const Duration(seconds: 5));

    expect(result.isLeft(), isTrue);
    expect(observedValues, containsAll({previous, replacement}));
    expect(sawMissingPath, isFalse, reason: 'promotion of the backup must not unlink the canonical path');
    expect(await destination.readAsString(), previous);
    expect(await _filesIn(transactionRoot), {destination.path});
  });
}
