import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';
import 'package:marten/core/network/desktop_runtime_config.dart';

abstract interface class WindowsVpnNative {
  bool get armed;
  void prepare();
  void release();
  bool matchesConfig(String path, String selectedTag, String optionsJson);
}

final windowsVpnProtection = WindowsVpnProtection(applies: Platform.isWindows, native: _WindowsVpnFfi());

enum WindowsVpnProtectionState { unknown, disarmed, armed }

class WindowsVpnProtectionIncomplete implements Exception {
  const WindowsVpnProtectionIncomplete();
}

/// Native policy is authoritative, including after a crash. Unknown policy is
/// treated as armed. Ordinary GUI networking must then use the loopback proxy:
/// the core and GUI share the same WFP application identity.
class WindowsVpnProtection extends ChangeNotifier {
  WindowsVpnProtection({required this.applies, required WindowsVpnNative native})
    : _native = native,
      _state = applies ? WindowsVpnProtectionState.unknown : WindowsVpnProtectionState.disarmed;
  final bool applies;
  final WindowsVpnNative _native;
  WindowsVpnProtectionState _state;
  bool _releaseAvailable = false;
  WindowsVpnProtectionState get state => _state;
  bool get isArmed => applies && _state == WindowsVpnProtectionState.armed;
  bool get requiresProxy => applies && _state != WindowsVpnProtectionState.disarmed;
  bool get canDisableProtection => requiresProxy && _releaseAvailable;

  void _setState(WindowsVpnProtectionState value, {bool needsRelease = false}) {
    final releaseAvailable =
        value != WindowsVpnProtectionState.disarmed &&
        (_releaseAvailable || value == WindowsVpnProtectionState.armed || needsRelease);
    if (_state == value && _releaseAvailable == releaseAvailable) return;
    _state = value;
    _releaseAvailable = releaseAvailable;
    notifyListeners();
  }

  bool refresh() {
    if (!applies) return true;
    try {
      _setState(_native.armed ? WindowsVpnProtectionState.armed : WindowsVpnProtectionState.disarmed);
      return true;
    } on WindowsVpnProtectionIncomplete {
      _setState(WindowsVpnProtectionState.unknown, needsRelease: true);
      return false;
    } catch (_) {
      _setState(WindowsVpnProtectionState.unknown);
      return false;
    }
  }

  void prepare() {
    if (!applies) return;
    _setState(isArmed ? WindowsVpnProtectionState.armed : WindowsVpnProtectionState.unknown, needsRelease: true);
    _native.prepare();
    _setState(WindowsVpnProtectionState.armed);
  }

  bool release() {
    if (!applies) return true;
    try {
      _native.release();
      _setState(_native.armed ? WindowsVpnProtectionState.armed : WindowsVpnProtectionState.disarmed);
      return !requiresProxy;
    } catch (_) {
      _setState(WindowsVpnProtectionState.unknown, needsRelease: true);
      return false;
    }
  }

  bool matchesConfig(String path, {String? selectedTag, String? optionsJson}) {
    if (!applies) return false;
    try {
      return _native.matchesConfig(path, selectedTag ?? '', optionsJson ?? '');
    } catch (_) {
      return false;
    }
  }
}

class _WindowsVpnFfi implements WindowsVpnNative {
  late final _library = DynamicLibrary.open('marten-core.dll');
  late final _state = _library.lookupFunction<Int32 Function(), int Function()>('desktopVpnProtectionState');
  late final _prepare = _library.lookupFunction<Pointer<Utf8> Function(), Pointer<Utf8> Function()>(
    'desktopPrepareVpnProtection',
  );
  late final _release = _library.lookupFunction<Pointer<Utf8> Function(), Pointer<Utf8> Function()>(
    'desktopReleaseVpnProtection',
  );
  late final _free = _library.lookupFunction<Void Function(Pointer<Utf8>), void Function(Pointer<Utf8>)>('freeString');
  @override
  bool get armed {
    final state = _state();
    if (state == -2) throw const WindowsVpnProtectionIncomplete();
    if (state < 0) throw StateError('Windows VPN protection state unavailable');
    return state != 0;
  }

  void _requireSuccess(Pointer<Utf8> Function() operation) {
    final result = operation();
    try {
      if (result == nullptr || result.toDartString().isNotEmpty) {
        throw StateError('Windows VPN protection operation failed');
      }
    } finally {
      if (result != nullptr) _free(result);
    }
  }

  @override
  void prepare() => _requireSuccess(_prepare);
  @override
  void release() => _requireSuccess(_release);
  @override
  bool matchesConfig(String path, String selectedTag, String optionsJson) =>
      matchesDesktopRuntimeConfig(_library, path, selectedTag, optionsJson);
}
