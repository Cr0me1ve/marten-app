import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:marten/features/routing/model/destination_bypass.dart';

void main() {
  group('domain normalization', () {
    test('normalizes exact and subdomain-only wildcard names', () {
      expect(DestinationBypass.normalizeDomain(' Example.COM. '), 'example.com');
      expect(DestinationBypass.normalizeDomain(' *.Example.COM. '), '*.example.com');
    });

    test('rejects URLs, ports, malformed labels, and numeric pseudo-domains', () {
      for (final input in [
        'https://example.com',
        'example.com:443',
        'user@example.com',
        '*. ',
        'foo.*.example.com',
        '-bad.example',
        'bad..example',
        '999.999.999.999',
      ]) {
        expect(DestinationBypass.normalizeDomain(input), isNull, reason: input);
      }
    });
  });

  group('IP normalization', () {
    test('keeps host addresses plain and masks IPv4 and IPv6 CIDRs', () {
      expect(DestinationBypass.normalizeIpCidr('192.0.2.7'), '192.0.2.7');
      expect(DestinationBypass.normalizeIpCidr('192.0.2.129/24'), '192.0.2.0/24');
      expect(DestinationBypass.normalizeIpCidr('2001:DB8::DEAD'), '2001:db8::dead');
      expect(DestinationBypass.normalizeIpCidr('2001:DB8::DEAD/64'), '2001:db8::/64');
    });

    test('rejects host ports, zones, malformed masks, and invalid addresses', () {
      for (final input in [
        '192.0.2.1:443',
        '[2001:db8::1]',
        'fe80::1%en0',
        '192.0.2.1/33',
        '2001:db8::1/129',
        '192.0.2.1/024',
        '192.0.2.1/24/8',
        'example.com',
      ]) {
        expect(DestinationBypass.normalizeIpCidr(input), isNull, reason: input);
      }
    });
  });

  test('parses mixed entries, filters invalid values, and deduplicates after normalization', () {
    final bypass = DestinationBypass.fromEntries([
      'Example.COM',
      'example.com.',
      '*.sub.example.com',
      '192.0.2.3/24',
      '192.0.2.0/24',
      '2001:db8::1/64',
      'https://invalid.example',
      '192.0.2.1:443',
      null,
      42,
    ]);

    expect(bypass.domains, ['example.com', '*.sub.example.com']);
    expect(bypass.ipCidrs, ['192.0.2.0/24', '2001:db8::/64']);
  });

  test('reads current and legacy split tunnel metadata without altering its source', () {
    final source = jsonEncode({
      'outbounds': [
        {'type': 'direct', 'tag': 'direct'},
      ],
      'split_tunnel': {
        'bypass_domains': ['Example.com', '*.sub.example.com', 'https://bad.example'],
        'bypass_ips': ['198.51.100.9', 'invalid'],
        'bypass_subnets': ['198.51.100.255/24', '2001:db8::abcd/64', '[2001:db8::1]:443'],
        'bypass_apps': ['com.example.app'],
      },
    });
    final original = jsonDecode(source);

    final bypass = DestinationBypass.fromSubscriptionContent(source);

    expect(bypass.domains, ['example.com', '*.sub.example.com']);
    expect(bypass.ipCidrs, ['198.51.100.9', '198.51.100.0/24', '2001:db8::/64']);
    expect(jsonDecode(source), original, reason: 'parsing must not mutate subscription metadata');

    final legacy = DestinationBypass.fromSubscriptionContent('''
      {"split_tunneling":{"bypass_domains":"legacy.example; *.legacy.example","bypass_subnets":"2001:db8:1::1/48"}}
    ''');
    expect(legacy.domains, ['legacy.example', '*.legacy.example']);
    expect(legacy.ipCidrs, ['2001:db8:1::/48']);
  });

  test('merges additive sources with normalization and stable deduplication', () {
    const local = DestinationBypass(domains: ['local.example', '*.example.org'], ipCidrs: ['192.0.2.0/24']);
    const subscription = DestinationBypass(
      domains: ['LOCAL.EXAMPLE.', 'locked.example'],
      ipCidrs: ['192.0.2.128/24', '2001:db8::/64'],
    );

    final merged = local.merge(subscription);

    expect(merged.domains, ['local.example', '*.example.org', 'locked.example']);
    expect(merged.ipCidrs, ['192.0.2.0/24', '2001:db8::/64']);
  });

  test('profile overrides are normalized independently of subscription input', () {
    final bypass = DestinationBypass.fromProfileOverride('''
      {"bypass-domains":["Example.org","https://invalid.org"],"bypass-ip-cidrs":["2001:db8::1/64","nope"]}
    ''');

    expect(bypass.domains, ['example.org']);
    expect(bypass.ipCidrs, ['2001:db8::/64']);
    expect(DestinationBypass.fromProfileOverride('{bad json}').isEmpty, isTrue);
  });

  test('config preparation overwrites stale snapshots and preserves other route options', () {
    const bypass = DestinationBypass(domains: ['*.example.com'], ipCidrs: ['2001:db8::/64']);
    const input = '''
      {"outbounds":[],"route":{"final":"selected","rules":[{"domain":["keep.example"]}],"marten_destination_bypass":{"domains":["stale.example"],"ip_cidrs":["192.0.2.0/24"]}}}
    ''';

    final prepared = jsonDecode(bypass.prepareConfig(input)) as Map<String, dynamic>;
    final route = prepared['route'] as Map<String, dynamic>;

    expect(route['final'], 'selected');
    expect(route['rules'], [
      {
        'domain': ['keep.example'],
      },
    ]);
    expect(route['marten_destination_bypass'], {
      'domains': ['*.example.com'],
      'ip_cidrs': ['2001:db8::/64'],
    });
  });

  test('an explicitly empty snapshot is serialized to retire stale policy', () {
    const bypass = DestinationBypass();
    const input = '''
      {"route":{"final":"selected","marten_destination_bypass":{"domains":["stale.example"],"ip_cidrs":["192.0.2.0/24"]}}}
    ''';

    final prepared = jsonDecode(bypass.prepareConfig(input)) as Map<String, dynamic>;

    expect((prepared['route'] as Map<String, dynamic>)['marten_destination_bypass'], {
      'domains': <String>[],
      'ip_cidrs': <String>[],
    });
  });
}
