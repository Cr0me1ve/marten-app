import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:marten/features/profile/data/profile_parser.dart';
import 'package:marten/features/profile/data/subscription_content_adapter.dart';

const _syntheticUuid = '00000000-1111-2222-3333-444455556666';
const _syntheticPrivateKey = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=';
const _syntheticPublicKey = 'AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE=';

Map<String, dynamic> _vless(String tag, {String? detour}) => {
  'type': 'vless',
  'tag': tag,
  'server': '$tag.example.test',
  'server_port': 443,
  'uuid': _syntheticUuid,
  if (detour != null) 'detour': detour,
};

Map<String, dynamic> _normalized(Map<String, dynamic> profile) =>
    jsonDecode(ProfileParser.normalizeMartenSubscriptionContent(jsonEncode(profile))) as Map<String, dynamic>;

List<Map<String, dynamic>> _outbounds(Map<String, dynamic> profile) =>
    List<Map<String, dynamic>>.from(profile['outbounds'] as List);

Map<String, dynamic> _xrayVless(String tag, {String address = '203.0.113.31'}) => {
  'protocol': 'vless',
  'tag': tag,
  'settings': {
    'vnext': [
      {
        'address': address,
        'port': 443,
        'users': [
          {'id': _syntheticUuid, 'encryption': 'none'},
        ],
      },
    ],
  },
};

Map<String, dynamic> _xrayProfile({
  required String remarks,
  required List<Map<String, dynamic>> outbounds,
  String? sourceId,
  Map<String, dynamic>? options,
}) => {
  'remarks': remarks,
  if (sourceId != null) 'source_id': sourceId,
  'outbounds': outbounds,
  if (options != null) 'subscription': {'outbound_options': options},
};

void main() {
  group('universal subscription import contracts', () {
    test('quarantines every branch with an ambiguous tag and prunes its references and metadata', () {
      final profile = {
        'outbounds': [
          _vless('good-first'),
          _vless('ambiguous-known'),
          {
            'type': 'hysteria2',
            'tag': 'ambiguous-known',
            'server': '198.51.100.20',
            'server_port': 443,
            'password': 'synthetic-test-password',
          },
          _vless('depends-on-known-ambiguity', detour: 'ambiguous-known'),
          _vless('ambiguous-future'),
          {'type': 'future-vpn', 'tag': 'ambiguous-future', 'private_option': 'synthetic-only'},
          _vless('depends-on-future-ambiguity', detour: 'ambiguous-future'),
          {
            'type': 'selector',
            'tag': 'remaining-choice',
            'outbounds': ['ambiguous-known', 'good-last', 'ambiguous-future', 'good-first'],
            'default': 'ambiguous-known',
          },
          _vless('good-last'),
        ],
        'servers': [
          {'tag': 'ambiguous-known', 'name': 'synthetic first duplicate'},
          {'tag': 'good-first', 'name': 'synthetic first route'},
          {'tag': 'ambiguous-future', 'name': 'synthetic future duplicate'},
          {'tag': 'good-last', 'name': 'synthetic last route'},
          {'tag': 'depends-on-known-ambiguity', 'name': 'must be pruned'},
        ],
        'subscription': {
          'outbound_options': {
            'ambiguous-known': {
              'future_extension': {'synthetic': true},
            },
            'ambiguous-future': {
              'future_extension': {'synthetic': true},
            },
            'depends-on-known-ambiguity': {
              'future_extension': {'synthetic': true},
            },
            'good-first': {
              'future_extension': {'keep': 1},
            },
            'good-last': {
              'future_extension': {'keep': 2},
            },
          },
        },
        'route': {
          'final': 'ambiguous-known',
          'rules': [
            {'outbound': 'ambiguous-known'},
            {'outbound': 'good-first'},
            {'outbound': 'ambiguous-future'},
          ],
        },
      };

      final normalized = _normalized(profile);
      final outbounds = _outbounds(normalized);
      final byTag = {for (final outbound in outbounds) outbound['tag'] as String: outbound};
      final options = (normalized['subscription'] as Map<String, dynamic>)['outbound_options'] as Map<String, dynamic>;
      final servers = List<Map<String, dynamic>>.from(normalized['servers'] as List);
      final route = normalized['route'] as Map<String, dynamic>;

      expect(byTag.keys, orderedEquals(['good-first', 'remaining-choice', 'good-last']));
      expect(byTag['remaining-choice']!['outbounds'], ['good-last', 'good-first']);
      expect(byTag['remaining-choice'], isNot(contains('default')));
      expect(options.keys, orderedEquals(['good-first', 'good-last']));
      expect(servers.map((server) => server['tag']), orderedEquals(['good-first', 'good-last']));
      expect(route, isNot(contains('final')));
      expect(route['rules'], [
        {'outbound': 'good-first'},
      ]);
      expect(ProfileParser.hasSelectableOutbound(jsonEncode(normalized)), isTrue);
      expect(ProfileParser.validateBackgroundCandidate(jsonEncode(profile)).isRight(), isTrue);
      expect(ProfileParser.routeProvenanceFromContent(jsonEncode(profile), 'ambiguous-known'), isNull);
      expect(ProfileParser.routeProvenanceFromContent(jsonEncode(normalized), 'ambiguous-known'), isNull);
      expect(ProfileParser.routeProvenanceFromContent(jsonEncode(normalized), 'ambiguous-future'), isNull);
    });

    test('removes cyclic detours and selector components while keeping valid selector members in order', () {
      final profile = {
        'outbounds': [
          _vless('good-first'),
          _vless('self-detour', detour: 'self-detour'),
          _vless('depends-on-self', detour: 'self-detour'),
          _vless('detour-cycle-left', detour: 'detour-cycle-right'),
          _vless('detour-cycle-right', detour: 'detour-cycle-left'),
          _vless('depends-on-detour-cycle', detour: 'detour-cycle-left'),
          {
            'type': 'selector',
            'tag': 'selector-cycle-left',
            'outbounds': ['selector-cycle-right'],
          },
          {
            'type': 'urltest',
            'tag': 'selector-cycle-right',
            'outbounds': ['selector-cycle-left'],
          },
          _vless('depends-on-selector-cycle', detour: 'selector-cycle-left'),
          {
            'type': 'selector',
            'tag': 'valid-choice',
            'outbounds': ['removed-member', 'good-last', 'good-middle'],
            'default': 'removed-member',
          },
          _vless('good-middle'),
          _vless('good-last'),
        ],
        'route': {
          'final': 'depends-on-selector-cycle',
          'rules': [
            {'outbound': 'detour-cycle-left'},
            {'outbound': 'good-first'},
          ],
        },
      };

      final normalized = _normalized(profile);
      final outbounds = _outbounds(normalized);
      final byTag = {for (final outbound in outbounds) outbound['tag'] as String: outbound};
      final route = normalized['route'] as Map<String, dynamic>;

      expect(byTag.keys, orderedEquals(['good-first', 'valid-choice', 'good-middle', 'good-last']));
      expect(byTag['valid-choice']!['outbounds'], ['good-last', 'good-middle']);
      expect(byTag['valid-choice'], isNot(contains('default')));
      expect(route, isNot(contains('final')));
      expect(route['rules'], [
        {'outbound': 'good-first'},
      ]);
      expect(ProfileParser.hasSelectableOutbound(jsonEncode(normalized)), isTrue);
      expect(ProfileParser.validateBackgroundCandidate(jsonEncode(profile)).isRight(), isTrue);
    });

    test('restore checks the original source for duplicate identities lost during core canonicalization', () {
      const sourceContent = '''
{
  "outbounds": [
    {"type":"vless","tag":"ambiguous","server":"203.0.113.21","server_port":443,"uuid":"00000000-1111-2222-3333-444455556666"},
    {"type":"future-vpn","tag":"ambiguous","private_option":"synthetic-only"},
    {"type":"vless","tag":"good","server":"good.example.test","server_port":443,"uuid":"00000000-1111-2222-3333-444455556666"}
  ],
  "servers": [
    {"tag":"ambiguous","name":"synthetic duplicate"},
    {"tag":"good","name":"synthetic survivor"}
  ],
  "subscription": {
    "outbound_options": {
      "ambiguous":{"future_extension":{"drop":true}},
      "good":{"future_extension":{"keep":true}}
    }
  }
}
''';
      const coreCanonicalized = '''
{
  "outbounds": [
    {"type":"vless","tag":"ambiguous","server":"203.0.113.21","server_port":443,"uuid":"00000000-1111-2222-3333-444455556666"},
    {"type":"vless","tag":"good","server":"good.example.test","server_port":443,"uuid":"00000000-1111-2222-3333-444455556666"}
  ]
}
''';

      final restored =
          jsonDecode(
                ProfileParser.restoreMartenSubscriptionMetadata(
                  parsedContent: coreCanonicalized,
                  sourceContent: sourceContent,
                ),
              )
              as Map<String, dynamic>;
      final options = (restored['subscription'] as Map<String, dynamic>)['outbound_options'] as Map<String, dynamic>;

      expect(_outbounds(restored).map((outbound) => outbound['tag']), ['good']);
      expect((restored['servers'] as List).map((server) => (server as Map)['tag']), ['good']);
      expect(options.keys, ['good']);
      expect(ProfileParser.hasSelectableOutbound(jsonEncode(restored)), isTrue);
      expect(ProfileParser.routeProvenanceFromContent(jsonEncode(restored), 'ambiguous'), isNull);
    });

    test('binds Xray display tags to their original route and survives a native metadata roundtrip', () {
      const runtimeTag = 'Human readable route';
      const sourceTag = 'inner-vless-route';
      const sourceId = 'synthetic-xray-source-id';
      const originalOption = {
        'imported_xray_option': {'marker': 'bound to original route'},
      };
      final source = jsonEncode([
        _xrayProfile(
          remarks: runtimeTag,
          sourceId: sourceId,
          outbounds: [_xrayVless(sourceTag)],
          options: {sourceTag: originalOption},
        ),
      ]);

      final adapted = SubscriptionContentAdapter.normalize(source);
      final adaptedConfig = jsonDecode(adapted) as Map<String, dynamic>;
      final adaptedSubscription = adaptedConfig['subscription'] as Map<String, dynamic>;
      final adaptedOptions = adaptedSubscription['outbound_options'] as Map<String, dynamic>;
      final provenance = ProfileParser.routeProvenanceFromContent(adapted, runtimeTag);

      expect(provenance, isNotNull);
      expect(provenance!.sourceTag, sourceTag);
      expect(provenance.runtimeTag, runtimeTag);
      expect(provenance.optionsTag, runtimeTag);
      expect(provenance.sourceId, sourceId);
      expect(provenance.ambiguous, isFalse);
      expect(adaptedOptions.keys, [runtimeTag]);
      expect(adaptedOptions[runtimeTag], originalOption);

      final canonical = ProfileParser.normalizeMartenSubscriptionContent(adapted);
      final native = ProfileParser.stripMartenSubscriptionMetadata(canonical);
      expect(jsonDecode(native), isNot(contains('subscription')));
      expect(native, isNot(contains('bound to original route')));

      final restored = ProfileParser.restoreMartenSubscriptionMetadata(parsedContent: native, sourceContent: canonical);
      final restoredConfig = jsonDecode(restored) as Map<String, dynamic>;
      final restoredSubscription = restoredConfig['subscription'] as Map<String, dynamic>;
      final restoredOptions = restoredSubscription['outbound_options'] as Map<String, dynamic>;
      final restoredProvenance = ProfileParser.routeProvenanceFromContent(restored, runtimeTag);

      expect(restoredProvenance, isNotNull);
      expect(restoredProvenance!.sourceTag, sourceTag);
      expect(restoredProvenance.runtimeTag, runtimeTag);
      expect(restoredProvenance.optionsTag, runtimeTag);
      expect(restoredProvenance.sourceId, sourceId);
      expect(restoredProvenance.ambiguous, isFalse);
      expect(restoredOptions.keys, [runtimeTag]);
      expect(restoredOptions[runtimeTag], originalOption);
    });

    test('marks repeated Xray identities and multi-proxy profiles ambiguous without merging options', () {
      final imported = SubscriptionContentAdapter.normalizeWithDiagnostics(
        jsonEncode([
          _xrayProfile(
            remarks: 'Shared route one',
            sourceId: 'synthetic-profile-one',
            outbounds: [_xrayVless('shared-inner-tag')],
            options: {
              'shared-inner-tag': {'owner': 'first synthetic profile'},
            },
          ),
          _xrayProfile(
            remarks: 'Shared route two',
            sourceId: 'synthetic-profile-two',
            outbounds: [_xrayVless('shared-inner-tag')],
            options: {
              'shared-inner-tag': {'owner': 'second synthetic profile'},
            },
          ),
          _xrayProfile(
            remarks: 'Repeated profile id one',
            sourceId: 'duplicate-synthetic-profile-id',
            outbounds: [_xrayVless('unique-inner-one')],
          ),
          _xrayProfile(
            remarks: 'Repeated profile id two',
            sourceId: 'duplicate-synthetic-profile-id',
            outbounds: [_xrayVless('unique-inner-two')],
          ),
          _xrayProfile(
            remarks: 'Multiple proxy routes',
            sourceId: 'synthetic-multi-route-profile',
            outbounds: [_xrayVless('primary-inner'), _xrayVless('secondary-inner')],
            options: {
              'primary-inner': {'owner': 'multi-route profile'},
            },
          ),
        ]),
      );
      final importedConfig = jsonDecode(imported.content) as Map<String, dynamic>;
      final subscription = importedConfig['subscription'] as Map<String, dynamic>;
      final options = subscription['outbound_options'] as Map<String, dynamic>;

      expect(imported.skippedEntries, 0);
      expect(options.keys, ['Shared route one', 'Shared route two', 'Multiple proxy routes']);
      expect(options['Shared route one'], {'owner': 'first synthetic profile'});
      expect(options['Shared route two'], {'owner': 'second synthetic profile'});

      for (final runtimeTag in const [
        'Shared route one',
        'Shared route two',
        'Repeated profile id one',
        'Repeated profile id two',
        'Multiple proxy routes',
      ]) {
        final provenance = ProfileParser.routeProvenanceFromContent(imported.content, runtimeTag);
        expect(provenance, isNotNull, reason: runtimeTag);
        expect(provenance!.runtimeTag, runtimeTag, reason: runtimeTag);
        expect(provenance.optionsTag, runtimeTag, reason: runtimeTag);
        expect(provenance.ambiguous, isTrue, reason: runtimeTag);
      }

      expect(
        ProfileParser.routeProvenanceFromContent(imported.content, 'Shared route one')!.sourceTag,
        'shared-inner-tag',
      );
      expect(
        ProfileParser.routeProvenanceFromContent(imported.content, 'Shared route two')!.sourceTag,
        'shared-inner-tag',
      );
      expect(
        ProfileParser.routeProvenanceFromContent(imported.content, 'Repeated profile id one')!.sourceId,
        'duplicate-synthetic-profile-id',
      );
      expect(
        ProfileParser.routeProvenanceFromContent(imported.content, 'Repeated profile id two')!.sourceId,
        'duplicate-synthetic-profile-id',
      );
      expect(
        ProfileParser.routeProvenanceFromContent(imported.content, 'Multiple proxy routes')!.sourceTag,
        'primary-inner',
      );
      final multiProxy = _outbounds(
        importedConfig,
      ).singleWhere((outbound) => outbound['tag'] == 'Multiple proxy routes');
      expect(_outbounds(multiProxy['xconfig'] as Map<String, dynamic>).map((outbound) => outbound['tag']), [
        'primary-inner',
        'secondary-inner',
      ]);
    });

    test('treats invalid provenance revisions and mappings as ambiguous', () {
      final outbounds = [_vless('runtime-route')];
      final invalidProvenance = <Map<String, dynamic>>[
        {
          'version': 99,
          'routes': {
            'runtime-route': {
              'source_tag': 'untrusted-source-tag',
              'runtime_tag': 'runtime-route',
              'options_tag': 'runtime-route',
              'ambiguous': false,
            },
          },
        },
        {'version': 1, 'routes': 'not-a-route-map'},
        {
          'version': 1,
          'routes': {
            'runtime-route': ['malformed route row'],
          },
        },
        {
          'version': 1,
          'routes': {
            'runtime-route': {
              'source_tag': 'upstream-route',
              'runtime_tag': 'stale-runtime-tag',
              'options_tag': 'runtime-route',
              'ambiguous': false,
            },
          },
        },
      ];

      for (final metadata in invalidProvenance) {
        final source = jsonEncode({
          'origin': 'local',
          'outbounds': outbounds,
          'subscription': {'import_provenance': metadata},
        });
        final provenance = ProfileParser.routeProvenanceFromContent(source, 'runtime-route');

        expect(provenance, isNotNull, reason: jsonEncode(metadata));
        expect(provenance!.runtimeTag, 'runtime-route', reason: jsonEncode(metadata));
        expect(provenance.ambiguous, isTrue, reason: jsonEncode(metadata));
      }

      final crossRouteOptions = {
        'outbounds': [_vless('runtime-route'), _vless('other-route')],
        'subscription': {
          'import_provenance': {
            'version': 1,
            'routes': {
              'runtime-route': {
                'source_tag': 'upstream-route',
                'runtime_tag': 'runtime-route',
                'options_tag': 'other-route',
                'ambiguous': false,
              },
              'other-route': {'source_tag': 'another-upstream-route', 'runtime_tag': 'other-route', 'ambiguous': false},
            },
          },
        },
      };
      final rejectedCrossRoute = ProfileParser.routeProvenanceFromContent(
        jsonEncode(crossRouteOptions),
        'runtime-route',
      );
      expect(rejectedCrossRoute, isNotNull);
      expect(rejectedCrossRoute!.optionsTag, 'other-route');
      expect(rejectedCrossRoute.ambiguous, isTrue);

      final validSourceOptions = {
        'outbounds': [_vless('runtime-route')],
        'subscription': {
          'import_provenance': {
            'version': 1,
            'routes': {
              'runtime-route': {
                'source_tag': 'upstream-route',
                'runtime_tag': 'runtime-route',
                'options_tag': 'upstream-route',
                'ambiguous': false,
              },
            },
          },
        },
      };
      final acceptedSourceOptions = ProfileParser.routeProvenanceFromContent(
        jsonEncode(validSourceOptions),
        'runtime-route',
      );
      expect(acceptedSourceOptions, isNotNull);
      expect(acceptedSourceOptions!.optionsTag, 'upstream-route');
      expect(acceptedSourceOptions.ambiguous, isFalse);
    });

    test('retains unknown provenance revisions and malformed continuity only in app metadata', () {
      const futureProvenance = {
        'version': 99,
        'routes': {
          'app-route': {
            'source_tag': 'untrusted-legacy-tag',
            'runtime_tag': 'app-route',
            'options_tag': 'app-route',
            'ambiguous': false,
            'future_row_field': {'marker': 'future resolver payload'},
          },
        },
        'future_resolver_field': {'marker': 'future provenance payload'},
      };
      const malformedContinuity = {
        'version': 'future',
        'mode': 42,
        'auth_key': ['synthetic-invalid-continuity-value'],
      };
      final profile = {
        'origin': 'local',
        'outbounds': [_vless('app-route')],
        'subscription': {
          'import_provenance': futureProvenance,
          'outbound_options': {
            'app-route': {'continuity': malformedContinuity},
          },
        },
      };
      final source = jsonEncode(profile);
      final normalized = ProfileParser.normalizeMartenSubscriptionContent(source);
      final canonical = jsonDecode(normalized) as Map<String, dynamic>;
      final subscription = canonical['subscription'] as Map<String, dynamic>;
      final options = subscription['outbound_options'] as Map<String, dynamic>;
      final provenance = ProfileParser.routeProvenanceFromContent(normalized, 'app-route');

      expect(subscription['import_provenance'], futureProvenance);
      expect((options['app-route'] as Map<String, dynamic>)['continuity'], malformedContinuity);
      expect(provenance, isNotNull);
      expect(provenance!.sourceTag, 'app-route');
      expect(provenance.runtimeTag, 'app-route');
      expect(provenance.ambiguous, isTrue);

      final strictCore = ProfileParser.stripMartenSubscriptionMetadata(normalized);
      expect(jsonDecode(strictCore), isNot(contains('subscription')));
      expect(strictCore, isNot(contains('continuity')));
      expect(strictCore, isNot(contains('synthetic-invalid-continuity-value')));
      expect(strictCore, isNot(contains('future provenance payload')));
      expect(strictCore, isNot(contains('future resolver payload')));
    });

    test('preserves ordinary VLESS, Hysteria2, WireGuard, AWG, and helper parameters and order', () {
      const helperTag = 'synthetic-helper §hide§ turncoat';
      const credentialCache = {'enabled': true, 'storage_key': 'synthetic-cache-key'};
      final ordinaryOutbounds = <Map<String, dynamic>>[
        {
          'type': 'vless',
          'tag': 'vision-xhttp',
          'server': 'vless.example.test',
          'server_port': 443,
          'uuid': _syntheticUuid,
          'flow': 'xtls-rprx-vision',
          'detour': helperTag,
          'tls': {
            'enabled': true,
            'server_name': 'reality.example.test',
            'utls': {'enabled': true, 'fingerprint': 'chrome'},
            'reality': {'enabled': true, 'public_key': _syntheticPublicKey, 'short_id': '00112233'},
          },
          'transport': {
            'type': 'xhttp',
            'path': '/synthetic-path',
            'headers': {'Host': 'cdn.example.test'},
            'mode': 'auto',
          },
        },
        {
          'type': 'hysteria2',
          'tag': 'hysteria-two',
          'server': '198.51.100.22',
          'server_port': 443,
          'password': 'synthetic-hysteria-password',
          'tls': {
            'enabled': true,
            'server_name': 'hysteria.example.test',
            'alpn': ['h3'],
          },
          'obfs': {'type': 'salamander', 'password': 'synthetic-obfs-password'},
          'up_mbps': 20,
          'down_mbps': 100,
        },
        {
          'type': 'wireguard',
          'tag': 'wireguard-route',
          'server': '203.0.113.23',
          'server_port': 51820,
          'system_interface': false,
          'local_address': ['10.88.0.2/32'],
          'private_key': _syntheticPrivateKey,
          'peer_public_key': _syntheticPublicKey,
          'mtu': 1280,
        },
        {
          'type': 'amneziawg',
          'tag': 'awg-route',
          'server': '203.0.113.24',
          'server_port': 51821,
          'system_interface': false,
          'local_address': ['10.89.0.2/32'],
          'private_key': _syntheticPrivateKey,
          'peer_public_key': _syntheticPublicKey,
          'mtu': 1280,
          'jc': 3,
          'jmin': 40,
          'jmax': 70,
          's1': 51,
          's2': 69,
          'h1': 101,
        },
        {
          'type': 'turncoat',
          'tag': helperTag,
          'server': '192.0.2.25',
          'server_port': 56000,
          'credential_cache': credentialCache,
        },
      ];
      final profile = {
        'outbounds': ordinaryOutbounds,
        'providers': [
          {'tag': 'synthetic-provider', 'type': 'inline'},
        ],
        'servers': [
          for (final outbound in ordinaryOutbounds)
            {
              'tag': outbound['tag'],
              'name': 'Synthetic ${outbound['tag']}',
              'app_only_marker': 'server metadata stays out of strict core',
            },
        ],
        'subscription': {
          'label': 'Synthetic import fixture',
          'future_extension': {'marker': 'subscription metadata stays out of strict core'},
        },
      };

      final normalized = _normalized(profile);
      final normalizedOutbounds = _outbounds(normalized);
      final expectedNormalizedOutbounds = List<Map<String, dynamic>>.from(
        jsonDecode(jsonEncode(ordinaryOutbounds)) as List,
      )..last.remove('credential_cache');
      final options = (normalized['subscription'] as Map<String, dynamic>)['outbound_options'] as Map<String, dynamic>;
      final core =
          jsonDecode(ProfileParser.stripMartenSubscriptionMetadata(jsonEncode(normalized))) as Map<String, dynamic>;
      final coreOutbounds = _outbounds(core);

      expect(normalizedOutbounds, expectedNormalizedOutbounds);
      expect(
        normalizedOutbounds.map((outbound) => outbound['tag']),
        ordinaryOutbounds.map((outbound) => outbound['tag']),
      );
      expect(normalized['providers'], profile['providers']);
      expect(options[helperTag], {'credential_cache': credentialCache});
      expect(coreOutbounds, ordinaryOutbounds);
      expect(core['providers'], profile['providers']);
      expect(core, isNot(contains('servers')));
      expect(core, isNot(contains('subscription')));
      expect(jsonEncode(core), isNot(contains('server metadata stays out')));
      expect(jsonEncode(core), isNot(contains('subscription metadata stays out')));
      expect(ProfileParser.hasSelectableOutbound(jsonEncode(core)), isTrue);
    });

    test('normalizes a supported config without requiring Marten metadata', () {
      final profile = {
        'outbounds': [
          {
            'type': 'vless',
            'tag': 'plain-vless',
            'server': 'plain.example.test',
            'server_port': 443,
            'uuid': _syntheticUuid,
            'tls': {'enabled': true, 'server_name': 'plain.example.test'},
          },
        ],
        'route': {'final': 'plain-vless'},
      };

      final normalized = _normalized(profile);

      expect(normalized['outbounds'], profile['outbounds']);
      expect(normalized['route'], profile['route']);
      expect(normalized, isNot(contains('servers')));
      expect(normalized, isNot(contains('subscription')));
      expect(ProfileParser.hasSelectableOutbound(jsonEncode(normalized)), isTrue);
      final provenance = ProfileParser.routeProvenanceFromContent(jsonEncode(normalized), 'plain-vless');
      expect(provenance, isNotNull);
      expect(provenance!.sourceTag, 'plain-vless');
      expect(provenance.runtimeTag, 'plain-vless');
      expect(provenance.optionsTag, 'plain-vless');
      expect(provenance.sourceId, isNull);
      expect(provenance.ambiguous, isFalse);
    });

    test('fails closed when cycle cleanup leaves only non-selectable infrastructure', () {
      final profile = {
        'outbounds': [
          {'type': 'direct', 'tag': 'direct'},
          {'type': 'block', 'tag': 'block'},
          {
            'type': 'selector',
            'tag': 'empty-choice',
            'outbounds': ['missing-route'],
          },
          _vless('self-detour', detour: 'self-detour'),
        ],
      };

      final normalized = _normalized(profile);

      expect(_outbounds(normalized).map((outbound) => outbound['tag']), ['direct', 'block']);
      expect(ProfileParser.hasSelectableOutbound(jsonEncode(normalized)), isFalse);
      expect(ProfileParser.validateBackgroundCandidate(jsonEncode(profile)).isLeft(), isTrue);
    });
  });
}
