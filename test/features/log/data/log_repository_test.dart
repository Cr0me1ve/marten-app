import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:loggy/loggy.dart';
import 'package:marten/core/logger/log_file_retention.dart';
import 'package:marten/core/logger/logger_controller.dart';
import 'package:marten/features/log/data/log_path_resolver.dart';
import 'package:marten/features/log/data/log_repository.dart';
import 'package:marten/martencore/marten_core_service_provider.dart';

void main() {
  group('LogRepositoryImpl log-file coordination', () {
    late Directory tempDir;
    late ProviderContainer container;
    late LogPathResolver resolver;
    late LogRepositoryImpl repository;

    final metadata = LogExportMetadata(
      generatedAt: DateTime.utc(2026, 8, 10, 20, 5),
      appName: 'Marten',
      appVersion: '0.6.8',
      appBuildNumber: '608',
      platform: 'android',
      timeZoneOffset: const Duration(hours: 3),
      timeZoneName: 'MSK',
    );

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('marten-log-repository-test-');
      resolver = LogPathResolver(tempDir);
      container = ProviderContainer();
      final coreService = container.read(martenCoreServiceProvider);
      await coreService.setCoreLogFilePath(resolver.coreFile().path);
      LoggerController.init(resolver.appFile().path, debugConsole: false);
      repository = LogRepositoryImpl(singbox: coreService, logPathResolver: resolver);
    });

    tearDown(() async {
      await repository.singbox.runCoreLogSynchronized(() async {});
      await LoggerController.instance.runAppLogSynchronized(() async {});
      await LoggerController.instance.removePrinter('app');
      container.dispose();
      if (await tempDir.exists()) await tempDir.delete(recursive: true);
    });

    test('exports a fresh redacted snapshot after both synchronized writers flush', () async {
      await resolver.coreFile().writeAsString('core first snapshot https://private.example.test/route\n', flush: true);
      LoggerController.instance.onLog(
        LogRecord(LogLevel.info, 'queued app line access_token=first-private-token', 'test'),
      );

      final firstFile = await repository.prepareShareFile(metadata);
      final firstContent = await firstFile.readAsString();

      expect(firstContent, contains('core first snapshot'));
      expect(firstContent, contains('queued app line'));
      expect(firstContent, isNot(contains('private.example.test')));
      expect(firstContent, isNot(contains('first-private-token')));

      final cleared = await repository.clearLogs().run();
      expect(cleared.isRight(), isTrue);
      await resolver.coreFile().writeAsString('core second snapshot\n', flush: true);
      LoggerController.instance.onLog(LogRecord(LogLevel.info, 'queued second app line', 'test'));

      final secondFile = await repository.prepareShareFile(metadata);
      final secondContent = await secondFile.readAsString();

      expect(secondFile.path, firstFile.path);
      expect(secondContent, contains('core second snapshot'));
      expect(secondContent, contains('queued second app line'));
      expect(secondContent, isNot(contains('core first snapshot')));
      expect(secondContent, isNot(contains('queued app line')));
      expect(
        firstContent,
        contains('core first snapshot'),
        reason: 'the first captured value remains an immutable snapshot',
      );
    });

    test('watchLogs returns one ordered persisted snapshot with duplicates merged', () async {
      final baseTime = DateTime.now().subtract(const Duration(minutes: 3));
      String line(DateTime time, String level, String message) =>
          '${LogFileRetention.formatTimestamp(time)} - [$level] CORE: $message';
      const duplicate = 'shared event';
      await resolver.coreFile().writeAsString(
        '${[line(baseTime, 'INFO', duplicate), line(baseTime.add(const Duration(seconds: 2)), 'ERROR', 'core final event')].join('\n')}\n',
        flush: true,
      );
      await resolver.appFile().writeAsString(
        '${[line(baseTime, 'INFO', duplicate), line(baseTime.add(const Duration(seconds: 1)), 'WARN', 'app middle event')].join('\n')}\n',
        flush: true,
      );

      final snapshot = await repository.watchLogs().first;
      final logs = snapshot.match((failure) => fail('could not read persisted logs: $failure'), (value) => value);

      expect(logs.map((log) => log.message), [
        'CORE: shared event',
        'CORE: app middle event',
        'CORE: core final event',
      ]);
      expect(logs.where((log) => log.message == 'CORE: $duplicate'), hasLength(1));
      expect(logs.map((log) => log.time), [
        baseTime,
        baseTime.add(const Duration(seconds: 1)),
        baseTime.add(const Duration(seconds: 2)),
      ]);
    });

    test('does not let a queued app write reappear after clearLogs', () async {
      LoggerController.instance.onLog(LogRecord(LogLevel.info, 'must be cleared', 'test'));

      final result = await repository.clearLogs().run();
      await LoggerController.instance.runAppLogSynchronized(() async {});

      expect(result.isRight(), isTrue);
      expect(await resolver.appFile().readAsString(), isEmpty);
      expect(await resolver.coreFile().readAsString(), isEmpty);

      final emptySnapshot = await repository.watchLogs().first;
      final emptyLogs = emptySnapshot.match((_) => null, (logs) => logs);
      expect(emptyLogs, isEmpty);

      LoggerController.instance.onLog(LogRecord(LogLevel.info, 'new post-clear event', 'test'));
      await LoggerController.instance.runAppLogSynchronized(() async {});
      final nextSnapshot = await repository.watchLogs().first;
      final nextLogs = nextSnapshot.match((_) => null, (logs) => logs);
      expect(nextLogs?.map((log) => log.message), ['test: new post-clear event']);
    });
  });
}
