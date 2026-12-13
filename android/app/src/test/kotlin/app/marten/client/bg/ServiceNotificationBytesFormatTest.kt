package app.marten.client.bg

import java.util.Locale
import org.junit.Assert.assertEquals
import org.junit.Test

class ServiceNotificationBytesFormatTest {
    @Test
    fun `formatter follows decimal SI thresholds without skipping a unit`() {
        val cases = listOf(
            FormatCase("zero", 0L, "0 B"),
            FormatCase("single digit bytes", 9L, "9 B"),
            FormatCase("two digit bytes", 10L, "10 B"),
            FormatCase("last byte value below first unit", 999L, "999 B"),
            FormatCase("kilo threshold", 1_000L, "1.0 kB"),
            FormatCase("mega threshold", 1_000_000L, "1.0 MB"),
            FormatCase("giga threshold", 1_000_000_000L, "1.0 GB"),
            FormatCase("tera threshold", 1_000_000_000_000L, "1.0 TB"),
            FormatCase("peta threshold", 1_000_000_000_000_000L, "1.0 PB"),
            FormatCase("exa threshold", 1_000_000_000_000_000_000L, "1.0 EB"),
        )
        cases.forEach { case ->
            assertEquals(case.name, case.expected, formatNotificationBytes(case.bytes))
        }
    }

    @Test
    fun `formatter rounds half up before choosing display precision`() {
        val cases = listOf(
            FormatCase("just below half kilobyte tenth", 1_049L, "1.0 kB"),
            FormatCase("half kilobyte tenth", 1_050L, "1.1 kB"),
            FormatCase("fractional unit near ten", 9_499L, "9.5 kB"),
            FormatCase("integer precision begins at ten", 9_999L, "10 kB"),
            FormatCase("rounds into ten and drops the decimal", 9_950L, "10 kB"),
            FormatCase("last kilobyte before mega rollover", 999_999L, "1000 kB"),
            FormatCase("mega rollover", 1_000_000L, "1.0 MB"),
        )
        cases.forEach { case ->
            assertEquals(case.name, case.expected, formatNotificationBytes(case.bytes))
        }
    }

    @Test
    fun `formatter clamps negative values and remains safe at Long maximum`() {
        assertEquals("0 B", formatNotificationBytes(-1L))
        assertEquals("0 B", formatNotificationBytes(Long.MIN_VALUE))
        assertEquals("9.2 EB", formatNotificationBytes(Long.MAX_VALUE))
    }

    @Test
    fun `formatter output is independent of the process locale`() {
        val original = Locale.getDefault()
        try {
            Locale.setDefault(Locale.GERMANY)
            assertEquals("1.5 kB", formatNotificationBytes(1_500L))
        } finally {
            Locale.setDefault(original)
        }
    }

    private data class FormatCase(val name: String, val bytes: Long, val expected: String)
}
