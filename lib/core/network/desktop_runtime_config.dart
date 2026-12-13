import 'dart:ffi';

import 'package:ffi/ffi.dart';

bool matchesDesktopRuntimeConfig(DynamicLibrary library, String path, String? selectedTag, String? optionsJson) {
  try {
    final matches = library
        .lookupFunction<
          Int32 Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>),
          int Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>)
        >('desktopRuntimeConfigMatches');
    return using((arena) {
      return matches(
            path.toNativeUtf8(allocator: arena),
            (selectedTag ?? '').toNativeUtf8(allocator: arena),
            (optionsJson ?? '').toNativeUtf8(allocator: arena),
          ) ==
          1;
    });
  } catch (_) {
    return false;
  }
}
