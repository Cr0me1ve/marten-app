import 'dart:async';
import 'dart:developer' show Timeline;
import 'dart:isolate';

import 'package:grpc/grpc.dart' as grpc;
import 'package:grpc/service_api.dart' show ClientChannel;

/// Keep loopback sockets off the Flutter isolate. On macOS even the synchronous
/// socket() inside an asynchronous connect can stall in the kernel.
final class MacOSCoreChannel implements ClientChannel {
  MacOSCoreChannel(this.port, {this.defaultTimeout = const Duration(seconds: 10)});

  final int port;
  final Duration defaultTimeout;
  final _states = StreamController<grpc.ConnectionState>.broadcast();
  final _calls = <int, _CoreCall<dynamic, dynamic>>{};
  final _ready = Completer<SendPort>();
  ReceivePort? _events;
  Isolate? _isolate;
  SendPort? _worker;
  Completer<void>? _shutdown;
  var _nextCall = 0;
  var _closed = false;

  @override
  Stream<grpc.ConnectionState> get onConnectionStateChanged => _states.stream;

  @override
  grpc.ClientCall<Q, R> createCall<Q, R>(grpc.ClientMethod<Q, R> method, Stream<Q> requests, grpc.CallOptions options) {
    // The core's observation streams are subscriptions, with caller-owned
    // cancellation. A stream used as a snapshot supplies its own deadline.
    final observation = switch (method.path.split('/').last) {
      'CoreInfoListener' || 'OutboundsInfo' || 'MainOutboundsInfo' || 'GetSystemInfo' || 'LogListener' => true,
      _ => false,
    };
    final timeout = options.timeout ?? (observation ? null : defaultTimeout);
    return _CoreCall(this, ++_nextCall, method, requests, options, timeout);
  }

  Future<SendPort> _start() {
    if (_closed || _shutdown != null) return Future.error(const grpc.GrpcError.unavailable('Core channel is closed'));
    if (_events == null) {
      final events = _events = ReceivePort();
      events.listen(_receive);
      unawaited(_spawn(events));
    }
    return _ready.future;
  }

  Future<void> _spawn(ReceivePort events) async {
    try {
      final worker = await Isolate.spawn(
        _serveCoreCalls,
        (events.sendPort, port),
        onError: events.sendPort,
        onExit: events.sendPort,
        debugName: 'marten-macos-core-control',
      );
      if (_closed) {
        worker.kill(priority: Isolate.immediate);
      } else {
        _isolate = worker;
      }
    } catch (_) {
      unawaited(terminate());
    }
  }

  void _receive(Object? value) {
    switch (value) {
      case final SendPort port:
        _worker = port;
        if (!_ready.isCompleted) _ready.complete(port);
      case final grpc.ConnectionState state:
        if (!_closed) _states.add(state);
      case (final int id, final _Reply kind, final Object? payload):
        _calls[id]?.receive(kind, payload);
      default:
        // An isolate exit or an unhandled worker error invalidates every call.
        unawaited(terminate());
    }
  }

  void _send(int id, _Command command, [Object? data]) => _worker?.send((id, command, data));

  @override
  Future<void> shutdown() {
    if (_calls.isEmpty) return terminate();
    return (_shutdown ??= Completer<void>()).future;
  }

  @override
  Future<void> terminate() async {
    if (_closed) return;
    _closed = true;
    if (!_ready.isCompleted && _events != null) {
      _ready.completeError(const grpc.GrpcError.unavailable('Core channel is closed'));
    }
    for (final call in _calls.values.toList(growable: false)) {
      call.finish(const grpc.GrpcError.unavailable('Core channel is closed'));
    }
    _events?.close();
    _worker = null;
    _isolate?.kill(priority: Isolate.immediate);
    _states.add(grpc.ConnectionState.shutdown);
    unawaited(_states.close());
    _shutdown?.complete();
  }
}

enum _Command { open, request, end, cancel, pause, resume }

enum _Reply { headers, trailers, data, error, done }

typedef _Open = ({String path, Map<String, String> metadata, int? deadline, grpc.Codec? compression});

final class _CoreCall<Q, R> extends grpc.ClientCall<Q, R> {
  _CoreCall(this.channel, this.id, this.method, this.requests, this.callOptions, this.timeout)
    : super(method, const Stream.empty(), grpc.CallOptions()) {
    _responses.onListen = () => unawaited(_start());
    _responses.onCancel = cancel;
    _responses.onPause = () => channel._send(id, _Command.pause);
    _responses.onResume = () => channel._send(id, _Command.resume);
  }

  final MacOSCoreChannel channel;
  final int id;
  final grpc.ClientMethod<Q, R> method;
  final Stream<Q> requests;
  final grpc.CallOptions callOptions;
  final Duration? timeout;
  final _responses = StreamController<R>();
  final _headers = Completer<Map<String, String>>();
  final _trailers = Completer<Map<String, String>>();
  StreamSubscription<List<int>>? _requests;
  Timer? _timer;
  var _finished = false;

  @override
  grpc.CallOptions get options => callOptions;

  @override
  Stream<R> get response => _responses.stream;

  @override
  Future<Map<String, String>> get headers => _headers.future;

  @override
  Future<Map<String, String>> get trailers => _trailers.future;

  Future<void> _start() async {
    if (_finished) return;
    final limit = timeout;
    final deadline = limit == null ? null : Timeline.now + limit.inMicroseconds;
    if (limit != null) {
      _timer = Timer(limit, () {
        channel._send(id, _Command.cancel);
        finish(const grpc.GrpcError.deadlineExceeded('Core control deadline exceeded'));
      });
    }
    channel._calls[id] = this;
    try {
      await channel._start();
      if (_finished) return;
      final metadata = Map<String, String>.of(callOptions.metadata);
      final uri = 'http://127.0.0.1:${channel.port}${grpc.ClientCall.audiencePath(method)}';
      for (final provider in callOptions.metadataProviders) {
        await provider(metadata, uri);
        if (_finished) return;
      }
      channel._send(id, _Command.open, (
        path: method.path,
        metadata: metadata,
        deadline: deadline,
        compression: callOptions.compression,
      ));
      if (_responses.isPaused) channel._send(id, _Command.pause);
      _requests = requests
          .map(method.requestSerializer)
          .listen(
            (bytes) => channel._send(id, _Command.request, bytes),
            onError: (Object error, StackTrace stack) {
              channel._send(id, _Command.cancel);
              finish(const grpc.GrpcError.internal('Could not encode core control request'), stack);
            },
            onDone: () => channel._send(id, _Command.end),
            cancelOnError: true,
          );
    } catch (_) {
      finish(const grpc.GrpcError.unavailable('Core control worker is unavailable'));
    }
  }

  void receive(_Reply kind, Object? value) {
    if (_finished) return;
    switch (kind) {
      case _Reply.headers:
        if (!_headers.isCompleted) _headers.complete(value! as Map<String, String>);
      case _Reply.trailers:
        if (!_trailers.isCompleted) _trailers.complete(value! as Map<String, String>);
      case _Reply.data:
        try {
          _responses.add(method.responseDeserializer(value! as List<int>));
        } catch (_) {
          channel._send(id, _Command.cancel);
          finish(const grpc.GrpcError.dataLoss('Could not decode core control response'));
        }
      case _Reply.error:
        finish(value! as grpc.GrpcError);
      case _Reply.done:
        finish();
    }
  }

  @override
  Future<void> cancel() async {
    if (_finished) return;
    isCancelled = true;
    channel._send(id, _Command.cancel);
    finish(const grpc.GrpcError.cancelled('Core control call cancelled'));
  }

  void finish([Object? error, StackTrace? stack]) {
    if (_finished) return;
    _finished = true;
    _timer?.cancel();
    channel._calls.remove(id);
    unawaited(_requests?.cancel());
    if (!_headers.isCompleted) _headers.complete(const {});
    if (!_trailers.isCompleted) _trailers.complete(const {});
    if (error != null) _responses.addError(error, stack);
    unawaited(_responses.close());
    if (channel._shutdown != null && channel._calls.isEmpty) unawaited(channel.terminate());
  }
}

void _serveCoreCalls((SendPort, int) bootstrap) {
  final (reply, port) = bootstrap;
  final commands = ReceivePort();
  final channel = grpc.ClientChannel(
    '127.0.0.1',
    port: port,
    options: const grpc.ChannelOptions(credentials: grpc.ChannelCredentials.insecure()),
  );
  final calls =
      <
        int,
        ({
          grpc.ClientCall<List<int>, List<int>> call,
          StreamController<List<int>> requests,
          StreamSubscription<List<int>> responses,
        })
      >{};
  channel.onConnectionStateChanged.listen(reply.send);
  reply.send(commands.sendPort);

  void close(int id, {bool cancel = false}) {
    final active = calls.remove(id);
    if (active == null) return;
    if (cancel) unawaited(active.call.cancel());
    unawaited(active.responses.cancel());
    unawaited(active.requests.close());
  }

  commands.listen((message) {
    final (id, command, data) = message as (int, _Command, Object?);
    switch (command) {
      case _Command.open:
        final options = data! as _Open;
        final deadline = options.deadline;
        final remaining = deadline == null ? null : deadline - Timeline.now;
        if (remaining != null && remaining <= 0) {
          reply.send((id, _Reply.error, const grpc.GrpcError.deadlineExceeded('Core control deadline exceeded')));
          return;
        }
        final requests = StreamController<List<int>>();
        final call = channel.createCall(
          grpc.ClientMethod<List<int>, List<int>>(options.path, (bytes) => bytes, (bytes) => bytes),
          requests.stream,
          grpc.CallOptions(
            metadata: options.metadata,
            timeout: remaining == null ? null : Duration(microseconds: remaining),
            compression: options.compression,
          ),
        );
        void send(_Reply kind, Object? data) {
          if (calls.containsKey(id)) reply.send((id, kind, data));
        }

        unawaited(call.headers.then((headers) => send(_Reply.headers, headers)));
        unawaited(call.trailers.then((trailers) => send(_Reply.trailers, trailers)));
        // The per-call entry owns this subscription until close(id).
        // ignore: cancel_subscriptions
        final responses = call.response.listen(
          (data) => send(_Reply.data, data),
          onError: (Object error) {
            send(
              _Reply.error,
              error is grpc.GrpcError ? error : const grpc.GrpcError.unavailable('Core control error'),
            );
            close(id);
          },
          onDone: () async {
            send(_Reply.trailers, await call.trailers);
            send(_Reply.done, null);
            close(id);
          },
        );
        calls[id] = (call: call, requests: requests, responses: responses);
      case _Command.request:
        calls[id]?.requests.add(data! as List<int>);
      case _Command.end:
        unawaited(calls[id]?.requests.close());
      case _Command.cancel:
        close(id, cancel: true);
      case _Command.pause:
        calls[id]?.responses.pause();
      case _Command.resume:
        calls[id]?.responses.resume();
    }
  });
}
