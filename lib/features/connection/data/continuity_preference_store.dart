import 'dart:convert';
import 'dart:io';

import 'package:marten/features/connection/data/continuity_config.dart';
import 'package:marten/features/profile/data/profile_mutation_coordinator.dart';
import 'package:marten/features/profile/data/profile_path_resolver.dart';
import 'package:uuid/uuid.dart';

/// A revision prevents an old preparation surviving an OFF → ON transition.
final class ContinuityPreference {
  const ContinuityPreference({this.enabled = false, this.revision = 'initial'});

  final bool enabled;
  final String revision;

  bool matches(ContinuityPreference other) => enabled == other.enabled && revision == other.revision;
}

/// Shared by foreground and headless engines. The same writer lease also
/// protects selected-plan admission and publication of native resume snapshots.
final class ContinuityPreferenceStore {
  ContinuityPreferenceStore(this.paths);
  final ProfilePathResolver paths;

  File get _file => File('${paths.directory.path}/.continuity-preference.json');

  Future<ContinuityPreference> read() async {
    final current = await _readStored();
    if (!current.enabled) return current;

    // Continuity is currently disabled for users. Convert the previous
    // default-on preference before any foreground or headless plan is prepared.
    // Keep the existing revision so concurrent first reads produce the same
    // migrated value. The enabled bit still invalidates every old ON plan.
    final disabled = ContinuityPreference(enabled: false, revision: current.revision);
    try {
      await _write(disabled);
    } catch (_) {
      throw const ContinuityUnavailableException(ContinuityRefusal.binding);
    }
    return disabled;
  }

  Future<ContinuityPreference> _readStored() async {
    if (!await _file.exists()) return const ContinuityPreference();
    try {
      final value = jsonDecode(await _file.readAsString());
      if (value is! Map ||
          value['version'] != 1 ||
          value['enabled'] is! bool ||
          value['revision'] is! String ||
          !RegExp(r'^[0-9a-f-]{36}$').hasMatch(value['revision'] as String)) {
        throw const FormatException();
      }
      return ContinuityPreference(enabled: value['enabled'] as bool, revision: value['revision'] as String);
    } catch (_) {
      throw const ContinuityUnavailableException(ContinuityRefusal.binding);
    }
  }

  /// The caller has already stopped/cancelled the live generation. Clear its
  /// native snapshot before committing the preference; failure keeps the old
  /// preference and never authorizes a new ordinary plan.
  Future<ContinuityPreference> update(bool enabled, {required Future<void> Function() beforeCommit}) =>
      ProfileMutationCoordinator(paths.directory).run(() async {
        final current = await _readStored();
        if (current.enabled == enabled) return current;
        await beforeCommit();
        final next = ContinuityPreference(enabled: enabled, revision: const Uuid().v4());
        await _write(next);
        return next;
      });

  Future<void> _write(ContinuityPreference preference) async {
    final staged = File('${_file.path}.${const Uuid().v4()}.tmp');
    try {
      await staged.writeAsString(
        jsonEncode({'version': 1, 'enabled': preference.enabled, 'revision': preference.revision}),
        flush: true,
      );
      await staged.rename(_file.path);
    } finally {
      if (await staged.exists()) await staged.delete();
    }
  }
}
