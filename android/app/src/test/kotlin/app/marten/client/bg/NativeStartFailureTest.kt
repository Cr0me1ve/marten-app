package app.marten.client.bg

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class NativeStartFailureTest {
    @Test
    fun `known native startup failures map to stable privacy safe categories`() {
        val cases = listOf(
            CategoryCase("route preflight is case insensitive", "Selected ROUTE PREFLIGHT failed", "route_preflight"),
            CategoryCase("physical endpoint resolution", "PHYSICAL ENDPOINT RESOLUTION timed out", "endpoint_dns"),
            CategoryCase("local listener bind", "local listener bind failed", "local_listener"),
            CategoryCase("configuration identity", "configuration identity mismatch", "config_identity"),
            CategoryCase("unclassified failure", "native setup failed", "native_start"),
            CategoryCase("missing message", null, "native_start"),
        )

        cases.forEach { case ->
            val failure = case.message?.let { Exception(it) } ?: Exception()
            assertEquals(case.name, case.expectedCategory, nativeStartFailureCategory(failure))
        }
    }

    @Test
    fun `the most actionable matching category wins when errors contain multiple known phrases`() {
        val cases = listOf(
            "configuration identity failed after physical endpoint resolution during selected route preflight" to "route_preflight",
            "configuration identity failed after physical endpoint resolution" to "endpoint_dns",
            "configuration identity failed while local listener bind was attempted" to "local_listener",
        )

        cases.forEach { (message, expected) ->
            assertEquals(message, expected, nativeStartFailureCategory(Exception(message)))
        }
    }

    @Test
    fun `diagnostic categories never include exception text containing private values`() {
        val privateValues = listOf("secret.example", "private-token", "private-profile")
        val allowed = setOf("route_preflight", "endpoint_dns", "local_listener", "config_identity", "native_start")
        val failures = listOf(
            Exception("selected route preflight ${privateValues.joinToString(" ")}"),
            Exception("physical endpoint resolution ${privateValues.joinToString(" ")}"),
            Exception("local listener ${privateValues.joinToString(" ")}"),
            Exception("configuration identity ${privateValues.joinToString(" ")}"),
            Exception(privateValues.joinToString(" ")),
        )

        failures.forEach { failure ->
            val category = nativeStartFailureCategory(failure)
            assertTrue("category must be fixed and allowlisted", category in allowed)
            privateValues.forEach { privateValue ->
                assertFalse("category leaked $privateValue", category.contains(privateValue))
            }
            assertFalse("category must not echo the full exception message", category.contains(failure.message.orEmpty()))
        }
    }

    private data class CategoryCase(
        val name: String,
        val message: String?,
        val expectedCategory: String,
    )
}
