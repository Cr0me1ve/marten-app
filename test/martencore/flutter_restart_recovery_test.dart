import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart';
import 'package:grpc/grpc.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:marten/martencore/core_interface/core_interface.dart';
import 'package:marten/martencore/generated/v2/hcommon/common.pb.dart';
import 'package:marten/martencore/generated/v2/hcore/hcore.pb.dart';
import 'package:marten/martencore/generated/v2/hcore/hcore_service.pbgrpc.dart';
import 'package:marten/martencore/marten_core_service.dart';
import 'package:marten/singbox/model/core_status.dart';

const _incompleteStopMessage = 'in-flight core stop did not finish within 12s';

String _leftValue(Either<String, Unit> result) => result.match((error) => error, (_) => 'unexpected success');

class _RestartRpcService extends CoreServiceBase {
  _RestartRpcService(this.restartErrorMessage, this.events);

  final String restartErrorMessage;
  final List<String> events;
  final restartEntered = Completer<StartRequest>();
  var stopCalls = 0;

  @override
  Future<CoreInfoResponse> restart(ServiceCall call, StartRequest request) async {
    events.add('grpc_restart');
    if (!restartEntered.isCompleted) restartEntered.complete(request);
    throw GrpcError.unknown(restartErrorMessage);
  }

  @override
  Future<CoreInfoResponse> stop(ServiceCall call, Empty request) async {
    stopCalls++;
    events.add('grpc_stop');
    return CoreInfoResponse(coreState: CoreStates.STOPPED);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _RestartEndpoint {
  _RestartEndpoint._(this.rpc, this.server, this.channel, this.client);

  final _RestartRpcService rpc;
  final Server server;
  final ClientChannel channel;
  final CoreClient client;

  static Future<_RestartEndpoint> start({required String restartErrorMessage, required List<String> events}) async {
    final rpc = _RestartRpcService(restartErrorMessage, events);
    final server = Server.create(services: [rpc]);
    await server.serve(address: InternetAddress.loopbackIPv4, port: 0);
    final channel = ClientChannel(
      '127.0.0.1',
      port: server.port!,
      options: const ChannelOptions(credentials: ChannelCredentials.insecure()),
    );
    return _RestartEndpoint._(rpc, server, channel, CoreClient(channel));
  }

  Future<void> close() async {
    await channel.terminate();
    await server.shutdown();
  }
}

class _RestartCore extends CoreInterface {
  _RestartCore({
    required CoreClient client,
    required this.events,
    required this.restartToken,
    this.recoveryResult,
    this.prepareAccepted = true,
    this.preparationResult,
  }) {
    fgClient = client;
    bgClient = client;
  }

  final List<String> events;
  final int restartToken;
  final Completer<bool>? recoveryResult;
  final bool prepareAccepted;
  final Completer<bool>? preparationResult;
  final preparationEntered = Completer<void>();
  final recoveryEntered = Completer<void>();
  final preparedConfigs = <({int token, String path, String name, bool disableMemoryLimit})>[];
  final recoveryTokens = <int>[];
  var restartValid = true;
  var stopCalls = 0;

  @override
  bool isInitialized() => true;

  @override
  int get backgroundLifecycleGeneration => 23;

  @override
  Future<int?> tryBeginFlutterRestart() async => restartToken;

  @override
  Future<bool> validateFlutterRestart(int token) async => token == restartToken && restartValid;

  @override
  Future<bool> prepareFlutterRestart(int token, String path, String name, bool disableMemoryLimit) async {
    events.add('prepare');
    preparedConfigs.add((token: token, path: path, name: name, disableMemoryLimit: disableMemoryLimit));
    if (!preparationEntered.isCompleted) preparationEntered.complete();
    return preparationResult?.future ?? Future<bool>.value(prepareAccepted);
  }

  @override
  Future<bool> recoverFlutterRestart(int token) {
    events.add('recover');
    recoveryTokens.add(token);
    if (!recoveryEntered.isCompleted) recoveryEntered.complete();
    return recoveryResult?.future ?? Future<bool>.value(true);
  }

  @override
  Future<bool> stop() async {
    events.add('native_stop');
    stopCalls++;
    return true;
  }
}

Future<void> _withRestartHarness({
  required String restartErrorMessage,
  bool prepareAccepted = true,
  required Future<void> Function({
    required _RestartEndpoint endpoint,
    required _RestartCore core,
    required MartenCoreService service,
  })
  body,
  Completer<bool>? recoveryResult,
  Completer<bool>? preparationResult,
}) async {
  final events = <String>[];
  final endpoint = await _RestartEndpoint.start(restartErrorMessage: restartErrorMessage, events: events);
  final core = _RestartCore(
    client: endpoint.client,
    events: events,
    restartToken: 47,
    recoveryResult: recoveryResult,
    prepareAccepted: prepareAccepted,
    preparationResult: preparationResult,
  );
  final container = ProviderContainer();
  final provider = Provider<MartenCoreService>((ref) => MartenCoreService(ref, core: core));
  final service = container.read(provider);

  try {
    await body(endpoint: endpoint, core: core, service: service);
  } finally {
    await service.dispose();
    container.dispose();
    await endpoint.close();
  }
}

void main() {
  group('incomplete core stop classifier', () {
    test('matches only the exact UNKNOWN stop-deadline signature', () {
      expect(isIncompleteCoreStopError(GrpcError.unknown(_incompleteStopMessage)), isTrue);
      expect(isIncompleteCoreStopError(GrpcError.unknown('$_incompleteStopMessage (retry later)')), isFalse);
      expect(isIncompleteCoreStopError(GrpcError.unknown('IN-FLIGHT CORE STOP DID NOT FINISH WITHIN 12S')), isFalse);
      expect(isIncompleteCoreStopError(GrpcError.unavailable(_incompleteStopMessage)), isFalse);
      expect(isIncompleteCoreStopError(GrpcError.deadlineExceeded(_incompleteStopMessage)), isFalse);
      expect(isIncompleteCoreStopError(StateError(_incompleteStopMessage)), isFalse);
    });
  });

  test('Android refresh transfers staged config to native recovery and waits for current-session proof', () {
    final source = File('lib/martencore/marten_core_service.dart').readAsStringSync();
    final restartStart = source.indexOf('TaskEither<String, Unit> restart(');
    final recoveryStart = source.indexOf('Future<Either<String, Unit>> _recoverPreparedAndroidRestart(');
    final recoveryEnd = source.indexOf('bool _isExpectedRestartTransportShutdown(', recoveryStart);
    expect(restartStart, isNonNegative);
    expect(recoveryStart, greaterThan(restartStart));
    expect(recoveryEnd, greaterThan(recoveryStart));

    final restartBlock = source.substring(restartStart, recoveryStart);
    final recoveryBlock = source.substring(recoveryStart, recoveryEnd);
    final prepare = restartBlock.indexOf(
      'core.prepareFlutterRestart(restartToken, path, name, disableMemoryLimit)',
    );
    final refreshHandoff = restartBlock.indexOf(
      'if (recoverAndroidRefresh) return _recoverPreparedAndroidRestart(restartToken, isCurrentRestart);',
    );
    final grpcRestart = restartBlock.indexOf('core.backgroundControlClient.restart(');

    expect(prepare, isNonNegative);
    expect(refreshHandoff, greaterThan(prepare));
    expect(grpcRestart, greaterThan(refreshHandoff));
    expect(
      restartBlock.substring(refreshHandoff, grpcRestart),
      contains('return _recoverPreparedAndroidRestart(restartToken, isCurrentRestart);'),
      reason: 'the native refresh handoff must carry the token whose exact path, name, and memory policy were staged',
    );
    expect(recoveryBlock, isNot(contains('core.backgroundControlClient.restart(')));

    final nativeProof = recoveryBlock.indexOf('if (await core.recoverFlutterRestart(token) && await isCurrent())');
    final startedState = recoveryBlock.indexOf('_setCurrentState(const CoreStatus.started());', nativeProof);
    final completion = recoveryBlock.indexOf('_nativeRestartCompleted = true;', startedState);
    final currentRecheck = recoveryBlock.indexOf('if (await isCurrent())', completion);
    final successSignal = recoveryBlock.indexOf(
      'ref.read(coreRestartSignalProvider.notifier).restart();',
      currentRecheck,
    );
    final success = recoveryBlock.indexOf('return right(unit);', successSignal);
    final cancelled = recoveryBlock.indexOf('return left(coreOperationCancelledMessage);', success);
    expect(nativeProof, isNonNegative);
    expect(startedState, greaterThan(nativeProof));
    expect(completion, greaterThan(startedState));
    expect(currentRecheck, greaterThan(completion));
    expect(successSignal, greaterThan(currentRecheck));
    expect(success, greaterThan(successSignal));
    expect(cancelled, greaterThan(success));
  });

  test('exact incomplete-stop error transfers the prepared config to native recovery until proof completes', () async {
    final recoveryProof = Completer<bool>();
    await _withRestartHarness(
      restartErrorMessage: _incompleteStopMessage,
      recoveryResult: recoveryProof,
      body: ({required endpoint, required core, required service}) async {
        const path = '/prepared/exact-route.json';
        const name = 'Exact route';
        const disableMemoryLimit = true;
        const token = 47;
        service.currentState = const CoreStatus.started();
        final statuses = <CoreStatus>[];
        final statusSubscription = service.statusController.listen(statuses.add);
        final restart = service.tryBeginFlutterRestart();
        final restartToken = await restart;

        final operation = service.restart(path, name, disableMemoryLimit).run();
        final request = await endpoint.rpc.restartEntered.future.timeout(const Duration(seconds: 3));
        await core.recoveryEntered.future.timeout(const Duration(seconds: 3));

        expect(restartToken, token);
        expect(core.preparedConfigs, [(token: token, path: path, name: name, disableMemoryLimit: disableMemoryLimit)]);
        expect(request.configPath, path);
        expect(request.configName, name);
        expect(request.disableMemoryLimit, disableMemoryLimit);
        expect(core.recoveryTokens, [token]);
        expect(core.stopCalls, 0);
        expect(endpoint.rpc.stopCalls, 0);
        expect(core.events, ['prepare', 'grpc_restart', 'recover']);
        expect(service.nativeRestartCompleted, isFalse, reason: 'handoff acceptance is not route proof');
        expect(service.currentState, const CoreStatus.starting());
        expect(statuses, [const CoreStatus.starting()]);

        recoveryProof.complete(true);
        final result = await operation.timeout(const Duration(seconds: 3));

        expect(result.isRight(), isTrue);
        expect(service.nativeRestartCompleted, isTrue);
        expect(service.currentState, const CoreStatus.started());
        expect(statuses, [const CoreStatus.starting(), const CoreStatus.started()]);
        expect(core.stopCalls, 0);
        expect(endpoint.rpc.stopCalls, 0);
        await statusSubscription.cancel();
      },
    );
  });

  test('native recovery returning false is not converted to a Flutter restart success', () async {
    await _withRestartHarness(
      restartErrorMessage: _incompleteStopMessage,
      recoveryResult: Completer<bool>()..complete(false),
      body: ({required endpoint, required core, required service}) async {
        await service.tryBeginFlutterRestart();

        final result = await service.restart('/prepared/route.json', 'Route', false).run();

        expect(result.isLeft(), isTrue);
        expect(_leftValue(result), coreOperationCancelledMessage);
        expect(service.nativeRestartCompleted, isFalse);
        expect(service.currentState, const CoreStatus.starting());
        expect(core.events, ['prepare', 'grpc_restart', 'recover']);
        expect(endpoint.rpc.stopCalls, 0);
        expect(core.stopCalls, 0);
      },
    );
  });

  test('rejected native preparation returns cancellation before sending restart or stopping', () async {
    await _withRestartHarness(
      restartErrorMessage: _incompleteStopMessage,
      prepareAccepted: false,
      body: ({required endpoint, required core, required service}) async {
        await service.tryBeginFlutterRestart();

        final result = await service.restart('/prepared/route.json', 'Route', false).run();

        expect(result.isLeft(), isTrue);
        expect(_leftValue(result), coreOperationCancelledMessage);
        expect(service.nativeRestartCompleted, isFalse);
        expect(core.events, ['prepare']);
        expect(endpoint.rpc.restartEntered.isCompleted, isFalse);
        expect(endpoint.rpc.stopCalls, 0);
        expect(core.stopCalls, 0);
      },
    );
  });

  test('Stop during native preparation cancels before gRPC restart or Flutter cleanup', () async {
    final preparation = Completer<bool>();
    await _withRestartHarness(
      restartErrorMessage: _incompleteStopMessage,
      preparationResult: preparation,
      body: ({required endpoint, required core, required service}) async {
        await service.tryBeginFlutterRestart();
        final operation = service.restart('/prepared/route.json', 'Route', false).run();

        await core.preparationEntered.future.timeout(const Duration(seconds: 3));
        // A platform Stop retires the exact native restart lease while the
        // config handoff is still in flight. The fake models its validation
        // result without invoking Flutter's own stop cleanup.
        core.restartValid = false;
        preparation.complete(true);

        final result = await operation.timeout(const Duration(seconds: 3));

        expect(result.isLeft(), isTrue);
        expect(_leftValue(result), coreOperationCancelledMessage);
        expect(endpoint.rpc.restartEntered.isCompleted, isFalse);
        expect(endpoint.rpc.stopCalls, 0);
        expect(core.stopCalls, 0);
        expect(core.events, ['prepare']);
      },
    );
  });

  test('similar UNKNOWN restart error follows terminal cleanup without native handoff', () async {
    await _withRestartHarness(
      restartErrorMessage: '$_incompleteStopMessage; cleanup still pending',
      body: ({required endpoint, required core, required service}) async {
        final token = await service.tryBeginFlutterRestart();
        expect(token, 47);

        final result = await service.restart('/prepared/route.json', 'Route', false).run();

        expect(result.isLeft(), isTrue);
        expect(core.recoveryTokens, isEmpty);
        expect(core.events, ['prepare', 'grpc_restart', 'grpc_stop', 'native_stop']);
        expect(endpoint.rpc.stopCalls, 1);
        expect(core.stopCalls, 1);
        expect(service.currentState, isA<CoreStopped>());
      },
    );
  });
}
