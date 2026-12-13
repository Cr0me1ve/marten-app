import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:marten/features/app_update/data/play_in_app_update_api.dart';
import 'package:marten/features/app_update/notifier/play_in_app_update_notifier.dart';

void main() {
  group('PlayInAppUpdateNotifier launch check', () {
    test('an unavailable update leaves both install paths unused', () async {
      final api = _FakePlayInAppUpdateApi(info: _info());
      final notifier = PlayInAppUpdateNotifier(api);
      addTearDown(notifier.dispose);

      await notifier.checkOnLaunch();

      expect(notifier.state, PlayInAppUpdateState.unavailable);
      expect(api.checkCalls, 1);
      expect(api.flexibleCalls, 0);
      expect(api.immediateCalls, 0);
    });

    test('a downloaded flexible update is restored without starting another download', () async {
      final api = _FakePlayInAppUpdateApi(info: _info(readyToInstall: true));
      final notifier = PlayInAppUpdateNotifier(api);
      addTearDown(notifier.dispose);

      await notifier.checkOnLaunch();

      expect(notifier.state, PlayInAppUpdateState.readyToInstall);
      expect(api.flexibleCalls, 0);
      expect(api.immediateCalls, 0);
    });

    test('concurrent and later launch checks share one Google Play query', () async {
      final checkResult = Completer<PlayInAppUpdateInfo>();
      final api = _FakePlayInAppUpdateApi(info: _info(), checkAction: () => checkResult.future);
      final notifier = PlayInAppUpdateNotifier(api);
      addTearDown(notifier.dispose);

      final firstCheck = notifier.checkOnLaunch();
      await api.checkStarted.future;
      expect(notifier.state, PlayInAppUpdateState.checking);

      await notifier.checkOnLaunch();
      expect(api.checkCalls, 1);

      checkResult.complete(_info());
      await firstCheck;
      await notifier.checkOnLaunch();
      expect(api.checkCalls, 1);
      expect(notifier.state, PlayInAppUpdateState.unavailable);
    });

    test('prefers a flexible flow when both update types are allowed', () async {
      final api = _FakePlayInAppUpdateApi(
        info: _info(updateAvailable: true, flexibleUpdateAllowed: true, immediateUpdateAllowed: true),
      );
      final notifier = PlayInAppUpdateNotifier(api);
      addTearDown(notifier.dispose);

      await notifier.checkOnLaunch();

      expect(notifier.state, PlayInAppUpdateState.readyToInstall);
      expect(api.flexibleCalls, 1);
      expect(api.immediateCalls, 0);
    });

    for (final result in PlayInAppUpdateStartResult.values) {
      test('maps flexible start result $result to its public state', () async {
        final api = _FakePlayInAppUpdateApi(
          info: _info(updateAvailable: true, flexibleUpdateAllowed: true),
          flexibleResult: result,
        );
        final notifier = PlayInAppUpdateNotifier(api);
        addTearDown(notifier.dispose);

        final check = notifier.checkOnLaunch();
        expect(notifier.state, PlayInAppUpdateState.checking);
        await check;

        expect(notifier.state, _stateFor(result));
        expect(api.flexibleCalls, 1);
        expect(api.immediateCalls, 0);
      });
    }

    test('falls back to immediate update when flexible installation is unavailable', () async {
      final api = _FakePlayInAppUpdateApi(info: _info(updateAvailable: true, immediateUpdateAllowed: true));
      final notifier = PlayInAppUpdateNotifier(api);
      addTearDown(notifier.dispose);

      await notifier.checkOnLaunch();

      expect(notifier.state, PlayInAppUpdateState.installing);
      expect(api.flexibleCalls, 0);
      expect(api.immediateCalls, 1);
    });

    test('resumes an immediate update already in progress', () async {
      final api = _FakePlayInAppUpdateApi(info: _info(immediateUpdateInProgress: true));
      final notifier = PlayInAppUpdateNotifier(api);
      addTearDown(notifier.dispose);

      await notifier.checkOnLaunch();

      expect(notifier.state, PlayInAppUpdateState.installing);
      expect(api.immediateCalls, 1);
      expect(api.flexibleCalls, 0);
    });

    for (final result in PlayInAppUpdateStartResult.values) {
      test('maps immediate start result $result to its public state', () async {
        final api = _FakePlayInAppUpdateApi(
          info: _info(updateAvailable: true, immediateUpdateAllowed: true),
          immediateResult: result,
        );
        final notifier = PlayInAppUpdateNotifier(api);
        addTearDown(notifier.dispose);

        await notifier.checkOnLaunch();

        expect(
          notifier.state,
          result == PlayInAppUpdateStartResult.accepted ? PlayInAppUpdateState.installing : _stateFor(result),
        );
        expect(api.immediateCalls, 1);
      });
    }

    test('an update with no permitted install type is unavailable', () async {
      final api = _FakePlayInAppUpdateApi(info: _info(updateAvailable: true));
      final notifier = PlayInAppUpdateNotifier(api);
      addTearDown(notifier.dispose);

      await notifier.checkOnLaunch();

      expect(notifier.state, PlayInAppUpdateState.unavailable);
      expect(api.flexibleCalls, 0);
      expect(api.immediateCalls, 0);
    });

    test('a Google Play query exception is surfaced as a failed check', () async {
      final api = _FakePlayInAppUpdateApi(info: _info(), checkError: StateError('store unavailable'));
      final notifier = PlayInAppUpdateNotifier(api);
      addTearDown(notifier.dispose);

      await notifier.checkOnLaunch();

      expect(notifier.state, PlayInAppUpdateState.failed);
      expect(api.checkCalls, 1);
      expect(api.flexibleCalls, 0);
      expect(api.immediateCalls, 0);
    });
  });

  group('flexible installation completion', () {
    test('successful completion keeps the installing state', () async {
      final api = _FakePlayInAppUpdateApi(info: _info(readyToInstall: true));
      final notifier = PlayInAppUpdateNotifier(api);
      addTearDown(notifier.dispose);

      await notifier.checkOnLaunch();
      await notifier.completeFlexibleUpdate();

      expect(notifier.state, PlayInAppUpdateState.installing);
      expect(api.completeCalls, 1);
    });

    test('a completion exception restores the ready-to-install action', () async {
      final api = _FakePlayInAppUpdateApi(
        info: _info(readyToInstall: true),
        completeError: StateError('installer failed'),
      );
      final notifier = PlayInAppUpdateNotifier(api);
      addTearDown(notifier.dispose);

      await notifier.checkOnLaunch();
      await notifier.completeFlexibleUpdate();

      expect(notifier.state, PlayInAppUpdateState.readyToInstall);
      expect(api.completeCalls, 1);
    });

    test('completion is a no-op until a flexible update is ready', () async {
      final api = _FakePlayInAppUpdateApi(info: _info());
      final notifier = PlayInAppUpdateNotifier(api);
      addTearDown(notifier.dispose);

      await notifier.completeFlexibleUpdate();
      await notifier.checkOnLaunch();
      await notifier.completeFlexibleUpdate();

      expect(notifier.state, PlayInAppUpdateState.unavailable);
      expect(api.completeCalls, 0);
    });
  });
}

PlayInAppUpdateState _stateFor(PlayInAppUpdateStartResult result) => switch (result) {
  PlayInAppUpdateStartResult.accepted => PlayInAppUpdateState.readyToInstall,
  PlayInAppUpdateStartResult.declined => PlayInAppUpdateState.declined,
  PlayInAppUpdateStartResult.failed => PlayInAppUpdateState.failed,
};

PlayInAppUpdateInfo _info({
  bool updateAvailable = false,
  bool flexibleUpdateAllowed = false,
  bool immediateUpdateAllowed = false,
  bool readyToInstall = false,
  bool immediateUpdateInProgress = false,
}) => PlayInAppUpdateInfo(
  updateAvailable: updateAvailable,
  flexibleUpdateAllowed: flexibleUpdateAllowed,
  immediateUpdateAllowed: immediateUpdateAllowed,
  readyToInstall: readyToInstall,
  immediateUpdateInProgress: immediateUpdateInProgress,
);

class _FakePlayInAppUpdateApi implements PlayInAppUpdateApi {
  _FakePlayInAppUpdateApi({
    required this.info,
    this.flexibleResult = PlayInAppUpdateStartResult.accepted,
    this.immediateResult = PlayInAppUpdateStartResult.accepted,
    this.completeError,
    this.checkError,
    this.checkAction,
  });

  final PlayInAppUpdateInfo info;
  final PlayInAppUpdateStartResult flexibleResult;
  final PlayInAppUpdateStartResult immediateResult;
  final Object? completeError;
  final Object? checkError;
  final Future<PlayInAppUpdateInfo> Function()? checkAction;
  final checkStarted = Completer<void>();
  int checkCalls = 0;
  int flexibleCalls = 0;
  int immediateCalls = 0;
  int completeCalls = 0;

  @override
  Future<PlayInAppUpdateInfo> checkForUpdate() async {
    checkCalls++;
    if (!checkStarted.isCompleted) checkStarted.complete();
    if (checkError case final error?) throw error;
    return checkAction == null ? info : checkAction!();
  }

  @override
  Future<void> completeFlexibleUpdate() async {
    completeCalls++;
    if (completeError case final error?) throw error;
  }

  @override
  Future<PlayInAppUpdateStartResult> performImmediateUpdate() async {
    immediateCalls++;
    return immediateResult;
  }

  @override
  Future<PlayInAppUpdateStartResult> startFlexibleUpdate() async {
    flexibleCalls++;
    return flexibleResult;
  }
}
