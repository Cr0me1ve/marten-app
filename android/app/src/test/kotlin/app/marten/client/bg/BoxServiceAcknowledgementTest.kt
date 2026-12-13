package app.marten.client.bg

import java.lang.reflect.Field
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], application = NoopApplication::class, manifest = Config.NONE)
class BoxServiceAcknowledgementTest {
    @Test
    fun `repeated verified-route acknowledgements remain false without an active service owner`() = runBlocking {
        withNoActiveBoxService { activeInstance ->
            repeat(3) { attempt ->
                assertFalse("attempt $attempt must fail closed without a service owner", BoxService.acknowledgeVerifiedRoute())
                assertNull("a rejected acknowledgement must not create an active owner", activeInstance.get(null))
            }
        }
    }

    @Test
    fun `concurrent no-owner acknowledgements cannot repopulate the active service instance`() = runBlocking {
        withNoActiveBoxService { activeInstance ->
            val callers = 8
            val ready = CountDownLatch(callers)
            val release = CompletableDeferred<Unit>()
            val acknowledgements = List(callers) {
                async(Dispatchers.Default, start = CoroutineStart.UNDISPATCHED) {
                    ready.countDown()
                    release.await()
                    BoxService.acknowledgeVerifiedRoute()
                }
            }

            try {
                assertTrue("every caller must reach the shared start barrier", ready.await(2, TimeUnit.SECONDS))
                assertNull("the owner must still be absent immediately before release", activeInstance.get(null))
                release.complete(Unit)

                val results = withTimeout(2_000L) { acknowledgements.awaitAll() }
                assertEquals("all concurrent callers must fail closed", List(callers) { false }, results)
                assertNull("concurrent rejected acknowledgements must not manufacture an owner", activeInstance.get(null))
            } finally {
                if (!release.isCompleted) release.complete(Unit)
                acknowledgements.forEach { it.cancel() }
                acknowledgements.forEach { it.cancelAndJoin() }
            }
        }
    }

    private suspend fun withNoActiveBoxService(block: suspend (Field) -> Unit) {
        val activeInstance = BoxService::class.java.getDeclaredField("activeInstance").apply {
            isAccessible = true
        }
        val previous = activeInstance.get(null)

        try {
            activeInstance.set(null, null)
            assertNull("fixture must begin with no BoxService owner", activeInstance.get(null))
            block(activeInstance)
        } finally {
            activeInstance.set(null, previous)
            assertSame("fixture must restore the exact previous service owner", previous, activeInstance.get(null))
        }
    }
}
