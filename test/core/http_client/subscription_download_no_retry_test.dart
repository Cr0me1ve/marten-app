import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marten/core/http_client/dio_http_client.dart';

final class _NativeHttpOverrides extends HttpOverrides {}

Future<void> _expectDownloadStopsAfterTerminalResponse(int statusCode) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final client = DioHttpClient(timeout: const Duration(seconds: 3), userAgent: 'Marten-test', debug: false);
  final directory = await Directory.systemTemp.createTemp('marten-terminal-download-');
  var requestCount = 0;
  final serving = server.listen((request) async {
    requestCount++;
    request.response.statusCode = statusCode;
    request.response.write('synthetic response body');
    await request.response.close();
  });
  client.port = server.port;
  final nativeHttpClient = _NativeHttpOverrides().createHttpClient(null);

  try {
    await HttpOverrides.runZoned(() async {
      await expectLater(
        client.download(
          'http://127.0.0.1:${server.port}/subscription',
          '${directory.path}/download.json',
          proxyOnly: true,
        ),
        throwsA(
          isA<DioException>().having((error) => error.response?.statusCode, 'terminal response status', statusCode),
        ),
      );
    }, createHttpClient: (_) => nativeHttpClient);

    expect(requestCount, 1, reason: 'a terminal HTTP response must not trigger a retry');
    expect(await File('${directory.path}/download.json').exists(), isFalse);
  } finally {
    await serving.cancel();
    await server.close(force: true);
    client.close();
    if (await directory.exists()) await directory.delete(recursive: true);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('subscription download terminal responses', () {
    for (final statusCode in <int>[HttpStatus.notFound, HttpStatus.conflict, HttpStatus.serviceUnavailable]) {
      test('returns HTTP $statusCode after one loopback request', () async {
        await _expectDownloadStopsAfterTerminalResponse(statusCode);
      });
    }
  });
}
