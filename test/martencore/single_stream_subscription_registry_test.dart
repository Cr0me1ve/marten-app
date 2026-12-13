import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:marten/martencore/single_stream_subscription_registry.dart';

void main() {
  group('SingleStreamSubscriptionRegistry', () {
    late SingleStreamSubscriptionRegistry registry;

    setUp(() => registry = SingleStreamSubscriptionRegistry());
    tearDown(() => registry.stop(''));

    test('replacement cancels the previous stream and leaves one owner for the key', () async {
      final previousStream = _ManualStream<int>();
      final currentStream = _ManualStream<int>();
      final previous = await registry.listen('core-status', () => previousStream);
      final previousListener = await previousStream.subscription;

      final current = await registry.listen('core-status', () => currentStream);
      final currentListener = await currentStream.subscription;

      expect(previous, same(previousListener));
      expect(previousListener.cancelCalls, 1);
      expect(current, same(currentListener));
      expect(registry.subscriptions.keys, ['core-status']);
      expect(registry.subscriptions['core-status'], same(current));
      expect(currentListener.cancelCalls, 0);

      await previousListener.cancel();
      await currentListener.cancel();
    });

    test('a callback from a replaced listener cannot reach the old callback or retire its replacement', () async {
      final previousStream = _ManualStream<int>();
      final currentStream = _ManualStream<int>();
      var oldErrors = 0;
      var currentErrors = 0;
      var oldCompletions = 0;
      var currentCompletions = 0;

      await registry.listen(
        'core-status',
        () => previousStream,
        onError: (_) => oldErrors++,
        onDone: () => oldCompletions++,
      );
      final current = await registry.listen(
        'core-status',
        () => currentStream,
        onError: (_) => currentErrors++,
        onDone: () => currentCompletions++,
      );
      final oldListener = await previousStream.subscription;
      final currentListener = await currentStream.subscription;

      oldListener.emitError(StateError('late error from retired stream'));
      oldListener.emitDone();
      await Future<void>.value();

      expect(oldErrors, 0);
      expect(oldCompletions, 0);
      expect(currentErrors, 0);
      expect(currentCompletions, 0);
      expect(registry.subscriptions['core-status'], same(current));
      expect(currentListener.cancelCalls, 0);

      await oldListener.cancel();
      await currentListener.cancel();
    });

    test('current listener error removes and cancels only that slot', () async {
      final statusStream = _ManualStream<int>();
      final logsStream = _ManualStream<int>();
      final received = Completer<Object>();
      final status = await registry.listen('core-status', () => statusStream, onError: received.complete);
      final logs = await registry.listen('core-log', () => logsStream);
      final statusListener = await statusStream.subscription;
      final logsListener = await logsStream.subscription;

      final failure = StateError('current listener failed');
      statusListener.emitError(failure);

      expect(await received.future, same(failure));
      await _until(() => statusListener.cancelCalls == 1);
      expect(registry.subscriptions.containsKey('core-status'), isFalse);
      expect(registry.subscriptions['core-log'], same(logs));
      expect(logsListener.cancelCalls, 0);
      expect(status, same(statusListener));

      await statusListener.cancel();
      await logsListener.cancel();
    });

    test('cancel signal ends only the exact waiter and leaves its live listener intact', () async {
      final stream = _ManualStream<int>();
      final subscription = await registry.listen('recovery-log', () => stream);
      final listener = await stream.subscription;
      final cancelWait = Completer<void>();
      final wait = registry.waitUntilRemoved('recovery-log', cancelSignal: cancelWait.future);

      await _expectPending(wait);
      cancelWait.complete();
      await wait;

      expect(registry.subscriptions['recovery-log'], same(subscription));
      expect(listener.cancelCalls, 0);

      await listener.cancel();
    });

    test('stop resolves removal waiters and cancels only keys under its prefix', () async {
      final eventStream = _ManualStream<int>();
      final statusStream = _ManualStream<int>();
      final eventSubscription = await registry.listen('service.events', () => eventStream);
      final statusSubscription = await registry.listen('service.status', () => statusStream);
      final otherStream = _ManualStream<int>();
      final otherSubscription = await registry.listen('other.status', () => otherStream);
      final eventListener = await eventStream.subscription;
      final statusListener = await statusStream.subscription;
      final otherListener = await otherStream.subscription;
      final removalSignal = Completer<void>();
      final eventWait = registry.waitUntilRemoved('service.events', cancelSignal: removalSignal.future);
      final statusWait = registry.waitUntilRemoved('service.status', cancelSignal: removalSignal.future);

      await registry.stop('service.');
      await Future.wait([eventWait, statusWait]);

      expect(registry.subscriptions.keys, ['other.status']);
      expect(registry.subscriptions['other.status'], same(otherSubscription));
      expect(eventListener.cancelCalls, 1);
      expect(statusListener.cancelCalls, 1);
      expect(otherListener.cancelCalls, 0);
      expect(eventSubscription, same(eventListener));
      expect(statusSubscription, same(statusListener));

      await eventListener.cancel();
      await statusListener.cancel();
      await otherListener.cancel();
    });

    test('replacement completes a waiter for the old slot without confusing its new owner', () async {
      final previousStream = _ManualStream<int>();
      final replacementStream = _ManualStream<int>();
      await registry.listen('recovery-log', () => previousStream);
      final previousListener = await previousStream.subscription;
      final oldSlotRemoved = registry.waitUntilRemoved('recovery-log', cancelSignal: Completer<void>().future);
      await _expectPending(oldSlotRemoved);

      final replacement = await registry.listen('recovery-log', () => replacementStream);
      await oldSlotRemoved;

      expect(previousListener.cancelCalls, 1);
      expect(registry.subscriptions['recovery-log'], same(replacement));
      final replacementListener = await replacementStream.subscription;
      expect(replacementListener.cancelCalls, 0);

      await previousListener.cancel();
      await replacementListener.cancel();
    });

    test('a stream creation failure leaves the key vacant and can be retried', () async {
      final failure = StateError('stream creation failed');
      await expectLater(registry.listen<int>('core-status', () => throw failure), throwsA(same(failure)));
      expect(registry.subscriptions.containsKey('core-status'), isFalse);

      final retry = _ManualStream<int>();
      final subscription = await registry.listen('core-status', () => retry);
      expect(registry.subscriptions['core-status'], same(subscription));
      await subscription?.cancel();
    });
  });
}

Future<void> _expectPending(Future<void> future) async {
  var completed = false;
  unawaited(future.then<void>((_) => completed = true));
  await Future<void>.value();
  expect(completed, isFalse, reason: 'the exact slot is still owned until a removal or cancellation event');
}

Future<void> _until(bool Function() predicate) async {
  // Stream error callbacks are synchronous, while cancellation is intentionally
  // unawaited by the registry. One microtask turn observes that completion.
  await Future<void>.value();
  expect(predicate(), isTrue);
}

final class _ManualStream<T> extends Stream<T> {
  final Completer<_ManualSubscription<T>> _subscription = Completer<_ManualSubscription<T>>();

  Future<_ManualSubscription<T>> get subscription => _subscription.future;

  @override
  StreamSubscription<T> listen(
    void Function(T event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    final listener = _ManualSubscription<T>(onError: onError, onDone: onDone);
    _subscription.complete(listener);
    return listener;
  }
}

final class _ManualSubscription<T> implements StreamSubscription<T> {
  _ManualSubscription({Function? onError, void Function()? onDone})
    : _onError = _errorHandler(onError),
      _onDone = onDone;

  void Function(Object error)? _onError;
  void Function()? _onDone;
  bool _cancelled = false;
  int cancelCalls = 0;

  void emitError(Object error) => _onError?.call(error);
  void emitDone() => _onDone?.call();

  @override
  Future<void> cancel() async {
    if (_cancelled) return;
    _cancelled = true;
    cancelCalls++;
  }

  @override
  Future<E> asFuture<E>([E? futureValue]) => futureValue == null ? Completer<E>().future : Future<E>.value(futureValue);

  @override
  bool get isPaused => false;

  @override
  void onData(void Function(T data)? handleData) {}

  @override
  void onDone(void Function()? handleDone) => _onDone = handleDone;

  @override
  void onError(Function? handleError) => _onError = _errorHandler(handleError);

  @override
  void pause([Future<void>? resumeSignal]) {}

  @override
  void resume() {}

  static void Function(Object error)? _errorHandler(Function? handler) {
    if (handler == null) return null;
    return (Object error) => Function.apply(handler, [error]);
  }
}
