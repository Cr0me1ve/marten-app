import 'dart:convert';

import 'package:cryptography/dart.dart';
import 'package:marten/features/profile/model/profile_entity.dart';

String selectionIdentityDigest(Object? value) => const DartSha256()
    .hashSync(utf8.encode(jsonEncode(_canonical(value))))
    .bytes
    .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
    .join();

String? routeSelectionOrigin(ProfileEntity profile) {
  if (profile is! RemoteProfileEntity) return null;
  final uri = Uri.tryParse(profile.url);
  if (uri == null || (uri.scheme != 'https' && uri.scheme != 'http') || uri.host.isEmpty) return null;
  return uri.origin;
}

/// A single pass over the canonical route graph. Preferences retain only its
/// digest; endpoint, authentication and TLS settings never become pref values.
final class RouteSelectionSnapshot {
  RouteSelectionSnapshot(Map config) {
    final nodes = config['outbounds'] is List ? config['outbounds'] as List : const [];
    final tags = <String, int>{};
    for (final node in nodes.whereType<Map>()) {
      final tag = node['tag'];
      if (tag is String) tags.update(tag, (count) => count + 1, ifAbsent: () => 1);
    }
    final subscription = config['subscription'];
    final provenance = subscription is Map ? subscription['import_provenance'] : null;
    final options = subscription is Map ? subscription['outbound_options'] : null;
    _nodes = {
      for (final node in nodes.whereType<Map>())
        if (node['tag'] is String) node['tag'] as String: node,
    };
    _duplicateTags = {
      for (final tag in tags.keys)
        if (tags[tag] != 1) tag,
    };
    _provenance = provenance;
    _options = options;
    if (provenance == null) {
      ambiguousTags = {
        for (final tag in tags.keys)
          if (tags[tag] != 1) tag,
      };
      return;
    }
    if (provenance is! Map || provenance['version'] != 1 || provenance['routes'] is! Map) {
      ambiguousTags = tags.keys.toSet();
      return;
    }
    final routes = provenance['routes'] as Map;
    final sources = <String, int>{};
    final ids = <String, int>{};
    for (final tag in tags.keys) {
      final row = routes[tag];
      final source = row is Map && row['source_tag'] is String ? row['source_tag'] as String : tag;
      sources.update(source, (count) => count + 1, ifAbsent: () => 1);
      final id = row is Map ? row['source_id'] : null;
      if (id is String && id.isNotEmpty) ids.update(id, (count) => count + 1, ifAbsent: () => 1);
    }
    ambiguousTags = {};
    for (final tag in tags.keys) {
      final row = routes[tag];
      if (tags[tag] != 1) ambiguousTags.add(tag);
      if (!routes.containsKey(tag)) continue;
      if (row is! Map || row['source_tag'] is! String || (row['source_tag'] as String).trim().isEmpty) {
        ambiguousTags.add(tag);
        continue;
      }
      final source = row['source_tag'] as String;
      final id = row['source_id'];
      if (row['ambiguous'] != false ||
          sources[source] != 1 ||
          (id is String && id.isNotEmpty && ids[id] != 1) ||
          (row['runtime_tag'] != null && row['runtime_tag'] != tag) ||
          (row['options_tag'] != null && row['options_tag'] != tag && row['options_tag'] != source)) {
        ambiguousTags.add(tag);
      }
    }
  }

  late final Set<String> ambiguousTags;
  late final Map<String, Map> _nodes;
  late final Set<String> _duplicateTags;
  Object? _provenance;
  Object? _options;
  final _security = <String, String?>{};

  String sourceIdentity(String tag) {
    final provenance = _provenance;
    final routes = provenance is Map && provenance['version'] == 1 ? provenance['routes'] : null;
    final row = routes is Map ? routes[tag] : null;
    final id = row is Map ? row['source_id'] : null;
    final source = row is Map && row['source_tag'] is String ? row['source_tag'] as String : tag;
    return selectionIdentityDigest(id is String && id.isNotEmpty ? {'id': id} : {'tag': source});
  }

  String? securityIdentity(String tag, [Set<String>? visiting]) {
    if (_security.containsKey(tag)) return _security[tag];
    final node = _nodes[tag];
    final active = visiting ?? <String>{};
    if (node == null || _duplicateTags.contains(tag) || !active.add(tag)) return null;
    try {
      final value = Map<String, dynamic>.from(node)..remove('tag');
      final options = _options;
      final extension = options is Map ? options[tag] : null;
      if (value['type'] == 'turncoat' && extension is Map && extension.containsKey('credential_cache')) {
        value['credential_cache'] = extension['credential_cache'];
      }
      final detour = value['detour'];
      if (detour != null) {
        final dependency = detour is String ? securityIdentity(detour, active) : null;
        if (dependency == null) return _security[tag] = null;
        value['detour'] = dependency;
      }
      if (value['type'] == 'selector' || value['type'] == 'urltest') {
        final members = value['outbounds'];
        if (members is! List || members.isEmpty || members.any((item) => item is! String)) return _security[tag] = null;
        final dependencies = [for (final member in members.cast<String>()) securityIdentity(member, active)];
        if (dependencies.any((item) => item == null)) return _security[tag] = null;
        if (value['default'] is String) value['default'] = members.indexOf(value['default']);
        value['outbounds'] = dependencies;
      }
      return _security[tag] = selectionIdentityDigest(value);
    } finally {
      active.remove(tag);
    }
  }
}

Object? _canonical(Object? value) {
  if (value is Map) {
    final keys = value.keys.cast<String>().toList()..sort();
    return {for (final key in keys) key: _canonical(value[key])};
  }
  if (value is List) return value.map(_canonical).toList(growable: false);
  return value;
}
