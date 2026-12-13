package app.marten.client.bg

import java.util.concurrent.TimeoutException
import java.util.concurrent.CompletionException
import java.util.concurrent.ExecutionException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertEquals
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

class RecoveryTraceTest {
    @Test
    fun `suspended span exposes pending stage and is independent from close completion`() = runBlocking {
        val events = mutableListOf<RecoveryTrace.Event>()
        var now = 10L
        val trace = RecoveryTrace(clock = { now }, sink = events::add)
        val releaseRecovery = CompletableDeferred<Unit>()

        val recovery = async(start = CoroutineStart.UNDISPATCHED) {
            trace.span(RecoveryTrace.Stage.NATIVE_START, attempt = 3) {
                releaseRecovery.await()
                "started"
            }
        }

        assertEquals(1, events.size)
        assertEquals(RecoveryTrace.Outcome.BEGIN, events.single().outcome)
        assertEquals(RecoveryTrace.Stage.NATIVE_START, events.single().stage)
        assertEquals(3L, events.single().attempt)

        // An unrelated close can finish while the recovery span remains pending.
        now = 18L
        trace.call(RecoveryTrace.Stage.CORE_CLOSE, attempt = 3) { Unit }
        assertEquals(RecoveryTrace.Outcome.BEGIN, events[0].outcome)
        assertEquals(RecoveryTrace.Stage.CORE_CLOSE, events[1].stage)
        assertEquals(RecoveryTrace.Outcome.BEGIN, events[1].outcome)
        assertEquals(RecoveryTrace.Outcome.COMPLETE, events[2].outcome)

        now = 25L
        releaseRecovery.complete(Unit)
        assertEquals("started", withTimeout(1_000L) { recovery.await() })
        assertEquals(RecoveryTrace.Outcome.COMPLETE, events.last().outcome)
        assertEquals(events.first().step, events.last().step)
        assertEquals(15L, events.last().durationMs)
    }

    @Test
    fun `nested spans pair by step and assign increasing step ids`() = runBlocking {
        val events = mutableListOf<RecoveryTrace.Event>()
        var now = 0L
        val trace = RecoveryTrace(clock = { now++ }, sink = events::add)

        trace.span(RecoveryTrace.Stage.RECOVERY) {
            trace.span(RecoveryTrace.Stage.ROUTE_PROOF) { "ok" }
        }

        assertEquals(4, events.size)
        assertEquals(listOf(RecoveryTrace.Outcome.BEGIN, RecoveryTrace.Outcome.BEGIN,
            RecoveryTrace.Outcome.COMPLETE, RecoveryTrace.Outcome.COMPLETE), events.map { it.outcome })
        assertTrue(events[0].step < events[1].step)
        assertEquals(events[0].step, events[3].step)
        assertEquals(events[1].step, events[2].step)
        assertEquals(3L, events[3].durationMs)
        assertTrue(events.all { it.durationMs >= 0L })
    }

    @Test
    fun `finish is idempotent and durations never become negative`() {
        val events = mutableListOf<RecoveryTrace.Event>()
        val times = ArrayDeque(listOf(50L, 40L, 30L))
        val trace = RecoveryTrace(clock = { times.removeFirst() }, sink = events::add)

        val step = trace.begin(RecoveryTrace.Stage.BLOCKER, attempt = 7)
        step.finish()
        step.finish(RecoveryTrace.Outcome.FAILED)

        assertEquals(2, events.size)
        assertEquals(events[0].step, events[1].step)
        assertEquals(7L, events[1].attempt)
        assertEquals(RecoveryTrace.Outcome.COMPLETE, events[1].outcome)
        assertTrue(events[1].durationMs >= 0L)
    }

    @Test
    fun `call and span classify failures while rethrowing the same throwable`() = runBlocking {
        val events = mutableListOf<RecoveryTrace.Event>()
        val trace = RecoveryTrace(clock = { 1L }, sink = events::add)
        val failure = IllegalStateException("failure")
        val timeout = TimeoutException("timeout")
        val cancelled = kotlinx.coroutines.CancellationException("cancelled")
        val wrappedTimeout = ExecutionException(CompletionException(timeout))
        val wrappedCancellation = CompletionException(ExecutionException(cancelled))

        assertSame(failure, runCatching { trace.call(RecoveryTrace.Stage.NATIVE_SETUP) { throw failure } }.exceptionOrNull())
        assertSame(timeout, runCatching { trace.call(RecoveryTrace.Stage.TUN_WAIT) { throw timeout } }.exceptionOrNull())
        assertSame(wrappedTimeout, runCatching {
            trace.call(RecoveryTrace.Stage.IPC_WAIT) { throw wrappedTimeout }
        }.exceptionOrNull())
        assertSame(cancelled, runCatching {
            trace.span(RecoveryTrace.Stage.RETRY_WAIT) { throw cancelled }
        }.exceptionOrNull())
        assertSame(wrappedCancellation, runCatching {
            trace.span(RecoveryTrace.Stage.IPC_CANCEL) { throw wrappedCancellation }
        }.exceptionOrNull())

        assertEquals(listOf(RecoveryTrace.Outcome.BEGIN, RecoveryTrace.Outcome.FAILED,
            RecoveryTrace.Outcome.BEGIN, RecoveryTrace.Outcome.TIMEOUT,
            RecoveryTrace.Outcome.BEGIN, RecoveryTrace.Outcome.TIMEOUT,
            RecoveryTrace.Outcome.BEGIN, RecoveryTrace.Outcome.CANCELLED,
            RecoveryTrace.Outcome.BEGIN, RecoveryTrace.Outcome.CANCELLED), events.map { it.outcome })
        assertEquals(events[0].step, events[1].step)
        assertEquals(events[2].step, events[3].step)
        assertEquals(events[4].step, events[5].step)
        assertEquals(events[6].step, events[7].step)
        assertEquals(events[8].step, events[9].step)
    }

    @Test
    fun `boolean outcomes preserve values and record false as failed`() = runBlocking {
        val events = mutableListOf<RecoveryTrace.Event>()
        val trace = RecoveryTrace(clock = { 1L }, sink = events::add)

        assertEquals(false, trace.call(RecoveryTrace.Stage.ROUTE_PROOF) { false })
        assertEquals(false, trace.span(RecoveryTrace.Stage.BLOCKER) { false })
        assertEquals(true, trace.call(RecoveryTrace.Stage.PUBLISH) { true })
        assertEquals(true, trace.span(RecoveryTrace.Stage.VPN_RELEASE) { true })

        assertEquals(
            listOf(
                RecoveryTrace.Outcome.BEGIN, RecoveryTrace.Outcome.FAILED,
                RecoveryTrace.Outcome.BEGIN, RecoveryTrace.Outcome.FAILED,
                RecoveryTrace.Outcome.BEGIN, RecoveryTrace.Outcome.COMPLETE,
                RecoveryTrace.Outcome.BEGIN, RecoveryTrace.Outcome.COMPLETE,
            ),
            events.map { it.outcome },
        )
        assertEquals(events[0].step, events[1].step)
        assertEquals(events[2].step, events[3].step)
        assertEquals(events[4].step, events[5].step)
        assertEquals(events[6].step, events[7].step)
    }

    @Test
    fun `coroutine timeout propagates and records timeout`() = runBlocking {
        val events = mutableListOf<RecoveryTrace.Event>()
        val trace = RecoveryTrace(clock = { 1L }, sink = events::add)
        val pending = CompletableDeferred<Unit>()

        val error = runCatching {
            trace.span(RecoveryTrace.Stage.IPC_WAIT) {
                withTimeout(1L) { pending.await() }
            }
        }.exceptionOrNull()

        assertTrue("timeout must propagate to the caller", error is TimeoutCancellationException)
        assertEquals(listOf(RecoveryTrace.Outcome.BEGIN, RecoveryTrace.Outcome.TIMEOUT), events.map { it.outcome })
        assertEquals(events[0].step, events[1].step)
    }

    @Test
    fun `caller cancellation runs cleanup and closes the exact pending trace span`() = runBlocking {
        val events = mutableListOf<RecoveryTrace.Event>()
        val trace = RecoveryTrace(clock = { 10L }, sink = events::add)
        val entered = CompletableDeferred<Unit>()
        val neverReleased = CompletableDeferred<Unit>()
        var cleanupRan = false
        val operation = async(start = CoroutineStart.UNDISPATCHED) {
            try {
                trace.span(RecoveryTrace.Stage.CORE_CLOSE) {
                    entered.complete(Unit)
                    neverReleased.await()
                }
            } finally {
                cleanupRan = true
            }
        }

        entered.await()
        assertEquals("a suspended lifecycle operation has a visible begin record", RecoveryTrace.Outcome.BEGIN, events.single().outcome)
        operation.cancelAndJoin()

        assertTrue("caller cancellation must run the operation's cleanup", cleanupRan)
        assertTrue("the cancelled operation must remain cancelled", operation.isCancelled)
        assertEquals(
            "the exact pending close span must finish as cancelled",
            listOf(RecoveryTrace.Outcome.BEGIN, RecoveryTrace.Outcome.CANCELLED),
            events.map { it.outcome },
        )
        assertEquals("cancellation must pair on the original step", events.first().step, events.last().step)
    }

    @Test
    fun `sink and clock failures cannot change operation result`() {
        val trace = RecoveryTrace(
            clock = { throw IllegalArgumentException("clock unavailable") },
            sink = { throw IllegalStateException("diagnostics unavailable") },
        )

        assertEquals("result", trace.call(RecoveryTrace.Stage.PUBLISH) { "result" })

        val lifecycleFailure = IllegalStateException("native close failed")
        val failingTrace = RecoveryTrace(clock = { 0L }, sink = { throw lifecycleFailure })
        assertSame(
            "a failing diagnostic sink must not replace the lifecycle failure",
            lifecycleFailure,
            runCatching { failingTrace.call(RecoveryTrace.Stage.CORE_CLOSE) { throw lifecycleFailure } }.exceptionOrNull(),
        )
    }

    @Test
    fun `event admission remains bounded and reports limit once`() {
        val events = mutableListOf<RecoveryTrace.Event>()
        val trace = RecoveryTrace(clock = { 0L }, sink = events::add)

        repeat(RecoveryTrace.MAX_STEPS + 20) { trace.begin(RecoveryTrace.Stage.RECOVERY).finish() }

        assertTrue(events.size <= RecoveryTrace.MAX_STEPS * 2 + 1)
        assertEquals(1, events.count { it.outcome == RecoveryTrace.Outcome.LIMIT })
        assertEquals(RecoveryTrace.Stage.RECOVERY, events.last { it.outcome == RecoveryTrace.Outcome.LIMIT }.stage)
        assertEquals(0L, events.last { it.outcome == RecoveryTrace.Outcome.LIMIT }.step)
    }
}
