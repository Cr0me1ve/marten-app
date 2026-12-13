import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:marten/features/connection/data/desktop_route_recovery.dart';

const _generation = 41;

DesktopRouteObservation _observation(
  DesktopRouteHealth health, {
  int generation = _generation,
  bool transportRefreshed = false,
}) => (health: health, generation: generation, transportRefreshed: transportRefreshed);

void main() {
  group('recoverDesktopRouteOnce', () {
    test('restarts only for an exact core-stopped or TUN-failed observation', () async {
      for (final health in [DesktopRouteHealth.coreStopped, DesktopRouteHealth.tunFailed]) {
        var verifyCalls = 0;
        final observations = <bool>[];

        final result = await recoverDesktopRouteOnce(
          generation: _generation,
          isCurrent: () => true,
          observe: (generation, refreshTransport) async {
            expect(generation, _generation);
            observations.add(refreshTransport);
            return _observation(health);
          },
          verify: () async {
            verifyCalls++;
            return true;
          },
        );

        expect(result, DesktopRouteRecoveryResult.restart);
        expect(observations, [false]);
        expect(verifyCalls, 0);
      }

      final staleFatalResult = await recoverDesktopRouteOnce(
        generation: _generation,
        isCurrent: () => true,
        observe: (_, _) async => _observation(DesktopRouteHealth.tunFailed, generation: _generation + 1),
        verify: () async => true,
      );

      expect(staleFatalResult, DesktopRouteRecoveryResult.superseded);
    });

    test('tries the current transport before refreshing, then proves the refreshed one', () async {
      final calls = <String>[];
      var verifyCalls = 0;

      final result = await recoverDesktopRouteOnce(
        generation: _generation,
        isCurrent: () => true,
        observe: (_, refreshTransport) async {
          calls.add('observe:$refreshTransport');
          if (refreshTransport) {
            return _observation(DesktopRouteHealth.active, transportRefreshed: true);
          }
          return _observation(DesktopRouteHealth.active);
        },
        verify: () async {
          calls.add('verify');
          return ++verifyCalls == 2;
        },
      );

      expect(result, DesktopRouteRecoveryResult.restored);
      expect(calls, ['observe:false', 'verify', 'observe:true', 'verify', 'observe:false']);
    });

    test('restores from a fresh proof on the existing transport without refreshing it', () async {
      final calls = <String>[];

      final result = await recoverDesktopRouteOnce(
        generation: _generation,
        isCurrent: () => true,
        observe: (_, refreshTransport) async {
          calls.add('observe:$refreshTransport');
          return _observation(DesktopRouteHealth.active);
        },
        verify: () async {
          calls.add('verify');
          return true;
        },
      );

      expect(result, DesktopRouteRecoveryResult.restored);
      expect(calls, ['observe:false', 'verify', 'observe:false']);
    });

    test('requires an exact active refreshed transport before a second proof', () async {
      final invalidRefreshes = [
        (
          name: 'non-active health',
          observation: _observation(DesktopRouteHealth.proxyOnly, transportRefreshed: true),
          result: DesktopRouteRecoveryResult.pending,
        ),
        (
          name: 'wrong generation',
          observation: _observation(DesktopRouteHealth.active, generation: _generation + 1, transportRefreshed: true),
          result: DesktopRouteRecoveryResult.superseded,
        ),
        (
          name: 'transport was not refreshed',
          observation: _observation(DesktopRouteHealth.active),
          result: DesktopRouteRecoveryResult.pending,
        ),
      ];

      for (final invalid in invalidRefreshes) {
        var observeCalls = 0;
        var verifyCalls = 0;

        final result = await recoverDesktopRouteOnce(
          generation: _generation,
          isCurrent: () => true,
          observe: (_, _) async {
            observeCalls++;
            return observeCalls == 1 ? _observation(DesktopRouteHealth.active) : invalid.observation;
          },
          verify: () async {
            verifyCalls++;
            return false;
          },
        );

        expect(result, invalid.result, reason: invalid.name);
        expect(observeCalls, 2, reason: invalid.name);
        expect(verifyCalls, 1, reason: invalid.name);
      }
    });

    test('requires a final exact active observation after route proof', () async {
      final finalObservations = [
        (
          name: 'route is no longer active',
          observation: _observation(DesktopRouteHealth.unknown),
          result: DesktopRouteRecoveryResult.pending,
        ),
        (
          name: 'another generation owns the route',
          observation: _observation(DesktopRouteHealth.active, generation: _generation + 1),
          result: DesktopRouteRecoveryResult.superseded,
        ),
        (
          name: 'route owner was superseded',
          observation: _observation(DesktopRouteHealth.superseded),
          result: DesktopRouteRecoveryResult.superseded,
        ),
      ];

      for (final finalObservation in finalObservations) {
        var observeCalls = 0;

        final result = await recoverDesktopRouteOnce(
          generation: _generation,
          isCurrent: () => true,
          observe: (_, _) async {
            observeCalls++;
            return observeCalls == 1 ? _observation(DesktopRouteHealth.active) : finalObservation.observation;
          },
          verify: () async => true,
        );

        expect(result, finalObservation.result, reason: finalObservation.name);
        expect(observeCalls, 2, reason: finalObservation.name);
      }
    });

    test('does no work when the generation is already stale', () async {
      var observeCalls = 0;
      var verifyCalls = 0;

      final result = await recoverDesktopRouteOnce(
        generation: _generation,
        isCurrent: () => false,
        observe: (_, _) async {
          observeCalls++;
          return _observation(DesktopRouteHealth.active);
        },
        verify: () async {
          verifyCalls++;
          return true;
        },
      );

      expect(result, DesktopRouteRecoveryResult.superseded);
      expect(observeCalls, 0);
      expect(verifyCalls, 0);
    });

    test('stops after the initial observation becomes stale', () async {
      final observationPending = Completer<DesktopRouteObservation>();
      var current = true;
      var verifyCalls = 0;

      final resultPending = recoverDesktopRouteOnce(
        generation: _generation,
        isCurrent: () => current,
        observe: (_, _) => observationPending.future,
        verify: () async {
          verifyCalls++;
          return true;
        },
      );

      current = false;
      observationPending.complete(_observation(DesktopRouteHealth.active));

      expect(await resultPending, DesktopRouteRecoveryResult.superseded);
      expect(verifyCalls, 0);
    });

    test('stops after existing-transport verification becomes stale', () async {
      final verificationPending = Completer<bool>();
      final verificationStarted = Completer<void>();
      var current = true;
      var observeCalls = 0;

      final resultPending = recoverDesktopRouteOnce(
        generation: _generation,
        isCurrent: () => current,
        observe: (_, _) async {
          observeCalls++;
          return _observation(DesktopRouteHealth.active);
        },
        verify: () {
          verificationStarted.complete();
          return verificationPending.future;
        },
      );

      await verificationStarted.future;
      current = false;
      verificationPending.complete(true);

      expect(await resultPending, DesktopRouteRecoveryResult.superseded);
      expect(observeCalls, 1);
    });

    test('stops after refreshed observation becomes stale', () async {
      final refreshPending = Completer<DesktopRouteObservation>();
      final refreshStarted = Completer<void>();
      var current = true;
      var observeCalls = 0;
      var verifyCalls = 0;

      final resultPending = recoverDesktopRouteOnce(
        generation: _generation,
        isCurrent: () => current,
        observe: (_, refreshTransport) {
          observeCalls++;
          if (refreshTransport) {
            refreshStarted.complete();
            return refreshPending.future;
          }
          return Future.value(_observation(DesktopRouteHealth.active));
        },
        verify: () async {
          verifyCalls++;
          return false;
        },
      );

      await refreshStarted.future;
      current = false;
      refreshPending.complete(_observation(DesktopRouteHealth.active, transportRefreshed: true));

      expect(await resultPending, DesktopRouteRecoveryResult.superseded);
      expect(observeCalls, 2);
      expect(verifyCalls, 1);
    });

    test('stops after refreshed-transport verification becomes stale', () async {
      final secondVerificationPending = Completer<bool>();
      final secondVerificationStarted = Completer<void>();
      var current = true;
      var observeCalls = 0;
      var verifyCalls = 0;

      final resultPending = recoverDesktopRouteOnce(
        generation: _generation,
        isCurrent: () => current,
        observe: (_, refreshTransport) async {
          observeCalls++;
          return refreshTransport
              ? _observation(DesktopRouteHealth.active, transportRefreshed: true)
              : _observation(DesktopRouteHealth.active);
        },
        verify: () {
          verifyCalls++;
          if (verifyCalls == 1) return Future.value(false);
          secondVerificationStarted.complete();
          return secondVerificationPending.future;
        },
      );

      await secondVerificationStarted.future;
      current = false;
      secondVerificationPending.complete(true);

      expect(await resultPending, DesktopRouteRecoveryResult.superseded);
      expect(observeCalls, 2);
      expect(verifyCalls, 2);
    });

    test('stops after final confirmation observation becomes stale', () async {
      final confirmationPending = Completer<DesktopRouteObservation>();
      final confirmationStarted = Completer<void>();
      var current = true;
      var observeCalls = 0;

      final resultPending = recoverDesktopRouteOnce(
        generation: _generation,
        isCurrent: () => current,
        observe: (_, _) {
          observeCalls++;
          if (observeCalls == 2) {
            confirmationStarted.complete();
            return confirmationPending.future;
          }
          return Future.value(_observation(DesktopRouteHealth.active));
        },
        verify: () async => true,
      );

      await confirmationStarted.future;
      current = false;
      confirmationPending.complete(_observation(DesktopRouteHealth.active));

      expect(await resultPending, DesktopRouteRecoveryResult.superseded);
      expect(observeCalls, 2);
    });
  });
}
