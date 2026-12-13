import 'package:flutter_test/flutter_test.dart';
import 'package:marten/martencore/core_log_deduplicator.dart';
import 'package:marten/martencore/generated/google/protobuf/timestamp.pb.dart';
import 'package:marten/martencore/generated/v2/hcore/hcore.pb.dart';

void main() {
  LogMessage event({
    required DateTime time,
    String message = 'same observer event',
    LogLevel level = LogLevel.INFO,
    LogType type = LogType.SERVICE,
  }) => LogMessage(level: level, type: type, message: message, time: Timestamp.fromDateTime(time));

  group('CoreLogDeduplicator', () {
    test('drops only the exact timestamped event delivered through another observer', () {
      final deduplicator = CoreLogDeduplicator();
      final sharedEvent = event(time: DateTime.utc(2026, 7, 19, 14, 17, 12, 503));

      expect(deduplicator.shouldAccept(sharedEvent), isTrue);
      expect(deduplicator.shouldAccept(LogMessage.fromBuffer(sharedEvent.writeToBuffer())), isFalse);
      expect(deduplicator.shouldAccept(sharedEvent), isFalse);
    });

    test('preserves repeated diagnostics with distinct timestamps, including one microsecond apart', () {
      final deduplicator = CoreLogDeduplicator();
      final first = DateTime.utc(2026, 7, 19, 14, 17, 12);

      expect(deduplicator.shouldAccept(event(time: first)), isTrue);
      expect(deduplicator.shouldAccept(event(time: first.add(const Duration(microseconds: 1)))), isTrue);
    });

    test('each stable identity field distinguishes otherwise identical events', () {
      final deduplicator = CoreLogDeduplicator();
      final time = DateTime.utc(2026, 7, 19, 14, 17, 12);

      expect(deduplicator.shouldAccept(event(time: time)), isTrue);
      expect(deduplicator.shouldAccept(event(time: time, message: 'different text')), isTrue);
      expect(deduplicator.shouldAccept(event(time: time, level: LogLevel.WARNING)), isTrue);
      expect(deduplicator.shouldAccept(event(time: time, type: LogType.CORE)), isTrue);
      expect(deduplicator.shouldAccept(event(time: time)), isFalse);
    });

    test('FIFO capacity evicts only the oldest identity and clear starts a new buffer epoch', () {
      final deduplicator = CoreLogDeduplicator(capacity: 2);
      final first = DateTime.utc(2026, 7, 19, 14, 17, 12);
      final second = first.add(const Duration(seconds: 1));
      final third = first.add(const Duration(seconds: 2));

      expect(deduplicator.shouldAccept(event(time: first)), isTrue);
      expect(deduplicator.shouldAccept(event(time: second)), isTrue);
      expect(deduplicator.shouldAccept(event(time: third)), isTrue);
      expect(deduplicator.shouldAccept(event(time: second)), isFalse);
      expect(deduplicator.shouldAccept(event(time: first)), isTrue, reason: 'the first identity was evicted');
      expect(deduplicator.shouldAccept(event(time: first)), isFalse);

      deduplicator.clear();
      expect(deduplicator.shouldAccept(event(time: first)), isTrue);
    });

    test('does not collapse timestamp-less diagnostics because event identity is uncertain', () {
      final deduplicator = CoreLogDeduplicator();
      final first = LogMessage(level: LogLevel.INFO, type: LogType.SERVICE, message: 'no timestamp');
      final second = LogMessage(level: LogLevel.INFO, type: LogType.SERVICE, message: 'no timestamp');

      expect(first.hasTime(), isFalse);
      expect(second.hasTime(), isFalse);
      expect(deduplicator.shouldAccept(first), isTrue);
      expect(deduplicator.shouldAccept(second), isTrue);
    });
  });
}
