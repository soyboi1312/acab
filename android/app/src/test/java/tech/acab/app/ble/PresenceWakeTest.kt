package tech.acab.app.ble

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class PresenceWakeTest {
    private val board = "44:B1:76:B0:F4:B9"

    private fun wake(
        address: String = board.lowercase(),   // AssociationInfo's MacAddress prints lowercase
        remembered: String? = board,
        wanted: Boolean = true,
        demo: Boolean = false,
        state: ConnState = ConnState.DISCONNECTED,
        hasLink: Boolean = false,
    ) = presenceWakeResumes(address, remembered, wanted, demo, state, hasLink)

    @Test
    fun processWithNoSessionResumesTheRememberedBoard() = assertTrue(wake())

    @Test
    fun anotherBoardOrNoMemoryDoesNot() {
        assertFalse(wake(address = "11:22:33:44:55:66"))
        assertFalse(wake(remembered = null))
    }

    @Test
    fun liveModeTurnedOffOrSampleDataDoesNot() {
        assertFalse(wake(wanted = false))
        assertFalse(wake(demo = true))
    }

    @Test
    fun aLiveOrChasedSessionIsLeftAlone() {
        for (s in ConnState.values().filter { it != ConnState.DISCONNECTED }) assertFalse(s.name, wake(state = s))
        assertFalse(wake(hasLink = true))
    }
}
