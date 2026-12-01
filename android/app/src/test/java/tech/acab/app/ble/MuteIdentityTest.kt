package tech.acab.app.ble

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import tech.acab.app.model.Detection
import tech.acab.app.model.DeviceNames
import tech.acab.app.model.customName
import tech.acab.app.model.ListEntries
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
    /** A list of plain entries (MACs or id keys), as a literal. */
    private fun entries(vararg own: String) = ListEntries(own.toSet())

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
        val muted = entries(cam.listKey)   // what ignoreDevice stores for a new rule
        assertFalse(activeProjectionIncludes(cam, watched = entries(), activeIgnored = muted))
        assertTrue(activeProjectionIncludes(other, watched = entries(), activeIgnored = muted))
        assertTrue(cam.isListedIn(muted))
        assertFalse("the star is per cam for the same reason", other.isListedIn(muted))
        assertTrue("a current star still outranks a current mute",
            activeProjectionIncludes(cam, watched = entries(cam.listKey), activeIgnored = muted))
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
        val muted = entries(first.listKey)
        assertTrue(later.isListedIn(muted))
        assertFalse(activeProjectionIncludes(later, watched = entries(), activeIgnored = muted))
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

    /** A drone's frames that arrive before its ID are a row keyed on the address (4:mac, no id).
     *  The drone's rule must cover that row too, in the app as on the board: a timed or place mute
     *  is enforced by the phone alone, and with the address only on the board's list the phone
     *  filed that row and alerted for a drone the user had muted.
     *  FAILS if droneMac stops being an entry the app reads (the index, activeMuteEntries, covers).
     *  TWIN: iOS MuteAndNearbyPolicyTests. */
    @Test fun aDronesAddress_isAnEntryOfItsRule() {
        val drone = wireRow(4, "60:60:1f:11:22:33", "1581F5FKD229C00A1234")
        val beforeItsId = wireRow(4, "60:60:1f:11:22:33", null)
        val elsewhere = wireRow(4, "4a:9c:00:7e:51:08", null)
        val timed = muteRuleSeed(drone, null).copy(expiresAt = 5_000L)

        val during = activeMuteEntries(listOf(timed)) { it.expiresAt!! > 1_000L }
        assertEquals(ListEntries(setOf("8d:ef:e2:65:31:dd"), setOf("60:60:1f:11:22:33")), during)
        assertFalse(activeProjectionIncludes(beforeItsId, watched = entries(), activeIgnored = during))
        assertFalse(activeProjectionIncludes(drone, watched = entries(), activeIgnored = during))
        assertTrue(activeProjectionIncludes(elsewhere, watched = entries(), activeIgnored = during))
        assertTrue(activeMuteEntries(listOf(timed)) { it.expiresAt!! > 9_000L }.isEmpty())
        // The ingest gate reads the index, which finds the rule under either entry.
        val index = buildManagedListIndexes(listOf(timed), emptyList())
        assertTrue(managedIndexSaysMuted(index, beforeItsId) { true })
        assertTrue(managedIndexSaysMuted(index, drone) { true })
        assertFalse(managedIndexSaysMuted(index, elsewhere) { true })

        // The dossier of the address row finds the drone's rule, and editing through it keeps both entries.
        assertTrue(timed.covers(beforeItsId))
        assertFalse(timed.covers(elsewhere))
        assertEquals(timed, muteRuleFor(beforeItsId, listOf(timed)))
        val edited = muteRuleSeed(beforeItsId, timed)
        assertEquals("8d:ef:e2:65:31:dd", edited.mac)
        assertEquals("60:60:1f:11:22:33", edited.droneMac)

        // Starring a row removes every rule that covers it, whole (watchDevice): so starring the
        // address row un-mutes the drone, and the board is no longer told to drop that address.
        // A cam's rule has no address entry and does not cover another cam, so that cam's star
        // leaves it alone.
        val cam = wireRow(3, "c2:10:20:30:40:50", "X6039A7K2")
        val other = wireRow(3, "c2:10:20:30:40:50", "X6039A7K3")
        val camRule = muteRuleSeed(cam, null)
        assertTrue(camRule.covers(cam))
        assertFalse(camRule.covers(other))
    }

    /** A star on a row that carries an id keeps its id key and also sends the row's address, so
     *  with that detector and desert mode off the board still reports the device, as t:8 by
     *  address. On the phone
     *  the address reaches only rows there with NO id: the board's t:8 row and the device's frames
     *  heard before its id. Never another id, or starring one body cam on a shared address would
     *  star every cam on it.
     *  FAILS if the address stops being stored or sent, if the cap or the board count goes back to
     *  counting stars, or if the address entry covers a row with another id.
     *  TWIN: iOS MuteAndNearbyPolicyTests. */
    @Test fun anIdStar_alsoSendsItsAddressAndCoversOnlyIdlessRowsThere() {
        val cam = wireRow(3, "C2:10:20:30:40:50", "X6039A7K2")
        val other = wireRow(3, "c2:10:20:30:40:50", "X6039A7K3")
        val boardRow = wireRow(8, "c2:10:20:30:40:50", null)   // detector and desert mode off: t:8 by address
        val elsewhere = wireRow(8, "c2:10:20:30:40:51", null)

        val star = watchSeed(cam)
        assertEquals("14:0a:ba:5b:58:dd", star.mac)
        assertEquals("c2:10:20:30:40:50", star.address)
        assertEquals(listOf("14:0a:ba:5b:58:dd", "c2:10:20:30:40:50"), boardWatchEntries(listOf(star)))
        assertNull("a row with no id is its address already", watchSeed(boardRow).address)
        assertEquals(listOf("c2:10:20:30:40:50"), boardWatchEntries(listOf(watchSeed(boardRow))))

        val entries = watchEntries(listOf(star))
        assertEquals(ListEntries(setOf("14:0a:ba:5b:58:dd"), setOf("c2:10:20:30:40:50")), entries)
        assertTrue(cam.isListedIn(entries))
        assertFalse("another cam on the shared address is not starred", other.isListedIn(entries))
        assertTrue("the board's t:8 row for that address is", boardRow.isListedIn(entries))
        assertFalse(elsewhere.isListedIn(entries))
        assertTrue(star.covers(cam)); assertTrue(star.covers(boardRow))
        assertFalse(star.covers(other)); assertFalse(star.covers(elsewhere))
        // The star's name has the same reach: the cam and the board's row, not the other cam.
        DeviceNames.rebuild(listOf(star.mac to "Gate cam"), emptyList(), listOf(star.address!! to "Gate cam"))
        try {
            assertEquals("Gate cam", cam.customName)
            assertEquals("Gate cam", boardRow.customName)
            assertNull(other.customName)
        } finally {
            DeviceNames.rebuild(emptyList(), emptyList())
        }

        // Two of the board's 256 entries per id star, and the count shown above the rows is in stars.
        val filler = (0 until 254).map { WatchedDevice("02:00:00:00:%02x:%02x".format(it / 256, it % 256), "") }
        assertTrue(watchListHasRoom(star, filler, 256))
        assertFalse(watchListHasRoom(star, filler + watchSeed(boardRow), 256))
        assertTrue(watchListHasRoom(watchSeed(elsewhere), filler + watchSeed(boardRow), 256))
        assertEquals(2, starsOnBoard(3, listOf(star, watchSeed(elsewhere))))
    }

    /** The same limit on a muted drone's address ([IgnoredDevice.droneMac]): it covers the drone's
     *  own frames heard before its id, not another id heard on that address.
     *  FAILS if droneMac goes back to covering every row at the address on the phone. */
    @Test fun aMutedDronesAddress_doesNotCoverAnotherId() {
        val drone = wireRow(4, "60:60:1f:11:22:33", "1581F5FKD229C00A1234")
        val anotherId = wireRow(4, "60:60:1f:11:22:33", "1581F5FKD229C00A9999")
        val beforeItsId = wireRow(4, "60:60:1f:11:22:33", null)
        val rule = muteRuleSeed(drone, null)
        val active = activeMuteEntries(listOf(rule)) { true }
        assertTrue(beforeItsId.isListedIn(active)); assertTrue(rule.covers(beforeItsId))
        assertFalse(anotherId.isListedIn(active)); assertFalse(rule.covers(anotherId))
        assertNull(muteRuleFor(anotherId, listOf(rule)))
        // The ingest gate reads the index, where the rule is also filed under the address.
        val index = buildManagedListIndexes(listOf(rule), emptyList())
        assertTrue(managedIndexSaysMuted(index, beforeItsId) { true })
        assertFalse(managedIndexSaysMuted(index, anotherId) { true })
    }

    /** A body cam's id rule records the address it was made at for the phone alone: the overlap
     *  rule and the managed list read it, the board is never sent it, and it covers no row.
     *  FAILS if that address starts being sent (the F08 failure: every cam on a shared address
     *  would be dropped), or stops being recorded. */
    @Test fun aBodyCamRule_keepsItsAddressOnThePhoneOnly() {
        val cam = wireRow(3, "C2:10:20:30:40:50", "X6039A7K2")
        val other = wireRow(3, "c2:10:20:30:40:50", "X6039A7K3")
        val idless = wireRow(3, "c2:10:20:30:40:50", null)
        val rule = muteRuleSeed(cam, null)
        assertEquals("c2:10:20:30:40:50", rule.address)
        assertNull(rule.droneMac)
        assertEquals(listOf("14:0a:ba:5b:58:dd"), boardMuteEntries(listOf(rule)))
        assertEquals(1, muteSlots(rule))
        assertFalse(rule.covers(other)); assertFalse(rule.covers(idless))
        assertEquals(EntryReach("14:0a:ba:5b:58:dd", null, "c2:10:20:30:40:50"), rule.reach)
        // A star on the address's own row overlaps it; a star on the other cam does not.
        assertTrue(entriesOverlap(watchSeed(idless).reach, rule.reach))
        assertFalse(entriesOverlap(watchSeed(other).reach, rule.reach))
        // Two clauses the model test cannot see lost, because an edit asks its tapped row too: the
        // same entry, and a MAC rule on the address an id star was made at.
        assertTrue(entriesOverlap(EntryReach("k", null, null), EntryReach("k", null, null)))
        assertTrue(entriesOverlap(watchSeed(cam).reach, muteRuleSeed(idless, null).reach))
        // A drone's rule keeps its address where the board is sent it, and needs no second field.
        assertNull(muteRuleSeed(wireRow(4, "60:60:1f:11:22:33", "1581F5FKD229C00A1234"), null).address)
    }

    /** The batch mute's result line carries the single mute's caveat when a body cam was muted by
     *  its serial. TWIN: iOS MuteAndNearbyPolicyTests, the same three strings byte for byte. */
    @Test fun batchMuteMessage_namesTheSerialBodyCamLimit() {
        assertEquals("1 device muted. Existing history was kept.", batchMuteMessage(1, 0, false))
        assertEquals(
            "3 devices muted. Existing history was kept. A beacon on firmware 2.2.4 or older can't mute a body cam by its serial number, so it keeps sounding for the body cams muted here until you update it.",
            batchMuteMessage(3, 0, true))
        assertEquals("2 muted; 1 couldn't be muted.", batchMuteMessage(2, 1, false))
    }

    /** The lists are kept exclusive, but a row starred by its id can still sit under a rule on its
     *  address. The star wins at the ingest gate as in the projections.
     *  FAILS if a mute on the address beats a star on the id in either. */
    @Test fun aStarOnTheId_outranksAMuteOnTheAddress() {
        val cam = wireRow(3, "c2:10:20:30:40:50", "X6039A7K2")
        val address = entries("c2:10:20:30:40:50")
        assertTrue(activeProjectionIncludes(cam, watched = entries(cam.listKey), activeIgnored = address))
        assertFalse(activeProjectionIncludes(cam, watched = entries(), activeIgnored = address))
        val rule = IgnoredDevice("c2:10:20:30:40:50", "address rule")
        val starred = buildManagedListIndexes(listOf(rule), listOf(WatchedDevice(cam.listKey, "cam")))
        assertFalse(managedIndexSaysMuted(starred, cam) { true })
        assertTrue(managedIndexSaysMuted(buildManagedListIndexes(listOf(rule), emptyList()), cam) { true })
    }

    /** The mute sheet's two caveats follow the entry the mute will write, not the row.
     *  FAILS if the rotating-address warning is decided on idKey alone (a MAC rule stored by an
     *  earlier build covers a row with an id, and Change keeps it), or if a body cam muted by its
     *  serial stops being told that firmware up to 2.2.4 keeps sounding for it.
     *  TWIN: iOS MuteAndNearbyPolicyTests. */
    @Test fun muteSheetCaveats_followTheEntryTheMuteWrites() {
        // c2: a locally administered address, which is what "rotating" is read from.
        val cam = wireRow(3, "c2:10:20:30:40:50", "X6039A7K2")
        val drone = wireRow(4, "c2:60:1f:11:22:33", "1581F5FKD229C00A1234")
        val plain = wireRow(7, "c2:10:20:30:40:51", null)
        assertTrue("precondition", cam.isRandomAddr)

        assertEquals(MuteEntryCaveats(addressRotates = false, boardNeedsUpdate = true),
            muteEntryCaveats(cam, null))
        assertEquals(MuteEntryCaveats(addressRotates = true, boardNeedsUpdate = false),
            muteEntryCaveats(cam, IgnoredDevice("c2:10:20:30:40:50", "old rule")))
        assertEquals("a drone's address is sent too",
            MuteEntryCaveats(addressRotates = false, boardNeedsUpdate = false), muteEntryCaveats(drone, null))
        assertEquals(MuteEntryCaveats(addressRotates = true, boardNeedsUpdate = false),
            muteEntryCaveats(plain, null))
    }

    /** Alerts are posted, withdrawn and rate-limited per alert key. Cams on one address get one
     *  each; a drone's address row and its id row share one, or the aircraft would alert twice.
     *  FAILS if the key goes back to the address for a serial body cam, or to the id for a drone.
     *  TWIN: iOS MuteAndNearbyPolicyTests. */
    @Test fun alertKey_isPerCamOnASharedAddressAndPerAddressForADrone() {
        val cam = wireRow(3, "C2:10:20:30:40:50", "X6039A7K2")
        val other = wireRow(3, "c2:10:20:30:40:50", "X6039A7K3")
        assertEquals("14:0a:ba:5b:58:dd", cam.alertKey)
        assertEquals("a7:0b:ba:5c:58:dd", other.alertKey)
        assertEquals("c2:10:20:30:40:50", wireRow(3, "C2:10:20:30:40:50", null).alertKey)
        val drone = wireRow(4, "60:60:1F:11:22:33", "1581F5FKD229C00A1234")
        assertEquals("60:60:1f:11:22:33", drone.alertKey)
        assertEquals(drone.alertKey, wireRow(4, "60:60:1f:11:22:33", null).alertKey)
    }

    /** A list saved before this rule holds MACs only. Those entries keep muting by address, and
     *  the dossier finds that rule for a row with an id so Unmute and Change can reach it. */
    @Test fun aMacEntry_stillCoversEveryRowAtThatAddress() {
        val cam = wireRow(3, "c2:10:20:30:40:50", "X6039A7K2")
        val other = wireRow(3, "c2:10:20:30:40:50", "X6039A7K3")
        val old = IgnoredDevice("c2:10:20:30:40:50", "old rule")
        assertTrue(cam.isListedIn(entries(old.mac)))
        assertTrue(other.isListedIn(entries(old.mac)))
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
