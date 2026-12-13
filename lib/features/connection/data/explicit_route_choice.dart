import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:marten/core/localization/translations.dart';
import 'package:marten/core/router/dialog/dialog_notifier.dart';
import 'package:marten/features/connection/data/continuity_config.dart';
import 'package:marten/features/connection/data/continuity_preference_store.dart';
import 'package:marten/features/connection/data/protected_route_intent_store.dart';
import 'package:marten/features/connection/data/selected_connection_plan.dart';
import 'package:marten/features/connection/model/connection_failure.dart';
import 'package:marten/features/connection/model/connection_status.dart';
import 'package:marten/features/connection/notifier/connection_notifier.dart';
import 'package:marten/features/profile/data/profile_data_providers.dart';
import 'package:marten/features/profile/notifier/active_profile_notifier.dart';

/// Called only by a server-row gesture, never by refresh/default selection.
final explicitRouteChoiceProvider = Provider<Future<bool> Function(String profileId, String tag)>((ref) {
  var revision = 0;
  ref.onDispose(() => revision++);
  return (profileId, tag) async {
    final ownRevision = ++revision;
    final selectedProfile = ref.read(activeProfileProvider).valueOrNull;
    final origin = selectedProfile == null ? null : connectionPlanOrigin(selectedProfile);
    bool isCurrent() {
      if (ownRevision != revision) return false;
      final active = ref.read(activeProfileProvider).valueOrNull;
      final connection = ref.read(connectionNotifierProvider);
      return active?.id == profileId &&
          active != null &&
          connectionPlanOrigin(active) == origin &&
          (connection.valueOrNull is Disconnected || connection.hasError);
    }

    final dialogs = ref.read(dialogNotifierProvider.notifier);
    final translations = await ref.read(translationsProvider.future);
    try {
      if (!isCurrent()) return false;
      final repository = await ref.read(profileRepositoryProvider.future);
      final profile = ref.read(activeProfileProvider).requireValue;
      if (profile == null || profile.id != profileId) return false;
      Future<SelectedConnectionPlan> readPlan() async {
        final raw = await repository.getRawConfig(profileId).getOrElse((failure) => throw failure).run();
        return SelectedConnectionPlan.resolveCanonical(
          profileId: profileId,
          generation: ownRevision,
          coreConfig: raw,
          metadataContent: raw,
          selectedTag: tag,
          origin: connectionPlanOrigin(profile),
          continuityPreference: await ContinuityPreferenceStore(ref.read(profilePathResolverProvider)).read(),
        );
      }

      final plan = await readPlan();
      if (!isCurrent()) return false;
      final intent = ProtectedRouteIntentStore(ref.read(profilePathResolverProvider));
      try {
        await intent.validateAndAccept(plan, isCurrent: isCurrent);
      } on ContinuityUnavailableException catch (error) {
        if (!plan.isProtected && error.reason == ContinuityRefusal.removed) {
          if (!await dialogs.showConfirmation(
            title: translations.errors.connection.ordinaryRouteChoiceTitle,
            message: translations.errors.connection.ordinaryRouteChoiceMsg,
          )) {
            return false;
          }
        } else if (!plan.isProtected || error.reason != ContinuityRefusal.identityChanged) {
          rethrow;
        }
      }
      if (!isCurrent()) return false;
      // A refresh while the confirmation was visible cannot authorize a route
      // different from the one the user just reviewed.
      final current = await readPlan();
      if (!isCurrent() ||
          current.preparedConfig != plan.preparedConfig ||
          current.routeIdentity != plan.routeIdentity) {
        return false;
      }
      await intent.acceptExplicitChoice(plan, isCurrent: isCurrent);
      return isCurrent();
    } catch (_) {
      if (isCurrent()) {
        await dialogs.showCustomAlertFromErr(
          const ConnectionFailure.invalidConfig(protectedRouteUnavailableFailureMessage).present(translations),
        );
      }
      return false;
    }
  };
});
