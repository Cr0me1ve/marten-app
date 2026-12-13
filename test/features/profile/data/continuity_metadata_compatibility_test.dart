import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:marten/features/profile/data/profile_parser.dart';

const _legacyTag = 'legacy-edge';
const _continuity = <String, Object>{
  'version': 1,
  'mode': 'wireguard-l3',
  'endpoint': '198.51.100.27:51820',
  'server_name': 'continuity-only.invalid',
  'scope': {
    'tenant_id': 'opaque-tenant-test-only',
    'profile_id': 'opaque-profile-test-only',
    'outbound_tag': _legacyTag,
  },
  'auth_key': 'fake-auth-key-for-parser-test',
  'wireguard': {
    'private_key': 'fake-private-key-for-parser-test',
    'peer_public_key': 'fake-peer-key-for-parser-test',
    'local_address': ['10.88.0.2/32'],
    'mtu': 1280,
  },
  'limits': {'max_sessions': 2, 'idle_timeout_seconds': 45},
};

Map<String, dynamic> _legacyProfile({
  bool includeContinuity = true,
  List<Map<String, dynamic>> extraOutbounds = const [],
}) {
  final outboundOptions = <String, dynamic>{};
  if (includeContinuity) {
    outboundOptions[_legacyTag] = {'continuity': _continuity};
  }

  return {
    'outbounds': [
      {
        'type': 'vless',
        'tag': _legacyTag,
        'server': '203.0.113.18',
        'server_port': 443,
        'uuid': '00000000-0000-0000-0000-000000000001',
        'tls': {'enabled': true, 'server_name': 'legacy-edge.invalid'},
      },
      {'type': 'direct', 'tag': 'direct'},
      ...extraOutbounds,
    ],
    'route': {'final': _legacyTag},
    'servers': [
      {'tag': _legacyTag, 'name': 'Synthetic legacy server'},
    ],
    'split_tunnel': {
      'bypass_apps': ['test.example.client'],
    },
    'subscription': {'label': 'synthetic compatibility profile', 'outbound_options': outboundOptions},
  };
}

Map<String, dynamic> _decode(String content) => jsonDecode(content) as Map<String, dynamic>;

List<Map<String, dynamic>> _outbounds(Map<String, dynamic> config) =>
    List<Map<String, dynamic>>.from(config['outbounds'] as List);

void main() {
  group('continuity metadata compatibility', () {
    test('normalizes and restores app metadata while keeping native input legacy-only', () {
      final withContinuity = ProfileParser.normalizeMartenSubscriptionContent(jsonEncode(_legacyProfile()));
      final withoutContinuity = ProfileParser.normalizeMartenSubscriptionContent(
        jsonEncode(_legacyProfile(includeContinuity: false)),
      );
      final canonical = _decode(withContinuity);
      final subscription = canonical['subscription'] as Map<String, dynamic>;
      final options = subscription['outbound_options'] as Map<String, dynamic>;
      final nativeWithContinuity = _decode(ProfileParser.stripMartenSubscriptionMetadata(withContinuity));
      final nativeWithoutContinuity = _decode(ProfileParser.stripMartenSubscriptionMetadata(withoutContinuity));

      expect(withContinuity, jsonEncode(canonical));
      expect(ProfileParser.hasSelectableOutbound(withContinuity), isTrue);
      expect(ProfileParser.validateBackgroundCandidate(withContinuity).isRight(), isTrue);
      expect(options[_legacyTag], {'continuity': _continuity});
      expect(canonical['servers'], [
        {'tag': _legacyTag, 'name': 'Synthetic legacy server'},
      ]);
      expect(canonical['split_tunnel'], {
        'bypass_apps': ['test.example.client'],
      });

      // The metadata-only extension cannot change what is handed to the native parser.
      expect(nativeWithContinuity, equals(nativeWithoutContinuity));
      expect(nativeWithContinuity['subscription'], isNull);
      expect(nativeWithContinuity['servers'], isNull);
      expect(nativeWithContinuity['split_tunnel'], isNull);
      expect(_outbounds(nativeWithContinuity).first, {
        'type': 'vless',
        'tag': _legacyTag,
        'server': '203.0.113.18',
        'server_port': 443,
        'uuid': '00000000-0000-0000-0000-000000000001',
        'tls': {'enabled': true, 'server_name': 'legacy-edge.invalid'},
      });
      final nativeText = jsonEncode(nativeWithContinuity);
      for (final marker in const [
        'continuity',
        'opaque-tenant-test-only',
        'opaque-profile-test-only',
        'fake-auth-key-for-parser-test',
        'fake-private-key-for-parser-test',
        'fake-peer-key-for-parser-test',
        '10.88.0.2/32',
        'continuity-only.invalid',
        'auth_key',
        'private_key',
        'peer_public_key',
        'local_address',
        'wireguard',
        'limits',
        '198.51.100.27:51820',
      ]) {
        expect(nativeText, isNot(contains(marker)));
      }

      final restored = _decode(
        ProfileParser.restoreMartenSubscriptionMetadata(
          parsedContent: jsonEncode(nativeWithContinuity),
          sourceContent: withContinuity,
        ),
      );
      expect(ProfileParser.hasSelectableOutbound(jsonEncode(restored)), isTrue);
      expect(restored['subscription'], equals(subscription));
      expect(restored['servers'], equals(canonical['servers']));
      expect(restored['split_tunnel'], equals(canonical['split_tunnel']));
      final restoredOptions =
          ((restored['subscription'] as Map<String, dynamic>)['outbound_options'] as Map<String, dynamic>);
      expect(restoredOptions[_legacyTag], {'continuity': _continuity});
    });

    test('missing or malformed continuity metadata does not reject a supported profile', () {
      final noMetadata = _legacyProfile(includeContinuity: false);
      final malformed = _legacyProfile(includeContinuity: false);
      final malformedOptions =
          ((malformed['subscription'] as Map<String, dynamic>)['outbound_options'] as Map<String, dynamic>);
      malformedOptions[_legacyTag] = {
        'continuity': {
          'version': 'future',
          'mode': 42,
          'auth_key': ['malformed-test-value'],
        },
      };
      final withoutContinuity = _decode(
        ProfileParser.stripMartenSubscriptionMetadata(
          ProfileParser.normalizeMartenSubscriptionContent(jsonEncode(noMetadata)),
        ),
      );

      for (final profile in [noMetadata, malformed]) {
        final normalized = ProfileParser.normalizeMartenSubscriptionContent(jsonEncode(profile));
        expect(ProfileParser.hasSelectableOutbound(normalized), isTrue);
        expect(ProfileParser.validateBackgroundCandidate(normalized).isRight(), isTrue);
        expect(_decode(ProfileParser.stripMartenSubscriptionMetadata(normalized)), equals(withoutContinuity));
      }
    });

    test('prunes options for unsupported and dependency-removed outbound tags', () {
      final profile = _legacyProfile();
      final outbounds = List<dynamic>.from(profile['outbounds'] as List);
      outbounds.addAll([
        {'type': 'future-vpn', 'tag': 'unsupported-tag'},
        {
          'type': 'vless',
          'tag': 'dependent-tag',
          'server': '192.0.2.44',
          'server_port': 443,
          'uuid': '00000000-0000-0000-0000-000000000002',
          'detour': 'unsupported-tag',
        },
      ]);
      final profileServers = List<dynamic>.from(profile['servers'] as List);
      profileServers.addAll([
        {'tag': 'unsupported-tag', 'name': 'Unsupported synthetic outbound'},
        {'tag': 'dependent-tag', 'name': 'Dependent synthetic outbound'},
      ]);
      profile['outbounds'] = outbounds;
      profile['servers'] = profileServers;
      final options = ((profile['subscription'] as Map<String, dynamic>)['outbound_options'] as Map<String, dynamic>);
      options['unsupported-tag'] = {'continuity': _continuity};
      options['dependent-tag'] = {'continuity': _continuity};

      final normalized = _decode(ProfileParser.normalizeMartenSubscriptionContent(jsonEncode(profile)));
      final normalizedTags = _outbounds(normalized).map((outbound) => outbound['tag']).toList();
      final normalizedOptions =
          ((normalized['subscription'] as Map<String, dynamic>)['outbound_options'] as Map<String, dynamic>);

      expect(normalizedTags, [_legacyTag, 'direct']);
      expect(ProfileParser.hasSelectableOutbound(jsonEncode(normalized)), isTrue);
      expect(normalizedOptions.keys, orderedEquals([_legacyTag]));
      expect((normalized['servers'] as List).map((server) => (server as Map)['tag']), [_legacyTag]);
    });

    test('materializes TURNcoat credential_cache while leaving continuity metadata app-only', () {
      const helperTag = 'synthetic-helper §hide§ turncoat';
      const credentialCache = {'enabled': true, 'storage_key': 'fake-cache-key-for-parser-test'};

      Map<String, dynamic> profileWithHelper({required bool includeContinuity}) {
        final profile = _legacyProfile(
          includeContinuity: false,
          extraOutbounds: [
            {
              'type': 'turncoat',
              'tag': helperTag,
              'server': '192.0.2.90',
              'server_port': 56000,
              'credential_cache': credentialCache,
            },
          ],
        );
        final options = ((profile['subscription'] as Map<String, dynamic>)['outbound_options'] as Map<String, dynamic>);
        options[helperTag] = {if (includeContinuity) 'continuity': _continuity};
        return profile;
      }

      final normalized = ProfileParser.normalizeMartenSubscriptionContent(
        jsonEncode(profileWithHelper(includeContinuity: true)),
      );
      final normalizedConfig = _decode(normalized);
      final normalizedHelper = _outbounds(normalizedConfig).singleWhere((outbound) => outbound['tag'] == helperTag);
      final normalizedSubscription = normalizedConfig['subscription'] as Map<String, dynamic>;
      final normalizedOptions = normalizedSubscription['outbound_options'] as Map<String, dynamic>;
      final nativeWithContinuity = _decode(ProfileParser.stripMartenSubscriptionMetadata(normalized));
      final nativeWithoutContinuity = _decode(
        ProfileParser.stripMartenSubscriptionMetadata(
          ProfileParser.normalizeMartenSubscriptionContent(jsonEncode(profileWithHelper(includeContinuity: false))),
        ),
      );
      final nativeHelper = _outbounds(nativeWithContinuity).singleWhere((outbound) => outbound['tag'] == helperTag);

      expect(ProfileParser.hasSelectableOutbound(normalized), isTrue);
      expect(normalizedHelper.containsKey('credential_cache'), isFalse);
      expect((normalizedOptions[helperTag] as Map<String, dynamic>)['credential_cache'], credentialCache);
      expect((normalizedOptions[helperTag] as Map<String, dynamic>)['continuity'], _continuity);
      expect(nativeHelper['credential_cache'], credentialCache);
      expect(nativeHelper.containsKey('continuity'), isFalse);
      expect(nativeHelper.containsKey('auth_key'), isFalse);
      expect(nativeWithContinuity, equals(nativeWithoutContinuity));
      expect(nativeWithContinuity['subscription'], isNull);
    });
  });
}
