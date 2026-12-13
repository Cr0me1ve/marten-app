import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:marten/core/preferences/preferences_provider.dart';
import 'package:marten/features/profile/data/profile_auto_update_service.dart';
import 'package:marten/features/profile/notifier/profiles_update_notifier.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('completed onboarding defers the first foreground check for ten seconds', (tester) async {
    final context = await _createContext(introCompleted: true);
    context.service.holdNextUpdate = true;
    final subscription = context.container.listen(
      foregroundProfilesUpdateNotifierProvider,
      (_, _) {},
      fireImmediately: true,
    );
    var disposed = false;
    Future<void> disposeContext() async {
      if (disposed) return;
      disposed = true;
      subscription.close();
      context.container.dispose();
      context.service.releaseHeldUpdate();
      await tester.pump();
      await tester.pump();
    }

    addTearDown(disposeContext);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(context.service.requests, isEmpty);

    await tester.pump(const Duration(seconds: 9));
    expect(context.service.requests, isEmpty, reason: 'optional refresh must not run before the launch delay');

    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    await tester.pump();
    await context.service.firstUpdateStarted.future;

    expect(context.service.requests, hasLength(1));
    expect(context.service.requests.single.force, isFalse);
    expect(ForegroundProfilesUpdateNotifier.initialStartupDelay, const Duration(seconds: 10));
    expect(ForegroundProfilesUpdateNotifier.interval, const Duration(minutes: 15));

    await disposeContext();
  });

  testWidgets('an unfinished introduction never starts background profile checks', (tester) async {
    final context = await _createContext(introCompleted: false);
    final subscription = context.container.listen(
      foregroundProfilesUpdateNotifierProvider,
      (_, _) {},
      fireImmediately: true,
    );
    addTearDown(() {
      subscription.close();
      context.container.dispose();
    });

    await tester.pump();
    await tester.pump(const Duration(minutes: 20));

    expect(context.service.requests, isEmpty);
  });

  testWidgets('disposing during the launch delay cancels deferred work', (tester) async {
    final context = await _createContext(introCompleted: true);
    final subscription = context.container.listen(
      foregroundProfilesUpdateNotifierProvider,
      (_, _) {},
      fireImmediately: true,
    );

    await tester.pump();
    subscription.close();
    context.container.dispose();
    await tester.pump(const Duration(seconds: 10));
    await tester.pump();

    expect(context.service.requests, isEmpty);
  });
}

Future<({ProviderContainer container, _RecordingAutoUpdateService service})> _createContext({
  required bool introCompleted,
}) async {
  SharedPreferences.setMockInitialValues({'intro_completed': introCompleted});
  final preferences = await SharedPreferences.getInstance();
  final container = ProviderContainer(
    overrides: [
      sharedPreferencesProvider.overrideWith((_) => Future.value(preferences)),
      profileAutoUpdateServiceProvider.overrideWith(_RecordingAutoUpdateService.new),
    ],
  );
  await container.read(sharedPreferencesProvider.future);
  final service = container.read(profileAutoUpdateServiceProvider) as _RecordingAutoUpdateService;
  return (container: container, service: service);
}

final class _RecordingAutoUpdateService extends ProfileAutoUpdateService {
  _RecordingAutoUpdateService(super.ref);

  final requests = <({bool force, DateTime? now, bool validate})>[];
  final firstUpdateStarted = Completer<void>();
  final _heldUpdate = Completer<void>();
  bool holdNextUpdate = false;

  void releaseHeldUpdate() {
    if (!_heldUpdate.isCompleted) _heldUpdate.complete();
  }

  @override
  Future<List<ProfileAutoUpdateResult>> updateProfiles({
    bool force = false,
    DateTime? now,
    bool validate = true,
    CancelToken? cancelToken,
  }) async {
    requests.add((force: force, now: now, validate: validate));
    if (!firstUpdateStarted.isCompleted) firstUpdateStarted.complete();
    if (holdNextUpdate) {
      holdNextUpdate = false;
      await _heldUpdate.future;
    }
    return const [];
  }
}
