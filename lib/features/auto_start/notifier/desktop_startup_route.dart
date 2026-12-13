import 'package:marten/features/connection/data/route_selection_identity.dart';
import 'package:marten/features/home/data/local_outbounds_provider.dart';

const lastDesktopRoutePreference = 'last_verified_desktop_route';

/// Save only a local profile ID and a digest of its verified route identity.
final class DesktopStartupRoute {
  const DesktopStartupRoute(this.profileId, this.fingerprint, {this.stableCatalog = false});

  static const _stableVersion = 'stable-v2';

  final String profileId;
  final String fingerprint;
  final bool stableCatalog;

  static DesktopStartupRoute? fromPreference(List<String>? value) {
    if (value == null || (value.length != 2 && value.length != 3)) return null;
    final stableCatalog = value.length == 3;
    if ((stableCatalog && value[2] != _stableVersion) ||
        value[0].isEmpty ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(value[1])) {
      return null;
    }
    return DesktopStartupRoute(value[0], value[1], stableCatalog: stableCatalog);
  }

  List<String> toPreference() => [profileId, fingerprint, if (stableCatalog) _stableVersion];

  static String? fingerprintFor(
    LocalOutbound route,
    List<LocalOutbound> routes,
    String? origin, {
    bool stableCatalog = false,
  }) {
    final security = route.selectionIdentity;
    if (security == null || route.selectionAmbiguous || routes.where((item) => item.tag == route.tag).length != 1) {
      return null;
    }
    final source = route.selectionSourceIdentity ?? route.tag;
    if (stableCatalog) {
      if (routes.where((item) => (item.selectionSourceIdentity ?? item.tag) == source).length != 1) return null;
      return selectionIdentityDigest([_stableVersion, origin, source, security]);
    }
    return selectionIdentityDigest([
      origin,
      for (final item in routes) item.selectionSourceIdentity ?? item.tag,
      source,
      security,
    ]);
  }

  String? select(String currentProfile, List<LocalOutbound> routes, String? origin) {
    if (currentProfile != profileId) return null;
    final matching = routes.where(
      (route) => fingerprintFor(route, routes, origin, stableCatalog: stableCatalog) == fingerprint,
    );
    return matching.length == 1 ? matching.single.tag : null;
  }
}
