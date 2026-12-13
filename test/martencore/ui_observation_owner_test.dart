import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:marten/martencore/ui_observation_owner.dart';

void main() {
  test('pause retires the source while keeping its outer consumer parked and resume attaches once', () async {
    final owner = UiObservationOwner();
    final values = <int>[];
    final errors = <Object>[];
    final sources = <StreamController<int>>[];
    final currentChecks = <bool Function()>[];
    var openCalls = 0;
    var outerDone = false;
    final oldSourceCancelled = Completer<void>();

    final subscription = owner
        .observe<int>((isCurrent) {
          openCalls++;
          currentChecks.add(isCurrent);
          final source = StreamController<int>.broadcast(
            sync: true,
            onCancel: () {
              if (openCalls == 1 && !oldSourceCancelled.isCompleted) oldSourceCancelled.complete();
            },
          );
          sources.add(source);
          return source.stream;
        })
        .listen(values.add, onError: errors.add, onDone: () => outerDone = true);

    await Future<void>.delayed(Duration.zero);
    expect(openCalls, 1);
    expect(currentChecks.single(), isTrue);
    sources.first.add(1);
    expect(values, [1]);

    owner.pause();
    await oldSourceCancelled.future.timeout(const Duration(seconds: 1));
    expect(currentChecks.first(), isFalse);
    expect(values, [1], reason: 'the detached source cannot deliver into the parked consumer');
    expect(errors, isEmpty);
    expect(outerDone, isFalse, reason: 'pause must keep the outer consumer attached for a later resume');

    owner.resume();
    owner.resume();
    await Future<void>.delayed(Duration.zero);
    expect(openCalls, 2, reason: 'repeated resume while attached opens one fresh source');
    expect(currentChecks.last(), isTrue);
    sources.last.add(2);
    expect(values, [1, 2]);

    owner.pause();
    await subscription.cancel();
    await owner.dispose();
    await Future.wait(sources.map((source) => source.close()));
  });

  test('errors from the current source reach the consumer and retired source errors do not', () async {
    final owner = UiObservationOwner();
    final sources = <StreamController<int>>[];
    final errors = <Object>[];
    final oldSourceCancelled = Completer<void>();
    var openCalls = 0;

    final subscription = owner
        .observe<int>((_) {
          openCalls++;
          final source = StreamController<int>.broadcast(
            sync: true,
            onCancel: () {
              if (openCalls == 1 && !oldSourceCancelled.isCompleted) oldSourceCancelled.complete();
            },
          );
          sources.add(source);
          return source.stream;
        })
        .listen((_) {}, onError: errors.add);
    await Future<void>.delayed(Duration.zero);

    final currentFailure = StateError('active source failure');
    sources.first.addError(currentFailure);
    expect(errors, [currentFailure]);

    owner.pause();
    await oldSourceCancelled.future.timeout(const Duration(seconds: 1));
    sources.first.addError(StateError('retired source failure'));
    owner.resume();
    await Future<void>.delayed(Duration.zero);
    sources.last.addError(ArgumentError('current source failure'));

    expect(errors, hasLength(2));
    expect(errors.first, same(currentFailure));
    expect(errors.last, isA<ArgumentError>());
    await subscription.cancel();
    await owner.dispose();
    await Future.wait(sources.map((source) => source.close()));
  });

  test('completion from the current source closes its outer observer', () async {
    final owner = UiObservationOwner();
    final source = StreamController<int>.broadcast(sync: true);
    final done = Completer<void>();
    final values = <int>[];
    final subscription = owner
        .observe<int>((_) => source.stream)
        .listen(
          values.add,
          onDone: () {
            if (!done.isCompleted) done.complete();
          },
        );
    await Future<void>.delayed(Duration.zero);

    source.add(9);
    await source.close();

    await done.future.timeout(const Duration(seconds: 1));
    expect(values, [9]);
    await subscription.cancel();
    await owner.dispose();
  });

  test('dispose returns while cancellation of a paused consumer source is still pending', () async {
    final owner = UiObservationOwner();
    final cancellationStarted = Completer<void>();
    final allowCancellationToFinish = Completer<void>();
    final source = StreamController<int>(
      onCancel: () {
        if (!cancellationStarted.isCompleted) cancellationStarted.complete();
        return allowCancellationToFinish.future;
      },
    );
    final subscription = owner.observe<int>((_) => source.stream).listen((_) {});
    await Future<void>.delayed(Duration.zero);
    subscription.pause();

    final disposal = owner.dispose();
    await cancellationStarted.future.timeout(const Duration(seconds: 1));
    await disposal.timeout(const Duration(milliseconds: 100));

    allowCancellationToFinish.complete();
    await subscription.cancel();
    await source.close();
  });

  test('pause retires the native source even while the outer consumer is paused', () async {
    final owner = UiObservationOwner();
    final cancellationStarted = Completer<void>();
    final allowCancellationToFinish = Completer<void>();
    final firstSource = StreamController<int>(
      onCancel: () {
        if (!cancellationStarted.isCompleted) cancellationStarted.complete();
        return allowCancellationToFinish.future;
      },
    );
    final secondSource = StreamController<int>();
    final sources = [firstSource, secondSource];
    final values = <int>[];
    var openCalls = 0;

    final subscription = owner.observe<int>((_) => sources[openCalls++].stream).listen(values.add);
    await Future<void>.delayed(Duration.zero);
    expect(openCalls, 1);

    subscription.pause();
    owner.pause();
    await cancellationStarted.future.timeout(const Duration(seconds: 1));
    expect(openCalls, 1, reason: 'retirement must not wait for the paused UI consumer to resume');

    allowCancellationToFinish.complete();
    subscription.resume();
    owner.resume();
    await Future<void>.delayed(Duration.zero);
    expect(openCalls, 2);

    secondSource.add(2);
    await Future<void>.delayed(Duration.zero);
    expect(values, [2]);

    await subscription.cancel();
    await owner.dispose();
    await Future.wait(sources.map((source) => source.close()));
  });
}
