import 'dart:convert';

import 'package:marten/features/profile/data/subscription_import_provenance.dart';
import 'package:marten/features/profile/data/subscription_route_graph.dart';

class SubscriptionNormalizationResult {
  const SubscriptionNormalizationResult(this.content, {this.skippedEntries = 0, this.skippedReasons = const {}});
  final String content;
  final int skippedEntries;
  final Map<String, int> skippedReasons;
}

/// Converts client-specific subscription documents into the canonical Marten
/// profile shape without depending on the activity-bound native parser. This
/// makes the same conversion available to foreground and headless refreshes.
abstract final class SubscriptionContentAdapter {
  static String normalize(String content) => normalizeWithDiagnostics(content).content;

  static SubscriptionNormalizationResult normalizeWithDiagnostics(String content) {
    final trimmed = content.trim();
    if (trimmed.isEmpty || (!trimmed.startsWith('{') && !trimmed.startsWith('['))) {
      return SubscriptionNormalizationResult(content);
    }

    final dynamic decoded;
    try {
      decoded = jsonDecode(trimmed);
    } on FormatException {
      return SubscriptionNormalizationResult(content);
    }

    final List<dynamic> profiles;
    if (decoded case final Map<dynamic, dynamic> value when _isXrayConfig(value)) {
      profiles = [Map<String, dynamic>.from(value)];
    } else if (decoded case final List<dynamic> values when values.isNotEmpty) {
      final containsXray = values.any((item) => item is Map && _isXrayConfig(item));
      if (!containsXray) return SubscriptionNormalizationResult(content);
      profiles = values;
    } else {
      return SubscriptionNormalizationResult(content);
    }

    final usedTags = <String, int>{};
    final usedRuntimeTags = <String>{};
    final outbounds = <Map<String, dynamic>>[];
    final identities = <ImportRouteProvenance>[];
    final options = <String, dynamic>{};
    final skippedReasons = <String, int>{};
    var skipped = 0;
    void skip(String reason) {
      skipped++;
      skippedReasons.update(reason, (count) => count + 1, ifAbsent: () => 1);
    }

    for (var index = 0; index < profiles.length; index++) {
      final source = profiles[index];
      if (source is! Map || !_isXrayConfig(source)) {
        skip('unsupported_entry');
        continue;
      }
      final Map<String, dynamic> profile;
      try {
        profile = _normalizeXrayProfile(Map<String, dynamic>.from(source));
      } on FormatException catch (error) {
        final reason = switch (error.message) {
          'unrepresentable embedded Xray inbound policy' ||
          'unavailable embedded Xray routing target' ||
          'unavailable embedded Xray balancer' ||
          'unavailable embedded Xray fallback' ||
          'embedded Xray balancer has no represented selector' => 'unrepresentable_policy',
          'unavailable primary Xray route' || 'unavailable primary Xray dependency' => 'unavailable_dependency',
          'embedded Xray config has no proxy outbound' => 'no_supported_proxy',
          _ => 'invalid_route',
        };
        skip(reason);
        continue;
      }
      final sourceTag = _firstProxyTag(Map<String, dynamic>.from(source));
      var remarks = profile.remove('remarks')?.toString().trim() ?? '';
      if (remarks.isEmpty) remarks = sourceTag;
      if (remarks.isEmpty) remarks = 'XRay ${index + 1}';
      var count = usedTags.update(remarks, (value) => value + 1, ifAbsent: () => 1);
      var tag = count == 1 ? remarks : '$remarks ($count)';
      while (!usedRuntimeTags.add(tag)) {
        tag = '$remarks (${++count})';
      }
      usedTags[remarks] = count;
      final sourceSubscription = profile.remove('subscription');
      profile.remove('source_id');
      profile.remove('servers');
      profile.remove('providers');
      final sourceOptions = sourceSubscription is Map ? sourceSubscription['outbound_options'] : null;
      if (sourceOptions is Map && sourceOptions.containsKey(sourceTag)) options[tag] = sourceOptions[sourceTag];
      final proxyCount = _maps(
        profile['outbounds'],
      ).where((outbound) => _isProxyProtocol(outbound['protocol']?.toString() ?? '')).length;
      identities.add(
        ImportRouteProvenance(
          sourceTag: sourceTag.isEmpty ? tag : sourceTag,
          runtimeTag: tag,
          optionsTag: tag,
          sourceId: source['source_id'] is String && (source['source_id'] as String).isNotEmpty
              ? source['source_id'] as String
              : null,
          ambiguous: sourceTag.isEmpty || proxyCount != 1,
        ),
      );
      outbounds.add({'type': 'xray', 'tag': tag, 'xconfig': profile});
    }
    if (outbounds.isEmpty) throw const FormatException('subscription has no usable Xray route');
    final sourceCounts = <String, int>{};
    final idCounts = <String, int>{};
    for (final identity in identities) {
      sourceCounts.update(identity.sourceTag, (count) => count + 1, ifAbsent: () => 1);
      if (identity.sourceId case final String id) idCounts.update(id, (count) => count + 1, ifAbsent: () => 1);
    }
    return SubscriptionNormalizationResult(
      jsonEncode({
        'outbounds': outbounds,
        'subscription': {
          if (options.isNotEmpty) 'outbound_options': options,
          'import_provenance': {
            'version': 1,
            'routes': {
              for (final identity in identities)
                identity.runtimeTag: {
                  ...identity.toJson(),
                  'ambiguous':
                      identity.ambiguous ||
                      sourceCounts[identity.sourceTag] != 1 ||
                      (identity.sourceId != null && idCounts[identity.sourceId] != 1),
                },
            },
          },
        },
      }),
      skippedEntries: skipped,
      skippedReasons: Map.unmodifiable(skippedReasons),
    );
  }

  static bool _isXrayConfig(Map<dynamic, dynamic> value) {
    final outbounds = value['outbounds'];
    return outbounds is List &&
        outbounds.isNotEmpty &&
        outbounds.any((item) => item is Map && (item['protocol']?.toString().trim().isNotEmpty ?? false));
  }

  static Map<String, dynamic> _normalizeXrayProfile(Map<String, dynamic> source) {
    final profile = Map<String, dynamic>.from(jsonDecode(jsonEncode(source)) as Map);
    final ordinaryInboundTags = <String>{
      for (final item in _maps(profile['inbounds']))
        if (item['protocol'] != 'loopback' && item['tag'] is String) item['tag'] as String,
    };
    final removedInboundTags = <String>{
      for (final item in _maps(profile['inbounds']))
        if (item['tag']?.toString().trim() case final String tag when tag.isNotEmpty) tag,
    };
    profile.remove('inbounds');

    final sourceOutbounds = _maps(profile['outbounds']).toList();
    final tagCounts = <String, int>{};
    for (final outbound in sourceOutbounds) {
      if (outbound['tag'] case final String tag when tag.isNotEmpty) {
        tagCounts.update(tag, (count) => count + 1, ifAbsent: () => 1);
      }
    }
    final removedOutboundTags = <String>{};
    var retainedOutbounds = <Map<String, dynamic>>[];
    for (var index = 0; index < sourceOutbounds.length; index++) {
      final outbound = sourceOutbounds[index];
      final protocol = outbound['protocol']?.toString().trim().toLowerCase() ?? '';
      var tag = outbound['tag']?.toString() ?? '';
      if (!_supportedXrayProtocols.contains(protocol) || protocol == 'loopback' || (tagCounts[tag] ?? 0) > 1) {
        if (tag.isNotEmpty) removedOutboundTags.add(tag);
        if (index == 0) throw const FormatException('unavailable primary Xray route');
        continue;
      }
      if (tag.isEmpty) {
        final baseTag = '__import_outbound_${index + 1}';
        tag = baseTag;
        var suffix = 0;
        while (tagCounts.containsKey(tag)) {
          tag = '$baseTag-${++suffix}';
        }
        outbound['tag'] = tag;
        tagCounts[tag] = 1;
      }
      outbound['protocol'] = protocol;
      retainedOutbounds.add(outbound);
    }
    if (retainedOutbounds.isEmpty) throw const FormatException('embedded Xray config has no proxy outbound');
    final primaryTag = retainedOutbounds.first['tag'];
    final cycles = cyclicSubscriptionRoutes({
      for (final outbound in retainedOutbounds)
        outbound['tag'] as String: _xrayDependencies(outbound) ?? const <String>[],
    });
    removedOutboundTags.addAll(cycles);
    retainedOutbounds.removeWhere((outbound) => cycles.contains(outbound['tag']));
    var removed = true;
    while (removed) {
      removed = false;
      final available = {for (final outbound in retainedOutbounds) outbound['tag']};
      final next = <Map<String, dynamic>>[];
      for (final outbound in retainedOutbounds) {
        final dependencies = _xrayDependencies(outbound);
        if (dependencies != null && dependencies.every(available.contains)) {
          next.add(outbound);
        } else {
          removed = true;
          removedOutboundTags.add(outbound['tag'] as String);
        }
      }
      retainedOutbounds = next;
    }
    if (removedOutboundTags.contains(primaryTag)) throw const FormatException('unavailable primary Xray dependency');
    final proxyTags = [
      for (final outbound in retainedOutbounds)
        if (_isProxyProtocol(outbound['protocol'] as String)) outbound['tag'] as String,
    ];
    if (proxyTags.isEmpty) {
      throw const FormatException('embedded Xray config has no proxy outbound');
    }
    profile['outbounds'] = retainedOutbounds;

    if (profile['routing'] case final Map<dynamic, dynamic> rawRouting) {
      final routing = Map<String, dynamic>.from(rawRouting);
      final retainedTags = {for (final outbound in retainedOutbounds) outbound['tag'] as String};
      if (routing['balancers'] case final List<dynamic> rawBalancers) {
        routing['balancers'] = <dynamic>[
          for (final rawBalancer in rawBalancers)
            if (rawBalancer is! Map)
              rawBalancer
            else
              _normalizeBalancer(Map<String, dynamic>.from(rawBalancer), proxyTags, retainedTags, removedOutboundTags),
        ];
      }
      if (routing['rules'] case final List<dynamic> rawRules) {
        final balancerTags = {
          for (final balancer in _maps(routing['balancers']))
            if (balancer['tag'] is String) balancer['tag'] as String,
        };
        final rules = <Map<String, dynamic>>[];
        for (final raw in rawRules) {
          if (raw is! Map) throw const FormatException('invalid embedded Xray routing rule');
          final rule = Map<String, dynamic>.from(raw);
          final inbound = rule['inboundTag'];
          if (inbound != null) {
            final tags = inbound is List && inbound.every((item) => item is String)
                ? inbound.cast<String>().toSet()
                : null;
            if (tags == null) throw const FormatException('invalid embedded Xray inbound binding');
            if (tags.intersection(ordinaryInboundTags).isEmpty && _referencesAny(inbound, removedInboundTags)) continue;
            if (ordinaryInboundTags.isEmpty || !tags.containsAll(ordinaryInboundTags)) {
              throw const FormatException('unrepresentable embedded Xray inbound policy');
            }
            rule.remove('inboundTag');
          }
          if (rule['outboundTag'] case final String tag when !retainedTags.contains(tag)) {
            throw const FormatException('unavailable embedded Xray routing target');
          }
          if (rule['balancerTag'] case final String tag when !balancerTags.contains(tag)) {
            throw const FormatException('unavailable embedded Xray balancer');
          }
          rules.add(rule);
        }
        routing['rules'] = rules;
      }
      profile['routing'] = routing;
    }
    return profile;
  }

  static Map<String, dynamic> _normalizeBalancer(
    Map<String, dynamic> balancer,
    List<String> proxyTags,
    Set<String> retainedTags,
    Set<String> removedTags,
  ) {
    final fallback = balancer['fallbackTag']?.toString().trim() ?? '';
    if (removedTags.contains(fallback)) throw const FormatException('unavailable embedded Xray fallback');
    if (!retainedTags.contains(fallback)) {
      balancer['fallbackTag'] = _fallbackForSelectors(balancer['selector'], proxyTags);
    }
    return balancer;
  }

  static String _fallbackForSelectors(dynamic rawSelectors, List<String> proxyTags) {
    if (rawSelectors is List) {
      for (final rawSelector in rawSelectors) {
        final selector = rawSelector?.toString().trim() ?? '';
        if (selector.isEmpty) continue;
        for (final tag in proxyTags) {
          if (tag == selector || tag.startsWith(selector)) return tag;
        }
      }
    }
    throw const FormatException('embedded Xray balancer has no represented selector');
  }

  static bool _referencesAny(dynamic raw, Set<String> tags) {
    if (tags.isEmpty) return false;
    if (raw is String) return tags.contains(raw.trim());
    if (raw is List) return raw.any((item) => tags.contains(item?.toString().trim()));
    return false;
  }

  // Protocols registered by the pinned Xray JSON loader. Transport/TLS options
  // are preserved verbatim and remain subject to native validation.
  static const _supportedXrayProtocols = {
    'vless',
    'vmess',
    'trojan',
    'shadowsocks',
    'socks',
    'http',
    'wireguard',
    'hysteria',
    'freedom',
    'blackhole',
    'dns',
    'loopback',
  };

  static bool _isProxyProtocol(String protocol) =>
      _supportedXrayProtocols.contains(protocol.toLowerCase()) &&
      !const {'freedom', 'blackhole', 'dns', 'loopback'}.contains(protocol.toLowerCase());

  static List<String>? _xrayDependencies(Map<String, dynamic> outbound) {
    final dependencies = <String>[];
    final proxy = outbound['proxySettings'];
    if (proxy != null) {
      if (proxy is! Map || proxy['tag'] is! String || (proxy['tag'] as String).isEmpty) return null;
      dependencies.add(proxy['tag'] as String);
    }
    final stream = outbound['streamSettings'];
    final socket = stream is Map ? stream['sockopt'] : null;
    if (socket is Map && socket.containsKey('dialerProxy')) {
      final tag = socket['dialerProxy'];
      if (tag is! String || tag.isEmpty) return null;
      dependencies.add(tag);
    }
    return dependencies;
  }

  static Iterable<Map<String, dynamic>> _maps(dynamic raw) sync* {
    if (raw is! List) return;
    for (final item in raw) {
      if (item is Map) yield Map<String, dynamic>.from(item);
    }
  }

  static String _firstProxyTag(Map<String, dynamic> profile) {
    for (final outbound in _maps(profile['outbounds'])) {
      final protocol = outbound['protocol']?.toString().trim().toLowerCase() ?? '';
      if (!_isProxyProtocol(protocol)) continue;
      final tag = outbound['tag']?.toString().trim() ?? '';
      if (tag.isNotEmpty) return tag;
    }
    return '';
  }
}
