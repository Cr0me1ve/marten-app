import 'package:flutter/material.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:marten/core/analytics/analytics_controller.dart';
import 'package:marten/core/localization/locale_extensions.dart';
import 'package:marten/core/localization/locale_preferences.dart';
import 'package:marten/core/localization/translations.dart';
import 'package:marten/core/preferences/general_preferences.dart';
import 'package:marten/core/preferences/privacy_consent.dart';
import 'package:marten/core/router/dialog/dialog_notifier.dart';
import 'package:marten/core/theme/app_theme_mode.dart';
import 'package:marten/core/theme/theme_preferences.dart';
import 'package:marten/features/profile/notifier/subscription_push_refresh.dart';
import 'package:marten/utils/platform_utils.dart';

class LocalePrefTile extends ConsumerWidget {
  const LocalePrefTile({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = ref.watch(translationsProvider).requireValue;

    final locale = ref.watch(localePreferencesProvider);
    return ListTile(
      title: Text(t.pages.settings.general.locale),
      subtitle: Text(locale.localeName),
      leading: const Icon(Icons.translate_rounded),
      onTap: () async {
        final selectedLocale = await ref
            .read(dialogNotifierProvider.notifier)
            .showSettingPicker<AppLocale>(
              title: t.pages.settings.general.locale,
              selected: locale,
              onReset: () => ref.read(localePreferencesProvider.notifier).changeLocale(AppLocale.en),
              options: AppLocale.values,
              getTitle: (e) => e.localeName,
            );
        if (selectedLocale != null) {
          await ref.read(localePreferencesProvider.notifier).changeLocale(selectedLocale);
        }
      },
    );
  }
}

class EnableAnalyticsPrefTile extends ConsumerWidget {
  const EnableAnalyticsPrefTile({super.key, this.onChanged});

  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (isFirebaseDisabledOnIOS || !(PlatformUtils.isAndroid || PlatformUtils.isIOS || PlatformUtils.isMacOS)) {
      return const SizedBox.shrink();
    }

    final t = ref.watch(translationsProvider).requireValue;

    final analytics = ref.watch(analyticsControllerProvider);

    Widget tile({required bool enabled, required ValueChanged<bool>? change, Widget? secondary}) =>
        SwitchListTile.adaptive(
          title: Text(t.pages.settings.general.enableAnalytics),
          subtitle: Text(t.pages.settings.general.enableAnalyticsMsg, style: Theme.of(context).textTheme.bodySmall),
          secondary:
              secondary ??
              IconButton(
                tooltip: t.pages.settings.general.privacyDetails,
                icon: const Icon(Icons.info_outline_rounded),
                onPressed: () => ref
                    .read(dialogNotifierProvider.notifier)
                    .showOk(t.pages.settings.general.enableAnalytics, t.intro.diagnosticsDisclosure),
              ),
          value: enabled,
          onChanged: change,
        );

    return analytics.when(
      data: (enabled) => tile(
        enabled: enabled,
        change: (value) async {
          if (onChanged != null) {
            onChanged!(value);
            return;
          }
          if (value) {
            await ref.read(analyticsControllerProvider.notifier).enableAnalytics();
          } else {
            await ref.read(analyticsControllerProvider.notifier).disableAnalytics();
          }
        },
      ),
      loading: () => tile(
        enabled: false,
        change: null,
        secondary: const SizedBox.square(
          dimension: 24,
          child: Padding(padding: EdgeInsets.all(3), child: CircularProgressIndicator(strokeWidth: 2)),
        ),
      ),
      error: (_, _) => tile(enabled: false, change: null, secondary: const Icon(Icons.error_outline_rounded)),
    );
  }
}

class SubscriptionPushConsentPrefTile extends ConsumerWidget {
  const SubscriptionPushConsentPrefTile({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (isFirebaseDisabledOnIOS) return const SizedBox.shrink();
    final t = ref.watch(translationsProvider).requireValue;
    return SwitchListTile.adaptive(
      title: Text(t.intro.pushTitle),
      subtitle: Text(t.pages.settings.general.pushSummary, style: Theme.of(context).textTheme.bodySmall),
      secondary: IconButton(
        tooltip: t.pages.settings.general.privacyDetails,
        icon: const Icon(Icons.info_outline_rounded),
        onPressed: () => ref.read(dialogNotifierProvider.notifier).showOk(t.intro.pushTitle, t.intro.pushDisclosure),
      ),
      value: ref.watch(Preferences.subscriptionPushConsent),
      onChanged: (value) async {
        // Construct the listener before saving so an opt-out immediately
        // cancels registration and stops handling already delivered signals.
        ref.read(subscriptionPushRefreshServiceProvider);
        await ref.read(Preferences.subscriptionPushConsent.notifier).update(value);
      },
    );
  }
}

class ThemeModePrefTile extends ConsumerWidget {
  const ThemeModePrefTile({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = ref.watch(translationsProvider).requireValue;

    final themeMode = ref.watch(themePreferencesProvider);

    return ListTile(
      title: Text(t.pages.settings.general.themeMode),
      subtitle: Text(themeMode.present(t)),
      leading: Icon(switch (ref.watch(themePreferencesProvider)) {
        AppThemeMode.system => Icons.auto_awesome_rounded,
        AppThemeMode.light => Icons.light_mode_rounded,
        AppThemeMode.dark => Icons.dark_mode_rounded,
        AppThemeMode.black => Icons.contrast_rounded,
      }),
      onTap: () async {
        final selectedThemeMode = await ref
            .read(dialogNotifierProvider.notifier)
            .showSettingPicker<AppThemeMode>(
              title: t.pages.settings.general.themeMode,
              selected: themeMode,
              onReset: () => ref.read(themePreferencesProvider.notifier).changeThemeMode(AppThemeMode.system),
              options: AppThemeMode.values,
              getTitle: (e) => e.present(t),
            );
        if (selectedThemeMode != null) {
          await ref.read(themePreferencesProvider.notifier).changeThemeMode(selectedThemeMode);
        }
      },
    );
  }
}

class ClosingPrefTile extends ConsumerWidget {
  const ClosingPrefTile({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = ref.watch(translationsProvider).requireValue;

    final action = ref.watch(Preferences.actionAtClose);

    return ListTile(
      title: Text(t.pages.settings.general.actionAtClosing),
      subtitle: Text(action.present(t)),
      leading: const Icon(Icons.logout_rounded),
      onTap: () async {
        final selectedAction = await ref.read(dialogNotifierProvider.notifier).showActionAtClosing(selected: action);
        if (selectedAction != null) {
          await ref.read(Preferences.actionAtClose.notifier).update(selectedAction);
        }
      },
    );
  }
}
