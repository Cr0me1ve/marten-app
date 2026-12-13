import 'package:flutter_test/flutter_test.dart';
import 'package:marten/features/proxy/model/proxy_failure.dart';
import 'package:marten/martencore/core_operation_cancellation.dart';

void main() {
  group('ProxyFailure.isCancellation', () {
    test('recognizes only the exact core operation cancellation sentinel', () {
      expect(ProxyFailure.unexpected(coreOperationCancelledMessage).isCancellation, isTrue);
      expect(ProxyFailure.unexpected('$coreOperationCancelledMessage ').isCancellation, isFalse);
      expect(ProxyFailure.unexpected('unrelated RPC failure').isCancellation, isFalse);
      expect(ProxyFailure.unexpected(StateError(coreOperationCancelledMessage)).isCancellation, isFalse);
    });

    test('does not classify other proxy failures as operation cancellation', () {
      expect(ProxyFailure.serviceNotRunning().isCancellation, isFalse);
      expect(ProxyFailure.unknownIp().isCancellation, isFalse);
      expect(ProxyFailure.unableToRetrieveIp(coreOperationCancelledMessage).isCancellation, isFalse);
    });
  });
}
