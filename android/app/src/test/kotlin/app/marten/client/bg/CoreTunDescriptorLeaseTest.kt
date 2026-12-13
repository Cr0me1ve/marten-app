package app.marten.client.bg

import android.os.ParcelFileDescriptor
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = NoopApplication::class, manifest = Config.NONE)
class CoreTunDescriptorLeaseTest {
    @Test
    fun `replacement closes previous descriptor and close retires current descriptor`() {
        val lease = CoreTunDescriptorLease()
        val first = newPipeDescriptor()
        val second = newPipeDescriptor()
        val firstFd = first.fd
        val secondFd = second.fd

        try {
            assertEquals(firstFd, lease.replace(first))
            assertTrue("the current descriptor remains open", first.fileDescriptor.valid())

            assertEquals(secondFd, lease.replace(second))
            assertFalse("replacement closes the prior platform loan", first.fileDescriptor.valid())
            assertTrue("replacement retains the new platform loan", second.fileDescriptor.valid())

            lease.close()
            assertFalse("explicit close releases the current platform loan", second.fileDescriptor.valid())
            lease.close()
        } finally {
            runCatching { lease.close() }
            runCatching { first.close() }
            runCatching { second.close() }
        }
    }

    private fun newPipeDescriptor(): ParcelFileDescriptor {
        val pipe = ParcelFileDescriptor.createPipe()
        pipe[0].close()
        return pipe[1]
    }
}
