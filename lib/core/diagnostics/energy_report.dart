import 'dart:convert';

/// Derives the ready summary from allowlisted scalar records and static code
/// identities. It never guesses battery percentages from CPU or allocation bytes.
String buildEnergyReport(String logText, Map<String, List<int>> profiles, {bool russian = true}) {
  String tr(String ru, String en) => russian ? ru : en;
  final roles = <String, _EnergyTotals>{
    'app': _EnergyTotals(),
    'core': _EnergyTotals(),
    'diagnostics': _EnergyTotals(),
  };
  final seen = <String>{};
  var legacy = 0;
  var loopbackRx = 0;
  var loopbackTx = 0;
  var workCpu = 0;
  var workCount = 0;
  var failedWork = 0;
  var targetRpcCpuUpperBoundMs = 0;
  var targetRpcKnown = 0;
  var targetRpcUnknown = 0;
  for (final line in const LineSplitter().convert(logText)) {
    if (line.length > 4096 || !seen.add(line)) continue;
    final start = line.indexOf('MARTEN_ENERGY ');
    final job = line.indexOf('MARTEN_PROFILER_WORK ');
    if (start < 0 && job < 0) continue;
    final fields = <String, String>{};
    for (final token in line.substring(start >= 0 ? start : job).split(RegExp(r'\s+'))) {
      final split = token.indexOf('=');
      if (split > 0) fields[token.substring(0, split)] = token.substring(split + 1);
    }
    int n(String key) => int.tryParse(fields[key] ?? '') ?? -1;
    if (fields['schema'] != '3') {
      legacy++;
      continue;
    }
    if (job >= 0) {
      workCount++;
      if (fields['outcome'] != 'complete') failedWork++;
      if (n('cpu_ms') >= 0) workCpu += n('cpu_ms');
      if (n('loopback_rx_bytes') >= 0) loopbackRx += n('loopback_rx_bytes');
      if (n('loopback_tx_bytes') >= 0) loopbackTx += n('loopback_tx_bytes');
      if (fields['kind'] == 'dart_fetch') {
        if (n('target_rpc_cpu_upper_bound_ms') >= 0) {
          targetRpcCpuUpperBoundMs += n('target_rpc_cpu_upper_bound_ms');
          targetRpcKnown++;
        } else {
          targetRpcUnknown++;
        }
      }
      continue;
    }
    final totals = roles[fields['process']];
    if (totals == null) continue;
    final cpu = n('cpu_delta_ms');
    final wall = n('window_ms');
    final measuredAwake = n('awake_ms');
    if (n('rss_kb') >= 0 && n('rss_kb') > totals.peakRssKb) totals.peakRssKb = n('rss_kb');
    if (fields['sample'] != 'interval' || cpu < 0 || wall <= 0 || wall > 7 * 86400000) {
      continue;
    }
    // elapsedRealtime and uptimeMillis are read separately. A millisecond of
    // read/rounding skew must not discard a whole minute of measured CPU.
    final clockSkew = measuredAwake > wall && measuredAwake - wall <= 2;
    final awakeKnown = measuredAwake >= 0 && (measuredAwake <= wall || clockSkew);
    final awake = clockSkew ? wall : measuredAwake;
    if (clockSkew) totals.awakeClockSkewCount++;
    if (!awakeKnown) totals.awakeUnavailableCount++;
    totals.count++;
    totals.cpuMs += cpu;
    totals.wallMs += wall;
    if (awakeKnown) totals.awakeMs += awake;
    if (fields['interactive'] == 'false') {
      totals.screenOffCpuMs += cpu;
      if (awakeKnown) {
        totals.screenOffAwakeMs += awake;
      } else {
        totals.screenOffAwakeUnavailableCount++;
      }
    }
    if (n('thread_diagnostics_ticks') >= 0 && n('tick_hz') > 0) {
      totals.diagnosticThreadCpuUs += n('thread_diagnostics_ticks') * 1000000 ~/ n('tick_hz');
    }
    if (fields['ordinary_window'] == 'true') {
      totals.ordinaryCount++;
      totals.ordinaryCpuMs += cpu;
      totals.ordinaryWallMs += wall;
      if (awakeKnown) totals.ordinaryAwakeMs += awake;
    } else {
      totals.affectedCpuMs += cpu;
      totals.affectedWallMs += wall;
    }
    if (n('sampler_cpu_us') >= 0) totals.samplerCpuUs += n('sampler_cpu_us');
  }
  String label(String role) => switch (role) {
    'app' => tr('Интерфейс', 'Interface'),
    'core' => tr('Ядро VPN', 'VPN core'),
    _ => tr('Сборщик диагностики', 'Diagnostic worker'),
  };
  String pct(int cpu, int duration) =>
      duration > 0 ? (100.0 * cpu / duration).toStringAsFixed(2) : tr('нет данных', 'unavailable');
  final out = StringBuffer()
    ..writeln(tr('Marten — отчёт об энергопотреблении', 'Marten — energy use report'))
    ..writeln(
      tr(
        'Непрерывное сэмплирование: весь измеренный CPU включён в итог, в том числе во время записи и обработки. Нагрузка диагностики показана отдельно; неизвестные общие затраты не вычтены.',
        'Continuous sampling: all measured CPU is included, also during recording and decoding. Diagnostic work is shown separately; unknown shared costs are not subtracted.',
      ),
    )
    ..writeln();
  final ordinary = ['app', 'core'].where((role) => roles[role]!.count > 0).toList();
  if (ordinary.isEmpty) {
    out.writeln(
      tr(
        'Итог пока не готов: ещё нет полного измеренного интервала. Отсутствующие измерения не считаются нулём.',
        'Summary pending: no complete measured interval yet. Missing measurements are not zero.',
      ),
    );
  } else {
    ordinary.sort((a, b) => (roles[b]!.cpuMs / roles[b]!.wallMs).compareTo(roles[a]!.cpuMs / roles[a]!.wallMs));
    out.writeln(
      tr(
        'Основная наблюдаемая CPU-нагрузка процесса (включая встроенную запись): ${label(ordinary.first)}.',
        'Largest observed process CPU load (including in-process recording): ${label(ordinary.first)}.',
      ),
    );
  }
  for (final role in ['app', 'core', 'diagnostics']) {
    final t = roles[role]!;
    out.writeln('\n${label(role)}');
    if (t.count == 0) {
      out.writeln(tr('Измерения пока недоступны.', 'Measurements not available yet.'));
      continue;
    }
    final awakePct = t.awakeUnavailableCount == 0 ? pct(t.cpuMs, t.awakeMs) : tr('нет данных', 'unavailable');
    final screenOffPct = t.screenOffAwakeUnavailableCount == 0
        ? pct(t.screenOffCpuMs, t.screenOffAwakeMs)
        : tr('нет данных', 'unavailable');
    out.writeln(
      tr(
        'Все интервалы: ${t.count}; CPU ${(t.cpuMs / 1000).toStringAsFixed(2)} с за ${(t.wallMs / 60000).toStringAsFixed(1)} мин; ${pct(t.cpuMs, t.wallMs)}% за всё время, $awakePct% за время бодрствования.',
        'All intervals: ${t.count}; CPU ${(t.cpuMs / 1000).toStringAsFixed(2)} s over ${(t.wallMs / 60000).toStringAsFixed(1)} min; ${pct(t.cpuMs, t.wallMs)}% elapsed, $awakePct% awake.',
      ),
    );
    out.writeln(
      tr(
        'При выключенном экране: $screenOffPct% одного CPU; состояние экрана известно в конце интервала.',
        'Screen-off: $screenOffPct% of one CPU; screen state is observed at interval end.',
      ),
    );
    if (t.awakeClockSkewCount > 0 || t.awakeUnavailableCount > 0) {
      out.writeln(
        tr(
          'Поправки часов бодрствования: ${t.awakeClockSkewCount}; интервалы без надёжной длительности бодрствования: ${t.awakeUnavailableCount}.',
          'Awake clock corrections: ${t.awakeClockSkewCount}; intervals without a reliable awake duration: ${t.awakeUnavailableCount}.',
        ),
      );
    }
    out.writeln(
      tr(
        'Выделенные потоки диагностики: ${(t.diagnosticThreadCpuUs / 1000000).toStringAsFixed(3)} с CPU (внутри общего CPU; только потоки, живые в начале и конце интервала). Затраты VM/Go на общих потоках сюда не приписываются.',
        'Dedicated diagnostic threads: ${(t.diagnosticThreadCpuUs / 1000000).toStringAsFixed(3)} s CPU (included in total; only threads surviving both interval endpoints). VM/Go costs on shared threads are not attributed here.',
      ),
    );
    out.writeln(
      tr(
        'Максимальный RSS: ${(t.peakRssKb / 1024).toStringAsFixed(1)} МиБ. Измеренная работа лёгкого sampler: ${(t.samplerCpuUs / 1000000).toStringAsFixed(3)} с CPU потока.',
        'Peak RSS: ${(t.peakRssKb / 1024).toStringAsFixed(1)} MiB. Measured lightweight sampler: ${(t.samplerCpuUs / 1000000).toStringAsFixed(3)} s thread CPU.',
      ),
    );
    out.writeln(
      'ENERGY_SUMMARY process=$role intervals=${t.count} ordinary_intervals=${t.ordinaryCount} ordinary_cpu_ms=${t.ordinaryCpuMs} ordinary_wall_ms=${t.ordinaryWallMs} ordinary_awake_ms=${t.ordinaryAwakeMs} affected_cpu_ms=${t.affectedCpuMs} total_cpu_ms=${t.cpuMs} peak_rss_kb=${t.peakRssKb} total_wall_ms=${t.wallMs} total_awake_ms=${t.awakeMs} diagnostic_thread_cpu_us=${t.diagnosticThreadCpuUs} sampler_cpu_us=${t.samplerCpuUs} shared_overhead=unassigned awake_clock_skew_intervals=${t.awakeClockSkewCount} awake_unavailable_intervals=${t.awakeUnavailableCount}',
    );
  }
  out.writeln('\n${tr('Собственная работа диагностики', 'Diagnostic work')}');
  out.writeln(
    tr(
      'Выполнено операций: $workCount, недоступных: $failedWork. CPU операций отдельного процесса: ${(workCpu / 1000).toStringAsFixed(3)} с (входит в его общий CPU, не складывать).',
      'Operations: $workCount, unavailable: $failedWork. Separate-process operation CPU: ${(workCpu / 1000).toStringAsFixed(3)} s (already included in its process total).',
    ),
  );
  out.writeln(
    tr(
      'Локально получено профилей: ${(loopbackRx / 1048576).toStringAsFixed(2)} МиБ, отправлено параметров: ${(loopbackTx / 1048576).toStringAsFixed(3)} МиБ. Счётчик отправки включает путь и параметры RPC, без HTTP-заголовков.',
      'Local profile payload received: ${(loopbackRx / 1048576).toStringAsFixed(2)} MiB; RPC path/parameters sent: ${(loopbackTx / 1048576).toStringAsFixed(3)} MiB, excluding HTTP headers.',
    ),
  );
  out.writeln(
    tr(
      'Формирование VM-ответов остаётся в процессе интерфейса и включено в общий CPU. Отдельный процесс обработки учитывается целиком; его CPU уже отделён от интерфейса и ядра. Общая GC и влияние записи на приложение остаются неразделёнными.',
      'VM response generation remains in the interface process and in its total CPU. Decoder process CPU is measured separately from interface and core. Shared GC and recording effects remain unseparated.',
    ),
  );
  if (targetRpcKnown > 0 || targetRpcUnknown > 0) {
    out.writeln(
      tr(
        'В пределах $targetRpcKnown выгрузок измерено ${(targetRpcCpuUpperBoundMs / 1000).toStringAsFixed(3)} с CPU интерфейса. Это верхняя оценка стоимости VM-ответов: туда также входит одновременная обычная работа. Выгрузок без этого измерения: $targetRpcUnknown.',
        'Interface CPU during $targetRpcKnown fetches: ${(targetRpcCpuUpperBoundMs / 1000).toStringAsFixed(3)} s. This upper bound includes concurrent ordinary work. Fetches without that measurement: $targetRpcUnknown.',
      ),
    );
  }
  out.writeln('\n${tr('Какие функции работали', 'Executing functions')}');
  for (final source in ['core', 'dart', 'art']) {
    final status = profiles['$source-status.txt'];
    final currentJvmti =
        source == 'art' &&
        status != null &&
        utf8.decode(status, allowMalformed: true).contains('format=jvmti_kernel_cpu');
    final reports = profiles.entries
        .where((e) => RegExp('^$source-report-([0-5]|peak|idle)\\.txt\$').hasMatch(e.key))
        .where((e) => !currentJvmti || utf8.decode(e.value, allowMalformed: true).contains('format=jvmti_kernel_cpu'))
        .toList();
    final peak = reports.where((e) => e.key == '$source-report-peak.txt');
    final selected = peak.isNotEmpty
        ? peak.first
        : reports.isEmpty
        ? null
        : (reports..sort((a, b) => _reportEnd(b.value).compareTo(_reportEnd(a.value)))).first;
    out.writeln('\n${source == 'core' ? label('core') : source.toUpperCase()}');
    if (status != null) {
      out.writeln(_safeReportLine(utf8.decode(status, allowMalformed: true).trim(), 'MARTEN_PROFILE'));
    }
    if (selected == null) {
      out.writeln(
        tr(
          'Запись функций ещё не завершена или источник недоступен.',
          'No completed function recording, or source unavailable.',
        ),
      );
      continue;
    }
    final content = utf8.decode(selected.value, allowMalformed: true);
    final cpuOnly = content.split('PROFILE kind=').first.split('CPU PROFILER FUNCTION PROFILE').first;
    final rows = const LineSplitter().convert(cpuOnly).where((line) => line.startsWith('FUNCTION ')).toList();
    rows.sort((a, b) => _flatValue(b).compareTo(_flatValue(a)));
    var shown = 0;
    for (final row in rows) {
      final name = RegExp(r'\bsymbol=([^\s]+)').firstMatch(row)?.group(1);
      if (name == null || _flatValue(row) <= 0 || name.contains('energyProfileCalibration')) continue;
      final safe =
          name.length <= 240 &&
          !name.startsWith('/') &&
          !name.contains('0x') &&
          RegExp(r'^[a-zA-Z0-9_/:*$<>()\[\]-]+$').hasMatch(name);
      if (!safe) continue;
      out.writeln(_functionCategory(name, russian));
      out.writeln(_safeReportLine(row, 'FUNCTION'));
      if (++shown == 5) break;
    }
    if (shown == 0) {
      out.writeln(
        tr('Слишком мало распознанных сэмплов для списка функций.', 'Too few recognized samples for a function list.'),
      );
    }
    for (final line
        in const LineSplitter()
            .convert(content)
            .where(
              (s) =>
                  s.startsWith('DART_RECORDING ') ||
                  s.startsWith('ART_PROFILE ') ||
                  s.startsWith('ART_COVERAGE ') ||
                  s.startsWith('CORE_RECORDING ') ||
                  s.startsWith('CORE_CPU_COVERAGE ') ||
                  s.startsWith('MARTEN_GO_MEMORY ') ||
                  s.startsWith('DART_CPU '),
            )) {
      out.writeln(_safeReportLine(line, line.split(' ').first));
    }
    out.writeln(
      tr(
        'Источник: ${selected.key}. Ранжирование по собственному CPU функций внутри записанного окна; это не доля заряда батареи.',
        'Source: ${selected.key}. Ranked by function self cost within the recorded window, not by battery percentage.',
      ),
    );
  }
  out.writeln(
    tr(
      'ART: Java/Kotlin-стеки взвешены по CPU потока из счётчиков ядра с шагом 100 мс. Это статистическая атрибуция CPU интервала по снятому стеку; короткие функции могут не попасть в сэмпл. Неотображённые, завершившиеся и native-потоки без Java-стека явно ограничивают покрытие. Память процесса и Go heap/allocations измеряются отдельно, CPU-стеки не являются профилем выделений памяти.',
      'ART: Java/Kotlin stacks are weighted by kernel thread CPU counters at 100 ms intervals. This statistically attributes interval CPU to sampled stacks; short functions may be missed. Unmapped, exited and unattached native threads limit coverage explicitly. Process memory and Go heap/allocations are measured separately; CPU stacks are not allocation profiles.',
    ),
  );
  out.writeln('\n${tr('История и покрытие', 'History and coverage')}');
  out.writeln(
    tr(
      'Доступные источники записывают сэмплы функций постоянно, а не трассируют каждый вызов. В пакете сохранена сжатая история завершённых интервалов, текущие и пиковые отчёты. Go перезапускает запись при смене файла: rotation_gap_us — измеренная техническая пауза; dropped_segments — потерянные сегменты. Отсутствие функции среди сэмплов не доказывает, что она не выполнялась.',
      'Available sources sample functions continuously, rather than tracing every call. The bundle retains compressed completed-interval history and current/peak reports. Go restarts on file rotation: rotation_gap_us measures this gap; dropped_segments counts lost segments. Absence from samples does not prove a function never executed.',
    ),
  );
  for (final source in ['core', 'art', 'dart']) {
    final status = profiles['$source-history-status.txt'];
    if (status != null) {
      out.writeln(_safeReportLine(utf8.decode(status, allowMalformed: true).trim(), 'MARTEN_PROFILE'));
    }
  }
  out.writeln(
    tr(
      'Dart использует ограниченный буфер: обнаружение его переполнения этим API недоступно; полнота не гарантируется при задержке выгрузки. История ограничена 16 МиБ на источник (два сжатых файла); после ротации более старая история удаляется, запись продолжается. Нулевые потери нельзя предполагать при overflow/unavailable.',
      'Dart uses a bounded ring buffer: this API cannot detect its overflow; delayed fetching can lose samples. History retains up to 16 MiB per source (two compressed files); rotation removes older history while sampling continues. Do not assume lossless coverage on overflow/unavailable.',
    ),
  );
  out.writeln('\n${tr('Границы результата', 'Measurement scope')}');
  out.writeln(
    tr(
      'Проценты CPU относятся к одному ядру. Inclusive-стеки перекрываются. Выделенные байты памяти не равны CPU или заряду; неизвестные native-кадры не приписываются знакомым функциям.',
      'CPU percentages refer to one core. Inclusive stacks overlap. Allocated bytes are not CPU or charge; unresolved native frames are not attributed to named functions.',
    ),
  );
  out.writeln(
    tr(
      'Датчики батареи относятся ко всему телефону. UID-трафик общий для процессов и включает локальный обмен; его нельзя суммировать или считать пользовательским Интернет-трафиком. Системные radio/wakelock причины без дополнительных прав остаются неизмеренными.',
      'Battery sensors are whole-phone. Shared UID traffic includes local exchanges; do not sum it across processes or treat it as user Internet traffic. System radio/wakelock attribution remains unavailable without additional privileges.',
    ),
  );
  if (legacy > 0) {
    out.writeln(
      tr(
        'Старые записи без отделения диагностики исключены: $legacy.',
        'Legacy records without diagnostic separation excluded: $legacy.',
      ),
    );
  }
  return out.toString();
}

int _reportEnd(List<int> bytes) =>
    int.tryParse(RegExp(r'\bend_ms=([0-9]+)').firstMatch(utf8.decode(bytes, allowMalformed: true))?.group(1) ?? '') ??
    0;
int _flatValue(String row) =>
    int.tryParse(RegExp(r'\bflat(?:_samples|_us)?=([0-9]+)').firstMatch(row)?.group(1) ?? '') ?? 0;

String _safeReportLine(String line, String prefix) {
  const numbers = {
    'schema',
    'samples',
    'available_isolates',
    'unavailable_isolates',
    'omitted_isolates',
    'records',
    'start_ms',
    'total_observed_us',
    'rotation_seconds',
    'sampling_interval_us',
    'end_ms',
    'flat',
    'inclusive',
    'flat_samples',
    'inclusive_samples',
    'flat_us',
    'inclusive_us',
    'flat_pct',
    'inclusive_pct',
    'total_sampled_cpu_ms',
    'unresolved_leaf_cpu_ms',
    'explicit_profiler_cpu_ms',
    'heap_bytes',
    'heap_objects',
    'total_alloc_delta_bytes',
    'gc_delta',
    'gc_pause_delta_ns',
    'goroutines',
    'period_us',
    'unresolved_leaf_samples',
    'rotation_gap_us',
    'request_origin_us',
    'request_end_us',
    'observed_origin_us',
    'observed_extent_us',
    'max_depth',
    'buffer_config_seconds',
    'dropped_segments',
    'history_limit_bytes',
    'polls',
    'unmapped_thread_observations',
    'ended_thread_observations',
    'cpu_read_failures',
    'unresolved_cpu_us',
    'dropped_entries',
    'cpu_tick_us',
    'thread_starts',
    'thread_exits',
    'max_sample_gap_us',
  };
  const enums = {
    'process',
    'source',
    'outcome',
    'stage',
    'reason',
    'scope',
    'format',
    'decoder_process',
    'clock',
    'attribution',
    'native_unattached',
  };
  const enumValues = {
    'app',
    'core',
    'diagnostics',
    'art',
    'dart',
    'ready',
    'complete',
    'unavailable',
    'waiting',
    'recording',
    'awaiting_decoder',
    'no_samples',
    'vm_unavailable',
    'paused',
    'expired',
    'failed',
    'overhead_budget',
    'retention_rotated',
    'spool_or_size_limit',
    'decoder_lease_expired',
    'profiler_shutdown_unconfirmed',
    'jvmti_attach_failed',
    'jvmti_capture_failed',
    'jvmti_kernel_cpu',
    'thread_cpu_kernel',
    'sampled_java_and_native_entry_frames',
    'interval_cpu_weighted_stack',
    'enable_recording',
    'compact_capture',
    'decode',
    'sampled_dart_and_vm_native_entries',
    'sampled_go_and_recognized_native_frames',
    'compact_perfetto',
    'wall',
    'dual',
    'thread_cpu',
  };
  final out = StringBuffer(prefix);
  for (final token in line.split(RegExp(r'\s+'))) {
    final split = token.indexOf('=');
    if (split <= 0) continue;
    final key = token.substring(0, split);
    final value = token.substring(split + 1);
    final valid =
        numbers.contains(key) && RegExp(r'^-?[0-9]+(?:\.[0-9]+)?$').hasMatch(value) ||
        enums.contains(key) && enumValues.contains(value) ||
        key == 'symbol' &&
            value.length <= 240 &&
            !value.startsWith('/') &&
            !value.contains('0x') &&
            RegExp(r'^[a-zA-Z0-9_/:*$<>()\[\]-]+$').hasMatch(value) ||
        key == 'source' && RegExp(r'^[a-zA-Z0-9_-]+\.(?:go|dart|kt|java|s|c|h):[0-9]+$').hasMatch(value) ||
        (key == 'indirect_overhead_not_subtracted' || key == 'continuous' || key == 'overflow') &&
            (value == 'true' || value == 'false');
    if (valid) out.write(' $key=$value');
  }
  return out.toString();
}

String _functionCategory(String name, bool russian) {
  final n = name.toLowerCase();
  final category = n.contains('gc') || n.contains('malloc') || n.contains('alloc')
      ? ('Память и сборка мусора', 'Memory and garbage collection')
      : n.contains('pprof') || n.contains('energy') || n.contains('profiler')
      ? ('Профилирование', 'Profiling')
      : n.contains('tls') || n.contains('crypto') || n.contains('chacha') || n.contains('aes')
      ? ('Шифрование и TLS', 'Encryption and TLS')
      : n.contains('dial') || n.contains('handshake') || n.contains('newconnection')
      ? ('Создание соединений', 'Connection setup')
      : n.contains('tun') || n.contains('udp') || n.contains('packet') || n.contains('gvisor') || n.contains('copy')
      ? ('Передача VPN-трафика', 'VPN packet processing')
      : n.contains('log') || n.contains('write')
      ? ('Запись данных и логов', 'Data and log writes')
      : n.contains('frame') || n.contains('widget') || n.contains('layout') || n.contains('paint')
      ? ('Отрисовка интерфейса', 'Interface rendering')
      : n.contains('unknown') || n.contains('unresolved')
      ? ('Нераспознанный native-код', 'Unresolved native code')
      : ('Исполнение приложения', 'Application execution');
  return russian ? category.$1 : category.$2;
}

class _EnergyTotals {
  int count = 0;
  int cpuMs = 0;
  int wallMs = 0;
  int awakeMs = 0;
  int awakeClockSkewCount = 0;
  int awakeUnavailableCount = 0;
  int screenOffAwakeUnavailableCount = 0;
  int ordinaryCount = 0;
  int ordinaryCpuMs = 0;
  int ordinaryWallMs = 0;
  int ordinaryAwakeMs = 0;
  int affectedCpuMs = 0;
  int affectedWallMs = 0;
  int screenOffCpuMs = 0;
  int screenOffAwakeMs = 0;
  int peakRssKb = 0;
  int samplerCpuUs = 0;
  int diagnosticThreadCpuUs = 0;
}
