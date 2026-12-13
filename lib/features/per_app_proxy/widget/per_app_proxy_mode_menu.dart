import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:gap/gap.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:marten/core/localization/translations.dart';
import 'package:marten/features/per_app_proxy/data/android_private_dns.dart';
import 'package:marten/features/per_app_proxy/model/per_app_proxy_mode.dart';

class PerAppProxyModeMenu extends HookConsumerWidget {
  const PerAppProxyModeMenu({super.key, required this.mode, required this.onChanged});

  final PerAppProxyMode mode;
  final Future<void> Function(PerAppProxyMode) onChanged;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = ref.watch(translationsProvider).requireValue;
    final theme = Theme.of(context);
    final changingMode = useState(false);

    return PopupMenuButton<PerAppProxyMode>(
      borderRadius: BorderRadius.circular(8),
      position: PopupMenuPosition.under,
      tooltip: mode.present(t).message,
      initialValue: mode,
      enabled: !changingMode.value,
      onSelected: (selected) async {
        if (selected == mode || changingMode.value) return;
        changingMode.value = true;
        try {
          await onChanged(selected);
          if (selected != PerAppProxyMode.include || !context.mounted) return;
          PrivateDnsMode dnsMode;
          try {
            dnsMode = await ref.read(privateDnsModeReaderProvider)();
          } catch (_) {
            return;
          }
          if (dnsMode != PrivateDnsMode.hostname || !context.mounted) return;
          await showDialog<void>(
            context: context,
            builder: (context) => AlertDialog(
              title: Text(t.pages.settings.routing.perAppProxy.privateDnsWarningTitle),
              content: Text(t.pages.settings.routing.perAppProxy.privateDnsWarningMessage),
              actions: [TextButton(onPressed: () => Navigator.of(context).pop(), child: Text(t.common.ok))],
            ),
          );
        } finally {
          if (context.mounted) changingMode.value = false;
        }
      },
      itemBuilder: (context) => PerAppProxyMode.values
          .map((value) => PopupMenuItem(value: value, child: Text(value.present(t).message)))
          .toList(),
      child: Container(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(8),
          color: theme.colorScheme.surface,
          border: Border.all(color: theme.colorScheme.outlineVariant),
        ),
        child: Row(
          children: [
            const Gap(16),
            Text(mode.toAppProxy()?.present(t).title ?? ''),
            const Gap(4),
            Icon(Icons.arrow_drop_down_rounded, color: theme.colorScheme.onSurfaceVariant),
            const Gap(8),
          ],
        ),
      ),
    );
  }
}
