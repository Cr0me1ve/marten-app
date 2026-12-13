import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:marten/core/http_client/dio_http_client.dart';

String _clientSource() => File('lib/core/http_client/dio_http_client.dart').readAsStringSync();

String _operationBody(String source, String declaration) {
  final start = source.indexOf(declaration);
  expect(start, isNonNegative, reason: 'operation declaration not found: $declaration');
  final nextOperation = source.indexOf('\n  Future<', start + declaration.length);
  return source.substring(start, nextOperation < 0 ? source.length : nextOperation);
}

void main() {
  group('ordinary HTTP operation retirement', () {
    for (final operation in const <({String name, String declaration, String gate})>[
      (name: 'GET', declaration: 'Future<Response<T>> get<T>(', gate: "strictVpnEgressGate.run('HTTP GET'"),
      (name: 'POST', declaration: 'Future<Response<T>> post<T>(', gate: "strictVpnEgressGate.run('HTTP POST'"),
      (name: 'DELETE', declaration: 'Future<Response<T>> delete<T>(', gate: "strictVpnEgressGate.run('HTTP DELETE'"),
      (name: 'download', declaration: 'Future<Response> download(', gate: "strictVpnEgressGate.run('HTTP download'"),
    ]) {
      test('${operation.name} owns its gate lease and cancellation token', () {
        final source = _clientSource();
        final body = _operationBody(source, operation.declaration);
        final gateIndex = body.indexOf(operation.gate);

        expect(gateIndex, isNonNegative);
        expect(body, contains('final operation = _RetirableNetworkOperation('));
        expect(body, contains('retire: operation.retire'));
        expect(body, contains('cancelToken: operation.cancelToken'));
      });
    }

    test('TCP reachability probes and requests release owned transport resources on retirement', () {
      final source = _clientSource();
      final probeStart = source.indexOf('Future<bool> isPortOpen(');
      final probeEnd = source.indexOf('\n  void setProxyPort', probeStart);
      expect(probeStart, isNonNegative);
      expect(probeEnd, greaterThan(probeStart));
      final probe = source.substring(probeStart, probeEnd);
      final operationStart = source.indexOf('final class _RetirableNetworkOperation');
      expect(operationStart, isNonNegative);
      final operation = source.substring(operationStart);

      expect(probe, contains("strictVpnEgressGate.run(\n      'TCP reachability probe'"));
      expect(probe, contains('retire: operation.retire'));
      expect(operation, contains('ConnectionTask<Socket>? _connectTask;'));
      expect(operation, contains('Socket? _socket;'));
      expect(operation, contains('_connectTask?.cancel();'));
      expect(operation, contains('_socket?.destroy();'));
      expect(operation, contains("cancelToken.cancel('ordinary network operation retired for VPN transition')"));
      expect(operation, contains('Socket.startConnect(host, port)'));
      expect(operation, contains('cancelToken?.whenCancel.then((_) => _retireTransport());'));
    });
  });

  group('redirect origin and target policy', () {
    test('same origin compares scheme, case-insensitive host, and effective port', () {
      final cases = <({Uri first, Uri second, bool same})>[
        (first: Uri.parse('https://edge.example/a'), second: Uri.parse('https://edge.example/b'), same: true),
        (first: Uri.parse('https://edge.example/a'), second: Uri.parse('https://edge.example:443/b'), same: true),
        (first: Uri.parse('https://EDGE.example/a'), second: Uri.parse('https://edge.example/b'), same: true),
        (first: Uri.parse('https://edge.example/a'), second: Uri.parse('http://edge.example/b'), same: false),
        (first: Uri.parse('https://edge.example/a'), second: Uri.parse('https://edge.example:444/b'), same: false),
        (first: Uri.parse('https://edge.example/a'), second: Uri.parse('https://other.example/b'), same: false),
      ];

      for (final testCase in cases) {
        expect(
          sameOrigin(testCase.first, testCase.second),
          testCase.same,
          reason: '${testCase.first} versus ${testCase.second}',
        );
      }
    });

    test('cross-origin redirects remove credential and device headers without mutating input', () {
      const headers = <String, String>{
        'X-Device-ID': 'device-private',
        'X-HWID': 'hardware-private',
        'x-client-secret': 'client-private',
        'Authorization': 'Bearer private',
        'Cookie': 'session=private',
        'X-API-Key': 'api-private',
        'Accept-Language': 'ru',
        'X-Trace-Mode': 'short',
      };

      final sanitized = redirectHeaders(headers, allowSensitive: false)!;

      expect(sanitized, {'Accept-Language': 'ru', 'X-Trace-Mode': 'short'});
      expect(headers, containsPair('X-Device-ID', 'device-private'));
      expect(headers, containsPair('Authorization', 'Bearer private'));
      expect(identical(sanitized, headers), isFalse);
    });

    test('same-origin redirects receive a defensive copy of every request header', () {
      const headers = {'X-Device-ID': 'device-private', 'Accept-Language': 'ru'};

      final copied = redirectHeaders(headers, allowSensitive: true)!;

      expect(copied, headers);
      expect(identical(copied, headers), isFalse);
    });

    test('allows only HTTP targets and never downgrades HTTPS', () {
      final source = Uri.parse('https://edge.example/sub/private-token');
      final cases = <({Uri target, bool allowed})>[
        (target: Uri.parse('https://other.example/sub'), allowed: true),
        (target: Uri.parse('http://edge.example/sub'), allowed: false),
        (target: Uri.parse('marten://import?url=private'), allowed: false),
        (target: Uri.parse('file:///tmp/profile'), allowed: false),
      ];

      for (final testCase in cases) {
        expect(isAllowedRedirect(source, testCase.target), testCase.allowed, reason: testCase.target.toString());
      }
      expect(
        isAllowedRedirect(Uri.parse('http://edge.example/start'), Uri.parse('https://edge.example/secure')),
        isTrue,
      );
      expect(isAllowedRedirect(Uri.parse('http://edge.example/start'), Uri.parse('http://other.example/next')), isTrue);
    });

    test('returns empty or missing header maps without adding credentials', () {
      expect(redirectHeaders(null, allowSensitive: false), isNull);
      expect(redirectHeaders(const {}, allowSensitive: false), isEmpty);
    });
  });
}
