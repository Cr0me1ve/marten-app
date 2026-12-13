import 'package:flutter_test/flutter_test.dart';
import 'package:marten/singbox/model/singbox_proxy_type.dart';

void main() {
  group('proxy type decoding', () {
    test('maps ICMP to the selectable Marten WireGuard label', () {
      final type = ProxyType.fromJson('icmp');

      expect(type, ProxyType.icmp);
      expect(type.label, 'ICMP/WireGuard');
      expect(type.isGroup, isFalse);
    });

    test('decodes recognized types case-insensitively and preserves the AmneziaWG alias', () {
      final cases = <({String input, ProxyType expected})>[
        (input: 'VLESS', expected: ProxyType.vless),
        (input: 'TuIc', expected: ProxyType.tuic),
        (input: 'AMNEZIAWG', expected: ProxyType.awg),
      ];

      for (final testCase in cases) {
        expect(ProxyType.fromJson(testCase.input), testCase.expected, reason: testCase.input);
      }
    });

    test('reports group types separately from endpoint proxy types', () {
      for (final type in <ProxyType>[ProxyType.selector, ProxyType.urltest, ProxyType.balancer]) {
        expect(type.isGroup, isTrue, reason: type.name);
      }
      for (final type in <ProxyType>[ProxyType.icmp, ProxyType.vless, ProxyType.direct]) {
        expect(type.isGroup, isFalse, reason: type.name);
      }
    });

    test('keeps missing and unknown values on the explicit unknown sentinel', () {
      expect(ProxyType.fromJson(null), ProxyType.unknown);
      expect(ProxyType.fromJson('future-proxy'), ProxyType.unknown);
    });
  });
}
