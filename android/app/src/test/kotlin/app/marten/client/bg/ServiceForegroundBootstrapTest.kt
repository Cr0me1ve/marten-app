package app.marten.client.bg

import android.Manifest
import android.app.Notification
import android.app.Service
import android.content.Intent
import android.content.res.Resources
import android.content.pm.PackageManager
import android.os.IBinder
import app.marten.client.R
import app.marten.client.constant.Status
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.Shadows
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = NoopApplication::class)
class ServiceForegroundBootstrapTest {
    @Test
    fun `bootstrap foreground notification is promoted without notification permission for each service status`() {
        val service = Robolectric.buildService(RecordingForegroundService::class.java).create().get()
        Shadows.shadowOf(service.application).denyPermissions(Manifest.permission.POST_NOTIFICATIONS)
        assertEquals(
            PackageManager.PERMISSION_DENIED,
            service.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS),
        )

        val expectedText = linkedMapOf(
            Status.Stopped to "Starting",
            Status.Starting to "Starting",
            Status.Started to "Connected",
            Status.Stopping to "Stopping",
        )

        expectedText.forEach { (status, expected) ->
            ServiceNotification.promote(service, status)

            val notification = Shadows.shadowOf(service).lastForegroundNotification
            assertNotNull("promotion for $status must call startForeground", notification)
            assertEquals(expected, notification?.extras?.getCharSequence(Notification.EXTRA_TEXT))
        }
    }

    @Test
    fun `passive wrapper create and destroy lifecycle does not promote foreground presentation`() {
        listOf(
            ProxyService::class.java,
            VPNService::class.java,
        ).forEach { serviceClass ->
            val controller = Robolectric.buildService(serviceClass)
            val service = controller.create().get()

            assertNull(
                "${serviceClass.simpleName} must not promote during onCreate",
                Shadows.shadowOf(service).lastForegroundNotification,
            )

            controller.destroy()

            assertNull(
                "${serviceClass.simpleName} must remain unpromoted after passive destruction",
                Shadows.shadowOf(service).lastForegroundNotification,
            )
        }
    }

    @Test
    fun `VPN revoke before passive binding does not require a constructed BoxService`() {
        val controller = Robolectric.buildService(VPNService::class.java)
        val service = controller.create().get()

        assertNull(Shadows.shadowOf(service).lastForegroundNotification)
        service.onRevoke()
        assertNull(Shadows.shadowOf(service).lastForegroundNotification)

        controller.destroy()
    }

    private class RecordingForegroundService : Service() {
        private var notificationResources: Resources? = null

        override fun onBind(intent: Intent): IBinder? = null

        override fun getResources(): Resources {
            notificationResources?.let { return it }
            return NotificationTestResources(super.getResources()).also { notificationResources = it }
        }
    }

    private class NotificationTestResources(base: Resources) :
        Resources(base.assets, base.displayMetrics, base.configuration) {
        private val strings = mapOf(
            R.string.notification_channel_name to "Marten service",
            R.string.status_starting to "Starting",
            R.string.status_started to "Connected",
            R.string.status_stopping to "Stopping",
        )

        override fun getString(id: Int): String = strings[id] ?: super.getString(id)

        override fun getText(id: Int): CharSequence = strings[id] ?: super.getText(id)
    }
}
