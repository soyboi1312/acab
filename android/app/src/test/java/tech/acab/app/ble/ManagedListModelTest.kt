package tech.acab.app.ble

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import tech.acab.app.model.Detection

/**
 * MODEL TEST for the mute and watch lists: every short sequence of edits, checked against what the
 * phone then shows and what the board is then sent.
 *
 * WHY A MODEL AND NOT MORE CASES. A star or a mute rule can cover rows other than the one that was
 * tapped (a MAC covers every row at its address, an id key every address its device uses), and an
 * entry on one list can sit on the same address as an entry on the other. Hand-picked cases kept
 * missing a combination: a body cam shown starred and muted at once, a starred drone the board's
 * ignore list dropped. So this runs the PRODUCTION edits ([listsAfterStar], [listsAfterMute],
 * [listsAfterUnmute], [listsAfterUnstar]) over a small world and asserts three invariants after
 * every step:
 *   I1  no row is both starred and muted on the phone;
 *   I2  no row the phone shows starred and unmuted is one the board would drop (its address or its
 *       id key on the `ignore` list the board is sent);
 *   I3  the lists the board is sent never exceed 256 entries, and their sizes are the counts the
 *       app compares with the board's `ign` and `wat`.
 *
 * THE ONE LIMIT, modelled rather than hidden. The lists are static and a device moves. The world
 * has a `move` step (the drone is heard from its other address) and no edit happens on a move, so
 * a move can put a starred drone on an address a MAC rule already mutes. No list edit can prevent
 * that; the star then wins on the phone ([activeProjectionIncludes]) while the board still drops
 * that address. So the assertions are: with no move in the sequence, I1 and I2 always hold; with
 * moves, an edit never ADDS a violation; and the residual itself is pinned by its own test.
 * TWIN: iOS ManagedListModelTests, the same world and the same two pinned numbers.
 */
class ManagedListModelTest {

    // ---- the world ----

    private val shared = "c2:10:20:30:40:50"   // several body cams share this address
    private val droneA = "60:60:1f:11:22:33"   // the drone's two addresses
    private val droneB = "4a:9c:00:7e:51:08"
    private val twoIds = "60:60:1f:aa:bb:cc"   // one aircraft that sends two ids

    private fun row(type: Int, mac: String, id: String?): Detection {
        val idField = id?.let { ""","id":"$it"""" } ?: ""
        val json = """{"t":$type,"s":0,"meth":7,"c":90,"mac":"$mac","rssi":-70,"n":1$idField}"""
        return Detection.fromWireJson(json, JSONObject(json))
    }

    /** Rows that never move: the shared address with no id (what the board sends for it with the
     *  detector off, or before a serial is heard), two cams on it, the drone's frames heard before
     *  its ID at each of its addresses, and one aircraft seen under two ids on one address. */
    private val fixedRows: List<Detection> = listOf(
        row(3, shared, null), row(3, shared, "X6039A7K2"), row(3, shared, "X6039A7K3"),
        row(4, droneA, null), row(4, droneB, null),
        row(4, twoIds, "1581F5FKD229C00T0001"), row(4, twoIds, "1581F5FKD229C00S0002"), row(4, twoIds, null),
    )
    /** The drone's id row: ONE stored row (rows key on the id), at whichever address it was last heard. */
    private val droneAtA = row(4, droneA, "1581F5FKD229C00A1234")
    private val droneAtB = row(4, droneB, "1581F5FKD229C00A1234")

    private data class World(val lists: ManagedLists = ManagedLists(), val droneMoved: Boolean = false)

    private fun World.rows(): List<Detection> = fixedRows + if (droneMoved) droneAtB else droneAtA
    /** What the store tells an edit: the id keys of the rows now at an address. */
    private fun World.keysAt(address: String): Set<String> =
        rows().filter { it.mac.lowercase() == address }.mapNotNullTo(HashSet()) { it.idKey }
    private fun World.signature(): String {
        val i = lists.ignored.map { "${it.mac}|${it.droneMac ?: ""}|${it.address ?: ""}|${if (it.expiresAt == null) "p" else "t"}" }.sorted()
        val w = lists.watched.map { "${it.mac}|${it.address ?: ""}" }.sorted()
        return "$droneMoved#" + i.joinToString(",") + "#" + w.joinToString(",")
    }

    private enum class Edit { STAR, UNSTAR, MUTE_PERMANENT, MUTE_TIMED, UNMUTE }
    private val now = 1_800_000_000_000L
    private val later = 1_800_003_600_000L
    private val cap = 256

    /** One edit on one row, through the production functions. A refused edit changes nothing. */
    private fun apply(edit: Edit, d: Detection, world: World): World {
        val keys = world.keysAt(d.mac.lowercase())
        val lists = when (edit) {
            Edit.STAR -> (listsAfterStar(world.lists, d, keys, cap) as? ListEdit.Applied)?.lists
            Edit.UNSTAR -> listsAfterUnstar(world.lists, d)
            Edit.MUTE_PERMANENT -> (listsAfterMute(world.lists, d, keys, cap) as? ListEdit.Applied)?.lists
            Edit.MUTE_TIMED -> (listsAfterMute(world.lists, d, keys, cap, expiresAt = later) as? ListEdit.Applied)?.lists
            Edit.UNMUTE -> listsAfterUnmute(world.lists, d)
        }
        return world.copy(lists = lists ?: world.lists)
    }

    // ---- the invariants ----

    private data class Violation(val row: String, val kind: String)

    private fun violations(world: World): Set<Violation> {
        val stars = watchEntries(world.lists.watched)
        val muted = activeMuteEntries(world.lists.ignored) { it.expiresAt == null || it.expiresAt > now }
        val boardIgnore = boardMuteEntries(world.lists.ignored).toSet()
        val out = HashSet<Violation>()
        for (d in world.rows()) {
            val starred = d.isListedIn(stars)
            val isMuted = d.isListedIn(muted)
            val name = d.id + "@" + d.mac.lowercase()
            if (starred && isMuted) out.add(Violation(name, "I1 starred and muted"))
            val boardDrops = d.mac.lowercase() in boardIgnore || (d.idKey != null && d.idKey in boardIgnore)
            if (starred && !isMuted && boardDrops) out.add(Violation(name, "I2 starred, and dropped by the board"))
        }
        return out
    }

    /** I3, and the two forms of each rule agreeing (the set the hot path reads, the entry the
     *  dossier reads, and the index the ingest gate reads). */
    private fun checkCounts(world: World, trail: String) {
        val ignoreSent = boardMuteEntries(world.lists.ignored)
        val watchSent = boardWatchEntries(world.lists.watched)
        assertTrue("ignore list sent, after $trail", ignoreSent.size <= 256)
        assertTrue("watch list sent, after $trail", watchSent.size <= 256)
        assertEquals("ign count, after $trail",
            world.lists.ignored.filter(::isBoardBackedMute).sumOf(::muteSlots), ignoreSent.size)
        assertEquals("wat count, after $trail", world.lists.watched.sumOf(::watchSlots), watchSent.size)
        val stars = watchEntries(world.lists.watched)
        val muted = activeMuteEntries(world.lists.ignored) { true }
        val index = buildManagedListIndexes(world.lists.ignored, emptyList())
        for (d in world.rows()) {
            assertEquals("star set and star entries disagree on ${d.id}, after $trail",
                world.lists.watched.any { it.covers(d) }, d.isListedIn(stars))
            assertEquals("mute set and the ingest index disagree on ${d.id}, after $trail",
                d.isListedIn(muted), managedIndexSaysMuted(index, d) { true })
        }
    }

    // ---- the exploration ----

    private class Reached(val world: World, val moved: Boolean, val trail: String)

    /** Every sequence of up to [depth] steps from [start]: the five edits on every current row, and
     *  the move. Worlds are merged when their lists, the drone's place and whether a move has
     *  happened on the way are the same, so each distinct world is expanded once per level.
     *  Returns how many distinct worlds and how many steps were checked. */
    private fun explore(start: World, depth: Int): Pair<Int, Int> {
        var level = mapOf(start.signature() + "#false" to Reached(start, false, "start"))
        val seen = hashSetOf(start.signature())
        var steps = 0
        repeat(depth) {
            val next = HashMap<String, Reached>()
            for (here in level.values) {
                val before = violations(here.world)
                // the move: no edit, so it may add a violation (see the class comment)
                val movedWorld = here.world.copy(droneMoved = !here.world.droneMoved)
                next[movedWorld.signature() + "#true"] = Reached(movedWorld, true, here.trail + " > move")
                seen.add(movedWorld.signature())
                steps++
                for (d in here.world.rows()) {
                    for (edit in Edit.values()) {
                        val after = apply(edit, d, here.world)
                        val trail = here.trail + " > $edit ${d.id}@${d.mac.lowercase()}"
                        steps++
                        val found = violations(after)
                        if (!here.moved) assertTrue("$found after $trail", found.isEmpty())
                        assertTrue("an edit added ${found - before} after $trail", before.containsAll(found))
                        checkCounts(after, trail)
                        seen.add(after.signature())
                        next[after.signature() + "#${here.moved}"] = Reached(after, here.moved, trail)
                    }
                }
            }
            level = next
        }
        return seen.size to steps
    }

    /** All sequences of up to three steps from empty lists. FAILS if the overlap rule
     *  ([entriesOverlap]) stops removing what a new entry overlaps, or loses a clause: reverting it
     *  to "the same entry" fails this within two steps. The two numbers are pinned so a change to
     *  the world or the edits is seen, and they are the iOS twin's numbers: the two apps explore
     *  one world. */
    @Test fun everySequenceOfThreeEdits_keepsThePhoneAndTheBoardInAgreement() {
        val (worlds, steps) = explore(World(), depth = 3)
        assertEquals("distinct worlds reached", 2_148, worlds)
        assertEquals("steps checked", 17_158, steps)
    }

    /** I3 where it can bite: both lists two entries short of the board's 256. */
    @Test fun nearlyFullLists_neverSendMoreThanTheBoardKeeps() {
        val world = World(ManagedLists(
            ignored = (0 until 254).map { IgnoredDevice("02:00:00:00:%02x:%02x".format(it / 256, it % 256), "") },
            watched = (0 until 254).map { WatchedDevice("02:00:00:01:%02x:%02x".format(it / 256, it % 256), "") },
        ))
        // Two steps are enough to pass the cap from two entries short of it.
        explore(world, depth = 2)
    }

    /** Two rules can claim one address: here two ids of one aircraft, each muted, each with that
     *  address as its drone address. The ingest gate must read ALL of them, in either order.
     *  FAILS on an index with one rule per address, where an expired rule hid the live one and the
     *  phone alerted for a row its own projection hid. iOS reads a union of sets and has no index. */
    @Test fun twoRulesOnOneAddress_anInactiveOneDoesNotHideTheActiveOne() {
        val beforeItsId = fixedRows[7]
        val expired = muteRuleSeed(fixedRows[5], null).copy(expiresAt = 1L)
        val live = muteRuleSeed(fixedRows[6], null)
        for (order in listOf(listOf(expired, live), listOf(live, expired))) {
            val index = buildManagedListIndexes(order, emptyList())
            assertTrue(managedIndexSaysMuted(index, beforeItsId) { it.expiresAt == null })
            assertEquals(
                beforeItsId.isListedIn(activeMuteEntries(order) { it.expiresAt == null }),
                managedIndexSaysMuted(index, beforeItsId) { it.expiresAt == null })
        }
    }

    /** THE RESIDUAL the class comment describes, pinned so it is a known limit and not a surprise:
     *  the id-less row at the drone's other address is muted permanently, the drone is starred
     *  where it is, and then the drone is heard from that other address. No edit happened on the
     *  move. The lists now cover the drone twice; the star wins on the phone, and the board still
     *  drops everything from the muted address. A later edit on the drone's row clears it. */
    @Test fun aDeviceThatMovesOntoAMutedAddress_isTheKnownLimit() {
        var world = World()
        world = apply(Edit.MUTE_PERMANENT, fixedRows[4], world)   // the id-less row at droneB
        world = apply(Edit.STAR, droneAtA, world)
        assertTrue("nothing overlaps while the drone is elsewhere", violations(world).isEmpty())
        world = world.copy(droneMoved = true)
        assertEquals(listOf("I1 starred and muted"), violations(world).map { it.kind })
        val stars = watchEntries(world.lists.watched)
        val muted = activeMuteEntries(world.lists.ignored) { true }
        assertTrue("the star wins on the phone", activeProjectionIncludes(droneAtB, stars, muted))
        assertTrue("the board still drops that address", droneB in boardMuteEntries(world.lists.ignored))
        // Any edit on the drone's row now sees both entries and leaves one.
        for (edit in Edit.values()) {
            assertTrue(violations(world).containsAll(violations(apply(edit, droneAtB, world))))
        }
        assertTrue(violations(apply(Edit.MUTE_PERMANENT, droneAtB, world)).isEmpty())
        assertTrue(violations(apply(Edit.UNMUTE, droneAtB, world)).isEmpty())
    }

    /** The same sequence when the phone HAS heard the drone at the new address before the mute:
     *  the store names the drone's id at that address, the overlap rule is given it, and the star
     *  goes. FAILS if the edits stop passing the keys heard at the address. */
    @Test fun mutingAnAddressTheStarredDroneHasMovedTo_removesTheStar() {
        var world = World()
        world = apply(Edit.STAR, droneAtA, world)
        world = world.copy(droneMoved = true)
        world = apply(Edit.MUTE_PERMANENT, fixedRows[4], world)   // the id-less row at droneB
        assertTrue(world.lists.watched.isEmpty())
        assertTrue(violations(world).isEmpty())
    }
}
