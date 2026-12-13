import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:marten/features/connection/data/continuity_config.dart';
import 'package:marten/features/connection/data/continuity_preference_store.dart';
import 'package:marten/features/connection/data/selected_connection_plan.dart';
import 'package:marten/features/profile/data/profile_mutation_coordinator.dart';
import 'package:marten/features/profile/data/profile_path_resolver.dart';
import 'package:uuid/uuid.dart';

/// A refresh/restore cannot turn an accepted protected choice into an ordinary
/// route. Only a new, explicit user choice can change that intent. Persistence
/// contains hashes only and shares the cross-isolate profile writer lease.
final class ProtectedRouteIntentStore {
  ProtectedRouteIntentStore(this.paths);
  final ProfilePathResolver paths;

  Future<void> validateAndAccept(SelectedConnectionPlan plan, {bool Function()? isCurrent}) async {
    await usePlan(plan, isCurrent: isCurrent, operation: () async {});
  }

  /// The caller's final snapshot publication shares the storage writer lease
  /// with identity validation; foreground and headless engines cannot cross it.
  Future<bool> usePlan(
    SelectedConnectionPlan plan, {
    bool Function()? isCurrent,
    Future<bool> Function()? admit,
    required Future<void> Function() operation,
  }) async {
    final file = await _file(plan.profileId);
    return ProfileMutationCoordinator(paths.directory).run(() async {
      if (isCurrent?.call() == false || (admit != null && !await admit())) return false;
      final preference = await ContinuityPreferenceStore(paths).read();
      if (!preference.matches(plan.continuityPreference) || (!preference.enabled && plan.isProtected)) {
        throw const ContinuityUnavailableException(ContinuityRefusal.binding);
      }
      final required = preference.enabled ? await _read(file) : null;
      if (required != null) {
        if (!plan.isProtected) {
          throw const ContinuityUnavailableException(ContinuityRefusal.removed);
        }
        if (required['route'] != plan.routeIdentity || required['security'] != plan.securityIdentity) {
          throw const ContinuityUnavailableException(ContinuityRefusal.identityChanged);
        }
      } else if (plan.isProtected && isCurrent?.call() != false) {
        await _write(file, plan, isCurrent: isCurrent);
      }
      if (isCurrent?.call() == false) return false;
      await operation();
      return true;
    });
  }

  Future<void> acceptExplicitChoice(SelectedConnectionPlan plan, {bool Function()? isCurrent}) async {
    final file = await _file(plan.profileId);
    await ProfileMutationCoordinator(paths.directory).run(() async {
      final preference = await ContinuityPreferenceStore(paths).read();
      if (!preference.matches(plan.continuityPreference)) {
        throw const ContinuityUnavailableException(ContinuityRefusal.binding);
      }
      // Opting out is global, explicit authority for ordinary mode. Preserve
      // the prior protected binding so enabling again cannot hide revocation.
      if (!preference.enabled) return;
      // Even an explicit gesture cannot hide corrupted security state.
      await _read(file);
      if (isCurrent?.call() != false) await _write(file, plan, isCurrent: isCurrent);
    });
  }

  Future<File> _file(String profileId) async {
    final hash = await Sha256().hash(utf8.encode(profileId));
    final key = hash.bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
    return File('${paths.directory.path}/.protected-route-$key.json');
  }

  Future<Map<String, dynamic>?> _read(File file) async {
    if (!await file.exists()) return null;
    try {
      final value = jsonDecode(await file.readAsString());
      if (value is! Map || value['version'] != 1 || value['required'] is! bool) throw const FormatException();
      if (value['required'] == false) return null;
      if (value['route'] is! String ||
          value['security'] is! String ||
          !RegExp(r'^[0-9a-f]{64}$').hasMatch(value['route'] as String) ||
          !RegExp(r'^[0-9a-f]{64}$').hasMatch(value['security'] as String)) {
        throw const FormatException();
      }
      return Map<String, dynamic>.from(value);
    } catch (_) {
      throw const ContinuityUnavailableException(ContinuityRefusal.binding);
    }
  }

  Future<void> _write(File file, SelectedConnectionPlan plan, {bool Function()? isCurrent}) async {
    final staged = File('${file.path}.${const Uuid().v4()}.tmp');
    try {
      await staged.writeAsString(
        jsonEncode({
          'version': 1,
          'required': plan.isProtected,
          if (plan.isProtected) 'route': plan.routeIdentity,
          if (plan.isProtected) 'security': plan.securityIdentity,
        }),
        flush: true,
      );
      if (isCurrent?.call() != false) await staged.rename(file.path);
    } finally {
      if (await staged.exists()) await staged.delete();
    }
  }
}
