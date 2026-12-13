import 'dart:async';

import 'package:flutter/services.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:marten/utils/platform_utils.dart';

enum PrivateDnsMode {
  hostname,
  automatic,
  off,
  unsupported,
  unknown;

  static PrivateDnsMode fromNative(Object? value) => switch (value) {
    'hostname' => hostname,
    'automatic' => automatic,
    'off' => off,
    'unsupported' => unsupported,
    _ => unknown,
  };
}

final privateDnsModeReaderProvider = Provider<Future<PrivateDnsMode> Function()>(
  (ref) => const AndroidPrivateDns().readMode,
);

class AndroidPrivateDns {
  const AndroidPrivateDns({this.channel = const MethodChannel('app.marten.client/method')});

  final MethodChannel channel;

  Future<PrivateDnsMode> readMode() async {
    if (!PlatformUtils.isAndroid) return PrivateDnsMode.unsupported;
    try {
      final value = await channel.invokeMethod<Object?>('get_private_dns_mode').timeout(const Duration(seconds: 2));
      return PrivateDnsMode.fromNative(value);
    } catch (_) {
      // An optional warning must never block choosing a routing mode.
      return PrivateDnsMode.unknown;
    }
  }
}
