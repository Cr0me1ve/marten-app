package app.marten.client

import app.marten.client.constant.Alert
import app.marten.client.constant.Status
import org.junit.Assert.assertEquals
import org.junit.Test

class ServiceAlertPolicyTest {
    @Test
    fun `only a stale stopped event is suppressed while a bound service is still started`() {
        val boundStatusCases = listOf(
            BoundStatusCase("no bound owner", null, expectedDelivery = true),
            BoundStatusCase("starting owner", Status.Starting, expectedDelivery = true),
            BoundStatusCase("live owner", Status.Started, expectedDelivery = false),
            BoundStatusCase("stopping owner", Status.Stopping, expectedDelivery = true),
            BoundStatusCase("stopped owner", Status.Stopped, expectedDelivery = true),
        )

        boundStatusCases.forEach { case ->
            assertEquals(
                "a retained stopped alert must not replace the status of ${case.name}",
                case.expectedDelivery,
                shouldDeliverServiceAlert(
                    event = ServiceEvent(Status.Stopped, Alert.VpnRevoked),
                    boundStatus = case.status,
                ),
            )
        }
    }

    @Test
    fun `non stopped service events remain deliverable even while a bound owner is started`() {
        listOf(Status.Starting, Status.Started, Status.Stopping).forEach { eventStatus ->
            assertEquals(
                "the stale-stop filter applies only to terminal stopped events",
                true,
                shouldDeliverServiceAlert(
                    event = ServiceEvent(eventStatus, Alert.StartService),
                    boundStatus = Status.Started,
                ),
            )
        }
    }

    private data class BoundStatusCase(
        val name: String,
        val status: Status?,
        val expectedDelivery: Boolean,
    )
}
