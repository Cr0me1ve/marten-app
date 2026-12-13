import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:marten/core/localization/translations.dart';
import 'package:marten/features/per_app_proxy/model/windows_app_bypass.dart';
import 'package:marten/features/settings/data/config_option_repository.dart';
import 'package:marten/singbox/model/singbox_config_enum.dart';
import 'package:path/path.dart' as p;

class WindowsAppBypassPage extends ConsumerStatefulWidget {
  const WindowsAppBypassPage({super.key});

  @override
  ConsumerState<WindowsAppBypassPage> createState() => _WindowsAppBypassPageState();
}

class _WindowsAppBypassPageState extends ConsumerState<WindowsAppBypassPage> {
  final _searchController = TextEditingController();
  bool _busy = false;
  String _query = '';

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  void _showError(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _savePaths(List<String> paths) async {
    await ref.read(ConfigOptions.windowsAppBypassPaths.notifier).update(paths);
    if (!mounted) return;
    if (WindowsAppBypass.encode(ref.read(ConfigOptions.windowsAppBypassPaths)) != WindowsAppBypass.encode(paths)) {
      _showError(ref.read(translationsProvider).requireValue.pages.settings.routing.windowsApps.saveError);
    }
  }

  Future<void> _chooseExecutables() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['exe'],
        allowMultiple: true,
        lockParentWindow: true,
      );
      if (!mounted || result == null) return;
      final labels = ref.read(translationsProvider).requireValue.pages.settings.routing.windowsApps;
      final selected = result.files.map((file) => file.path).toList();
      if (selected.any((path) => path == null || WindowsAppBypass.normalizePath(path) == null)) {
        _showError(labels.invalidExecutable);
        return;
      }
      final paths = WindowsAppBypass.normalizePaths([
        ...ref.read(ConfigOptions.windowsAppBypassPaths),
        ...selected.cast<String>(),
      ]);
      await _savePaths(paths);
    } on FormatException {
      if (mounted) _showError(ref.read(translationsProvider).requireValue.pages.settings.routing.windowsApps.tooMany);
    } catch (_) {
      // File-picker/platform exceptions may contain private paths.
      if (mounted) {
        _showError(ref.read(translationsProvider).requireValue.pages.settings.routing.windowsApps.pickerError);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _setEnabled(bool enabled) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await ref.read(ConfigOptions.windowsAppBypassEnabled.notifier).update(enabled);
      if (!mounted) return;
      if (ref.read(ConfigOptions.windowsAppBypassEnabled) != enabled) {
        _showError(ref.read(translationsProvider).requireValue.pages.settings.routing.windowsApps.saveError);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _removePath(String path) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await _savePaths([...ref.read(ConfigOptions.windowsAppBypassPaths)]..remove(path));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = ref.watch(translationsProvider).requireValue;
    final labels = t.pages.settings.routing.windowsApps;
    final paths = ref.watch(ConfigOptions.windowsAppBypassPaths);
    final enabled = ref.watch(ConfigOptions.windowsAppBypassEnabled);
    final tun = ref.watch(ConfigOptions.serviceMode) == ServiceMode.tun;
    final filtered = paths.where((path) => path.toLowerCase().contains(_query.toLowerCase())).toList();
    final header = <Widget>[
      Padding(padding: const EdgeInsets.all(16), child: Text(labels.description)),
      SwitchListTile.adaptive(
        title: Text(labels.enable),
        subtitle: Text(
          !tun
              ? labels.requiresTun
              : enabled
              ? labels.active
              : labels.inactive,
        ),
        secondary: const Icon(Icons.call_split_rounded),
        value: enabled,
        onChanged: _busy || !tun ? null : _setEnabled,
      ),
      if (!tun)
        ListTile(
          leading: const Icon(Icons.info_outline_rounded),
          title: Text(labels.requiresTun),
          subtitle: Text(labels.selectTun),
          trailing: const Icon(Icons.chevron_right_rounded),
          onTap: () => context.goNamed('inboundOptions'),
        ),
      Padding(padding: const EdgeInsets.all(16), child: Text(labels.help)),
      ListTile(
        title: Text(labels.applications),
        subtitle: Text(labels.entryCount(count: paths.length)),
        trailing: FilledButton.icon(
          onPressed: _busy ? null : _chooseExecutables,
          icon: const Icon(Icons.add_rounded),
          label: Text(labels.add),
        ),
      ),
      if (_busy) const LinearProgressIndicator(),
      if (paths.isNotEmpty)
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: TextField(
            controller: _searchController,
            decoration: InputDecoration(
              prefixIcon: const Icon(Icons.search_rounded),
              labelText: MaterialLocalizations.of(context).searchFieldLabel,
              border: const OutlineInputBorder(),
            ),
            onChanged: (value) => setState(() => _query = value),
          ),
        ),
      if (paths.isEmpty) Padding(padding: const EdgeInsets.all(16), child: Text(labels.empty)),
      if (paths.isNotEmpty && filtered.isEmpty)
        Padding(padding: const EdgeInsets.all(16), child: Text(labels.noMatches)),
    ];

    return Scaffold(
      appBar: AppBar(title: Text(labels.title)),
      body: ListView.builder(
        itemCount: header.length + filtered.length,
        itemBuilder: (context, index) {
          if (index < header.length) return header[index];
          final path = filtered[index - header.length];
          return ListTile(
            key: ValueKey(path),
            leading: const Icon(Icons.apps_rounded),
            title: Text(p.windows.basename(path)),
            subtitle: Text(path),
            trailing: IconButton(
              tooltip: labels.remove,
              icon: const Icon(Icons.delete_outline_rounded),
              onPressed: _busy ? null : () => _removePath(path),
            ),
          );
        },
      ),
    );
  }
}
