package app.marten.client.bg

import android.app.Service
import android.content.Intent
import app.marten.client.crashreporting.NativeCrashDiagnostics
import app.marten.core.libbox.InterfaceUpdateListener
import app.marten.core.libbox.Notification

class ProxyService :
    Service(),
    PlatformInterfaceWrapper {
    private lateinit var service: BoxService

    override fun onCreate() {
        super.onCreate()
        NativeCrashDiagnostics.logPhase("proxy_service", "on_create_start")
        NativeCrashDiagnostics.logPhase("proxy_service", "on_create_complete")
    }

    private fun getOrCreateService(): BoxService {
        if (!::service.isInitialized) service = BoxService(this, this)
        return service
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (::service.isInitialized) service.ensureForegroundForCommand() else ServiceNotification.promote(this)
        return try {
            getOrCreateService().onStartCommand(intent, flags)
        } catch (error: Throwable) {
            if (!::service.isInitialized) {
                ServiceNotification.clearBootstrap(this)
                stopSelf()
            }
            throw error
        }
    }

    override fun onBind(intent: Intent) = getOrCreateService().onBind(intent)

    override fun onDestroy() {
        NativeCrashDiagnostics.logPhase("proxy_service", "on_destroy_start")
        try {
            if (::service.isInitialized) {
                service.onDestroy()
            } else {
                ServiceNotification.clearBootstrap(this)
            }
        } finally {
            super.onDestroy()
            NativeCrashDiagnostics.logPhase("proxy_service", "on_destroy_complete")
        }
    }

    override fun startDefaultInterfaceMonitor(listener: InterfaceUpdateListener) =
        service.startDefaultInterfaceMonitor(listener)

    override fun closeDefaultInterfaceMonitor(listener: InterfaceUpdateListener) =
        service.closeDefaultInterfaceMonitor(listener)

    override fun sendNotification(notification: Notification) = service.sendNotification(notification)

    override fun writePlatformLog(message: String) = service.writeDebugMessage(message)
}
