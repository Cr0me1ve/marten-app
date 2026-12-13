import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:marten/core/preferences/preferences_migration.dart';
import 'package:marten/core/preferences/preferences_provider.dart';
import 'package:marten/features/settings/data/config_option_repository.dart';
import 'package:marten/singbox/model/singbox_config_enum.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xml/xml.dart';

const _manifestNamespace = 'urn:schemas-microsoft-com:asm.v3';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('Windows executable manifest requires administrator without UI access', () {
    final manifest = XmlDocument.parse(File('windows/runner/runner.exe.manifest').readAsStringSync());
    final trustInfo = manifest.findAllElements('trustInfo', namespace: _manifestNamespace).single;
    final executionLevel = trustInfo.findAllElements('requestedExecutionLevel', namespace: _manifestNamespace).single;

    expect(executionLevel.getAttribute('level'), 'requireAdministrator');
    expect(executionLevel.getAttribute('uiAccess'), 'false');
  });

  test('Windows CMake target embeds the manifest and aligns MSVC UAC linker settings', () {
    final cmake = File('windows/runner/CMakeLists.txt').readAsStringSync();
    final target = RegExp(r'add_executable\(\$\{BINARY_NAME\}\s+WIN32([\s\S]*?)\)').firstMatch(cmake);

    expect(target, isNotNull, reason: 'runner executable target should be declared');
    expect(target!.group(1), contains('"runner.exe.manifest"'));

    final msvcBlock = RegExp(r'if\(MSVC\)([\s\S]*?)endif\(\)').firstMatch(cmake);
    expect(msvcBlock, isNotNull, reason: 'MSVC must emit a UAC manifest compatible with the explicit manifest');
    expect(msvcBlock!.group(1), contains(r'target_link_options(${BINARY_NAME} PRIVATE'));
    expect(msvcBlock.group(1), contains('"/MANIFESTUAC:level=\'requireAdministrator\' uiAccess=\'false\'"'));
  });

  test('service mode defaults to VPN on macOS, Windows, and mobile, system proxy on Linux', () {
    final previousPlatform = debugDefaultTargetPlatformOverride;
    addTearDown(() => debugDefaultTargetPlatformOverride = previousPlatform);

    const expectedModes = {
      TargetPlatform.macOS: ServiceMode.tun,
      TargetPlatform.windows: ServiceMode.tun,
      TargetPlatform.linux: ServiceMode.systemProxy,
      TargetPlatform.android: ServiceMode.tun,
      TargetPlatform.iOS: ServiceMode.tun,
    };

    for (final entry in expectedModes.entries) {
      debugDefaultTargetPlatformOverride = entry.key;
      expect(ServiceMode.defaultMode, entry.value, reason: '${entry.key} default mode');
    }
  });

  test('fresh macOS preferences resolve to VPN without persisting a mode', () async {
    final previousPlatform = debugDefaultTargetPlatformOverride;
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = previousPlatform);

    SharedPreferences.setMockInitialValues({});
    final preferences = await SharedPreferences.getInstance();
    final container = ProviderContainer(
      overrides: [sharedPreferencesProvider.overrideWith((_) => Future.value(preferences))],
    );
    addTearDown(container.dispose);
    await container.read(sharedPreferencesProvider.future);

    expect(container.read(ConfigOptions.serviceMode), ServiceMode.tun);
    expect(preferences.getString('service-mode'), isNull);
  });

  test('explicitly saved proxy and system proxy modes remain valid and preserved', () async {
    final containers = <ProviderContainer>[];
    addTearDown(() {
      for (final container in containers) {
        container.dispose();
      }
    });

    for (final mode in [ServiceMode.proxy, ServiceMode.systemProxy]) {
      SharedPreferences.setMockInitialValues({'service-mode': mode.key});
      final preferences = await SharedPreferences.getInstance();
      final container = ProviderContainer(
        overrides: [sharedPreferencesProvider.overrideWith((_) => Future.value(preferences))],
      );
      containers.add(container);
      await container.read(sharedPreferencesProvider.future);

      expect(container.read(ConfigOptions.serviceMode), mode);
      expect(preferences.getString('service-mode'), mode.key);
    }
  });

  test('version 1 migration uses each platform default for an invalid legacy mode', () async {
    final previousPlatform = debugDefaultTargetPlatformOverride;
    addTearDown(() => debugDefaultTargetPlatformOverride = previousPlatform);

    const expectedModes = {
      TargetPlatform.macOS: ServiceMode.tun,
      TargetPlatform.windows: ServiceMode.tun,
      TargetPlatform.linux: ServiceMode.systemProxy,
    };

    for (final entry in expectedModes.entries) {
      debugDefaultTargetPlatformOverride = entry.key;
      SharedPreferences.setMockInitialValues({'service-mode': 'unsupported-legacy-mode'});
      final preferences = await SharedPreferences.getInstance();

      await PreferencesVersion1Migration(preferences).migrate();

      expect(preferences.getString('service-mode'), entry.value.key, reason: '${entry.key} migration fallback');
    }
  });

  test('version 1 migration leaves recognized explicit service modes unchanged', () async {
    final previousPlatform = debugDefaultTargetPlatformOverride;
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = previousPlatform);

    for (final mode in [ServiceMode.proxy, ServiceMode.systemProxy, ServiceMode.tun]) {
      SharedPreferences.setMockInitialValues({'service-mode': mode.key});
      final preferences = await SharedPreferences.getInstance();

      await PreferencesVersion1Migration(preferences).migrate();

      expect(preferences.getString('service-mode'), mode.key);
    }
  });

  test('Windows desktop RPC authenticates its own server and refuses foreign listener adoption', () {
    final desktopSource = File('lib/martencore/core_interface/core_interface_desktop.dart').readAsStringSync();
    final desktopSetup = _sourceSection(
      desktopSource,
      'Future<String> setup(Directories directories, bool debug, int mode) async {',
      '\n  @override\n  Future<BackgroundCoreSetupResult> setupBackground',
    );

    const authenticatedMetadata = "Platform.isMacOS || Platform.isWindows ? {'x-marten-control': secret} : const {}";
    final ownedServerPolicy = desktopSetup.indexOf('var needsSetup = Platform.isMacOS || Platform.isWindows;');
    final foreignReadinessProbe = desktopSetup.indexOf(
      'if (!needsSetup) {',
      ownedServerPolicy < 0 ? 0 : ownedServerPolicy,
    );
    final ownedSetup = desktopSetup.indexOf(
      'if (needsSetup) {',
      foreignReadinessProbe < 0 ? 0 : foreignReadinessProbe,
    );
    final optionalReadinessProbeBody = foreignReadinessProbe < 0 || ownedSetup < 0
        ? ''
        : desktopSetup.substring(foreignReadinessProbe, ownedSetup);
    final nativeSetupInvocation = desktopSetup.indexOf(
      '_setupNative(values, debug)',
      ownedSetup < 0 ? 0 : ownedSetup,
    );
    final postSetupReadinessProbe = desktopSetup.indexOf(
      "await hello.sayHello(HelloRequest(name: 'marten-desktop-readiness'));",
      nativeSetupInvocation < 0 ? 0 : nativeSetupInvocation,
    );
    final setupValues = _sourceSection(desktopSetup, 'final values = [', '\n      ];');
    final setupValueArguments = setupValues
        .replaceFirst('final values = [', '')
        .split('\n')
        .map((value) => value.trim())
        .where((value) => value.isNotEmpty)
        .map((value) => value.endsWith(',') ? value.substring(0, value.length - 1) : value)
        .toList();

    expect(desktopSetup, isNotEmpty);
    expect(ownedServerPolicy, isNonNegative);
    expect(foreignReadinessProbe, greaterThan(ownedServerPolicy));
    expect(
      optionalReadinessProbeBody,
      contains("await hello.sayHello(HelloRequest(name: 'marten-desktop-readiness'));"),
      reason: 'Windows starts in setup-required state and cannot adopt a prior listener before native setup',
    );
    expect(ownedSetup, greaterThan(foreignReadinessProbe));
    expect(nativeSetupInvocation, greaterThan(ownedSetup));
    expect(postSetupReadinessProbe, greaterThan(nativeSetupInvocation));
    expect(
      setupValueArguments,
      [
        'directories.baseDir.path',
        'directories.workingDir.path',
        'directories.tempDir.path',
        r"'127.0.0.1:$port'",
        'secret',
      ],
      reason: 'desktop setup must pass all five values, including the control secret, in the native API order',
    );
    expect(desktopSetup, contains(authenticatedMetadata));
    expect(desktopSetup, contains('final options = CallOptions('));
    expect(desktopSetup, contains('final hello = HelloClient(channel, options: options);'));

    final desktopNativeSetup = _sourceSection(
      desktopSource,
      'static String _setupNative(List<String> values, bool debug) {',
      '\n  static Future<String> _setupMacOnWorker',
    );
    final allocatedValues = desktopNativeSetup.indexOf(
      'final arguments = values.map((value) => value.toNativeUtf8(allocator: arena)).toList();',
    );
    final nativeSetupCall = _sourceSection(desktopNativeSetup, 'final error = _box.setup(', '\n      );');
    expect(desktopNativeSetup, contains('using((arena) {'));
    expect(allocatedValues, isNonNegative);
    expect(nativeSetupCall, isNotEmpty);
    var previousArgumentPosition = -1;
    for (final argument in [
      'arguments[0].cast(),',
      'arguments[1].cast(),',
      'arguments[2].cast(),',
      'arguments[3].cast(),',
      'arguments[4].cast(),',
    ]) {
      final argumentPosition = nativeSetupCall.indexOf(argument);
      expect(argumentPosition, greaterThan(previousArgumentPosition));
      previousArgumentPosition = argumentPosition;
    }
    expect(
      desktopNativeSetup.indexOf('final error = _box.setup(', allocatedValues < 0 ? 0 : allocatedValues),
      greaterThan(allocatedValues),
    );
    expect(
      desktopSetup,
      contains('CoreClient(\n      channel,\n      options: CallOptions(metadata: $authenticatedMetadata)'),
      reason: 'all desktop control RPCs must carry the same owner credential',
    );

  });

  test(
    'Windows native setup binds authentication before starting the desktop server',
    () {
      final nativeSource = File('marten-core/platform/desktop/custom.go').readAsStringSync();
      final nativeGoSetup = _sourceSection(nativeSource, 'func setup(', '\n//export freeString');
      final platformBoundary = nativeGoSetup.indexOf('runtime.GOOS == "darwin" || runtime.GOOS == "windows"');
      final configureAuth = nativeGoSetup.indexOf('hcore.ConfigureDesktopControlAuth(C.GoString(secret))');
      final createServer = nativeGoSetup.indexOf(
        'err := hcore.Setup(&params, nil)',
        configureAuth < 0 ? 0 : configureAuth,
      );
      final authBeforeSetup = configureAuth < 0 || createServer < 0
          ? ''
          : nativeGoSetup.substring(configureAuth, createServer);

      expect(nativeGoSetup, isNotEmpty);
      expect(platformBoundary, isNonNegative);
      expect(configureAuth, greaterThan(platformBoundary));
      expect(createServer, greaterThan(configureAuth));
      expect(authBeforeSetup, contains('return emptyOrErrorC(err)'));
      expect(nativeGoSetup, contains('Secret:            C.GoString(secret)'));
    },
    skip: !File('marten-core/platform/desktop/custom.go').existsSync()
        ? 'marten-core Go source is absent from this public snapshot'
        : false,
  );

  test('English and Russian Windows split tunneling text explains proxy-mode behavior', () {
    final en = _loadLocale('en');
    final ru = _loadLocale('ru');
    final enDescription = _valueAt(en, ['pages', 'settings', 'routing', 'windowsApps', 'description']);
    final enModeLimit = _valueAt(en, ['pages', 'settings', 'routing', 'windowsApps', 'selectTun']);
    final ruDescription = _valueAt(ru, ['pages', 'settings', 'routing', 'windowsApps', 'description']);
    final ruModeLimit = _valueAt(ru, ['pages', 'settings', 'routing', 'windowsApps', 'selectTun']);

    expect(enDescription, contains('Selected applications use your normal internet connection'));
    expect(enDescription, contains('VPN mode'));
    expect(enModeLimit, contains('system proxy or proxy-only mode'));
    expect(ruDescription, contains('обычное интернет-соединение'));
    expect(ruDescription, contains('режиме VPN'));
    expect(ruModeLimit, contains('системного прокси или только прокси'));
  });
}

String _sourceSection(String source, String startMarker, String endMarker) {
  final start = source.indexOf(startMarker);
  final end = source.indexOf(endMarker, start < 0 ? 0 : start + startMarker.length);
  if (start < 0 || end < 0) return '';
  return source.substring(start, end);
}

Map<String, dynamic> _loadLocale(String locale) =>
    jsonDecode(File('assets/translations/$locale.i18n.json').readAsStringSync()) as Map<String, dynamic>;

String _valueAt(Map<String, dynamic> source, List<String> path) {
  Object? current = source;
  for (final key in path) {
    if (current is! Map<String, dynamic>) {
      fail('missing translation object at ${path.join('.')}');
    }
    current = current[key];
  }
  if (current is! String) fail('missing translation string at ${path.join('.')}');
  return current;
}
