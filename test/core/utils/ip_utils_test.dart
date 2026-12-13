import 'package:flutter_test/flutter_test.dart';
import 'package:marten/core/utils/ip_utils.dart';

void main() {
  group('IPv4 diagnostics redaction', () {
    test('keeps only the first and last octets', () {
      final cases = <({String input, String expected})>[
        (input: '1.1.1.1', expected: '1.*.*.1'),
        (input: '203.0.113.42', expected: '203.*.*.42'),
      ];

      for (final testCase in cases) {
        expect(obscureIp(testCase.input), testCase.expected);
        expect(obscureIp(testCase.input), isNot(testCase.input));
      }
    });
  });

  group('IPv6 diagnostics redaction', () {
    test('masks every interior group of a full address', () {
      const address = 'FEDC:BA98:7654:3210:FEDC:BA98:7654:3210';

      expect(obscureIp(address), 'FEDC:****:****:****:****:****:****:****');
      expect(obscureIp(address), isNot(contains('7654')));
    });

    test('preserves compressed loopback shape while hiding its final group', () {
      expect(obscureIp('::1'), '::*');
      expect(obscureIp('2001:db8::9'), '2001:***::*');
    });
  });

  test('uses a fully masked fallback when the input has no IP separator', () {
    expect(obscureIp(''), fallbackObscuredAddress);
    for (final value in <String>['unknown-address', 'private-host']) {
      expect(obscureIp(value), fallbackObscuredAddress);
      expect(obscureIp(value), isNot(contains(value)));
    }
  });
}
