package app.marten.client.bg

import android.content.ContentResolver
import android.content.Context
import android.content.ContextWrapper
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.ExecutorService
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = NoopApplication::class, manifest = Config.NONE)
class RecoveryDiagnosticsTest {
    @After
    fun clearPersistedDiagnosticsAfterWriterDrains() {
        flushDiagnosticsWriter()
        File(RuntimeEnvironment.getApplication().filesDir, "connection-diagnostics.log").delete()
    }

    @Test
    fun `recovery records persist paired steps without querying connectivity or settings`() {
        val application = RuntimeEnvironment.getApplication() as Context
        val serviceCalls = AtomicInteger()
        val resolverCalls = AtomicInteger()
        val context = object : ContextWrapper(application) {
            override fun getApplicationContext(): Context = this

            override fun getExternalFilesDir(type: String?): File? = null

            override fun getSystemService(name: String): Any? {
                if (name == Context.CONNECTIVITY_SERVICE) {
                    serviceCalls.incrementAndGet()
                    throw IllegalStateException("network service unavailable")
                }
                return super.getSystemService(name)
            }

            override fun getContentResolver(): ContentResolver {
                resolverCalls.incrementAndGet()
                throw IllegalStateException("settings unavailable")
            }
        }
        val logFile = File(application.filesDir, "connection-diagnostics.log")
        logFile.delete()

        val trace = RecoveryDiagnostics.trace(context, generation = 41L)
        val step = trace.begin(RecoveryTrace.Stage.NATIVE_START, attempt = 2L)
        step.finish()
        val privateMessage = "server=secret.example token=private-token profile=private-profile"
        val failure = IllegalStateException(privateMessage)
        assertSame(
            "diagnostic recording must preserve the native operation failure",
            failure,
            runCatching {
                trace.call(RecoveryTrace.Stage.ROUTE_PROOF, attempt = 2L) { throw failure }
            }.exceptionOrNull(),
        )
        flushDiagnosticsWriter()

        assertEquals("network service must not be queried on the no-snapshot path", 0, serviceCalls.get())
        assertEquals("Settings must not be queried on the no-snapshot path", 0, resolverCalls.get())
        assertTrue("recovery lifecycle records must be persisted", logFile.isFile)
        val lines = logFile.readLines().filter { it.contains("event=recovery_step") }
        assertEquals(4, lines.size)

        val begin = fields(lines[0])
        val complete = fields(lines[1])
        assertEquals("begin", begin["outcome"])
        assertEquals("complete", complete["outcome"])
        assertEquals("native_start", begin["stage"])
        assertEquals(begin["stage"], complete["stage"])
        assertEquals("2", begin["attempt"])
        assertEquals(begin["attempt"], complete["attempt"])
        assertEquals("41", begin["generation"])
        assertEquals(begin["generation"], complete["generation"])
        assertTrue(begin["request"]!!.toLong() > 0L)
        assertEquals(begin["request"], complete["request"])
        assertTrue(begin["step"]!!.toLong() > 0L)
        assertEquals(begin["step"], complete["step"])
        assertEquals("0", begin["duration_ms"])
        assertTrue(complete["duration_ms"]!!.toLong() >= 0L)
        assertEquals("false", begin["network_sampled"])
        assertEquals("false", complete["network_sampled"])
        assertEquals("not_sampled", fields(lines[0])["active_transport"])

        val failedBegin = fields(lines[2])
        val failedTerminal = fields(lines[3])
        assertEquals("begin", failedBegin["outcome"])
        assertEquals("failed", failedTerminal["outcome"])
        assertEquals("route_proof", failedBegin["stage"])
        assertEquals(failedBegin["step"], failedTerminal["step"])
        val persisted = logFile.readText()
        listOf("secret.example", "private-token", "private-profile", "native close failed").forEach { secret ->
            assertFalse("persisted lifecycle diagnostics must not contain $secret", persisted.contains(secret))
        }
    }

    @Test
    fun `recovery writer queue stays bounded drops are recorded and admission recovers`() {
        val application = RuntimeEnvironment.getApplication() as Context
        val context = object : ContextWrapper(application) {
            override fun getApplicationContext(): Context = this

            override fun getExternalFilesDir(type: String?): File? = null
        }
        val logFile = File(application.filesDir, "connection-diagnostics.log")
        logFile.delete()
        val writer = diagnosticsWriter()
        val writerStarted = CountDownLatch(1)
        val releaseWriter = CountDownLatch(1)
        writer.execute {
            writerStarted.countDown()
            releaseWriter.await(5, TimeUnit.SECONDS)
        }
        try {
            assertTrue("diagnostics writer did not enter the blocking task", writerStarted.await(2, TimeUnit.SECONDS))
            val trace = RecoveryDiagnostics.trace(context, generation = 42L)
            repeat(70) { trace.begin(RecoveryTrace.Stage.IPC_SEND, attempt = it.toLong()).finish() }
            assertEquals(
                "lifecycle work must return even while the ordered diagnostics writer is blocked",
                "started",
                trace.call(RecoveryTrace.Stage.NATIVE_START) { "started" },
            )

            assertEquals(
                "recovery write admission must stop at its configured bound while storage is stalled",
                128,
                pendingRecoveryWrites(),
            )
            assertFalse("writes must remain queued behind the deliberately blocked writer", logFile.exists())
        } finally {
            releaseWriter.countDown()
        }

        flushDiagnosticsWriter()
        val firstDrain = logFile.readLines().filter { it.contains("event=recovery_step") }
        assertEquals("only admitted writes should be persisted", 128, firstDrain.size)
        assertTrue(
            "the writer must make loss visible in a later accepted record",
            firstDrain.any { fields(it)["trace_dropped"]!!.toLong() > 0L },
        )

        val followup = RecoveryDiagnostics.trace(context, generation = 43L)
        followup.begin(RecoveryTrace.Stage.PLATFORM_CLOSE).finish()
        flushDiagnosticsWriter()
        val laterRecords = logFile.readLines().filter { it.contains("event=recovery_step") }
        assertEquals("writer admission must recover after the backlog drains", 130, laterRecords.size)
        assertTrue(laterRecords.any { it.contains("generation=43") && it.contains("stage=platform_close") })
    }

    private fun flushDiagnosticsWriter() {
        val fence = CountDownLatch(1)
        diagnosticsWriter().execute { fence.countDown() }
        assertTrue("diagnostics writer did not finish queued writes", fence.await(2, TimeUnit.SECONDS))
    }

    private fun diagnosticsWriter(): ExecutorService =
        ConnectionDiagnostics::class.java.getDeclaredField("writer").apply { isAccessible = true }
            .get(ConnectionDiagnostics) as ExecutorService

    private fun pendingRecoveryWrites(): Int =
        (ConnectionDiagnostics::class.java.getDeclaredField("pendingRecoveryWrites").apply { isAccessible = true }
            .get(ConnectionDiagnostics) as java.util.concurrent.atomic.AtomicInteger).get()

    private fun fields(line: String): Map<String, String> =
        line.split(' ').mapNotNull { token ->
            val separator = token.indexOf('=')
            if (separator <= 0) null else token.substring(0, separator) to token.substring(separator + 1)
        }.toMap()
}
