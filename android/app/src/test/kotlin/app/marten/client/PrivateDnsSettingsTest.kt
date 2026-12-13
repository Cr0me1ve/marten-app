package app.marten.client

import org.junit.Assert.assertEquals
import org.junit.Test

class PrivateDnsSettingsTest {
    @Test
    fun `legacy Android versions do not read Private DNS settings`() {
        var reads = 0

        val result = PrivateDnsSettings.readMode(27) {
            reads++
            "hostname"
        }

        assertEquals("unsupported", result)
        assertEquals(0, reads)
    }

    @Test
    fun `recognized configured modes are mapped without reading other settings`() {
        val cases = mapOf(
            "hostname" to "hostname",
            "opportunistic" to "automatic",
            "off" to "off",
        )

        cases.forEach { (configured, expected) ->
            val keys = mutableListOf<String>()
            val result = PrivateDnsSettings.readMode(28) { key ->
                keys += key
                configured
            }

            assertEquals(expected, result)
            assertEquals(listOf("private_dns_mode"), keys)
        }
    }

    @Test
    fun `missing or blank configured mode falls back to the default mode`() {
        listOf(null, "", " \t ").forEach { configured ->
            val keys = mutableListOf<String>()
            val result = PrivateDnsSettings.readMode(35) { key ->
                keys += key
                if (key == "private_dns_mode") configured else "opportunistic"
            }

            assertEquals("automatic", result)
            assertEquals(listOf("private_dns_mode", "private_dns_default_mode"), keys)
        }
    }

    @Test
    fun `unknown configured or absent default mode stays unknown`() {
        val keys = mutableListOf<String>()
        val result = PrivateDnsSettings.readMode(35) { key ->
            keys += key
            if (key == "private_dns_mode") "unexpected" else null
        }

        assertEquals("unknown", result)
        assertEquals(listOf("private_dns_mode"), keys)

        val defaultKeys = mutableListOf<String>()
        val defaultResult = PrivateDnsSettings.readMode(35) { key ->
            defaultKeys += key
            null
        }

        assertEquals("unknown", defaultResult)
        assertEquals(listOf("private_dns_mode", "private_dns_default_mode"), defaultKeys)
    }

    @Test
    fun `settings access errors return unknown`() {
        val keys = mutableListOf<String>()
        val result = PrivateDnsSettings.readMode(35) { key ->
            keys += key
            throw SecurityException("settings unavailable")
        }

        assertEquals("unknown", result)
        assertEquals(listOf("private_dns_mode"), keys)
    }
}
