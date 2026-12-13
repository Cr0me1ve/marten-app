package app.marten.client.bg

import app.marten.client.constant.Status
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class NotificationUpdateGateTest {
    @Test
    fun `foreground and stream generations revoke every older update lease`() {
        val gate = NotificationUpdateGate()

        gate.openForeground()
        val firstStream = gate.beginStreaming()
        assertTrue(gate.permitsUpdate(firstStream))

        val replacementStream = gate.beginStreaming()
        assertFalse("a newer stream retires the previous callback generation", gate.permitsUpdate(firstStream))
        assertTrue(gate.permitsUpdate(replacementStream))

        gate.stopStreaming()
        assertFalse("stopping traffic revokes the current stream", gate.permitsUpdate(replacementStream))

        gate.openForeground()
        assertFalse("reopening foreground alone cannot revive a retired stream", gate.permitsUpdate(replacementStream))
        val resumedStream = gate.beginStreaming()
        assertTrue(gate.permitsUpdate(resumedStream))

        gate.closeForeground()
        assertFalse("closing the notification revokes its stream", gate.permitsUpdate(resumedStream))
        val lateStream = gate.beginStreaming()
        assertFalse("a background service cannot open a notification stream", gate.permitsUpdate(lateStream))
    }

    @Test
    fun `late traffic callback after foreground close cannot publish`() {
        val gate = NotificationUpdateGate()
        gate.openForeground()
        val stream = gate.beginStreaming()
        val callbackReady = CountDownLatch(1)
        val allowCallback = CountDownLatch(1)
        val callbackPublished = AtomicBoolean(false)
        val callback = Thread {
            callbackReady.countDown()
            if (allowCallback.await(2, TimeUnit.SECONDS)) {
                callbackPublished.set(gate.permitsUpdate(stream))
            }
        }.apply { start() }

        try {
            assertTrue("traffic callback did not reach its barrier", callbackReady.await(2, TimeUnit.SECONDS))
            gate.closeForeground()
            allowCallback.countDown()
            callback.join(2_000)

            assertFalse("late callback thread must finish", callback.isAlive)
            assertFalse("a callback released after close must not publish statistics", callbackPublished.get())
        } finally {
            allowCallback.countDown()
            callback.join(2_000)
        }
    }

    @Test
    fun `dynamic content requires a current started service and an open update gate`() {
        val statuses = listOf(Status.Starting, Status.Started, Status.Stopping, Status.Stopped)
        statuses.forEach { status ->
            listOf(false, true).forEach { gatePermitsUpdate ->
                val expected = status == Status.Started && gatePermitsUpdate
                assertEquals(
                    "status=$status gate=$gatePermitsUpdate",
                    expected,
                    shouldPublishDynamicNotificationUpdate(status, gatePermitsUpdate),
                )
            }
        }
        assertFalse("an unknown platform status is never proof of a started VPN", shouldPublishDynamicNotificationUpdate(null, true))
    }

    @Test
    fun `stream admission and traffic math reject missing authority and invalid samples`() {
        val admissionCases = listOf(
            StreamAdmission(dynamicEnabled = true, permission = true, interactive = true, expected = true),
            StreamAdmission(dynamicEnabled = false, permission = true, interactive = true, expected = false),
            StreamAdmission(dynamicEnabled = true, permission = false, interactive = true, expected = false),
            StreamAdmission(dynamicEnabled = true, permission = true, interactive = false, expected = false),
            StreamAdmission(dynamicEnabled = false, permission = false, interactive = false, expected = false),
        )
        admissionCases.forEach { case ->
            assertEquals(
                "dynamic=${case.dynamicEnabled} permission=${case.permission} interactive=${case.interactive}",
                case.expected,
                shouldStreamDynamicNotificationUpdates(case.dynamicEnabled, case.permission, case.interactive),
            )
        }

        assertEquals("the update cadence has a five second floor", 5_000L, DYNAMIC_NOTIFICATION_MIN_UPDATE_INTERVAL_MS)
        assertEquals(2_048L, dynamicNotificationBytesPerSecond(deltaBytes = 2_048L, elapsedMs = 1_000L))
        assertEquals(2_048L, dynamicNotificationBytesPerSecond(deltaBytes = 10_240L, elapsedMs = 5_000L))
        assertEquals(0L, dynamicNotificationBytesPerSecond(deltaBytes = 1L, elapsedMs = 0L))
        assertEquals(0L, dynamicNotificationBytesPerSecond(deltaBytes = -1L, elapsedMs = 5_000L))
        assertEquals(Long.MAX_VALUE, dynamicNotificationBytesPerSecond(Long.MAX_VALUE, 1L))
        assertEquals(2_048L, dynamicNotificationTrafficDelta(previousTotal = 1_024L, currentTotal = 3_072L))
        assertEquals(0L, dynamicNotificationTrafficDelta(previousTotal = 3_072L, currentTotal = 1_024L))
        assertEquals(0L, dynamicNotificationTrafficDelta(previousTotal = -1L, currentTotal = 1_024L))
        assertEquals(0L, dynamicNotificationTrafficDelta(previousTotal = 1_024L, currentTotal = -1L))
    }

    @Test
    fun `UID traffic loop checks current status and generation before notification side effects`() {
        val source = File("src/main/kotlin/app/marten/client/bg/ServiceNotification.kt").readText()
        val streamStart = source.indexOf("private suspend fun streamUidTraffic")
        val streamEnd = source.indexOf("private fun readUidTrafficSample", streamStart)
        assertTrue("streamUidTraffic must exist", streamStart >= 0)
        assertTrue("streamUidTraffic must end before the UID sampling helper", streamEnd > streamStart)
        val stream = source.substring(streamStart, streamEnd)
        val permissionGate = stream.indexOf("shouldPublishDynamicNotificationUpdate(")
        val update = stream.indexOf("updateStatus(previous, current)")

        assertTrue("traffic stream must consult lifecycle, status, and generation gate", permissionGate >= 0)
        assertTrue(stream.contains("platformStatus = status.value"))
        assertTrue(stream.contains("gatePermitsUpdate = notificationUpdateGate.permitsUpdate(streamGeneration)"))
        assertTrue("traffic can be rendered only after the gate permits it", update > permissionGate)

        val initialSample = stream.indexOf("var previous = readUidTrafficSample()")
        val wait = stream.indexOf("delay(DYNAMIC_NOTIFICATION_MIN_UPDATE_INTERVAL_MS)", initialSample)
        val currentSample = stream.indexOf("val current = readUidTrafficSample()", wait)
        val advancePrevious = stream.indexOf("previous = current", update)
        assertTrue(
            "one UI sample waits for the fixed cadence and advances its baseline only after gate evaluation",
            initialSample >= 0 && wait > initialSample && currentSample > wait && update > currentSample && advancePrevious > update,
        )

        val receiveStart = source.indexOf("override fun onReceive(context: Context, intent: Intent)")
        val screenOff = source.indexOf("Intent.ACTION_SCREEN_OFF ->", receiveStart)
        val stopStream = source.indexOf("stopTrafficUpdates()", screenOff)
        assertTrue("screen-off must stop the UI-only stream", screenOff > receiveStart && stopStream > screenOff)
        val stopTraffic = source.indexOf("fun stopTrafficUpdates()")
        val cancel = source.indexOf("streamingJob?.cancel()", stopTraffic)
        assertTrue("stopping traffic updates must cancel the polling coroutine", stopTraffic >= 0 && cancel > stopTraffic)
    }

    private data class StreamAdmission(
        val dynamicEnabled: Boolean,
        val permission: Boolean,
        val interactive: Boolean,
        val expected: Boolean,
    )
}
