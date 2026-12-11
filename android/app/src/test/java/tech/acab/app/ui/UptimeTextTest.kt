package tech.acab.app.ui

import org.junit.Assert.assertEquals
import org.junit.Test

/** The Beacon tab's Uptime tile counts days from 24 hours up. iOS twin: UptimeTextTests. */
class UptimeTextTest {
    @Test
    fun minutesThenHoursThenDays() {
        assertEquals("0m", uptimeText(0))
        assertEquals("59m", uptimeText(3599))
        assertEquals("1h 0m", uptimeText(3600))
        assertEquals("23h 59m", uptimeText(86399))
        assertEquals("1d 0h", uptimeText(86400))
        assertEquals("1d 3h", uptimeText(86400 + 3 * 3600 + 59 * 60))
        assertEquals("49d 17h", uptimeText(4294967))   // where the board's old 32-bit counter wrapped
        assertEquals("120d 0h", uptimeText(120 * 86400))
    }
}
