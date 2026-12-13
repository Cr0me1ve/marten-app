import 'dart:convert';
import 'dart:io';

/// Explicit destinations that may use the physical network. Invalid entries
/// are dropped individually; they never become an empty catch-all rule.
final class DestinationBypass {
  const DestinationBypass({this.domains = const [], this.ipCidrs = const []});

  static const maxEntries = 4096;
  static const snapshotKey = 'marten_destination_bypass';
  final List<String> domains;
  final List<String> ipCidrs;

  List<String> get entries => [...domains, ...ipCidrs];
  bool get isEmpty => domains.isEmpty && ipCidrs.isEmpty;

  static Iterable<String> inputEntries(Object? value) => switch (value) {
    String() => value.split(RegExp(r'[\s,;]+')).where((entry) => entry.isNotEmpty),
    List() => value.whereType<String>(),
    _ => const [],
  };

  static String? normalizeDomain(String input) {
    var value = input.trim().toLowerCase();
    if (value.endsWith('.')) value = value.substring(0, value.length - 1);
    final wildcard = value.startsWith('*.');
    final domain = wildcard ? value.substring(2) : value;
    if (domain.isEmpty || domain.length > 253 || InternetAddress.tryParse(domain) != null) return null;
    final labels = domain.split('.');
    if (labels.any(
      (label) => label.isEmpty || label.length > 63 || !RegExp(r'^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?$').hasMatch(label),
    )) {
      return null;
    }
    // Numeric dotted input must not be mistaken for a DNS name after a failed
    // IP parse (for example an invalid IPv4 octet).
    if (RegExp(r'^[0-9.]+$').hasMatch(domain)) return null;
    return wildcard ? '*.$domain' : domain;
  }

  static String? normalizeIpCidr(String input) {
    final value = input.trim();
    if (value.contains('%') || value.contains('[') || value.contains(']')) return null;
    final parts = value.split('/');
    if (parts.length > 2) return null;
    final ip = InternetAddress.tryParse(parts.first);
    if (ip == null) return null;
    final bits = ip.type == InternetAddressType.IPv4 ? 32 : 128;
    if (parts.length == 1) return InternetAddress.fromRawAddress(ip.rawAddress).address;
    if (!RegExp(r'^(0|[1-9][0-9]*)$').hasMatch(parts[1])) return null;
    final prefix = int.tryParse(parts[1]);
    if (prefix == null || prefix > bits) return null;
    final bytes = ip.rawAddress;
    for (var index = 0; index < bytes.length; index++) {
      final remaining = prefix - index * 8;
      bytes[index] &= remaining >= 8
          ? 255
          : remaining <= 0
          ? 0
          : (255 << (8 - remaining)) & 255;
    }
    return '${InternetAddress.fromRawAddress(bytes).address}/$prefix';
  }

  static List<String> _normalize(Object? value, String? Function(String) normalize, {int limit = maxEntries}) => [
    ...{
      for (final entry in inputEntries(value).take(limit))
        if (normalize(entry) case final String normalized) normalized,
    },
  ];

  static List<String> normalizeDomains(Object? value) => _normalize(value, normalizeDomain);
  static List<String> normalizeIpCidrs(Object? value) => _normalize(value, normalizeIpCidr);

  factory DestinationBypass.fromEntries(Object? value) {
    final entries = inputEntries(value).take(maxEntries).toList();
    return DestinationBypass(domains: normalizeDomains(entries), ipCidrs: normalizeIpCidrs(entries));
  }

  factory DestinationBypass.fromSubscriptionContent(String content) {
    try {
      return DestinationBypass.fromSubscriptionMetadata(subscriptionMetadata(jsonDecode(content)));
    } catch (_) {
      return const DestinationBypass();
    }
  }

  static Map<Object?, Object?>? subscriptionMetadata(Object? config) {
    if (config is! Map<Object?, Object?>) return null;
    final metadata = config['split_tunnel'] ?? config['split_tunneling'];
    return metadata is Map<Object?, Object?> ? metadata : null;
  }

  factory DestinationBypass.fromSubscriptionMetadata(Map<Object?, Object?>? split) {
    if (split == null) return const DestinationBypass();
    return DestinationBypass(
      domains: normalizeDomains(split['bypass_domains']),
      ipCidrs: normalizeIpCidrs([...inputEntries(split['bypass_ips']), ...inputEntries(split['bypass_subnets'])]),
    );
  }

  factory DestinationBypass.fromProfileOverride(String? content) {
    try {
      final decoded = jsonDecode(content ?? '{}');
      if (decoded is! Map) return const DestinationBypass();
      return DestinationBypass(
        domains: normalizeDomains(decoded['bypass-domains']),
        ipCidrs: normalizeIpCidrs(decoded['bypass-ip-cidrs']),
      );
    } catch (_) {
      return const DestinationBypass();
    }
  }

  DestinationBypass merge(DestinationBypass other) => DestinationBypass(
    domains: _normalize([...domains, ...other.domains], normalizeDomain, limit: 2 * maxEntries),
    ipCidrs: _normalize([...ipCidrs, ...other.ipCidrs], normalizeIpCidr, limit: 2 * maxEntries),
  );

  /// The native builder consumes this snapshot before strict sing-box decoding.
  /// Even an empty snapshot overrides options cached by a former session.
  String prepareConfig(String content, {({List<String> include, List<String> exclude})? androidApps}) {
    final config = jsonDecode(content) as Map<String, dynamic>;
    final route = Map<String, dynamic>.from(config['route'] as Map? ?? {});
    route[snapshotKey] = {
      'domains': domains,
      'ip_cidrs': ipCidrs,
      if (androidApps != null) 'android_apps': {'include': androidApps.include, 'exclude': androidApps.exclude},
    };
    config['route'] = route;
    return jsonEncode(config);
  }
}
