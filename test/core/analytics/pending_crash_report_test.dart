import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:loggy/loggy.dart';
import 'package:marten/core/analytics/analytics_filter.dart';
import 'package:marten/core/analytics/analytics_logger.dart';
import 'package:marten/core/analytics/crash_reporting_backend.dart';
import 'package:marten/core/analytics/pending_crash_report.dart';

void main() {
  late Directory directory;
  final reporters = <CrashlyticsLoggyIntegration>[];

  CrashlyticsLoggyIntegration reporterFor({CrashReportingBackend? backend}) {
    final reporter = CrashlyticsLoggyIntegration(backend: backend);
    reporters.add(reporter);
    return reporter;
  }

  setUp(() async {
    reporters.clear();
    directory = await Directory.systemTemp.createTemp('marten-crash-reports-');
  });

  tearDown(() async {
    for (final reporter in reporters) {
      await reporter.flush();
      await reporter.disable();
    }
    if (await directory.exists()) await directory.delete(recursive: true);
  });

  test('persists redacted early errors and replays after reporter recreation', () async {
    final store = FilePendingCrashReportStore(directory);
    final first = reporterFor();
    const privateValues = <String>[
      'person@example.com',
      'https://route.private.example/sub/private-subscription-token?access_token=private-access-token',
      'authorization=Bearer-private-token',
      '192.0.2.10',
      '550e8400-e29b-41d4-a716-446655440000',
    ];
    await first.configureLocalCapture(store: store, enabled: true);
    first.onLog(
      LogRecord(
        LogLevel.error,
        'Flutter Error: failed for ${privateValues.join(' ')} token=${'s' * 40}',
        'app',
        StateError('failure: ${privateValues.join(' ')} token=${'s' * 40}'),
      ),
    );
    await first.flush();

    final persisted = await FilePendingCrashReportStore(directory).load();
    expect(persisted, hasLength(1));
    expect(persisted.values.single.timestampMs, greaterThan(0));
    final reportFile = File('${directory.path}/report_0.json');
    final onDisk = await reportFile.readAsString();
    for (final privateValue in <String>[
      ...privateValues,
      's' * 40,
      'route.private.example',
      'private-subscription-token',
      'private-access-token',
      'Bearer-private-token',
    ]) {
      expect(onDisk, isNot(contains(privateValue)), reason: privateValue);
    }
    expect(onDisk, contains('[redacted-email]'));
    expect(onDisk, contains('token=[redacted]'));
    expect(onDisk, contains('authorization=[redacted]'));

    final backend = RecordingBackend();
    final recreated = reporterFor(backend: backend);
    await recreated.configureLocalCapture(store: store, enabled: true);
    expect(await recreated.enable(), isTrue);
    await recreated.flush();

    expect(backend.reports, hasLength(1));
    final report = backend.reports.single;
    final delivered = '${report.error} ${report.stackTrace} ${report.reason} ${report.information.join(' ')}';
    for (final privateValue in <String>[
      ...privateValues,
      's' * 40,
      'route.private.example',
      'private-subscription-token',
      'private-access-token',
      'Bearer-private-token',
    ]) {
      expect(delivered, isNot(contains(privateValue)), reason: privateValue);
    }
    expect(delivered, contains('[redacted-email]'));
    expect(delivered, contains('token=[redacted]'));
    expect(delivered, contains('authorization=[redacted]'));
    expect(await store.load(), isEmpty);
  });

  test('bounds the persistent queue and ignores errors beyond its capacity', () async {
    final store = FilePendingCrashReportStore(directory);
    final reporter = reporterFor();
    await reporter.configureLocalCapture(store: store, enabled: true);

    for (var index = 0; index < pendingCrashReportLimit + 3; index++) {
      reporter.onLog(LogRecord(LogLevel.error, 'early failure $index', 'test', StateError('failure $index')));
    }
    await reporter.flush();

    final reports = await store.load();
    expect(reports, hasLength(pendingCrashReportLimit));
    final retainedErrors = reports.values.map((report) => report.error.message).toList(growable: false);
    expect(retainedErrors, hasLength(pendingCrashReportLimit));
    expect(
      retainedErrors,
      orderedEquals(List<String>.generate(pendingCrashReportLimit, (i) => 'Bad state: failure $i')),
    );
    expect(retainedErrors.join('\n'), isNot(contains('failure $pendingCrashReportLimit')));
    expect(await directory.list().length, pendingCrashReportLimit);
  });

  test('retains one bounded fatal record after pending delivery removal and clears it on opt-out', () async {
    final store = FilePendingCrashReportStore(directory);
    final report = PendingCrashReport(
      error: const SanitizedCrashException('StateError', 'fatal marker'),
      stack: StackTrace.fromString('#0      native frame'),
      reason: 'fatal test',
      context: const <String>['context line'],
      fatal: true,
      timestampMs: 123456,
    );
    final oversized = PendingCrashReport(
      error: const SanitizedCrashException('StateError', 'oversized fatal marker'),
      stack: StackTrace.fromString('x'),
      reason: 'oversized',
      context: const <String>[],
      fatal: true,
      timestampMs: 987654,
    );
    final oversizedReport = PendingCrashReport(
      error: oversized.error,
      stack: StackTrace.fromString('x' * FilePendingCrashReportStore.maxReportBytes),
      reason: oversized.reason,
      context: oversized.context,
      fatal: oversized.fatal,
      timestampMs: oversized.timestampMs,
    );

    await store.write(0, report);
    await store.retainFatal(report);
    await store.remove(0);

    final lastFatalFile = File('${directory.path}/last-fatal.json');
    expect(await store.load(), isEmpty);
    expect(await lastFatalFile.exists(), isTrue);
    expect(await lastFatalFile.length(), lessThanOrEqualTo(FilePendingCrashReportStore.maxReportBytes));
    expect((await store.readLastFatal())?.timestampMs, report.timestampMs);

    await store.retainFatal(oversizedReport);
    expect((await store.readLastFatal())?.timestampMs, report.timestampMs);

    await store.clear();
    expect(await store.readLastFatal(), isNull);
    expect(await lastFatalFile.exists(), isFalse);
  });

  test('archives a fatal report locally while an enabled SDK backend also receives it', () async {
    final store = FilePendingCrashReportStore(directory);
    final backend = RecordingBackend();
    final reporter = reporterFor(backend: backend);
    await reporter.configureLocalCapture(store: store, enabled: true);
    expect(await reporter.enable(), isTrue);

    const privateValues = <String>[
      'person@example.com',
      'edge.private.example',
      'private-subscription-token',
      'private-access-token',
      '198.51.100.18',
      '550e8400-e29b-41d4-a716-446655440000',
    ];
    final privateException =
        'fatal exception '
        'email=${privateValues[0]} host=${privateValues[1]} token=${privateValues[2]} '
        'access_token=${privateValues[3]} address=${privateValues[4]} uuid=${privateValues[5]}';
    const privateStack =
        'https://edge.private.example/sub/private-subscription-token?access_token=private-access-token';

    await reporter.recordError(
      StateError(privateException),
      StackTrace.fromString(
        '#0      app.marten.client.MainActivity.onCreate (package:marten/native_startup/native.dart:57:1)\n'
        '#1      privateFrame ($privateStack address=198.51.100.18)',
      ),
      reason: 'fatal evidence $privateException',
      fatal: true,
    );
    await reporter.flush();

    expect(backend.reports, hasLength(1));
    expect(backend.reports.single.fatal, isTrue);
    expect(await store.load(), isEmpty);
    final retained = await store.readLastFatal();
    expect(retained, isNotNull);
    expect(retained!.timestampMs, greaterThan(0));
    expect(retained.stack.toString(), contains('app.marten.client.MainActivity.onCreate'));

    final snapshot = await reporter.localEvidenceSnapshot();
    expect(snapshot, contains('MARTEN_FLUTTER_LOCAL_FATAL status=available timestamp_ms=${retained.timestampMs}'));
    expect(snapshot, contains('type=StateError'));
    expect(snapshot, contains('app.marten.client.MainActivity.onCreate'));
    final locallyRetained = '${retained.error} ${retained.reason} ${retained.stack} $snapshot';
    for (final privateValue in privateValues) {
      expect(locallyRetained, isNot(contains(privateValue)), reason: privateValue);
    }

    await reporter.configureLocalCapture(store: store, enabled: false);
    expect(await reporter.localEvidenceSnapshot(), 'MARTEN_FLUTTER_LOCAL_FATAL status=disabled');
    expect(await store.readLastFatal(), isNull);
  });

  test('opt-out clears saved reports and cancels queued local captures', () async {
    final store = FilePendingCrashReportStore(directory);
    final reporter = reporterFor();
    await reporter.configureLocalCapture(store: store, enabled: true);
    reporter.onLog(LogRecord(LogLevel.error, 'queued failure', 'test', StateError('queued failure')));
    await reporter.configureLocalCapture(store: store, enabled: false);
    await reporter.flush();

    expect(await store.load(), isEmpty);
    expect(reporter.contextSnapshot, isEmpty);
  });

  test('failed backend admission is retryable and concurrent admission coalesces', () async {
    final backend = RecordingBackend(failCollectionEnableOnce: true);
    final reporter = reporterFor(backend: backend);
    await reporter.configureLocalCapture(store: FilePendingCrashReportStore(directory), enabled: true);
    reporter.onLog(LogRecord(LogLevel.error, 'saved while backend is down', 'test', StateError('offline')));
    await reporter.flush();

    expect(await reporter.enable(), isFalse);
    expect(reporter.isEnabled, isFalse);
    final firstEnable = reporter.enable();
    final secondEnable = reporter.enable();
    expect(await Future.wait(<Future<bool>>[firstEnable, secondEnable]), everyElement(isTrue));
    await reporter.flush();

    expect(backend.collectionEnableCalls, 2);
    expect(backend.reports, hasLength(1));
    expect(reporter.isEnabled, isTrue);
  });

  test('resume retries failed admission without a timer or polling loop', () async {
    final backend = RecordingBackend(failCollectionEnableOnce: true);
    final reporter = reporterFor(backend: backend);
    await reporter.configureLocalCapture(store: FilePendingCrashReportStore(directory), enabled: true);
    reporter.onResume = () => reporter.enable();

    expect(await reporter.enable(), isFalse);
    reporter.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await reporter.flush();

    expect(reporter.isEnabled, isTrue);
    expect(backend.collectionEnableCalls, 2);
  });

  test('failed delivery remains local and is replayed by the next explicit admission', () async {
    final backend = RecordingBackend(failRecordOnce: true);
    final store = FilePendingCrashReportStore(directory);
    final reporter = reporterFor(backend: backend);
    await reporter.configureLocalCapture(store: store, enabled: true);
    expect(await reporter.enable(), isTrue);

    reporter.onLog(LogRecord(LogLevel.error, 'Flutter Error: delivery failed once', 'app', StateError('retain me')));
    await reporter.flush();

    expect(reporter.isEnabled, isFalse);
    expect(await store.load(), hasLength(1));
    expect(await reporter.enable(), isTrue);
    await reporter.flush();

    expect(backend.reports, hasLength(1));
    expect(backend.reports.single.error.toString(), contains('retain me'));
    expect(backend.reports.single.fatal, isTrue);
    expect(await store.load(), isEmpty);
  });

  test('opt-out during backend initialization cancels admission and purges the spool', () async {
    final backend = RecordingBackend(blockCustomKeys: true);
    final store = FilePendingCrashReportStore(directory);
    final reporter = reporterFor(backend: backend);
    await reporter.configureLocalCapture(store: store, enabled: true);
    reporter.onLog(LogRecord(LogLevel.error, 'queued before opt out', 'test', StateError('must purge')));
    await reporter.flush();

    final enabling = reporter.enable();
    late final Future<void> disabling;
    try {
      await backend.customKeyStarted.future.timeout(const Duration(seconds: 2));
      disabling = reporter.disable();
    } finally {
      if (!backend.releaseCustomKeys.isCompleted) backend.releaseCustomKeys.complete();
    }
    expect(await enabling, isFalse);
    await disabling;

    expect(reporter.isEnabled, isFalse);
    expect(backend.reports, isEmpty);
    expect(backend.collectionEnabled.last, isFalse);
    expect(await store.load(), isEmpty);
  });
}

class RecordingBackend implements CrashReportingBackend {
  RecordingBackend({this.failCollectionEnableOnce = false, this.failRecordOnce = false, this.blockCustomKeys = false});

  final bool failCollectionEnableOnce;
  final bool failRecordOnce;
  final bool blockCustomKeys;
  final List<RecordedReport> reports = <RecordedReport>[];
  final List<bool> collectionEnabled = <bool>[];
  final Completer<void> customKeyStarted = Completer<void>();
  final Completer<void> releaseCustomKeys = Completer<void>();
  int collectionEnableCalls = 0;
  bool _recordFailed = false;

  @override
  Future<void> deleteUnsentReports() async {}

  @override
  Future<void> recordError(
    Object error,
    StackTrace stackTrace, {
    required String reason,
    required Iterable<Object> information,
    required bool fatal,
  }) async {
    if (failRecordOnce && !_recordFailed) {
      _recordFailed = true;
      throw StateError('backend record failed');
    }
    reports.add(RecordedReport(error, stackTrace, reason, List<Object>.of(information), fatal));
  }

  @override
  Future<void> setCollectionEnabled(bool enabled) async {
    collectionEnabled.add(enabled);
    if (!enabled) return;
    collectionEnableCalls++;
    if (failCollectionEnableOnce && collectionEnableCalls == 1) {
      throw StateError('backend initialization failed');
    }
  }

  @override
  Future<void> setCustomKey(String key, Object value) async {
    if (!blockCustomKeys || releaseCustomKeys.isCompleted) return;
    if (!customKeyStarted.isCompleted) customKeyStarted.complete();
    await releaseCustomKeys.future;
  }

  @override
  Future<void> log(String message) async {}
}

class RecordedReport {
  const RecordedReport(this.error, this.stackTrace, this.reason, this.information, this.fatal);

  final Object error;
  final StackTrace stackTrace;
  final String reason;
  final List<Object> information;
  final bool fatal;
}
