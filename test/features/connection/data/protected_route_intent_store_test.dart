import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:marten/features/connection/data/continuity_config.dart';
import 'package:marten/features/connection/data/continuity_preference_store.dart';
import 'package:marten/features/connection/data/protected_route_intent_store.dart';
import 'package:marten/features/connection/data/selected_connection_plan.dart';
import 'package:marten/features/profile/data/profile_path_resolver.dart';

const _selectedTag = 'runtime-selected';
const _sourceTag = 'publisher-source-selected';
const _optionsTag = 'subscription-option-selected';
const _legacyUuid = '00000000-0000-0000-0000-000000000001';
const _explicitOptInForIntentPlanTests = ContinuityPreference(enabled: true, revision: 'test-explicit-opt-in');

String _base64Key(int seed) => base64.encode(List<int>.generate(32, (index) => (seed + index) & 0xff));

String _base64UrlKey(int seed) =>
    base64Url.encode(List<int>.generate(32, (index) => (seed + index) & 0xff)).replaceAll('=', '');

Map<String, dynamic> _validCapability({int keySeed = 1, String? expiresAt}) => {
  'version': 1,
  'mode': 'wireguard-l3',
  'carriers': ['tls-stream-v1'],
  'ip_versions': [4],
  'carrier_route': 'selected_outbound',
  'anchor_id': 'anchor-test-id',
  'config_id': 'config-test-id',
  'subscription_id': 'subscription-test-id',
  'device_id': 'device-test-id',
  'credential_id': 'credential-test-id',
  'endpoint': 'anchor.example:443',
  'server_name': 'anchor.example',
  'auth_key': _base64UrlKey(keySeed),
  'outbound_tag': _sourceTag,
  if (expiresAt != null) 'authorization_expires_at': expiresAt,
  'wireguard': {
    'private_key': _base64Key(2),
    'peer_public_key': _base64Key(3),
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
};

Map<String, dynamic> _coreConfig({String server = 'selected.example', String selectedType = 'vless'}) => {
  'route': {'final': _selectedTag},
  'outbounds': [
    {
      'type': selectedType,
      'tag': _selectedTag,
      'server': server,
      'server_port': 443,
      'uuid': _legacyUuid,
      'tls': {'enabled': true, 'server_name': server, 'insecure': false},
    },
    {'type': 'direct', 'tag': 'direct'},
  ],
};

String _metadata(Object? continuity) => jsonEncode({
  'subscription': {
    'outbound_options': {
      _optionsTag: {if (continuity != null) 'continuity': continuity},
    },
  },
});

Future<SelectedConnectionPlan> _plan({
  String profileId = 'profile-a',
  int generation = 1,
  String server = 'selected.example',
  String selectedType = 'vless',
  bool protectedRoute = true,
  int keySeed = 1,
  String? expiresAt,
  Object? capability,
  String sourceId = 'stable-source-id',
  String? origin,
  ContinuityPreference continuityPreference = _explicitOptInForIntentPlanTests,
}) => SelectedConnectionPlan.resolve(
  profileId: profileId,
  generation: generation,
  coreConfig: jsonEncode(_coreConfig(server: server, selectedType: selectedType)),
  metadataContent: _metadata(
    capability ?? (protectedRoute ? _validCapability(keySeed: keySeed, expiresAt: expiresAt) : null),
  ),
  selectedTag: _selectedTag,
  origin: origin,
  sourceTag: _sourceTag,
  optionsTag: _optionsTag,
  sourceId: sourceId,
  now: DateTime.utc(2026, 11, 5),
  continuityPreference: continuityPreference,
);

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
  late Directory root;
  late ProfilePathResolver paths;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('protected-route-intent-test-');
    paths = ProfilePathResolver(root);
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  group('protected route intent store', () {
    test('default OFF accepts ordinary use without persisting optional protection metadata', () async {
      final ordinary = await _plan(capability: true, continuityPreference: const ContinuityPreference());

      expect(ordinary.isProtected, isFalse);
      await ProtectedRouteIntentStore(paths).validateAndAccept(ordinary);
      expect(await _protectedStateFiles(paths.directory), isEmpty);
    });

    test('rejects a protected plan without a current enabled preference', () async {
      final protectedPlan = await _plan();
      expect(protectedPlan.isProtected, isTrue);

      await expectLater(
        ProtectedRouteIntentStore(paths).validateAndAccept(protectedPlan),
        throwsA(
          isA<ContinuityUnavailableException>().having((error) => error.reason, 'reason', ContinuityRefusal.binding),
        ),
      );
      expect(await _protectedStateFiles(paths.directory), isEmpty);
    });

    test('legacy ON re-read migrates to OFF and invalidates an OFF plan prepared before the migration', () async {
      final preferences = ContinuityPreferenceStore(paths);
      final disabled = await preferences.read();
      final staleOrdinary = await _plan(protectedRoute: false, continuityPreference: disabled);
      await preferences.update(true, beforeCommit: () async {});

      var published = false;
      await expectLater(
        ProtectedRouteIntentStore(paths).usePlan(
          staleOrdinary,
          operation: () async {
            published = true;
          },
        ),
        throwsA(
          isA<ContinuityUnavailableException>().having((error) => error.reason, 'reason', ContinuityRefusal.binding),
        ),
      );
      expect(published, isFalse);
      expect((await preferences.read()).enabled, isFalse);
      expect(await _protectedStateFiles(paths.directory), isEmpty);
    });

    group(
      'protected-mode intent persistence when explicitly enabled',
      () {
        test('persists only digests and survives store recreation and authorization refresh', () async {
          final initial = await _plan(expiresAt: '2026-12-01T00:00:00Z');
          final refreshed = await _plan(generation: 2, expiresAt: '2026-12-02T00:00:00Z');
          final firstStore = ProtectedRouteIntentStore(paths);
          await firstStore.validateAndAccept(initial);

          final secondStore = ProtectedRouteIntentStore(paths);
          await secondStore.validateAndAccept(refreshed);

          expect(refreshed.routeIdentity, initial.routeIdentity);
          expect(refreshed.securityIdentity, initial.securityIdentity);
          final stateFiles = await _protectedStateFiles(paths.directory);
          expect(stateFiles, hasLength(1));
          final state = jsonDecode(await stateFiles.single.readAsString()) as Map<String, dynamic>;
          expect(state['required'], isTrue);
          expect(state['route'], initial.routeIdentity);
          expect(state['security'], initial.securityIdentity);
          final contents = await stateFiles.single.readAsString();
          expect(contents, isNot(contains(_base64UrlKey(1))));
          expect(contents, isNot(contains(_base64Key(2))));
          expect(contents, isNot(contains('anchor.example')));
        });

        test('blocks automatic removal or security replacement until an explicit choice', () async {
          final original = await _plan();
          final store = ProtectedRouteIntentStore(paths);
          await store.validateAndAccept(original);

          await expectLater(
            store.validateAndAccept(await _plan(protectedRoute: false)),
            throwsA(
              isA<ContinuityUnavailableException>().having(
                (error) => error.reason,
                'reason',
                ContinuityRefusal.removed,
              ),
            ),
          );
          await expectLater(
            store.validateAndAccept(await _plan(server: 'replacement.example')),
            throwsA(
              isA<ContinuityUnavailableException>().having(
                (error) => error.reason,
                'reason',
                ContinuityRefusal.identityChanged,
              ),
            ),
          );

          final replacement = await _plan(server: 'replacement.example');
          await store.acceptExplicitChoice(replacement);
          await ProtectedRouteIntentStore(paths).validateAndAccept(replacement);

          final ordinaryChoice = await _plan(protectedRoute: false);
          await store.acceptExplicitChoice(ordinaryChoice);
          await ProtectedRouteIntentStore(paths).validateAndAccept(ordinaryChoice);

          final futureVersionChoice = await _plan(capability: {'version': 2, 'future': 'opaque'});
          expect(futureVersionChoice.isProtected, isFalse);
          await store.acceptExplicitChoice(futureVersionChoice);
          await ProtectedRouteIntentStore(paths).validateAndAccept(futureVersionChoice);
        });

        test('OFF permits ordinary use while retaining protected intent for re-enable', () async {
          final protected = await _plan();
          final intents = ProtectedRouteIntentStore(paths);
          await intents.validateAndAccept(protected);
          final beforeFiles = await _protectedStateFiles(paths.directory);
          final beforeState = jsonDecode(await beforeFiles.single.readAsString()) as Map<String, dynamic>;

          final preferences = ContinuityPreferenceStore(paths);
          final disabled = await preferences.update(false, beforeCommit: () async {});
          final ordinaryWhileOff = await _plan(protectedRoute: false, continuityPreference: disabled);
          await intents.validateAndAccept(ordinaryWhileOff);

          final afterOffFiles = await _protectedStateFiles(paths.directory);
          final afterOffState = jsonDecode(await afterOffFiles.single.readAsString()) as Map<String, dynamic>;
          expect(
            afterOffState,
            beforeState,
            reason: 'opt-out temporarily suspends the sticky check without erasing it',
          );

          final enabled = await preferences.update(true, beforeCommit: () async {});
          final ordinaryAfterReenable = await _plan(protectedRoute: false, continuityPreference: enabled);
          await expectLater(
            intents.validateAndAccept(ordinaryAfterReenable),
            throwsA(
              isA<ContinuityUnavailableException>().having(
                (error) => error.reason,
                'reason',
                ContinuityRefusal.removed,
              ),
            ),
          );
          final afterOnFiles = await _protectedStateFiles(paths.directory);
          expect(jsonDecode(await afterOnFiles.single.readAsString()), beforeState);
        });

        test('rejects automatic origin migration for an otherwise identical protected route', () async {
          final store = ProtectedRouteIntentStore(paths);
          final original = await _plan(origin: 'https://subscription-one.example');
          final migrated = await _plan(origin: 'https://subscription-two.example');
          await store.validateAndAccept(original);

          expect(migrated.profileId, original.profileId);
          expect(migrated.selectedTag, original.selectedTag);
          expect(migrated.securityIdentity, original.securityIdentity);
          expect(migrated.routeIdentity, isNot(original.routeIdentity));
          await expectLater(
            store.validateAndAccept(migrated),
            throwsA(
              isA<ContinuityUnavailableException>().having(
                (error) => error.reason,
                'reason',
                ContinuityRefusal.identityChanged,
              ),
            ),
          );
        });

        test('keeps previously protected intent for valid descriptors on unsupported route types', () async {
          final store = ProtectedRouteIntentStore(paths);
          await store.validateAndAccept(await _plan());

          for (final type in const ['wireguard', 'amneziawg', 'icmp']) {
            final unsupported = await _plan(selectedType: type);
            expect(unsupported.isProtected, isFalse, reason: type);
            await expectLater(
              store.validateAndAccept(unsupported),
              throwsA(
                isA<ContinuityUnavailableException>().having(
                  (error) => error.reason,
                  'reason',
                  ContinuityRefusal.removed,
                ),
              ),
              reason: type,
            );
          }
        });

        test('scopes protected intent to its profile ID', () async {
          await ProtectedRouteIntentStore(paths).validateAndAccept(await _plan(profileId: 'protected-profile'));

          await ProtectedRouteIntentStore(
            paths,
          ).validateAndAccept(await _plan(profileId: 'ordinary-profile', protectedRoute: false));

          expect(await _protectedStateFiles(paths.directory), hasLength(1));
        });

        test('does not publish protected intent when the plan is stale', () async {
          final plan = await _plan();

          await ProtectedRouteIntentStore(paths).validateAndAccept(plan, isCurrent: () => false);

          expect(await _protectedStateFiles(paths.directory), isEmpty);
        });

        test('fails closed on corrupted intent state, including an explicit choice', () async {
          await ProtectedRouteIntentStore(paths).validateAndAccept(await _plan());
          final stateFile = (await _protectedStateFiles(paths.directory)).single;
          await stateFile.writeAsString('{"version":1,"required":true,"route":"bad"}');
          final store = ProtectedRouteIntentStore(paths);

          await expectLater(
            store.validateAndAccept(await _plan()),
            throwsA(
              isA<ContinuityUnavailableException>().having(
                (error) => error.reason,
                'reason',
                ContinuityRefusal.binding,
              ),
            ),
          );
          await expectLater(
            store.acceptExplicitChoice(await _plan(protectedRoute: false)),
            throwsA(isA<ContinuityUnavailableException>()),
          );
        });

        test('serializes concurrent accepts from independent store instances', () async {
          final plan = await _plan();
          final firstStore = ProtectedRouteIntentStore(paths);
          final secondStore = ProtectedRouteIntentStore(paths);

          await Future.wait([firstStore.validateAndAccept(plan), secondStore.validateAndAccept(plan)]);

          final stateFiles = await _protectedStateFiles(paths.directory);
          expect(stateFiles, hasLength(1));
          final state = jsonDecode(await stateFiles.single.readAsString()) as Map<String, dynamic>;
          expect(state['required'], isTrue);
          expect(state['route'], plan.routeIdentity);
          expect(state['security'], plan.securityIdentity);
        });
      },
      skip:
          'Continuity is intentionally disabled in this build. The production store always migrates persisted ON to OFF and has no test injection seam; retain these safety cases for re-enabling the feature.',
    );
  });
}
