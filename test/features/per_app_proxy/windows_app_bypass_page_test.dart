import 'dart:convert';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:marten/core/localization/translations.dart';
import 'package:marten/core/preferences/preferences_provider.dart';
import 'package:marten/features/per_app_proxy/overview/windows_app_bypass_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late SharedPreferences preferences;
  late ProviderContainer container;
  FilePicker? originalPicker;

  setUp(() async {
    SharedPreferences.setMockInitialValues({
      'service-mode': 'vpn',
      'windows-app-bypass-enabled': false,
      'windows-app-bypass-paths': jsonEncode([r'C:\Apps\first.exe']),
    });
    preferences = await SharedPreferences.getInstance();
    container = ProviderContainer(
      overrides: [
        sharedPreferencesProvider.overrideWith((_) => Future.value(preferences)),
        translationsProvider.overrideWith((_) => Translations()),
      ],
    );
    await container.read(sharedPreferencesProvider.future);
    try {
      originalPicker = FilePicker.platform;
    } catch (_) {
      originalPicker = null;
    }
  });

  tearDown(() {
    if (originalPicker != null) FilePicker.platform = originalPicker!;
    container.dispose();
  });

  testWidgets('picks multiple executables and appends normalized exact paths', (tester) async {
    const existing = r'C:\Apps\first.exe';
    const selected = <String>['c:/apps/FIRST.EXE', 'C:/Apps/New Tools/second.exe'];
    final picker = _FakeFilePicker(selected);
    FilePicker.platform = picker;

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: WindowsAppBypassPage()),
      ),
    );
    await tester.pumpAndSettle();

    final labels = Translations().pages.settings.routing.windowsApps;
    await tester.tap(find.text(labels.add));
    await tester.pumpAndSettle();

    expect(picker.type, FileType.custom);
    expect(picker.allowedExtensions, ['exe']);
    expect(picker.allowMultiple, isTrue);
    expect(picker.lockParentWindow, isTrue);
    expect(preferences.getString('windows-app-bypass-paths'), jsonEncode([existing, r'C:\Apps\New Tools\second.exe']));
    expect(find.text(r'C:\Apps\New Tools\second.exe'), findsOneWidget);
  });
}

class _FakeFilePicker extends FilePicker {
  _FakeFilePicker(this.paths);

  final List<String> paths;
  FileType? type;
  List<String>? allowedExtensions;
  bool? allowMultiple;
  bool? lockParentWindow;

  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    @Deprecated('allowCompression is deprecated and has no effect. Use compressionQuality instead.')
    bool allowCompression = false,
    int compressionQuality = 0,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
  }) async {
    this.type = type;
    this.allowedExtensions = allowedExtensions;
    this.allowMultiple = allowMultiple;
    this.lockParentWindow = lockParentWindow;
    return FilePickerResult(
      paths.map((path) => PlatformFile(name: 'selected.exe', size: 0, path: path)).toList(growable: false),
    );
  }
}
