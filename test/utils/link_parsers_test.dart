import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:marten/utils/link_parsers.dart';

Set<String> _androidSchemes() {
  final manifest = File('android/app/src/main/AndroidManifest.xml').readAsStringSync();
  final pattern = RegExp(r'<data\s+[^>]*android:scheme="([^"]+)"[^>]*/>');
  return pattern.allMatches(manifest).map((match) => match.group(1)!).toSet();
}

Set<String> _plistSchemes(String path) {
  final plist = File(path).readAsStringSync();
  final arrays = RegExp('<key>CFBundleURLSchemes</key>\\s*<array>(.*?)</array>', dotAll: true);
  final strings = RegExp('<string>([^<]+)</string>');
  return arrays
      .allMatches(plist)
      .expand((array) => strings.allMatches(array.group(1)!))
      .map((match) => match.group(1)!)
      .toSet();
}

Set<String> _yamlSchemes(String path, String key) {
  final lines = File(path).readAsLinesSync();
  final values = <String>{};
  var reading = false;

  for (final line in lines) {
    if (!reading && RegExp('^\\s*${RegExp.escape(key)}:\\s*\$').hasMatch(line)) {
      reading = true;
      continue;
    }
    if (!reading) continue;
    final item = RegExp(r'^\s*-\s*(.+?)\s*$').firstMatch(line);
    if (item == null) break;
    const prefix = 'x-scheme-handler/';
    final value = item.group(1)!;
    if (value.startsWith(prefix)) values.add(value.substring(prefix.length));
  }
  return values;
}

Set<String> _windowsSchemes(String path) {
  final config = File(path).readAsStringSync();
  final match = RegExp(r'^protocol_activation:\s*(.*)$', multiLine: true).firstMatch(config);
  if (match == null || match.group(1)!.trim().isEmpty) return {};
  return match.group(1)!.split(',').map((value) => value.trim()).where((value) => value.isNotEmpty).toSet();
}

Set<String> _appDataSchemes(String path) {
  final appData = File(path).readAsStringSync();
  return RegExp(
    r'<mime-type>\s*x-scheme-handler/([^<]+)\s*</mime-type>',
  ).allMatches(appData).map((match) => match.group(1)!.trim()).where((scheme) => scheme.isNotEmpty).toSet();
}

String _base64(String value) => base64Encode(utf8.encode(value));

String _base64Url(String value) => base64Url.encode(utf8.encode(value)).replaceAll('=', '');

String _jsonQuery(Map<String, Object> value) => Uri.encodeComponent(jsonEncode(value));

void _expectParsed(String input, {required String url, String name = '', String? pushEndpoint}) {
  final parsed = LinkParser.deep(input);

  expect(parsed, isNotNull, reason: input);
  expect(parsed!.url, url, reason: input);
  expect(parsed.name, name, reason: input);
  expect(parsed.pushEndpoint, pushEndpoint, reason: input);
}

void main() {
  group('deep-link subscription wrappers', () {
    test('extracts URL and name from Marten query and path forms', () {
      _expectParsed(
        'marten://import?url=https://sub.example/abc&name=mySub',
        url: 'https://sub.example/abc',
        name: 'mySub',
      );
      _expectParsed('marten://import/https://sub.example/abc#myName', url: 'https://sub.example/abc', name: 'myName');
    });

    test('accepts established import query wrappers, including legacy Hiddify links', () {
      final cases = <({String label, String input, String url, String name})>[
        (
          label: 'v2rayng query',
          input: 'v2rayng://install-config?url=https://sub.example/abc',
          url: 'https://sub.example/abc',
          name: '',
        ),
        (
          label: 'Hiddify query',
          input: 'hiddify://import?url=https://sub.example/def&name=legacyHiddify',
          url: 'https://sub.example/def',
          name: 'legacyHiddify',
        ),
        (
          label: 'Loon sub query',
          input: 'loon://import?sub=${Uri.encodeComponent('https://sub.example/loon')}',
          url: 'https://sub.example/loon',
          name: '',
        ),
        (
          label: 'V2Box query',
          input: 'v2box://install-sub?url=https://sub.example/v2box&name=v2box',
          url: 'https://sub.example/v2box',
          name: 'v2box',
        ),
      ];

      for (final testCase in cases) {
        _expectParsed(testCase.input, url: testCase.url, name: testCase.name);
      }
    });

    test('decodes encoded Hiddify paths without losing local share-link fragments', () {
      _expectParsed(
        'hiddify://import/${Uri.encodeComponent('https://sub.example/ghi')}#myHiddify',
        url: 'https://sub.example/ghi',
        name: 'myHiddify',
      );
      _expectParsed(
        'hiddify://import/${Uri.encodeComponent('vless://uuid@sub.example:443?security=xtls#node')}#myVless',
        url: 'vless://uuid@sub.example:443?security=xtls#node',
        name: 'myVless',
      );
    });

    test('extracts the first remote-resource URL from Quantumult X JSON', () {
      final remoteResource = _jsonQuery({
        'server_remote': ['https://sub.example/qx, tag=primary', 'https://sub.example/qx-backup, tag=backup'],
      });

      _expectParsed('quantumult-x:///add-resource?remote-resource=$remoteResource', url: 'https://sub.example/qx');
    });

    test('decodes the base64 subscription wrapper', () {
      _expectParsed('sub://aHR0cHM6Ly9zdWIuZXhhbXBsZS9zdWJzY3JpcHQ=', url: 'https://sub.example/subscript');
    });

    test('supports Happ raw, percent-encoded, base64, and base64url URL payloads', () {
      final cases = <({String label, String payload, String url})>[
        (label: 'raw', payload: 'https://sub.example/happ-raw', url: 'https://sub.example/happ-raw'),
        (
          label: 'percent encoded',
          payload: Uri.encodeComponent('https://sub.example/happ-encoded'),
          url: 'https://sub.example/happ-encoded',
        ),
        (label: 'base64', payload: _base64('https://sub.example/happ-base64'), url: 'https://sub.example/happ-base64'),
        (
          label: 'base64url',
          payload: _base64Url('https://sub.example/happ-base64url'),
          url: 'https://sub.example/happ-base64url',
        ),
      ];

      for (final testCase in cases) {
        _expectParsed('happ://add/${testCase.payload}', url: testCase.url);
      }
    });

    test('preserves Happ URL query data and rejects crypto wrapper variants', () {
      _expectParsed(
        'happ://add/${Uri.encodeComponent('https://sub.example/happ-raw?token=abc')}',
        url: 'https://sub.example/happ-raw?token=abc',
      );
      _expectParsed(
        'happ://add/https://sub.example/profile?name=token-value',
        url: 'https://sub.example/profile?name=token-value',
        name: 'token-value',
      );

      for (final path in <String>['crypt', 'crypto', 'crypts']) {
        expect(LinkParser.deep('happ://$path/https://sub.example/crypto'), isNull, reason: path);
      }
    });

    test('accepts supported third-party install and share wrappers', () {
      for (final scheme in <String>['flclashx', 'koala-clash', 'prizrak-box']) {
        _expectParsed(
          '$scheme://install-config?url=${Uri.encodeComponent('https://sub.example/shared-config')}&name=$scheme',
          url: 'https://sub.example/shared-config',
          name: scheme,
        );
      }

      for (final scheme in <String>['incy', 'icny']) {
        _expectParsed('$scheme://add/https://sub.example/$scheme', url: 'https://sub.example/$scheme');
      }

      _expectParsed(
        'streisand://import/${Uri.encodeComponent('https://sub.example/streisand')}',
        url: 'https://sub.example/streisand',
      );
      _expectParsed(
        'shadowrocket://add/sub://${_base64('https://sub.example/shadowrocket')}?remark=sr-profile',
        url: 'https://sub.example/shadowrocket',
        name: 'sr-profile',
      );

      for (final scheme in <String>['stash', 'surge', 'clash', 'sing-box']) {
        _expectParsed(
          '$scheme://import?url=https://sub.example/$scheme&name=$scheme',
          url: 'https://sub.example/$scheme',
          name: scheme,
        );
      }
    });

    test('accepts a Marten HTTPS push endpoint and rejects unsafe variants', () {
      const import = 'marten://import?url=https%3A%2F%2Fedge.example.net%2Fsub%2Ftoken-1&name=Alice';
      _expectParsed(
        '$import&push=${Uri.encodeComponent('https://edge.example.net/device/push')}',
        url: 'https://edge.example.net/sub/token-1',
        name: 'Alice',
        pushEndpoint: 'https://edge.example.net/device/push',
      );

      for (final push in <String>[
        'http://edge.example.net/device/push',
        'https://user:pass@edge.example.net/device/push',
        'https://edge.example.net/device/push?x=1',
        'https://edge.example.net/device/push#frag',
      ]) {
        expect(LinkParser.deep('$import&push=${Uri.encodeComponent(push)}'), isNull, reason: push);
      }
    });

    test('rejects unsupported schemes and malformed input', () {
      for (final input in <String>[
        'javascript:alert("x")',
        'file:///tmp/malformed.json',
        'legacy://import?url=https://sub.example/abc',
        'foo://bar',
        '',
        'not a uri',
      ]) {
        expect(LinkParser.deep(input), isNull, reason: input);
      }
    });
  });

  group('registered link protocols', () {
    test('keeps the Marten app protocol and TURNcoat link protocol registered', () {
      expect(LinkParser.protocols, contains('marten'));
      expect(LinkParser.protocols, isNot(contains('legacy')));
      expect(LinkParser.protocols, contains('turncoat'));
    });

    test('registers every supported import wrapper', () {
      final wrappers = <String>{
        'hiddify',
        'happ',
        'incy',
        'icny',
        'streisand',
        'v2box',
        'shadowrocket',
        'stash',
        'surge',
        'loon',
        'quantumult-x',
        'flclashx',
        'koala-clash',
        'prizrak-box',
        'sub',
      };

      expect(LinkParser.protocols, containsAll(wrappers));
    });

    test('keeps Android and Apple URL declarations aligned with parser protocols', () {
      final expected = LinkParser.protocols.toSet();

      expect(_androidSchemes(), expected);
      expect(_plistSchemes('ios/Runner/Info.plist'), expected);
      expect(_plistSchemes('macos/Runner/Info.plist'), expected);
    });

    test('registers added desktop schemes in all supported package formats', () {
      const added = <String>{'flclashx', 'koala-clash', 'prizrak-box'};

      expect(_windowsSchemes('windows/packaging/msix/make_config.yaml'), containsAll(added));
      expect(_appDataSchemes('linux/packaging/app.marten.client.appdata.xml'), containsAll(added));
      expect(_yamlSchemes('linux/packaging/deb/make_config.yaml', 'supported_mime_type'), containsAll(added));
      expect(_yamlSchemes('linux/packaging/appimage/make_config.yaml', 'supported_mime_type'), containsAll(added));
    });
  });

  group('remote profile URL classification and manual parsing', () {
    test('accepts HTTPS profile URLs and rejects non-remote payload schemes', () {
      expect(LinkParser.isRemoteProfileUrl('https://sub.example/abc'), isTrue);
      for (final input in <String>['vless://example.com/path', 'file:///tmp/config.json', 'javascript:alert(1)']) {
        expect(LinkParser.isRemoteProfileUrl(input), isFalse, reason: input);
      }
    });

    test('keeps manual HTTPS imports and local JSON content on their separate paths', () {
      final remote = LinkParser.parse('https://edge.example.net/sub/token-1');

      expect(remote, isNotNull);
      expect(remote!.url, 'https://edge.example.net/sub/token-1');
      expect(LinkParser.parse('{"outbounds":[]}'), isNull);
    });

    test('rejects unsafe content and Happ crypto wrappers in the parse flow', () {
      for (final input in <String>[
        'javascript:alert("x")',
        'file:///tmp/malformed.json',
        'happ://crypto/https://sub.example/crypto',
        'happ://crypt/https://sub.example/crypto',
      ]) {
        expect(LinkParser.parse(input), isNull, reason: input);
      }
    });

    test('leaves a malformed TURNcoat URI for local import handling without throwing', () {
      expect(() => LinkParser.parse('turncoat://@@@@'), returnsNormally);
      expect(LinkParser.parse('turncoat://@@@@'), isNull);
    });
  });

  group('base64 payload decoding', () {
    test('decodes padded standard base64 and unpadded base64url', () {
      expect(safeDecodeBase64(_base64('https://sub.example/base')), 'https://sub.example/base');
      expect(safeDecodeBase64(_base64Url('https://sub.example/base64url')), 'https://sub.example/base64url');
    });

    test('returns malformed TURNcoat input unchanged instead of throwing', () {
      expect(() => safeDecodeBase64('turncoat://@@@@'), returnsNormally);
      expect(safeDecodeBase64('turncoat://@@@@'), 'turncoat://@@@@');
    });
  });
}
