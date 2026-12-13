import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:gap/gap.dart';
import 'package:go_router/go_router.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:marten/core/localization/translations.dart';
import 'package:marten/core/preferences/general_preferences.dart';
import 'package:marten/core/router/dialog/dialog_notifier.dart';
import 'package:marten/features/per_app_proxy/data/installed_app_catalog.dart';
import 'package:marten/features/per_app_proxy/model/app_package_info.dart';
import 'package:marten/features/per_app_proxy/model/per_app_proxy_mode.dart';
import 'package:marten/features/per_app_proxy/model/pkg_flag.dart';
import 'package:marten/features/per_app_proxy/overview/per_app_proxy_notifier.dart';
import 'package:marten/features/per_app_proxy/widget/per_app_proxy_mode_menu.dart';
import 'package:marten/utils/utils.dart';

class PerAppProxyPage extends HookConsumerWidget with PresLogger {
  const PerAppProxyPage({super.key});

  int _getPriority(AppPackageInfo app, Map<String, int> selected) {
    final flag = selected[app.packageName];
    if (flag == null) return 4;
    if (PkgFlag.userSelection.check(flag)) {
      return 1;
    } else if (PkgFlag.autoSelection.check(flag) && !PkgFlag.forceDeselection.check(flag)) {
      return 2;
    } else {
      return 3;
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final t = ref.watch(translationsProvider).requireValue;
    final localizations = MaterialLocalizations.of(context);

    final mode = ref.watch(Preferences.perAppProxyMode).toAppProxy();
    final currentMode = mode?.toPerAppProxy() ?? PerAppProxyMode.off;
    final selectedApps = ref.watch(PerAppProxyProvider(mode));
    final catalog = ref.watch(installedAppCatalogProvider);
    final icons = useMemoized(InstalledAppIconCache.new);

    final showAllApps = useState(false);
    final isSearching = useState(false);
    final searchQuery = useState("");

    final displayedApps = useMemoized<AsyncValue<List<AppPackageInfo>>>(
      () => selectedApps.when(
        data: (selected) => catalog.whenData((apps) {
          final query = searchQuery.value.trim().toLowerCase();
          final buckets = List.generate(4, (_) => <AppPackageInfo>[]);
          for (final app in apps) {
            if (!app.isVisible(showAll: showAllApps.value)) continue;
            if (query.isNotEmpty &&
                !app.name.toLowerCase().contains(query) &&
                !app.packageName.toLowerCase().contains(query)) {
              continue;
            }
            buckets[_getPriority(app, selected) - 1].add(app);
          }
          return [for (final bucket in buckets) ...bucket];
        }),
        error: AsyncValue.error,
        loading: () => const AsyncValue.loading(),
      ),
      [catalog, selectedApps, showAllApps.value, searchQuery.value],
    );

    final scrollController = useScrollController();
    const double scrollThreshold = 300.0;
    final showScrollToTop = useState<bool>(false);
    useEffect(() {
      void listener() {
        showScrollToTop.value = scrollController.offset > scrollThreshold;
      }

      scrollController.addListener(listener);
      return () => scrollController.removeListener(listener);
    }, []);
    void exitToSettingsRoot() => context.goNamed('settings');

    final filters = PreferredSize(
      preferredSize: const Size.fromHeight(48),
      child: SizedBox(
        height: 48,
        child: ListView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          children: [
            PerAppProxyModeMenu(
              mode: currentMode,
              onChanged: (newMode) async {
                if (ref.read(Preferences.autoAppsSelectionRegion) != null) {
                  await ref.read(PerAppProxyProvider(mode).notifier).clearAutoSelected();
                }
                if (newMode != PerAppProxyMode.off) {
                  await ref.read(PerAppProxyProvider(newMode.toAppProxy()).notifier).syncNativeSelection();
                }
                await ref.read(Preferences.perAppProxyMode.notifier).update(newMode);
                if (newMode == PerAppProxyMode.off && context.mounted) {
                  exitToSettingsRoot();
                }
              },
            ),
            const Gap(8),
            ChoiceChip(
              label: Text(t.pages.settings.routing.perAppProxy.showAllApps),
              selected: showAllApps.value,
              onSelected: (value) => showAllApps.value = value,
            ),
            const Gap(8),
            ActionChip(
              avatar: const Icon(FluentIcons.cloud_link_24_regular, size: 18),
              label: Text(t.pages.settings.routing.perAppProxy.subscriptionBypass.entry),
              onPressed: () => context.goNamed('subscriptionBypass'),
            ),
          ],
        ),
      ),
    );

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) exitToSettingsRoot();
      },
      child: Scaffold(
        appBar: isSearching.value
            ? AppBar(
                bottom: filters,
                title: TextFormField(
                  onChanged: (value) => searchQuery.value = value,
                  autofocus: true,
                  decoration: InputDecoration(
                    hintText: "${localizations.searchFieldLabel}...",
                    isDense: true,
                    filled: false,
                    border: InputBorder.none,
                    focusedBorder: InputBorder.none,
                    enabledBorder: InputBorder.none,
                    errorBorder: InputBorder.none,
                    focusedErrorBorder: InputBorder.none,
                    disabledBorder: InputBorder.none,
                  ),
                ),
                leading: IconButton(
                  onPressed: () {
                    searchQuery.value = "";
                    isSearching.value = false;
                  },
                  icon: const Icon(Icons.close),
                  tooltip: localizations.cancelButtonLabel,
                ),
              )
            : AppBar(
                leading: IconButton(
                  onPressed: exitToSettingsRoot,
                  icon: const Icon(Icons.arrow_back),
                  tooltip: localizations.backButtonTooltip,
                ),
                title: Text(t.pages.settings.routing.perAppProxy.title),
                actions: [
                  IconButton(
                    icon: const Icon(FluentIcons.search_24_regular),
                    onPressed: () => isSearching.value = true,
                    tooltip: localizations.searchFieldLabel,
                  ),
                  MenuAnchor(
                    menuChildren: <Widget>[
                      SubmenuButton(
                        menuChildren: <Widget>[
                          MenuItemButton(
                            child: Text(t.pages.settings.routing.perAppProxy.options.import.clipboard),
                            onPressed: () async => await ref
                                .read(dialogNotifierProvider.notifier)
                                .showConfirmation(
                                  title: t.common.msg.import.confirm,
                                  message: t.dialogs.confirmation.perAppProxy.import.msg,
                                )
                                .then((shouldImport) async {
                                  if (shouldImport) {
                                    await ref.read(PerAppProxyProvider(mode).notifier).importClipboard();
                                  }
                                }),
                          ),
                          MenuItemButton(
                            child: Text(t.pages.settings.routing.perAppProxy.options.import.file),
                            onPressed: () async => await ref
                                .read(dialogNotifierProvider.notifier)
                                .showConfirmation(
                                  title: t.pages.settings.routing.perAppProxy.options.import.file,
                                  message: t.pages.settings.routing.perAppProxy.options.import.msg,
                                )
                                .then((shouldImport) async {
                                  if (shouldImport) await ref.read(PerAppProxyProvider(mode).notifier).importFile();
                                }),
                          ),
                        ],
                        child: Text(t.common.import),
                      ),
                      SubmenuButton(
                        menuChildren: <Widget>[
                          MenuItemButton(
                            child: Text(t.pages.settings.routing.perAppProxy.options.export.clipboard),
                            onPressed: () async => await ref.read(PerAppProxyProvider(mode).notifier).exportClipboard(),
                          ),
                          MenuItemButton(
                            child: Text(t.pages.settings.routing.perAppProxy.options.export.file),
                            onPressed: () async => await ref.read(PerAppProxyProvider(mode).notifier).exportFile(),
                          ),
                        ],
                        child: Text(t.common.export),
                      ),
                      const PopupMenuDivider(),
                      MenuItemButton(
                        child: Text(t.pages.settings.routing.perAppProxy.options.clearAllSelections),
                        onPressed: () => ref.read(PerAppProxyProvider(mode).notifier).clearAll(),
                      ),
                    ],
                    builder: (context, controller, child) => AnimatedSwitcher(
                      duration: const Duration(milliseconds: 300),
                      child: IconButton(
                        onPressed: () {
                          if (controller.isOpen) {
                            controller.close();
                          } else {
                            controller.open();
                          }
                        },
                        icon: const Icon(Icons.more_vert_rounded),
                      ),
                    ),
                  ),
                ],
                bottom: filters,
              ),
        floatingActionButton: showScrollToTop.value
            ? FloatingActionButton(
                onPressed: () =>
                    scrollController.animateTo(0.0, duration: const Duration(milliseconds: 500), curve: Curves.easeOut),
                child: const Icon(Icons.keyboard_arrow_up_rounded),
              )
            : null,
        body: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
              child: Container(
                width: double.infinity,
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: theme.colorScheme.secondaryContainer,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(Icons.alt_route_rounded, color: theme.colorScheme.onSecondaryContainer),
                    const Gap(12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '${t.pages.settings.routing.perAppProxy.currentMode}: ${currentMode.present(t).title}',
                            style: theme.textTheme.titleSmall?.copyWith(
                              color: theme.colorScheme.onSecondaryContainer,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const Gap(4),
                          Text(
                            currentMode.present(t).message,
                            style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSecondaryContainer),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
            Expanded(
              child: displayedApps.when(
                data: (packages) => ListView.builder(
                  padding: const EdgeInsets.only(bottom: 88),
                  controller: scrollController,
                  itemBuilder: (context, index) {
                    final package = packages[index];
                    final flag = selectedApps.requireValue[package.packageName];
                    return CheckboxListTile.adaptive(
                      key: ValueKey(package.packageName),
                      title: Row(
                        children: [
                          Flexible(child: Text(package.name, maxLines: 1, overflow: TextOverflow.ellipsis)),
                          if (flag != null && PkgFlag.forceDeselection.check(flag)) ...[
                            const Gap(6),
                            Container(
                              width: 6,
                              height: 6,
                              decoration: BoxDecoration(color: theme.colorScheme.error, shape: BoxShape.circle),
                            ),
                          ],
                        ],
                      ),
                      subtitle: Text(
                        package.packageName,
                        style: Theme.of(context).textTheme.bodySmall,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      value: flag == null ? false : PkgFlag.checkboxValue(flag),
                      tristate: true,
                      onChanged: (_) => ref.read(PerAppProxyProvider(mode).notifier).updatePkg(package.packageName),
                      secondary: _InstalledAppIcon(packageName: package.packageName, icons: icons),
                    );
                  },
                  itemCount: packages.length,
                ),
                error: (error, _) => SliverErrorBodyPlaceholder(error.toString()),
                loading: () => const Center(child: CircularProgressIndicator()),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _InstalledAppIcon extends HookWidget {
  const _InstalledAppIcon({required this.packageName, required this.icons});

  final String packageName;
  final InstalledAppIconCache icons;

  @override
  Widget build(BuildContext context) {
    final bytes = useFuture(useMemoized(() => icons.load(packageName), [icons, packageName])).data;
    return SizedBox.square(
      dimension: 48,
      child: bytes == null ? const Icon(Icons.apps_rounded) : Image.memory(bytes, cacheWidth: 96, cacheHeight: 96),
    );
  }
}
