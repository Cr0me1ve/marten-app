import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:marten/features/profile/data/subscription_content_adapter.dart';

Map<String, dynamic> _xrayProfile({required int index, String? remarks}) {
  final primaryTag = 'vless-$index';
  final secondaryTag = 'single-$index';
  return {
    if (remarks != null) 'remarks': remarks,
    'inbounds': [
      {'tag': 'socks-$index', 'protocol': 'dokodemo-door'},
      {'tag': 'loopback-$index', 'protocol': 'loopback'},
    ],
    'outbounds': [
      {
        'protocol': 'vless',
        'tag': primaryTag,
        'settings': {
          'vnext': [
            {
              'address': '203.0.113.${10 + index}',
              'port': 443,
              'users': [
                {'id': '00000000-1111-2222-3333-444455556666', 'encryption': 'none'},
              ],
            },
          ],
        },
      },
      {
        'protocol': 'vless',
        'tag': secondaryTag,
        'settings': {
          'vnext': [
            {
              'address': '203.0.113.${20 + index}',
              'port': 443,
              'users': [
                {'id': '11111111-2222-3333-4444-555566667777', 'encryption': 'none'},
              ],
            },
          ],
        },
      },
      {'protocol': 'loopback', 'tag': 'loopback-out-$index'},
    ],
    'routing': {
      'rules': [
        {
          'type': 'field',
          'inboundTag': ['loopback-$index'],
          'outboundTag': primaryTag,
        },
        {'type': 'field', 'outboundTag': primaryTag},
      ],
      'balancers': [
        {
          'tag': 'balancer-single-$index',
          'selector': [secondaryTag],
          'fallbackTag': 'auto',
        },
        {
          'tag': 'balancer-multi-$index',
          'selector': ['missing', primaryTag, secondaryTag],
          'fallbackTag': 'missing',
        },
      ],
    },
  };
}

Map<String, dynamic> _decodeCanonical(String source) =>
    jsonDecode(SubscriptionContentAdapter.normalize(source)) as Map<String, dynamic>;

void main() {
  test('converts Xray array entries in order and uniquifies repeated remarks', () {
    final source = jsonEncode([
      _xrayProfile(index: 0, remarks: 'Format-Test'),
      _xrayProfile(index: 1, remarks: 'Format-Test'),
    ]);

    final canonical = _decodeCanonical(source);
    final outbounds = (canonical['outbounds'] as List).cast<Map<String, dynamic>>();

    expect(outbounds.map((outbound) => outbound['tag']), ['Format-Test', 'Format-Test (2)']);
    expect(outbounds.map((outbound) => outbound['type']), orderedEquals(['xray', 'xray']));
    final converted = outbounds[1]['xconfig'] as Map<String, dynamic>;
    final routing = converted['routing'] as Map<String, dynamic>;
    expect(converted, isNot(contains('inbounds')));
    expect(routing['rules'], hasLength(1));
    final normalizedOutbounds = (converted['outbounds'] as List).cast<Map<String, dynamic>>();
    expect(normalizedOutbounds.map((outbound) => outbound['tag']), ['vless-1', 'single-1']);
    expect((routing['balancers'] as List).cast<Map<String, dynamic>>().map((balancer) => balancer['fallbackTag']), [
      'single-1',
      'vless-1',
    ]);
  });

  test('uses the first proxy outbound as the display name when remarks are absent', () {
    final source = jsonEncode([_xrayProfile(index: 0)]);

    final outbounds = (_decodeCanonical(source)['outbounds'] as List).cast<Map<String, dynamic>>();

    expect(outbounds.single['tag'], 'vless-0');
  });

  test('leaves ordinary, malformed, and non-Xray subscription bodies byte-for-byte unchanged', () {
    const inputs = [
      '  vless://id@example.test:443#Route  ',
      '{not-json',
      '{"outbounds":[{"type":"vless","tag":"native"}]}',
      '[{"label":"not an Xray config"}]',
    ];

    for (final input in inputs) {
      expect(SubscriptionContentAdapter.normalize(input), input, reason: input);
    }
  });

  test('keeps usable Xray array entries in order and skips malformed or unsupported entries', () {
    final mixedArray = jsonEncode([
      {'name': 'not an Xray profile'},
      _xrayProfile(index: 0, remarks: 'First'),
      {
        'remarks': 'Unsupported only',
        'outbounds': [
          {'protocol': 'future-vpn', 'tag': 'future'},
        ],
      },
      _xrayProfile(index: 1, remarks: 'Second'),
      null,
    ]);

    final outbounds = (_decodeCanonical(mixedArray)['outbounds'] as List).cast<Map<String, dynamic>>();

    expect(outbounds.map((outbound) => outbound['tag']), ['First', 'Second']);
  });

  test('removes unusable Xray outbound branches without losing independent valid routes', () {
    final profile = {
      'remarks': 'Independent route',
      'outbounds': [
        {
          'protocol': 'vless',
          'tag': 'usable',
          'settings': {
            'vnext': [
              {
                'address': '203.0.113.42',
                'port': 443,
                'users': [
                  {'id': '00000000-1111-2222-3333-444455556666', 'encryption': 'none'},
                ],
              },
            ],
          },
        },
        {'protocol': 'future-vpn', 'tag': 'unsupported'},
        {
          'protocol': 'vless',
          'tag': 'depends-on-unsupported',
          'proxySettings': {'tag': 'unsupported'},
          'settings': {'vnext': []},
        },
        {
          'protocol': 'vless',
          'tag': 'depends-on-missing',
          'proxySettings': {'tag': 'missing'},
          'settings': {'vnext': []},
        },
        {
          'protocol': 'vless',
          'tag': 'cycle-left',
          'proxySettings': {'tag': 'cycle-right'},
          'settings': {'vnext': []},
        },
        {
          'protocol': 'vless',
          'tag': 'cycle-right',
          'proxySettings': {'tag': 'cycle-left'},
          'settings': {'vnext': []},
        },
        {
          'protocol': 'vless',
          'tag': 'dialer-cycle-left',
          'streamSettings': {
            'sockopt': {'dialerProxy': 'dialer-cycle-right'},
          },
          'settings': {'vnext': []},
        },
        {
          'protocol': 'vless',
          'tag': 'dialer-cycle-right',
          'streamSettings': {
            'sockopt': {'dialerProxy': 'dialer-cycle-left'},
          },
          'settings': {'vnext': []},
        },
        {
          'protocol': 'vless',
          'tag': 'ambiguous',
          'settings': {'vnext': []},
        },
        {'protocol': 'future-vpn', 'tag': 'ambiguous'},
      ],
    };

    final outbounds = (_decodeCanonical(jsonEncode([profile]))['outbounds'] as List).cast<Map<String, dynamic>>();

    expect(outbounds, hasLength(1));
    final converted = outbounds.single['xconfig'] as Map<String, dynamic>;
    expect((converted['outbounds'] as List).cast<Map<String, dynamic>>().map((outbound) => outbound['tag']), [
      'usable',
    ]);
  });

  test('preserves nested Xray TLS, REALITY, and transport settings', () {
    const securitySettings = {
      'network': 'xhttp',
      'security': 'reality',
      'realitySettings': {
        'serverName': 'edge.example.test',
        'publicKey': 'synthetic-public-key',
        'shortId': '00112233',
        'spiderX': '/probe',
      },
      'tlsSettings': {
        'serverName': 'fallback.example.test',
        'alpn': ['h2', 'http/1.1'],
        'fingerprint': 'chrome',
      },
      'sockopt': {'mark': 17},
      'xhttpSettings': {'path': '/synthetic', 'mode': 'stream-one'},
    };
    final source = jsonEncode([
      {
        'remarks': 'Security settings',
        'outbounds': [
          {
            'protocol': 'vless',
            'tag': 'secure-route',
            'settings': {'vnext': []},
            'streamSettings': securitySettings,
          },
        ],
      },
    ]);

    final outbounds = (_decodeCanonical(source)['outbounds'] as List).cast<Map<String, dynamic>>();
    final converted = outbounds.single['xconfig'] as Map<String, dynamic>;
    final xrayOutbounds = (converted['outbounds'] as List).cast<Map<String, dynamic>>();

    expect(xrayOutbounds.single['streamSettings'], securitySettings);
  });

  test('rejects Xray collections with no usable proxy profile', () {
    final noProxy = jsonEncode({
      'outbounds': [
        {'protocol': 'freedom', 'tag': 'direct'},
        {'protocol': 'loopback', 'tag': 'loopback'},
      ],
    });
    final unusableArray = jsonEncode([
      {'name': 'not an Xray profile'},
      {
        'remarks': 'Unsupported only',
        'outbounds': [
          {'protocol': 'future-vpn', 'tag': 'future'},
        ],
      },
    ]);

    expect(() => SubscriptionContentAdapter.normalize(noProxy), throwsFormatException);
    expect(() => SubscriptionContentAdapter.normalize(unusableArray), throwsFormatException);
  });
}
