import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart';
import 'package:marten/features/profile/data/temporary_profile_file.dart';
import 'package:marten/features/profile/model/profile_failure.dart';

void main() {
  late Directory scratchRoot;

  setUp(() async {
    scratchRoot = await Directory.systemTemp.createTemp('marten-profile-temp-test-');
  });

  tearDown(() async {
    if (await scratchRoot.exists()) await scratchRoot.delete(recursive: true);
  });

  test('owns its lease from lazy task execution until the nested operation completes', () async {
    final lease = File('${scratchRoot.path}/nested/profile.tmp');
    final entered = Completer<void>();
    final release = Completer<void>();
    addTearDown(() {
      if (!release.isCompleted) release.complete();
    });
    var operationStarted = false;
    final task = withTemporaryProfileFile(
      lease,
      () => TaskEither<ProfileFailure, String>.tryCatch(() async {
        operationStarted = true;
        await lease.writeAsString('plaintext candidate', flush: true);
        entered.complete();
        await release.future;
        expect(await lease.readAsString(), 'plaintext candidate');
        return 'parsed';
      }, ProfileFailure.unexpected),
    );

    expect(operationStarted, isFalse);
    expect(await lease.parent.exists(), isFalse);
    final running = task.run();
    await entered.future.timeout(const Duration(seconds: 5));
    expect(operationStarted, isTrue);
    expect(await lease.exists(), isTrue);

    release.complete();
    final result = await running.timeout(const Duration(seconds: 5));

    expect(result.getOrElse((_) => 'failure'), 'parsed');
    expect(await lease.exists(), isFalse);
    expect(await lease.parent.exists(), isTrue, reason: 'the lease owns its file, not the containing directory');
  });

  test('removes only its own file after a nested Left result', () async {
    final lease = File('${scratchRoot.path}/profile.tmp');
    final neighbor = File('${scratchRoot.path}/neighbor.tmp');
    await lease.writeAsString('candidate plaintext');
    await neighbor.writeAsString('separate owner');
    final task = withTemporaryProfileFile<String>(
      lease,
      () => TaskEither.left(const ProfileFailure.invalidConfig('invalid candidate')),
    );

    final result = await task.run();

    expect(result.isLeft(), isTrue);
    expect(await lease.exists(), isFalse);
    expect(await neighbor.readAsString(), 'separate owner');
  });

  test('cleans the lease when the callback throws before returning a TaskEither', () async {
    final lease = File('${scratchRoot.path}/profile.tmp');
    await lease.writeAsString('candidate plaintext');

    final result = await withTemporaryProfileFile<String>(
      lease,
      () => throw const FileSystemException('operation could not start'),
    ).run();

    expect(result.isLeft(), isTrue);
    expect(await lease.exists(), isFalse);
  });
}
