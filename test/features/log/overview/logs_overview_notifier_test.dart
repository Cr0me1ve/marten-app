import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:marten/features/log/data/log_data_providers.dart';
import 'package:marten/features/log/data/log_path_resolver.dart';
import 'package:marten/features/log/data/log_repository.dart';
import 'package:marten/features/log/model/log_entity.dart';
import 'package:marten/features/log/model/log_failure.dart';
import 'package:marten/features/log/overview/logs_overview_notifier.dart';
import 'package:marten/martencore/init_signal.dart';

void main() {
  group('LogsOverviewNotifier repository ownership and snapshots', () {
    test('does not crash when log repository future is still loading', () async {
      final completer = Completer<LogRepository>();
      final container = ProviderContainer(overrides: [logRepositoryProvider.overrideWith((_) => completer.future)]);
      addTearDown(container.dispose);

      final uncaughtErrors = <Object?>[];
      await runZonedGuarded(
        () async {
          expect(() => container.read(logsOverviewNotifierProvider), returnsNormally);
          expect(container.read(logsOverviewNotifierProvider).logs, const AsyncLoading<List<LogEntity>>());
          await Future<void>.microtask(() {});
        },
        (error, stackTrace) {
          uncaughtErrors.add(error);
        },
      );

      expect(uncaughtErrors, isEmpty);
      expect(completer.isCompleted, isFalse);
    });

    test('attaches listener after repository future resolves and emits logs', () async {
      final repository = _TrackingLogRepository();
      final completer = Completer<LogRepository>();
      final container = ProviderContainer(overrides: [logRepositoryProvider.overrideWith((_) => completer.future)]);
      final logsArrived = Completer<void>();

      final uncaughtErrors = <Object?>[];
      await runZonedGuarded(
        () async {
          expect(() => container.read(logsOverviewNotifierProvider), returnsNormally);
          expect(container.read(logsOverviewNotifierProvider).logs, const AsyncLoading<List<LogEntity>>());
          final subscription = container.listen(logsOverviewNotifierProvider, (_, next) {
            if (next.logs.asData?.value.any((log) => log.message == 'first line') == true && !logsArrived.isCompleted) {
              logsArrived.complete();
            }
          }, fireImmediately: true);
          _addNotifierCleanup(container, repository, closeListener: subscription.close);

          completer.complete(repository);
          await repository.watchStarted.future.timeout(const Duration(seconds: 3));

          repository.emit([const LogEntity(message: 'first line')]);
          await logsArrived.future.timeout(const Duration(seconds: 3));
        },
        (error, stackTrace) {
          uncaughtErrors.add(error);
        },
      );

      expect(uncaughtErrors, isEmpty);
      expect(repository.watchCalls, 1);
      final state = container.read(logsOverviewNotifierProvider);
      expect(state.logs, isA<AsyncData<List<LogEntity>>>());
      expect((state.logs as AsyncData<List<LogEntity>>).value.single.message, 'first line');
    });

    test('does not attach listener or leak when disposed before repository resolves', () async {
      final repository = _TrackingLogRepository();
      final completer = Completer<LogRepository>();
      final uncaughtErrors = <Object?>[];
      addTearDown(repository.close);

      await runZonedGuarded(
        () async {
          final container = ProviderContainer(overrides: [logRepositoryProvider.overrideWith((_) => completer.future)]);
          expect(() => container.read(logsOverviewNotifierProvider), returnsNormally);
          expect(container.read(logsOverviewNotifierProvider).logs, const AsyncLoading<List<LogEntity>>());

          container.dispose();
          completer.complete(repository);
          await Future<void>.delayed(Duration.zero);
        },
        (error, stackTrace) {
          uncaughtErrors.add(error);
        },
      );

      expect(uncaughtErrors, isEmpty);
      expect(repository.watchCalls, 0);
    });

    test('keeps one watch call when restart happens while repository is still loading', () async {
      final repository = _TrackingLogRepository();
      final completer = Completer<LogRepository>();
      final container = ProviderContainer(overrides: [logRepositoryProvider.overrideWith((_) => completer.future)]);
      final subscription = container.listen(logsOverviewNotifierProvider, (_, _) {}, fireImmediately: true);
      _addNotifierCleanup(container, repository, closeListener: subscription.close);

      final uncaughtErrors = <Object?>[];
      await runZonedGuarded(
        () async {
          container.read(coreRestartSignalProvider.notifier).restart();
          completer.complete(repository);
          await repository.watchStarted.future.timeout(const Duration(seconds: 3));
        },
        (error, stackTrace) {
          uncaughtErrors.add(error);
        },
      );

      expect(uncaughtErrors, isEmpty);
      expect(repository.watchCalls, 1);
    });

    test('waits for repository before clear and calls clearLogs exactly once', () async {
      final repository = _TrackingLogRepository();
      final completer = Completer<LogRepository>();
      final container = ProviderContainer(overrides: [logRepositoryProvider.overrideWith((_) => completer.future)]);
      _addNotifierCleanup(container, repository);

      final uncaughtErrors = <Object?>[];
      await runZonedGuarded(
        () async {
          expect(() => container.read(logsOverviewNotifierProvider), returnsNormally);

          final clearResult = container.read(logsOverviewNotifierProvider.notifier).clear();
          expect(repository.clearCalls, 0);

          completer.complete(repository);
          await clearResult;
          expect(repository.clearCalls, 1);
        },
        (error, stackTrace) {
          uncaughtErrors.add(error);
        },
      );

      expect(uncaughtErrors, isEmpty);
    });

    test('recovers from a repository failure using the same owned watcher', () async {
      final repository = _TrackingLogRepository();
      final completer = Completer<LogRepository>();
      final container = ProviderContainer(overrides: [logRepositoryProvider.overrideWith((_) => completer.future)]);
      final failureVisible = Completer<void>();
      final recovered = Completer<void>();
      final subscription = container.listen(logsOverviewNotifierProvider, (_, next) {
        if (next.logs.hasError && !failureVisible.isCompleted) failureVisible.complete();
        if (next.logs.asData?.value.any((log) => log.message == 'recovered snapshot') == true &&
            !recovered.isCompleted) {
          recovered.complete();
        }
      }, fireImmediately: true);
      _addNotifierCleanup(container, repository, closeListener: subscription.close);

      completer.complete(repository);
      await repository.watchStarted.future.timeout(const Duration(seconds: 3));
      repository.emitFailure(const LogFailure.unexpected('persisted log read failed'));
      await failureVisible.future.timeout(const Duration(seconds: 3));

      final failed = container.read(logsOverviewNotifierProvider).logs;
      expect(failed, isA<AsyncError<List<LogEntity>>>());
      expect(failed.asError?.error, isA<LogFailure>());

      repository.emit([const LogEntity(message: 'recovered snapshot')]);
      await recovered.future.timeout(const Duration(seconds: 3));

      final state = container.read(logsOverviewNotifierProvider);
      expect(state.logs.asData?.value.single.message, 'recovered snapshot');
      expect(repository.watchCalls, 1, reason: 'recovery remains owned by the current subscription');
    });
  });
}

void _addNotifierCleanup(
  ProviderContainer container,
  _TrackingLogRepository repository, {
  void Function()? closeListener,
}) {
  addTearDown(() async {
    closeListener?.call();
    container.dispose();
    await repository.close();
  });
}

final class _TrackingLogRepository implements LogRepository {
  _TrackingLogRepository() : _watchLogsController = StreamController<Either<LogFailure, List<LogEntity>>>.broadcast();

  final StreamController<Either<LogFailure, List<LogEntity>>> _watchLogsController;
  final Completer<void> watchStarted = Completer<void>();
  int watchCalls = 0;
  int clearCalls = 0;
  Future<void>? _closeFuture;

  void emit(List<LogEntity> logs) {
    _watchLogsController.add(right(logs));
  }

  void emitFailure(LogFailure failure) {
    _watchLogsController.add(left(failure));
  }

  Future<void> close() => _closeFuture ??= _watchLogsController.close();

  @override
  TaskEither<LogFailure, Unit> init() => TaskEither.right(unit);

  @override
  Stream<Either<LogFailure, List<LogEntity>>> watchLogs() {
    watchCalls++;
    if (!watchStarted.isCompleted) watchStarted.complete();
    return _watchLogsController.stream;
  }

  @override
  TaskEither<LogFailure, Unit> clearLogs() {
    clearCalls++;
    return TaskEither.right(unit);
  }

  @override
  Future<File> prepareShareFile(LogExportMetadata metadata) {
    throw UnimplementedError();
  }
}
