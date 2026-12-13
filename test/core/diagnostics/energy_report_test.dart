import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:marten/core/diagnostics/energy_report.dart';

void main() {
  group('buildEnergyReport', () {
    test('uses schema 3, separates process scopes, and excludes invalid or duplicate intervals', () {
      const appOrdinary =
          'MARTEN_ENERGY schema=3 process=app sample=interval cpu_delta_ms=100 window_ms=1000 awake_ms=800 ordinary_window=true interactive=false sampler_cpu_us=20 rss_kb=200 uid_rx_bytes=100 uid_tx_bytes=200 battery_percent=91';
      final log = [
        appOrdinary,
        appOrdinary, // Same log line must be counted once.
        'MARTEN_ENERGY schema=3 process=app sample=interval cpu_delta_ms=40 window_ms=500 awake_ms=300 ordinary_window=false interactive=true sampler_cpu_us=3 rss_kb=220',
        'MARTEN_ENERGY schema=3 process=core sample=interval cpu_delta_ms=20 window_ms=1000 awake_ms=1000 ordinary_window=true interactive=true sampler_cpu_us=4 rss_kb=400',
        'MARTEN_ENERGY schema=3 process=diagnostics sample=interval cpu_delta_ms=5 window_ms=1000 awake_ms=900 ordinary_window=false interactive=true sampler_cpu_us=1 rss_kb=100',
        'MARTEN_ENERGY schema=1 process=app sample=interval cpu_delta_ms=500 window_ms=1000 awake_ms=1000 ordinary_window=true',
        'MARTEN_ENERGY schema=3 process=app sample=baseline cpu_delta_ms=700 window_ms=1000 awake_ms=1000 ordinary_window=true',
        'MARTEN_ENERGY schema=3 process=app sample=interval cpu_delta_ms=-4 window_ms=1000 awake_ms=1000 ordinary_window=true',
        'MARTEN_ENERGY schema=3 process=core sample=interval cpu_delta_ms=300 awake_ms=1000 ordinary_window=true',
        'MARTEN_ENERGY schema=3 process=core sample=interval cpu_delta_ms=600 window_ms=500 awake_ms=501 ordinary_window=true',
        'MARTEN_PROFILER_WORK schema=3 outcome=complete cpu_ms=3 loopback_rx_bytes=2048 loopback_tx_bytes=128',
      ].join('\n');

      final report = buildEnergyReport(log, {
        'core-self-check.txt': utf8.encode(
          'MARTEN_PROFILE_SELF_CHECK outcome=passed samples=4 calibration_cpu_ms=200\n',
        ),
        'core-report-0.txt': utf8.encode('''
MARTEN_PROFILE schema=3 process=core segment=0 duration_ms=20000 calibration_window=true sampled_cpu_ms=20
CPU APPLICATION FUNCTION PROFILE
FUNCTION flat=0 inclusive=0 symbol=pkg::ordinaryWorker source=worker.go:20
CPU PROFILER FUNCTION PROFILE
FUNCTION flat=20 inclusive=20 symbol=marten-core/platform/mobile::energyProfileCalibration source=energy_capture.go:40
'''),
      }, russian: false);

      expect(
        _summary(report, 'app'),
        contains(
          'intervals=2 ordinary_intervals=1 ordinary_cpu_ms=100 ordinary_wall_ms=1000 ordinary_awake_ms=800 affected_cpu_ms=40 total_cpu_ms=140 peak_rss_kb=220 total_wall_ms=1500 total_awake_ms=1100 diagnostic_thread_cpu_us=0 sampler_cpu_us=23 shared_overhead=unassigned',
        ),
      );
      expect(
        _summary(report, 'core'),
        contains(
          'intervals=2 ordinary_intervals=2 ordinary_cpu_ms=620 ordinary_wall_ms=1500 ordinary_awake_ms=1500 affected_cpu_ms=0 total_cpu_ms=620 peak_rss_kb=400 total_wall_ms=1500 total_awake_ms=1500 diagnostic_thread_cpu_us=0 sampler_cpu_us=4 shared_overhead=unassigned awake_clock_skew_intervals=1 awake_unavailable_intervals=0',
        ),
      );
      expect(
        _summary(report, 'diagnostics'),
        contains(
          'intervals=1 ordinary_intervals=0 ordinary_cpu_ms=0 ordinary_wall_ms=0 ordinary_awake_ms=0 affected_cpu_ms=5 total_cpu_ms=5 peak_rss_kb=100 total_wall_ms=1000 total_awake_ms=900 diagnostic_thread_cpu_us=0 sampler_cpu_us=1 shared_overhead=unassigned',
        ),
      );
      expect(report, contains('Legacy records without diagnostic separation excluded: 1.'));
      expect(report, contains('Operations: 1, unavailable: 0. Separate-process operation CPU: 0.003 s'));
      expect(report, contains('already included in its process total'));
      expect(report, contains('Screen-off: 12.50% of one CPU; screen state is observed at interval end'));
      expect(report, contains('unknown shared costs are not subtracted'));
      expect(report, contains('Shared GC and recording effects remain unseparated'));
      expect(report, contains('History and coverage'));
      expect(report, contains('rotation_gap_us measures this gap; dropped_segments counts lost segments'));
      expect(report, contains('History retains up to 16 MiB per source'));
      expect(report, isNot(contains('energyProfileCalibration')));
      expect(report, isNot(contains('calibration_cpu_ms=200')));
      expect(report, isNot(contains('battery_percent')));
      expect(report, isNot(contains('uid_rx_bytes=300')));
      expect(report, isNot(contains('total_cpu_ms=160')));
    });

    test('ranks recorded CPU self cost and omits calibration and allocation profile rows', () {
      const cpuReport = '''
MARTEN_PROFILE schema=3 process=core outcome=complete end_ms=20
CPU APPLICATION FUNCTION PROFILE
FUNCTION flat=20 inclusive=80 symbol=pkg::fastWorker source=worker.go:20 flat_pct=20.00 inclusive_pct=80.00
FUNCTION flat=40 inclusive=60 symbol=pkg::hotSelf source=hot.go:2 flat_pct=40.00 inclusive_pct=60.00
FUNCTION flat=0 inclusive=999 symbol=pkg::inclusiveOnly source=stack.go:4 flat_pct=0.00 inclusive_pct=999.00
CPU PROFILER FUNCTION PROFILE
FUNCTION flat=100 inclusive=100 symbol=marten-core/platform/mobile::energyProfileCalibration source=energy_capture.go:40
PROFILE kind=allocs scope=cumulative
FUNCTION flat=900000 inclusive=900000 symbol=pkg::allocationOnly source=alloc.go:5
CORE_CPU_COVERAGE total_sampled_cpu_ms=10 unresolved_leaf_cpu_ms=2 explicit_profiler_cpu_ms=1
''';
      final profiles = {
        'core-status.txt': utf8.encode('MARTEN_PROFILE schema=3 process=core outcome=ready\n'),
        'core-report-peak.txt': utf8.encode(cpuReport),
      };

      final report = buildEnergyReport('', profiles, russian: false);

      final fast = report.indexOf('symbol=pkg::hotSelf');
      final worker = report.indexOf('symbol=pkg::fastWorker');
      expect(fast, greaterThan(0));
      expect(worker, greaterThan(fast), reason: 'function rows should be sorted by flat self CPU');
      expect(report, isNot(contains('pkg::inclusiveOnly')));
      expect(report, isNot(contains('energyProfileCalibration')));
      expect(report, isNot(contains('pkg::allocationOnly')));
      expect(report, contains('unresolved_leaf_cpu_ms=2 explicit_profiler_cpu_ms=1'));
      expect(report, contains('Ranked by function self cost within the recorded window'));
    });

    test('keeps all process CPU while showing diagnostic-thread and sampler cost separately', () {
      final log = [
        'MARTEN_ENERGY schema=3 process=app sample=interval cpu_delta_ms=100 window_ms=1000 awake_ms=900 ordinary_window=true interactive=true sampler_cpu_us=100 rss_kb=100 thread_diagnostics_ticks=10 tick_hz=100',
        'MARTEN_ENERGY schema=3 process=app sample=interval cpu_delta_ms=50 window_ms=1000 awake_ms=850 ordinary_window=false interactive=false sampler_cpu_us=100 rss_kb=110 thread_diagnostics_ticks=5 tick_hz=100',
        'MARTEN_ENERGY schema=3 process=core sample=interval cpu_delta_ms=60 window_ms=1000 awake_ms=1000 ordinary_window=false interactive=true sampler_cpu_us=50 rss_kb=120 thread_diagnostics_ticks=20 tick_hz=100',
        'MARTEN_ENERGY schema=3 process=diagnostics sample=interval cpu_delta_ms=40 window_ms=1000 awake_ms=900 ordinary_window=false interactive=true sampler_cpu_us=25 rss_kb=130 thread_diagnostics_ticks=30 tick_hz=100',
        'MARTEN_PROFILER_WORK schema=3 outcome=complete kind=dart_fetch cpu_ms=7 target_rpc_cpu_upper_bound_ms=9 loopback_rx_bytes=1000 loopback_tx_bytes=100',
      ].join('\n');

      final report = buildEnergyReport(log, const {}, russian: false);

      expect(
        _summary(report, 'app'),
        contains(
          'total_cpu_ms=150 peak_rss_kb=110 total_wall_ms=2000 total_awake_ms=1750 diagnostic_thread_cpu_us=150000 sampler_cpu_us=200',
        ),
      );
      expect(
        _summary(report, 'app'),
        contains('ordinary_cpu_ms=100 ordinary_wall_ms=1000 ordinary_awake_ms=900 affected_cpu_ms=50 total_cpu_ms=150'),
      );
      expect(
        _summary(report, 'core'),
        contains('total_cpu_ms=60 peak_rss_kb=120 total_wall_ms=1000 total_awake_ms=1000'),
      );
      expect(
        _summary(report, 'diagnostics'),
        contains('total_cpu_ms=40 peak_rss_kb=130 total_wall_ms=1000 total_awake_ms=900'),
      );
      expect(report, contains('Dedicated diagnostic threads: 0.150 s CPU (included in total'));
      expect(report, contains('Measured lightweight sampler: 0.000 s thread CPU'));
      expect(report, contains('Shared GC and recording effects remain unseparated'));
      expect(report, contains('Separate-process operation CPU: 0.007 s (already included in its process total)'));
      expect(
        report,
        contains('Interface CPU during 1 fetches: 0.009 s. This upper bound includes concurrent ordinary work'),
      );
      expect(report, isNot(contains('total_cpu_ms=157')));
    });

    test('counts CPU across generations while clamping tiny awake skew and invalidating incomplete awake totals', () {
      const validGenerationOne =
          'MARTEN_ENERGY schema=3 process=app sample=interval generation=1 cpu_delta_ms=100 window_ms=1000 awake_ms=800 ordinary_window=true interactive=true';
      const validGenerationTwo =
          'MARTEN_ENERGY schema=3 process=app sample=interval generation=2 cpu_delta_ms=100 window_ms=1000 awake_ms=800 ordinary_window=true interactive=true';
      final log = [
        validGenerationOne,
        validGenerationTwo,
        validGenerationTwo, // Exact duplicate across concatenated logs is counted once.
        'MARTEN_ENERGY schema=3 process=app sample=interval generation=2 cpu_delta_ms=10 window_ms=500 awake_ms=501 ordinary_window=false interactive=false',
        'MARTEN_ENERGY schema=3 process=app sample=interval generation=3 cpu_delta_ms=11 window_ms=400 awake_ms=402 ordinary_window=false interactive=false',
        'MARTEN_ENERGY schema=3 process=app sample=interval generation=4 cpu_delta_ms=12 window_ms=300 awake_ms=303 ordinary_window=false interactive=true',
        'MARTEN_ENERGY schema=3 process=app sample=interval generation=5 cpu_delta_ms=13 window_ms=200 ordinary_window=false interactive=false',
        'MARTEN_ENERGY schema=3 process=app sample=interval generation=6 cpu_delta_ms=14 window_ms=100 awake_ms=-1 ordinary_window=false interactive=true',
      ].join('\n');

      final report = buildEnergyReport(log, const {}, russian: false);
      final appSummary = _summary(report, 'app');

      expect(
        appSummary,
        contains(
          'intervals=7 ordinary_intervals=2 ordinary_cpu_ms=200 ordinary_wall_ms=2000 ordinary_awake_ms=1600 affected_cpu_ms=60 total_cpu_ms=260',
        ),
      );
      expect(appSummary, contains('total_wall_ms=3500 total_awake_ms=2500'));
      expect(appSummary, contains('awake_clock_skew_intervals=2 awake_unavailable_intervals=3'));
      expect(report, contains('Awake clock corrections: 2; intervals without a reliable awake duration: 3.'));
      expect(
        report.split('\n').singleWhere((line) => line.startsWith('All intervals:')),
        contains('unavailable'),
        reason: 'an incomplete denominator must not produce an awake percentage from only the valid subset',
      );
      expect(
        report.split('\n').singleWhere((line) => line.startsWith('Screen-off:')),
        contains('unavailable'),
        reason: 'screen-off awake percentage must be unavailable when one of its intervals has invalid awake time',
      );
    });

    test('shows explicit no sample and unresolved coverage status in both languages', () {
      final profiles = {
        'dart-status.txt': utf8.encode('MARTEN_PROFILE schema=3 source=dart outcome=no_samples samples=0\n'),
        'core-report-0.txt': utf8.encode('''
MARTEN_PROFILE schema=3 process=core outcome=complete end_ms=100
CPU FUNCTION PROFILE
CORE_CPU_COVERAGE total_sampled_cpu_ms=4 unresolved_leaf_cpu_ms=4 explicit_profiler_cpu_ms=0
'''),
      };

      final russian = buildEnergyReport('', profiles);
      final english = buildEnergyReport('', profiles, russian: false);

      expect(russian, contains('Итог пока не готов'));
      expect(russian, contains('outcome=no_samples samples=0'));
      expect(russian, contains('unresolved_leaf_cpu_ms=4'));
      expect(russian, contains('ещё нет полного измеренного интервала'));
      expect(english, contains('Summary pending: no complete measured interval yet'));
      expect(english, contains('outcome=no_samples samples=0'));
      expect(english, contains('unresolved_leaf_cpu_ms=4'));
      expect(english, contains('Measurements not available yet.'));
      expect(english, contains('Marten — energy use report'));
    });

    test('reports JVMTI ART functions and explicit sampling coverage with CPU totals', () {
      const logs = '''
MARTEN_ENERGY schema=3 process=app sample=interval cpu_delta_ms=40 window_ms=1000 awake_ms=900 ordinary_window=true interactive=true
MARTEN_ENERGY schema=3 process=core sample=interval cpu_delta_ms=60 window_ms=1000 awake_ms=900 ordinary_window=true interactive=true
''';
      final profiles = {
        'art-status.txt': utf8.encode(
          'MARTEN_PROFILE schema=3 source=art outcome=recording continuous=true format=jvmti_kernel_cpu sampling_interval_us=100000 rotation_seconds=60\n',
        ),
        'art-report-0.txt': utf8.encode('''
MARTEN_PROFILE schema=3 process=app source=art start_ms=100 end_ms=200 rotation_gap_us=0 dropped_segments=0 continuous=true sampling_interval_us=100000 decoder_process=diagnostics
ART_PROFILE outcome=ready clock=thread_cpu_kernel records=40 total_observed_us=900000 format=jvmti_kernel_cpu scope=sampled_java_and_native_entry_frames
ART_COVERAGE polls=80 unmapped_thread_observations=2 ended_thread_observations=3 cpu_read_failures=1 unresolved_cpu_us=50000 dropped_entries=0 cpu_tick_us=10000 attribution=interval_cpu_weighted_stack native_unattached=unavailable
FUNCTION flat_us=900000 inclusive_us=900000 symbol=app/marten/client/bg/HotWorker::artProfilerCpuWork
'''),
        'art-report-peak.txt': utf8.encode('''
MARTEN_PROFILE schema=3 process=app source=art start_ms=1 end_ms=2
ART_PROFILE outcome=ready records=99 total_observed_us=999999
FUNCTION flat_us=999999 inclusive_us=999999 symbol=legacyTraceWorker
'''),
        'core-report-peak.txt': utf8.encode('''
MARTEN_PROFILE schema=3 process=core outcome=complete end_ms=100
CPU FUNCTION PROFILE
FUNCTION flat=60 inclusive=60 symbol=pkg::coreWorker source=worker.go:20
'''),
        'dart-report-peak.txt': utf8.encode('''
MARTEN_PROFILE schema=3 source=dart outcome=ready end_ms=100
CPU FUNCTION PROFILE
FUNCTION flat=40 inclusive=40 symbol=app::dartWorker source=worker.dart:20
'''),
      };

      final english = buildEnergyReport(logs, profiles, russian: false);
      final russian = buildEnergyReport(logs, profiles);

      expect(
        english,
        contains('ART: Java/Kotlin stacks are weighted by kernel thread CPU counters at 100 ms intervals.'),
      );
      expect(russian, contains('ART: Java/Kotlin-стеки взвешены по CPU потока из счётчиков ядра с шагом 100 мс.'));
      for (final report in [english, russian]) {
        expect(report, contains('format=jvmti_kernel_cpu'));
        expect(report, contains('unmapped_thread_observations=2'));
        expect(report, contains('ended_thread_observations=3'));
        expect(report, contains('cpu_read_failures=1'));
        expect(report, contains('unresolved_cpu_us=50000'));
        expect(report, contains('native_unattached=unavailable'));
        expect(report, contains('symbol=app/marten/client/bg/HotWorker::artProfilerCpuWork'));
        expect(
          report,
          isNot(contains('legacyTraceWorker')),
          reason: 'a stale peak from the legacy trace format must not override the live JVMTI format',
        );
        expect(report, contains('symbol=pkg::coreWorker'));
        expect(report, contains('symbol=app::dartWorker'));
        expect(_summary(report, 'app'), contains('total_cpu_ms=40'));
        expect(_summary(report, 'core'), contains('total_cpu_ms=60'));
      }
    });

    test('prints only static safe function rows and status fields, not arbitrary private values', () {
      final profiles = {
        'core-status.txt': utf8.encode(
          'MARTEN_PROFILE schema=3 process=core outcome=ready username=private-user path=/Users/example-user/private-build\n',
        ),
        'core-report-0.txt': utf8.encode('''
MARTEN_PROFILE schema=3 process=core outcome=complete end_ms=100
CPU FUNCTION PROFILE
FUNCTION flat=2 inclusive=2 symbol=/Users/example-user/private-build/worker source=/private/tree/worker.go:2 password=private-password
FUNCTION flat=3 inclusive=3 symbol=pkg::safeWorker source=worker.go:3 private_field=secret-field
'''),
      };

      final report = buildEnergyReport('', profiles);

      expect(report, contains('symbol=pkg::safeWorker'));
      for (final privateValue in [
        'private-user',
        '/Users/',
        '/private/',
        'private-build',
        'private-password',
        'secret-field',
        'username=',
        'private_field=',
      ]) {
        expect(report, isNot(contains(privateValue)), reason: privateValue);
      }
    });

    test('keeps safe aggregates while excluding endpoint, account, device, and exception data', () {
      const log = '''
MARTEN_ENERGY schema=3 process=app sample=interval cpu_delta_ms=42 window_ms=1000 awake_ms=900 ordinary_window=true interactive=true sampler_cpu_us=5 rss_kb=120 username=private-user endpoint=https://edge.private.example/sub/private-token?access_token=private-access-token email=person@example.com device_id=device-identifier-42
''';
      final profiles = {
        'core-status.txt': utf8.encode('''
MARTEN_PROFILE schema=3 process=core outcome=ready host=server.private.example exception=https://errors.private.example/private-stack
'''),
        'core-report-0.txt': utf8.encode('''
MARTEN_PROFILE schema=3 process=core outcome=complete end_ms=100
CPU FUNCTION PROFILE
FUNCTION flat=2 inclusive=2 symbol=pkg::safeWorker source=worker.go:3
FUNCTION flat=900 inclusive=900 symbol=https://edge.private.example/profile/private-token source=/Users/private-user/worker.go email=person@example.com uuid=550e8400-e29b-41d4-a716-446655440000
'''),
      };

      final report = buildEnergyReport(log, profiles, russian: false);

      expect(_summary(report, 'app'), contains('total_cpu_ms=42'));
      expect(report, contains('symbol=pkg::safeWorker'));
      for (final privateValue in [
        'private-user',
        'server.private.example',
        'edge.private.example',
        'private-token',
        'private-access-token',
        'person@example.com',
        'device-identifier-42',
        'errors.private.example',
        'private-stack',
        '550e8400-e29b-41d4-a716-446655440000',
      ]) {
        expect(report, isNot(contains(privateValue)), reason: privateValue);
      }
    });
  });
}

String _summary(String report, String process) =>
    report.split('\n').firstWhere((line) => line.startsWith('ENERGY_SUMMARY process=$process '));
