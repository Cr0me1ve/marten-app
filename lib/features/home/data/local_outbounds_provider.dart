import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:marten/core/network/strict_vpn_egress_gate.dart';
import 'package:marten/core/network/windows_vpn_protection.dart';
import 'package:marten/core/preferences/preferences_provider.dart';
import 'package:marten/features/connection/data/continuity_config.dart';
import 'package:marten/features/connection/data/route_selection_identity.dart';
import 'package:marten/features/profile/data/profile_data_providers.dart';
import 'package:marten/features/profile/data/profile_mutation_coordinator.dart';
import 'package:marten/features/profile/notifier/active_profile_notifier.dart';
import 'package:marten/utils/custom_loggers.dart';
import 'package:marten/utils/json_content.dart';
import 'package:marten/utils/link_parsers.dart';
import 'package:shared_preferences/shared_preferences.dart';

class LocalOutbound {
  const LocalOutbound({
    required this.tag,
    required this.type,
    required this.server,
    required this.serverPort,
    this.countryCode,
    this.tlsServerName,
    this.tlsProbeAllowsUntrusted = false,
    this.tunnelPingUrl,
    this.callUrls = const [],
    this.usesTurncoat = false,
    this.selectionIdentity,
    this.selectionSourceIdentity,
    this.selectionAmbiguous = false,
  });

  final String tag;
  final String type;
  final String server;
  final int serverPort;
  final String? countryCode;
  final String? tlsServerName;

  /// REALITY authenticates the peer with its configured public key rather
  /// than Android's platform CA store. Its ordinary TLS fallback certificate
  /// is therefore useful for proving that ClientHello traverses the physical
  /// network, but it must not be treated as the VLESS peer identity.
  final bool tlsProbeAllowsUntrusted;

  String get displayName => stripLeadingFlagEmoji(stripTagMetadata(tag));

  /// HTTP URL the marten-agent on the corresponding node serves under
  /// /tunnel/ping. A 200 response with `{"ok":true}` proves the full data
  /// path (entry -> cascade -> exit -> internet on cascade entry nodes;
  /// default route on single nodes) is alive — without the client
  /// establishing the VPN itself.
  final String? tunnelPingUrl;

  /// TURNcoat call-invite URLs, copied from this outbound or one of its
  /// hidden TURNcoat dependencies.
  final List<String> callUrls;

  /// True when this visible outbound itself is TURNcoat or routes through a
  /// hidden TURNcoat helper via `detour`.
  final bool usesTurncoat;
  final String? selectionIdentity;
  final String? selectionSourceIdentity;
  final bool selectionAmbiguous;
}

const _excludedTypes = {'selector', 'urltest', 'dns', 'block', 'direct'};

String? selectionFingerprintForOutbounds(Iterable<LocalOutbound> outbounds, {String? origin}) {
  final items = outbounds.toList(growable: false);
  if (items.isEmpty || items.any((item) => item.selectionIdentity == null)) return null;
  return selectionIdentityDigest([
    origin,
    for (final item in items) [item.tag, item.selectionIdentity],
  ]);
}

Iterable<String> ambiguousSelectionTags(Iterable<LocalOutbound> outbounds) =>
    outbounds.where((item) => item.selectionAmbiguous || item.selectionIdentity == null).map((item) => item.tag);

String _selectionSource(LocalOutbound item) =>
    item.selectionSourceIdentity ?? selectionIdentityDigest({'tag': item.tag});

String? _selectionOrder(Iterable<LocalOutbound> outbounds, String? origin) {
  final items = outbounds.toList(growable: false);
  return items.isEmpty ? null : selectionIdentityDigest([origin, for (final item in items) _selectionSource(item)]);
}

String? _selectionForTag(Iterable<LocalOutbound> outbounds, String? tag, String? origin) {
  final items = outbounds.toList(growable: false);
  final selected = items.where((item) => item.tag == tag).toList(growable: false);
  if (selected.length != 1 || selected.single.selectionIdentity == null) return null;
  return selectionIdentityDigest([
    _selectionOrder(items, origin),
    _selectionSource(selected.single),
    selected.single.selectionIdentity,
    tag,
  ]);
}

List<LocalOutbound> selectionOutboundsFromConfig(String raw, Iterable<String> tags) {
  final parsed = parseLocalOutbounds(raw);
  final byTag = {for (final item in parsed) item.tag: item};
  return [
    for (final tag in tags)
      if (byTag[tag] != null) byTag[tag]!,
  ];
}

const _excludedTags = {'direct', 'bypass', 'direct-fragment', 'dns-out', 'block'};
const _coreSelectableExcludedTypes = {'selector', 'urltest', 'dns', 'block', 'direct', 'custom', 'turncoat'};
const _tunnelPingPort = 9443;

final localOutboundsByProfileProvider = FutureProvider.family<List<LocalOutbound>, String>((ref, profileId) async {
  if (profileId.isEmpty) return const [];
  // Re-read the raw config after a refresh of the active profile and whenever
  // a different profile becomes active.
  ref.watch(activeProfileProvider);
  final repo = await ref.watch(profileRepositoryProvider.future);
  // macOS Home reads saved servers without waiting for subscription networking,
  // including a remote repair already running elsewhere. Connect and explicit
  // refresh retain the normal recovery path; the encrypted local backup remains
  // available here even when the canonical file needs restoration.
  final raw = await repo
      .getRawConfig(profileId, allowRemoteRecovery: kIsWeb || defaultTargetPlatform != TargetPlatform.macOS)
      .run()
      .then((e) => e.getOrElse((failure) => throw failure));
  return parseLocalOutboundsResponsively(raw);
});

final localOutboundsProvider = FutureProvider<List<LocalOutbound>>((ref) async {
  final profile = await ref.watch(activeProfileProvider.future);
  if (profile == null) return const [];
  return ref.watch(localOutboundsByProfileProvider(profile.id).future);
});

const localOutboundsBackgroundParseThreshold = 64 * 1024;

Future<List<LocalOutbound>> parseLocalOutboundsResponsively(String raw) {
  if (raw.length < localOutboundsBackgroundParseThreshold) {
    return Future.value(parseLocalOutbounds(raw));
  }
  return compute(parseLocalOutbounds, raw, debugLabel: 'parse local outbounds');
}

List<LocalOutbound> parseLocalOutbounds(String raw) {
  if (raw.isEmpty) return const [];
  try {
    final parsed = decodeJsonContent(raw);
    if (parsed is! Map) return _parseVlessShareOutbounds(raw);
    final out = parsed['outbounds'];
    if (out is! List) return _parseVlessShareOutbounds(raw);

    // Per-outbound metadata block emitted by master in the same JSON. Used
    // for pre-connect tunnel ping. Stripped by marten-core before the
    // sing-box load; we read it from the raw config directly.
    final serverInfo = <String, _ServerInfo>{};
    final servers = parsed['servers'];
    if (servers is List) {
      for (final s in servers) {
        if (s is! Map<String, dynamic>) continue;
        final tag = s['tag']?.toString() ?? '';
        if (tag.isEmpty) continue;
        final pingUrl = s['tunnel_ping_url']?.toString();
        final callRaw = s['call_urls'];
        final calls = <String>[];
        if (callRaw is List) {
          for (final c in callRaw) {
            final v = c?.toString();
            if (v != null && v.isNotEmpty) calls.add(v);
          }
        }
        final server = s['server']?.toString() ?? '';
        final serverPort = (s['server_port'] is int)
            ? s['server_port'] as int
            : int.tryParse(s['server_port']?.toString() ?? '') ?? 0;
        final tlsServerName = firstNonEmptyString([s['server_name'], s['tls_server_name'], s['sni']]);
        serverInfo[tag] = _ServerInfo(
          server: server.isNotEmpty ? server : null,
          serverPort: serverPort > 0 ? serverPort : null,
          tlsServerName: tlsServerName,
          tunnelPingUrl: pingUrl?.isNotEmpty == true ? pingUrl : null,
          callUrls: calls,
        );
      }
    }

    final byTag = _outboundsByTag(out);
    final selection = RouteSelectionSnapshot(parsed);
    final result = <LocalOutbound>[];
    for (final ob in out) {
      if (ob is! Map<String, dynamic>) continue;
      final tag = ob['tag']?.toString() ?? '';
      final rawType = (ob['type']?.toString() ?? '').toLowerCase();
      final type = displayTypeForOutbound(ob);
      if (tag.isEmpty || type.isEmpty) continue;
      if (_excludedTypes.contains(rawType)) continue;
      if (_excludedTags.contains(tag)) continue;
      final info = serverInfo[tag];
      final serverFromMetadata = info?.server?.trim() ?? '';
      final xrayEndpoint = xrayServerEndpointForOutbound(ob);
      final serverFromOutbound = firstNonEmptyString([ob['server'], xrayEndpoint?.server]) ?? '';
      final portFromOutbound = (ob['server_port'] is int)
          ? ob['server_port'] as int
          : int.tryParse(ob['server_port']?.toString() ?? '') ?? xrayEndpoint?.port ?? 0;
      final port = (info?.serverPort ?? 0) > 0 ? info!.serverPort! : portFromOutbound;
      final tlsServerName = firstNonEmptyString([info?.tlsServerName, tlsServerNameForOutbound(ob)]);
      final tlsProbeAllowsUntrusted = vlessTlsProbeAllowsUntrusted(ob);
      final server = serverFromMetadata.isNotEmpty ? serverFromMetadata : serverFromOutbound;
      if (hasTagMetadata(tag) && info == null) continue;
      result.add(
        LocalOutbound(
          tag: tag,
          type: type,
          server: server,
          serverPort: port,
          tlsServerName: tlsServerName,
          tlsProbeAllowsUntrusted: tlsProbeAllowsUntrusted,
          countryCode: countryCodeFromTag(tag),
          tunnelPingUrl: info?.tunnelPingUrl ?? tunnelPingUrlForServer(server),
          callUrls: _callUrlsForOutbound(tag, byTag, serverInfo),
          usesTurncoat: _outboundUsesTurncoat(tag, byTag),
          selectionIdentity: selection.securityIdentity(tag),
          selectionSourceIdentity: selection.sourceIdentity(tag),
          selectionAmbiguous: selection.ambiguousTags.contains(tag) || selection.securityIdentity(tag) == null,
        ),
      );
    }
    return result;
  } catch (_) {
    return _parseVlessShareOutbounds(raw);
  }
}

/// Mirrors the native VLESS share-link parser closely enough to build the
/// disconnected Home list from the original subscription payload. New
/// foreground imports are stored as canonical JSON, but legacy profiles and
/// background updates may still contain their original Base64/plain content.
///
/// The native parser appends ` § <index>` to share-link tags before building
/// the `select` group. Keeping that exact tag here is required so a selection
/// made before Connect resolves to the same outbound after core startup.
List<LocalOutbound> _parseVlessShareOutbounds(String raw) {
  final decoded = safeDecodeBase64(raw).trim();
  if (decoded.isEmpty) return const [];

  final result = <LocalOutbound>[];
  var counter = 0;
  for (final rawLine in decoded.replaceAll('\r', '\n').split('\n')) {
    final line = rawLine.trim();
    if (line.isEmpty || line.startsWith('#') || line.startsWith('/')) continue;

    for (final rawChain in line.split('&&detour=')) {
      final chain = safeDecodeBase64(rawChain.trim()).trim();
      final uri = Uri.tryParse(chain);
      final scheme = uri?.scheme.toLowerCase();
      if (uri == null || uri.host.isEmpty || (scheme != 'vless' && scheme != 'svless')) {
        return const [];
      }

      final params = <String, String>{};
      for (final entry in uri.queryParametersAll.entries) {
        params[entry.key.toLowerCase().replaceAll('_', '')] = entry.value.join(',');
      }
      final fragment = _decodeUriFragment(uri.fragment).trim();
      final tag = '${fragment.isEmpty ? 'vless' : fragment} § $counter';
      result.add(
        LocalOutbound(
          tag: tag,
          type: 'vless',
          server: uri.host,
          serverPort: uri.hasPort ? uri.port : 443,
          tlsServerName: firstNonEmptyString([params['sni'], params['servername']]),
          tlsProbeAllowsUntrusted:
              params['security']?.toLowerCase() == 'reality' ||
              _isTruthyShareParameter(params['insecure']) ||
              _isTruthyShareParameter(params['allowinsecure']),
          countryCode: countryCodeFromTag(fragment),
        ),
      );
      counter++;
    }
  }
  return result;
}

String _decodeUriFragment(String fragment) {
  if (fragment.isEmpty) return '';
  try {
    return Uri.decodeComponent(fragment);
  } on FormatException {
    return fragment;
  }
}

String displayTypeForOutbound(Map<String, dynamic> outbound) {
  final type = (outbound['type']?.toString() ?? '').toLowerCase();
  if (displayTypeForProxyLabel(type) == 'vless' || (type == 'xray' && _xrayOutboundCarriesVless(outbound))) {
    return 'vless';
  }
  return type;
}

String displayTypeForProxyLabel(String type) {
  final normalized = type.trim().toLowerCase();
  return _isVlessLikeType(normalized) ? 'vless' : type;
}

bool _isVlessLikeType(String type) {
  return type == 'vless' || type == 'xvless' || type == 'x-vless' || type == 'x_vless';
}

bool _xrayOutboundCarriesVless(Map<String, dynamic> outbound) {
  final xconfig = outbound['xconfig'];
  if (xconfig is Map) {
    final nested = xconfig['outbounds'];
    if (nested is List) {
      for (final item in nested) {
        if (item is Map && (item['protocol']?.toString().toLowerCase() == 'vless')) {
          return true;
        }
      }
    }
    if (xconfig['protocol']?.toString().toLowerCase() == 'vless') {
      return true;
    }
  }
  final raw = outbound['xray_outbound_raw'];
  if (raw is Map && raw['protocol']?.toString().toLowerCase() == 'vless') {
    return true;
  }
  return false;
}

({String server, int port})? xrayServerEndpointForOutbound(Map<String, dynamic> outbound) {
  final xconfig = outbound['xconfig'];
  if (xconfig is! Map) return null;
  final vless = _firstXrayVlessOutbound(xconfig);
  if (vless != null) {
    final settings = vless['settings'];
    final vnext = settings is Map ? settings['vnext'] : null;
    if (vnext is List && vnext.isNotEmpty) {
      final endpoint = _xrayEndpointFromMap(vnext.first);
      if (endpoint != null) return endpoint;
    }
  }
  final nested = xconfig['outbounds'];
  final candidates = nested is List ? nested : [xconfig];
  for (final item in candidates) {
    if (item is! Map) continue;
    final protocol = item['protocol']?.toString().trim().toLowerCase() ?? '';
    if (const {'freedom', 'blackhole', 'dns', 'loopback'}.contains(protocol)) continue;
    final settings = item['settings'];
    if (settings is! Map) continue;

    final vnext = settings['vnext'];
    if (vnext is List && vnext.isNotEmpty) {
      final endpoint = _xrayEndpointFromMap(vnext.first);
      if (endpoint != null) return endpoint;
    }

    final servers = settings['servers'];
    if (servers is List && servers.isNotEmpty) {
      final endpoint = _xrayEndpointFromMap(servers.first);
      if (endpoint != null) return endpoint;
    }

    final endpoint = _xrayEndpointFromMap(settings);
    if (endpoint != null) return endpoint;
  }
  return null;
}

({String server, int port})? _xrayEndpointFromMap(Object? value) {
  if (value is! Map) return null;
  final server = firstNonEmptyString([value['address'], value['server'], value['host']]);
  final rawPort = value['port'] ?? value['server_port'] ?? value['serverPort'];
  final port = rawPort is int ? rawPort : int.tryParse(rawPort?.toString() ?? '') ?? 0;
  if (server == null || port <= 0 || port > 65535) return null;
  return (server: server, port: port);
}

String? tlsServerNameForOutbound(Map<String, dynamic> outbound) {
  final tls = outbound['tls'];
  if (tls is Map) {
    final value = firstNonEmptyString([tls['server_name'], tls['serverName']]);
    if (value != null) return value;
  }

  final xconfig = outbound['xconfig'];
  final fromVless = _xrayVlessTLSServerName(xconfig);
  if (fromVless != null) return fromVless;
  final fromXconfig = _xrayTLSServerName(xconfig);
  if (fromXconfig != null) return fromXconfig;

  final raw = outbound['xray_outbound_raw'];
  return _xrayTLSServerName(raw);
}

bool vlessTlsProbeAllowsUntrusted(Map<String, dynamic> outbound) {
  final tls = outbound['tls'];
  if (tls is Map) {
    final reality = tls['reality'];
    if (reality is Map && reality['enabled'] == true) return true;
    if (tls['insecure'] == true) return true;
  }

  return _xrayVlessAllowsUntrustedTLS(outbound['xconfig']) ||
      _xrayVlessAllowsUntrustedTLS(outbound['xray_outbound_raw']);
}

bool _xrayVlessAllowsUntrustedTLS(Object? value) {
  final candidate = _firstXrayVlessOutbound(value);
  if (candidate == null) return false;
  final streamSettings = candidate['streamSettings'];
  if (streamSettings is! Map) return false;
  if (streamSettings['security']?.toString().trim().toLowerCase() == 'reality') return true;
  final tlsSettings = streamSettings['tlsSettings'];
  if (tlsSettings is Map && tlsSettings['allowInsecure'] == true) return true;
  return false;
}

Map? _firstXrayVlessOutbound(Object? value) {
  if (value is! Map) return null;
  final nested = value['outbounds'];
  if (nested is List) {
    for (final candidate in nested) {
      if (candidate is Map && candidate['protocol']?.toString().trim().toLowerCase() == 'vless') {
        return candidate;
      }
    }
  }
  return value['protocol']?.toString().trim().toLowerCase() == 'vless' ? value : null;
}

String? _xrayVlessTLSServerName(Object? value) {
  final candidate = _firstXrayVlessOutbound(value);
  if (candidate == null) return null;
  final streamSettings = candidate['streamSettings'];
  if (streamSettings is! Map) return null;
  final security = streamSettings['security']?.toString().trim().toLowerCase();
  final settings = security == 'reality' ? streamSettings['realitySettings'] : streamSettings['tlsSettings'];
  if (settings is! Map) return null;
  return firstNonEmptyString([settings['serverName'], settings['server_name']]);
}

bool _isTruthyShareParameter(String? value) {
  return switch (value?.trim().toLowerCase()) {
    '1' || 'true' || 'yes' || 'on' => true,
    _ => false,
  };
}

String? _xrayTLSServerName(Object? value) {
  if (value is Map) {
    final tlsSettings = value['tlsSettings'];
    if (tlsSettings is Map) {
      final name = firstNonEmptyString([tlsSettings['serverName'], tlsSettings['server_name']]);
      if (name != null) return name;
    }

    final realitySettings = value['realitySettings'];
    if (realitySettings is Map) {
      final name = firstNonEmptyString([realitySettings['serverName'], realitySettings['server_name']]);
      if (name != null) return name;
    }

    final xhttpSettings = value['xhttpSettings'];
    if (xhttpSettings is Map) {
      final host = firstNonEmptyString([xhttpSettings['host']]);
      if (host != null) return host;
    }

    for (final child in value.values) {
      final name = _xrayTLSServerName(child);
      if (name != null) return name;
    }
  } else if (value is List) {
    for (final child in value) {
      final name = _xrayTLSServerName(child);
      if (name != null) return name;
    }
  }
  return null;
}

List<String> selectableOutboundTagsFromConfig(String raw) {
  if (raw.isEmpty) return const [];
  try {
    final parsed = decodeJsonContent(raw);
    if (parsed is! Map) {
      return _parseVlessShareOutbounds(raw).map((outbound) => outbound.tag).toList(growable: false);
    }
    final outbounds = parsed['outbounds'];
    if (outbounds is! List) {
      return _parseVlessShareOutbounds(raw).map((outbound) => outbound.tag).toList(growable: false);
    }
    final tags = <String>[];
    for (final item in outbounds) {
      if (item is! Map) continue;
      final outbound = Map<String, dynamic>.from(item);
      if (!_isCoreSelectableOutbound(outbound)) continue;
      tags.add(outbound['tag'].toString());
    }
    return tags;
  } catch (_) {
    return _parseVlessShareOutbounds(raw).map((outbound) => outbound.tag).toList(growable: false);
  }
}

String? resolveSelectedOutboundTag(
  Iterable<String> tags, {
  String? pending,
  String? remembered,
  ({String? tag})? androidSubscriptionSelection,
}) {
  final available = tags.where((tag) => tag.isNotEmpty).toList(growable: false);
  if (available.isEmpty) return null;
  final availableSet = available.toSet();
  if (pending != null && pending.isNotEmpty && availableSet.contains(pending)) {
    return pending;
  }
  if (androidSubscriptionSelection != null) {
    final tag = androidSubscriptionSelection.tag;
    return availableSet.contains(tag) ? tag : null;
  }
  if (remembered != null && remembered.isNotEmpty && availableSet.contains(remembered)) {
    return remembered;
  }
  return available.first;
}

String prepareConfigForSelectedOutbound(String raw, String selectedTag, {String? metadataContent}) {
  if (raw.isEmpty || selectedTag.isEmpty) return raw;
  try {
    final parsed = decodeJsonContent(raw);
    if (parsed is! Map) return raw;
    final config = Map<String, dynamic>.from(parsed);
    final outbounds = config['outbounds'];
    if (outbounds is! List) return raw;

    final prunedOutbounds = _outboundsForSelectedRoute(outbounds, selectedTag);
    if (prunedOutbounds == null) return raw;

    final selectableSlots = <int>[];
    final selectableOutbounds = <Map<String, dynamic>>[];
    for (var i = 0; i < prunedOutbounds.length; i++) {
      final item = prunedOutbounds[i];
      if (item is! Map) continue;
      final outbound = Map<String, dynamic>.from(item);
      if (!_isCoreSelectableOutbound(outbound)) continue;
      selectableSlots.add(i);
      selectableOutbounds.add(outbound);
    }

    if (selectableOutbounds.isNotEmpty) {
      final selectedIndex = selectableOutbounds.indexWhere((outbound) => outbound['tag'] == selectedTag);
      if (selectedIndex > 0) {
        final selected = selectableOutbounds.removeAt(selectedIndex);
        selectableOutbounds.insert(0, selected);
      }

      final nextOutbounds = List<dynamic>.from(prunedOutbounds);
      for (var i = 0; i < selectableSlots.length; i++) {
        nextOutbounds[selectableSlots[i]] = selectableOutbounds[i];
      }
      config['outbounds'] = nextOutbounds;
      _patchSelectorDefaults(nextOutbounds, selectedTag);
    } else {
      config['outbounds'] = prunedOutbounds;
      _patchSelectorDefaults(prunedOutbounds, selectedTag);
    }

    if (metadataContent != null) materializeContinuityOverlay(config, selectedTag, metadataContent);
    _pruneServerMetadata(config, selectedTag);
    _stripCoreUnsafeMartenMetadata(config);
    return '${const JsonEncoder.withIndent('  ').convert(config)}\n';
  } on ContinuityUnavailableException {
    rethrow;
  } catch (_) {
    return raw;
  }
}

bool selectedOutboundUsesTurncoat(String raw, String selectedTag) {
  if (raw.isEmpty || selectedTag.isEmpty) return false;
  try {
    final parsed = decodeJsonContent(raw);
    if (parsed is! Map) return false;
    final outbounds = parsed['outbounds'];
    if (outbounds is! List) return false;
    final byTag = _outboundsByTag(outbounds);
    final dependencyTags = _outboundDependencyTags(byTag, selectedTag);
    for (final tag in dependencyTags) {
      final type = byTag[tag]?['type']?.toString().toLowerCase();
      if (type == 'turncoat') return true;
    }
    return false;
  } catch (_) {
    return false;
  }
}

bool _outboundUsesTurncoat(String tag, Map<String, Map<String, dynamic>> byTag) {
  final dependencyTags = _outboundDependencyTags(byTag, tag);
  for (final dependencyTag in dependencyTags) {
    final type = byTag[dependencyTag]?['type']?.toString().toLowerCase();
    if (type == 'turncoat') return true;
  }
  return false;
}

List<String> _callUrlsForOutbound(
  String tag,
  Map<String, Map<String, dynamic>> byTag,
  Map<String, _ServerInfo> serverInfo,
) {
  final dependencyTags = _outboundDependencyTags(byTag, tag);
  final seen = <String>{};
  final calls = <String>[];

  void add(String? value) {
    final callUrl = value?.trim();
    if (callUrl == null || callUrl.isEmpty || !seen.add(callUrl)) return;
    calls.add(callUrl);
  }

  void addAll(Iterable<String> values) {
    for (final value in values) {
      add(value);
    }
  }

  for (final dependencyTag in dependencyTags) {
    addAll(serverInfo[dependencyTag]?.callUrls ?? const []);
    final outbound = byTag[dependencyTag];
    if (outbound == null) continue;
    addAll(_stringList(outbound['call_urls']));
    add(outbound['call_invite']?.toString());
  }

  return calls;
}

List<String> _stringList(Object? value) {
  if (value is List) {
    return value.map((item) => item?.toString() ?? '').where((item) => item.trim().isNotEmpty).toList();
  }
  if (value is String && value.trim().isNotEmpty) return [value];
  return const [];
}

bool _isCoreSelectableOutbound(Map<String, dynamic> outbound) {
  final tag = outbound['tag']?.toString() ?? '';
  final type = (outbound['type']?.toString() ?? '').toLowerCase();
  if (tag.isEmpty || type.isEmpty) return false;
  if (_coreSelectableExcludedTypes.contains(type)) return false;
  if (_excludedTags.contains(tag) || _excludedTags.contains(stripTagMetadata(tag))) return false;
  if (tag.contains('§hide§')) return false;
  return true;
}

List<dynamic>? _outboundsForSelectedRoute(List<dynamic> outbounds, String selectedTag) {
  final byTag = _outboundsByTag(outbounds);
  if (!byTag.containsKey(selectedTag)) return null;

  final routeTags = _outboundDependencyTags(byTag, selectedTag);
  final kept = <dynamic>[];
  for (final item in outbounds) {
    if (item is! Map) continue;
    final outbound = Map<String, dynamic>.from(item);
    final tag = outbound['tag']?.toString() ?? '';
    final type = (outbound['type']?.toString() ?? '').toLowerCase();
    if (routeTags.contains(tag) || _isAlwaysKeptCoreOutbound(type)) {
      kept.add(outbound);
    }
  }
  return kept;
}

Map<String, Map<String, dynamic>> _outboundsByTag(List<dynamic> outbounds) {
  final byTag = <String, Map<String, dynamic>>{};
  for (final item in outbounds) {
    if (item is! Map) continue;
    final outbound = Map<String, dynamic>.from(item);
    final tag = outbound['tag']?.toString() ?? '';
    if (tag.isEmpty) continue;
    byTag[tag] = outbound;
  }
  return byTag;
}

Set<String> _outboundDependencyTags(Map<String, Map<String, dynamic>> byTag, String selectedTag) {
  final seen = <String>{};
  final pending = <String>[selectedTag];
  while (pending.isNotEmpty) {
    final tag = pending.removeLast();
    if (!seen.add(tag)) continue;
    final outbound = byTag[tag];
    if (outbound == null) continue;
    for (final detour in _outboundDetourTags(outbound)) {
      if (!byTag.containsKey(detour)) continue;
      pending.add(detour);
    }
  }
  return seen;
}

Set<String> _outboundDetourTags(Map<String, dynamic> outbound) {
  final tags = <String>{};

  void walk(Object? value) {
    if (value is Map) {
      for (final entry in value.entries) {
        final key = entry.key?.toString();
        final child = entry.value;
        if (key == 'detour') {
          final tag = child?.toString() ?? '';
          if (tag.isNotEmpty) tags.add(tag);
          continue;
        }
        walk(child);
      }
    } else if (value is List) {
      for (final item in value) {
        walk(item);
      }
    }
  }

  walk(outbound);
  return tags;
}

bool _isAlwaysKeptCoreOutbound(String type) {
  return type == 'selector' ||
      type == 'urltest' ||
      type == 'dns' ||
      type == 'block' ||
      type == 'direct' ||
      type == 'custom';
}

void _patchSelectorDefaults(List<dynamic> outbounds, String selectedTag) {
  final availableTags = outbounds.whereType<Map>().map((item) => item['tag']?.toString() ?? '').toSet();
  for (final item in outbounds) {
    if (item is! Map) continue;
    final outbound = Map<String, dynamic>.from(item);
    final type = (outbound['type']?.toString() ?? '').toLowerCase();
    if (type != 'selector' && type != 'urltest') continue;
    final selectorItems = outbound['outbounds'];
    if (selectorItems is List) {
      final filteredItems = selectorItems
          .map((item) => item?.toString() ?? '')
          .where((tag) => tag.isNotEmpty && availableTags.contains(tag))
          .toSet()
          .toList();
      if (filteredItems.contains(selectedTag)) {
        item['outbounds'] = [selectedTag];
      } else {
        item['outbounds'] = filteredItems;
      }
    }
    if (type == 'selector' && availableTags.contains(selectedTag)) {
      item['default'] = selectedTag;
    }
  }
}

void _pruneServerMetadata(Map<String, dynamic> config, String selectedTag) {
  final servers = config['servers'];
  if (servers is! List) return;
  config['servers'] = servers.where((item) {
    if (item is! Map) return false;
    return item['tag']?.toString() == selectedTag;
  }).toList();
}

void _stripCoreUnsafeMartenMetadata(Map<String, dynamic> config) {
  for (final key in const ['split_tunnel', 'split_tunneling', 'servers', 'subscription']) {
    config.remove(key);
  }
}

class _ServerInfo {
  const _ServerInfo({this.server, this.serverPort, this.tlsServerName, this.tunnelPingUrl, this.callUrls = const []});
  final String? server;
  final int? serverPort;
  final String? tlsServerName;
  final String? tunnelPingUrl;
  final List<String> callUrls;
}

String? firstNonEmptyString(Iterable<Object?> values) {
  for (final value in values) {
    final stringValue = value?.toString().trim();
    if (stringValue != null && stringValue.isNotEmpty) return stringValue;
  }
  return null;
}

/// Strip subscription metadata markers like ` §id:abc123§` from a raw tag,
/// returning a clean display name.
String stripTagMetadata(String tag) {
  final idx = tag.indexOf('§');
  if (idx < 0) return tag;
  return tag.substring(0, idx).trimRight();
}

/// The country flag has its own leading tile. Remove only a leading regional
/// indicator pair from the label so the same flag is not rendered twice.
String stripLeadingFlagEmoji(String value) {
  final runes = value.runes.toList(growable: false);
  if (runes.length < 2) return value;
  const firstRegionalIndicator = 0x1F1E6;
  const lastRegionalIndicator = 0x1F1FF;
  if (runes[0] < firstRegionalIndicator ||
      runes[0] > lastRegionalIndicator ||
      runes[1] < firstRegionalIndicator ||
      runes[1] > lastRegionalIndicator) {
    return value;
  }
  return String.fromCharCodes(runes.skip(2)).trimLeft();
}

/// Marten server metadata is a balanced marker such as `§id:abc123§`.
/// Native share-link parsers use a single-delimiter suffix (`§ 0`) only to
/// make tags unique; that suffix must not require a `servers` metadata entry.
bool hasTagMetadata(String tag) => RegExp(r'§(?!\s*\d+\s*§)[^§]+§').hasMatch(tag);

String? tunnelPingUrlForServer(String server) {
  final host = server.trim();
  if (host.isEmpty) return null;
  return 'http://$host:$_tunnelPingPort/tunnel/ping';
}

bool localOutboundUsesServerPortPing(LocalOutbound outbound) {
  final type = outbound.type.trim().toLowerCase();
  return (type == 'vless' || type == 'xray') && outbound.server.trim().isNotEmpty && outbound.serverPort > 0;
}

bool localOutboundUsesICMPEchoPing(LocalOutbound outbound) {
  return outbound.type.trim().toLowerCase() == 'icmp' && outbound.server.trim().isNotEmpty;
}

bool localOutboundUsesConnectedRoutePing(LocalOutbound outbound) {
  if (!outbound.usesTurncoat) return false;
  return (outbound.tunnelPingUrl?.trim().isNotEmpty ?? false) ||
      (outbound.server.trim().isNotEmpty && outbound.serverPort > 0) ||
      outbound.callUrls.isNotEmpty;
}

List<LocalOutbound> connectedRoutePingOutbounds(Iterable<LocalOutbound> outbounds, Iterable<String> activeTags) {
  final tags = activeTags.where((tag) => tag.trim().isNotEmpty).toSet();
  if (tags.isEmpty) return const [];
  return outbounds
      .where((outbound) => tags.contains(outbound.tag) && localOutboundUsesConnectedRoutePing(outbound))
      .toList(growable: false);
}

int displayDelayWithLocalPing({required int coreDelay, required int? localPing}) {
  return switch (localPing) {
    null => coreDelay,
    0 => 0,
    -1 => 999999,
    _ => localPing,
  };
}

/// Extract a 2-letter ISO country code from a tag string.
/// Tries (in order): regional-indicator emoji, name regex.
String? countryCodeFromTag(String tag) {
  final fromEmoji = _flagEmojiToCode(tag);
  if (fromEmoji != null) return fromEmoji;
  for (final entry in _countryAliases.entries) {
    if (entry.key.hasMatch(tag)) return entry.value;
  }
  return null;
}

String? _flagEmojiToCode(String s) {
  // Iterate UTF-16 surrogate pairs to find regional indicator code points.
  final runes = s.runes.toList();
  for (var i = 0; i < runes.length - 1; i++) {
    final a = runes[i];
    final b = runes[i + 1];
    if (a >= 0x1F1E6 && a <= 0x1F1FF && b >= 0x1F1E6 && b <= 0x1F1FF) {
      final c1 = String.fromCharCode(a - 0x1F1E6 + 0x41);
      final c2 = String.fromCharCode(b - 0x1F1E6 + 0x41);
      return '$c1$c2'.toLowerCase();
    }
  }
  return null;
}

final _countryAliases = <RegExp, String>{
  RegExp('(US|USA|United States|Америк[аи]|США)', caseSensitive: false): 'us',
  RegExp('(UK|United Kingdom|Britain|Англи[яи]|Великобритани[яи])', caseSensitive: false): 'gb',
  RegExp('(Германи[яи]|Germany|Frankfurt|\\bDE\\b)', caseSensitive: false): 'de',
  RegExp('(Нидерланд[ыов]|Netherlands|Amsterdam|\\bNL\\b)', caseSensitive: false): 'nl',
  RegExp('(Финлянди[яи]|Finland|Helsinki|\\bFI\\b)', caseSensitive: false): 'fi',
  RegExp('(Швеци[яи]|Sweden|Stockholm|\\bSE\\b)', caseSensitive: false): 'se',
  RegExp('(Франци[яи]|France|Paris|\\bFR\\b)', caseSensitive: false): 'fr',
  RegExp('(Польш[аи]|Poland|Warsaw|\\bPL\\b)', caseSensitive: false): 'pl',
  RegExp('(Латви[яи]|Latvia|Riga|\\bLV\\b)', caseSensitive: false): 'lv',
  RegExp('(Литв[аы]|Lithuania|\\bLT\\b)', caseSensitive: false): 'lt',
  RegExp('(Эстони[яи]|Estonia|Tallinn|\\bEE\\b)', caseSensitive: false): 'ee',
  RegExp('(Швейцари[яи]|Switzerland|\\bCH\\b)', caseSensitive: false): 'ch',
  RegExp('(Австри[яи]|Austria|Vienna|\\bAT\\b)', caseSensitive: false): 'at',
  RegExp('(Канад[аы]|Canada|\\bCA\\b)', caseSensitive: false): 'ca',
  RegExp('(Япони[яи]|Japan|Tokyo|\\bJP\\b)', caseSensitive: false): 'jp',
  RegExp('(Сингапур|Singapore|\\bSG\\b)', caseSensitive: false): 'sg',
  RegExp('(Гонконг|Hong Kong|\\bHK\\b)', caseSensitive: false): 'hk',
  RegExp('(Турци[яи]|Turkey|Istanbul|\\bTR\\b)', caseSensitive: false): 'tr',
  RegExp('(Россия|Russia|\\bRU\\b)', caseSensitive: false): 'ru',
  RegExp('(Чехи[яи]|Czech|\\bCZ\\b)', caseSensitive: false): 'cz',
  RegExp('(Норвеги[яи]|Norway|\\bNO\\b)', caseSensitive: false): 'no',
  RegExp('(Дани[яи]|Denmark|\\bDK\\b)', caseSensitive: false): 'dk',
  RegExp('(Италия|Italy|\\bIT\\b)', caseSensitive: false): 'it',
  RegExp('(Испани[яи]|Spain|\\bES\\b)', caseSensitive: false): 'es',
  RegExp('(Австрали[яи]|Australia|\\bAU\\b)', caseSensitive: false): 'au',
  RegExp('(Бразили[яи]|Brazil|\\bBR\\b)', caseSensitive: false): 'br',
  RegExp('(Молдав[аи]|Moldova|\\bMD\\b)', caseSensitive: false): 'md',
  RegExp('(Украин[аы]|Ukraine|\\bUA\\b)', caseSensitive: false): 'ua',
  RegExp('(Беларус[ьи]|Belarus|\\bBY\\b)', caseSensitive: false): 'by',
};

class PendingProxySelectionNotifier extends Notifier<String?> {
  String? _profileId;
  String? _fingerprint;
  int? _revision;
  @override
  String? build() => null;

  String? get selected => state;
  set selected(String? tag) {
    _profileId = null;
    _fingerprint = null;
    _revision = null;
    state = tag;
  }

  void selectForProfile(String profileId, String tag, {required String? fingerprint, required int revision}) {
    _profileId = profileId;
    _fingerprint = fingerprint;
    _revision = revision;
    state = tag;
  }

  String? selectedForProfile(String profileId, {required String? fingerprint, required int revision}) =>
      fingerprint != null && _profileId == profileId && _fingerprint == fingerprint && _revision == revision
      ? state
      : null;

  void selectForOutbounds(
    String profileId,
    String tag,
    Iterable<LocalOutbound> items, {
    String? origin,
    required int revision,
  }) => selectForProfile(profileId, tag, fingerprint: _selectionForTag(items, tag, origin), revision: revision);

  String? selectedForOutbounds(
    String profileId,
    Iterable<LocalOutbound> items, {
    String? origin,
    required int revision,
  }) => selectedForProfile(profileId, fingerprint: _selectionForTag(items, state, origin), revision: revision);
}

final pendingProxySelectionProvider = NotifierProvider<PendingProxySelectionNotifier, String?>(
  PendingProxySelectionNotifier.new,
);

const _selectedProxyByProfilePrefKey = 'selected_proxy_by_profile';

class SelectedProxyByProfileNotifier extends StateNotifier<Map<String, String>> {
  SelectedProxyByProfileNotifier(SharedPreferences preferences, {ProfileMutationCoordinator? coordinator})
    : this._(preferences, _readEntries(preferences), coordinator);

  SelectedProxyByProfileNotifier._(this._preferences, this._entries, this._coordinator)
    : super(_stateFromEntries(_entries));

  final SharedPreferences _preferences;
  final ProfileMutationCoordinator? _coordinator;
  Map<String, _RememberedProxySelection> _entries;

  static Map<String, _RememberedProxySelection> _readEntries(SharedPreferences preferences) {
    final raw = preferences.getString(_selectedProxyByProfilePrefKey);
    if (raw == null || raw.isEmpty) return const {};
    try {
      final parsed = jsonDecode(raw);
      if (parsed is! Map) return const {};
      final entries = <String, _RememberedProxySelection>{};
      for (final entry in parsed.entries) {
        final profileId = entry.key.toString();
        final value = entry.value;
        if (value is Map) {
          final tag = value['tag']?.toString() ?? '';
          if (tag.isEmpty) continue;
          entries[profileId] = _RememberedProxySelection(
            tag: tag,
            fingerprint: value['fingerprint']?.toString(),
            sourceIdentity: value['source_identity']?.toString(),
            securityIdentity: value['security_identity']?.toString(),
            sourceOrder: switch (value['source_order']) {
              final List<dynamic> order when order.every((item) => item is String) => order.cast<String>(),
              _ => null,
            },
          );
        } else {
          final tag = value?.toString() ?? '';
          if (tag.isEmpty) continue;
          entries[profileId] = _RememberedProxySelection(tag: tag);
        }
      }
      return entries;
    } catch (_) {
      return const {};
    }
  }

  static Map<String, String> _stateFromEntries(Map<String, _RememberedProxySelection> entries) {
    return {
      for (final entry in entries.entries)
        if (entry.value.fingerprint != null) entry.key: entry.value.tag,
    };
  }

  String? rememberedTagFor(
    String profileId,
    Iterable<String> availableTags, {
    String? selectionFingerprint,
    Iterable<String> ambiguousTags = const [],
    bool requireVerifiedIdentity = false,
  }) {
    final entry = _entries[profileId];
    if (entry == null || entry.fingerprint == null) return null;
    final tags = _normalizeOutboundTags(availableTags);
    if (tags.isEmpty || !tags.contains(entry.tag)) return null;
    if (ambiguousTags.contains(entry.tag) || (requireVerifiedIdentity && selectionFingerprint == null)) return null;
    if (entry.fingerprint != (selectionFingerprint ?? _outboundListFingerprint(tags))) return null;
    return entry.tag;
  }

  Future<String?> latestRememberedTagFor(
    String profileId,
    Iterable<String> availableTags, {
    String? selectionFingerprint,
    Iterable<String> ambiguousTags = const [],
    bool requireVerifiedIdentity = false,
  }) async {
    await _preferences.reload();
    _entries = _readEntries(_preferences);
    return rememberedTagFor(
      profileId,
      availableTags,
      selectionFingerprint: selectionFingerprint,
      ambiguousTags: ambiguousTags,
      requireVerifiedIdentity: requireVerifiedIdentity,
    );
  }

  Future<void> select(
    String profileId,
    String tag, {
    Iterable<String> availableTags = const [],
    String? selectionFingerprint,
    Iterable<String> ambiguousTags = const [],
    bool requireVerifiedIdentity = false,
    String? sourceIdentity,
    String? securityIdentity,
    List<String>? sourceOrder,
    bool profileMutationLeaseHeld = false,
  }) async {
    if (profileId.isEmpty || tag.isEmpty) return;
    Future<void> publish() async {
      await _preferences.reload();
      _entries = _readEntries(_preferences);
      final tags = _normalizeOutboundTags(availableTags);
      final fingerprintTags = tags.contains(tag) ? tags : <String>[...tags, tag];
      final nextEntries = {
        ..._entries,
        if (!ambiguousTags.contains(tag) && (!requireVerifiedIdentity || selectionFingerprint != null))
          profileId: _RememberedProxySelection(
            tag: tag,
            fingerprint: selectionFingerprint ?? _outboundListFingerprint(fingerprintTags),
            sourceIdentity: sourceIdentity,
            securityIdentity: securityIdentity,
            sourceOrder: sourceOrder,
          ),
      };
      if (ambiguousTags.contains(tag) || (requireVerifiedIdentity && selectionFingerprint == null)) {
        nextEntries.remove(profileId);
      }
      await _preferences.setString(_selectedProxyByProfilePrefKey, jsonEncode(_entriesToJson(nextEntries)));
      _entries = nextEntries;
      state = _stateFromEntries(nextEntries);
    }

    if (_coordinator == null || profileMutationLeaseHeld) {
      await publish();
    } else {
      await _coordinator.run(publish);
    }
  }

  /// Called under the profile mutation lease, while the old catalog still
  /// exists. Older selections have a digest of its order, but lack the order
  /// itself. Fill it in only after checking the exact old choice.
  Future<void> rememberAndroidSubscriptionOrderBeforeRefresh(
    String profileId,
    Future<String> Function() readPreviousConfig, {
    required String? origin,
  }) async {
    if (origin == null) return;
    await _preferences.reload();
    _entries = _readEntries(_preferences);
    final entry = _entries[profileId];
    if (entry == null || entry.sourceOrder != null || entry.sourceIdentity == null) return;
    final raw = await readPreviousConfig();
    final items = selectionOutboundsFromConfig(raw, selectableOutboundTagsFromConfig(raw));
    if (rememberedForOutbounds(profileId, items, origin: origin) == null) return;
    final entries = {
      ..._entries,
      profileId: _RememberedProxySelection(
        tag: entry.tag,
        fingerprint: entry.fingerprint,
        sourceIdentity: entry.sourceIdentity,
        securityIdentity: entry.securityIdentity,
        sourceOrder: items.map(_selectionSource).toList(growable: false),
      ),
    };
    if (await _preferences.setString(_selectedProxyByProfilePrefKey, jsonEncode(_entriesToJson(entries)))) {
      _entries = entries;
    }
  }
}

extension VerifiedProxySelection on SelectedProxyByProfileNotifier {
  /// A bound selection survives a reorder. If its server is gone, take the
  /// first surviving successor, then wrap to the new catalog's first route.
  ({String? tag})? androidSubscriptionSelectionForOutbounds(
    String profileId,
    Iterable<LocalOutbound> outbounds, {
    required String? origin,
  }) {
    final entry = _entries[profileId];
    final order = entry?.sourceOrder;
    final selected = entry?.sourceIdentity;
    if (origin == null ||
        order == null ||
        selected == null ||
        entry!.fingerprint != selectionIdentityDigest([origin, ...order])) {
      return null;
    }
    final previousIndex = order.indexOf(selected);
    if (previousIndex < 0 || previousIndex != order.lastIndexOf(selected)) return null;

    final bySource = <String, List<LocalOutbound>>{};
    for (final item in outbounds) {
      (bySource[_selectionSource(item)] ??= []).add(item);
    }
    String? usableTag(List<LocalOutbound> items) {
      if (items.length != 1) return null;
      final item = items.single;
      return !item.selectionAmbiguous && item.selectionIdentity != null ? item.tag : null;
    }

    final current = bySource[selected];
    if (current != null) return (tag: usableTag(current));
    for (final source in order.skip(previousIndex + 1)) {
      final candidates = bySource[source];
      final tag = candidates == null ? null : usableTag(candidates);
      if (tag != null) return (tag: tag);
    }
    return (tag: bySource.values.map(usableTag).whereType<String>().firstOrNull);
  }

  Future<void> reloadRememberedSelections() async {
    await _preferences.reload();
    _entries = SelectedProxyByProfileNotifier._readEntries(_preferences);
  }

  /// Publishes the next route and the new order after the refreshed profile
  /// commits. The profile writer already owns the cross-isolate lease.
  Future<void> rememberCommittedAndroidSubscriptionSelection(
    String profileId,
    String raw, {
    required String? origin,
  }) async {
    if (origin == null) return;
    await reloadRememberedSelections();
    if (_entries[profileId]?.sourceOrder == null) return;
    final items = selectionOutboundsFromConfig(raw, selectableOutboundTagsFromConfig(raw));
    final selection = androidSubscriptionSelectionForOutbounds(profileId, items, origin: origin);
    final tag = selection?.tag;
    if (tag != null && rememberedForOutbounds(profileId, items, origin: origin) != tag) {
      await selectForOutbounds(profileId, tag, items, origin: origin, profileMutationLeaseHeld: true);
    }
  }

  String? rememberedForOutbounds(String profileId, Iterable<LocalOutbound> outbounds, {String? origin}) {
    final items = outbounds.toList(growable: false);
    final entry = _entries[profileId];
    if (entry == null ||
        entry.sourceIdentity == null ||
        entry.securityIdentity == null ||
        entry.fingerprint != _selectionOrder(items, origin)) {
      return null;
    }
    final matching = items
        .where(
          (item) =>
              !item.selectionAmbiguous &&
              item.selectionIdentity == entry.securityIdentity &&
              _selectionSource(item) == entry.sourceIdentity,
        )
        .toList();
    return matching.length == 1 ? matching.single.tag : null;
  }

  Future<String?> latestRememberedForOutbounds(
    String profileId,
    Iterable<LocalOutbound> items, {
    String? origin,
  }) async {
    await reloadRememberedSelections();
    return rememberedForOutbounds(profileId, items, origin: origin);
  }

  Future<void> selectForOutbounds(
    String profileId,
    String tag,
    Iterable<LocalOutbound> outbounds, {
    String? origin,
    bool profileMutationLeaseHeld = false,
  }) {
    final items = outbounds.toList(growable: false);
    final matching = items.where((item) => item.tag == tag).toList(growable: false);
    final item = matching.length == 1 ? matching.single : null;
    return select(
      profileId,
      tag,
      availableTags: items.map((item) => item.tag),
      selectionFingerprint: item?.selectionIdentity == null ? null : _selectionOrder(items, origin),
      ambiguousTags: [...ambiguousSelectionTags(items), if (item == null) tag],
      requireVerifiedIdentity: true,
      sourceIdentity: item == null ? null : _selectionSource(item),
      securityIdentity: item?.selectionIdentity,
      sourceOrder: origin == null ? null : items.map(_selectionSource).toList(growable: false),
      profileMutationLeaseHeld: profileMutationLeaseHeld,
    );
  }
}

final selectedProxyByProfileProvider = StateNotifierProvider<SelectedProxyByProfileNotifier, Map<String, String>>((
  ref,
) {
  return SelectedProxyByProfileNotifier(
    ref.watch(sharedPreferencesProvider).requireValue,
    coordinator: ProfileMutationCoordinator(ref.watch(profilePathResolverProvider).directory),
  );
});

class _RememberedProxySelection {
  const _RememberedProxySelection({
    required this.tag,
    this.fingerprint,
    this.sourceIdentity,
    this.securityIdentity,
    this.sourceOrder,
  });

  final String tag;
  final String? fingerprint;
  final String? sourceIdentity;
  final String? securityIdentity;
  final List<String>? sourceOrder;
}

Map<String, dynamic> _entriesToJson(Map<String, _RememberedProxySelection> entries) {
  return {
    for (final entry in entries.entries)
      entry.key: {
        'tag': entry.value.tag,
        'fingerprint': entry.value.fingerprint,
        if (entry.value.sourceIdentity != null) 'source_identity': entry.value.sourceIdentity,
        if (entry.value.securityIdentity != null) 'security_identity': entry.value.securityIdentity,
        if (entry.value.sourceOrder != null) 'source_order': entry.value.sourceOrder,
      },
  };
}

List<String> _normalizeOutboundTags(Iterable<String> tags) {
  return tags.where((tag) => tag.trim().isNotEmpty).toList(growable: false);
}

String _outboundListFingerprint(Iterable<String> tags) => jsonEncode(_normalizeOutboundTags(tags));

const _pingTimeout = Duration(seconds: 4);
const _maxConcurrentPings = 20;
const _martenMethodChannel = MethodChannel('app.marten.client/method');

Future<int> nativeICMPEchoProbe(String host, {MethodChannel channel = _martenMethodChannel, bool? isAndroid}) async {
  if (!(isAndroid ?? Platform.isAndroid) || host.trim().isEmpty) return -1;
  try {
    final delay = await channel
        .invokeMethod<int>('icmp_ping', {'host': host.trim(), 'timeoutMs': _pingTimeout.inMilliseconds})
        .timeout(_pingTimeout + const Duration(milliseconds: 500));
    return delay != null && delay > 0 ? delay : -1;
  } catch (_) {
    return -1;
  }
}

Future<int> nativeTLSHandshakeProbe(
  String host,
  int port, {
  String? serverName,
  bool allowUntrusted = false,
  MethodChannel channel = _martenMethodChannel,
  bool? isAndroid,
}) async {
  if (windowsVpnProtection.requiresProxy) return -1;
  final endpointHost = host.trim();
  final tlsServerName = serverName?.trim();
  if (endpointHost.isEmpty || port <= 0 || port > 65535) return -1;
  if (isAndroid ?? Platform.isAndroid) {
    try {
      final delay = await channel
          .invokeMethod<int>('tls_ping', {
            'host': endpointHost,
            'port': port,
            'serverName': tlsServerName?.isNotEmpty == true ? tlsServerName : endpointHost,
            'allowUntrusted': allowUntrusted,
            'timeoutMs': _pingTimeout.inMilliseconds,
          })
          .timeout(_pingTimeout + const Duration(milliseconds: 500));
      return delay != null && delay > 0 ? delay : -1;
    } catch (_) {
      return -1;
    }
  }

  Socket? plainSocket;
  SecureSocket? tlsSocket;
  final stopwatch = Stopwatch()..start();
  try {
    plainSocket = await Socket.connect(endpointHost, port, timeout: _pingTimeout);
    tlsSocket = await SecureSocket.secure(
      plainSocket,
      host: tlsServerName?.isNotEmpty == true ? tlsServerName : endpointHost,
      onBadCertificate: allowUntrusted ? (_) => true : null,
    ).timeout(_pingTimeout);
    stopwatch.stop();
    return math.max(1, stopwatch.elapsedMilliseconds);
  } catch (_) {
    return -1;
  } finally {
    tlsSocket?.destroy();
    plainSocket?.destroy();
  }
}

enum LocalPingMode { preConnect, connectedRoute }

/// Maps profile ID → tag → measured latency in ms
/// (-1 = timeout/error, 0 = not yet measured).
///
/// Probe strategy is chosen per outbound type so that "ping" reflects the
/// actual data path, not just whether the entry's L4 port is open:
///
///   * **TURNcoat / TURNcoat-backed** — probe the host of the hidden helper's
///     call invite URL, since that is the public WebRTC path TURNcoat uses
///     before it obtains relay credentials, then multiply it by 4 + random(0, 1)
///     to approximate TURNcoat setup/relay cost.
///   * **VLESS** — complete a TLS handshake to the configured server endpoint
///     with its issued SNI. On Android the socket is bound to the physical
///     NOT_VPN network, so a SYN/ACK without a working ClientHello is a failure.
///   * **Cascade entry / single nodes** (everything else) — when the
///     subscription provides a `tunnel_ping_url`, we GET it. The marten-agent
///     on the entry node serves it by SO_BINDTODEVICE-ing the cascade WG
///     interface and TCP-dialing a public target, so a 2xx response proves
///     entry → cascade → exit → internet works end to end. Falls back to
///     plain TCP-connect on (server, server_port) when the agent endpoint is
///     missing or unhealthy (e.g. legacy single-node subscriptions).
class LocalPingNotifier extends Notifier<Map<String, Map<String, int>>> with InfraLogger {
  @override
  Map<String, Map<String, int>> build() {
    ref.onDispose(_manualPendingTokens.clear);
    return const {};
  }

  final Map<String, _LocalPingRun> _activeRuns = {};
  final _scheduler = _LocalPingScheduler(_maxConcurrentPings);
  Future<void>? _nativeProbeRetirement;
  bool _nativeProbeRetirementKeepsBlocked = false;
  int _manualPendingSequence = 0;
  final _manualPendingTokens = <String, int>{};

  void clear(String profileId) {
    if (profileId.isEmpty) return;
    _manualPendingTokens.remove(profileId);
    final activeRun = _activeRuns.remove(profileId);
    if (activeRun != null) {
      unawaited(_retireRun(activeRun, keepNativeAdmissionBlocked: false));
    }
    if (!state.containsKey(profileId)) return;
    final next = Map<String, Map<String, int>>.from(state)..remove(profileId);
    state = Map<String, Map<String, int>>.unmodifiable(next);
  }

  void markPending(String profileId, Iterable<LocalOutbound> outbounds) {
    if (profileId.isEmpty) return;
    _manualPendingTokens.remove(profileId);
    _replaceProfileResults(profileId, {for (final outbound in outbounds) outbound.tag: 0});
  }

  int beginPending(String profileId, Iterable<LocalOutbound> outbounds) {
    markPending(profileId, outbounds);
    final token = ++_manualPendingSequence;
    _manualPendingTokens[profileId] = token;
    return token;
  }

  void recordPending(String profileId, int token, String tag, int delay) {
    if (_manualPendingTokens[profileId] == token) record(profileId, tag, delay);
  }

  void finishPending(String profileId, int token) {
    if (_manualPendingTokens[profileId] != token) return;
    _manualPendingTokens.remove(profileId);
    final results = state[profileId];
    if (results == null || !results.containsValue(0)) return;
    _replaceProfileResults(profileId, Map<String, int>.from(results)..removeWhere((_, delay) => delay == 0));
  }

  void record(String profileId, String tag, int delay) {
    if (profileId.isEmpty || tag.isEmpty) return;
    _record(profileId, tag, delay);
  }

  Future<void> pingAll(
    String profileId,
    List<LocalOutbound> outbounds, {
    LocalPingMode mode = LocalPingMode.preConnect,
  }) {
    final run = _LocalPingRun();
    return strictVpnEgressGate
        .run(
          'local outbound probes',
          () => _pingAllAdmitted(profileId, run, outbounds, mode: mode),
          retire: () => _retireRun(run, keepNativeAdmissionBlocked: true),
        )
        .onError((error, stackTrace) {
          // A Ping button press can race Connect/Disconnect after the widget
          // observed the previous state. The strict gate already provided the
          // required fail-closed behavior; this expected cancellation must not
          // escape to PlatformDispatcher/Crashlytics.
          if (error is StrictVpnEgressSealedException) return;
          Error.throwWithStackTrace(error ?? StateError('local outbound probe failed without an error'), stackTrace);
        });
  }

  Future<void> _pingAllAdmitted(
    String profileId,
    _LocalPingRun run,
    List<LocalOutbound> outbounds, {
    required LocalPingMode mode,
  }) async {
    if (profileId.isEmpty || _activeRuns.containsKey(profileId)) return;
    _manualPendingTokens.remove(profileId);
    _activeRuns[profileId] = run;
    try {
      _replaceProfileResults(profileId, {for (final outbound in outbounds) outbound.tag: 0});
      await Future.wait(
        outbounds.map(
          (outbound) => _scheduler.schedule(run, profileId, () => _pingOne(profileId, run, outbound, mode)),
        ),
      );
    } finally {
      if (identical(_activeRuns[profileId], run)) {
        _activeRuns.remove(profileId);
      }
    }
  }

  Future<void> _retireRun(_LocalPingRun run, {required bool keepNativeAdmissionBlocked}) async {
    run.cancel();
    _scheduler.cancel(run);
    if (!Platform.isAndroid || !run.nativeProbeStarted) return;

    final activeRetirement = _nativeProbeRetirement;
    if (activeRetirement != null) {
      if (!keepNativeAdmissionBlocked || _nativeProbeRetirementKeepsBlocked) {
        return activeRetirement;
      }
      // Upgrade an overlapping profile-clear cancellation to the stronger VPN
      // transition state after its exact join, without polling or a timer.
      final upgraded = activeRetirement.then(
        (_) => _martenMethodChannel.invokeMethod<void>('cancel_local_probes', {'keepBlocked': true}),
      );
      _nativeProbeRetirement = upgraded;
      _nativeProbeRetirementKeepsBlocked = true;
      try {
        await upgraded;
      } finally {
        if (identical(_nativeProbeRetirement, upgraded)) {
          _nativeProbeRetirement = null;
          _nativeProbeRetirementKeepsBlocked = false;
        }
      }
      return;
    }
    final retirement = _martenMethodChannel.invokeMethod<void>('cancel_local_probes', {
      'keepBlocked': keepNativeAdmissionBlocked,
    });
    _nativeProbeRetirement = retirement;
    _nativeProbeRetirementKeepsBlocked = keepNativeAdmissionBlocked;
    try {
      await retirement;
    } finally {
      if (identical(_nativeProbeRetirement, retirement)) {
        _nativeProbeRetirement = null;
        _nativeProbeRetirementKeepsBlocked = false;
      }
    }
  }

  Future<void> _pingOne(String profileId, _LocalPingRun run, LocalOutbound o, LocalPingMode mode) async {
    if (run.isCancelled) return;
    final delay = await _measure(run, o, mode);
    if (!run.isCancelled && identical(_activeRuns[profileId], run)) {
      _record(profileId, o.tag, delay);
    }
  }

  void _replaceProfileResults(String profileId, Map<String, int> results) {
    state = Map<String, Map<String, int>>.unmodifiable({...state, profileId: Map<String, int>.unmodifiable(results)});
  }

  void _record(String profileId, String tag, int delay) {
    final profileResults = state[profileId] ?? const <String, int>{};
    _replaceProfileResults(profileId, {...profileResults, tag: delay});
  }

  Future<int> _measure(_LocalPingRun run, LocalOutbound o, LocalPingMode mode) async {
    if (run.isCancelled) return -1;
    if (mode == LocalPingMode.connectedRoute) {
      return _measureConnectedRoute(run, o);
    }
    if (localOutboundUsesICMPEchoPing(o)) {
      run.nativeProbeStarted = true;
      return nativeICMPEchoProbe(o.server);
    }
    if (o.usesTurncoat) {
      return scaledTurncoatPingDelay(await _tcpProbeTurncoat(run, o));
    }
    if (localOutboundUsesServerPortPing(o)) {
      run.nativeProbeStarted = true;
      return nativeTLSHandshakeProbe(
        o.server,
        o.serverPort,
        serverName: o.tlsServerName,
        allowUntrusted: o.tlsProbeAllowsUntrusted,
      );
    }
    if (o.tunnelPingUrl != null && o.tunnelPingUrl!.isNotEmpty) {
      final delay = await _httpTunnelPing(run, o.tunnelPingUrl!);
      if (delay >= 0) return delay;
    }
    return _tcpProbe(run, o.server, o.serverPort);
  }

  Future<int> _measureConnectedRoute(_LocalPingRun run, LocalOutbound o) async {
    if (o.tunnelPingUrl != null && o.tunnelPingUrl!.isNotEmpty) {
      final delay = await _httpTunnelPing(run, o.tunnelPingUrl!);
      if (delay >= 0) return delay;
    }
    if (o.server.trim().isNotEmpty && o.serverPort > 0) {
      final delay = await _tcpProbe(run, o.server, o.serverPort);
      if (delay >= 0 || !o.usesTurncoat) return delay;
    }
    if (o.usesTurncoat) {
      return scaledTurncoatPingDelay(await _tcpProbeTurncoat(run, o));
    }
    return -1;
  }

  Future<int> _tcpProbe(_LocalPingRun run, String host, int port) async {
    if (windowsVpnProtection.requiresProxy) return -1;
    if (run.isCancelled || host.isEmpty || port <= 0) return -1;
    final sw = Stopwatch()..start();
    ConnectionTask<Socket>? connectionTask;
    Socket? socket;
    try {
      connectionTask = await Socket.startConnect(host, port);
      if (run.isCancelled) {
        connectionTask.cancel();
        return -1;
      }
      run.connectionTasks.add(connectionTask);
      socket = await connectionTask.socket.timeout(
        _pingTimeout,
        onTimeout: () {
          connectionTask?.cancel();
          throw TimeoutException('local TCP probe timed out');
        },
      );
      run.connectionTasks.remove(connectionTask);
      if (run.isCancelled) return -1;
      run.sockets.add(socket);
      sw.stop();
      return sw.elapsedMilliseconds;
    } catch (err, st) {
      loggy.debug('tcp ping failed [$host:$port]', err, st);
      return -1;
    } finally {
      if (connectionTask != null) run.connectionTasks.remove(connectionTask);
      if (socket != null) {
        run.sockets.remove(socket);
        socket.destroy();
      }
    }
  }

  Future<int> _tcpProbeTurncoat(_LocalPingRun run, LocalOutbound o) async {
    var hasCallUrl = false;
    for (final raw in o.callUrls) {
      if (run.isCancelled) return -1;
      final endpoint = turncoatPingEndpointFromUrl(raw);
      if (endpoint == null) continue;
      hasCallUrl = true;
      final delay = await _tcpProbe(run, endpoint.host, endpoint.port);
      if (delay >= 0) return delay;
    }
    if (hasCallUrl) return -1;
    return _tcpProbe(run, o.server, o.serverPort);
  }

  Future<int> _httpTunnelPing(_LocalPingRun run, String url) async {
    if (windowsVpnProtection.requiresProxy) return -1;
    final uri = Uri.tryParse(url);
    if (run.isCancelled || uri == null) return -1;
    HttpClient? client;
    final sw = Stopwatch()..start();
    try {
      client = HttpClient()
        ..connectionTimeout = _pingTimeout
        ..idleTimeout = const Duration(seconds: 1);
      run.httpClients.add(client);
      if (run.isCancelled) return -1;
      final req = await client.getUrl(uri).timeout(_pingTimeout);
      final resp = await req.close().timeout(_pingTimeout);
      final body = await utf8.decoder.bind(resp).join().timeout(_pingTimeout);
      sw.stop();
      if (resp.statusCode < 200 || resp.statusCode >= 300) return -1;
      final parsed = jsonDecode(body);
      if (parsed is Map<String, dynamic> && parsed['ok'] == true) {
        return sw.elapsedMilliseconds;
      }
      if (parsed is Map && parsed['ok'] == true) {
        return sw.elapsedMilliseconds;
      }
      return -1;
    } catch (error) {
      loggy.debug('http tunnel ping failed (${error.runtimeType})');
      return -1;
    } finally {
      if (client != null) run.httpClients.remove(client);
      client?.close(force: true);
    }
  }
}

final localPingProvider = NotifierProvider<LocalPingNotifier, Map<String, Map<String, int>>>(LocalPingNotifier.new);

class _LocalPingScheduler {
  _LocalPingScheduler(this.maxConcurrent);

  final int maxConcurrent;
  final Map<String, Queue<_ScheduledPing>> _queues = {};
  int _active = 0;
  String? _lastProfileId;

  Future<void> schedule(_LocalPingRun owner, String profileId, Future<void> Function() task) {
    final completer = Completer<void>();
    (_queues[profileId] ??= Queue<_ScheduledPing>()).add(_ScheduledPing(owner, task, completer));
    _drain();
    return completer.future;
  }

  void cancel(_LocalPingRun owner) {
    for (final profileId in _queues.keys.toList(growable: false)) {
      final queue = _queues[profileId]!;
      final cancelled = queue.where((scheduled) => identical(scheduled.owner, owner)).toList(growable: false);
      queue.removeWhere((scheduled) => identical(scheduled.owner, owner));
      for (final scheduled in cancelled) {
        if (!scheduled.completer.isCompleted) scheduled.completer.complete();
      }
      if (queue.isEmpty) _queues.remove(profileId);
    }
  }

  void _drain() {
    while (_active < maxConcurrent && _queues.isNotEmpty) {
      final profileId = _nextProfileId();
      final queue = _queues[profileId]!;
      final scheduled = queue.removeFirst();
      if (queue.isEmpty) _queues.remove(profileId);
      _lastProfileId = profileId;
      _active++;
      Future<void>.sync(
        scheduled.task,
      ).then(scheduled.completer.complete, onError: scheduled.completer.completeError).whenComplete(() {
        _active--;
        _drain();
      });
    }
  }

  String _nextProfileId() {
    final profileIds = _queues.keys.toList(growable: false);
    final lastIndex = _lastProfileId == null ? -1 : profileIds.indexOf(_lastProfileId!);
    return profileIds[(lastIndex + 1) % profileIds.length];
  }
}

class _ScheduledPing {
  const _ScheduledPing(this.owner, this.task, this.completer);

  final _LocalPingRun owner;
  final Future<void> Function() task;
  final Completer<void> completer;
}

final class _LocalPingRun {
  bool isCancelled = false;
  bool nativeProbeStarted = false;
  final Set<ConnectionTask<Socket>> connectionTasks = <ConnectionTask<Socket>>{};
  final Set<Socket> sockets = <Socket>{};
  final Set<HttpClient> httpClients = <HttpClient>{};

  void cancel() {
    if (isCancelled) return;
    isCancelled = true;
    for (final task in connectionTasks.toList(growable: false)) {
      task.cancel();
    }
    connectionTasks.clear();
    for (final socket in sockets.toList(growable: false)) {
      socket.destroy();
    }
    sockets.clear();
    for (final client in httpClients.toList(growable: false)) {
      client.close(force: true);
    }
    httpClients.clear();
  }
}

int scaledTurncoatPingDelay(int delay, {double? randomFraction}) {
  if (delay < 0) return delay;
  final jitter = (randomFraction ?? _turncoatPingRandom.nextDouble()).clamp(0.0, 1.0);
  return (delay * (_turncoatPingBaseMultiplier + jitter)).round();
}

final _turncoatPingRandom = math.Random();
const _turncoatPingBaseMultiplier = 4.0;

({String host, int port})? turncoatPingEndpointFromUrl(String raw) {
  final uri = Uri.tryParse(raw.trim());
  if (uri == null || uri.host.isEmpty) return null;
  final port = uri.hasPort
      ? uri.port
      : switch (uri.scheme) {
          'http' => 80,
          _ => 443,
        };
  if (port <= 0) return null;
  return (host: uri.host, port: port);
}
