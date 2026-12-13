import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:marten/core/localization/translations.dart';
import 'package:marten/features/profile/model/profile_entity.dart';
import 'package:marten/features/profile/overview/profiles_notifier.dart';
import 'package:marten/features/routing/model/destination_bypass.dart';
import 'package:marten/features/settings/data/config_option_repository.dart';

class DestinationBypassPage extends HookConsumerWidget {
  const DestinationBypassPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = ref.watch(translationsProvider).requireValue;
    final labels = t.pages.settings.routing.destinationBypass;
    final selectedId = useState<String?>(null);
    final domains = ref.watch(ConfigOptions.bypassDomains);
    final ips = ref.watch(ConfigOptions.bypassIpCidrs);
    final profiles = ref.watch(profilesNotifierProvider);

    Future<void> edit({required bool isDomain}) async {
      final result = await showDialog<List<String>>(
        context: context,
        builder: (context) => _DestinationEditor(isDomain: isDomain, entries: isDomain ? domains : ips),
      );
      if (result == null) return;
      await ref.read((isDomain ? ConfigOptions.bypassDomains : ConfigOptions.bypassIpCidrs).notifier).update(result);
    }

    final availableProfiles = profiles.asData?.value ?? const <ProfileEntity>[];
    final selected = availableProfiles.isEmpty
        ? null
        : availableProfiles.firstWhere(
            (profile) => profile.id == selectedId.value,
            orElse: () =>
                availableProfiles.firstWhere((profile) => profile.active, orElse: () => availableProfiles.first),
          );
    final locked = DestinationBypass.fromProfileOverride(selected?.profileOverride).entries;

    final header = <Widget>[
      Padding(padding: const EdgeInsets.all(16), child: Text(labels.description)),
      ListTile(title: Text(labels.userList), subtitle: Text(labels.userListDescription)),
      ListTile(
        leading: const Icon(Icons.language),
        title: Text(labels.domains),
        subtitle: Text(labels.entryCount(count: domains.length)),
        trailing: const Icon(Icons.edit_outlined),
        onTap: () => edit(isDomain: true),
      ),
      ListTile(
        leading: const Icon(Icons.lan_outlined),
        title: Text(labels.ipCidrs),
        subtitle: Text(labels.entryCount(count: ips.length)),
        trailing: const Icon(Icons.edit_outlined),
        onTap: () => edit(isDomain: false),
      ),
      const Divider(),
      ListTile(
        leading: const Icon(Icons.lock_outline),
        title: Text(labels.subscriptionList),
        subtitle: Text(labels.subscriptionDescription),
      ),
      if (profiles.isLoading) const LinearProgressIndicator(),
      if (profiles.hasError) Padding(padding: const EdgeInsets.all(16), child: Text(labels.loadError)),
      if (selected != null)
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: DropdownButtonFormField<String>(
            key: ValueKey(selected.id),
            initialValue: selected.id,
            isExpanded: true,
            decoration: InputDecoration(labelText: labels.profile, border: const OutlineInputBorder()),
            items: [
              for (final profile in availableProfiles)
                DropdownMenuItem(
                  value: profile.id,
                  child: Text(profile.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                ),
            ],
            onChanged: (value) => selectedId.value = value,
          ),
        ),
      if (!profiles.isLoading && !profiles.hasError && locked.isEmpty)
        Padding(padding: const EdgeInsets.all(16), child: Text(labels.subscriptionEmpty)),
    ];

    return Scaffold(
      appBar: AppBar(title: Text(labels.title)),
      body: ListView.builder(
        itemCount: header.length + locked.length,
        itemBuilder: (context, index) {
          if (index < header.length) return header[index];
          return ListTile(
            title: Text(locked[index - header.length]),
            trailing: const Icon(Icons.lock_outline, size: 18),
          );
        },
      ),
    );
  }
}

class _DestinationEditor extends HookConsumerWidget {
  const _DestinationEditor({required this.isDomain, required this.entries});

  final bool isDomain;
  final List<String> entries;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = ref.watch(translationsProvider).requireValue;
    final labels = t.pages.settings.routing.destinationBypass;
    final controller = useTextEditingController(text: entries.join('\n'));
    final formKey = useMemoized(GlobalKey<FormState>.new);
    final normalize = isDomain ? DestinationBypass.normalizeDomain : DestinationBypass.normalizeIpCidr;

    return AlertDialog(
      scrollable: true,
      title: Text(isDomain ? labels.domains : labels.ipCidrs),
      content: SizedBox(
        width: 440,
        child: Form(
          key: formKey,
          child: TextFormField(
            controller: controller,
            autofocus: true,
            minLines: 5,
            maxLines: 12,
            maxLength: DestinationBypass.maxEntries * 254,
            keyboardType: TextInputType.multiline,
            autocorrect: false,
            enableSuggestions: false,
            decoration: InputDecoration(
              hintText: isDomain ? 'example.com\n*.example.org' : '192.0.2.1\n198.51.100.0/24\n2001:db8::/32',
              helperText: isDomain ? labels.domainHelp : labels.ipHelp,
              helperMaxLines: 4,
              errorMaxLines: 3,
              counterText: '',
            ),
            validator: (value) {
              final input = DestinationBypass.inputEntries(value).toList();
              if (input.length > DestinationBypass.maxEntries) return labels.tooMany;
              if (input.any((entry) => normalize(entry) == null)) return labels.invalidEntry;
              return null;
            },
          ),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: Text(t.common.cancel)),
        TextButton(
          onPressed: () {
            if (formKey.currentState!.validate()) {
              Navigator.pop(
                context,
                isDomain
                    ? DestinationBypass.normalizeDomains(controller.text)
                    : DestinationBypass.normalizeIpCidrs(controller.text),
              );
            }
          },
          child: Text(t.common.save),
        ),
      ],
    );
  }
}
