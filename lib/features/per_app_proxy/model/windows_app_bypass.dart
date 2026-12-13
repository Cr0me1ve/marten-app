import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// Explicit executable identities, never process names, directories or patterns.
abstract final class WindowsAppBypass {
  static const maxEntries = 256;
  static const maxPathLength = 32767;

  static String? normalizePath(String input) {
    var value = input.replaceAll('/', r'\');
    if (value.startsWith('\\\\?\\UNC\\')) {
      value = '\\\\${value.substring(8)}';
    } else if (value.startsWith('\\\\?\\')) {
      value = value.substring(4);
    }
    final drivePath = RegExp(r'^[a-zA-Z]:\\').hasMatch(value);
    final uncPath = value.startsWith(r'\\') && !value.startsWith('\\\\.\\');
    if ((!drivePath && !uncPath) || value.length > maxPathLength) return null;
    final tail = drivePath ? value.substring(3) : value.substring(2);
    final parts = tail.split(r'\');
    if (parts.length < (drivePath ? 1 : 3) ||
        parts.any(
          (part) =>
              part.isEmpty || part.endsWith(' ') || part.endsWith('.') || RegExp(r'[<>:"|?*\x00-\x1f]').hasMatch(part),
        )) {
      return null;
    }
    value = p.windows.normalize(value);
    final name = p.windows.basename(value).toLowerCase();
    if (!name.endsWith('.exe') || name == 'marten.exe' || name == 'martencli.exe') return null;
    if (Platform.isWindows && p.windows.equals(value, Platform.resolvedExecutable)) return null;
    return value;
  }

  static List<String> normalizePaths(Iterable<String> input) {
    final seen = <String>{};
    final result = <String>[];
    for (final raw in input) {
      final value = normalizePath(raw);
      if (value == null) throw const FormatException('Invalid executable path');
      if (seen.add(value.toLowerCase())) result.add(value);
      if (result.length > maxEntries) throw const FormatException('Too many executable paths');
    }
    return result;
  }

  static List<String> decode(String input) {
    try {
      final decoded = jsonDecode(input);
      if (decoded is! List || decoded.any((value) => value is! String)) {
        throw const FormatException('Invalid executable list');
      }
      return normalizePaths(decoded.cast<String>());
    } catch (_) {
      // JSON decoder errors can otherwise embed the private source string.
      throw const FormatException('Invalid executable list');
    }
  }

  static String encode(List<String> paths) => jsonEncode(normalizePaths(paths));
}
