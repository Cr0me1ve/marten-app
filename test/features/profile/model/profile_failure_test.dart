import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:marten/core/localization/translations.dart';
import 'package:marten/features/profile/model/profile_failure.dart';

void main() {
  late TranslationsEn english;
  late TranslationsEn russian;

  setUpAll(() async {
    english = await AppLocale.en.build();
    russian = await AppLocale.ru.build();
  });

  group('presentProfileUpdateError', () {
    test('device-limit copy replaces the generic action in English and Russian', () {
      expect(
        presentProfileUpdateError(english, const ProfileFailure.deviceLimit(), action: 'Update profile'),
        'The device limit for this subscription has been reached',
      );
      expect(
        presentProfileUpdateError(russian, const ProfileFailure.deviceLimit(), action: 'Обновить подписку'),
        'Достигнут лимит устройств для этой подписки',
      );
    });

    test('ordinary profile errors keep the caller action and localized failure', () {
      expect(
        presentProfileUpdateError(english, const ProfileFailure.notFound(), action: 'Retry'),
        'Retry: Profile not found',
      );
      expect(
        presentProfileUpdateError(russian, const ProfileFailure.notFound(), action: 'Повторить'),
        'Повторить: Профиль не найден',
      );
    });
  });

  test('every shipped locale has nonempty device-limit copy', () async {
    final projectRoot = Directory.current.path;
    final englishFile = File('$projectRoot/assets/translations/en.i18n.json');
    final englishJson = jsonDecode(await englishFile.readAsString()) as Map<String, dynamic>;
    final englishProfiles = (englishJson['errors'] as Map<String, dynamic>)['profiles'] as Map<String, dynamic>;
    final englishDeviceLimit = englishProfiles['deviceLimit'] as String?;

    expect(englishDeviceLimit, isNotEmpty);

    final translationFiles = Directory('$projectRoot/assets/translations')
        .listSync()
        .whereType<File>()
        .where((file) => file.path.endsWith('.i18n.json') && !file.path.endsWith('/en.i18n.json'))
        .toList();

    expect(translationFiles, isNotEmpty, reason: 'the English default must have translated locale siblings');
    for (final file in translationFiles) {
      final translations = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      final profiles = (translations['errors'] as Map<String, dynamic>)['profiles'] as Map<String, dynamic>;
      final deviceLimit = profiles['deviceLimit'];

      expect(deviceLimit, isA<String>(), reason: file.path);
      expect((deviceLimit as String).trim(), isNotEmpty, reason: file.path);
      expect(deviceLimit, isNot(englishDeviceLimit), reason: file.path);
    }
  });
}
