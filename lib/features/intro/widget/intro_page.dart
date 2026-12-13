import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:gap/gap.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:marten/core/analytics/analytics_controller.dart';
import 'package:marten/core/localization/translations.dart';
import 'package:marten/core/model/constants.dart';
import 'package:marten/core/preferences/general_preferences.dart';
import 'package:marten/core/preferences/preferences_provider.dart';
import 'package:marten/core/preferences/privacy_consent.dart';
import 'package:marten/features/common/general_pref_tiles.dart';
import 'package:marten/gen/assets.gen.dart';
import 'package:marten/utils/utils.dart';

class IntroPage extends HookConsumerWidget {
  const IntroPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = ref.watch(translationsProvider).requireValue;
    final theme = Theme.of(context);
    final hideFirebase = theme.platform == TargetPlatform.iOS && !iosFirebaseEnabled;
    final showPush =
        !hideFirebase && (theme.platform == TargetPlatform.android || theme.platform == TargetPlatform.iOS);
    final showDiagnostics = showPush || theme.platform == TargetPlatform.macOS;
    final acknowledged = useState(false);
    final diagnostics = useState(false);
    final push = useState(false);
    final isStarting = useState(false);
    final saveFailed = useState(false);

    Future<void> start() async {
      if (isStarting.value || !acknowledged.value) return;
      isStarting.value = true;
      saveFailed.value = false;
      try {
        final prefs = ref.read(sharedPreferencesProvider).requireValue;
        await ref.read(Preferences.introCompleted.notifier).update(false);
        if (prefs.getBool('intro_completed') == true) throw StateError('privacy_save');
        // Save choices while the disclosure gate is still closed. A failed
        // write leaves onboarding visible and optional networking disabled.
        if (isFirebaseDisabledOnIOS) {
          if (!await prefs.setBool(enableAnalyticsPrefKey, false)) throw StateError('privacy_save');
        } else {
          await ref.read(analyticsControllerProvider.notifier).disableAnalytics();
        }
        await ref.read(Preferences.subscriptionPushConsent.notifier).update(push.value);
        if (prefs.getBool(subscriptionPushConsentPrefKey) != push.value) throw StateError('privacy_save');
        await ref.read(Preferences.privacyDisclosure.notifier).update(privacyDisclosureVersion);
        if (!hasAcceptedPrivacyDisclosure(prefs)) throw StateError('privacy_save');
        if (diagnostics.value) {
          await ref.read(analyticsControllerProvider.notifier).enableAnalytics();
          if (!hasCrashReportingConsent(prefs)) throw StateError('privacy_save');
        }
        await ref.read(Preferences.introCompleted.notifier).update(true);
        if (prefs.getBool('intro_completed') != true) throw StateError('privacy_save');
      } catch (_) {
        // Keep the gate closed even when only part of the choices was saved.
        await ref.read(Preferences.privacyDisclosure.notifier).update(0);
        if (context.mounted) saveFailed.value = true;
      } finally {
        if (context.mounted) isStarting.value = false;
      }
    }

    Widget disclosure(IconData icon, String title, String body) => Padding(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 0),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, color: theme.colorScheme.primary, size: 22),
          const Gap(12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: theme.textTheme.titleSmall),
                const Gap(4),
                Text(body, style: theme.textTheme.bodyMedium),
              ],
            ),
          ),
        ],
      ),
    );

    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 580),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Center(child: Assets.images.logo.image(width: 80, height: 80)),
                  const Gap(12),
                  Text(t.intro.welcome, textAlign: TextAlign.center, style: theme.textTheme.headlineSmall),
                  const Gap(8),
                  Text(t.intro.privacySubtitle, textAlign: TextAlign.center, style: theme.textTheme.bodyMedium),
                  const Gap(16),
                  const LocalePrefTile(),
                  const Gap(8),
                  Card(
                    margin: EdgeInsets.zero,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        disclosure(Icons.shield_outlined, t.intro.trafficTitle, t.intro.trafficDisclosure),
                        disclosure(Icons.download_outlined, t.intro.profilesTitle, t.intro.profilesDisclosure),
                        const Gap(20),
                      ],
                    ),
                  ),
                  const Gap(16),
                  if (showDiagnostics)
                    SwitchListTile.adaptive(
                      key: const Key('intro-diagnostics'),
                      contentPadding: const EdgeInsets.symmetric(horizontal: 12),
                      title: Text(t.pages.settings.general.enableAnalytics),
                      subtitle: Text(t.intro.diagnosticsDisclosure),
                      value: diagnostics.value,
                      onChanged: isStarting.value ? null : (value) => diagnostics.value = value,
                    ),
                  if (showPush)
                    SwitchListTile.adaptive(
                      key: const Key('intro-push'),
                      contentPadding: const EdgeInsets.symmetric(horizontal: 12),
                      title: Text(t.intro.pushTitle),
                      subtitle: Text(t.intro.pushDisclosure),
                      value: push.value,
                      onChanged: isStarting.value ? null : (value) => push.value = value,
                    ),
                  if (!hideFirebase)
                    Padding(
                      padding: const EdgeInsets.all(12),
                      child: Text(t.intro.optionalNote, style: theme.textTheme.bodySmall),
                    ),
                  TextButton.icon(
                    onPressed: () => UriUtils.tryLaunch(Uri.parse(Constants.privacyPolicyUrl)),
                    icon: const Icon(Icons.privacy_tip_outlined),
                    label: Text(t.pages.about.privacyPolicy),
                  ),
                  CheckboxListTile(
                    key: const Key('intro-acknowledgement'),
                    contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                    controlAffinity: ListTileControlAffinity.leading,
                    title: Text(t.intro.acknowledgement, style: theme.textTheme.bodyMedium),
                    value: acknowledged.value,
                    onChanged: isStarting.value ? null : (value) => acknowledged.value = value ?? false,
                  ),
                  if (saveFailed.value)
                    Padding(
                      padding: const EdgeInsets.all(12),
                      child: Text(t.intro.saveFailed, style: TextStyle(color: theme.colorScheme.error)),
                    ),
                  const Gap(12),
                  FilledButton.icon(
                    key: const Key('intro-start'),
                    style: FilledButton.styleFrom(padding: const EdgeInsets.all(16)),
                    onPressed: acknowledged.value && !isStarting.value ? start : null,
                    icon: isStarting.value
                        ? const SizedBox.square(dimension: 20, child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.arrow_forward_rounded),
                    label: Text(t.common.start),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
