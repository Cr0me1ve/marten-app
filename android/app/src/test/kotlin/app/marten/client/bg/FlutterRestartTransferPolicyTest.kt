package app.marten.client.bg

import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class FlutterRestartTransferPolicyTest {
    @Test
    fun `accepted restart transfer commits once and survives a delayed Flutter end`() {
        val owner = ServiceLifecycleOwnership.acquire()
        val restartToken = requireNotNull(ServiceLifecycleOwnership.tryAcquireFlutterRestart())
        var commits = 0

        try {
            assertTrue(
                ServiceLifecycleOwnership.transferFlutterRestartToNativeRecovery(owner, restartToken) {
                    commits++
                },
            )

            assertTrue("accepted recovery must publish its prepared state once", commits == 1)
            assertFalse("the transferred Flutter lease must no longer validate", ServiceLifecycleOwnership.isFlutterRestartLeaseCurrent(restartToken))
            assertTrue("the exact service owner must own native recovery", ServiceLifecycleOwnership.ownsNativeRecovery(owner))
            assertNull("native recovery must block another Flutter restart", ServiceLifecycleOwnership.tryAcquireFlutterRestart())

            ServiceLifecycleOwnership.releaseFlutterRestart(restartToken)

            assertTrue("a delayed end for the old Flutter token must not release native recovery", ServiceLifecycleOwnership.ownsNativeRecovery(owner))
        } finally {
            ServiceLifecycleOwnership.releaseFlutterRestart(restartToken)
            ServiceLifecycleOwnership.releaseNativeRecovery(owner)
        }
    }

    @Test
    fun `terminal Stop before restart transfer rejects commit and recovery ownership`() {
        val owner = ServiceLifecycleOwnership.acquire()
        val restartToken = requireNotNull(ServiceLifecycleOwnership.tryAcquireFlutterRestart())
        var commitRan = false

        try {
            ServiceLifecycleOwnership.invalidateFlutterRestartForTerminalStop(explicitUserStop = true)

            assertFalse(
                "a restart lease invalidated by Stop cannot transfer to native recovery",
                ServiceLifecycleOwnership.transferFlutterRestartToNativeRecovery(owner, restartToken) {
                    commitRan = true
                },
            )
            assertFalse("rejected transfer must not publish the prepared config", commitRan)
            assertFalse("Stop must keep the old restart lease invalid", ServiceLifecycleOwnership.isFlutterRestartLeaseCurrent(restartToken))
            assertFalse("Stop must win over an uncommitted recovery handoff", ServiceLifecycleOwnership.ownsNativeRecovery(owner))
        } finally {
            ServiceLifecycleOwnership.releaseFlutterRestart(restartToken)
            ServiceLifecycleOwnership.releaseNativeRecovery(owner)
            ServiceLifecycleOwnership.admitExplicitUserSession(explicitStartLease = null) {}
        }
    }

    @Test
    fun `replacement service owner rejects predecessor restart transfer`() {
        val predecessor = ServiceLifecycleOwnership.acquire()
        val restartToken = requireNotNull(ServiceLifecycleOwnership.tryAcquireFlutterRestart())
        val successor = ServiceLifecycleOwnership.acquire()
        var commitRan = false

        try {
            assertFalse(
                "a predecessor's exact token cannot transfer after Android installs another service owner",
                ServiceLifecycleOwnership.transferFlutterRestartToNativeRecovery(predecessor, restartToken) {
                    commitRan = true
                },
            )
            assertFalse("stale-owner rejection must not commit recovery configuration", commitRan)
            assertFalse("the predecessor cannot own recovery under a replacement service", ServiceLifecycleOwnership.ownsNativeRecovery(predecessor))
            assertFalse("the replacement owner must not inherit a predecessor handoff", ServiceLifecycleOwnership.ownsNativeRecovery(successor))
        } finally {
            ServiceLifecycleOwnership.releaseFlutterRestart(restartToken)
            ServiceLifecycleOwnership.releaseNativeRecovery(predecessor)
            ServiceLifecycleOwnership.releaseNativeRecovery(successor)
        }
    }

    @Test
    fun `delayed old end cannot release a newer restart lease after Stop admits a new session`() {
        val owner = ServiceLifecycleOwnership.acquire()
        val oldToken = requireNotNull(ServiceLifecycleOwnership.tryAcquireFlutterRestart())

        try {
            ServiceLifecycleOwnership.invalidateFlutterRestartForTerminalStop(explicitUserStop = true)
            ServiceLifecycleOwnership.admitExplicitUserSession(explicitStartLease = null) {}
            val newToken = requireNotNull(ServiceLifecycleOwnership.tryAcquireFlutterRestart())

            assertTrue("a new accepted restart must own its new session lease", ServiceLifecycleOwnership.isFlutterRestartLeaseCurrent(newToken))
            assertFalse("Stop must advance the token before the next session", oldToken == newToken)

            ServiceLifecycleOwnership.releaseFlutterRestart(oldToken)

            assertTrue("the old call's delayed end must preserve the newer lease", ServiceLifecycleOwnership.isFlutterRestartLeaseCurrent(newToken))
        } finally {
            ServiceLifecycleOwnership.releaseFlutterRestart(oldToken)
            // Stop can supersede the new lease, making this release harmless if
            // the new token was already invalidated during assertion cleanup.
            ServiceLifecycleOwnership.invalidateFlutterRestartForTerminalStop()
            ServiceLifecycleOwnership.releaseNativeRecovery(owner)
            ServiceLifecycleOwnership.admitExplicitUserSession(explicitStartLease = null) {}
        }
    }
}
