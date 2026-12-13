package app.marten.native_resume

import android.content.Context
import java.io.File

/**
 * Publishes the encrypted snapshot and its native lifecycle metadata as one
 * app-private operation. It is shared by the foreground start path and by
 * automatically registered headless Flutter engines.
 */
object NativeResumeConfigPublisher {
    data class ClearRequest(val revision: Long)

    fun prepareClearRequest(): ClearRequest = ClearRequest(NativeResumeConfigStore.currentSnapshotRevision())
    /** Same-process service hook. The service captures/fences its exact owner. */
    @Volatile
    var captureProtectedSnapshotRevocation: (() -> ((String) -> Unit)?)? = null
    @Volatile
    var captureActiveSubscriptionRefresh: (() -> ((NativeResumeConfigStore.StoredConfig, String) -> Unit)?)? = null
    private const val PREFERENCES_NAME = "FlutterSharedPreferences"
    private const val ACTIVE_CONFIG_PATH = "flutter.active_config_path"
    private const val ACTIVE_PROFILE_NAME = "flutter.active_profile_name"
    private const val ACTIVE_CONFIG_USES_TURNCOAT = "flutter.active_config_uses_turncoat"
    private const val ACTIVE_CONFIG_FINGERPRINT = "flutter.active_config_fingerprint"

    @Synchronized
    fun store(context: Context, source: File, profileName: String): NativeResumeConfigStore.StoredConfig {
        val stored = NativeResumeConfigStore.storeFromPlaintextFile(context, source)
        check(
            preferences(context).edit()
                .putString(ACTIVE_CONFIG_PATH, stored.encryptedPath)
                .putString(ACTIVE_PROFILE_NAME, profileName)
                .putBoolean(ACTIVE_CONFIG_USES_TURNCOAT, stored.usesTurncoat)
                .putString(ACTIVE_CONFIG_FINGERPRINT, stored.fingerprint)
                .commit(),
        ) { "failed to publish native resume config metadata" }
        return stored
    }

    @Synchronized
    fun clear(context: Context, request: ClearRequest = prepareClearRequest()) {
        val revision = request.revision
        if (NativeResumeConfigStore.currentSnapshotRevision() != revision) return
        val revoke = captureProtectedSnapshotRevocation?.invoke()
        val protectedFingerprint = runCatching {
            NativeResumeConfigStore.protectedStoredFingerprint(context)
        }.getOrNull()
        var removed = false
        try {
            NativeResumeConfigStore.clearIfRevision(context, revision) {
                removed = true
                check(
                    preferences(context).edit()
                        .putString(ACTIVE_CONFIG_PATH, "")
                        .putString(ACTIVE_PROFILE_NAME, "")
                        .putBoolean(ACTIVE_CONFIG_USES_TURNCOAT, false)
                        .putString(ACTIVE_CONFIG_FINGERPRINT, "")
                        .commit(),
                ) { "failed to clear native resume config metadata" }
            }
        } finally {
            if (removed && protectedFingerprint != null) revoke?.invoke(protectedFingerprint)
        }
    }

    private fun preferences(context: Context) =
        context.getSharedPreferences(PREFERENCES_NAME, Context.MODE_PRIVATE)
}
