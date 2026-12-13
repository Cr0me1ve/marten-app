package app.marten.client

import android.content.Context
import android.os.Build
import android.provider.Settings

/** Reads only the configured mode, including while offline. Never reads the provider hostname. */
internal object PrivateDnsSettings {
    fun readMode(context: Context): String = readMode(Build.VERSION.SDK_INT) { key ->
        Settings.Global.getString(context.contentResolver, key)
    }

    internal fun readMode(sdkInt: Int, readSetting: (String) -> String?): String {
        if (sdkInt < Build.VERSION_CODES.P) return "unsupported"
        return try {
            val configured = readSetting("private_dns_mode")
            val mode = if (configured.isNullOrBlank()) readSetting("private_dns_default_mode") else configured
            when (mode) {
                "hostname" -> "hostname"
                "opportunistic" -> "automatic"
                "off" -> "off"
                else -> "unknown"
            }
        } catch (_: Exception) {
            // Some OEMs restrict this setting. Unavailable is not evidence that it is off.
            "unknown"
        }
    }
}
