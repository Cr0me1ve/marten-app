import 'package:flutter_test/flutter_test.dart';
import 'package:intl/intl.dart';
import 'package:marten/utils/date_time_formatter.dart';

void main() {
  late String? previousLocale;

  setUp(() {
    previousLocale = Intl.defaultLocale;
    Intl.defaultLocale = 'en_US';
  });

  tearDown(() {
    Intl.defaultLocale = previousLocale;
  });

  group('subscription update timestamps', () {
    test('shows the time alone for updates on the same local calendar day', () {
      final cases = <({DateTime now, DateTime updated})>[
        (now: DateTime(2026, 8, 15, 17, 41), updated: DateTime(2026, 8, 15, 9, 18)),
        (now: DateTime(2026, 1, 1, 0, 1), updated: DateTime(2026)),
      ];

      for (final testCase in cases) {
        final value = testCase.updated.formatSubscriptionUpdate(now: testCase.now);

        expect(value, DateFormat.Hm().format(testCase.updated));
        expect(value, isNot(contains(testCase.updated.year.toString())));
      }
    });

    test('shows month, day, and time when the update is on a different local day', () {
      final cases = <({DateTime now, DateTime updated})>[
        (now: DateTime(2026, 8, 15, 17, 41), updated: DateTime(2026, 8, 14, 9, 18)),
        (now: DateTime(2026, 1, 1, 0, 1), updated: DateTime(2025, 12, 31, 23, 59)),
      ];

      for (final testCase in cases) {
        final value = testCase.updated.formatSubscriptionUpdate(now: testCase.now);

        expect(value, DateFormat.MMMd().add_Hm().format(testCase.updated));
        expect(value, isNot(contains(testCase.updated.year.toString())));
      }
    });

    test('accepts deterministic UTC inputs after converting both values to local time', () {
      final now = DateTime.utc(2026, 8, 15, 17, 41);
      final updated = DateTime.utc(2026, 8, 14, 9, 18);

      final value = updated.formatSubscriptionUpdate(now: now);

      expect(value, DateFormat.MMMd().add_Hm().format(updated.toLocal()));
    });
  });

  test('format includes a localized date and time', () {
    final value = DateTime(2026, 8, 15, 17, 41).format();

    expect(value, DateFormat.yMMMd().add_Hm().format(DateTime(2026, 8, 15, 17, 41)));
  });
}
