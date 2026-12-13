import 'dart:async';
import 'dart:convert';

import 'package:yaml/yaml.dart';

/// Import identity belongs to the enclosing local profile. It is not an
/// authority to change TLS, acquire credentials, or enable private services.
class ImportRouteProvenance {
  const ImportRouteProvenance({
    required this.sourceTag,
    required this.runtimeTag,
    this.sourceId,
    this.ambiguous = false,
    String? optionsTag,
  }) : _optionsTag = optionsTag;

  final String sourceTag;
  final String runtimeTag;
  final String? sourceId;
  final bool ambiguous;
  final String? _optionsTag;
  String get optionsTag => _optionsTag ?? sourceTag;

  Map<String, dynamic> toJson() => {
    'source_tag': sourceTag,
    'runtime_tag': runtimeTag,
    if (optionsTag != sourceTag) 'options_tag': optionsTag,
    if (sourceId != null) 'source_id': sourceId,
    'ambiguous': ambiguous,
  };

  static ImportRouteProvenance? fromConfig(Map config, String runtimeTag) {
    final rawOutbounds = config['outbounds'];
    if (rawOutbounds is! List) return null;
    final tags = [
      for (final item in rawOutbounds)
        if (item is Map && item['tag'] is String) item['tag'] as String,
    ];
    if (runtimeTag.isEmpty || tags.where((tag) => tag == runtimeTag).length != 1) return null;
    final ordinary = ImportRouteProvenance(sourceTag: runtimeTag, runtimeTag: runtimeTag);
    final subscription = config['subscription'];
    final raw = subscription is Map ? subscription['import_provenance'] : null;
    if (raw == null) return ordinary;
    if (raw is! Map || raw['version'] != 1 || raw['routes'] is! Map) {
      return ImportRouteProvenance(sourceTag: runtimeTag, runtimeTag: runtimeTag, ambiguous: true);
    }
    final routes = raw['routes'] as Map;
    if (!routes.containsKey(runtimeTag)) return ordinary;
    final row = routes[runtimeTag];
    if (row is! Map || row['source_tag'] is! String || (row['source_tag'] as String).trim().isEmpty) {
      return ImportRouteProvenance(sourceTag: runtimeTag, runtimeTag: runtimeTag, ambiguous: true);
    }
    final sourceTag = row['source_tag'] as String;
    final sourceId = row['source_id'] is String && (row['source_id'] as String).isNotEmpty
        ? row['source_id'] as String
        : null;
    var sourceMatches = 0;
    var idMatches = 0;
    for (final tag in tags) {
      final candidate = routes[tag];
      final candidateTag = candidate is Map && candidate['source_tag'] is String ? candidate['source_tag'] : tag;
      if (candidateTag == sourceTag) sourceMatches++;
      if (sourceId != null && candidate is Map && candidate['source_id'] == sourceId) idMatches++;
    }
    return ImportRouteProvenance(
      sourceTag: sourceTag,
      runtimeTag: runtimeTag,
      sourceId: sourceId,
      optionsTag: row['options_tag'] is String ? row['options_tag'] as String : null,
      ambiguous:
          row['ambiguous'] != false ||
          (row['runtime_tag'] != null && row['runtime_tag'] != runtimeTag) ||
          (row['options_tag'] != null && row['options_tag'] != runtimeTag && row['options_tag'] != sourceTag) ||
          sourceMatches != 1 ||
          (sourceId != null && idMatches != 1),
    );
  }
}

/// Restores source labels lost by native URI/Clash conversion. A generated
/// native counter is only a matching aid after an explicit source label has
/// been found; it never supplies an identity of its own.
void restoreExternalImportProvenance(Map<String, dynamic> config, String sourceContent) {
  final labels = _externalSourceLabels(sourceContent) ?? const <String>[];
  final sourceCounts = <String, int>{};
  for (final label in labels) {
    sourceCounts.update(label, (count) => count + 1, ifAbsent: () => 1);
  }
  final rawOutbounds = config['outbounds'];
  if (rawOutbounds is! List) return;
  final tags = <String>[];
  for (final outbound in rawOutbounds.whereType<Map>()) {
    if (const {'direct', 'block', 'dns', 'selector', 'urltest', 'custom', 'turncoat'}.contains(outbound['type'])) {
      continue;
    }
    if (outbound['tag'] case final String tag) tags.add(tag);
  }
  final candidates = <String, List<String>>{};
  final matchingRoutes = <String, int>{};
  for (final tag in tags) {
    final matches = _matchingSourceLabels(tag, sourceCounts);
    candidates[tag] = matches;
    for (final label in matches) {
      matchingRoutes.update(label, (count) => count + 1, ifAbsent: () => 1);
    }
  }
  final subscription = config['subscription'] is Map
      ? Map<String, dynamic>.from(config['subscription'] as Map)
      : <String, dynamic>{};
  subscription['import_provenance'] = {
    'version': 1,
    'routes': {
      for (final tag in tags)
        tag: ImportRouteProvenance(
          sourceTag: candidates[tag]!.length == 1 ? candidates[tag]!.single : '',
          runtimeTag: tag,
          ambiguous:
              candidates[tag]!.length != 1 ||
              sourceCounts[candidates[tag]!.single] != 1 ||
              matchingRoutes[candidates[tag]!.single] != 1,
        ).toJson(),
    },
  };
  config['subscription'] = subscription;
}

final _nativeCounterSuffix = RegExp(r' § [0-9]+$');

List<String> _matchingSourceLabels(String runtimeTag, Map<String, int> sourceCounts) {
  final matches = <String>[];
  var candidate = runtimeTag;
  while (candidate.isNotEmpty) {
    if (sourceCounts.containsKey(candidate)) matches.add(candidate);
    final suffix = _nativeCounterSuffix.firstMatch(candidate);
    if (suffix == null) break;
    candidate = candidate.substring(0, suffix.start);
  }
  return matches;
}

List<String>? _externalSourceLabels(String sourceContent) {
  var text = sourceContent.trim();
  if (text.startsWith('\uFEFF')) text = text.substring(1).trim();
  if (!text.contains('://') && RegExp(r'^[A-Za-z0-9+/_=\s-]+$').hasMatch(text)) {
    try {
      text = utf8.decode(base64.decode(base64.normalize(text.replaceAll(RegExp(r'\s'), '')))).trim();
    } on FormatException {
      return null;
    }
  }
  final lines = const LineSplitter().convert(text).map((line) => line.trim()).where((line) => line.isNotEmpty);
  final links = lines.where((line) => !line.startsWith('#')).toList(growable: false);
  if (links.isNotEmpty && links.every((line) => RegExp('^[A-Za-z][A-Za-z0-9+.-]*://').hasMatch(line))) {
    return links.map(_shareLinkLabel).toList(growable: false);
  }
  try {
    // YAML warnings include raw source spans. Keep subscription credentials out
    // of stdout without changing the package's global warning callback.
    final yaml = runZoned<Object?>(
      () => loadYaml(text),
      zoneSpecification: ZoneSpecification(print: (self, parent, zone, line) {}),
    );
    if (yaml is! Map || yaml['proxies'] is! List) return null;
    return [
      for (final proxy in yaml['proxies'] as List)
        proxy is Map && proxy['name'] is String ? proxy['name'] as String : '',
    ];
  } catch (_) {
    return null;
  }
}

String _shareLinkLabel(String link) {
  try {
    final schemeEnd = link.indexOf('://');
    if (link.substring(0, schemeEnd).toLowerCase() == 'vmess') {
      final payload = link.substring(schemeEnd + 3).split('#').first;
      final decoded = jsonDecode(utf8.decode(base64.decode(base64.normalize(payload))));
      return decoded is Map && decoded['ps'] is String ? decoded['ps'] as String : '';
    }
    final fragment = link.indexOf('#');
    return fragment < 0 ? '' : Uri.decodeComponent(link.substring(fragment + 1));
  } catch (_) {
    return '';
  }
}
