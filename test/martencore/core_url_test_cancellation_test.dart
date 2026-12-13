import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart';
import 'package:grpc/grpc.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:marten/martencore/core_interface/core_interface.dart';
import 'package:marten/martencore/generated/v2/hcommon/common.pb.dart' as common;
import 'package:marten/martencore/generated/v2/hcore/hcore.pb.dart';
import 'package:marten/martencore/generated/v2/hcore/hcore_service.pbgrpc.dart';
import 'package:marten/martencore/marten_core_service.dart';
import 'package:marten/singbox/model/core_status.dart';

class _ControlRpcService extends CoreServiceBase {
  _ControlRpcService(this.events);

  final List<String> events;
  final urlTestEntered = Completer<UrlTestRequest>();
  final urlTestCancelled = Completer<void>();
  GrpcError? nextUrlTestError;
  DateTime? lastUrlTestDeadline;
  var urlTestCalls = 0;
  var stopCalls = 0;

  @override
  Future<common.Response> urlTest(ServiceCall call, UrlTestRequest request) async {
    urlTestCalls++;
    lastUrlTestDeadline = call.deadline;
    events.add('url_test');
    if (!urlTestEntered.isCompleted) urlTestEntered.complete(request);
    final error = nextUrlTestError;
    nextUrlTestError = null;
    if (error != null) throw error;

    while (true) {
      if (call.isCanceled || call.isTimedOut) {
        if (!urlTestCancelled.isCompleted) urlTestCancelled.complete();
        if (call.isTimedOut) throw GrpcError.deadlineExceeded('server observed URLTest deadline');
        throw GrpcError.cancelled('server observed URLTest cancellation');
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  @override
  Future<CoreInfoResponse> stop(ServiceCall call, common.Empty request) async {
    stopCalls++;
    events.add('grpc_stop');
    return CoreInfoResponse(coreState: CoreStates.STOPPED);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ControlEndpoint {
  _ControlEndpoint._(this.rpc, this.server, this.channel, this.decoyChannel);

  final _ControlRpcService rpc;
  final Server server;
  final ClientChannel channel;
  final ClientChannel decoyChannel;
  late final CoreClient backgroundClient = CoreClient(channel);
  late final CoreClient foregroundDecoyClient = CoreClient(decoyChannel);

  static Future<_ControlEndpoint> start(List<String> events) async {
    final rpc = _ControlRpcService(events);
    final server = Server.create(services: [rpc]);
    await server.serve(address: InternetAddress.loopbackIPv4, port: 0);
    final options = const ChannelOptions(credentials: ChannelCredentials.insecure());
    final channel = ClientChannel('127.0.0.1', port: server.port!, options: options);
    final decoyChannel = ClientChannel('127.0.0.1', port: 1, options: options);
    return _ControlEndpoint._(rpc, server, channel, decoyChannel);
  }

  Future<void> close() async {
    await channel.terminate();
    await decoyChannel.terminate();
    await server.shutdown();
  }
}

class _ControlCore extends CoreInterface {
  _ControlCore(this.endpoint) {
    fgClient = endpoint.foregroundDecoyClient;
    bgClient = endpoint.backgroundClient;
  }

  final _ControlEndpoint endpoint;
  var generation = 1;
  var stopCalls = 0;

  @override
  bool isInitialized() => true;

  @override
  int get backgroundLifecycleGeneration => generation;

  @override
  Future<bool> stop() async {
    stopCalls++;
    return true;
  }
}

class _ServiceHarness {
  _ServiceHarness(this.endpoint, this.core, this.container, this.service);

  final _ControlEndpoint endpoint;
  final _ControlCore core;
  final ProviderContainer container;
  final MartenCoreService service;

  Future<void> close() async {
    await service.dispose();
    container.dispose();
    await endpoint.close();
  }
}

Future<_ServiceHarness> _createHarness() async {
  final events = <String>[];
  final endpoint = await _ControlEndpoint.start(events);
  final core = _ControlCore(endpoint);
  final container = ProviderContainer();
  final provider = Provider<MartenCoreService>((ref) => MartenCoreService(ref, core: core));
  final service = container.read(provider);
  service.currentState = const CoreStatus.started();
  return _ServiceHarness(endpoint, core, container, service);
}

String _leftValue(Either<String, Unit> result) => result.match((error) => error, (_) => 'unexpected success');

void main() {
  test('Stop cancels an active URLTest RPC and discards its late result', () async {
    final harness = await _createHarness();
    addTearDown(harness.close);

    final operation = harness.service.urlTest('selected', timeout: const Duration(seconds: 3)).run();
    final request = await harness.endpoint.rpc.urlTestEntered.future.timeout(const Duration(seconds: 2));
    expect(request.groupTag, 'selected');

    final stop = harness.service.stop().run();
    final result = await operation.timeout(const Duration(seconds: 2));
    await harness.endpoint.rpc.urlTestCancelled.future.timeout(const Duration(seconds: 2));
    final stopResult = await stop.timeout(const Duration(seconds: 2));

    expect(_leftValue(result), coreOperationCancelledMessage);
    expect(stopResult.isRight(), isTrue);
    expect(harness.endpoint.rpc.urlTestCalls, 1);
    expect(harness.endpoint.rpc.stopCalls, 1);
    expect(harness.core.stopCalls, 1);
  });

  test('replacing the background client cancels the retired client RPC result', () async {
    final harness = await _createHarness();
    addTearDown(harness.close);

    final operation = harness.service.urlTest('selected', timeout: const Duration(seconds: 3)).run();
    await harness.endpoint.rpc.urlTestEntered.future.timeout(const Duration(seconds: 2));

    harness.core.generation++;
    harness.core.bgClient = CoreClient(harness.endpoint.channel);
    harness.service.beginManualBackgroundLifecycle();

    final result = await operation.timeout(const Duration(seconds: 2));
    await harness.endpoint.rpc.urlTestCancelled.future.timeout(const Duration(seconds: 2));

    expect(_leftValue(result), coreOperationCancelledMessage);
    expect(harness.endpoint.rpc.stopCalls, 0);
    expect(harness.core.stopCalls, 0);
  });

  test('URLTest deadline cancels the actual gRPC request and returns a timeout result', () async {
    final harness = await _createHarness();
    addTearDown(harness.close);

    const timeout = Duration(milliseconds: 250);
    final operation = harness.service.urlTest('selected', timeout: timeout).run();
    await harness.endpoint.rpc.urlTestEntered.future.timeout(const Duration(seconds: 2));

    final result = await operation.timeout(const Duration(seconds: 2));
    await harness.endpoint.rpc.urlTestCancelled.future.timeout(const Duration(seconds: 2));

    expect(_leftValue(result), 'core url test timed out');
    expect(harness.endpoint.rpc.lastUrlTestDeadline, isNotNull);
    expect(harness.endpoint.rpc.stopCalls, 0);
  });

  test('a failure from the still-current URLTest RPC remains visible to its caller', () async {
    final harness = await _createHarness();
    addTearDown(harness.close);
    harness.endpoint.rpc.nextUrlTestError = GrpcError.unknown('active route probe failed');

    await expectLater(
      harness.service.urlTest('selected', timeout: const Duration(seconds: 2)).run(),
      throwsA(isA<GrpcError>().having((error) => error.message, 'message', 'active route probe failed')),
    );

    expect(harness.endpoint.rpc.urlTestCalls, 1);
    expect(harness.endpoint.rpc.stopCalls, 0);
    expect(harness.core.stopCalls, 0);
  });
}
