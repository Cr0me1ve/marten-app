import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:fpdart/fpdart.dart';
import 'package:grpc/grpc.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:loggy/loggy.dart' as loggyl;
import 'package:marten/core/directories/directories_provider.dart';
import 'package:marten/core/logger/buffered_file_writer.dart';
import 'package:marten/core/logger/log_file_retention.dart';
import 'package:marten/core/logger/logger_controller.dart';
import 'package:marten/core/logger/sensitive_data_redactor.dart';
import 'package:marten/core/notification/in_app_notification_controller.dart';
import 'package:marten/core/preferences/general_preferences.dart';
import 'package:marten/features/connection/model/connection_failure.dart';
import 'package:marten/features/log/model/log_level.dart' as config_log_level;
import 'package:marten/martencore/core_interface/core_interface.dart';
import 'package:marten/martencore/core_interface/core_interface_wrapper_stub.dart'
    if (dart.library.io) 'package:marten/martencore/core_interface/core_interface_wrapper.dart';
import 'package:marten/martencore/core_log_deduplicator.dart';
import 'package:marten/martencore/core_operation_cancellation.dart';
import 'package:marten/martencore/generated/v2/hcommon/common.pb.dart';
import 'package:marten/martencore/generated/v2/hcore/hcore.pb.dart';
import 'package:marten/martencore/generated/v2/hcore/hcore_service.pbgrpc.dart';
import 'package:marten/martencore/init_signal.dart';
import 'package:marten/martencore/single_stream_subscription_registry.dart';
import 'package:marten/martencore/ui_observation_owner.dart';
import 'package:marten/singbox/model/core_status.dart';
import 'package:marten/singbox/model/singbox_config_option.dart';
import 'package:marten/utils/custom_loggers.dart';
import 'package:marten/utils/platform_utils.dart';
import 'package:meta/meta.dart';
import 'package:rxdart/rxdart.dart';

export 'package:marten/martencore/core_operation_cancellation.dart';

typedef UrlTestDelaySnapshot = ({String tag, int? delay, DateTime? testedAt});

bool shouldApplyBackgroundInactiveResult({
  required int requestRevision,
  required int currentRevision,
  required bool nativeRecoveryInProgress,
  required bool backgroundActive,
}) => requestRevision == currentRevision && !nativeRecoveryInProgress && !backgroundActive;

bool shouldApplyNativeRecoverySnapshot({
  required int requestRevision,
  required int currentRevision,
  required CoreStatus currentStatus,
}) => requestRevision == currentRevision && currentStatus is CoreStarted;

bool shouldAttachBackgroundCoreDuringSetup({required bool isAndroid, required CoreStatus? platformStatus}) =>
    !isAndroid || platformStatus is! CoreStopped;

enum PostStartSelectRecovery { notApplicable, recovered, failed }

enum BackgroundObservationStreamErrorAction { reattach, finish, propagate }

@visibleForTesting
bool isExpectedLocalPostStartTransportShutdown(Object error) {
  if (error is! GrpcError) return false;
  if (error.code == StatusCode.unavailable) return true;
  if (error.code != StatusCode.unknown) return false;
  final message = (error.message ?? '').toLowerCase();
  return message.contains('http/2') &&
      (message.contains('forcefully terminated') ||
          message.contains('protocol error') ||
          message.contains('connection error'));
}

@visibleForTesting
BackgroundObservationStreamErrorAction classifyBackgroundObservationStreamError({
  required Object error,
  required bool observationClientRetired,
  required CoreStatus currentState,
  required CoreStatus? platformStatus,
  required bool disposed,
}) {
  final isLocalStreamShutdown =
      error is GrpcError && (error.code == StatusCode.cancelled || isExpectedLocalPostStartTransportShutdown(error));
  if (!isLocalStreamShutdown) return BackgroundObservationStreamErrorAction.propagate;

  final currentLifecycleIsActive = currentState is CoreStarting || currentState is CoreStarted;
  final lifecycleIsTerminal =
      currentState is CoreStopping ||
      currentState is CoreStopped ||
      (!currentLifecycleIsActive && (platformStatus is CoreStopping || platformStatus is CoreStopped));
  if (disposed || lifecycleIsTerminal) return BackgroundObservationStreamErrorAction.finish;
  if (observationClientRetired) return BackgroundObservationStreamErrorAction.reattach;
  return BackgroundObservationStreamErrorAction.propagate;
}

@visibleForTesting
Future<PostStartSelectRecovery> recoverPostStartSelectOutboundTransport({
  required Object error,
  required int? expectedGeneration,
  required int Function() currentGeneration,
  required bool Function() isStarted,
  required Future<CoreStatus?> Function(int expectedGeneration) refresh,
  required Future<bool> Function() replay,
}) async {
  if (!isExpectedLocalPostStartTransportShutdown(error)) {
    return PostStartSelectRecovery.notApplicable;
  }

  final generation = expectedGeneration;
  if (generation == null) return PostStartSelectRecovery.failed;
  bool ownsStartedGeneration() => isStarted() && currentGeneration() == generation;

  if (!ownsStartedGeneration()) return PostStartSelectRecovery.failed;
  try {
    final status = await refresh(generation);
    if (status is! CoreStarted || !ownsStartedGeneration()) {
      return PostStartSelectRecovery.failed;
    }
    if (!await replay() || !ownsStartedGeneration()) {
      return PostStartSelectRecovery.failed;
    }
    return PostStartSelectRecovery.recovered;
  } catch (_) {
    return PostStartSelectRecovery.failed;
  }
}

@visibleForTesting
String coreLogListenerKey({required bool isAndroid, required String role}) =>
    isAndroid ? "androidCoreLogListener" : "${role}LogListener";

@visibleForTesting
bool acceptsBackgroundLogGeneration({
  required bool isAndroid,
  required int? listenerGeneration,
  required int currentGeneration,
}) => !isAndroid || listenerGeneration == null || listenerGeneration == currentGeneration;

const _nativeRecoveryLogBridgeRetryDelays = <Duration>[
  Duration(seconds: 2),
  Duration(seconds: 4),
  Duration(seconds: 8),
  Duration(seconds: 16),
  Duration(seconds: 32),
  Duration(seconds: 60),
];

@visibleForTesting
Duration nativeRecoveryLogBridgeRetryDelay(int consecutiveFailures) =>
    _nativeRecoveryLogBridgeRetryDelays[consecutiveFailures.clamp(0, _nativeRecoveryLogBridgeRetryDelays.length - 1)];

@visibleForTesting
bool shouldSweepCoreLogRetention({required DateTime? lastSweepAt, required DateTime now}) =>
    lastSweepAt == null || now.difference(lastSweepAt) >= const Duration(minutes: 1);

@visibleForTesting
List<T> boundedCoreLogSnapshot<T>(List<T> values, {int limit = 1000}) {
  assert(limit > 0);
  final start = values.length > limit ? values.length - limit : 0;
  return List<T>.unmodifiable(values.getRange(start, values.length));
}

class _UrlTestOperation {
  _UrlTestOperation(this.client, this.generation);
  final CoreClient client;
  final int generation;
  bool retired = false;
  Future<void> Function()? cancelRequest;

  void retire() {
    if (retired) return;
    retired = true;
    final cancel = cancelRequest;
    if (cancel != null) unawaited(Future<void>.sync(cancel).catchError((Object _) {}));
  }
}

class MartenCoreService with InfraLogger {
  MartenCoreService(this.ref, {CoreInterface? core}) : core = core ?? getCoreInterface();
  final Ref ref;
  static const _foregroundSetupTimeout = Duration(seconds: 14);
  static const _coreStartTimeout = Duration(seconds: 35);
  static const _platformStopTimeout = Duration(seconds: 35);
  ResponseFuture<CoreInfoResponse>? _macosStartCall;
  static const _outboundInfoSnapshotTimeout = Duration(seconds: 2);
  static const _observationPlatformSnapshotTimeout = Duration(milliseconds: 250);
  static const _coreStatusSnapshotTimeout = Duration(milliseconds: 900);
  static const _restartSettleTimeout = Duration(seconds: 8);
  static const _restartSettlePollInterval = Duration(milliseconds: 200);
  static const _startSettleTimeout = Duration(seconds: 10);
  static const _startSettlePollInterval = Duration(milliseconds: 200);
  static const _coreLogBufferLimit = 1000;
  static const _coreLogBufferSlack = 200;
  static const _logUiSnapshotInterval = Duration(milliseconds: 250);

  // CoreMartenCoreService() {}
  final CoreInterface core;

  CoreStatus currentState = const CoreStatus.stopped();
  final statusController = BehaviorSubject<CoreStatus>();
  final runtimeLogController = BehaviorSubject<List<LogMessage>>();
  final logController = BehaviorSubject<List<LogMessage>>();
  final CallOptions? grpcOptions = null; //CallOptions(timeout: const Duration(milliseconds: 10000));
  final SingleStreamSubscriptionRegistry _subscriptionRegistry = SingleStreamSubscriptionRegistry();
  Map<String, StreamSubscription<dynamic>?> get subscriptions => _subscriptionRegistry.subscriptions;
  List<OutboundGroup> latest = [];
  SingboxConfigOption? _latestOptions;
  Future<Either<String, Unit>>? _setupFuture;
  File? _coreLogFile;
  BufferedFileWriter? _coreLogWriter;
  final CoreLogDeduplicator _coreLogDeduplicator = CoreLogDeduplicator();
  bool _nativePlatformRecoveryInProgress = false;
  CoreStatus? _latestPlatformServiceStatus;
  Future<Either<String, Unit>>? _stopFuture;
  Future<void>? _platformTriggeredInitFuture;
  int _statusRevision = 0;
  int _nativeRecoveryLogBridgeGeneration = 0;
  Completer<void>? _nativeRecoveryLogBridgeStopSignal;
  Timer? _nativeRecoveryLogBridgeRetryTimer;
  Completer<void>? _nativeRecoveryLogBridgeRetryWaiter;
  int? _startedBackgroundGeneration;
  bool _frontAttached = true;
  int _frontLifecycleGeneration = 0;
  bool _disposed = false;
  final _uiObservations = UiObservationOwner();
  final _urlTestOperations = <_UrlTestOperation>{};
  DateTime? _lastCoreLogRetentionSweepAt;

  bool Function() captureFrontOperationCurrent() {
    final generation = _frontLifecycleGeneration;
    return () => !_disposed && _frontAttached && generation == _frontLifecycleGeneration;
  }

  void _setCurrentState(CoreStatus next, {bool emit = true}) {
    _statusRevision++;
    currentState = next;
    for (final operation in _urlTestOperations.toList(growable: false)) {
      if (!_isUrlTestCurrent(operation)) operation.retire();
    }
    if (next is! CoreStarted) _startedBackgroundGeneration = null;
    if (emit) statusController.add(next);
  }

  Future<void> setCoreLogFilePath(String path) async {
    if (_coreLogFile?.path == path && _coreLogWriter != null) return;
    final previousWriter = _coreLogWriter;
    _coreLogWriter = null;
    if (previousWriter != null) await previousWriter.close();
    _coreLogFile = File(path);
    _coreLogWriter = BufferedFileWriter(_coreLogFile!);
  }

  Future<T> runCoreLogSynchronized<T>(Future<T> Function() operation) {
    final writer = _coreLogWriter;
    if (writer == null) return operation();
    return writer.runSynchronized(operation);
  }

  Future<bool> notifyBackgroundStarted() => core.notifyBackgroundStarted();

  Future<int?> claimVpnStartLease() => core.claimVpnStartLease();

  Future<void> cancelVpnStartLease(int token) => core.cancelVpnStartLease(token);

  Future<int?> tryJoinVerifiedVpnAdmission() => core.tryJoinVerifiedVpnAdmission();

  Future<int?> beginVpnStartAdmission({
    bool resumeSession = false,
    int? explicitStartLease,
    bool nativeHandoffClaim = false,
  }) => core.beginVpnStartAdmission(
    resumeSession: resumeSession,
    explicitStartLease: explicitStartLease,
    nativeHandoffClaim: nativeHandoffClaim,
  );

  Future<bool> storeNativeResumeConfig(String path, String name) => core.storeNativeResumeConfig(path, name);

  Future<bool> clearNativeResumeConfig() => core.clearNativeResumeConfig();

  Future<bool?> readPlatformStartedByUser() => core.readPlatformStartedByUser();

  Future<bool?> wasVpnUserSessionExplicitlyStopped(int epoch) => core.wasVpnUserSessionExplicitlyStopped(epoch);

  CoreStatus? get platformServiceStatusSnapshot => _latestPlatformServiceStatus;

  Future<CoreStatus?> readPlatformServiceStatus() async {
    final status = await core.readPlatformServiceStatus();
    if (status != null) _latestPlatformServiceStatus = status;
    return status;
  }

  Future<bool> matchesActiveConfigGeneration(String path, {String? selectedTag, String? optionsJson}) =>
      core.matchesActiveConfigGeneration(path, selectedTag: selectedTag, optionsJson: optionsJson);

  Future<bool> releaseVpnProtection() => core.releaseVpnProtection();

  Stream<CoreStatus> watchPlatformServiceStatus() => core.watchServiceStatus();

  Future<bool> initializePassivePlatformStatus() async {
    if (!PlatformUtils.isAndroid) return false;
    final platformStatus = await readPlatformServiceStatus();
    if (!shouldUseLightweightPlatformBootstrap(isAndroid: true, platformStatus: platformStatus)) {
      return false;
    }

    _applyPlatformServiceStatus(platformStatus!);
    await startListeningPlatformStatus();
    if (!statusController.hasValue || statusController.value != currentState) {
      statusController.add(currentState);
    }
    return true;
  }

  bool get nativePlatformRecoveryInProgress => _nativePlatformRecoveryInProgress;

  void beginManualBackgroundLifecycle() {
    _nativeRestartCompleted = false;
    _cancelUrlTests();
    _statusRevision++;
    _startedBackgroundGeneration = null;
    _nativePlatformRecoveryInProgress = false;
    _stopNativeRecoveryLogBridge();
    core.beginBackgroundLifecycle();
  }

  int? _flutterRestartToken;
  bool _nativeRestartCompleted = false;
  bool get nativeRestartCompleted => _nativeRestartCompleted;

  Future<int?> tryBeginFlutterRestart() async {
    final token = await core.tryBeginFlutterRestart();
    _flutterRestartToken = token;
    return token;
  }

  Future<bool> validateFlutterRestart(int token) => core.validateFlutterRestart(token);

  Future<void> endFlutterRestart(int token) async {
    if (_flutterRestartToken == token) _flutterRestartToken = null;
    await core.endFlutterRestart(token);
  }

  Future<void> init() async {
    if (PlatformUtils.isAndroid) {
      try {
        if (await initializePassivePlatformStatus()) {
          loggy.info("Android core initialization deferred to the authoritative service lifecycle");
          return;
        }
      } catch (error) {
        loggy.debug("platform status unavailable before Android core initialization: $error");
      }
    }

    await setup()
        .mapLeft((e) {
          loggy.error(e);
          if (PlatformUtils.isIOS) return;
          statusController.add(const CoreStatus.stopped());
          ref.read(inAppNotificationControllerProvider).showErrorToast(e);
        })
        .map((_) {
          loggy.info("Marten core setup done");
          ref.read(coreRestartSignalProvider.notifier).restart();
        })
        .run();
  }

  Future<void> resumeFront() async {
    final lifecycleGeneration = ++_frontLifecycleGeneration;
    _uiObservations.pause();
    _frontAttached = true;
    await init();
    if (lifecycleGeneration != _frontLifecycleGeneration || !_frontAttached) {
      return;
    }
    if (!PlatformUtils.isAndroid) {
      if (core.isInitialized()) _uiObservations.resume();
      return;
    }
    final foregroundReady = await _ensureForegroundControlReady();
    if (lifecycleGeneration != _frontLifecycleGeneration || !_frontAttached) return;
    if (foregroundReady.isLeft()) {
      loggy.warning("foreground core control channel was not restored after resume");
      return;
    }
    if (!core.isSingleChannel()) await startListeningLogs("bg", core.bgClient);
    if (lifecycleGeneration == _frontLifecycleGeneration && _frontAttached) _uiObservations.resume();
  }

  /// validates config by path and save it
  ///
  /// [path] is used to save validated config
  /// [tempPath] includes base config, possibly invalid
  /// [debug] indicates if debug mode (avoid in prod)

  TaskEither<String, Unit> validateConfigByPath(String path, String tempPath, bool debug) {
    return TaskEither(() async {
      final foregroundReady = await _ensureForegroundControlReady();
      final setupError = foregroundReady.match<String?>((err) => err, (_) => null);
      if (setupError != null) return left(setupError);
      final response = await core.fgClient.parse(ParseRequest(tempPath: tempPath, configPath: path, debug: false));
      if (response.responseCode != ResponseCode.OK) return left("${response.responseCode} ${response.message}");
      return right(unit);
    });
  }

  TaskEither<String, String> generateFullConfigByPath(String path) {
    return TaskEither(() async {
      final foregroundReady = await _ensureForegroundControlReady();
      final setupError = foregroundReady.match<String?>((err) => err, (_) => null);
      if (setupError != null) return left(setupError);

      final response = await core.fgClient.parse(ParseRequest(configPath: path, debug: false));
      if (response.responseCode != ResponseCode.OK) return left("${response.responseCode} ${response.message}");
      return right(response.content);
    });
  }

  TaskEither<String, Unit> setup() {
    return TaskEither(() async {
      final runningSetup = _setupFuture;
      if (runningSetup != null) {
        return runningSetup;
      }

      final setupFuture = _setup();
      _setupFuture = setupFuture;
      try {
        return await setupFuture;
      } finally {
        if (identical(_setupFuture, setupFuture)) {
          _setupFuture = null;
        }
      }
    });
  }

  Future<Either<String, Unit>> _setup() async {
    try {
      final directories = ref.read(appDirectoriesProvider).requireValue;
      final debug = ref.read(debugModeNotifierProvider);
      final setupResponse = await core
          .setup(directories, debug, 3)
          .timeout(_foregroundSetupTimeout, onTimeout: () => "foreground core setup timed out");

      if (setupResponse.isNotEmpty) {
        return left(setupResponse);
      }

      await startListeningLogs("fg", core.fgClient);
      // await startListeningStatus("fg", core.fgClient);
      await startListeningPlatformStatus();
      var platformStatus = _latestPlatformServiceStatus;
      if (PlatformUtils.isAndroid && platformStatus == null) {
        try {
          platformStatus = await readPlatformServiceStatus();
          if (platformStatus != null) _applyPlatformServiceStatus(platformStatus);
        } catch (error) {
          loggy.debug("platform status unavailable during setup: $error");
        }
      }
      if (shouldAttachBackgroundCoreDuringSetup(isAndroid: PlatformUtils.isAndroid, platformStatus: platformStatus)) {
        if (!core.isSingleChannel()) {
          await startListeningLogs("bg", core.bgClient);
        }
        await _refreshBackgroundCoreStatusSnapshot(reason: "setup");
        await startListeningStatus("bg", core.bgClient);
      } else {
        loggy.debug("skipping stopped Android background core listeners during setup");
      }
      statusController.add(currentState);
      // ref.read(coreRestartSignalProvider.notifier).restart();
      return right(unit);
    } catch (e) {
      return left(e.toString());
    }
  }

  Future<Either<String, Unit>> _ensureForegroundControlReady() async {
    final attachment = _frontLifecycleGeneration;
    void restoreObservations() {
      if (!_disposed && _frontAttached && attachment == _frontLifecycleGeneration) _uiObservations.resume();
    }

    if (core.isInitialized()) {
      try {
        if (await core.isActiveFg()) {
          restoreObservations();
          return right(unit);
        }
      } catch (error) {
        loggy.debug("foreground core control healthcheck failed: $error");
      }
      loggy.info("foreground core control channel is stale; restoring it before the next operation");
    }
    final setupResult = await setup().run();
    final setupError = setupResult.match<String?>((err) => err, (_) => null);
    if (setupError != null) return left(setupError);
    try {
      if (await core.isActiveFg()) {
        restoreObservations();
        return right(unit);
      }
    } catch (error) {
      loggy.debug("foreground core control post-setup healthcheck failed: $error");
    }
    return left("foreground core control channel is unavailable after setup");
  }

  TaskEither<String, Unit> changeOptions(SingboxConfigOption options) {
    return TaskEither(() async {
      loggy.debug("changing options");
      // A retained Flutter engine can receive a successful subscription
      // refresh after its Activity has paused and the foreground gRPC shell
      // has intentionally been closed. Android's service-owned background
      // core remains the only valid control plane for that live VPN session.
      final useServiceOwnedBackgroundControl =
          PlatformUtils.isAndroid && !_frontAttached && currentState is CoreStarted;
      try {
        if (useServiceOwnedBackgroundControl) {
          if (_latestOptions == options) {
            loggy.debug("service-owned background settings unchanged; skipping core settings update");
            return right(unit);
          }
          if (!await _shouldUpdateBackgroundSettings()) {
            return left("background core control channel is unavailable");
          }
          final backgroundResponse = await core.backgroundControlClient.changeMartenSettings(
            ChangeMartenSettingsRequest(martenSettingsJson: jsonEncode(options.toJson())),
          );
          if (backgroundResponse.messageType != MessageType.EMPTY) {
            return left("${backgroundResponse.messageType} ${backgroundResponse.message}");
          }
          _latestOptions = options;
          return right(unit);
        }

        final foregroundReady = await _ensureForegroundControlReady();
        final setupError = foregroundReady.match<String?>((err) => err, (_) => null);
        if (setupError != null) return left(setupError);
        if (_latestOptions == options) {
          loggy.debug("settings unchanged after foreground control recovery; skipping core settings update");
          return right(unit);
        }
        final res = await core.fgClient.changeMartenSettings(
          ChangeMartenSettingsRequest(martenSettingsJson: jsonEncode(options.toJson())),
        );
        if (res.messageType != MessageType.EMPTY) return left("${res.messageType} ${res.message}");
        if (await _shouldUpdateBackgroundSettings()) {
          final backgroundResponse = await core.backgroundControlClient.changeMartenSettings(
            ChangeMartenSettingsRequest(martenSettingsJson: jsonEncode(options.toJson())),
          );
          if (backgroundResponse.messageType != MessageType.EMPTY) {
            return left("${backgroundResponse.messageType} ${backgroundResponse.message}");
          }
        }
      } catch (error) {
        return left(error.toString());
      }

      _latestOptions = options;
      return right(unit);
    });
  }

  Future<bool> _shouldUpdateBackgroundSettings() async {
    if (currentState == const CoreStatus.stopped()) {
      loggy.debug("skipping background settings update while core is stopped");
      return false;
    }
    try {
      return await core.isActiveBg();
    } catch (e) {
      loggy.debug("background core settings healthcheck failed: $e");
      return false;
    }
  }

  TaskEither<ConnectionFailure, Unit> start(
    String path,
    String name,
    bool disableMemoryLimit, {
    int? androidVpnStartEpoch,
    bool Function()? isCurrent,
  }) {
    return TaskEither(() async {
      if (isCurrent?.call() == false) return left(const ConnectionFailure.unexpected(coreOperationCancelledMessage));
      _setCurrentState(const CoreStatus.starting());
      _nativeRestartCompleted = false;
      loggy.debug("starting");
      final background = await core.setupBackground(path, name, androidVpnStartEpoch: androidVpnStartEpoch);
      final backgroundGeneration = core.backgroundLifecycleGeneration;
      if (background case BackgroundCoreSetupFailed(:final status)) {
        _setCurrentState(const CoreStatus.stopped());
        return _settleFailedStart(status.getCoreAlert() ?? const ConnectionFailure.unexpected("failed to start core"));
      }
      if (!core.isSingleChannel()) {
        await startListeningLogs("bg", core.bgClient);
        await startListeningStatus("bg", core.bgClient);
      }
      if (background case BackgroundCoreAttached(:final status)) {
        _setCurrentState(
          coreStatusAfterRuntimeEvent(status, nativeRecoveryInProgress: _nativePlatformRecoveryInProgress),
        );
        loggy.info("adopted existing background core; skipping fresh-start cleanup and duplicate start RPC");
        if (currentState is! CoreStarted && !await _waitForBackgroundCoreStarted()) {
          return _settleFailedStart(const ConnectionFailure.unexpected("background core did not reach started state"));
        }
        _setCurrentState(const CoreStatus.started());
        if (!await _establishStartedBackgroundControlSession(backgroundGeneration)) {
          if (currentState is CoreStarted && core.backgroundLifecycleGeneration == backgroundGeneration) {
            loggy.error("local background control channel handoff failed");
          } else {
            loggy.info("discarding local control-channel handoff from a superseded start");
          }
          return _settleFailedStart(const ConnectionFailure.backgroundCoreNotAvailable());
        }
        return right(unit);
      }
      // macOS StartService binds the exact required addresses after its
      // native cleanup barrier. A Dart TCP probe here would call socket() on
      // the UI isolate just as the network stack is being recovered.
      if (!Platform.isMacOS && !await _waitForCoreLocalPortsRelease()) {
        loggy.warning("force-stopping previous core before retrying local port release");
        await stop(forcePlatformCleanup: PlatformUtils.isAndroid).run();
        if (!await _waitForCoreLocalPortsRelease()) {
          currentState = const CoreStatus.stopped(
            alert: CoreAlert.startFailed,
            message: "previous core is still releasing local ports",
          );
          _statusRevision++;
          statusController.add(currentState);
          return left(
            currentState.getCoreAlert() ??
                const ConnectionFailure.unexpected("previous core is still releasing local ports"),
          );
        }
      }
      await _deleteClashApiCacheFile();
      bool startSuperseded() =>
          isCurrent?.call() == false ||
          (Platform.isMacOS && core.backgroundLifecycleGeneration != backgroundGeneration);
      if (startSuperseded()) return left(const ConnectionFailure.unexpected(coreOperationCancelledMessage));
      ResponseFuture<CoreInfoResponse>? startCall;
      // final content = await File(path).readAsString();
      // loggy.debug("starting with content: $content");
      try {
        final call = startCall = core.bgClient.start(
          StartRequest(
            configPath: path,
            configName: name,
            // configContent: content,
            disableMemoryLimit: disableMemoryLimit,
          ),
          options: CallOptions(
            timeout: _coreStartTimeout,
            metadata: Platform.isMacOS ? {'x-marten-start-generation': '$backgroundGeneration'} : null,
          ),
        );
        if (Platform.isMacOS) _macosStartCall = call;
        final res = await call;
        if (startSuperseded()) return left(const ConnectionFailure.unexpected(coreOperationCancelledMessage));
        ref.read(coreRestartSignalProvider.notifier).restart();
        final responseStatus = CoreStatus.fromCoreInfo(res);
        if (res.messageType != MessageType.ALREADY_STARTED && res.messageType != MessageType.EMPTY) {
          final alert = res.message.contains("denied") ? CoreAlert.requestVPNPermission : CoreAlert.startFailed;
          currentState = CoreStatus.stopped(
            alert: alert,
            message: "failed to start core ${res.messageType} ${res.message}",
          );

          _statusRevision++;
          statusController.add(currentState);

          return _settleFailedStart(
            currentState.getCoreAlert() ??
                ConnectionFailure.unexpected("failed to start core ${res.messageType} ${res.message}"),
          );
        }
        if (responseStatus is CoreStopped) {
          currentState = responseStatus;
          _statusRevision++;
          statusController.add(currentState);
          return _settleFailedStart(
            responseStatus.getCoreAlert() ??
                ConnectionFailure.unexpected("failed to start core ${res.messageType} ${res.message}".trim()),
          );
        }
        if (responseStatus is CoreStarting) {
          _setCurrentState(responseStatus);
        }
      } on GrpcError catch (e) {
        if (startSuperseded()) return left(const ConnectionFailure.unexpected(coreOperationCancelledMessage));
        loggy.error("failed to start bg core: $e");
        ref.read(coreRestartSignalProvider.notifier).restart();
        if (e.code == StatusCode.deadlineExceeded) {
          currentState = const CoreStatus.stopped(
            alert: CoreAlert.startFailed,
            message: "connection timed out while starting core",
          );
          _statusRevision++;
          statusController.add(currentState);
          return _settleFailedStart(const ConnectionFailure.unexpected("connection timed out while starting core"));
        }
        if (e.code == StatusCode.unavailable) {
          return _settleFailedStart(const ConnectionFailure.unexpected("background core is not started yet!"));
        }
        final message = e.message?.trim();
        if (message != null && message.isNotEmpty) {
          return _settleFailedStart(
            _looksLikeInvalidConfigStartError(message)
                ? ConnectionFailure.invalidConfig(message)
                : ConnectionFailure.unexpected(message),
          );
        }
        // throw InvalidConfig(e.message);
        // throw DioException.connectionError(requestOptions: RequestOptions(), reason: e.codeName, error: e);

        // throw DioException(requestOptions: RequestOptions(), error: e);
        return _settleFailedStart(const ConnectionFailure.unexpected("failed to start background core"));
      } finally {
        if (Platform.isMacOS && identical(_macosStartCall, startCall)) _macosStartCall = null;
      }

      final started = await _waitForBackgroundCoreStarted();
      if (startSuperseded()) return left(const ConnectionFailure.unexpected(coreOperationCancelledMessage));
      if (!started) {
        currentState = const CoreStatus.stopped(
          alert: CoreAlert.startFailed,
          message: "background core did not reach started state",
        );
        _statusRevision++;
        statusController.add(currentState);
        return _settleFailedStart(const ConnectionFailure.unexpected("background core did not reach started state"));
      }
      _setCurrentState(const CoreStatus.started());
      if (!await _establishStartedBackgroundControlSession(backgroundGeneration)) {
        if (currentState is CoreStarted && core.backgroundLifecycleGeneration == backgroundGeneration) {
          loggy.error("local background control channel handoff failed");
        } else {
          loggy.info("discarding local control-channel handoff from a superseded start");
        }
        return _settleFailedStart(const ConnectionFailure.backgroundCoreNotAvailable());
      }
      // if (res.messageType != MessageType.EMPTY) return left(res);

      return right(unit);
    });
  }

  Future<Either<ConnectionFailure, Unit>> _settleFailedStart(ConnectionFailure failure) async {
    // Android's VpnService retains the framework ParcelFileDescriptor even
    // after a partially-started native Box has closed its duplicate. Do not
    // expose a retry until the authoritative platform stop has released both
    // sides of that TUN generation and the background core setup.
    final cleanup = await stop(forcePlatformCleanup: PlatformUtils.isAndroid || Platform.isMacOS).run();
    cleanup.match((error) => loggy.warning("start failure cleanup also reported an error: $error"), (_) {});
    return left(failure);
  }

  bool _looksLikeInvalidConfigStartError(String message) {
    final lower = message.toLowerCase();
    return lower.contains("decode config") ||
        lower.contains("invalid sing-box config") ||
        lower.contains("unknown field") ||
        lower.contains("unmarshal error");
  }

  Future<void> _deleteClashApiCacheFile() async {
    final options = _latestOptions;
    if (options == null || !options.enableClashApi) return;
    try {
      final directories = ref.read(appDirectoriesProvider).requireValue;
      final cacheFile = File('${directories.workingDir.path}/data/clash.db');
      if (!await cacheFile.exists()) return;
      await cacheFile.delete();
      loggy.debug("deleted stale clash api cache before core start");
    } catch (e) {
      loggy.warning("failed to delete clash api cache before core start: $e");
    }
  }

  Future<bool> _waitForCoreLocalPortsRelease() async {
    final options = _latestOptions;
    if (options == null) return true;
    final ports = <int>{
      options.mixedPort,
      options.tproxyPort,
      options.directPort,
      options.redirectPort,
      if (options.enableClashApi) options.clashApiPort,
    }.where((port) => port > 0).toList(growable: false);
    if (ports.isEmpty) return true;

    const maxAttempts = 40;
    for (var attempt = 0; attempt < maxAttempts; attempt++) {
      final open = await Future.wait(ports.map(_isLocalPortOpen));
      final busyPorts = [
        for (var index = 0; index < ports.length; index++)
          if (open[index]) ports[index],
      ];
      if (busyPorts.isEmpty) return true;
      if (attempt == 0) {
        loggy.warning("waiting for previous local ports to be released: $busyPorts");
      }
      await Future.delayed(const Duration(milliseconds: 250));
    }
    final open = await Future.wait(ports.map(_isLocalPortOpen));
    final busyPorts = [
      for (var index = 0; index < ports.length; index++)
        if (open[index]) ports[index],
    ];
    loggy.warning("local ports are still busy before start: $busyPorts");
    return false;
  }

  Future<bool> _isLocalPortOpen(int port) async {
    try {
      final socket = await Socket.connect("127.0.0.1", port, timeout: const Duration(milliseconds: 120));
      socket.destroy();
      return true;
    } on SocketException {
      return false;
    } catch (_) {
      return false;
    }
  }

  TaskEither<String, Unit> stop({bool forcePlatformCleanup = false}) {
    return TaskEither(() async {
      _cancelUrlTests();
      // An explicit Flutter stop supersedes Android's automatic recovery. If
      // the recovery flag survives the authoritative platform stop, later
      // stopped-status replays are translated back to Starting and the idle
      // UI spins forever even though the core and VPN are already gone.
      if (_nativePlatformRecoveryInProgress) {
        _nativePlatformRecoveryInProgress = false;
        _stopNativeRecoveryLogBridge();
        loggy.info("explicit core stop canceled Android native recovery");
      }
      final runningStop = _stopFuture;
      if (runningStop != null) {
        loggy.debug("joining in-flight core stop");
        return runningStop;
      }
      if (!forcePlatformCleanup && isRedundantCoreStop(currentState, _latestPlatformServiceStatus)) {
        loggy.debug("core and Android service are already stopped");
        return right(unit);
      }

      final stopFuture = _stopOnce();
      _stopFuture = stopFuture;
      try {
        return await stopFuture;
      } finally {
        if (identical(_stopFuture, stopFuture)) _stopFuture = null;
      }
    });
  }

  Future<Either<String, Unit>> _stopOnce() async {
    loggy.debug("stopping");
    if (Platform.isMacOS) unawaited(_macosStartCall?.cancel());
    _setCurrentState(const CoreStatus.stopping());
    var errMsg = "";
    // Android's VPN service owns core shutdown and TUN teardown as one
    // transaction. A separate gRPC Stop here can overlap Mobile.stop/close
    // in that service and race while both callers close the same Box.
    // macOS and Windows can reach the native owner independently of sockets.
    if (shouldAttemptGracefulGrpcStop(
      isAndroid: PlatformUtils.isAndroid,
      isWindows: Platform.isWindows,
      isMacOS: Platform.isMacOS,
    )) {
      try {
        await core.bgClient.stop(Empty(), options: CallOptions(timeout: const Duration(seconds: 4)));
      } on GrpcError catch (e) {
        if (e.code == StatusCode.deadlineExceeded) {
          loggy.warning("graceful bg core stop timed out, force-killing");
        } else if (e.code == StatusCode.unknown && !(e.message?.contains("HTTP/2") ?? false)) {
          errMsg = e.message ?? "failed to stop core: $e";
          loggy.error("failed to stop bg core: $e");
        } else {
          loggy.warning("bg core stop returned grpc error code=${e.code} msg=${e.message}");
        }
      } catch (e) {
        loggy.error("failed to stop bg core: $e");
      }
    } else {
      loggy.debug("platform owns authoritative core stop");
    }
    final platformStopped = await core.stop().timeout(
      _platformStopTimeout,
      onTimeout: () {
        loggy.warning("platform stop did not return within ${_platformStopTimeout.inSeconds} s");
        return false;
      },
    );
    if (!platformStopped) {
      errMsg = "platform stop did not fully close the background core";
      loggy.warning(errMsg);
      _setCurrentState(
        const CoreStatus.stopped(alert: CoreAlert.startService, message: "background core did not stop cleanly"),
      );
      return left(errMsg);
    }
    _setCurrentState(const CoreStatus.stopped());
    if (errMsg.isNotEmpty) return left(errMsg);
    return right(unit);
  }

  Future<Either<String, Unit>> _settleFailedRestart(String message) async {
    final cleanup = await stop().run();
    cleanup.match((error) => loggy.warning("restart failure cleanup also reported an error: $error"), (_) {});
    currentState = CoreStatus.stopped(alert: CoreAlert.startFailed, message: message);
    _statusRevision++;
    statusController.add(currentState);
    return left(message);
  }

  TaskEither<String, Unit> restart(String path, String name, bool disableMemoryLimit, {bool Function()? isCurrent}) {
    return TaskEither(() async {
      loggy.debug("restarting");
      if (Platform.isMacOS || Platform.isWindows) {
        // Use the ordinary start path after the native owner has stopped.
        // On Windows this refreshes local control and clears the previous
        // Clash cache while the session's WFP policy remains installed.
        final cleanup = await stop(forcePlatformCleanup: true).run();
        if (isCurrent?.call() == false) return left(coreOperationCancelledMessage);
        if (cleanup.isLeft()) return cleanup;
        return (await start(
          path,
          name,
          disableMemoryLimit,
          isCurrent: isCurrent,
        ).run()).mapLeft((failure) => failure.isCancellation ? coreOperationCancelledMessage : failure.toString());
      }
      _setCurrentState(const CoreStatus.starting());
      _nativeRestartCompleted = false;
      final restartToken = _flutterRestartToken;
      Future<bool> isCurrentRestart() async =>
          restartToken == null ||
          restartToken <= 0 ||
          _flutterRestartToken == restartToken && await core.validateFlutterRestart(restartToken);
      if (restartToken != null && restartToken > 0) {
        try {
          if (!await core.prepareFlutterRestart(restartToken, path, name, disableMemoryLimit) ||
              !await isCurrentRestart()) {
            return left(coreOperationCancelledMessage);
          }
        } catch (error) {
          if (!await isCurrentRestart()) return left(coreOperationCancelledMessage);
          loggy.warning('Android restart config preparation failed (${error.runtimeType})');
          return left('Android restart config preparation failed');
        }
      }
      // if (!await core.restart(path, name)) {
      try {
        final res = await core.backgroundControlClient.restart(
          StartRequest(configPath: path, configName: name, disableMemoryLimit: disableMemoryLimit),
          options: CallOptions(timeout: _coreStartTimeout),
        );
        if (!await isCurrentRestart()) return left(coreOperationCancelledMessage);
        if (res.messageType != MessageType.EMPTY) {
          return _settleFailedRestart("${res.messageType} ${res.message}");
        }
      } on GrpcError catch (e) {
        if (!await isCurrentRestart()) return left(coreOperationCancelledMessage);
        if (restartToken != null && restartToken > 0 && isIncompleteCoreStopError(e)) {
          loggy.warning('native restart stop deadline reached; transferring exact intent to Android recovery');
          try {
            if (await core.recoverFlutterRestart(restartToken)) {
              if (!await isCurrentRestart()) return left(coreOperationCancelledMessage);
              _setCurrentState(const CoreStatus.started());
              _nativeRestartCompleted = true;
              // The service has already selected and proved the immutable
              // requested config. Observer reattachment is presentation work.
              try {
                await _establishStartedBackgroundControlSession(core.backgroundLifecycleGeneration);
              } catch (error) {
                loggy.warning('native restart observation attach failed (${error.runtimeType})');
              }
              if (!await isCurrentRestart()) {
                _nativeRestartCompleted = false;
                return left(coreOperationCancelledMessage);
              }
              ref.read(coreRestartSignalProvider.notifier).restart();
              return right(unit);
            }
          } catch (error) {
            loggy.warning('Android restart recovery did not complete (${error.runtimeType})');
          }
          // Native owns its terminal failure/Stop or ongoing fail-closed hold;
          // an obsolete Flutter failure must not clear a newer native intent.
          return left(coreOperationCancelledMessage);
        }
        loggy.error("failed to restart bg core: $e");
        if (_isExpectedRestartTransportShutdown(e)) {
          final restarted = await _waitForRestartedBackgroundCore();
          if (!await isCurrentRestart()) return left(coreOperationCancelledMessage);
          if (restarted) {
            loggy.warning("restart call was interrupted, but background core is healthy");
            ref.read(coreRestartSignalProvider.notifier).restart();
            return right(unit);
          }
          return _settleFailedRestart("background core did not settle after restart");
        }
        if (e.code == StatusCode.deadlineExceeded) {
          return _settleFailedRestart("connection timed out while restarting core");
        }
        final message = e.message?.trim();
        if (message != null && message.isNotEmpty) {
          return _settleFailedRestart(message);
        }
        return _settleFailedRestart("failed to restart background core");
      }

      final restarted = await _waitForRestartedBackgroundCore();
      if (!await isCurrentRestart()) return left(coreOperationCancelledMessage);
      if (!restarted) {
        return _settleFailedRestart("background core did not start after restart");
      }
      ref.read(coreRestartSignalProvider.notifier).restart();
      return right(unit);
      // await stop().run();
      // return await start(path, name, disableMemoryLimit).run();
      // }
      // if (!core.isSingleChannel()) {
      //   await startListeningStatus("bg", core.bgClient);
      //   await startListeningLogs("bg", core.bgClient);
      // }
      // return right(unit);
    });
  }

  bool _isExpectedRestartTransportShutdown(GrpcError error) {
    final message = error.message ?? "";
    return error.code == StatusCode.unavailable ||
        (error.code == StatusCode.unknown &&
            (message.contains("HTTP/2 error") || message.contains("forcefully terminated")));
  }

  Future<bool> _waitForRestartedBackgroundCore() {
    // The mode-4 gRPC shell stays reachable while Restart is still moving the
    // VPN runtime through Stopped/Starting. A Hello healthcheck therefore says
    // nothing about whether SelectOutbound can run yet; only coreInfo=Started
    // is authoritative here.
    return waitForRestartedCoreRuntime(
      readStatus: () => _refreshBackgroundCoreStatusSnapshot(reason: "restart settle", emit: true),
      timeout: _restartSettleTimeout,
      pollInterval: _restartSettlePollInterval,
    );
  }

  Future<bool> _waitForBackgroundCoreStarted() async {
    final deadline = DateTime.now().add(_startSettleTimeout);
    while (DateTime.now().isBefore(deadline)) {
      if (currentState == const CoreStatus.started()) return true;
      final snapshot = await _refreshBackgroundCoreStatusSnapshot(reason: "start settle", emit: true);
      if (snapshot == const CoreStatus.started()) return true;
      if (snapshot is CoreStopped && snapshot.alert != null) return false;
      await Future<void>.delayed(_startSettlePollInterval);
    }
    if (currentState == const CoreStatus.started()) return true;
    final snapshot = await _refreshBackgroundCoreStatusSnapshot(reason: "start settle final", emit: true);
    return snapshot == const CoreStatus.started();
  }

  Future<bool> _establishStartedBackgroundControlSession(int expectedGeneration) async {
    if (currentState is! CoreStarted || core.backgroundLifecycleGeneration != expectedGeneration) {
      return false;
    }
    if (!PlatformUtils.isAndroid) {
      _startedBackgroundGeneration = expectedGeneration;
      return true;
    }

    final status = await core.refreshBackgroundControlSession(expectedGeneration);
    if (status is! CoreStarted ||
        currentState is! CoreStarted ||
        core.backgroundLifecycleGeneration != expectedGeneration) {
      return false;
    }

    // The refresh installs a separate observation connection. Replace the old
    // stream subscriptions immediately, while the validated control connection
    // remains free for the latency-sensitive SelectOutbound call.
    if (!core.isSingleChannel()) {
      await startListeningLogs("bg", core.bgClient);
      await startListeningStatus("bg", core.bgClient);
    }
    if (currentState is! CoreStarted || core.backgroundLifecycleGeneration != expectedGeneration) {
      return false;
    }
    _startedBackgroundGeneration = expectedGeneration;
    if (!_disposed && _frontAttached) _uiObservations.resume();
    loggy.debug("background control channel ready for lifecycle generation $expectedGeneration");
    return true;
  }

  TaskEither<String, Unit> resetTunnel() {
    return TaskEither(() async {
      // only available on iOS (and macOS later)
      if (!PlatformUtils.isIOS) {
        throw UnimplementedError("reset tunnel function unavailable on platform");
      }

      // loggy.debug("resetting tunnel");
      final res = await core.resetTunnel();
      if (res) {
        return right(unit);
      }
      return left("failed to reset tunnel");
    });
  }

  // Stream<List<OutboundGroup>> watchGroups() async* {
  //   loggy.debug("watching groups");
  //   yield* core.bgClient.outboundsInfo(Empty()).map((event) => event.items);
  //   // res?.cancel();
  // }

  Stream<OutboundGroup?> watchGroup() async* {
    loggy.debug("watching group");
    yield* _uiObservations.observe(
      (isCurrent) => _watchBackgroundObservation<OutboundGroup?>(
        label: "group",
        isAttachmentCurrent: isCurrent,
        open: (client) => client.outboundsInfo(Empty()).map((event) => event.items.isEmpty ? null : event.items.first),
      ),
    );
    // //emitting first event immediately
    // yield* core.bgClient.outboundsInfo(Empty()).take(1).map((event) => event.items.isEmpty ? null : event.items.first);
    // //emitting other event after every 4 seconds(latest event)
    // yield* core.bgClient.outboundsInfo(Empty()).throttleTime(const Duration(seconds: 4), leading: false, trailing: true).map((event) => event.items.isEmpty ? null : event.items.first);
  }

  Stream<List<OutboundGroup>> watchActiveGroups() async* {
    loggy.info("watching active groups");
    yield* _uiObservations.observe(
      (isCurrent) => _watchBackgroundObservation<OutboundGroupList>(
        label: "active groups",
        isAttachmentCurrent: isCurrent,
        open: (client) => client.mainOutboundsInfo(Empty()),
      ).map((event) => latest = event.items).startWith(latest),
    );
  }

  Stream<T> _watchBackgroundObservation<T>({
    required String label,
    required Stream<T> Function(CoreClient client) open,
    required bool Function() isAttachmentCurrent,
  }) async* {
    if (!core.isInitialized()) {
      loggy.debug("core is not initialized, returning empty $label stream");
      return;
    }

    while (!_disposed && core.isInitialized() && isAttachmentCurrent()) {
      final observationClient = core.bgClient;
      Future<BackgroundObservationStreamErrorAction> classify(Object error) async {
        final generation = core.backgroundLifecycleGeneration;
        final revision = _statusRevision;
        BackgroundObservationStreamErrorAction classifyCurrent() => !isAttachmentCurrent()
            ? BackgroundObservationStreamErrorAction.finish
            : classifyBackgroundObservationStreamError(
                error: error,
                observationClientRetired: !identical(observationClient, core.bgClient),
                currentState: currentState,
                platformStatus: _latestPlatformServiceStatus,
                disposed: _disposed,
              );
        var action = classifyCurrent();
        CoreStatus? confirmedPlatform;
        if (action == BackgroundObservationStreamErrorAction.propagate &&
            error is GrpcError &&
            (error.code == StatusCode.cancelled || isExpectedLocalPostStartTransportShutdown(error))) {
          // HTTP/2 can close before Binder death publishes Starting. Use a
          // bounded snapshot/event reconciliation, without retry polling.
          final elapsed = Stopwatch()..start();
          Duration remaining() => _observationPlatformSnapshotTimeout - elapsed.elapsed;
          bool isTransition(CoreStatus status) =>
              status is CoreStarting || status is CoreStopping || status is CoreStopped;
          try {
            confirmedPlatform = await core.readPlatformServiceStatus().timeout(remaining());
            if (confirmedPlatform is CoreStarted && remaining() > Duration.zero) {
              final transition = Completer<void>();
              final subscription = core.watchServiceStatus().listen(
                (status) {
                  if (isTransition(status) && !transition.isCompleted) transition.complete();
                },
                onError: (Object error, StackTrace stackTrace) {
                  if (!transition.isCompleted) transition.completeError(error, stackTrace);
                },
                onDone: () {
                  if (!transition.isCompleted) transition.completeError(StateError('platform status stream closed'));
                },
              );
              try {
                await transition.future.timeout(remaining());
                if (remaining() > Duration.zero) {
                  // The stream can replay an older value. Confirm with the
                  // service owner before accepting it for this observation.
                  confirmedPlatform = await core.readPlatformServiceStatus().timeout(remaining());
                }
              } finally {
                await subscription.cancel();
              }
            }
          } catch (_) {
            // Unavailable/active snapshots preserve the original error.
          }
          action = classifyCurrent();
          final snapshotIsCurrent =
              identical(observationClient, core.bgClient) &&
              generation == core.backgroundLifecycleGeneration &&
              (revision == _statusRevision || currentState is! CoreStarted);
          if (action == BackgroundObservationStreamErrorAction.propagate &&
              snapshotIsCurrent &&
              (confirmedPlatform is CoreStarting ||
                  confirmedPlatform is CoreStopping ||
                  confirmedPlatform is CoreStopped)) {
            action = BackgroundObservationStreamErrorAction.finish;
          }
        }
        final retired = !identical(observationClient, core.bgClient);
        if (error is GrpcError &&
            (error.code == StatusCode.cancelled || isExpectedLocalPostStartTransportShutdown(error))) {
          // Preserve the lifecycle snapshot at the failing stream boundary.
          // Exception messages and endpoint/profile data are deliberately absent.
          loggy.info(
            '$label observation shutdown action=${action.name} code=${error.code} '
            'state=${currentState.runtimeType} platform=${_latestPlatformServiceStatus.runtimeType} '
            'confirmed_platform=${confirmedPlatform.runtimeType} retired=$retired recovery=$_nativePlatformRecoveryInProgress '
            'front=$_frontAttached generation=${core.backgroundLifecycleGeneration} '
            'started_generation=$_startedBackgroundGeneration',
          );
        }
        return action;
      }

      BackgroundObservationStreamErrorAction? errorAction;
      Object? sourceError;
      StackTrace? sourceStackTrace;
      try {
        // Capture before yield* can forward the error. Retain yield* so
        // cancellation also cancels the underlying idle RPC.
        yield* open(observationClient).transform(
          StreamTransformer<T, T>.fromHandlers(
            handleData: (event, sink) {
              if (isAttachmentCurrent()) sink.add(event);
            },
            handleError: (Object error, StackTrace stackTrace, EventSink<T> sink) {
              sourceError = error;
              sourceStackTrace = stackTrace;
              sink.close();
            },
          ),
        );
      } catch (error, stackTrace) {
        sourceError = error;
        sourceStackTrace = stackTrace;
      }
      if (sourceError != null) {
        errorAction = await classify(sourceError!);
        if (errorAction == BackgroundObservationStreamErrorAction.propagate) {
          // yield* is also a cancellation checkpoint after the native query.
          // An observer disposed during reconciliation must not receive a
          // late error (or leak that error through its cancellation future).
          yield* Stream<T>.error(sourceError!, sourceStackTrace ?? StackTrace.current);
        }
      }
      switch (errorAction) {
        case BackgroundObservationStreamErrorAction.reattach:
          loggy.debug("$label stream moved to the replacement background observation client");
          continue;
        case BackgroundObservationStreamErrorAction.finish:
          loggy.debug("$label stream closed with the background lifecycle");
          return;
        case BackgroundObservationStreamErrorAction.propagate:
          return;
        case null:
          break;
      }

      final currentLifecycleIsActive = currentState is CoreStarting || currentState is CoreStarted;
      final lifecycleIsTerminal =
          currentState is CoreStopping ||
          currentState is CoreStopped ||
          (!currentLifecycleIsActive &&
              (_latestPlatformServiceStatus is CoreStopping || _latestPlatformServiceStatus is CoreStopped));
      if (_disposed || lifecycleIsTerminal || identical(observationClient, core.bgClient)) return;
      loggy.debug("$label stream completed on a retired background observation client; reattaching");
    }
  }

  //
  // Stream<SingboxStatus> watchStatus() => _status;

  ResponseStream<SystemInfo> watchStats() {
    loggy.debug("watching stats");
    try {
      return core.bgClient.getSystemInfo(Empty());
    } catch (e) {
      loggy.error("error watching stats: $e");
      rethrow;
    }
  }

  TaskEither<String, Unit> selectOutbound(String groupTag, String outboundTag, {bool skipProbe = false}) {
    return TaskEither(() async {
      loggy.debug("selecting outbound");
      final request = SelectOutboundRequest(groupTag: groupTag, outboundTag: outboundTag, skipProbe: skipProbe);
      final expectedGeneration = _startedBackgroundGeneration;

      Future<bool> select(CoreClient client) async {
        final response = await client.selectOutbound(
          request,
          options: CallOptions(timeout: const Duration(seconds: 1)),
        );
        return response.code == ResponseCode.OK;
      }

      try {
        final res = await core.backgroundControlClient.selectOutbound(
          request,
          options: CallOptions(timeout: const Duration(seconds: 1)),
        );
        if (res.code != ResponseCode.OK) return left("${res.code} ${res.message}");

        return right(unit);
      } catch (e) {
        if (!isExpectedLocalPostStartTransportShutdown(e)) {
          loggy.error("error selecting outbound (${e.runtimeType})");
          return left(e.toString());
        }

        final code = e is GrpcError ? e.code : -1;
        loggy.warning("local background control channel closed after start (gRPC code=$code); refreshing once");
        final recovery = await recoverPostStartSelectOutboundTransport(
          error: e,
          expectedGeneration: expectedGeneration,
          currentGeneration: () => core.backgroundLifecycleGeneration,
          isStarted: () => currentState is CoreStarted,
          refresh: core.refreshBackgroundControlSession,
          replay: () => select(core.backgroundControlClient),
        );
        switch (recovery) {
          case PostStartSelectRecovery.recovered:
            if (!core.isSingleChannel()) {
              try {
                await startListeningLogs("bg", core.bgClient);
                await startListeningStatus("bg", core.bgClient);
              } catch (error) {
                loggy.warning("background observation channel reattach failed after control recovery: $error");
              }
            }
            loggy.info("selected outbound after one local control-channel refresh");
            return right(unit);
          case PostStartSelectRecovery.failed:
            if (expectedGeneration != null &&
                currentState is CoreStarted &&
                core.backgroundLifecycleGeneration == expectedGeneration) {
              loggy.error("local background control channel recovery failed");
            } else {
              loggy.info("discarding local control-channel failure from a superseded start");
            }
            return left(localCoreControlChannelFailureMessage);
          case PostStartSelectRecovery.notApplicable:
            loggy.error("error selecting outbound (${e.runtimeType})");
            return left(e.toString());
        }
      }
    });
  }

  TaskEither<String, UrlTestDelaySnapshot> probeSelectedRoute(
    String groupTag, {
    required Duration timeout,
    bool windowsRouteWatchdog = false,
  }) {
    return TaskEither(() async {
      loggy.debug("probing selected route");
      if (currentState != const CoreStatus.started()) {
        await _refreshBackgroundCoreStatusSnapshot(reason: "selected route probe");
      }
      if (currentState != const CoreStatus.started()) {
        return left("core service is not running");
      }
      try {
        final result = await core.backgroundControlClient.probeSelectedRoute(
          UrlTestRequest(groupTag: groupTag),
          options: CallOptions(
            timeout: timeout,
            metadata: windowsRouteWatchdog ? const {'marten-windows-route-watchdog': '1'} : null,
          ),
        );
        if (windowsRouteWatchdog && result.tag.isNotEmpty && !result.hasUrlTestDelay() && !result.hasUrlTestTime()) {
          return right((tag: result.tag, delay: null, testedAt: null));
        }
        if (result.tag.isEmpty || !result.hasUrlTestDelay() || !result.hasUrlTestTime()) {
          return left("selected route probe returned an incomplete result");
        }
        return right((tag: result.tag, delay: result.urlTestDelay, testedAt: result.urlTestTime.toDateTime()));
      } catch (e) {
        loggy.warning("selected route probe failed: $e");
        return left(e.toString());
      }
    });
  }

  bool _isUrlTestCurrent(_UrlTestOperation operation) =>
      !_disposed &&
      !operation.retired &&
      currentState is CoreStarted &&
      operation.generation == core.backgroundLifecycleGeneration &&
      identical(operation.client, core.backgroundControlClient);

  void _cancelUrlTests() {
    for (final operation in _urlTestOperations.toList(growable: false)) {
      operation.retire();
    }
  }

  TaskEither<String, Unit> urlTest(String tag, {Duration timeout = const Duration(seconds: 15)}) {
    return TaskEither(() async {
      loggy.debug("url test");
      if (!core.isInitialized()) return left('core service is not running');
      final operation = _UrlTestOperation(core.backgroundControlClient, core.backgroundLifecycleGeneration);
      _urlTestOperations.add(operation);
      try {
        if (currentState is! CoreStarted) await _refreshBackgroundCoreStatusSnapshot(reason: "url test");
        if (!_isUrlTestCurrent(operation)) return left(coreOperationCancelledMessage);
        final request = operation.client.urlTest(
          UrlTestRequest(groupTag: tag),
          options: CallOptions(timeout: timeout),
        );
        operation.cancelRequest = request.cancel;
        final res = await request.timeout(
          timeout,
          onTimeout: () {
            unawaited(request.cancel().catchError((Object _) {}));
            throw TimeoutException('core url test deadline');
          },
        );
        if (!_isUrlTestCurrent(operation)) return left(coreOperationCancelledMessage);
        if (res.code != ResponseCode.OK) return left("${res.code} ${res.message}");

        return right(unit);
      } catch (e) {
        if (!_isUrlTestCurrent(operation)) return left(coreOperationCancelledMessage);
        if (e is TimeoutException || e is GrpcError && e.code == StatusCode.deadlineExceeded) {
          return left('core url test timed out');
        }
        loggy.error("error in url test (${e.runtimeType})");
        rethrow;
      } finally {
        _urlTestOperations.remove(operation);
      }
    });
  }

  Future<int?> urlTestDelay(String groupTag, String outboundTag) async {
    return (await urlTestDelaySnapshot(groupTag, outboundTag))?.delay;
  }

  Future<UrlTestDelaySnapshot?> urlTestDelaySnapshot(String groupTag, String outboundTag) async {
    if (!core.isInitialized()) return null;
    try {
      final groups = await core.bgClient
          .mainOutboundsInfo(Empty())
          .first
          .timeout(_outboundInfoSnapshotTimeout, onTimeout: () => OutboundGroupList());
      for (final group in groups.items) {
        if (group.tag != groupTag) continue;
        OutboundInfo? item;
        for (final candidate in group.items) {
          if (candidate.tag == outboundTag) {
            item = candidate;
            break;
          }
        }
        final selected = group.hasSelected() && group.selected.tag == outboundTag ? group.selected : null;
        return _urlTestDelaySnapshot(outboundTag, selected, item);
      }
    } catch (e) {
      loggy.warning("failed to read url test snapshot (${e.runtimeType})");
    }
    return null;
  }

  Future<({String tag, int delay})?> selectedUrlTestDelay(String groupTag) async {
    final snapshot = await selectedUrlTestDelaySnapshot(groupTag);
    final delay = snapshot?.delay;
    if (snapshot == null || delay == null) return null;
    return (tag: snapshot.tag, delay: delay);
  }

  Future<UrlTestDelaySnapshot?> selectedUrlTestDelaySnapshot(String groupTag) async {
    if (!core.isInitialized()) return null;
    try {
      final groups = await core.bgClient
          .mainOutboundsInfo(Empty())
          .first
          .timeout(_outboundInfoSnapshotTimeout, onTimeout: () => OutboundGroupList());
      for (final group in groups.items) {
        if (group.tag != groupTag || !group.hasSelected()) continue;
        final selectedTag = group.selected.tag;
        if (selectedTag.isEmpty) return null;
        OutboundInfo? item;
        for (final candidate in group.items) {
          if (candidate.tag == selectedTag) {
            item = candidate;
            break;
          }
        }
        return _urlTestDelaySnapshot(selectedTag, group.selected, item);
      }
    } catch (e) {
      loggy.warning("failed to read selected url test snapshot (${e.runtimeType})");
    }
    return null;
  }

  List<LogMessage> logBuffer = [];
  List<LogMessage> runtimeLogBuffer = [];

  // SingboxConfigOption? latestOptions;

  Stream<List<LogMessage>> watchLogs(String path) async* {
    if (!core.isInitialized()) {
      loggy.debug("core is not initialized, returning empty log stream");
      return;
    }
    await startListeningLogs("bg", core.bgClient);
    await startListeningLogs("fg", core.fgClient);
    try {
      yield boundedCoreLogSnapshot(logBuffer);
      // The native core can emit dozens of traffic lines per second. Keep the
      // per-event signal cheap, then build a full rolling snapshot only for an
      // attached Logs page and at a bounded UI refresh rate.
      yield* logController.stream
          .throttleTime(_logUiSnapshotInterval, leading: false, trailing: true)
          .map((_) => boundedCoreLogSnapshot(logBuffer));
    } catch (e) {
      loggy.error("error watching logs: $e");
      rethrow;
    }
    // Stream<List<String>> logStream(CoreClient coreClient) {
    //   return coreClient.logListener(Empty()).asBroadcastStream().map((event) => [event.message]).onErrorResume((error, stackTrace) {
    //     loggy.debug('Error in $coreClient: $error, retrying...');
    //     final delay = (currentState == const SingboxStatus.stopped()) ? 5 : 1;
    //     return const Stream<List<String>>.empty().delay(Duration(seconds: delay)).concatWith([logStream(coreClient)]);
    //   });
    // }

    // // Create streams for both fg and bg clients with retry logic
    // final fgLogStream = logStream(core.fgClient);

    // if (core.bgClient == core.fgClient) {
    //   yield* fgLogStream;
    //   return;
    // }
    // final bgLogStream = logStream(core.bgClient);
    // yield* MergeStream([bgLogStream, fgLogStream]);
  }

  TaskEither<String, Unit> clearLogs() {
    return TaskEither(() async {
      loggy.debug("clearing logs");
      logBuffer.clear();
      runtimeLogBuffer.clear();
      _lastCoreLogRetentionSweepAt = null;
      _coreLogDeduplicator.clear();
      final file = _coreLogFile;
      if (file != null) {
        final writer = _coreLogWriter;
        if (writer != null) {
          await writer.clear();
        } else {
          await file.writeAsString('', flush: true);
        }
      }
      runtimeLogController.add(const []);
      logController.add(const []);
      // final res = await core.bgClient(Empty());
      // if (res.code != ResponseCode.OK) return left("${res.code} ${res.message}");
      return right(unit);
    });
  }

  Stream<CoreStatus> watchStatus() async* {
    statusController.add(currentState);
    if (!core.isInitialized()) {
      loggy.debug("core is not initialized, returning current status stream");
      yield* statusController.stream;
      return;
    }
    await startListeningStatus("bg", core.bgClient);
    yield* statusController.stream;
    // .endWith(const CoreStatus.stopped());
  }

  Future<CoreStatus?> _refreshBackgroundCoreStatusSnapshot({
    required String reason,
    bool emit = false,
    bool Function()? shouldApply,
  }) async {
    if (!core.isInitialized()) return null;
    try {
      final event = await core.bgClient
          .coreInfoListener(Empty(), options: CallOptions(timeout: _coreStatusSnapshotTimeout))
          .first
          .timeout(_coreStatusSnapshotTimeout);
      final status = CoreStatus.fromCoreInfo(event);
      if (shouldApply != null && !shouldApply()) {
        loggy.debug("discarding stale background core status snapshot during $reason");
        return status;
      }
      _setCurrentState(status, emit: emit);
      return status;
    } catch (e) {
      loggy.debug("background core status snapshot unavailable during $reason: $e");
      return null;
    }
  }

  Future<void> startListeningStatus(String key, CoreClient cc) async {
    await listenSingle<CoreStatus>(
      "${key}StatusListener",
      () => cc
          .coreInfoListener(Empty(), options: grpcOptions)
          .doOnCancel(() {
            loggy.debug("status listener canceled");
            _markStoppedIfBackgroundInactive("status listener canceled");
          })
          .doOnData((event) {
            loggy.debug("status", event);
          })
          .doOnDone(() {
            loggy.debug("status listener done");
            _markStoppedIfBackgroundInactive("status listener done");
          })
          .map((event) {
            _setCurrentState(
              coreStatusAfterRuntimeEvent(
                CoreStatus.fromCoreInfo(event),
                nativeRecoveryInProgress: _nativePlatformRecoveryInProgress,
              ),
            );
            return currentState;
          }),
      // .endWith(const CoreStatus.stopped())
      logErrors: false,
      onError: (error) {
        if (_isExpectedStreamShutdown(error)) {
          loggy.debug("status listener closed: $error");
          _markStoppedIfBackgroundInactive("status listener closed");
          return;
        }
        loggy.error("Stream error in ${key}StatusListener: $error");

        // currentState = const CoreStatus.stopped();
        // statusController.add(currentState);

        // startListeningStatus(key, cc);
      },
    );
  }

  Future<void> startListeningPlatformStatus() async {
    await listenSingle<CoreStatus>(
      "platformServiceStatusListener",
      () => core.watchServiceStatus().map((event) {
        _applyPlatformServiceStatus(event);
        return event;
      }),
      logErrors: false,
    );
  }

  void _applyPlatformServiceStatus(CoreStatus event) {
    final eventRevision = ++_statusRevision;
    _latestPlatformServiceStatus = event;
    if (event is! CoreStarted) _cancelUrlTests();
    if (event case CoreStopped(alert: final alert?)) {
      loggy.info("Android service stopped with ${alert.name}; clearing user-started session intent");
      unawaited(ref.read(Preferences.startedByUser.notifier).update(false));
    }
    if (startsNativePlatformRecovery(currentState, event)) {
      _nativePlatformRecoveryInProgress = true;
      _startNativeRecoveryLogBridge();
      loggy.info("Android native core recovery started; keeping Flutter status in connecting");
    }

    if (event is CoreStopping || event is CoreStopped) {
      if (_nativePlatformRecoveryInProgress) {
        loggy.info("Android native recovery ended in a terminal platform transition");
      }
      _nativePlatformRecoveryInProgress = false;
      _stopNativeRecoveryLogBridge();
    }
    final recoveryInProgress = _nativePlatformRecoveryInProgress;
    final next = coreStatusAfterPlatformEvent(currentState, event, nativeRecoveryInProgress: recoveryInProgress);
    if (!recoveryInProgress && next is CoreStarted && currentState is! CoreStarted) {
      loggy.info(
        Platform.isAndroid
            ? "Android route-verified Started replayed to late Flutter engine"
            : "Native route-verified Started replayed to late Flutter engine",
      );
    }
    if (shouldInitializeCoreForPlatformEvent(event, coreInitialized: core.isInitialized())) {
      _initializeCoreForPlatformStart();
    }
    final recoveryCompleted = recoveryInProgress && event is CoreStarted;
    if (recoveryCompleted) {
      _nativePlatformRecoveryInProgress = false;
      _stopNativeRecoveryLogBridge();
      unawaited(_reattachAfterNativePlatformRecovery(eventRevision));
    }
    if (currentState == next) return;
    currentState = next;
    if (next is! CoreStarted) _startedBackgroundGeneration = null;
    statusController.add(currentState);
  }

  void _initializeCoreForPlatformStart() {
    if (_platformTriggeredInitFuture != null || core.isInitialized()) return;
    final future = init();
    _platformTriggeredInitFuture = future;
    unawaited(
      future.whenComplete(() {
        if (identical(_platformTriggeredInitFuture, future)) {
          _platformTriggeredInitFuture = null;
        }
      }),
    );
  }

  void _startNativeRecoveryLogBridge() {
    _stopNativeRecoveryLogBridge();
    if (_disposed || !_frontAttached || !_nativePlatformRecoveryInProgress) return;
    final generation = ++_nativeRecoveryLogBridgeGeneration;
    final stopSignal = Completer<void>();
    _nativeRecoveryLogBridgeStopSignal = stopSignal;
    unawaited(_maintainNativeRecoveryLogBridge(generation, stopSignal));
  }

  void _stopNativeRecoveryLogBridge() {
    _nativeRecoveryLogBridgeGeneration++;
    final stopSignal = _nativeRecoveryLogBridgeStopSignal;
    _nativeRecoveryLogBridgeStopSignal = null;
    if (stopSignal != null && !stopSignal.isCompleted) stopSignal.complete();
    _nativeRecoveryLogBridgeRetryTimer?.cancel();
    _nativeRecoveryLogBridgeRetryTimer = null;
    final retryWaiter = _nativeRecoveryLogBridgeRetryWaiter;
    _nativeRecoveryLogBridgeRetryWaiter = null;
    if (retryWaiter != null && !retryWaiter.isCompleted) retryWaiter.complete();
  }

  Future<void> _maintainNativeRecoveryLogBridge(int generation, Completer<void> stopSignal) async {
    var attachmentLogged = false;
    var consecutiveFailures = 0;
    final logListenerKey = coreLogListenerKey(isAndroid: PlatformUtils.isAndroid, role: "bg");
    try {
      while (_ownsNativeRecoveryLogBridge(generation)) {
        // Mobile.setup replaces the background gRPC server before Android can
        // verify the new route. Waiting for route-verified Started to reattach
        // is a deadlock when that route itself needs CAPTCHA. Preserve an exact
        // live listener and suspend on its registry-removal event; never wake on
        // a fixed polling interval.
        if (subscriptions[logListenerKey] != null) {
          await _subscriptionRegistry.waitUntilRemoved(logListenerKey, cancelSignal: stopSignal.future);
          if (!_ownsNativeRecoveryLogBridge(generation)) return;
          await _waitForNativeRecoveryLogBridgeRetry(nativeRecoveryLogBridgeRetryDelay(consecutiveFailures++));
          continue;
        }

        try {
          await startListeningLogs("bg", core.bgClient);
          if (!attachmentLogged && _ownsNativeRecoveryLogBridge(generation) && subscriptions[logListenerKey] != null) {
            attachmentLogged = true;
            loggy.info("Android native recovery attached CAPTCHA log bridge");
          }
        } catch (error) {
          if (_ownsNativeRecoveryLogBridge(generation)) {
            loggy.debug("Android native recovery CAPTCHA log bridge not ready: $error");
          }
        }

        if (subscriptions[logListenerKey] == null && _ownsNativeRecoveryLogBridge(generation)) {
          await _waitForNativeRecoveryLogBridgeRetry(nativeRecoveryLogBridgeRetryDelay(consecutiveFailures++));
        }
      }
    } finally {
      if (identical(_nativeRecoveryLogBridgeStopSignal, stopSignal)) {
        _nativeRecoveryLogBridgeStopSignal = null;
      }
      if (!stopSignal.isCompleted) stopSignal.complete();
    }
  }

  bool _ownsNativeRecoveryLogBridge(int generation) =>
      !_disposed &&
      _frontAttached &&
      _nativePlatformRecoveryInProgress &&
      generation == _nativeRecoveryLogBridgeGeneration;

  Future<void> _waitForNativeRecoveryLogBridgeRetry(Duration delay) {
    final waiter = Completer<void>();
    final timer = Timer(delay, () {
      if (identical(_nativeRecoveryLogBridgeRetryWaiter, waiter)) {
        _nativeRecoveryLogBridgeRetryWaiter = null;
        _nativeRecoveryLogBridgeRetryTimer = null;
      }
      if (!waiter.isCompleted) waiter.complete();
    });
    _nativeRecoveryLogBridgeRetryTimer = timer;
    _nativeRecoveryLogBridgeRetryWaiter = waiter;
    return waiter.future;
  }

  Future<void> _reattachAfterNativePlatformRecovery(int recoveryRevision) async {
    try {
      if (PlatformUtils.isAndroid && !_frontAttached) return;
      final expectedGeneration = core.backgroundLifecycleGeneration;
      final status = await core.refreshBackgroundControlSession(expectedGeneration);
      if (status is! CoreStarted ||
          !shouldApplyNativeRecoverySnapshot(
            requestRevision: recoveryRevision,
            currentRevision: _statusRevision,
            currentStatus: currentState,
          ) ||
          core.backgroundLifecycleGeneration != expectedGeneration) {
        loggy.warning("discarding stale or unconfirmed Android control-channel recovery");
        return;
      }
      _startedBackgroundGeneration = expectedGeneration;
      await startListeningLogs("bg", core.bgClient);
      await startListeningStatus("bg", core.bgClient);
      await _refreshBackgroundCoreStatusSnapshot(
        reason: "native platform recovery",
        emit: true,
        shouldApply: () => shouldApplyNativeRecoverySnapshot(
          requestRevision: recoveryRevision,
          currentRevision: _statusRevision,
          currentStatus: currentState,
        ),
      );
      loggy.info("Android native core recovery reattached to gRPC streams");
    } catch (error) {
      loggy.warning("failed to reattach after Android native core recovery: $error");
    }
  }

  void _markStoppedIfBackgroundInactive(String reason) {
    final requestRevision = _statusRevision;
    unawaited(
      Future(() async {
        if (_nativePlatformRecoveryInProgress) return;
        if (!core.isInitialized()) return;
        final backgroundActive = await core.isActiveBg();
        if (!shouldApplyBackgroundInactiveResult(
          requestRevision: requestRevision,
          currentRevision: _statusRevision,
          nativeRecoveryInProgress: _nativePlatformRecoveryInProgress,
          backgroundActive: backgroundActive,
        )) {
          return;
        }
        if (currentState == const CoreStatus.stopped()) return;
        loggy.debug("$reason and background core is inactive; marking stopped");
        _setCurrentState(const CoreStatus.stopped());
      }),
    );
  }

  Future<void> startListeningLogs(String key, CoreClient cc) async {
    if (_disposed || (PlatformUtils.isAndroid && !_frontAttached)) return;
    final listenKey = coreLogListenerKey(isAndroid: PlatformUtils.isAndroid, role: key);
    final listenerGeneration = PlatformUtils.isAndroid && key == "bg" ? core.backgroundLifecycleGeneration : null;
    if (PlatformUtils.isAndroid && key == "fg" && subscriptions[listenKey] != null) {
      // Android foreground/background gRPC servers expose the same process-wide
      // Go log hub. Once the service-owned background stream exists, a second
      // foreground observer only duplicates delivery and survives engine churn.
      return;
    }
    // await stopListenSingle(listenKey);
    await listenSingle<LogMessage>(listenKey, () {
      return cc.logListener(Empty(), options: grpcOptions).map((event) {
        if (!acceptsBackgroundLogGeneration(
          isAndroid: PlatformUtils.isAndroid,
          listenerGeneration: listenerGeneration,
          currentGeneration: core.backgroundLifecycleGeneration,
        )) {
          return event;
        }
        // CAPTCHA markers are control-plane messages. The native core may
        // intentionally replay an unresolved request when a gRPC listener
        // reconnects, so an old fingerprint must never suppress it here.
        final isCaptchaControlEvent = event.message.contains('MARTEN_TURNCOAT_CAPTCHA');
        if (!isCaptchaControlEvent && !_coreLogDeduplicator.shouldAccept(event)) return event;
        // Handle incoming event
        runtimeLogBuffer.add(event);
        final safeEvent = LogMessage(
          level: event.level,
          type: event.type,
          message: SensitiveDataRedactor.redact(event.message),
          time: event.hasTime() ? event.time : null,
        );
        logBuffer.add(safeEvent);
        _maintainLogBuffers();
        _persistCoreLog(safeEvent);
        // Runtime consumers need every accepted event, not a fresh copy of the
        // complete rolling buffer. Publishing a singleton batch keeps CAPTCHA
        // and liveness detection lossless while making this hot path O(1).
        runtimeLogController.add(List<LogMessage>.unmodifiable([event]));
        logController.add(List<LogMessage>.unmodifiable([safeEvent]));
        final diagnosticLevel = getLogLevel(event.level);
        if (shouldForwardCoreLogToDiagnosticPrinters(diagnosticLevel, debugBuild: kDebugMode)) {
          for (final line in safeEvent.message.split('\n')) {
            LoggerController.instance.onCoreLog(loggyl.LogRecord(diagnosticLevel, line, 'MartenCoreService'));
          }
        }
        return event;
      });
    });
  }

  Future<void> stopListenSingle(String key) async {
    await _subscriptionRegistry.stop(key);
  }

  Future<void> stopListeningLogs(String role) async {
    await stopListenSingle(coreLogListenerKey(isAndroid: PlatformUtils.isAndroid, role: role));
  }

  void _maintainLogBuffers() {
    final now = DateTime.now();
    if (shouldSweepCoreLogRetention(lastSweepAt: _lastCoreLogRetentionSweepAt, now: now)) {
      runtimeLogBuffer = LogFileRetention.retainItems<LogMessage>(
        runtimeLogBuffer,
        timestampOf: (message) => message.hasTime() ? message.time.toDateTime().toLocal() : null,
        levelOf: (message) => message.level.name,
        now: now,
      );
      logBuffer = LogFileRetention.retainItems<LogMessage>(
        logBuffer,
        timestampOf: (message) => message.hasTime() ? message.time.toDateTime().toLocal() : null,
        levelOf: (message) => message.level.name,
        now: now,
      );
      _lastCoreLogRetentionSweepAt = now;
    }

    // Allow a small amount of slack so a busy tunnel does not allocate and
    // copy a 1000-entry list for every new log line. Crossing the hard bound
    // collapses the buffer back to the public 1000-entry window in one pass.
    const hardLimit = _coreLogBufferLimit + _coreLogBufferSlack;
    if (runtimeLogBuffer.length > hardLimit) {
      runtimeLogBuffer = runtimeLogBuffer.sublist(runtimeLogBuffer.length - _coreLogBufferLimit);
    }
    if (logBuffer.length > hardLimit) {
      logBuffer = logBuffer.sublist(logBuffer.length - _coreLogBufferLimit);
    }
  }

  void _persistCoreLog(LogMessage event) {
    final writer = _coreLogWriter;
    if (writer == null) return;
    final time = event.hasTime() ? event.time.toDateTime().toLocal() : DateTime.now();
    final entry =
        '${LogFileRetention.formatTimestamp(time)} - [${event.level.name}] ${event.type.name}: ${event.message}\n';
    writer.add(entry, timestamp: time);
  }

  Future<StreamSubscription<T>?> listenSingle<T>(
    String key,
    Stream<T> Function() stream, {
    Function(dynamic error)? onError,
    bool logErrors = true,
  }) {
    if (_disposed) return Future<StreamSubscription<T>?>.value();
    return _subscriptionRegistry.listen<T>(
      key,
      stream,
      onData: (event) {
        // loggy.debug(event);
      },
      onError: (dynamic error) {
        if (_isExpectedStreamShutdown(error)) {
          loggy.debug("Stream $key closed: $error");
        } else if (logErrors) {
          loggy.log(loggyl.LogLevel.error, 'Stream error: $error');
        }
        onError?.call(error);
      },
    );
  }

  bool _isExpectedStreamShutdown(Object? error) {
    if (error is! GrpcError) return false;
    if (error.code == StatusCode.unavailable) return true;
    return error.code == StatusCode.unknown && (error.message?.contains("HTTP/2 error") ?? false);
  }

  loggyl.LogLevel getLogLevel(LogLevel level) {
    return switch (level) {
      LogLevel.DEBUG => loggyl.LogLevel.debug,
      LogLevel.INFO => loggyl.LogLevel.info,
      LogLevel.WARNING => loggyl.LogLevel.warning,
      LogLevel.ERROR => loggyl.LogLevel.error,
      LogLevel.FATAL => loggyl.LogLevel.error,
      _ => loggyl.LogLevel.info, // Default case
    };
  }

  LogLevel getCoreLogLevel(config_log_level.LogLevel level) {
    return switch (level) {
      config_log_level.LogLevel.trace => LogLevel.DEBUG,
      config_log_level.LogLevel.debug => LogLevel.DEBUG,
      config_log_level.LogLevel.info => LogLevel.INFO,
      config_log_level.LogLevel.warn => LogLevel.WARNING,
      config_log_level.LogLevel.error => LogLevel.ERROR,
      config_log_level.LogLevel.fatal => LogLevel.FATAL,
      config_log_level.LogLevel.panic => LogLevel.FATAL,
    };
  }

  Future<void> closeFront() async {
    final lifecycleGeneration = ++_frontLifecycleGeneration;
    _frontAttached = false;
    _uiObservations.pause();
    _cancelUrlTests();
    _stopNativeRecoveryLogBridge();
    if (!core.isInitialized()) {
      return;
    }
    // Android exposes foreground/background core logs through one process-wide
    // key. Stop that exact subscription before any role-prefixed cleanup.
    await stopListeningLogs("bg");
    if (lifecycleGeneration != _frontLifecycleGeneration || _frontAttached) return;
    if (!core.isSingleChannel()) {
      await stopListenSingle("fg");
      // TURNcoat CAPTCHA delivery is service-owned on Android and no longer
      // needs a Flutter LogListener while the Activity is stopped.
      if (!PlatformUtils.isAndroid) {
        await stopListeningLogs("fg");
        await stopListeningLogs("bg");
        await stopListenSingle("bg");
      }
      try {
        await core.fgClient.pause(PauseRequest(mode: SetupMode.GRPC_NORMAL_INSECURE));
      } catch (_) {
        // The foreground channel may already be gone during shutdown.
      }
      try {
        await core.fgClient.pause(PauseRequest(mode: SetupMode.GRPC_NORMAL));
      } catch (_) {
        // The alternate foreground channel may already be gone too.
      }
    }
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _cancelUrlTests();
    await _uiObservations.dispose();
    _nativePlatformRecoveryInProgress = false;
    _stopNativeRecoveryLogBridge();
    await _subscriptionRegistry.stop("");
    await core.dispose();
    final writer = _coreLogWriter;
    _coreLogWriter = null;
    if (writer != null) {
      await writer.close();
    }
  }
}

UrlTestDelaySnapshot? _urlTestDelaySnapshot(String tag, OutboundInfo? selected, OutboundInfo? item) {
  final candidates = [selected, item].whereType<OutboundInfo>().toList(growable: false);
  if (candidates.isEmpty) return null;

  final measured = candidates.where((candidate) => candidate.hasUrlTestDelay() && candidate.urlTestDelay > 0);
  final latest = measured.isEmpty
      ? item ?? selected
      : measured.reduce((current, candidate) {
          final currentTime = current.hasUrlTestTime() ? current.urlTestTime.toDateTime().microsecondsSinceEpoch : -1;
          final candidateTime = candidate.hasUrlTestTime()
              ? candidate.urlTestTime.toDateTime().microsecondsSinceEpoch
              : -1;
          return candidateTime > currentTime ? candidate : current;
        });
  if (latest == null) return null;
  return (
    tag: tag,
    delay: latest.hasUrlTestDelay() ? latest.urlTestDelay : null,
    testedAt: latest.hasUrlTestTime() ? latest.urlTestTime.toDateTime() : null,
  );
}

bool isRedundantCoreStop(CoreStatus current, CoreStatus? platform) => current is CoreStopped && platform is CoreStopped;

@visibleForTesting
bool shouldAttemptGracefulGrpcStop({required bool isAndroid, bool isWindows = false, bool isMacOS = false}) =>
    !isAndroid && !isWindows && !isMacOS;

Future<bool> waitForRestartedCoreRuntime({
  required Future<CoreStatus?> Function() readStatus,
  required Duration timeout,
  required Duration pollInterval,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (true) {
    final status = await readStatus();
    if (status is CoreStarted) return true;
    if (status is CoreStopped && status.alert != null) return false;

    final remaining = deadline.difference(DateTime.now());
    if (remaining <= Duration.zero) return false;
    await Future<void>.delayed(remaining < pollInterval ? remaining : pollInterval);
  }
}

bool startsNativePlatformRecovery(CoreStatus current, CoreStatus platform) {
  return current is CoreStarted && platform is CoreStarting;
}

@visibleForTesting
bool isIncompleteCoreStopError(Object error) =>
    error is GrpcError &&
    error.code == StatusCode.unknown &&
    error.message == 'in-flight core stop did not finish within 12s';

@visibleForTesting
bool shouldUseLightweightPlatformBootstrap({required bool isAndroid, required CoreStatus? platformStatus}) =>
    isAndroid && (platformStatus is CoreStopped || platformStatus is CoreStarting || platformStatus is CoreStopping);

@visibleForTesting
bool shouldInitializeCoreForPlatformEvent(CoreStatus platformStatus, {required bool coreInitialized}) =>
    !coreInitialized && platformStatus is CoreStarted;

CoreStatus coreStatusAfterRuntimeEvent(CoreStatus runtime, {required bool nativeRecoveryInProgress}) {
  if (nativeRecoveryInProgress &&
      (runtime is CoreStarted || runtime is CoreStopping || (runtime is CoreStopped && runtime.alert == null))) {
    return const CoreStatus.starting();
  }
  return runtime;
}

CoreStatus coreStatusAfterPlatformEvent(
  CoreStatus current,
  CoreStatus platform, {
  bool nativeRecoveryInProgress = false,
}) {
  // During native recovery Android keeps the platform service in Starting;
  // runtime STOPPING/STOPPED events are filtered separately. A platform
  // Stopping/Stopped event is therefore terminal, while Started is emitted
  // only after Android's selected-route gate.
  if (nativeRecoveryInProgress && platform is CoreStarted) return const CoreStatus.started();
  // Android publishes Started only after the native runtime, Android TUN and
  // selected route have passed their readiness gate. A new Flutter engine can
  // attach after that transition, so this retained service state must promote
  // its local core snapshot and render Connected immediately. Reattaching the
  // UI does not create a new VPN generation or invalidate that proof. Do not
  // resurrect a manual stop from a delayed retained callback.
  if (platform is CoreStarted) {
    if (current is CoreStopping) return current;
    return const CoreStatus.started();
  }
  // EventChannel observes LiveData and can immediately replay the shell's
  // stale initial Stopped value while a user-triggered core start is in flight.
  // Keep alert-bearing stops: those represent real service failures.
  if ((current is CoreStarting || current is CoreStarted) && platform is CoreStopped && platform.alert == null) {
    return current;
  }
  return platform;
}
