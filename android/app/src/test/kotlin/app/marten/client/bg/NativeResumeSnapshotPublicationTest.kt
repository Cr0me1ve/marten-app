package app.marten.client.bg

import android.content.Context
import app.marten.native_resume.NativeResumeConfigPublisher
import app.marten.native_resume.NativeResumeConfigStore
import java.io.File
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(application = android.app.Application::class, sdk = [28])
class NativeResumeSnapshotPublicationTest {
    private val context: Context
        get() = RuntimeEnvironment.getApplication()

    private val storedFile: File
        get() = File(File(context.noBackupFilesDir, "marten-recovery"), "session.v1.enc")

    private var previousRevocationCapture: (() -> ((String) -> Unit)?)? = null

    @Before
    fun resetNativeResumeState() {
        previousRevocationCapture = NativeResumeConfigPublisher.captureProtectedSnapshotRevocation
        NativeResumeConfigPublisher.captureProtectedSnapshotRevocation = null
        NativeResumeConfigStore.clear(context)
        preferences().edit().clear().commit()
    }

    @After
    fun restoreNativeResumeState() {
        NativeResumeConfigStore.clear(context)
        preferences().edit().clear().commit()
        NativeResumeConfigPublisher.captureProtectedSnapshotRevocation = previousRevocationCapture
    }

    @Test
    fun `queued old clear request preserves newer snapshot and metadata`() {
        val queuedRequest = NativeResumeConfigPublisher.prepareClearRequest()
        NativeResumeConfigStore.clear(context)
        val replacement = installReplacementSnapshot("replacement-profile")
        var revocationCaptureCalls = 0
        NativeResumeConfigPublisher.captureProtectedSnapshotRevocation = {
            revocationCaptureCalls += 1
            null
        }

        NativeResumeConfigPublisher.clear(context, queuedRequest)

        assertArrayEquals(replacement, storedFile.readBytes())
        assertMetadata("replacement-profile")
        assertEquals("stale requests must be rejected before revocation capture", 0, revocationCaptureCalls)
    }

    @Test
    fun `current clear request removes snapshot and metadata`() {
        installReplacementSnapshot("current-profile")
        val request = NativeResumeConfigPublisher.prepareClearRequest()
        var revocationCaptureCalls = 0
        NativeResumeConfigPublisher.captureProtectedSnapshotRevocation = {
            revocationCaptureCalls += 1
            null
        }

        NativeResumeConfigPublisher.clear(context, request)

        assertFalse("the matching current snapshot is removed", storedFile.exists())
        assertClearedMetadata()
        assertEquals(1, revocationCaptureCalls)
    }

    @Test
    fun `replaying a clear request cannot remove a replacement snapshot`() {
        installReplacementSnapshot("first-profile")
        val request = NativeResumeConfigPublisher.prepareClearRequest()
        var revocationCaptureCalls = 0
        NativeResumeConfigPublisher.captureProtectedSnapshotRevocation = {
            revocationCaptureCalls += 1
            null
        }

        NativeResumeConfigPublisher.clear(context, request)
        assertFalse(storedFile.exists())

        val replacement = installReplacementSnapshot("second-profile")
        NativeResumeConfigPublisher.clear(context, request)

        assertArrayEquals(replacement, storedFile.readBytes())
        assertMetadata("second-profile")
        assertEquals("the request is captured once and cannot be replayed against a later snapshot", 1, revocationCaptureCalls)
    }

    private fun installReplacementSnapshot(profileName: String): ByteArray {
        val body = byteArrayOf(0x11, 0x22, 0x33, 0x44)
        storedFile.parentFile?.mkdirs()
        storedFile.writeBytes(body)
        val committed = preferences().edit()
            .putString(ACTIVE_CONFIG_PATH, storedFile.absolutePath)
            .putString(ACTIVE_PROFILE_NAME, profileName)
            .putBoolean(ACTIVE_CONFIG_USES_TURNCOAT, false)
            .putString(ACTIVE_CONFIG_FINGERPRINT, "synthetic-$profileName")
            .commit()
        assertTrue("synthetic replacement metadata must commit", committed)
        return body
    }

    private fun assertMetadata(profileName: String) {
        val preferences = preferences()
        assertEquals(storedFile.absolutePath, preferences.getString(ACTIVE_CONFIG_PATH, null))
        assertEquals(profileName, preferences.getString(ACTIVE_PROFILE_NAME, null))
        assertFalse(preferences.getBoolean(ACTIVE_CONFIG_USES_TURNCOAT, true))
        assertEquals("synthetic-$profileName", preferences.getString(ACTIVE_CONFIG_FINGERPRINT, null))
    }

    private fun assertClearedMetadata() {
        val preferences = preferences()
        assertEquals("", preferences.getString(ACTIVE_CONFIG_PATH, null))
        assertEquals("", preferences.getString(ACTIVE_PROFILE_NAME, null))
        assertFalse(preferences.getBoolean(ACTIVE_CONFIG_USES_TURNCOAT, true))
        assertEquals("", preferences.getString(ACTIVE_CONFIG_FINGERPRINT, null))
    }

    private fun preferences() = context.getSharedPreferences(PREFERENCES_NAME, Context.MODE_PRIVATE)

    private companion object {
        const val PREFERENCES_NAME = "FlutterSharedPreferences"
        const val ACTIVE_CONFIG_PATH = "flutter.active_config_path"
        const val ACTIVE_PROFILE_NAME = "flutter.active_profile_name"
        const val ACTIVE_CONFIG_USES_TURNCOAT = "flutter.active_config_uses_turncoat"
        const val ACTIVE_CONFIG_FINGERPRINT = "flutter.active_config_fingerprint"
    }
}
