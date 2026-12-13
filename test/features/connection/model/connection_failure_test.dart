import 'package:flutter_test/flutter_test.dart';
import 'package:marten/core/localization/translations.dart';
import 'package:marten/features/connection/model/connection_failure.dart';

void main() {
  group('localized connection failures', () {
    for (final locale in [AppLocale.ru, AppLocale.en]) {
      test('${locale.languageCode}: startup, route and missing-profile failures have distinct readable copy', () async {
        final t = await locale.build();
        final startup = const ConnectionFailure.unexpected('failed to start background core').present(t);
        expect(startup, (type: t.errors.connection.connectionError, message: t.errors.connection.startFailedMsg));
        final selected = const ConnectionFailure.unexpected(
          'selected route failed startup connectivity check',
        ).present(t);
        expect(selected, (
          type: locale == AppLocale.ru ? 'сервер недоступен' : t.errors.connection.connectionError,
          message: locale == AppLocale.ru ? null : t.errors.connection.selectedRouteFailedMsg,
        ));
        expect(
          t.errors.connection.selectedRouteFailedMsg,
          locale == AppLocale.ru
              ? 'Выбранный сервер недоступен. Подключение остановлено.'
              : 'The selected server is unavailable. Connection was stopped.',
        );
        expect(const ConnectionFailure.invalidConfig(missingProfileConfigFailureMessage).present(t), (
          type: t.errors.profiles.notFound,
          message: null,
        ));
        if (locale == AppLocale.ru) {
          expect(startup.type, 'Ошибка подключения');
          expect(startup.message, contains('Проверьте интернет'));
          expect(t.errors.profiles.notFound, 'Профиль не найден');
        }
      });
    }
  });

  group('startup failure classification', () {
    const transient = [
      'createService - null',
      'foreground core setup timed out on 127.0.0.1:17078',
      'foreground core did not answer on 127.0.0.1:17078',
      'no available foreground core gRPC port in 17078-17120',
      'no available background core gRPC port in 17078-17120',
      'starting background core timed out',
      'background core is not started yet!',
      'selected route failed startup connectivity check',
      'startup route test timed out',
      'connection timed out while waiting for TURNcoat route',
      'missing default interface',
      'network is unreachable',
    ];
    for (final message in transient) {
      test(message, () {
        expect(looksLikeCoreStartConnectivityError(message), isTrue);
        expect(looksLikeCoreStartConnectivityError('  $message  '.toUpperCase()), isTrue);
      });
    }
    for (final message in <Object?>[
      null,
      '',
      'bad json',
      'bad option',
      'missing vpn permission',
      'missing notification permission',
    ]) {
      test('does not treat $message as a network startup failure', () {
        expect(looksLikeCoreStartConnectivityError(message), isFalse);
      });
    }
  });
}
