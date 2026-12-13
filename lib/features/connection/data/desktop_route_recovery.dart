enum DesktopRouteHealth { unknown, active, tunFailed, coreStopped, superseded, proxyOnly }

typedef DesktopRouteObservation = ({DesktopRouteHealth health, int generation, bool transportRefreshed});

enum DesktopRouteRecoveryResult { pending, restored, restart, superseded }

Future<DesktopRouteRecoveryResult> recoverDesktopRouteOnce({
  required int generation,
  required bool Function() isCurrent,
  required Future<DesktopRouteObservation> Function(int generation, bool refreshTransport) observe,
  required Future<bool> Function() verify,
}) async {
  DesktopRouteRecoveryResult? assess(DesktopRouteObservation observation) {
    if (!isCurrent() ||
        observation.health == DesktopRouteHealth.superseded ||
        (observation.generation != 0 && observation.generation != generation)) {
      return DesktopRouteRecoveryResult.superseded;
    }
    if (observation.generation != generation) return DesktopRouteRecoveryResult.pending;
    return switch (observation.health) {
      DesktopRouteHealth.active => null,
      DesktopRouteHealth.tunFailed || DesktopRouteHealth.coreStopped => DesktopRouteRecoveryResult.restart,
      DesktopRouteHealth.unknown || DesktopRouteHealth.proxyOnly => DesktopRouteRecoveryResult.pending,
      DesktopRouteHealth.superseded => DesktopRouteRecoveryResult.superseded,
    };
  }

  if (!isCurrent()) return DesktopRouteRecoveryResult.superseded;
  try {
    final before = assess(await observe(generation, false));
    if (before != null) return before;

    var verified = await verify();
    if (!isCurrent()) return DesktopRouteRecoveryResult.superseded;
    if (!verified) {
      final refreshed = await observe(generation, true);
      final afterRefresh = assess(refreshed);
      if (afterRefresh != null) return afterRefresh;
      if (!refreshed.transportRefreshed) return DesktopRouteRecoveryResult.pending;

      verified = await verify();
      if (!isCurrent()) return DesktopRouteRecoveryResult.superseded;
      if (!verified) return DesktopRouteRecoveryResult.pending;
    }

    return assess(await observe(generation, false)) ?? DesktopRouteRecoveryResult.restored;
  } catch (_) {
    return isCurrent() ? DesktopRouteRecoveryResult.pending : DesktopRouteRecoveryResult.superseded;
  }
}
