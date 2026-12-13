package app.marten.client.bg

import java.io.File
import org.junit.Assert.assertTrue
import org.junit.Test

class CoreProcessServiceNetworkBindingSourceGuardTest {
    @Test
    fun `diagnostics binds only an open core to its verified network and fails closed otherwise`() {
        val service = source("CoreProcessService.kt")
        val diagnostics = section(service, "\"diagnostics\" -> {", "\"setup\" -> {")
        val setup = section(service, "\"setup\" -> {", "\"start\" ->")
        val remote = File("src/main/kotlin/app/marten/client/bg/RemoteMobile.kt").readText()
        val update = section(remote, "fun updateCrashReporting(", "private class PlatformLease")
        val boxService = File("src/main/kotlin/app/marten/client/bg/BoxService.kt").readText()
        val started = section(
            boxService,
            "private suspend fun markCoreRuntimeStarted(",
            "private suspend fun awaitTunRuntimeHealthForStarted()",
        )

        assertTrue("diagnostics admission must serialize with close on one lock", diagnostics.contains("synchronized(diagnosticsLock)"))
        assertTrue(
            "a queued stale proof cannot rebind after close seals the background owner",
            diagnostics.contains("backgroundOpen && network != null && connectivity.bindProcessToNetwork(network)"),
        )
        assertTrue("native diagnostics require the same admitted VPN network", diagnostics.contains("setNetworkAdmissionAllowed(admitted)"))
        assertTrue(
            "Crashlytics collection remains enabled only when both user opt-in and verified admission are true",
            diagnostics.contains("setCrashlyticsCollectionEnabled(enabled && admitted)"),
        )
        assertTrue("core setup opens diagnostics only for a real platform lease after native setup succeeds", setup.indexOf("Mobile.setup(") < setup.indexOf("if (platform != null) synchronized(diagnosticsLock) { backgroundOpen = true }"))
        assertTrue(
            "Flutter opt-out and current-version explicit consent gate strict-route admission to the core",
            update.contains("(enabled ?: true) && app.marten.client.crashreporting.EarlyCrashReports.hasConsent(Application.application)") &&
                update.contains("if (Settings.strictVpnRouteVerified)"),
        )
        assertTrue("the verified Started transition records proof before requesting diagnostics", started.indexOf("Settings.strictVpnRouteVerified = true") in 0 until started.indexOf("Mobile.updateCrashReporting()"))
    }

    @Test
    fun `close seals diagnostics before unbinding and completes native cleanup despite optional SDK failures`() {
        val service = source("CoreProcessService.kt")
        val close = section(service, "\"close\" -> {", "\"reset\" ->")

        val seal = close.indexOf("backgroundOpen = false")
        val denyNativeAdmission = close.indexOf("setNetworkAdmissionAllowed(false)")
        val disableCollection = close.indexOf("setCrashlyticsCollectionEnabled(false)")
        val releaseNetwork = close.indexOf("bindProcessToNetwork(null)")
        val nativeClose = close.indexOf("Mobile.close(request.getLong(\"mode\"))")
        val descriptorClose = close.indexOf("platforms.forEach { it.closeDescriptors() }")
        val checkRelease = close.indexOf("check(networkReleased)")

        assertTrue("close seals queued callbacks while holding the diagnostics lock", close.contains("synchronized(diagnosticsLock)") && seal >= 0)
        assertTrue("close revokes native network admission before releasing the binding", denyNativeAdmission > seal && releaseNetwork > denyNativeAdmission)
        assertTrue("optional Crashlytics disable cannot prevent core cleanup", disableCollection > seal && close.contains("runCatching {\n                                        com.google.firebase.crashlytics.FirebaseCrashlytics"))
        assertTrue("the exact process binding is released before native close", nativeClose > releaseNetwork)
        assertTrue("native close and transferred descriptor cleanup precede reporting unbind failure", descriptorClose > nativeClose && checkRelease > descriptorClose)
    }

    @Test
    fun `native network epochs reach the exact core and gate VPN route proof`() {
        val service = source("CoreProcessService.kt")
        val submit = section(service, "override fun submit(", "override fun onCreate()")
        val corePlatformStart = service.indexOf("private class CorePlatform(")
        require(corePlatformStart >= 0) { "missing CorePlatform forwarding adapter" }
        val corePlatform = service.substring(corePlatformStart)
        val remote = source("RemoteMobile.kt")
        val startListener = functionBody(corePlatform, "startDefaultInterfaceMonitor")
        val closeListener = functionBody(corePlatform, "closeDefaultInterfaceMonitor")
        val platformLeaseStart = remote.indexOf("private class PlatformLease")
        require(platformLeaseStart >= 0) { "missing RemoteMobile platform lease" }
        val platformLease = remote.substring(platformLeaseStart)
        val monitorProxy = section(platformLease, "\"monitor\" -> {", "\"unmonitor\" ->")
        val unmonitorProxy = section(platformLease, "\"unmonitor\" ->", "\"log\" ->")
        val synchronizeCall = functionBody(remote, "synchronizeNetwork")
        val boxService = source("BoxService.kt")
        val observed = functionBody(boxService, "onUnderlyingNetworkObserved")
        val transition = functionBody(boxService, "synchronizeNetworkTransition")
        val proof = functionBody(boxService, "checkVpnDataPlaneRoute")
        val proofValidation = functionBody(boxService, "recordVpnDataPlaneProof")

        assertTrue(
            "network sync must have a dedicated executor so it cannot queue behind lifecycle Start or cancellation",
            submit.contains("\"sync_network\" -> networkTransitions") &&
                submit.contains("\"sync_network\" -> Mobile.synchronizeNetwork(request.getLong(\"epoch\"), request.getBoolean(\"force\"))") &&
                service.contains("networkTransitions.shutdownNow()"),
        )
        assertTrue(
            "RemoteMobile must bind the request to its exact current core owner and forward epoch plus force mode",
            synchronizeCall.indexOf("val owner = current ?: error(\"Missing core network owner\")") >= 0 &&
                synchronizeCall.indexOf("return synchronizeBoundCoreNetwork(") >
                    synchronizeCall.indexOf("val owner = current ?: error(\"Missing core network owner\")") &&
                synchronizeCall.contains("isOwnerCurrent = { current === it && !it.retired.get() && it.lifetime.acceptsCallbacks() }") &&
                synchronizeCall.contains("isCurrent = isCurrent") &&
                synchronizeCall.contains("call(\"sync_network\", 5_000L, create = false, exactOwner = exactOwner)") &&
                synchronizeCall.contains("putLong(\"epoch\", epoch)") &&
                synchronizeCall.contains("putBoolean(\"force\", forceRouteRecovery)"),
        )
        assertTrue(
            "managed epoch handling must be opted in before the asynchronous Binder listener is registered",
            startListener.indexOf("Libbox.expectDefaultInterfaceNetworkEpochs(listener)") in
                0 until startListener.indexOf("call(\"monitor\"") &&
                startListener.indexOf("Libbox.expectDefaultInterfaceNetworkEpochs(listener)") <
                startListener.indexOf("registration.set(owner)") &&
                startListener.indexOf("owner.callback = object : ICoreNetworkListener.Stub()") <
                startListener.indexOf("registration.set(owner)") &&
                startListener.indexOf("registration.set(owner)") < startListener.indexOf("call(\"monitor\"") &&
                startListener.contains("call(\"monitor\") { putBinder(\"network_listener\", owner.callback.asBinder()) }"),
        )
        assertTrue(
            "each Binder callback must capture its exact listener registration and reject retired callbacks",
            startListener.contains("val owner = InterfaceRegistration(listener)") &&
                startListener.contains("if (registration.get() !== owner) return") &&
                startListener.contains("Libbox.updateDefaultInterfaceForNetwork(owner.listener, name, index, epoch)") &&
                startListener.contains("owner.listener.updateDefaultInterface(name, index)"),
        )
        assertTrue(
            "unmonitor must use exact owner CAS and retire that registration's callback Binder",
            closeListener.contains("owner?.listener === listener && registration.compareAndSet(owner, null)") &&
                closeListener.contains("call(\"unmonitor\") { putBinder(\"network_listener\", owner.callback.asBinder()) }"),
        )
        assertTrue(
            "RemoteMobile's per-lease proxy must validate captured owner and exact proxy identity for both callback forms",
            monitorProxy.contains("val proxy = object : NetworkEpochInterfaceListener") &&
                monitorProxy.windowed("current === owner && listener === this".length)
                    .count { it == "current === owner && listener === this" } == 2 &&
                monitorProxy.contains("listener = proxy") &&
                monitorProxy.contains("listenerBinder = callback.asBinder()") &&
                monitorProxy.contains("platform.startDefaultInterfaceMonitor(proxy)"),
        )
        assertTrue(
            "an old unmonitor Binder must not clear a newer proxy registration",
            unmonitorProxy.contains("if (listenerBinder == request.getBinder(\"network_listener\"))") &&
                unmonitorProxy.contains("listener?.let { platform.closeDefaultInterfaceMonitor(it) }") &&
                unmonitorProxy.contains("listener = null") &&
                unmonitorProxy.contains("listenerBinder = null"),
        )
        assertTrue(
            "the service generation must come from the callback's exact Android Network identity",
            observed.contains("DefaultNetworkMonitor.currentNetworkEpoch(serviceOwnerToken, network) ?: return") &&
                observed.contains("if (previous == network && generation == networkGeneration) return"),
        )
        assertTrue(
            "a VPN route proof must wait for native interface application and shared transition success first",
            transition.contains("DefaultNetworkMonitor.awaitInterfaceUpdate(serviceOwnerToken, generation)") &&
                transition.contains("Mobile.synchronizeNetwork(generation, forceRouteRecovery, isCurrent = ::current)") &&
                transition.contains("if (!completed || !current())") &&
                proof.indexOf("synchronizeNetworkTransition(networkGeneration)") in 0 until proof.indexOf("vpnDataPlaneProbe.run("),
        )
        assertTrue(
            "a proof from before forced recovery cannot be admitted after the transition revision changes",
            proof.contains("proofTransitionRevision != networkTransitionRevision") &&
                proofValidation.contains("transitionRevision = proofTransitionRevision") &&
                proofValidation.contains("synchronizedNetworkGeneration != proofNetworkGeneration"),
        )
    }

    private fun source(name: String): String {
        val candidates = listOf(
            File("src/main/kotlin/app/marten/client/bg/$name"),
            File("android/app/src/main/kotlin/app/marten/client/bg/$name"),
        )
        return candidates.firstOrNull { it.isFile }?.readText()
            ?: error("missing production source $name")
    }

    private fun section(source: String, startMarker: String, endMarker: String): String {
        val start = source.indexOf(startMarker)
        require(start >= 0) { "missing source marker: $startMarker" }
        val end = source.indexOf(endMarker, start + startMarker.length)
        require(end >= 0) { "missing source marker: $endMarker" }
        return source.substring(start, end)
    }

    private fun functionBody(source: String, name: String): String {
        val declaration = source.indexOf("fun $name(")
        require(declaration >= 0) { "missing function $name" }
        val open = source.indexOf('{', declaration)
        require(open >= 0) { "function $name has no body" }
        var depth = 0
        for (index in open until source.length) {
            when (source[index]) {
                '{' -> depth++
                '}' -> if (--depth == 0) return source.substring(open + 1, index)
            }
        }
        error("function $name body does not close")
    }
}
