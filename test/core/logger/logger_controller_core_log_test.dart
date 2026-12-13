import 'package:flutter_test/flutter_test.dart';
import 'package:loggy/loggy.dart';
import 'package:marten/core/logger/logger_controller.dart';

class _CapturingPrinter extends LoggyPrinter {
  final records = <LogRecord>[];

  @override
  void onLog(LogRecord record) => records.add(record);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final scenario in <({LogLevel level, bool debugBuild, bool forward})>[
    (level: LogLevel.debug, debugBuild: true, forward: true),
    (level: LogLevel.info, debugBuild: true, forward: true),
    (level: LogLevel.warning, debugBuild: true, forward: true),
    (level: LogLevel.error, debugBuild: true, forward: true),
    (level: LogLevel.debug, debugBuild: false, forward: false),
    (level: LogLevel.info, debugBuild: false, forward: false),
    (level: LogLevel.warning, debugBuild: false, forward: true),
    (level: LogLevel.error, debugBuild: false, forward: true),
  ]) {
    test(
      '${scenario.debugBuild ? 'debug' : 'release'} core forwarding for ${scenario.level.name}',
      () => expect(
        shouldForwardCoreLogToDiagnosticPrinters(scenario.level, debugBuild: scenario.debugBuild),
        scenario.forward,
      ),
    );
  }

  test('onCoreLog keeps the persisted core line in console and crash diagnostics only', () {
    final console = _CapturingPrinter();
    final appLog = _CapturingPrinter();
    final diagnostic = _CapturingPrinter();
    final controller = LoggerController(console, {'app': appLog, 'diagnostic': diagnostic});

    controller.onCoreLog(LogRecord(LogLevel.warning, 'core warning should be visible to diagnostics', 'test'));

    expect(console.records, hasLength(1));
    expect(console.records.single.message, 'core warning should be visible to diagnostics');
    expect(appLog.records, isEmpty);
    expect(diagnostic.records, hasLength(1));
    expect(diagnostic.records.single.message, 'core warning should be visible to diagnostics');
    expect(diagnostic.records.single.loggerName, 'test');
  });
}
