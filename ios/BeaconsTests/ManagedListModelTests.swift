import XCTest
@testable import Beacons

/// MODEL TEST for the mute and watch lists: every short sequence of edits, checked against what the
/// phone then shows and what the board is then sent.
///
/// WHY A MODEL AND NOT MORE CASES. A star or a mute rule can cover rows other than the one that was
/// tapped (a MAC covers every row at its address, an id key every address its device uses), and an
/// entry on one list can sit on the same address as an entry on the other. Hand-picked cases kept
/// missing a combination: a body cam shown starred and muted at once, a starred drone the board's
/// ignore list dropped. So this runs the PRODUCTION edits (listsAfterStar, listsAfterMute,
/// listsAfterUnmute, listsAfterUnstar) over a small world and asserts three invariants after
/// every step:
///   I1  no row is both starred and muted on the phone;
///   I2  no row the phone shows starred and unmuted is one the board would drop (its address or
///       its id key on the `ignore` list the board is sent);
///   I3  the lists the board is sent never exceed 256 entries, and their sizes are the counts the
///       app compares with the board's `ign` and `wat`.
///
/// THE ONE LIMIT, modelled rather than hidden. The lists are static and a device moves. The world
/// has a `move` step (the drone is heard from its other address) and no edit happens on a move, so
/// a move can put a starred drone on an address a MAC rule already mutes. No list edit can prevent
/// that; the star then wins on the phone (activeProjectionIncludes) while the board still drops
/// that address. So the assertions are: with no move in the sequence, I1 and I2 always hold; with
/// moves, an edit never ADDS a violation; and the residual itself is pinned by its own test.
/// TWIN: android ManagedListModelTest.
final class ManagedListModelTests: XCTestCase {

    // MARK: - The world

    private static let shared = "c2:10:20:30:40:50"   // several body cams share this address
    private static let droneA = "60:60:1f:11:22:33"   // the drone's two addresses
    private static let droneB = "4a:9c:00:7e:51:08"
    private static let twoIds = "60:60:1f:aa:bb:cc"   // one aircraft that sends two ids

    private static func row(_ type: Int, _ mac: String, _ id: String?) -> Detection {
        var json: [String: Any] = ["t": type, "s": 0, "meth": 7, "c": 90, "mac": mac, "rssi": -70, "n": 1]
        if let id { json["id"] = id }
        // swiftlint:disable:next force_try
        return try! Detection.decodeWireJSON(JSONSerialization.data(withJSONObject: json))
    }

    /// Rows that never move: the shared address with no id (what the board sends for it with the
    /// detector and desert mode off, or before a serial is heard), two cams on it, the drone's frames heard before
    /// its ID at each of its addresses, one aircraft seen under two ids on one address, and a
    /// second id heard at the drone's other address. That last row is what the moving drone lands
    /// beside: muting it sends that address to the board, with the starred drone now on it.
    private static let fixedRows: [Detection] = [
        row(3, shared, nil), row(3, shared, "X6039A7K2"), row(3, shared, "X6039A7K3"),
        row(4, droneA, nil), row(4, droneB, nil),
        row(4, twoIds, "1581F5FKD229C00T0001"), row(4, twoIds, "1581F5FKD229C00S0002"), row(4, twoIds, nil),
        row(4, droneB, "1581F5FKD229C00B9999"),
    ]
    /// The drone's id row: ONE stored row (rows key on the id), at whichever address it was last heard.
    private static let droneAtA = row(4, droneA, "1581F5FKD229C00A1234")
    private static let droneAtB = row(4, droneB, "1581F5FKD229C00A1234")

    private struct World: Equatable {
        var lists = ManagedLists()
        var droneMoved = false
        var rows: [Detection] { fixedRows + [droneMoved ? droneAtB : droneAtA] }
        /// What the store tells an edit: the id keys of the rows now at an address.
        func keys(at address: String) -> Set<String> {
            Set(rows.filter { $0.loweredMac == address }.compactMap(\.idKey))
        }
        var signature: String {
            let i = lists.ignored.map { "\($0.mac)|\($0.droneMac ?? "")|\($0.address ?? "")|\($0.expiresAt == nil ? "p" : "t")" }.sorted()
            let w = lists.watched.map { "\($0.mac)|\($0.address ?? "")" }.sorted()
            return "\(droneMoved)#" + i.joined(separator: ",") + "#" + w.joined(separator: ",")
        }
    }

    private enum Edit: CaseIterable { case star, unstar, mutePermanent, muteTimed, unmute }
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private static let later = Date(timeIntervalSince1970: 1_800_003_600)

    /// One edit on one row, through the production functions. A refused edit changes nothing.
    /// `storeKnowsKeys` false: the store has lost its rows, so the edit is given no keys and the
    /// overlap rule has only the entries to go on.
    private func apply(_ edit: Edit, to d: Detection, in world: World, storeKnowsKeys: Bool = true) -> World {
        var next = world
        let keys = storeKnowsKeys ? world.keys(at: d.loweredMac) : []
        switch edit {
        case .star:
            if case .applied(let lists) = listsAfterStar(world.lists, row: d, keysAtRowAddress: keys) { next.lists = lists }
        case .unstar:
            next.lists = listsAfterUnstar(world.lists, row: d)
        case .mutePermanent:
            if case .applied(let lists) = listsAfterMute(world.lists, row: d, keysAtRowAddress: keys) { next.lists = lists }
        case .muteTimed:
            if case .applied(let lists) = listsAfterMute(world.lists, row: d, expiresAt: Self.later, keysAtRowAddress: keys) {
                next.lists = lists
            }
        case .unmute:
            next.lists = listsAfterUnmute(world.lists, row: d)
        }
        return next
    }

    // MARK: - The invariants

    private struct Violation: Hashable { let row: String; let kind: String }

    private func violations(in world: World) -> Set<Violation> {
        let stars = watchEntries(world.lists.watched)
        let muted = muteEntrySets(world.lists.ignored, now: Self.now, here: nil).active
        let boardIgnore = Set(boardMuteEntries(world.lists.ignored))
        var out = Set<Violation>()
        for d in world.rows {
            let starred = d.isListed(in: stars)
            let isMuted = d.isListed(in: muted)
            if starred && isMuted { out.insert(Violation(row: d.id + "@" + d.loweredMac, kind: "I1 starred and muted")) }
            let boardDrops = boardIgnore.contains(d.loweredMac) || (d.idKey.map(boardIgnore.contains) ?? false)
            if starred && !isMuted && boardDrops {
                out.insert(Violation(row: d.id + "@" + d.loweredMac, kind: "I2 starred, and dropped by the board"))
            }
        }
        return out
    }

    /// I3, and the two forms of each rule agreeing (the set the hot path reads, the entry the
    /// dossier reads).
    private func checkCounts(_ world: World, _ trail: String) {
        let ignoreSent = boardMuteEntries(world.lists.ignored)
        let watchSent = boardWatchEntries(world.lists.watched)
        XCTAssertLessThanOrEqual(ignoreSent.count, 256, "ignore list sent, after \(trail)")
        XCTAssertLessThanOrEqual(watchSent.count, 256, "watch list sent, after \(trail)")
        XCTAssertEqual(ignoreSent.count,
                       world.lists.ignored.filter(isBoardBackedMute).reduce(0) { $0 + muteSlots($1) },
                       "ign count, after \(trail)")
        XCTAssertEqual(watchSent.count, world.lists.watched.reduce(0) { $0 + watchSlots($1) }, "wat count, after \(trail)")
        let stars = watchEntries(world.lists.watched)
        for d in world.rows {
            XCTAssertEqual(d.isListed(in: stars), world.lists.watched.contains { $0.covers(d) },
                           "star set and star entries disagree on \(d.id), after \(trail)")
        }
    }

    // MARK: - The exploration

    /// Every sequence of up to `depth` steps from `start`: the five edits on every current row, and
    /// (with `moves`) the move. Worlds are merged when their lists, the drone's place and whether a
    /// move has happened on the way are the same, so each distinct world is expanded once per level.
    /// Returns how many distinct worlds and how many steps were checked.
    @discardableResult
    private func explore(from start: World, depth: Int, moves: Bool = true, storeKnowsKeys: Bool = true,
                         file: StaticString = #filePath, line: UInt = #line) -> (worlds: Int, steps: Int) {
        var level: [String: (world: World, moved: Bool, trail: String)] = [start.signature + "#false": (start, false, "start")]
        var seen = Set([start.signature])
        var steps = 0
        for _ in 0..<depth {
            var next: [String: (world: World, moved: Bool, trail: String)] = [:]
            for (_, here) in level {
                let before = violations(in: here.world)
                // the move: no edit, so it may add a violation (see the type's comment)
                if moves {
                    var movedWorld = here.world
                    movedWorld.droneMoved.toggle()
                    next[movedWorld.signature + "#true"] = (movedWorld, true, here.trail + " > move")
                    seen.insert(movedWorld.signature)
                    steps += 1
                }
                for d in here.world.rows {
                    for edit in Edit.allCases {
                        let after = apply(edit, to: d, in: here.world, storeKnowsKeys: storeKnowsKeys)
                        let trail = here.trail + " > \(edit) \(d.id)@\(d.loweredMac)"
                        steps += 1
                        let now = violations(in: after)
                        if !here.moved {
                            XCTAssertTrue(now.isEmpty, "\(now.map(\.kind).sorted()) on \(now.map(\.row).sorted()) after \(trail)",
                                          file: file, line: line)
                        }
                        XCTAssertTrue(now.isSubset(of: before),
                                      "an edit added \(now.subtracting(before).map { $0.kind + " on " + $0.row }.sorted()) after \(trail)",
                                      file: file, line: line)
                        checkCounts(after, trail)
                        seen.insert(after.signature)
                        next[after.signature + "#\(here.moved)"] = (after, here.moved, trail)
                    }
                }
            }
            level = next
        }
        return (seen.count, steps)
    }

    /// All sequences of up to three steps from empty lists, the store knowing every row. FAILS if
    /// the overlap rule (entriesOverlap) stops removing what a new entry overlaps (reverting it to
    /// "the same entry" fails this within two steps), or if an edit stops being given the id keys
    /// heard at an address it claims: without the keys for a drone rule's address, "star the drone,
    /// move, mute the other id at the new address" leaves the starred drone on the board's ignore
    /// list. It does NOT see one address clause being lost: here the store names every id at an
    /// address, so the keys catch what the lost clause would have. The run below, with no store,
    /// is what pins those clauses.
    func testEverySequenceOfThreeEditsKeepsThePhoneAndTheBoardInAgreement() {
        let result = explore(from: World(), depth: 3)
        // Pinned so a change to the world or the edits is seen: distinct worlds reached, steps checked.
        XCTAssertEqual(result.worlds, Self.expectedWorlds, "distinct worlds reached")
        XCTAssertEqual(result.steps, Self.expectedSteps, "steps checked")
    }
    /// The same two numbers as android ManagedListModelTest: the two apps explore one world.
    private static let expectedWorlds = 2_936
    private static let expectedSteps = 23_154

    /// The same edits with NO store to ask and no move: the rule has only the entries. FAILS if
    /// it loses the clause that reads where an id entry was made (a MAC star on an address and a
    /// cam muted by serial there), or either clause on an address entry. This is the fallback an
    /// edit runs on when the Log was cleared or the row was evicted.
    func testTheEntriesAloneKeepTheListsApartWhenNothingMoves() {
        let result = explore(from: World(), depth: 3, moves: false, storeKnowsKeys: false)
        XCTAssertEqual(result.worlds, Self.expectedWorldsNoStore, "distinct worlds reached")
        XCTAssertEqual(result.steps, Self.expectedStepsNoStore, "steps checked")
    }
    /// Also the android twin's numbers.
    private static let expectedWorldsNoStore = 2_476
    private static let expectedStepsNoStore = 20_900

    /// I3 where it can bite: both lists two entries short of the board's 256.
    func testNearlyFullListsNeverSendMoreThanTheBoardKeeps() {
        var world = World()
        world.lists.ignored = (0..<254).map { IgnoredDevice(mac: String(format: "02:00:00:00:%02x:%02x", $0 / 256, $0 % 256), label: "") }
        world.lists.watched = (0..<254).map { WatchedDevice(mac: String(format: "02:00:00:01:%02x:%02x", $0 / 256, $0 % 256), label: "") }
        // Two steps are enough to pass the cap from two entries short of it.
        explore(from: world, depth: 2)
    }

    /// THE RESIDUAL the type's comment describes, pinned so it is a known limit and not a
    /// surprise: the id-less row at the drone's other address is muted permanently, the drone is
    /// starred where it is, and then the drone is heard from that other address. No edit happened
    /// on the move. The lists now cover the drone twice; the star wins on the phone, and the board
    /// still drops everything from the muted address. Any edit on the drone's row that changes the
    /// lists clears it; Watch changes nothing there, because the row is already starred.
    func testADeviceThatMovesOntoAMutedAddressIsTheKnownLimit() {
        var world = World()
        world = apply(.mutePermanent, to: Self.fixedRows[4], in: world)   // the id-less row at droneB
        world = apply(.star, to: Self.droneAtA, in: world)
        XCTAssertTrue(violations(in: world).isEmpty, "nothing overlaps while the drone is elsewhere")
        world.droneMoved = true
        XCTAssertEqual(violations(in: world).map(\.kind), ["I1 starred and muted"])
        let stars = watchEntries(world.lists.watched)
        let muted = muteEntrySets(world.lists.ignored, now: Self.now, here: nil).active
        XCTAssertTrue(activeProjectionIncludes(Self.droneAtB, watched: stars, activeIgnored: muted), "the star wins on the phone")
        XCTAssertTrue(boardMuteEntries(world.lists.ignored).contains(Self.droneB), "the board still drops that address")
        // Stop Watching, either mute and Unmute on the drone's row each see both entries and leave
        // one. Watch is a no-op on a row already starred, so it leaves the lists, and the
        // violation, as they were.
        for edit in Edit.allCases {
            let after = apply(edit, to: Self.droneAtB, in: world)
            if edit == .star {
                XCTAssertEqual(after, world, "Watch on a starred row changes nothing")
                XCTAssertEqual(violations(in: after), violations(in: world))
            } else {
                XCTAssertTrue(violations(in: after).isEmpty, "\(edit) clears it")
                XCTAssertNotEqual(after.lists, world.lists, "\(edit) changed the lists")
            }
        }
    }

    /// A drone rule sends its address to the board, which then drops EVERY row from it. So the
    /// rule must be given the ids now heard there: the starred drone has moved onto the address of
    /// the id being muted, and its star was made elsewhere, so no entry names this address.
    /// FAILS if a new drone rule's address stops fetching the keys heard at it: the star stays,
    /// and the phone shows the drone starred while the board's ignore list drops it.
    func testMutingAnIdAtAnAddressRemovesTheStarOfAnotherIdNowThere() {
        var world = World()
        world = apply(.star, to: Self.droneAtA, in: world)
        world.droneMoved = true
        world = apply(.mutePermanent, to: Self.fixedRows[8], in: world)   // the other id at droneB
        XCTAssertTrue(boardMuteEntries(world.lists.ignored).contains(Self.droneB), "the address is sent")
        XCTAssertTrue(world.lists.watched.isEmpty, "so the star on the drone now at it goes")
        XCTAssertTrue(violations(in: world).isEmpty)
    }

    /// The same sequence when the phone HAS heard the drone at the new address before the mute:
    /// the store names the drone's id at that address, the overlap rule is given it, and the star
    /// goes. FAILS if the edits stop passing the keys heard at the address.
    func testMutingAnAddressTheStarredDroneHasMovedToRemovesTheStar() {
        var world = World()
        world = apply(.star, to: Self.droneAtA, in: world)
        world.droneMoved = true
        world = apply(.mutePermanent, to: Self.fixedRows[4], in: world)   // the id-less row at droneB
        XCTAssertTrue(world.lists.watched.isEmpty)
        XCTAssertTrue(violations(in: world).isEmpty)
    }
}
