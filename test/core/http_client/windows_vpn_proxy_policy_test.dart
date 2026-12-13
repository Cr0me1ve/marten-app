import 'package:flutter_test/flutter_test.dart';
import 'package:marten/core/http_client/dio_http_client.dart';

void main() {
  group('HTTP routing while Windows VPN protection is armed', () {
    test('armed or unknown protection always chooses the local proxy', () {
      for (final proxyAvailable in [true, false]) {
        expect(
          httpClientRoutingMode(proxyOnly: false, protectedWindowsSession: true, proxyAvailable: proxyAvailable),
          'proxy',
          reason: 'proxy availability must never authorize a direct fallback while Windows protection is required',
        );
      }
    });

    test('explicit proxy-only requests never select a direct fallback', () {
      for (final protectedWindowsSession in [true, false]) {
        for (final proxyAvailable in [true, false]) {
          expect(
            httpClientRoutingMode(
              proxyOnly: true,
              protectedWindowsSession: protectedWindowsSession,
              proxyAvailable: proxyAvailable,
            ),
            'proxy',
          );
        }
      }
    });

    test('ordinary unprotected requests retain proxy probing and direct fallback behavior', () {
      expect(httpClientRoutingMode(proxyOnly: false, protectedWindowsSession: false, proxyAvailable: true), 'both');
      expect(httpClientRoutingMode(proxyOnly: false, protectedWindowsSession: false, proxyAvailable: false), 'direct');
    });
  });
}
