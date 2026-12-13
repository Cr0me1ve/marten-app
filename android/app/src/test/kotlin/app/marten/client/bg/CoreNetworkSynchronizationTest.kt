package app.marten.client.bg

import android.os.Looper
import java.util.ArrayDeque
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import kotlin.coroutines.CoroutineContext
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotSame
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], manifest = Config.NONE)
class CoreNetworkSynchronizationTest {
    @Test
    fun `main-thread caller performs one synchronization on IO`() = runBlocking {
        val mainThread = Looper.getMainLooper().thread
        val callerThread = Thread.currentThread()
        assertSame(mainThread, callerThread)

        val owner = Any()
        var calls = 0
        var callbackThread: Thread? = null
        val result = synchronizeBoundCoreNetwork(
            owner = owner,
            isOwnerCurrent = { it === owner },
            isCurrent = { true },
            synchronize = { observedOwner ->
                assertSame(owner, observedOwner)
                calls++
                callbackThread = Thread.currentThread()
            },
        )

        assertTrue(result)
        assertEquals(1, calls)
        assertNotSame(mainThread, callbackThread)
    }

    @Test
    fun `owner replacement while worker is queued skips synchronization`() = runBlocking {
        val dispatcher = QueuedDispatcher()
        val originalOwner = Any()
        var currentOwner: Any = originalOwner
        var calls = 0

        val result = async(start = CoroutineStart.UNDISPATCHED) {
            synchronizeBoundCoreNetwork(
                owner = originalOwner,
                isOwnerCurrent = { it === currentOwner },
                isCurrent = { true },
                synchronize = { calls++ },
                workerDispatcher = dispatcher,
            )
        }

        assertEquals(1, dispatcher.pendingCount())
        currentOwner = Any()
        dispatcher.runAll()

        assertFalse(result.await())
        assertEquals(0, calls)
    }

    @Test
    fun `stop while worker is queued skips synchronization`() = runBlocking {
        val dispatcher = QueuedDispatcher()
        var serviceCurrent = true
        var calls = 0

        val result = async(start = CoroutineStart.UNDISPATCHED) {
            synchronizeBoundCoreNetwork(
                owner = "active-owner",
                isOwnerCurrent = { it == "active-owner" },
                isCurrent = { serviceCurrent },
                synchronize = { calls++ },
                workerDispatcher = dispatcher,
            )
        }

        assertEquals(1, dispatcher.pendingCount())
        serviceCurrent = false
        dispatcher.runAll()

        assertFalse(result.await())
        assertEquals(0, calls)
    }

    @Test
    fun `replacement during synchronization cannot report success`() = runBlocking {
        val owner = Any()
        var ownerCurrent = true
        var calls = 0

        val result = synchronizeBoundCoreNetwork(
            owner = owner,
            isOwnerCurrent = { ownerCurrent && it === owner },
            isCurrent = { true },
            synchronize = { calls++; ownerCurrent = false },
            workerDispatcher = Dispatchers.Unconfined,
        )

        assertFalse(result)
        assertEquals(1, calls)
    }

    @Test
    fun `cancellation before worker dispatch skips synchronization`() = runBlocking {
        val dispatcher = QueuedDispatcher()
        var calls = 0
        val result = async(start = CoroutineStart.UNDISPATCHED) {
            synchronizeBoundCoreNetwork(
                owner = "active-owner",
                isOwnerCurrent = { true },
                isCurrent = { true },
                synchronize = { calls++ },
                workerDispatcher = dispatcher,
            )
        }

        assertEquals(1, dispatcher.pendingCount())
        result.cancel()
        dispatcher.runAll()
        result.join()

        assertTrue(result.isCancelled)
        assertEquals(0, calls)
    }

    @Test
    fun `synchronization exception propagates unchanged`() = runBlocking {
        val expected = IllegalStateException("binder failure")
        val actual = try {
            synchronizeBoundCoreNetwork(
                owner = "active-owner",
                isOwnerCurrent = { true },
                isCurrent = { true },
                synchronize = { throw expected },
                workerDispatcher = Dispatchers.Unconfined,
            )
            null
        } catch (error: Throwable) {
            error
        }

        assertSame(expected, actual)
    }

    private class QueuedDispatcher : CoroutineDispatcher() {
        private val queued = ArrayDeque<Runnable>()

        override fun dispatch(context: CoroutineContext, block: Runnable) {
            synchronized(queued) { queued.addLast(block) }
        }

        fun pendingCount(): Int = synchronized(queued) { queued.size }

        fun runAll() {
            while (true) {
                val next = synchronized(queued) {
                    if (queued.isEmpty()) null else queued.removeFirst()
                } ?: return
                next.run()
            }
        }
    }
}
