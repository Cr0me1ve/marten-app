import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:marten/features/connection/notifier/connection_notifier.dart';
import 'package:marten/features/stats/data/stats_data_providers.dart';
import 'package:marten/features/stats/data/stats_repository.dart';
import 'package:marten/features/stats/model/stats_failure.dart';
import 'package:marten/features/stats/notifier/stats_notifier.dart';
import 'package:marten/martencore/generated/v2/hcore/hcore.pb.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => _sendLifecycle(AppLifecycleState.resumed));

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    _sendLifecycle(AppLifecycleState.resumed);
  });

  test('Android hidden, paused, and detached states cancel immediately and resume exactly once', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final repository = _ControlledStatsRepository();
    final context = _createContext(repository: repository, serviceRunning: Future.value(true));
    addTearDown(() => _disposeContext(context));

    await repository.waitForActiveSubscriptions(1);
    for (final backgroundState in <AppLifecycleState>[
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
      AppLifecycleState.detached,
    ]) {
      final priorWatchCalls = repository.watchCalls;
      final priorCancellations = repository.cancelledSubscriptions;

      _sendLifecycle(backgroundState);
      await repository.waitForCancelledSubscriptions(priorCancellations + 1);
      expect(repository.activeSubscriptions, 0, reason: '$backgroundState cancels with the provider still mounted');

      _sendLifecycle(AppLifecycleState.resumed);
      await repository.waitForWatchCalls(priorWatchCalls + 1);
      await repository.waitForActiveSubscriptions(1);
      expect(repository.watchCalls, priorWatchCalls + 1, reason: 'one resume creates one replacement subscription');
      expect(repository.maximumActiveSubscriptions, 1);
    }
  });

  test('samples resume normally and a canceled stream cannot replace paused stats', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final repository = _ControlledStatsRepository();
    final context = _createContext(repository: repository, serviceRunning: Future.value(true));
    addTearDown(() => _disposeContext(context));
    await repository.waitForActiveSubscriptions(1);

    final firstSample = SystemInfo(connectionsIn: 17);
    final firstValue = context.valueCount;
    repository.emit(0, firstSample);
    await context.waitForValueCount(firstValue + 1);
    expect(context.latestValue?.connectionsIn, 17);

    final canceledController = repository.controllerAt(0);
    final valueBeforePause = context.valueCount;
    _sendLifecycle(AppLifecycleState.paused);
    await repository.waitForCancelledSubscriptions(1);
    await context.waitForValueCount(valueBeforePause + 1);
    expect(context.latestValue?.connectionsIn, 0, reason: 'background state publishes empty statistics');

    final pausedValueCount = context.valueCount;
    canceledController.add(right<StatsFailure, SystemInfo>(SystemInfo(connectionsIn: 29)));
    expect(context.valueCount, pausedValueCount, reason: 'the canceled stream no longer has a listener');
    expect(context.latestValue?.connectionsIn, 0);

    _sendLifecycle(AppLifecycleState.resumed);
    await repository.waitForWatchCalls(2);
    await repository.waitForActiveSubscriptions(1);
    expect(repository.cancelledSubscriptions, 1);

    final resumedValue = SystemInfo(connectionsIn: 43);
    final beforeResumeSample = context.valueCount;
    repository.emit(1, resumedValue);
    await context.waitForValueCount(beforeResumeSample + 1);
    expect(context.latestValue?.connectionsIn, 43);
    expect(repository.maximumActiveSubscriptions, 1);
  });

  test('Android inactive transitions retain the current subscription', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final repository = _ControlledStatsRepository();
    final context = _createContext(repository: repository, serviceRunning: Future.value(true));
    addTearDown(() => _disposeContext(context));
    await repository.waitForActiveSubscriptions(1);

    _sendLifecycle(AppLifecycleState.inactive);
    _sendLifecycle(AppLifecycleState.resumed);
    _sendLifecycle(AppLifecycleState.inactive);
    _sendLifecycle(AppLifecycleState.inactive);

    expect(repository.watchCalls, 1);
    expect(repository.activeSubscriptions, 1);
    expect(repository.cancelledSubscriptions, 0);
  });

  test('a provider first read while Android is paused waits for resume', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    _sendLifecycle(AppLifecycleState.paused);
    final repository = _ControlledStatsRepository();
    final context = _createContext(repository: repository, serviceRunning: Future.value(true));
    addTearDown(() => _disposeContext(context));

    await context.waitForValueCount(1);
    expect(context.latestValue?.connectionsIn, 0);
    expect(repository.watchCalls, 0);
    expect(repository.activeSubscriptions, 0);

    _sendLifecycle(AppLifecycleState.resumed);
    await repository.waitForWatchCalls(1);
    await repository.waitForActiveSubscriptions(1);
    expect(repository.watchCalls, 1);
  });

  test('pause before service status resolves cannot attach a late stream', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final serviceRunning = Completer<bool>();
    final repository = _ControlledStatsRepository();
    final context = _createContext(repository: repository, serviceRunning: serviceRunning.future);
    addTearDown(() => _disposeContext(context));

    _sendLifecycle(AppLifecycleState.paused);
    await context.waitForValueCount(1);
    serviceRunning.complete(true);
    await _drainMicrotasks();

    expect(repository.watchCalls, 0, reason: 'a service result arriving after pause cannot attach a stale stream');
    expect(repository.activeSubscriptions, 0);

    _sendLifecycle(AppLifecycleState.resumed);
    await repository.waitForWatchCalls(1);
    await repository.waitForActiveSubscriptions(1);
    expect(repository.watchCalls, 1, reason: 'resume creates exactly one current subscription');
  });

  test('non-Android platforms keep the stats subscription while paused', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    final repository = _ControlledStatsRepository();
    final context = _createContext(repository: repository, serviceRunning: Future.value(true));
    addTearDown(() => _disposeContext(context));
    await repository.waitForActiveSubscriptions(1);

    _sendLifecycle(AppLifecycleState.paused);

    expect(repository.watchCalls, 1);
    expect(repository.activeSubscriptions, 1);
    expect(repository.cancelledSubscriptions, 0);
  });

  test('a disconnected service emits empty stats without opening a repository stream', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final repository = _ControlledStatsRepository();
    final context = _createContext(repository: repository, serviceRunning: Future.value(false));
    addTearDown(() => _disposeContext(context));

    await context.waitForValueCount(1);

    expect(repository.watchCalls, 0);
    expect(repository.activeSubscriptions, 0);
    expect(context.latestValue, isNotNull);
    expect(context.latestValue?.connectionsIn, 0);
  });
}

_StatsTestContext _createContext({
  required _ControlledStatsRepository repository,
  required Future<bool> serviceRunning,
}) {
  final container = ProviderContainer(
    overrides: [
      serviceRunningProvider.overrideWith((ref) => serviceRunning),
      statsRepositoryProvider.overrideWith((ref) => repository),
    ],
  );
  final context = _StatsTestContext(container, repository);
  context.subscription = container.listen<AsyncValue<SystemInfo>>(statsNotifierProvider, (_, next) {
    if (next case AsyncData<SystemInfo>(:final value)) context.recordValue(value);
  }, fireImmediately: true);
  return context;
}

Future<void> _disposeContext(_StatsTestContext context) async {
  context.subscription.close();
  context.container.dispose();
  await context.repository.close();
}

void _sendLifecycle(AppLifecycleState state) {
  WidgetsBinding.instance.handleAppLifecycleStateChanged(state);
}

Future<void> _drainMicrotasks() async {
  for (var turn = 0; turn < 8; turn++) {
    await Future<void>.value();
  }
}

final class _StatsTestContext {
  _StatsTestContext(this.container, this.repository);

  final ProviderContainer container;
  final _ControlledStatsRepository repository;
  late final ProviderSubscription<AsyncValue<SystemInfo>> subscription;
  final _valueWaiters = <({int count, Completer<void> completer})>[];
  SystemInfo? latestValue;
  int valueCount = 0;

  void recordValue(SystemInfo value) {
    latestValue = value;
    valueCount++;
    for (final waiter in _valueWaiters.toList()) {
      if (valueCount >= waiter.count) {
        _valueWaiters.remove(waiter);
        waiter.completer.complete();
      }
    }
  }

  Future<void> waitForValueCount(int count) {
    if (valueCount >= count) return Future<void>.value();
    final completer = Completer<void>();
    _valueWaiters.add((count: count, completer: completer));
    return completer.future;
  }
}

final class _ControlledStatsRepository implements StatsRepository {
  final _watchCount = _CountSignal();
  final _cancelCount = _CountSignal();
  final List<StreamController<Either<StatsFailure, SystemInfo>>> _controllers = [];
  final _activeWaiters = <({int count, Completer<void> completer})>[];
  int activeSubscriptions = 0;
  int cancelledSubscriptions = 0;
  int maximumActiveSubscriptions = 0;

  int get watchCalls => _watchCount.value;

  StreamController<Either<StatsFailure, SystemInfo>> controllerAt(int index) => _controllers[index];

  Future<void> waitForWatchCalls(int count) => _watchCount.waitFor(count);
  Future<void> waitForCancelledSubscriptions(int count) => _cancelCount.waitFor(count);

  Future<void> waitForActiveSubscriptions(int count) {
    if (activeSubscriptions >= count) return Future<void>.value();
    final completer = Completer<void>();
    _activeWaiters.add((count: count, completer: completer));
    return completer.future;
  }

  void emit(int index, SystemInfo sample) => _controllers[index].add(right<StatsFailure, SystemInfo>(sample));

  @override
  Stream<Either<StatsFailure, SystemInfo>> watchStats() {
    _watchCount.increment();
    late final StreamController<Either<StatsFailure, SystemInfo>> controller;
    controller = StreamController<Either<StatsFailure, SystemInfo>>.broadcast(
      sync: true,
      onListen: () {
        activeSubscriptions++;
        if (activeSubscriptions > maximumActiveSubscriptions) {
          maximumActiveSubscriptions = activeSubscriptions;
        }
        for (final waiter in _activeWaiters.toList()) {
          if (activeSubscriptions >= waiter.count) {
            _activeWaiters.remove(waiter);
            waiter.completer.complete();
          }
        }
      },
      onCancel: () {
        activeSubscriptions--;
        cancelledSubscriptions++;
        _cancelCount.increment();
      },
    );
    _controllers.add(controller);
    return controller.stream;
  }

  Future<void> close() async {
    await Future.wait(_controllers.map((controller) => controller.close()));
  }
}

final class _CountSignal {
  int value = 0;
  final _waiters = <({int target, Completer<void> completer})>[];

  void increment() {
    value++;
    for (final waiter in _waiters.toList()) {
      if (value >= waiter.target) {
        _waiters.remove(waiter);
        waiter.completer.complete();
      }
    }
  }

  Future<void> waitFor(int target) {
    if (value >= target) return Future<void>.value();
    final completer = Completer<void>();
    _waiters.add((target: target, completer: completer));
    return completer.future;
  }
}
