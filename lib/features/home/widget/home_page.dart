import 'dart:math' as math;

import 'package:dartx/dartx.dart';
import 'package:flutter/material.dart';
import 'package:gap/gap.dart';
import 'package:go_router/go_router.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:marten/core/app_info/app_info_provider.dart';
import 'package:marten/core/localization/translations.dart';
import 'package:marten/core/router/bottom_sheets/bottom_sheets_notifier.dart';
import 'package:marten/features/connection/data/route_selection_identity.dart';
import 'package:marten/features/connection/model/connection_status.dart';
import 'package:marten/features/connection/notifier/connection_notifier.dart';
import 'package:marten/features/home/data/local_outbounds_provider.dart';
import 'package:marten/features/home/widget/connection_button.dart';
import 'package:marten/features/home/widget/subscription_panel.dart';
import 'package:marten/features/profile/notifier/active_profile_notifier.dart';
import 'package:marten/gen/assets.gen.dart';
import 'package:marten/utils/platform_utils.dart';

const _backgroundColor = Color(0xFF0D0C0E);

class HomePage extends HookConsumerWidget {
  const HomePage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final t = ref.watch(translationsProvider).requireValue;
    final isLandscape = MediaQuery.orientationOf(context) == Orientation.landscape;

    ref.listen(connectionNotifierProvider, (previous, next) async {
      if (previous?.valueOrNull is Connected) return;
      if (next.valueOrNull is! Connected) return;
      final activeProfile = ref.read(activeProfileProvider).valueOrNull;
      if (activeProfile == null) return;
      final outbounds = await ref.read(localOutboundsProvider.future);
      final tags = outbounds.map((outbound) => outbound.tag).toList(growable: false);
      final remembered = ref
          .read(selectedProxyByProfileProvider.notifier)
          .rememberedForOutbounds(activeProfile.id, outbounds, origin: routeSelectionOrigin(activeProfile));
      final androidSelection = PlatformUtils.isAndroid
          ? ref
                .read(selectedProxyByProfileProvider.notifier)
                .androidSubscriptionSelectionForOutbounds(
                  activeProfile.id,
                  outbounds,
                  origin: routeSelectionOrigin(activeProfile),
                )
          : null;
      final tag = resolveSelectedOutboundTag(
        tags,
        pending: ref
            .read(pendingProxySelectionProvider.notifier)
            .selectedForOutbounds(
              activeProfile.id,
              outbounds,
              origin: routeSelectionOrigin(activeProfile),
              revision: activeProfile.revision,
            ),
        remembered: remembered,
        androidSubscriptionSelection: androidSelection,
      );
      if (tag == null || tag.isEmpty) return;
      if (androidSelection == null && remembered != tag && !ambiguousSelectionTags(outbounds).contains(tag)) {
        await ref
            .read(selectedProxyByProfileProvider.notifier)
            .selectForOutbounds(activeProfile.id, tag, outbounds, origin: routeSelectionOrigin(activeProfile));
      }
      // ConnectionRepository has already selected this outbound and completed
      // the fresh route probe before Connected is published. Do not reselect
      // and launch a duplicate post-connect probe from the widget tree.
      if (!ambiguousSelectionTags(outbounds).contains(tag)) {
        ref.read(pendingProxySelectionProvider.notifier).selected = null;
      }
    });

    return Scaffold(
      backgroundColor: _backgroundColor,
      appBar: AppBar(
        backgroundColor: _backgroundColor,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        title: Row(
          children: [
            Assets.images.logo.image(height: 24),
            const Gap(8),
            Text.rich(
              TextSpan(
                children: [
                  TextSpan(text: t.common.appTitle),
                  const TextSpan(text: " "),
                  const WidgetSpan(child: AppVersionLabel(), alignment: PlaceholderAlignment.middle),
                ],
              ),
            ),
          ],
        ),
        actions: [
          Semantics(
            key: const ValueKey("profile_add_button"),
            label: t.pages.profiles.add,
            child: IconButton(
              icon: Icon(Icons.add_rounded, color: theme.colorScheme.primary),
              onPressed: () => ref.read(bottomSheetsNotifierProvider.notifier).showAddProfile(),
            ),
          ),
          Semantics(
            key: const ValueKey("settings_button"),
            label: t.pages.settings.title,
            child: IconButton(
              icon: Icon(Icons.settings_rounded, color: theme.colorScheme.primary),
              onPressed: () => context.goNamed('settings'),
            ),
          ),
          const Gap(8),
        ],
      ),
      body: SafeArea(
        top: false,
        child: Center(
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: isLandscape ? 840 : 600),
            child: isLandscape ? const _LandscapeHomeContent() : const _PortraitHomeContent(),
          ),
        ),
      ),
    );
  }
}

class _PortraitHomeContent extends StatelessWidget {
  const _PortraitHomeContent();

  @override
  Widget build(BuildContext context) {
    return const Column(
      children: [
        Expanded(child: _ResponsiveConnectionButton()),
        SubscriptionPanel(),
      ],
    );
  }
}

class _LandscapeHomeContent extends StatelessWidget {
  const _LandscapeHomeContent();

  @override
  Widget build(BuildContext context) {
    return const Padding(
      padding: EdgeInsets.symmetric(horizontal: 12),
      child: Row(
        children: [
          Expanded(flex: 5, child: _ResponsiveConnectionButton()),
          SizedBox(width: 12),
          Expanded(
            flex: 6,
            child: Align(alignment: Alignment.bottomCenter, child: SubscriptionPanel()),
          ),
        ],
      ),
    );
  }
}

class _ResponsiveConnectionButton extends StatelessWidget {
  const _ResponsiveConnectionButton();

  static const _maxSize = 220.0;
  static const _verticalPadding = 8.0;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: _verticalPadding),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final availableSize = math.min(constraints.maxWidth, constraints.maxHeight);
          final buttonSize = math.min(_maxSize, availableSize);
          return Center(child: ConnectionButton(size: buttonSize));
        },
      ),
    );
  }
}

class AppVersionLabel extends HookConsumerWidget {
  const AppVersionLabel({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = ref.watch(translationsProvider).requireValue;
    final theme = Theme.of(context);

    final version = ref.watch(appInfoProvider).requireValue.presentVersion;
    if (version.isBlank) return const SizedBox();

    return Semantics(
      label: t.common.version,
      button: false,
      child: Container(
        decoration: BoxDecoration(color: theme.colorScheme.secondaryContainer, borderRadius: BorderRadius.circular(4)),
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
        child: Text(
          version,
          textDirection: TextDirection.ltr,
          style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSecondaryContainer),
        ),
      ),
    );
  }
}
