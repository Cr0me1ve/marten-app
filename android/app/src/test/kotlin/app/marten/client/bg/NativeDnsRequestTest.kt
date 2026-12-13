package app.marten.client.bg

import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CancellationException
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test

class NativeDnsRequestTest {
    @Test
    fun `native cancellation releases request whose resolver never calls back`() {
        PendingDns().use { request ->
            request.awaitSubmission()
            request.cancel()
            assertTrue(request.outcome() is CancellationException)
            assertEquals("pending resolver must be cancelled exactly once", 1, request.cancellations.get())
        }
    }

    @Test
    fun `cancellation while waiting for physical network skips DNS submission`() {
        val registered = CountDownLatch(1)
        val networkWaitStarted = CountDownLatch(1)
        val cancelNative = AtomicReference<(() -> Unit)?>(null)
        val submitCount = AtomicInteger()
        val missingNetwork = CompletableDeferred<Unit>()
        val executor = Executors.newSingleThreadExecutor()
        try {
            val result = executor.submit<Throwable?> {
                try {
                    runNativeDnsRequest(
                        registerCancellation = { cancel ->
                            cancelNative.set(cancel)
                            registered.countDown()
                        },
                    ) {
                        // DefaultNetworkListener.get() waits on a pending response.await().
                        networkWaitStarted.countDown()
                        missingNetwork.await()
                        awaitNativeDnsAnswer<String>(
                            cancelRequest = {},
                            submit = { submitCount.incrementAndGet() },
                        )
                    }
                    null
                } catch (error: Throwable) {
                    error
                }
            }

            assertTrue("native cancellation hook was not registered", registered.await(1, TimeUnit.SECONDS))
            assertTrue("physical network wait did not start", networkWaitStarted.await(1, TimeUnit.SECONDS))
            cancelNative.get()!!.invoke()

            val error = result.get(1, TimeUnit.SECONDS)
            assertTrue("network wait should be cancelled, got $error", error is CancellationException)
            assertEquals("DNS must not be submitted after cancellation during network acquisition", 0, submitCount.get())
        } finally {
            executor.shutdownNow()
        }
    }

    @Test
    fun `request timeout cancels pending resolver and returns without callback`() {
        val cancelRequestCount = AtomicInteger()
        val submitCount = AtomicInteger()
        val started = System.nanoTime()

        val error = captureFailure {
            runNativeDnsRequest(
                registerCancellation = {},
                timeoutMs = 50,
            ) {
                awaitNativeDnsAnswer<String>(
                    cancelRequest = { cancelRequestCount.incrementAndGet() },
                    submit = { submitCount.incrementAndGet() },
                )
            }
        }

        assertTrue("expected timeout cancellation, got $error", error is CancellationException)
        assertEquals(1, submitCount.get())
        assertEquals("timeout must cancel the unresolved native request", 1, cancelRequestCount.get())
        assertTrue("timed out request took too long to release", elapsedMillisSince(started) < 1_000)
    }

    @Test
    fun `native cancellation before request starts skips submission`() {
        val submitCount = AtomicInteger()

        val error = captureFailure {
            runNativeDnsRequest(
                registerCancellation = { cancel -> cancel() },
            ) {
                awaitNativeDnsAnswer<String>(
                    cancelRequest = {},
                    submit = { submitCount.incrementAndGet() },
                )
            }
        }

        assertTrue("expected cancellation before operation start, got $error", error is CancellationException)
        assertEquals("DNS request should not be submitted after an already delivered cancellation", 0, submitCount.get())
    }

    @Test
    fun `late resolver callbacks and repeated cancellation cannot complete a retired request again`() {
        PendingDns().use { request ->
            request.awaitSubmission()
            repeat(2) { request.cancel() }
            val outcome = request.outcome()
            assertTrue(outcome is CancellationException)
            request.answer(Result.success("too late"))
            request.answer(Result.failure(IllegalStateException("late resolver error")))
            assertEquals(1, request.cancellations.get())
            assertTrue("the completed outcome is stable", request.outcome() === outcome)
        }
    }

    @Test
    fun `first callback wins when resolver calls back more than once`() {
        val answer = runNativeDnsRequest(registerCancellation = {}) {
            awaitNativeDnsAnswer<String>(
                cancelRequest = {},
                submit = { callback ->
                    callback(Result.success("first"))
                    callback(Result.success("duplicate"))
                },
            )
        }

        assertEquals("first", answer)
    }

    @Test
    fun `healthy resolver callback returns answer`() {
        val answer = runNativeDnsRequest(registerCancellation = {}) {
            awaitNativeDnsAnswer<String>(
                cancelRequest = {},
                submit = { callback -> callback(Result.success("192.0.2.42")) },
            )
        }

        assertEquals("192.0.2.42", answer)
    }

    @Test
    fun `synchronous submission failure cancels native request`() {
        val cancelRequestCount = AtomicInteger()
        val expected = IllegalStateException("resolver registration failed")

        val error = captureFailure {
            runNativeDnsRequest(registerCancellation = {}) {
                awaitNativeDnsAnswer<String>(
                    cancelRequest = { cancelRequestCount.incrementAndGet() },
                    submit = { throw expected },
                )
            }
        }

        assertTrue("submission failure should propagate, got $error", error is IllegalStateException)
        assertEquals(expected.message, error.message)
        assertEquals("failed submission must release its native request", 1, cancelRequestCount.get())
    }

    @Test
    fun `answer racing native cancellation completes once and stays bounded`() {
        val racers = Executors.newFixedThreadPool(2)
        try {
            repeat(20) { iteration ->
                PendingDns().use { request ->
                    request.awaitSubmission()
                    val start = CountDownLatch(1)
                    val cancelled = racers.submit { start.await(); request.cancel() }
                    val answered = racers.submit { start.await(); request.answer(Result.success("answer")) }
                    start.countDown()
                    cancelled.get(2, TimeUnit.SECONDS)
                    answered.get(2, TimeUnit.SECONDS)
                    val outcome = request.outcome()
                    assertTrue("iteration $iteration: unexpected outcome $outcome", outcome == "answer" || outcome is CancellationException)
                    assertTrue("iteration $iteration: duplicate cancellation", request.cancellations.get() in 0..1)
                    request.answer(Result.success("late duplicate"))
                    request.answer(Result.failure(IllegalStateException("late duplicate error")))
                    assertEquals(outcome, request.outcome())
                }
            }
        } finally {
            racers.shutdownNow()
            assertTrue(racers.awaitTermination(2, TimeUnit.SECONDS))
        }
    }

    @Test
    fun `first resolver failure is preserved when later success arrives`() {
        val expected = IllegalStateException("resolver failed")
        val actual = captureFailure {
            runNativeDnsRequest(registerCancellation = {}) {
                awaitNativeDnsAnswer<String>(cancelRequest = {}, submit = { callback ->
                    callback(Result.failure(expected))
                    callback(Result.success("late success"))
                })
            }
        }
        assertEquals("later success must not replace the resolver failure", expected.javaClass, actual.javaClass)
        assertEquals(expected.message, actual.message)
    }

    private class PendingDns : AutoCloseable {
        val cancellations = AtomicInteger()
        private val submitted = CountDownLatch(1)
        private val cancellation = AtomicReference<(() -> Unit)?>(null)
        private val callback = AtomicReference<((Result<String>) -> Unit)?>(null)
        private val worker = Executors.newSingleThreadExecutor()
        private val result = worker.submit<Any?> {
            try {
                runNativeDnsRequest(registerCancellation = cancellation::set) {
                    awaitNativeDnsAnswer<String>(
                        cancelRequest = { cancellations.incrementAndGet() },
                        submit = { callback.set(it); submitted.countDown() },
                    )
                }
            } catch (error: Throwable) {
                error
            }
        }

        fun awaitSubmission() {
            assertTrue("DNS request was not submitted", submitted.await(2, TimeUnit.SECONDS))
            assertNotNull("native cancellation hook was not registered", cancellation.get())
        }

        fun cancel() = checkNotNull(cancellation.get()).invoke()
        fun answer(value: Result<String>) = checkNotNull(callback.get()).invoke(value)
        fun outcome(): Any? = result.get(2, TimeUnit.SECONDS)

        override fun close() {
            cancellation.get()?.invoke()
            worker.shutdownNow()
            assertTrue("native DNS worker did not terminate", worker.awaitTermination(2, TimeUnit.SECONDS))
        }
    }

    private fun captureFailure(block: () -> Unit): Throwable {
        try {
            block()
        } catch (error: Throwable) {
            return error
        }
        throw AssertionError("expected the native DNS request to fail")
    }

    private fun elapsedMillisSince(startedNanos: Long): Long =
        TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - startedNanos)
}
