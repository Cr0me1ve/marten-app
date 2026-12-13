import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:marten/features/profile/data/profile_parser.dart';

const _uuid = '00000000-1111-2222-3333-444455556666';

String _canonical(List<Map<String, dynamic>> outbounds) => jsonEncode({'outbounds': outbounds});

Map<String, dynamic> _vless(String tag, String address, {String serverName = 'route.example.invalid'}) => {
  'type': 'vless',
  'tag': tag,
  'server': address,
  'server_port': 443,
  'uuid': _uuid,
  'tls': {'enabled': true, 'server_name': serverName},
};

void main() {
  group('native import route provenance', () {
    test('maps a Reality URI fragment to its native canonical outbound name', () {
      const source =
          'vless://$_uuid@203.0.113.44:443?security=reality&sni=reality.example.invalid&fp=chrome&pbk=BAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyAhIiM&sid=0123456789abcdef&flow=xtls-rprx-vision#Fixture-Reality';
      const runtimeTag = 'Fixture-Reality § 0';
      final parsed = _canonical([
        {
          'type': 'vless',
          'tag': runtimeTag,
          'server': '203.0.113.44',
          'server_port': 443,
          'uuid': _uuid,
          'flow': 'xtls-rprx-vision',
          'tls': {
            'enabled': true,
            'server_name': 'reality.example.invalid',
            'utls': {'enabled': true, 'fingerprint': 'chrome'},
            'reality': {
              'enabled': true,
              'public_key': 'BAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyAhIiM',
              'short_id': '0123456789abcdef',
            },
          },
        },
      ]);

      final restored = ProfileParser.restoreMartenSubscriptionMetadata(parsedContent: parsed, sourceContent: source);
      final provenance = ProfileParser.routeProvenanceFromContent(restored, runtimeTag);

      expect(provenance, isNotNull);
      expect(provenance!.sourceTag, 'Fixture-Reality');
      expect(provenance.runtimeTag, runtimeTag);
      expect(provenance.sourceTag, isNot(contains('§ 0')));
      expect(provenance.ambiguous, isFalse);
    });

    test('maps Base64 share-list names despite native suffixes on canonical tags', () {
      const source =
          'dmxlc3M6Ly8wMDAwMDAwMC0xMTExLTIyMjItMzMzMy00NDQ0NTU1NTY2NjZAMTk4LjUxLjEwMC40MDo0NDM/c2VjdXJpdHk9dGxzJnNuaT1zaGFyZS12bGVzcy5leGFtcGxlLmludmFsaWQmZnA9ZmlyZWZveCZhbHBuPWgyI0ZpeHR1cmUtVkxFU1MKaHlzdGVyaWEyOi8vc3ludGhldGljLWh5Mi1wYXNzd29yZEAxOTguNTEuMTAwLjQxOjQ0Mz9zbmk9c2hhcmUtaHkyLmV4YW1wbGUuaW52YWxpZCZpbnNlY3VyZT0wI0ZpeHR1cmUtSFky';
      const runtimeVless = 'Fixture-VLESS § 0';
      const runtimeHysteria = 'Fixture-HY2 § 0 § 1';
      final parsed = _canonical([
        {
          'type': 'vless',
          'tag': runtimeVless,
          'server': '198.51.100.40',
          'server_port': 443,
          'uuid': _uuid,
          'tls': {
            'enabled': true,
            'server_name': 'share-vless.example.invalid',
            'alpn': 'h2',
            'utls': {'enabled': true, 'fingerprint': 'firefox'},
          },
        },
        {
          'type': 'hysteria2',
          'tag': runtimeHysteria,
          'server': '198.51.100.41',
          'server_port': 443,
          'password': 'synthetic-hy2-password',
          'tls': {'enabled': true, 'server_name': 'share-hy2.example.invalid'},
        },
      ]);

      final restored = ProfileParser.restoreMartenSubscriptionMetadata(parsedContent: parsed, sourceContent: source);
      final vless = ProfileParser.routeProvenanceFromContent(restored, runtimeVless);
      final hysteria = ProfileParser.routeProvenanceFromContent(restored, runtimeHysteria);

      expect(vless, isNotNull);
      expect(vless!.sourceTag, 'Fixture-VLESS');
      expect(vless.runtimeTag, runtimeVless);
      expect(vless.ambiguous, isFalse);
      expect(hysteria, isNotNull);
      expect(hysteria!.sourceTag, 'Fixture-HY2');
      expect(hysteria.runtimeTag, runtimeHysteria);
      expect(hysteria.sourceTag, isNot(contains('§ 0')));
      expect(hysteria.ambiguous, isFalse);
    });

    test('maps percent-encoded UTF-8 URI fragments and explicit VMess ps names', () {
      const utf8Source =
          'vless://$_uuid@203.0.113.46:443?security=tls&sni=utf8.example.invalid#Fixture-%E6%9D%B1%E4%BA%AC';
      const utf8RuntimeTag = 'Fixture-東京 § 0';
      final utf8Parsed = _canonical([_vless(utf8RuntimeTag, '203.0.113.46', serverName: 'utf8.example.invalid')]);
      final utf8Restored = ProfileParser.restoreMartenSubscriptionMetadata(
        parsedContent: utf8Parsed,
        sourceContent: utf8Source,
      );
      final utf8Provenance = ProfileParser.routeProvenanceFromContent(utf8Restored, utf8RuntimeTag);

      expect(utf8Provenance, isNotNull);
      expect(utf8Provenance!.sourceTag, 'Fixture-東京');
      expect(utf8Provenance.ambiguous, isFalse);

      final vmessSource = base64Encode(
        utf8.encode(
          jsonEncode({
            'v': '2',
            'ps': 'Fixture-VMess',
            'add': '203.0.113.47',
            'port': '443',
            'id': _uuid,
            'aid': '0',
            'scy': 'auto',
            'net': 'tcp',
            'type': 'none',
            'host': '',
            'path': '',
            'tls': 'tls',
            'sni': 'vmess.example.invalid',
          }),
        ),
      );
      const vmessRuntimeTag = 'Fixture-VMess § 0';
      final vmessParsed = _canonical([
        {
          'type': 'vmess',
          'tag': vmessRuntimeTag,
          'server': '203.0.113.47',
          'server_port': 443,
          'uuid': _uuid,
          'tls': {'enabled': true, 'server_name': 'vmess.example.invalid'},
        },
      ]);
      final vmessRestored = ProfileParser.restoreMartenSubscriptionMetadata(
        parsedContent: vmessParsed,
        sourceContent: 'vmess://$vmessSource',
      );
      final vmessProvenance = ProfileParser.routeProvenanceFromContent(vmessRestored, vmessRuntimeTag);

      expect(vmessProvenance, isNotNull);
      expect(vmessProvenance!.sourceTag, 'Fixture-VMess');
      expect(vmessProvenance.ambiguous, isFalse);
    });

    test('maps quoted Clash proxy names through YAML aliases, not generated groups', () {
      const source =
          '''
proxies:
  - name: &fixture_route "Fixture-Clash-WS"
    type: vless
    server: 203.0.113.20
    port: 443
    uuid: $_uuid
    tls: true
    servername: clash-sni.example.invalid
    network: ws
    ws-opts:
      path: /synthetic-ws
      headers:
        Host: ws-host.example.invalid
proxy-groups:
  - name: MATCH
    type: select
    proxies:
      - *fixture_route
rules:
  - MATCH,MATCH
''';
      const runtimeTag = 'Fixture-Clash-WS';
      final parsed = _canonical([
        {
          'type': 'selector',
          'tag': 'select',
          'outbounds': ['urltest', runtimeTag],
          'default': 'urltest',
        },
        {
          'type': 'vless',
          'tag': runtimeTag,
          'server': '203.0.113.20',
          'server_port': 443,
          'uuid': _uuid,
          'tls': {'enabled': true, 'server_name': 'clash-sni.example.invalid'},
          'transport': {
            'type': 'ws',
            'path': '/synthetic-ws',
            'headers': {'Host': 'ws-host.example.invalid'},
          },
          'packet_encoding': 'xudp',
        },
        {'type': 'direct', 'tag': 'direct'},
        {'type': 'block', 'tag': 'block'},
        {'type': 'dns', 'tag': 'dns-out'},
        {
          'type': 'urltest',
          'tag': 'urltest',
          'outbounds': [runtimeTag],
        },
      ]);

      final restored = ProfileParser.restoreMartenSubscriptionMetadata(parsedContent: parsed, sourceContent: source);
      final provenance = ProfileParser.routeProvenanceFromContent(restored, runtimeTag);

      expect(provenance, isNotNull);
      expect(provenance!.sourceTag, runtimeTag);
      expect(provenance.runtimeTag, runtimeTag);
      expect(provenance.ambiguous, isFalse);
    });

    test('maps JSON-form Clash proxy names when the source has no outbounds list', () {
      const runtimeTag = 'JSON Clash route';
      final source = jsonEncode({
        'proxies': [
          {
            'name': runtimeTag,
            'type': 'vless',
            'server': '203.0.113.68',
            'port': 443,
            'uuid': _uuid,
            'tls': true,
            'servername': 'json-clash.example.invalid',
          },
        ],
        'proxy-groups': [
          {
            'name': 'MATCH',
            'type': 'select',
            'proxies': [runtimeTag],
          },
        ],
        'rules': ['MATCH,MATCH'],
      });
      final parsed = _canonical([
        {
          'type': 'selector',
          'tag': 'select',
          'outbounds': ['urltest', runtimeTag],
          'default': 'urltest',
        },
        _vless(runtimeTag, '203.0.113.68', serverName: 'json-clash.example.invalid'),
        {'type': 'direct', 'tag': 'direct'},
        {'type': 'block', 'tag': 'block'},
        {
          'type': 'urltest',
          'tag': 'urltest',
          'outbounds': [runtimeTag],
        },
      ]);

      final restored = ProfileParser.restoreMartenSubscriptionMetadata(parsedContent: parsed, sourceContent: source);
      final provenance = ProfileParser.routeProvenanceFromContent(restored, runtimeTag);

      expect(provenance, isNotNull);
      expect(provenance!.sourceTag, runtimeTag);
      expect(provenance.runtimeTag, runtimeTag);
      expect(provenance.ambiguous, isFalse);
    });

    test('keeps duplicate source labels ambiguous even when canonical suffixes are unique', () {
      const source =
          '''
vless://$_uuid@203.0.113.60:443?security=tls&sni=first.example.invalid#Repeated
hysteria2://synthetic-password@203.0.113.61:443?sni=second.example.invalid#Repeated
''';
      final parsed = _canonical([
        _vless('Repeated § 0', '203.0.113.60', serverName: 'first.example.invalid'),
        {
          'type': 'hysteria2',
          'tag': 'Repeated § 0 § 1',
          'server': '203.0.113.61',
          'server_port': 443,
          'password': 'synthetic-password',
          'tls': {'enabled': true, 'server_name': 'second.example.invalid'},
        },
      ]);

      final restored = ProfileParser.restoreMartenSubscriptionMetadata(parsedContent: parsed, sourceContent: source);
      final first = ProfileParser.routeProvenanceFromContent(restored, 'Repeated § 0');
      final second = ProfileParser.routeProvenanceFromContent(restored, 'Repeated § 0 § 1');

      expect(first, isNotNull);
      expect(first!.sourceTag, 'Repeated');
      expect(first.ambiguous, isTrue);
      expect(second, isNotNull);
      expect(second!.sourceTag, 'Repeated');
      expect(second.ambiguous, isTrue);
    });

    test('marks empty, unmatched, malformed, and suffix-colliding source labels ambiguous', () {
      final cases = [
        (
          name: 'empty URI fragment',
          source: 'vless://$_uuid@203.0.113.62:443?security=tls&sni=empty.example.invalid#',
          parsed: _canonical([_vless('Generated route § 0', '203.0.113.62', serverName: 'empty.example.invalid')]),
          runtimeTags: ['Generated route § 0'],
        ),
        (
          name: 'canonical name does not match source label despite matching credentials',
          source: 'vless://$_uuid@203.0.113.63:443?security=tls&sni=match.example.invalid#Original-Label',
          parsed: _canonical([
            {
              ..._vless('Unknown native name', '203.0.113.63', serverName: 'match.example.invalid'),
              'remarks': 'Original-Label',
            },
          ]),
          runtimeTags: ['Unknown native name'],
        ),
        (
          name: 'malformed Base64 source',
          source: '%%%synthetic-malformed-base64%%%',
          parsed: _canonical([_vless('Unmapped canonical route', '203.0.113.64')]),
          runtimeTags: ['Unmapped canonical route'],
        ),
        (
          name: 'literal label collides with generated numeric suffix',
          source:
              '''
vless://$_uuid@203.0.113.65:443?security=tls&sni=first.example.invalid#A
vless://$_uuid@203.0.113.66:443?security=tls&sni=second.example.invalid#A%20%C2%A7%200
''',
          parsed: _canonical([
            _vless('A § 0', '203.0.113.65', serverName: 'first.example.invalid'),
            _vless('A § 0 § 1', '203.0.113.66', serverName: 'second.example.invalid'),
          ]),
          runtimeTags: ['A § 0', 'A § 0 § 1'],
        ),
      ];

      for (final testCase in cases) {
        final restored = ProfileParser.restoreMartenSubscriptionMetadata(
          parsedContent: testCase.parsed,
          sourceContent: testCase.source,
        );
        for (final runtimeTag in testCase.runtimeTags) {
          final provenance = ProfileParser.routeProvenanceFromContent(restored, runtimeTag);
          expect(provenance, isNotNull, reason: '${testCase.name}: $runtimeTag');
          expect(provenance!.ambiguous, isTrue, reason: '${testCase.name}: $runtimeTag');
          if (testCase.name == 'canonical name does not match source label despite matching credentials') {
            expect(provenance.sourceTag, isNot(equals('Original-Label')));
          }
        }
      }
    });

    test('does not print malformed YAML source text or credentials while restoring provenance', () {
      const marker = 'SYNTHETIC_RAW_YAML_SOURCE_MARKER';
      const credential = 'synthetic-never-print-password';
      const source =
          '''
%YAML 2.0
%TAG !private!
---
proxies:
  - name: "Unknown source route"
    type: vless
    server: 203.0.113.69
    port: 443
    uuid: $_uuid
    password: $credential
    malformed: [$marker
''';
      final printedLines = <String>[];
      final outerZone = Zone.current.fork(
        specification: ZoneSpecification(print: (_, _, _, line) => printedLines.add(line)),
      );
      const runtimeTag = 'Unmapped canonical route';
      final parsed = _canonical([_vless(runtimeTag, '203.0.113.69')]);
      late String restored;

      outerZone.run(() {
        restored = ProfileParser.restoreMartenSubscriptionMetadata(parsedContent: parsed, sourceContent: source);
      });

      final provenance = ProfileParser.routeProvenanceFromContent(restored, runtimeTag);
      final output = printedLines.join('\n');

      expect(provenance, isNotNull);
      expect(provenance!.ambiguous, isTrue);
      expect(output, isNot(contains(marker)));
      expect(output, isNot(contains(credential)));
    });

    test('preserves valid JSON provenance without replacing its source binding', () {
      const provenanceMetadata = {
        'version': 1,
        'routes': {
          'runtime-route': {
            'source_tag': 'original-json-source-tag',
            'runtime_tag': 'runtime-route',
            'options_tag': 'original-json-source-tag',
            'source_id': 'synthetic-json-source-id',
            'ambiguous': false,
          },
        },
      };
      final source = jsonEncode({
        'outbounds': [_vless('runtime-route', '203.0.113.67')],
        'subscription': {'import_provenance': provenanceMetadata},
      });
      final parsed = _canonical([_vless('runtime-route', '203.0.113.67')]);

      final restored = ProfileParser.restoreMartenSubscriptionMetadata(parsedContent: parsed, sourceContent: source);
      final restoredConfig = jsonDecode(restored) as Map<String, dynamic>;
      final restoredSubscription = restoredConfig['subscription'] as Map<String, dynamic>;
      final route = ProfileParser.routeProvenanceFromContent(restored, 'runtime-route');

      expect(restoredSubscription['import_provenance'], provenanceMetadata);
      expect(route, isNotNull);
      expect(route!.sourceTag, 'original-json-source-tag');
      expect(route.runtimeTag, 'runtime-route');
      expect(route.optionsTag, 'original-json-source-tag');
      expect(route.sourceId, 'synthetic-json-source-id');
      expect(route.ambiguous, isFalse);
    });
  });
}
