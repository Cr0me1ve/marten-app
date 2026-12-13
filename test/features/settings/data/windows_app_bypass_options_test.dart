import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:marten/core/preferences/preferences_provider.dart';
import 'package:marten/features/settings/data/config_option_repository.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late ProviderContainer container;
  late SharedPreferences preferences;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    preferences = await SharedPreferences.getInstance();
    container = ProviderContainer(
      overrides: [sharedPreferencesProvider.overrideWith((_) => Future.value(preferences))],
    );
    await container.read(sharedPreferencesProvider.future);
  });

  tearDown(() => container.dispose());

  test('stores path lists as JSON and disabling bypass preserves the selection', () async {
    const paths = <String>[r'C:\Program Files\Example Tools\client.exe', r'\\server\share\client; preview.exe'];

    await container.read(ConfigOptions.windowsAppBypassPaths.notifier).updateRaw(jsonEncode(paths));
    await container.read(ConfigOptions.windowsAppBypassEnabled.notifier).update(true);

    expect(container.read(ConfigOptions.windowsAppBypassPaths), paths);
    expect(container.read(ConfigOptions.windowsAppBypassEnabled), isTrue);
    expect(preferences.getString('windows-app-bypass-paths'), jsonEncode(paths));

    await container.read(ConfigOptions.windowsAppBypassEnabled.notifier).update(false);

    expect(container.read(ConfigOptions.windowsAppBypassEnabled), isFalse);
    expect(container.read(ConfigOptions.windowsAppBypassPaths), paths);
    expect(preferences.getString('windows-app-bypass-paths'), jsonEncode(paths));
  });

  test('marks process path options private and ignores profile attempts to replace them', () {
    const privatePath = r'C:\Users\Alice Smith\Private Tools\client.exe';
    final base = container.read(ConfigOptions.singboxConfigOptions).copyWith(bypassProcessPaths: const [privatePath]);
    final repository = ConfigOptionRepository(preferences: preferences, getConfigOptions: () => base);

    final result = repository
        .fullOptionsOverrided('{"bypass-process-paths":["C:\\\\Public\\\\replacement.exe"],"block-ads":true}')
        .getOrElse((failure) => fail('valid profile fields should be applied: $failure'));

    expect(ConfigOptions.privatePreferencesKeys, contains('bypass-process-paths'));
    expect(result.bypassProcessPaths, [privatePath]);
    expect(result.blockAds, isTrue);
  });
}
