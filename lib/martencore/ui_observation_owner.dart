import 'dart:async';

import 'package:rxdart/rxdart.dart';

class _ObservationEvent<T> {
  _ObservationEvent.data(this.epoch, this.value) : error = null, stackTrace = null;
  _ObservationEvent.error(this.epoch, this.error, this.stackTrace) : value = null;
  final int epoch;
  final T? value;
  final Object? error;
  final StackTrace? stackTrace;
}

/// Keeps UI consumers parked during detach while retiring their exact native RPCs.
class UiObservationOwner {
  final _attachments = BehaviorSubject<int?>.seeded(0);
  final _retirements = <Future<void> Function()>{};
  int _epoch = 0;
  bool _closed = false;

  Stream<T> observe<T>(Stream<T> Function(bool Function() isCurrent) open) {
    late StreamController<_ObservationEvent<T>> events;
    StreamSubscription<int?>? attachmentSubscription;
    // retire() transfers this exact subscription into its tracked cancel future.
    // ignore: cancel_subscriptions
    StreamSubscription<T>? source;
    int? sourceEpoch;
    bool cancelled = false;
    Future<void> retirement = Future<void>.value();

    Future<void> retire() {
      final previous = source;
      source = null;
      sourceEpoch = null;
      if (previous != null) {
        final cancelledSource = Future<void>.sync(previous.cancel).catchError((Object _) {});
        retirement = Future.wait<void>([retirement, cancelledSource]).then((_) {});
      }
      return retirement;
    }

    Future<void> attach(int? attachment) async {
      if (attachment == sourceEpoch && source != null) return;
      await retire();
      if (attachment == null || cancelled || _closed || events.isPaused || _attachments.valueOrNull != attachment) {
        return;
      }
      if (source != null) return;
      sourceEpoch = attachment;
      bool isCurrent() => !cancelled && !_closed && sourceEpoch == attachment && _attachments.valueOrNull == attachment;
      try {
        source = open(isCurrent).listen(
          (value) {
            if (isCurrent()) events.add(_ObservationEvent.data(attachment, value));
          },
          onError: (Object error, StackTrace stackTrace) {
            if (isCurrent()) events.add(_ObservationEvent.error(attachment, error, stackTrace));
          },
          onDone: () {
            // A real terminal stream still completes its consumer. Explicit
            // detach has already retired this epoch and leaves it parked.
            if (isCurrent()) unawaited(events.close());
          },
        );
      } catch (error, stackTrace) {
        if (isCurrent()) {
          events.add(_ObservationEvent.error(attachment, error, stackTrace));
          unawaited(events.close());
        }
      }
    }

    events = StreamController<_ObservationEvent<T>>(
      sync: true,
      onListen: () {
        _retirements.add(retire);
        attachmentSubscription = _attachments.listen(
          (attachment) => unawaited(attach(attachment)),
          onDone: () => unawaited(events.close()),
        );
      },
      onPause: () => source?.pause(),
      onResume: () {
        source?.resume();
        unawaited(attach(_attachments.valueOrNull));
      },
      onCancel: () async {
        // Mark first: cancellation must also retire a source currently
        // awaiting native lifecycle reconciliation, before its next await.
        cancelled = true;
        _retirements.remove(retire);
        final nativeRetirement = retire();
        await attachmentSubscription?.cancel();
        await nativeRetirement;
      },
    );
    return events.stream.transform(
      StreamTransformer<_ObservationEvent<T>, T>.fromHandlers(
        handleData: (event, sink) {
          if (cancelled || _closed || _attachments.valueOrNull != event.epoch) return;
          if (event.error case final error?) {
            sink.addError(error, event.stackTrace);
          } else {
            sink.add(event.value as T);
          }
        },
      ),
    );
  }

  void pause() {
    if (_closed) return;
    _epoch++;
    _attachments.add(null);
    for (final retire in _retirements.toList(growable: false)) {
      unawaited(retire());
    }
  }

  void resume() {
    if (_closed || _attachments.valueOrNull != null) return;
    _attachments.add(++_epoch);
  }

  Future<void> dispose() async {
    if (_closed) return;
    pause();
    _closed = true;
    // Native subscriptions were retired synchronously above. A paused UI
    // consumer may drain its local controller later without holding disposal.
    unawaited(_attachments.close());
  }
}
