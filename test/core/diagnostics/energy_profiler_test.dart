import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:marten/core/diagnostics/energy_profiler.dart';

void main() {
  test('the default Flutter build does not turn on energy profiling', () {
    expect(DartEnergyProfiler.enabled, isFalse);
  });

  test('Dart registers the existing VM endpoint without fetching profile tables', () {
    final source = File('lib/core/diagnostics/energy_profiler.dart').readAsStringSync();

    expect(source, contains("MethodChannel('app.marten/energy_profiler')"));
    expect(source, contains("invokeMethod<void>('registerVm', uri.toString())"));
    expect(source, contains("energy-profiles-v3"));
    expect(source, contains('MARTEN_PROFILE schema=3'));
    expect(source, isNot(contains("package:vm_service/")));
    for (final request in ['getCpuSamples(', 'getVM(', 'getMemoryUsage(', 'setFlag(']) {
      expect(source, isNot(contains(request)), reason: request);
    }
  });

  test('Android VM starts with a bounded 600 second sample ring before launch', () {
    final source = File('android/app/src/main/kotlin/app/marten/client/MainActivity.kt').readAsStringSync();
    final flags = source.indexOf('intent.putExtra("dart-flags"');
    final launch = source.indexOf('super.onCreate(savedInstanceState)');

    expect(source, contains('if (BuildConfig.ENERGY_DIAGNOSTICS)'));
    expect(source, contains('intent.putExtra("enable-dart-profiling",true)'));
    final flagMatch = RegExp(r'intent\.putExtra\("dart-flags",\s*"([^"]+)"\)').firstMatch(source);
    expect(flagMatch?.group(1), '--profile_period=10000,--sample-buffer-duration=600,--max_profile_depth=64');
    expect(flagMatch?.group(1), isNot(contains('--profiler')));
    expect(flags, greaterThanOrEqualTo(0));
    expect(launch, greaterThan(flags));
  });

  group('summarizeDartCpuSamples', () {
    test('reports bounded function and stack samples using sanitized symbols only', () {
      final profile = <String, dynamic>{
        'sampleCount': 3,
        'samplePeriod': 1000,
        'timeExtentMicros': 2500,
        'isolateId': 'isolates/secret-isolate-id',
        'privateObject': {'objectId': 'objects/secret-object-id', 'contents': 'private object value'},
        'functions': [
          {
            'function': {
              'name': 'package:features/home.dart::buildHome',
              'vmName': 'secret-vm-symbol',
              'uri': 'file:///private/users/kirill/home.dart',
            },
            'exclusiveTicks': 1,
            'inclusiveTicks': 8,
            'functionId': 'functions/private-id',
          },
          {
            'function': {'name': 'RenderObject.layout', 'uri': 'https://private.example.test/token?token=secret'},
            'exclusiveTicks': 2,
            'inclusiveTicks': 5,
            'objectValue': 'do not export',
          },
          {
            'function': {'name': 'https://private.example.test/path?access_token=secret'},
            'exclusiveTicks': 0,
            'inclusiveTicks': 3,
          },
          {
            'function': {'name': 'download token=private-secret'},
            'exclusiveTicks': 0,
            'inclusiveTicks': 2,
          },
        ],
        'samples': [
          {
            'stack': [0, 1],
            'isolateId': 'private-isolate',
            'timestamp': 99,
          },
          {
            'stack': [0, 1],
            'objectId': 'private-object',
          },
          {
            'stack': [2, 3],
          },
        ],
      };

      final summary = summarizeDartCpuSamples(profile);

      expect(
        summary,
        contains(
          'DART_CPU outcome=ready samples=3 period_us=1000 returned_interval_us=2500 scope=dart_isolate_cpu unknown_native_frames_explicit=true',
        ),
      );
      expect(
        summary,
        contains(
          'flat_samples=1 inclusive_samples=8 symbol=package:features/home::dart::buildHome flat_pct=33.33 inclusive_pct=266.67',
        ),
      );
      expect(
        summary,
        contains('flat_samples=2 inclusive_samples=5 symbol=RenderObject::layout flat_pct=66.67 inclusive_pct=166.67'),
      );
      expect(summary, contains('symbol=unknown'));
      for (final privateValue in [
        'secret-isolate-id',
        'secret-object-id',
        'private object value',
        'secret-vm-symbol',
        '/private/users',
        'private.example.test',
        'private-secret',
        'functions/private-id',
      ]) {
        expect(summary, isNot(contains(privateValue)), reason: privateValue);
      }
    });

    test('handles absent or malformed profile collections without exposing map values', () {
      expect(
        summarizeDartCpuSamples({'sampleCount': 0, 'functions': null, 'samples': null}),
        contains('outcome=no_samples samples=0'),
      );
      expect(
        summarizeDartCpuSamples({
          'functions': ['untrusted-private-value'],
          'samples': ['untrusted-private-sample'],
        }),
        isNot(contains('untrusted-private')),
      );
    });

    test('redacts native VM frames with install paths and raw PCs but keeps Dart symbols', () {
      final profile = <String, dynamic>{
        'sampleCount': 4,
        'functions': [
          {
            'function': {
              'name': '[Native] /data/app/~~private-install-id==/app.marten.client/lib/arm64/libflutter.so+0x7f1234',
            },
            'exclusiveTicks': 1,
            'inclusiveTicks': 4,
          },
          {
            'function': {'name': 'runtime entry /apex/com.android.runtime/lib64/libart.so 0xdeadbeef'},
            'exclusiveTicks': 1,
            'inclusiveTicks': 3,
          },
          {
            'function': {'name': 'package:features/home.dart::buildHome'},
            'exclusiveTicks': 2,
            'inclusiveTicks': 3,
          },
          {
            'function': {'name': '0x7ffeedcba987'},
            'exclusiveTicks': 0,
            'inclusiveTicks': 1,
          },
        ],
        'samples': [
          {
            'stack': [0, 2],
          },
          {
            'stack': [1, 2],
          },
          {
            'stack': [3, 2],
          },
        ],
      };

      final summary = summarizeDartCpuSamples(profile);

      expect(summary, contains('symbol=unresolved_native_frame'));
      expect(summary, contains('symbol=unknown_frame'));
      expect(summary, contains('symbol=package:features/home::dart::buildHome'));
      expect(summary, contains('frames=unresolved_native_frame <- package:features/home::dart::buildHome'));
      for (final privateValue in [
        '/data/app/',
        '/apex/',
        'private-install-id',
        'app.marten.client',
        'libflutter.so',
        'libart.so',
        '0x7f1234',
        '0xdeadbeef',
        '0x7ffeedcba987',
      ]) {
        expect(summary, isNot(contains(privateValue)), reason: privateValue);
      }
    });

    test('qualifies static owners and omits unreferenced zero-tick AOT symbols', () {
      final profile = <String, dynamic>{
        'sampleCount': 2,
        'samplePeriod': 1000,
        'timeExtentMicros': 1900,
        'functions': [
          {
            'function': {
              'name': 'build',
              'owner': {'type': '@Class', 'name': 'HomePage'},
            },
            'exclusiveTicks': 1,
            'inclusiveTicks': 2,
          },
          {
            'function': {
              'name': 'initialize',
              'owner': {'type': '@Function', 'name': 'package:features/home.dart'},
            },
            'exclusiveTicks': 1,
            'inclusiveTicks': 1,
          },
          {
            'function': {'name': 'zeroTickAotImplementation'},
            'exclusiveTicks': 0,
            'inclusiveTicks': 0,
          },
          {
            'function': {'name': 'file:///data/app/private-install/lib/aot.dart'},
            'exclusiveTicks': 0,
            'inclusiveTicks': 0,
          },
        ],
        'samples': [
          {
            'stack': [0],
          },
          {
            'stack': [1],
          },
        ],
      };

      final summary = summarizeDartCpuSamples(profile);

      expect(
        summary,
        contains(
          'DART_CPU outcome=ready samples=2 period_us=1000 returned_interval_us=1900 scope=dart_isolate_cpu unknown_native_frames_explicit=true',
        ),
      );
      expect(summary, contains('symbol=HomePage::build'));
      expect(summary, contains('symbol=package:features/home::dart::initialize'));
      expect(summary, isNot(contains('zeroTickAotImplementation')));
      expect(summary, isNot(contains('/data/app/')));
      expect(summary, isNot(contains('private-install')));
    });

    test('caps exported functions, stack frames, and per-profile identity data', () {
      final functions = List<Map<String, Object>>.generate(
        45,
        (index) => <String, Object>{
          'function': <String, String>{'name': 'package:features/task$index.dart::worker$index'},
          'exclusiveTicks': 1,
          'inclusiveTicks': index == 44 ? 1 : 100 - index,
        },
      );
      final sample = <String, Object>{'stack': List<int>.generate(functions.length, (index) => index)};

      final summary = summarizeDartCpuSamples({
        'sampleCount': 45,
        'samplePeriod': 1000,
        'timeExtentMicros': 44000,
        'isolateId': 'isolates/private-isolate-id',
        'functions': functions,
        'samples': <Map<String, Object>>[sample],
      });
      final lines = summary.split('\n');
      final functionRows = lines.where((line) => line.startsWith('FUNCTION ')).toList();
      final stackRows = lines.where((line) => line.startsWith('STACK ')).toList();

      expect(functionRows, hasLength(40));
      expect(stackRows, hasLength(1));
      expect('frames='.allMatches(stackRows.single).length, 1);
      expect(stackRows.single.split(' <- '), hasLength(24)); // The stack summary retains at most 24 frames.
      expect(summary, isNot(contains('private-isolate-id')));
      expect(summary, isNot(contains('worker44')));
      expect(summary, contains('unknown_native_frames_explicit=true'));
    });
  });
}
