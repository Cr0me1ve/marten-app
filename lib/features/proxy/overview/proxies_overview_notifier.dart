import 'dart:async';

import 'package:dartx/dartx.dart';

import 'package:marten/core/haptic/haptic_service.dart';
import 'package:marten/features/connection/data/connection_data_providers.dart';
import 'package:marten/features/connection/data/explicit_route_choice.dart';
import 'package:marten/features/connection/data/route_selection_identity.dart';
import 'package:marten/features/connection/model/connection_status.dart';
import 'package:marten/features/connection/notifier/connection_notifier.dart';
import 'package:marten/features/home/data/local_outbounds_provider.dart';
import 'package:marten/features/profile/notifier/active_profile_notifier.dart';
import 'package:marten/features/proxy/data/proxy_data_providers.dart';
import 'package:marten/features/proxy/model/proxy_failure.dart';
import 'package:marten/martencore/generated/v2/hcore/hcore.pb.dart';
import 'package:marten/martencore/init_signal.dart';
import 'package:marten/martencore/marten_core_service_provider.dart';
import 'package:marten/utils/riverpod_utils.dart';
import 'package:marten/utils/utils.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'proxies_overview_notifier.g.dart';

@riverpod
class ProxiesOverviewNotifier extends _$ProxiesOverviewNotifier with AppLogger {
  @override
  Stream<OutboundGroup?> build() async* {
    _urlTestRevision++;
    ref.onDispose(() => _urlTestRevision++);
    ref.listen(connectionNotifierProvider, (previous, next) {
      if (previous?.valueOrNull != next.valueOrNull) _urlTestRevision++;
    });
    ref.disposeDelay(const Duration(seconds: 15));
    ref.watch(coreRestartSignalProvider);
    final serviceRunning = await ref.watch(serviceRunningProvider.future);
    if (!serviceRunning) {
      throw const ServiceNotRunning();
    }
    yield* ref
        .watch(proxyRepositoryProvider)
        .watchProxies()
        .map(
          (event) => event.getOrElse((err) {
            loggy.warning("error receiving proxies", err);
            throw err;
          }),
        );
  }

  // Future<void> changeProxy(String groupTag, String outboundTag) async {
  //   loggy.debug(
  //     "changing proxy, group: [$groupTag] - outbound: [$outboundTag]",
  //   );
  //   if (state case AsyncData(value: final outbounds)) {
  //     await ref.read(hapticServiceProvider.notifier).lightImpact();
  //     await ref.read(proxyRepositoryProvider).selectProxy(groupTag, outboundTag).getOrElse((err) {
  //       loggy.warning("error selecting outbound", err);
  //       throw err;
  //     }).run();
  //     final outboundg = outbounds.where((e) => e.tag == groupTag).firstOrNull;
  //     if (outboundg != null) {
  //       final newselected = outboundg.items.where((e) => e.tag == outboundTag).firstOrNull;
  //       if (newselected != null) {
  //         newselected.isSelected = true;
  //         outboundg.selected = newselected;
  //       }
  //     }
  //     state = AsyncData(
  //       [...outbounds],
  //     ).copyWithPrevious(state);
  //   }
  // }

  Future<void> changeProxy(String groupTag, String outboundTag) async {
    loggy.debug("changing selected proxy");
    final connection = ref.read(connectionNotifierProvider).valueOrNull ?? const Disconnected();
    if (connection is! Disconnected) {
      loggy.info("proxy change ignored while connection is active");
      return;
    }
    if (!state.hasValue) return;
    final outbounds = state.value!;
    final activeProfile = ref.read(activeProfileProvider).valueOrNull;
    if (activeProfile != null && !await ref.read(explicitRouteChoiceProvider)(activeProfile.id, outboundTag)) return;
    await ref.read(hapticServiceProvider.notifier).lightImpact();
    if ((ref.read(connectionNotifierProvider).valueOrNull ?? const Disconnected()) is! Disconnected ||
        ref.read(activeProfileProvider).valueOrNull?.id != activeProfile?.id) {
      return;
    }
    await ref.read(proxyRepositoryProvider).selectProxy(groupTag, outboundTag).getOrElse((err) {
      loggy.warning("error selecting outbound", err);
      throw err;
    }).run();
    if ((ref.read(connectionNotifierProvider).valueOrNull ?? const Disconnected()) is! Disconnected ||
        ref.read(activeProfileProvider).valueOrNull?.id != activeProfile?.id) {
      return;
    }
    if (activeProfile != null) {
      final local = await ref.read(localOutboundsProvider.future);
      if ((ref.read(connectionNotifierProvider).valueOrNull ?? const Disconnected()) is! Disconnected ||
          ref.read(activeProfileProvider).valueOrNull?.id != activeProfile.id) {
        return;
      }
      final items = local;
      ref
          .read(pendingProxySelectionProvider.notifier)
          .selectForOutbounds(
            activeProfile.id,
            outboundTag,
            items,
            origin: routeSelectionOrigin(activeProfile),
            revision: activeProfile.revision,
          );
      await ref
          .read(selectedProxyByProfileProvider.notifier)
          .selectForOutbounds(activeProfile.id, outboundTag, items, origin: routeSelectionOrigin(activeProfile));
    }
    final newselected = outbounds.items.where((e) => e.tag == outboundTag).firstOrNull;
    if (newselected != null) {
      newselected.isSelected = true;
      outbounds.selected = newselected;
      state = AsyncValue.data(outbounds);
    }
  }

  Future<void> urlTest(String groupTag) async {
    final revision = ++_urlTestRevision;
    final frontIsCurrent = ref.read(martenCoreServiceProvider).captureFrontOperationCurrent();
    bool isCurrent() => revision == _urlTestRevision && state.hasValue && frontIsCurrent();
    loggy.debug("testing proxy group");
    if (state case AsyncData()) {
      await ref.read(hapticServiceProvider.notifier).lightImpact();
      if (!isCurrent()) return;
      final localTargets = await _connectedRoutePingTargets();
      if (!isCurrent()) return;
      if (localTargets.isNotEmpty) {
        final profileId = ref.read(activeProfileProvider).valueOrNull?.id;
        if (profileId != null) {
          await _pingConnectedRoute(profileId, localTargets, isCurrent);
          return;
        }
      }
      final result = await ref.read(proxyRepositoryProvider).urlTest(groupTag).run();
      result.match<void>((err) {
        if (!isCurrent() || err.isCancellation) return;
        loggy.error("error testing group", err);
        throw err;
      }, (_) {});
    }
  }

  int _urlTestRevision = 0;

  Future<List<LocalOutbound>> _connectedRoutePingTargets() async {
    final connection = ref.read(connectionNotifierProvider).valueOrNull ?? const Disconnected();
    if (connection is! Connected) return const [];
    final group = state.valueOrNull;
    if (group == null) return const [];
    final outbounds = await ref.read(localOutboundsProvider.future);
    return connectedRoutePingOutbounds(outbounds, [group.selected.tag]);
  }

  Future<void> _pingConnectedRoute(String profileId, List<LocalOutbound> targets, bool Function() isCurrent) async {
    final localPing = ref.read(localPingProvider.notifier);
    final pending = localPing.beginPending(profileId, targets);
    try {
      final result = await ref.read(connectionRepositoryProvider).measureConnectedRouteDelay().run();
      if (!isCurrent()) return;
      await result.match(
        (failure) {
          if (failure.isCancellation) return Future<void>.value();
          loggy.warning('core connected-route ping failed; trying endpoint fallback', failure);
          return localPing.pingAll(profileId, targets, mode: LocalPingMode.connectedRoute);
        },
        (delay) {
          localPing.recordPending(profileId, pending, targets.first.tag, delay);
          return Future<void>.value();
        },
      );
    } finally {
      localPing.finishPending(profileId, pending);
    }
  }
}
