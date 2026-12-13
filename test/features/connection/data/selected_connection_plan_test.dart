import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:marten/features/connection/data/continuity_config.dart';
import 'package:marten/features/connection/data/continuity_preference_store.dart';
import 'package:marten/features/connection/data/selected_connection_plan.dart';

const _selectedTag = 'runtime-selected';
const _sourceTag = 'publisher-source-selected';
const _optionsTag = 'subscription-option-selected';
const _legacyUuid = '00000000-0000-0000-0000-000000000001';
const _explicitOptInForPlanUnitTests = ContinuityPreference(enabled: true, revision: 'test-explicit-opt-in');

String _base64Key(int seed) => base64.encode(List<int>.generate(32, (index) => (seed + index) & 0xff));

String _base64UrlKey(int seed) =>
    base64Url.encode(List<int>.generate(32, (index) => (seed + index) & 0xff)).replaceAll('=', '');

Map<String, dynamic> _validCapability({
  int keySeed = 1,
  String? outboundTag,
  String? expiresAt,
  String? runtimeReadyUntil,
}) => {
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
  'description': 'Display only',
  'display_name': 'Continuity test route',
  'auth_key': _base64UrlKey(keySeed),
  if (outboundTag != null) 'outbound_tag': outboundTag,
  if (expiresAt != null) 'authorization_expires_at': expiresAt,
  if (runtimeReadyUntil != null) 'runtime_ready_until': runtimeReadyUntil,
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

Map<String, dynamic> _coreConfig({
  String selectedType = 'vless',
  String selectedServer = 'selected.example',
  String selectedTag = _selectedTag,
  String? helperTag,
}) => {
  'route': {'final': selectedTag},
  'outbounds': [
    {
      'type': selectedType,
      'tag': selectedTag,
      'server': selectedServer,
      'server_port': 443,
      'uuid': _legacyUuid,
      'tls': {'enabled': true, 'server_name': selectedServer, 'insecure': false},
      if (helperTag != null) 'detour': helperTag,
    },
    if (helperTag != null) {'type': 'socks', 'tag': helperTag, 'server': 'helper.example', 'server_port': 1080},
    {
      'type': 'vless',
      'tag': 'other-runtime-route',
      'server': 'other.example',
      'server_port': 443,
      'uuid': _legacyUuid,
      'tls': {'enabled': true, 'server_name': 'other.example', 'insecure': false},
    },
    {'type': 'direct', 'tag': 'direct'},
  ],
};

String _metadata(Object? continuity, {String label = 'Primary route', String optionsTag = _optionsTag}) => jsonEncode({
  'subscription': {
    'name': label,
    'outbound_options': {
      optionsTag: {if (continuity != null) 'continuity': continuity},
    },
  },
});

Future<SelectedConnectionPlan> _resolve({
  String profileId = 'profile-a',
  int generation = 1,
  Map<String, dynamic>? core,
  String? metadata,
  String selectedTag = _selectedTag,
  String? origin,
  String? sourceTag = _sourceTag,
  String? optionsTag = _optionsTag,
  String? sourceId = 'stable-source-id',
  bool ambiguous = false,
  DateTime? now,
  // This helper exercises the dormant protected-plan algorithm directly.
  // Production callers pass the persisted preference, whose current default is OFF.
  ContinuityPreference continuityPreference = _explicitOptInForPlanUnitTests,
}) => SelectedConnectionPlan.resolve(
  profileId: profileId,
  generation: generation,
  coreConfig: jsonEncode(core ?? _coreConfig(selectedTag: selectedTag)),
  metadataContent: metadata ?? _metadata(_validCapability(outboundTag: _sourceTag)),
  selectedTag: selectedTag,
  origin: origin,
  sourceTag: sourceTag,
  optionsTag: optionsTag,
  sourceId: sourceId,
  ambiguous: ambiguous,
  now: now,
  continuityPreference: continuityPreference,
);

Map<String, dynamic> _decode(String content) => jsonDecode(content) as Map<String, dynamic>;

void main() {
  group('selected connection plan', () {
    test('defaults to ordinary mode without parsing optional continuity metadata', () async {
      final plan = await SelectedConnectionPlan.resolve(
        profileId: 'profile-a',
        generation: 1,
        coreConfig: jsonEncode(_coreConfig()),
        metadataContent: _metadata(true),
        selectedTag: _selectedTag,
        sourceTag: _sourceTag,
        optionsTag: _optionsTag,
        sourceId: 'stable-source-id',
        now: DateTime.utc(2026, 11, 5),
      );
      final outbounds = List<Map<String, dynamic>>.from(_decode(plan.preparedConfig)['outbounds'] as List);

      expect(plan.continuityPreference.enabled, isFalse);
      expect(plan.isProtected, isFalse);
      expect(outbounds.any((outbound) => outbound['type'] == 'wireguard'), isFalse);
      expect(outbounds.any((outbound) => outbound.containsKey('continuity')), isFalse);
    });

    test('maps publisher source tag to the selected runtime tag and overlays only that route', () async {
      final coreConfig = jsonEncode(_coreConfig());
      final metadataContent = _metadata(_validCapability(outboundTag: _sourceTag));
      final originalCore = jsonDecode(coreConfig);
      final originalMetadata = jsonDecode(metadataContent);

      final plan = await SelectedConnectionPlan.resolve(
        profileId: 'profile-a',
        generation: 7,
        coreConfig: coreConfig,
        metadataContent: metadataContent,
        selectedTag: _selectedTag,
        sourceTag: _sourceTag,
        optionsTag: _optionsTag,
        sourceId: 'stable-source-id',
        now: DateTime.utc(2026, 11, 5),
        continuityPreference: _explicitOptInForPlanUnitTests,
      );
      final prepared = _decode(plan.preparedConfig);
      final outbounds = List<Map<String, dynamic>>.from(prepared['outbounds'] as List);
      final overlays = outbounds.where((outbound) => outbound['type'] == 'wireguard').toList();

      expect(plan.profileId, 'profile-a');
      expect(plan.generation, 7);
      expect(plan.selectedTag, _selectedTag);
      expect(plan.isProtected, isTrue);
      expect(overlays, hasLength(1));
      expect(overlays.single['tag'], _selectedTag);
      expect((overlays.single['continuity'] as Map<String, dynamic>)['local_profile_binding'], plan.routeIdentity);
      expect(outbounds.where((outbound) => outbound['tag'] == _selectedTag), hasLength(1));
      expect(
        outbounds.where((outbound) => outbound['tag'] == 'other-runtime-route' && outbound['type'] == 'wireguard'),
        isEmpty,
      );
      expect(prepared['subscription'], isNull);
      expect(jsonDecode(coreConfig), originalCore, reason: 'resolving must not rewrite the canonical core config');
      expect(jsonDecode(metadataContent), originalMetadata, reason: 'resolving must not rewrite subscription metadata');
    });

    test('allows metadata and authorization refreshes without changing route or security identities', () async {
      final now = DateTime.utc(2026, 11, 5);
      final first = await _resolve(
        metadata: _metadata(_validCapability(keySeed: 5, expiresAt: '2026-12-01T00:00:00Z'), label: 'Before refresh'),
        now: now,
      );
      final refreshed = await _resolve(
        generation: 2,
        metadata: _metadata(_validCapability(keySeed: 5, expiresAt: '2026-12-02T00:00:00Z'), label: 'After refresh'),
        now: now,
      );
      final firstOverlay = (List<Map<String, dynamic>>.from(
        _decode(first.preparedConfig)['outbounds'] as List,
      )).singleWhere((outbound) => outbound['tag'] == _selectedTag);
      final refreshedOverlay = (List<Map<String, dynamic>>.from(
        _decode(refreshed.preparedConfig)['outbounds'] as List,
      )).singleWhere((outbound) => outbound['tag'] == _selectedTag);

      expect(refreshed.routeIdentity, first.routeIdentity);
      expect(refreshed.securityIdentity, first.securityIdentity);
      expect(refreshed.preparedConfig, isNot(first.preparedConfig));
      expect(refreshed.generation, 2);
      expect((firstOverlay['continuity'] as Map<String, dynamic>)['auth_key'], _base64UrlKey(5));
      expect((refreshedOverlay['continuity'] as Map<String, dynamic>)['auth_key'], _base64UrlKey(5));
      expect(
        (refreshedOverlay['continuity'] as Map<String, dynamic>)['authorization_expires_at'],
        '2026-12-02T00:00:00Z',
      );
    });

    test('an expired runtime readiness hint does not shorten the sticky authorization lifetime', () async {
      final plan = await _resolve(
        metadata: _metadata(
          _validCapability(
            outboundTag: _sourceTag,
            expiresAt: '2026-12-01T00:00:00Z',
            runtimeReadyUntil: '2026-11-05T11:59:30Z',
          ),
        ),
        now: DateTime.utc(2026, 11, 5, 12),
      );
      final selected = List<Map<String, dynamic>>.from(
        _decode(plan.preparedConfig)['outbounds'] as List,
      ).singleWhere((outbound) => outbound['tag'] == _selectedTag);
      final continuity = selected['continuity'] as Map<String, dynamic>;

      expect(plan.isProtected, isTrue);
      expect(plan.continuityPreference.enabled, isTrue);
      expect(continuity['authorization_expires_at'], '2026-12-01T00:00:00Z');
      expect(continuity, isNot(contains('runtime_ready_until')));
    });

    test('binds the same profile, selected tag, and security graph to its origin', () async {
      final first = await _resolve(origin: 'https://origin-one.example:443');
      final migrated = await _resolve(origin: 'https://origin-two.example:443');

      expect(first.profileId, migrated.profileId);
      expect(first.selectedTag, migrated.selectedTag);
      expect(first.securityIdentity, migrated.securityIdentity);
      expect(first.routeIdentity, isNot(migrated.routeIdentity));
    });

    test(
      'keeps identities stable across renamed source/runtime tags with the same source ID and dependency graph',
      () async {
        const renamedSelectedTag = 'runtime-selected-renamed';
        const renamedSourceTag = 'publisher-source-renamed';
        const renamedOptionsTag = 'subscription-option-renamed';
        final first = await SelectedConnectionPlan.resolve(
          profileId: 'profile-a',
          generation: 1,
          coreConfig: jsonEncode(_coreConfig(helperTag: 'helper-original')),
          metadataContent: _metadata(_validCapability(outboundTag: _sourceTag), label: 'Original display name'),
          selectedTag: _selectedTag,
          origin: 'https://subscription.example',
          sourceTag: _sourceTag,
          optionsTag: _optionsTag,
          sourceId: 'stable-source-id',
          continuityPreference: _explicitOptInForPlanUnitTests,
        );
        final renamed = await SelectedConnectionPlan.resolve(
          profileId: 'profile-a',
          generation: 2,
          coreConfig: jsonEncode(_coreConfig(selectedTag: renamedSelectedTag, helperTag: 'helper-renamed')),
          metadataContent: _metadata(
            _validCapability(outboundTag: renamedSourceTag),
            label: 'Renamed display name',
            optionsTag: renamedOptionsTag,
          ),
          selectedTag: renamedSelectedTag,
          origin: 'https://subscription.example',
          sourceTag: renamedSourceTag,
          optionsTag: renamedOptionsTag,
          sourceId: 'stable-source-id',
          continuityPreference: _explicitOptInForPlanUnitTests,
        );

        expect(renamed.isProtected, isTrue);
        expect(renamed.selectedTag, renamedSelectedTag);
        expect(renamed.routeIdentity, first.routeIdentity);
        expect(renamed.securityIdentity, first.securityIdentity);
        expect(
          List<Map<String, dynamic>>.from(
            _decode(renamed.preparedConfig)['outbounds'] as List,
          ).where((outbound) => outbound['type'] == 'wireguard').map((outbound) => outbound['tag']),
          [renamedSelectedTag],
        );
      },
    );

    test('treats ordinary BYO and unsupported route types as ordinary plans', () async {
      final ordinary = await _resolve(metadata: _metadata(null));
      expect(ordinary.isProtected, isFalse);
      expect(
        List<Map<String, dynamic>>.from(
          _decode(ordinary.preparedConfig)['outbounds'] as List,
        ).where((outbound) => outbound['type'] == 'wireguard'),
        isEmpty,
      );

      for (final type in const ['wireguard', 'amneziawg', 'icmp']) {
        final plan = await _resolve(core: _coreConfig(selectedType: type));
        expect(plan.isProtected, isFalse, reason: type);
        final selected = List<Map<String, dynamic>>.from(
          _decode(plan.preparedConfig)['outbounds'] as List,
        ).singleWhere((outbound) => outbound['tag'] == _selectedTag);
        expect(selected['type'], type, reason: type);
      }
    });

    test('treats unsupported future integer versions as ordinary routes', () async {
      final plan = await _resolve(metadata: _metadata({'version': 2, 'future_secret': 'opaque'}));

      expect(plan.isProtected, isFalse);
      expect(
        List<Map<String, dynamic>>.from(
          _decode(plan.preparedConfig)['outbounds'] as List,
        ).where((outbound) => outbound['type'] == 'wireguard'),
        isEmpty,
      );
    });

    test('disabled continuity skips valid, malformed, and expired optional descriptors', () async {
      const disabled = ContinuityPreference(enabled: false, revision: 'disabled-epoch');
      final malformed = _validCapability(outboundTag: _sourceTag)..['auth_key'] = 'malformed-secret';
      final cases = <({String label, Object descriptor})>[
        (label: 'valid', descriptor: _validCapability(outboundTag: _sourceTag)),
        (label: 'malformed', descriptor: malformed),
        (label: 'expired', descriptor: _validCapability(outboundTag: _sourceTag, expiresAt: '2026-11-04T00:00:00Z')),
      ];

      for (final testCase in cases) {
        final plan = await _resolve(
          metadata: _metadata(testCase.descriptor),
          now: DateTime.utc(2026, 11, 5),
          continuityPreference: disabled,
        );
        final outbounds = List<Map<String, dynamic>>.from(_decode(plan.preparedConfig)['outbounds'] as List);

        expect(plan.isProtected, isFalse, reason: testCase.label);
        expect(plan.continuityPreference.matches(disabled), isTrue, reason: testCase.label);
        expect(outbounds.any((outbound) => outbound['type'] == 'wireguard'), isFalse, reason: testCase.label);
        expect(outbounds.any((outbound) => outbound.containsKey('continuity')), isFalse, reason: testCase.label);
      }
    });

    test('refuses imported inline continuity fields on selected and other prepared outbounds', () async {
      for (final inlineTag in const [_selectedTag, 'helper']) {
        final core = _coreConfig(helperTag: 'helper');
        (core['outbounds'] as List).cast<Map<String, dynamic>>().singleWhere(
          (outbound) => outbound['tag'] == inlineTag,
        )['continuity'] = {
          'version': 1,
        };

        await expectLater(
          _resolve(core: core),
          throwsA(
            isA<ContinuityUnavailableException>().having((error) => error.reason, 'reason', ContinuityRefusal.binding),
          ),
          reason: 'inline app-native continuity on $inlineTag cannot bypass capability validation',
        );
      }
    });

    test('supports only a primary Xray VLESS carrier with no routing rules', () async {
      final xray = _coreConfig(selectedType: 'xray');
      final xrayOutbound = (xray['outbounds'] as List).first as Map<String, dynamic>;
      for (final key in const ['server', 'server_port', 'uuid', 'tls']) {
        xrayOutbound.remove(key);
      }
      xrayOutbound['xconfig'] = {
        'outbounds': [
          {
            'protocol': 'vless',
            'settings': {'vnext': []},
          },
        ],
      };
      final supported = await _resolve(core: xray);
      final prepared = List<Map<String, dynamic>>.from(_decode(supported.preparedConfig)['outbounds'] as List);

      expect(supported.isProtected, isTrue);
      expect(prepared.where((outbound) => outbound['type'] == 'wireguard').map((outbound) => outbound['tag']), [
        _selectedTag,
      ]);
      expect(
        prepared.singleWhere(
          (outbound) => outbound['tag']?.toString().startsWith('__marten_continuity_carrier') == true,
        )['xconfig'],
        xrayOutbound['xconfig'],
      );

      final xrayWithRouting = _coreConfig(selectedType: 'xray');
      final routedOutbound = (xrayWithRouting['outbounds'] as List).first as Map<String, dynamic>;
      for (final key in const ['server', 'server_port', 'uuid', 'tls']) {
        routedOutbound.remove(key);
      }
      routedOutbound['xconfig'] = {
        'outbounds': [
          {
            'protocol': 'vless',
            'settings': {'vnext': []},
          },
        ],
        'routing': {
          'rules': [
            {'type': 'field', 'outboundTag': 'different-route'},
          ],
        },
      };
      final unsupported = await _resolve(core: xrayWithRouting);
      expect(unsupported.isProtected, isFalse);
    });

    test('refuses recognized malformed, scalar, TLS-untrusted, mismatched, and expired capabilities safely', () async {
      final now = DateTime.utc(2026, 11, 5);
      final malformed = _validCapability(outboundTag: _sourceTag)..['auth_key'] = 'sensitive-malformed-value';
      final unknownField = _validCapability(outboundTag: _sourceTag)..['insecure_skip_verify'] = true;
      final mismatched = _validCapability(outboundTag: 'different-source-tag');
      final expired = _validCapability(outboundTag: _sourceTag, expiresAt: '2026-11-04T00:00:00Z');
      final insecureCore = _coreConfig();
      ((insecureCore['outbounds'] as List).first as Map<String, dynamic>)['tls'] = {
        'enabled': true,
        'server_name': 'selected.example',
        'insecure': true,
      };

      final cases = <({String name, Map<String, dynamic> core, String metadata, ContinuityRefusal reason})>[
        (
          name: 'malformed v1',
          core: _coreConfig(),
          metadata: _metadata(malformed),
          reason: ContinuityRefusal.malformed,
        ),
        (
          name: 'unknown security field',
          core: _coreConfig(),
          metadata: _metadata(unknownField),
          reason: ContinuityRefusal.malformed,
        ),
        (
          name: 'scalar descriptor',
          core: _coreConfig(),
          metadata: _metadata(true),
          reason: ContinuityRefusal.malformed,
        ),
        (
          name: 'untrusted carrier TLS',
          core: insecureCore,
          metadata: _metadata(_validCapability(outboundTag: _sourceTag)),
          reason: ContinuityRefusal.trust,
        ),
        (
          name: 'source tag mismatch',
          core: _coreConfig(),
          metadata: _metadata(mismatched),
          reason: ContinuityRefusal.binding,
        ),
        (
          name: 'expired authorization',
          core: _coreConfig(),
          metadata: _metadata(expired),
          reason: ContinuityRefusal.expired,
        ),
      ];

      for (final entry in cases) {
        await expectLater(
          _resolve(core: entry.core, metadata: entry.metadata, now: now),
          throwsA(
            isA<ContinuityUnavailableException>()
                .having((error) => error.reason, 'reason', entry.reason)
                .having(
                  (error) => error.toString(),
                  'sanitized diagnostic',
                  'marten:protected-route-unavailable:${entry.reason.name}',
                ),
          ),
          reason: entry.name,
        );
      }
    });
  });
}
