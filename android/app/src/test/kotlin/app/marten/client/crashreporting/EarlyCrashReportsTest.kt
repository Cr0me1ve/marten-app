package app.marten.client.crashreporting

import android.content.Context
import android.app.ActivityManager
import android.app.ApplicationExitInfo
import java.io.File
import org.json.JSONArray
import org.junit.After
import org.junit.Before
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Shadows
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.shadows.ShadowActivityManager
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class EarlyCrashReportsTest {
    private lateinit var context: android.app.Application

    @Before
    fun prepareIsolatedCaptureState() {
        context = RuntimeEnvironment.getApplication()
        setCurrentConsent(true)
        EarlyCrashReports.setCollectionEnabled(context, true)
        EarlyCrashReports.directory(context).deleteRecursively()
    }

    @After
    fun clearCaptureState() {
        setCurrentConsent(true)
        EarlyCrashReports.setCollectionEnabled(context, true)
        EarlyCrashReports.directory(context).deleteRecursively()
    }

    @Test
    fun `legacy analytics opt in is not current crash reporting consent`() {
        val preferences = context.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
        preferences.edit().clear().putBoolean("flutter.enable_analytics", true).commit()

        assertFalse("legacy preference alone must not authorize early diagnostics", EarlyCrashReports.hasConsent(context))

        preferences.edit()
            .putLong("flutter.privacy_disclosure_version", 1L)
            .putLong("flutter.crash_reporting_consent_version", 1L)
            .commit()
        assertTrue("all current consent values authorize diagnostics", EarlyCrashReports.hasConsent(context))

        preferences.edit().putBoolean("flutter.enable_analytics", false).commit()
        assertFalse("the explicit opt out remains authoritative", EarlyCrashReports.hasConsent(context))
    }

    @Test
    fun `captures locally without message text and retains sdk-covered evidence without remote duplication`() {
        setCurrentConsent(true)

        val originalHandler = Thread.getDefaultUncaughtExceptionHandler()
        try {
            // The test process must not delegate an intentionally simulated crash to JUnit.
            Thread.setDefaultUncaughtExceptionHandler { _, _ -> }
            EarlyCrashReports.install(context)
            val installedHandler = checkNotNull(Thread.getDefaultUncaughtExceptionHandler())
            val reportFile = File(EarlyCrashReports.directory(context), "app.json")
            reportFile.delete()

            installedHandler.uncaughtException(
                Thread.currentThread(),
                IllegalStateException("person@example.com secret-value"),
            )
            assertTrue("early uncaught failure should be persisted", reportFile.isFile)
            val saved = reportFile.readText()
            assertTrue(saved.contains("android_early_uncaught"))
            assertFalse("raw exception messages must not enter the local report", saved.contains("person@example.com"))
            assertFalse(saved.contains("secret-value"))

            EarlyCrashReports.setCollectionEnabled(context, false)
            assertTrue(EarlyCrashReports.read(context).isEmpty())
            assertFalse("opt-out must purge pending native reports", reportFile.exists())

            installedHandler.uncaughtException(
                Thread.currentThread(),
                IllegalStateException("must not be captured after opt out"),
            )
            assertFalse("process-local opt-out must prevent new writes immediately", reportFile.exists())

            EarlyCrashReports.setCollectionEnabled(context, true)
            installedHandler.uncaughtException(
                Thread.currentThread(),
                IllegalArgumentException("failure before SDK readiness"),
            )
            val secondSaved = reportFile.readText()
            EarlyCrashReports.markSdkReady(context)
            installedHandler.uncaughtException(
                Thread.currentThread(),
                IllegalArgumentException("failure after SDK readiness"),
            )
            val afterSdkReady = reportFile.readText()
            assertTrue("post-readiness local evidence should be retained", afterSdkReady != secondSaved)
            assertTrue(afterSdkReady.contains("\"sdk_covered\":true"))
            assertTrue(afterSdkReady.contains("\"timestamp_ms\":"))
            assertTrue("SDK-covered crash must not be backfilled as a duplicate", EarlyCrashReports.read(context).isEmpty())
            val snapshot = EarlyCrashReports.snapshot(context)
            assertTrue(snapshot.contains("MARTEN_LOCAL_EXCEPTION process_role=app"))
            assertTrue(snapshot.contains("sdk_covered=true"))
        } finally {
            Thread.setDefaultUncaughtExceptionHandler(originalHandler)
        }
    }

    @Test
    fun `snapshot exports bounded exit facts without process identifiers or private strings`() {
        EarlyCrashReports.setCollectionEnabled(context, true)
        val info = exitInfo(
            context,
            processName = "${context.packageName}:private-endpoint.example",
            reason = ApplicationExitInfo.REASON_CRASH_NATIVE,
            timestamp = System.currentTimeMillis(),
            description = "secret description private-endpoint.example",
            trace = "secret trace private-endpoint.example",
        )

        val summary = EarlyCrashReports.summarizeExit(context, info)
        assertEquals("other", summary["process_role"])
        assertEquals("native_crash", summary["category"])
        assertEquals(info.timestamp, summary["timestamp_ms"])
        assertEquals(info.status, summary["status"])
        assertEquals(info.importance, summary["importance"])
        assertEquals(info.pss, summary["pss_kb"])
        assertEquals(info.rss, summary["rss_kb"])
        assertEquals(
            setOf("timestamp_ms", "process_role", "category", "status", "importance", "pss_kb", "rss_kb", "expected"),
            summary.keys,
        )

        Shadows.shadowOf(context.getSystemService(ActivityManager::class.java)!!).addApplicationExitInfo(info)
        val snapshot = EarlyCrashReports.snapshot(context)
        assertTrue(snapshot.startsWith("MARTEN_CRASH_DIAGNOSTICS schema=1 collection=enabled"))
        assertTrue(snapshot.contains("history_status=available count=1"))
        assertTrue(snapshot.contains("category=native_crash"))
        assertTrue(snapshot.contains("process_role=other"))
        assertTrue("ordinary export must cap the system-exit summary size", snapshot.length <= 16 * 1024)
        assertFalse(snapshot.contains("${info.pid}"))
        assertFalse(snapshot.contains("private-endpoint.example"))
        assertFalse(snapshot.contains("secret description"))
        assertFalse(snapshot.contains("secret trace"))
    }

    @Test
    fun `historical abnormal exits are nonfatal remote events while clean exits are ignored`() {
        EarlyCrashReports.setCollectionEnabled(context, true)
        val manager = Shadows.shadowOf(context.getSystemService(ActivityManager::class.java)!!)
        val now = System.currentTimeMillis()
        manager.addApplicationExitInfo(
            exitInfo(context, "${context.packageName}:core", ApplicationExitInfo.REASON_CRASH, now + 2),
        )
        manager.addApplicationExitInfo(
            exitInfo(context, context.packageName, ApplicationExitInfo.REASON_EXIT_SELF, now + 1),
        )

        val reports = EarlyCrashReports.read(context)

        assertEquals(1, reports.size)
        assertEquals("android_process_exit_core_java_crash", reports.single()["type"])
        assertEquals("android_process_exit_core_java_crash", reports.single()["reason"])
        assertEquals(false, reports.single()["fatal"])
        assertTrue(reports.single()["stack"] == "")
    }

    @Test
    fun `expected core shutdown marker suppresses only the matching recent signal exit`() {
        EarlyCrashReports.setCollectionEnabled(context, true)
        val now = System.currentTimeMillis()
        val expectedPid = 48271
        EarlyCrashReports.markExpectedCoreExit(context, expectedPid)
        val manager = Shadows.shadowOf(context.getSystemService(ActivityManager::class.java)!!)
        manager.addApplicationExitInfo(
            exitInfo(
                context,
                "${context.packageName}:core",
                ApplicationExitInfo.REASON_SIGNALED,
                now + 2,
                pid = expectedPid,
            ),
        )
        manager.addApplicationExitInfo(
            exitInfo(
                context,
                "${context.packageName}:core",
                ApplicationExitInfo.REASON_SIGNALED,
                now + 1,
                pid = expectedPid + 1,
            ),
        )

        val reports = EarlyCrashReports.read(context)
        val snapshot = EarlyCrashReports.snapshot(context)

        assertEquals("only the unexpected core signal remains reportable", 1, reports.size)
        assertEquals("android_process_exit_core_signaled", reports.single()["type"])
        assertTrue(snapshot.contains("process_role=core category=signaled"))
        assertTrue(snapshot.contains("expected=true"))
        assertTrue(snapshot.contains("expected=false"))
    }

    @Test
    fun `submitted expected kill marks only the exact core SIGKILL exit`() {
        EarlyCrashReports.setCollectionEnabled(context, true)
        val pid = 48_272
        var killCalls = 0

        assertTrue(
            EarlyCrashReports.recordExpectedCoreKill(
                context = context,
                pid = pid,
                stillCurrent = { true },
                kill = { killCalls++ },
            ),
        )
        assertEquals("an authorized retirement submits exactly one kill", 1, killCalls)

        val now = System.currentTimeMillis()
        val exactCoreKill = exitInfo(
            context,
            "${context.packageName}:core",
            ApplicationExitInfo.REASON_SIGNALED,
            now + 2,
            pid = pid,
        )
        assertEquals(true, EarlyCrashReports.summarizeExit(context, exactCoreKill)["expected"])

        val unrelatedExits = listOf(
            exitInfo(context, context.packageName, ApplicationExitInfo.REASON_SIGNALED, now + 2, pid = pid),
            exitInfo(context, "${context.packageName}:core", ApplicationExitInfo.REASON_ANR, now + 2, pid = pid),
            exitInfo(context, "${context.packageName}:core", ApplicationExitInfo.REASON_CRASH_NATIVE, now + 2, pid = pid),
            exitInfo(context, "${context.packageName}:core", ApplicationExitInfo.REASON_LOW_MEMORY, now + 2, pid = pid),
        )
        unrelatedExits.forEach { exit ->
            assertEquals(false, EarlyCrashReports.summarizeExit(context, exit)["expected"])
        }
    }

    @Test
    fun `stale authorization before or after marker creation never submits kill`() {
        EarlyCrashReports.setCollectionEnabled(context, true)
        var killCalls = 0
        var precheckCalls = 0

        assertFalse(
            EarlyCrashReports.recordExpectedCoreKill(
                context = context,
                pid = 48_273,
                stillCurrent = { precheckCalls++; false },
                kill = { killCalls++ },
            ),
        )
        assertEquals("a stale precheck returns before marker creation", 1, precheckCalls)
        assertFalse("a stale precheck must not create a marker file", File(EarlyCrashReports.directory(context), "expected-exits.json").exists())

        var postcheckCalls = 0
        assertFalse(
            EarlyCrashReports.recordExpectedCoreKill(
                context = context,
                pid = 48_274,
                stillCurrent = { ++postcheckCalls == 1 },
                kill = { killCalls++ },
            ),
        )
        assertEquals("authorization is checked before and after marking", 2, postcheckCalls)
        assertEquals("neither stale authorization path may submit kill", 0, killCalls)
        val markers = JSONArray(File(EarlyCrashReports.directory(context), "expected-exits.json").readText())
        assertEquals("the marker from a retired authorization is removed", 0, markers.length())
    }

    @Test
    fun `failed kill removes only its own marker and keeps concurrent retirement evidence`() {
        EarlyCrashReports.setCollectionEnabled(context, true)
        val otherMarker = checkNotNull(EarlyCrashReports.markExpectedCoreExit(context, 48_275))
        var killFailed = false

        try {
            EarlyCrashReports.recordExpectedCoreKill(
                context = context,
                pid = 48_276,
                stillCurrent = { true },
                kill = { throw IllegalStateException("kill submission failed") },
            )
        } catch (_: IllegalStateException) {
            killFailed = true
        }

        assertTrue("kill submission failures must remain visible to the recovery caller", killFailed)
        val markers = JSONArray(File(EarlyCrashReports.directory(context), "expected-exits.json").readText())
        assertEquals("only the unrelated concurrent marker should remain", 1, markers.length())
        assertEquals(otherMarker, markers.getJSONObject(0).getString("marker"))
    }

    @Test
    fun `opt out marker failure does not block an authorized kill`() {
        EarlyCrashReports.setCollectionEnabled(context, false)
        var killCalls = 0

        assertTrue(
            EarlyCrashReports.recordExpectedCoreKill(
                context = context,
                pid = 48_277,
                stillCurrent = { true },
                kill = { killCalls++ },
            ),
        )

        assertEquals("diagnostic opt out cannot obstruct safety retirement", 1, killCalls)
        assertFalse("opt out must leave no expected-exit marker", File(EarlyCrashReports.directory(context), "expected-exits.json").exists())
    }

    @Test
    @Config(sdk = [28])
    fun `snapshot explicitly reports unsupported historical exit API`() {
        EarlyCrashReports.setCollectionEnabled(context, true)

        assertTrue(EarlyCrashReports.snapshot(context).contains("history_status=unsupported"))
    }

    @Test
    fun `snapshot reports query failure without exposing exception text`() {
        val base = context
        EarlyCrashReports.setCollectionEnabled(base, true)
        val context = object : android.content.ContextWrapper(base) {
            override fun getSystemService(name: String): Any? {
                if (name == Context.ACTIVITY_SERVICE) {
                    throw IllegalStateException("private-endpoint.example secret")
                }
                return super.getSystemService(name)
            }
        }

        val snapshot = EarlyCrashReports.snapshot(context)

        assertTrue(snapshot.contains("history_status=query_failed count=0"))
        assertFalse(snapshot.contains("private-endpoint.example"))
        assertFalse(snapshot.contains("secret"))
    }

    @Test
    fun `acknowledgement removes only the exact report snapshot that was read`() {
        EarlyCrashReports.setCollectionEnabled(context, true)
        val reportFile = File(EarlyCrashReports.directory(context), "app.json")
        reportFile.parentFile?.mkdirs()
        reportFile.writeText(
            """{"type":"java.lang.IllegalStateException","stack":"frame-old","reason":"android_early_uncaught","fatal":true}""",
        )

        val first = EarlyCrashReports.read(context).first { (it["id"] as String).startsWith("app.json:") }
        val firstId = first["id"] as String
        reportFile.writeText(
            """{"type":"java.lang.IllegalArgumentException","stack":"frame-new","reason":"android_early_uncaught","fatal":true}""",
        )
        EarlyCrashReports.acknowledge(context, listOf(firstId))

        assertTrue("an event written after read must survive the stale acknowledgement", reportFile.isFile)
        val second = EarlyCrashReports.read(context).first { (it["id"] as String).startsWith("app.json:") }
        assertEquals("frame-new", second["stack"])
        EarlyCrashReports.acknowledge(context, listOf(second["id"] as String))
        assertFalse("matching acknowledgement should remove the delivered snapshot", reportFile.exists())
        val retainedFile = File(reportFile.parentFile, "app-last.json")
        assertTrue("accepted local evidence remains available for export", retainedFile.isFile)
        assertTrue(EarlyCrashReports.snapshot(context).contains("MARTEN_LOCAL_EXCEPTION process_role=app"))
        EarlyCrashReports.setCollectionEnabled(context, false)
        assertFalse("opt-out purges retained local evidence", retainedFile.exists())
        assertTrue(EarlyCrashReports.snapshot(context).contains("history_status=disabled"))
    }

    private fun setCurrentConsent(enabled: Boolean) {
        context.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
            .edit()
            .putLong("flutter.privacy_disclosure_version", 1L)
            .putLong("flutter.crash_reporting_consent_version", if (enabled) 1L else 0L)
            .putBoolean("flutter.enable_analytics", enabled)
            .commit()
    }

    private fun exitInfo(
        @Suppress("UNUSED_PARAMETER") context: Context,
        processName: String,
        reason: Int,
        timestamp: Long,
        description: String = "",
        trace: String = "",
        pid: Int = 48271,
    ): ApplicationExitInfo = ShadowActivityManager.ApplicationExitInfoBuilder.newBuilder()
        .setProcessName(processName)
        .setPid(pid)
        .setReason(reason)
        .setStatus(9)
        .setImportance(100)
        .setPss(2048)
        .setRss(4096)
        .setTimestamp(timestamp)
        .setDescription(description)
        .setTraceInputStream(trace.byteInputStream())
        .build()
}
