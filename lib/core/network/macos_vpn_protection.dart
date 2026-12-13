import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

final macosVpnProtection = MacOSVpnProtection();

class MacOSVpnProtection extends ChangeNotifier {
  static const channel = MethodChannel('app.marten.client/desktop_vpn');
  static const _timeout = Duration(seconds: 6);

  bool? _armed;
  bool _releaseAvailable = false;
  int _revision = 0;

  bool get isArmed => Platform.isMacOS && _armed == true;
  bool get canDisableProtection => Platform.isMacOS && _releaseAvailable;

  void _update(bool? armed, {required bool mayHaveArmed}) {
    final releaseAvailable = armed != false && (armed == true || _releaseAvailable || mayHaveArmed);
    if (_armed == armed && _releaseAvailable == releaseAvailable) return;
    _armed = armed;
    _releaseAvailable = releaseAvailable;
    notifyListeners();
  }

  Future<bool> refresh({bool mayHaveArmed = false}) async {
    if (!Platform.isMacOS) return true;
    final revision = ++_revision;
    var state = -1;
    try {
      state = await channel.invokeMethod<int>('protectionState').timeout(_timeout) ?? -1;
    } catch (_) {
      // An unreachable helper cannot prove that the kernel released the filter.
    }
    if (revision != _revision) return false;
    _update(switch (state) {
      0 => false,
      1 => true,
      _ => null,
    }, mayHaveArmed: mayHaveArmed);
    return state == 0 || state == 1;
  }

  Future<bool> release() async {
    if (!Platform.isMacOS) return true;
    final revision = ++_revision;
    try {
      final success = await channel.invokeMethod<bool>('releaseProtection').timeout(_timeout);
      if (revision != _revision) return false;
      if (success == true) {
        _update(false, mayHaveArmed: false);
        return true;
      }
    } catch (_) {
      if (revision != _revision) return false;
    }
    _update(null, mayHaveArmed: true);
    return false;
  }
}
