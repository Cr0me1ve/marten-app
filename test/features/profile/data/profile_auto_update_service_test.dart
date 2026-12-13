import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:marten/core/network/strict_vpn_egress_gate.dart';
import 'package:marten/features/profile/data/profile_auto_update_service.dart';
import 'package:marten/features/profile/data/profile_data_providers.dart';
import 'package:marten/features/profile/data/profile_refresh_diagnostics.dart';
import 'package:marten/features/profile/data/profile_repository.dart';
import 'package:marten/features/profile/model/profile_entity.dart';
import 'package:marten/features/profile/model/profile_failure.dart';
import 'package:marten/features/profile/model/profile_sort_enum.dart';

final class _ServiceRef implements Ref<Object?> {
  _ServiceRef(this._container);

  final ProviderContainer _container;

  @override
  ProviderContainer get container => _container;

  @override
  bool exists(ProviderBase<Object?> provider) => _container.exists(provider);

  @override
  void invalidate(ProviderOrFamily provider) => _container.invalidate(provider);

  @override
  void invalidateSelf() => throw UnsupportedError('not used by this service test');

  @override
  KeepAliveLink keepAlive() => throw UnsupportedError('not used by this service test');

  @override
  ProviderSubscription<T> listen<T>(
    ProviderListenable<T> provider,
    void Function(T? previous, T next) listener, {
    void Function(Object error, StackTrace stackTrace)? onError,
    bool fireImmediately = false,
  }) => _container.listen(provider, listener, onError: onError, fireImmediately: fireImmediately);

  @override
  void listenSelf(
    void Function(Object? previous, Object? next) listener, {
    void Function(Object, StackTrace)? onError,
  }) => throw UnsupportedError('not used by this service test');

  @override
  void notifyListeners() => throw UnsupportedError('not used by this service test');

  @override
  void onAddListener(void Function() cb) => throw UnsupportedError('not used by this service test');

  @override
  void onCancel(void Function() cb) => throw UnsupportedError('not used by this service test');

  @override
  void onDispose(void Function() cb) => throw UnsupportedError('not used by this service test');

  @override
  void onRemoveListener(void Function() cb) => throw UnsupportedError('not used by this service test');

  @override
  void onResume(void Function() cb) => throw UnsupportedError('not used by this service test');

  @override
  T read<T>(ProviderListenable<T> provider) => _container.read(provider);

  @override
  T refresh<T>(Refreshable<T> provider) => _container.refresh(provider);

  @override
  T watch<T>(ProviderListenable<T> provider) => _container.read(provider);
}

final class _RecordingProfileRepository implements ProfileRepository {
  _RecordingProfileRepository(this.profile);

  final RemoteProfileEntity profile;
  final List<CancelToken?> updateTokens = [];
  final List<({String id, bool allowRemoteRecovery})> rawConfigRequests = [];
  final Map<bool, Either<ProfileFailure, String>> rawConfigResults = {};
  final Completer<void> refreshStarted = Completer<void>();
  Completer<Either<ProfileFailure, Unit>>? refreshGate;

  @override
  TaskEither<ProfileFailure, ProfileEntity?> getById(String id) => TaskEither.right(id == profile.id ? profile : null);

  @override
  TaskEither<ProfileFailure, String> getRawConfig(String id, {bool allowRemoteRecovery = true}) => TaskEither(() async {
    rawConfigRequests.add((id: id, allowRemoteRecovery: allowRemoteRecovery));
    return rawConfigResults[allowRemoteRecovery] ?? right('healthy local config');
  });

  @override
  TaskEither<ProfileFailure, Unit> refreshRemote(
    RemoteProfileEntity profile, {
    CancelToken? cancelToken,
    bool validate = true,
  }) {
    return TaskEither(() async {
      updateTokens.add(cancelToken);
      final gate = refreshGate;
      if (gate == null) return right(unit);
      if (!refreshStarted.isCompleted) refreshStarted.complete();
      return gate.future;
    });
  }

  @override
  Stream<Either<ProfileFailure, List<ProfileEntity>>> watchAll({
    ProfilesSort sort = ProfilesSort.lastUpdate,
    SortMode sortMode = SortMode.ascending,
  }) => Stream.value(right([profile]));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _BlockingEgressAdmission implements StrictVpnEgressAdmission {
  final entered = Completer<void>();
  final released = Completer<void>();
  final List<String> operations = [];

  @override
  Future<T> runWhenAdmitted<T>(String operation, Future<T> Function() action) async {
    operations.add(operation);
    if (!entered.isCompleted) entered.complete();
    await released.future;
    return action();
  }
}

void main() {
  const sensitiveMessage =
      'refresh failed for profile-private-42 at https://private.example/subscription?token=secret-token';
  const sensitiveUrl = 'https://private.example/subscription?token=secret-token';
  const sensitiveProfileId = 'profile-private-42';

  ProfileFailure dioFailure(DioExceptionType type, {int? statusCode}) {
    final requestOptions = RequestOptions(path: sensitiveUrl);
    return ProfileFailure.unexpected(
      DioException(
        requestOptions: requestOptions,
        type: type,
        message: sensitiveMessage,
        response: statusCode == null ? null : Response(requestOptions: requestOptions, statusCode: statusCode),
      ),
    );
  }

  void expectDiagnostic(
    ProfileFailure failure, {
    required String category,
    required String errorType,
    required String httpStatusClass,
    String caseName = 'diagnostic mapping',
  }) {
    final diagnostic = ProfileAutoUpdateService.failureDiagnostic(failure);

    expect(diagnostic, profileRefreshFailureDiagnostic(failure));
    expect(diagnostic.category, category, reason: caseName);
    expect(diagnostic.errorType, errorType, reason: caseName);
    expect(diagnostic.httpStatusClass, httpStatusClass, reason: caseName);
    expect(diagnostic.category, matches(RegExp(r'^[a-z_]+$')));
    expect(diagnostic.errorType, matches(RegExp(r'^[a-z_]+$')));
    expect(diagnostic.httpStatusClass, matches(RegExp(r'^(none|[1-5]xx|other)$')));

    final loggedValues = '${diagnostic.category}|${diagnostic.errorType}|${diagnostic.httpStatusClass}';
    expect(loggedValues, isNot(contains(sensitiveMessage)));
    expect(loggedValues, isNot(contains(sensitiveUrl)));
    expect(loggedValues, isNot(contains(sensitiveProfileId)));
  }

  group('ProfileAutoUpdateService.failureDiagnostic', () {
    test('classifies every Dio error type without exposing request details', () {
      final cases = [
        (
          name: 'connection timeout',
          failure: dioFailure(DioExceptionType.connectionTimeout),
          category: 'network_timeout',
          errorType: 'dio_timeout',
          httpStatusClass: 'none',
        ),
        (
          name: 'send timeout',
          failure: dioFailure(DioExceptionType.sendTimeout),
          category: 'network_timeout',
          errorType: 'dio_timeout',
          httpStatusClass: 'none',
        ),
        (
          name: 'receive timeout',
          failure: dioFailure(DioExceptionType.receiveTimeout),
          category: 'network_timeout',
          errorType: 'dio_timeout',
          httpStatusClass: 'none',
        ),
        (
          name: 'connection error',
          failure: dioFailure(DioExceptionType.connectionError),
          category: 'network_connection',
          errorType: 'dio_connection_error',
          httpStatusClass: 'none',
        ),
        (
          name: 'bad certificate',
          failure: dioFailure(DioExceptionType.badCertificate),
          category: 'network_tls',
          errorType: 'dio_bad_certificate',
          httpStatusClass: 'none',
        ),
        (
          name: 'bad response 4xx',
          failure: dioFailure(DioExceptionType.badResponse, statusCode: 404),
          category: 'http_client_error',
          errorType: 'dio_bad_response',
          httpStatusClass: '4xx',
        ),
        (
          name: 'bad response 5xx',
          failure: dioFailure(DioExceptionType.badResponse, statusCode: 503),
          category: 'http_server_error',
          errorType: 'dio_bad_response',
          httpStatusClass: '5xx',
        ),
        (
          name: 'bad response without status',
          failure: dioFailure(DioExceptionType.badResponse),
          category: 'http_response_error',
          errorType: 'dio_bad_response',
          httpStatusClass: 'none',
        ),
        (
          name: 'cancel',
          failure: dioFailure(DioExceptionType.cancel),
          category: 'cancelled',
          errorType: 'dio_cancel',
          httpStatusClass: 'none',
        ),
        (
          name: 'unknown',
          failure: dioFailure(DioExceptionType.unknown),
          category: 'network_unknown',
          errorType: 'dio_unknown',
          httpStatusClass: 'none',
        ),
      ];

      for (final testCase in cases) {
        expectDiagnostic(
          testCase.failure,
          category: testCase.category,
          errorType: testCase.errorType,
          httpStatusClass: testCase.httpStatusClass,
          caseName: testCase.name,
        );
      }
    });

    test('classifies non-Dio errors without exposing their messages', () {
      final cases = [
        (
          name: 'socket exception',
          failure: const ProfileFailure.unexpected(SocketException(sensitiveMessage)),
          category: 'network_connection',
          errorType: 'network_exception',
          httpStatusClass: 'none',
        ),
        (
          name: 'HTTP exception',
          failure: const ProfileFailure.unexpected(HttpException(sensitiveMessage)),
          category: 'network_connection',
          errorType: 'network_exception',
          httpStatusClass: 'none',
        ),
        (
          name: 'TLS handshake exception',
          failure: const ProfileFailure.unexpected(HandshakeException(sensitiveMessage)),
          category: 'network_tls',
          errorType: 'handshake_exception',
          httpStatusClass: 'none',
        ),
        (
          name: 'file system exception',
          failure: const ProfileFailure.unexpected(FileSystemException(sensitiveMessage, sensitiveUrl)),
          category: 'storage',
          errorType: 'file_system_exception',
          httpStatusClass: 'none',
        ),
        (
          name: 'format exception',
          failure: const ProfileFailure.unexpected(FormatException(sensitiveMessage)),
          category: 'validation',
          errorType: 'format_exception',
          httpStatusClass: 'none',
        ),
        (
          name: 'unclassified error',
          failure: ProfileFailure.unexpected(StateError(sensitiveMessage)),
          category: 'unexpected',
          errorType: 'unclassified',
          httpStatusClass: 'none',
        ),
        (
          name: 'missing error',
          failure: const ProfileFailure.unexpected(),
          category: 'unexpected',
          errorType: 'missing_error',
          httpStatusClass: 'none',
        ),
      ];

      for (final testCase in cases) {
        expectDiagnostic(
          testCase.failure,
          category: testCase.category,
          errorType: testCase.errorType,
          httpStatusClass: testCase.httpStatusClass,
          caseName: testCase.name,
        );
      }
    });

    test('classifies a strict-egress rejection as a privacy-safe deferred refresh', () {
      const operation = 'profile subscription refresh https://private.example/subscription?token=secret-token';
      final diagnostic = ProfileAutoUpdateService.failureDiagnostic(
        const ProfileFailure.unexpected(StrictVpnEgressSealedException(operation)),
      );

      expect(diagnostic.category, 'vpn_transition');
      expect(diagnostic.errorType, 'strict_vpn_egress_sealed');
      expect(diagnostic.httpStatusClass, 'none');
      final loggedValues = '${diagnostic.category}|${diagnostic.errorType}|${diagnostic.httpStatusClass}';
      expect(loggedValues, isNot(contains(operation)));
      expect(loggedValues, isNot(contains('private.example')));
      expect(loggedValues, isNot(contains('secret-token')));
    });

    test('classifies every explicit profile failure variant', () {
      final cases = [
        (
          name: 'not found',
          failure: const ProfileFailure.notFound(),
          category: 'profile_not_found',
          errorType: 'profile_not_found',
          httpStatusClass: 'none',
        ),
        (
          name: 'invalid URL',
          failure: const ProfileFailure.invalidUrl(sensitiveMessage),
          category: 'validation',
          errorType: 'invalid_url',
          httpStatusClass: 'none',
        ),
        (
          name: 'invalid config',
          failure: const ProfileFailure.invalidConfig(sensitiveMessage),
          category: 'validation',
          errorType: 'invalid_config',
          httpStatusClass: 'none',
        ),
        (
          name: 'user cancellation',
          failure: const ProfileFailure.cancelByUser(sensitiveMessage),
          category: 'cancelled',
          errorType: 'cancelled_by_user',
          httpStatusClass: 'none',
        ),
        (
          name: 'device mismatch',
          failure: const ProfileFailure.deviceMismatch(sensitiveMessage),
          category: 'authorization',
          errorType: 'device_mismatch',
          httpStatusClass: '4xx',
        ),
        (
          name: 'device limit',
          failure: const ProfileFailure.deviceLimit(),
          category: 'authorization',
          errorType: 'device_limit',
          httpStatusClass: '4xx',
        ),
      ];

      for (final testCase in cases) {
        expectDiagnostic(
          testCase.failure,
          category: testCase.category,
          errorType: testCase.errorType,
          httpStatusClass: testCase.httpStatusClass,
          caseName: testCase.name,
        );
      }
    });
  });

  group('ProfileAutoUpdateService update lifecycle', () {
    RemoteProfileEntity profile({DateTime? lastUpdate, UserOverride? userOverride}) => RemoteProfileEntity(
      id: 'remote-profile',
      active: true,
      name: 'Remote profile',
      url: 'https://example.test/subscription',
      lastUpdate: lastUpdate ?? DateTime.utc(2026),
      userOverride: userOverride,
    );

    void overrideMacOSPlatform() {
      final previousPlatform = debugDefaultTargetPlatformOverride;
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = previousPlatform);
    }

    Future<({ProfileAutoUpdateService service, _RecordingProfileRepository repository, ProviderContainer container})>
    newService({RemoteProfileEntity? remoteProfile}) async {
      final repository = _RecordingProfileRepository(remoteProfile ?? profile());
      final container = ProviderContainer(
        overrides: [profileRepositoryProvider.overrideWith((_) => Future.value(repository))],
      );
      addTearDown(container.dispose);
      return (service: ProfileAutoUpdateService(_ServiceRef(container)), repository: repository, container: container);
    }

    Future<({ProfileAutoUpdateService service, _RecordingProfileRepository repository, ProviderContainer container})>
    newServiceWithAdmission(StrictVpnEgressAdmission admission, {RemoteProfileEntity? remoteProfile}) async {
      final repository = _RecordingProfileRepository(remoteProfile ?? profile());
      final container = ProviderContainer(
        overrides: [profileRepositoryProvider.overrideWith((_) => Future.value(repository))],
      );
      addTearDown(container.dispose);
      return (
        service: ProfileAutoUpdateService(_ServiceRef(container), egressAdmission: admission),
        repository: repository,
        container: container,
      );
    }

    test('forwards a live background cancellation token to the profile download', () async {
      final context = await newService();
      final cancelToken = CancelToken();

      final results = await context.service.updateProfiles(force: true, cancelToken: cancelToken);

      expect(results.single.outcome, ProfileAutoUpdateOutcome.updated);
      expect(context.repository.updateTokens, [same(cancelToken)]);
    });

    test('does not start another profile refresh after the background task is cancelled', () async {
      final context = await newService();
      final cancelToken = CancelToken()..cancel('workmanager stopped the task');

      final results = await context.service.updateProfiles(force: true, cancelToken: cancelToken);

      expect(results, isEmpty);
      expect(context.repository.updateTokens, isEmpty);
    });

    test('passively waits for VPN admission and coalesces repeated profile requests', () async {
      final admission = _BlockingEgressAdmission();
      addTearDown(() {
        if (!admission.released.isCompleted) admission.released.complete();
      });
      final context = await newServiceWithAdmission(admission);

      final first = context.service.updateProfile('remote-profile', force: true);
      await admission.entered.future;
      final second = context.service.updateProfile('remote-profile', force: true);

      expect(identical(first, second), isTrue, reason: 'covered requests receive the in-flight refresh future');

      expect(
        context.repository.updateTokens,
        isEmpty,
        reason: 'no subscription request may begin while admission is sealed',
      );
      expect(admission.operations, [
        'subscription refresh',
      ], reason: 'the coalesced work has one passive admission wait');

      admission.released.complete();
      final results = await Future.wait([first, second]);

      expect(results.map((result) => result?.outcome), everyElement(ProfileAutoUpdateOutcome.updated));
      expect(
        context.repository.updateTokens,
        hasLength(1),
        reason: 'release runs exactly one repository upsert for the profile',
      );
    });

    test('a failed refresh releases its coalescing slot so a later request can retry', () async {
      final context = await newService();
      final gate = context.repository.refreshGate = Completer<Either<ProfileFailure, Unit>>();

      final first = context.service.updateProfile('remote-profile', force: true);
      await context.repository.refreshStarted.future.timeout(const Duration(seconds: 5));
      final overlapping = context.service.updateProfile('remote-profile', force: true);
      expect(identical(first, overlapping), isTrue);
      expect(context.repository.updateTokens, hasLength(1));

      gate.complete(left(const ProfileFailure.invalidConfig('temporary response rejected')));
      final results = await Future.wait([first, overlapping]);
      expect(results.map((result) => result?.outcome), everyElement(ProfileAutoUpdateOutcome.failed));
      expect(context.repository.updateTokens, hasLength(1));

      context.repository.refreshGate = null;
      final retry = await context.service.updateProfile('remote-profile', force: true);

      expect(retry?.outcome, ProfileAutoUpdateOutcome.updated);
      expect(context.repository.updateTokens, hasLength(2));
    });

    test('skips a not-due macOS update when the local cached config is healthy', () async {
      overrideMacOSPlatform();
      final now = DateTime.utc(2026, 1, 1);
      final context = await newService(remoteProfile: profile(lastUpdate: now));

      final result = await context.service.updateProfile('remote-profile', now: now);

      expect(result?.outcome, ProfileAutoUpdateOutcome.skipped);
      expect(context.repository.rawConfigRequests, [(id: 'remote-profile', allowRemoteRecovery: false)]);
      expect(context.repository.updateTokens, isEmpty);
    });

    test('repairs a damaged not-due macOS cache only after strict egress admission', () async {
      overrideMacOSPlatform();
      final now = DateTime.utc(2026, 1, 1);
      final admission = _BlockingEgressAdmission();
      addTearDown(() {
        if (!admission.released.isCompleted) admission.released.complete();
      });
      final context = await newServiceWithAdmission(admission, remoteProfile: profile(lastUpdate: now));
      const damagedCache = ProfileFailure.invalidConfig('cached config is damaged');
      context.repository.rawConfigResults[false] = left(damagedCache);
      context.repository.rawConfigResults[true] = right('recovered config');

      final pending = context.service.updateProfile('remote-profile', now: now);
      await admission.entered.future.timeout(const Duration(seconds: 5));

      expect(context.repository.rawConfigRequests, [(id: 'remote-profile', allowRemoteRecovery: false)]);
      expect(context.repository.updateTokens, isEmpty);
      expect(admission.operations, ['subscription refresh']);

      admission.released.complete();
      final result = await pending;

      expect(result?.outcome, ProfileAutoUpdateOutcome.updated);
      expect(context.repository.rawConfigRequests, [
        (id: 'remote-profile', allowRemoteRecovery: false),
        (id: 'remote-profile', allowRemoteRecovery: true),
      ]);
      expect(context.repository.updateTokens, isEmpty);
    });

    test('maps a macOS cache recovery failure to a failed update result', () async {
      overrideMacOSPlatform();
      final now = DateTime.utc(2026, 1, 1);
      final admission = _BlockingEgressAdmission();
      addTearDown(() {
        if (!admission.released.isCompleted) admission.released.complete();
      });
      final context = await newServiceWithAdmission(admission, remoteProfile: profile(lastUpdate: now));
      const damagedCache = ProfileFailure.invalidConfig('cached config is damaged');
      const recoveryFailure = ProfileFailure.notFound();
      context.repository.rawConfigResults[false] = left(damagedCache);
      context.repository.rawConfigResults[true] = left(recoveryFailure);

      final pending = context.service.updateProfile('remote-profile', now: now);
      await admission.entered.future.timeout(const Duration(seconds: 5));
      admission.released.complete();
      final result = await pending;

      expect(result?.outcome, ProfileAutoUpdateOutcome.failed);
      expect(result?.failure, same(recoveryFailure));
      expect(context.repository.rawConfigRequests, [
        (id: 'remote-profile', allowRemoteRecovery: false),
        (id: 'remote-profile', allowRemoteRecovery: true),
      ]);
    });

    test('still repairs a damaged cache when periodic updates are disabled for the profile', () async {
      overrideMacOSPlatform();
      final now = DateTime.utc(2026, 1, 1);
      final admission = _BlockingEgressAdmission();
      addTearDown(() {
        if (!admission.released.isCompleted) admission.released.complete();
      });
      final context = await newServiceWithAdmission(
        admission,
        remoteProfile: profile(lastUpdate: now, userOverride: const UserOverride(isAutoUpdateDisable: true)),
      );
      context.repository.rawConfigResults[false] = left(const ProfileFailure.invalidConfig('cached config is damaged'));
      context.repository.rawConfigResults[true] = right('recovered config');

      final pending = context.service.updateProfile('remote-profile', now: now);
      await admission.entered.future.timeout(const Duration(seconds: 5));
      admission.released.complete();
      final result = await pending;

      expect(result?.outcome, ProfileAutoUpdateOutcome.updated);
      expect(context.repository.rawConfigRequests, [
        (id: 'remote-profile', allowRemoteRecovery: false),
        (id: 'remote-profile', allowRemoteRecovery: true),
      ]);
    });

    test('skips the network for an opt-out profile with a healthy macOS cache', () async {
      overrideMacOSPlatform();
      final now = DateTime.utc(2026, 1, 1);
      final context = await newService(
        remoteProfile: profile(lastUpdate: now, userOverride: const UserOverride(isAutoUpdateDisable: true)),
      );

      final result = await context.service.updateProfile('remote-profile', now: now);

      expect(result?.outcome, ProfileAutoUpdateOutcome.skipped);
      expect(context.repository.rawConfigRequests, [(id: 'remote-profile', allowRemoteRecovery: false)]);
      expect(context.repository.updateTokens, isEmpty);
    });
  });
}
