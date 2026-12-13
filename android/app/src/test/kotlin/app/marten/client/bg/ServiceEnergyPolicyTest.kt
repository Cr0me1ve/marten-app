package app.marten.client.bg

import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ServiceEnergyPolicyTest {
    @Test
    fun `core watchdog cadence stays sparse across recovery and screen states`() {
        val cases = listOf(
            WatchdogCase("recovering while interactive", recovering = true, interactive = true, expectedMs = 5_000L),
            WatchdogCase("recovering with screen off", recovering = true, interactive = false, expectedMs = 15_000L),
            WatchdogCase("steady while interactive", recovering = false, interactive = true, expectedMs = 15_000L),
            WatchdogCase("steady with screen off", recovering = false, interactive = false, expectedMs = 15_000L),
        )
        cases.forEach { case ->
            assertEquals(
                case.name,
                case.expectedMs,
                coreWatchdogPollDelayMs(recoveryInProgress = case.recovering, deviceInteractive = case.interactive),
            )
        }
    }

    @Test
    fun `contended admission backs off monotonically and caps foreground and background retries`() {
        val cases = listOf(
            DelayCase("first interactive retry", 0, true, 5_000L),
            DelayCase("second interactive retry", 1, true, 5_000L),
            DelayCase("third interactive retry", 2, true, 8_000L),
            DelayCase("fourth interactive retry", 3, true, 16_000L),
            DelayCase("fifth interactive retry", 4, true, 32_000L),
            DelayCase("interactive cap", 5, true, 60_000L),
            DelayCase("interactive cap remains stable", 99, true, 60_000L),
            DelayCase("first screen-off retry", 0, false, 15_000L),
            DelayCase("screen-off retry below floor", 2, false, 15_000L),
            DelayCase("screen-off exponential retry", 3, false, 16_000L),
            DelayCase("screen-off cap", 99, false, 60_000L),
        )
        cases.forEach { case ->
            assertEquals(
                case.name,
                case.expectedMs,
                coreRecoveryAdmissionRetryDelayMs(case.attempts, case.interactive),
            )
        }

        for (interactive in listOf(false, true)) {
            val samples = (0..100).map { coreRecoveryAdmissionRetryDelayMs(it, interactive) }
            assertTrue("retry delay must never shrink as contention grows", samples.zipWithNext().all { (before, after) -> after >= before })
            assertTrue("retry delay must remain capped", samples.all { it <= 60_000L })
        }
    }

    @Test
    fun `startup runtime monitor uses the shared sparse screen-aware watchdog cadence`() {
        val boxService = sourceFile("BoxService.kt")
        val runtimeMonitor = functionBody(boxService, "startCoreRuntimeMonitor")

        assertFalse(
            "the removed 250 ms runtime-monitor constant must not be reintroduced",
            boxService.contains("CORE_RUNTIME_MONITOR_POLL_MS"),
        )
        assertTrue(
            "startup recovery must delegate its delay to the common 5 s interactive / 15 s background policy",
            runtimeMonitor.contains("coreWatchdogPollDelayMs(") &&
                runtimeMonitor.contains("recoveryInProgress = true") &&
                runtimeMonitor.contains("deviceInteractive = Application.powerManager.isInteractive"),
        )
        assertFalse(
            "startup recovery must not keep a hard-coded tight polling delay",
            runtimeMonitor.contains("delay(250L)"),
        )
    }

    @Test
    fun `vpn ownership supervision is event driven with bounded confirmation`() {
        val boxService = sourceFile("BoxService.kt")
        val ownershipMonitor = functionBody(boxService, "startExternalVpnWatchdog")

        assertFalse("ownership checks must not poll on a fixed screen-aware timer", ownershipMonitor.contains("vpnOwnershipWatchdogPollDelayMs"))
        assertTrue("only a suspected ownership loss may wait for bounded confirmation", ownershipMonitor.contains("delay(CORE_WATCHDOG_CONFIRM_MS)"))
        assertTrue("stable ownership must park for a network callback", ownershipMonitor.contains("changes.receive()"))
        assertTrue("ownership loss must retain its bounded miss confirmation policy", ownershipMonitor.contains("EXTERNAL_VPN_OWNERSHIP_LOSS_CONFIRMATIONS"))
    }

    @Test
    fun `selected route monitor speeds degraded checks and spaces stable proof by screen state`() {
        val cases = listOf(
            RouteDelayCase("degraded and interactive", degraded = true, interactive = true, expectedMs = 5_000L),
            RouteDelayCase("degraded screen-off floor", degraded = true, interactive = false, expectedMs = 15_000L),
            RouteDelayCase("stable and interactive", degraded = false, interactive = true, expectedMs = 5 * 60_000L),
            RouteDelayCase("stable screen-off", degraded = false, interactive = false, expectedMs = 30 * 60_000L),
        )
        cases.forEach { case ->
            assertEquals(
                case.name,
                case.expectedMs,
                selectedRouteWatchdogPollDelayMs(degraded = case.degraded, deviceInteractive = case.interactive),
            )
        }
    }

    @Test
    fun `screen and doze transitions rearm the current route proof deadline`() {
        val boxService = sourceFile("BoxService.kt")
        val receiverStart = boxService.indexOf("private val receiver = object : BroadcastReceiver")
        val receiverEnd = boxService.indexOf("private fun registerServiceReceiverIfNeeded()", receiverStart)
        assertTrue("service receiver must be present", receiverStart >= 0 && receiverEnd > receiverStart)
        val receiver = boxService.substring(receiverStart, receiverEnd)

        listOf(
            "PowerManager.ACTION_DEVICE_IDLE_MODE_CHANGED ->",
            "Intent.ACTION_SCREEN_ON ->",
            "Intent.ACTION_SCREEN_OFF ->",
            "Intent.ACTION_USER_PRESENT ->",
        ).forEach { event ->
            val eventStart = receiver.indexOf(event)
            assertTrue("$event must wake schedule recalculation", eventStart >= 0)
            val branchEnd = receiver.indexOf("\n                }", eventStart).let { if (it < 0) receiver.length else it }
            val branch = receiver.substring(eventStart, branchEnd)
            assertTrue("$event must re-arm the existing monitor", branch.contains("routeHealthMonitor?.rearm()"))
            assertFalse("$event must not start an immediate second route-check lane", branch.contains("requestRouteWatchdogCheck("))
        }
    }

    @Test
    fun `service CAPTCHA retry keeps its exponential floor and one minute ceiling`() {
        val cases = listOf(
            DelayCase("first interactive retry", 0, true, 2_000L),
            DelayCase("second interactive retry", 1, true, 4_000L),
            DelayCase("third interactive retry", 2, true, 8_000L),
            DelayCase("fourth interactive retry", 3, true, 16_000L),
            DelayCase("fifth interactive retry", 4, true, 32_000L),
            DelayCase("interactive cap", 5, true, 60_000L),
            DelayCase("interactive cap remains stable", 99, true, 60_000L),
            DelayCase("screen-off floor", 0, false, 15_000L),
            DelayCase("screen-off floor applies before exponential growth", 2, false, 15_000L),
            DelayCase("screen-off exponential retry", 3, false, 16_000L),
            DelayCase("screen-off cap", 99, false, 60_000L),
        )
        cases.forEach { case ->
            assertEquals(
                case.name,
                case.expectedMs,
                serviceCaptchaControlRetryDelayMs(case.attempts, case.interactive),
            )
        }
    }

    @Test
    fun `vpn service and manifest avoid wake-lock usage and permissions`() {
        val boxService = sourceFile("BoxService.kt")
        val manifest = sourceFileFromRoot("src/main/AndroidManifest.xml")

        assertFalse(boxService.contains("newWakeLock"))
        assertFalse(boxService.contains("PARTIAL_WAKE_LOCK"))
        assertFalse(manifest.contains("Marten:VpnService"))
        assertFalse(manifest.contains("android.permission.WAKE_LOCK"))
    }

    @Test
    fun `network recovery waits for a physical callback and bounds expensive route work`() {
        val boxService = sourceFile("BoxService.kt")
        val recovery = functionBody(boxService, "recoverNetworkRoute(")
        val startupVerification = functionBody(boxService, "verifyNativeStartupRoute(")

        val noNetwork = recovery.indexOf("underlyingNetworkInitialized && observedUnderlyingNetwork == null")
        val requireNetwork = recovery.indexOf("DefaultNetworkMonitor.require()", noNetwork)
        val waitReturns = recovery.indexOf("return", requireNetwork)
        val reset = recovery.indexOf("val resetResult", waitReturns)
        assertTrue(
            "without an underlying network, route recovery must park on the connectivity callback before resetting the core",
            noNetwork >= 0 && requireNetwork > noNetwork && waitReturns > requireNetwork && reset > waitReturns,
        )
        val noNetworkBranch = recovery.substring(noNetwork, reset)
        assertFalse(
            "a missing network must not use the route retry timer as a polling source",
            noNetworkBranch.contains("delay(NETWORK_ROUTE_RECOVERY_RETRY_MS)"),
        )
        assertTrue(
            "an active core recovery owns recovery instead of competing with a route reset",
            recovery.indexOf("if (coreRecoveryInProgress)") in 0 until reset,
        )
        assertTrue(
            "an active route check owns verification instead of a parallel probe",
            recovery.contains("if (!beginRouteWatchdogCheck())") && recovery.contains("endRouteWatchdogCheck()"),
        )
        assertTrue(
            "network route recovery must cap expensive reset/probe attempts at three",
            boxService.contains("private const val NETWORK_ROUTE_RECOVERY_MAX_ATTEMPTS = 3") &&
                recovery.contains("routeAttempt >= NETWORK_ROUTE_RECOVERY_MAX_ATTEMPTS"),
        )

        val startupNoNetwork = startupVerification.indexOf("underlyingNetworkInitialized && observedUnderlyingNetwork == null")
        val startupRequire = startupVerification.indexOf("DefaultNetworkMonitor.require()", startupNoNetwork)
        val startupContinue = startupVerification.indexOf("continue", startupRequire)
        val startupProbe = startupVerification.indexOf("attempt += 1", startupContinue)
        assertTrue(
            "startup route verification must wait for the connectivity callback rather than polling every 700 ms",
            startupNoNetwork >= 0 && startupRequire > startupNoNetwork &&
                startupContinue > startupRequire && startupProbe > startupContinue,
        )
        assertFalse(
            startupVerification.substring(startupNoNetwork, startupProbe).contains("delay(STARTUP_ROUTE_VERIFY_RETRY_MS)"),
        )
    }

    private fun sourceFile(name: String): String = sourceFromCandidates(
        listOf(
            "src/main/kotlin/app/marten/client/bg/$name",
            "android/src/main/kotlin/app/marten/client/bg/$name",
            "../android/src/main/kotlin/app/marten/client/bg/$name",
        ),
    )

    private fun sourceFileFromRoot(relative: String): String = sourceFromCandidates(
        listOf(
            relative,
            "android/$relative",
            "../android/$relative",
        ),
    )

    private fun sourceFromCandidates(candidates: List<String>): String {
        val source = candidates
            .asSequence()
            .map { File(it) }
            .firstOrNull { it.isFile }

        check(source != null) { "missing production source among: ${candidates.joinToString()}" }
        return source.readText()
    }

    private fun functionBody(source: String, name: String): String {
        val declaration = source.indexOf("fun $name")
        check(declaration >= 0) { "function $name not found" }
        val start = source.indexOf('{', declaration)
        check(start >= 0) { "function $name has no body" }
        var depth = 0
        for (index in start until source.length) {
            when (source[index]) {
                '{' -> depth++
                '}' -> if (--depth == 0) return source.substring(start, index + 1)
            }
        }
        error("function $name body does not close")
    }

    private data class DelayCase(
        val name: String,
        val attempts: Int,
        val interactive: Boolean,
        val expectedMs: Long,
    )

    private data class WatchdogCase(
        val name: String,
        val recovering: Boolean,
        val interactive: Boolean,
        val expectedMs: Long,
    )

    private data class RouteDelayCase(
        val name: String,
        val degraded: Boolean,
        val interactive: Boolean,
        val expectedMs: Long,
    )
}
