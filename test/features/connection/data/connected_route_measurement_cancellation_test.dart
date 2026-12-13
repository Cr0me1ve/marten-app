import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:marten/core/device/device_identity.dart';
import 'package:marten/features/connection/data/connection_data_providers.dart';
import 'package:marten/features/connection/data/connection_repository.dart';
import 'package:marten/features/connection/data/native_resume_config_synchronizer.dart';
import 'package:marten/features/profile/data/profile_path_resolver.dart';
import 'package:marten/features/settings/data/config_option_repository.dart';
import 'package:marten/martencore/core_interface/core_interface.dart';
import 'package:marten/martencore/marten_core_service.dart';
import 'package:marten/martencore/marten_core_service_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _ProbeCoreService extends MartenCoreService {
  _ProbeCoreService(super.ref, {required this.readSnapshot, required this.urlTestResult})
    : super(core: CoreInterface());

  final Future<UrlTestDelaySnapshot?> Function() readSnapshot;
  final Either<String, Unit> urlTestResult;
  final snapshotEntered = Completer<void>();
  int urlTestCalls = 0;

  @override
  Future<UrlTestDelaySnapshot?> selectedUrlTestDelaySnapshot(String groupTag) {
    if (!snapshotEntered.isCompleted) snapshotEntered.complete();
    return readSnapshot();
  }

  @override
  TaskEither<String, Unit> urlTest(String tag, {Duration timeout = const Duration(seconds: 15)}) {
    urlTestCalls++;
    return TaskEither(() => Future.value(urlTestResult));
  }
}

class _NoopNativeResumePublisher implements NativeResumeConfigPublisher {
  @override
  Future<bool> clear() async => true;

  @override
  Future<bool> store({required String path, required String name}) async => true;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late SharedPreferences preferences;
  late ProviderContainer container;
  late _ProbeCoreService service;

  Future<ConnectionRepository> createRepository({
    required Future<UrlTestDelaySnapshot?> Function() readSnapshot,
    required Either<String, Unit> urlTestResult,
  }) async {
    SharedPreferences.setMockInitialValues({});
    preferences = await SharedPreferences.getInstance();
    final resolver = ProfilePathResolver(Directory.systemTemp);
    final synchronizer = NativeResumeConfigSynchronizer(
      profilePathResolver: resolver,
      deviceIdentity: Future.value(const DeviceIdentity(deviceId: 'test-device', clientSecret: 'test-secret')),
      publisher: _NoopNativeResumePublisher(),
      resolveSelectedTag: (_, _) => null,
      isAndroid: false,
    );
    container = ProviderContainer(
      overrides: [
        martenCoreServiceProvider.overrideWith((ref) {
          return service = _ProbeCoreService(ref, readSnapshot: readSnapshot, urlTestResult: urlTestResult);
        }),
        connectionRepositoryProvider.overrideWith((ref) {
          final tempDir = Directory.systemTemp;
          final pathResolver = ProfilePathResolver(tempDir);
          return ConnectionRepositoryImpl(
            ref: ref,
            directories: (baseDir: tempDir, workingDir: tempDir, tempDir: tempDir),
            singbox: ref.watch(martenCoreServiceProvider),
            configOptionRepository: ConfigOptionRepository(
              preferences: preferences,
              getConfigOptions: () =>
                  throw UnimplementedError('connected-route measurement does not read config options'),
            ),
            profilePathResolver: pathResolver,
            readDeviceIdentity: () async => const DeviceIdentity(deviceId: 'test-device', clientSecret: 'test-secret'),
            nativeResumeConfigSynchronizer: synchronizer,
          );
        }),
      ],
    );
    return container.read(connectionRepositoryProvider);
  }

  tearDown(() => container.dispose());

  test('connected measurement preserves URLTest cancellation as a cancellation failure', () async {
    final repository = await createRepository(
      readSnapshot: () async => null,
      urlTestResult: left(coreOperationCancelledMessage),
    );

    final result = await repository.measureConnectedRouteDelay().run();
    final failure = result.match((failure) => failure, (_) => fail('a cancelled measurement must not report a delay'));

    expect(failure.isCancellation, isTrue);
    expect(service.urlTestCalls, 1);
  });

  test('detaching during the initial snapshot prevents the URLTest RPC and discards late data', () async {
    final delayedSnapshot = Completer<UrlTestDelaySnapshot?>();
    final repository = await createRepository(readSnapshot: () => delayedSnapshot.future, urlTestResult: right(unit));

    final operation = repository.measureConnectedRouteDelay().run();
    await service.snapshotEntered.future.timeout(const Duration(seconds: 2));
    await service.closeFront();
    delayedSnapshot.complete((tag: 'Selected', delay: 7, testedAt: DateTime.utc(2026)));

    final result = await operation.timeout(const Duration(seconds: 2));
    final failure = result.match(
      (failure) => failure,
      (_) => fail('a retired front lifecycle must not return latency'),
    );

    expect(failure.isCancellation, isTrue);
    expect(service.urlTestCalls, 0, reason: 'the baseline snapshot completed after detach');
  });
}
