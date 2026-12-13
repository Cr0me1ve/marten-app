import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grpc/grpc.dart';
import 'package:marten/martencore/core_interface/core_interface.dart';
import 'package:marten/martencore/core_interface/core_interface_desktop.dart';
import 'package:marten/martencore/generated/v2/hcommon/common.pb.dart';
import 'package:marten/martencore/generated/v2/hcore/hcore.pb.dart';
import 'package:marten/martencore/generated/v2/hcore/hcore_service.pbgrpc.dart';
import 'package:marten/singbox/model/core_status.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('CoreInterfaceDesktop lifecycle', () {
    late _StopCoreService service;
    late Server server;
    late ClientChannel channel;
    late CoreInterfaceDesktop core;

    setUp(() async {
      service = _StopCoreService();
      server = Server.create(services: [service]);
      await server.serve(address: InternetAddress.loopbackIPv4, port: 0);

      channel = ClientChannel(
        '127.0.0.1',
        port: server.port!,
        options: const ChannelOptions(credentials: ChannelCredentials.insecure()),
      );
      core = CoreInterfaceDesktop()..bgClient = CoreClient(channel);
    });

    tearDown(() async {
      await channel.shutdown();
      await server.shutdown();
    });

    test('accepts one stopped snapshot with an empty or already-stopped alert', () async {
      final acceptedSnapshots = [
        CoreInfoResponse(coreState: CoreStates.STOPPED, messageType: MessageType.EMPTY),
        CoreInfoResponse(coreState: CoreStates.STOPPED, messageType: MessageType.ALREADY_STOPPED),
      ];

      for (var index = 0; index < acceptedSnapshots.length; index++) {
        service.snapshot = acceptedSnapshots[index];
        final eventOffset = service.events.length;

        expect(await core.stop(), isTrue);
        await service.waitForListenerCancellation(index + 1);

        expect(service.events.sublist(eventOffset), ['status-listener', 'snapshot', 'listener-cancelled']);
      }
    });

    test('rejects transitional states and every other alert type', () async {
      final rejectedSnapshots = <CoreInfoResponse>[
        for (final state in [CoreStates.STARTING, CoreStates.STARTED, CoreStates.STOPPING])
          CoreInfoResponse(coreState: state, messageType: MessageType.EMPTY),
        for (final type in MessageType.values.where(
          (type) => type != MessageType.EMPTY && type != MessageType.ALREADY_STOPPED,
        ))
          CoreInfoResponse(coreState: CoreStates.STOPPED, messageType: type, message: 'test alert'),
      ];

      for (var index = 0; index < rejectedSnapshots.length; index++) {
        final snapshot = rejectedSnapshots[index];
        service.snapshot = snapshot;
        final eventOffset = service.events.length;

        expect(await core.stop(), isFalse, reason: 'must reject ${snapshot.coreState}/${snapshot.messageType}');
        await service.waitForListenerCancellation(index + 1);

        expect(service.events.sublist(eventOffset), ['status-listener', 'snapshot', 'listener-cancelled']);
      }
    });

    test('returns false when the fresh status listener RPC is unavailable', () async {
      service.listenerFailure = GrpcError.unavailable('status stream unavailable');

      expect(await core.stop(), isFalse);
      expect(service.events, ['status-listener']);
      expect(service.listenerRequestCount, 1);
    });

    test(
      'cancels a pending macOS TUN preparation when stop advances the lifecycle',
      () async {
        const desktopVpnChannel = MethodChannel('app.marten.client/desktop_vpn');
        final prepareEntered = Completer<void>();
        final finishPrepare = Completer<void>();
        var cleanupCalls = 0;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
          desktopVpnChannel,
          (call) async {
            switch (call.method) {
              case 'prepareTun':
                if (!prepareEntered.isCompleted) prepareEntered.complete();
                await finishPrepare.future;
                return null;
              case 'cleanupTun':
                cleanupCalls++;
                return true;
              default:
                throw MissingPluginException('unexpected desktop VPN method ${call.method}');
            }
          },
        );
        addTearDown(
          () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
            desktopVpnChannel,
            null,
          ),
        );

        final setupFuture = core.setupBackground('/tmp/profile.json', 'Marten');
        await prepareEntered.future.timeout(const Duration(seconds: 2));

        expect(await core.stop(), isTrue);
        await service.waitForListenerCancellation(1);
        finishPrepare.complete();

        final setup = await setupFuture;
        expect(setup, isA<BackgroundCoreSetupFailed>());
        expect(service.events, ['status-listener', 'snapshot', 'listener-cancelled']);
        expect(cleanupCalls, 0, reason: 'cancelled preparation must not publish a TUN lease');
      },
      skip: !Platform.isMacOS,
    );

    test(
      'maps macOS TUN registration errors to non-ready failures with their messages',
      () async {
        final cases = <({String code, String message, CoreAlert alert})>[
          (
            code: 'vpn_approval_required',
            message: 'Allow Marten in System Settings',
            alert: CoreAlert.requestVPNPermission,
          ),
          (
            code: 'vpn_registration_failed',
            message: 'Install the notarized Marten version',
            alert: CoreAlert.startFailed,
          ),
          (
            code: 'vpn_unavailable',
            message: 'The system VPN component is missing',
            alert: CoreAlert.startFailed,
          ),
        ];
        var prepareCalls = 0;
        var activeMessage = '';
        var activeCode = '';
        _setDesktopVpnHandler((call) async {
          if (call.method != 'prepareTun') {
            throw MissingPluginException('unexpected desktop VPN method ${call.method}');
          }
          prepareCalls++;
          throw PlatformException(code: activeCode, message: activeMessage);
        });

        for (final testCase in cases) {
          activeCode = testCase.code;
          activeMessage = testCase.message;
          final result = await core.setupBackground('/tmp/profile.json', 'Marten');

          expect(
            result,
            isA<BackgroundCoreSetupFailed>(),
            reason: '${testCase.code} must not be reported as ready to start',
          );
          final stopped = (result as BackgroundCoreSetupFailed).status;
          expect(stopped, isA<CoreStopped>());
          final coreStopped = stopped as CoreStopped;
          expect(coreStopped.alert, testCase.alert, reason: testCase.code);
          expect(coreStopped.message, testCase.message, reason: testCase.code);
        }
        expect(prepareCalls, cases.length);
      },
      skip: !Platform.isMacOS,
    );

    test(
      'does not verify a TUN that was never prepared',
      () async {
        var verifyCalls = 0;
        _setDesktopVpnHandler((call) async {
          if (call.method == 'verifyTun') verifyCalls++;
          return true;
        });

        expect(await core.notifyBackgroundStarted(), isFalse);
        expect(verifyCalls, 0);
      },
      skip: !Platform.isMacOS,
    );

    test(
      'accepts native route verification after TUN preparation',
      () async {
        final calls = <String>[];
        _setDesktopVpnHandler((call) async {
          calls.add(call.method);
          return true;
        });

        expect(await core.setupBackground('/tmp/profile.json', 'Marten'), isA<BackgroundCoreReadyToStart>());
        expect(await core.notifyBackgroundStarted(), isTrue);
        expect(calls, ['prepareTun', 'verifyTun']);

        expect(await core.stop(), isTrue);
        await service.waitForListenerCancellation(1);
        expect(calls, ['prepareTun', 'verifyTun', 'cleanupTun']);
      },
      skip: !Platform.isMacOS,
    );

    test(
      'rejects false and exceptional native route verification',
      () async {
        var verificationThrows = false;
        var verifyCalls = 0;
        _setDesktopVpnHandler((call) async {
          switch (call.method) {
            case 'prepareTun':
            case 'cleanupTun':
              return true;
            case 'verifyTun':
              verifyCalls++;
              if (verificationThrows) throw PlatformException(code: 'route-verification-failed');
              return false;
            default:
              throw MissingPluginException('unexpected desktop VPN method ${call.method}');
          }
        });

        expect(await core.setupBackground('/tmp/profile.json', 'Marten'), isA<BackgroundCoreReadyToStart>());
        expect(await core.notifyBackgroundStarted(), isFalse, reason: 'native route proof was rejected');
        verificationThrows = true;
        expect(await core.notifyBackgroundStarted(), isFalse, reason: 'native route verification threw');
        expect(verifyCalls, 2);

        expect(await core.stop(), isTrue);
        await service.waitForListenerCancellation(1);
      },
      skip: !Platform.isMacOS,
    );

    test(
      'invalidates pending route verification when stop advances the lifecycle',
      () async {
        final verifyEntered = Completer<void>();
        final finishVerify = Completer<void>();
        var cleanupCalls = 0;
        _setDesktopVpnHandler((call) async {
          switch (call.method) {
            case 'prepareTun':
              return null;
            case 'verifyTun':
              if (!verifyEntered.isCompleted) verifyEntered.complete();
              await finishVerify.future;
              return true;
            case 'cleanupTun':
              cleanupCalls++;
              return true;
            default:
              throw MissingPluginException('unexpected desktop VPN method ${call.method}');
          }
        });

        expect(await core.setupBackground('/tmp/profile.json', 'Marten'), isA<BackgroundCoreReadyToStart>());
        final verification = core.notifyBackgroundStarted();
        await verifyEntered.future.timeout(const Duration(seconds: 2));

        expect(await core.stop(), isTrue);
        await service.waitForListenerCancellation(1);
        finishVerify.complete();

        expect(await verification, isFalse);
        expect(cleanupCalls, 1);
      },
      skip: !Platform.isMacOS,
    );
  });
}

void _setDesktopVpnHandler(Future<Object?> Function(MethodCall) handler) {
  const channel = MethodChannel('app.marten.client/desktop_vpn');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(channel, handler);
  addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
}

class _StopCoreService extends CoreServiceBase {
  final events = <String>[];
  final _listenerCancellations = <Completer<void>>[];
  int listenerRequestCount = 0;

  CoreInfoResponse snapshot = CoreInfoResponse(coreState: CoreStates.STOPPED, messageType: MessageType.EMPTY);
  Object? listenerFailure;

  Future<void> waitForListenerCancellation(int requestNumber) async {
    if (_listenerCancellations.length < requestNumber) {
      throw StateError('status listener $requestNumber was not opened');
    }
    await _listenerCancellations[requestNumber - 1].future.timeout(
      const Duration(seconds: 2),
      onTimeout: () =>
          throw TimeoutException('status listener $requestNumber was not cancelled after its first snapshot'),
    );
  }

  @override
  Stream<CoreInfoResponse> coreInfoListener(ServiceCall call, Empty request) {
    listenerRequestCount++;
    events.add('status-listener');
    final failure = listenerFailure;
    if (failure != null) return Stream.error(failure);

    final cancellation = Completer<void>();
    _listenerCancellations.add(cancellation);
    late StreamController<CoreInfoResponse> controller;
    controller = StreamController<CoreInfoResponse>(
      onListen: () {
        events.add('snapshot');
        controller.add(snapshot);
      },
      onCancel: () {
        events.add('listener-cancelled');
        if (!cancellation.isCompleted) cancellation.complete();
      },
    );
    return controller.stream;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
