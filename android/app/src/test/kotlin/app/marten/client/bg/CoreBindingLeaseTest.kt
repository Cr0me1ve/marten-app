package app.marten.client.bg

import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class CoreBindingLeaseTest {
    @Test
    fun `only a scheduled lease can issue a bind`() {
        for (phase in CoreBindingLease.Phase.values()) {
            val lease = leaseAt(phase)
            assertEquals("issue from $phase", phase == CoreBindingLease.Phase.SCHEDULED, lease.issue())
            assertEquals(
                "rejected issue must preserve $phase",
                if (phase == CoreBindingLease.Phase.SCHEDULED) CoreBindingLease.Phase.ISSUED else phase,
                lease.phase,
            )
            assertFalse("a duplicate issue cannot own a second bind", lease.issue())
        }
    }

    @Test
    fun `retirement distinguishes unissued work from a possible live process`() {
        for (phase in CoreBindingLease.Phase.values()) {
            val lease = leaseAt(phase)
            val unissued = phase in setOf(CoreBindingLease.Phase.SCHEDULED, CoreBindingLease.Phase.RETIRED_UNISSUED)
            val retired = when {
                unissued -> CoreBindingLease.Phase.RETIRED_UNISSUED
                phase == CoreBindingLease.Phase.RELEASED -> CoreBindingLease.Phase.RELEASED
                else -> CoreBindingLease.Phase.RETIRED_ISSUED
            }
            repeat(2) {
                assertEquals("retirement admission from $phase", unissued, lease.retire())
                assertEquals(retired, lease.phase)
            }
            lease.attach()
            assertEquals("late attach must never revive a retired owner", retired, lease.phase)
        }
    }

    @Test
    fun `only an issued lease can attach and release is terminal from every phase`() {
        for (phase in CoreBindingLease.Phase.values()) {
            val lease = leaseAt(phase)
            lease.attach()
            assertEquals(
                "attach from $phase",
                if (phase == CoreBindingLease.Phase.ISSUED) CoreBindingLease.Phase.ATTACHED else phase,
                lease.phase,
            )
            repeat(2) { lease.release() }
            lease.attach()
            assertFalse(lease.issue())
            assertFalse(lease.retire())
            assertEquals(CoreBindingLease.Phase.RELEASED, lease.phase)
            assertTrue("a fresh lease is independent of the released owner", CoreBindingLease().issue())
        }
    }

    @Test
    fun `issuing and retiring concurrently has exactly one ownership outcome`() {
        val workers = Executors.newFixedThreadPool(2)
        try {
            repeat(40) { iteration ->
                val lease = CoreBindingLease()
                val start = CountDownLatch(1)
                val issued = workers.submit<Boolean> { start.await(); lease.issue() }
                val unissued = workers.submit<Boolean> { start.await(); lease.retire() }
                start.countDown()
                val didIssue = issued.get(2, TimeUnit.SECONDS)
                val safeToRetry = unissued.get(2, TimeUnit.SECONDS)
                assertEquals("iteration $iteration cannot both issue and retire as unissued", !didIssue, safeToRetry)
                assertEquals(
                    if (didIssue) CoreBindingLease.Phase.RETIRED_ISSUED else CoreBindingLease.Phase.RETIRED_UNISSUED,
                    lease.phase,
                )
            }
        } finally {
            workers.shutdownNow()
            assertTrue(workers.awaitTermination(2, TimeUnit.SECONDS))
        }
    }

    private fun leaseAt(phase: CoreBindingLease.Phase) = CoreBindingLease().apply {
        when (phase) {
            CoreBindingLease.Phase.SCHEDULED -> Unit
            CoreBindingLease.Phase.ISSUED -> assertTrue(issue())
            CoreBindingLease.Phase.ATTACHED -> { assertTrue(issue()); attach() }
            CoreBindingLease.Phase.RETIRED_UNISSUED -> assertTrue(retire())
            CoreBindingLease.Phase.RETIRED_ISSUED -> { assertTrue(issue()); assertFalse(retire()) }
            CoreBindingLease.Phase.RELEASED -> release()
        }
        assertEquals(phase, this.phase)
    }
}
