import 'dart:async';

import 'package:dio/dio.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:marten/core/app_info/app_info_provider.dart';
import 'package:marten/core/device/device_identity.dart';
import 'package:marten/core/http_client/dio_http_client.dart';
import 'package:marten/core/http_client/http_client_provider.dart';
import 'package:marten/core/model/app_info_entity.dart';
import 'package:marten/core/model/environment.dart';
import 'package:marten/core/preferences/preferences_provider.dart';
import 'package:marten/core/preferences/privacy_consent.dart';
import 'package:marten/features/profile/data/profile_data_providers.dart';
import 'package:marten/features/profile/data/profile_repository.dart';
import 'package:marten/features/profile/model/profile_entity.dart';
import 'package:marten/features/profile/model/profile_failure.dart';
import 'package:marten/features/profile/model/profile_sort_enum.dart';
import 'package:marten/features/profile/notifier/subscription_push_refresh.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('push service initialization', () {
    test('requires current disclosure and push consent before configuring messaging', () async {
      final messaging = _FakeMessaging();
      final repository = _FakeProfileRepository();
      final context = await _createService(
        messaging: messaging,
        repository: repository,
        initializer: ({bool debug = false}) async => true,
        includeDisclosure: false,
      );
      addTearDown(() => _disposeContext(context, messaging, repository));

      await context.service.initialize();

      expect(messaging.configureCalls, 0);
      expect(repository.watchCalls, 0);
      expect(messaging.messageController.hasListener, isFalse);
      expect(messaging.tokenController.hasListener, isFalse);
    });

    test('revoking consent cancels listeners and disables messaging', () async {
      final profile = _pushProfile('revoke-during-post');
      final client = _FakePushHttpClient()
        ..gate = Completer<void>()
        ..ignoreCancellation = true
        ..completeDespiteCancellation = true;
      final messaging = _FakeMessaging(tokenAction: () async => 'revoke-token');
      final repository = _FakeProfileRepository()..profiles = [profile];
      final context = await _createService(
        messaging: messaging,
        repository: repository,
        initializer: ({bool debug = false}) async => true,
        initialProfiles: [profile],
        httpClient: client,
      );
      addTearDown(() => _disposeContext(context, messaging, repository));

      final initialization = context.service.initialize();
      await client.waitForPostCalls(1);
      expect(messaging.messageController.hasListener, isTrue);
      expect(messaging.tokenController.hasListener, isTrue);
      expect(repository.hasProfileWatcher, isTrue);

      final preferences = await context.container.read(sharedPreferencesProvider.future);
      await preferences.setBool(subscriptionPushConsentPrefKey, false);
      final revocation = context.service.applyConsent();

      expect(client.calls.single.cancelToken?.isCancelled, isTrue);

      client.gate!.complete();
      await revocation;
      await initialization;

      expect(messaging.messageController.hasListener, isFalse);
      expect(messaging.tokenController.hasListener, isFalse);
      expect(repository.hasProfileWatcher, isFalse);
      expect(messaging.disableCalls, 1);

      await context.service.initialize();
      expect(client.calls, hasLength(1), reason: 'a late response cannot register or restart work after revocation');
    });

    test('a new grant waits for in-flight disable before configuring messaging again', () async {
      final messaging = _FakeMessaging()..disableGate = Completer<void>();
      final repository = _FakeProfileRepository();
      final context = await _createService(
        messaging: messaging,
        repository: repository,
        initializer: ({bool debug = false}) async => true,
      );
      addTearDown(() => _disposeContext(context, messaging, repository));

      await context.service.initialize();
      expect(messaging.configureCalls, 1);

      final preferences = await context.container.read(sharedPreferencesProvider.future);
      await preferences.setBool(subscriptionPushConsentPrefKey, false);
      final revocation = context.service.applyConsent();
      await messaging.disableStarted.future;

      await preferences.setBool(subscriptionPushConsentPrefKey, true);
      final grant = context.service.applyConsent();
      await Future<void>.delayed(Duration.zero);
      expect(messaging.configureCalls, 1, reason: 'the new grant waits for token deletion to finish');

      messaging.disableGate!.complete();
      await Future.wait([revocation, grant]);

      expect(messaging.disableCalls, 1);
      expect(messaging.configureCalls, 2);
      expect(messaging.messageController.hasListener, isTrue);
      expect(messaging.tokenController.hasListener, isTrue);
    });

    test('granting consent after disclosure starts messaging without rebuilding the service', () async {
      final messaging = _FakeMessaging();
      final repository = _FakeProfileRepository();
      final context = await _createService(
        messaging: messaging,
        repository: repository,
        initializer: ({bool debug = false}) async => true,
        pushConsent: false,
      );
      addTearDown(() => _disposeContext(context, messaging, repository));

      await context.service.initialize();
      expect(messaging.configureCalls, 0);
      expect(repository.watchCalls, 0);

      final preferences = await context.container.read(sharedPreferencesProvider.future);
      await preferences.setBool(subscriptionPushConsentPrefKey, true);
      await context.service.applyConsent();

      expect(messaging.configureCalls, 1);
      expect(repository.watchCalls, 1);
      expect(messaging.messageController.hasListener, isTrue);
      expect(messaging.tokenController.hasListener, isTrue);
    });

    test('retries Firebase setup when readiness is initially false', () async {
      final messaging = _FakeMessaging();
      final repository = _FakeProfileRepository();
      var readinessCalls = 0;
      final context = await _createService(
        messaging: messaging,
        repository: repository,
        initializer: ({bool debug = false}) async => ++readinessCalls > 1,
      );
      addTearDown(() => _disposeContext(context, messaging, repository));

      await context.service.initialize();
      expect(messaging.configureCalls, 0);
      expect(repository.watchCalls, 0);

      await context.service.initialize();

      expect(readinessCalls, 2);
      expect(messaging.configureCalls, 1);
      expect(messaging.messageController.hasListener, isTrue);
      expect(messaging.tokenController.hasListener, isTrue);
      expect(repository.watchCalls, 1);
    });

    test('a configure failure rolls back partial state and a retry installs one listener set', () async {
      var failFirstConfigure = true;
      final messaging = _FakeMessaging(
        configureAction: ({required bool isIOS}) async {
          if (!failFirstConfigure) return;
          failFirstConfigure = false;
          throw StateError('configuration failed');
        },
      );
      final repository = _FakeProfileRepository();
      final context = await _createService(
        messaging: messaging,
        repository: repository,
        initializer: ({bool debug = false}) async => true,
      );
      addTearDown(() => _disposeContext(context, messaging, repository));

      await context.service.initialize();
      expect(messaging.configureCalls, 1);
      expect(messaging.messageController.hasListener, isFalse);
      expect(messaging.tokenController.hasListener, isFalse);
      expect(repository.watchCalls, 0);

      await context.service.initialize();
      await context.service.initialize();

      expect(messaging.configureCalls, 2);
      expect(messaging.messageController.hasListener, isTrue);
      expect(messaging.tokenController.hasListener, isTrue);
      expect(repository.watchCalls, 1);
    });

    testWidgets('a token timeout leaves the profile watcher ready to retry on profile change', (tester) async {
      final pendingToken = Completer<String?>();
      var tokenCall = 0;
      final messaging = _FakeMessaging(
        tokenAction: () => ++tokenCall == 1 ? pendingToken.future : Future<String?>.value(),
      );
      final repository = _FakeProfileRepository();
      final context = await _createService(
        messaging: messaging,
        repository: repository,
        initializer: ({bool debug = false}) async => true,
        tokenTimeout: const Duration(seconds: 5),
      );
      addTearDown(() => _disposeContext(context, messaging, repository));

      final initialization = context.service.initialize();
      await tester.pump();
      await repository.waitForWatchCalls(1);
      await messaging.waitForTokenCalls(1);
      expect(repository.hasProfileWatcher, isTrue);

      await tester.pump(const Duration(seconds: 5));
      await tester.pump();
      await initialization;

      repository.emitChange();
      await messaging.waitForTokenCalls(2);

      expect(
        repository.watchCalls,
        1,
        reason: 'the event retries token acquisition without installing another watcher',
      );
      expect(messaging.configureCalls, 1);
      expect(messaging.tokenCalls, 2);

      pendingToken.complete(null);
    });

    test('concurrent initialize calls share setup and do not duplicate subscriptions', () async {
      final configureStarted = Completer<void>();
      final configureRelease = Completer<void>();
      final messaging = _FakeMessaging(
        configureAction: ({required bool isIOS}) async {
          if (!configureStarted.isCompleted) configureStarted.complete();
          await configureRelease.future;
        },
      );
      final repository = _FakeProfileRepository();
      final context = await _createService(
        messaging: messaging,
        repository: repository,
        initializer: ({bool debug = false}) async => true,
      );
      addTearDown(() => _disposeContext(context, messaging, repository));

      final first = context.service.initialize();
      await configureStarted.future;
      final second = context.service.initialize();
      expect(messaging.configureCalls, 1);
      configureRelease.complete();
      await Future.wait([first, second]);

      await context.service.initialize();
      expect(messaging.configureCalls, 1);
      expect(repository.watchCalls, 1);
      expect(messaging.messageController.hasListener, isTrue);
      expect(messaging.tokenController.hasListener, isTrue);
    });

    test('profile and token events coalesce while the initial token is pending', () async {
      final pendingToken = Completer<String?>();
      final messaging = _FakeMessaging(tokenAction: () => pendingToken.future);
      final repository = _FakeProfileRepository();
      final context = await _createService(
        messaging: messaging,
        repository: repository,
        initializer: ({bool debug = false}) async => true,
      );
      addTearDown(() => _disposeContext(context, messaging, repository));

      final initialization = context.service.initialize();
      await repository.waitForWatchCalls(1);
      await messaging.waitForTokenCalls(1);
      repository.emitChange();
      repository.emitChange();
      repository.emitChange();
      messaging.tokenController.add('refreshed-token');

      expect(messaging.tokenCalls, 1, reason: 'events must queue behind the current token lookup');
      expect(repository.watchCalls, 1, reason: 'profile snapshots wait for token acquisition');

      pendingToken.complete('initial-token');
      await initialization;

      expect(messaging.tokenCalls, 1, reason: 'the token-refresh event supplies the queued follow-up token');
      expect(repository.watchCalls, 3, reason: 'one watcher and two serialized registration snapshots');
    });

    test('a token-stream getter failure cancels the already-created message subscription', () async {
      final delegate = _FakeMessaging();
      final messaging = _PartialFailureMessaging(delegate)..failTokenStream = true;
      final repository = _FakeProfileRepository();
      final context = await _createService(
        messaging: messaging,
        repository: repository,
        initializer: ({bool debug = false}) async => true,
      );
      addTearDown(() => _disposeContext(context, delegate, repository));

      await context.service.initialize();
      expect(delegate.messageController.hasListener, isFalse);
      expect(delegate.tokenController.hasListener, isFalse);
      expect(repository.watchCalls, 0);

      messaging.failTokenStream = false;
      await context.service.initialize();

      expect(delegate.messageController.hasListener, isTrue);
      expect(delegate.tokenController.hasListener, isTrue);
      expect(repository.watchCalls, 1);
    });

    test('disposal during configuration prevents late subscriptions and later retries', () async {
      final configureStarted = Completer<void>();
      final configureRelease = Completer<void>();
      final messaging = _FakeMessaging(
        configureAction: ({required bool isIOS}) async {
          configureStarted.complete();
          await configureRelease.future;
        },
      );
      final repository = _FakeProfileRepository();
      final context = await _createService(
        messaging: messaging,
        repository: repository,
        initializer: ({bool debug = false}) async => true,
      );
      addTearDown(() => _disposeContext(context, messaging, repository));

      final initialization = context.service.initialize();
      await configureStarted.future;
      context.service.dispose();
      configureRelease.complete();
      await initialization;
      await context.service.initialize();

      expect(messaging.messageController.hasListener, isFalse);
      expect(messaging.tokenController.hasListener, isFalse);
      expect(repository.watchCalls, 0);
    });

    testWidgets('resume reacquires a token after a bounded token lookup timeout', (tester) async {
      final firstToken = Completer<String?>();
      var tokenCall = 0;
      final messaging = _FakeMessaging(
        tokenAction: () => ++tokenCall == 1 ? firstToken.future : Future<String?>.value('resume-token'),
      );
      final profile = _pushProfile('resume-timeout');
      final repository = _FakeProfileRepository()..profiles = [profile];
      final context = await _createService(
        messaging: messaging,
        repository: repository,
        initializer: ({bool debug = false}) async => true,
        initialProfiles: [profile],
        tokenTimeout: const Duration(seconds: 5),
      );
      addTearDown(() => _disposeContext(context, messaging, repository));

      final initialization = context.service.initialize();
      await tester.pump();
      await messaging.waitForTokenCalls(1);
      await tester.pump(const Duration(seconds: 5));
      await tester.pump();
      await initialization;
      expect(messaging.tokenCalls, 1, reason: 'the first token lookup times out without retrying inline');
      firstToken.complete(null);

      context.service.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await tester.pump();
      await messaging.waitForTokenCalls(2);
      await repository.waitForWatchCalls(2);
      await context.client.waitForPostCalls(1);

      expect(messaging.tokenCalls, 2);
      expect(repository.watchCalls, 2, reason: 'one long-lived watcher plus one current-profile snapshot');
      expect(_postData(context.client.calls.single)['push_token'], 'resume-token');
    });

    test('a null or blank token remains pending and resume retries registration', () async {
      for (final initialToken in <String?>[null, '   ']) {
        var tokenCall = 0;
        final messaging = _FakeMessaging(
          tokenAction: () => Future<String?>.value(++tokenCall == 1 ? initialToken : 'available-token'),
        );
        final profile = _pushProfile('token-retry-${initialToken == null ? 'null' : 'blank'}');
        final repository = _FakeProfileRepository()..profiles = [profile];
        final client = _FakePushHttpClient();
        final context = await _createService(
          messaging: messaging,
          repository: repository,
          initializer: ({bool debug = false}) async => true,
          initialProfiles: [profile],
          httpClient: client,
        );
        addTearDown(() => _disposeContext(context, messaging, repository));

        await context.service.initialize();
        expect(client.calls, isEmpty, reason: 'a missing token cannot complete registration');

        context.service.didChangeAppLifecycleState(AppLifecycleState.resumed);
        await context.service.initialize();

        expect(messaging.tokenCalls, 2);
        expect(client.calls, hasLength(1));
        expect(_postData(client.calls.single)['push_token'], 'available-token');
      }
    });

    test('token stream errors are contained and the next token event still registers', () async {
      final profile = _pushProfile('token-after-error');
      final messaging = _FakeMessaging();
      final repository = _FakeProfileRepository()..profiles = [profile];
      final client = _FakePushHttpClient();
      final context = await _createService(
        messaging: messaging,
        repository: repository,
        initializer: ({bool debug = false}) async => true,
        initialProfiles: [profile],
        httpClient: client,
      );
      addTearDown(() => _disposeContext(context, messaging, repository));

      await context.service.initialize();
      messaging.tokenController.addError(StateError('private SDK details'));
      messaging.tokenController.add('token-after-error');
      await client.waitForPostCalls(1);

      expect(repository.watchCalls, 2);
      expect(client.calls, hasLength(1));
      expect(_postData(client.calls.single)['push_token'], 'token-after-error');
      expect(messaging.tokenController.hasListener, isTrue);
    });

    test('a getToken result that arrives after disposal is ignored', () async {
      final lateToken = Completer<String?>();
      final messaging = _FakeMessaging(tokenAction: () => lateToken.future);
      final repository = _FakeProfileRepository();
      final context = await _createService(
        messaging: messaging,
        repository: repository,
        initializer: ({bool debug = false}) async => true,
      );
      addTearDown(() => _disposeContext(context, messaging, repository));

      final initialization = context.service.initialize();
      await messaging.waitForTokenCalls(1);
      context.service.dispose();
      lateToken.complete('late-token');
      await initialization;
      messaging.tokenController.add('later-token-event');

      expect(repository.watchCalls, 1, reason: 'only the long-lived watcher was installed before disposal');
      expect(messaging.messageController.hasListener, isFalse);
      expect(messaging.tokenController.hasListener, isFalse);
    });
  });

  group('profile token registrations', () {
    test('retries all failed endpoints on the next initialize and reuses the binding id', () async {
      final profile = _pushProfile('resume-failed');
      final client = _FakePushHttpClient();
      final urls = pushTokenRegistrationUrlsFor(profile).map((url) => url.toString()).toList();
      client.failingUrls.addAll(urls);
      final messaging = _FakeMessaging(tokenAction: () async => 'stable-push-token');
      final repository = _FakeProfileRepository()..profiles = [profile];
      final context = await _createService(
        messaging: messaging,
        repository: repository,
        initializer: ({bool debug = false}) async => true,
        initialProfiles: [profile],
        httpClient: client,
      );
      addTearDown(() => _disposeContext(context, messaging, repository));

      await context.service.initialize();
      expect(client.calls.map((call) => call.url), urls);
      expect(client.calls.map((call) => _postData(call)['push_token']), everyElement('stable-push-token'));

      client.failingUrls.clear();
      await context.service.initialize();

      expect(client.calls.map((call) => call.url), [...urls, ...urls]);
      expect(client.calls.map((call) => _postData(call)['push_token']), everyElement('stable-push-token'));
      expect(client.calls.map((call) => _postData(call)['push_binding_id']).toSet(), hasLength(1));
    });

    test('a successful profile is not posted again when another profile failed', () async {
      final firstProfile = _pushProfile('partial-success');
      final failedProfile = _pushProfile('partial-failure');
      final client = _FakePushHttpClient();
      final firstUrl = pushTokenRegistrationUrlsFor(firstProfile).single.toString();
      final failedUrl = pushTokenRegistrationUrlsFor(failedProfile).single.toString();
      client.failingUrls.add(failedUrl);
      final messaging = _FakeMessaging(tokenAction: () async => 'partial-token');
      final repository = _FakeProfileRepository()..profiles = [firstProfile, failedProfile];
      final context = await _createService(
        messaging: messaging,
        repository: repository,
        initializer: ({bool debug = false}) async => true,
        initialProfiles: [firstProfile, failedProfile],
        httpClient: client,
      );
      addTearDown(() => _disposeContext(context, messaging, repository));

      await context.service.initialize();
      expect(client.calls.map((call) => call.url), [firstUrl, failedUrl]);

      client.failingUrls.clear();
      await context.service.initialize();

      expect(client.calls.map((call) => call.url), [firstUrl, failedUrl, failedUrl]);
      expect(_postData(client.calls.first)['push_token'], 'partial-token');
      expect(_postData(client.calls.last)['push_token'], 'partial-token');
    });

    test('a failed explicit endpoint falls through to the derived subscription endpoint', () async {
      final profile = RemoteProfileEntity(
        id: 'fallback-endpoint',
        active: false,
        name: 'Fallback endpoint',
        url: 'https://edge.example.test/sub/fallback-endpoint',
        lastUpdate: DateTime.utc(2026, 10, 16),
        userOverride: const UserOverride(pushEndpoint: 'https://push.example.test/device/register'),
      );
      final urls = pushTokenRegistrationUrlsFor(profile).map((url) => url.toString()).toList();
      final client = _FakePushHttpClient()..failingUrls.add(urls.first);
      final messaging = _FakeMessaging(tokenAction: () => Future<String?>.value('fallback-token'));
      final repository = _FakeProfileRepository()..profiles = [profile];
      final context = await _createService(
        messaging: messaging,
        repository: repository,
        initializer: ({bool debug = false}) => Future<bool>.value(true),
        initialProfiles: [profile],
        httpClient: client,
      );
      addTearDown(() => _disposeContext(context, messaging, repository));

      await context.service.initialize();

      expect(urls, hasLength(2));
      expect(client.calls.map((call) => call.url), urls);
      expect(_postData(client.calls.last)['push_token'], 'fallback-token');

      await context.service.initialize();
      expect(client.calls, hasLength(2), reason: 'one successful candidate completes this profile registration');
    });

    test('a profile without registration endpoints remains unsupported and is not retried', () async {
      final unsupported = RemoteProfileEntity(
        id: 'unsupported-profile',
        active: false,
        name: 'Unsupported profile',
        url: 'https://edge.example.test/profile/local',
        lastUpdate: DateTime.utc(2026, 10, 16),
      );
      final messaging = _FakeMessaging(tokenAction: () async => 'stable-token');
      final repository = _FakeProfileRepository()..profiles = [unsupported];
      final client = _FakePushHttpClient();
      final context = await _createService(
        messaging: messaging,
        repository: repository,
        initializer: ({bool debug = false}) async => true,
        initialProfiles: [unsupported],
        httpClient: client,
      );
      addTearDown(() => _disposeContext(context, messaging, repository));

      await context.service.initialize();
      await context.service.initialize();

      expect(client.calls, isEmpty);
      expect(messaging.tokenCalls, 1);
      expect(repository.watchCalls, 2);
    });

    test('deleting a profile while lookup prerequisites wait prevents its registration POST', () async {
      final profile = _pushProfile('delete-during-preflight');
      final client = _FakePushHttpClient();
      final messaging = _FakeMessaging(tokenAction: () async => 'delete-token');
      final repository = _FakeProfileRepository()
        ..profiles = [profile]
        ..getByIdEntered = Completer<void>()
        ..getByIdRelease = Completer<void>();
      final context = await _createService(
        messaging: messaging,
        repository: repository,
        initializer: ({bool debug = false}) async => true,
        initialProfiles: [profile],
        httpClient: client,
      );
      addTearDown(() => _disposeContext(context, messaging, repository));

      final initialization = context.service.initialize();
      await repository.getByIdEntered!.future;
      repository.profiles = [];
      repository.emitChange();
      repository.getByIdRelease!.complete();
      await initialization;

      expect(client.calls, isEmpty);
    });

    test('disposal cancels an active POST and a late successful response cannot restart work', () async {
      final profile = _pushProfile('dispose-during-post');
      final client = _FakePushHttpClient()
        ..gate = Completer<void>()
        ..ignoreCancellation = true
        ..completeDespiteCancellation = true;
      final messaging = _FakeMessaging(tokenAction: () async => 'dispose-token');
      final repository = _FakeProfileRepository()..profiles = [profile];
      final context = await _createService(
        messaging: messaging,
        repository: repository,
        initializer: ({bool debug = false}) async => true,
        initialProfiles: [profile],
        httpClient: client,
      );
      addTearDown(() => _disposeContext(context, messaging, repository));

      final initialization = context.service.initialize();
      await client.waitForPostCalls(1);
      final cancellation = client.calls.single.cancelToken;
      context.service.dispose();
      expect(cancellation?.isCancelled, isTrue);

      client.gate!.complete();
      await initialization;
      await context.service.initialize();

      expect(client.calls, hasLength(1));
      expect(repository.watchCalls, 2);
    });

    test('deleting a profile cancels its POST and late success is not registered', () async {
      final profile = _pushProfile('delete-during-post');
      final client = _FakePushHttpClient()
        ..gate = Completer<void>()
        ..ignoreCancellation = true
        ..completeDespiteCancellation = true;
      final messaging = _FakeMessaging(tokenAction: () async => 'delete-token');
      final repository = _FakeProfileRepository()..profiles = [profile];
      final context = await _createService(
        messaging: messaging,
        repository: repository,
        initializer: ({bool debug = false}) async => true,
        initialProfiles: [profile],
        httpClient: client,
      );
      addTearDown(() => _disposeContext(context, messaging, repository));

      final initialization = context.service.initialize();
      await client.waitForPostCalls(1);
      final cancellation = client.calls.single.cancelToken;
      repository.profiles = [];
      repository.emitChange();
      expect(cancellation?.isCancelled, isTrue);

      client.gate!.complete();
      await initialization;
      await context.service.initialize();

      expect(client.calls, hasLength(1));
      expect(repository.watchCalls, 3, reason: 'the queued retry sees the deleted profile list as empty');
    });
  });
}

final class _FakeMessaging implements SubscriptionPushMessaging {
  _FakeMessaging({this.configureAction, this.tokenAction})
    : messageController = StreamController<RemoteMessage>.broadcast(sync: true),
      tokenController = StreamController<String>.broadcast(sync: true);

  final Future<void> Function({required bool isIOS})? configureAction;
  final Future<String?> Function()? tokenAction;
  final StreamController<RemoteMessage> messageController;
  final StreamController<String> tokenController;
  final _CountSignal _configureCount = _CountSignal();
  final _CountSignal _tokenCount = _CountSignal();
  final Completer<void> disableStarted = Completer<void>();
  Completer<void>? disableGate;
  int disableCalls = 0;

  int get configureCalls => _configureCount.value;
  int get tokenCalls => _tokenCount.value;

  @override
  Future<void> configure({required bool isIOS}) async {
    _configureCount.increment();
    await configureAction?.call(isIOS: isIOS);
  }

  @override
  Future<String?> getToken() async {
    _tokenCount.increment();
    return tokenAction == null ? null : await tokenAction!();
  }

  @override
  Future<void> disable() async {
    disableCalls++;
    if (!disableStarted.isCompleted) disableStarted.complete();
    await disableGate?.future;
  }

  Future<void> waitForConfigureCalls(int count) => _configureCount.waitFor(count);
  Future<void> waitForTokenCalls(int count) => _tokenCount.waitFor(count);

  @override
  Stream<RemoteMessage> get messages => messageController.stream;

  @override
  Stream<String> get tokens => tokenController.stream;

  Future<void> close() async {
    await messageController.close();
    await tokenController.close();
  }
}

final class _FakeProfileRepository implements ProfileRepository {
  final _changes = StreamController<Either<ProfileFailure, List<ProfileEntity>>>.broadcast(sync: true);
  final _watchCount = _CountSignal();
  final _getByIdCount = _CountSignal();
  List<ProfileEntity> profiles = [];
  Completer<void>? getByIdEntered;
  Completer<void>? getByIdRelease;

  int get watchCalls => _watchCount.value;
  int get getByIdCalls => _getByIdCount.value;
  bool get hasProfileWatcher => _changes.hasListener;

  Future<void> waitForWatchCalls(int count) => _watchCount.waitFor(count);

  void emitChange() => _changes.add(right<ProfileFailure, List<ProfileEntity>>(profiles));

  @override
  Stream<Either<ProfileFailure, List<ProfileEntity>>> watchAll({
    ProfilesSort sort = ProfilesSort.lastUpdate,
    SortMode sortMode = SortMode.ascending,
  }) {
    final call = _watchCount.increment();
    if (call == 1) return _changes.stream;
    return Stream<Either<ProfileFailure, List<ProfileEntity>>>.value(
      right<ProfileFailure, List<ProfileEntity>>(profiles),
    );
  }

  @override
  TaskEither<ProfileFailure, ProfileEntity?> getById(String id) => TaskEither(() async {
    _getByIdCount.increment();
    if (getByIdEntered case final entered? when !entered.isCompleted) entered.complete();
    await getByIdRelease?.future;
    ProfileEntity? found;
    for (final profile in profiles) {
      if (profile.id == id) found = profile;
    }
    return right<ProfileFailure, ProfileEntity?>(found);
  });

  Future<void> close() => _changes.close();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _FakeAppInfo extends AppInfo {
  @override
  Future<AppInfoEntity> build() => Future.value(
    const AppInfoEntity(
      name: 'Marten test',
      version: '1.0.0',
      buildNumber: '1',
      release: Release.general,
      operatingSystem: 'android',
      operatingSystemVersion: 'test',
      environment: Environment.prod,
    ),
  );
}

final class _PostCall {
  const _PostCall(this.url, this.data, this.cancelToken);

  final String url;
  final Object? data;
  final CancelToken? cancelToken;
}

final class _FakePushHttpClient extends DioHttpClient {
  _FakePushHttpClient() : super(timeout: const Duration(seconds: 1), userAgent: 'Marten test', debug: false);

  final calls = <_PostCall>[];
  final failingUrls = <String>{};
  final _postCount = _CountSignal();
  Completer<void>? gate;
  bool ignoreCancellation = false;
  bool completeDespiteCancellation = false;

  Future<void> waitForPostCalls(int count) => _postCount.waitFor(count);

  @override
  Future<Response<T>> post<T>(
    String url, {
    Object? data,
    CancelToken? cancelToken,
    String? userAgent,
    ({String username, String password})? credentials,
    Map<String, String>? extraHeaders,
    bool proxyOnly = false,
  }) async {
    calls.add(_PostCall(url, data, cancelToken));
    _postCount.increment();
    final blocked = gate;
    if (blocked != null) {
      if (ignoreCancellation) {
        await blocked.future;
      } else {
        await Future.any<void>([
          blocked.future,
          if (cancelToken != null) cancelToken.whenCancel.then<void>((error) => throw error),
        ]);
      }
    }
    if ((cancelToken?.isCancelled ?? false) && !completeDespiteCancellation) throw cancelToken!.cancelError!;
    if (failingUrls.contains(url)) {
      final options = RequestOptions(path: url);
      throw DioException(
        requestOptions: options,
        response: Response<T>(requestOptions: options, statusCode: 503),
      );
    }
    return Response<T>(
      requestOptions: RequestOptions(path: url),
      statusCode: 200,
      headers: Headers(),
    );
  }
}

final class _ContainerRef implements Ref<Object?> {
  _ContainerRef(this._container);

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

final class _CountSignal {
  int value = 0;
  final _waiters = <({int target, Completer<void> completer})>[];

  int increment() {
    value++;
    for (final waiter in _waiters.toList()) {
      if (value >= waiter.target) {
        _waiters.remove(waiter);
        waiter.completer.complete();
      }
    }
    return value;
  }

  Future<void> waitFor(int target) {
    if (value >= target) return Future<void>.value();
    final completer = Completer<void>();
    _waiters.add((target: target, completer: completer));
    return completer.future;
  }
}

Future<({ProviderContainer container, SubscriptionPushRefreshService service, _FakePushHttpClient client})>
_createService({
  required SubscriptionPushMessaging messaging,
  required _FakeProfileRepository repository,
  required Future<bool> Function({bool debug}) initializer,
  _FakePushHttpClient? httpClient,
  List<ProfileEntity> initialProfiles = const [],
  Duration tokenTimeout = const Duration(seconds: 10),
  bool includeDisclosure = true,
  bool pushConsent = true,
}) async {
  SharedPreferences.setMockInitialValues({
    if (includeDisclosure) privacyDisclosureVersionPrefKey: privacyDisclosureVersion,
    subscriptionPushConsentPrefKey: pushConsent,
  });
  final preferences = await SharedPreferences.getInstance();
  repository.profiles = initialProfiles;
  final pushClient = httpClient ?? _FakePushHttpClient();
  final container = ProviderContainer(
    overrides: [
      profileRepositoryProvider.overrideWith((_) => Future.value(repository)),
      sharedPreferencesProvider.overrideWith((_) => Future.value(preferences)),
      deviceIdentityProvider.overrideWith(
        (_) => Future<DeviceIdentity>.value(const DeviceIdentity(deviceId: 'test-device', clientSecret: 'test-secret')),
      ),
      appInfoProvider.overrideWith(_FakeAppInfo.new),
      httpClientProvider.overrideWith((_) => pushClient),
    ],
  );
  await container.read(sharedPreferencesProvider.future);
  final service = SubscriptionPushRefreshService(
    _ContainerRef(container),
    messaging: messaging,
    firebaseInitializer: initializer,
    isMobile: true,
    isIOS: false,
    tokenTimeout: tokenTimeout,
  );
  return (container: container, service: service, client: pushClient);
}

Future<void> _disposeContext(
  ({ProviderContainer container, SubscriptionPushRefreshService service, _FakePushHttpClient client}) context,
  _FakeMessaging messaging,
  _FakeProfileRepository repository,
) async {
  context.service.dispose();
  context.container.dispose();
  await messaging.close();
  await repository.close();
  context.client.close();
}

Map<String, dynamic> _postData(_PostCall call) => Map<String, dynamic>.from(call.data! as Map);

RemoteProfileEntity _pushProfile(String id) => RemoteProfileEntity(
  id: id,
  active: false,
  name: id,
  url: 'https://edge.example.test/sub/$id',
  lastUpdate: DateTime.utc(2026, 10, 16),
  userOverride: UserOverride(pushEndpoint: 'https://edge.example.test/sub/$id/device/push-token'),
);

final class _PartialFailureMessaging implements SubscriptionPushMessaging {
  _PartialFailureMessaging(this.delegate);

  final _FakeMessaging delegate;
  bool failTokenStream = true;

  @override
  Future<void> configure({required bool isIOS}) => delegate.configure(isIOS: isIOS);

  @override
  Future<String?> getToken() => delegate.getToken();

  @override
  Future<void> disable() => delegate.disable();

  @override
  Stream<RemoteMessage> get messages => delegate.messages;

  @override
  Stream<String> get tokens {
    if (failTokenStream) throw StateError('token stream unavailable');
    return delegate.tokens;
  }
}
