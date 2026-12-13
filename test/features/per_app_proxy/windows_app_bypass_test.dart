import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:marten/features/per_app_proxy/model/windows_app_bypass.dart';

void main() {
  group('WindowsAppBypass.normalizePath', () {
    test('normalizes separators and accepts full drive and UNC executable paths', () {
      expect(
        WindowsAppBypass.normalizePath('C:/Program Files/Équipe/tool+; (debug).EXE'),
        r'C:\Program Files\Équipe\tool+; (debug).EXE',
      );
      expect(WindowsAppBypass.normalizePath(r'\\server\share\Apps\client.exe'), r'\\server\share\Apps\client.exe');
    });

    test('removes supported Windows extended path prefixes', () {
      expect(WindowsAppBypass.normalizePath(r'\\?\C:\Apps\client.exe'), r'C:\Apps\client.exe');
      expect(WindowsAppBypass.normalizePath(r'\\?\UNC\server\share\client.exe'), r'\\server\share\client.exe');
    });

    test('rejects paths that are relative, broad, malformed, or point at Marten', () {
      const invalidPaths = <String>[
        'client.exe',
        'C:client.exe',
        r'C:\Apps',
        r'C:\Apps\*.exe',
        r'C:\Apps\client?.exe',
        r'C:\Apps\..\client.exe',
        r'C:\Apps\.\client.exe',
        r'C:\Apps.\client.exe',
        'C:\\Apps\\client.exe ',
        r'\Device\HarddiskVolume1\client.exe',
        r'\\.\C:\Apps\client.exe',
        r'C:\Apps\Marten.exe',
        r'C:\Apps\martencli.EXE',
        'C:\\Apps\\bad\u0001name.exe',
      ];

      for (final path in invalidPaths) {
        expect(WindowsAppBypass.normalizePath(path), isNull, reason: path);
      }
    });
  });

  group('WindowsAppBypass.normalizePaths', () {
    test('deduplicates exact identities without case sensitivity', () {
      expect(
        WindowsAppBypass.normalizePaths([
          r'C:\Apps\Client.exe',
          'c:/apps/client.EXE',
          r'\\server\share\Client.exe',
          r'\\SERVER\SHARE\client.EXE',
        ]),
        [r'C:\Apps\Client.exe', r'\\server\share\Client.exe'],
      );
    });

    test('allows at most 256 distinct executable paths', () {
      final paths = List<String>.generate(256, (index) => 'C:\\Apps\\app$index.exe');

      expect(WindowsAppBypass.normalizePaths(paths), hasLength(256));
      expect(
        () => WindowsAppBypass.normalizePaths([...paths, r'C:\Apps\overflow.exe']),
        throwsA(isA<FormatException>()),
      );
    });

    test('invalid and over-limit errors do not include private path values', () {
      const privatePath = r'C:\Users\Alice Smith\Private Folder\client.exe';
      try {
        WindowsAppBypass.normalizePaths([privatePath, 'relative.exe']);
        fail('expected invalid path to be rejected');
      } on FormatException catch (error) {
        expect(error.toString(), isNot(contains('Alice Smith')));
        expect(error.toString(), isNot(contains('Private Folder')));
      }

      final paths = List<String>.generate(257, (index) => 'C:\\Users\\Alice\\Private$index\\app.exe');
      try {
        WindowsAppBypass.normalizePaths(paths);
        fail('expected oversized list to be rejected');
      } on FormatException catch (error) {
        expect(error.toString(), isNot(contains('Alice')));
        expect(error.toString(), isNot(contains(r'C:\')));
      }
    });
  });

  group('WindowsAppBypass serialization', () {
    test('round trips paths and canonicalizes them on encode and decode', () {
      final encoded = WindowsAppBypass.encode([
        'C:/Apps/Client.exe',
        r'c:\apps\client.EXE',
        r'\\server\share\Équipe; tools\client.exe',
      ]);

      expect(jsonDecode(encoded), [r'C:\Apps\Client.exe', r'\\server\share\Équipe; tools\client.exe']);
      expect(WindowsAppBypass.decode(encoded), [r'C:\Apps\Client.exe', r'\\server\share\Équipe; tools\client.exe']);
    });

    test('rejects malformed data and arrays containing non-string entries', () {
      expect(() => WindowsAppBypass.decode('{'), throwsA(isA<FormatException>()));
      expect(() => WindowsAppBypass.decode('["client.exe"]'), throwsA(isA<FormatException>()));
      const privatePath = r'C:\Users\Alice Smith\Private Tools\client.exe';
      try {
        WindowsAppBypass.decode(jsonEncode([privatePath, 4]));
        fail('expected non-string path entry to be rejected');
      } on FormatException catch (error) {
        expect(error.toString(), isNot(contains('Alice Smith')));
        expect(error.toString(), isNot(contains('Private Tools')));
      }
    });
  });
}
