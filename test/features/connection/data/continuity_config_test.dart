import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:marten/features/connection/data/continuity_config.dart';
import 'package:marten/features/home/data/local_outbounds_provider.dart';

const _selectedTag = 'Selected outbound';
const _helperTag = 'carrier-helper';
const _hiddenCarrierPrefix = '__marten_continuity_carrier';
const _hiddenCarrierTag = '__marten_continuity_carrier§hide§';
const _legacyUuid = '00000000-0000-0000-0000-000000000001';

String _base64Key(int seed) => base64.encode(List<int>.generate(32, (index) => (seed + index) & 0xff));

String _base64UrlKey(int seed) =>
    base64Url.encode(List<int>.generate(32, (index) => (seed + index) & 0xff)).replaceAll('=', '');

Map<String, dynamic> _validCapability({
  String endpoint = 'anchor.example:443',
  String localAddress = '10.0.0.2/32',
  List<int> ipVersions = const [4],
  String? runtimeReadyUntil,
}) => {
  'version': 1,
  'mode': 'wireguard-l3',
  'carriers': ['tls-stream-v1'],
  'ip_versions': ipVersions,
  'carrier_route': 'selected_outbound',
  'anchor_id': 'anchor-test-id',
  'config_id': 'config-test-id',
  'subscription_id': 'subscription-test-id',
  'device_id': 'device-test-id',
  'credential_id': 'credential-test-id',
  'endpoint': endpoint,
  'server_name': 'anchor.example',
  if (runtimeReadyUntil != null) 'runtime_ready_until': runtimeReadyUntil,
  'auth_key': _base64UrlKey(1),
  'wireguard': {
    'private_key': _base64Key(2),
    'peer_public_key': _base64Key(3),
    'local_address': [localAddress],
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

Map<String, dynamic> _rawProfile({
  String carrierType = 'vless',
  bool insecureTls = false,
  String helperType = 'socks',
  List<Map<String, dynamic>> extraOutbounds = const [],
  Map<String, Map<String, dynamic>>? capabilities,
}) {
  final carrier = <String, dynamic>{
    'type': carrierType,
    'tag': _selectedTag,
    'server': 'carrier.example',
    'server_port': 8443,
    'detour': _helperTag,
    'tls': {
      'enabled': true,
      'server_name': 'legacy-carrier.example',
      'insecure': insecureTls,
      'alpn': ['h2'],
    },
    'transport': {'type': 'ws', 'path': '/legacy/socket'},
    if (carrierType == 'vless') 'uuid': _legacyUuid,
  };
  if (carrierType == 'selector') {
    carrier
      ..remove('server')
      ..remove('server_port')
      ..remove('detour')
      ..remove('tls')
      ..remove('transport')
      ..['outbounds'] = ['inner-outbound']
      ..['default'] = 'inner-outbound';
  }

  final outboundOptions = <String, dynamic>{};
  for (final entry in (capabilities ?? {_selectedTag: _validCapability()}).entries) {
    outboundOptions[entry.key] = {'continuity': entry.value};
  }

  return {
    'route': {'final': _selectedTag},
    'outbounds': [
      {
        'type': 'selector',
        'tag': 'system-selector',
        'outbounds': [_selectedTag],
        'default': _selectedTag,
      },
      carrier,
      if (carrierType == 'selector')
        {'type': 'vless', 'tag': 'inner-outbound', 'server': 'inner.example', 'server_port': 443, 'uuid': _legacyUuid},
      {'type': helperType, 'tag': _helperTag, 'server': 'helper.example', 'server_port': 1080},
      {'type': 'direct', 'tag': 'direct'},
      ...extraOutbounds,
    ],
    'servers': [
      {'tag': _selectedTag, 'name': 'Synthetic server metadata'},
    ],
    'split_tunnel': {
      'bypass_apps': ['test.example.client'],
    },
    'subscription': {'outbound_options': outboundOptions},
  };
}

Map<String, dynamic> _decode(String content) => jsonDecode(content) as Map<String, dynamic>;

List<Map<String, dynamic>> _outbounds(Map<String, dynamic> config) =>
    List<Map<String, dynamic>>.from(config['outbounds'] as List);

String _prepare(Map<String, dynamic> profile, {String selectedTag = _selectedTag, bool includeMetadata = true}) {
  final raw = jsonEncode(profile);
  return prepareConfigForSelectedOutbound(raw, selectedTag, metadataContent: includeMetadata ? raw : null);
}

void main() {
  group('optional WireGuard continuity configuration', () {
    for (final carrierType in const ['vless', 'hysteria2', 'turncoat']) {
      test('replaces selected $carrierType route with a legacy-carrier overlay', () {
        final profile = _rawProfile(carrierType: carrierType);
        final originalMetadata = jsonEncode(profile);
        final preparedText = prepareConfigForSelectedOutbound(
          originalMetadata,
          _selectedTag,
          metadataContent: originalMetadata,
        );
        final prepared = _decode(preparedText);
        final outbounds = _outbounds(prepared);
        final overlay = outbounds.singleWhere((outbound) => outbound['tag'] == _selectedTag);
        final hiddenCarrier = outbounds.singleWhere(
          (outbound) => outbound['tag']?.toString().startsWith(_hiddenCarrierPrefix) == true,
        );
        final options = Map<String, dynamic>.from(_validCapability())..remove('wireguard');
        final selector = outbounds.singleWhere((outbound) => outbound['tag'] == 'system-selector');

        expect(prepared['subscription'], isNull);
        expect(prepared['servers'], isNull);
        expect(prepared['split_tunnel'], isNull);
        expect(overlay['type'], 'wireguard');
        expect(overlay['detour'], hiddenCarrier['tag']);
        expect(overlay['system_interface'], isFalse);
        expect(overlay['server'], '127.0.0.1');
        expect(overlay['server_port'], 1);
        expect(overlay['private_key'], _base64Key(2));
        expect(overlay['peer_public_key'], _base64Key(3));
        expect(overlay['local_address'], ['10.0.0.2/32']);
        expect(overlay['mtu'], 1280);
        expect(overlay['persistent_keepalive_interval'], 0);
        expect(overlay['continuity'], options);

        expect(hiddenCarrier['type'], carrierType);
        expect(hiddenCarrier['tag'], startsWith(_hiddenCarrierPrefix));
        expect(hiddenCarrier['tag'], contains('§hide§'));
        expect(hiddenCarrier['server'], 'carrier.example');
        expect(hiddenCarrier['server_port'], 8443);
        expect(hiddenCarrier['detour'], _helperTag);
        expect(hiddenCarrier['tls'], {
          'enabled': true,
          'server_name': 'legacy-carrier.example',
          'insecure': false,
          'alpn': ['h2'],
        });
        expect(hiddenCarrier['transport'], {'type': 'ws', 'path': '/legacy/socket'});
        expect(outbounds.map((outbound) => outbound['tag']), contains(_helperTag));
        expect(selector['default'], _selectedTag);
        expect(selector['outbounds'], [_selectedTag]);

        for (final key in const [
          'continuity',
          'auth_key',
          'anchor_id',
          'config_id',
          'subscription_id',
          'device_id',
          'credential_id',
          'private_key',
          'peer_public_key',
          'local_address',
          'mtu',
        ]) {
          expect(
            hiddenCarrier.containsKey(key),
            isFalse,
            reason: '$key must remain on the overlay or out of core config',
          );
        }
        if (carrierType == 'vless') expect(hiddenCarrier['uuid'], _legacyUuid);
        expect(originalMetadata, jsonEncode(profile), reason: 'preparation must not rewrite canonical source metadata');
      });
    }

    test('accepts a publisher readiness timestamp but omits it from the core overlay', () {
      final runtimeReadyUntil = DateTime.now().toUtc().add(const Duration(seconds: 30)).toIso8601String();
      final profile = _rawProfile(
        capabilities: {
          _selectedTag: _validCapability(runtimeReadyUntil: runtimeReadyUntil),
        },
      );
      final prepared = _decode(_prepare(profile));
      final overlay = _outbounds(prepared).singleWhere((outbound) => outbound['tag'] == _selectedTag);

      expect(overlay['type'], 'wireguard');
      expect(overlay['continuity'], isNot(contains('runtime_ready_until')));
      expect(jsonEncode(prepared), isNot(contains('runtime_ready_until')));
      expect(prepared['subscription'], isNull);
    });

    test('materializes only the selected tag capability and preserves a carrier detour helper', () {
      final profile = _rawProfile(
        helperType: 'hysteria2',
        capabilities: {
          _selectedTag: _validCapability(),
          _helperTag: _validCapability(endpoint: 'helper-anchor.example:443'),
        },
      );
      final prepared = _decode(_prepare(profile));
      final outbounds = _outbounds(prepared);
      final overlays = outbounds.where((outbound) => outbound['type'] == 'wireguard').toList();
      final helper = outbounds.singleWhere((outbound) => outbound['tag'] == _helperTag);

      expect(overlays, hasLength(1));
      expect(overlays.single['tag'], _selectedTag);
      expect(helper['type'], 'hysteria2');
      expect(helper['server'], 'helper.example');
      expect(outbounds.map((outbound) => outbound['tag']), contains(_helperTag));
      expect(outbounds.where((outbound) => outbound['tag'] == _selectedTag), hasLength(1));
    });

    test('uses a deterministic collision-free hidden carrier tag', () {
      final profile = _rawProfile(
        extraOutbounds: [
          {'type': 'direct', 'tag': _hiddenCarrierTag},
        ],
      );
      final firstText = _prepare(profile);
      final secondText = _prepare(profile);
      final prepared = _decode(firstText);
      final outbounds = _outbounds(prepared);
      final tags = outbounds.map((outbound) => outbound['tag']).toList();
      final hiddenCarrier = outbounds.singleWhere(
        (outbound) =>
            outbound['tag']?.toString().startsWith(_hiddenCarrierPrefix) == true && outbound['type'] == 'vless',
      );

      expect(firstText, secondText);
      expect(hiddenCarrier['tag'], '__marten_continuity_carrier_1§hide§');
      expect(tags.toSet(), hasLength(tags.length));
      expect(tags, contains(_hiddenCarrierTag));
    });

    test('requires explicitly supplied metadata and leaves ordinary preparation unchanged', () {
      final withCapability = _rawProfile();
      final withoutCapability = _rawProfile(capabilities: {});
      final raw = jsonEncode(withCapability);
      final ordinary = prepareConfigForSelectedOutbound(raw, _selectedTag);
      final noCapability = _prepare(withoutCapability);
      final explicitCapability = _decode(prepareConfigForSelectedOutbound(raw, _selectedTag, metadataContent: raw));
      final implicitCapability = _decode(ordinary);

      expect(ordinary, noCapability);
      expect(_outbounds(explicitCapability).where((outbound) => outbound['type'] == 'wireguard'), hasLength(1));
      expect(_outbounds(implicitCapability).where((outbound) => outbound['type'] == 'wireguard'), isEmpty);
      expect(implicitCapability['subscription'], isNull);
    });

    test('fails closed for recognized v1 capabilities with malformed settings or readiness hints', () {
      final invalidCapabilities = <String, Map<String, dynamic>>{};
      invalidCapabilities['malformed key'] = _validCapability()..['auth_key'] = 'not-a-canonical-key';
      invalidCapabilities['IPv6 local address'] = _validCapability(localAddress: '2001:db8::2/128');
      invalidCapabilities['mixed IP versions'] = _validCapability(ipVersions: [4, 6]);
      invalidCapabilities['unknown security field'] = _validCapability()..['insecure_skip_verify'] = true;
      invalidCapabilities['malformed readiness timestamp'] =
          _validCapability()..['runtime_ready_until'] = 'not-a-timestamp';
      invalidCapabilities['invalid readiness calendar date'] =
          _validCapability()..['runtime_ready_until'] = '2026-02-30T12:00:00Z';
      invalidCapabilities['non-string readiness timestamp'] = _validCapability()..['runtime_ready_until'] = true;

      for (final entry in invalidCapabilities.entries) {
        final profile = _rawProfile(capabilities: {_selectedTag: entry.value});
        final raw = jsonEncode(profile);
        expect(
          () => prepareConfigForSelectedOutbound(raw, _selectedTag, metadataContent: raw),
          throwsA(
            isA<ContinuityUnavailableException>().having(
              (error) => error.reason,
              'reason',
              ContinuityRefusal.malformed,
            ),
          ),
          reason: entry.key,
        );
      }
    });

    test('fails closed when a recognized capability is attached to unsafe TLS', () {
      final profile = _rawProfile(insecureTls: true);
      final raw = jsonEncode(profile);

      expect(
        () => prepareConfigForSelectedOutbound(raw, _selectedTag, metadataContent: raw),
        throwsA(
          isA<ContinuityUnavailableException>().having((error) => error.reason, 'reason', ContinuityRefusal.trust),
        ),
      );
    });

    test('fails closed for scalar descriptors, tag mismatch, and expired authorization', () {
      final rawProfile = _rawProfile();
      final scalar = jsonDecode(jsonEncode(rawProfile)) as Map<String, dynamic>;
      ((scalar['subscription'] as Map<String, dynamic>)['outbound_options'] as Map<String, dynamic>)[_selectedTag] = {
        'continuity': true,
      };
      expect(
        () => prepareConfigForSelectedOutbound(jsonEncode(scalar), _selectedTag, metadataContent: jsonEncode(scalar)),
        throwsA(
          isA<ContinuityUnavailableException>().having((error) => error.reason, 'reason', ContinuityRefusal.malformed),
        ),
      );

      final mismatched = _validCapability()..['outbound_tag'] = 'different-source';
      final mismatchedProfile = _rawProfile(capabilities: {_selectedTag: mismatched});
      final mismatchedRaw = jsonEncode(mismatchedProfile);
      expect(
        () => prepareConfigForSelectedOutbound(mismatchedRaw, _selectedTag, metadataContent: mismatchedRaw),
        throwsA(
          isA<ContinuityUnavailableException>().having((error) => error.reason, 'reason', ContinuityRefusal.binding),
        ),
      );

      final expired = _validCapability()..['authorization_expires_at'] = '2000-01-01T00:00:00Z';
      final expiredProfile = _rawProfile(capabilities: {_selectedTag: expired});
      final expiredRaw = jsonEncode(expiredProfile);
      expect(
        () => prepareConfigForSelectedOutbound(expiredRaw, _selectedTag, metadataContent: expiredRaw),
        throwsA(
          isA<ContinuityUnavailableException>().having((error) => error.reason, 'reason', ContinuityRefusal.expired),
        ),
      );
    });

    test('leaves future integer versions on the ordinary route', () {
      final futureCapability = {'version': 2, 'future_secret': 'not-read-by-v1'};
      final profile = _rawProfile(capabilities: {_selectedTag: futureCapability});
      final raw = jsonEncode(profile);
      final ordinary = prepareConfigForSelectedOutbound(raw, _selectedTag);
      final prepared = prepareConfigForSelectedOutbound(raw, _selectedTag, metadataContent: raw);

      expect(prepared, ordinary);
      expect(_outbounds(_decode(prepared)).where((outbound) => outbound['type'] == 'wireguard'), isEmpty);
    });

    test('leaves unsupported WireGuard, AWG, ICMP, and selector routes conventional', () {
      for (final carrierType in const ['wireguard', 'amneziawg', 'icmp', 'selector']) {
        final profile = _rawProfile(carrierType: carrierType);
        final raw = jsonEncode(profile);
        final legacy = prepareConfigForSelectedOutbound(raw, _selectedTag);
        final prepared = prepareConfigForSelectedOutbound(raw, _selectedTag, metadataContent: raw);
        final outbounds = _outbounds(_decode(prepared));
        final selected = outbounds.singleWhere((outbound) => outbound['tag'] == _selectedTag);

        expect(prepared, legacy, reason: carrierType);
        expect(selected['type'], carrierType);
        expect(selected.containsKey('continuity'), isFalse);
        expect(
          outbounds.where((outbound) => outbound['tag']?.toString().startsWith(_hiddenCarrierPrefix) == true),
          isEmpty,
        );
      }
    });

    test('accepts an IPv6 outer anchor when the inner overlay remains IPv4-only', () {
      final profile = _rawProfile(capabilities: {_selectedTag: _validCapability(endpoint: '[2001:db8::1]:443')});
      final prepared = _decode(_prepare(profile));
      final overlay = _outbounds(prepared).singleWhere((outbound) => outbound['tag'] == _selectedTag);

      expect(overlay['type'], 'wireguard');
      expect((overlay['continuity'] as Map<String, dynamic>)['endpoint'], '[2001:db8::1]:443');
    });
  });
}
