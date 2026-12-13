import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:ffi/ffi.dart';
import 'package:flutter/services.dart';
import 'package:grpc/grpc.dart';
import 'package:grpc/service_api.dart' as grpc_api;
import 'package:loggy/loggy.dart';
import 'package:marten/core/model/directories.dart';
import 'package:marten/core/network/desktop_runtime_config.dart';
import 'package:marten/core/network/macos_vpn_protection.dart';
import 'package:marten/core/network/windows_vpn_protection.dart';
import 'package:marten/gen/marten_core_generated_bindings.dart';
import 'package:marten/martencore/core_interface/core_interface.dart';
import 'package:marten/martencore/core_interface/macos_core_channel.dart';
import 'package:marten/martencore/generated/v2/hcommon/common.pb.dart';
import 'package:marten/martencore/generated/v2/hcore/hcore.pb.dart';
import 'package:marten/martencore/generated/v2/hcore/hcore_service.pbgrpc.dart';
import 'package:marten/martencore/generated/v2/hello/hello.pb.dart';
import 'package:marten/martencore/generated/v2/hello/hello_service.pbgrpc.dart';
import 'package:marten/singbox/model/core_status.dart';
import 'package:marten/utils/custom_loggers.dart';
import 'package:path/path.dart' as p;

final _logger = Loggy('MartenCoreFFI');
typedef StopFunc = Pointer<Utf8> Function();
typedef StopFuncDart = Pointer<Utf8> Function();

// The in-process owner remains reachable even before control setup or after a
// loopback listener failure. Run bounded native teardown away from the UI thread.
bool _stopWindowsCore() {
  final library = DynamicLibrary.open('marten-core.dll');
  final stop = library.lookupFunction<StopFunc, StopFuncDart>('stop');
  final free = library.lookupFunction<Void Function(Pointer<Utf8>), void Function(Pointer<Utf8>)>('freeString');
  final result = stop();
  if (result == nullptr) return false;
  try {
    return result.toDartString().isEmpty;
  } finally {
    free(result);
  }
}

bool _stopMacOSCore() {
  final stop = CoreInterfaceDesktop._library.lookupFunction<Int32 Function(), int Function()>('martenStopMacOSRuntime');
  return stop() == 0;
}

class CoreInterfaceDesktop extends CoreInterface with InfraLogger {
  static const _macVpn = MacOSVpnProtection.channel;
  static const _macCleanupWait = Duration(seconds: 8);
  bool _macTunPrepared = false;
  bool _macCleanupRequired = false;
  bool _macCleanupTimedOut = false;
  Future<String>? _macNativeSetup;
  Future<void>? _macPreparation;
  Future<bool>? _macCleanup;
  Future<bool>? _macConfigMatch;
  final _macCleanupEvents = StreamController<bool>.broadcast();
  int _desktopLifecycleGeneration = 0;

  @override
  int get backgroundLifecycleGeneration => _desktopLifecycleGeneration;

  @override
  bool get macosCleanupPending => _macCleanup != null;

  @override
  Stream<bool> get macosCleanupCompleted => _macCleanupEvents.stream;

  @override
  Future<void> dispose() async {
    if (Platform.isMacOS) {
      await _controlChannel?.terminate();
      unawaited(_macCleanupEvents.close());
    }
  }

  static final DynamicLibrary _library = _loadLibrary();
  static final MartenCoreNativeLibrary _box = MartenCoreNativeLibrary(_library);

  static DynamicLibrary _loadLibrary() {
    String fullPath = "";
    if (Platform.environment.containsKey('FLUTTER_TEST')) {
      fullPath = "marten-core";
    }
    if (Platform.isWindows) {
      fullPath = p.join(fullPath, "marten-core.dll");
    } else if (Platform.isMacOS) {
      fullPath = p.join(fullPath, "marten-core.dylib");
    } else {
      fullPath = p.join(fullPath, "marten-core.so");
    }

    _logger.debug('marten-core native libs path: "$fullPath"');
    return DynamicLibrary.open(fullPath);
  }

  Future<bool> isMusl() async {
    try {
      final result = await Process.run('ldd', ['--version']);
      return result.stdout.toString().toLowerCase().contains('musl');
    } catch (_) {
      return false;
    }
  }

  final port = 17078;
  static String generateRandomPassword(int length) {
    const characters = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789';
    final random = Random.secure();
    return List.generate(length, (_) => characters[random.nextInt(characters.length)]).join();
  }

  static final String secret = generateRandomPassword(100);

  grpc_api.ClientChannel? _controlChannel;

  @override
  Future<String> setup(Directories directories, bool debug, int mode) async {
    windowsVpnProtection.refresh();
    if (Platform.isMacOS) unawaited(macosVpnProtection.refresh());
    final channel = _controlChannel ??= Platform.isMacOS
        ? MacOSCoreChannel(port)
        : ClientChannel(
            '127.0.0.1',
            port: port,
            options: const ChannelOptions(credentials: ChannelCredentials.insecure()),
          );
    final options = CallOptions(
      metadata: Platform.isMacOS || Platform.isWindows ? {'x-marten-control': secret} : const {},
      timeout: const Duration(seconds: 4),
    );
    final hello = HelloClient(channel, options: options);
    var needsSetup = Platform.isMacOS || Platform.isWindows;
    if (!needsSetup) {
      try {
        await hello.sayHello(HelloRequest(name: 'marten-desktop-readiness'));
      } catch (_) {
        needsSetup = true;
      }
    }
    if (needsSetup) {
      final values = [
        directories.baseDir.path,
        directories.workingDir.path,
        directories.tempDir.path,
        '127.0.0.1:$port',
        secret,
      ];
      final error = Platform.isMacOS ? await _setupMacNative(values, debug) : _setupNative(values, debug);
      if (error.isNotEmpty) return error;
      await hello.sayHello(HelloRequest(name: 'marten-desktop-readiness'));
    }
    // Only this process's authenticated server may drive desktop VPN policy.
    // Never adopt another process's unsecured control listener.
    bgClient = fgClient = CoreClient(
      channel,
      options: CallOptions(metadata: Platform.isMacOS || Platform.isWindows ? {'x-marten-control': secret} : const {}),
    );
    return '';
  }

  static String _setupNative(List<String> values, bool debug) {
    return using((arena) {
      final arguments = values.map((value) => value.toNativeUtf8(allocator: arena)).toList();
      final error = _box.setup(
        arguments[0].cast(),
        arguments[1].cast(),
        arguments[2].cast(),
        SetupMode.GRPC_NORMAL_INSECURE.value,
        arguments[3].cast(),
        arguments[4].cast(),
        0,
        debug ? 1 : 0,
      );
      try {
        return error.cast<Utf8>().toDartString();
      } finally {
        _box.freeString(error);
      }
    });
  }

  static Future<String> _setupMacOnWorker(List<String> values, bool debug) =>
      Isolate.run(() => _setupNative(values, debug), debugName: 'marten-macos-core-setup');

  static Future<bool> _permitMacStartOnWorker(int generation) => Isolate.run(() {
    final permit = _library.lookupFunction<Int32 Function(Uint64), int Function(int)>('martenPermitMacOSStart');
    return permit(generation) == 0;
  }, debugName: 'marten-macos-start-admission');

  static Future<bool> _matchMacConfigOnWorker(String path, String? selectedTag, String? optionsJson) =>
      Isolate.run(() => matchesDesktopRuntimeConfig(_library, path, selectedTag, optionsJson));

  Future<String> _setupMacNative(List<String> values, bool debug) async {
    if (_macCleanup != null) return 'previous macOS VPN cleanup is still completing';
    final operation = _macNativeSetup ??= _setupMacOnWorker(values, debug).whenComplete(() {
      _macNativeSetup = null;
    });
    return operation;
  }

  @override
  Future<BackgroundCoreSetupResult> setupBackground(String path, String name, {int? androidVpnStartEpoch}) async {
    final generation = ++_desktopLifecycleGeneration;
    if (Platform.isMacOS) {
      if (_macPreparation != null || _macCleanup != null || (_macCleanupRequired && !await _stopMacOS())) {
        return const BackgroundCoreSetupResult.failed(
          CoreStatus.stopped(alert: CoreAlert.startFailed, message: 'previous macOS VPN cleanup is still completing'),
        );
      }
      try {
        final preparation = _macPreparation = _prepareMacTun(generation).whenComplete(() => _macPreparation = null);
        await preparation.timeout(const Duration(seconds: 24));
        if (generation != _desktopLifecycleGeneration) {
          return const BackgroundCoreSetupResult.failed(CoreStatus.stopped(message: 'connection cancelled'));
        }
      } on TimeoutException {
        return const BackgroundCoreSetupResult.failed(
          CoreStatus.stopped(alert: CoreAlert.startFailed, message: 'macOS VPN preparation timed out'),
        );
      } on PlatformException catch (error) {
        unawaited(macosVpnProtection.refresh());
        return BackgroundCoreSetupResult.failed(
          CoreStatus.stopped(
            alert: switch (error.code) {
              'vpn_approval_required' => CoreAlert.requestVPNPermission,
              'vpn_helper_unavailable' => CoreAlert.vpnComponentUnavailable,
              _ => CoreAlert.startFailed,
            },
            message: error.message ?? 'macOS system VPN is unavailable',
          ),
        );
      }
    }
    return const BackgroundCoreSetupResult.readyToStart();
  }

  Future<void> _prepareMacTun(int generation) async {
    if (generation != _desktopLifecycleGeneration) return;
    await _macVpn.invokeMethod<void>('prepareTun');
    if (generation != _desktopLifecycleGeneration) return;
    _macTunPrepared = true;
    if (!await _permitMacStartOnWorker(generation)) {
      throw PlatformException(code: 'vpn_unavailable', message: 'macOS core did not accept a new start');
    }
  }

  @override
  Future<bool> restart(String path, String name) async {
    return false;
  }

  @override
  Future<bool> matchesActiveConfigGeneration(String path, {String? selectedTag, String? optionsJson}) async {
    if (Platform.isWindows) {
      return windowsVpnProtection.matchesConfig(path, selectedTag: selectedTag, optionsJson: optionsJson);
    }
    if (Platform.isMacOS) {
      if (_macConfigMatch != null || _macCleanupRequired || _macCleanup != null) return false;
      final operation = _macConfigMatch = _matchMacConfigOnWorker(
        path,
        selectedTag,
        optionsJson,
      ).whenComplete(() => _macConfigMatch = null);
      return operation.timeout(const Duration(seconds: 2), onTimeout: () => false);
    }
    return matchesDesktopRuntimeConfig(_library, path, selectedTag, optionsJson);
  }

  @override
  Future<bool> releaseVpnProtection() async {
    if (!Platform.isMacOS) return windowsVpnProtection.release();
    if (_macCleanupRequired || _macCleanup != null || _macPreparation != null || _macTunPrepared) return false;
    return macosVpnProtection.release();
  }

  @override
  Future<bool> notifyBackgroundStarted() async {
    if (Platform.isWindows) return windowsVpnProtection.refresh();
    if (!Platform.isMacOS) return true;
    if (!_macTunPrepared) return false;
    final generation = _desktopLifecycleGeneration;
    try {
      final accepted = await _macVpn.invokeMethod<bool>('verifyTun').timeout(const Duration(seconds: 10));
      if (accepted != true || generation != _desktopLifecycleGeneration || !_macTunPrepared) return false;
      final policyKnown = await macosVpnProtection.refresh(mayHaveArmed: true);
      return policyKnown && macosVpnProtection.isArmed && generation == _desktopLifecycleGeneration && _macTunPrepared;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> stop() async {
    ++_desktopLifecycleGeneration;
    if (Platform.isMacOS) return _stopMacOS();
    if (Platform.isWindows) {
      try {
        return await Isolate.run(_stopWindowsCore);
      } catch (_) {
        return false;
      }
    }
    // The shared lifecycle already sent Stop. Desktop has no Android service
    // to tear down: confirm the current in-process runtime, rather than
    // reporting the old unimplemented platform hook as a cleanup failure.
    try {
      final event = await bgClient
          .coreInfoListener(Empty(), options: CallOptions(timeout: const Duration(seconds: 4)))
          .first;
      return event.coreState == CoreStates.STOPPED &&
          (event.messageType == MessageType.EMPTY || event.messageType == MessageType.ALREADY_STOPPED);
    } catch (_) {
      return false;
    }
  }

  Future<bool> _stopMacOS() {
    final pending = _macCleanup ??= _finishMacCleanup();
    if (_macCleanupTimedOut) return Future.value(false);
    return pending.timeout(
      _macCleanupWait,
      onTimeout: () {
        _macCleanupTimedOut = true;
        return false;
      },
    );
  }

  Future<bool> _finishMacCleanup() async {
    var stopped = false;
    final attemptedTun = _macTunPrepared || _macPreparation != null || _macCleanupRequired;
    _macTunPrepared = false;
    _macCleanupRequired = true;
    try {
      // Join startup before closing the exact native owner. An external
      // deadline reports pending cleanup without abandoning this operation.
      try {
        await _macNativeSetup;
        await _macPreparation;
      } catch (_) {
        // Failed setup can still leave resources owned by the native runtime.
      }
      final nativeStopped = await Isolate.run(_stopMacOSCore);
      return stopped = nativeStopped && await _macVpn.invokeMethod<bool>('cleanupTun') == true;
    } catch (_) {
      return false;
    } finally {
      _macCleanupRequired = !stopped;
      _macCleanup = null;
      if (_macCleanupTimedOut && !_macCleanupEvents.isClosed) _macCleanupEvents.add(stopped);
      _macCleanupTimedOut = false;
      unawaited(macosVpnProtection.refresh(mayHaveArmed: attemptedTun));
    }
  }
}
