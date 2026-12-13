import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:marten/features/connection/data/turncoat_liveness_notifier.dart';
import 'package:marten/martencore/marten_core_service_provider.dart';

void main() {
  group('turncoat liveness log detection', () {
    late ProviderContainer container;

    setUp(() {
      container = ProviderContainer();
      // Build the notifier against the production core-service provider, as
      // the connection flow does before it arms a TURNcoat startup cycle.
      container.read(martenCoreServiceProvider);
      container.read(turncoatLivenessNotifierProvider);
    });

    tearDown(() {
      container.dispose();
    });

    testWidgets('verified route proof settles the armed generation and cancels its timeout', (tester) async {
      final notifier = container.read(turncoatLivenessNotifierProvider.notifier);

      notifier.arm(inUse: true, selectedTag: 'selected-route');
      final generation = notifier.generation;
      notifier.acceptVerifiedRouteProof(expectedGeneration: generation);

      expect(
        container.read(turncoatLivenessNotifierProvider),
        const TurncoatLivenessState(inUse: true, live: true, routeActive: true),
      );

      // testWidgets supplies fake time through WidgetTester, so this exercises
      // the real timer callback without sleeping for 75 seconds.
      await tester.pump(TurncoatLivenessNotifier.connectTimeout + const Duration(seconds: 1));
      expect(container.read(turncoatLivenessNotifierProvider).timedOut, isFalse);
    });

    test('verified route proof rejects generations made stale by re-arm or reset', () {
      final notifier = container.read(turncoatLivenessNotifierProvider.notifier);

      notifier.arm(inUse: true, selectedTag: 'first-route');
      final firstGeneration = notifier.generation;
      notifier.arm(inUse: true, selectedTag: 'replacement-route');
      final rearmedGeneration = notifier.generation;

      notifier.acceptVerifiedRouteProof(expectedGeneration: firstGeneration);
      expect(container.read(turncoatLivenessNotifierProvider), const TurncoatLivenessState(inUse: true));

      notifier.reset();
      notifier.acceptVerifiedRouteProof(expectedGeneration: rearmedGeneration);
      expect(container.read(turncoatLivenessNotifierProvider), const TurncoatLivenessState());
    });

    test('Android ordinary-network admission settles route proof before its first async gate', () {
      final source = File('lib/features/connection/notifier/connection_notifier.dart').readAsStringSync();
      const admissionMethod = 'Future<void> _admitAndroidOrdinaryNetworking(int? epoch) async {';
      final methodStart = source.indexOf(admissionMethod);
      expect(methodStart, greaterThanOrEqualTo(0), reason: 'ordinary-network admission method must exist');

      final routeProof = source.indexOf(
        'turncoatLiveness.acceptVerifiedRouteProof(expectedGeneration: turncoatLivenessGeneration);',
        methodStart,
      );
      final firstAsyncGate = source.indexOf('await strictVpnEgressGate.admitVerifiedVpnRoute()', methodStart);
      expect(routeProof, greaterThanOrEqualTo(0), reason: 'verified Android route proof must settle TURNcoat liveness');
      expect(
        firstAsyncGate,
        greaterThanOrEqualTo(0),
        reason: 'ordinary-network admission must retain its strict VPN gate',
      );
      expect(routeProof, lessThan(firstAsyncGate));
    });

    test('timed out state stops holding the UI in connecting', () {
      const state = TurncoatLivenessState(inUse: true, timedOut: true);

      expect(state.isWaitingForLive, isFalse);
      expect(state.copyWith(live: true, timedOut: false).isWaitingForLive, isFalse);
    });

    test('route activity count participates in state identity', () {
      expect(
        const TurncoatLivenessState(inUse: true, live: true, routeActive: true, routeActivityCount: 1),
        isNot(const TurncoatLivenessState(inUse: true, live: true, routeActive: true, routeActivityCount: 2)),
      );
    });

    group('carrier and backend evidence are separate startup contracts', () {
      final scenarios = [
        (
          name: 'idle before first marker',
          state: const TurncoatLivenessState(),
          terminal: true,
          startup: false,
          route: false,
        ),
        (
          name: 'carrier pending',
          state: const TurncoatLivenessState(inUse: true),
          terminal: false,
          startup: false,
          route: false,
        ),
        (
          name: 'live carrier without backend RX',
          state: const TurncoatLivenessState(inUse: true, live: true),
          terminal: true,
          startup: true,
          route: false,
        ),
        (
          name: 'backend RX without live carrier',
          state: const TurncoatLivenessState(inUse: true, routeActive: true),
          terminal: false,
          startup: false,
          route: false,
        ),
        (
          name: 'live carrier and backend RX',
          state: const TurncoatLivenessState(inUse: true, live: true, routeActive: true),
          terminal: true,
          startup: true,
          route: true,
        ),
        (
          name: 'startup timed out',
          state: const TurncoatLivenessState(inUse: true, timedOut: true),
          terminal: true,
          startup: true,
          route: true,
        ),
      ];
      for (final scenario in scenarios) {
        test(scenario.name, () {
          expect(isTerminalTurncoatLivenessState(scenario.state), scenario.terminal);
          expect(isTerminalTurncoatStartupWaitState(scenario.state, armedForTurncoat: true), scenario.startup);
          expect(isTerminalTurncoatStartupRouteWaitState(scenario.state, armedForTurncoat: true), scenario.route);
          if (!scenario.state.inUse) {
            expect(isTerminalTurncoatStartupWaitState(scenario.state, armedForTurncoat: false), isTrue);
            expect(isTerminalTurncoatStartupRouteWaitState(scenario.state, armedForTurncoat: false), isTrue);
          }
        });
      }
    });

    test('does not treat config dumps as active TURNcoat usage', () {
      const configDump = 'Current Config is: {"outbounds":[{"type":"turncoat","tag":"hidden-turncoat"}]}';

      expect(isTurncoatInUseLogLine(configDump), isFalse);
    });

    test('detects real TURNcoat outbound activity', () {
      expect(isTurncoatInUseLogLine('turncoat: opening stream for example.com:443'), isTrue);
      expect(isTurncoatInUseLogLine('turncoat: opening packet conn for 1.1.1.1:53'), isTrue);
      expect(isTurncoatInUseLogLine('turncoat: opening packet association for backend:443'), isTrue);
      expect(isTurncoatInUseLogLine('turncoat: dialer ready, peer=127.0.0.1:56000'), isTrue);
      expect(isTurncoatInUseLogLine('[turncoat] live streams active=0 ready=0 total=12'), isTrue);
      expect(isTurncoatInUseLogLine('[Captcha] manual captcha triggered'), isTrue);
    });

    test('detects active session promotion', () {
      expect(isTurncoatPromotedLogLine('[session 0] promoted to active TX pool'), isTrue);
      expect(isTurncoatPromotedLogLine('[turncoat] live streams active=1 ready=0 total=12'), isTrue);
      expect(isTurncoatPromotedLogLine('[turncoat] live streams active=0 ready=2 total=12'), isTrue);
      expect(isTurncoatPromotedLogLine('[turncoat] live streams active=0 ready=0 total=12'), isFalse);
    });

    test('distinguishes real backend RX from carrier-only probe acknowledgements', () {
      expect(isTurncoatBackendRxLogLine('[session 1] promoted to active TX pool (RX proof received)'), isTrue);
      expect(
        isTurncoatBackendRxLogLine('[session 1] promoted to active TX pool (probe burst acked in 164ms)'),
        isFalse,
      );
      expect(isTurncoatBackendRxLogLine('[turncoat] live streams active=10 ready=10 total=10'), isFalse);
    });

    test('detects runtime traffic on the selected backend outbound only', () {
      const selected = 'США 2 | ОБХОД БЕЛЫХ СПИСКОВ';

      expect(
        isSelectedOutboundActivityLogLine(
          'INFO[0015] outbound/hysteria2[США 2 | ОБХОД БЕЛЫХ СПИСКОВ]: outbound connection to www.gstatic.com:443',
          selected,
        ),
        isTrue,
      );
      expect(
        isSelectedOutboundActivityLogLine(
          'INFO[0016] outbound/hysteria2[США 2 | ОБХОД БЕЛЫХ СПИСКОВ]: outbound packet connection to 8.8.4.4:443',
          selected,
        ),
        isTrue,
      );
      expect(
        isSelectedOutboundActivityLogLine(
          'INFO outbound/turncoat[США 2 | ОБХОД БЕЛЫХ СПИСКОВ turncoat]: turncoat: opening packet conn',
          selected,
        ),
        isFalse,
      );
      expect(
        isSelectedOutboundActivityLogLine(
          'INFO[0015] outbound/hysteria2[ГЕРМАНИЯ 1]: outbound connection to www.gstatic.com:443',
          selected,
        ),
        isFalse,
      );
    });
  });
}
