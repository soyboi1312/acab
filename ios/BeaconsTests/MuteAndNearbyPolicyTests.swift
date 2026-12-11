import XCTest
import CoreLocation
@testable import Beacons

final class MuteAndNearbyPolicyTests: XCTestCase {
    private let base = IgnoredDevice(mac: "aa:bb:cc:dd:ee:ff", label: "camera")

    func testOnlyUnscopedMutesAreBoardBacked() {
        XCTAssertTrue(isBoardBackedMute(base))
        XCTAssertFalse(isBoardBackedMute(IgnoredDevice(
            mac: base.mac, label: base.label, expiresAt: Date(timeIntervalSince1970: 100))))
        XCTAssertFalse(isBoardBackedMute(IgnoredDevice(
            mac: base.mac, label: base.label, latitude: 1, longitude: 2, radiusMeters: 50)))
        // A partially decoded/corrupt location rule must fail closed instead of becoming permanent.
        XCTAssertFalse(isBoardBackedMute(IgnoredDevice(
            mac: base.mac, label: base.label, latitude: 1)))
    }

    func testNearbyWindowMatchesStatusBoundary() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertTrue(lastSeenIsNearby(now, now: now))
        XCTAssertTrue(lastSeenIsNearby(now.addingTimeInterval(-activeNearbyInterval), now: now))
        XCTAssertFalse(lastSeenIsNearby(
            now.addingTimeInterval(-activeNearbyInterval - 0.001), now: now))
        XCTAssertFalse(lastSeenIsNearby(now.addingTimeInterval(0.001), now: now))
        XCTAssertFalse(lastSeenIsNearby(nil, now: now))
    }

    func testStatusStalenessTreatsAdjacentFutureTimestampAsFresh() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertFalse(lastSeenIsStale(now.addingTimeInterval(0.001), now: now))
        XCTAssertFalse(lastSeenIsStale(now.addingTimeInterval(-activeNearbyInterval), now: now))
        XCTAssertTrue(lastSeenIsStale(
            now.addingTimeInterval(-activeNearbyInterval - 0.001), now: now))
        XCTAssertTrue(lastSeenIsStale(nil, now: now))
    }

    /// The Log's Active cut: a binary search over newest-first stamps made non-increasing by
    /// newestFirstEnvelope. Fails if the boundary uses `>=` (fixture (a) gives 2) or if the
    /// envelope skips its running minimum (fixture (b) gives 5).
    /// TWIN: Android MuteAndNearbyPolicyTest.activeBoundaryIsABinarySearchOverNewestFirstStamps,
    /// same fixtures (it also rules out a wrapping Long.MIN_VALUE sentinel, which iOS cannot have).
    func testActiveBoundaryIsABinarySearchOverNewestFirstStamps() {
        let now = Date(timeIntervalSince1970: 1_758_700_000)
        // (a) the one-sided rule: a stamp exactly 45 s old is still active, 46 s is not.
        let a = newestFirstEnvelope([now, now.addingTimeInterval(-10),
                                     now.addingTimeInterval(-45), now.addingTimeInterval(-46)])
        XCTAssertEqual(activeBoundary(a, now: now), 3)
        // (b) a missing stamp: it and every row after it drop out of the Active prefix.
        let b = newestFirstEnvelope([now, nil, now.addingTimeInterval(-10),
                                     now.addingTimeInterval(-20), now.addingTimeInterval(-30)])
        XCTAssertEqual(b, [now, .distantPast, .distantPast, .distantPast, .distantPast])
        XCTAssertEqual(activeBoundary(b, now: now), 1)
        // The edges: nothing stale and everything stale.
        XCTAssertEqual(activeBoundary(newestFirstEnvelope([now, now]), now: now), 2)
        XCTAssertEqual(activeBoundary(newestFirstEnvelope([nil, now]), now: now), 0)
        XCTAssertEqual(activeBoundary([], now: now), 0)
    }

    func testSampleRowsDoNotAgeOutOfLiveActivity() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let old = now.addingTimeInterval(-activeNearbyInterval - 1)
        XCTAssertFalse(liveRowIsNearby(old, now: now, isDemoMode: false))
        XCTAssertTrue(liveRowIsNearby(old, now: now, isDemoMode: true))
    }

    func testHereMuteRequiresCurrentNotCachedLocation() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertTrue(locationFixIsCurrent(now, now: now))
        XCTAssertTrue(locationFixIsCurrent(
            now.addingTimeInterval(-currentLocationFixMaxAge), now: now))
        XCTAssertFalse(locationFixIsCurrent(
            now.addingTimeInterval(-currentLocationFixMaxAge - 0.001), now: now))
        XCTAssertFalse(locationFixIsCurrent(now.addingTimeInterval(0.001), now: now))
        XCTAssertFalse(locationFixIsCurrent(nil, now: now))
    }

    func testLiveWireObserverFallbackUsesTheSameFreshnessBoundary() {
        XCTAssertTrue(liveWireObserverFixIsCurrent(gpsAgeSec: nil),
                      "nil is the legacy or sub-second wire shape")
        XCTAssertTrue(liveWireObserverFixIsCurrent(gpsAgeSec: 0))
        XCTAssertTrue(liveWireObserverFixIsCurrent(gpsAgeSec: 120))
        XCTAssertFalse(liveWireObserverFixIsCurrent(gpsAgeSec: 121))
        XCTAssertFalse(liveWireObserverFixIsCurrent(gpsAgeSec: -1))
    }

    func testHereMuteRequiresAccuracyWithinItsFiftyMeterRadius() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertTrue(locationFixSupportsHere(now, horizontalAccuracy: 50, now: now))
        XCTAssertFalse(locationFixSupportsHere(now, horizontalAccuracy: 50.001, now: now))
        XCTAssertFalse(locationFixSupportsHere(now, horizontalAccuracy: -1, now: now))
        XCTAssertFalse(locationFixSupportsHere(now, horizontalAccuracy: .infinity, now: now))
        XCTAssertFalse(locationFixSupportsHere(
            now.addingTimeInterval(-currentLocationFixMaxAge - 1),
            horizontalAccuracy: 5, now: now))
    }

    /// Observer pins and the board uplink (freshCoord) take a fix only when it is current, valid
    /// and no wider than 250 m. Both sides of each edge, so moving the bar either way, dropping
    /// the negative (invalid) check or losing the age rule fails here. TWIN: android
    /// AppReviewDataTest observerFixNeedsAgeAndAccuracy.
    func testObserverFixRequiresAValidAccuracyWithin250Meters() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertEqual(observerFixMaxAccuracyMeters, 250)
        XCTAssertTrue(locationFixSupportsObserver(now, horizontalAccuracy: 0, now: now))
        XCTAssertTrue(locationFixSupportsObserver(now, horizontalAccuracy: 250, now: now))
        XCTAssertFalse(locationFixSupportsObserver(now, horizontalAccuracy: 250.001, now: now))
        XCTAssertFalse(locationFixSupportsObserver(now, horizontalAccuracy: -1, now: now),
                       "Core Location marks an invalid fix with a negative accuracy")
        XCTAssertFalse(locationFixSupportsObserver(now, horizontalAccuracy: .nan, now: now))
        // Coarser than a place mute may use, still fine for a pin: the two bars are different.
        XCTAssertTrue(locationFixSupportsObserver(now, horizontalAccuracy: 120, now: now))
        XCTAssertFalse(locationFixSupportsHere(now, horizontalAccuracy: 120, now: now))
        // The age rule is the existing current-fix rule, both sides.
        XCTAssertTrue(locationFixSupportsObserver(
            now.addingTimeInterval(-currentLocationFixMaxAge), horizontalAccuracy: 10, now: now))
        XCTAssertFalse(locationFixSupportsObserver(
            now.addingTimeInterval(-currentLocationFixMaxAge - 0.001), horizontalAccuracy: 10, now: now))
        XCTAssertFalse(locationFixSupportsObserver(nil, horizontalAccuracy: 10, now: now))
    }

    /// A place rule waiting for a usable fix still holds back the phone's alerts, as an active rule
    /// does; every other state lets them through. Before this, only `.active` reached the alert
    /// gate (activeIgnoredMacSet), so the `.currentLocationRequired` line below was false and a
    /// device muted at home buzzed again indoors. TWIN: android AppReviewDataTest
    /// placeRuleAlertGateCoversActiveAndFixRequired.
    func testPlaceRuleWaitingForAFixStillSuppressesAlerts() {
        XCTAssertTrue(placeRuleSuppressesAlerts(.active))
        XCTAssertTrue(placeRuleSuppressesAlerts(.currentLocationRequired))
        XCTAssertFalse(placeRuleSuppressesAlerts(.outsideRadius))
        XCTAssertFalse(placeRuleSuppressesAlerts(.expired))
        XCTAssertFalse(placeRuleSuppressesAlerts(.invalidPlace))
        // End to end through the one rule reader: a place rule with no qualifying fix is the
        // indoor case, and one evaluated outside its radius is not muted at all.
        let home = IgnoredDevice(mac: base.mac, label: base.label,
                                 latitude: 37.0, longitude: -122.0, radiusMeters: 50)
        let now = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertTrue(placeRuleSuppressesAlerts(evaluateMuteRule(home, now: now, here: nil)))
        XCTAssertFalse(placeRuleSuppressesAlerts(evaluateMuteRule(
            home, now: now, here: CLLocation(latitude: 37.01, longitude: -122.0))))
    }

    func testBoardListReconcilesFailedNonemptyWritesWithoutAuthorizingEmptyPhone() {
        XCTAssertEqual(boardListSyncAction(
            localCount: 2, boardCount: 1, clearPending: false), .pushList)
        XCTAssertEqual(boardListSyncAction(
            localCount: 2, boardCount: 2, clearPending: false), .none)
        XCTAssertEqual(boardListSyncAction(
            localCount: 2, boardCount: nil, clearPending: false), .pushList)
        XCTAssertEqual(boardListSyncAction(
            localCount: 0, boardCount: 3, clearPending: false), .none)
        XCTAssertEqual(boardListSyncAction(
            localCount: 0, boardCount: 3, clearPending: true), .pushClear)
        XCTAssertEqual(boardListSyncAction(
            localCount: 0, boardCount: 0, clearPending: true), .acknowledgeClear)
    }

    func testBoardOnlyMuteCountIsVisibleWithoutInventingIdentities() {
        XCTAssertEqual(unrepresentedBoardRuleCount(boardCount: 4, localBoardBackedCount: 0), 4)
        XCTAssertEqual(unrepresentedBoardRuleCount(boardCount: 4, localBoardBackedCount: 2), 2)
        XCTAssertEqual(unrepresentedBoardRuleCount(boardCount: 1, localBoardBackedCount: 2), 0)
    }

    func testHistoricalWatchedTypeDoesNotBypassCurrentMute() throws {
        let mac = "aa:bb:cc:dd:ee:ff"
        // t:8 is a row the board typed WATCHED at capture time; only the current list counts.
        let row = try wireRow(type: 8, mac: mac, id: nil)
        XCTAssertFalse(activeProjectionIncludes(row, watched: [], activeIgnored: [mac]))
        XCTAssertTrue(activeProjectionIncludes(row, watched: [mac], activeIgnored: [mac]))
        XCTAssertTrue(activeProjectionIncludes(row, watched: [], activeIgnored: []))
    }

    // MARK: - Mute and watch identity for rows that carry an id

    /// The Mac's row and pin menus mute and watch through these statics of the details page.
    /// FAILS if a refusal loses its sentence, or the rotating-address test stops telling a row
    /// watched by its id (no prompt) from one watched by a locally administered address.
    func testDetailsPageRulesAnswerForAMenu() throws {
        let texts = [MuteRefusal.unstorableAddress, .locationNeeded, .listFull]
            .map(DetectionDetailView.muteRefusalText)
        XCTAssertEqual(Set(texts).count, 3, "one sentence per refusal")
        XCTAssertTrue(texts[0].contains("can't be stored"))
        XCTAssertTrue(texts[1].contains("50 meters"))
        XCTAssertTrue(texts[2].contains("list is full"))
        XCTAssertTrue(DetectionDetailView.watchNeedsConfirm(try wireRow(type: 7, mac: "c2:10:20:30:40:51", id: nil)))
        XCTAssertFalse(DetectionDetailView.watchNeedsConfirm(try wireRow(type: 3, mac: "c2:10:20:30:40:50", id: "X6039A7K2")))
        XCTAssertFalse(DetectionDetailView.watchNeedsConfirm(try wireRow(type: 7, mac: "00:10:20:30:40:51", id: nil)))
    }

    private func wireRow(type: Int, mac: String, id: String?) throws -> Detection {
        var json: [String: Any] = ["t": type, "s": 0, "meth": 7, "c": 90, "mac": mac, "rssi": -70, "n": 1]
        if let id { json["id"] = id }
        return try Detection.decodeWireJSON(JSONSerialization.data(withJSONObject: json))
    }

    /// The board mutes on these bytes, so they are a cross-platform contract: the same two vectors
    /// are pinned by the firmware host suite test_dedup_key.cpp and by android MuteIdentityTest.
    /// FAILS if the hash, its byte order, the first-byte octet or the tag byte moves.
    func testIdKeyMatchesTheBoardsDedupKey() throws {
        XCTAssertEqual(detectionIdKey("1581F5FKD229C00A1234"), "8d:ef:e2:65:31:dd")
        XCTAssertEqual(detectionIdKey("X6039A7K2"), "14:0a:ba:5b:58:dd")
        XCTAssertTrue(isBoardPushableMac(detectionIdKey("X6039A7K2")), "the board's parser takes it")
        // Only the rows the board keys on an id get one: a drone and a body cam that sent an id.
        XCTAssertEqual(try wireRow(type: 4, mac: "60:60:1f:11:22:33", id: "1581F5FKD229C00A1234").listKey,
                       "8d:ef:e2:65:31:dd")
        XCTAssertEqual(try wireRow(type: 3, mac: "c2:10:20:30:40:50", id: "X6039A7K2").listKey,
                       "14:0a:ba:5b:58:dd")
        XCTAssertEqual(try wireRow(type: 3, mac: "C2:10:20:30:40:50", id: nil).listKey, "c2:10:20:30:40:50")
        XCTAssertEqual(try wireRow(type: 3, mac: "c2:10:20:30:40:50", id: "").listKey, "c2:10:20:30:40:50")
        XCTAssertEqual(try wireRow(type: 5, mac: "c2:10:20:30:40:50", id: "X6039A7K2").listKey,
                       "c2:10:20:30:40:50", "an id on any other type is not an identity")
    }

    /// F08: several body cams share one fixed address. Muting or starring one must not cover the
    /// others. FAILS on the old rule (entry = the row's MAC), where every line about `other` flips.
    /// TWIN: android MuteIdentityTest.
    func testMutingOneCamOnASharedAddressLeavesTheOthers() throws {
        let cam = try wireRow(type: 3, mac: "c2:10:20:30:40:50", id: "X6039A7K2")
        let other = try wireRow(type: 3, mac: "c2:10:20:30:40:50", id: "X6039A7K3")
        let muted: ListEntries = [cam.listKey]   // what ignoreDevice stores for a new rule
        XCTAssertFalse(activeProjectionIncludes(cam, watched: [], activeIgnored: muted))
        XCTAssertTrue(activeProjectionIncludes(other, watched: [], activeIgnored: muted))
        XCTAssertTrue(cam.isListed(in: muted))
        XCTAssertFalse(other.isListed(in: muted), "the star is per cam for the same reason")
        XCTAssertTrue(activeProjectionIncludes(cam, watched: [cam.listKey], activeIgnored: muted),
                      "a current star still outranks a current mute")
    }

    /// F02: a drone keeps its id across an address change, and so does its mute.
    /// FAILS on the old rule: the second sighting reads unmuted.
    func testAMutedDroneStaysMutedUnderAnotherAddress() throws {
        let first = try wireRow(type: 4, mac: "60:60:1f:11:22:33", id: "1581F5FKD229C00A1234")
        let later = try wireRow(type: 4, mac: "4a:9c:00:7e:51:08", id: "1581F5FKD229C00A1234")
        let stranger = try wireRow(type: 4, mac: "60:60:1f:11:22:33", id: "1581F5FKD229C00A9999")
        let muted: ListEntries = [first.listKey]
        XCTAssertTrue(later.isListed(in: muted))
        XCTAssertFalse(activeProjectionIncludes(later, watched: [], activeIgnored: muted))
        XCTAssertFalse(stranger.isListed(in: muted), "another drone on the old address is not muted")
    }

    /// A board on firmware up to 2.2.4 knows only addresses, so a muted drone is sent as two
    /// entries, its id key and the address it was muted on, and takes two of the board's 256. A
    /// body cam is sent as its key alone: its address may be shared with other cams (F08).
    /// FAILS if the drone's address stops being stored or pushed, if a cam's address is pushed,
    /// or if the cap counts rules instead of entries. TWIN: android MuteIdentityTest.
    func testAMutedDroneAlsoSendsItsAddressAndTakesTwoEntries() throws {
        let drone = try wireRow(type: 4, mac: "60:60:1F:11:22:33", id: "1581F5FKD229C00A1234")
        let cam = try wireRow(type: 3, mac: "c2:10:20:30:40:50", id: "X6039A7K2")
        let droneRule = muteRuleSeed(for: drone, replacing: nil)
        let camRule = muteRuleSeed(for: cam, replacing: nil)
        XCTAssertEqual(droneRule.mac, "8d:ef:e2:65:31:dd")
        XCTAssertEqual(droneRule.droneMac, "60:60:1f:11:22:33")
        XCTAssertNil(camRule.droneMac)
        XCTAssertEqual(boardMuteEntries([droneRule, camRule]),
                       ["8d:ef:e2:65:31:dd", "60:60:1f:11:22:33", "14:0a:ba:5b:58:dd"])
        // A timed or place rule is enforced by the phone, so neither entry is sent.
        var timed = droneRule
        timed.expiresAt = Date(timeIntervalSince1970: 2_000_000_000)
        XCTAssertEqual(boardMuteEntries([timed]), [])
        // A drone with no id is its address already, and so is one a MAC rule already covers.
        XCTAssertNil(muteRuleSeed(for: try wireRow(type: 4, mac: "60:60:1f:11:22:33", id: nil),
                                  replacing: nil).droneMac)
        let macRule = IgnoredDevice(mac: "60:60:1f:11:22:33", label: "old rule")
        let kept = muteRuleSeed(for: drone, replacing: macRule)
        XCTAssertEqual(kept.mac, macRule.mac)
        XCTAssertNil(kept.droneMac)
        XCTAssertEqual(kept.label, "old rule")

        // 254 entries used: a drone (two) still fits, and then nothing does. 255 used: a cam
        // (one) fits and a drone does not.
        let filler = (0..<254).map { IgnoredDevice(mac: String(format: "02:00:00:00:%02x:%02x", $0 / 256, $0 % 256), label: "") }
        XCTAssertTrue(muteListHasRoom(for: droneRule, replacing: nil, in: filler))
        XCTAssertFalse(muteListHasRoom(for: camRule, replacing: nil, in: filler + [droneRule]))
        XCTAssertTrue(muteListHasRoom(for: camRule, replacing: nil, in: filler + [camRule]))
        XCTAssertFalse(muteListHasRoom(for: droneRule, replacing: nil, in: filler + [camRule]))
        // Editing a rule in place at capacity is still allowed.
        XCTAssertTrue(muteListHasRoom(for: timed, replacing: droneRule, in: filler + [droneRule]))
        // The list an existing install stored has no droneMac key, and still loads.
        let stored = Data(#"[{"mac":"60:60:1f:11:22:33","label":"old rule"}]"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode([IgnoredDevice].self, from: stored), [macRule])
    }

    /// A drone's frames that arrive before its ID are a row keyed on the address (4:mac, no id).
    /// The drone's rule must cover that row too, in the app as on the board: a timed or place mute
    /// is enforced by the phone alone, and with the address only on the board's list the phone
    /// filed that row and alerted for a drone the user had muted.
    /// FAILS if droneMac stops being an entry the app reads (muteEntrySets, covers).
    /// TWIN: android MuteIdentityTest.
    func testADronesAddressIsAnEntryOfItsRule() throws {
        let drone = try wireRow(type: 4, mac: "60:60:1f:11:22:33", id: "1581F5FKD229C00A1234")
        let beforeItsId = try wireRow(type: 4, mac: "60:60:1f:11:22:33", id: nil)
        let elsewhere = try wireRow(type: 4, mac: "4a:9c:00:7e:51:08", id: nil)
        var timed = muteRuleSeed(for: drone, replacing: nil)
        timed.expiresAt = Date(timeIntervalSince1970: 5_000)

        let during = muteEntrySets([timed], now: Date(timeIntervalSince1970: 1_000), here: nil)
        XCTAssertEqual(during.active, ListEntries(own: ["8d:ef:e2:65:31:dd"], addresses: ["60:60:1f:11:22:33"]))
        XCTAssertEqual(during.alertsHeld, during.active)
        XCTAssertFalse(activeProjectionIncludes(beforeItsId, watched: [], activeIgnored: during.active))
        XCTAssertFalse(activeProjectionIncludes(drone, watched: [], activeIgnored: during.active))
        XCTAssertTrue(activeProjectionIncludes(elsewhere, watched: [], activeIgnored: during.active))
        XCTAssertTrue(muteEntrySets([timed], now: Date(timeIntervalSince1970: 9_000), here: nil).active.isEmpty)

        // The dossier of the address row finds the drone's rule, and editing through it keeps both entries.
        XCTAssertTrue(timed.covers(beforeItsId))
        XCTAssertFalse(timed.covers(elsewhere))
        XCTAssertEqual(muteRuleIndex(for: beforeItsId, in: [timed]), 0)
        let edited = muteRuleSeed(for: beforeItsId, replacing: timed)
        XCTAssertEqual(edited.mac, "8d:ef:e2:65:31:dd")
        XCTAssertEqual(edited.droneMac, "60:60:1f:11:22:33")

        // Starring a row removes every rule that covers it, whole (watchDevice): so starring the
        // address row un-mutes the drone, and the board is no longer told to drop that address.
        // A cam's rule has no address entry and does not cover another cam, so that cam's star
        // leaves it alone.
        let cam = try wireRow(type: 3, mac: "c2:10:20:30:40:50", id: "X6039A7K2")
        let other = try wireRow(type: 3, mac: "c2:10:20:30:40:50", id: "X6039A7K3")
        let camRule = muteRuleSeed(for: cam, replacing: nil)
        XCTAssertTrue(camRule.covers(cam))
        XCTAssertFalse(camRule.covers(other))
    }

    /// A star on a row that carries an id keeps its id key and also sends the row's address, so
    /// with that detector and desert mode off the board still reports the device, as `t:8` by
    /// address. On the
    /// phone the address reaches only rows there with NO id: the board's `t:8` row and the
    /// device's frames heard before its id. Never another id, or starring one body cam on a
    /// shared address would star every cam on it.
    /// FAILS if the address stops being stored or sent, if the cap or the board count goes back
    /// to counting stars, or if the address entry covers a row with another id.
    /// TWIN: android MuteIdentityTest.
    func testAnIdStarAlsoSendsItsAddressAndCoversOnlyIdlessRowsThere() throws {
        let cam = try wireRow(type: 3, mac: "C2:10:20:30:40:50", id: "X6039A7K2")
        let other = try wireRow(type: 3, mac: "c2:10:20:30:40:50", id: "X6039A7K3")
        let boardRow = try wireRow(type: 8, mac: "c2:10:20:30:40:50", id: nil)   // detector and desert mode off: t:8 by address
        let elsewhere = try wireRow(type: 8, mac: "c2:10:20:30:40:51", id: nil)

        let star = watchSeed(for: cam)
        XCTAssertEqual(star.mac, "14:0a:ba:5b:58:dd")
        XCTAssertEqual(star.address, "c2:10:20:30:40:50")
        XCTAssertEqual(boardWatchEntries([star]), ["14:0a:ba:5b:58:dd", "c2:10:20:30:40:50"])
        XCTAssertNil(watchSeed(for: boardRow).address, "a row with no id is its address already")
        XCTAssertEqual(boardWatchEntries([watchSeed(for: boardRow)]), ["c2:10:20:30:40:50"])

        let entries = watchEntries([star])
        XCTAssertEqual(entries, ListEntries(own: ["14:0a:ba:5b:58:dd"], addresses: ["c2:10:20:30:40:50"]))
        XCTAssertTrue(cam.isListed(in: entries))
        XCTAssertFalse(other.isListed(in: entries), "another cam on the shared address is not starred")
        XCTAssertTrue(boardRow.isListed(in: entries), "the board's t:8 row for that address is")
        XCTAssertFalse(elsewhere.isListed(in: entries))
        XCTAssertTrue(star.covers(cam)); XCTAssertTrue(star.covers(boardRow))
        XCTAssertFalse(star.covers(other)); XCTAssertFalse(star.covers(elsewhere))
        // The star's name has the same reach: the cam and the board's row, not the other cam.
        var named = star
        named.label = "Gate cam"
        DeviceNames.shared.rebuild(watched: [named], ignored: [])
        defer { DeviceNames.shared.rebuild(watched: [], ignored: []) }
        XCTAssertEqual(cam.customName, "Gate cam")
        XCTAssertEqual(boardRow.customName, "Gate cam")
        XCTAssertNil(other.customName)

        // Two of the board's 256 entries per id star, and the count shown above the rows is in stars.
        let filler = (0..<254).map { WatchedDevice(mac: String(format: "02:00:00:00:%02x:%02x", $0 / 256, $0 % 256), label: "") }
        XCTAssertTrue(watchListHasRoom(for: star, in: filler))
        XCTAssertFalse(watchListHasRoom(for: star, in: filler + [watchSeed(for: boardRow)]))
        XCTAssertTrue(watchListHasRoom(for: watchSeed(for: elsewhere), in: filler + [watchSeed(for: boardRow)]))
        XCTAssertEqual(starsOnBoard(entries: 3, stars: [star, watchSeed(for: elsewhere)]), 2)
        // The list an existing install stored has no address key, and still loads.
        let stored = Data(#"[{"mac":"c2:10:20:30:40:50","label":"old star"}]"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode([WatchedDevice].self, from: stored),
                       [WatchedDevice(mac: "c2:10:20:30:40:50", label: "old star")])
    }

    /// The same limit on a muted drone's address (IgnoredDevice.droneMac): it covers the drone's
    /// own frames heard before its id, not another id heard on that address.
    /// FAILS if droneMac goes back to covering every row at the address on the phone.
    func testAMutedDronesAddressDoesNotCoverAnotherId() throws {
        let drone = try wireRow(type: 4, mac: "60:60:1f:11:22:33", id: "1581F5FKD229C00A1234")
        let anotherId = try wireRow(type: 4, mac: "60:60:1f:11:22:33", id: "1581F5FKD229C00A9999")
        let beforeItsId = try wireRow(type: 4, mac: "60:60:1f:11:22:33", id: nil)
        let rule = muteRuleSeed(for: drone, replacing: nil)
        let active = muteEntrySets([rule], now: Date(timeIntervalSince1970: 1_000), here: nil).active
        XCTAssertTrue(beforeItsId.isListed(in: active)); XCTAssertTrue(rule.covers(beforeItsId))
        XCTAssertFalse(anotherId.isListed(in: active)); XCTAssertFalse(rule.covers(anotherId))
        XCTAssertNil(muteRuleIndex(for: anotherId, in: [rule]))
    }

    /// A body cam's id rule records the address it was made at for the phone alone: the overlap
    /// rule and the managed list read it, the board is never sent it, and it covers no row.
    /// FAILS if that address starts being sent (the F08 failure: every cam on a shared address
    /// would be dropped), or stops being recorded.
    func testABodyCamRuleKeepsItsAddressOnThePhoneOnly() throws {
        let cam = try wireRow(type: 3, mac: "C2:10:20:30:40:50", id: "X6039A7K2")
        let other = try wireRow(type: 3, mac: "c2:10:20:30:40:50", id: "X6039A7K3")
        let idless = try wireRow(type: 3, mac: "c2:10:20:30:40:50", id: nil)
        let rule = muteRuleSeed(for: cam, replacing: nil)
        XCTAssertEqual(rule.address, "c2:10:20:30:40:50")
        XCTAssertNil(rule.droneMac)
        XCTAssertEqual(boardMuteEntries([rule]), ["14:0a:ba:5b:58:dd"])
        XCTAssertEqual(muteSlots(rule), 1)
        XCTAssertFalse(rule.covers(other)); XCTAssertFalse(rule.covers(idless))
        XCTAssertEqual(rule.reach, EntryReach(own: "14:0a:ba:5b:58:dd", idlessAddress: nil, madeAt: "c2:10:20:30:40:50"))
        // A star on the address's own row overlaps it; a star on the other cam does not.
        XCTAssertTrue(entriesOverlap(watchSeed(for: idless).reach, rule.reach))
        XCTAssertFalse(entriesOverlap(watchSeed(for: other).reach, rule.reach))
        // Two clauses the model test cannot see lost, because an edit asks its tapped row too: the
        // same entry, and a MAC rule on the address an id star was made at.
        XCTAssertTrue(entriesOverlap(EntryReach(own: "k", idlessAddress: nil, madeAt: nil),
                                     EntryReach(own: "k", idlessAddress: nil, madeAt: nil)))
        XCTAssertTrue(entriesOverlap(watchSeed(for: cam).reach, muteRuleSeed(for: idless, replacing: nil).reach))
        // A drone's rule keeps its address where the board is sent it, and needs no second field.
        let drone = try wireRow(type: 4, mac: "60:60:1f:11:22:33", id: "1581F5FKD229C00A1234")
        XCTAssertNil(muteRuleSeed(for: drone, replacing: nil).address)
        // A list stored before this field loads, and so does one stored with it.
        let stored = Data(#"[{"mac":"14:0a:ba:5b:58:dd","label":"cam","address":"c2:10:20:30:40:50"},{"mac":"aa:bb:cc:dd:ee:ff","label":"old"}]"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode([IgnoredDevice].self, from: stored).map(\.address), ["c2:10:20:30:40:50", nil])
    }

    /// The batch mute's result line carries the single mute's caveat when a body cam was muted by
    /// its serial. TWIN: android MuteIdentityTest, the same three strings byte for byte.
    func testBatchMuteMessageNamesTheSerialBodyCamLimit() {
        XCTAssertEqual(batchMuteMessage(muted: 1, refused: 0, bodyCamBySerial: false),
                       "1 device muted. Existing history was kept.")
        XCTAssertEqual(batchMuteMessage(muted: 3, refused: 0, bodyCamBySerial: true),
                       "3 devices muted. Existing history was kept. A beacon on firmware 2.2.4 or older can't mute a body cam by its serial number, so it keeps sounding for the body cams muted here until you update it.")
        XCTAssertEqual(batchMuteMessage(muted: 2, refused: 1, bodyCamBySerial: false), "2 muted; 1 couldn't be muted.")
    }

    /// The lists are kept exclusive, but a row starred by its id can still sit under a rule on its
    /// address. The ingest gate is this same function, so the star wins there as in the Log and
    /// Map. FAILS if the projection lets a mute on the address beat a star on the id.
    func testAStarOnTheIdOutranksAMuteOnTheAddress() throws {
        let cam = try wireRow(type: 3, mac: "c2:10:20:30:40:50", id: "X6039A7K2")
        XCTAssertTrue(activeProjectionIncludes(cam, watched: [cam.listKey],
                                               activeIgnored: ["c2:10:20:30:40:50"]))
        XCTAssertFalse(activeProjectionIncludes(cam, watched: [], activeIgnored: ["c2:10:20:30:40:50"]))
    }

    /// The mute sheet's two caveats follow the entry the mute will write, not the row.
    /// FAILS if the rotating-address warning is decided on `idKey` alone (a MAC rule stored by an
    /// earlier build covers a row with an id, and Change keeps it), or if a body cam muted by its
    /// serial stops being told that firmware up to 2.2.4 keeps sounding for it.
    /// TWIN: android MuteIdentityTest.
    func testMuteSheetCaveatsFollowTheEntryTheMuteWrites() throws {
        // c2: a locally administered address, which is what "rotating" is read from.
        let cam = try wireRow(type: 3, mac: "c2:10:20:30:40:50", id: "X6039A7K2")
        let drone = try wireRow(type: 4, mac: "c2:60:1f:11:22:33", id: "1581F5FKD229C00A1234")
        let plain = try wireRow(type: 7, mac: "c2:10:20:30:40:51", id: nil)
        XCTAssertTrue(cam.addressIsRandomized, "precondition")

        var c = muteEntryCaveats(for: cam, replacing: nil)
        XCTAssertTrue(c.boardNeedsUpdate); XCTAssertFalse(c.addressRotates)
        c = muteEntryCaveats(for: cam, replacing: IgnoredDevice(mac: "c2:10:20:30:40:50", label: "old rule"))
        XCTAssertFalse(c.boardNeedsUpdate); XCTAssertTrue(c.addressRotates)
        c = muteEntryCaveats(for: drone, replacing: nil)
        XCTAssertFalse(c.boardNeedsUpdate, "a drone's address is sent too"); XCTAssertFalse(c.addressRotates)
        c = muteEntryCaveats(for: plain, replacing: nil)
        XCTAssertFalse(c.boardNeedsUpdate); XCTAssertTrue(c.addressRotates)
    }

    /// Alerts are posted, withdrawn and rate-limited per alert key. Cams on one address get one
    /// each; a drone's address row and its id row share one, or the aircraft would alert twice.
    /// FAILS if the key goes back to the address for a serial body cam, or to the id for a drone.
    /// TWIN: android MuteIdentityTest.
    func testAlertKeyIsPerCamOnASharedAddressAndPerAddressForADrone() throws {
        let cam = try wireRow(type: 3, mac: "C2:10:20:30:40:50", id: "X6039A7K2")
        let other = try wireRow(type: 3, mac: "c2:10:20:30:40:50", id: "X6039A7K3")
        XCTAssertEqual(cam.alertKey, "14:0a:ba:5b:58:dd")
        XCTAssertNotEqual(DetectionNotifier.alertIdentifier(cam.alertKey),
                          DetectionNotifier.alertIdentifier(other.alertKey))
        XCTAssertEqual(try wireRow(type: 3, mac: "C2:10:20:30:40:50", id: nil).alertKey, "c2:10:20:30:40:50")
        let drone = try wireRow(type: 4, mac: "60:60:1F:11:22:33", id: "1581F5FKD229C00A1234")
        XCTAssertEqual(drone.alertKey, "60:60:1f:11:22:33")
        XCTAssertEqual(drone.alertKey, try wireRow(type: 4, mac: "60:60:1f:11:22:33", id: nil).alertKey)
    }

    /// The muted card's header counts rules, and the board counts entries: a drone this phone
    /// muted is two entries and one row. Entries from another phone count one each.
    func testBoardMuteCountIsShownInRules() throws {
        let drone = try wireRow(type: 4, mac: "60:60:1f:11:22:33", id: "1581F5FKD229C00A1234")
        let cam = try wireRow(type: 3, mac: "c2:10:20:30:40:50", id: "X6039A7K2")
        let rules = [muteRuleSeed(for: drone, replacing: nil), muteRuleSeed(for: cam, replacing: nil)]
        XCTAssertEqual(muteRulesOnBoard(entries: 3, rules: rules), 2)
        XCTAssertEqual(muteRulesOnBoard(entries: 5, rules: rules), 4, "two more from another phone")
        var timed = rules[0]
        timed.expiresAt = Date(timeIntervalSince1970: 5_000)
        XCTAssertEqual(muteRulesOnBoard(entries: 1, rules: [timed, rules[1]]), 1, "a timed rule sends nothing")
        XCTAssertEqual(muteRulesOnBoard(entries: 0, rules: rules), 0)
    }

    /// A list saved before this rule holds MACs only. Those entries keep muting by address, and
    /// the dossier finds that rule for a row with an id so Unmute and Change can reach it.
    func testAMacEntryStillCoversEveryRowAtThatAddress() throws {
        let cam = try wireRow(type: 3, mac: "c2:10:20:30:40:50", id: "X6039A7K2")
        let other = try wireRow(type: 3, mac: "c2:10:20:30:40:50", id: "X6039A7K3")
        let stored = [IgnoredDevice(mac: "c2:10:20:30:40:50", label: "old rule")]
        XCTAssertTrue(cam.isListed(in: ["c2:10:20:30:40:50"]))
        XCTAssertTrue(other.isListed(in: ["c2:10:20:30:40:50"]))
        XCTAssertEqual(muteRuleIndex(for: cam, in: stored), 0)
        // The row's own id rule wins over the address rule once both exist.
        let both = stored + [IgnoredDevice(mac: cam.listKey, label: "this cam")]
        XCTAssertEqual(muteRuleIndex(for: cam, in: both), 1)
        XCTAssertEqual(muteRuleIndex(for: other, in: both), 0)
        XCTAssertNil(muteRuleIndex(for: other, in: [both[1]]))
    }

    func testWatchedFilterIncludesCurrentStarsWithoutReplacingUnderlyingType() {
        XCTAssertTrue(detectionMatchesCategory(
            type: .tracker, category: "WATCHED", isCurrentlyWatched: true))
        XCTAssertTrue(detectionMatchesCategory(
            type: .networkCamera, category: "WATCHED", isCurrentlyWatched: true))
        XCTAssertTrue(detectionMatchesCategory(
            type: .watched, category: "WATCHED", isCurrentlyWatched: false),
            "capture-time watched rows remain historical members")
        XCTAssertFalse(detectionMatchesCategory(
            type: .tracker, category: "WATCHED", isCurrentlyWatched: false))
        XCTAssertTrue(detectionMatchesCategory(
            type: .tracker, category: "TRACKER", isCurrentlyWatched: true),
            "a star must not erase the underlying category")
    }

    func testStrongestLocatedSampleRequiresStrictlyStrongerRawRSSI() {
        XCTAssertTrue(strongestLocatedSampleShouldReplace(bestRSSI: nil, candidateRSSI: -90))
        XCTAssertTrue(strongestLocatedSampleShouldReplace(bestRSSI: -90, candidateRSSI: -89))
        XCTAssertFalse(strongestLocatedSampleShouldReplace(bestRSSI: -90, candidateRSSI: -90))
        XCTAssertFalse(strongestLocatedSampleShouldReplace(bestRSSI: -90, candidateRSSI: -91))
    }

    /// A replayed capture-era fix is parked at `staleFixPinRSSI` so it can supply a pin when nothing
    /// better exists and STILL lose to any real sighting. Both halves are asserted through the pure
    /// functions the manager's private routines call: the FILL half through `staleObserverPinFill`
    /// (what considerStaleObserverPin writes), the RANKING half through
    /// `strongestLocatedSampleShouldReplace` (what considerObserverPin calls with the parked floor
    /// as its baseline). A floor that outranked a live fix would leave a camera pinned where the
    /// phone once stood; a floor that could not fill an empty pin would drop the only position an
    /// offline capture has; a fill that overwrote a won pin would move a camera to the phone's old
    /// position. Deleting the `existingCoordinate == nil` guard in staleObserverPinFill fails the
    /// last block; raising staleFixPinRSSI to -127 or above fails the ranking block.
    /// TWIN: Android `staleFixPinYieldsToAnyRealSighting` in LocationOwnershipTest.kt.
    func testStaleFixPinFloorYieldsToAnyRealSighting() {
        let capture = CLLocationCoordinate2D(latitude: 32.7, longitude: -117.1)
        let live = CLLocationCoordinate2D(latitude: 33.0, longitude: -117.4)

        // Fills an empty pin at the floor: an offline-only device still maps...
        let parked = staleObserverPinFill(existingCoordinate: nil, candidate: capture)
        XCTAssertEqual(parked?.coordinate.latitude, capture.latitude)
        XCTAssertEqual(parked?.coordinate.longitude, capture.longitude)
        XCTAssertEqual(parked?.rssi, staleFixPinRSSI)
        // ...but never an unmappable one, the same refusal considerObserverPin makes.
        XCTAssertNil(staleObserverPinFill(
            existingCoordinate: nil, candidate: CLLocationCoordinate2D(latitude: 91, longitude: 0)))

        // Loses to the weakest real reading, so a live sighting takes the pin back.
        XCTAssertTrue(strongestLocatedSampleShouldReplace(
            bestRSSI: staleFixPinRSSI, candidateRSSI: -127),
            "even the weakest real reading must take the pin back from a stale capture-era fix")
        XCTAssertTrue(strongestLocatedSampleShouldReplace(
            bestRSSI: staleFixPinRSSI, candidateRSSI: -99))
        XCTAssertLessThan(staleFixPinRSSI, -127,
            "the floor has to sit below every representable BLE reading to rank last")

        // And never the other way round: a won pin, ranked or floor, is not overwritten by a
        // later stale replay in either contest.
        XCTAssertFalse(strongestLocatedSampleShouldReplace(
            bestRSSI: -99, candidateRSSI: staleFixPinRSSI),
            "a stale fix must never displace a pin a real sighting already won")
        XCTAssertNil(staleObserverPinFill(existingCoordinate: live, candidate: capture))
        XCTAssertNil(staleObserverPinFill(existingCoordinate: capture, candidate: live))
    }

    /// The replay routing that IS the stale-pin fix, pinned on the pure decision ingestHistory
    /// switches on: a missing or in-window `gage` enters the ranked contest, a stale or malformed
    /// one the floor. Swapping the two arms of `replayPinContest`, or widening its window past
    /// `currentLocationFixMaxAge`, fails here; the same edge is pinned on
    /// liveWireObserverFixIsCurrent above, so the two cannot disagree about which fixes are current.
    /// TWIN: Android `replayPinContestSplitsOnTheLiveFreshnessWindow` in LocationOwnershipTest.kt,
    /// same five inputs, same answers.
    func testReplayPinContestSplitsOnTheLiveFreshnessWindow() {
        XCTAssertEqual(replayPinContest(gpsAgeSec: nil), .ranked, "legacy or sub-second wire shape")
        XCTAssertEqual(replayPinContest(gpsAgeSec: 0), .ranked)
        XCTAssertEqual(replayPinContest(gpsAgeSec: 120), .ranked)
        XCTAssertEqual(replayPinContest(gpsAgeSec: 121), .floor)
        XCTAssertEqual(replayPinContest(gpsAgeSec: -1), .floor)
    }

    func testLiveModeRequiresReadySessionAndLocationAndRejectsSampleData() {
        XCTAssertFalse(liveModeCanRun(
            hasReadySession: false, isDemoMode: false, locationAuthorized: false))
        XCTAssertFalse(liveModeCanRun(
            hasReadySession: true, isDemoMode: false, locationAuthorized: false))
        XCTAssertFalse(liveModeCanRun(
            hasReadySession: false, isDemoMode: false, locationAuthorized: true))
        XCTAssertTrue(liveModeCanRun(
            hasReadySession: true, isDemoMode: false, locationAuthorized: true))
        XCTAssertFalse(liveModeCanRun(
            hasReadySession: false, isDemoMode: true, locationAuthorized: false))
        XCTAssertFalse(liveModeCanRun(
            hasReadySession: true, isDemoMode: true, locationAuthorized: true))
    }

    func testSamplePhoneSettingsMutateOnlyThePreviewValue() {
        let real = SamplePhoneSettings(
            liveModeWanted: true, redactLockScreen: true, notificationTypes: [1, 3])
        var preview = real
        preview.liveModeWanted = false
        preview.redactLockScreen = false
        preview.setNotification(false, rawValue: 1)
        preview.setNotification(true, rawValue: 9)

        XCTAssertTrue(real.liveModeWanted)
        XCTAssertTrue(real.redactLockScreen)
        XCTAssertEqual(real.notificationTypes, [1, 3])
        XCTAssertFalse(preview.liveModeWanted)
        XCTAssertFalse(preview.redactLockScreen)
        XCTAssertFalse(preview.notificationEnabled(1))
        XCTAssertTrue(preview.notificationEnabled(9))
    }

    func testSampleLogMutationsCannotReachPersistentEvidenceState() {
        XCTAssertEqual(detectionLogClearAction(isDemoMode: true), .sampleMemoryOnly)
        XCTAssertEqual(detectionLogClearAction(isDemoMode: false), .memoryAndDisk)
        XCTAssertFalse(seenWatermarkWritesAllowed(isDemoMode: true))
        XCTAssertTrue(seenWatermarkWritesAllowed(isDemoMode: false))
    }

    func testDemoTourIsOptInForVisualFixtureLaunches() {
        XCTAssertTrue(shouldPresentSampleTour(isDemoMode: true, tourRequested: true))
        XCTAssertFalse(shouldPresentSampleTour(isDemoMode: true, tourRequested: false))
        XCTAssertFalse(shouldPresentSampleTour(isDemoMode: false, tourRequested: true))
    }

    func testManagedListWritesArePreviewOnlyInSampleMode() {
        XCTAssertTrue(managedListWritesAllowed(isDemoMode: false))
        XCTAssertFalse(managedListWritesAllowed(isDemoMode: true))
    }

    func testLiveModeCategoryFallbackDistinguishesUnknownFromAllOff() {
        let unknownStatus = effectiveLiveModeCategories(nil)
        XCTAssertEqual(unknownStatus, Set([
            WidgetCategory.alpr.rawValue, WidgetCategory.drone.rawValue,
            WidgetCategory.body.rawValue, WidgetCategory.tracker.rawValue,
            WidgetCategory.glasses.rawValue,
        ]))
        XCTAssertTrue(effectiveLiveModeCategories([]).isEmpty)
        XCTAssertEqual(effectiveLiveModeCategories([WidgetCategory.camera.rawValue]),
                       Set([WidgetCategory.camera.rawValue]))
    }

    /// U1-a: the sample log opens with the rows the seed flags `"new": true` counted as New, 4 of
    /// 6, on both apps. placeDemoDetections stamps a flagged row at the seed instant and an
    /// unflagged one 2 s earlier, then drops the in-memory watermark 1 s before the seed; isUnseen
    /// compares `first > watermark`, which this mirrors. The literal table pins which rows the seed
    /// flags, so a flag moved in the seed moves the count here too.
    /// Wrong inputs: a watermark at the seed instant with no unflagged offset (New = 0), or a rule
    /// that ignores the flag (New = 6).
    /// TWIN: android MuteAndNearbyPolicyTest's DEMO_SAMPLE_ROWS table test (the same table).
    func testSampleBaselineMakesTheFlaggedRowsNew() throws {
        let rows = try demoSampleRows().map {
            try JSONDecoder().decode(Detection.self, from: JSONSerialization.data(withJSONObject: $0))
        }
        let table: [(mac: String, flaggedNew: Bool)] = [
            ("AC:AB:00:7F:2A:10", true), ("DA:7E:E0:44:21:09", true), ("00:25:DF:BA:7C:33", false),
            ("4C:00:12:19:AA:BB", false), ("1A:2B:3C:4D:5E:6F", true), ("44:19:B6:22:0A:5C", true),
        ]
        XCTAssertEqual(rows.map { $0.mac }, table.map { $0.mac })
        XCTAssertEqual(rows.map { $0.isNew }, table.map { $0.flaggedNew })

        let seededAt = Date(timeIntervalSinceReferenceDate: 780_000_000)
        let watermark = sampleSeenWatermark(seededAt: seededAt)
        let newMacs = rows.filter {
            sampleFirstSeen(flaggedNew: $0.isNew, seededAt: seededAt) > watermark
        }.map { $0.mac }
        XCTAssertEqual(newMacs, ["AC:AB:00:7F:2A:10", "DA:7E:E0:44:21:09",
                                 "1A:2B:3C:4D:5E:6F", "44:19:B6:22:0A:5C"])
    }
}
