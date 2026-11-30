package tech.acab.app.ble

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import tech.acab.app.model.Detection
import tech.acab.app.model.detectionIdKey

/**
 * Mute and watch identity for rows that carry an id ([Detection.listKey], [Detection.isListedIn]).
 *
 * The lists used to store and test the row's MAC while a Remote ID drone and a serial-keyed body
 * cam are identified by the id they broadcast: a muted drone heard under another address alerted
 * again, and muting or starring one body cam on a shared address covered every cam on it.
 * TWIN: the same cases in iOS MuteAndNearbyPolicyTests.
 */
class MuteIdentityTest {
    private fun wireRow(type: Int, mac: String, id: String?): Detection {
        val idField = id?.let { ""","id":"$it"""" } ?: ""
        val json = """{"t":$type,"s":0,"meth":7,"c":90,"mac":"$mac","rssi":-70,"n":1$idField}"""
        return Detection.fromWireJson(json, JSONObject(json))
    }

    /** The board mutes on these bytes, so they are a cross-platform contract: the same two vectors
     *  are pinned by the firmware host suite test_dedup_key.cpp and by iOS
     *  MuteAndNearbyPolicyTests. FAILS if the hash, its byte order, the first-byte octet or the tag
     *  byte moves. */
    @Test fun idKey_matchesTheBoardsDedupKey() {
        assertEquals("8d:ef:e2:65:31:dd", detectionIdKey("1581F5FKD229C00A1234"))
        assertEquals("14:0a:ba:5b:58:dd", detectionIdKey("X6039A7K2"))
        assertTrue("the board's parser takes it", isBoardPushableMac(detectionIdKey("X6039A7K2")))
        // Only the rows the board keys on an id get one: a drone and a body cam that sent an id.
        assertEquals("8d:ef:e2:65:31:dd", wireRow(4, "60:60:1f:11:22:33", "1581F5FKD229C00A1234").listKey)
        assertEquals("14:0a:ba:5b:58:dd", wireRow(3, "c2:10:20:30:40:50", "X6039A7K2").listKey)
        assertEquals("c2:10:20:30:40:50", wireRow(3, "C2:10:20:30:40:50", null).listKey)
        assertEquals("c2:10:20:30:40:50", wireRow(3, "c2:10:20:30:40:50", "").listKey)
        assertEquals("an id on any other type is not an identity",
            "c2:10:20:30:40:50", wireRow(5, "c2:10:20:30:40:50", "X6039A7K2").listKey)
    }

    /** F08: several body cams share one fixed address. Muting or starring one must not cover the
     *  others. FAILS on the old rule (entry = the row's MAC), where every line about `other` flips. */
    @Test fun mutingOneCamOnASharedAddress_leavesTheOthers() {
        val cam = wireRow(3, "c2:10:20:30:40:50", "X6039A7K2")
        val other = wireRow(3, "c2:10:20:30:40:50", "X6039A7K3")
        val muted = setOf(cam.listKey)   // what ignoreDevice stores for a new rule
        assertFalse(activeProjectionIncludes(cam, watched = emptySet(), activeIgnored = muted))
        assertTrue(activeProjectionIncludes(other, watched = emptySet(), activeIgnored = muted))
        assertTrue(cam.isListedIn(muted))
        assertFalse("the star is per cam for the same reason", other.isListedIn(muted))
        assertTrue("a current star still outranks a current mute",
            activeProjectionIncludes(cam, watched = setOf(cam.listKey), activeIgnored = muted))
        // The ingest gate is the same rule over the rule index.
        val index = buildManagedListIndexes(listOf(IgnoredDevice(cam.listKey, "this cam")), emptyList())
        assertTrue(managedIndexSaysMuted(index, cam) { true })
        assertFalse(managedIndexSaysMuted(index, other) { true })
    }

    /** F02: a drone keeps its id across an address change, and so does its mute.
     *  FAILS on the old rule: the second sighting reads unmuted. */
    @Test fun aMutedDrone_staysMutedUnderAnotherAddress() {
        val first = wireRow(4, "60:60:1f:11:22:33", "1581F5FKD229C00A1234")
        val later = wireRow(4, "4a:9c:00:7e:51:08", "1581F5FKD229C00A1234")
        val stranger = wireRow(4, "60:60:1f:11:22:33", "1581F5FKD229C00A9999")
        val muted = setOf(first.listKey)
        assertTrue(later.isListedIn(muted))
        assertFalse(activeProjectionIncludes(later, watched = emptySet(), activeIgnored = muted))
        assertFalse("another drone on the old address is not muted", stranger.isListedIn(muted))
        val index = buildManagedListIndexes(listOf(IgnoredDevice(first.listKey, "my drone")), emptyList())
        assertTrue(managedIndexSaysMuted(index, later) { true })
        assertFalse(managedIndexSaysMuted(index, stranger) { true })
    }

    /** A board on firmware up to 2.2.4 knows only addresses, so a muted drone is sent as two
     *  entries, its id key and the address it was muted on, and takes two of the board's 256. A
     *  body cam is sent as its key alone: its address may be shared with other cams (F08).
     *  FAILS if the drone's address stops being stored or pushed, if a cam's address is pushed,
     *  or if the cap counts rules instead of entries. TWIN: iOS MuteAndNearbyPolicyTests. */
    @Test fun aMutedDrone_alsoSendsItsAddressAndTakesTwoEntries() {
        val drone = wireRow(4, "60:60:1F:11:22:33", "1581F5FKD229C00A1234")
        val cam = wireRow(3, "c2:10:20:30:40:50", "X6039A7K2")
        val droneRule = muteRuleSeed(drone, null)
        val camRule = muteRuleSeed(cam, null)
        assertEquals("8d:ef:e2:65:31:dd", droneRule.mac)
        assertEquals("60:60:1f:11:22:33", droneRule.droneMac)
        assertNull(camRule.droneMac)
        assertEquals(
            listOf("8d:ef:e2:65:31:dd", "60:60:1f:11:22:33", "14:0a:ba:5b:58:dd"),
            boardMuteEntries(listOf(droneRule, camRule)))
        // A timed or place rule is enforced by the phone, so neither entry is sent.
        val timed = droneRule.copy(expiresAt = 2_000_000_000_000L)
        assertEquals(emptyList<String>(), boardMuteEntries(listOf(timed)))
        // A drone with no id is its address already, and so is one a MAC rule already covers.
        assertNull(muteRuleSeed(wireRow(4, "60:60:1f:11:22:33", null), null).droneMac)
        val macRule = IgnoredDevice("60:60:1f:11:22:33", "old rule")
        val kept = muteRuleSeed(drone, macRule)
        assertEquals(macRule.mac, kept.mac)
        assertNull(kept.droneMac)
        assertEquals("old rule", kept.label)

        // 254 entries used: a drone (two) still fits, and then nothing does. 255 used: a cam
        // (one) fits and a drone does not.
        val filler = (0 until 254).map { IgnoredDevice("02:00:00:00:%02x:%02x".format(it / 256, it % 256), "") }
        assertTrue(muteListHasRoom(droneRule, null, filler, 256))
        assertFalse(muteListHasRoom(camRule, null, filler + droneRule, 256))
        assertTrue(muteListHasRoom(camRule, null, filler + camRule, 256))
        assertFalse(muteListHasRoom(droneRule, null, filler + camRule, 256))
        // Editing a rule in place at capacity is still allowed.
        assertTrue(muteListHasRoom(timed, droneRule, filler + droneRule, 256))
    }

    /** A list saved before this rule holds MACs only. Those entries keep muting by address, and
     *  the dossier finds that rule for a row with an id so Unmute and Change can reach it. */
    @Test fun aMacEntry_stillCoversEveryRowAtThatAddress() {
        val cam = wireRow(3, "c2:10:20:30:40:50", "X6039A7K2")
        val other = wireRow(3, "c2:10:20:30:40:50", "X6039A7K3")
        val old = IgnoredDevice("c2:10:20:30:40:50", "old rule")
        assertTrue(cam.isListedIn(setOf(old.mac)))
        assertTrue(other.isListedIn(setOf(old.mac)))
        assertEquals(old, muteRuleFor(cam, listOf(old)))
        assertTrue(managedIndexSaysMuted(buildManagedListIndexes(listOf(old), emptyList()), other) { true })
        // The row's own id rule wins over the address rule once both exist.
        val own = IgnoredDevice(cam.listKey, "this cam")
        assertEquals(own, muteRuleFor(cam, listOf(old, own)))
        assertEquals(old, muteRuleFor(other, listOf(old, own)))
        assertNull(muteRuleFor(other, listOf(own)))
        // An expired rule on the id does not hide a live rule on the address.
        val both = buildManagedListIndexes(listOf(old, own), emptyList())
        assertTrue(managedIndexSaysMuted(both, cam) { it == old })
    }
}
