package app.marten.client.bg

import android.content.Context
import android.os.SystemClock
import java.util.Locale

/** Uses the existing ordered writer and export; never reads core or Android network state. */
internal object RecoveryDiagnostics {
    fun trace(context: Context, generation: Long = 0L, component: String = "recovery"): RecoveryTrace {
        val request = ConnectionDiagnostics.nextAttemptId()
        return RecoveryTrace(SystemClock::elapsedRealtime) { event ->
            ConnectionDiagnostics.record(
                context, component = component, event = "recovery_step",
                outcome = event.outcome.name.lowercase(Locale.ROOT),
                requestId = request, generation = generation, attempt = event.attempt,
                durationMs = event.durationMs, stage = event.stage.name.lowercase(Locale.ROOT),
                step = event.step, captureNetworkSnapshot = false,
            )
        }
    }
}
