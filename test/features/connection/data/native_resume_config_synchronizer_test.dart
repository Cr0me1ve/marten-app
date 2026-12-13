import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:marten/core/crypto/profile_crypto.dart';
import 'package:marten/core/device/device_identity.dart';
import 'package:marten/features/connection/data/native_resume_config_synchronizer.dart';
import 'package:marten/features/connection/data/continuity_preference_store.dart';
import 'package:marten/features/profile/data/profile_path_resolver.dart';
import 'package:marten/features/profile/model/profile_entity.dart';
import 'package:marten/features/routing/model/destination_bypass.dart';

final class _RecordingPublisher implements NativeResumeConfigPublisher {
  _RecordingPublisher({this.storeResult = true, this.storeError, this.clearResult = true, this.onStore});

  final bool storeResult;
  final Object? storeError;
  final bool clearResult;
  final Future<void> Function(int index)? onStore;
  final List<({String path, String name, String content})> stored = [];
  int clearCalls = 0;

  @override
  Future<bool> clear() async {
    clearCalls++;
    return clearResult;
  }

  @override
  Future<bool> store({required String path, required String name}) async {
    stored.add((path: path, name: name, content: await File(path).readAsString()));
    await onStore?.call(stored.length - 1);
    if (storeError case final error?) throw error;
    return storeResult;
  }
}

String _testBase64(int seed) => base64.encode(List<int>.generate(32, (index) => (seed + index) & 0xff));

String _testBase64Url(int seed) =>
    base64Url.encode(List<int>.generate(32, (index) => (seed + index) & 0xff)).replaceAll('=', '');

String _continuityProfileConfig() => jsonEncode({
  'route': {'final': 'Selected outbound'},
  'outbounds': [
    {'type': 'direct', 'tag': 'direct'},
    {
      'type': 'vless',
      'tag': 'Selected outbound',
      'server': '198.51.100.10',
      'server_port': 443,
      'uuid': '00000000-0000-0000-0000-000000000001',
      'tls': {'enabled': true, 'server_name': 'legacy.example'},
    },
  ],
  'subscription': {
    'outbound_options': {
      'Selected outbound': {
        'continuity': {
          'version': 1,
          'mode': 'wireguard-l3',
          'carriers': ['tls-stream-v1'],
          'ip_versions': [4],
          'carrier_route': 'selected_outbound',
          'anchor_id': 'test-anchor',
          'config_id': 'test-config',
          'subscription_id': 'test-subscription',
          'device_id': 'test-device',
          'credential_id': 'test-credential',
          'endpoint': 'anchor.example:443',
          'server_name': 'anchor.example',
          'auth_key': _testBase64Url(1),
          'wireguard': {
            'private_key': _testBase64(2),
            'peer_public_key': _testBase64(3),
            'local_address': ['10.0.0.2/32'],
            'mtu': 1280,
          },
          'limits': {
            'max_packet_bytes': 1360,
            'grace_ms': 10000,
            'idle_ms': 120000,
            'queue_bytes': 0,
            'queue_packets': 0,
            'max_sessions_per_credential': 1,
            'max_backend_peers': 1,
            'max_session_ids_per_credential': 64,
            'retired_session_ms': 120000,
            'max_flows_per_peer': 256,
            'max_bytes_per_second': 16777216,
            'max_packets_per_second': 16384,
          },
        },
      },
    },
  },
});

String _twoRouteConfig() => jsonEncode({
  'outbounds': [
    {'type': 'direct', 'tag': 'direct'},
    {'type': 'vless', 'tag': 'Selected outbound', 'server': '198.51.100.10', 'server_port': 443},
    {'type': 'vless', 'tag': 'Replacement outbound', 'server': '198.51.100.11', 'server_port': 443},
  ],
});

Future<List<File>> _protectedStateFiles(Directory directory) async {
  if (!await directory.exists()) return const [];
  final result = <File>[];
  await for (final entity in directory.list(followLinks: false)) {
    if (entity is File && entity.path.split(Platform.pathSeparator).last.startsWith('.protected-route-')) {
      result.add(entity);
    }
  }
  return result;
}

void main() {
  const identity = DeviceIdentity(deviceId: 'device-id', clientSecret: 'client-secret');
  const config = '''
{
  "outbounds": [
    {"type": "direct", "tag": "direct"},
    {"type": "vless", "tag": "Selected outbound", "server": "198.51.100.10", "server_port": 443}
  ]
}
''';

  late Directory workingDirectory;
  late ProfilePathResolver paths;

  setUp(() async {
    workingDirectory = await Directory.systemTemp.createTemp('marten-native-resume-sync-test-');
    paths = ProfilePathResolver(workingDirectory);
  });

  tearDown(() async {
    if (await workingDirectory.exists()) await workingDirectory.delete(recursive: true);
  });

  ProfileEntity activeProfile() => ProfileEntity.remote(
    id: 'active-profile',
    active: true,
    name: 'Profile fallback name',
    url: 'https://example.test/subscription',
    lastUpdate: DateTime.utc(2026),
  );

  ProfileEntity appRoutingProfile({String? profileOverride}) => ProfileEntity.remote(
    id: 'active-profile',
    active: true,
    name: 'Profile fallback name',
    url: 'https://example.test/subscription',
    lastUpdate: DateTime.utc(2026),
    profileOverride: profileOverride,
  );

  Future<void> writeActiveConfig([String? content]) =>
      ProfileCrypto.encryptContentToFile(paths.file('active-profile'), content ?? config, identity.clientSecret);

  NativeResumeConfigSynchronizer synchronizer(
    _RecordingPublisher publisher, {
    bool isAndroid = true,
    Future<DeviceIdentity>? deviceIdentity,
    String? Function(ProfileEntity, List<String>)? resolveSelectedTag,
    FutureOr<String?> Function(ProfileEntity, List<String>, String)? resolveSelectedTagFromConfig,
    Future<DestinationBypass> Function(DestinationBypass)? readDestinationBypass,
    Future<bool> Function(ProfileEntity?)? isProfileCurrent,
  }) => NativeResumeConfigSynchronizer(
    profilePathResolver: paths,
    deviceIdentity: deviceIdentity ?? Future.value(identity),
    publisher: publisher,
    resolveSelectedTag: resolveSelectedTag ?? (_, tags) => tags.singleWhere((tag) => tag == 'Selected outbound'),
    resolveSelectedTagFromConfig: resolveSelectedTagFromConfig,
    readDestinationBypass: readDestinationBypass,
    isProfileCurrent: isProfileCurrent,
    isAndroid: isAndroid,
  );

  Future<void> expectNoPlaintext() async {
    final scratch = paths.tempFile('unused').parent;
    if (await scratch.exists()) {
      expect(await scratch.list().where((entry) => entry.path.contains('_native_resume_')).toList(), isEmpty);
    }
  }

  group('native snapshot publication', () {
    for (final outcome in ['success', 'rejected', 'exception']) {
      test('$outcome releases only temporary plaintext and preserves encrypted canonical bytes', () async {
        await writeActiveConfig();
        final encrypted = await paths.file('active-profile').readAsString();
        final publisher = _RecordingPublisher(
          storeResult: outcome != 'rejected',
          storeError: outcome == 'exception' ? StateError('native store failed') : null,
        );
        final result = await synchronizer(publisher).synchronize(activeProfile()).run();

        expect(result.isRight(), outcome == 'success');
        expect(publisher.clearCalls, outcome == 'success' ? 0 : 1);
        expect(publisher.stored, hasLength(1));
        final stored = publisher.stored.single;
        expect(stored.name, 'Selected outbound');
        expect(stored.content, contains('Selected outbound'));
        expect(ProfileCrypto.isEncrypted(stored.content), isFalse);
        expect(await File(stored.path).exists(), isFalse);
        expect(await paths.file('active-profile').readAsString(), encrypted);
        await expectNoPlaintext();
      });
    }

    test('legacy enabled continuity preference is migrated off and capability does not materialize', () async {
      final originalPlaintext = _continuityProfileConfig();
      await writeActiveConfig(originalPlaintext);
      final encrypted = await paths.file('active-profile').readAsString();
      await paths.directory.create(recursive: true);
      await File(
        '${paths.directory.path}/.continuity-preference.json',
      ).writeAsString(jsonEncode({'version': 1, 'enabled': true, 'revision': '00000000-0000-0000-0000-000000000001'}));
      final publisher = _RecordingPublisher();

      final result = await synchronizer(publisher).synchronize(activeProfile()).run();

      expect(result.isRight(), isTrue);
      expect((await ContinuityPreferenceStore(paths).read()).enabled, isFalse);
      expect(publisher.stored, hasLength(1));
      final snapshot = jsonDecode(publisher.stored.single.content) as Map<String, dynamic>;
      final outbounds = List<Map<String, dynamic>>.from(snapshot['outbounds'] as List);
      final selected = outbounds.singleWhere((outbound) => outbound['tag'] == 'Selected outbound');

      expect(selected['type'], 'vless');
      expect(selected['continuity'], isNull);
      expect(outbounds.any((outbound) => outbound['type'] == 'wireguard'), isFalse);
      expect(snapshot['subscription'], isNull);
      expect(ProfileCrypto.isEncrypted(publisher.stored.single.content), isFalse);
      expect(await paths.file('active-profile').readAsString(), encrypted);
      expect(await File(publisher.stored.single.path).exists(), isFalse);
      await expectNoPlaintext();
    });

    test('native snapshot stays legacy when an encrypted profile has no continuity metadata', () async {
      await writeActiveConfig();
      final publisher = _RecordingPublisher();

      final result = await synchronizer(publisher).synchronize(activeProfile()).run();

      expect(result.isRight(), isTrue);
      final snapshot = jsonDecode(publisher.stored.single.content) as Map<String, dynamic>;
      final outbounds = List<Map<String, dynamic>>.from(snapshot['outbounds'] as List);
      final selected = outbounds.singleWhere((outbound) => outbound['tag'] == 'Selected outbound');

      expect(selected['type'], 'vless');
      expect(selected['server'], '198.51.100.10');
      expect(outbounds.where((outbound) => outbound['type'] == 'wireguard'), isEmpty);
      expect(snapshot['subscription'], isNull);
    });

    test('native snapshot stamps the merged destination policy and strips source metadata', () async {
      final rawConfig = jsonEncode({
        'route': {
          'final': 'Selected outbound',
          'marten_destination_bypass': {
            'domains': ['stale.example'],
            'ip_cidrs': ['192.0.2.0/24'],
          },
        },
        'outbounds': [
          {'type': 'direct', 'tag': 'direct'},
          {'type': 'vless', 'tag': 'Selected outbound', 'server': '198.51.100.10', 'server_port': 443},
        ],
        'split_tunnel': {
          'bypass_domains': ['subscription.example'],
          'bypass_subnets': ['2001:db8::1234/64'],
        },
        'subscription': {'name': 'Server profile'},
      });
      await writeActiveConfig(rawConfig);
      final publisher = _RecordingPublisher();
      var callbackCount = 0;
      final receivedSubscriptionPolicies = <({List<String> domains, List<String> ipCidrs})>[];
      final service = synchronizer(
        publisher,
        readDestinationBypass: (subscriptionBypass) async {
          callbackCount++;
          expect(subscriptionBypass.domains, ['subscription.example']);
          expect(subscriptionBypass.ipCidrs, ['2001:db8::/64']);
          receivedSubscriptionPolicies.add((domains: subscriptionBypass.domains, ipCidrs: subscriptionBypass.ipCidrs));
          return DestinationBypass(
            domains: ['local.example', ...subscriptionBypass.domains],
            ipCidrs: ['198.51.100.7', ...subscriptionBypass.ipCidrs],
          );
        },
      );

      final result = await service.synchronize(activeProfile()).run();

      expect(result.isRight(), isTrue);
      expect(callbackCount, 2, reason: 'snapshot admission must re-read local preferences after initial preparation');
      expect(receivedSubscriptionPolicies, hasLength(2));
      final snapshot = jsonDecode(publisher.stored.single.content) as Map<String, dynamic>;
      final route = snapshot['route'] as Map<String, dynamic>;
      expect(route['final'], 'Selected outbound');
      expect(route['marten_destination_bypass'], {
        'domains': ['local.example', 'subscription.example'],
        'ip_cidrs': ['198.51.100.7', '2001:db8::/64'],
        'android_apps': {'include': <String>[], 'exclude': <String>[]},
      });
      expect(snapshot, isNot(contains('split_tunnel')));
      expect(snapshot, isNot(contains('subscription')));
    });

    test('explicitly empty destination snapshot overwrites a stale snapshot in the profile', () async {
      final rawConfig = jsonEncode({
        'route': {
          'final': 'Selected outbound',
          'marten_destination_bypass': {
            'domains': ['stale.example'],
            'ip_cidrs': ['192.0.2.0/24'],
          },
        },
        'outbounds': [
          {'type': 'direct', 'tag': 'direct'},
          {'type': 'vless', 'tag': 'Selected outbound', 'server': '198.51.100.10', 'server_port': 443},
        ],
      });
      await writeActiveConfig(rawConfig);
      final publisher = _RecordingPublisher();

      final result = await synchronizer(
        publisher,
        readDestinationBypass: (_) async => const DestinationBypass(),
      ).synchronize(activeProfile()).run();

      expect(result.isRight(), isTrue);
      final snapshot = jsonDecode(publisher.stored.single.content) as Map<String, dynamic>;
      expect((snapshot['route'] as Map<String, dynamic>)['marten_destination_bypass'], {
        'domains': <String>[],
        'ip_cidrs': <String>[],
        'android_apps': {'include': <String>[], 'exclude': <String>[]},
      });
    });

    test('headless sync republishes canonical Android app bypass edits for the same profile', () async {
      final profile = appRoutingProfile(
        profileOverride: jsonEncode({
          'include-package': ['com.example.legacy.include'],
          'exclude-package': ['com.example.legacy.exclude'],
        }),
      );
      final publisher = _RecordingPublisher();

      Future<Map<String, dynamic>> syncAndRead(String rawConfig, {ProfileEntity? currentProfile}) async {
        await writeActiveConfig(rawConfig);
        final result = await synchronizer(publisher).synchronize(currentProfile ?? profile).run();
        expect(result.isRight(), isTrue);
        expect(publisher.clearCalls, 0);
        final snapshot = jsonDecode(publisher.stored.last.content) as Map<String, dynamic>;
        final route = snapshot['route'] as Map<String, dynamic>;
        return route['marten_destination_bypass'] as Map<String, dynamic>;
      }

      String config({Object? bypassApps, bool includeBypassApps = true}) => jsonEncode({
        'route': {
          'final': 'Selected outbound',
          'marten_destination_bypass': {
            'domains': ['stale.example'],
            'ip_cidrs': ['192.0.2.0/24'],
            'android_apps': {
              'include': ['com.stale.include'],
              'exclude': ['com.stale.exclude'],
            },
          },
        },
        'outbounds': [
          {'type': 'direct', 'tag': 'direct'},
          {'type': 'vless', 'tag': 'Selected outbound', 'server': '198.51.100.10', 'server_port': 443},
        ],
        'split_tunnel': {if (includeBypassApps) 'bypass_apps': bypassApps},
      });

      var bypass = await syncAndRead(config(bypassApps: ['com.example.subscription.exclude']));
      expect(bypass['android_apps'], {
        'include': ['com.example.legacy.include'],
        'exclude': ['com.example.subscription.exclude'],
      });

      // A canonical empty list is a removal marker and overrides an older
      // profile override that still contains an exclusion.
      bypass = await syncAndRead(config(bypassApps: const <String>[]));
      expect(bypass['android_apps'], {
        'include': ['com.example.legacy.include'],
        'exclude': <String>[],
      });

      // When the canonical field is absent, the current legacy override remains
      // the compatibility source until that override is removed too.
      bypass = await syncAndRead(config(includeBypassApps: false));
      expect(bypass['android_apps'], {
        'include': ['com.example.legacy.include'],
        'exclude': ['com.example.legacy.exclude'],
      });

      // With both sources removed, the prepared route must explicitly replace
      // stale native app lists with empty lists.
      bypass = await syncAndRead(config(includeBypassApps: false), currentProfile: appRoutingProfile());
      expect(bypass['android_apps'], {'include': <String>[], 'exclude': <String>[]});
      expect(publisher.stored, hasLength(4));
    });

    test('changed destination policy during preparation prevents publishing a stale snapshot', () async {
      await writeActiveConfig();
      var readCount = 0;
      final publisher = _RecordingPublisher();
      final service = synchronizer(
        publisher,
        readDestinationBypass: (_) async {
          readCount++;
          return readCount == 1
              ? const DestinationBypass(domains: ['first.example'])
              : const DestinationBypass(domains: ['second.example']);
        },
      );

      final result = await service.synchronize(activeProfile()).run();

      expect(result.isRight(), isTrue);
      expect(readCount, 2);
      expect(publisher.stored, isEmpty, reason: 'the pre-read policy no longer matches the latest settings');
      expect(publisher.clearCalls, 0);
      await expectNoPlaintext();
    });

    test('headless sync with continuity OFF publishes ordinary config without creating a protected anchor', () async {
      await writeActiveConfig(_continuityProfileConfig());
      await ContinuityPreferenceStore(paths).update(false, beforeCommit: () async {});
      final publisher = _RecordingPublisher();

      final result = await synchronizer(publisher).synchronize(activeProfile()).run();

      expect(result.isRight(), isTrue);
      expect(publisher.stored, hasLength(1));
      final snapshot = jsonDecode(publisher.stored.single.content) as Map<String, dynamic>;
      final outbounds = List<Map<String, dynamic>>.from(snapshot['outbounds'] as List);
      final selected = outbounds.singleWhere((outbound) => outbound['tag'] == 'Selected outbound');
      expect(selected['type'], 'vless');
      expect(selected.containsKey('continuity'), isFalse);
      expect(outbounds.any((outbound) => outbound['type'] == 'wireguard'), isFalse);
      expect(await _protectedStateFiles(paths.directory), isEmpty);
      expect(publisher.clearCalls, 0);
    });

    for (final clearAccepted in [true, false]) {
      test('no active profile forwards native clear outcome=$clearAccepted', () async {
        final publisher = _RecordingPublisher(clearResult: clearAccepted);
        final result = await synchronizer(publisher).synchronize(null).run();
        expect(result.isRight(), clearAccepted);
        expect(publisher.clearCalls, 1);
        expect(publisher.stored, isEmpty);
        await expectNoPlaintext();
      });
    }

    test('missing canonical config fails closed and clears stale native state', () async {
      final publisher = _RecordingPublisher();
      final result = await synchronizer(publisher).synchronize(activeProfile()).run();
      expect(result.isLeft(), isTrue);
      expect(publisher.stored, isEmpty);
      expect(publisher.clearCalls, 1);
      await expectNoPlaintext();
    });

    test('failed stale-state cleanup cannot turn a rejected store into success', () async {
      await writeActiveConfig();
      final publisher = _RecordingPublisher(storeResult: false, clearResult: false);
      final result = await synchronizer(publisher).synchronize(activeProfile()).run();
      expect(result.isLeft(), isTrue);
      expect(publisher.clearCalls, 1);
      await expectNoPlaintext();
    });

    test('overlapping same-profile handoffs serialize publication and own independent plaintext leases', () async {
      await writeActiveConfig();
      final firstEntered = Completer<void>();
      final secondEntered = Completer<void>();
      final releases = [Completer<void>(), Completer<void>()];
      final publisher = _RecordingPublisher(
        onStore: (index) async {
          if (index == 0) firstEntered.complete();
          if (index == 1) secondEntered.complete();
          await releases[index].future;
        },
      );
      addTearDown(() {
        for (final release in releases) {
          if (!release.isCompleted) release.complete();
        }
      });
      final service = synchronizer(publisher);
      final pending = [service.synchronize(activeProfile()).run(), service.synchronize(activeProfile()).run()];
      addTearDown(() async {
        for (final release in releases) {
          if (!release.isCompleted) release.complete();
        }
        await Future.wait(pending);
      });
      await firstEntered.future;
      expect(publisher.stored, hasLength(1));
      final firstPath = publisher.stored.single.path;
      expect(await File(firstPath).exists(), isTrue);
      expect(secondEntered.isCompleted, isFalse, reason: 'the profile writer lease keeps publication serialized');

      releases.first.complete();
      expect((await Future.any(pending)).isRight(), isTrue);
      await secondEntered.future;
      expect(publisher.stored, hasLength(2));
      final secondPath = publisher.stored.last.path;
      expect(firstPath, isNot(secondPath));
      expect(await File(firstPath).exists(), isFalse);
      expect(
        await File(secondPath).exists(),
        isTrue,
        reason: 'a prior handoff cannot remove the next operation’s lease',
      );

      releases.last.complete();
      for (final result in await Future.wait(pending)) {
        expect(result.isRight(), isTrue);
      }
      expect(await File(secondPath).exists(), isFalse);
      expect(publisher.clearCalls, 0);
      await expectNoPlaintext();
    });
  });

  group('platform and generation admission', () {
    test('non-Android synchronization never touches native state or requires a config', () async {
      final publisher = _RecordingPublisher();
      for (final profile in [null, activeProfile()]) {
        expect((await synchronizer(publisher, isAndroid: false).synchronize(profile).run()).isRight(), isTrue);
      }
      expect(publisher.clearCalls, 0);
      expect(publisher.stored, isEmpty);
    });

    test('already stale work cannot clear or publish successor state', () async {
      await writeActiveConfig();
      final publisher = _RecordingPublisher();
      for (final profile in [null, activeProfile()]) {
        expect((await synchronizer(publisher).synchronize(profile, isCurrent: () => false).run()).isRight(), isTrue);
      }
      expect(publisher.clearCalls, 0);
      expect(publisher.stored, isEmpty);
      await expectNoPlaintext();
    });

    test('generation invalidated during config preparation removes plaintext without native writes', () async {
      await writeActiveConfig();
      var current = true;
      final publisher = _RecordingPublisher();
      final service = synchronizer(
        publisher,
        resolveSelectedTag: (_, tags) {
          current = false;
          return tags.single;
        },
      );
      expect((await service.synchronize(activeProfile(), isCurrent: () => current).run()).isRight(), isTrue);
      expect(current, isFalse, reason: 'the test must reach preparation before cancellation');
      expect(publisher.stored, isEmpty);
      expect(publisher.clearCalls, 0);
      await expectNoPlaintext();
    });

    test(
      'a stale active-profile snapshot skips successful native publication without clearing its successor',
      () async {
        await writeActiveConfig();
        final publisher = _RecordingPublisher();
        final checkedProfiles = <ProfileEntity?>[];
        final service = synchronizer(
          publisher,
          isProfileCurrent: (profile) async {
            checkedProfiles.add(profile);
            return false;
          },
        );

        final result = await service.synchronize(activeProfile()).run();

        expect(result.isRight(), isTrue);
        expect(checkedProfiles, hasLength(1));
        expect(checkedProfiles.single?.id, 'active-profile');
        expect(publisher.stored, isEmpty);
        expect(publisher.clearCalls, 0);
        await expectNoPlaintext();
      },
    );

    test('a changed encrypted source snapshot skips publication while the same profile stays active', () async {
      await writeActiveConfig();
      var replaced = false;
      final publisher = _RecordingPublisher();
      final service = synchronizer(
        publisher,
        isProfileCurrent: (profile) async {
          expect(profile?.id, 'active-profile');
          if (!replaced) {
            replaced = true;
            await writeActiveConfig(
              jsonEncode({
                'outbounds': [
                  {'type': 'direct', 'tag': 'direct'},
                  {'type': 'vless', 'tag': 'Replacement', 'server': '198.51.100.11', 'server_port': 443},
                ],
              }),
            );
          }
          return true;
        },
      );

      final result = await service.synchronize(activeProfile()).run();

      expect(result.isRight(), isTrue);
      expect(replaced, isTrue, reason: 'the test must change the encrypted source during final admission');
      expect(publisher.stored, isEmpty);
      expect(publisher.clearCalls, 0);
      await expectNoPlaintext();
    });

    test('a changed selected route before final admission skips successful publication', () async {
      await writeActiveConfig(_twoRouteConfig());
      final publisher = _RecordingPublisher();
      var selectionReads = 0;
      final service = synchronizer(
        publisher,
        resolveSelectedTagFromConfig: (_, tags, rawConfig) {
          expect(tags, containsAll(['Selected outbound', 'Replacement outbound']));
          expect(rawConfig, _twoRouteConfig());
          selectionReads++;
          return selectionReads == 1 ? 'Selected outbound' : 'Replacement outbound';
        },
      );

      final result = await service.synchronize(activeProfile()).run();

      expect(result.isRight(), isTrue);
      expect(selectionReads, 2);
      expect(publisher.stored, isEmpty);
      expect(publisher.clearCalls, 0);
      await expectNoPlaintext();
    });

    test('a changed selected route after store failure skips stale native cleanup', () async {
      await writeActiveConfig(_twoRouteConfig());
      var selectedTag = 'Selected outbound';
      final publisher = _RecordingPublisher(
        storeResult: false,
        onStore: (_) async {
          selectedTag = 'Replacement outbound';
        },
      );
      final service = synchronizer(publisher, resolveSelectedTagFromConfig: (_, tags, _) => selectedTag);

      final result = await service.synchronize(activeProfile()).run();

      expect(result.isLeft(), isTrue);
      expect(publisher.stored, hasLength(1));
      expect(publisher.clearCalls, 0);
      await expectNoPlaintext();
    });

    test('a stale publication failure cannot clear native state owned by the successor profile', () async {
      await writeActiveConfig();
      var activeSnapshotCurrent = true;
      final publisher = _RecordingPublisher(storeResult: false, onStore: (_) async => activeSnapshotCurrent = false);
      final service = synchronizer(
        publisher,
        isProfileCurrent: (profile) async => profile?.id == 'active-profile' && activeSnapshotCurrent,
      );

      final result = await service.synchronize(activeProfile()).run();

      expect(result.isLeft(), isTrue);
      expect(publisher.stored, hasLength(1));
      expect(publisher.clearCalls, 0);
      await expectNoPlaintext();
    });

    test('a destination policy change during a failed publication prevents stale cleanup', () async {
      await writeActiveConfig();
      var currentBypass = const DestinationBypass(domains: ['before.example']);
      var bypassReads = 0;
      final publisher = _RecordingPublisher(
        storeError: StateError('native publication failed'),
        onStore: (_) async {
          currentBypass = const DestinationBypass(domains: ['after.example']);
        },
      );
      final service = synchronizer(
        publisher,
        readDestinationBypass: (_) async {
          bypassReads++;
          return currentBypass;
        },
      );

      final result = await service.synchronize(activeProfile()).run();

      expect(result.isLeft(), isTrue);
      expect(bypassReads, 3, reason: 'failure cleanup must re-read the latest destination policy');
      expect(publisher.stored, hasLength(1));
      expect(
        publisher.clearCalls,
        0,
        reason: 'failure cleanup must not erase state after the destination bypass policy changes',
      );
      await expectNoPlaintext();
    });

    test('an empty-profile clear checks that no successor profile became active', () async {
      final publisher = _RecordingPublisher();
      final checkedProfiles = <ProfileEntity?>[];
      final service = synchronizer(
        publisher,
        isProfileCurrent: (profile) async {
          checkedProfiles.add(profile);
          return false;
        },
      );

      final result = await service.synchronize(null).run();

      expect(result.isRight(), isTrue);
      expect(checkedProfiles, [null]);
      expect(publisher.clearCalls, 0);
      expect(publisher.stored, isEmpty);
    });
  });
}
