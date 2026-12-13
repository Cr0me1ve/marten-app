import 'dart:convert';
import 'dart:io';

/// Materializes an explicitly advertised capability only for the prepared route.
/// The canonical profile and ordinary import/native parsing stay unchanged.
enum ContinuityRefusal { malformed, trust, binding, expired, removed, identityChanged, ambiguous }

/// Bounded diagnostics only: never include the descriptor or its credentials.
final class ContinuityUnavailableException implements Exception {
  const ContinuityUnavailableException(this.reason);
  final ContinuityRefusal reason;

  @override
  String toString() => 'marten:protected-route-unavailable:${reason.name}';
}

bool materializeContinuityOverlay(
  Map<String, dynamic> config,
  String selectedTag,
  String metadataContent, {
  String? sourceTag,
  String? optionsTag,
  bool ambiguous = false,
  DateTime? now,
}) {
  try {
    final source = jsonDecode(metadataContent);
    if (source is! Map) return false;
    final subscription = source['subscription'];
    if (subscription is! Map) return false;
    final extensions = subscription['outbound_options'];
    final originalTag = sourceTag ?? selectedTag;
    final extensionTag = optionsTag ?? originalTag;
    if (extensions is! Map || extensions[extensionTag] is! Map) return false;
    final extension = extensions[extensionTag] as Map;
    if (!extension.containsKey('continuity')) return false;
    final capability = extension['continuity'];
    if (capability is! Map) throw const ContinuityUnavailableException(ContinuityRefusal.malformed);
    final version = capability['version'];
    if (version is int && version > 1) return false;
    const allowed = {
      'version',
      'mode',
      'carriers',
      'ip_versions',
      'carrier_route',
      'anchor_id',
      'config_id',
      'subscription_id',
      'device_id',
      'credential_id',
      'endpoint',
      'server_name',
      'auth_key',
      'wireguard',
      'limits',
      'authorization_expires_at',
      'runtime_ready_until',
      'outbound_tag',
      'description',
      'display_name',
    };
    if (capability.keys.any((key) => !allowed.contains(key))) {
      throw const ContinuityUnavailableException(ContinuityRefusal.malformed);
    }
    // Readiness gates publication on the server. Its short heartbeat deadline
    // is not the authorization lifetime of a stored or established session.
    final readyUntil = capability['runtime_ready_until'];
    if (capability.containsKey('runtime_ready_until')) {
      final ready = readyUntil is String ? DateTime.tryParse(readyUntil) : null;
      if (ready == null ||
          !RegExp(r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,9})?(Z|\+00:00)$').hasMatch(readyUntil as String)) {
        throw const ContinuityUnavailableException(ContinuityRefusal.malformed);
      }
      final parts = readyUntil.substring(0, 19).split(RegExp('[-T:]')).map(int.parse).toList();
      final normalized = ready.toUtc();
      if (normalized.year != parts[0] ||
          normalized.month != parts[1] ||
          normalized.day != parts[2] ||
          normalized.hour != parts[3] ||
          normalized.minute != parts[4] ||
          normalized.second != parts[5]) {
        throw const ContinuityUnavailableException(ContinuityRefusal.malformed);
      }
    }
    if (ambiguous) throw const ContinuityUnavailableException(ContinuityRefusal.ambiguous);
    if (capability.containsKey('outbound_tag') && capability['outbound_tag'] != originalTag) {
      throw const ContinuityUnavailableException(ContinuityRefusal.binding);
    }
    final deadline = capability['authorization_expires_at'];
    if (deadline != null) {
      final expires = deadline is String ? DateTime.tryParse(deadline) : null;
      if (expires == null ||
          !RegExp(r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,9})?(Z|\+00:00)$').hasMatch(deadline as String)) {
        throw const ContinuityUnavailableException(ContinuityRefusal.malformed);
      }
      final parts = deadline.substring(0, 19).split(RegExp('[-T:]')).map(int.parse).toList();
      final normalized = expires.toUtc();
      if (normalized.year != parts[0] ||
          normalized.month != parts[1] ||
          normalized.day != parts[2] ||
          normalized.hour != parts[3] ||
          normalized.minute != parts[4] ||
          normalized.second != parts[5]) {
        throw const ContinuityUnavailableException(ContinuityRefusal.malformed);
      }
      if (!expires.isAfter(now ?? DateTime.now())) {
        throw const ContinuityUnavailableException(ContinuityRefusal.expired);
      }
    }
    final parsed = _validatedCapability(capability);
    if (parsed == null) throw const ContinuityUnavailableException(ContinuityRefusal.malformed);
    final outbounds = config['outbounds'];
    if (outbounds is! List) throw const ContinuityUnavailableException(ContinuityRefusal.binding);
    final index = outbounds.indexWhere((item) => item is Map && item['tag'] == selectedTag);
    if (index < 0) throw const ContinuityUnavailableException(ContinuityRefusal.binding);
    final original = Map<String, dynamic>.from(outbounds[index] as Map);
    if (!const {'vless', 'hysteria2', 'turncoat'}.contains(original['type']) && !_isSelectedVlessXray(original)) {
      return false;
    }
    final tls = original['tls'];
    if (tls is Map && tls['insecure'] == true) {
      throw const ContinuityUnavailableException(ContinuityRefusal.trust);
    }
    for (final item in outbounds.whereType<Map>()) {
      if (_hasUnsafeTrust(item)) {
        throw const ContinuityUnavailableException(ContinuityRefusal.trust);
      }
    }

    final tags = outbounds.whereType<Map>().map((item) => item['tag']).toSet();
    var carrierTag = '__marten_continuity_carrier§hide§';
    var suffix = 0;
    while (tags.contains(carrierTag)) {
      carrierTag = '__marten_continuity_carrier_${++suffix}§hide§';
    }
    final carrier = Map<String, dynamic>.from(original)..['tag'] = carrierTag;
    final next = List<dynamic>.from(outbounds);
    next[index] = <String, dynamic>{
      'type': 'wireguard',
      'tag': selectedTag,
      'detour': carrierTag,
      'system_interface': false,
      'server': '127.0.0.1',
      'server_port': 1,
      ...parsed.wireguard,
      'persistent_keepalive_interval': 0,
      'continuity': parsed.options,
    };
    next.add(carrier);
    config['outbounds'] = next;
    return true;
  } on ContinuityUnavailableException {
    rethrow;
  } catch (_) {
    throw const ContinuityUnavailableException(ContinuityRefusal.malformed);
  }
}

bool _hasUnsafeTrust(Object? value) {
  if (value is Map) {
    if (value['insecure'] == true || value['allowInsecure'] == true) return true;
    return value.values.any(_hasUnsafeTrust);
  }
  return value is List && value.any(_hasUnsafeTrust);
}

bool _isSelectedVlessXray(Map outbound) {
  if (outbound['type'] != 'xray') return false;
  final config = outbound['xconfig'];
  if (config is! Map) return false;
  final nested = config['outbounds'];
  if (nested is! List || nested.isEmpty || nested.first is! Map || (nested.first as Map)['protocol'] != 'vless') {
    return false;
  }
  // A routing program can direct the anchor to another outbound. Preserve that
  // program for ordinary use instead of rewriting it to force a capability.
  final routing = config['routing'];
  return routing == null ||
      (routing is Map &&
          (routing['rules'] == null || (routing['rules'] is List && (routing['rules'] as List).isEmpty)));
}

({Map<String, dynamic> options, Map<String, dynamic> wireguard})? _validatedCapability(Map capability) {
  if (capability['version'] != 1 ||
      capability['mode'] != 'wireguard-l3' ||
      capability['carrier_route'] != 'selected_outbound') {
    return null;
  }
  final carriers = capability['carriers'];
  final versions = capability['ip_versions'];
  if (carriers is! List ||
      !carriers.contains('tls-stream-v1') ||
      versions is! List ||
      versions.length != 1 ||
      versions.single != 4) {
    return null;
  }
  final result = <String, dynamic>{
    'version': 1,
    'mode': 'wireguard-l3',
    'carriers': ['tls-stream-v1'],
    'ip_versions': [4],
    'carrier_route': 'selected_outbound',
    if (capability['authorization_expires_at'] != null)
      'authorization_expires_at': capability['authorization_expires_at'],
  };
  for (final key in const ['anchor_id', 'config_id', 'subscription_id', 'device_id', 'credential_id']) {
    final value = capability[key];
    if (value is! String ||
        value.isEmpty ||
        utf8.encode(value).length > 128 ||
        value.trim() != value ||
        value.contains('\x00')) {
      return null;
    }
    result[key] = value;
  }
  final endpoint = capability['endpoint'];
  final serverName = capability['server_name'];
  if (endpoint is! String ||
      endpoint.length > 512 ||
      endpoint.isEmpty ||
      RegExp(r'[\s\x00/?#@\\]').hasMatch(endpoint) ||
      serverName is! String ||
      serverName.isEmpty ||
      serverName.length > 253 ||
      RegExp(r'[\s\x00/?#@:\\]').hasMatch(serverName)) {
    return null;
  }
  final address = Uri.tryParse('tls://$endpoint');
  if (address == null ||
      address.host.isEmpty ||
      !address.hasPort ||
      address.port < 1 ||
      address.port > 65535 ||
      address.path.isNotEmpty ||
      address.query.isNotEmpty ||
      address.fragment.isNotEmpty) {
    return null;
  }
  final authKey = capability['auth_key'];
  if (!_key(authKey, url: true)) return null;
  result.addAll({'endpoint': endpoint, 'server_name': serverName, 'auth_key': authKey});

  final wg = capability['wireguard'];
  if (wg is! Map || !_key(wg['private_key']) || !_key(wg['peer_public_key'])) return null;
  if (wg.keys.any((key) => !const {'private_key', 'peer_public_key', 'local_address', 'mtu'}.contains(key))) {
    return null;
  }
  final local = wg['local_address'];
  final mtu = wg['mtu'];
  if (local is! List || local.length != 1 || local.single is! String || mtu is! int || mtu < 960 || mtu > 1280) {
    return null;
  }
  final prefix = (local.single as String).split('/');
  if (prefix.length != 2 || prefix[1] != '32') return null;
  final ip = InternetAddress.tryParse(prefix[0]);
  if (ip == null ||
      ip.type != InternetAddressType.IPv4 ||
      ip.isLoopback ||
      ip.isMulticast ||
      ip.rawAddress.first == 0) {
    return null;
  }
  final limits = capability['limits'];
  if (limits is! Map) return null;
  final normalizedLimits = <String, int>{};
  for (final key in const [
    'max_packet_bytes',
    'grace_ms',
    'idle_ms',
    'queue_bytes',
    'queue_packets',
    'max_sessions_per_credential',
    'max_backend_peers',
    'max_session_ids_per_credential',
    'retired_session_ms',
    'max_flows_per_peer',
    'max_bytes_per_second',
    'max_packets_per_second',
  ]) {
    final value = limits[key];
    if (value is! int || value < 0 || value > 1 << 30) return null;
    normalizedLimits[key] = value;
  }
  if (normalizedLimits.length != limits.length) return null;
  final grace = normalizedLimits['grace_ms']!;
  final idle = normalizedLimits['idle_ms']!;
  if (normalizedLimits['max_packet_bytes'] != 1360 ||
      grace < 10000 ||
      grace > 30000 ||
      idle < grace ||
      idle > 120000 ||
      normalizedLimits['queue_bytes'] != 0 ||
      normalizedLimits['queue_packets'] != 0 ||
      normalizedLimits['max_sessions_per_credential'] != 1 ||
      normalizedLimits['max_backend_peers'] != 1 ||
      normalizedLimits['max_session_ids_per_credential'] != 64 ||
      normalizedLimits['max_flows_per_peer'] != 256 ||
      normalizedLimits['retired_session_ms']! < idle ||
      normalizedLimits['retired_session_ms']! > 120000 ||
      normalizedLimits['max_bytes_per_second']! < 1360 ||
      normalizedLimits['max_bytes_per_second']! > 16777216 ||
      normalizedLimits['max_packets_per_second']! == 0 ||
      normalizedLimits['max_packets_per_second']! > 16384) {
    return null;
  }
  result['limits'] = normalizedLimits;
  return (
    options: result,
    wireguard: {
      'private_key': wg['private_key'],
      'peer_public_key': wg['peer_public_key'],
      'local_address': [local.single],
      'mtu': mtu,
    },
  );
}

bool _key(Object? value, {bool url = false}) {
  if (value is! String || value.length != (url ? 43 : 44)) return false;
  try {
    final bytes = base64.decode(base64.normalize(value));
    return bytes.length == 32 && (url ? base64Url.encode(bytes).replaceAll('=', '') : base64.encode(bytes)) == value;
  } catch (_) {
    return false;
  }
}
