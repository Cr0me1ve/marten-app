import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:marten/features/connection/data/selected_connection_plan.dart';
import 'package:marten/features/home/data/local_outbounds_provider.dart';
import 'package:marten/features/profile/data/profile_parser.dart';

const _uuid = '00000000-0000-0000-0000-000000000001';
const _selectedTag = 'fixture-runtime-route';
const _sourceTag = 'fixture-publisher-route';
const _origin = 'https://subscription.example.invalid';

const _nativeSourceFixtures = [
  (
    name: 'vless_reality_vision',
    sourceFile: 'native_source_vless_reality_vision.json',
    selectedTags: ['Fixture-Reality § 0'],
    outputFiles: ['native_source_vless_reality_vision_plan.json'],
  ),
  (
    name: 'clash_vless_ws_match',
    sourceFile: 'native_source_clash_vless_ws_match.json',
    selectedTags: ['Fixture-Clash-WS'],
    outputFiles: ['native_source_clash_vless_ws_match_plan.json'],
  ),
  (
    name: 'base64_share_list',
    sourceFile: 'native_source_base64_share_list.json',
    selectedTags: ['Fixture-VLESS § 0', 'Fixture-HY2 § 0 § 1'],
    outputFiles: ['native_source_base64_share_list_vless_plan.json', 'native_source_base64_share_list_hy2_plan.json'],
  ),
];

String _key(int seed) => base64.encode(List<int>.generate(32, (index) => (seed + index) & 0xff));

Map<String, dynamic> _tls(String serverName) => {'enabled': true, 'server_name': serverName, 'insecure': false};

Map<String, dynamic> _vless({
  String tag = _selectedTag,
  String server = 'vless.example.test',
  Map<String, dynamic>? tls,
  String? flow,
  Map<String, dynamic>? transport,
  String? detour,
}) => {
  'type': 'vless',
  'tag': tag,
  'server': server,
  'server_port': 443,
  'uuid': _uuid,
  if (flow != null) 'flow': flow,
  if (tls != null) 'tls': tls,
  if (transport != null) 'transport': transport,
  if (detour != null) 'detour': detour,
};

Map<String, dynamic> _profile({
  required Map<String, dynamic> selected,
  List<Map<String, dynamic>> dependencies = const [],
  Map<String, dynamic>? continuity,
  String? sourceTag,
}) {
  final tag = selected['tag'] as String;
  final source = sourceTag ?? tag;
  return {
    'log': {'level': 'warn'},
    'route': {'final': tag},
    'outbounds': [
      selected,
      ...dependencies,
      {'type': 'direct', 'tag': 'direct'},
    ],
    'split_tunnel': {
      'bypass_apps': ['app.synthetic.fixture'],
    },
    'subscription': {
      'name': 'Synthetic decoder fixture',
      'servers': [
        {'tag': tag, 'name': 'Synthetic display label'},
      ],
      'import_provenance': {
        'version': 1,
        'routes': {
          tag: {
            'source_tag': source,
            'runtime_tag': tag,
            'source_id': 'stable-fixture-source-id',
            'options_tag': source,
            'ambiguous': false,
          },
        },
      },
      'outbound_options': {
        source: {if (continuity != null) 'continuity': continuity},
      },
    },
  };
}

Map<String, dynamic> _continuity() => {
  'version': 1,
  'mode': 'wireguard-l3',
  'carriers': ['tls-stream-v1'],
  'ip_versions': [4],
  'carrier_route': 'selected_outbound',
  'anchor_id': 'fixture-anchor-id',
  'config_id': 'fixture-config-id',
  'subscription_id': 'fixture-subscription-id',
  'device_id': 'fixture-device-id',
  'credential_id': 'fixture-credential-id',
  'endpoint': 'anchor.example.invalid:443',
  'server_name': 'anchor.example.invalid',
  'auth_key': base64Url.encode(List<int>.generate(32, (index) => index + 1)).replaceAll('=', ''),
  'outbound_tag': _sourceTag,
  'authorization_expires_at': '2999-12-31T23:59:59Z',
  'wireguard': {
    'private_key': _key(2),
    'peer_public_key': _key(3),
    'local_address': ['10.99.0.2/32'],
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

Map<String, dynamic> _base64VlessProfile() {
  final source = _profile(
    selected: _vless(
      transport: {'type': 'xhttp', 'host': 'transport.example.test', 'path': '/synthetic', 'mode': 'auto'},
      tls: _tls('transport.example.test'),
    ),
  );
  final encoded = base64.encode(utf8.encode(jsonEncode(source)));
  return jsonDecode(ProfileParser.normalizeMartenSubscriptionContent(encoded)) as Map<String, dynamic>;
}

Map<String, Map<String, dynamic>> _fixtures() => {
  'vless_xhttp.json': _profile(
    selected: _vless(
      transport: {'type': 'xhttp', 'host': 'transport.example.test', 'path': '/synthetic', 'mode': 'auto'},
      tls: _tls('transport.example.test'),
    ),
  ),
  'vless_reality_vision_detour.json': _profile(
    selected: _vless(
      flow: 'xtls-rprx-vision',
      tls: {
        'enabled': true,
        'server_name': 'reality.example.test',
        'reality': {
          'enabled': true,
          'public_key': base64Url.encode(List<int>.generate(32, (index) => index + 4)).replaceAll('=', ''),
          'short_id': '0123456789abcdef',
        },
      },
      detour: 'synthetic-vless-hop',
    ),
    dependencies: [_vless(tag: 'synthetic-vless-hop', server: 'hop.example.test', tls: _tls('hop.example.test'))],
  ),
  'ordinary_hysteria2.json': _profile(
    selected: {
      'type': 'hysteria2',
      'tag': _selectedTag,
      'server': 'hysteria.example.test',
      'server_port': 443,
      'password': 'synthetic-fixture-password',
      'up_mbps': 100,
      'down_mbps': 100,
      'tls': _tls('hysteria.example.test'),
    },
  ),
  'ordinary_wireguard.json': _profile(
    selected: {
      'type': 'wireguard',
      'tag': _selectedTag,
      'server': 'wireguard.example.test',
      'server_port': 51820,
      'local_address': ['10.98.0.2/32'],
      'private_key': _key(5),
      'peer_public_key': _key(6),
      'reserved': [0, 0, 0],
      'mtu': 1280,
    },
    continuity: _continuity(),
    sourceTag: _sourceTag,
  ),
  'ordinary_amneziawg.json': _profile(
    selected: {
      'type': 'amneziawg',
      'tag': _selectedTag,
      'server': 'amneziawg.example.test',
      'server_port': 51820,
      'local_address': ['10.97.0.2/32'],
      'private_key': _key(7),
      'peer_public_key': _key(8),
      'reserved': [0, 0, 0],
      'mtu': 1280,
      'jc': 5,
      'jmin': 40,
      'jmax': 70,
      's1': 0,
      's2': 0,
      'h1': 1,
      'h2': 2,
      'h3': 3,
      'h4': 4,
    },
    continuity: _continuity(),
    sourceTag: _sourceTag,
  ),
  'mixed_unknown_sanitized.json': _profile(
    selected: _vless(tls: _tls('mixed.example.test')),
    dependencies: [
      {'type': 'marten-future-fixture-protocol', 'tag': 'unknown-synthetic-route', 'future_option': 'discard-me'},
    ],
  ),
  'vless_xhttp_base64_source.json': _base64VlessProfile(),
  'vless_xhttp_continuity_v1.json': _profile(
    selected: _vless(
      tls: _tls('protected.example.test'),
      transport: {'type': 'xhttp', 'host': 'protected.example.test', 'path': '/synthetic-protected', 'mode': 'auto'},
    ),
    continuity: _continuity(),
    sourceTag: _sourceTag,
  ),
};

void main() {
  final fixtureDirectory = Platform.environment['MARTEN_PLAN_FIXTURE_DIR'];

  test(
    'exports synthetic canonical import plans for native strict-decoder acceptance',
    () async {
      final output = Directory(fixtureDirectory!);
      await output.create(recursive: true);

      for (final entry in _fixtures().entries) {
        final canonical = ProfileParser.normalizeMartenSubscriptionContent(jsonEncode(entry.value));
        final plan = await SelectedConnectionPlan.resolveCanonical(
          profileId: 'synthetic-plan-fixture',
          generation: 1,
          coreConfig: canonical,
          metadataContent: canonical,
          selectedTag: _selectedTag,
          origin: _origin,
        );
        final stripped = ProfileParser.stripMartenSubscriptionMetadata(plan.preparedConfig);
        final decoded = jsonDecode(stripped) as Map<String, dynamic>;
        final outboundList = (decoded['outbounds'] as List).whereType<Map>().toList();

        expect(decoded, isNot(contains('subscription')), reason: entry.key);
        expect(decoded, isNot(contains('split_tunnel')), reason: entry.key);
        expect(decoded, isNot(contains('split_tunneling')), reason: entry.key);
        expect(decoded, isNot(contains('servers')), reason: entry.key);
        expect(outboundList.any((outbound) => outbound['type'] == 'marten-future-fixture-protocol'), isFalse);

        if (entry.key == 'ordinary_amneziawg.json') {
          final awg = outboundList.singleWhere((outbound) => outbound['type'] == 'amneziawg');
          expect(awg['jc'], 5);
          expect(awg['jmin'], 40);
          expect(awg['jmax'], 70);
          expect(awg.keys, isNot(contains('amneziawg_jc')));
        }

        if (entry.key == 'vless_xhttp_continuity_v1.json') {
          expect(plan.isProtected, isTrue);
          expect(outboundList.singleWhere((outbound) => outbound['tag'] == _selectedTag)['type'], 'wireguard');
        } else {
          expect(plan.isProtected, isFalse, reason: entry.key);
          expect(outboundList.any((outbound) => outbound['continuity'] != null), isFalse, reason: entry.key);
        }

        await File(
          '${output.path}${Platform.pathSeparator}${entry.key}',
        ).writeAsString('${const JsonEncoder.withIndent('  ').convert(decoded)}\n', flush: true);
      }
    },
    skip: fixtureDirectory == null || fixtureDirectory.isEmpty,
  );

  final nativeSourceDirectory = Platform.environment['MARTEN_NATIVE_SOURCE_FIXTURE_DIR'];
  test(
    'exports actual native source conversions through Dart import, selection, and plan materialization',
    () async {
      final nativeInput = Directory(nativeSourceDirectory!);
      final output = Directory(fixtureDirectory!);
      await output.create(recursive: true);

      for (final fixture in _nativeSourceFixtures) {
        final canonicalFile = File('${nativeInput.path}${Platform.pathSeparator}${fixture.sourceFile}');
        expect(await canonicalFile.exists(), isTrue, reason: '${fixture.name} Go conversion result is required');
        final sourceFile = File(
          '${nativeInput.path}${Platform.pathSeparator}${fixture.sourceFile.replaceFirst(RegExp(r'\.json$'), '.source')}',
        );
        expect(await sourceFile.exists(), isTrue, reason: '${fixture.name} original source is required');

        final parsedContent = await canonicalFile.readAsString();
        final sourceContent = await sourceFile.readAsString();
        final restored = ProfileParser.restoreMartenSubscriptionMetadata(
          parsedContent: parsedContent,
          sourceContent: sourceContent,
        );
        final canonical = ProfileParser.normalizeMartenSubscriptionContent(restored);
        final converted = jsonDecode(canonical) as Map<String, dynamic>;
        final convertedOutbounds = (converted['outbounds'] as List).whereType<Map>().toList(growable: false);

        expect(convertedOutbounds, isNotEmpty, reason: fixture.name);
        if (fixture.name == 'vless_reality_vision') {
          final selected = convertedOutbounds.singleWhere((outbound) => outbound['tag'] == fixture.selectedTags.single);
          expect(selected['type'], 'vless');
          expect(selected['flow'], 'xtls-rprx-vision');
          expect(selected['server'], '203.0.113.44');
          expect(selected['server_port'], 443);
          expect(selected['tls']['server_name'], 'reality.example.invalid');
          expect(selected['tls']['utls']['fingerprint'], 'chrome');
          expect(selected['tls']['reality']['enabled'], isTrue);
          expect(selected['tls']['reality']['short_id'], '0123456789abcdef');
        } else if (fixture.name == 'clash_vless_ws_match') {
          final selected = convertedOutbounds.singleWhere((outbound) => outbound['tag'] == fixture.selectedTags.single);
          expect(selected['type'], 'vless');
          expect(selected['server_port'], 443);
          expect(selected['tls']['server_name'], 'clash-sni.example.invalid');
          expect(selected['transport']['type'], 'ws');
          expect(selected['transport']['path'], '/synthetic-ws');
          expect(selected['transport']['headers']['Host'], 'ws-host.example.invalid');
          final selector = convertedOutbounds.singleWhere(
            (outbound) => outbound['type'] == 'selector' && outbound['tag'] == 'select',
          );
          expect(selector['outbounds'], ['urltest', fixture.selectedTags.single]);
        } else {
          expect(convertedOutbounds.map((outbound) => outbound['tag']).toList(), fixture.selectedTags);
          expect(convertedOutbounds.map((outbound) => outbound['type']).toList(), ['vless', 'hysteria2']);
          final firstTls = convertedOutbounds.first['tls'] as Map;
          expect(firstTls['server_name'], 'share-vless.example.invalid');
          expect(firstTls['utls']['fingerprint'], 'firefox');
          expect(convertedOutbounds.last['password'], 'synthetic-hy2-password');
          expect(convertedOutbounds.last['tls']['server_name'], 'share-hy2.example.invalid');

          final localOutbounds = parseLocalOutbounds(canonical);
          final selectedHy2 = localOutbounds.singleWhere((outbound) => outbound.tag == fixture.selectedTags.last);
          expect(selectedHy2.displayName, 'Fixture-HY2');
          expect(selectableOutboundTagsFromConfig(canonical), contains(fixture.selectedTags.last));

          final withNamedHelpers = Map<String, dynamic>.from(converted)
            ..['outbounds'] = [
              ...convertedOutbounds,
              {
                'type': 'vless',
                'tag': 'Named helper §id:synthetic-helper§',
                'server': 'helper.example.invalid',
                'server_port': 443,
                'uuid': _uuid,
              },
              {
                'type': 'vless',
                'tag': 'Hidden helper §hide§',
                'server': 'hidden.example.invalid',
                'server_port': 443,
                'uuid': _uuid,
              },
            ];
          final withHelpers = parseLocalOutbounds(jsonEncode(withNamedHelpers));
          expect(withHelpers.map((outbound) => outbound.tag), contains(fixture.selectedTags.last));
          expect(withHelpers.map((outbound) => outbound.tag), isNot(contains('Named helper §id:synthetic-helper§')));
          expect(withHelpers.map((outbound) => outbound.tag), isNot(contains('Hidden helper §hide§')));
        }

        for (var index = 0; index < fixture.selectedTags.length; index++) {
          final selectedTag = fixture.selectedTags[index];
          final plan = await SelectedConnectionPlan.resolveCanonical(
            profileId: 'synthetic-native-source-${fixture.name}',
            generation: index + 1,
            coreConfig: canonical,
            metadataContent: canonical,
            selectedTag: selectedTag,
            origin: _origin,
          );
          expect(plan.isProtected, isFalse, reason: fixture.name);
          final stripped = ProfileParser.stripMartenSubscriptionMetadata(plan.preparedConfig);
          final prepared = jsonDecode(stripped) as Map<String, dynamic>;
          final preparedOutbounds = (prepared['outbounds'] as List).whereType<Map>().toList();
          expect(preparedOutbounds.any((outbound) => outbound['tag'] == selectedTag), isTrue, reason: fixture.name);
          expect(preparedOutbounds.any((outbound) => outbound['continuity'] != null), isFalse, reason: fixture.name);
          expect(prepared, isNot(contains('subscription')), reason: fixture.name);

          await File(
            '${output.path}${Platform.pathSeparator}${fixture.outputFiles[index]}',
          ).writeAsString('${const JsonEncoder.withIndent('  ').convert(prepared)}\n', flush: true);
        }
      }
    },
    skip:
        nativeSourceDirectory == null ||
        nativeSourceDirectory.isEmpty ||
        fixtureDirectory == null ||
        fixtureDirectory.isEmpty,
  );
}
