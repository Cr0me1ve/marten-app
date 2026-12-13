import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:grpc/grpc.dart';
import 'package:marten/martencore/core_interface/macos_core_channel.dart';
import 'package:marten/martencore/generated/v2/hello/hello.pb.dart';
import 'package:marten/martencore/generated/v2/hello/hello_service.pbgrpc.dart';

class _LoopbackHelloService extends HelloServiceBase {
  final requestReceived = Completer<void>();
  final releaseRequest = Completer<void>();
  final deadlineObserved = Completer<void>();
  final streamCancelled = Completer<void>();

  Map<String, String>? lastClientMetadata;

  @override
  Future<HelloResponse> sayHello(ServiceCall call, HelloRequest request) async {
    lastClientMetadata = call.clientMetadata;

    if (request.name == 'deadline') {
      if (!requestReceived.isCompleted) requestReceived.complete();
      while (!call.isCanceled) {
        await Future<void>.delayed(const Duration(milliseconds: 2));
      }
      if (!deadlineObserved.isCompleted) deadlineObserved.complete();
      throw GrpcError.deadlineExceeded('loopback deadline observed');
    }

    if (request.name == 'wait-for-release') {
      if (!requestReceived.isCompleted) requestReceived.complete();
      await releaseRequest.future;
    }

    call.headers!['x-marten-response'] = 'hello-header';
    call.trailers!['x-marten-trailer'] = 'hello-trailer';
    return HelloResponse(message: 'Hello, ${request.name}');
  }

  @override
  Stream<HelloResponse> sayHelloStream(ServiceCall call, Stream<HelloRequest> request) async* {
    await for (final item in request) {
      yield HelloResponse(message: 'Stream, ${item.name}');
      while (!call.isCanceled) {
        await Future<void>.delayed(const Duration(milliseconds: 2));
      }
      if (!streamCancelled.isCompleted) streamCancelled.complete();
      return;
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('MacOSCoreChannel loopback gRPC', () {
    late _LoopbackHelloService service;
    late Server server;
    late MacOSCoreChannel channel;
    late HelloClient client;

    setUp(() async {
      service = _LoopbackHelloService();
      server = Server.create(services: [service]);
      await server.serve(address: InternetAddress.loopbackIPv4, port: 0);
      channel = MacOSCoreChannel(server.port!, defaultTimeout: const Duration(seconds: 2));
      client = HelloClient(channel);
    });

    tearDown(() async {
      if (!service.releaseRequest.isCompleted) service.releaseRequest.complete();
      await channel.terminate();
      await server.shutdown();
    });

    test('preserves typed response and request, header, and trailer metadata', () async {
      final call = client.sayHello(
        HelloRequest(name: 'Marten'),
        options: CallOptions(metadata: {'authorization': 'Bearer loopback-test'}),
      );

      final response = await call.timeout(const Duration(seconds: 2));

      expect(response, isA<HelloResponse>());
      expect(response.message, 'Hello, Marten');
      expect(service.lastClientMetadata, containsPair('authorization', 'Bearer loopback-test'));
      expect(await call.headers, containsPair('x-marten-response', 'hello-header'));
      expect(await call.trailers, containsPair('x-marten-trailer', 'hello-trailer'));
    });

    test('applies the configured default timeout to a silent unary RPC', () async {
      await channel.terminate();
      channel = MacOSCoreChannel(server.port!, defaultTimeout: const Duration(milliseconds: 120));
      client = HelloClient(channel);

      final call = client.sayHello(HelloRequest(name: 'deadline'));

      await expectLater(
        call,
        throwsA(isA<GrpcError>().having((error) => error.code, 'code', StatusCode.deadlineExceeded)),
      );
      await service.deadlineObserved.future.timeout(const Duration(seconds: 1));
    });

    test('cancels a streamed RPC and reuses the channel for the next request', () async {
      final stream = client.sayHelloStream(Stream<HelloRequest>.value(HelloRequest(name: 'cancel-me')));
      final firstResponse = Completer<HelloResponse>();
      final cancellationError = Completer<Object>();
      final subscription = stream.listen(
        (response) {
          if (!firstResponse.isCompleted) firstResponse.complete(response);
        },
        onError: (Object error, StackTrace _) {
          if (!cancellationError.isCompleted) cancellationError.complete(error);
        },
      );

      expect((await firstResponse.future.timeout(const Duration(seconds: 2))).message, 'Stream, cancel-me');
      await stream.cancel();
      final streamError = await cancellationError.future.timeout(const Duration(seconds: 2));
      expect(
        streamError,
        isA<GrpcError>().having((error) => error.code, 'code', StatusCode.cancelled),
        reason: 'canceling an active response stream completes its listener with the gRPC cancellation status',
      );
      await subscription.cancel();
      await service.streamCancelled.future.timeout(const Duration(seconds: 2));

      final reusedResponse = await client.sayHello(HelloRequest(name: 'reused')).timeout(const Duration(seconds: 2));
      expect(reusedResponse.message, 'Hello, reused');
    });

    test('keeps the UI event loop running while a unary RPC is pending', () async {
      var timerTicks = 0;
      final timer = Timer.periodic(const Duration(milliseconds: 5), (_) => timerTicks++);
      addTearDown(timer.cancel);

      final call = client.sayHello(
        HelloRequest(name: 'wait-for-release'),
        options: CallOptions(timeout: const Duration(seconds: 1)),
      );
      await service.requestReceived.future.timeout(const Duration(seconds: 1));
      await Future<void>.delayed(const Duration(milliseconds: 40));

      expect(timerTicks, greaterThanOrEqualTo(3));
      service.releaseRequest.complete();
      expect((await call.timeout(const Duration(seconds: 1))).message, 'Hello, wait-for-release');
    });
  });
}
