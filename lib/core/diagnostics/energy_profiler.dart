import 'dart:async';
import 'dart:developer' as developer;
import 'dart:io';

import 'package:flutter/services.dart';

/// Only hands the existing authenticated loopback VM service to the separate
/// native diagnostic process. No profile RPC, polling or decoding runs in Dart.
class DartEnergyProfiler {
  static const enabled = bool.fromEnvironment('energy_profiling');
  static bool _started = false;

  static void start(Directory workingDirectory) {
    if (!enabled || !Platform.isAndroid || _started) return;
    _started = true;
    Timer(const Duration(seconds: 15), () {
      unawaited(_register(workingDirectory));
    });
  }

  static Future<void> _register(Directory workingDirectory) async {
    try {
      final uri = (await developer.Service.getInfo()).serverUri;
      if (uri == null ||
          !uri.isScheme('http') ||
          !(uri.host == '127.0.0.1' || uri.host == '::1' || uri.host == 'localhost')) {
        final directory = Directory('${workingDirectory.path}/energy-profiles-v3');
        await directory.create(recursive: true);
        await File(
          '${directory.path}/dart-status.txt',
        ).writeAsString('MARTEN_PROFILE schema=3 source=dart outcome=vm_unavailable\n');
        return;
      }
      await const MethodChannel('app.marten/energy_profiler').invokeMethod<void>('registerVm', uri.toString());
    } catch (_) {
      // A unavailable diagnostic source never changes VPN/application state.
    }
  }
}

String summarizeDartCpuSamples(Map<String, dynamic> profile) {
  final functions = (profile['functions'] as List?) ?? const [];
  final samples = (profile['samples'] as List?) ?? const [];
  final names = <int, String>{};
  String nameAt(int index) => names.putIfAbsent(index, () {
    final entry = functions[index];
    final f = entry is Map ? entry : const {};
    final function = f['function'] is Map ? f['function'] as Map : const {};
    final owner = function['owner'] is Map ? function['owner'] as Map : const {};
    final name = safeDartProfileSymbol(function['name'] as String? ?? 'unknown');
    if ((owner['type'] == '@Class' || owner['type'] == '@Function') && owner['name'] is String) {
      return '${safeDartProfileSymbol(owner['name'] as String)}::$name';
    }
    return name;
  });
  final rows = <({String name, int flat, int inclusive})>[];
  for (var index = 0; index < functions.length; index++) {
    final entry = functions[index];
    final f = entry is Map ? entry : const {};
    final flat = (f['exclusiveTicks'] as num?)?.toInt() ?? 0;
    final inclusive = (f['inclusiveTicks'] as num?)?.toInt() ?? 0;
    if (flat == 0 && inclusive == 0) continue;
    rows.add((name: nameAt(index), flat: flat, inclusive: inclusive));
  }
  rows.sort((a, b) => b.inclusive.compareTo(a.inclusive));
  final count = (profile['sampleCount'] as num?)?.toInt() ?? samples.length;
  final out = StringBuffer(
    'DART_CPU outcome=${count > 0 ? 'ready' : 'no_samples'} samples=$count period_us=${profile['samplePeriod'] is num ? profile['samplePeriod'] : -1} returned_interval_us=${profile['timeExtentMicros'] is num ? profile['timeExtentMicros'] : -1} scope=dart_isolate_cpu unknown_native_frames_explicit=true\n',
  );
  for (final row in rows.take(40)) {
    final flatPct = count > 0 ? 100 * row.flat / count : 0.0;
    final inclusivePct = count > 0 ? 100 * row.inclusive / count : 0.0;
    out.writeln(
      'FUNCTION flat_samples=${row.flat} inclusive_samples=${row.inclusive} symbol=${row.name} flat_pct=${flatPct.toStringAsFixed(2)} inclusive_pct=${inclusivePct.toStringAsFixed(2)}',
    );
  }
  final chains = <String, int>{};
  for (final sample in samples) {
    if (sample is! Map || sample['stack'] is! List) continue;
    final chain = (sample['stack'] as List)
        .take(24)
        .map((index) => index is int && index >= 0 && index < functions.length ? nameAt(index) : 'unknown')
        .join(' <- ');
    chains[chain] = (chains[chain] ?? 0) + 1;
  }
  final sorted = chains.entries.toList()..sort((a, b) => b.value.compareTo(a.value));
  for (final chain in sorted.take(30)) {
    out.writeln('STACK samples=${chain.value} frames=${chain.key}');
  }
  return out.toString();
}

String safeDartProfileSymbol(String name) {
  // Function identities only; remove paths, URIs, VM IDs and dynamic labels.
  if (name.contains('[Native]') || name.contains('/data/') || name.contains('/apex/') || name.contains('/system/')) {
    return 'unresolved_native_frame';
  }
  if (name.startsWith('/') ||
      name.contains('/Users/') ||
      name.contains('/home/') ||
      name.contains('0x') ||
      name.contains(r'\')) {
    return 'unknown_frame';
  }
  if (name.contains('://') || name.contains('@') || name.contains('token=')) return 'unknown';
  final safe = name.replaceAll('.', '::').replaceAll(RegExp(r'[^a-zA-Z0-9_:$<>/()-]'), '_');
  return safe.length <= 240 ? safe : safe.substring(0, 240);
}
