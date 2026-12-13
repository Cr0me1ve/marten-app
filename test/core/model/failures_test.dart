import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marten/core/localization/translations.dart';
import 'package:marten/core/model/failures.dart';

const _privateUrl = 'https://private.example/sub?token=private-token';
const _privateResponse = 'request to private.example with private-token failed';

DioException _httpError(int statusCode) {
  final request = RequestOptions(path: _privateUrl);
  return DioException.badResponse(
    statusCode: statusCode,
    requestOptions: request,
    response: Response<void>(requestOptions: request, statusCode: statusCode),
  );
}

DioException _connectionError() => DioException.connectionError(
  requestOptions: RequestOptions(path: _privateUrl),
  reason: _privateResponse,
);

void _expectNoPrivateDetails(({String type, String? message}) pair) {
  final rendered = pair.type + (pair.message ?? '');
  expect(rendered, isNot(contains(_privateUrl)));
  expect(rendered, isNot(contains('private.example')));
  expect(rendered, isNot(contains('private-token')));
}

void main() {
  group('English HTTP presentation', () {
    test('uses clear messages for common subscription responses', () async {
      final translations = await AppLocale.en.build();
      final cases = <({int status, String type, String message})>[
        (
          status: 404,
          type: 'Subscription not found',
          message: 'The server could not find this subscription. Check the link or import a new one.',
        ),
        (status: 429, type: 'Error 429', message: 'Too many requests. Wait a bit and try again.'),
        (status: 500, type: 'Error 500', message: 'The server had an error. Try again later.'),
        (
          status: 410,
          type: 'Subscription expired',
          message: 'This subscription has expired. Renew it or import a new link.',
        ),
      ];

      for (final testCase in cases) {
        final pair = _httpError(testCase.status).present(translations);
        expect(pair, (type: testCase.type, message: testCase.message), reason: 'HTTP ${testCase.status}');
        _expectNoPrivateDetails(pair);
      }
    });

    test('reports connection failures without exposing request metadata', () async {
      final translations = await AppLocale.en.build();

      final pair = _connectionError().present(translations);

      expect(pair.type, translations.errors.connection.connectionError);
      expect(pair.message, 'Could not connect. Check your internet connection and try again.');
      _expectNoPrivateDetails(pair);
    });
  });

  group('Russian HTTP presentation', () {
    test('maps subscription and terminal statuses to localized messages', () async {
      final translations = await AppLocale.ru.build();
      final cases = <({int status, String type, String? message})>[
        (
          status: 404,
          type: 'подписка не найдена',
          message: 'Сервер не нашёл эту подписку. Проверьте ссылку или импортируйте новую.',
        ),
        (
          status: 410,
          type: 'Подписка истекла',
          message: 'Эта подписка истекла. Обновите или импортируйте новую ссылку.',
        ),
        (
          status: 403,
          type: 'Подписка привязана к другому устройству',
          message: 'Эта подписка привязана к другому устройству. Обратитесь к оператору для переноса.',
        ),
        (status: 503, type: 'сервер недоступен', message: null),
        (status: 499, type: 'Ошибка 499', message: 'Сервер отклонил запрос. Проверьте ссылку или доступ.'),
        (status: 599, type: 'Ошибка 599', message: 'На сервере проблема. Попробуйте позже.'),
      ];

      for (final testCase in cases) {
        final pair = _httpError(testCase.status).present(translations);
        expect(pair, (type: testCase.type, message: testCase.message), reason: 'HTTP ${testCase.status}');
        _expectNoPrivateDetails(pair);
      }
    });

    test('keeps network failures short and private', () async {
      final translations = await AppLocale.ru.build();

      final connection = _connectionError().present(translations);
      final unavailable = _httpError(503).present(translations);

      expect(connection, (type: 'сервер недоступен', message: null));
      expect(unavailable, (type: 'сервер недоступен', message: null));
      _expectNoPrivateDetails(connection);
      _expectNoPrivateDetails(unavailable);
    });
  });
}
