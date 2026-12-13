package app.marten.client.bg

import java.io.File
import java.nio.file.Files
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class EnergyDiagnosticsTest {
    @Test
    fun `proc stat parser preserves selected counters for realistic comm delimiters`() {
        for (comm in listOf("worker", "worker with spaces", "worker ) with spaces", "nested (worker)")) {
            assertEquals(
                "comm=$comm",
                EnergyThreadStat(cpuTicks = 168L, startTicks = 9876L, threadCount = 7L),
                parseEnergyStat(procStat(comm, utime = 123, stime = 45, threads = 7, start = 9876)),
            )
        }
    }

    @Test
    fun `proc stat parser rejects absent malformed and overflowing required fields`() {
        val malformed = listOf(
            "", "17 (no closing delimiter S 1 2 3", "17 (worker) S 1 2 3",
            procStat("worker", utime = "bad"), procStat("worker", stime = "bad"),
            procStat("worker", threads = "bad"), procStat("worker", start = "bad"),
            procStat("worker", utime = "9223372036854775808"),
        )
        malformed.forEachIndexed { index, input -> assertNull("invalid proc record $index", parseEnergyStat(input)) }
    }

    @Test
    fun `counter baselines resets zero and large valid intervals remain distinct`() {
        data class Delta(val current: Long, val previous: Long?, val expected: Long)
        for (case in listOf(
            Delta(10, null, -1), Delta(10, -1, -1), Delta(9, 10, -1),
            Delta(10, 10, 0), Delta(17, 10, 7), Delta(Long.MAX_VALUE, Long.MAX_VALUE - 3, 3),
        )) {
            assertEquals("$case", case.expected, energyCounterDelta(case.current, case.previous))
        }
    }

    @Test
    fun `delta fields distinguish baseline from interval and preserve missing values`() {
        val baseline = EnergySample(100, 80, 12, 40, 50, -1, 4).deltaFields(null)
        assertEquals(
            "window_ms=-1 awake_ms=-1 cpu_delta_ms=-1 traffic_scope=uid uid_rx_bytes=-1 uid_tx_bytes=-1 write_chars=-1 write_calls=-1",
            baseline,
        )

        val previous = EnergySample(100, 80, 12, 40, 50, -1, 4)
        val current = EnergySample(145, 110, 20, 63, 70, 30, 2)
        assertEquals(
            "window_ms=45 awake_ms=30 cpu_delta_ms=8 traffic_scope=uid uid_rx_bytes=23 uid_tx_bytes=20 write_chars=-1 write_calls=-1",
            current.deltaFields(previous),
        )
    }

    @Test
    fun `first delayed sample includes startup process CPU while traffic and IO counters stay unknown`() {
        val processStart = EnergySample(12_000, 10_000, 0, -1, -1, -1, -1)
        val firstDelayedSample = EnergySample(22_000, 18_000, 37, -1, -1, 150, 2)

        assertEquals(
            "window_ms=10000 awake_ms=8000 cpu_delta_ms=37 traffic_scope=uid uid_rx_bytes=-1 uid_tx_bytes=-1 write_chars=-1 write_calls=-1",
            firstDelayedSample.deltaFields(processStart),
        )
    }

    @Test
    fun `thread classification never publishes dynamic thread identity`() {
        val cases = listOf(
            "FlutterWorker.ui" to "flutter_ui", "FlutterWorker.raster" to "flutter_raster",
            "FlutterWorker.io" to "flutter_io", "Binder:123_4" to "binder", "GRPC-poller" to "grpc",
            "marten-energy-worker" to "diagnostics", "Dart Profiler" to "diagnostics",
            "Sampling Profiler" to "diagnostics", "marten-art-worker" to "diagnostics",
            "HeapTaskDaemon" to "runtime", "FinalizerDaemon" to "runtime",
            "sensitive-custom-thread-42" to "other", "" to "other",
        )
        for ((name, category) in cases) {
            assertEquals(category, energyThreadCategory(name, main = false))
            assertTrue(category in ENERGY_THREAD_CATEGORIES)
            assertEquals("main identity takes priority over names", "main", energyThreadCategory(name, main = true))
        }
    }

    @Test
    fun `rotation uses UTF8 byte size keeps exact boundary and replaces only previous segment`() {
        val dir = Files.createTempDirectory("marten-energy-").toFile()
        try {
            for (lastRecord in listOf("y\n", "é\n")) {
                val current = File(dir, "energy-app.log")
                val old = File(dir, "energy-app.log.old")
                val unrelated = File(dir, "unrelated.log").apply { writeText("other owner") }
                old.writeText("previous rotation")
                val original = "x".repeat(EnergyDiagnostics.MAX_FILE_BYTES.toInt() - lastRecord.toByteArray(Charsets.UTF_8).size)
                current.writeText(original)
                appendEnergyRecord(current, lastRecord)
                assertEquals(EnergyDiagnostics.MAX_FILE_BYTES, current.length())
                assertEquals("previous rotation", old.readText())
                appendEnergyRecord(current, "z\n")
                assertEquals(original + lastRecord, old.readText())
                assertEquals("z\n", current.readText())
                assertEquals("other owner", unrelated.readText())
                assertTrue(current.length() <= EnergyDiagnostics.MAX_FILE_BYTES)
            }
        } finally {
            assertTrue(dir.deleteRecursively())
        }
    }

    @Test
    fun `sampler is diagnostic build gated and uses delayed uptime scheduling with process and UID counters`() {
        val application = source("src/main/kotlin/app/marten/client/Application.kt")
        val sampler = source("src/main/kotlin/app/marten/client/bg/EnergyDiagnostics.kt")

        assertTrue(application.contains("if (BuildConfig.ENERGY_DIAGNOSTICS)"))
        assertTrue(application.contains("EnergyDiagnostics.start(this, isCoreProcess)"))
        assertTrue(sampler.contains("HandlerThread("))
        assertTrue(sampler.contains("handler.postDelayed(task, 10_000L)"))
        assertTrue(sampler.contains("handler.postDelayed(this, INTERVAL_MS)"))
        assertTrue(sampler.contains("INTERVAL_MS = 60_000L"))
        assertTrue(sampler.contains("SystemClock.uptimeMillis()"))
        assertTrue(sampler.contains("Process.getElapsedCpuTime()"))
        assertTrue(sampler.contains("TrafficStats.getUidRxBytes(Process.myUid())"))
        assertTrue(sampler.contains("TrafficStats.getUidTxBytes(Process.myUid())"))
        val samplerCompact = sampler.replace(Regex("\\s+"), "")
        assertTrue(
            Regex("varprevious:EnergySample\\?=EnergySample\\(Process.getStartElapsedRealtime\\(\\),Process.getStartUptimeMillis\\(\\),0L,-1L,-1L,-1L,-1L,?\\)")
                .containsMatchIn(samplerCompact),
        )
        assertFalse(sampler.contains("PowerManager.WakeLock"))
        assertFalse(sampler.contains(".acquire("))
        assertFalse(sampler.contains("AlarmManager"))
        assertFalse(sampler.contains("HttpURLConnection"))
        assertFalse(sampler.contains("Socket("))
    }

    private fun procStat(
        comm: String,
        utime: Any = 10,
        stime: Any = 3,
        threads: Any = 2,
        start: Any = 456,
    ): String {
        // Fields after comm start at process stat field 3 (state). utime,
        // stime, num_threads, and starttime are fields 14, 15, 20, and 22.
        val fields = MutableList(20) { "1" }
        fields[0] = "S"
        fields[11] = utime.toString()
        fields[12] = stime.toString()
        fields[17] = threads.toString()
        fields[19] = start.toString()
        return "123 ($comm) ${fields.joinToString(" ")}"
    }

    private fun source(path: String): String {
        val file = File(path)
        check(file.isFile) { "missing production source ${file.path}" }
        return file.readText()
    }
}
