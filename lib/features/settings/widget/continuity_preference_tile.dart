import 'package:flutter/material.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:marten/core/localization/translations.dart';
import 'package:marten/core/router/dialog/dialog_notifier.dart';
import 'package:marten/features/connection/data/continuity_preference_store.dart';
import 'package:marten/features/connection/notifier/connection_notifier.dart';
import 'package:marten/features/profile/data/profile_data_providers.dart';

final continuityPreferenceProvider = AsyncNotifierProvider<ContinuityPreferenceController, ContinuityPreference>(
  ContinuityPreferenceController.new,
);

class ContinuityPreferenceController extends AsyncNotifier<ContinuityPreference> {
  @override
  Future<ContinuityPreference> build() => ContinuityPreferenceStore(ref.watch(profilePathResolverProvider)).read();

  Future<void> setEnabled(bool enabled) async {
    if (state.isLoading || state.valueOrNull?.enabled == enabled) return;
    state = const AsyncLoading<ContinuityPreference>().copyWithPrevious(state);
    try {
      final preference = await ref.read(connectionNotifierProvider.notifier).changeContinuityPreference(enabled);
      state = AsyncData(preference);
    } catch (_) {
      state = await AsyncValue.guard(() => ContinuityPreferenceStore(ref.read(profilePathResolverProvider)).read());
      rethrow;
    }
  }
}

class ContinuityPreferenceTile extends ConsumerWidget {
  const ContinuityPreferenceTile({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = ref.watch(translationsProvider).requireValue;
    final preference = ref.watch(continuityPreferenceProvider);
    return SwitchListTile.adaptive(
      title: Text(t.pages.settings.general.continuity),
      subtitle: Text(
        preference.hasError ? t.pages.settings.general.continuityChangeFailed : t.pages.settings.general.continuityMsg,
      ),
      secondary: const Icon(Icons.swap_calls_rounded),
      value: preference.valueOrNull?.enabled ?? false,
      onChanged: preference.isLoading || !preference.hasValue
          ? null
          : (enabled) async {
              try {
                await ref.read(continuityPreferenceProvider.notifier).setEnabled(enabled);
              } catch (_) {
                if (!context.mounted) return;
                await ref
                    .read(dialogNotifierProvider.notifier)
                    .showOk(t.pages.settings.general.continuity, t.pages.settings.general.continuityChangeFailed);
              }
            },
    );
  }
}
