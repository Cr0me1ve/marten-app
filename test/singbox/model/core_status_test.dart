import 'package:flutter_test/flutter_test.dart';
import 'package:marten/features/connection/model/connection_failure.dart';
import 'package:marten/martencore/generated/v2/hcore/hcore.pb.dart';
import 'package:marten/singbox/model/core_status.dart';

void main() {
  group('native core status snapshots', () {
    test('already stopped is an ordinary terminal state without an alert', () {
      final status = CoreStatus.fromCoreInfo(
        CoreInfoResponse(coreState: CoreStates.STOPPED, messageType: MessageType.ALREADY_STOPPED),
      );

      expect(status, isA<CoreStopped>().having((value) => value.alert, 'alert', isNull));
      expect(status.getCoreAlert(), isNull);
    });

    test('preserves the four public lifecycle states', () {
      final states = <CoreStates>[CoreStates.STOPPED, CoreStates.STARTING, CoreStates.STARTED, CoreStates.STOPPING];

      for (final state in states) {
        final status = CoreStatus.fromCoreInfo(CoreInfoResponse(coreState: state, messageType: MessageType.EMPTY));

        expect(status is CoreStopped, state == CoreStates.STOPPED, reason: state.toString());
        expect(status is CoreStarting, state == CoreStates.STARTING, reason: state.toString());
        expect(status is CoreStarted, state == CoreStates.STARTED, reason: state.toString());
        expect(status is CoreStopping, state == CoreStates.STOPPING, reason: state.toString());
      }
    });

    test('maps a stopped config error into an actionable connection failure', () {
      final status = CoreStatus.fromCoreInfo(
        CoreInfoResponse(
          coreState: CoreStates.STOPPED,
          messageType: MessageType.ERROR_PARSING_CONFIG,
          message: 'invalid profile',
        ),
      );

      expect(status, isA<CoreStopped>().having((value) => value.alert, 'alert', CoreAlert.emptyConfiguration));
      expect(status.getCoreAlert(), isA<ConnectionFailure>());
    });
  });

  group('event status parsing', () {
    test('parses each recognized lifecycle event', () {
      final events = <({String event, String state})>[
        (event: 'Stopped', state: 'Stopped'),
        (event: 'Starting', state: 'Starting'),
        (event: 'Started', state: 'Started'),
        (event: 'Stopping', state: 'Stopping'),
      ];

      for (final testCase in events) {
        final status = CoreStatus.fromEvent({'status': testCase.event});

        expect(status is CoreStopped, testCase.state == 'Stopped', reason: testCase.event);
        expect(status is CoreStarting, testCase.state == 'Starting', reason: testCase.event);
        expect(status is CoreStarted, testCase.state == 'Started', reason: testCase.event);
        expect(status is CoreStopping, testCase.state == 'Stopping', reason: testCase.event);
      }
    });

    test('retains an unknown stop alert and its message for diagnosis', () {
      final status = CoreStatus.fromEvent({
        'status': 'Stopped',
        'alert': 'future-alert',
        'message': 'safe diagnostic message',
      });

      expect(status, isA<CoreStopped>());
      final stopped = status as CoreStopped;
      expect(stopped.alert, CoreAlert.unknown);
      expect(stopped.message, 'future-alert: safe diagnostic message');
      expect(stopped.getCoreAlert(), isNull);
    });

    test('rejects an unknown lifecycle state', () {
      expect(() => CoreStatus.fromEvent({'status': 'Connected'}), throwsA(isA<Exception>()));
    });
  });
}
