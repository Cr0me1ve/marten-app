import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:marten/features/connection/data/continuity_config.dart';
import 'package:marten/features/connection/data/continuity_preference_store.dart';
import 'package:marten/features/home/data/local_outbounds_provider.dart';
import 'package:marten/features/profile/data/profile_parser.dart';
import 'package:marten/features/profile/model/profile_entity.dart';

/// The exact selected route for one lifecycle generation. No mutable map or
/// capability from a subsequent refresh is retained by the native operation.
final class SelectedConnectionPlan {
  const SelectedConnectionPlan._({
    required this.profileId,
    required this.generation,
    required this.selectedTag,
    required this.routeIdentity,
    required this.securityIdentity,
    required this.preparedConfig,
    required this.isProtected,
    required this.continuityPreference,
  });

  final String profileId;
  final int generation;
  final String selectedTag;
  final String routeIdentity;
  final String securityIdentity;
  final String preparedConfig;
  final bool isProtected;
  final ContinuityPreference continuityPreference;

  static Future<SelectedConnectionPlan> resolveCanonical({
    required String profileId,
    required int generation,
    required String coreConfig,
    required String metadataContent,
    required String selectedTag,
    String? origin,
    ContinuityPreference continuityPreference = const ContinuityPreference(),
  }) {
    final source = ProfileParser.routeProvenanceFromContent(metadataContent, selectedTag);
    return resolve(
      profileId: profileId,
      generation: generation,
      coreConfig: coreConfig,
      metadataContent: metadataContent,
      selectedTag: selectedTag,
      origin: origin,
      continuityPreference: continuityPreference,
      sourceTag: source?.sourceTag,
      optionsTag: source?.optionsTag,
      sourceId: source?.sourceId,
      ambiguous: source == null || source.ambiguous,
    );
  }

  static Future<SelectedConnectionPlan> resolve({
    required String profileId,
    required int generation,
    required String coreConfig,
    required String metadataContent,
    required String selectedTag,
    String? origin,
    String? sourceTag,
    String? optionsTag,
    String? sourceId,
    bool ambiguous = false,
    DateTime? now,
    ContinuityPreference continuityPreference = const ContinuityPreference(),
  }) async {
    try {
      if (profileId.isEmpty || selectedTag.isEmpty) {
        throw const ContinuityUnavailableException(ContinuityRefusal.binding);
      }
      final ordinary = prepareConfigForSelectedOutbound(
        ProfileParser.stripMartenSubscriptionMetadata(coreConfig),
        selectedTag,
      );
      final decoded = jsonDecode(ordinary);
      if (decoded is! Map<String, dynamic> || decoded['outbounds'] is! List) {
        throw const ContinuityUnavailableException(ContinuityRefusal.binding);
      }
      final outbounds = (decoded['outbounds'] as List).whereType<Map>().toList();
      if (outbounds.where((outbound) => outbound['tag'] == selectedTag).length != 1) {
        throw const ContinuityUnavailableException(ContinuityRefusal.ambiguous);
      }
      if (outbounds.any((outbound) => outbound['continuity'] != null)) {
        // Inline native options are an internal materialization, not authority
        // from an imported profile to bypass capability/intent validation.
        throw const ContinuityUnavailableException(ContinuityRefusal.binding);
      }
      // The prepared graph includes the selected carrier's mandatory detours.
      // Hash actual canonical security settings, never publisher identity claims,
      // labels, list indexes, or secrets used directly as a persistence key.
      final carrierIdentity = _securityRoute(outbounds, selectedTag, <String>{});
      final routeIdentity = await _digest([
        profileId,
        origin,
        if (sourceId != null) {'source_id': sourceId} else {'source_tag': sourceTag ?? selectedTag},
      ]);
      final protected =
          continuityPreference.enabled &&
          materializeContinuityOverlay(
            decoded,
            selectedTag,
            metadataContent,
            sourceTag: sourceTag,
            optionsTag: optionsTag,
            ambiguous: ambiguous,
            now: now,
          );
      if (protected) {
        final selected = (decoded['outbounds'] as List).whereType<Map>().singleWhere(
          (item) => item['tag'] == selectedTag,
        );
        (selected['continuity'] as Map)['local_profile_binding'] = routeIdentity;
      }
      Object? protectionIdentity;
      if (protected) {
        final selected = (decoded['outbounds'] as List).whereType<Map>().singleWhere(
          (item) => item['tag'] == selectedTag,
        );
        final capability = Map<String, dynamic>.from(selected['continuity'] as Map)
          ..remove('authorization_expires_at')
          ..remove('local_profile_binding');
        protectionIdentity = {
          'capability': capability,
          for (final key in const ['private_key', 'peer_public_key', 'local_address', 'mtu']) key: selected[key],
        };
      }
      final securityIdentity = await _digest(
        _canonical({'carrier': carrierIdentity, 'protection': protectionIdentity}),
      );
      return SelectedConnectionPlan._(
        profileId: profileId,
        generation: generation,
        selectedTag: selectedTag,
        routeIdentity: routeIdentity,
        securityIdentity: securityIdentity,
        preparedConfig: protected ? '${const JsonEncoder.withIndent('  ').convert(decoded)}\n' : ordinary,
        isProtected: protected,
        continuityPreference: continuityPreference,
      );
    } on ContinuityUnavailableException {
      rethrow;
    } catch (_) {
      throw const ContinuityUnavailableException(ContinuityRefusal.malformed);
    }
  }
}

String? connectionPlanOrigin(ProfileEntity profile) {
  if (profile is! RemoteProfileEntity) return null;
  final uri = Uri.tryParse(profile.url);
  if (uri == null || (uri.scheme != 'https' && uri.scheme != 'http') || uri.host.isEmpty) return null;
  return uri.origin;
}

Object _securityRoute(List<Map> outbounds, String tag, Set<String> visiting) {
  final matches = outbounds.where((outbound) => outbound['tag'] == tag).toList();
  if (matches.length != 1 || !visiting.add(tag)) {
    throw const ContinuityUnavailableException(ContinuityRefusal.binding);
  }
  try {
    final node = Map<String, dynamic>.from(matches.single)..remove('tag');
    final detour = node['detour'];
    if (detour != null) {
      if (detour is! String || detour.isEmpty) {
        throw const ContinuityUnavailableException(ContinuityRefusal.binding);
      }
      node['detour'] = _securityRoute(outbounds, detour, visiting);
    }
    if (node['type'] == 'selector' || node['type'] == 'urltest') {
      final members = node['outbounds'];
      if (members is! List || members.isEmpty || members.any((member) => member is! String)) {
        throw const ContinuityUnavailableException(ContinuityRefusal.binding);
      }
      final defaultTag = node['default'];
      node['outbounds'] = [for (final member in members.cast<String>()) _securityRoute(outbounds, member, visiting)];
      if (defaultTag is String) node['default'] = members.indexOf(defaultTag);
    }
    return node;
  } finally {
    visiting.remove(tag);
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

Future<String> _digest(Object? value) async {
  final digest = await Sha256().hash(utf8.encode(jsonEncode(value)));
  return digest.bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
}
