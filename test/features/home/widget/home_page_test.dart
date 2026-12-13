import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('connected reconciliation persists a changed selected tag without a duplicate core select or route probe', () {
    final source = File('lib/features/home/widget/home_page.dart').readAsStringSync();
    final listenerStart = source.indexOf('ref.listen(connectionNotifierProvider');
    final scaffoldStart = source.indexOf('return Scaffold(', listenerStart);
    expect(listenerStart, isNonNegative);
    expect(scaffoldStart, greaterThan(listenerStart));
    final connectedListener = source.substring(listenerStart, scaffoldStart);

    expect(
      connectedListener,
      contains('rememberedForOutbounds(activeProfile.id, outbounds, origin: routeSelectionOrigin(activeProfile))'),
    );
    expect(connectedListener, contains('final androidSelection = PlatformUtils.isAndroid'));
    expect(connectedListener, contains('.androidSubscriptionSelectionForOutbounds('));
    expect(connectedListener, contains('androidSubscriptionSelection: androidSelection,'));
    expect(connectedListener, contains('remembered != tag && !ambiguousSelectionTags(outbounds).contains(tag)'));
    expect(
      connectedListener,
      contains('if (androidSelection == null && remembered != tag && !ambiguousSelectionTags(outbounds).contains(tag))'),
      reason: 'Android source continuity must not be rewritten from the generic remembered fallback',
    );
    expect(connectedListener, contains('selectedProxyByProfileProvider.notifier)'));
    expect(connectedListener, contains('.selectForOutbounds(activeProfile.id, tag, outbounds'));
    expect(connectedListener, contains('completed\n      // the fresh route probe before Connected is published'));
    expect(connectedListener, isNot(contains('proxyRepositoryProvider')));
    expect(connectedListener, isNot(contains('.selectProxy(')));
    expect(connectedListener, isNot(contains('verifyConnectedRoute')));
  });
}
