package app.marten.client.bg

import java.util.concurrent.CancellationException
import java.util.concurrent.TimeoutException
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import kotlinx.coroutines.TimeoutCancellationException

/** Event-only trace: no scheduler, I/O, network access or dependency on the core. */
internal class RecoveryTrace(
    private val clock: () -> Long,
    private val sink: (Event) -> Unit,
) {
    enum class Stage {
        RECOVERY, NETWORK_WAIT, MONITOR_DETACH, CLEANUP, BLOCKER, CORE_CLOSE,
        VPN_RELEASE, TUN_WAIT, CLEANUP_WAIT, SETUP_GATE, NATIVE_SETUP, CORE_START,
        CONFIG_LEASE, NATIVE_START, ROUTE_PROOF, RETRY_CLEANUP, RETRY_WAIT, PUBLISH,
        BIND, IPC_CLOSE, IPC_SETUP, IPC_START, IPC_CANCEL, IPC_RESET,
        PROCESS_DEATH, FORCE_CANCEL, FORCE_KILL, CLOSE_GATE, IPC_SEND, IPC_WAIT,
        PLATFORM_CLOSE,
    }

    enum class Outcome { BEGIN, COMPLETE, FAILED, CANCELLED, TIMEOUT, LIMIT }

    data class Event(
        val stage: Stage,
        val outcome: Outcome,
        val step: Long,
        val attempt: Long,
        val durationMs: Long,
    )

    companion object { const val MAX_STEPS = 128 }

    private val sequence = AtomicLong()
    private fun now(): Long = runCatching { clock() }.getOrDefault(0L)
    private fun emit(event: Event) { runCatching { sink(event) } }

    fun begin(stage: Stage, attempt: Long = 0L): Step {
        val id = sequence.incrementAndGet()
        val admitted = id <= MAX_STEPS
        val startedAt = now()
        if (admitted) emit(Event(stage, Outcome.BEGIN, id, attempt.coerceAtLeast(0), 0))
        if (id == MAX_STEPS + 1L) emit(Event(Stage.RECOVERY, Outcome.LIMIT, 0, 0, 0))
        return Step(stage, id, attempt.coerceAtLeast(0), startedAt, admitted)
    }

    inner class Step internal constructor(
        private val stage: Stage,
        private val id: Long,
        private val attempt: Long,
        private val startedAt: Long,
        private val admitted: Boolean,
    ) {
        private val finished = AtomicBoolean()
        fun finish(outcome: Outcome = Outcome.COMPLETE) {
            if (finished.compareAndSet(false, true) && admitted) {
                emit(Event(stage, outcome, id, attempt, (now() - startedAt).coerceAtLeast(0)))
            }
        }
    }

    fun <T> call(stage: Stage, attempt: Long = 0L, block: () -> T): T {
        val step = begin(stage, attempt)
        return try {
            block().also { step.finish(if (it == false) Outcome.FAILED else Outcome.COMPLETE) }
        } catch (error: Throwable) {
            step.finish(outcome(error))
            throw error
        }
    }

    suspend fun <T> span(stage: Stage, attempt: Long = 0L, block: suspend () -> T): T {
        val step = begin(stage, attempt)
        return try {
            block().also { step.finish(if (it == false) Outcome.FAILED else Outcome.COMPLETE) }
        } catch (error: Throwable) {
            step.finish(outcome(error))
            throw error
        }
    }

    private fun outcome(error: Throwable): Outcome {
        // Future/Binder wrappers preserve cause types; never inspect error text.
        var cause = error
        repeat(6) {
            when (cause) {
                is TimeoutCancellationException -> return Outcome.TIMEOUT
                is CancellationException -> return Outcome.CANCELLED
                is TimeoutException -> return Outcome.TIMEOUT
            }
            cause = cause.cause?.takeUnless { it === cause } ?: return Outcome.FAILED
        }
        return Outcome.FAILED
    }
}

internal suspend fun <T> recoveryStep(
    trace: RecoveryTrace?,
    stage: RecoveryTrace.Stage,
    attempt: Long = 0L,
    block: suspend () -> T,
): T = if (trace == null) block() else trace.span(stage, attempt, block)
