import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:marten/features/per_app_proxy/model/app_package_info.dart';

const _settingsChannel = MethodChannel('app.marten.client/platform');

final installedAppCatalogProvider = FutureProvider.autoDispose<List<AppPackageInfo>>((ref) async {
  final raw = await _settingsChannel.invokeMethod<String>('get_installed_packages');
  final entries = jsonDecode(raw ?? '[]') as List<dynamic>;
  return [
    for (final entry in entries)
      if (entry case {'package-name': final String packageName, 'name': final String name})
        AppPackageInfo(
          packageName: packageName,
          name: name,
          isSystemApp: entry['is-system-app'] != false,
          hasLauncher: entry['has-launcher'] == true,
        ),
  ];
});

/// One cache per screen. Revisited rows reuse the same bytes and decoded image.
final class InstalledAppIconCache {
  static const _capacity = 64;
  final _icons = <String, Future<Uint8List?>>{};

  Future<Uint8List?> load(String packageName) {
    final icon = _icons.remove(packageName) ?? _loadIcon(packageName);
    _icons[packageName] = icon;
    if (_icons.length > _capacity) _icons.remove(_icons.keys.first);
    return icon;
  }

  Future<Uint8List?> _loadIcon(String packageName) async {
    try {
      return await _settingsChannel.invokeMethod<Uint8List>('get_package_icon', {'packageName': packageName});
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }
}
