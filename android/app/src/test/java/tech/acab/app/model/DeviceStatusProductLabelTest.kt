package tech.acab.app.model

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * The Beacon tab and the checklist name a beacon board by product, never by board revision: a
 * rev-C slim board reports "A" like rev-A. FAILS IF a revision letter reaches the screen or a
 * non-beacon board loses its fw label. TWIN: iOS DeviceStatusProductLabelTests, same fixtures.
 */
class DeviceStatusProductLabelTest {

    private fun label(json: String) = DeviceStatus.fromJson(JSONObject(json)).productLabel

    @Test
    fun `beacon boards read as their product`() {
        assertEquals("beacon slim", label("""{"fw":"beacon board 2.2.5","rev":"A"}"""))
        assertEquals("beacon battery", label("""{"fw":"beacon board rev-B 2.2.5","rev":"B"}"""))
        assertEquals("beacon battery", label("""{"fw":"beacon board rev-B 2.0.9"}"""))
    }

    @Test
    fun `other boards keep their fw label`() {
        assertEquals("beacon board", label("""{"fw":"beacon board 1.7"}"""))
        assertEquals("ACAB-ouispy", label("""{"fw":"ACAB-ouispy 2.2.3"}"""))
    }
}
