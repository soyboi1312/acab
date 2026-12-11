import Foundation
import CoreBluetooth
import CoreLocation
import Combine
import UIKit
import ActivityKit
import WidgetKit
import Security
#if targetEnvironment(macCatalyst)
import UserNotifications
#endif

/// A board we spotted while scanning.
///
/// Keyed on `peripheral.identifier`, which is CoreBluetooth's PER-HOST UUID and not the board's
/// BLE address. That does NOT make the row immune to a board that rotates its address (a
/// Resolvable Private Address; no released firmware does, a bench build did); see
/// pruneStaleDiscovered for the evidence and the window.
struct DiscoveredDevice: Identifiable {
    let id: UUID
    let peripheral: CBPeripheral
    var name: String
    var rssi: Int
    var firmware: String?
    /// The board's kind as its REAL advertised local name suggests (BoardKind.fromAdvertName), for
    /// copy only. Kept apart from `name`, which falls back to peripheral.name and then "ACAB": a
    /// nameless advert must never read as an OUI-Spy. The last non-nil hint is carried forward, so
    /// a later frame without a name, or with a name that names no kind, keeps it. It outranks the
    /// stored kind (resolveBoardKind) and is retired once a ready session with this board reports
    /// a `fw` label that names a kind (retirePreSessionKindHint): by then it is no longer a live
    /// sighting.
    var kindHint: BoardKind?
}

enum MuteScope: Equatable { case permanent, oneHour, oneDay, here }

/// Why ignoreDevice refused a mute, so the mute sheet can say the one thing that helps. Read with
/// BLEManager.muteRefusal(for:scope:) after ignoreDevice returned false. TWIN: MuteRefusal in
/// AcabBleManager.kt (LIST_FULL, LOCATION_NEEDED, UNSTORABLE_ADDRESS, plus an Android-only
/// SAVE_FAILED for a sealed list write that did not land; ignoreDevice here has no such refusal).
enum MuteRefusal: Equatable { case listFull, locationNeeded, unstorableAddress }

/// A device the user has chosen to silence. Optional fields preserve old permanent rows.
/// `mac` is the list entry: a lowercased MAC, or (for a row that carries an id) the id key the
/// board mutes it by, which has the same shape. Detection.isListed(in:) is the rule that reads it.
struct IgnoredDevice: Codable, Identifiable, Equatable {
    let mac: String
    var label: String        // renameable, same as WatchedDevice
    var expiresAt: Date? = nil
    var latitude: Double? = nil
    var longitude: Double? = nil
    var radiusMeters: Double? = nil
    /// Only on a drone's id rule: the address the drone had when it was muted. It is a second
    /// entry of the rule, here and on the board. The board is sent it beside the id key
    /// (boardMuteEntries), because firmware up to 2.2.4 knows only addresses and would otherwise
    /// stop silencing a muted drone. The app reads it too (`covers`, muteEntrySets): a drone's
    /// frames that arrive before its ID are a row keyed on that address, and a rule the board is
    /// told about must not be one the app cannot see. A body cam's rule never has one: its address
    /// may be shared with other cams. Optional, so lists stored without it load.
    var droneMac: String? = nil
    /// Only on a body cam's id rule: the address the cam had when it was muted. Phone-side only.
    /// It is never sent to the board and covers no row (that address may be shared with other
    /// cams); it is what lets the overlap rule (entriesOverlap) see that a star on that address
    /// would cover this cam, and what the managed list prints instead of the id key. A drone's
    /// rule keeps that address in `droneMac`. Optional, so lists stored without it load.
    var address: String? = nil
    var id: String { mac }

    /// Does this rule mute the row? Through its own entry, or through its drone address for a row
    /// that carries no id (ListEntries.addresses says why not another id). The rule form of
    /// Detection.isListed(in:). TWIN: IgnoredDevice.covers in AcabBleManager.kt.
    func covers(_ d: Detection) -> Bool { d.matchesEntry(mac) || d.matchesAddressEntry(droneMac) }

    /// Does this rule mute the row, or would the entries it sends make the board drop it? Wider
    /// than `covers` by one case: the board drops EVERY row from a drone rule's `droneMac`, one
    /// that carries another id included. TWIN: IgnoredDevice.reaches in AcabBleManager.kt.
    func reaches(_ d: Detection) -> Bool { covers(d) || droneMac == d.loweredMac }

    var isPlaceScoped: Bool { latitude != nil && longitude != nil }

    var scopeLabel: String {
        if isPlaceScoped { return "within \(Int(radiusMeters ?? 50)) m" }
        // Half-anchored (one coordinate, not both) is what evaluateMuteRule reads as .invalidPlace:
        // the rule silences nothing. Falling through to "permanent" told the user the exact
        // opposite - silenced forever - and on this threat model a false "you are covered" is the
        // wrong way to fail. Say plainly that the rule cannot be used, because the managed-list row
        // prints this label with no MuteRuleStatus beside it.
        // Android twin: IgnoredDevice.scopeLabel in AcabBleManager.kt, same string.
        if latitude != nil || longitude != nil { return "place rule unusable" }
        if let expiresAt {
            let left = max(0, expiresAt.timeIntervalSinceNow)
            return left >= 3600 ? "\(Int(ceil(left / 3600)))h remaining" : "\(Int(ceil(left / 60)))m remaining"
        }
        return "permanent"
    }
}

/// Which rule mutes a row: the one on its own entry (`listKey`), else any rule that covers it
/// (IgnoredDevice.covers: a MAC rule on the address of a row that has an id, or a drone's id rule
/// reaching a row at the address it was muted on). A free function so the choice is tested without
/// a manager. TWIN: muteRuleFor in AcabBleManager.kt.
func muteRuleIndex(for d: Detection, in list: [IgnoredDevice]) -> Int? {
    list.firstIndex { $0.mac == d.listKey } ?? list.firstIndex { $0.covers(d) }
}

/// The two entry lists the mute list projects to at one moment and one fix: `active` hides rows
/// and drops live frames, `alertsHeld` (placeRuleSuppressesAlerts) holds back this phone's alerts.
/// Each rule contributes its own entry, and its drone address as an address entry. Pure, so the
/// lists the ingest gate reads are tested without a manager. TWIN: activeMuteEntries in
/// AcabBleManager.kt.
func muteEntrySets(_ rules: [IgnoredDevice], now: Date,
                   here: CLLocation?) -> (active: ListEntries, alertsHeld: ListEntries) {
    var active = ListEntries()
    var alertsHeld = ListEntries()
    for rule in rules {
        let status = evaluateMuteRule(rule, now: now, here: here)
        let mac = rule.mac.lowercased()
        if status == .active {
            active.own.insert(mac)
            if let droneMac = rule.droneMac { active.addresses.insert(droneMac) }
        }
        if placeRuleSuppressesAlerts(status) {
            alertsHeld.own.insert(mac)
            if let droneMac = rule.droneMac { alertsHeld.addresses.insert(droneMac) }
        }
    }
    return (active, alertsHeld)
}

/// The watchlist as the per-row tests read it: each star's own entry, and an id star's address as
/// an address entry. TWIN: watchEntries in AcabBleManager.kt.
func watchEntries(_ stars: [WatchedDevice]) -> ListEntries {
    var out = ListEntries()
    for star in stars {
        out.own.insert(star.mac.lowercased())
        if let address = star.address { out.addresses.insert(address) }
    }
    return out
}

/// The `watch` list the board is sent: each star's entry, and after an id key the address the row
/// had when it was starred (WatchedDevice.address). Every count compared with the board's `wat` is
/// this list's count. TWIN: boardWatchEntries in AcabBleManager.kt.
func boardWatchEntries(_ stars: [WatchedDevice]) -> [String] {
    var out: [String] = []
    for star in stars {
        out.append(star.mac)
        if let address = star.address { out.append(address) }
    }
    return out
}

/// Entries a star takes of the board's 256: its own, plus an id star's address.
func watchSlots(_ star: WatchedDevice) -> Int { star.address == nil ? 1 : 2 }

/// Does a new `star` fit? The board keeps 256 watch entries and drops the rest, so a star past
/// that would look watched here while the board never reported it. TWIN: watchListHasRoom in
/// AcabBleManager.kt.
func watchListHasRoom(for star: WatchedDevice, in stars: [WatchedDevice]) -> Bool {
    stars.reduce(0) { $0 + watchSlots($1) } + watchSlots(star) <= 256
}

/// The star a Watch of `d` stores: its `listKey`, and for a row that carries an id also the address
/// it has now (see WatchedDevice.address). TWIN: watchSeed in AcabBleManager.kt.
func watchSeed(for d: Detection) -> WatchedDevice {
    WatchedDevice(mac: d.listKey, label: d.displayName,
                  address: d.idKey != nil && isBoardPushableMac(d.loweredMac) ? d.loweredMac : nil)
}

/// The board's `wat` as a count of stars, for the lines above the managed list's watched rows: the
/// board counts entries, so an id star this phone set is two of them and one row. The watch twin
/// of muteRulesOnBoard(entries:rules:).
func starsOnBoard(entries boardEntries: Int, stars: [WatchedDevice]) -> Int {
    max(0, boardEntries - stars.reduce(0) { $0 + watchSlots($1) - 1 })
}

/// What the mute sheet must say about the entry a mute of `d` will write (muteRuleSeed's: the
/// entry of the rule that already covers the row, else the row's `listKey`). Decided on the entry,
/// not the row: a list stored before the id rule can hold a MAC rule for a row that has an id, and
/// Change keeps that entry. `addressRotates`: the entry is not the row's id and the row's address
/// rotates. `boardNeedsUpdate`: a body cam muted by its id key, which the board is sent alone and
/// which firmware up to 2.2.4 does not match. TWIN: muteEntryCaveats in AcabBleManager.kt.
func muteEntryCaveats(for d: Detection,
                      replacing prior: IgnoredDevice?) -> (addressRotates: Bool, boardNeedsUpdate: Bool) {
    let byId = (prior?.mac ?? d.listKey) == d.idKey
    return (!byId && d.addressIsRandomized, byId && d.type == .axonBodyCam)
}

/// The board has neither a clock nor a geofence evaluator; only unscoped rules belong in NVS.
func isBoardBackedMute(_ item: IgnoredDevice) -> Bool {
    item.expiresAt == nil && item.latitude == nil && item.longitude == nil
}

/// The `ignore` list the board is sent: each board-backed rule's entry, and after a drone's id key
/// the address that drone was muted on (IgnoredDevice.droneMac). Every count the app compares with
/// the board's `ign` is this list's count. TWIN: boardMuteEntries in AcabBleManager.kt.
func boardMuteEntries(_ rules: [IgnoredDevice]) -> [String] {
    var out: [String] = []
    for rule in rules where isBoardBackedMute(rule) {
        out.append(rule.mac)
        if let droneMac = rule.droneMac { out.append(droneMac) }
    }
    return out
}

/// Entries a rule takes of the board's 256: its own, plus a muted drone's address.
func muteSlots(_ rule: IgnoredDevice) -> Int { rule.droneMac == nil ? 1 : 2 }

/// The board's `ign` as a count of rules, for the header above the managed list's muted rows: the
/// board counts entries, so a drone this phone muted is two of them and one row. Entries this
/// phone did not send (another phone's) count one each, which is all the board says about them.
func muteRulesOnBoard(entries boardEntries: Int, rules: [IgnoredDevice]) -> Int {
    max(0, boardEntries - rules.reduce(0) { $0 + (isBoardBackedMute($1) ? muteSlots($1) - 1 : 0) })
}

/// Does `rule` fit when it replaces `prior` (nil: a new rule)? The board keeps 256 entries and
/// drops the rest, so a rule past that would look muted here while the board kept alerting. Every
/// rule is counted, scoped ones too, since a scoped rule can become a permanent one in place. A
/// replacement that takes no more entries than what it replaces always fits, as before.
/// TWIN: muteListHasRoom in AcabBleManager.kt.
func muteListHasRoom(for rule: IgnoredDevice, replacing prior: IgnoredDevice?,
                     in rules: [IgnoredDevice]) -> Bool {
    let added = muteSlots(rule) - (prior.map(muteSlots) ?? 0)
    return added <= 0 || rules.reduce(0) { $0 + muteSlots($1) } + added <= 256
}

/// The rule a mute of `d` writes, before its scope is set. A rule that already covers the row
/// (`prior`, muteRuleIndex's choice) keeps its entry and its name; a new rule takes the row's
/// `listKey`. An id rule also records the address its row has now: a drone's as `droneMac`, which
/// the board is sent, a body cam's as the phone-side `address`. A MAC rule records neither, and a
/// rule edited through another row it covers (a drone's row at the muted address, heard before its
/// ID) keeps the addresses it has.
/// TWIN: muteRuleSeed in AcabBleManager.kt.
func muteRuleSeed(for d: Detection, replacing prior: IgnoredDevice?) -> IgnoredDevice {
    let mac = prior?.mac ?? d.listKey
    var droneMac = prior?.droneMac
    var address = prior?.address
    if mac == d.idKey, isBoardPushableMac(d.loweredMac) {
        if d.type == .drone { droneMac = d.loweredMac } else { address = d.loweredMac }
    }
    return IgnoredDevice(mac: mac, label: prior?.label.isEmpty == false ? prior!.label : d.displayName,
                         droneMac: droneMac, address: address)
}

// MARK: - The two managed lists as one value, and the edits that change them

/// Both managed lists. Every user edit (star, stop watching, mute, unmute) is a pure function from
/// one of these to the next (the listsAfter... functions below), which BLEManager then installs.
/// Keeping the edits pure is what lets ManagedListModelTests run every short sequence of them and
/// check what the phone shows against what the board is sent. TWIN: ManagedLists in AcabBleManager.kt.
struct ManagedLists: Equatable {
    var ignored: [IgnoredDevice] = []
    var watched: [WatchedDevice] = []
}

/// What one entry reaches, in the terms the overlap rule compares. `own`: the stored entry, a MAC
/// or an id key. `idlessAddress`: the address entry that covers rows with no id there and is sent
/// to the board (a star's `address`, a drone rule's `droneMac`). `madeAt`: the address an id entry
/// was made at, which is that same address for a star and a drone rule, and the phone-side
/// `address` of a body cam's rule. (One id text sent by a drone AND a body cam gives a rule both; the
/// body cam's is read here, and the drone's address is left to the stored rows.)
struct EntryReach: Equatable {
    let own: String
    let idlessAddress: String?
    let madeAt: String?
}
extension WatchedDevice { var reach: EntryReach { EntryReach(own: mac, idlessAddress: address, madeAt: address) } }
extension IgnoredDevice { var reach: EntryReach { EntryReach(own: mac, idlessAddress: droneMac, madeAt: address ?? droneMac) } }

/// THE OVERLAP RULE between a star and a mute rule, decided on the entries: do they claim a row in
/// common, or would the board drop a row the other one stars? The lists are kept exclusive by
/// removing, after an entry is added to one list, every entry on the other list this is true for.
/// The new entry wins, which is the documented rule (muting removes a device from the watchlist,
/// watching a muted device unmutes it) carried from the tapped row to everything the entry covers.
///   - the same entry (one key, or one MAC);
///   - one is a MAC and the other lives at that address (its address entry, or where its id entry
///     was made): a MAC covers every row there, so a cam muted by serial at an address is unmuted
///     by a star on that address's id-less row, and the reverse;
///   - both hold the same address entry: they cover the same id-less rows, and a drone rule's is
///     on the board's ignore list, which drops every row from it, the starred one included.
/// Deliberately NOT a conflict: an id star and another id's rule made at the same address with no
/// address entry of its own (one body cam starred, another muted, on a shared address).
/// This is the half that needs no row: what two entries say on their own, for a row the store has
/// since dropped (Log cleared, row evicted). What the store knows is starAndMuteClash's other half.
/// TWIN: entriesOverlap in AcabBleManager.kt.
func entriesOverlap(_ a: EntryReach, _ b: EntryReach) -> Bool {
    a.own == b.own || a.own == b.madeAt || b.own == a.madeAt
        || (a.idlessAddress != nil && a.idlessAddress == b.idlessAddress)
}

/// May this star and this rule not stand together? Either their entries overlap (entriesOverlap),
/// or some stored row is starred by one and reached by the other (IgnoredDevice.reaches), wherever
/// that row is heard now. The rows are what no entry records: a device that has moved since its
/// entry was made. Asking them, instead of asking which ids are at one address, is what makes "an
/// edit never ADDS a stored row that is starred and muted, or starred and dropped by the board" hold
/// by construction. (A move can still make one, with no edit: see ManagedListModelTests.) A rule's scope does not matter here: a timed or place rule can be made permanent
/// later. TWIN: starAndMuteClash in AcabBleManager.kt.
private func starAndMuteClash(_ star: WatchedDevice, _ rule: IgnoredDevice, rows: [Detection]) -> Bool {
    entriesOverlap(star.reach, rule.reach) || rows.contains { star.covers($0) && rule.reaches($0) }
}

/// How a list edit ended. `.applied` carries the lists to install, which equal the input when the
/// edit changed nothing (the row was already starred, or already had that rule).
enum ListEdit: Equatable {
    case applied(ManagedLists)
    /// The row's entry has a shape the board could never store (isBoardPushableMac).
    case refusedUnstorable
    /// The list has no room for the entries this would add (muteListHasRoom / watchListHasRoom).
    case refusedFull
}

/// Star row `d`. `rows`: the stored rows (starAndMuteClash); `d` is asked with them, since the store
/// may have dropped it under an open dossier. Every rule the new star clashes with goes. TWIN: listsAfterStar in AcabBleManager.kt.
func listsAfterStar(_ lists: ManagedLists, row d: Detection, rows: [Detection]) -> ListEdit {
    guard isBoardPushableMac(d.listKey) else { return .refusedUnstorable }
    if lists.watched.contains(where: { $0.covers(d) }) { return .applied(lists) }
    let star = watchSeed(for: d)
    guard watchListHasRoom(for: star, in: lists.watched) else { return .refusedFull }
    let starred = (rows + [d]).filter { star.covers($0) }
    var next = lists
    next.ignored.removeAll { starAndMuteClash(star, $0, rows: starred) }
    next.watched.append(star)
    return .applied(next)
}

/// Mute row `d` with the given scope (all nil: permanent). A rule that already covers the row is
/// edited in place and keeps its entry (muteRuleSeed). `rows`: the stored rows a star covers, the
/// only ones that can clash; `d` is asked with them, since the store may have dropped it under an
/// open dossier. Every star the rule clashes with goes.
/// TWIN: listsAfterMute in AcabBleManager.kt.
func listsAfterMute(_ lists: ManagedLists, row d: Detection, expiresAt: Date? = nil,
                    latitude: Double? = nil, longitude: Double? = nil, radiusMeters: Double? = nil,
                    rows: [Detection]) -> ListEdit {
    guard isBoardPushableMac(d.listKey) else { return .refusedUnstorable }
    let index = muteRuleIndex(for: d, in: lists.ignored)
    let prior = index.map { lists.ignored[$0] }
    var rule = muteRuleSeed(for: d, replacing: prior)
    guard muteListHasRoom(for: rule, replacing: prior, in: lists.ignored) else { return .refusedFull }
    rule.expiresAt = expiresAt
    rule.latitude = latitude
    rule.longitude = longitude
    rule.radiusMeters = radiusMeters
    let reached = (rows + [d]).filter { rule.reaches($0) }
    var next = lists
    if let index { next.ignored[index] = rule } else { next.ignored.append(rule) }
    next.watched.removeAll { starAndMuteClash($0, rule, rows: reached) }
    return .applied(next)
}

/// Unmute row `d` (the dossier's Unmute): every rule that covers it, or the tap would leave it
/// muted by another. TWIN: listsAfterUnmute in AcabBleManager.kt.
func listsAfterUnmute(_ lists: ManagedLists, row d: Detection) -> ManagedLists {
    var next = lists
    next.ignored.removeAll { $0.covers(d) }
    return next
}

/// Stop watching row `d` (the dossier's Stop Watching): every star that covers it, whole.
/// TWIN: listsAfterUnstar in AcabBleManager.kt.
func listsAfterUnstar(_ lists: ManagedLists, row d: Detection) -> ManagedLists {
    var next = lists
    next.watched.removeAll { $0.covers(d) }
    return next
}

/// The Log's batch-mute result line (select mode). `bodyCamBySerial`: some accepted pick is a body
/// cam now muted by its id key, which the board is sent alone and firmware up to 2.2.4 does not
/// match; the single mute's sheet says so (muteEntryCaveats), and a batch that says only "N devices
/// muted" would leave the board sounding with no word of it.
/// TWIN: batchMuteMessage in AcabBleManager.kt, identical strings.
func batchMuteMessage(muted: Int, refused: Int, bodyCamBySerial: Bool) -> String {
    var text = refused == 0
        ? "\(muted) device\(muted == 1 ? "" : "s") muted. Existing history was kept."
        : "\(muted) muted; \(refused) couldn't be muted."
    if bodyCamBySerial {
        text += " A beacon on firmware 2.2.4 or older can't mute a body cam by its serial number, so it keeps sounding for the body cams muted here until you update it."
    }
    return text
}

/// The one MAC shape a managed-list entry may take: six lowercase hex octets, colon separated.
/// That is exactly what the firmware emits (acabFormatMac in detection.h) and what its parseMac6
/// accepts on the way back in. `mac` is decoded off the wire as free text, so anything else is a
/// rule the phone would show as applied while the BOARD silently dropped it: the device keeps
/// buzzing, and the two sides can never agree on a count again - which then pins the ignore/watch
/// re-push loop that maxListPushAttempts bounds. Callers must lowercase first.
/// Android twin: isBoardPushableMac / BOARD_MAC_SHAPE in AcabBleManager.kt, same rule, same three
/// call sites (ignoreDevice, ignoreDevices, watchDevice).
func isBoardPushableMac(_ mac: String) -> Bool {
    // Spelled out rather than matched with Character.isHexDigit: that property also accepts the
    // fullwidth compatibility forms of 0-9 and a-f, which no MAC ever contains. Uppercase is
    // refused because every managed-list path in both apps lowercases before storing and compares
    // lowercased sets, not because the firmware's sscanf-based parseMac6 would choke on it.
    let hex = "0123456789abcdef"
    let octets = mac.split(separator: ":", omittingEmptySubsequences: false)
    guard octets.count == 6 else { return false }
    return octets.allSatisfy { o in o.count == 2 && o.allSatisfy { hex.contains($0) } }
}

/// Whether a configured mute is suppressing the device right now. A place rule remains
/// configured when the phone is outside its radius or has no current fix, but neither state is
/// an active mute. Keeping those states distinct prevents the dossier from claiming "MUTED"
/// while the active feed is correctly showing the device. Mirrors Android's MuteRuleStatus.
enum MuteRuleStatus {
    case active
    case expired
    case currentLocationRequired
    case outsideRadius
    case invalidPlace
}

/// Pure mute policy - the ONE reading of a rule against a moment and a fix. Both the
/// activeIgnoredMacSet rebuild and the dossier headline go through here, so the two can never
/// disagree about what a rule means; they can still differ on WHEN it was asked (the cached
/// set refreshes on its own schedule - see muteRuleStatus(for:)).
func evaluateMuteRule(_ item: IgnoredDevice, now: Date, here: CLLocation?) -> MuteRuleStatus {
    if let end = item.expiresAt, end <= now { return .expired }
    if item.latitude == nil, item.longitude == nil { return .active }
    // A half-anchored place rule fails closed: it must neither mute nor claim it could.
    guard let lat = item.latitude, let lon = item.longitude else { return .invalidPlace }
    guard let here else { return .currentLocationRequired }
    return here.distance(from: CLLocation(latitude: lat, longitude: lon)) <= (item.radiusMeters ?? 50)
        ? .active : .outsideRadius
}

/// Does a rule in this state hold back this phone's alerts (the haptic and the notification)?
/// Yes while it is active AND while a place rule waits for a fix that meets the 50 m bar. Indoors
/// that wait is the normal state, and failing open there let a device muted at home vibrate and
/// notify again whenever the fix degraded. Rows still follow `.active` alone (activeIgnoredMacSet),
/// so the Log, the map and the dossier are unchanged. TWIN: placeRuleSuppressesAlerts in
/// AcabBleManager.kt.
func placeRuleSuppressesAlerts(_ status: MuteRuleStatus) -> Bool {
    status == .active || status == .currentLocationRequired
}

/// "Heard recently enough to count as nearby now": the ONE iOS owner of that window. It is the
/// default for lastSeenIsNearby (Live Mode, through liveRowIsNearby), lastSeenIsStale (Status, in
/// DashboardPresentation) and BLEManager.isStale(for:olderThan:asOf:) (the dossier's SIGNAL
/// LIVE/STALE kicker), so those three cannot drift apart. DashboardSnapshot.seenWindowKicker
/// also builds the Status copy "SEEN < 45s" from it, and BLEManager.activeSectionHeader the Log
/// copy "heard in the last 45 s"; activeBoundary (the Log's Active cut) goes through
/// lastSeenIsStale's default. TWIN: Android ACTIVE_NEARBY_WINDOW_MS in
/// AcabBleManager.kt (45_000 ms), the default for its lastSeenIsNearby (Live Mode),
/// lastSeenIsStale, freshIdSet (Status) and isStale (the dossier's LIVE/STALE kicker), and the
/// source of its STATUS_SEEN_WINDOW_KICKER. check-signature-drift.py ("active nearby window")
/// compares the pair, seconds times 1000 against milliseconds, so a retune on one phone fails it.
let activeNearbyInterval: TimeInterval = 45
let currentLocationFixMaxAge: TimeInterval = 120
let hereMuteRadiusMeters: Double = 50

/// Shared pure boundary for Status and Live Mode policy tests.
func lastSeenIsNearby(_ lastSeen: Date?, now: Date,
                      window: TimeInterval = activeNearbyInterval) -> Bool {
    guard let lastSeen else { return false }
    let age = now.timeIntervalSince(lastSeen)
    return age >= 0 && age <= window
}

/// UI staleness is one-sided: a timestamp a few milliseconds ahead of a view's captured `now`
/// is fresh, not stale. Live Mode uses the stricter `lastSeenIsNearby` boundary above to reject
/// genuinely future/corrupt data; Status must not flicker stale between adjacent main-runloop reads.
func lastSeenIsStale(_ lastSeen: Date?, now: Date,
                     window: TimeInterval = activeNearbyInterval) -> Bool {
    guard let lastSeen else { return true }
    return now.timeIntervalSince(lastSeen) > window
}

/// The Log's newest-first stamps made safe for `activeBoundary`'s binary search. A nil stamp
/// becomes `.distantPast` (stale by `lastSeenIsStale`), then a running minimum from the front
/// makes the result non-increasing. The feed is published newest-first, but a row can be heard
/// again after that publish, so its current stamp can be newer than its position says; the
/// envelope files it with its predecessor. The error is "stale for at most one publish interval",
/// never "a stale row counted fresh". O(n): call it once per feed emission, never per tick.
/// TWIN: Android newestFirstEnvelope in AcabBleManager.kt (sentinel 0L, the epoch, for the reason
/// its doc gives).
func newestFirstEnvelope(_ stamps: [Date?]) -> [Date] {
    var out: [Date] = []
    out.reserveCapacity(stamps.count)
    var floor = Date.distantFuture
    for stamp in stamps {
        floor = min(floor, stamp ?? .distantPast)
        out.append(floor)
    }
    return out
}

/// How many leading rows of a non-increasing stamp list (`newestFirstEnvelope`'s output) are
/// still inside the active window: the first index that `lastSeenIsStale` calls stale, `count`
/// when none is, 0 when all are. The same one-sided rule Status uses, so a 45 s old stamp is still
/// active and the `.distantPast` sentinel is stale with no special case. Binary search, O(log n),
/// no allocation, so the Log's 1 s tick can run it without walking rows.
/// TWIN: Android activeBoundary in AcabBleManager.kt.
func activeBoundary(_ stamps: [Date], now: Date) -> Int {
    var lo = 0
    var hi = stamps.count
    while lo < hi {
        let mid = lo + (hi - lo) / 2
        if lastSeenIsStale(stamps[mid], now: now) { hi = mid } else { lo = mid + 1 }
    }
    return lo
}

extension BLEManager {
    /// The Log's first time-section header under the Newest sort, built from
    /// `activeNearbyInterval` so the copy cannot disagree with the window that fills the section.
    /// TWIN: Android LOG_ACTIVE_SECTION_HEADER in AcabBleManager.kt.
    static let activeSectionHeader = "heard in the last \(Int(activeNearbyInterval)) s"
}

/// A place mute must be anchored and evaluated against a genuinely current fix, never the cached
/// coordinate retained for map centering. Reject future timestamps too: clock-skewed/corrupt fixes
/// must not remain "fresh" indefinitely because their age is negative.
func locationFixIsCurrent(_ timestamp: Date?, now: Date,
                          maxAge: TimeInterval = currentLocationFixMaxAge) -> Bool {
    guard let timestamp else { return false }
    let age = now.timeIntervalSince(timestamp)
    return age >= 0 && age <= maxAge
}

/// A live non-drone frame may carry the phone fix most recently accepted by the board. Use it as
/// a fallback only while it is as current as the app's own CoreLocation fix. Nil is the legacy /
/// sub-second shape documented by the protocol; a negative or over-age value is not current.
///
/// A REPLAYED row's coordinate is never REJECTED by this gate: it is capture-era evidence and is
/// often the only position a deploy-and-leave capture ever produces. ingestHistory asks it a
/// narrower question instead - which contest that coordinate may enter; see `staleFixPinRSSI`.
/// TWIN: Android `liveWireCoordinateIsFresh` in AcabBleManager.kt, same 120 s window, same
/// nil-is-legacy and negative-is-malformed answers. Callers here: the live pin in ingest
/// (`wireObserverCoord`), the replay split in ingestHistory and the checkpoint restore in
/// `checkpointObserverPin` (both through `replayPinContest`), and the "where this was heard"
/// wire-fallback gate in MapTabView `mapCoord(for:)` and DetectionDetailView `mapCoordinate`.
/// Android asks the same questions from fileLive, fileHistory, its checkpoint load, and
/// `mapWireFallbackAllowed` (its map and dossier gate).
func liveWireObserverFixIsCurrent(gpsAgeSec: Int?,
                                  maxAge: TimeInterval = currentLocationFixMaxAge) -> Bool {
    guard let gpsAgeSec else { return true }
    return gpsAgeSec >= 0 && Double(gpsAgeSec) <= maxAge
}

/// Peak parked beside a pin whose coordinate is a capture-era fix that was ALREADY STALE when the
/// board recorded it (`gage` outside `liveWireObserverFixIsCurrent`'s window - up to about 18h12m,
/// the replay trim ladder in docs/ble-protocol.md). Such a coordinate is where the PHONE last was,
/// not where the device was heard, and the only thing that says so is the `gage` on the replayed
/// row, which is gone the moment a live row wins the store instead. So it is ranked below every
/// real BLE RSSI: it still supplies a pin when nothing better exists, and any later located
/// sample at a real RSSI, however weak, takes the pin back through the ordinary
/// `strongestLocatedSampleShouldReplace` rule. It rides the existing `bestRssi` half of the
/// persisted coordinate pair, so the floor ranking survives a relaunch without a second key.
/// TWIN: Android `STALE_FIX_PIN_RSSI` in AcabBleManager.kt, same value, same meaning.
let staleFixPinRSSI: Int = -32768   // Short.MIN_VALUE: Android's persisted clamp floor

/// Which contest a REPLAYED coordinate enters. `.ranked`: the fix was still inside the live
/// freshness window when the board recorded it, so it is an ordinary observer sample and competes
/// on raw RSSI. `.floor`: it was already stale at capture, so it may only fill an empty pin,
/// parked at `staleFixPinRSSI`. Both keep the coordinate; only the ranking differs.
enum ReplayPinContest: Equatable { case ranked, floor }

/// The replay routing decision, pure, so a test can pin it: a missing `gage` (legacy / sub-second
/// encoding) and any age inside the window rank; a stale or malformed age floors. ingestHistory
/// routes through this and nothing else; swapping its arms, or feeding a stale fix to the ranked
/// half with the row's own RSSI, is exactly the pre-fix bug in which a sighting buffered while the
/// phone sat at home pinned the HOME coordinate above a later live sighting.
/// TWIN: Android `replayPinContest(gpsAgeSec)` in AcabBleManager.kt - same two answers, same edge,
/// pinned by MuteAndNearbyPolicyTests here and LocationOwnershipTest there at nil/0/120 -> ranked
/// and 121/-1 -> floor.
func replayPinContest(gpsAgeSec: Int?,
                      maxAge: TimeInterval = currentLocationFixMaxAge) -> ReplayPinContest {
    liveWireObserverFixIsCurrent(gpsAgeSec: gpsAgeSec, maxAge: maxAge) ? .ranked : .floor
}

/// The FILL half of the floor rule, pure: the pin to record for a stale replayed coordinate, or
/// nil when nothing is to be written. It fills an EMPTY pin only - a pin any sample already won
/// (ranked or floor) is never overwritten - and it refuses an unmappable coordinate the way
/// `considerObserverPin` does. considerStaleObserverPin writes exactly what this returns.
/// TWIN: Android `staleLocatedPinFill(existing, candidate)` in AcabBleManager.kt - same guard,
/// same floor, and the two REJECT THE SAME COORDINATES as composed - but the null island (0,0)
/// refusal sits at a different depth on each side, so the two helpers are NOT interchangeable in
/// a test. Android's `validCoord` refuses 0,0 inside its fill helper; the
/// `CLLocationCoordinate2DIsValid` below does not, because here `Detection.coordinate` drops 0,0
/// first and is the only thing that can hand `ingestHistory` a candidate. So do NOT pin a 0,0 case
/// against this function the way LocationOwnershipTest pins one against Android's - it would fail
/// here while the app is correct - and do not drop Android's guard to "match" this one.
func staleObserverPinFill(existingCoordinate: CLLocationCoordinate2D?,
                          candidate: CLLocationCoordinate2D)
    -> (coordinate: CLLocationCoordinate2D, rssi: Int)? {
    guard existingCoordinate == nil, CLLocationCoordinate2DIsValid(candidate) else { return nil }
    return (candidate, staleFixPinRSSI)
}

/// The observer pin a checkpoint row restores on load, or nil when it restores none. Pure, so
/// both arms are pinned by MapPinRulesTests; restoreObserverPin writes exactly what this returns.
/// No arm replaces a pin already held for the id unless it outranks it, because applyLoadedRows
/// can meet a live row that already won the id.
///
/// PAIRED ARM. A saved observer coordinate restores ONLY together with its saved peak, and it
/// competes on that peak like any located sample (`strongestLocatedSampleShouldReplace`, the
/// guard `considerObserverPin` applies). The peak records the contest the pair was written from:
/// a floor-parked pin carries `staleFixPinRSSI`, a ranked one the RSSI it won with. A pair
/// WITHOUT a peak is what every earlier iOS build wrote (StoredRow has carried lat/lon since
/// v1.6, and had no peak before `bestRssi`). Nothing in such a pair says how it ranked or where it
/// came from: those builds filed a replayed row's first coordinate there with no age gate (before
/// v2.0.4 even a drone's, which is the aircraft's own position), and the last of them left it in
/// place under a later live sighting that carried its own coordinate. Ranking that pair at the row
/// RSSI would bring a stale home fix back as the strongest observer, so it takes the wire arm.
/// It is not thrown away: `legacyObserverPairToKeep` keeps it for the standard export only,
/// whether or not this restore pins the row, and it is never a pin.
///
/// WIRE ARM. Every row without a usable pair: one that had no pin at checkpoint time, or one an
/// earlier build wrote. It decides from the row's own wire coordinate, `gage` and replay flag,
/// through `replayPinContest`, as the ingest did:
/// - a missing or in-window age competes on the row's RSSI, like the live ingest's
///   `wireObserverCoord` and ingestHistory's ranked arm;
/// - a stale or malformed age on a REPLAYED row only fills an empty pin at `staleFixPinRSSI`
///   (`staleObserverPinFill`), like ingestHistory, so a later located sighting at any real RSSI
///   takes it back;
/// - a stale or malformed age on a LIVE row seeds NOTHING. The live ingest refused that fix
///   (`wireObserverCoord`) and the map and dossier gate refuses it as well
///   (`liveWireObserverFixIsCurrent`), so after a relaunch the row shows what it showed before,
///   not the phone's old position as a pin.
/// A drone row never seeds from the wire: its wire coordinate is the aircraft.
/// `replayed` is `Detection.isHistory`, the flag the map and dossier gate read; the checkpoint
/// persists it as "hist".
/// TWIN: Android `checkpointObserverPin` in AcabBleManager.kt: same arms, same answers, same
/// Int16 peak clamp, and 0,0 is no pair on either side. Android's replay flag is `offline`, and
/// its wire arm refuses 0,0 through `validCoord`, where `Detection.coordinate` drops it here.
func checkpointObserverPin(type: DeviceType, pairLat: Double?, pairLon: Double?, peak: Int?,
                           wire: CLLocationCoordinate2D?, rssi: Int, gpsAgeSec: Int?,
                           replayed: Bool, existingCoordinate: CLLocationCoordinate2D?,
                           existingRSSI: Int?)
    -> (coordinate: CLLocationCoordinate2D, rssi: Int)? {
    if let peak, let pairLat, let pairLon, !(pairLat == 0 && pairLon == 0) {
        let pair = CLLocationCoordinate2D(latitude: pairLat, longitude: pairLon)
        if CLLocationCoordinate2DIsValid(pair) {
            // The Int16 range, as Android clamps `_crssi`, so a corrupt peak ranks alike on both.
            let peak = min(32_767, max(-32_768, peak))
            return strongestLocatedSampleShouldReplace(bestRSSI: existingRSSI, candidateRSSI: peak)
                ? (pair, peak) : nil
        }
    }
    guard type != .drone, let wire else { return nil }
    switch replayPinContest(gpsAgeSec: gpsAgeSec) {
    case .ranked:
        guard CLLocationCoordinate2DIsValid(wire),
              strongestLocatedSampleShouldReplace(bestRSSI: existingRSSI,
                                                   candidateRSSI: rssi) else { return nil }
        return (wire, rssi)
    case .floor:
        guard replayed else { return nil }
        return staleObserverPinFill(existingCoordinate: existingCoordinate, candidate: wire)
    }
}

/// The shipped peakless pair a checkpoint row keeps after its restore, or nil. iOS ONLY: this is
/// legacy data, because every iOS build before `bestRssi` wrote StoredRow lat/lon with no peak,
/// and Android never persisted a pair before `_crssi`, so it has no such row. Pure, so
/// MapPinRulesTests pins it; restoreObserverPin writes exactly what this returns.
///
/// `checkpointObserverPin` refuses such a pair as a pin, and that stays true: the kept pair is
/// never ranked and never drawn (the map and the dossier read only `capturedLoc`). But the
/// shipped build exported that pair as approx_lat/lon, and on a live row it is usually a genuine
/// CoreLocation fix, so dropping it would erase evidence from disk at the first checkpoint. It is
/// therefore kept whether or not the row also holds a pin: a pin outranks it in the one place it
/// is read (`CSVRowInput.approxCoordinate`, pin first), so keeping it beside one changes no export
/// and draws nothing, while dropping it would destroy what a shipped build recorded, which is the
/// single outcome this rule exists to prevent.
///
/// Two shapes carry the same pair. `pairLat`/`pairLon` WITHOUT a peak is the shipped row as it was
/// written. `keptLat`/`keptLon` is that pair already preserved beside a pin by a later checkpoint
/// (`checkpointObserverPairToStore`), and it wins when both are present, because then lat/lon is
/// the pin. A pair that has a peak belongs to the paired arm, and 0,0 or an unmappable pair is no
/// pair, as there.
///
/// WHAT THE KEPT PAIR FAILS TO INVALIDATE ON. It never ages. It does not know its provenance (a
/// phone fix, an unqualified board fix from a first replayed filing, or before v2.0.4 a drone's
/// aircraft position). Nothing refreshes or replaces it: not a later sighting that wins no pin,
/// and since it now survives beside a pin, not a pin either. Those are the limits the shipped
/// export already had, and they stay harmless because a row holding a pin exports the pin. What
/// DOES retire it is the row itself leaving: evictKey, and every path that clears `capturedLoc`
/// with it (resetDetectionState, which Clear log and exitDemo run, and the demo seed).
func legacyObserverPairToKeep(pairLat: Double?, pairLon: Double?, pairHasPeak: Bool,
                              keptLat: Double?, keptLon: Double?) -> CLLocationCoordinate2D? {
    let carried: (lat: Double, lon: Double)?
    if let keptLat, let keptLon { carried = (keptLat, keptLon) }
    else if !pairHasPeak, let pairLat, let pairLon { carried = (pairLat, pairLon) }
    else { carried = nil }
    guard let carried, !(carried.lat == 0 && carried.lon == 0) else { return nil }
    let pair = CLLocationCoordinate2D(latitude: carried.lat, longitude: carried.lon)
    return CLLocationCoordinate2DIsValid(pair) ? pair : nil
}

/// What a checkpoint row stores for one id: the pin in StoredRow lat, lon and bestRssi, and a kept
/// legacy pair (`legacyObserverPairToKeep`) beside it in keptLat, keptLon. A real pin writes its
/// coordinate WITH its peak, so it restores through the paired arm, and the pair rides along in
/// the kept fields, so winning a pin no longer erases what a shipped build recorded. With no pin,
/// the pair is written back into lat/lon as it came, WITHOUT a peak: that is the shape every
/// shipped build wrote, so the next restore refuses it as a pin and keeps it again, and an older
/// build still finds it where it has always been. With neither, nothing is stored. iOS only;
/// Android's persistDetections has no legacy pair to write.
func checkpointObserverPairToStore(pin: CLLocationCoordinate2D?, pinRSSI: Int?,
                                   legacyPair: CLLocationCoordinate2D?)
    -> (lat: Double?, lon: Double?, peak: Int?, keptLat: Double?, keptLon: Double?) {
    if let pin {
        return (pin.latitude, pin.longitude, pinRSSI, legacyPair?.latitude, legacyPair?.longitude)
    }
    return (legacyPair?.latitude, legacyPair?.longitude, nil, nil, nil)
}

/// A 50-meter place mute needs a fix whose uncertainty is no larger than the geofence itself.
/// Core Location uses a negative horizontalAccuracy for an invalid fix, and a cached fix may be
/// current in time while still being far too imprecise to claim that the phone is inside 50 m.
func locationFixSupportsHere(_ timestamp: Date?, horizontalAccuracy: Double, now: Date,
                             maxAge: TimeInterval = currentLocationFixMaxAge,
                             maxAccuracy: Double = hereMuteRadiusMeters) -> Bool {
    locationFixIsCurrent(timestamp, now: now, maxAge: maxAge)
        && horizontalAccuracy.isFinite
        && horizontalAccuracy >= 0
        && horizontalAccuracy <= maxAccuracy
}

/// Widest fix an observer pin or the board's lat/lon uplink accepts, in meters. The first fix
/// Core Location hands back after startUpdatingLocation can be a coarse cell or Wi-Fi estimate,
/// and pinned it would put a detection somewhere the phone never was.
/// TWIN: OBSERVER_FIX_MAX_ACCURACY_M (250f) in AcabBleManager.kt.
let observerFixMaxAccuracyMeters: Double = 250

/// The observer twin of locationFixSupportsHere: the same current-fix age rule, a valid accuracy
/// (Core Location marks an invalid fix with a negative horizontalAccuracy) and no wider than
/// observerFixMaxAccuracyMeters. freshCoord goes through it, so every observer pin and the board
/// uplink (sendPhoneLocation) does. TWIN: locationFixSupportsObserver in AcabBleManager.kt.
func locationFixSupportsObserver(_ timestamp: Date?, horizontalAccuracy: Double, now: Date,
                                 maxAge: TimeInterval = currentLocationFixMaxAge,
                                 maxAccuracy: Double = observerFixMaxAccuracyMeters) -> Bool {
    locationFixSupportsHere(timestamp, horizontalAccuracy: horizontalAccuracy, now: now,
                            maxAge: maxAge, maxAccuracy: maxAccuracy)
}

/// Reconcile any authoritative managed list, not just an empty-list clear. A failed nonempty
/// write otherwise remains wrong for the rest of a still-connected session. An empty phone is
/// intentionally non-authoritative unless it carries an explicit pending clear, preserving rules
/// created by another phone.
enum BoardListSyncAction: Equatable { case none, pushList, pushClear, acknowledgeClear }

func boardListSyncAction(localCount: Int, boardCount: Int?,
                         clearPending: Bool) -> BoardListSyncAction {
    if localCount > 0 {
        return boardCount == localCount ? .none : .pushList
    }
    guard clearPending else { return .none }
    return boardCount == 0 ? .acknowledgeClear : .pushClear
}

/// Number of board rules that cannot be represented by this phone's local list. The protocol
/// exposes only a count, not the MACs, so a secondary phone can disclose these rules but cannot
/// identify or edit them individually.
func unrepresentedBoardRuleCount(boardCount: Int, localBoardBackedCount: Int) -> Int {
    max(0, boardCount - localBoardBackedCount)
}

/// A Live Activity is a real system surface, so sample data must never start one. Outside the
/// sample tour it also requires both the encrypted Detections subscription and Location
/// authorization. Location keeps the process resident across ordinary background periods;
/// starting without it is what leaves a disconnected activity stuck on "Reconnecting" after iOS
/// suspends the grace timer.
func liveModeCanRun(hasReadySession: Bool, isDemoMode: Bool,
                    locationAuthorized: Bool) -> Bool {
    !isDemoMode && hasReadySession && locationAuthorized
}

/// Live Mode may wait on Location, but it never owns the permission prompt itself. The first real
/// connection offers Location in the post-connect checklist, and later users can choose Enable
/// Location under Beacon. Keeping the permission action outside reconciliation prevents a default preference,
/// cold launch, or reconnect from raising a system sheet without current explanatory copy.
func liveModeShouldWaitForLocation(hasReadySession: Bool, isDemoMode: Bool,
                                   locationAuthorized: Bool) -> Bool {
    hasReadySession && !isDemoMode && !locationAuthorized
}

func automaticLiveModeCanRun(hasReadySession: Bool, isDemoMode: Bool,
                              locationAuthorized: Bool,
                              firstRunOnboardingActive: Bool) -> Bool {
    !firstRunOnboardingActive
        && liveModeCanRun(hasReadySession: hasReadySession, isDemoMode: isDemoMode,
                          locationAuthorized: locationAuthorized)
}

enum BeaconConnectionFailure: Equatable {
    case timeout
    case transport
    case securePairing
    case missingService
    /// The ACAB service answered without a required characteristic ("detections", "config", or
    /// both joined with " + ").
    case missingChannel(String)
    /// Service or characteristic discovery itself failed.
    case secureServiceDiscovery
    case secureChannelDiscovery
}

/// One diagnosis per failure path, naming the board being connected (`kind`, the target's kind;
/// nil reads as beacon). The second-phone pairing window stays out of these sentences because an
/// ordinary timeout or radio error is not evidence that another phone owns the board; it is a
/// separate conditional note under the hint (showsPairWindowNote). Each arm is one
/// template literal so check-signature-drift.py can read it. iOS causes differ from Android's
/// (its connect-failure hints in AcabBleManager.kt), so the two sets are not byte twins, but they
/// share the nouns, the lowercase-first form and the platform pairing words.
func beaconConnectionRecovery(_ failure: BeaconConnectionFailure, kind: BoardKind?) -> String {
    switch failure {
    case .timeout:
        return renderBoardCopy("the connection timed out. keep the {noun} powered on and nearby, then scan again.", kind)
    case .transport:
        return renderBoardCopy("the {noun} could not connect. keep it powered on and nearby, then scan again.", kind)
    case .securePairing:
        #if targetEnvironment(macCatalyst)
        return renderBoardCopy("secure pairing did not finish. scan again, click your {noun}, then accept {os_pairing_request} if it appears.", kind)
        #else
        return renderBoardCopy("secure pairing did not finish. scan again, tap your {noun}, then accept {os_pairing_request} if it appears.", kind)
        #endif
    case .missingService:
        return renderBoardCopy("this does not appear to be a compatible {noun}. check its firmware, then scan again.", kind)
    case .missingChannel(let missing):
        return renderBoardCopy("this {noun} is missing its {channel} channel, so it cannot report to the app. check its firmware, then scan again.", kind)
            .replacingOccurrences(of: "{channel}", with: missing)
    case .secureServiceDiscovery:
        return renderBoardCopy("the {noun}'s secure service could not be discovered. reconnect and try again.", kind)
    case .secureChannelDiscovery:
        return renderBoardCopy("the {noun}'s secure channels could not be discovered. reconnect and try again.", kind)
    }
}

/// Where a connect attempt stopped, in four words both apps share. The stage of a hint decides
/// whether the second-phone pairing note shows under it (showsPairWindowNote). The platforms'
/// failure causes differ, so each app maps its own causes onto these stages; the stages and the
/// predicate are the twin. TWIN: Android ConnectFailureStage (AcabBleManager.kt).
enum ConnectFailureStage: Equatable, CaseIterable {
    /// No usable link: the connect timed out or the radio refused it.
    case link
    /// The link came up, but bonding and encryption did not finish before the session was ready.
    case pairing
    /// The board answered, but its ACAB service or channels were missing or could not be
    /// discovered.
    case profile
    /// The encrypted Detections subscription succeeded, then the session's own setup failed: the
    /// buffer-key store, the offline-history handshake, or a clear-log reply.
    case secureSetup
}

/// The stage of each iOS failure cause. The four profile causes (a missing service or channel,
/// and the two secure discovery failures) are `.profile`: they report a problem with the board's
/// own service, not a refused phone.
func connectFailureStage(_ failure: BeaconConnectionFailure) -> ConnectFailureStage {
    switch failure {
    case .timeout, .transport:
        return .link
    case .securePairing:
        return .pairing
    case .missingService, .missingChannel, .secureServiceDiscovery, .secureChannelDiscovery:
        return .profile
    }
}

/// Does the "already paired to another phone?" note belong under a hint from this stage? Only
/// where a second phone's pairing can be the cause. A board that already has an owner turns a new
/// phone away outside its two-minute window (acabPairAdmit in the firmware's pair_window.h): the
/// phone then sees a connect that times out or fails (`.link`), or a link that drops before
/// secure pairing finishes (`.pairing`). A board that answered with a wrong profile, or a session
/// that was already encrypted and bonded, did not refuse this phone, so the note would send the
/// user to power-cycle for nothing.
/// TWIN: Android showsPairWindowNote (AcabBleManager.kt). The contract is this case list: true
/// for `.link` and `.pairing`, false for `.profile` and `.secureSetup`.
func showsPairWindowNote(for stage: ConnectFailureStage) -> Bool {
    switch stage {
    case .link, .pairing:
        return true
    case .profile, .secureSetup:
        return false
    }
}

/// A connect-failure hint as BLEManager.connectHint publishes it: the sentence the connect screen
/// shows, and the stage it diagnoses. ConnectView's connectionFailurePanel passes the stage to
/// showsPairWindowNote to decide the note under the sentence. One value, so the two cannot
/// disagree.
struct ConnectHint: Equatable {
    let text: String
    let stage: ConnectFailureStage

    /// The hint for one BeaconConnectionFailure, naming `kind` (the target's; nil reads as
    /// beacon).
    static func failure(_ failure: BeaconConnectionFailure, kind: BoardKind?) -> ConnectHint {
        ConnectHint(text: beaconConnectionRecovery(failure, kind: kind),
                    stage: connectFailureStage(failure))
    }

    /// A failure after the encrypted subscription succeeded (`.secureSetup`). Its sentence is
    /// fixed text, not a per-kind template.
    static func secureSetup(_ text: String) -> ConnectHint {
        ConnectHint(text: text, stage: .secureSetup)
    }
}

func demoEntryNeedsScanCancellation(isScanning: Bool, scanDeferred: Bool) -> Bool {
    isScanning || scanDeferred
}

let secureReadinessTimeoutInterval: TimeInterval = 45

func secureReadinessTimeoutApplies(expectedID: UUID, currentID: UUID?,
                                   sessionReady: Bool, isDemoMode: Bool) -> Bool {
    !sessionReady && !isDemoMode && currentID == expectedID
}

func liveRowIsNearby(_ lastSeen: Date?, now: Date, isDemoMode: Bool) -> Bool {
    isDemoMode || lastSeenIsNearby(lastSeen, now: now)
}

/// A wire row typed `.watched` is historical evidence of how the board classified it at capture
/// time, not a permanent bypass. Only the current watchlist outranks a current mute.
/// Both tests are Detection.isListed(in:), so a row with an id is judged by that id as well as by
/// its address. publishDetections, recomputeLiveCounts and the widget summary run this up to the
/// 5,000-row cap on main: it reads only strings Detection stored at decode and allocates nothing.
/// TWIN: activeProjectionIncludes in AcabBleManager.kt.
func activeProjectionIncludes(_ d: Detection, watched: ListEntries,
                              activeIgnored: ListEntries) -> Bool {
    d.isListed(in: watched) || !d.isListed(in: activeIgnored)
}

/// A map estimate moves only for a strictly stronger sample that actually carried a usable
/// observer coordinate. The coordinate-presence gate lives at the caller so a loud sighting with
/// no fix can never raise this baseline and prevent a later, weaker-but-located sample from being
/// mapped. Equality retains the earlier coordinate, avoiding pin churn on repeated RSSI values.
func strongestLocatedSampleShouldReplace(bestRSSI: Int?, candidateRSSI: Int) -> Bool {
    bestRSSI.map { candidateRSSI > $0 } ?? true
}

/// Sample-mode managed-list edits are a preview only. Centralizing the boundary keeps bulk and
/// single-row paths from accidentally persisting or scheduling a board write through a helper.
func managedListWritesAllowed(isDemoMode: Bool) -> Bool { !isDemoMode }

/// The two protected managed-list files share one failure/retry policy. Kept outside BLEManager so
/// the pending-state transition can be exercised without constructing a manager that reads the
/// simulator's real Application Support directory.
enum ManagedListKind: Hashable { case ignored, watched }

struct ManagedListPersistenceState {
    private(set) var pending: Set<ManagedListKind> = []

    mutating func record(_ kind: ManagedListKind, succeeded: Bool) {
        if succeeded { pending.remove(kind) }
        else { pending.insert(kind) }
    }

    var hasPendingWrites: Bool { !pending.isEmpty }
    func needsRetry(_ kind: ManagedListKind) -> Bool { pending.contains(kind) }
}

/// Encode and perform the protected write as one success/failure operation. The injected writer is
/// the test seam and, in production, includes both the atomic file write and the backup-exclusion
/// attribute: either step failing means the privacy-preserving save is not complete.
func performProtectedManagedListWrite<T: Encodable>(
    _ value: T, to url: URL?,
    writer: (Data, URL) throws -> Void
) -> Bool {
    guard let url, let data = try? JSONEncoder().encode(value) else { return false }
    do {
        try writer(data, url)
        return true
    } catch {
        return false
    }
}

struct LegacyManagedListMigration<Value> {
    let value: Value
    let protectedWriteSucceeded: Bool
}

/// Decode a legacy UserDefaults value and attempt its protected replacement. The caller receives
/// the list even when the write fails so it remains usable for this session, but the legacy removal
/// callback runs ONLY after durable protected persistence succeeds.
func migrateLegacyManagedList<T: Decodable>(
    _ type: T.Type, data: Data?,
    persistProtected: (T) -> Bool,
    removeLegacy: () -> Void
) -> LegacyManagedListMigration<T>? {
    guard let data, let value = try? JSONDecoder().decode(type, from: data) else { return nil }
    let saved = persistProtected(value)
    if saved { removeLegacy() }
    return LegacyManagedListMigration(value: value, protectedWriteSucceeded: saved)
}

/// A protected managed-list file can exist even though its first migration did not finish: the
/// atomic data write may land and the following backup-exclusion attribute may fail. On the next
/// launch that valid file wins as the source of truth, but the legacy UserDefaults copy must not be
/// forgotten. Re-write the loaded value through the complete protection + exclusion operation and
/// scrub the legacy copy only after that whole operation succeeds.
@discardableResult
func reconcileLegacyManagedListAfterProtectedLoad<T>(
    _ value: T, legacyPresent: Bool,
    persistProtected: (T) -> Bool,
    removeLegacy: () -> Void
) -> Bool {
    guard legacyPresent else { return true }
    let saved = persistProtected(value)
    if saved { removeLegacy() }
    return saved
}

/// One synchronous deletion attempt with outcome-based semantics. A file that is already absent is
/// success; a remove call is success only once absence is confirmed. The second check also handles
/// an API that reports an error after actually unlinking the file without keeping a privacy promise
/// pending forever.
func performConfirmedPersistedDetectionDeletion(
    fileExists: () -> Bool,
    remove: () throws -> Void
) -> Bool {
    guard fileExists() else { return true }
    do { try remove() } catch { return !fileExists() }
    return !fileExists()
}

/// Move an unreadable detections file out of the next checkpoint's way, to
/// "<name>.unreadable-<epoch ms>" beside it, never onto an existing file (a taken name gets a
/// "-1", "-2" suffix, and moveItem itself refuses an existing target). Returns the kept URL, or nil
/// when the rename failed, which leaves the file where it was. No automatic sweep touches these;
/// only Clear Log deletes them (deletePersistedLogFiles): evidence this build could not read, kept
/// for a later one, but it still holds MACs and GPS, so the user's own delete covers it.
/// TWIN: setAsideUnreadableLog in AcabBleManager.kt.
func setAsideUnreadableLog(_ store: URL, now: Date) -> URL? {
    let dir = store.deletingLastPathComponent()
    let name = "\(store.lastPathComponent).unreadable-\(Int64(now.timeIntervalSince1970 * 1000))"
    var kept = dir.appendingPathComponent(name)
    var n = 0
    while FileManager.default.fileExists(atPath: kept.path) {
        n += 1
        kept = dir.appendingPathComponent("\(name)-\(n)")
    }
    return (try? FileManager.default.moveItem(at: store, to: kept)) != nil ? kept : nil
}

/// Clear Log's file half: delete `store` and every file setAsideUnreadableLog kept beside it. True
/// only on confirmed absence of all of them. Caller serializes on persistQueue. TWIN:
/// deletePersistedLogFiles in AcabBleManager.kt, which also deletes its checkpoint staging file
/// (iOS has none of its own: the .atomic write stages and swaps it).
func deletePersistedLogFiles(_ store: URL) -> Bool {
    let fm = FileManager.default
    let prefix = "\(store.lastPathComponent).unreadable-"
    func files() -> [URL] {
        [store] + ((try? fm.contentsOfDirectory(at: store.deletingLastPathComponent(),
                                                includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix(prefix) }
    }
    return performConfirmedPersistedDetectionDeletion(
        fileExists: { files().contains { fm.fileExists(atPath: $0.path) } },
        remove: {
            for f in files() where fm.fileExists(atPath: f.path) { try fm.removeItem(at: f) }
        })
}

func persistedDetectionLoadAllowed(clearPending: Bool) -> Bool { !clearPending }

/// What one attempt to read a protected file (the mute list, the watch list, the detections
/// store) says about it. Only `absent` may load as empty. `unreadable` is a file that is there and
/// cannot be opened now, and calling that one empty lets the next save replace it.
enum ProtectedFileState: Equatable { case absent, unreadable, readable }

/// Decided from the read's own error, so no second call has to agree with it: "no such file" is
/// absent, every other failure is a file that is there. `attempt` is the read, and the test seam.
/// Pure, so PersistenceSafetyTests pins it without a locked screen.
func protectedFileState(reading attempt: () throws -> Void) -> ProtectedFileState {
    do {
        try attempt()
        return .readable
    } catch {
        let e = error as NSError
        let missing = e.domain == NSCocoaErrorDomain
            ? e.code == NSFileReadNoSuchFileError || e.code == NSFileNoSuchFileError
            : e.domain == NSPOSIXErrorDomain && e.code == Int(ENOENT)
        return missing ? .absent : .unreadable
    }
}

/// What a detections checkpoint does once the demo and Clear-tombstone refusals have passed,
/// decided before the whole-store snapshot is paid for. Pure, so PersistenceSafetyTests pins the
/// order without touching disk.
enum DetectionCheckpointStep: Equatable {
    /// The launch load has not landed, so the store is not the whole log yet: a write now would
    /// replace the file with the few live rows heard first. Refused; the caller re-runs one
    /// checkpoint when the load lands.
    case refuseUntilLoaded
    /// Empty store: never overwrite a file with nothing (the confirmed Clear is the only delete).
    case keepFile
    /// The store has not changed since the last write that landed: the file already holds it.
    case alreadySaved
    case write
}

func detectionCheckpointStep(loadPending: Bool, storeIsEmpty: Bool,
                             revision: UInt64, savedRevision: UInt64) -> DetectionCheckpointStep {
    if loadPending { return .refuseUntilLoaded }
    if storeIsEmpty { return .keepFile }
    return revision == savedRevision ? .alreadySaved : .write
}

/// The live checkpoint's next step: nil = write now; otherwise re-arm the timer for that many
/// seconds. A write still in flight re-arms (at least 1 s out) instead of dropping the checkpoint:
/// the live path has no trailing write of its own until disconnect or background, so rows filed
/// after the in-flight snapshot would otherwise stay RAM-only. Pure, so PersistenceSafetyTests
/// pins it.
func liveCheckpointDelay(elapsed: TimeInterval, interval: TimeInterval,
                         writeInFlight: Bool) -> TimeInterval? {
    elapsed >= interval && !writeInFlight ? nil : max(1, interval - elapsed)
}

enum PersistedDetectionClearCommit: Equatable {
    case durableTombstone
    case confirmedDeletion
    case unavailable
}

/// The temp files that Log exports and contribution shares leave in `temporaryDirectory`, and the
/// two bounds on how long they live: the real "Clear log" deletes every one of them, and a launch
/// sweep deletes any older than `maxAge`. They are not deleted as soon as the share sheet closes,
/// because a receiving activity (Mail draft, AirDrop, a file provider) can still read the URL
/// after our callback returns. Without these bounds a Clear left full copies of the history
/// (MACs, phone GPS, times) behind until iOS reclaimed tmp.
///
/// PRECISE BY NAME, NEVER A BLANKET WIPE OF tmp. Other code stages files there: the nRF DFU leg
/// writes a loose `beacon-nrf-dfu-<version>-<UUID>.zip` (BLEManager+NrfDFU), and NordicDFU may use
/// tmp itself. So an entry qualifies only as:
///  - a directory named by a UUID, directly under the root, that is non-empty and holds ONLY leaf
///    names this app's export writers produce (`writeDetections`, ContributeView's file share), or
///  - (launch sweep only) a loose contribution photo file: `beacons-observation-<UUID>.jpg` or
///    `beacons-photo-source-<UUID>`. Clear leaves these alone: they are the photo a live
///    contribution flow may still hold, not detection history.
/// A UUID directory with any foreign or half-written entry is skipped rather than guessed at.
///
/// Android twin: android/app/src/main/java/tech/acab/app/ui/ExportCache.kt sweepExportPackages
/// (clearLog deletes every UUID package inside the log-exports and contribution-shares cache dirs,
/// keeping the two family dirs; a startup sweep uses the same 1-hour age).
enum ExportTempCache {
    /// Launch-sweep age bound. Identical on Android (ExportCache.kt).
    static let maxAge: TimeInterval = 60 * 60

    /// Leaf names inside a per-share UUID directory. ContributeView writes these exact names, so
    /// renaming one there without updating it here would strand the files past Clear.
    static let contributionCSVLeaf = "beacons-observation.csv"
    static let contributionPhotoLeaf = "beacons-observation.jpg"
    static let logExportPrefix = "acab-detections"   // + optional "-<category slug>" + .csv/.gpx

    static func isExportLeaf(_ name: String) -> Bool {
        if name == contributionCSVLeaf || name == contributionPhotoLeaf { return true }
        guard name.hasPrefix(logExportPrefix),
              name.hasSuffix(".csv") || name.hasSuffix(".gpx") else { return false }
        let stem = name.dropFirst(logExportPrefix.count).dropLast(4)
        return stem.isEmpty || stem.hasPrefix("-")
    }

    /// Loose (root-level) contribution photo files: ContributeView's loadPhoto output and the
    /// picker's private source copy.
    static func isLooseContributionFile(_ name: String) -> Bool {
        for (prefix, suffix) in [("beacons-observation-", ".jpg"), ("beacons-photo-source-", "")] {
            guard name.hasPrefix(prefix), name.hasSuffix(suffix) else { continue }
            let middle = name.dropFirst(prefix.count).dropLast(suffix.count)
            if UUID(uuidString: String(middle)) != nil { return true }
        }
        return false
    }

    /// Deletes the qualifying entries under `root` and returns what it removed. `olderThan: nil`
    /// is the Clear-log form (every export dir, regardless of age, and no loose photos); a value is
    /// the launch-sweep form (export dirs and loose photos whose NEWEST modification date is older
    /// than that). Pure over the directory it is given, so tests run it on a temp dir they own.
    /// Does file I/O: never call it on the main thread or a hot path.
    @discardableResult
    static func sweep(root: URL, olderThan age: TimeInterval?, now: Date = Date(),
                      fileManager fm: FileManager = .default) -> [URL] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .contentModificationDateKey]
        guard let entries = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: keys)
        else { return [] }
        func mtime(_ url: URL) -> Date {
            (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
        }
        func isOld(_ newest: Date) -> Bool {
            guard let age else { return true }
            return now.timeIntervalSince(newest) > age
        }
        var removed: [URL] = []
        for entry in entries {
            let name = entry.lastPathComponent
            let isDir = (try? entry.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            if isDir {
                guard UUID(uuidString: name) != nil,
                      let children = try? fm.contentsOfDirectory(at: entry,
                                                                 includingPropertiesForKeys: keys),
                      !children.isEmpty,
                      children.allSatisfy({ isExportLeaf($0.lastPathComponent) }) else { continue }
                let newest = ([entry] + children).map(mtime).max() ?? .distantPast
                guard isOld(newest) else { continue }
                if (try? fm.removeItem(at: entry)) != nil { removed.append(entry) }
            } else if age != nil, isLooseContributionFile(name), isOld(mtime(entry)) {
                if (try? fm.removeItem(at: entry)) != nil { removed.append(entry) }
            }
        }
        return removed
    }
}

/// A real clear may transition the visible store only after one of two durable boundaries: either
/// its write-ahead tombstone is confirmed flushed, or the condemned file is already confirmed
/// absent. If both operations fail, keeping the rows visible makes the failed action honest and
/// avoids reporting a clear that could resurrect after process death.
func preparePersistedDetectionClear(
    armTombstone: () -> Bool,
    deleteSynchronously: () -> Bool
) -> PersistedDetectionClearCommit {
    if armTombstone() { return .durableTombstone }
    return deleteSynchronously() ? .confirmedDeletion : .unavailable
}

/// Process-death-safe intent for Clear Log. UserDefaults is used rather than process memory so a
/// kill between the user's tap and the serialized file deletion turns into a retry on next launch.
/// synchronize() is intentional at this one destructive write-ahead boundary: the delete must not
/// begin while its recovery intent is only queued in cfprefsd.
struct PersistedDetectionClearTombstone {
    static let key = "acab.detections.clearPending"
    let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    var isPending: Bool { defaults.bool(forKey: Self.key) }

    @discardableResult
    func arm() -> Bool {
        defaults.set(true, forKey: Self.key)
        let synchronized = defaults.synchronize()
        return synchronized && defaults.bool(forKey: Self.key)
    }

    /// Retire only after confirmed file absence. If the preferences flush fails, restore the
    /// in-process flag and keep retrying; otherwise a new checkpoint could land under a tombstone
    /// that reappears after process death and be erased on the next launch.
    @discardableResult
    func retire() -> Bool {
        defaults.removeObject(forKey: Self.key)
        guard defaults.synchronize(), !defaults.bool(forKey: Self.key) else {
            defaults.set(true, forKey: Self.key)
            _ = defaults.synchronize()
            return false
        }
        return true
    }
}

/// Every asynchronous persisted-log load gets a unique token. A real Clear invalidates the token
/// before deleting the file, so an already-decoded batch queued on main cannot resurrect evidence.
/// Starting another load also supersedes older work (notably the launch load versus exitDemo()).
struct PersistedDetectionLoadGate {
    private var generation: UInt64 = 0

    mutating func beginLoad() -> UInt64 {
        generation &+= 1
        return generation
    }

    mutating func invalidate() { generation &+= 1 }
    func accepts(_ token: UInt64) -> Bool { token == generation }
}

/// Phone-owned settings shown during the sample tour. Keeping the preview in a value type makes
/// it impossible for a sample toggle to reach App Group defaults, UserDefaults, ActivityKit, or a
/// permission request. The real values are copied in only to make the preview feel familiar; the
/// copy is discarded at exit rather than written back.
struct SamplePhoneSettings: Equatable {
    var liveModeWanted: Bool
    var redactLockScreen: Bool
    var notificationTypes: Set<Int>

    func notificationEnabled(_ rawValue: Int) -> Bool {
        notificationTypes.contains(rawValue)
    }

    mutating func setNotification(_ enabled: Bool, rawValue: Int) {
        if enabled { notificationTypes.insert(rawValue) }
        else { notificationTypes.remove(rawValue) }
    }
}

enum DetectionLogClearAction: Equatable { case sampleMemoryOnly, memoryAndDisk }

/// Clear on sample data is deliberately an in-memory preview action. The persisted evidence log
/// is reloaded on exit and may only be deleted by the confirmed real-log path.
func detectionLogClearAction(isDemoMode: Bool) -> DetectionLogClearAction {
    isDemoMode ? .sampleMemoryOnly : .memoryAndDisk
}

/// Seen-watermark changes are useful while exploring the sample log, but they must not mark the
/// user's retained detections seen in UserDefaults.
func seenWatermarkWritesAllowed(isDemoMode: Bool) -> Bool { !isDemoMode }

/// The sample log's one "new" baseline: the rows the seed flags `"new": true` read New, the rest
/// read seen. `isUnseen` compares `first > watermark` on the live axis, so a flagged row stamped at
/// `seededAt` sits above the watermark (`seededAt - 1 s`) and an unflagged row stamped at
/// `seededAt - 2 s` sits below it. The 2 s shift is invisible: sample Last seen reads "now" and a
/// First seen under 5 s reads "now". TWIN: Android AcabBleManager `sampleFirstSeenMs` /
/// `sampleSeenWatermarkMs` (the same offsets in milliseconds).
func sampleFirstSeen(flaggedNew: Bool, seededAt: Date) -> Date {
    flaggedNew ? seededAt : seededAt.addingTimeInterval(-2)
}

/// The in-memory seen watermark the sample seed drops between its flagged and unflagged rows
/// (see `sampleFirstSeen`). TWIN: Android `sampleSeenWatermarkMs`.
func sampleSeenWatermark(seededAt: Date) -> Date { seededAt.addingTimeInterval(-1) }

/// The six sample detections, as the wire JSON a board would send. One sample per category the
/// Status strip, the Log tools menu, and Map chips all show: ALPR, DRONE, BODY CAM, TRACKER,
/// GLASSES, and Network camera. Exactly six, so the demo status "total" matches the seed count and
/// lines up with the Android tour's seed set (TWIN: Android AcabBleManager `DEMO_SAMPLE_ROWS`). A
/// function rather than a global `let`, so the `[String: Any]` rows raise no Sendable warning.
func demoSampleRows() -> [[String: Any]] {
    [
        // Wire values are the firmware's own, to the same standard as the netcam row below.
        // A BLE advert whose name trips the loose "Flock" prefix (flock_signatures.h's
        // FLOCK_NAME_PREFIX entry) AND carries mfg 0x09C8 lands on flock_detect.cpp's
        // `(nm == NM_LITERAL || mfgHit) ? 80 : 70` arm, so: s=0 SRC_BLE, meth=2 M_NAME,
        // c=80, cid=0x09C8 (the only ID in FLOCK_MFG_IDS, and what earns the 80 over 70).
        // This row used to read meth=1/c=95, which no board can put on the wire three times
        // over: 95 is above the ALPR ceiling of 88 (the WiFi SSID arm), both OUI arms ride
        // at 65 (BLE) and 68 (WiFi), and the name arm returns BEFORE the OUI arm, so a
        // device broadcasting "FlockSafety" can never be reported as an OUI hit at all.
        // The twin row in Android AcabBleManager carries the same values.
        ["t": 1, "s": 0, "meth": 2, "c": 80, "mac": "AC:AB:00:7F:2A:10", "rssi": -54,
         "name": "FlockSafety", "cid": 2504, "lat": 37.7799, "lon": -122.4202,
         "n": 12, "new": true],
        ["t": 4, "s": 2, "meth": 7, "c": 99, "mac": "DA:7E:E0:44:21:09", "rssi": -61,
         "id": "1581F4FED0A2B7", "lat": 37.7816, "lon": -122.4169,
         "plat": 37.7821, "plon": -122.4151, "alt": 84, "n": 1, "new": true],
        // The body cam row is the firmware's Axon OUI-only arm (axon_detect.cpp, pinned in
        // host-tests test_axon.cpp): an address on Axon's registered 00:25:DF block, s=0
        // SRC_BLE, meth=1 M_OUI, c=75, detail "Axon OUI" verbatim, so bodyCamSignature
        // resolves and the dossier names the signature. -88 dBm is what the owner-verified
        // OUI-only field hits read. It used to carry meth=3 / c=45 and no detail, which no
        // board sends for a body cam, and the dossier then called this LIVE row a replay
        // from the offline buffer (J3). The twin row in Android AcabBleManager carries the
        // same values.
        ["t": 3, "s": 0, "meth": 1, "c": 75, "mac": "00:25:DF:BA:7C:33", "rssi": -88,
         "det": "Axon OUI", "n": 1],
        ["t": 5, "s": 0, "meth": 3, "c": 85, "mac": "4C:00:12:19:AA:BB", "rssi": -72,
         "det": "Apple Find My (offline)", "cid": 76, "lat": 37.7791, "lon": -122.4196, "n": 3],
        // Ray-Ban / Oakley Meta glasses share Meta's BLE company ID with Quest headsets,
        // so this one lands at moderate confidence and says so in the detail.
        ["t": 9, "s": 0, "meth": 3, "c": 60, "mac": "1A:2B:3C:4D:5E:6F", "rssi": -71,
        // VERBATIM from glasses_signatures.h. These seeds must carry the firmware's real
        // strings, not a prettified paraphrase: `maker` parses them, so a paraphrase would
        // demo the OLD behaviour (a row reading "Recording glasses") while real hardware
        // shows the new one. This one resolves to "Meta".
         "det": "Meta: possible recording glasses or Quest",
         "cid": 1422, "lat": 37.7795, "lon": -122.4193, "n": 2, "new": true, "rnd": true],
        // Branded IP-camera OUI seen on the host WiFi (matched by source MAC), so the NETCAM
        // tile and NETWORK CAM map chip both show up on the tour. The MAC is a real Hikvision
        // block, so this row demonstrates the maker-led title end to end. Wire values are the
        // firmware's own: s=1 is SRC_WIFI (netcamClassifyWiFi never emits a BLE source) and
        // c=65 is NETCAM_OUI_CONFIDENCE, the registry tier a validated=0 block lands on; ch=6
        // is 2.4 GHz, the S3 demo board's only band; the twin row in Android AcabBleManager
        // carries the same values.
        ["t": 10, "s": 1, "meth": 1, "c": 65, "mac": "44:19:B6:22:0A:5C", "rssi": -70,
         "det": "Hikvision on wifi", "ch": 6, "lat": 37.7788, "lon": -122.4183, "n": 2, "new": true],
    ]
}

/// Resolve the board-reported detector set for Live Mode. `nil` means Status has not arrived yet,
/// so preserve the historical five-column fallback; an explicit empty list means every detector
/// is off and must stay empty.
func effectiveLiveModeCategories(_ reported: [String]?) -> Set<String> {
    Set(reported ?? [
        WidgetCategory.alpr.rawValue, WidgetCategory.drone.rawValue,
        WidgetCategory.body.rawValue, WidgetCategory.tracker.rawValue,
        WidgetCategory.glasses.rawValue,
    ])
}

/// User-assigned names for specific MACs, shared so `Detection.displayName` can consult them
/// WITHOUT every view having to thread the BLEManager down to the row that draws the label.
///
/// WHY A REGISTRY: a Detection is a value type built from a BLE notify; it has no idea the user
/// starred or muted that MAC. Resolving here means the custom name reaches the log, the dossier,
/// the map pin, the CSV export and notifications from a single place. Rebuilt whenever the watched
/// or ignored list changes, which is rare (a tap), so a plain dictionary is plenty.
/// Keys are the lists' own entries, lowercased: a MAC, or the id key of a row that carries an id.
final class DeviceNames {
    static let shared = DeviceNames()
    private var byMac: [String: String] = [:]
    /// Names under an id rule's or id star's address entry (IgnoredDevice.droneMac,
    /// WatchedDevice.address). Kept apart from `byMac` because they name only rows with no id, as
    /// ListEntries.addresses covers only those: in one map, a star on one body cam would name
    /// every cam on its shared address.
    private var byAddress: [String: String] = [:]
    /// Bumped on every `rebuild`. A cache that derived something from `label(for:)` keys on this
    /// instead of re-resolving every MAC per pass: DetectionLogSearchIndex reuses a row's folded
    /// haystack while the revision it was built under still stands. TWIN: Android
    /// `DeviceNames.revision` in OuiVendors.kt.
    private(set) var revision = 0
    private init() {}
    /// The name on the entry that covers the row, by the rule of Detection.isListed(in:): its id
    /// key first (it names one device), then a MAC entry on its address, then, for a row with no
    /// id, an address entry.
    func label(for d: Detection) -> String? {
        let v = d.idKey.flatMap { byMac[$0] } ?? byMac[d.loweredMac]
            ?? (d.idKey == nil ? byAddress[d.loweredMac] : nil)
        return (v?.isEmpty == false) ? v : nil
    }
    /// Watched wins over ignored if a MAC somehow appears on both (it shouldn't, but the lists
    /// are independent files on disk and a hand-edit could do it).
    func rebuild(watched: [WatchedDevice], ignored: [IgnoredDevice]) {
        var m: [String: String] = [:]
        var a: [String: String] = [:]
        for i in ignored where !i.label.isEmpty {
            m[i.mac.lowercased()] = i.label
            if let droneMac = i.droneMac { a[droneMac] = i.label }
        }
        for w in watched where !w.label.isEmpty {
            m[w.mac.lowercased()] = w.label
            if let address = w.address { a[address] = w.label }
        }
        byMac = m
        byAddress = a
        revision &+= 1
    }
}

/// A device the user has chosen to watch: the board alerts on this exact MAC every
/// time it's seen, even with no built-in signature match. The inverse of IgnoredDevice.
/// `mac` is the list entry, as on IgnoredDevice: a MAC, or the id key of a row that carries an id.
/// The board stores an id key and matches nothing on it: while the row's detector is on it arrives
/// with its own type, and the app is what stars it and lets it outrank a mute. `address` is what
/// keeps an id star reported with the detector off and Desert off.
struct WatchedDevice: Codable, Identifiable, Equatable {
    let mac: String
    var label: String
    /// Only on an id star (a drone, or a body cam sent with its serial): the address the row had
    /// when it was starred. The board is sent it as a second watch entry, so with that detector
    /// off and Desert off the board still reports the device, as `t:8` by address, through the
    /// fallback that serves every MAC star. (Desert runs the classifiers whatever their toggle
    /// says, so with it on the row arrives typed, with its id, and a mute by id applies.) That
    /// fallback does not ask whether a detector is on: with it on, an advert from that address
    /// that no classifier claims raises `t:8` as well, a second row beside the device's own, as a
    /// star on the MAC always did. Two of the board's 256 entries per such star. On the phone it
    /// covers only rows at that address that carry no id (`covers`): the `t:8` row and the
    /// device's frames heard before its id. With the detector off and Desert off the board
    /// cannot tell cams on a shared address apart, so it reports every one of them as that one
    /// watched address, one muted by its serial included: there the star's address outranks that
    /// mute. Optional, so lists stored without it load.
    var address: String? = nil
    var id: String { mac }

    /// Does this star cover the row? Through its own entry, or through its address for a row that
    /// carries no id. TWIN: WatchedDevice.covers in AcabBleManager.kt.
    func covers(_ d: Detection) -> Bool { d.matchesEntry(mac) || d.matchesAddressEntry(address) }
}

/// One-shot summary published when an offline-buffer drain finishes with records to
/// report. Identifiable so a fresh drain re-triggers the banner's transition even if
/// the count is unchanged; the id also lets the banner animate in/out cleanly.
struct OfflineSyncSummary: Identifiable, Equatable {
    let id = UUID()
    let count: Int
    /// Records the board PROMISED ({"hist":"begin","n"}) but never SENT ({"hist":"end","n"}).
    /// Current firmware leaves a notifyCap-blocked row uncommitted in the ring, so this is the
    /// shortfall for the current attempt and a later larger-MTU/corrected attempt may replay it.
    /// The banner still discloses what this phone did not receive now.
    /// ble-protocol.md, "Why the replay check needs all three numbers".
    var unreplayed: Int = 0
}

/// A bounded retry stops radio churn for this connection, but `.deferIncomplete` deliberately
/// does not authorize advancing the durable cursor past a sequence gap.
enum HistoryEndDisposition: Equatable { case complete, retryNow, deferIncomplete }

func historyEndDisposition(received: Int, expected: Int,
                           resyncAttempts: Int, resyncCap: Int,
                           beginSeen: Bool = true) -> HistoryEndDisposition {
    // An equal count is not a complete drain without its begin envelope. In particular, a lost
    // begin followed by end(n: 0) used to finalize the OLD generation after a board-side wipe.
    // Re-request a fresh envelope within the connection budget, then defer to reconnect.
    if !beginSeen { return resyncAttempts < resyncCap ? .retryNow : .deferIncomplete }
    if received == expected { return .complete }
    return resyncAttempts < resyncCap ? .retryNow : .deferIncomplete
}

func historyEnvelopeAuthorizesCheckpoint(beginSeen: Bool) -> Bool { beginSeen }

/// May a replayed record (`stamp`) become the store row whose last-seen is `rowLastSeen`? Only
/// when it is not older. A live row carries fields a replay never has (companyId, det, ch: the
/// board's StoredDet has no room for them), so an older replay filed over a newer live row would
/// blank them and the two apps' CSVs would differ for the same session. A pseudo stamp sits below
/// every real clock reading, so this also keeps an approx record off any live row.
/// TWIN: Android `replayReplacesRow(replayStamp, rowLastSeen)` in AcabBleManager.kt, the same
/// rule; each HistoryReplayPolicy suite pins it.
func replayReplacesRow(stamp: Date, rowLastSeen: Date?) -> Bool {
    guard let rowLastSeen else { return true }
    return stamp >= rowLastSeen
}

let durableBufferKeyByteCount = 32

enum DurableBufferKeyReadResult {
    case found(Data)
    case missing
    /// Covers Keychain access errors, unexpected result types, and corrupt key lengths. These are
    /// deliberately distinct from missing: replacing such an item could strand encrypted evidence.
    case unavailable
}

func durableBufferKeyIsUsable(_ data: Data?) -> Bool {
    guard let data, data.count == durableBufferKeyByteCount else { return false }
    return data.contains { $0 != 0 }
}

/// Resolve a long-lived buffer key without ever exposing a generated-but-uncommitted candidate.
/// `install` returns the value read back from durable storage; in a duplicate-add race that is the
/// persistent winner, which may intentionally differ from this caller's candidate.
func resolveDurableBufferKey(
    read: () -> DurableBufferKeyReadResult,
    generate: () -> Data?,
    install: (Data) -> Data?
) -> Data? {
    switch read() {
    case .found(let existing):
        return durableBufferKeyIsUsable(existing) ? existing : nil
    case .unavailable:
        return nil
    case .missing:
        guard let candidate = generate(), durableBufferKeyIsUsable(candidate),
              let persisted = install(candidate), durableBufferKeyIsUsable(persisted) else {
            return nil
        }
        return persisted
    }
}

enum BufferHandshakeWrite {
    case key, epoch, sync
}

struct BufferHandshakeTransition {
    let next: BufferHandshakeWrite?
    let complete: Bool
    let failed: Bool
}

/// The key write is a security barrier: epoch and sync do not exist until its ACK succeeds.
func bufferHandshakeTransition(completed: BufferHandshakeWrite,
                               success: Bool) -> BufferHandshakeTransition {
    guard success else {
        return BufferHandshakeTransition(next: nil, complete: false, failed: true)
    }
    switch completed {
    case .key:
        return BufferHandshakeTransition(next: .epoch, complete: false, failed: false)
    case .epoch:
        return BufferHandshakeTransition(next: .sync, complete: false, failed: false)
    case .sync:
        return BufferHandshakeTransition(next: nil, complete: true, failed: false)
    }
}

enum PostSyncReadyStep: Equatable {
    case subscribeStatus, subscribeOTA, finishReady
}

/// The readiness channel chain begins only after the sync write's successful response. Keeping
/// this ordering explicit prevents an early Status frame from reconciling settings onto Config
/// while the key transaction is still establishing replay authority.
func postSyncReadyStep(statusAvailable: Bool, statusSettled: Bool,
                       otaAvailable: Bool, otaSettled: Bool) -> PostSyncReadyStep {
    if statusAvailable && !statusSettled { return .subscribeStatus }
    if otaAvailable && !otaSettled { return .subscribeOTA }
    return .finishReady
}

func enqueueBufferControlWrite<T>(_ value: T, into queue: inout [T],
                                  handshakeSuccessor: Bool) {
    // A clear requested while KEY is in flight stays behind EPOCH and SYNC. The same rule makes a
    // second clear wait until the first clear's full rekey completes, so completion ownership can
    // never be overwritten by an interleaved transaction.
    if handshakeSuccessor { queue.insert(value, at: 0) }
    else { queue.append(value) }
}

/// A successful startup SYNC begins an asynchronous Status/OTA readiness chain. Config writes
/// enqueued by a Status reconciliation (or an already-pending clear) must stay parked until that
/// whole chain settles; checking only the in-flight slot makes `enqueueConfigWrite` a back door
/// around the pause.
func configWriteDispatchAllowed(postSyncPaused: Bool, hasInFlight: Bool,
                                hasQueuedWrite: Bool) -> Bool {
    !postSyncPaused && !hasInFlight && hasQueuedWrite
}

func resetBufferControlWriteState<Write, Owner>(queue: inout [Write],
                                                inFlight: inout Write?,
                                                owner: inout Owner?) {
    queue.removeAll()
    inFlight = nil
    owner = nil
}

func callbackBelongsToCurrentSession<Owner: AnyObject, Channel: AnyObject>(
    callbackOwner: Owner, currentOwner: Owner?,
    callbackChannel: Channel, currentChannel: Channel?
) -> Bool {
    callbackOwner === currentOwner && callbackChannel === currentChannel
}

enum SessionDiscoveryCallbackDisposition: Equatable {
    case ignore, fail, accept
}

/// A discovery error must win over a CBPeripheral's retained service cache. Looking at
/// `peripheral.services` after an errored callback can otherwise promote the prior connection's
/// service object into the new trust boundary.
func sessionServiceDiscoveryDisposition<Owner: AnyObject>(
    callbackOwner: Owner, currentOwner: Owner?, awaitingServices: Bool,
    error: Error?
) -> SessionDiscoveryCallbackDisposition {
    guard callbackOwner === currentOwner, awaitingServices else { return .ignore }
    return error == nil ? .accept : .fail
}

/// Characteristic discovery is accepted only for the exact CBService selected by this session's
/// successful service-discovery callback. UUID equality is insufficient because cached retired
/// services and their characteristics can survive on a reused CBPeripheral.
func sessionCharacteristicDiscoveryDisposition<Owner: AnyObject, Service: AnyObject>(
    callbackOwner: Owner, currentOwner: Owner?, awaitingCharacteristics: Bool,
    callbackService: Service, currentService: Service?, error: Error?
) -> SessionDiscoveryCallbackDisposition {
    guard callbackOwner === currentOwner, awaitingCharacteristics,
          callbackService === currentService else { return .ignore }
    return error == nil ? .accept : .fail
}

/// Best available count of rows not delivered in this attempt. A duplicate-only mismatch cannot
/// identify the missing sequence, so report at least one instead of presenting the drain as clean.
func replayUnreplayedCount(promised: Int, sent: Int, received: Int,
                           transportComplete: Bool) -> Int {
    let safePromised = max(0, promised)
    let safeSent = max(0, sent)
    let safeReceived = max(0, received)
    let missing = safePromised > 0
        ? max(0, safePromised - min(safeSent, safeReceived))
        : max(0, safeSent - safeReceived)
    return transportComplete ? missing : max(1, missing)
}

/// How alerts reach you: board buzzer, phone haptics, or nothing.
enum AlertMode: String, CaseIterable {
    case buzzer   // board buzzes, phone stays quiet (the default)
    case vibrate  // board muted, phone buzzes on each first sighting
    case silent   // board muted, no phone feedback either
}

/// WHO asked for an alert mode. The whole Desert restore rests on this one distinction, so it is a
/// REQUIRED argument of setAlertMode with no default: a caller that has not thought about it does
/// not compile. That is the loud failure we want. The quiet alternatives are both worse - default
/// `.user` silently discards a restore the app still owes, and default `.app` lets a hand-picked
/// mode be overwritten later, which is a beacon making noise its owner did not ask for.
///
/// A NEW CALLER must answer one question: did a human tap something to cause this call? If yes,
/// `.user`, and the pending Desert restore and the saved pre-Desert mode are both dropped, because
/// the mode on screen is now the mode they chose. If the app decided (Desert's forced mute, either
/// restore path), `.app`, and both stay exactly as they were.
///
/// Android twin: AlertModeOrigin in AcabBleManager.kt, same two cases and the same rule.
enum AlertModeOrigin {
    case user   // a tap on the Alerts picker, or on the restore offer
    case app    // Desert's forced mute, or a restore the app is carrying out
}

/// What the connect path writes to the board's buzzer: a mute (false) when this phone stores a
/// quiet mode, otherwise NOTHING. A connect never writes sound on by itself.
///
/// WHY NOTHING AND NOT "SOUND ON" (security review 2026-09-29). The in-memory mode defaults to
/// .buzzer when nothing is stored, and the connect path used to push that default. A board the
/// user had muted from another install or phone was un-muted and saved the change to its own flash,
/// Desert included, with nobody tapping anything. Only the user changes whether the detector makes
/// sound (see desertAlertModeTransition), so a phone with no stored mode mirrors the board instead
/// (mirroredAlertMode) and writes nothing at connect until the user picks a mode.
/// A STORED Buzzer writes nothing either (app review 2026-10-12): it used to write buzzer:true at
/// every connect, so a board muted from a second phone or by hand sounded again. It now meets a
/// muted board through the same mirror as no stored mode (reconcileBuzzer). The one exception is
/// `pickOwed`: a pick the user made while no board was ready (the Desert restore offer is reachable
/// from the connect screen) is a user action, so the next connect writes it, Buzzer included. A
/// pick always stores its mode, so with nothing stored there is no pick to owe.
/// Android twin: connectBuzzerWrite in AcabBleManager.kt, the same three arguments.
func connectBuzzerWrite(hasStoredMode: Bool, mode: AlertMode, pickOwed: Bool = false) -> Bool? {
    guard hasStoredMode else { return nil }
    if pickOwed { return mode == .buzzer }
    return mode == .buzzer ? nil : false
}

/// The alert mode a status frame puts on screen, or nil when this phone is holding a mode of its
/// own and the frame is only something to reconcile against.
///
/// A phone MIRRORS the board when it holds no stored mode and the app has not set one on this link
/// (Desert's mute or restore, see setAlertMode). Sound on reads as .buzzer; a muted board reads as
/// .silent, never .vibrate: the board cannot say which quiet mode was picked elsewhere, and .silent
/// adds no feedback on THIS phone that nobody asked for. A Mesh-Detect board has no buzzer and
/// always reports false, so it mirrors as .silent too, which is true: it cannot make a sound. That
/// matters for Desert, which captures the mode on screen: an unmirrored .buzzer default captured
/// on a mesh board used to come back as a real un-mute on the next beacon. In memory only; a
/// mirror is never stored. Android twin: mirroredAlertMode in AcabBleManager.kt.
func mirroredAlertMode(hasStoredMode: Bool, heldThisLink: Bool, boardBuzzer: Bool) -> AlertMode? {
    guard !hasStoredMode, !heldThisLink else { return nil }
    return boardBuzzer ? .buzzer : .silent
}

/// The one Config write that turns Desert on. When Desert's transition mutes, the mute rides in the
/// SAME object: the board applies every key of one Config write together, so a link lost between
/// two writes can no longer leave the board in Desert and audible. That mattered once a phone with
/// no stored mode stopped re-asserting Desert's Silent at the next connect (security review
/// 2026-09-29, second re-review). Android twin: desertEnableConfig in AcabBleManager.kt.
func desertEnableConfig(mutes: Bool) -> [String: Bool] {
    mutes ? ["desert": true, "buzzer": false] : ["desert": true]
}

/// The one Config write that turns Desert off: Desert and the restored buzzer state together, for
/// the same reason as desertEnableConfig. Split in two, a link lost between them dropped the
/// restore on a phone with no stored mode (its restore holds for the link only), and a failed
/// desert:false followed by a landed buzzer:true left the board in Desert AND audible.
/// Android twin: desertDisableConfig in AcabBleManager.kt.
func desertDisableConfig(restoreTo: AlertMode?) -> [String: Bool] {
    guard let mode = restoreTo else { return ["desert": false] }
    return ["desert": false, "buzzer": mode == .buzzer]
}

/// One-time upgrade rule for a mode stored by 2.1.0 and earlier, which stored EVERY mode it set,
/// Desert's app-origin mute and restore included. Only BUZZER can be a mode nobody picked: the
/// in-memory default was .buzzer, and nothing but a picker tap ever produced .vibrate.
///  - A stored Buzzer may be Desert's restore rather than a pick. Kept, it un-muted a board muted
///    from another phone at every connect until connectBuzzerWrite stopped writing sound
///    (2026-10-12). It is dropped, and the phone mirrors the board until the user picks, the
///    quiet direction.
///  - A stored mode beside a saved pre-Desert Buzzer (`desertSaved == .buzzer`) is dropped too.
///    That stored mode is Silent, Desert's forced mute (from 2.0.8 a hand pick empties the saved
///    mode; before it a hand-picked Silent could stay beside one, which is the same Silent). Kept,
///    it made the phone one that stores a mode, and Desert-off then stored the saved Buzzer for
///    good, possibly a default nobody picked. The saved mode stays, so Desert-off still restores
///    the board, for that link only.
///  - Otherwise the stored mode stays: a legacy Silent or Vibrate only ever mutes, and beside a
///    saved Vibrate (always a hand pick) the forced Silent stays so Desert-off stores that pick.
/// Applied once, gated by a stored flag. Android twin: alertModeKeptFromLegacyStore in
/// AcabBleManager.kt.
func alertModeKeptFromLegacyStore(_ stored: AlertMode?, desertSaved: AlertMode?) -> AlertMode? {
    if desertSaved == .buzzer || stored == .buzzer { return nil }
    return stored
}

/// The alert-mode state a Desert run owns, as ONE value.
///
/// `saved` is the mode captured on the way into Desert (BLEManager.alertModeBeforeDesert).
/// `offered` is a mode being held out for the user to take (BLEManager.pendingAlertModeRestore).
/// Never both at once: arming the offer MOVES the value out of `saved`.
/// BOTH HALVES ARE PERSISTED. See `pendingAlertModeRestore` for why the offer had to become
/// durable and why that does not carry the stale-value hazard the saved mode does.
/// Android twin: DesertAlertModeState in AcabBleManager.kt.
struct DesertAlertModeState: Equatable {
    var saved: AlertMode?
    var offered: AlertMode?
    static let empty = DesertAlertModeState(saved: nil, offered: nil)
}

/// The same two halves as the raw strings a preference store holds.
/// Android twin: DesertAlertModeStorage in AcabBleManager.kt.
struct DesertAlertModeStorage: Equatable {
    var saved: String?
    var offered: String?
    static let empty = DesertAlertModeStorage(saved: nil, offered: nil)
}

/// State -> storage. `nil` means "remove the key", not "write an empty string", so a cleared half
/// leaves nothing behind for a later launch to read.
///
/// This pair is PURE and sits on the manager's real read and write path, which is what lets both
/// suites drive a whole relaunch - arm the offer, take what the store would then hold, reload from
/// it, then take or decline the offer - with no preference store at all. Android is the side that
/// needs that: AcabBleManager wants a Context, so a plain JUnit test cannot build one.
/// Android twin: desertAlertModeStorage in AcabBleManager.kt.
func desertAlertModeStorage(_ state: DesertAlertModeState) -> DesertAlertModeStorage {
    DesertAlertModeStorage(saved: state.saved?.rawValue, offered: state.offered?.rawValue)
}

/// Storage -> state. A missing key, or a string no mode answers to (a downgrade, a hand-edited
/// plist), reads as "nothing held", which is what a fresh install has.
/// Android twin: desertAlertModeStateFromStorage in AcabBleManager.kt.
func desertAlertModeStateFromStorage(_ storage: DesertAlertModeStorage) -> DesertAlertModeState {
    DesertAlertModeState(saved: AlertMode(rawValue: storage.saved ?? ""),
                         offered: AlertMode(rawValue: storage.offered ?? ""))
}

/// Everything that can move that state. Android twin: DesertAlertModeEvent in AcabBleManager.kt.
enum DesertAlertModeEvent {
    case userPickedMode        // the Alerts picker, or the restore offer being taken
    case appSetMode            // Desert's forced mute, or a restore the app is carrying out
    case userEnabledDesert     // the Desert toggle on THIS phone, on
    case userEndedDesert       // the Desert toggle on THIS phone, off
    case boardReportsDesertOn  // a status frame says Desert is running
    case boardEndedDesert      // a status frame says Desert stopped and we are not who stopped it
}

/// What the caller must do to the alert mode after applying the new state.
/// Android twin: DesertAlertModeEffect in AcabBleManager.kt.
enum DesertAlertModeEffect {
    case keepMode       // leave the alert mode exactly where it is
    case muteToSilent   // Desert is starting: drop to Silent
    case restore        // put `restoreTo` back, because the USER ended Desert
}

/// Android twin: DesertAlertModeOutcome in AcabBleManager.kt.
struct DesertAlertModeOutcome: Equatable {
    var state: DesertAlertModeState
    var effect: DesertAlertModeEffect
    var restoreTo: AlertMode?
}

/// THE RULE, in one pure function both platforms run: only the user changes whether the detector
/// makes sound.
///
/// Two things it encodes that comments alone used to enforce, and got wrong:
///  - `.userPickedMode` empties the state WHATEVER MODE was picked, Silent included. A hand-picked
///    Silent used to leave the saved mode in place, so ending Desert overrode the user and made the
///    board audible. Nothing else clears the state, so a caller that mislabels a user tap as
///    `.appSetMode` is the one way back to that bug; see AlertModeOrigin for why the label cannot be
///    forgotten.
///  - `.boardEndedDesert` CANNOT return `.restore`. A board-reported Desert-off (factory reset,
///    an older board, a second paired phone) only ever moves the saved mode into `offered`, and the
///    alert mode stays where it is until the user takes the offer. `.userEndedDesert` is the one
///    ending with a tap behind it, and the only one that restores.
///
/// `current` is the alert mode right now. Where it is read, it guards the same invariant on both
/// endings: the saved mode is only ever acted on while the Silent this app forced is still in force.
func desertAlertModeTransition(state: DesertAlertModeState, event: DesertAlertModeEvent,
                               current: AlertMode) -> DesertAlertModeOutcome {
    switch event {
    case .userPickedMode:
        // The mode on screen is now the mode they chose, so the app is holding nothing for them.
        return DesertAlertModeOutcome(state: .empty, effect: .keepMode, restoreTo: nil)
    case .appSetMode:
        // The app moved the mode as part of a decision already recorded here. Change nothing.
        return DesertAlertModeOutcome(state: state, effect: .keepMode, restoreTo: nil)
    case .userEnabledDesert:
        // Capture only when we are the ones forcing a change. Already Silent means there is nothing
        // to give back, and keeping an arbitrarily old mode would un-mute someone who chose quiet.
        // Either way any offer from the last run is closed: they picked a new mute over it.
        guard current != .silent else {
            return DesertAlertModeOutcome(state: .empty, effect: .keepMode, restoreTo: nil)
        }
        return DesertAlertModeOutcome(state: DesertAlertModeState(saved: current, offered: nil),
                                      effect: .muteToSilent, restoreTo: nil)
    case .userEndedDesert:
        guard let prior = state.saved, current == .silent else {
            return DesertAlertModeOutcome(state: .empty, effect: .keepMode, restoreTo: nil)
        }
        return DesertAlertModeOutcome(state: .empty, effect: .restore, restoreTo: prior)
    case .boardReportsDesertOn:
        // Desert is running again, so an offer from the previous run is answered. The saved mode is
        // left alone: if one is held, this run's own Desert-off still owes it back.
        return DesertAlertModeOutcome(state: DesertAlertModeState(saved: state.saved, offered: nil),
                                      effect: .keepMode, restoreTo: nil)
    case .boardEndedDesert:
        guard let prior = state.saved, current == .silent else {
            return DesertAlertModeOutcome(state: .empty, effect: .keepMode, restoreTo: nil)
        }
        return DesertAlertModeOutcome(state: DesertAlertModeState(saved: nil, offered: prior),
                                      effect: .keepMode, restoreTo: nil)
    }
}

// MARK: - Detection store cap

/// How long a flag row counts as one of the newest arrivals when the detection store is over its
/// cap, and how many such rows at once mark a flood. Android twins: STORE_FLOOD_WINDOW_MS and
/// STORE_FLOOD_COHORT_ROWS in AcabBleManager.kt. The numbers must stay identical; both suites pin
/// them.
let storeFloodWindow: TimeInterval = 600
let storeFloodCohortRows = 500

/// Which rows leave the detection store when it is `overflow` rows over its cap. `rows` is the
/// whole store in the order the call site ages it, oldest first: by lastSeen here (publishDetections
/// sorts on it), by last filing on Android, where a replay re-files its row at replay time.
///
/// THE ATTACK THIS SHAPES (security review 2026-09-29). Rows are keyed type:mac, so a transmitter
/// that fakes default-on signatures (Flock names, Axon OUIs, Remote ID serials) from fresh
/// addresses adds one row per fake. Under the old rule a full store dropped its OLDEST flag rows,
/// so earlier sessions, replayed history and watched devices went first, and the next checkpoint
/// sealed the loss to disk. While a phone is connected the board does not buffer, so this log is
/// the only record.
///
/// THE RULE, pass by pass:
///  1. Ambient rows (Desert's confidence-0 nearby devices), oldest first.
///  2. During a flood, flag rows first seen within `storeFloodWindow`, oldest first.
///     A flood is MORE than `storeFloodCohortRows` such rows in the store at once, far past what a
///     real drive adds in ten minutes, so a flood evicts its own rows and older evidence stays.
///  3. Any flag row, oldest first: the ordinary rolling log.
///  4. Watched rows, only when nothing else is left.
/// A row with no first-seen clock reading counts as old: the call site passes nil for a replay row
/// whose time is bracketed or unknown, and an anchored replay row carries its real capture time,
/// which the board's own flood limit caps at a few hundred rows in ten minutes.
///
/// WHAT IT DOES NOT DO. A flood slower than the threshold still ages old rows out, as ordinary
/// traffic would; it only takes far longer. A real device first seen DURING a flood competes with
/// the fakes, which outnumber it.
/// Android twin: storeEvictionVictims in AcabBleManager.kt, same passes in the same order.
func storeEvictionVictims<Row>(rows: [Row], overflow: Int, now: Date,
                               id: (Row) -> String,
                               isAmbient: (Row) -> Bool,
                               isWatched: (Row) -> Bool,
                               firstSeen: (Row) -> Date?) -> [String] {
    guard overflow > 0 else { return [] }
    var out: [String] = []
    var taken = Set<String>()
    func take(_ keep: (Row) -> Bool) {
        for row in rows {
            if out.count >= overflow { return }
            guard keep(row) else { continue }
            let key = id(row)
            if taken.insert(key).inserted { out.append(key) }
        }
    }
    let cutoff = now.addingTimeInterval(-storeFloodWindow)
    func inFloodWindow(_ row: Row) -> Bool {
        guard !isAmbient(row), let first = firstSeen(row), first >= cutoff else { return false }
        return !isWatched(row)
    }
    func unwatchedAmbient(_ row: Row) -> Bool { isAmbient(row) && !isWatched(row) }
    func unwatchedFlag(_ row: Row) -> Bool { !isAmbient(row) && !isWatched(row) }

    take(unwatchedAmbient)                                           // 1
    if out.count < overflow {
        var recent = 0
        for row in rows where inFloodWindow(row) { recent += 1 }
        if recent > storeFloodCohortRows { take(inFloodWindow) }     // 2
    }
    take(unwatchedFlag)                                              // 3
    take(isWatched)                                                  // 4
    return out
}

/// Connection lifecycle the UI watches. Doesn't track data-readiness separately.
enum BLEConnectionState: Equatable {
    case unknown          // haven't heard the radio's state yet
    case poweredOff
    case unauthorized
    case idle             // ready, just not scanning
    case scanning
    case connecting
    case connected
}

#if DEBUG
/// DEBUG `-bluetoothIdle` (see BLEManager.debugBluetoothIdleAtLaunch): true when the flag is among
/// the launch arguments. It takes no value. Pure, so the parse is pinned by a unit test.
func bluetoothIdleLaunchArgument(_ args: [String]) -> Bool {
    args.contains("-bluetoothIdle")
}
#endif

/// Drives the link to an OUI-Spy board: scan, connect, stream detections, push
/// config. CoreBluetooth runs on `queue: nil`, so every delegate callback lands on
/// the main thread. That's why we can set @Published state straight from them.
final class BLEManager: NSObject, ObservableObject {
    /// Shared instance: the app, its App Intents (the Control Center toggle), and the Live
    /// Activity End button all drive ONE link. ACABApp injects this as the environment object.
    static let shared = BLEManager()

    @Published private(set) var connectionState: BLEConnectionState = .unknown {
        didSet { if connectionState != oldValue { BLETrace.log("state \(oldValue) -> \(connectionState)") } }
    }
    /// True only after the encrypted Detections subscription succeeds. `.connected` now moves at
    /// the same boundary, while this explicit publication lets onboarding and tests name the
    /// security/readiness fact instead of inferring it from transport state.
    @Published private(set) var sessionReady = false
    /// RootView owns this first-run gate. It starts closed so cold-launch reconciliation cannot
    /// create a Live Activity while SwiftUI is still deciding whether onboarding is due.
    @Published private(set) var firstRunOnboardingActive = true

    /// Recovery hint shown when a connect attempt ends before the encrypted detection stream is
    /// usable. Timeout, transport, secure-pairing, and profile failures use distinct copy; the
    /// second-phone pairing window is never guessed into that copy. It is a separate note that
    /// shows only under a hint whose stage a second phone can explain (showsPairWindowNote).
    @Published private(set) var connectHint: ConnectHint?

    /// The one sentence a user needs. A TEMPLATE, kept byte-identical to Android's
    /// AcabBleManager.PAIR_WINDOW_HINT_TEMPLATE: user-facing copy the two apps must not diverge.
    /// Render it with renderBoardCopy (ConnectView.pairWindowNote passes the screen kind). It shows
    /// under the hint in ConnectView's connectionFailurePanel, not on the idle screen, and only when
    /// showsPairWindowNote accepts that hint's stage. It starts with the other phone's Bluetooth
    /// because the board holds one link at a time (CONFIG_BT_NIMBLE_MAX_CONNECTIONS=1) and stops
    /// advertising while it has one: a paired phone running Live Mode reconnects first after the
    /// power cycle and the new phone never sees the board inside its window.
    #if targetEnvironment(macCatalyst)
    static let pairWindowHint = "turn off Bluetooth on any other device that uses the {noun}, then turn the {noun} off and on and connect within two minutes."
    #else
    static let pairWindowHint = "turn off Bluetooth on any other phone that uses the {noun}, then turn the {noun} off and on and connect within two minutes."
    #endif
    @Published private(set) var discovered: [DiscoveredDevice] = []
    /// The board the connect screen is about: set when a connect begins (a picker tap, or the
    /// auto-reconnect armed after a drop) and KEPT after that attempt ends, so a failure hint and
    /// the reconnect panel and banner can still name it. `carriedKind` is what was known when the
    /// attempt began: the tapped row's advert hint, or at a drop the kind the live session had,
    /// taken before `status` is cleared. Copy only; nothing about the link reads it.
    struct ConnectTarget: Equatable {
        let id: UUID
        let carriedKind: BoardKind?
    }
    @Published private(set) var connectTarget: ConnectTarget?
    #if DEBUG
    /// DEBUG `-boardKind` without `-demo`: a display-only remembered row (see applyDebugBoardKind).
    /// In memory only; it never reaches CoreBluetooth or UserDefaults.
    @Published private(set) var debugRememberedBoard: RememberedBoard?

    /// DEBUG `-bluetoothIdle`, for simulator screenshots of the startup screen. The simulator has
    /// no Bluetooth, so a real CBCentralManager parks the connect screen on "Starting Bluetooth..."
    /// (.unknown) and hides the scan panel. Under this hook the manager NEVER creates its
    /// CBCentralManager (initializeCentral returns first), reads Bluetooth as granted
    /// (bluetoothAuthorization) and rests on .idle: the connect screen draws its idle, allowed
    /// state (Scan for Beacons, the setup line, See How It Works, and the `-boardKind` row when
    /// that flag is also set). Nothing scans: a Scan for Beacons tap reaches
    /// initializeCentral and stops there. Read once, when the manager is built, because it must act
    /// before init(defaults:) would create the central; ACABApp's onAppear is too late for that.
    /// Compiled out of Release with the rest of this block, so no real launch can reach it.
    static var debugBluetoothIdleAtLaunch = bluetoothIdleLaunchArgument(ProcessInfo.processInfo.arguments)
    /// This manager's copy of the hook, fixed at init (see debugBluetoothIdleAtLaunch).
    private(set) var debugBluetoothIdle = BLEManager.debugBluetoothIdleAtLaunch
    #endif
    /// The owner's board, remembered after a secure ready session so the picker can offer it
    /// without an advertisement (see RememberedBoard.swift for why). Read from `defaults` ONCE in
    /// init(defaults:) and cached here; written only by rememberSecureReadyBoard,
    /// stampRememberedBoardKind and forgetRememberedBoardIfBondGone. Never read UserDefaults for
    /// this in a view body or the status path.
    @Published private(set) var rememberedBoard: RememberedBoard?
    /// CoreBluetooth's handle for `rememberedBoard`, from retrievePeripherals on .poweredOn (or the
    /// live session that remembered it). Nil while the radio is not on: a power cycle invalidates
    /// peripheral objects, so it is fetched again every .poweredOn. Retrieving is a local lookup,
    /// not a radio emission, and it never connects anything by itself.
    @Published private(set) var rememberedPeripheral: CBPeripheral?
    @Published private(set) var detections: [Detection] = []
    /// Evidence/log projection. Active mute rules hide rows elsewhere, not from prior history.
    @Published private(set) var logDetections: [Detection] = []
    /// Board status frames decoded (the sample frame never counts). Not @Published: the refresh
    /// spin reads it once per turn. TWIN: Android AcabBleManager.statusFrames.
    private(set) var statusFrames = 0
    @Published private(set) var status: DeviceStatus? {
        didSet {
            // Every writer of a status passes here (a board's frame, the sample frame and its
            // edits, a clear): the status poll's pace, never a view's. A cleared status clears
            // the stage and its latch with it. An update reboot is the one drop that keeps the
            // status (otaHandleDisconnect's early return in didDisconnectPeripheral), so the
            // stage rides through it to the first frame after the reboot. Android clears both
            // on that drop too (AcabBleManager.cleanup), so the two can differ there.
            guard let status else {
                if batteryAdvice != nil { batteryAdvice = nil }
                return
            }
            let advice = Beacons.batteryAdvice(percent: status.battery, charging: status.charging,
                                               previous: batteryAdvice)
            if advice != batteryAdvice { batteryAdvice = advice }
        }
    }
    /// The charge suggestion for the board's battery (`batteryAdvice(percent:charging:previous:)`),
    /// set by `status`'s observer and published only on a change. It lives exactly as long as
    /// `status` and is cleared with it. TWIN: android AcabBleManager.batteryAdvice.
    @Published private(set) var batteryAdvice: BatteryAdvice?
    @Published private(set) var ignored: [IgnoredDevice] = [] {
        didSet {
            DeviceNames.shared.rebuild(watched: watched, ignored: ignored)
            rebuildActiveIgnoredMacSet()
            updateLocationDesiredAccuracy()
        }
    }
    @Published private(set) var watched: [WatchedDevice] = [] {
        didSet {
            watchedMacSet = watchEntries(watched)
            DeviceNames.shared.rebuild(watched: watched, ignored: ignored)
        }
    }
    /// A failed managed-list edit remains active in memory, but is not described as durable. The
    /// global alert surfaces the first failure immediately; the managed-devices screen keeps a
    /// persistent retry affordance visible until every dirty list reaches protected storage.
    @Published private(set) var managedListPersistenceError: String?
    @Published private(set) var managedListSavePending = false
    private var managedListPersistenceState = ManagedListPersistenceState()
    private var pendingLegacyManagedLists: Set<ManagedListKind> = []
    private var managedListRetryTimer: Timer?
    /// Raised when a star is refused because the watchlist is already at the firmware's 256-entry
    /// cap. Lets the UI tell the user the list is full instead of the tap silently doing nothing;
    /// the view owns the reset (it's the alert's binding), so this is settable, not private(set).
    @Published var watchlistFull = false
    /// "Mark all seen" baseline. A detection counts as New if we first heard it after
    /// this point. Nil until the user sets a watermark (then everything older is "seen").
    @Published private(set) var seenWatermark: Date?
    @Published private(set) var demoMode = false   // canned sample data, no real board
    /// True only for the user-invoked sample tour. The `-demo` launch argument is a deterministic
    /// visual/test fixture and must land directly on the requested tab instead of covering every
    /// screenshot with onboarding.
    @Published private(set) var demoTourRequested = false
    private var demoNeedsRelocate = false          // demo seeded before a GPS fix -> re-place around the user when one arrives
    private var demoStatusPayload: [String: Any] = [:]
    private var demoAlertModeSnapshot: AlertMode?
    private var demoAlertModeBeforeDesert: AlertMode?
    /// Phone-owned settings are previews during the tour. Unlike board controls, these would
    /// otherwise persist immediately or invoke a system permission sheet, so every Settings
    /// binding routes through this value while demoMode is true.
    @Published private var samplePhoneSettings: SamplePhoneSettings?
    @Published private(set) var enabledPhoneNotificationTypes: Set<Int> = []
    private struct SeenWatermarkSnapshot {
        let watermark: Date?
        let approxSeq: UInt32
    }
    private var demoSeenWatermarkSnapshot: SeenWatermarkSnapshot?
    // Managed-list edits in the sample tour are an in-memory preview. Keep the real lists here so
    // Exit can restore them synchronously; persistence and board-write paths are also demo-gated,
    // so a force-quit midway through the tour leaves disk and board state untouched.
    private var demoIgnoredSnapshot: [IgnoredDevice]?
    private var demoWatchedSnapshot: [WatchedDevice]?
    @Published private(set) var alertMode: AlertMode = .buzzer
    /// Alert mode to restore when Desert mode turns off.
    ///
    /// PERSISTED. This used to be plain in-memory state, and Desert mode force-writes Silent to
    /// BOTH UserDefaults and the board's NVS (buzz=false). So relaunching the app while Desert was
    /// on lost the restore target, and turning Desert off afterwards left the board permanently
    /// mute with no way back except hand-picking the mode again. A user in that state reports "my
    /// starred device never beeps", which reads as a detection bug and is not one.
    ///
    /// READ-ONLY here. Every write to either half goes through `desertAlertModeState` below, which
    /// is the one place that can keep the stored copy and the published mirror agreeing.
    private var alertModeBeforeDesert: AlertMode? {
        AlertMode(rawValue: defaults.string(forKey: alertModeBeforeDesertKey) ?? "")
    }
    private let alertModeBeforeDesertKey = "acab.alertModeBeforeDesert"

    /// An alert mode the app is HOLDING OUT, not one it has applied. Non-nil means: Desert ended
    /// without the user ending it, we still had a mode saved from the way in, and we are offering
    /// it back instead of taking it back.
    ///
    /// WHY AN OFFER AND NOT A RESTORE. reconcileDesert runs off a status frame, so the Desert-off
    /// it reacts to can come from a factory reset, an older board that does not persist Desert, or
    /// a second paired phone. Restoring there put the board back on sound with nobody in the loop
    /// and nothing on screen saying it had happened - the one thing this product must never do.
    ///
    /// PERSISTED, like `alertModeBeforeDesert`, and republished by init(defaults:) so every surface
    /// that carries the offer comes back (four of them on this side: the Desert card's silence
    /// slot, the Alerts row, the panel that leads the Beacon screen while the board is away, and
    /// the panel that leads the connect screen; Android has a fifth for its OTA wait screen). It was in memory for one release and that was the hole this offer was built to
    /// close, reopened one step further along: the board ends Desert, the offer arms, the user
    /// quits the app, and on relaunch there was no offer, no notice, and no saved mode either
    /// (arming CONSUMES the saved half), leaving alerts silent with nothing on screen saying why or
    /// how to undo it. A silence this app imposed with no way back is the one failure this product
    /// must never ship.
    ///
    /// WHY THE TWO DIFFER, since the in-memory version was argued for on "an arbitrarily old value
    /// should not sit around". That hazard belongs to a mode the app APPLIES BY ITSELF: the saved
    /// half is what setDesertMode(false) writes straight into the alert mode with no tap in
    /// between, so an old one un-mutes someone who chose quiet months ago, and that is why
    /// setDesertMode's already-Silent branch throws it away. This half is never applied by
    /// anything. It only ever draws a sentence and a control, and it moves the alert mode when, and
    /// only when, a finger lands on that control (takePendingAlertModeRestore). An old offer costs
    /// a stale sentence the user can decline; an old saved mode costs a beacon making noise. The
    /// value still MOVES out of the saved half when the offer arms, so exactly one of the two holds
    /// a mode at any moment, and neither can outlive the other's clearing.
    ///
    /// Cleared in three places, all of them "the question stopped being open", and all three now
    /// clear the stored copy in the same write: the user picked any mode by hand (setAlertMode with
    /// origin .user, which is also how the offer is taken), the user turned Desert back on here,
    /// and the board reported Desert back on from anywhere.
    /// Android twin: pendingAlertModeRestore in AcabBleManager.
    @Published private(set) var pendingAlertModeRestore: AlertMode?
    private let pendingAlertModeRestoreKey = "acab.pendingAlertModeRestore"

    /// Both durable halves as the raw strings UserDefaults holds. Read at launch only: everything
    /// after that reads `alertModeBeforeDesert` and the published mirror instead, so no status
    /// frame pays two string lookups.
    private var storedDesertAlertModeState: DesertAlertModeStorage {
        DesertAlertModeStorage(saved: defaults.string(forKey: alertModeBeforeDesertKey),
                               offered: defaults.string(forKey: pendingAlertModeRestoreKey))
    }

    /// nil REMOVES the key rather than storing an empty string, so a cleared half reads as nothing
    /// held on the next launch instead of as an unparseable mode.
    private func writeDefaultsString(_ value: String?, forKey key: String) {
        if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
    }

    /// The two halves above as the one value `desertAlertModeTransition` reasons about.
    ///
    /// The getter reads the OFFER FROM MEMORY, not from the store: it runs from the status path
    /// (reconcileDesert), and a UserDefaults read per frame for a value that changes at most once
    /// per Desert cycle is cost for nothing. The @Published mirror and the stored copy are written
    /// together below, so the two can never disagree.
    ///
    /// The setter COMPARES BEFORE WRITING, both halves. `saved` and `offered` both live in
    /// UserDefaults, `offered` is also @Published (which republishes even when the value does not
    /// change), and one of the events below is fed from the status path. Nothing here may cost per
    /// frame, and an unchanged state must not touch the disk at all.
    private var desertAlertModeState: DesertAlertModeState {
        get { DesertAlertModeState(saved: alertModeBeforeDesert, offered: pendingAlertModeRestore) }
        set {
            let current = desertAlertModeState
            guard newValue != current else { return }
            let raw = desertAlertModeStorage(newValue)
            if newValue.saved != current.saved {
                writeDefaultsString(raw.saved, forKey: alertModeBeforeDesertKey)
            }
            if newValue.offered != current.offered {
                pendingAlertModeRestore = newValue.offered
                writeDefaultsString(raw.offered, forKey: pendingAlertModeRestoreKey)
            }
        }
    }

    /// Run one event through the rule and store the result. The caller performs the effect, which is
    /// always a call to setAlertMode; this function never touches the alert mode itself.
    @discardableResult
    private func applyDesertAlertModeEvent(_ event: DesertAlertModeEvent) -> DesertAlertModeOutcome {
        let outcome = desertAlertModeTransition(state: desertAlertModeState, event: event,
                                                current: alertMode)
        desertAlertModeState = outcome.state
        return outcome
    }
    @Published private(set) var driveModeOn = false   // Live Activity (Drive mode) actually RUNNING
    /// The user's PERSISTED Drive-mode INTENT (mirror of DriveModeState.wanted, default ON), kept
    /// @Published so the settings toggle observes it. This is what the toggle must reflect, NOT
    /// driveModeOn: the activity only starts once foregrounded + a board is ready, and it drops on
    /// a disconnect, so binding the toggle to driveModeOn read OFF by default and flipped OFF on
    /// every dropout. Every write to DriveModeState.wanted routes through setDriveModeWanted().
    @Published private(set) var driveModeWanted = DriveModeState.wanted
    /// True while a pending auto-reconnect is armed after an UNEXPECTED drop (board unplugged /
    /// power-cycled). Distinct from a fresh scan-connect (which is also .connecting but has no
    /// reconnectTarget): ConnectView uses this to offer a foreground escape from the otherwise
    /// indefinite "Reconnecting…" wait, so a board that never returns can't trap the user on the
    /// connect screen with no way to scan for a different one. Kept in lockstep with reconnectTarget.
    @Published private(set) var isReconnecting = false
    /// "Hide details on lock screen" (user setting, default OFF: counts are visible on a fresh
    /// install, because most users never found the toggle). It hides the Live Activity's lock-screen
    /// counts, posts every detection alert generic (DetectionNotifier.alertText) and puts the
    /// home-screen widget on its "counts hidden" face (w_redact). The nil-checked load in init
    /// means only an explicitly stored choice overrides this default. The counts always show in
    /// the Dynamic Island and in the app either way.
    @Published var redactLockScreen = false {
        didSet {
            defaults.set(redactLockScreen, forKey: redactKey)
            if driveModeOn { liveActivity.update(liveState(), escalate: true) }
        }
    }

    // Creating CBCentralManager is itself the first Bluetooth access and may display the system
    // prompt. Defer it on a never-asked install so ConnectView's rationale is genuinely visible
    // first; already-authorized installs still initialize immediately for background recovery.
    private var central: CBCentralManager?
    private var scanWhenCentralIsReady = false
    private var peripheral: CBPeripheral?
    private var detectionsChar: CBCharacteristic?
    private var configChar: CBCharacteristic?
    private var statusChar: CBCharacteristic?
    private var otaChar: CBCharacteristic?
    private var sessionService: CBService?
    private enum SessionDiscoveryPhase: Equatable {
        case inactive, awaitingServices, awaitingCharacteristics, installed
    }
    private var sessionDiscoveryPhase: SessionDiscoveryPhase = .inactive

    private enum ConfigWritePurpose {
        case normal
        case handshake(BufferHandshakeWrite)
        case clearLog
    }
    private struct PendingConfigWrite {
        let data: Data
        let purpose: ConfigWritePurpose
    }
    private enum BufferHandshakeCompletion { case startup, rekeyAfterClear }
    /// CoreBluetooth does not echo a Config payload in its response callback. Serialize and tag
    /// every with-response write so key/epoch/sync ACKs can never be confused with a setting write.
    private var configWriteQueue: [PendingConfigWrite] = []
    private var configWriteInFlight: PendingConfigWrite?
    private var bufferHandshakeCompletion: BufferHandshakeCompletion?
    private var readyStatusSettled = false
    private var readyOTASettled = false
    private var readySubscriptionStep: PostSyncReadyStep?
    /// True only between the startup SYNC ACK and completion of the post-sync Status/OTA chain.
    /// Both enqueue and dispatch honor it so callbacks cannot leak queued Config work through.
    private var postSyncConfigDispatchPaused = false

    /// Peripheral we're holding a PENDING auto-reconnect on after an UNEXPECTED drop - the board
    /// was unplugged / power-cycled. This is the fix for "the app won't come back after the board
    /// reboots." We must retain the CBPeripheral ourselves AND call central.connect(_, options: nil)
    /// with no timeout: CoreBluetooth parks that request indefinitely and fires didConnect the moment
    /// the board re-advertises, in the foreground OR while the app is suspended in the background
    /// (the app declares the bluetooth-central UIBackgroundMode). If iOS ends the process for
    /// memory, the central's restore identifier makes it keep the parked connect (or the live
    /// link) and relaunch the app with it; adoptRestoredPeripherals re-parks it here. A swipe-away
    /// quit or a reboot still drops it until the user opens the app again.
    /// Held here rather than in `peripheral` so the rest of the
    /// code keeps its "peripheral != nil means a live link" invariant while we wait. Nil whenever
    /// there's nothing to auto-reconnect: never connected, a user-initiated disconnect(), or the OTA
    /// reboot path (which reconnects via its own otaAwaitingReboot bookkeeping).
    private var reconnectTarget: CBPeripheral? {
        didSet { isReconnecting = (reconnectTarget != nil) }   // single source of truth for the UI escape
    }
    /// What willRestoreState handed back, held until the first .poweredOn, since no CoreBluetooth
    /// command is valid before it. Empty on every launch iOS did not make for restoration.
    private var restoredPeripherals: [CBPeripheral] = []
    /// Identifies the exact peripheral whose disconnect is intentional and must NOT arm an
    /// auto-reconnect. A global Boolean is unsafe because CoreBluetooth can deliver callbacks from
    /// a retired peripheral after a replacement session has started. Internal so the OTA extension
    /// can honor a user teardown during its reboot window.
    var intentionalDisconnectID: UUID?

    /// True once THIS session actually reached ready: the Detections CCCD subscribe succeeded,
    /// the buffer handshake was ACKed through sync, and the post-sync subscriptions settled.
    /// Gates the unexpected-drop auto-reconnect. A connect that
    /// NEVER reached ready - the user declined the encryption/pairing prompt, or the board holds
    /// stale bond keys for another phone and drops us during setup - must fail to the resting
    /// screen, not arm an indefinite reconnect that re-fires the pairing prompt on every
    /// re-advertise. Mirrors Android's sessionWasReady, which is set only in finishReady, i.e.
    /// after the subscribe chain succeeds; .connected alone is too early (it lands before the
    /// async CCCD write resolves). Cleared on every fresh connect() and in the teardown paths.
    private var sessionWasReady = false

    /// True from the OTA reboot command until the reconnected board confirms the new firmware.
    /// The encrypted stream is down only because we restarted the board ourselves, so UI gates
    /// (RootView's shell, the Live Mode session checks below) treat this window as a held
    /// session instead of dropping the user to the scan panel mid-update.
    var isRebootingForUpdate: Bool { otaAwaitingReboot != nil }

    /// Session gate for Live Mode and the secure-readiness watchdog: an OTA reboot in flight
    /// counts as ready, so the update window cannot end Drive Mode or race the reboot timeout.
    private var sessionHeldForUpdate: Bool { sessionWasReady || isRebootingForUpdate }

    private func setSessionReady(_ ready: Bool) {
        if ready {
            cancelSecureReadinessWatchdog()
        }
        sessionWasReady = ready
        if sessionReady != ready { BLETrace.log("session ready \(ready)") }
        sessionReady = ready
    }

    /// RootView holds automatic Live Mode until the post-connect checklist (and its Location
    /// rationale) has closed. Releasing the gate may start a default Live Activity only when
    /// Location was already granted; it never requests permission.
    func setFirstRunOnboardingActive(_ active: Bool) {
        guard firstRunOnboardingActive != active else { return }
        firstRunOnboardingActive = active
        guard !active,
              automaticLiveModeCanRun(hasReadySession: sessionHeldForUpdate, isDemoMode: demoMode,
                                       locationAuthorized: locationAuthorized,
                                       firstRunOnboardingActive: firstRunOnboardingActive),
              DriveModeState.wanted, UIApplication.shared.applicationState == .active else { return }
        resumeDriveModeIfWanted()
    }

    /// Watchdog for a FRESH picker connect (a scanned row or the remembered row). central.connect
    /// has no OS timeout and didFailToConnect never fires for a board that simply is not there
    /// (powered off since discovery, or claimed by another phone), so without this a tapped stale
    /// row pins connectionState at .connecting forever. One-shot, armed only by
    /// connect(peripheral:), which connect(pickerEntryID:) routes through for both row kinds; the
    /// unexpected-drop auto-reconnect stays deliberately indefinite and never runs it.
    private var connectTimeoutTimer: Timer?
    private let connectTimeoutInterval: TimeInterval = 15

    /// A transport connection is not a usable session. Service discovery, encrypted pairing, and
    /// the Detections CCCD still have to finish, and CoreBluetooth promises no terminal callback if
    /// one of those stages stalls. didConnect arms a fresh identity-scoped window; only readiness or
    /// link teardown retires it.
    private var secureReadinessTimeoutTimer: Timer?

    /// Bound on a FOREGROUND scan window, matching Android's SCAN_TIMEOUT_MS. An allow-duplicates
    /// service scan left running is a multi-percent-per-hour battery cost, and "tapped Scan and
    /// set the phone down" used to keep the radio hot until the user connected, stopped, or
    /// backgrounded the app. One-shot, armed by startScan(), disarmed by stopScan()/connect();
    /// on expiry the discovered list stays so the UI lands on the resting screen with the boards
    /// it found, exactly like Android keeps _found.
    private var scanTimeoutTimer: Timer?
    private let scanTimeoutInterval: TimeInterval = 45

    /// How long a scanned board stays in the picker after its last advertisement, matching
    /// Android's FOUND_STALE_MS. See the prune in didDiscover for why a picker keyed on a UUID
    /// still needs one.
    private let foundStaleInterval: TimeInterval = 6
    /// Last advertisement time per discovered id, feeding that prune.
    ///
    /// Deliberately a SIDE MAP rather than a field on DiscoveredDevice, which is where Android
    /// puts it (FoundBoard.seenAt). `discovered` is @Published, an advertising board arrives
    /// 10-20 times a second, and stamping the row on every advert would republish the picker at
    /// that rate - the exact re-render storm the meaningful-change filter in didDiscover exists to
    /// stop. Android rebuilds its whole _found list per result anyway, so the field costs it
    /// nothing there. The window and the behaviour are identical; only the storage differs.
    private var lastAdvertAt: [UUID: Date] = [:]

    // MARK: OTA firmware update
    // The whole OTA state machine lives in BLEManager+OTA.swift; these are the pieces it
    // needs to hang onto across delegate callbacks (extensions can't add stored properties).

    /// Progress + phase the Device screen watches to draw the update UI. Left internal (the
    /// default, not private) because the OTA state machine that drives it lives in the
    /// BLEManager+OTA.swift extension, which needs write access.
    @Published var otaState: OTAState = .idle
    /// True only when the connected board actually exposes the acab0104 OTA characteristic.
    /// Released 1.7 boards do NOT, so this is a runtime capability gate for the update button.
    @Published private(set) var otaCapable = false

    /// Live OTA session context, non-nil only while an update is running. Reset on finish.
    var otaSession: OTASession?
    /// Board and generation that own the asynchronous S3 update. The download must never hand
    /// verified bytes to whichever board happens to be current later.
    var otaOwnerPeripheralID: UUID?
    var otaGeneration: UInt64 = 0
    /// A cancelled/failed S3 transfer may leave delayed replies in the current GATT session.
    /// Do not arm another run on that same link; a disconnect flushes the protocol boundary.
    var otaQuarantinedPeripheralID: UUID?
    /// The background download+verify Task, held so cancelFirmwareUpdate() can actually stop it.
    /// otaSession only exists after beginTransfer, so a cancel during download/verify needs this.
    var otaDownloadTask: Task<Void, Never>?
    /// Fires if the board goes quiet mid-transfer (no prog notify / write-ready callback).
    var otaStallTimer: Timer?
    /// After we reboot the board we reconnect and confirm; this holds the target while we wait.
    var otaAwaitingReboot: OTARebootWait?
    /// Generation of the current post-reboot link attempt. Unlike otaGeneration (one whole
    /// update), this changes on every disconnect and successful reconnect so timers from an older
    /// link cannot fail or confirm a newer one.
    var otaPostRebootAttempt: UInt64 = 0
    var otaPostRebootConnected = false
    /// True once a Status frame has decoded since the last OTA reboot reconnect. The post-reboot
    /// version check keys on it: the OTA reboot path deliberately skips the normal disconnect
    /// teardown, so `status` (and currentFwVersion) still hold PRE-reboot values at reconnect,
    /// and deciding on those would read a successful update as a rollback. Cleared by
    /// otaHandleReconnected, set by ingestStatus.
    var otaSawFreshStatus = false

    // MARK: nRF co-processor DFU (separate from the S3 OTA above)
    /// Progress of a co-processor (nRF) BLE-DFU. Driven by the BLEManager+NrfDFU extension.
    @Published var nrfDfuState: NrfDfuState = .idle
    /// The live flasher (its own CBCentralManager), non-nil only while a co-proc DFU runs.
    var nrfFlasher: NrfDfuFlasher?
    /// Pre-trigger scan that proves no nearby legacy DFU advertiser was already present.
    var nrfBaselineScanner: NrfDfuBaselineScanner?
    /// The background download+verify Task for the co-proc zip; held so a cancel can stop it.
    var nrfDownloadTask: Task<Void, Never>?
    /// Board and generation that own the asynchronous co-processor update.
    var nrfOwnerPeripheralID: UUID?
    var nrfDfuGeneration: UInt64 = 0
    /// Once this Config session has sent a legacy-DFU trigger, do not arm another. The request and
    /// reply protocol has no session token, so reconnecting is the boundary that retires delays.
    var nrfQuarantinedPeripheralID: UUID?
    var nrfPackageURL: URL?
    /// nRF version we expect after the flash; the confirm step polls status.nrfVersion for it.
    var nrfConfirmTarget: Int?

    // MARK: One-click combined update (orchestrates the S3 OTA + nRF DFU above; see
    // BLEManager+CombinedUpdate.swift). These stored properties live here because extensions
    // can't add them; all the sequencing logic lives in that file.
    /// The combined flow's phase the Device screen watches to draw the single-button UI. The
    /// orchestration in BLEManager+CombinedUpdate.swift writes all of these, so they can't be
    /// `private(set)` (that would scope the setter to this file only).
    @Published var combinedState: CombinedUpdatePhase = .idle
    /// Determinate 0...1 progress across both legs (S3 then nRF), mapped from their two streams.
    @Published var combinedProgress: Double = 0
    /// Plain-language label for the current step ("Updating board firmware", etc.).
    @Published var combinedPhaseLabel: String = ""
    /// Wall-clock seconds since the flow started, ticked by the combined timer.
    @Published var combinedElapsed: TimeInterval = 0
    /// A soft, non-failure note shown on a done/partial finish (e.g. couldn't re-check the nRF).
    @Published var combinedNotice: String?
    /// Did the BOARD leg actually flash during the run that just finished? `combinedCtx` is torn
    /// down at the terminal, so the card cannot ask it after the fact - and the PARTIAL copy has to
    /// say what really happened. A co-processor-only run that fails never touched the board, and
    /// telling the user "Board updated" there is simply false.
    @Published var combinedS3Updated: Bool = false
    /// Live context for the running combined flow; nil when idle. Class so the timer mutates it.
    var combinedCtx: CombinedUpdateContext?
    /// Drives the elapsed clock and polls the two sub-engines while the combined flow runs.
    var combinedTimer: Timer?
    #if targetEnvironment(macCatalyst)
    /// Holds this Mac awake while any of the three update states runs (set up in init).
    private var macUpdateAwake: AnyCancellable?
    /// The number last put on the Dock (macUpdateDockBadge). Nil until init sends one, which
    /// replaces whatever a run that never reached willTerminate left there.
    private var macDockBadgeSent: Int?
    /// The store revision the last enqueued log write holds (persistDetections), for the quit.
    private var macEnqueuedRevision: UInt64?
    #endif

    // Detections keyed by Detection.id (type:mac), plus arrival time so the feed
    // can sort most-recent-first.
    private var store: [String: Detection] = [:]
    private var lastSeen: [String: Date] = [:]
    private var rssiHistory: [String: [Int]] = [:]
    private var trackHistory: [String: [CLLocationCoordinate2D]] = [:]   // drone flight paths
    private var firstSeenAt: [String: Date] = [:]
    private var capturedLoc: [String: CLLocationCoordinate2D] = [:]
    /// Latest LIVE sighting captured specifically during the currently armed contribution window.
    /// This ledger, not the coalesced UI projection or the session-wide store, defines bounded
    /// membership. Replay/history rows never enter it, while a device first heard before Start
    /// enters as soon as it produces a new live sighting. Keeping row fields, one clock instant,
    /// and the phone fix together makes `.exact` truthful and prevents session-old observer GPS
    /// from being paired with an in-window timestamp.
    private struct ContributionLiveSample {
        let detection: Detection
        let observedAtMs: Int64
        let coordinate: CLLocationCoordinate2D?
    }
    private var contributionCaptureStartMs: Int64?
    private var contributionLiveSamples: [String: ContributionLiveSample] = [:]
    /// Strongest RSSI among samples that carried the `capturedLoc` observer coordinate. RSSI is a
    /// distance proxy (stronger = closer), so the first located sighting is usually the worst
    /// estimate (edge of range) and the pair chases the strongest located sample instead. Paired
    /// with capturedLoc everywhere it is set, persisted, loaded, and cleared so an unlocated loud
    /// sample can never desynchronise the peak from the coordinate it qualifies.
    private var bestRssi: [String: Int] = [:]
    /// Peakless observer pairs a shipped iOS build checkpointed, kept for every row that carries
    /// one (`legacyObserverPairToKeep` says which and why). Never a pin: nothing that draws reads
    /// it. Read only by the checkpoint write-back and the standard export snapshot, and the export
    /// reads it only where the row has no pin. An entry lives as long as its row: no pin retires
    /// it, and it is cleared at every site that clears capturedLoc.
    private var legacyObserverPair: [String: CLLocationCoordinate2D] = [:]
    /// Per-tracker breadcrumb trail of the PHONE's position over time, so a separated tag that
    /// stays with us across many places draws a visible path. Rate- and distance-gated on the way
    /// in (see the tracker block in ingestDetection); capped, session-only, never persisted -
    /// exactly like trackHistory. lastCrumbAt holds the last append time per id for the rate gate.
    private var crumbHistory: [String: [CLLocationCoordinate2D]] = [:]
    private var lastCrumbAt: [String: Date] = [:]
    /// When this device's FIRST crumb was dropped, i.e. the START of its crumb window.
    ///
    /// Separate from firstSeenAt, and the difference is the whole point: firstSeenAt is when the
    /// device was first HEARD and it is PERSISTED across launches, while crumbs begin later (the
    /// first fresh fix after the sighting) and are session-only. Scoring a follow window from
    /// firstSeenAt therefore narrated a duration the trail does not cover, and let the band time
    /// floors be satisfied by time that contains no crumbs at all. Torn down in lockstep with
    /// lastCrumbAt at EVERY site, because a stamp that outlives its crumbs is exactly the stale
    /// input this exists to remove.
    private var firstCrumbAt: [String: Date] = [:]

    /// What ingestHistory filed for a row, and how honest the time on it is. Keyed by detection
    /// id but carrying the STAMP it applies to, because the two can disagree: a device replayed
    /// from the buffer and THEN heard live keeps its buffered firstSeenAt (the live path only
    /// stamps a FIRST sighting) while its lastSeen becomes a real clock reading. Asking with the
    /// stamp in hand is the only way to tell those two apart, which is the same rule the older
    /// isApproxTime followed. `boot` and `seq` are kept so a record the board could not date can
    /// still be bounded and ordered once the rest of the drain arrives.
    private struct HistoryStamp {
        let stamp: Date
        let boot: UInt32?
        let seq: UInt32
        var basis: TimeBasis
    }
    private var histBasis: [String: HistoryStamp] = [:]
    /// Per-boot min/max of the timestamps the board DID resolve, in wall-clock time. These are the
    /// anchors every unanchored boot gets bracketed against. NOT per-drain: boot counters are
    /// monotonic, so a boot anchored in an earlier session bounds this session's records just as
    /// soundly - rebuilt from the persisted log on reload and extended by every drain, exactly like
    /// Android's bootMinAt/bootMaxAt. Cleared only with the rows it was derived from (clear log /
    /// in-memory reset), or a wiped log's anchors would bracket records whose basis is gone.
    private var histAnchoredBoots: [UInt32: (min: Date, max: Date)] = [:]
    /// When this drain's {"epoch"} push went out. The board writes its anchor on receiving that
    /// push, so this is the app's own record of the anchor moment, which is what the precision
    /// estimate measures drift over.
    private var syncStartedAt: Date?
    private let ignoreKey = "acab.ignoredDevices"
    private let watchKey = "acab.watchedDevices"
    private let watermarkKey = "acab.seenWatermark"   // "mark all seen" baseline
    private let seenWatermarkSeededKey = "acab.seenWatermarkSeeded"   // first-open baseline set once
    /// Second "mark all seen" baseline, for the PSEUDO-TIME band (undateable buffered rows).
    /// Those rows' near-epoch stamps are ordering keys that get renumbered on every clean drain
    /// end (resolveBracketedHistory), so a stamp-value watermark there would go stale on the next
    /// renumber; the board's buffer seq is the stable recency axis underneath the stamps, and it
    /// is the same quantity Android's approxWatermark encodes (HIST_PSEUDO_BASE - seq*1000).
    /// 0 = nothing marked seen yet, so a first drain of undateable records reads as New.
    private var approxSeenSeq: UInt32 = 0
    private let approxSeenSeqKey = "acab.approxSeenSeq"
    private let alertModeKey = "acab.alertMode"
    /// Set once the stored mode has been through alertModeKeptFromLegacyStore. From then on only a
    /// user pick, or a mode on a phone that already stores one, is ever stored (setAlertMode).
    /// Android twin: KEY_ALERT_MODE_ORIGIN_AWARE in AcabBleManager.kt.
    private let alertModeOriginAwareKey = "acab.alertModeOriginAware"
    /// The alert mode THIS phone stores: the user picked one here, or one was already stored at
    /// launch. setAlertMode is the only writer of alertModeKey, and it stores an app-origin mode
    /// (Desert's mute or restore) only on a phone that already stores one. Nil on a fresh install,
    /// a reinstall, cleared data and a second phone until the user picks; such a phone mirrors the
    /// board and writes nothing at connect (connectBuzzerWrite, mirroredAlertMode). Kept apart
    /// from `alertMode` because a stored Buzzer mirrors a muted board in memory (reconcileBuzzer),
    /// and that mirror must never become what a later connect asserts.
    /// Android twin: hasStoredAlertMode in AcabBleManager.
    private var storedAlertMode: AlertMode?
    private var hasStoredAlertMode: Bool { storedAlertMode != nil }
    /// A mode this phone set on THIS link (setAlertMode, either origin). reconcileBuzzer keeps the
    /// board at it (and keeps re-sending a mute the board has not taken) instead of mirroring. On a
    /// phone with NO stored mode an app-origin mode (Desert's mute or restore) lives only here and
    /// is never stored; a stored Buzzer this phone did not set on this link mirrors the board
    /// (connectBuzzerWrite). It is cleared where every link STARTS
    /// (didConnect), and that clear is the guarantee: the first status frame of a link is
    /// reconciled before READY, and some teardowns reach neither didDisconnect nor clearConnection
    /// (disconnect() during setup nils the peripheral, so its didDisconnect is ignored as a stray;
    /// the OTA reboot-wait branch of disconnect()). It is also cleared on disconnect, in
    /// clearConnection and at READY. Stored instead, it made the phone assert a mode nobody picked on every later
    /// connect: a Desert on-and-off from a second phone un-muted a board muted elsewhere
    /// (security review 2026-09-29, re-review). Android twin: appHeldAlertModeThisLink.
    private var appHeldAlertModeThisLink = false
    /// A USER pick made while no board session was ready. The Desert restore offer is the control
    /// that allows it: the connect screen and a locked Beacon page still draw it. Its own board
    /// write had no link to ride, so the next READY writes it (connectTimeBuzzerWrite) and holds it
    /// for that link; until then reconcileBuzzer treats it as held, so the link's first status
    /// frame, reconciled before READY, cannot mirror it away. Cleared at READY.
    private var alertModePickedWhileAway = false

    /// What the connect path writes to the buzzer: see connectBuzzerWrite. The STORED mode, not
    /// `alertMode`, which a mirror may have moved. A property, not an expression at the call site,
    /// so BeaconsTests can pin exactly what the manager hands it.
    var connectTimeBuzzerWrite: Bool? {
        connectBuzzerWrite(hasStoredMode: hasStoredAlertMode, mode: storedAlertMode ?? alertMode,
                           pickOwed: alertModePickedWhileAway)
    }
    private let lastSeqKey = "acab.lastSeq"   // persisted across disconnects; survives relaunch
    private let replayCursorKey = "acab.replayCursorV2" // one atomic "generation:sequence" tuple
    private let redactKey = "acab.redactLockScreen"

    // Offline detection buffer. The board buffers detections (encrypted at rest with
    // our key) while we're away, then replays them on {sync}. We file replayed records
    // into the same store + dedup as live ones, but with their original timestamp and
    // no alert.
    @Published private(set) var bufferingOn = false   // mirrors the board's "bufon"
    @Published private(set) var bufferWiping = false  // mirrors the board's "wiping": a deferred buffer erase is still sweeping (absent = idle)

    // Broad Motorola Solutions OUI match ("moto"), a SUB-toggle underneath the body-cam
    // category. It used to share the body-cam switch, so quieting the noisy vendor proxy also
    // silenced the conf-90 Axon BWCDEVICE payload match; the board splits them now.
    // Pre-split firmware omits the key entirely. That build has no separate switch (the broad
    // match rides the body-cam toggle), so absent = ON, and `motorolaSupported` stays false so
    // Settings can drop a control that board would ignore. Both are recomputed from every
    // status frame, so reconnecting to an older board corrects them on its first frame.
    @Published private(set) var motorolaOn = true
    @Published private(set) var motorolaSupported = false

    // Reconnect replay UX. True from the moment we ask the board to replay (on reconnect)
    // until the end sentinel arrives; feeds the subtle "syncing offline log" indicator.
    // offlineSyncCount is the running tally filed this drain, for the optional live count.
    @Published private(set) var syncingOfflineLog = false
    @Published private(set) var offlineSyncCount = 0
    @Published private(set) var offlineSyncTotal = 0   // total this drain, from {"hist":"begin"}; 0 = unknown
    // One-shot, published only when a drain finished with records buffered (n > 0). Drives
    // the transient count banner; cleared on view / dismiss. Not persisted across launches.
    @Published var offlineSyncBanner: OfflineSyncSummary?
    // One-shot: unreadableLogNoticeText when the launch load found a saved log it could not decode
    // and moved it aside (setAsideUnreadableLog) instead of letting the next checkpoint overwrite
    // it. Nil otherwise. In memory only, and the renamed file is never read again (Clear Log
    // deletes it, and clears this notice with it), so it is raised at most once per unreadable
    // file. The Log renders it outside sample data and calls dismissUnreadableLogNotice.
    // TWIN: unreadableLogNotice in AcabBleManager.kt.
    @Published private(set) var unreadableLogNotice: String?
    func dismissUnreadableLogNotice() { unreadableLogNotice = nil }
    /// Android's UNREADABLE_LOG_NOTICE byte for byte. Lowercase-first body copy.
    #if targetEnvironment(macCatalyst)
    static let unreadableLogNoticeText =
        "an earlier saved log could not be opened, so this Mac kept it aside and started a new one."
    #else
    static let unreadableLogNoticeText =
        "an earlier saved log could not be opened, so this phone kept it aside and started a new one."
    #endif

    private var histReceived = 0                       // records counted this drain (filed OR ignored)
    private var lastGoodSeq: UInt32 = 0                // highest contiguous seq filed this drain
    private var histHighestSeq: UInt32 = 0             // highest seq actually RECEIVED this drain
    /// True only after THIS attempt's begin sentinel. `n == 0` is a valid begin, so total cannot
    /// stand in for this bit; an end without it has no authority to finalize a generation/cursor.
    private var histBeginSeen = false
    private var histResyncs = 0                        // gap re-syncs issued this connection
    private let histResyncCap = 2                      // matches Android; at the cap, accept the drain as-is
    private var histPseudoTick = 0                     // monotonically-decreasing pseudo-time source for approx records
    /// Base for the order-only pseudo-time ingestHistory stamps onto buffered records the board
    /// had no clock for. Sits just above epoch, far below any real wall clock, so every pseudo
    /// stamp (base - tick) sorts before every real capture AND isApproxTime can separate the two
    /// time axes. The single source of truth for both the stamp math and isApproxTime, so they
    /// can never drift. Mirrors Android's HIST_PSEUDO_BASE.
    private let histPseudoBase = Date(timeIntervalSince1970: 1)
    private let notifHaptic = UINotificationFeedbackGenerator()
    private let impactHaptic = UIImpactFeedbackGenerator(style: .medium)

    /// Per-device haptic cooldown. THE COOLDOWN IS THE EDGE, NOT `firstTime`.
    ///
    /// This is the same defect DetectionNotifier already fixed for notifications, left behind on
    /// the haptic line. `firstTime` is `store[d.id] == nil`, and the store is PERSISTED across
    /// launches (init -> loadPersistedDetections), so a device seen in ANY earlier session was
    /// never "first" again and could never buzz. On a commute past the same hardware that is every
    /// device, which is why the vibrate setting read as doing nothing at all. See the DESIGN RULES
    /// block in DetectionNotifier.swift, which spells out this exact trap.
    ///
    /// Deliberately NOT shared with the notifier's table: a silent board is not a silent phone, and
    /// one shared cooldown would let a notification suppress a haptic or the reverse. Bounded the
    /// same way the notifier's is, which matters in Desert mode where one drive sees thousands of
    /// MACs.
    private var lastHapticByMac: [String: Date] = [:]
    private static let hapticCooldown: TimeInterval = 600   // 10 min, matches DetectionNotifier

    private let locationManager = CLLocationManager()
    /// A one-shot precision request while the HERE menu waits for a usable fix. Persisted place
    /// rules keep the same accuracy target so their 50 m boundary remains meaningful.
    private var awaitingHereFix = false
    /// Published permission state gives SwiftUI an explicit, live model for denied/restricted
    /// recovery instead of relying on an unrelated BLE publication to refresh the screen.
    @Published private(set) var locationAuthorizationStatus: CLAuthorizationStatus = .notDetermined
    /// The whole CLLocation, not just its coordinate, because the coordinate alone can't be tested
    /// for freshness even in principle. See freshCoord.
    private var lastFix: CLLocation?
    /// Last-known coordinate, no expiry. Only for centering a map, never for stamping a detection
    /// or for the board uplink.
    private var lastCoord: CLLocationCoordinate2D? { lastFix?.coordinate }
    /// The phone's position, but only if the fix is actually recent enough to describe where we are
    /// NOW. lastFix is a last-seen value: location only runs while something needs it, so the
    /// moment it stops (disconnect, Drive mode off, leaving the tour) the value holds forever, and
    /// a frozen coordinate is not a missing coordinate, it pins the rest of the drive on the
    /// driveway, in the map and in the exported CSV both. CLLocationCoordinate2DIsValid can't catch
    /// it: a two-hour-old coordinate is a valid coordinate. Nor is a cold launch safe, since
    /// startUpdatingLocation delivers CoreLocation's own cached fix first and that can be any age.
    /// 2 minutes matches Android's FIX_MAX_AGE_NANOS. Accuracy is gated too
    /// (locationFixSupportsObserver): an invalid fix, or one wider than
    /// observerFixMaxAccuracyMeters, never becomes a pin, a breadcrumb or the board's lat/lon.
    private var freshCoord: CLLocationCoordinate2D? {
        guard locationAuthorized, let f = lastFix,
              locationFixSupportsObserver(f.timestamp, horizontalAccuracy: f.horizontalAccuracy,
                                          now: .now) else { return nil }
        return f.coordinate
    }

    /// Stricter coordinate for a 50-meter HERE rule. Observer geotagging can honestly retain a
    /// coarser fresh fix (up to observerFixMaxAccuracyMeters); a binary geofence cannot claim the
    /// phone is inside a radius smaller than the fix's uncertainty.
    private var freshHereCoord: CLLocationCoordinate2D? {
        guard locationAuthorized, let f = lastFix,
              CLLocationCoordinate2DIsValid(f.coordinate),
              locationFixSupportsHere(f.timestamp, horizontalAccuracy: f.horizontalAccuracy,
                                      now: .now) else { return nil }
        return f.coordinate
    }

    private let liveActivity = LiveActivityController()   // Dynamic Island / Lock Screen counter
    /// Per-category phone notifications (see DetectionNotifier). Independent of alertMode.
    let notifier = DetectionNotifier()
    /// Enabled-detector set as last pushed to the Live Activity, so a status frame only forces an
    /// activity update when the toggles actually changed (see ingestStatus).
    ///
    /// MUST be cleared when a link is (re)established. Otherwise the first status frame of the next connection
    /// compares equal to this stale value, the push is suppressed, and the drive surface stays on
    /// the fallback five columns for the rest of the session.
    private var lastPushedEnabled: [String]?
    // Drive-mode link-loss grace. A live disconnect flips the Live Activity to
    // "Reconnecting…" and keeps it up briefly, so a transient BLE dropout mid-drive (a
    // parking structure, the board two cars back at a light) doesn't tear Drive mode down -
    // and iOS won't let us restart a Live Activity from the background, so we can't simply
    // end and re-add it on reconnect. But a board that actually powered off (parked, walked
    // away) never comes back, and the counter must NOT sit frozen on the Lock Screen
    // forever. If nothing reconnects within this window, end the activity. The controller's
    // 8-minute staleDate is the last-ditch backstop if even this timer never fires (app
    // suspended with location denied).
    private var driveLinkGrace: Timer?
    private let driveLinkGraceInterval: TimeInterval = 120
    // Per-category live counts, maintained in publishDetections() so the Live Activity
    // snapshot is O(1) instead of re-scanning the store on every detection notify.
    private var liveCounts = (alpr: 0, drones: 0, body: 0, trackers: 0, glasses: 0, cameras: 0)
    // The most recent live detection's category + time, remembered so foreground
    // reconciles and setting toggles don't wipe the activity's "last ALPR 2m ago" footer.
    private var lastLiveKind = ""
    private var lastLiveSeen = Date()
    // Floor between ESCALATED (immediate, coalescer-bypassing) Live Activity pushes. Every
    // first sighting used to escalate, so a dense crowd was a sustained per-device
    // ActivityKit flood (widget re-renders, budget throttling, battery). Excess first
    // sightings fall through to the controller's own coalescer, never dropped. Same 30 s as that
    // coalescer: each push costs a full on-disk re-archive in the widget extension (see
    // LiveActivityController.minGap), and in Desert mode first sightings of trackers alone arrive
    // faster than any shorter floor. Detection alerts are separate (DetectionNotifier) and stay
    // immediate.
    private var lastEscalatedPush = Date.distantPast
    private let escalateMinGap: TimeInterval = 30

    // Live-feed performance. A Desert-mode firehose can fire detection notifies far
    // faster than SwiftUI can diff a list, so we (1) cap the published array at the
    // most-recent `liveFeedCap` rows and (2) coalesce republishes to a few Hz.
    private let liveFeedCap = 5000                 // most-recent rows kept (map + list + backing store). High enough to just keep logging through any real session (~5MB); still bounded so a marathon Desert firehose can't exhaust memory. Past the cap, rows leave by storeEvictionVictims.
    private var publishTimer: Timer?               // pending coalesced republish
    private var muteExpiryTimer: Timer?
    /// O(1) lookup used by every incoming detection and every rendered log row. Rebuilt only when
    /// a managed rule, Location fix/authorization, or expiry boundary changes; the former computed
    /// array filtered all 256 rules on each hot-path lookup.
    private var activeIgnoredMacSet = ListEntries()
    /// Entries whose rule holds back this phone's alerts (placeRuleSuppressesAlerts): every active
    /// rule plus a place rule still waiting for a usable fix. Built in the same pass as
    /// activeIgnoredMacSet; read per live packet at the haptic and notification gate in ingest.
    private var alertSuppressedMacSet = ListEntries()
    private var watchedMacSet = ListEntries()
    private var publishedActiveIgnoredMacs = ListEntries()
    private var liveNearbyTimer: Timer?
    /// Main-thread generation gate for persistQueue loads. All mutations happen at UI/CB entry
    /// points on main; the background decoder carries only the immutable token it was given.
    private var persistedDetectionLoadGate = PersistedDetectionLoadGate()
    /// Write-ahead Clear intent. It outlives this manager/process and is retired only after the
    /// serialized detections file is confirmed absent. Kept in `defaults`, set by init(defaults:).
    private let persistedDetectionClearTombstone: PersistedDetectionClearTombstone
    /// The one store for every preference this manager owns: the seen watermark, its seeded flag
    /// and approxSeenSeq, alert mode and the Desert restore target, lock-screen redaction, the
    /// replay cursor, the list clear-pending flags, the legacy ignore/watch keys and the Clear
    /// tombstone above. No method here names the standard store directly; the app reaches it
    /// through init(). Injectable because a hosted unit test's standard store is the host app's
    /// own container on that simulator: a seen watermark the real app left in one simulator's
    /// container failed an ExportTests unseen-lens assertion there and passed it on the others.
    /// NOT covered, each with its own owner: DriveModeState's App Group suite, widgetDefaults, and
    /// DetectionNotifier's per-category toggles.
    private let defaults: UserDefaults
    /// Tokens for the block observers registered in init(defaults:), so deinit can remove them.
    /// See observe().
    private var notificationObservers: [NSObjectProtocol] = []
    /// True once loadProtectedFilesIfAvailable has read the lists and the history. Until then no
    /// central exists, so nothing can be filed or pushed over empty lists (see that function).
    private var protectedFilesLoaded = false
    #if targetEnvironment(macCatalyst)
    /// The pending retry of a load that found the files unreadable (scheduleProtectedLoadRetry).
    private var protectedLoadRetryTimer: Timer?
    #endif
    private var lastPublish = Date.distantPast     // when we last pushed to @Published
    private let publishInterval: TimeInterval = 0.3   // ~3 Hz ceiling on UI updates
    // Backgrounded, nothing is on screen, yet every publish still re-renders the mounted SwiftUI
    // tabs (Log sections, Dashboard snapshot, Map annotations). At the Desert-mode store cap that
    // held the main thread at 82-96% CPU, and iOS killed the app five times on 2026-11-14
    // (cpu_resource_fatal: over 80% CPU for 60 s while Non-Frontmost). The Live Activity has its
    // own liveNearbyRefreshInterval timer and first-sighting pushes call publishDetections()
    // directly, so only the Log/Map/Dashboard feed and the store-cap eviction slow down here.
    private let backgroundPublishInterval: TimeInterval = 5
    private let liveNearbyRefreshInterval: TimeInterval = 5

    /// What `shared` calls, so the app always runs on the standard store.
    override convenience init() {
        self.init(defaults: .standard)
        // Launch sweep of export/share temp dirs older than ExportTempCache.maxAge (see there).
        // Here and not in init(defaults:) so a test-built manager never sweeps the host's tmp.
        // A utility-queue hop keeps directory enumeration off the cold-start main thread.
        let tmp = FileManager.default.temporaryDirectory
        DispatchQueue.global(qos: .utility).async {
            ExportTempCache.sweep(root: tmp, olderThan: ExportTempCache.maxAge)
        }
    }

    /// BeaconsTests passes a throwaway suite here, so the preferences listed on the `defaults`
    /// property are neither read from nor written to the real install.
    init(defaults: UserDefaults) {
        self.defaults = defaults
        persistedDetectionClearTombstone = PersistedDetectionClearTombstone(defaults: defaults)
        super.init()
        rememberedBoard = RememberedBoardStore(defaults: defaults).load()
        enabledPhoneNotificationTypes = Set(DetectionNotifier.notifiableTypes
            .filter { DetectionNotifier.isEnabled($0) }
            .map(\.rawValue))
        // Seed the stored authorization before loading mutes/history. `freshCoord` deliberately
        // reads this published mirror so a revoked grant invalidates place rules immediately.
        locationAuthorizationStatus = locationManager.authorizationStatus
        muteExpiryTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            self?.refreshMutePolicy()
        }
        if let t = defaults.object(forKey: watermarkKey) as? Double {
            seenWatermark = Date(timeIntervalSince1970: t)
        }
        approxSeenSeq = UInt32(clamping: defaults.integer(forKey: approxSeenSeqKey))
        // A launch that began while the phone was locked finishes here, once the files can be read.
        // Registered before the first attempt so an unlock between the two cannot be missed.
        observe(UIApplication.protectedDataDidBecomeAvailableNotification) { [weak self] _ in
            guard let self, !self.protectedFilesLoaded else { return }
            self.loadProtectedFilesIfAvailable()
            if self.bluetoothAuthorization == .allowedAlways { self.initializeCentral() }
        }
        loadProtectedFilesIfAvailable()
        // Nil-check on purpose: a missing value keeps the shipped default (counts visible),
        // while a stored Bool is the user's explicit past choice and always wins.
        if let v = defaults.object(forKey: redactKey) as? Bool { redactLockScreen = v }
        // Keep the Drive-mode toggle honest: the controller flips it back off if the Live
        // Activity ends or the user swipes it away, and re-adopts one still running from a
        // previous launch (so a relaunch mid-drive resumes instead of orphaning it).
        liveActivity.onInactive = { [weak self] reason in
            self?.driveLinkGrace?.invalidate(); self?.driveLinkGrace = nil   // activity is gone; nothing to auto-end
            self?.liveNearbyTimer?.invalidate(); self?.liveNearbyTimer = nil
            // A swipe dismissal is an explicit surface-level Off. A plain .ended state is
            // ambiguous (system lifecycle/budget, or an intent that already wrote its choice), so
            // preserve wanted there. This distinction prevents both unwanted resurrection after a
            // swipe and unwanted preference loss after system retirement.
            if self?.demoMode != true, !shouldPreserveLiveModeIntent(after: reason) {
                self?.setDriveModeWanted(false)
            }
            self?.driveModeOn = false
            self?.stopLocationIfIdle()   // Drive mode was the only thing holding location, disconnected
        }
        // Best-effort: end the Drive-mode Live Activity when the app is force-quit, so the
        // Dynamic Island / Lock Screen counter doesn't linger. willTerminate only fires
        // while the app is actually running in the background - during Drive mode that comes
        // from the location updates (when location is granted), NOT bluetooth-central alone,
        // which iOS suspends between events. A suspended app (e.g. location denied) can be
        // killed without willTerminate; the activity's staleDate + the next-launch
        // adoptExisting() reconcile are the backstops there. endBlocking waits for ActivityKit
        // to take the dismissal before we return, since the process is about to die.
        observe(UIApplication.willTerminateNotification) { [weak self] _ in
            #if targetEnvironment(macCatalyst)
            self?.macBeforeQuit()
            #endif
            self?.liveActivity.endBlocking()
            // The link dies with the process; leave the home widget honest rather than frozen
            // on "connected". (Best-effort, same caveat as endBlocking: a suspended app may
            // never reach here, but the widget also degrades on its own next refresh.)
            self?.widgetDefaults?.set(false, forKey: "w_connected")
            WidgetCenter.shared.reloadAllTimelines()
        }
        // Checkpoint the live log on the way out. Backgrounding is when a session ends and when
        // the app is about to be jetsammed or force-quit (a swipe-away backgrounds first), and
        // the board buffers nothing while we're connected, so this is the last chance to get the
        // drive onto disk. willTerminate is too late for an async write. With no live link and
        // Live Mode off nothing keeps the process running once it is backgrounded, so the write
        // runs under a background task that ends in its completion: a checkpoint suspended
        // mid-encode is silently lost (the atomic write only keeps the old file intact).
        observe(UIApplication.didEnterBackgroundNotification) { [weak self] _ in
            guard let self else { return }
            self.endCheckpointBackgroundTask()   // one still open from a quick background/foreground
            let task = UIApplication.shared.beginBackgroundTask(withName: "acab.checkpoint") { [weak self] in
                self?.endCheckpointBackgroundTask()
            }
            self.checkpointBackgroundTask = task
            self.checkpointLive { [weak self] _ in
                guard let self, self.checkpointBackgroundTask == task else { return }
                self.endCheckpointBackgroundTask()
            }
            // Park a running connect scan: nothing consumes its results while backgrounded, and
            // with the bluetooth-central background mode a service-filtered scan otherwise keeps
            // the radio lit for days ("board off, tapped Scan, pressed Home"). Stop the radio
            // work directly but LEAVE connectionState == .scanning as the resume flag; the
            // foreground observer below re-issues the scan. Auto-reconnect is unaffected: it
            // rides a parked central.connect, not a scan.
            if self.connectionState == .scanning {
                BLETrace.log("scan parked (app in background)")
                self.central?.stopScan()
            }
        }
        // Resume the parked connect scan when the user comes back to it.
        observe(UIApplication.willEnterForegroundNotification) { [weak self] _ in
            guard let self else { return }
            // A backgrounded trailing publish can be up to backgroundPublishInterval away; flush it
            // so the user never comes back to a feed seconds stale.
            if self.publishTimer != nil { self.publishDetections() }
            // Re-read notification permission on EVERY foreground, not just at launch. A user who
            // grants it in iOS Settings mid-session would otherwise stay silently unauthorized for
            // the whole process, with green toggles over a dead feature.
            self.notifier.refreshAuthorization()
            self.locationAuthorizationStatus = self.locationManager.authorizationStatus
            self.loadProtectedFilesIfAvailable()   // no-op unless the launch began locked
            self.retryPendingDetectionClear(checkpointCurrentStoreOnSuccess: true)
            self.retryManagedListPersistence()
            // If permission changed in Settings while the first-use manager was deferred, create
            // it now without requiring a relaunch. Denied/restricted remain an actionable state.
            if self.central == nil {
                switch self.bluetoothAuthorization {
                case .allowedAlways: self.initializeCentral()
                case .denied, .restricted: self.connectionState = .unauthorized
                case .notDetermined: self.connectionState = .idle
                @unknown default: self.connectionState = .unknown
                }
            }
            guard self.connectionState == .scanning else { return }
            self.startScan()
        }
        // A Control Center intent can execute after the scene's active transition when the app was
        // already warm. Its in-process notification closes that ordering gap; a cold/cross-process
        // invocation is still covered by ACABApp's foreground reconciliation of shared defaults.
        observe(.driveModeIntentChanged) { [weak self] _ in
            self?.scheduleDriveModeReconcile()
        }
        // App Intents may execute in the widget extension even though openAppWhenRun foregrounds
        // the app. A process-local notification cannot cross that boundary, so mirror the handoff
        // through Darwin notification center. Shared defaults still carry the value if launch
        // happens after the post; this callback closes the warm/cold-launch ordering race.
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            Unmanaged.passUnretained(self).toOpaque(),
            { _, observer, _, _, _ in
                guard let observer else { return }
                let manager = Unmanaged<BLEManager>.fromOpaque(observer).takeUnretainedValue()
                DispatchQueue.main.async {
                    if !manager.demoMode { manager.driveModeWanted = DriveModeState.wanted }
                    manager.scheduleDriveModeReconcile()
                }
            },
            driveModeDarwinNotification.rawValue,
            nil,
            .deliverImmediately)
        // Do not adopt here. At initialization there is no ready encrypted session yet and the
        // Location state has not been acted on; reconcileDriveMode owns adoption after both gates.
        notifier.refreshAuthorization()   // trust the system's answer, not our own last request
        var storedAlertMode = AlertMode(rawValue: defaults.string(forKey: alertModeKey) ?? "")
        if !defaults.bool(forKey: alertModeOriginAwareKey) {
            // Once per install: see alertModeKeptFromLegacyStore for why a legacy Buzzer is dropped.
            storedAlertMode = alertModeKeptFromLegacyStore(storedAlertMode, desertSaved: alertModeBeforeDesert)
            if storedAlertMode == nil { defaults.removeObject(forKey: alertModeKey) }
            defaults.set(true, forKey: alertModeOriginAwareKey)
        }
        alertMode = storedAlertMode ?? .buzzer   // shown until a status frame says otherwise
        self.storedAlertMode = storedAlertMode
        // Republish a restore offer left over from a previous run, so a Desert run the board ended
        // behind our back does not become a silence with nothing on screen saying why. Assigning
        // the mirror directly, NOT through desertAlertModeState: this is a read of what is already
        // stored, so routing it through the setter would only compare it against itself. The saved
        // half needs no line here; it is read straight from UserDefaults wherever it is used.
        pendingAlertModeRestore = desertAlertModeStateFromStorage(storedDesertAlertModeState).offered
        locationManager.delegate = self
        updateLocationDesiredAccuracy()
        locationManager.activityType = .automotiveNavigation   // what this actually is: tagging hits from a moving car
        switch bluetoothAuthorization {
        case .allowedAlways:
            initializeCentral()   // returning user: preserve normal reconnect/background startup
        case .denied, .restricted:
            connectionState = .unauthorized
        case .notDetermined:
            connectionState = .idle   // rationale + user CTA appear before CBCentralManager exists
        @unknown default:
            connectionState = .unknown
        }
        #if targetEnvironment(macCatalyst)
        // A Mac that idles to sleep drops the link mid-update. While any update runs, hold off
        // idle sleep of the Mac and its display, and App Nap while the window is hidden or
        // minimized. Closing the lid still sleeps it: the update card says to keep the lid open.
        // @Published sends before the property changes, so read the values handed in.
        var activity: NSObjectProtocol?
        macUpdateAwake = Publishers.CombineLatest3($otaState, $nrfDfuState, $combinedState)
            .map { (ota: OTAState, nrf: NrfDfuState, combined: CombinedUpdatePhase) in
                ota.isRunning || nrf.isRunning || combined.isRunning
            }
            .removeDuplicates()
            .sink { (running: Bool) in
                if running, activity == nil {
                    activity = ProcessInfo.processInfo.beginActivity(
                        options: [.userInitiated, .idleDisplaySleepDisabled], reason: "Beacon firmware update")
                } else if !running, let held = activity {
                    ProcessInfo.processInfo.endActivity(held)
                    activity = nil
                }
            }
        macUpdateDockBadge()
        // Sent again once notifications may have been allowed: on each activation (System
        // Settings) and when the app's own prompt is allowed. The memo would otherwise hold back
        // a number sent while they were not.
        observe(UIApplication.didBecomeActiveNotification) { [weak self] (_: Notification) in
            self?.macDockBadgeSent = nil
            self?.macUpdateDockBadge()
        }
        notifier.macOnAllowed = { [weak self] in
            self?.macDockBadgeSent = nil
            self?.macUpdateDockBadge()
        }
        #endif
    }

    /// Register a block observer on the default center and KEEP its token, so deinit can retire it.
    /// A block observer is not tied to the object that armed it: the token is the only handle.
    private func observe(_ name: Notification.Name,
                         _ handler: @escaping (Notification) -> Void) {
        notificationObservers.append(
            NotificationCenter.default.addObserver(forName: name, object: nil,
                                                   queue: .main, using: handler))
    }

    /// Almost always `shared`, which lives for the process - but init(defaults:) is not private
    /// and BeaconsTests builds short-lived instances, so everything armed above has to be
    /// retirable.
    /// The Darwin observer is the one that matters: it is keyed on a RAW unretained pointer to
    /// self, so a driveModeIntentChanged post after this object is gone would call
    /// takeUnretainedValue() on freed memory. The timers are retained by the run loop rather than
    /// by us, so an uninvalidated repeating one keeps firing for the life of the process.
    deinit {
        CFNotificationCenterRemoveEveryObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                                Unmanaged.passUnretained(self).toOpaque())
        for token in notificationObservers { NotificationCenter.default.removeObserver(token) }
        for timer in [muteExpiryTimer, publishTimer, liveCheckpointTimer, liveNearbyTimer,
                      driveLinkGrace, widgetReloadTimer, widgetSampleTimer, connectTimeoutTimer,
                      secureReadinessTimeoutTimer, scanTimeoutTimer, statusPollTimer,
                      otaStallTimer, combinedTimer, managedListRetryTimer] {
            timer?.invalidate()
        }
    }

    /// Reads the mute and watch lists and the detection history, once. A lock-screen intent can
    /// cold-launch the app while the phone is locked, when these protected files (closed, under
    /// completeFileProtectionUnlessOpen) cannot be opened, and every load here treats an unreadable
    /// file like a missing one. The
    /// next save would then replace the real lists and the real history. So nothing is read, and
    /// no board session starts (armReconnect, the only automatic connect, waits on this), until
    /// protected data is available. The central itself is created locked: iOS relaunches the app
    /// for Bluetooth restoration with the phone in a pocket and drops the held link unless a
    /// central with the restore identifier checks in within 15 s (bluetoothd's resurrection timer).
    /// TWIN: Android's managedListsReady gate.
    private func loadProtectedFilesIfAvailable() {
        guard !protectedFilesLoaded, UIApplication.shared.isProtectedDataAvailable else { return }
        #if targetEnvironment(macCatalyst)
        // The Mac answers isProtectedDataAvailable true with its screen locked, while every read of
        // these files fails and a write over them succeeds (measured 2026-12-10, macOS 27.2). So
        // the files answer for themselves, and no notification is waited for: the load is tried
        // again until they open. Not while sample data is up either: this would put the real lists
        // under the tour's, and exitDemo would then restore the empty lists the tour saved.
        guard !demoMode, protectedFilesReadable() else { scheduleProtectedLoadRetry(); return }
        #endif
        protectedFilesLoaded = true
        loadIgnored()
        pruneExpiredMutes()
        loadWatched()
        // A previous Clear may have been interrupted after its durable tombstone landed but before
        // the file disappeared. Resolve that intent synchronously before even scheduling a decode;
        // on failure loadPersistedDetections stays gated and foregrounding retries.
        retryPendingDetectionClear()
        loadPersistedDetections()   // bring back any history filed in a past session
        armReconnect()   // a board restored while locked has been waiting for these files
        if driveModeOn, !sessionHeldForUpdate { driveModeLinkLost() }   // its counter's grace starts now
    }
    #if targetEnvironment(macCatalyst)

    /// False while any protected file is there but cannot be opened (protectedFileState). One byte
    /// is enough to ask, so the launch pays nothing for a large log. Touches no manager state, so
    /// loadPersistedDetections may call it from persistQueue.
    private func protectedFilesReadable() -> Bool {
        ![ignoreURL, watchURL, persistURL].contains { url in
            guard let url else { return false }
            return protectedFileState {
                _ = try FileHandle(forReadingFrom: url).read(upToCount: 1)
            } == .unreadable
        }
    }

    /// Try the load again shortly, and keep trying while the files stay unreadable (each failed
    /// attempt lands back here). Until one succeeds protectedFilesLoaded is false, which holds off
    /// auto-reconnect and, on the Mac, every write to these files (persistManagedList,
    /// persistDetections).
    private func scheduleProtectedLoadRetry() {
        guard protectedLoadRetryTimer == nil else { return }
        // ponytail: a 2 s poll for as long as a load is owed, so for as long as the screen stays
        // locked. macOS posts nothing at the unlock (measured 2026-12-10: no protected-data, app
        // or scene notification reached a copy launched under the lock). Swap this for a
        // notification if one ever arrives dependably.
        protectedLoadRetryTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: false) {
            [weak self] _ in
            self?.protectedLoadRetryTimer = nil
            self?.loadProtectedFilesIfAvailable()
        }
    }
    #endif

    // MARK: - Intent

    private func initializeCentral() {
        guard central == nil else { return }   // not gated on protectedFilesLoaded; see loadProtectedFilesIfAvailable
        #if DEBUG
        // DEBUG `-bluetoothIdle`: every path that would create the manager (launch, foreground,
        // a Scan for Beacons tap, leaving sample data) lands here and rests on idle instead, with
        // no CoreBluetooth object and no scan intent left armed.
        if debugBluetoothIdle {
            scanWhenCentralIsReady = false
            connectionState = .idle
            return
        }
        #endif
        connectionState = .unknown
        // The restore identifier asks iOS to keep this central's links and pending connects when
        // it ends the process for memory, and to relaunch the app with them (willRestoreState).
        // Without it, opening the camera at an event dropped the board until the app was reopened.
        // It must stay the same on every launch, or iOS has nothing to hand back.
        central = CBCentralManager(
            delegate: self, queue: nil,
            options: [CBCentralManagerOptionRestoreIdentifierKey: "tech.beacons.app.central"])
    }

    /// CBManager.authorization (a static read: no prompt, no radio), except under the DEBUG
    /// `-bluetoothIdle` hook, which reads as granted so the startup screen shows its allowed
    /// state. Every Bluetooth-permission branch in this class reads this, never CBManager directly.
    private var bluetoothAuthorization: CBManagerAuthorization {
        #if DEBUG
        if debugBluetoothIdle { return .allowedAlways }
        #endif
        return CBManager.authorization
    }

    /// True once Bluetooth is granted: ConnectView retires its pre-permission rationale and titles
    /// the scan button "Scan for Beacons" (bluetoothScanButtonTitle).
    var bluetoothGranted: Bool { bluetoothAuthorization == .allowedAlways }

    /// The only first-use Bluetooth path. Location is optional and requested contextually from
    /// features that need it (Map/HERE mute), not bundled into the required pairing flow.
    func startScanFromUser() {
        guard central == nil else { startScan(); return }
        switch bluetoothAuthorization {
        case .denied, .restricted:
            connectionState = .unauthorized
        case .allowedAlways, .notDetermined:
            scanWhenCentralIsReady = true
            initializeCentral()
        @unknown default:
            connectionState = .unknown
        }
    }

    /// Location is optional. Contextual callers explain why they need it; an existing grant simply
    /// starts updates when a connected session needs them.
    func requestLocationAccessIfNeeded() {
        guard !firstRunOnboardingActive else { return }
        locationAuthorizationStatus = locationManager.authorizationStatus
        if locationManager.authorizationStatus == .notDetermined {
            locationManager.requestWhenInUseAuthorization()
        } else {
            startLocationIfNeeded()
        }
    }

    /// HERE is a 50 m binary decision, so ask Core Location for a fix meaningfully tighter than
    /// the normal observer-geotagging target. The fix still has to pass horizontalAccuracy <= 50.
    func requestLocationForPlaceMute() {
        awaitingHereFix = true
        updateLocationDesiredAccuracy()
        requestLocationAccessIfNeeded()
    }

    func startScan() {
        guard let central else {
            // Automatic resume is allowed only for a previously-granted install. Never create the
            // first manager (and therefore a prompt) outside startScanFromUser().
            guard bluetoothAuthorization == .allowedAlways else { return }
            scanWhenCentralIsReady = true
            initializeCentral()
            return
        }
        guard central.state == .poweredOn else { return }
        discovered.removeAll()
        lastAdvertAt.removeAll()   // freshness stamps belong to the list they describe
        connectionState = .scanning
        // Allow duplicates so we don't miss the scan-response manufacturer data
        // (the firmware version) - it usually shows up a callback or two after the first advert.
        #if DEBUG
        loggedScanIDs.removeAll()   // re-describe each board once per scan session
        #endif
        // AllowDuplicates is what keeps the RSSI live on the picker rows, and it is also why the
        // trace above has to be once-per-peripheral: this delivers every advertisement, not just
        // the first sighting of each device.
        BLETrace.log("scan start, service filter \(ACABProfile.service), duplicates allowed")
        central.scanForPeripherals(withServices: [ACABProfile.service],
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        // Self-stop after 45 s, like Android: without a bound this hot scan ran until the user
        // connected, tapped stop, or backgrounded the app. stopScan() keeps the found list, so
        // expiry lands on the resting screen with the boards it saw.
        scanTimeoutTimer?.invalidate()
        scanTimeoutTimer = Timer.scheduledTimer(withTimeInterval: scanTimeoutInterval,
                                                repeats: false) { [weak self] _ in
            self?.scanTimeoutTimer = nil
            if self?.connectionState == .scanning { self?.stopScan() }
        }
    }

    func stopScan() {
        scanTimeoutTimer?.invalidate(); scanTimeoutTimer = nil
        // "Stopped" should mean no scan running OR pending, so an explicit stop retires a deferred
        // intent as well. Two of the three callers only ever arrive with a scan already running
        // (the Scan/Stop button in ConnectView and the 45 s timeout both key on .scanning). The
        // third does not: seedDemoData calls us whenever demoEntryNeedsScanCancellation reports
        // isScanning OR scanDeferred, so demo entry with a pending-but-unstarted scan reaches here
        // with nothing running. That caller clears scanWhenCentralIsReady itself on the line above
        // its call, so today the clear below is belt-and-braces for it rather than the thing that
        // saves it - but the invariant is what lets a future caller arrive the same way safely.
        // The reachable half of the never-expiring intent is retired in centralManagerDidUpdateState.
        scanWhenCentralIsReady = false
        BLETrace.log("scan stop")
        central?.stopScan()
        if connectionState == .scanning { connectionState = .idle }
    }

    /// The one fresh-connect path, shared by a scanned row and the remembered row. central.connect
    /// is a pending connect that completes whenever the board is in range, advertising or not; the
    /// 15 s connectTimeoutTimer below bounds it exactly as it bounds a scanned row, so a remembered
    /// board that is off lands on the timeout hint instead of an indefinite silent pending connect.
    private func connect(peripheral target: CBPeripheral) {
        guard let central else { return }
        cancelUpdatesForLinkTeardown(
            reason: "The prior update was stopped before connecting to another board.")
        // A fresh user-selected session can never inherit teardown intent from a prior handle whose
        // terminal callback was suppressed by a radio reset.
        intentionalDisconnectID = nil
        connectHint = nil   // fresh attempt: drop any stale recovery hint from the last one
        connectTarget = ConnectTarget(
            id: target.identifier,
            carriedKind: discovered.first { $0.id == target.identifier }?.kindHint)
        central.stopScan()
        scanTimeoutTimer?.invalidate(); scanTimeoutTimer = nil   // the window closes with the scan
        cancelSecureReadinessWatchdog()
        setSessionReady(false)   // a fresh session hasn't reached ready until its CCCD subscribe lands
        retireSessionCharacteristics()
        connectionState = .connecting
        peripheral = target
        peripheral?.delegate = self
        BLETrace.log("connect -> \(target.identifier) (user pick, 15 s timeout)")
        central.connect(target, options: nil)
        connectTimeoutTimer?.invalidate()
        connectTimeoutTimer = Timer.scheduledTimer(withTimeInterval: connectTimeoutInterval,
                                                   repeats: false) { [weak self] _ in
            self?.connectTimedOut()
        }
    }

    // MARK: Remembered board (rules in RememberedBoard.swift; Android twin in AcabBleManager.kt)

    /// The connect picker's rows: the remembered board first (with or without an advertisement),
    /// then every other scanned board in scan order. Pure merge over two cached properties, no
    /// UserDefaults, so ConnectView's body can call it.
    var pickerEntries: [BoardPickerEntry] {
        #if DEBUG
        if let debugRememberedBoard {
            return mergeBoardPickerEntries(remembered: debugRememberedBoard, rememberedRetrieved: true,
                                           scanned: scannedPickerEntries)
        }
        #endif
        return mergeBoardPickerEntries(
            remembered: rememberedBoard,
            rememberedRetrieved: rememberedPeripheral?.identifier == rememberedBoard?.id,
            scanned: scannedPickerEntries)
    }

    private var scannedPickerEntries: [BoardPickerEntry] {
        discovered.map {
            BoardPickerEntry(id: $0.id, name: $0.name, rssi: $0.rssi,
                             firmware: $0.firmware, isRemembered: false, kind: $0.kindHint)
        }
    }

    // MARK: Board kind (copy only; rules in Models/BoardKind.swift, Android twin in AcabBleManager.kt)

    /// The remembered record the picker shows: the DEBUG display row when one is set, else the
    /// real one.
    private var shownRememberedBoard: RememberedBoard? {
        #if DEBUG
        if let debugRememberedBoard { return debugRememberedBoard }
        #endif
        return rememberedBoard
    }

    /// One board's kind by the shared precedence (resolveBoardKind): the live `fw` label when this
    /// board is the connected one, then its live advert hint (the scan row's), then the stored
    /// kind when it is the remembered one, then the kind the connect target carried, then nil.
    /// The carried kind comes last: it is the tapped row's hint, or at a drop the session's own
    /// kind, so it only speaks for a board that nothing else names (a board whose `fw` label names
    /// no kind, which is never stamped). A few comparisons over short lists; safe in a view body.
    func boardKind(for id: UUID?) -> BoardKind? {
        guard let id else { return nil }
        let remembered = shownRememberedBoard
        return resolveBoardKind(
            firmwareLabel: peripheral?.identifier == id ? status?.firmwareLabel : nil,
            storedKind: remembered?.id == id ? remembered?.kind : nil,
            advertHint: discovered.first { $0.id == id }?.kindHint)
            ?? (connectTarget?.id == id ? connectTarget?.carriedKind : nil)
    }

    /// The board being connected, paired, reconnected, or whose failure is showing.
    var targetKind: BoardKind? { boardKind(for: connectTarget?.id) }

    /// The remembered board's kind (the remembered row, and step 2 of resolveScreenKind).
    var rememberedKind: BoardKind? { boardKind(for: shownRememberedBoard?.id) }

    /// The board this session is on (the Beacon hero, the checklist, the Beacon screen's restore
    /// offer). Sample data reads its own canned `fw` label, which is always "beacon board" unless
    /// the DEBUG `-boardKind` hook swapped it. With no live handle (a drop, an OTA reboot wait) it
    /// falls back to the connect target, which is the board that dropped.
    var connectedKind: BoardKind? {
        if demoMode { return BoardKind.fromFirmwareLabel(status?.firmwareLabel) }
        return boardKind(for: peripheral?.identifier ?? connectTarget?.id)
    }

    /// A picker tap. Resolves the row to its CBPeripheral (the scan's handle if the board is
    /// advertising, otherwise the retrieved one) and takes the same bounded connect path.
    func connect(pickerEntryID id: UUID) {
        if let scanned = discovered.first(where: { $0.id == id }) {
            connect(peripheral: scanned.peripheral)
        } else if let remembered = rememberedPeripheral, remembered.identifier == id {
            connect(peripheral: remembered)
        }
    }

    /// Fetch the handle for the remembered board. A local lookup: no scan, no connect, so calling
    /// it at every .poweredOn adds no new automatic behavior. An identifier CoreBluetooth no longer
    /// knows yields no row rather than a dead one.
    private func refreshRememberedPeripheral() {
        guard let central, central.state == .poweredOn, let board = rememberedBoard else {
            rememberedPeripheral = nil
            return
        }
        rememberedPeripheral = central.retrievePeripherals(withIdentifiers: [board.id]).first
    }

    /// REMEMBER. Called only from finishReadyAfterBufferHandshake. Writes `defaults` only when
    /// the board, its name or its kind changed, so the OTA reboot reconnect's second ready is free.
    private func rememberSecureReadyBoard(_ board: CBPeripheral) {
        rememberedPeripheral = board
        if let next = rememberedBoardAfterSecureReady(
            current: rememberedBoard, readyID: board.identifier,
            readyName: board.name ?? ACABProfile.advertisedName) {
            rememberedBoard = next
            RememberedBoardStore(defaults: defaults).save(next)
        }
        // A status frame that landed before readiness settled was not stamped (the stamp needs a
        // ready session); stamp from it now rather than wait for the next poll.
        if let status { stampRememberedBoardKind(from: status) }
    }

    /// STAMP the remembered record's kind from a status frame (rules in
    /// rememberedBoardAfterStatusFrame). Called for every decoded frame; writes only on a change.
    private func stampRememberedBoardKind(from frame: DeviceStatus) {
        retirePreSessionKindHint(firmwareLabel: frame.firmwareLabel)
        guard let next = rememberedBoardAfterStatusFrame(
            current: rememberedBoard, frameBoardID: peripheral?.identifier,
            firmwareLabel: frame.firmwareLabel, sessionReady: sessionReady,
            isDemoMode: demoMode) else { return }
        rememberedBoard = next
        RememberedBoardStore(defaults: defaults).save(next)
    }

    /// The scan row this session started from keeps its pre-connect hint after the scan stops, but
    /// once this ready session's own `fw` label names a kind, a name heard BEFORE the session is
    /// no longer the live evidence: the board may have been reflashed since, and the label has
    /// just stamped the stored kind. Retire the hint, so after a drop or a disconnect
    /// boardKind(for:) does not rank a stale sighting above that stamp; the next scan hears the
    /// name again. Before that label lands the hint stays, so a reflashed board's checklist does
    /// not fall back to the old stored kind for the second before the first frame. A few
    /// comparisons per status frame. The rule is the pure statusFrameRetiresKindHint (unit-tested).
    private func retirePreSessionKindHint(firmwareLabel: String) {
        guard !discovered.isEmpty, let id = peripheral?.identifier,
              let i = discovered.firstIndex(where: { $0.id == id }),
              statusFrameRetiresKindHint(firmwareLabel: firmwareLabel, rowHint: discovered[i].kindHint,
                                         sessionReady: sessionReady, isDemoMode: demoMode)
        else { return }
        discovered[i].kindHint = nil
    }

    /// FORGET, when a failure from the remembered board means the bond is gone. There is no
    /// in-app forget screen, so this is the only forget path. Returns whether it forgot.
    @discardableResult
    private func forgetRememberedBoardIfBondGone(_ board: CBPeripheral, error: Error?) -> Bool {
        guard shouldForgetRememberedBoard(rememberedID: rememberedBoard?.id,
                                          failingID: board.identifier, error: error) else {
            return false
        }
        rememberedBoard = nil
        rememberedPeripheral = nil
        RememberedBoardStore(defaults: defaults).save(nil)
        return true
    }

    /// The fresh connect never resolved. Cancel it and show a specific retry, instead of silently
    /// starting another 45-second scan that makes the original tap look ignored. It gets no
    /// intentional-disconnect target: a cancelled never-established connect yields no
    /// didDisconnect callback to consume it.
    private func connectTimedOut() {
        connectTimeoutTimer = nil
        guard connectionState == .connecting, reconnectTarget == nil,
              otaAwaitingReboot == nil, let pending = peripheral else { return }
        cancelSecureReadinessWatchdog()
        cancelUpdatesForLinkTeardown(reason: "The board connection timed out during the update.")
        resetConfigWriteQueue()
        retireSessionCharacteristics()
        BLETrace.log("cancel -> \(pending.identifier) (connect timed out)")
        central?.cancelPeripheralConnection(pending)
        peripheral = nil
        connectionState = (central?.state == .poweredOn) ? .idle : .unknown
        connectHint = .failure(.timeout, kind: targetKind)
    }

    private func cancelSecureReadinessWatchdog() {
        secureReadinessTimeoutTimer?.invalidate()
        secureReadinessTimeoutTimer = nil
    }

    private func armSecureReadinessWatchdog(_ peripheral: CBPeripheral) {
        let expectedID = peripheral.identifier
        secureReadinessTimeoutTimer?.invalidate()
        secureReadinessTimeoutTimer = Timer.scheduledTimer(
            withTimeInterval: secureReadinessTimeoutInterval,
            repeats: false) { [weak self] _ in
                self?.secureReadinessTimedOut(expectedID: expectedID)
            }
    }

    private func secureReadinessTimedOut(expectedID: UUID) {
        secureReadinessTimeoutTimer = nil
        guard secureReadinessTimeoutApplies(expectedID: expectedID,
                                            currentID: peripheral?.identifier,
                                            sessionReady: sessionHeldForUpdate,
                                            isDemoMode: demoMode) else { return }
        connectHint = .failure(.securePairing, kind: targetKind)
        retireSessionCharacteristics()
        otaCapable = false
        status = nil
        syncingOfflineLog = false
        resetConfigWriteQueue()
        setSessionReady(false)
        disconnect()
    }

    func disconnect() {
        BLETrace.log("disconnect from \(connectionState), hint \(connectHint.map { "\($0)" } ?? "none")")
        let pendingOtaReconnect = otaAwaitingReboot != nil ? peripheral : nil
        cancelSecureReadinessWatchdog()
        cancelUpdatesForLinkTeardown(
            reason: "Update cancelled because you disconnected from the board.")
        resetConfigWriteQueue()
        retireSessionCharacteristics()
        connectTimeoutTimer?.invalidate(); connectTimeoutTimer = nil
        if let target = reconnectTarget {
            // We were already holding a pending auto-reconnect from an earlier unexpected drop.
            // Cancelling a pending (never-established) connect yields NO didDisconnect callback, so
            // settle the UI + widget here rather than waiting for one that won't arrive.
            BLETrace.log("cancel -> \(target.identifier) (disconnect: pending auto-reconnect)")
            central?.cancelPeripheralConnection(target)
            reconnectTarget = nil
            intentionalDisconnectID = nil
            connectionState = (central?.state == .poweredOn) ? .idle : .unknown
            // This pending reconnect came from an earlier unexpected drop, which ran
            // driveModeLinkLost(): the Live Activity is sitting on "Reconnecting…" with the 120s
            // grace armed. Cancelling a pending connect fires no didDisconnect, so the intentional
            // branch there never runs. End Drive mode here or the
            // stale counter lingers on the Lock Screen for two minutes after the user disconnected.
            if driveModeOn { suspendDriveModeForLinkEnd() }
            writeWidgetSummary(force: true)
            return
        }
        // During the OTA reboot wait CoreBluetooth holds a pending connect while the public state
        // intentionally remains connected. Cancelling that request may produce didFailToConnect,
        // didDisconnect, or no terminal callback. Settle it synchronously so none of those outcomes
        // can retry an update after the user explicitly disconnected.
        if let target = pendingOtaReconnect {
            BLETrace.log("cancel -> \(target.identifier) (disconnect: OTA reboot wait)")
            central?.cancelPeripheralConnection(target)
            stopStatusPolling()
            checkpointLive()
            intentionalDisconnectID = nil
            peripheral = nil
            otaCapable = false
                status = nil
            syncingOfflineLog = false
            histBeginSeen = false
            histResyncs = 0
            setSessionReady(false)
            reconnectTarget = nil
            connectionState = (central?.state == .poweredOn) ? .idle : .unknown
            if driveModeOn { suspendDriveModeForLinkEnd() }
            writeWidgetSummary(force: true)
            stopLocationIfIdle()
            return
        }
        // A FRESH scan-connect still pending (tapped a board row, no didConnect yet): same
        // problem as the reconnect branch above, cancelling a never-established connect yields
        // NO didDisconnect, so settle the state inline and consume the flag here too. Without
        // this the UI stays pinned on .connecting. (An OTA reboot wait
        // never lands here: it holds connectionState at .connected.) If the link did come up in
        // the race window, the didDisconnect that follows finds a peripheral we no longer hold
        // and didDisconnectPeripheral treats that as finished business.
        if connectionState == .connecting, reconnectTarget == nil, let pending = peripheral {
            BLETrace.log("cancel -> \(pending.identifier) (disconnect: connect in progress)")
            central?.cancelPeripheralConnection(pending)
            peripheral = nil
            // The first status frame can land before READY (rememberSecureReadyBoard), and the
            // didDisconnect that would clear it is ignored once the peripheral is dropped.
            status = nil
            intentionalDisconnectID = nil
            connectionState = (central?.state == .poweredOn) ? .idle : .unknown
            return
        }
        if let peripheral {
            // Scope the intent to this exact board. Late callbacks from any retired board may
            // clear only their own matching intent and can never affect this session.
            intentionalDisconnectID = peripheral.identifier
            BLETrace.log("cancel -> \(peripheral.identifier) (disconnect: live link)")
            central?.cancelPeripheralConnection(peripheral)
        }
    }

    /// Arm (or re-arm) the pending auto-reconnect for `reconnectTarget`. central.connect with no
    /// options and no timeout parks the request until the board re-advertises; iOS then fires
    /// didConnect and the standard discover-services handshake resyncs status + widget + Live
    /// Activity. Guarded so we never stomp a live link and only fire while the radio is on; when
    /// the radio is off we defer and centralManagerDidUpdateState re-arms on .poweredOn.
    private func armReconnect() {
        // protectedFilesLoaded: a session pushes the mute/watch lists and files detections, so it
        // waits for them; loadProtectedFilesIfAvailable re-arms once they load.
        guard let central, let target = reconnectTarget, protectedFilesLoaded,
              central.state == .poweredOn,
              connectionState != .connected else { return }
        target.delegate = self
        BLETrace.log("connect -> \(target.identifier) (auto-reconnect, pending until the board is back)")
        central.connect(target, options: nil)   // stays pending until the board comes back; works backgrounded
    }

    /// Invalidate every asynchronous update owner before a board handle can be replaced. Each
    /// engine has its own generation guard; the combined coordinator is stopped separately so an
    /// old timer cannot start the next leg on a new board.
    private func cancelUpdatesForLinkTeardown(reason: String, settleAsIdle: Bool = false) {
        let nrfPastPointOfNoReturn = nrfFlasher?.canCancelSafely == false
            && nrfDfuState.isRunning
        // Nordic validation/commit runs on its own BLE central and cannot be undone by losing the
        // S3 Config link. Keep its owner, callbacks, and combined coordinator alive so the app can
        // verify the result after the same board reconnects instead of reporting a false cancel.
        if !nrfPastPointOfNoReturn {
            combinedCancelForLinkTeardown(reason: reason, settleAsIdle: settleAsIdle)
        } else if combinedState.isRunning {
            combinedState = .verifying
            combinedPhaseLabel = "Finishing co-processor update"
        }
        otaCancelForLinkTeardown(reason: reason, settleAsIdle: settleAsIdle)
        nrfCancelForLinkTeardown(reason: reason, settleAsIdle: settleAsIdle)
    }

    /// Drop the log from memory only, leaving the on-disk history alone. This half exists so
    /// paths that just need a clean store (exiting the tour) can't cost the user real records.
    private func resetDetectionState() {
        notifier.reset()   // a new session may alert on the same devices again
        publishTimer?.invalidate(); publishTimer = nil   // drop any queued coalesced republish
        liveCheckpointTimer?.invalidate(); liveCheckpointTimer = nil   // and any queued disk write of the store we're dropping
        store.removeAll(); lastSeen.removeAll(); rssiHistory.removeAll()
        trackHistory.removeAll(); crumbHistory.removeAll()
        lastCrumbAt.removeAll(); firstCrumbAt.removeAll()   // both crumb stamps die with the crumbs
        firstSeenAt.removeAll(); capturedLoc.removeAll(); bestRssi.removeAll(); legacyObserverPair.removeAll()
        logDetections = []; detections = []
        histBasis.removeAll(); histAnchoredBoots.removeAll()
        publishedActiveIgnoredMacs = activeIgnoredMacSet
        liveCounts = (0, 0, 0, 0, 0, 0)
        lastLiveKind = ""; lastLiveSeen = Date()
        #if targetEnvironment(macCatalyst)
        macUpdateDockBadge()   // nothing publishes after a Clear until a row arrives
        #endif
    }

    /// The user-confirmed "Clear log". A sample clear drops only the synthetic in-memory rows;
    /// the real path drops memory AND disk and remains the only path allowed to delete the file.
    /// Keeping that distinction here (rather than only hiding a button) makes every caller safe.
    @discardableResult
    func clearDetections() -> Bool {
        let action = detectionLogClearAction(isDemoMode: demoMode)
        guard action == .memoryAndDisk else {
            resetDetectionState()
            return true
        }

        // Write-ahead, synchronously flushed before the first destructive transition. If that
        // boundary itself cannot be confirmed, a synchronous confirmed deletion is the only safe
        // fallback. When BOTH fail, leave the visible store intact and let the caller surface the
        // failure; a Clear that reported success must never resurrect after process death.
        let commit = preparePersistedDetectionClear(
            armTombstone: { persistedDetectionClearTombstone.arm() },
            deleteSynchronously: { deletePersistedDetectionsSynchronously() })
        guard commit != .unavailable else { return false }

        // Invalidate before clearing memory or unlinking the file. A decoded load may already be
        // queued on main behind this tap; its token must be stale by the time it can run. Sample
        // Clear deliberately does not invalidate real-history work: exitDemo starts a fresh load,
        // which supersedes any older token without changing the tour's memory-only contract.
        persistedDetectionLoadGate.invalidate()
        resetDetectionState()
        if commit == .durableTombstone {
            // This waits behind every already-queued checkpoint on the same serial queue, then
            // confirms absence before retiring the tombstone. A failed unlink stays pending for
            // foreground or next-launch retry; no later checkpoint may run while it remains armed.
            retryPendingDetectionClear()
        } else {
            // The file is already confirmed absent. Clear the failed flush's in-process tombstone;
            // if retirement itself cannot flush, leaving it pending is conservative and launch will
            // simply confirm absence again.
            _ = persistedDetectionClearTombstone.retire()
        }
        // The set-aside unreadable logs go with the file (deletePersistedLogFiles), so the notice
        // about one goes too. Real path only: a sample Clear leaves the kept file, and the notice.
        // TWIN: Android clearLog.
        unreadableLogNotice = nil
        // The log file is not the only copy. Delivered detection notifications carry device names
        // in Notification Center, and every Log export / contribution share left a CSV or GPX in
        // tmp. Real path only: a sample Clear must not touch real notifications or exports.
        notifier.removeDetectionNotifications()
        // Off main (directory enumeration is file I/O). Within one window no share sheet can be
        // up while Clear is tapped: the Log's share sheet and ContributeView's share and mail
        // sheets are all modal `.sheet`s that block the Clear control (a second iPad window is
        // the uncovered edge, and Clear wins there too). An activity that kept the URL after its
        // sheet closed (a Mail draft, an AirDrop still sending) can lose the file; the user asked
        // for the history to be gone, so Clear wins. An export whose write is still in flight on
        // its own queue can land after this sweep; the launch sweep bounds that file to 1 hour.
        let tmp = FileManager.default.temporaryDirectory
        DispatchQueue.global(qos: .utility).async {
            ExportTempCache.sweep(root: tmp, olderThan: nil)
        }
        if driveModeOn { liveActivity.update(liveState()) }
        writeWidgetSummary(force: true)   // count is now 0; reflect it on the home widget
        return true
    }

    // MARK: - Drive mode (Live Activity: Dynamic Island + Lock Screen counter)

    /// Values presented by Settings. During sample mode these come from an isolated in-memory
    /// preview; outside it they are the real persisted/system-backed preferences.
    var settingsDriveModeWanted: Bool {
        demoMode ? (samplePhoneSettings?.liveModeWanted ?? driveModeWanted) : driveModeWanted
    }

    var settingsRedactLockScreen: Bool {
        demoMode ? (samplePhoneSettings?.redactLockScreen ?? redactLockScreen) : redactLockScreen
    }

    func phoneNotificationEnabled(_ type: DeviceType) -> Bool {
        if demoMode, let preview = samplePhoneSettings {
            return preview.notificationEnabled(type.rawValue)
        }
        return enabledPhoneNotificationTypes.contains(type.rawValue)
    }

    private func updateSamplePhoneSettings(_ update: (inout SamplePhoneSettings) -> Void) {
        guard var preview = samplePhoneSettings else { return }
        update(&preview)
        samplePhoneSettings = preview
    }

    func setSettingsRedactLockScreen(_ value: Bool) {
        if demoMode {
            updateSamplePhoneSettings { $0.redactLockScreen = value }
        } else {
            redactLockScreen = value
        }
        writeWidgetSummary(force: true)   // the widget's face follows the switch now (w_redact)
    }

    func setPhoneNotificationEnabled(_ enabled: Bool, for type: DeviceType) {
        if demoMode {
            updateSamplePhoneSettings { $0.setNotification(enabled, rawValue: type.rawValue) }
            return
        }
        notifier.setEnabled(enabled, for: type)
        if enabled { enabledPhoneNotificationTypes.insert(type.rawValue) }
        else { enabledPhoneNotificationTypes.remove(type.rawValue) }
    }

    /// Live Activities can be disabled per-app in Settings; the toggle surfaces a hint.
    var liveActivitiesEnabled: Bool { liveActivity.isAvailable }

    /// Persist the Drive-mode INTENT and keep the @Published mirror the toggle observes in step.
    /// The single writer for DriveModeState.wanted from the app side.
    private func setDriveModeWanted(_ value: Bool) {
        DriveModeState.wanted = value
        driveModeWanted = value
    }

    /// Start the Drive-mode Live Activity. iOS requires the app to be foregrounded to
    /// begin one; the toggle lives in DeviceView, which is on-screen when tapped.
    func startDriveMode() {
        if demoMode {
            updateSamplePhoneSettings { $0.liveModeWanted = true }
            return
        }
        // An explicit On outranks a previously dismissed corpse. Consume that dismissal first,
        // then persist the new choice and attempt the gated start.
        liveActivity.dropIfInactive()
        // Persist the user's choice even when Live Activities are currently disabled. If they
        // enable the capability in Settings, foreground reconciliation can honor the choice.
        setDriveModeWanted(true)    // survives the willTerminate teardown below
        beginDriveModeIfReady(explicitOn: true)
    }

    /// Automatic/default resume. Unlike the public toggle action, this must never turn a swipe
    /// dismissal back on while consuming an inactive ActivityKit handle.
    private func resumeDriveModeIfWanted() {
        guard automaticLiveModeCanRun(hasReadySession: sessionHeldForUpdate, isDemoMode: demoMode,
                                       locationAuthorized: locationAuthorized,
                                       firstRunOnboardingActive: firstRunOnboardingActive) else { return }
        driveModeWanted = DriveModeState.wanted
        guard driveModeWanted else { return }
        liveActivity.dropIfInactive()
        guard driveModeWanted else { return }
        beginDriveModeIfReady(explicitOn: false)
    }

    private func beginDriveModeIfReady(explicitOn: Bool) {
        guard !firstRunOnboardingActive else { return }
        guard liveActivity.isAvailable else { return }
        guard liveModeCanRun(hasReadySession: sessionHeldForUpdate, isDemoMode: demoMode,
                             locationAuthorized: locationAuthorized) else {
            // Never adopt or leave behind an activity that cannot be kept alive truthfully. A real
            // ready link with no Location grant remains visibly "Location needed" under Beacon.
            // Permission prompts are owned by explicit, contextual actions: the checklist's Location
            // CONTINUE button or Enable Location under Beacon. A default preference, relaunch, or reconnect
            // must never raise a system sheet on its own.
            stopDriveModeActivity(rememberOff: false, updateWidget: false)
            return
        }
        _ = recomputeLiveCounts()
        switch liveActivity.adoptExisting() {
        case .adopted:   // reuse one already running from a previous process
            driveModeOn = true
            liveActivity.update(liveState())
            startLiveNearbyRefresh()
            return
        case .dismissed where !explicitOn:
            stopDriveModeActivity(rememberOff: true, updateWidget: false)
            return
        case .dismissed, .none:
            break
        }
        // Reflect whether the system actually started the activity (request can fail
        // silently); the controller also resets driveModeOn if it's later dismissed.
        // The board's name on the Lock Screen is its kind's noun ("beacon", "OUI-Spy",
        // "Mesh-Detect"), never the raw advertised "ACAB"; unknown reads as beacon.
        // Android's Live Mode ongoing notification (ble/AcabLinkService.kt) names no board, so
        // this has no twin there; its firmware-update face names the board with the same noun
        // (AcabLinkService.OTA_HOLD_TEXT_TEMPLATE).
        driveModeOn = liveActivity.start(deviceName: (connectedKind ?? .beacon).noun,
                                         state: liveState())
        if driveModeOn { startLiveNearbyRefresh() }
        startLocationIfNeeded()   // Drive mode's background residency rides on location updates
    }

    func endDriveMode() {
        if demoMode {
            updateSamplePhoneSettings { $0.liveModeWanted = false }
            return
        }
        stopDriveModeActivity(rememberOff: true)
    }

    /// A board session ending must remove its stale system surface, but it is not the same choice
    /// as switching the counter off. Preserve the preference so the next ready foreground session
    /// starts the counter again.
    private func suspendDriveModeForLinkEnd() {
        stopDriveModeActivity(rememberOff: false)
    }

    private func stopDriveModeActivity(rememberOff: Bool, updateWidget: Bool = true) {
        driveLinkGrace?.invalidate(); driveLinkGrace = nil   // no pending auto-end to fire later
        liveNearbyTimer?.invalidate(); liveNearbyTimer = nil
        if rememberOff { setDriveModeWanted(false) }
        driveModeOn = false
        liveActivity.end()
        if updateWidget {
            writeWidgetSummary(force: true)   // reflect "not connected / drive off" on the home widget
        }
        stopLocationIfIdle()
    }

    /// The live link dropped while Drive mode is on. Flip the Live Activity to
    /// "Reconnecting…" right away so a brief dropout reads honestly, and arm the grace
    /// timer that ends the activity if the board never comes back (the fix for the counter
    /// that used to sit frozen on the Lock Screen forever after a power-off). A no-op when
    /// Drive mode isn't running.
    private func driveModeLinkLost() {
        guard driveModeOn else { return }
        liveActivity.setConnected(false)
        driveLinkGrace?.invalidate()
        driveLinkGrace = Timer.scheduledTimer(withTimeInterval: driveLinkGraceInterval,
                                              repeats: false) { [weak self] _ in
            self?.driveModeGraceExpired()
        }
    }

    /// The board reconnected within the grace window: cancel the pending auto-end and clear
    /// the "Reconnecting…" line so the live counter resumes.
    private func driveModeLinkRestored() {
        driveLinkGrace?.invalidate(); driveLinkGrace = nil
        if driveModeOn { liveActivity.setConnected(true) }
    }

    /// Grace window elapsed with no reconnect: end the stale Live Activity instead of
    /// letting it linger. Ends Drive mode too, because iOS can't restart a Live Activity
    /// from the background - there's nothing to silently resume, and a fresh foreground
    /// toggle (or the Control Center control) starts a new one cleanly. Guarded so a
    /// reconnect that raced the timer, or a Drive mode the user already turned off, is a
    /// no-op.
    private func driveModeGraceExpired() {
        driveLinkGrace?.invalidate(); driveLinkGrace = nil
        guard driveModeOn, connectionState != .connected, !demoMode else { return }
        suspendDriveModeForLinkEnd()
    }

    /// Main-queue confined; both intent observers already hop to main before touching it.
    private var driveModeReconcilePending = false

    /// Coalesces intent-driven reconcile requests. An in-app intent execution (the Control
    /// Center toggle runs in-app via openAppWhenRun) posts BOTH the in-process notification
    /// and its Darwin mirror, and Darwin notifications are delivered to the posting process
    /// too - so both observers fire for one intent. The zero-delay main hop collapses
    /// same-hop bursts into one reconcileDriveMode() call; the Darwin loopback rides notifyd
    /// IPC plus its own main hop, so it can land after the first block drains and still
    /// reconcile a second time. That is accepted: reconcileDriveMode is idempotent and the
    /// worst case equals the pre-coalescer behavior. The extension-process path still arrives
    /// via Darwin alone and pays no extra latency. applicationState is checked at execution
    /// time, not scheduling time, so a not-yet-active post stays a no-op exactly as before.
    private func scheduleDriveModeReconcile() {
        guard !driveModeReconcilePending else { return }
        driveModeReconcilePending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.driveModeReconcilePending = false
            guard UIApplication.shared.applicationState == .active else { return }
            self.reconcileDriveMode()
        }
    }

    /// Re-sync Drive mode with reality when the app returns to the foreground: adopt an
    /// activity started by the Control Center toggle, and turn the flag off if the Live
    /// Activity was ended (the in-activity End button, the toggle, or a swipe-away).
    func reconcileDriveMode() {
        guard !demoMode else {
            // Sample controls are an in-app preview. Never adopt, create, or infer a persisted
            // preference from a real ActivityKit surface while the synthetic board is active.
            driveLinkGrace?.invalidate(); driveLinkGrace = nil
            liveNearbyTimer?.invalidate(); liveNearbyTimer = nil
            driveModeOn = false
            liveActivity.end()
            return
        }
        // RootView releases this only after the post-connect checklist closes. While
        // held, do not adopt, create, or infer anything from ActivityKit. A returning user may keep
        // an existing surface alive during the brief launch handoff; release reconciles it.
        if firstRunOnboardingActive {
            driveModeWanted = DriveModeState.wanted
            driveModeOn = false
            return
        }
        // Pick up an intent change made while backgrounded (the in-activity End button or the
        // Control Center toggle write DriveModeState.wanted directly), so the settings toggle
        // reflects it on return.
        driveModeWanted = DriveModeState.wanted
        liveActivity.dropIfInactive()
        guard driveModeWanted else {
            // Explicit-off callers persist false before this reconciliation. End every local or
            // orphaned activity so a stale Control Center-created surface cannot survive it.
            stopDriveModeActivity(rememberOff: false)
            return
        }
        guard liveActivity.isAvailable else {
            stopDriveModeActivity(rememberOff: false, updateWidget: false)
            return
        }
        guard liveModeCanRun(hasReadySession: sessionHeldForUpdate, isDemoMode: demoMode,
                             locationAuthorized: locationAuthorized) else {
            // Adoption is gated by the same prerequisites as creation. A previous process or an
            // older Control Center implementation may have left an activity in ActivityKit; end
            // it now rather than adopting a counter with no ready data source/background grant.
            stopDriveModeActivity(rememberOff: false, updateWidget: false)
            return
        }
        switch liveActivity.adoptExisting() {
        case .adopted:
            driveModeOn = true
            _ = recomputeLiveCounts()
            liveActivity.update(liveState())
            startLiveNearbyRefresh()
            startLocationIfNeeded()
        case .dismissed:
            // A swipe that happened while the app was gone is still an explicit Off. The system
            // retains only a dismissed corpse; translate it before any automatic restart.
            setDriveModeWanted(false)
            stopDriveModeActivity(rememberOff: false)
        case .none where driveModeWanted:
            // No activity running, but the user never turned Drive mode off - so this is the
            // relaunch case: willTerminate ended the activity, and the intent outlived it.
            // Re-create the surface. This is the only path that reads `wanted`; every way of
            // turning Drive mode OFF (endDriveMode, the End button, the Control Center toggle,
            // a swipe-away via onInactive) clears it first, so a deliberate off cannot land here.
            // Foreground-gated at two of the three call sites (the scenePhase .active onChange in
            // ACABApp, and scheduleDriveModeReconcile's applicationState check); the cold-launch
            // onAppear call in ACABApp skips only .background and can land in .inactive, where
            // Activity.request fails harmlessly and the .active pass retries - see ACABApp.swift.
            resumeDriveModeIfWanted()
        case .none:
            // The shared choice changed while reconciliation was in flight.
            stopDriveModeActivity(rememberOff: false)
        }
    }

    /// Take back the Lock Screen counter after iOS ended the process and relaunched it in the
    /// background through Bluetooth restoration (adoptRestoredPeripherals). ACABApp skips its
    /// reconcileDriveMode in that launch (no session is ready, so it would end the counter), and
    /// the counter the old process left showing would sit frozen until the app is opened. Only a
    /// counter still showing is adopted: an earlier ready session started it, so onboarding was
    /// already past, and iOS allows no new one to start from the background anyway. Called when
    /// a restored board is handed back and again once the session is ready; a no-op in the
    /// foreground or while this process already owns one.
    private func adoptLiveActivityInBackground() {
        guard UIApplication.shared.applicationState == .background, !driveModeOn, !demoMode,
              DriveModeState.wanted, locationAuthorized,
              sessionHeldForUpdate || reconnectTarget != nil else { return }
        switch liveActivity.adoptExisting() {
        case .adopted:
            driveModeOn = true
            startLiveNearbyRefresh()
            if sessionHeldForUpdate {
                _ = recomputeLiveCounts()
                liveActivity.update(liveState())
            } else if protectedFilesLoaded {
                // Handed back but not reconnected yet: treat it as the drop it is. "Reconnecting…"
                // replaces the dead process's frozen "connected", and the grace ends the counter
                // if the board never returns; the ready path's driveModeLinkRestored cancels both.
                // The counts stay as the old process left them until the session is ready.
                driveModeLinkLost()
            } else {
                // Relaunched locked: no session can start before unlock, so the grace waits for
                // loadProtectedFilesIfAvailable, and a phone left locked in a pocket keeps its counter.
                liveActivity.setConnected(false)
            }
        case .dismissed:
            // Swiped away while the app was gone: an explicit Off, as in reconcileDriveMode.
            setDriveModeWanted(false)
            stopDriveModeActivity(rememberOff: false)
        case .none:
            break
        }
    }

    /// WidgetCategory rawValues for the detectors the BOARD reports switched on, which is what
    /// decides the drive-mode columns. Read off the live status rather than any app-side mirror,
    /// so a toggle flipped from the mesh or another phone is reflected too.
    ///
    /// Returns nil (NOT []) when no status has arrived yet: the widget reads nil as "unknown" and
    /// falls back to the historical five columns, while [] means every detector is genuinely off
    /// and draws none. Those two need opposite handling, which is the whole reason this is
    /// Optional; see DetectionActivityAttributes.enabled.
    private func enabledWidgetCategories() -> [String]? {
        // nil, NOT [], when no status has arrived. [] now means "every detector is off" and makes
        // the surface draw no columns at all; returning it here would blank the drive surface for
        // the whole window before the first status frame.
        guard let s = status else { return nil }
        var out: [String] = []
        if s.flock   { out.append(WidgetCategory.alpr.rawValue) }
        if s.drone   { out.append(WidgetCategory.drone.rawValue) }
        if s.axon    { out.append(WidgetCategory.body.rawValue) }
        if s.tracker { out.append(WidgetCategory.tracker.rawValue) }
        if s.glasses { out.append(WidgetCategory.glasses.rawValue) }
        if s.ncam    { out.append(WidgetCategory.camera.rawValue) }
        return out
    }

    /** Recompute the six nearby-now buckets from live rows only. Persisted history remains in
     * `store`, but it cannot keep a Live Activity count alive after Status's 45-second window. */
    @discardableResult
    private func recomputeLiveCounts(now: Date = .now) -> Bool {
        let previousKind = lastLiveKind
        let previousSeen = lastLiveSeen
        let muted = activeIgnoredMacSet
        let enabled = effectiveLiveModeCategories(enabledWidgetCategories())
        var a = 0, dr = 0, b = 0, tr = 0, gl = 0, nc = 0
        var newest: (kind: String, seen: Date)?
        for d in store.values {
            guard !d.isHistory else { continue }
            guard activeProjectionIncludes(d, watched: watchedMacSet, activeIgnored: muted),
                  let seen = lastSeen[d.id],
                  liveRowIsNearby(seen, now: now, isDemoMode: demoMode) else { continue }
            guard let categoryKey = d.type.widgetCategoryKey,
                  enabled.contains(categoryKey) else { continue }
            switch d.type {
            case .flockCamera, .flockRaven: a += 1
            case .drone:                    dr += 1
            case .axonBodyCam:              b += 1
            case .tracker:                  tr += 1
            case .recordingGlasses:         gl += 1
            case .networkCamera:            nc += 1
            case .nearbyDevice, .watched, .unknown: break
            }
            if newest == nil || seen > newest!.seen {
                newest = (d.type.category, seen)
            }
        }
        var changed = a != liveCounts.alpr || dr != liveCounts.drones ||
            b != liveCounts.body || tr != liveCounts.trackers ||
            gl != liveCounts.glasses || nc != liveCounts.cameras
        liveCounts = (a, dr, b, tr, gl, nc)
        lastLiveKind = newest?.kind ?? ""
        if let seen = newest?.seen { lastLiveSeen = seen }
        changed = changed || lastLiveKind != previousKind || lastLiveSeen != previousSeen
        return changed
    }

    /// Run only while the system surface exists. A five-second cadence means a quiet detection
    /// disappears from the counts no later than about 50 seconds after it was last heard (the
    /// Live Activity shows that within LiveActivityController.minGap), while unchanged pushes
    /// are skipped entirely.
    private func startLiveNearbyRefresh() {
        guard liveNearbyTimer == nil else { return }
        liveNearbyTimer = Timer.scheduledTimer(withTimeInterval: liveNearbyRefreshInterval,
                                               repeats: true) { [weak self] _ in
            guard let self, self.driveModeOn else {
                self?.liveNearbyTimer?.invalidate(); self?.liveNearbyTimer = nil
                return
            }
            if self.recomputeLiveCounts() { self.liveActivity.update(self.liveState()) }
        }
    }

    /// Snapshot nearby counts into the Live Activity. Mirrors the dashboard categories exactly
    /// (ALPR = flockCamera + flockRaven; no police bucket, because the retired firmware t=6 has no
    /// DeviceType raw value: it decodes to .unknown, which recomputeLiveCounts skips because it
    /// has no widgetCategoryKey - onDriveSurface only decides whether a first sighting escalates
    /// an immediate Live Activity push).
    private func liveState() -> DetectionActivityAttributes.DetectionState {
        return .init(alpr: liveCounts.alpr, drones: liveCounts.drones,
                     bodyCams: liveCounts.body, trackers: liveCounts.trackers,
                     glasses: liveCounts.glasses, cameras: liveCounts.cameras,
                     lastKind: lastLiveKind, lastSeen: lastLiveSeen,
                     connected: connectionState == .connected || demoMode,
                     redact: redactLockScreen,
                     enabled: enabledWidgetCategories())
    }

    // MARK: - Home-screen widget summary (App Group shared store)
    //
    // The WidgetKit widget runs in its own process and cannot read our @Published state, so
    // we mirror a tiny summary into the shared App Group defaults whenever it changes: today's
    // detection count, the last detection (label + when), whether the board is linked, and
    // whether the lock-screen switch hides the counts (w_redact). The
    // widget reads these EXACT keys (see the widget data-sharing contract) and we nudge
    // WidgetKit to refresh. The recompute is NOT cheap - it walks every row first-seen today and
    // pays a store lookup plus a mute/watchlist test on each - which is why it is sampled instead
    // of run on every detection publish; see writeWidgetSummary.
    private let widgetSuite = "group.tech.beacons.app"
    private lazy var widgetDefaults = UserDefaults(suiteName: widgetSuite)
    // Local day index (whole days since epoch in the device's current time zone). Stored
    // alongside the count as "w_day" so the widget resets "today" at LOCAL midnight even when
    // the app hasn't written since yesterday: it compares this to its own day and shows 0 on a
    // mismatch. Our own recompute below is day-scoped too, so a write after midnight self-heals.
    private var widgetDayIndex: Int {
        Int((Date().timeIntervalSince1970 + Double(TimeZone.current.secondsFromGMT())) / 86400)
    }
    // WidgetKit budgets timeline reloads HARD: request them too often and the system stops
    // honoring BOTH our reloadAllTimelines() calls AND the 15-minute .after backstop, which
    // freezes the glance on its last-built entry until the user removes and re-adds the widget
    // (a fresh install rebuilds the timeline outside the spent budget). A Desert-mode firehose
    // used to drain that budget: publishDetections runs ~3 Hz and each write reloaded every 10s,
    // ~360 reloads/hour, and it reloaded even when nothing the widget shows had changed. So now
    // both the shared-defaults write and the reload key on the same edge - the summary the widget
    // actually RENDERS changed - and the reload is additionally capped at one per
    // widgetReloadMinGap. An unchanged summary means the stored values are already the ones we
    // would write, so whichever refresh does land still reads current data.
    private var lastWidgetReload = Date.distantPast
    private let widgetReloadMinGap: TimeInterval = 30
    // Sample cadence for the recompute itself, which is a separate problem from the reload budget
    // above. publishDetections used to call it at the ~3 Hz publish ceiling (publishInterval 0.3 s),
    // so a store at the liveFeedCap of 5000 rows paid the whole today-walk three times a second on
    // main for a glance that reloads at most twice a minute. Android samples its own recompute the
    // same way and at the same 2 s (WIDGET_SAMPLE_MS, driving the collector in
    // AcabBleManager.startWidgetFeed) so a Desert-mode firehose cannot thrash cross-process
    // updates; match the cadence. The two are NOT otherwise identical: AcabBleManager.updateWidget
    // also returns before its store walk when no widget is placed (BeaconsWidgetProvider.isPlaced),
    // and this side has no equivalent placement check, so it pays the walk either way.
    // A publish landing
    // inside the window is not dropped: it arms ONE trailing recompute for the end of the window,
    // so the last row of a burst still reaches the shared defaults. `force` bypasses both.
    private var lastWidgetSample = Date.distantPast
    private let widgetSampleGap: TimeInterval = 2
    private var widgetSampleTimer: Timer?
    // One-shot trailing reload so a change that arrives inside the min-gap window still reaches
    // the widget by the end of the window instead of waiting for the 15-minute backstop.
    private var widgetReloadTimer: Timer?
    // Last summary we reloaded for; a write whose visible fields match this skips the reload.
    private var lastWidgetSnapshot: WidgetSummarySnapshot?
    /// Exactly the fields DetectionsWidget renders, so equality means "the glance would look the
    /// same" and a reload would be wasted budget. cats is ordered by WidgetCategory.allCases.
    private struct WidgetSummarySnapshot: Equatable {
        let day: Int; let count: Int; let lastType: String
        let lastAt: Double; let connected: Bool; let cats: [Int]; let redact: Bool
    }
    #if DEBUG
    /// Peripherals already described by the scan trace, so it logs once each instead of once per
    /// advertisement. Cleared on each fresh scan so a new session still prints.
    private var loggedScanIDs = Set<UUID>()
    #endif

    /// Write the shared summary and (budget-permitting, or when forced) reload the widget.
    /// `force` is used on the connect/disconnect edges so the connected flag flips promptly.
    private func writeWidgetSummary(force: Bool = false) {
        // Before the protected files load (a launch while locked) the store is empty, and a summary
        // of it would reset the widget's count for today to 0.
        guard protectedFilesLoaded, let d = widgetDefaults else { return }
        if !force {
            let since = Date().timeIntervalSince(lastWidgetSample)
            guard since >= widgetSampleGap else {
                // Inside the window: queue one trailing pass so this change still lands, then bail
                // before the walk. Only ever one is queued.
                if widgetSampleTimer == nil {
                    widgetSampleTimer = Timer.scheduledTimer(withTimeInterval: widgetSampleGap - since,
                                                             repeats: false) { [weak self] _ in
                        self?.widgetSampleTimer = nil
                        self?.writeWidgetSummary()
                    }
                }
                return
            }
        }
        widgetSampleTimer?.invalidate(); widgetSampleTimer = nil   // this pass supersedes any queued one
        lastWidgetSample = Date()
        let day = widgetDayIndex
        // Calendar, not day*86400 minus the CURRENT UTC offset. That arithmetic used today's offset
        // for every row, so on a DST changeover the boundary moved an hour and rows either side were
        // counted into the wrong day. It also had no upper bound, so a row stamped in the future
        // counted as today's. Android windows this as the half-open [midnight, next midnight) via
        // LocalDate.atStartOfDay (AcabBleManager.updateWidget), and the two apps have to agree or
        // the same drive prints a different headline on each phone.
        let cal = Calendar.current
        let startOfTodayDate = cal.startOfDay(for: Date())
        let startOfToday = startOfTodayDate.timeIntervalSince1970
        let endOfToday = (cal.date(byAdding: .day, value: 1, to: startOfTodayDate)
                          ?? startOfTodayDate.addingTimeInterval(86400)).timeIntervalSince1970
        // Today's count = distinct detections first heard today (local). Naturally resets at
        // local midnight.
        // The old comment claimed this "skips replayed-approx history (its synthetic time sits near
        // epoch)". That stopped being true the moment bracketing moved those rows OFF the epoch onto
        // a plausible ordering key: a bracket straddling local midnight would now silently count a
        // row we explicitly cannot date to today. Exclude anything whose instant is not measured.
        // Per-category counts come out of this SAME loop, and are therefore also TODAY-scoped.
        // That is deliberate: the widget's headline number is today's count, so a breakdown taken
        // from the whole-store liveCounts could overshoot it and would read as a bug. These use
        // the same hidesInstant gate, so an undateable row is excluded from both the total and the
        // categories rather than being counted in one and not the other.
        //
        // widgetCategoryKey is NOT that same kind of gate, and it belongs on the buckets alone.
        // hidesInstant drops a row from both sides because we cannot place it in TODAY at all; a
        // .nearbyDevice (Desert's firehose), .watched or .unknown row is dated perfectly well, it
        // just has no strip glyph to draw it with. Gating the headline on it made the glance
        // contradict itself in the mode that produces the most hits: Desert's catch-all files
        // nearly everything as .nearbyDevice, so the face rendered a dimmed "0" over "today"
        // directly above a live "Nearby Device 12s ago", and a starred device firing read
        // "0 today" beside "Watched device 1m ago". A muted row is one the user asked us to drop;
        // a watched row is one the user asked us to shout about, and neither it nor an ambient row
        // may be quietly subtracted from the only running total this product puts on a home screen.
        //
        // So: the headline counts EVERY projected row first heard today whose instant we measured,
        // whatever its type, and the six buckets are a named breakdown of the part of that total
        // the widget has a glyph for. The strip can sum to LESS than the number above it (never
        // more), which reads as "412 today, 3 of them ALPR" rather than as a lost count.
        // Android twin: the same loop in AcabBleManager.updateWidget. The two apps have to answer
        // this identically or the same drive prints a different headline on each phone.
        var todayCount = 0
        var cat: [String: Int] = [:]
        let muted = activeIgnoredMacSet
        for (id, first) in firstSeenAt
        where first.timeIntervalSince1970 >= startOfToday && first.timeIntervalSince1970 < endOfToday {
            if timeBasis(for: id, stamp: first).hidesInstant { continue }
            guard let row = store[id],
                  activeProjectionIncludes(row, watched: watchedMacSet,
                                           activeIgnored: muted) else { continue }
            todayCount += 1
            if let key = row.type.widgetCategoryKey { cat[key, default: 0] += 1 }
        }
        // Last detection = the most recent row (detections is already sorted newest-first).
        // TimeBasis does NOT cross the App Group boundary, and the widget renders w_lastAt with
        // Text(_, style: .relative), which can only say "X ago". There is no way to render "we
        // cannot date this" through that API, so a bracketed or unknown row must never become
        // w_lastAt: it would print a confident "3h ago" for an instant nothing measured. Pick the
        // newest row that actually HAS a measured instant instead, and if there is none, leave the
        // slot empty so the widget falls back to its no-recent-detection state.
        var lastType = ""
        var lastAt = 0.0
        if let latest = detections.first(where: { !timeBasis(for: $0.id, stamp: lastSeen[$0.id]).hidesInstant }),
           let seen = lastSeen[latest.id] {
            lastType = latest.type.label
            lastAt = seen.timeIntervalSince1970
        }
        let connected = connectionState == .connected || demoMode
        // Today's breakdown for the medium face. One key per category rather than a dictionary,
        // because UserDefaults across an App Group is happiest with plain scalars and the widget
        // reads them individually anyway. Keys match DeviceType.widgetCategoryKey.
        let catCounts = WidgetCategory.allCases.map { cat[$0.rawValue] ?? 0 }
        // The lock-screen switch ("Hide details on lock screen") reaches the widget too: true draws
        // its "counts hidden" face (DetectionsWidget reads w_redact). settingsRedactLockScreen, so
        // the tour's preview switch drives the tour's widget and exitDemo's forced write puts the
        // real value back.
        let redact = settingsRedactLockScreen
        // Snapshot FIRST, then decide. Its fields are exactly the twelve values written below, so
        // an unchanged snapshot proves every stored value is already current and every write would
        // be a no-op - the writes used to go out unconditionally and only the reload was gated.
        // The reload gate itself is unchanged and is the important one: reloading for identical
        // data is what used to exhaust WidgetKit's budget and freeze the glance until the widget
        // was removed and re-added.
        let snapshot = WidgetSummarySnapshot(day: day, count: todayCount, lastType: lastType,
                                             lastAt: lastAt, connected: connected, cats: catCounts,
                                             redact: redact)
        guard force || snapshot != lastWidgetSnapshot else { return }
        lastWidgetSnapshot = snapshot
        d.set(todayCount, forKey: "w_countToday")
        d.set(day,        forKey: "w_day")
        d.set(lastType,   forKey: "w_lastType")
        d.set(lastAt,     forKey: "w_lastAt")
        d.set(connected,  forKey: "w_connected")
        d.set(redact,     forKey: "w_redact")
        for (c, n) in zip(WidgetCategory.allCases, catCounts) { d.set(n, forKey: c.defaultsKey) }
        reloadWidgetSoon(force: force)
    }

    /// Ask WidgetKit to refresh, at most once per `widgetReloadMinGap`. A change that lands inside
    /// the current window is not dropped: it arms a single trailing reload for the end of the
    /// window, so the glance catches up within the gap instead of waiting on the 15-minute
    /// backstop. Only ever one trailing reload is queued.
    private func reloadWidgetSoon(force: Bool) {
        let since = Date().timeIntervalSince(lastWidgetReload)
        if force || since >= widgetReloadMinGap {
            widgetReloadTimer?.invalidate(); widgetReloadTimer = nil
            lastWidgetReload = Date()
            WidgetCenter.shared.reloadAllTimelines()
        } else if widgetReloadTimer == nil {
            widgetReloadTimer = Timer.scheduledTimer(withTimeInterval: widgetReloadMinGap - since,
                                                     repeats: false) { [weak self] _ in
                self?.widgetReloadTimer = nil
                self?.lastWidgetReload = Date()
                WidgetCenter.shared.reloadAllTimelines()
            }
        }
    }

    /// A drone's accumulated flight path (empty for everything else).
    func track(for id: String) -> [CLLocationCoordinate2D] { trackHistory[id] ?? [] }

    /// A tracker's accumulated breadcrumb trail - the phone's path while it stayed with us
    /// (empty for everything else).
    func crumbTrail(for id: String) -> [CLLocationCoordinate2D] { crumbHistory[id] ?? [] }

    /// When this device's most recent crumb was dropped, i.e. the END of its crumb window.
    /// Read-only, added for FollowEvidence and nothing else: the follow score needs the close of
    /// the window, and lastSeen is the wrong stamp for it (a tag heard once more from a parked
    /// phone advances lastSeen without adding a crumb, which would stretch the duration in the
    /// sentence past the ground the crumbs actually cover). Mirrors Android's lastCrumbAt(id).
    func lastCrumbAt(for id: String) -> Date? { lastCrumbAt[id] }

    /// When this device's FIRST crumb was dropped, i.e. the START of its crumb window.
    /// The follow scorer's other stamp, and deliberately NOT firstSeenDate(for:): that one is when
    /// the device was first HEARD, it survives app restarts, and the crumbs do not, so scoring
    /// between them measured a window the trail never covered. Mirrors Android's firstCrumbAt(id).
    func firstCrumbAt(for id: String) -> Date? { firstCrumbAt[id] }

    /// Whether location is authorized at all, which is the difference between "we looked and saw
    /// nothing move" and "we were never watching". Only the follow panel asks, and only to pick
    /// which empty state to print: an unexplained blank there reads as a clean bill of health.
    /// Reading authorizationStatus does not prompt and does not start the radio.
    var locationAuthorized: Bool {
        switch locationAuthorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways: return true
        default: return false
        }
    }

    /// True when the user (or MDM) has explicitly shut location off - the map's "permission is
    /// off" empty state, which needs an Open Settings pointer. Distinct from .notDetermined,
    /// where the honest message is "nothing located yet", not "you turned this off".
    /// Reading authorizationStatus does not prompt and does not start the radio.
    var locationDenied: Bool {
        switch locationAuthorizationStatus {
        case .denied, .restricted: return true
        default: return false
        }
    }

    var locationRestricted: Bool { locationAuthorizationStatus == .restricted }
    var bluetoothRestricted: Bool { bluetoothAuthorization == .restricted }

    /// Phone's last known coordinate - used to center the no-GPS RSSI ring. Falls back to
    /// CoreLocation's cached fix, so browsing history while disconnected still has a center now
    /// that we don't keep location running when nothing needs it. Reading the cache costs no radio.
    var selfCoord: CLLocationCoordinate2D? { lastCoord ?? locationManager.location?.coordinate }

    /// Fresh, authorized phone position for actions that claim to happen "here". Unlike
    /// `selfCoord`, this never falls back to Core Location's undated cache and is therefore the
    /// only coordinate place-mute creation/evaluation may use.
    var currentLocationCoord: CLLocationCoordinate2D? { freshHereCoord }

    /// The watched card's "N ON BOARD", in stars: see starsOnBoard(entries:stars:). nil with no status.
    var boardStarCount: Int? {
        status.map { starsOnBoard(entries: $0.watchCount, stars: watched) }
    }

    /// The muted card's "N ON BOARD": see muteRulesOnBoard(entries:rules:). nil with no status.
    var boardMuteRuleCount: Int? {
        status.map { muteRulesOnBoard(entries: $0.ignoreCount, rules: ignored) }
    }

    /// Entries on the board's ignore list that this phone did not send (normally a rule made on
    /// another phone): the board's `ign` minus the entries this phone's board-backed rules account
    /// for (boardMuteEntries, where a muted drone is two). STATUS exposes only the total, so this
    /// is disclosure rather than editable synthetic rows.
    var boardOnlyMuteCount: Int {
        unrepresentedBoardRuleCount(boardCount: status?.ignoreCount ?? 0,
                                    localBoardBackedCount: boardIgnoredMacs.count)
    }

    // MARK: - Location gating
    //
    // Location is only ever used on-device to stamp detections and center the map, so it must run
    // only while something actually needs it. It used to start from the authorization callback,
    // which CoreLocation fires as soon as the delegate is assigned in init(), so an authorized
    // install began continuous background location on cold launch before the user touched
    // anything, and nothing ever stopped it: the blue indicator stayed lit and the process could
    // never suspend. Disconnected it wasn't even doing anything, sendPhoneLocation() bails without
    // a configChar.

    /// True while the phone's position is genuinely needed: a live board whose detections we
    /// stamp, Drive mode (whose background residency depends on location updates), or the tour's
    /// map centering.
    private var needsLocation: Bool {
        connectionState == .connected || driveModeOn || demoMode
    }

    private func updateLocationDesiredAccuracy() {
        let needsHereAccuracy = awaitingHereFix || ignored.contains(where: \.isPlaceScoped)
        locationManager.desiredAccuracy = needsHereAccuracy
            ? kCLLocationAccuracyNearestTenMeters
            : kCLLocationAccuracyHundredMeters
    }

    /// Start location if something needs it and we're allowed. Background updates are only ever
    /// enabled here, i.e. only while needed.
    private func startLocationIfNeeded() {
        guard needsLocation else { return }
        switch locationManager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways: break
        default: return
        }
        locationManager.allowsBackgroundLocationUpdates = true   // keep tagging if the app is backgrounded mid-drive
        locationManager.startUpdatingLocation()
    }

    /// Stop location once nothing needs it. Re-checks needsLocation rather than stopping outright:
    /// a dropout mid-drive must NOT kill the updates, they're what keeps the process alive so
    /// Drive mode survives the gap and willTerminate can still end the Live Activity.
    private func stopLocationIfIdle() {
        guard !needsLocation else { return }
        locationManager.stopUpdatingLocation()
        locationManager.allowsBackgroundLocationUpdates = false
    }

    // MARK: - Whitelist (ignored devices)

    /// Drop EVERY per-id side map for one detection: all twelve. Its only caller is the cap
    /// eviction in publishDetections. Muting does NOT come here: ignoreDevice preserves the sealed
    /// evidence row, and routing a mute through this would delete evidence. Any future teardown
    /// that removes a row by id must use it, because clearing only store + lastSeen once left
    /// firstSeenAt and the other maps populated. Mirrors Android's perDeviceMaps + evictKey, plus
    /// the iOS-only legacyObserverPair, which Android has no data for: its eleven are these twelve
    /// minus that one.
    private func evictKey(_ id: String) {
        store[id] = nil; lastSeen[id] = nil; rssiHistory[id] = nil
        trackHistory[id] = nil; firstSeenAt[id] = nil; capturedLoc[id] = nil
        bestRssi[id] = nil; legacyObserverPair[id] = nil; crumbHistory[id] = nil
        lastCrumbAt[id] = nil; firstCrumbAt[id] = nil   // both crumb stamps die with the crumbs
        histBasis[id] = nil
    }

    /// Fresh policy for ONE rule, read at call time - expiry, place radius, and fix age all
    /// checked NOW. The dossier renders this directly (mirroring Android's muteRuleStatus):
    /// deriving its headline from the 60 s-cached activeIgnoredMacSet let it claim
    /// MUTED-WITHIN-50-M for up to a minute after the HERE fix aged out. The cached set stays
    /// the per-packet hot-path filter; this is presentation-rate only.
    func muteRuleStatus(for item: IgnoredDevice, now: Date = .now) -> MuteRuleStatus {
        let here = item.isPlaceScoped
            ? currentLocationCoord.map { CLLocation(latitude: $0.latitude, longitude: $0.longitude) }
            : nil
        return evaluateMuteRule(item, now: now, here: here)
    }

    private func rebuildActiveIgnoredMacSet(now: Date = .now) {
        // Snapshot the fix once for the whole projection (mirrors Android's activeIgnoredMacs):
        // reading currentLocationCoord per rule re-ran the freshHereCoord validity/accuracy
        // chain and allocated a fresh "here" CLLocation for every place rule on every rebuild.
        let here = ignored.contains(where: \.isPlaceScoped)
            ? currentLocationCoord.map { CLLocation(latitude: $0.latitude, longitude: $0.longitude) }
            : nil
        (activeIgnoredMacSet, alertSuppressedMacSet) = muteEntrySets(ignored, now: now, here: here)
    }

    private var boardIgnoredMacs: [String] { boardMuteEntries(ignored) }
    private var boardIgnoredMacSet: Set<String> { Set(boardIgnoredMacs) }

    /// Is this row muted right now, as the active surfaces and the Log's MUTED label read it? The
    /// projection rule (activeProjectionIncludes), so a current star outranks a current mute here
    /// as it does at the ingest gate. TWIN: isMutedForProjection in AcabBleManager.kt.
    func isIgnored(_ d: Detection) -> Bool {
        !activeProjectionIncludes(d, watched: watchedMacSet, activeIgnored: activeIgnoredMacSet)
    }

    /// The rule that mutes this row (muteRuleIndex). The dossier shows it and ignoreDevice edits it
    /// in place, so Change edits the rule the dossier shows.
    func muteRule(for d: Detection) -> IgnoredDevice? { muteRuleIndex(for: d, in: ignored).map { ignored[$0] } }

    /// Silence a device locally; permanent scope is also persisted on the board.
    /// A new rule is stored under the row's `listKey`: its id key when the row carries an id (a
    /// drone, a body cam sent with its serial), else its MAC. A rule that already covers the row
    /// (muteRule(for:)) is edited in place and keeps its entry: a MAC rule is never removed or
    /// turned into an id rule here, because it may be what mutes another row at that address.
    /// A drone's id rule also stores the drone's address (muteRuleSeed), which the board is sent too.
    /// Ignoring and watching are mutually exclusive, so this also removes every star the rule
    /// clashes with. The edit itself is listsAfterMute, a pure function the model test runs.
    /// Capped at the firmware's 256 entries like the bulk path (muteListHasRoom; a muted drone
    /// takes two): the board truncates the list, so an entry past it would sit in the app looking
    /// silenced while the board kept alerting on it.
    ///
    /// Returns false for THREE reasons, in this order: an entry the board could never store (see
    /// isBoardPushableMac; only a spoofed or non-conforming peer advertises such a MAC, and an id
    /// key always has the shape), a `.here` scope
    /// with no fix to anchor it, or a full list (the device was NOT ignored). muteRefusal(for:scope:)
    /// names which one, with the same guards in the same order, so the mute sheet can say the one
    /// thing that helps. Android twin: ignoreDevice / muteRefusal in AcabBleManager.kt.
    ///
    /// A mute that lands also removes every star its rule clashes with (starAndMuteClash) and withdraws
    /// the delivered alerts it makes stale, which name devices in Notification Center
    /// (withdrawAlerts).
    @discardableResult
    func ignoreDevice(_ d: Detection, scope: MuteScope = .permanent) -> Bool {
        // Same guard the batch path applies, on the shape the board can actually store. A blank or
        // malformed MAC would become a rule the app shows as muted while parseMac6 drops it, so the
        // board keeps alerting on the device and its count can never match ours again.
        guard isBoardPushableMac(d.listKey) else { return false }
        let here = currentLocationCoord
        if scope == .here, here == nil { return false }
        let before = managedLists
        guard case .applied(let after) = listsAfterMute(
            before, row: d,
            expiresAt: scope == .oneHour ? .now.addingTimeInterval(3600) :
                (scope == .oneDay ? .now.addingTimeInterval(86_400) : nil),
            latitude: scope == .here ? here?.latitude : nil,
            longitude: scope == .here ? here?.longitude : nil,
            radiusMeters: scope == .here ? 50 : nil,
            rows: storedRows(starredBy: before)) else { return false }
        // Past every refusal, so the mute holds: the shade must not keep naming what it covers.
        withdrawAlerts(for: [d], from: before, to: after)
        // Preserve the sealed evidence row. publishDetections() filters active rules from the
        // visible feed and reveals the row again after a timed/HERE rule ends.
        install(after, replacing: before)
        return true
    }

    /// Why ignoreDevice(d, scope:) refused: its three guards, in its order. Ask it only after a
    /// refusal; a mute it would accept still reads `.listFull`, the last guard.
    /// TWIN: muteRefusal in AcabBleManager.kt.
    func muteRefusal(for d: Detection, scope: MuteScope) -> MuteRefusal {
        if !isBoardPushableMac(d.listKey) { return .unstorableAddress }
        if scope == .here, currentLocationCoord == nil { return .locationNeeded }
        return .listFull
    }

    /// Silence several devices at once (the Log's select mode). One ignore-list
    /// push and one republish instead of one per row. The firmware accepts up to 256
    /// entries, so we cap the list there (muteListHasRoom: a muted drone takes two).
    ///
    /// A MAC the board could never store (isBoardPushableMac) IS counted in the return, because a
    /// row the board cannot parse ends up muted nowhere. Same spoofed/non-conforming-peer envelope
    /// as ignoreDevice's first refusal (MuteRefusal.unstorableAddress). The return mixes that
    /// reason with the full list, so the caller's message names no reason ("N couldn't be muted");
    /// a single mute from the detail screen says which. Android twin:
    /// AcabBleManager.ignoreDevices, same rule and same wording.
    @discardableResult
    func ignoreDevices(_ list: [Detection]) -> Int {
        // One fold over a local value, not the @Published arrays: every element-wise write fires
        // didSet (DeviceNames rebuild, active-set rebuild, accuracy update, SwiftUI invalidation),
        // so a select-all bulk mute would run hundreds of O(n) rebuilds on the main thread.
        // `install` assigns each list once. Each step is the single mute's own edit
        // (listsAfterMute, permanent scope), so the two paths cannot drift.
        let before = managedLists
        let starredRows = storedRows(starredBy: before)   // one store walk for the whole batch
        var after = before
        var refused = 0
        var accepted: [Detection] = []
        var attempted = Set<String>()
        for d in list {
            // Dedupe FIRST so one device listed twice cannot be refused twice, then count a
            // refusal. A row the board cannot parse, or one the full list turned away, ends up
            // muted NOWHERE, and dropping it silently made the Log's `requested - refused` tally
            // report it as muted. Android twin: the same step in AcabBleManager.ignoreDevices.
            guard attempted.insert(d.listKey).inserted else { continue }
            switch listsAfterMute(after, row: d, rows: starredRows) {
            case .applied(let next): after = next; accepted.append(d)
            case .refusedUnstorable, .refusedFull: refused += 1
            }
        }
        // Same withdrawal as ignoreDevice, for everything this call muted (or found muted).
        withdrawAlerts(for: accepted, from: before, to: after)
        install(after, replacing: before)
        return refused
    }

    /// Remove one entry from the mute list (the managed list's Unmute, by the entry it shows).
    func unignore(_ mac: String) {
        let before = managedLists
        var after = before
        after.ignored.removeAll { $0.mac == mac.lowercased() }
        install(after, replacing: before)
    }

    /// Un-silence a row (the dossier's Unmute): every rule that covers it (listsAfterUnmute), or
    /// the tap would leave it muted by another.
    func unignore(_ d: Detection) {
        let before = managedLists
        install(listsAfterUnmute(before, row: d), replacing: before)
    }

    /// Both lists as the value the list edits transform (ManagedLists).
    private var managedLists: ManagedLists { ManagedLists(ignored: ignored, watched: watched) }

    /// Install a list edit's result: ONE assignment per list that changed (each fires its didSet
    /// once), then persist, push to the board, and republish. The only writer of both lists for a
    /// user edit, so no edit can update one list and forget what it did to the other.
    private func install(_ after: ManagedLists, replacing before: ManagedLists) {
        let ignoredChanged = after.ignored != before.ignored
        let watchedChanged = after.watched != before.watched
        guard ignoredChanged || watchedChanged else { return }
        let previousBoardMacs = boardIgnoredMacSet
        if watchedChanged { watched = after.watched }
        if ignoredChanged { ignored = after.ignored }
        if ignoredChanged { persistIgnored(); syncIgnoreListIfChanged(from: previousBoardMacs) }
        if watchedChanged { persistWatched(); sendWatchList() }
        // A star changes what the feed shows only against a mute rule (it outranks one).
        if ignoredChanged || !after.ignored.isEmpty { publishDetections() }
    }

    /// The stored rows a star in `lists` covers: the rows a mute edit can clash over
    /// (starAndMuteClash), and few. One walk of the store, on a tap.
    private func storedRows(starredBy lists: ManagedLists) -> [Detection] {
        let stars = watchEntries(lists.watched)
        return store.values.filter { $0.isListed(in: stars) }
    }

    /// Withdraw the delivered alerts an edit made stale, by what the edit covers rather than by
    /// the row that was tapped: every stored row a rule it added or changed now mutes, every row
    /// a star it removed used to cover (a mute removes stars, and so does Stop Watching), and the
    /// tapped rows themselves. A MAC rule or a MAC star covers every row at its address, each with
    /// its own alert key, and an id star's address covers the board's `t:8` row. Real alerts only;
    /// a sample-data edit leaves Notification Center alone, as a sample Clear does.
    /// TWIN: withdrawAlerts in AcabBleManager.kt.
    private func withdrawAlerts(for tapped: [Detection], from before: ManagedLists, to after: ManagedLists) {
        guard !demoMode else { return }
        let newRules = after.ignored.filter { !before.ignored.contains($0) }
        let goneStars = before.watched.filter { !after.watched.contains($0) }
        var keys = Set(tapped.map(\.alertKey))
        for star in goneStars { keys.insert(star.mac); if let address = star.address { keys.insert(address) } }
        if !newRules.isEmpty || !goneStars.isEmpty {
            for row in store.values
            where newRules.contains(where: { $0.covers(row) }) || goneStars.contains(where: { $0.covers(row) }) {
                keys.insert(row.alertKey)
            }
        }
        notifier.removeDetectionNotifications(forKeys: Array(keys))
    }

    private func pruneExpiredMutes() {
        let previousBoardMacs = boardIgnoredMacSet
        let kept = ignored.filter { $0.expiresAt.map { $0 > .now } ?? true }
        guard kept.count != ignored.count else { return }
        ignored = kept
        persistIgnored(); syncIgnoreListIfChanged(from: previousBoardMacs)
        publishDetections()
    }

    /// Timed rules and coordinate freshness change with the clock even when no BLE or GPS event
    /// arrives. Re-evaluate once a minute so a HERE rule whose last fix ages out reveals retained
    /// evidence promptly instead of waiting for an unrelated detection to republish the feed.
    private func refreshMutePolicy() {
        pruneExpiredMutes()
        rebuildActiveIgnoredMacSet()
        if activeIgnoredMacSet != publishedActiveIgnoredMacs { publishDetections() }
    }

    // MARK: - Watchlist (starred devices)

    /// Is this row starred, by its address or by its id (Detection.isListed(in:))? Allocation-free
    /// for store walks: it reads the strings Detection stored at decode, so Log/Map snapshots do
    /// not rebuild a String for every row every pass.
    func isWatched(_ detection: Detection) -> Bool { detection.isListed(in: watchedMacSet) }

    /// Star a device: the board alerts on this exact MAC every time it's seen, even
    /// with no signature match. Watching and ignoring are mutually exclusive, so this
    /// also removes the row's rules from the ignore list (the scan path drops ignored rows
    /// before classification, so a starred device must not also be silenced).
    /// A row that carries an id is starred under its id key (`listKey`), so one body cam on a
    /// shared address is starred without the others. See WatchedDevice for what the board does
    /// with that entry.
    func watchDevice(_ d: Detection) {
        let before = managedLists
        switch listsAfterStar(before, row: d, rows: Array(store.values)) {
        case .refusedUnstorable:
            // Same shape guard as the ignore paths: a star the board's parser drops leaves the app
            // claiming a watch the board never took, and "wat" diverged for the session.
            return
        case .refusedFull:
            // At the firmware's 256 entries the board would truncate the list, so a star past it
            // would sit in the app looking watched while the board never alerted on it. Refuse,
            // but tell the user. An id star is two entries (watchListHasRoom).
            watchlistFull = true
        case .applied(let after):
            // Starring un-mutes: every rule the new star clashes with goes (starAndMuteClash), as a
            // mute removes every star it clashes with.
            install(after, replacing: before)
        }
    }

    /// Remove one star (the managed list's Stop Watching, by the entry it shows), and withdraw the
    /// alerts it leaves stale: the user just said this one no longer needs flagging, and an alert
    /// names it in Notification Center. Which alerts is decided by what the star covered
    /// (withdrawAlerts). TWIN: unwatch(mac) in android AcabBleManager.kt, the same scope.
    func unwatch(_ mac: String) {
        let before = managedLists
        var after = before
        after.watched.removeAll { $0.mac == mac.lowercased() }
        withdrawAlerts(for: [], from: before, to: after)
        install(after, replacing: before)
    }

    /// Un-star a row (the dossier's Stop Watching): every star that covers it (listsAfterUnstar),
    /// or the tap would leave it starred by another. A star goes whole, its address with it.
    func unwatch(_ d: Detection) {
        let before = managedLists
        let after = listsAfterUnstar(before, row: d)
        withdrawAlerts(for: [d], from: before, to: after)
        install(after, replacing: before)
    }

    /// Rename a starred device's label.
    /// Rename an ignored device. Same contract as renameWatched: an empty string is ignored so a
    /// cleared field can't blank the label and leave an unidentifiable row on the managed screen.
    func renameIgnored(_ mac: String, to label: String) {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let i = ignored.firstIndex(where: { $0.mac == mac.lowercased() }) else { return }
        ignored[i].label = trimmed
        persistIgnored()   // label is app-side only; the board only needs the MAC list
    }

    /// Rename a starred device. Trims and rejects an empty label, so clearing the field cannot
    /// blank the name and leave an unidentifiable row. renameIgnored's comment already claimed
    /// "same contract as renameWatched", but this side had neither the trim nor the guard, so a
    /// cleared field silently wiped the label and the log row fell back to the device class.
    func renameWatched(_ mac: String, to label: String) {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let m = mac.lowercased()
        guard !trimmed.isEmpty, let i = watched.firstIndex(where: { $0.mac == m }) else { return }
        watched[i].label = trimmed
        persistWatched()   // label is app-side only; the board only needs the MAC list
    }

    private func loadWatched() {
        if let url = watchURL, let data = try? Data(contentsOf: url),
           let list = try? JSONDecoder().decode([WatchedDevice].self, from: data) {
            watched = list
            reconcileLegacyAfterProtectedLoad(list, to: url, kind: .watched,
                                               legacyKey: watchKey)
            return
        }
        // one-time migration off the old plaintext, backed-up UserDefaults store, then scrub it so
        // the tracked-gear MACs + names no longer sit unprotected in the app's defaults / backup.
        if let migration = migrateLegacyManagedList(
            [WatchedDevice].self,
            data: defaults.data(forKey: watchKey),
            persistProtected: { [weak self] list in
                self?.persistManagedList(list, to: self?.watchURL, kind: .watched) ?? false
            },
            removeLegacy: { self.defaults.removeObject(forKey: self.watchKey) }
        ) {
            watched = migration.value
            if !migration.protectedWriteSucceeded { pendingLegacyManagedLists.insert(.watched) }
        }
    }
    @discardableResult
    private func persistWatched(scheduleRetryOnFailure: Bool = true) -> Bool {
        guard managedListWritesAllowed(isDemoMode: demoMode) else { return true }
        return persistManagedList(watched, to: watchURL, kind: .watched,
                                  scheduleRetryOnFailure: scheduleRetryOnFailure)
    }
    /// Send the watch list to the board so it alerts on those MACs at the source. Same
    /// MAC string format as the ignore push, chunked the same way, debounced per key.
    /// USER-EDIT path only (see sendIgnoreList).
    private func sendWatchList() {
        guard managedListWritesAllowed(isDemoMode: demoMode) else { return }
        listPushAttempts["watch"] = 0   // user edit: re-arm the budget, as syncIgnoreListIfChanged does
        setListClearPending("watch", watched.isEmpty)   // tracks the edit; re-starring retires it
        scheduleListPush("watch")
    }

    // MARK: - Seen watermark ("mark all seen")

    /// Drop a "seen" baseline: everything currently in the log becomes "seen", and the New-only
    /// filter then shows only what arrives after this. The live-axis baseline is the NEWEST
    /// first-seen stamp among real rows (pseudo-band rows excluded), or now when there are none,
    /// not the wall clock: a buffered record drained after the tap whose own time falls between
    /// the newest row and the tap was never in front of the user, so it must read New. It is
    /// capped at now, so a row stamped in the future (the phone clock moved back) cannot mark
    /// later live rows seen. Mirrors Android's markAllSeen, the same filter on HIST_PSEUDO_BASE,
    /// the same fallback and the same cap.
    func markAllSeen() {
        let now = Date()
        let newest = store.keys.compactMap { firstSeenAt[$0] }.filter { $0 > histPseudoBase }.max()
        let mark = min(newest ?? now, now)
        seenWatermark = mark
        // Baseline the pseudo band too, on its stable axis: the highest buffer seq among the
        // still-.unknown rows is the most recent undateable record, so anything the board hands
        // us beyond it is New. Without this second baseline a post-mark drain of records nothing
        // can date (pre-boot-counter firmware, or a drain that never closes) could never surface
        // in the New-only filter again: pseudo stamps sit just above the epoch, forever below any
        // live-axis watermark. Mirrors Android's approxWatermark.
        let maxUnknownSeq = histBasis.values.filter { $0.basis == .unknown }.map(\.seq).max() ?? 0
        if maxUnknownSeq > approxSeenSeq { approxSeenSeq = maxUnknownSeq }
        #if targetEnvironment(macCatalyst)
        macUpdateDockBadge()   // nothing publishes for a watermark move
        #endif
        guard seenWatermarkWritesAllowed(isDemoMode: demoMode) else { return }
        defaults.set(mark.timeIntervalSince1970, forKey: watermarkKey)
        defaults.set(Int(approxSeenSeq), forKey: approxSeenSeqKey)
    }

    /// First-run baseline for the New dots. The first time the log is ever opened, treat whatever
    /// is already stored as seen, so a fresh install (or a first offline backlog) does not paint a
    /// dot on every row. Once-only, guarded by a persisted flag; from then on the watermark
    /// advances each time the user leaves the Log tab outside sample data (MainTabView.onChange(of:
    /// tab), gated by logTabLeaveMarksSeen), so a New dot always means "arrived since you last
    /// looked". Mirrors Android's seedSeenWatermarkOnce.
    func seedSeenWatermarkOnce() {
        // The sample seed owns the sample log's baseline (placeDemoDetections: the rows flagged
        // new read New). Do not re-baseline it here, and do not read or write the real once-only
        // flag: doing so made merely browsing the tour mark retained evidence as seen after exit.
        // Android's seedSeenWatermarkOnce returns early in sample data the same way.
        if demoMode { return }
        guard !defaults.bool(forKey: seenWatermarkSeededKey) else { return }
        markAllSeen()
        defaults.set(true, forKey: seenWatermarkSeededKey)
    }

    /// Has this detection been seen yet? New means first heard after the watermark
    /// (or always New when no watermark is set).
    func isUnseen(_ d: Detection) -> Bool {
        guard let mark = seenWatermark else { return true }
        guard let first = firstSeenAt[d.id] else { return true }
        // Two axes, two baselines (mirrors Android's isNewSinceWatermark). Live stamps ascend
        // with the wall clock and compare against the date watermark. Pseudo-band stamps are
        // renumbered ordering keys (see resolveBracketedHistory), so recency there is judged on
        // the buffer seq underneath them: only a record buffered AFTER the mark reads as New.
        if first <= histPseudoBase {
            // A pre-basis legacy row carries no seq to order by; it can only have entered at
            // load time, so it was present when the user marked - call it seen.
            guard let h = histBasis[d.id] else { return false }
            return h.seq > approxSeenSeq
        }
        return first > mark
    }

    private func loadIgnored() {
        if let url = ignoreURL, let data = try? Data(contentsOf: url),
           let list = try? JSONDecoder().decode([IgnoredDevice].self, from: data) {
            ignored = list
            reconcileLegacyAfterProtectedLoad(list, to: url, kind: .ignored,
                                               legacyKey: ignoreKey)
            return
        }
        // one-time migration off the old plaintext, backed-up UserDefaults store, then scrub it.
        if let migration = migrateLegacyManagedList(
            [IgnoredDevice].self,
            data: defaults.data(forKey: ignoreKey),
            persistProtected: { [weak self] list in
                self?.persistManagedList(list, to: self?.ignoreURL, kind: .ignored) ?? false
            },
            removeLegacy: { self.defaults.removeObject(forKey: self.ignoreKey) }
        ) {
            ignored = migration.value
            if !migration.protectedWriteSucceeded { pendingLegacyManagedLists.insert(.ignored) }
        }
    }
    @discardableResult
    private func persistIgnored(scheduleRetryOnFailure: Bool = true) -> Bool {
        guard managedListWritesAllowed(isDemoMode: demoMode) else { return true }
        return persistManagedList(ignored, to: ignoreURL, kind: .ignored,
                                  scheduleRetryOnFailure: scheduleRetryOnFailure)
    }

    // MARK: whitelist / watchlist persistence (Application Support, file-protected)
    // The ignore + watch lists hold MACs plus the advertised NAMES of tracked surveillance gear,
    // so they get the same at-rest posture as the detections store: a
    // completeFileProtectionUnlessOpen file in Application Support, excluded from iCloud/iTunes
    // backup. (Previously plaintext, backed-up UserDefaults, readable while the phone was locked
    // and copied into device backups.)
    private var ignoreURL: URL? { appSupportFile("acab-ignored.json") }
    private var watchURL: URL? { appSupportFile("acab-watched.json") }

    private func appSupportFile(_ name: String) -> URL? {
        guard let dir = try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true) else { return nil }
        return dir.appendingPathComponent(name)
    }

    /// .completeFileProtectionUnlessOpen, the detections store's class (see persistDetections):
    /// a closed list still cannot be read on a locked phone, but .atomic writes a fresh file, so a
    /// save that lands while locked succeeds. With plain .completeFileProtection a timed mute
    /// expiring in a pocketed Live Mode session (pruneExpiredMutes off the minute timer) failed to
    /// save and raised the managed-list error for a write the OS could never accept.
    private func writeProtectedList<T: Encodable>(_ value: T, to url: URL?) -> Bool {
        performProtectedManagedListWrite(value, to: url) { data, url in
            try data.write(to: url, options: [.atomic, .completeFileProtectionUnlessOpen])
            var v = URLResourceValues()
            v.isExcludedFromBackup = true
            var u = url
            try u.setResourceValues(v)
        }
    }

    /// Complete an interrupted migration whose protected JSON landed but whose backup exclusion did
    /// not. The loaded protected value is authoritative; the legacy copy is only a privacy fallback.
    /// Re-writing through writeProtectedList reasserts BOTH its file protection and exclusion after
    /// the atomic replacement, and the helper removes UserDefaults only after that full operation.
    private func reconcileLegacyAfterProtectedLoad<T: Encodable>(
        _ value: T, to url: URL, kind: ManagedListKind, legacyKey: String
    ) {
        let legacyPresent = defaults.object(forKey: legacyKey) != nil
        guard legacyPresent else { return }
        pendingLegacyManagedLists.insert(kind)
        _ = reconcileLegacyManagedListAfterProtectedLoad(
            value, legacyPresent: true,
            persistProtected: { [weak self] value in
                self?.persistManagedList(value, to: url, kind: kind,
                                         scrubPendingLegacyOnSuccess: false) ?? false
            },
            removeLegacy: { [weak self] in
                self?.defaults.removeObject(forKey: legacyKey)
                self?.pendingLegacyManagedLists.remove(kind)
            })
    }

    @discardableResult
    private func persistManagedList<T: Encodable>(
        _ value: T, to url: URL?, kind: ManagedListKind,
        scheduleRetryOnFailure: Bool = true,
        scrubPendingLegacyOnSuccess: Bool = true
    ) -> Bool {
        #if targetEnvironment(macCatalyst)
        // Never over a list this launch has not read yet: on the Mac the window can be in use
        // while the load is still owed (loadProtectedFilesIfAvailable).
        let saved = protectedFilesLoaded && writeProtectedList(value, to: url)
        #else
        let saved = writeProtectedList(value, to: url)
        #endif
        managedListPersistenceState.record(kind, succeeded: saved)
        managedListSavePending = managedListPersistenceState.hasPendingWrites
        if saved {
            // A migration fallback is privacy-sensitive but also the only durable copy after a
            // failed first write. Scrub it at the first later success, never earlier.
            if scrubPendingLegacyOnSuccess,
               pendingLegacyManagedLists.remove(kind) != nil {
                let key = kind == .watched ? watchKey : ignoreKey
                defaults.removeObject(forKey: key)
            }
            if !managedListSavePending {
                managedListRetryTimer?.invalidate()
                managedListRetryTimer = nil
                managedListPersistenceError = nil
            }
        } else {
            managedListPersistenceError = "The change is active for this session but has not been saved to protected storage. The app will retry shortly and whenever it returns to the foreground."
            if scheduleRetryOnFailure { scheduleManagedListPersistenceRetry() }
        }
        return saved
    }

    private func scheduleManagedListPersistenceRetry() {
        guard managedListRetryTimer == nil else { return }
        managedListRetryTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: false) {
            [weak self] _ in
            self?.managedListRetryTimer = nil
            self?.retryManagedListPersistence()
        }
    }

    /// Retry once per failure plus on foreground/manual request. A persistent disk-full/protection
    /// failure must stay visible, but should not wake the process in an unbounded timer loop.
    func retryManagedListPersistence() {
        managedListRetryTimer?.invalidate()
        managedListRetryTimer = nil
        if managedListPersistenceState.needsRetry(.ignored) {
            persistIgnored(scheduleRetryOnFailure: false)
        }
        if managedListPersistenceState.needsRetry(.watched) {
            persistWatched(scheduleRetryOnFailure: false)
        }
    }

    func dismissManagedListPersistenceError() {
        managedListPersistenceError = nil
    }
    /// Persisted USER-EDIT path. A scoped-only edit does not change the board-backed projection,
    /// so it must not send an empty replacement or create a clear-pending flag. That preserves
    /// permanent board mutes owned by another phone while timed/HERE rules stay local.
    private func syncIgnoreListIfChanged(from previousBoardMacs: Set<String>) {
        guard managedListWritesAllowed(isDemoMode: demoMode) else { return }
        let currentBoardMacs = boardIgnoredMacSet
        guard currentBoardMacs != previousBoardMacs else { return }
        // A real change to the list the board holds re-arms the reconciler's budget: the divergence
        // it gave up on was about the OLD list, and this push is not the reconciler spending from
        // it. Android twin: sendIgnoreList's `if (userEdit) ignorePushAttempts = 0`.
        listPushAttempts["ignore"] = 0
        setListClearPending("ignore", currentBoardMacs.isEmpty)
        scheduleListPush("ignore")
    }

    /// Whether the last user edit on `key` emptied the list and we have not yet delivered that
    /// clear to a board. Persisted, because the edit can happen while disconnected and the board
    /// must still learn about it on the next connect.
    private func listClearPending(_ key: String) -> Bool {
        defaults.bool(forKey: "acab.\(key).clearPending")
    }
    private func setListClearPending(_ key: String, _ pending: Bool) {
        defaults.set(pending, forKey: "acab.\(key).clearPending")
    }

    /// Re-state both lists to a freshly connected board.
    ///
    /// Skips a list we have nothing to say about. Pushing an EMPTY list unconditionally is how a
    /// fresh install (or any second phone that had never starred anything) silently wiped every
    /// star on a board the instant it connected: the push committed an empty list and the board
    /// rewrote its NVS. An empty list is only worth sending when the user actually emptied it,
    /// which is what the persisted clear-pending flag records. The firmware refuses a bare empty
    /// commit as well (it requires "clr"), so this is belt and braces, not the only guard.
    private func resyncListsOnConnect() {
        switch boardListSyncAction(localCount: min(boardIgnoredMacs.count, 256), boardCount: nil,
                                   clearPending: listClearPending("ignore")) {
        case .pushList, .pushClear: sendIgnoreListResync()
        case .none, .acknowledgeClear: break
        }
        switch boardListSyncAction(localCount: min(boardWatchEntries(watched).count, 256), boardCount: nil,
                                   clearPending: listClearPending("watch")) {
        case .pushList, .pushClear: sendWatchListResync()
        case .none, .acknowledgeClear: break
        }
    }
    private func sendIgnoreListResync() { scheduleListPush("ignore") }
    private func sendWatchListResync()  { scheduleListPush("watch") }

    // Star/ignore pushes are debounced per list key: every toggle resends the ENTIRE list
    // (13 chunked write-with-response writes at a full 256 entries), so rapid taps queued
    // seconds of serialized GATT traffic ahead of every other config write - volume,
    // detector toggles, GPS uplink - plus an NVS rewrite per committed list on the board.
    // Each push is a full-list replacement (last one wins) and both lists are re-pushed on
    // every connect, so trailing-edge coalescing is lossless.
    private var listPushTimers: [String: Timer] = [:]
    private var lastListPush: [String: Date] = [:]
    private let listPushInterval: TimeInterval = 1.0

    /// Full-list re-pushes the STATUS reconciler may spend on ONE divergence, per key, before it
    /// gives up on this connection. Reset on a fresh link and on any user edit, so only a
    /// divergence the board can never resolve runs the budget out. Android twin:
    /// ignorePushAttempts / watchPushAttempts and MAX_LIST_PUSH_ATTEMPTS in AcabBleManager.
    private var listPushAttempts: [String: Int] = [:]
    private static let maxListPushAttempts = 3

    /// Leading edge + trailing coalesce, per key: a single tap (and the connect-time
    /// re-push) still goes out immediately; spam collapses into one trailing send that
    /// reads the list's LATEST contents when it fires.
    private func scheduleListPush(_ key: String) {
        guard listPushTimers[key] == nil else { return }   // a trailing push is already queued
        let elapsed = Date().timeIntervalSince(lastListPush[key] ?? .distantPast)
        if elapsed >= listPushInterval {
            pushMacList(key)
        } else {
            listPushTimers[key] = Timer.scheduledTimer(withTimeInterval: listPushInterval - elapsed,
                                                       repeats: false) { [weak self] _ in
                self?.listPushTimers[key] = nil
                self?.pushMacList(key)
            }
        }
    }

    private func pushMacList(_ key: String) {
        guard managedListWritesAllowed(isDemoMode: demoMode) else { return }
        lastListPush[key] = Date()
        let macs = (key == "watch") ? boardWatchEntries(watched) : boardIgnoredMacs
        sendMacList(key: key, macs: macs)
        // Do not retire an empty-list intent here. Enqueue/canWriteConfig proves only that a write
        // was attempted; reconcilePendingListClear waits for a later board STATUS count of zero.
    }

    private func reconcileBoardList(_ key: String, localCount: Int, boardCount: Int) {
        switch boardListSyncAction(localCount: min(localCount, 256), boardCount: boardCount,
                                   clearPending: listClearPending(key)) {
        case .none:
            listPushAttempts[key] = 0   // the board agrees: the next divergence gets a full budget
        case .pushList, .pushClear:
            // BOUNDED, like every other convergence loop in this file (reconcileBuzzer's fast
            // burst, handleHistEnd's histResyncCap). A count the board can never match - a MAC its
            // parseMac6 rejects, a list saved by an older build, a v1.7 board with no "watch"
            // handler that never reports "wat" - leaves the two sides permanently unequal, and the
            // commit chunk of every push we make sets the firmware's statusDirty, so the status
            // frame that comes back asks for the next push. The 1 s debounce below only paces that
            // loop, it does not end it: unbounded, this sent a full 13-chunk list push about once
            // a second for the whole session, on the serialized GATT queue ahead of every buzzer,
            // detector and GPS write, and rewrote the board's NVS on each committed round. Past
            // the cap, stop asking: the phone-side mute still holds (ingest drops muted MACs
            // itself) and the next connection or user edit re-arms the attempts. Android twin: the
            // MAX_LIST_PUSH_ATTEMPTS gate in the STATUS branch of AcabBleManager.ingest.
            let spent = listPushAttempts[key] ?? 0
            guard spent < Self.maxListPushAttempts else { return }
            listPushAttempts[key] = spent + 1
            scheduleListPush(key)
        case .acknowledgeClear:
            listPushAttempts[key] = 0   // the board just proved it took the clear
            setListClearPending(key, false)
        }
    }

    /// CoreBluetooth does not echo the payload in didWriteValueFor, so a failed Config response
    /// cannot be attributed to one chunk. Re-arm each authoritative managed list; the debounce
    /// coalesces duplicates and the next STATUS count terminates reconciliation.
    private func retryManagedListsAfterConfigWriteFailure() {
        guard managedListWritesAllowed(isDemoMode: demoMode) else { return }
        if !boardIgnoredMacs.isEmpty || listClearPending("ignore") { scheduleListPush("ignore") }
        if !watched.isEmpty || listClearPending("watch") { scheduleListPush("watch") }
    }

    /// Push a MAC list to the board under `key` ("ignore" or "watch"), split into chunks of
    /// at most 20 MACs so even a full 256-entry list stays well under the 512 B ATT write
    /// cap. Every chunk except the last carries "more":true, which the firmware STAGES
    /// (appends without committing); the final chunk omits "more" so the firmware appends
    /// then COMMITS the whole staged list. A list of <=20 sends as a single write with no
    /// "more" (unchanged behavior), and an empty list sends one bare write that commits an
    /// empty list (clears it on the board). Writes go out write-with-response, so the chunks
    /// arrive in order.
    private func sendMacList(key: String, macs: [String]) {
        let chunkSize = 20
        // "clr" marks an empty list as a DELIBERATE clear. Firmware refuses a bare empty commit
        // and keeps whatever it had, so this flag is what makes "unstar the last device" work.
        guard macs.count > chunkSize else {
            var cfg: [String: Any] = [key: macs]
            if macs.isEmpty { cfg["clr"] = true }
            writeConfig(cfg)
            return
        }
        var i = 0
        while i < macs.count {
            let end = min(i + chunkSize, macs.count)
            var cfg: [String: Any] = [key: Array(macs[i..<end])]
            if end < macs.count { cfg["more"] = true }   // non-final chunk: stage, don't commit
            writeConfig(cfg)
            i = end
        }
    }

    /// Push the store into the published feed immediately. Sorts most-recent-first, caps the
    /// array so a huge Desert-mode store doesn't hand SwiftUI thousands of rows, and, while Live
    /// Mode runs, recomputes the per-category counts (O(store)) for the Live Activity.
    private func publishDetections() {
        publishTimer?.invalidate()
        publishTimer = nil
        lastPublish = Date()

        // Mirror the drain tally here, at the coalesced cadence (ingest schedules a publish
        // for every history record): writing this @Published counter per record defeated the
        // 3 Hz ceiling and re-rendered every mounted tab once per replayed record.
        if offlineSyncCount != histReceived { offlineSyncCount = histReceived }

        // Newest-first on lastSeen. A bracketed row's lastSeen is the ordering key
        // resolveBracketedHistory() derived from the boots on either side of it, so it lands
        // between them instead of at the epoch; only a row nothing could bound still sorts down
        // in the pseudo-time band. Neither is ever rendered as a time (see timeBasis).
        // Decorate-sort-undecorate. The old comparator resolved lastSeen through a String-keyed
        // dictionary INSIDE the comparison, so a 5,000-row sort paid ~123,000 hashed lookups per
        // publish, three times a second, on main. Resolving each key once first makes it 5,000
        // lookups and leaves the sort comparing plain Doubles.
        let sorted = store.values
            .map { (d: $0, t: (lastSeen[$0.id] ?? .distantPast).timeIntervalSinceReferenceDate) }
            .sorted { $0.t > $1.t }
            .map(\.d)
        // Rolling cap on the backing store too, so a long Desert-mode session can't grow
        // memory without bound (parity with Android's STORE_CAP). Which rows go is
        // storeEvictionVictims: ambient rows first, a flood's own rows next, then the oldest
        // flags, and watched rows last, so neither an airport-density Desert firehose nor a
        // flood of faked signatures can push older evidence out of the store.
        var logRows = sorted
        if sorted.count > liveFeedCap {
            let watchedMacs = watchedMacSet
            let evict = storeEvictionVictims(
                rows: Array(sorted.reversed()), overflow: sorted.count - liveFeedCap, now: lastPublish,
                id: { $0.id }, isAmbient: { $0.type == .nearbyDevice },
                isWatched: { $0.isListed(in: watchedMacs) },
                // Only a first-seen stamp that is a clock reading counts toward a flood. A bracketed
                // or unknown replay row is re-keyed near the sync time by resolveBracketedHistory,
                // so counting it would let a large offline replay evict itself. Android keeps those
                // rows at their near-2001 pseudo stamp, which never falls inside the window.
                firstSeen: { d in
                    switch self.timeBasis(for: d.id) {
                    case .exact, .reconstructed: return self.firstSeenAt[d.id]
                    case .bracketed, .unknown: return nil
                    }
                })
            for id in evict { evictKey(id) }   // evictKey's only caller; muting keeps rows
            let evictIds = Set(evict)
            logRows = sorted.filter { !evictIds.contains($0.id) }
        }
        // Both @Published projections come from the same capped/sorted array. Log keeps the
        // evidence row; active surfaces receive the current mute-filtered subset.
        logDetections = logRows
        let muted = activeIgnoredMacSet
        publishedActiveIgnoredMacs = muted
        detections = logRows.filter {
            activeProjectionIncludes($0, watched: watchedMacSet, activeIgnored: muted)
        }
        writeWidgetSummary()   // mirror today's count + last detection to the home widget (reload throttled)
        #if targetEnvironment(macCatalyst)
        macUpdateDockBadge()
        #endif
        // liveCounts has one reader, liveState(), and only Live Mode reads it. Every path that
        // turns Live Mode on recomputes first (beginDriveModeIfReady and the adopt arms), and the
        // 5 s liveNearbyTimer keeps it current while it runs, so a second store walk per publish
        // with Live Mode off bought nothing.
        if driveModeOn, recomputeLiveCounts(now: lastPublish) { liveActivity.update(liveState()) }
    }

    /// Coalesced republish for the hot path. Publishes at most once per
    /// `publishInterval`; rapid-fire notifies in between collapse into one trailing
    /// update, so a Desert-mode firehose updates the feed a few times a second instead
    /// of thrashing SwiftUI on every record. Backgrounded, the ceiling drops to
    /// `backgroundPublishInterval` (see there for why).
    private func schedulePublish() {
        guard publishTimer == nil else { return }   // a trailing publish is already queued
        let interval = UIApplication.shared.applicationState == .background
            ? backgroundPublishInterval : publishInterval
        let elapsed = Date().timeIntervalSince(lastPublish)
        if elapsed >= interval {
            publishDetections()
        } else {
            publishTimer = Timer.scheduledTimer(withTimeInterval: interval - elapsed,
                                                repeats: false) { [weak self] _ in
                self?.publishTimer = nil
                self?.publishDetections()
            }
        }
    }

    /// The live row for an id, or nil once it's been evicted. Detection is a value type with
    /// let fields, so a captured copy can never update: screens that hold one (the detail
    /// dossier) must re-read through this. Dictionary-backed on purpose, a first-where scan
    /// over `detections` would be an O(store) String compare on the main thread per read.
    func detection(for id: String) -> Detection? { store[id] }

    /// Recent RSSI samples, oldest-first - feeds the detail sparkline.
    func rssiTrend(for id: String) -> [Int] { rssiHistory[id] ?? [] }

    /// Pair a usable observer coordinate with its raw RSSI peak. Kept separate from row filing:
    /// replay records can arrive out of timestamp order, but the strongest located sample still
    /// owns the best map estimate. Callers deliberately never pass a missing/invalid coordinate,
    /// so an unlocated loud sample cannot poison the baseline. This is the RANKED half of the pin
    /// rule; `considerStaleObserverPin` is the unranked half, for a replayed coordinate whose own
    /// fix was already stale when it was recorded.
    /// TWIN: Android `considerLocatedSample` in AcabBleManager.kt.
    private func considerObserverPin(for id: String, coordinate: CLLocationCoordinate2D,
                                     rssi: Int) {
        guard CLLocationCoordinate2DIsValid(coordinate),
              strongestLocatedSampleShouldReplace(bestRSSI: bestRssi[id],
                                                   candidateRSSI: rssi) else { return }
        capturedLoc[id] = coordinate
        bestRssi[id] = rssi
        // A pin does NOT retire a kept legacy pair. The pin wins the export wherever both exist
        // and the pair is never drawn, so keeping it beside one hides nothing, while dropping it
        // would destroy what a shipped build recorded. It leaves only with the row (evictKey and
        // the wholesale clears); `legacyObserverPairToKeep` says why.
    }

    /// A replayed coordinate whose own fix was already stale when the board stored it. It fills an
    /// EMPTY pin - that is real evidence, and often the only position an unattended capture has -
    /// but it never competes on RSSI, because RSSI says how close the DEVICE was while this
    /// coordinate says where the PHONE stood hours earlier. Parking it at `staleFixPinRSSI`
    /// settles both orderings of the same drive: a pin already won by a live sighting is not
    /// overwritten, and a live sighting arriving after the drain takes the pin back however weakly
    /// it was heard. Without the split, a sighting buffered while the phone sat at home carried
    /// the HOME coordinate into the map pin, the detail LOCATION panel and the exported
    /// approx_lat/lon, with nothing left on the row to qualify it.
    /// TWIN: Android `considerStaleLocatedSample` in AcabBleManager.kt, same empty-pin guard, same
    /// floor. The decision itself is the pure `staleObserverPinFill`, so the guard and the floor
    /// are pinned by MuteAndNearbyPolicyTests without a manager; its validity guard mirrors
    /// `considerObserverPin` above (Android's `validCoord`), so a future caller passing a raw
    /// wire pair cannot seed an unmappable pin.
    private func considerStaleObserverPin(for id: String, coordinate: CLLocationCoordinate2D) {
        guard let fill = staleObserverPinFill(existingCoordinate: capturedLoc[id],
                                              candidate: coordinate) else { return }
        capturedLoc[id] = fill.coordinate
        bestRssi[id] = fill.rssi
        // No retirement here either: a kept legacy pair outlives every pin, see considerObserverPin.
    }

    /// True when `stamp` sits in ingestHistory's pseudo-time band rather than being a real clock
    /// reading. Superseded by timeBasis(for:stamp:), which knows the actual basis, and kept only
    /// as its fallback for rows checkpointed by a build that predates the basis model: those have
    /// nothing on disk except the band itself. Mirrors Android's isApproxTime.
    func isApproxTime(_ stamp: Date?) -> Bool {
        guard let stamp else { return false }
        return stamp <= histPseudoBase
    }

    /// When we first heard this detection, or nil if never.
    func firstSeenDate(for id: String) -> Date? { firstSeenAt[id] }

    /// When we last heard this detection, or nil if never.
    func lastSeenDate(for id: String) -> Date? { lastSeen[id] }

    /// Has this detection gone quiet? True if we've never heard it, or the last sighting is older
    /// than `seconds` ago (default activeNearbyInterval, the window Status and Live Mode use).
    /// Staleness moves with the clock, not with any @Published state, so a view that must
    /// re-evaluate it on a timer passes its own tick as `asOf` to make that dependency explicit.
    func isStale(for id: String, olderThan seconds: TimeInterval = activeNearbyInterval,
                 asOf now: Date = Date()) -> Bool {
        lastSeenIsStale(lastSeen[id], now: now, window: seconds)
    }

    /// Where the phone was for this row's strongest located RSSI sample. Drones send their own
    /// subject position, but use this as an observer fallback when no aircraft coordinate exists.
    /// Nil if no sighting carried a usable observer location. Never a kept legacy pair
    /// (`legacyObserverPair`): that one is export-only, so the map and the dossier, which read
    /// this, never draw it.
    func capturedLocation(for id: String) -> CLLocationCoordinate2D? { capturedLoc[id] }

    // MARK: - Export

    /// Everything one CSV row reads, resolved on the MAIN thread: the timing/location
    /// dictionaries (and the isApproxTime verdict they feed) are main-confined, so the
    /// background CSV build must never touch them. Mirrors the StoredRow snapshot pattern.
    /// Internal (not private) so the export tests can build fixtures directly against the pure
    /// builders below, which is what makes the iOS/Android byte-parity assertions possible.
    struct CSVRowInput {
        let d: Detection
        let firstSeen: Date?
        let loc: CLLocationCoordinate2D?
        let basis: TimeBasis

        /// Standard log exports may fall back to a non-drone wire coordinate: for those rows the
        /// protocol defines `d.coordinate` as detector GPS. A bounded contribution must not. Its
        /// timestamp names one exact in-window sighting, so an older/session-wide coordinate would
        /// falsely claim to describe that sighting when no matching capture-local phone fix exists.
        /// The same flag gates `legacyObserverPair`, which is session-old for the same reason, so
        /// a contribution row gets neither fallback.
        let allowDetectionCoordinateFallback: Bool

        /// A shipped iOS build's peakless observer pair, from the manager's `legacyObserverPair`
        /// table (`legacyObserverPairToKeep` says why it is kept, pin or no pin). Only the standard
        /// export snapshot passes one, and `approxCoordinate` reads it only where `loc` is nil.
        let legacyObserverPair: CLLocationCoordinate2D?

        /// When the row was last heard, frozen with the rest of the row so a paused Log keeps its
        /// Active cut and time sections as they were at the pause. Not a CSV or GPX column:
        /// buildCSV and buildGPX never read it. Only `detectionExportSnapshot` passes one; the
        /// contribution producer leaves it nil.
        /// TWIN: Android DetectionExportRowSnapshot.lastSeenMs.
        let lastSeen: Date?

        /// How `lastSeen` came to be (`timeBasis(for:stamp:)` on that stamp). `basis` is the
        /// FIRST-seen stamp's basis, and a row first filed from a bracketed replay and then heard
        /// live has a trustworthy last-seen stamp under an untrustworthy first-seen one, so the
        /// paused Log's "earlier today" section needs this one. Android has no twin field: its Log
        /// reads the row's own offline flag instead (see DetectionExportRowSnapshot.lastSeenMs).
        let lastSeenBasis: TimeBasis

        init(d: Detection, firstSeen: Date?, loc: CLLocationCoordinate2D?, basis: TimeBasis,
             allowDetectionCoordinateFallback: Bool = true,
             legacyObserverPair: CLLocationCoordinate2D? = nil,
             lastSeen: Date? = nil, lastSeenBasis: TimeBasis = .unknown) {
            self.d = d
            self.firstSeen = firstSeen
            self.loc = loc
            self.basis = basis
            self.allowDetectionCoordinateFallback = allowDetectionCoordinateFallback
            self.legacyObserverPair = legacyObserverPair
            self.lastSeen = lastSeen
            self.lastSeenBasis = lastSeenBasis
        }

        /// approx_lat/lon in buildCSV and the "Heard:" waypoint in buildGPX: one owner, so the two
        /// writers cannot disagree. In order: the row's real observer pin (`loc`); then, only where
        /// fallbacks are allowed, the kept legacy pair, which is what the shipped build exported
        /// for this row; then the wire coordinate, never a drone's, because that is the aircraft.
        /// A contribution row (fallbacks off) exports only its own capture-local fix.
        /// TWIN: Android mapCoordForExport, the same pin-then-wire order with no legacy step.
        var approxCoordinate: CLLocationCoordinate2D? {
            if let loc { return loc }
            guard allowDetectionCoordinateFallback else { return nil }
            if let legacyObserverPair { return legacyObserverPair }
            return d.type != .drone ? d.coordinate : nil
        }
    }

    /// One immutable Log export view. `detections` is a coalesced SwiftUI projection and cannot
    /// define an evidence export: ingest can update `store` and its timing/location side tables
    /// before the next published frame. Capture every row and its NEW verdict together on the
    /// callback thread, then filter and render only this value.
    struct DetectionExportSnapshot {
        let rows: [CSVRowInput]
        let unseenIDs: Set<String>
        private let rowByID: [String: CSVRowInput]

        init(rows: [CSVRowInput], unseenIDs: Set<String>) {
            self.rows = rows
            self.unseenIDs = unseenIDs
            self.rowByID = Dictionary(uniqueKeysWithValues: rows.map { ($0.d.id, $0) })
        }

        var detections: [Detection] { rows.map(\.d) }
        var ids: Set<String> { Set(rows.map { $0.d.id }) }

        func basis(for id: String) -> TimeBasis? {
            rowByID[id]?.basis
        }

        /// The frozen last-seen stamp, for the paused Log. TWIN: Android
        /// DetectionExportSnapshot.lastSeenMsById.
        func lastSeen(for id: String) -> Date? {
            rowByID[id]?.lastSeen
        }

        /// The basis of the frozen last-seen stamp (not `basis(for:)`, which is the first-seen
        /// one), for the paused Log's "earlier today" rule.
        func lastSeenBasis(for id: String) -> TimeBasis? {
            rowByID[id]?.lastSeenBasis
        }
    }

    /// Snapshot the authoritative Log plus every side-table field used by CSV/GPX. All BLE
    /// callbacks and UI actions arrive on the main queue, so this is one non-interleavable pass.
    func detectionExportSnapshot() -> DetectionExportSnapshot {
        let ordered = store.values
            .map { (d: $0, t: (lastSeen[$0.id] ?? .distantPast).timeIntervalSinceReferenceDate) }
            .sorted { $0.t > $1.t }
            .map(\.d)
        // The legacy table is empty unless a shipped iOS checkpoint left peakless pairs on rows
        // still in this log, so the check keeps this pass to the lookups it already did.
        let keepsLegacy = !legacyObserverPair.isEmpty
        let rows = ordered.map { d in
            CSVRowInput(d: d, firstSeen: firstSeenAt[d.id], loc: capturedLoc[d.id],
                        basis: timeBasis(for: d.id),
                        legacyObserverPair: keepsLegacy ? legacyObserverPair[d.id] : nil,
                        lastSeen: lastSeen[d.id],
                        lastSeenBasis: timeBasis(for: d.id, stamp: lastSeen[d.id]))
        }
        return DetectionExportSnapshot(rows: rows,
                                       unseenIDs: Set(ordered.lazy.filter { self.isUnseen($0) }.map(\.id)))
    }

    /// CSV of the current log: when, what, and where for each detection. "Where" is
    /// your phone's position at first sighting (the board has no GPS), or blank if we
    /// had no location then. Pure function of the snapshot, safe to run off-main.
    static func buildCSV(_ snapshot: [CSVRowInput]) -> String {
        let fmt = ISO8601DateFormatter()
        // Milliseconds always printed (exactly 3 fractional digits, .000 when zero): the default
        // options never emit fractional seconds while Android's live rows carry real millis, so
        // the same log exported from the two phones differed byte-wise in the one file that gets
        // compared as evidence. Both platforms now write fixed 3-digit millis.
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        // time_basis and time_precision_s sit immediately after detected_at because they qualify
        // it: a reader who takes detected_at without them is reading a derived time as a clock
        // reading, which is the misuse this export exists to prevent. Header must stay
        // byte-identical to Android's.
        // `maker` is appended at the END so an existing parser keyed on column order still reads
        // every field it knew about. Byte-identical to Android's, which is why it moves in the same
        // commit or not at all: the UI now names a manufacturer, and the evidence file has to be
        // able to say the same thing. wifi_channel and wifi_band_ghz follow it on the same rule;
        // blank on BLE and replayed rows, and not a location, so no redaction set names them.
        // bodycam_signature comes last: which body-cam rule fired (BodyCamSignature, a closed set
        // of firmware strings), so an export says "BWC DEVICE" vs "Axon Bluetooth ID" instead of
        // leaving it to be inferred from matched_on and confidence. Blank for every other row and
        // for a replayed row (the buffer keeps no detail). Never the raw detail: a drone's detail
        // carries the broadcast Operator ID ("op ..."), and this file is what a contribution shares.
        // The header is ContributionCsv.detectionColumns, shared with the contribution redactor so
        // a rename can never leave a location column unblanked - the redactor now fails closed on
        // a policy column the header does not carry, and a hand-copied literal here was the drift
        // that would have tripped it. Android twin: detectionsCsv builds its header the same way,
        // out of DETECTION_CSV_COLUMNS.
        var rows = [ContributionCsv.detectionColumns.map(ContributionCsv.field).joined(separator: ",")]
        func f6(_ v: Double?) -> String { v.map { String(format: "%.6f", $0) } ?? "" }
        func iStr(_ v: Int?) -> String { v.map { "\($0)" } ?? "" }
        for r in snapshot {
            let d = r.d
            // detected_at holds an instant for a time we can state as one, and an ISO 8601
            // interval ("start/end") for a bracketed row, whose only honest answer is a range.
            // One-sided brackets write the open forms "start/" and "/end": ISO doesn't define
            // them, but a half-open range is what we actually know, and inventing the missing
            // endpoint would be worse. An unknown row leaves the column empty rather than
            // exporting the near-epoch pseudo stamp as a real 1969 date, in the one file that
            // gets handed over as evidence.
            // The basis is resolved per STAMP, not per row: a device replayed from the buffer and
            // THEN heard live keeps its buffered firstSeenAt while its store row becomes a live
            // one, so d.approx alone gets this wrong. Mirrors Android detectionsCsv.
            let when: String
            switch r.basis {
            case .exact, .reconstructed:
                when = r.firstSeen.map { fmt.string(from: $0) } ?? ""
            case .bracketed(let after, let before):
                // Open end is "..", the ISO 8601-2 unknown-endpoint designator, NOT an empty
                // string. Explicit beats blank in a file handed over as evidence: a bare trailing
                // slash reads like truncation or a broken export, while ".." says the bound is
                // deliberately unknown. Byte-identical to Android's detectionsCsv.
                when = "\(after.map { fmt.string(from: $0) } ?? "..")/\(before.map { fmt.string(from: $0) } ?? "..")"
            case .unknown:
                when = ""
            }
            // approx_lat/lon is the PHONE's position, resolved by `CSVRowInput.approxCoordinate`
            // (the pin, then a kept legacy pair, then the wire). Its d.coordinate fallback is
            // drone-gated for the same reason the drone columns below are: on a drone row that
            // field is the AIRCRAFT's Remote ID broadcast, so ungated it exported the aircraft as
            // the observer and made approx_lat identical to drone_lat. Matches Android
            // mapCoordForExport; Android has no legacy pair to export.
            let coord = r.approxCoordinate
            let lat = coord.map { String(format: "%.6f", $0.latitude) } ?? ""
            let lon = coord.map { String(format: "%.6f", $0.longitude) } ?? ""
            // Drone Remote ID telemetry, all blank for a non-drone row. approx_lat/lon above is
            // the PHONE's position when it heard the device; a drone ALSO broadcasts its own
            // position and, crucially, the OPERATOR (pilot) position, the single most valuable
            // field in a drone capture. It must survive into the evidence export, not just the
            // detail view. Coords go through coordinate/pilotCoordinate so a 0,0 reads blank.
            //
            // THE TYPE GATE IS LOAD-BEARING (added 2026-08-05, fixing a real export defect).
            // `lat`/`lon` on the wire is OVERLOADED: the `lat`,`lon` row of ble-protocol.md's
            // detection-frame table defines it as "drones = the aircraft's own broadcast position;
            // everything else = the DETECTOR's GPS". Cited by FIELD, not by line number: the
            // "line 88" pointer this replaces had drifted off the row it named, which is what every
            // line-number citation eventually does to the one warning this whole gate depends on.
            // Without this gate every non-drone row copied the PHONE's own position into
            // drone_lat/drone_lon. Measured on a real 2747-row export: 2746 of 2746 non-drone rows
            // carried a bogus drone position, 555 of them byte-identical to that row's own
            // approx_lat/lon. Anything reading the drone columns (a GPX/KML export, a map layer)
            // would plot thousands of phantom aircraft. This comment already claimed "blank for a
            // non-drone row"; now it is true. Kept byte-identical to Android's detectionsCsv.
            let isDrone = d.type == .drone
            let dc = isDrone ? d.coordinate : nil, pc = isDrone ? d.pilotCoordinate : nil
            // Serialize EVERY cell through the one document-aware encoder. Several fields are
            // numeric or protocol-shaped today, but keeping a hand-picked "safe" subset is a
            // brittle privacy boundary: the moment an external field accepts a record separator,
            // later location columns can shift before redaction sees them.
            // csvUntrustedText on mac too: it is decoded off the wire as a free string, so an
            // impostor board can put "=cmd(...)" in it. A real MAC is untouched. Mirrors Android.
            let fields = [when, r.basis.csvToken, r.basis.csvPrecisionSec,
                          d.type.label, Self.csvUntrustedText(d.mac), "\(d.rssi)",
                          d.source.label, d.method.label, "\(d.confidence)",
                          "\(d.count)", lat, lon, d.companyIdHex ?? "",
                          csvUntrustedText(d.uasID ?? ""), f6(dc?.latitude), f6(dc?.longitude),
                          iStr(d.altitude), iStr(d.speedH), iStr(d.heading), iStr(d.heightAGL),
                          f6(pc?.latitude), f6(pc?.longitude), iStr(d.pilotAlt),
                          d.ridStatusLabel ?? "", csvUntrustedText(d.maker ?? ""),
                          iStr(d.wifiChannel), Detection.wifiBandGHz(channel: d.wifiChannel) ?? "",
                          d.bodyCamSignature?.rawValue ?? ""]
            rows.append(fields.map(csvSafe).joined(separator: ","))
        }
        return rows.joined(separator: "\n")
    }

    /// XML text escape. Ampersand FIRST or it double-escapes the entities added after it.
    private static func xmlSafe(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
         .replacingOccurrences(of: "<", with: "&lt;")
         .replacingOccurrences(of: ">", with: "&gt;")
         .replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// GPX 1.1 for import into a mapping app (Gaia GPS, Caltopo, OsmAnd).
    ///
    /// THE ONE THING A READER MUST NOT MISUNDERSTAND: for everything except a drone, the pin is
    /// where the PHONE was standing, NOT where the device is. A passive radio cannot tell you
    /// where a transmitter is - only that it was audible from here, which at BLE range could be
    /// most of a block in any direction. GPX has no way to express that uncertainty, so every
    /// such waypoint is NAMED "Heard:" and its description says so in words. Do not "clean that
    /// up": the whole file is misread the moment it looks like a map of camera positions.
    ///
    /// A drone is the exception and gets up to three waypoints, because Remote ID broadcasts real
    /// positions: where it was heard from, where the AIRCRAFT said it was, and where the OPERATOR
    /// said they were. Those last two are the only true device positions this product can export.
    ///
    /// TEST COVERAGE, stated honestly: BeaconsTests/ExportTests.swift covers THIS side (the drone
    /// gate, waypoint counts, escaping, the bracketed-row time omission). Android's
    /// AcabBleManagerExportTest.kt exists but covers only the CSV drone gate and wire clamps,
    /// zero GPX; renderDetectionsGpx already takes a snapshot, but it still lives on the
    /// Context-requiring manager class, so it cannot run under plain JUnit yet. The JSON fixtures
    /// in ExportTests are deliberately written to be reusable verbatim when that happens, so this
    /// is a gap, not a divergence. Do not claim GPX parity is enforced until a Kotlin test runs
    /// renderDetectionsGpx on these shared fixtures.
    static func buildGPX(_ snapshot: [CSVRowInput]) -> String {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var out = """
        <?xml version="1.0" encoding="UTF-8"?>
        <gpx version="1.1" creator="beacons" xmlns="http://www.topografix.com/GPX/1/1">
        """
        func f6(_ v: Double) -> String { String(format: "%.6f", v) }

        // One waypoint. `time` is omitted rather than faked when the row has no single instant:
        // a bracketed row's honest answer is a RANGE, and GPX <time> can only hold a point, so
        // writing either end of the bracket would state a precision the data does not have. The
        // basis always rides in <desc> instead.
        func wpt(lat: Double, lon: Double, name: String, desc: String, time: String?) {
            out += "\n  <wpt lat=\"\(f6(lat))\" lon=\"\(f6(lon))\">"
            if let t = time, !t.isEmpty { out += "\n    <time>\(xmlSafe(t))</time>" }
            out += "\n    <name>\(xmlSafe(name))</name>"
            out += "\n    <desc>\(xmlSafe(desc))</desc>"
            out += "\n  </wpt>"
        }

        for r in snapshot {
            let d = r.d
            // A single instant, or nil when the row is bracketed/unknown (see wpt above).
            var stamp: String? = nil
            var basisNote = ""
            switch r.basis {
            case .exact:
                stamp = r.firstSeen.map { fmt.string(from: $0) }
                basisNote = "exact"
            case .reconstructed(let precision):
                // Same source as buildCSV: the instant lives on the ROW; the basis only carries
                // how wide that instant could be.
                stamp = r.firstSeen.map { fmt.string(from: $0) }
                basisNote = "reconstructed, +/-\(precision)s"
            case .bracketed(let after, let before):
                basisNote = "bracketed \(after.map { fmt.string(from: $0) } ?? "..")/"
                          + "\(before.map { fmt.string(from: $0) } ?? "..")"
            case .unknown:
                basisNote = "time unknown"
            }
            let label = d.maker.map { "\(d.type.label) (\($0))" } ?? d.type.label
            var facts = ["\(d.mac)", "\(d.rssi) dBm", "conf \(d.confidence)",
                         "matched on \(d.method.label)", "\(d.count)x", "time: \(basisNote)"]
            if let det = d.detail, !det.isEmpty { facts.append(det) }

            // Where we heard it FROM: `CSVRowInput.approxCoordinate`, the coordinate buildCSV writes
            // as approx_lat/lon. Its `d.coordinate` fallback is DRONE-GATED because for a drone
            // that field is the aircraft's Remote ID position, not the phone - the same wire
            // overload that produced the CSV bug. Without the gate a drone's own position would be
            // labelled "Position is where the PHONE was", the exact inversion of the honesty rule
            // this writer exists to enforce. Its real position gets its own waypoint below.
            // Matches Android renderDetectionsGpx; Android has no legacy pair to export.
            if let c = r.approxCoordinate {
                // "the MAC" would read as the hardware address listed in the facts beside it.
                #if targetEnvironment(macCatalyst)
                let heardFrom = "Position is where the Mac was, not the device. "
                #else
                let heardFrom = "Position is where the PHONE was, not the device. "
                #endif
                wpt(lat: c.latitude, lon: c.longitude,
                    name: "Heard: \(label)",
                    desc: heardFrom
                        + "Audible from here only. " + facts.joined(separator: " | "),
                    time: stamp)
            }
            // Real broadcast positions. Drone-only, matching the CSV's type gate.
            if d.type == .drone {
                if let dc = d.coordinate {
                    wpt(lat: dc.latitude, lon: dc.longitude,
                        name: "Drone (broadcast position): \(label)",
                        desc: "Aircraft position from its own Remote ID broadcast. "
                            + facts.joined(separator: " | "),
                        time: stamp)
                }
                if let pc = d.pilotCoordinate {
                    wpt(lat: pc.latitude, lon: pc.longitude,
                        name: "Drone OPERATOR: \(label)",
                        desc: "Operator position from the aircraft's Remote ID broadcast. "
                            + facts.joined(separator: " | "),
                        time: stamp)
                }
            }
        }
        out += "\n</gpx>"
        return out
    }

    /// Build the log CSV and write it to a temp file for the share sheet, then hand the
    /// URL (nil on failure) to `completion` on the main thread. Snapshot on main,
    /// format + write off-main: string-formatting up to 5000 rows synchronously in the
    /// button action froze the UI for hundreds of ms right at the export tap, the same
    /// stall persistDetections() already had fixed for the checkpoint path.
    /// Export formats. CSV is the evidence file; GPX is for a mapping app (see buildGPX for the
    /// "the pin is the phone, not the device" caveat that rides in every waypoint name).
    enum ExportFormat {
        case csv, gpx
        var ext: String { self == .csv ? "csv" : "gpx" }
    }

    enum DetectionExportResult {
        case success(URL)
        case emptyGPX
        case failure(String)
    }

    // MARK: - Bounded contribution capture window

    private static func ms(_ d: Date?) -> Int64? { d.map { Int64($0.timeIntervalSince1970 * 1000) } }

    /// Arm a bounded contribution's live-sighting ledger. The session store remains authoritative
    /// for the normal Log, but cannot define this artifact because it also contains replayed rows
    /// and devices last heard before Start.
    func beginContributionCapture(startMs: Int64) {
        contributionCaptureStartMs = startMs
        contributionLiveSamples.removeAll(keepingCapacity: true)
    }

    /// Abandon any capture-only location state. Review owns a fully rendered CSV, so nothing in
    /// this table is needed after Stop.
    func cancelContributionCapture() {
        contributionCaptureStartMs = nil
        contributionLiveSamples.removeAll(keepingCapacity: true)
    }

    /// Record the phone position paired with this exact live sighting. A nil coordinate is still
    /// a real sample and intentionally replaces an earlier fix: exporting the older position next
    /// to the newer timestamp would claim they described the same observation.
    private func recordContributionObservation(_ d: Detection, observedAt: Date,
                                               observerLocation: CLLocationCoordinate2D?) {
        guard let startMs = contributionCaptureStartMs else { return }
        let observedAtMs = Self.ms(observedAt)!
        guard observedAtMs >= startMs else { return }
        contributionLiveSamples[d.id] = ContributionLiveSample(
            detection: d, observedAtMs: observedAtMs, coordinate: observerLocation)
    }

    /// Device ID -> latest in-window LIVE sighting. This bypasses the coalesced `@Published`
    /// projection without admitting offline replay records from the broader session store.
    func windowObservationTimes(startMs: Int64, stopMs: Int64) -> [String: Int64] {
        guard contributionCaptureStartMs == startMs else { return [:] }
        return Dictionary(uniqueKeysWithValues: contributionLiveSamples.compactMap { id, sample in
            guard sample.observedAtMs >= startMs, sample.observedAtMs <= stopMs else { return nil }
            return (id, sample.observedAtMs)
        })
    }

    /// Live count while capturing. Review uses the frozen timestamp map captured at Stop.
    ///
    /// Counted straight off the ledger rather than through windowObservationTimes: ContributeView
    /// reads this twice inside one Text while capturing, and its body re-evaluates on every
    /// BLEManager publish (~3 Hz) as well as its own 1 Hz ticker, so building the map just to read
    /// .count threw away a dictionary sized to every device heard since Start, several times a
    /// second, on main. Same membership rule as the map, so the two can never disagree.
    func windowObservationCount(startMs: Int64, stopMs: Int64) -> Int {
        guard contributionCaptureStartMs == startMs else { return 0 }
        return contributionLiveSamples.values.lazy
            .filter { $0.observedAtMs >= startMs && $0.observedAtMs <= stopMs }
            .count
    }

    /// The one atomic Stop result. CoreBluetooth and the Stop action both run on the main thread,
    /// so no ingest can interleave between membership, row fields, timestamps, and the capture-
    /// local observer coordinate. Rows are sorted for deterministic CSV output.
    struct ContributionCaptureSnapshot {
        let capturedAtByID: [String: Int64]
        let rows: [CSVRowInput]
    }

    func finishContributionCapture(startMs: Int64, stopMs: Int64) -> ContributionCaptureSnapshot {
        let times = windowObservationTimes(startMs: startMs, stopMs: stopMs)
        let rows = contributionLiveSamples.compactMap { id, sample -> CSVRowInput? in
            guard let capturedAt = times[id], sample.observedAtMs == capturedAt else { return nil }
            return CSVRowInput(d: sample.detection,
                               firstSeen: Date(timeIntervalSince1970: Double(capturedAt) / 1000),
                               loc: sample.coordinate, basis: .exact,
                               allowDetectionCoordinateFallback: false)
        }.sorted {
            let l = times[$0.d.id] ?? 0, r = times[$1.d.id] ?? 0
            return l == r ? $0.d.id < $1.d.id : l > r
        }
        cancelContributionCapture()
        return ContributionCaptureSnapshot(capturedAtByID: times, rows: rows)
    }

    /// The pure formatting leg (buildCSV + redact): no manager state, safe on any thread.
    /// Three separate location flags - observer (the phone), drone AIRCRAFT coords, and drone
    /// OPERATOR coords - because the operator position locates a person (see ContributionCsv).
    static func renderContributionCSV(_ snapshot: [CSVRowInput],
                                      includeObserverLocation: Bool, includeDroneLocation: Bool,
                                      includeOperatorLocation: Bool) -> String {
        let csv = buildCSV(snapshot)
        return ContributionCsv.redact(csv, blankColumns: ContributionCsv.blankColumns(
            includeObserverLocation: includeObserverLocation,
            includeDroneLocation: includeDroneLocation,
            includeOperatorLocation: includeOperatorLocation))
    }

    #if DEBUG
    /// Regression hook: seed the authoritative store without publishing its UI projection and,
    /// when armed, model the matching live ledger write. This pins both the coalescing regression
    /// and the capture-local observer-position contract without exposing production mutators.
    func testSeedContributionDetection(_ d: Detection, firstSeen: Date, lastSeen: Date,
                                       observerLocation: CLLocationCoordinate2D? = nil) {
        store[d.id] = d
        firstSeenAt[d.id] = firstSeen
        self.lastSeen[d.id] = lastSeen
        if contributionCaptureStartMs != nil, !d.isHistory {
            recordContributionObservation(d, observedAt: lastSeen,
                                           observerLocation: observerLocation)
        }
    }
    #endif

    func writeDetections(_ format: ExportFormat, snapshot: DetectionExportSnapshot,
                         filenameQualifier: String? = nil,
                         completion: @escaping (DetectionExportResult) -> Void) {
        // Not persistQueue: that serial queue can be mid-checkpoint during a big replay, and
        // a user-initiated export shouldn't wait its turn behind a multi-MB store encode.
        DispatchQueue.global(qos: .userInitiated).async {
            let body = format == .csv ? BLEManager.buildCSV(snapshot.rows) : BLEManager.buildGPX(snapshot.rows)
            // A GPX with no waypoints is a valid 125-byte document that maps nothing, and handing
            // that to a share sheet looks like the export silently failed. It happens whenever the
            // selected rows have no GPS fix: a detection heard with location off, or before the
            // first fix, still exports fine as CSV (blank approx columns) but has nothing to plot.
            // Report it as a failure so the UI can say WHY, rather than shipping an empty map.
            if format == .gpx && !body.contains("<wpt ") {
                DispatchQueue.main.async { completion(.emptyGPX) }
                return
            }
            let slug = filenameQualifier.map {
                "-" + $0.lowercased().replacingOccurrences(of: " ", with: "-")
            } ?? ""
            // A share extension may read the URL long after this callback returns. A fixed temp
            // filename lets a second export overwrite the bytes behind the first open share sheet
            // or mail draft. Give every export an immutable UUID parent while preserving the
            // human-readable leaf name recipients see. Successful dirs are NOT deleted here or on
            // sheet dismissal (that can race an activity that retained the file provider URL);
            // the real Clear log and the 1-hour launch sweep delete them (ExportTempCache, which
            // matches this leaf name, so keep the two in step).
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            let url = dir.appendingPathComponent("\(ExportTempCache.logExportPrefix)\(slug).\(format.ext)")
            // write as Data with completeFileProtection: the GPS+MAC file must stay unreadable while
            // the phone is locked. String.write(to:atomically:encoding:) applies NO data protection,
            // so it was readable on a seized locked phone. The strict class is fine here (unlike the
            // checkpoint's UnlessOpen): exporting only happens with the phone unlocked in hand.
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try Data(body.utf8).write(to: url, options: [.atomic, .completeFileProtection])
                DispatchQueue.main.async { completion(.success(url)) }
            } catch {
                try? FileManager.default.removeItem(at: dir)
                DispatchQueue.main.async { completion(.failure(error.localizedDescription)) }
            }
        }
    }

    /// Use the same document-aware field serializer the redactor tests. Delegating here is
    /// load-bearing: a lone carriage return is a CSV record separator too, so the old local
    /// comma/quote/LF-only rule could emit an unquoted UAS ID that shifted later location columns
    /// into a new physical record before redaction saw them.
    private static func csvSafe(_ s: String) -> String { ContributionCsv.field(s) }

    /// Spreadsheet applications may interpret an externally supplied text cell as a formula even
    /// when RFC 4180 quoting is correct. Preserve the broadcast text, but make it literal by adding
    /// one apostrophe when the first non-space/tab character is a formula sigil. This is export-only:
    /// structural CSV parsing and numeric evidence cells must remain unchanged.
    static func csvUntrustedText(_ s: String) -> String {
        let first = s.drop(while: { $0 == " " || $0 == "\t" }).first
        guard let first, "=+-@".contains(first) else { return s }
        return "'" + s
    }

    /// Update the synthetic board's status in memory. Sample controls are a durable preview for
    /// the lifetime of the tour, but they never write a real preference or peripheral.
    @discardableResult
    private func setDemoStatusValue(_ value: Any, for key: String) -> Bool {
        guard demoMode else { return false }
        demoStatusPayload[key] = value
        status = decodeJSON(DeviceStatus.self, demoStatusPayload)
        return true
    }

    /// Toggle the board's ALPR (Flock) detector (on by default).
    func setFlockEnabled(_ on: Bool) {
        writeConfig(["flock": on])
    }

    /// Toggle the board's drone (remote ID) detector (on by default).
    func setDroneEnabled(_ on: Bool) {
        writeConfig(["drone": on])
    }

    /// Toggle the drone vendor-OUI FALLBACK (off by default). Sub-option of the drone
    /// detector: on, a DJI/Parrot OUI with no Remote ID is also flagged; off (the default),
    /// only the Remote ID path fires. Off by default because a stationary Parrot gadget can't
    /// be distinguished from a flying drone by OUI alone, so it's a false-positive source.
    func setDroneOuiEnabled(_ on: Bool) {
        writeConfig(["droneoui": on])
    }

    /// Toggle the board's network-camera detector (off by default). Mirrors the drone-OUI
    /// opt-in: when on, the board enables the 802.11 DATA-frame source-MAC path and flags a
    /// branded IP-camera OUI (Hikvision/Dahua/etc.) streaming on the host WiFi. Off by default
    /// because that data-frame path adds CPU + 2.4GHz coexistence load, so it stays disabled
    /// until the user opts in. It matches known IP-camera BRANDS only and cannot find every camera.
    func setNetcamEnabled(_ on: Bool) {
        writeConfig(["netcam": on])
    }

    /// Toggle the board's body-cam CATEGORY: the Axon BWCDEVICE payload tag, the Axon OUI, the
    /// Utility BodyWorn signatures, and the broad Motorola Solutions OUI proxy. Off silences all
    /// of them. It no longer clobbers the Motorola sub-setting below, so turning the category
    /// back on restores whatever the user last chose there.
    func setBodyCamEnabled(_ on: Bool) {
        writeConfig(["bodycam": on])
    }

    /// Toggle the broad Motorola Solutions OUI match, a sub-option of the body-cam detector.
    /// Off quiets just that vendor proxy (confidence 45, deliberately below the weak-match
    /// threshold, because the same corporate blocks cover two-way radios and docks); the
    /// field-validated Axon BWCDEVICE tag and the Utility BodyWorn signatures keep running.
    /// Classification needs BOTH switches, so this changes nothing while the category is off.
    func setMotorolaEnabled(_ on: Bool) {
        writeConfig(["motorola": on])
    }

    /// Toggle the board's BLE item-tracker detector (off by default).
    func setTrackerEnabled(_ on: Bool) {
        writeConfig(["tracker": on])
    }

    /// Toggle the board's recording / smart-glasses detector (on by default, like body cams).
    func setGlassesEnabled(_ on: Bool) {
        writeConfig(["glasses": on])
    }

    /// Toggle Desert mode: the board reports EVERY device in range (not just signatures).
    /// Enabling it drops alerts to Silent; with everything reporting in, the buzzer and
    /// haptics would otherwise never stop. The user can switch sound back on afterward.
    func setDesertMode(_ on: Bool) {
        if demoMode {
            _ = setDemoStatusValue(on, for: "desert")
            if on {
                if alertMode != .silent { demoAlertModeBeforeDesert = alertMode }
                alertMode = .silent
                _ = setDemoStatusValue(false, for: "buzzer")
            } else if let prior = demoAlertModeBeforeDesert {
                if alertMode == .silent { alertMode = prior }
                _ = setDemoStatusValue(alertMode == .buzzer, for: "buzzer")
                demoAlertModeBeforeDesert = nil
            }
            return
        }
        if on {
            // Capture the mode we are about to mute, and close any offer left over from the last
            // run: the user picked a new mute over a mode they were being offered back, so one tap
            // must not undo the mute they just asked for. desertAlertModeTransition owns both
            // decisions, including "already Silent means nothing to give back". Mirrors Android.
            let mutes = applyDesertAlertModeEvent(.userEnabledDesert).effect == .muteToSilent
            // Desert and its mute in ONE write (see desertEnableConfig). setAlertMode below sends
            // the mute again, which is idempotent.
            writeConfig(desertEnableConfig(mutes: mutes))
            if mutes { setAlertMode(.silent, origin: .app) }
            desertSeenOn = false   // wait for the board to confirm before arming the reconciler
        } else {
            // THE USER ended Desert, right here, so the mode is restored rather than offered: the
            // tap that turned Desert off is the consent, and the mode coming back is the one this
            // app took away on the way in. reconcileDesert is the other ending and cannot say that,
            // which is why it offers instead. origin .app, because nobody picked this mode now -
            // they picked it before Desert started. Mirrors Android.
            let outcome = applyDesertAlertModeEvent(.userEndedDesert)
            let restoreTo = outcome.effect == .restore ? outcome.restoreTo : nil
            // Desert-off and its restore in ONE write (see desertDisableConfig). setAlertMode below
            // sends the buzzer state again, which is idempotent.
            writeConfig(desertDisableConfig(restoreTo: restoreTo))
            if let prior = restoreTo { setAlertMode(prior, origin: .app) }
        }
    }

    /// Toggle the board's offline detection buffer (off by default in firmware). When
    /// on, the board stores detections while we're disconnected and replays them on
    /// the next {sync}.
    func setBufferingEnabled(_ on: Bool) {
        bufferingOn = on
        writeConfig(["buffer": on])
    }

    /// Onboard LED master. off = "lights out" (fully dark: no idle heartbeat, detection flashes,
    /// or boot sweep), for covert/stationary deploys. The board persists it across reboots.
    func setLedEnabled(_ on: Bool) {
        writeConfig(["led": on])
    }

    /// Startup and shutdown sounds (firmware 2.2.3+). They play even while alerts are muted or
    /// Desert runs; off silences them. TWIN: Android AcabBleManager.setPowerSounds.
    func setPowerSounds(_ on: Bool) {
        writeConfig(["psnd": on])
    }

    /// The board can hold a finder focus (Status "focus", 2.2.4+), which is what lets a network
    /// camera's repeat sightings through. TWIN: Android AcabBleManager.finderFocusSupported.
    var finderFocusSupported: Bool { status?.focus != nil }

    /// Point the board's finder focus at `mac`, or clear it with nil. FinderView sends it on open,
    /// again every 10 s (the board drops a focus 30 s after the last write), and clears it on close.
    /// A command, not a setting, so sample mode never sends it. TWIN: Android
    /// AcabBleManager.setFinderFocus.
    func setFinderFocus(_ mac: String?) {
        guard !demoMode else { return }
        writeConfig(["focus": mac?.lowercased() ?? ""])
    }

    /// Erase the board's stored buffer. The board restarts its record sequence from 1 after a
    /// wipe, so reset our replay cursor to 0. A stale-high cursor would skip every post-erase
    /// record on the next reconnect and the fresh buffer would be lost.
    func clearBufferLog() {
        if setDemoStatusValue(0, for: "buf") { return }
        guard let data = try? JSONSerialization.data(withJSONObject: ["clearlog": true]) else { return }
        // Cursor authority changes only after the board ACKs the destructive write. Its callback
        // then re-sends this phone's durable key through the same ACK-gated handshake, so a cleared
        // multi-bond board is never left with a keyless fresh ring.
        _ = enqueueConfigWrite(PendingConfigWrite(data: data, purpose: .clearLog))
    }

    /// Master audio on/off.
    func setBuzzerEnabled(_ on: Bool) {
        writeConfig(["buzzer": on])
    }

    /// Re-assert attempts made since the app and board last agreed on the buzzer. Reset on every
    /// fresh connection (see the connect path) so a stale value can't skip the grace period.
    private var buzzerReassertAttempts = 0
    private static let maxBuzzerReasserts = 3
    /// When the last mute write went out. After the fast burst above, an AUDIBLE board the user
    /// asked to keep quiet keeps getting the write at `buzzerMuteRetryInterval` for as long as the
    /// two disagree. See reconcileBuzzer for why that direction never gives up. Android twin:
    /// lastBuzzerMuteWrite / BUZZER_MUTE_RETRY_MS in AcabBleManager, same 30 s cadence.
    private var lastBuzzerMuteWrite = Date.distantPast
    private static let buzzerMuteRetryInterval: TimeInterval = 30

    /// Reconcile the alert mode against what the board actually reports.
    ///
    /// THE BUG THIS FIXES (reported 2026-07-31): turn Desert mode on, then off, and the app showed
    /// sound ON while the board stayed silent. `alertMode` was optimistic local state: setAlertMode()
    /// assigned it, persisted it and fired writeConfig(["buzzer":]) without checking the result,
    /// while ingestStatus reconciled `bufferingOn` from status but never the buzzer.
    /// Any lost config write left the two diverged with nothing to heal it. Desert is where it shows
    /// because setDesertMode is the only path firing TWO config writes back to back.
    ///
    /// THREE THINGS THE FIRST VERSION OF THIS GOT WRONG, all found in re-review:
    ///  1. Mesh-Detect boards have NO buzzer hardware. `alertsBuzzerEnabled()` is a weak stub
    ///     returning false forever and buzzer writes are discarded, so want(true) != report(false)
    ///     could never converge, and the reconciler wrote .silent into the SHARED preference, which
    ///     then muted the user's real beacon board on its next connect. Hence the isMeshDetect bail.
    ///  2. It collapsed three alert modes onto a Bool and could write back only .buzzer or .silent,
    ///     so a .vibrate user could be silently promoted to .buzzer: an audible board for someone
    ///     who deliberately chose a quiet one, on a counter-surveillance device. Never do that; when
    ///     the board is audible and the user wanted quiet, keep trying to MUTE. Erring quiet is the
    ///     only safe direction here.
    ///  3. The correction was persisted, so one transient link fault could rewrite a stored
    ///     preference. The correction is now in-memory for the session; the stored preference
    ///     comes back on the next launch (and connectTimeBuzzerWrite reads the stored mode, never
    ///     a corrected or mirrored one).
    ///
    /// A LATER FIX (security review 2026-09-29): a phone with NO stored mode used to assert the
    /// in-memory default, .buzzer, and un-mute a board muted from another install or phone. Such a
    /// phone now only mirrors the board (the mirroredAlertMode call below), and since the app
    /// review of 2026-10-12 so does a stored Buzzer this phone did not set on the current link.
    /// Latched view of the board's Desert state, so a `desert:false` frame can be told apart from
    /// "our enable write has not landed yet". Only flips true once the BOARD confirms Desert on.
    private var desertSeenOn = false

    /// Did the board report Desert ON at least once in THIS app run? Drives the Desert card's
    /// still-silent notice (shouldShowDesertSilenceNotice in SettingsView).
    ///
    /// A SEPARATE flag from desertSeenOn on purpose, and not a change to that latch, which guards
    /// the restore. desertSeenOn is cleared the instant Desert ends (reconcileDesert) and again by
    /// setDesertMode(true) while the enable write is in flight, so it is false in exactly the
    /// moment the notice has to be shown. This one only ever goes true, and it is in-memory, so
    /// the notice belongs to this run and is never inherited by a later launch.
    ///
    /// DELIBERATELY STILL PER-RUN NOW THAT pendingAlertModeRestore IS DURABLE, which is not an
    /// oversight and is the one place the two are allowed to differ. The offer is a mode the app is
    /// holding for one named person to take back, so persisting it costs a stale sentence at worst
    /// and it dies the moment it is answered. This flag has no holder and no answer: nothing
    /// clears it, so a durable version would grow into "Desert ran here once, ever", and the
    /// notice would then blame Desert for a silence the user chose by hand weeks later. On a
    /// relaunch the offer still draws, because desertSilenceSlot ranks it above the notice and it
    /// never consults this flag - the offer's own sentence names the cause and carries the way
    /// out, so it needs nothing under it. The one behaviour that differs across a relaunch: a user
    /// who DECLINES the restored offer by hand-picking Silent gets the notice in the run the board
    /// ended Desert in, and gets nothing after a relaunch. That is the notice's weakest arm either
    /// way (the cause of that silence is their own tap, not Desert), and the launch with no
    /// in-run evidence is the one where the app has the least right to claim otherwise.
    ///
    /// Set only from reconcileDesert, which runs off a real status frame, so the sample tour never
    /// arms it on either platform. Android twin: desertRanThisRun in AcabBleManager.
    @Published private(set) var desertRanThisRun = false

    /// Restore the pre-Desert alert mode when Desert ends WITHOUT going through setDesertMode(off).
    ///
    /// HISTORY, because the rationale changed under this code. Desert USED TO BE the one toggle
    /// with no NVS backing (desert_detect.cpp held a plain `static bool`), so any board reboot came
    /// back with it off. The Settings toggle only follows the status frame (SettingsView:
    /// `desertOn = s.desertMode`), so the restore branch in setDesertMode never ran for the single
    /// most common way Desert ended, and because the board's Silent IS persisted (buzz=false in its
    /// NVS) the board was left permanently mute after a power cycle. That reads as "my starred
    /// device stopped beeping" and is not a detection fault.
    ///
    /// Firmware from 2026-08-08 PERSISTS Desert (desertRestoreEnabled), so a reboot no longer ends
    /// it behind our back and that specific bug cannot recur on current firmware. This is kept
    /// deliberately and must not be deleted as dead code:
    ///   - boards already in the field still run the non-persisting build and this app pairs with
    ///     them,
    ///   - a factory reset or NVS wipe still clears it,
    ///   - Desert can still end without passing through setDesertMode(off) from another client.
    /// The condition it guards, "Desert stopped and we are not the ones who stopped it", is
    /// unchanged. What changed is only how often it fires.
    ///
    /// NOT private, so BeaconsTests can drive it with a decoded status frame and cover the
    /// board-ended-Desert path against the real manager. The Android twin stays private: its
    /// manager needs a Context, so a plain JUnit test cannot build one to call anything on.
    func reconcileDesert(_ s: DeviceStatus) {
        if s.desertMode {
            desertSeenOn = true
            // Guarded: a @Published assignment publishes even when the value does not change, and
            // this line runs on every status frame for as long as Desert is on. The Android twin
            // is a StateFlow, which drops an equal value itself, so it assigns unguarded.
            if !desertRanThisRun { desertRanThisRun = true }
            // Desert is running again, so an offer from the previous run is answered: the board is
            // muted either way, and putting a mode back now would be undone by the very next line
            // of the Desert card. The in-memory nil check comes FIRST because this runs on every
            // status frame while Desert is on and the transition reads the persisted half.
            if pendingAlertModeRestore != nil { applyDesertAlertModeEvent(.boardReportsDesertOn) }
            return
        }
        guard desertSeenOn else { return }        // never saw it on: nothing to offer
        desertSeenOn = false
        // THIS FUNCTION MUST NEVER CHANGE THE ALERT MODE. It used to call setAlertMode(prior) here,
        // which meant a factory reset, an older board that does not persist Desert, or a second
        // paired phone ending Desert could put the board back on sound with nobody in the loop and
        // no surface saying it had happened. On a counter-surveillance detector that is the worst
        // failure we have: a device that makes noise while its owner believes it is silent.
        //
        // So the saved mode becomes an OFFER instead. Alerts stay exactly where they are, the four
        // surfaces that carry the offer grow a one-tap control (desertRestoreOffer in SettingsView:
        // the Desert card's silence slot, the Alerts row, and the panel that leads the Beacon
        // screen and the connect screen when neither card is reachable), and the mode only moves
        // when the user takes it. desertAlertModeTransition is what makes that structural:
        // .boardEndedDesert has no arm that can return .restore.
        // Mirrors Android reconcileDesert().
        applyDesertAlertModeEvent(.boardEndedDesert)
    }

    /// Reconcile the alert mode against the board's reported buzzer; the history and the three
    /// earlier mistakes are in the comment block above desertSeenOn. NOT private, so BeaconsTests
    /// can drive it with a decoded status frame, as it does reconcileDesert.
    func reconcileBuzzer(_ s: DeviceStatus) {
        // A phone holding no mode shows what the board does and writes nothing. The board's state
        // is the last choice anyone made for it, and only a pick on THIS phone may change it (see
        // connectBuzzerWrite). BEFORE the mesh bail, so a mesh board mirrors as .silent instead of
        // leaving the .buzzer placeholder for Desert to capture (see mirroredAlertMode). Guarded:
        // @Published republishes an equal value, and this runs on every status frame.
        // A stored BUZZER takes this same path (connectBuzzerWrite says why): only a stored quiet
        // mode, or a mode set on this link or picked while away, is asserted against the board.
        // The mirror moves alertMode alone; storedAlertMode keeps the pick.
        if let mirrored = mirroredAlertMode(
            hasStoredMode: storedAlertMode != nil && storedAlertMode != .buzzer,
            heldThisLink: appHeldAlertModeThisLink || alertModePickedWhileAway, boardBuzzer: s.buzzer) {
            if alertMode != mirrored { alertMode = mirrored }
            buzzerReassertAttempts = 0
            lastBuzzerMuteWrite = .distantPast
            return
        }
        guard !s.isMeshDetect else { buzzerReassertAttempts = 0; return }   // no buzzer to reconcile

        let wantBuzzer = (alertMode == .buzzer)
        guard wantBuzzer != s.buzzer else {
            buzzerReassertAttempts = 0
            lastBuzzerMuteWrite = .distantPast
            return
        }

        if buzzerReassertAttempts < Self.maxBuzzerReasserts {
            buzzerReassertAttempts += 1
            lastBuzzerMuteWrite = Date()
            setBuzzerEnabled(wantBuzzer)     // most likely a dropped write; say it again
            return
        }
        // Re-asserting did not take. Only correct the UI where the mapping is LOSSLESS.
        if wantBuzzer {
            // We claim sound, the board is muted: the originally reported bug. Tell the truth for
            // this session, WITHOUT persisting, so a transient fault can't rewrite the preference.
            alertMode = .silent
            return
        }
        // The other direction is the one we must never give up on: the board is AUDIBLE while the
        // user chose .vibrate or .silent. Leaving alertMode alone is still right (both modes are
        // honest about what the PHONE does), but going quiet about it was not. Nothing else in the
        // app re-sends the mute, and no surface reports the disagreement, so running the burst out
        // used to mean "beeping for the rest of the session" unless the user happened to re-pick a
        // mode or reconnect - a beacon making noise for someone who asked for silence, which is the
        // covert-use promise breaking. Keep sending it. writeConfig(["buzzer": false]) is one small
        // idempotent frame, so a slow cadence costs almost nothing and heals the moment the board
        // starts listening again. Android twin: the same terminal branch in AcabBleManager's
        // reconcileBuzzer, gated on BUZZER_MUTE_RETRY_MS.
        let now = Date()
        guard now.timeIntervalSince(lastBuzzerMuteWrite) >= Self.buzzerMuteRetryInterval else { return }
        lastBuzzerMuteWrite = now
        setBuzzerEnabled(false)
    }

    /// Pick how alerts reach you. Only `.buzzer` keeps the board's buzzer live;
    /// the others mute it.
    ///
    /// `origin` is required and carries the whole rule: a mode the USER picked outranks anything
    /// the app saved, whatever mode it is; a mode the APP set leaves the saved state alone. See
    /// AlertModeOrigin for what a new caller has to decide. This used to key off `m != .silent`,
    /// which made a hand-picked Silent indistinguishable from Desert's own mute, so leaving Desert
    /// overrode the user and made the board audible - the opposite of what the shipped FAQ promises.
    func setAlertMode(_ m: AlertMode, origin: AlertModeOrigin) {
        alertMode = m
        if demoMode {
            if origin == .user { demoAlertModeBeforeDesert = nil }
            _ = setDemoStatusValue(m == .buzzer, for: "buzzer")
            return
        }
        // Stored only when a user picked it, or when this phone already stores a mode. An app-origin
        // mode on a phone with no stored mode holds for this link only (appHeldAlertModeThisLink):
        // Desert still mutes and restores the board, but the phone goes back to mirroring on the
        // next connect instead of asserting a mode nobody picked here. Every mode set here is held
        // for the link, stored or not, so a pick of Buzzer is re-asserted on this link rather than
        // mirrored back to a muted board's Silent; a user pick with no ready board also waits for
        // the next READY (alertModePickedWhileAway).
        if origin == .user || hasStoredAlertMode {
            defaults.set(m.rawValue, forKey: alertModeKey)
            storedAlertMode = m
        }
        appHeldAlertModeThisLink = true
        if origin == .user, !sessionWasReady { alertModePickedWhileAway = true }
        // A user pick drops everything the app was holding on their behalf: the mode captured on
        // the way into Desert AND an offer still on screen. SILENT IS INCLUDED, which is the whole
        // point - choosing silence by hand is a choice, not a mute to undo later. An app-set mode
        // leaves both alone. Taking the restore offer arrives here as .user too
        // (takePendingAlertModeRestore), so that is also what clears the offer; there is no second
        // clearing site. The arms live in desertAlertModeTransition.
        applyDesertAlertModeEvent(origin == .user ? .userPickedMode : .appSetMode)
        setBuzzerEnabled(m == .buzzer)
        // Prime BOTH generators. impactHaptic is the one used for every type EXCEPT Flock and
        // drone (see alertHaptic), i.e. the common case, and it was never being prepared - an
        // unprepared generator still fires but with enough latency to feel like a miss on a
        // single medium tap.
        if m == .vibrate { notifHaptic.prepare(); impactHaptic.prepare() }
    }

    /// Take the alert mode the app is offering back after a Desert run it did not end. This is the
    /// ONE action behind all four surfaces that carry the offer (the Desert card's silence slot, the
    /// Alerts row, and the panel that leads the Beacon screen and the connect screen), so they
    /// cannot drift into doing different things. origin .user, because a tap is what got
    /// here, and that is also what clears the offer. A no-op when nothing is pending, so a stale tap
    /// on a surface that has not repainted yet cannot invent a mode.
    /// Android twin: takePendingAlertModeRestore in AcabBleManager.
    func takePendingAlertModeRestore() {
        guard let prior = pendingAlertModeRestore else { return }
        setAlertMode(prior, origin: .user)
    }

    /// May this alert key (Detection.alertKey: an address, or a serial body cam's id key) buzz now?
    /// True when it has never buzzed or is past `hapticCooldown`, and it RECORDS the buzz, so only
    /// call it once you know everything else has passed.
    private func hapticDue(_ mac: String, now: Date = Date()) -> Bool {
        if let last = lastHapticByMac[mac], now.timeIntervalSince(last) < Self.hapticCooldown {
            return false
        }
        lastHapticByMac[mac] = now
        if lastHapticByMac.count > 256 {
            lastHapticByMac = lastHapticByMac.filter { now.timeIntervalSince($0.value) < Self.hapticCooldown }
        }
        return true
    }

    /// Category-shaped tactile cue: glasses double-tap; body cameras repeat distinctly.
    private func alertHaptic(for type: DeviceType) {
        switch type {
        case .recordingGlasses:
            impactHaptic.impactOccurred()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                self?.impactHaptic.impactOccurred()
            }
        case .axonBodyCam:
            notifHaptic.notificationOccurred(.warning)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
                self?.notifHaptic.notificationOccurred(.warning)
            }
        case .flockCamera, .flockRaven, .drone: notifHaptic.notificationOccurred(.error)
        default:                                impactHaptic.impactOccurred()
        }
    }

    /// Buzzer loudness, 0...100. `preview: true` also has the board beep once at that
    /// level, so you can hear it on slider release.
    func setVolume(_ v: Int, preview: Bool = false) {
        let clamped = max(0, min(100, v))
        var cfg: [String: Any] = ["volume": clamped]
        if preview { cfg["beep"] = true }
        writeConfig(cfg)
    }

    /// Turn the board's BLE detection scan on/off. This only stops scanning - our
    /// BLE link to the board stays up.
    func setBLEScan(_ on: Bool) {
        writeConfig(["ble": on])
    }

    /// Turn the board's Wi-Fi (promiscuous) detection scan on/off.
    func setWiFiScan(_ on: Bool) {
        writeConfig(["wifi": on])
    }
    /// WiFi eco: 0/3/7/15 s of RX sleep between channel sweeps (battery SKU). Firmware snaps to the ladder.
    func setWifiEco(_ sec: Int) {
        writeConfig(["wifiEco": sec])
    }
    /// 5 GHz pass in the Wi-Fi hop on/off (beacon-c5 only). TWIN: Android AcabBleManager.setWifi5.
    func setWifi5(_ on: Bool) {
        writeConfig(["wifi5": on])
    }

    /// Config-char key -> canned-status key: the ONE place sample mode learns how a board
    /// setting echoes. The wire names grew apart across firmware revisions (droneoui->droui,
    /// buffer->bufon, led->ledon, volume->vol) and the compiler cannot verify a string pair,
    /// so the whole mapping lives in this table instead of being restated inside each setter.
    /// "bodycam" is deliberately identity: the demo seed carries the firmware's legacy "axon"
    /// key, but the DeviceStatus decoder reads "bodycam" first, so an echo written under
    /// "bodycam" outranks the seed's "axon" without touching it.
    private static let demoStatusKeyByConfigKey: [String: String] = [
        "flock": "flock", "drone": "drone", "droneoui": "droui", "netcam": "ncam",
        "bodycam": "bodycam", "tracker": "tracker", "glasses": "glasses",
        "desert": "desert", "buffer": "bufon", "led": "ledon", "buzzer": "buzzer",
        "volume": "vol", "ble": "ble", "wifi": "wifi", "wifiEco": "wifiEco",
        "wifi5": "wifi5", "psnd": "psnd",
    ]

    /// Transient board commands (never state) with nothing to echo in sample mode. Kept apart
    /// from the table above so the unmapped-key trap below stays meaningful for real settings.
    private static let demoInertConfigKeys: Set<String> = ["beep"]

    @discardableResult
    private func writeConfig(_ dict: [String: Any]) -> Bool {
        // Sample mode: echo the write into the canned status instead of a peripheral, so board
        // settings take the SAME call path in both modes and the demo special-casing lives at
        // this one boundary, not in fifteen setters. Every non-setting writeConfig producer
        // (list pushes, buffer handshake, GPS uplink, OTA/DFU, power-off) is demo-guarded
        // upstream, so an unmapped key here is a board setting added without a table entry: in
        // sample mode it would silently no-op and the canned status would snap the control
        // back, shipping a dead tour toggle. Fail loudly instead of covering for it.
        if demoMode {
            for (key, value) in dict {
                if let statusKey = Self.demoStatusKeyByConfigKey[key] {
                    setDemoStatusValue(value, for: statusKey)
                } else if key == "motorola" {
                    // motorolaOn is assigned only in ingestStatus, which the canned re-decode
                    // never runs, so mirror the write directly.
                    motorolaOn = value as? Bool ?? motorolaOn
                } else if !Self.demoInertConfigKeys.contains(key) {
                    print("[ACAB-demo] no status echo mapped for config key \"\(key)\"")
                    assertionFailure("sample mode: unmapped config key \"\(key)\"")
                }
            }
            return true
        }
        guard let peripheral, let configChar,
              peripheral.state == .connected,
              let data = try? JSONSerialization.data(withJSONObject: dict) else { return false }
        return enqueueConfigWrite(
            PendingConfigWrite(data: data, purpose: .normal),
            peripheral: peripheral, configChar: configChar)
    }

    @discardableResult
    private func enqueueConfigWrite(
        _ write: PendingConfigWrite,
        peripheral: CBPeripheral? = nil,
        configChar: CBCharacteristic? = nil,
        prioritize: Bool = false
    ) -> Bool {
        guard let owner = peripheral ?? self.peripheral,
              let characteristic = configChar ?? self.configChar,
              owner === self.peripheral, owner.state == .connected else { return false }
        enqueueBufferControlWrite(
            write, into: &configWriteQueue, handshakeSuccessor: prioritize)
        dispatchNextConfigWrite(peripheral: owner, configChar: characteristic)
        return true
    }

    private func dispatchNextConfigWrite(peripheral: CBPeripheral? = nil,
                                         configChar: CBCharacteristic? = nil) {
        guard configWriteDispatchAllowed(
                postSyncPaused: postSyncConfigDispatchPaused,
                hasInFlight: configWriteInFlight != nil,
                hasQueuedWrite: !configWriteQueue.isEmpty),
              let owner = peripheral ?? self.peripheral,
              let characteristic = configChar ?? self.configChar,
              owner === self.peripheral, owner.state == .connected else { return }
        let next = configWriteQueue.removeFirst()
        configWriteInFlight = next
        BLETrace.write(characteristic, next.data, .withResponse)
        owner.writeValue(next.data, for: characteristic, type: .withResponse)
    }

    private func resetConfigWriteQueue() {
        resetBufferControlWriteState(
            queue: &configWriteQueue,
            inFlight: &configWriteInFlight,
            owner: &bufferHandshakeCompletion)
        readyStatusSettled = false
        readyOTASettled = false
        readySubscriptionStep = nil
        postSyncConfigDispatchPaused = false
    }

    /// Retire every characteristic identity owned by the prior connection generation. A
    /// CBPeripheral can retain its old `services` array across reconnects, so consulting that
    /// cache in a callback does not prove the callback belongs to the new link.
    private func retireSessionCharacteristics() {
        sessionService = nil
        detectionsChar = nil
        configChar = nil
        statusChar = nil
        otaChar = nil
        sessionDiscoveryPhase = .inactive
    }

    private func currentSessionCharacteristic(for uuid: CBUUID) -> CBCharacteristic? {
        switch uuid {
        case ACABProfile.detections: return detectionsChar
        case ACABProfile.config: return configChar
        case ACABProfile.status: return statusChar
        case ACABProfile.ota: return otaChar
        default: return nil
        }
    }

    private func failSessionDiscovery(_ peripheral: CBPeripheral, hint: ConnectHint) {
        guard self.peripheral === peripheral else { return }
        connectHint = hint
        // `disconnect` resets the Config queue and retires the service/channel identities before
        // cancelling the link, including reconnect and OTA-reboot adoption paths.
        disconnect()
    }

    /// EXACTLY what writeConfig needs to actually put bytes on the wire.
    ///
    /// `connectionState == .connected` is NOT the same thing and must not be used as a proxy for
    /// it: demo mode publishes .connected with a nil peripheral, and the OTA reboot window keeps
    /// .connected while the link is down and configChar is stale. Retiring a persisted "the user
    /// cleared this list" flag off a write that was silently dropped loses the clear for good,
    /// because resyncListsOnConnect then has nothing to say and never pushes again.
    private var canWriteConfig: Bool {
        peripheral?.state == .connected && configChar != nil
    }

    // MARK: - OTA bridges (internal, so BLEManager+OTA.swift can drive the link)
    // Swift extensions in a separate file can't touch `private` members; these expose just
    // the pieces the OTA engine needs, reusing the same Config-char write path.

    /// Write an {"ota":{...}} control object on the Config char (the OTA control channel).
    func otaWriteControl(_ ota: [String: Any]) { writeConfig(["ota": ota]) }

    /// Tell the S3 to relay the DFU trigger to the nRF co-processor, which reboots into its
    /// bootloader (advertising AdaDFU). Same Config-char path as every other toggle. Used by the
    /// BLEManager+NrfDFU extension, which can't reach the private writeConfig itself.
    func nrfSendDfuTrigger() { writeConfig(["nrfdfu": true]) }

    /// Ask the beacon to power off (rev-B). The board deep-sleeps and drops the link ITSELF. We do
    /// NOT flag the disconnect here: the board answers with a {"pwr":"off"} notify only when it is
    /// really about to drop, and `handlePwrNotify` arms `intentionalDisconnectID` on THAT. Arming on
    /// the confirmation rather than on this request is what stops a board that ignores the key (older
    /// firmware still reporting rev "B", or a write lost on the wire) from leaving the flag armed to
    /// mis-classify a later unrelated disconnect. Once off, only a physical ~1s button hold wakes it.
    func powerOffBeacon() {
        guard canWriteConfig else { return }
        writeConfig(["poweroff": true])
    }

    /// Intercept the board's {"pwr":"off"} shutdown heads-up on the OTA notify channel. The board
    /// sends it only when it is genuinely about to deep-sleep - a physical button-hold OR an app
    /// power-off - so flag the coming drop as intentional here, exactly as `disconnect()` does;
    /// didDisconnectPeripheral then treats it as a clean teardown (no error banner, no auto-reconnect)
    /// instead of a supervision-timeout loss. Returns true if it consumed the frame; a board that
    /// never powers off never sends this, so the flag is never armed against one that keeps running.
    func handlePwrNotify(_ data: Data) -> Bool {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (obj["pwr"] as? String) == "off" else { return false }
        intentionalDisconnectID = peripheral?.identifier
        return true
    }

    /// The live peripheral + OTA characteristic, or nil when we don't have a usable link.
    var otaLink: (peripheral: CBPeripheral, char: CBCharacteristic)? {
        guard otaCapable, let peripheral, let otaChar, otaChar.isNotifying else { return nil }
        return (peripheral, otaChar)
    }

    /// Identity of the board that can currently receive Config writes. The nRF updater uses this
    /// to bind its download and DFU trigger to the board that initiated the operation.
    var currentConfigPeripheralID: UUID? {
        guard canWriteConfig, let peripheral else { return nil }
        return peripheral.identifier
    }

    /// The board's current fw label ("beacon board" etc.), for the post-reboot version check.
    var currentFwLabel: String? { status?.firmwareLabel }
    /// The board's current version number, for the post-reboot version check.
    var currentFwVersion: String? { status?.version }
    /// Re-read the Status characteristic so the post-reboot version check has fresh data.
    func otaRereadStatus() { readStatusValue() }

    // MARK: - Status READ poll (MTU fallback)

    /// iPhones often negotiate an ATT MTU around 185, so a large status NOTIFY can be
    /// skipped firmware-side (it only notifies when the frame fits the negotiated MTU)
    /// while a READ of the same characteristic always returns the current value. Alongside
    /// the notify subscription we poll a READ every ~5 s while connected, feeding the same
    /// decode path, so the app's status stays fresh even when the notify can't fit. The
    /// timer is created on connect and invalidated on any disconnect.
    private var statusPollTimer: Timer?
    private let statusPollInterval: TimeInterval = 5

    private func startStatusPolling() {
        statusPollTimer?.invalidate()
        statusPollTimer = Timer.scheduledTimer(withTimeInterval: statusPollInterval,
                                               repeats: true) { [weak self] _ in
            // Hold the poll while an OTA is running: a status READ mid-transfer would race the
            // chunk stream on the same link. The OTA path re-reads status itself (otaRereadStatus)
            // when it needs a fresh version for the post-reboot check, so nothing is lost.
            guard let self, !self.otaState.isRunning else { return }
            self.readStatusValue()
        }
    }

    private func stopStatusPolling() {
        statusPollTimer?.invalidate()
        statusPollTimer = nil
    }

    /// Read the Status characteristic once. Shared by the repeating poll and the
    /// post-reboot OTA re-read; the value lands in didUpdateValueFor -> ingestStatus.
    private func readStatusValue() {
        guard let peripheral, let statusChar else { return }
        BLETrace.read(statusChar)
        peripheral.readValue(for: statusChar)
    }
    /// Reconnect to the peripheral we already hold (used after an OTA reboot).
    func otaReconnectPeripheral() {
        guard let central, let peripheral,
              otaOwnerPeripheralID == peripheral.identifier else { return }
        peripheral.delegate = self
        BLETrace.log("connect -> \(peripheral.identifier) (after OTA reboot)")
        central.connect(peripheral, options: nil)
    }

    /// The post-flash reconnect exhausted its overall timeout. A pending CoreBluetooth connect
    /// does not promise a terminal callback when cancelled, so settle the link synchronously as
    /// well as failing the update. Leaving the retained peripheral and stale characteristics in
    /// place would keep the app looking connected and let a later callback revive dead state.
    func otaRebootReconnectTimedOut(ownerID: UUID, reason: String) {
        cancelSecureReadinessWatchdog()
        guard let target = peripheral, target.identifier == ownerID else {
            cancelUpdatesForLinkTeardown(reason: reason)
            return
        }
        BLETrace.log("cancel -> \(target.identifier) (OTA reboot reconnect timed out: \(reason))")
        central?.cancelPeripheralConnection(target)
        stopStatusPolling()
        checkpointLive()
        cancelUpdatesForLinkTeardown(reason: reason)
        intentionalDisconnectID = nil
        peripheral = nil
        retireSessionCharacteristics()
        otaCapable = false
        status = nil
        syncingOfflineLog = false
        histBeginSeen = false
        histResyncs = 0
        setSessionReady(false)
        reconnectTarget = nil
        connectionState = (central?.state == .poweredOn) ? .idle : .unknown
        if driveModeOn { suspendDriveModeForLinkEnd() }
        writeWidgetSummary(force: true)
        stopLocationIfIdle()
    }

    /// Push the phone's GPS to the board so a Mesh-Detect uplink can carry where we
    /// are. Throttled - the board only needs a periodic fix, not every CL update.
    private var lastGpsSent = Date.distantPast
    private func sendPhoneLocation() {
        // freshCoord, not lastCoord: this is called straight out of didDiscoverCharacteristicsFor
        // with the throttle reset, and CoreLocation cannot deliver a fix synchronously inside that
        // callback, so lastCoord there is the PREVIOUS session's position with certainty. Sending
        // it also stamps lastGpsSent, which then suppresses the real fix landing a second later.
        // The board omits location entirely when lat is absent, so bailing here means the uplink
        // carries no position rather than the wrong one.
        guard let c = freshCoord, configChar != nil,
              Date().timeIntervalSince(lastGpsSent) > 15 else { return }
        lastGpsSent = Date()
        writeConfig(["lat": c.latitude, "lon": c.longitude])
    }

    // MARK: - Offline buffer: key, handshake, lastSeq, persistence

    /// One durable replay position. Generation and sequence live in one string so a process death
    /// cannot pair a fresh generation with a stale-high cursor (or vice versa). The old seq key is
    /// retained only as a downgrade/migration mirror; this build always prefers the tuple.
    private func persistedReplayCursor() -> (seq: UInt32, generation: UInt32) {
        if let raw = defaults.string(forKey: replayCursorKey) {
            let fields = raw.split(separator: ":", omittingEmptySubsequences: false)
            if fields.count == 2,
               let generation = UInt32(fields[0]), let seq = UInt32(fields[1]) {
                return (seq, generation)
            }
        }
        return (UInt32(clamping: defaults.integer(forKey: lastSeqKey)), 0)
    }

    private func persistReplayCursor(seq: UInt32, generation: UInt32) {
        defaults.set("\(generation):\(seq)", forKey: replayCursorKey)
        defaults.set(Int(seq), forKey: lastSeqKey)
    }

    /// Highest buffer seq we've successfully filed in the persisted generation. Survives
    /// disconnects/relaunches; disconnect cleanup must not clear it.
    private var lastSeq: UInt32 {
        get { persistedReplayCursor().seq }
        set { persistReplayCursor(seq: newValue, generation: persistedReplayCursor().generation) }
    }
    private var activeLogGeneration: UInt32 = 0
    private var replayCursorEpoch: UInt64 = 0

    private func replaySyncConfig(cursor: UInt32) -> [String: Any] {
        ["sync": Int(cursor), "syncgen": Int(activeLogGeneration)]
    }

    /// Start an ACK-gated key -> epoch -> sync transaction. Only key enters the queue now; each
    /// successful Config response creates its successor, and sync success alone may publish READY.
    private func startBufferHandshake(key: String,
                                      completion: BufferHandshakeCompletion) -> Bool {
        // Priority successors normally make overlap impossible; keep this invariant explicit for
        // duplicate callbacks and future callers that might bypass the queue policy.
        guard bufferHandshakeCompletion == nil else { return false }
        // Reset per-drain counters; resume contiguity from where we left off.
        let persistedCursor = persistedReplayCursor()
        histReceived = 0
        histPseudoTick = 0
        histBeginSeen = false
        lastGoodSeq = persistedCursor.seq
        histHighestSeq = persistedCursor.seq
        activeLogGeneration = persistedCursor.generation
        histResyncs = 0   // fresh connection, fresh gap-retry budget
        // histAnchoredBoots deliberately NOT cleared: boot counters are monotonic, so anchors
        // proven by an earlier drain (or rebuilt from the persisted log at launch) bound this
        // drain's undateable records just as soundly, turning a loose "before <sync>" bracket
        // into a tight "before <boot N's min>". Matches Android's bootMinAt/bootMaxAt, which
        // only the clear-log path drops.
        // The pill is driven by the board's {"hist":"begin"} lead-in, NOT by this handshake: the
        // board streams sentinels only when it actually buffered records, so a connect with the
        // buffer off/empty shows no pill (and can't stick waiting for an end that never comes).
        syncingOfflineLog = false
        offlineSyncCount = 0
        offlineSyncTotal = 0   // the board's {"hist":"begin"} fills this in when a real drain starts
        if case .startup = completion {
            readyStatusSettled = false
            readyOTASettled = false
            readySubscriptionStep = nil
        }
        bufferHandshakeCompletion = completion
        let queued = enqueueBufferHandshakeWrite(.key, key: key)
        if !queued { bufferHandshakeCompletion = nil }
        return queued
    }

    private func enqueueBufferHandshakeWrite(_ step: BufferHandshakeWrite,
                                             key: String? = nil) -> Bool {
        let payload: [String: Any]
        switch step {
        case .key:
            guard let key else { return false }
            payload = ["key": key]
        case .epoch:
            // Capture the reconstruction anchor at the actual epoch-write attempt, after key ACK.
            syncStartedAt = Date()
            payload = ["epoch": Int(Date().timeIntervalSince1970)]
        case .sync:
            payload = replaySyncConfig(cursor: lastGoodSeq)
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return false }
        return enqueueConfigWrite(
            PendingConfigWrite(data: data, purpose: .handshake(step)), prioritize: true)
    }

    private func failBufferHandshake(at step: BufferHandshakeWrite) {
        #if DEBUG
        print("[ACAB-ble] buffer handshake failed at \(step)")
        #endif
        resetConfigWriteQueue()
        connectHint = .secureSetup(
            "Secure offline-history setup failed. Reconnect and try again before relying on replay.")
        disconnect()
    }

    /// Continue the post-sync subscription chain. Status is intentionally first because its read
    /// can enqueue reconciliation writes; reaching here proves key, epoch and sync were each ACKed.
    private func advancePostSyncReadyChain() {
        guard let peripheral, peripheral.state == .connected else {
            failBufferHandshake(at: .sync)
            return
        }
        let step = postSyncReadyStep(
            statusAvailable: statusChar != nil,
            statusSettled: readyStatusSettled,
            otaAvailable: otaChar != nil,
            otaSettled: readyOTASettled)
        readySubscriptionStep = step
        switch step {
        case .subscribeStatus:
            guard let statusChar else {
                readyStatusSettled = true
                advancePostSyncReadyChain()
                return
            }
            BLETrace.log("subscribe -> status")
            peripheral.setNotifyValue(true, for: statusChar)
        case .subscribeOTA:
            guard let otaChar else {
                readyOTASettled = true
                advancePostSyncReadyChain()
                return
            }
            BLETrace.log("subscribe -> ota")
            peripheral.setNotifyValue(true, for: otaChar)
        case .finishReady:
            readySubscriptionStep = nil
            finishReadyAfterBufferHandshake()
        }
    }

    private func resetReplayCursorAfterClearAck() {
        replayCursorEpoch &+= 1
        persistReplayCursor(seq: 0, generation: 0)
        activeLogGeneration = 0
        lastGoodSeq = 0
        histHighestSeq = 0
        histBeginSeen = false
    }

    // MARK: key (Keychain)

    private let keyTag = "tech.beacons.app.bufferKey"

    /// Our persistent 32-byte buffer key as 64 lowercase hex chars. Generated once and
    /// stored in the Keychain, reused on every launch.
    private func bufferKeyHex() -> String? {
        loadOrCreateBufferKey()?.map { String(format: "%02x", $0) }.joined()
    }

    private func loadOrCreateBufferKey() -> Data? {
        resolveDurableBufferKey(
            read: keychainReadKey,
            generate: generateBufferKey,
            install: keychainInstallKey)
    }

    private func generateBufferKey() -> Data? {
        var bytes = [UInt8](repeating: 0, count: durableBufferKeyByteCount)
        let status = bytes.withUnsafeMutableBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, raw.count, base)
        }
        guard status == errSecSuccess else { return nil }
        let data = Data(bytes)
        return durableBufferKeyIsUsable(data) ? data : nil
    }

    private func keychainReadKey() -> DurableBufferKeyReadResult {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: keyTag,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        if status == errSecItemNotFound { return .missing }
        guard status == errSecSuccess, let data = out as? Data,
              durableBufferKeyIsUsable(data) else { return .unavailable }
        return .found(data)
    }

    /// Add without a delete window, then read back what durable storage actually owns. If another
    /// caller wins a duplicate-add race, use that persistent winner. An existing corrupt or
    /// temporarily unreadable item is never overwritten: it may be the only route to old evidence.
    private func keychainInstallKey(_ data: Data) -> Data? {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: keyTag,
        ]
        var add = base
        add[kSecValueData as String] = data
        // AfterFirstUnlockThisDeviceOnly: readable for the while-locked BLE handshake, but
        // ThisDeviceOnly makes the key non-exportable (kept out of iTunes/Finder backups).
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess || status == errSecDuplicateItem else { return nil }
        guard case .found(let persisted) = keychainReadKey() else { return nil }
        return persisted
    }

    // MARK: local persistence (Application Support)

    /// Where we checkpoint filed detections so replayed history survives a relaunch.
    private var persistURL: URL? {
        guard let dir = try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true) else { return nil }
        return dir.appendingPathComponent("acab-detections.json")
    }

    /// One persisted detection row: the raw record plus the timing we reconstructed.
    private struct StoredRow: Codable {
        let detection: Detection
        let firstSeen: Date?
        let lastSeen: Date?
        let lat: Double?
        let lon: Double?
        /// The peak paired with lat/lon: the RSSI the pin won with, or `staleFixPinRSSI` for a
        /// floor-parked pin, written only beside a pin. A pair restores ONLY with this peak. A
        /// file an earlier iOS build wrote holds the pair without it, and that row re-runs the
        /// wire contest instead; `checkpointObserverPin` says why. The pair is kept for the
        /// standard export either way: written back here still WITHOUT a peak while the row has no
        /// pin, and moved to keptLat/keptLon once it wins one (`checkpointObserverPairToStore`),
        /// so no relaunch erases it.
        let bestRssi: Int?
        /// The shipped peakless pair preserved BESIDE a pin, for a row that carries both. Written
        /// only in that case: with no pin the pair rides lat/lon without a peak, the shape every
        /// shipped build wrote. Optional, so a file from any earlier build decodes with nothing
        /// here, and absent from the JSON unless a row actually has one.
        let keptLat: Double?
        let keptLon: Double?
        // How the buffered stamp on this row was derived, and which stamp it applies to. Both
        // optional so a file written before this model still decodes; a row without them falls
        // back to the pseudo-stamp test, same as it did then.
        let timeBasis: TimeBasis?
        let basisStamp: Date?
        let basisBoot: UInt32?
        let basisSeq: UInt32?
    }

    /// One checkpoint row for a stored detection. Its observer pair is exactly
    /// `checkpointObserverPairToStore`: a pin with its peak plus any kept legacy pair beside it,
    /// else that pair alone in lat/lon with no peak, else nothing. MAIN THREAD only, like every
    /// table it reads.
    private func checkpointRow(for d: Detection) -> StoredRow {
        let pair = checkpointObserverPairToStore(
            pin: capturedLoc[d.id], pinRSSI: bestRssi[d.id],
            legacyPair: legacyObserverPair.isEmpty ? nil : legacyObserverPair[d.id])
        let h = histBasis[d.id]
        return StoredRow(detection: d, firstSeen: firstSeenAt[d.id], lastSeen: lastSeen[d.id],
                         lat: pair.lat, lon: pair.lon, bestRssi: pair.peak,
                         keptLat: pair.keptLat, keptLon: pair.keptLon,
                         timeBasis: h?.basis, basisStamp: h?.stamp,
                         basisBoot: h?.boot, basisSeq: h?.seq)
    }

    private let persistQueue = DispatchQueue(label: "tech.acab.persist", qos: .utility)  // serial, off-main
    /// Bumped on every change a checkpoint would store: each record ingestDetection files and each
    /// history re-key (rekey). `savedStoreRevision` is the revision the last write that LANDED
    /// snapshotted, so equal values mean the file already holds this store and a checkpoint skips
    /// the whole-store encode. What it does not count, a reload recomputes: the load itself (the
    /// store then IS the file), the cap eviction publishDetections repeats after any load, and the
    /// basis applyLoadedRows derives for a pre-basis row (re-derived at the next load, no
    /// narrower, until the next real change writes it).
    private var storeRevision: UInt64 = 0
    private var savedStoreRevision: UInt64 = 0
    /// The load (launch, or exitDemo's reload) still on its way to applyLoadedRows: its gate token,
    /// nil when none is pending. While set, persistDetections refuses. Only the load that set it
    /// clears it (finishPersistedLoad), on every arm: rows applied, no file or an unreadable one, a
    /// token a Clear invalidated, a pending tombstone.
    private var persistedLoadPendingToken: UInt64?
    /// A checkpoint the load barrier refused; the load's landing runs one checkpoint for it.
    private var checkpointRefusedDuringLoad = false
    /// Writes enqueued on persistQueue that have not reported back. The completion always
    /// decrements, landed or not, so a failed write cannot wedge the skips that read it.
    private var persistWritesInFlight = 0

    /// Checkpoint the store to disk. `completion` runs on the main thread with whether the store is
    /// on disk: the write landed, or the file already held this exact store. Anything that commits
    /// state the file is supposed to back (the replay cursor) must wait for it rather than assume
    /// success.
    private func persistDetections(completion: ((Bool) -> Void)? = nil) {
        guard let url = persistURL else { completion?(false); return }
        // The tour's sample hits live in the same store, so every checkpoint has to refuse while
        // it's up, or fabricated detections get written to disk and reload as genuine history.
        guard !demoMode else { completion?(false); return }
        // A failed Clear owns the old path until confirmed deletion. Writing post-clear rows into
        // it would either preserve the evidence the user condemned or make the next retry erase new
        // evidence too. Hold those rows in memory; foreground retry checkpoints them after success.
        guard persistedDetectionLoadAllowed(
            clearPending: persistedDetectionClearTombstone.isPending
        ) else { completion?(false); return }
        #if targetEnvironment(macCatalyst)
        // The saved log has not been read yet (loadProtectedFilesIfAvailable), so the store is not
        // the whole log: the same refusal as refuseUntilLoaded below, replayed when the load lands.
        guard protectedFilesLoaded else {
            checkpointRefusedDuringLoad = true
            completion?(false)
            return
        }
        #endif
        switch detectionCheckpointStep(loadPending: persistedLoadPendingToken != nil,
                                       storeIsEmpty: store.isEmpty,
                                       revision: storeRevision, savedRevision: savedStoreRevision) {
        case .refuseUntilLoaded:
            // A remembered board can reconnect inside the launch load's window, and its first live
            // row checkpoints at once (lastLiveCheckpoint starts at distantPast). Written now, the
            // file would hold those rows alone until the next checkpoint, and a kill in between
            // lost the saved history. finishPersistedLoad re-runs this once the load lands.
            checkpointRefusedDuringLoad = true
            completion?(false)
            return
        case .keepFile:
            // Never let an empty store overwrite a non-empty file. An in-memory reset (exiting the
            // tour, a radio teardown) must not be able to erase real history through the next
            // checkpoint; deleting the log is the confirmed Clear-log path's job and nothing else's.
            let exists = FileManager.default.fileExists(atPath: url.path)
            completion?(!exists)   // nothing to write is only "saved" when there was nothing to lose
            return
        case .alreadySaved:
            completion?(true)
            return
        case .write:
            break
        }
        let revision = storeRevision
        // Snapshot on the main thread (cheap: just builds value structs from the store), then do the
        // JSON encode + atomic disk write on a background queue. Encoding thousands of rows + writing
        // a multi-MB file was the thing blocking the main thread during a big replay, freezing the log
        // scroll and the radar. `rows` is a value type, so handing it to the async closure is safe.
        let rows = store.values.map { checkpointRow(for: $0) }
        persistWritesInFlight += 1
        #if targetEnvironment(macCatalyst)
        macEnqueuedRevision = revision
        #endif
        // .completeFileProtectionUnlessOpen: the detections file (MACs + phone GPS + timestamps)
        // still can't be read on a seized locked phone, but .atomic creates a fresh temp file per
        // write, so a checkpoint that lands while the phone is locked (pocketed mid-drive, which is
        // the offline buffer's whole scenario) succeeds instead of silently failing. Plain
        // .completeFileProtection makes every locked write fail.
        persistQueue.async { [weak self] in
            var ok = false
            do {
                let data = try JSONEncoder().encode(rows)
                try data.write(to: url, options: [.atomic, .completeFileProtectionUnlessOpen])
                // Keep the log out of iCloud/iTunes backups, same as writeProtectedList() does for
                // the ignore/watch lists. File protection guards a SEIZED phone; it does nothing
                // about a backup copy sitting in someone else's cloud, and this file is MACs +
                // phone GPS + timestamps. Re-applied after EVERY write on purpose: .atomic swaps in
                // a brand-new file, so the flag can't survive a checkpoint - which also means an
                // already-written log picks the exclusion up on its next checkpoint, no migration.
                var u = url
                var v = URLResourceValues()
                v.isExcludedFromBackup = true
                try? u.setResourceValues(v)
                ok = true
            } catch {
                ok = false
            }
            // Always back on main, completion or not: the in-flight count and the saved revision
            // are main-confined like the store. persistQueue is serial, so these land in order.
            DispatchQueue.main.async {
                if let self {
                    self.persistWritesInFlight -= 1
                    if ok { self.savedStoreRevision = revision }
                }
                completion?(ok)
            }
        }
    }

    /// Write-ahead checkpoint for the replay path: persist the store, THEN advance the on-disk
    /// resume cursor, and only if the write actually landed. lastSeq is UserDefaults (class C,
    /// writes fine while locked) but the store is a protected file, so committing the cursor
    /// first meant a locked write could fail while the board was told it had nothing pending:
    /// the records were then gone from disk, gone from the board, and reclaimed by auto-wipe.
    /// The cursor is captured at snapshot time, or we'd advance past rows that arrived during
    /// the async encode. On failure lastSeq stays put; the board re-sends and filing is
    /// idempotent by id, so a re-drain costs a little radio and nothing else.
    ///
    /// `adoptsGeneration`: may this checkpoint make a CHANGED generation durable? Every caller
    /// runs only after this drain's begin sentinel (historyEnvelopeAuthorizesCheckpoint), which is
    /// the board naming the generation. The mid-drain checkpoint adopts it, so a disconnect partway
    /// through a first sync or a post-Clear drain resumes from the cursor instead of the ring
    /// floor. That is safe for the same write-ahead reason as the same-generation path: lastGoodSeq
    /// only advances contiguously, it is captured before the snapshot, and the tuple is written only
    /// after that snapshot landed, so it never names a row the file lacks. handleHistEnd adopts only
    /// on a complete drain; at the retry cap (deferIncomplete) it keeps the old tuple unless a
    /// mid-drain checkpoint already adopted the generation. Android twin: checkpointHistory in
    /// AcabBleManager.kt, the same adoption at the same two sites.
    private func checkpointHistory(adoptsGeneration: Bool) {
        let cursor = lastGoodSeq
        let generation = activeLogGeneration
        let cursorEpoch = replayCursorEpoch
        persistDetections { [weak self] saved in
            guard let self, saved, cursorEpoch == self.replayCursorEpoch,
                  generation == self.activeLogGeneration else { return }
            let persisted = self.persistedReplayCursor()
            if generation != persisted.generation {
                guard adoptsGeneration, generation != 0 else { return }
            } else if cursor <= persisted.seq {
                return
            }
            self.persistReplayCursor(seq: cursor, generation: generation)
        }
    }

    /// A checkpoint's encode + disk write is still on persistQueue. Rather than queue a second
    /// whole-store encode behind it, the mid-drain checkpoint skips (the drain's end checkpoints
    /// again) and the live checkpoint re-arms (liveCheckpointDelay); the drain's end and the
    /// disconnect and background checkpoints never skip.
    private var checkpointInFlight: Bool { persistWritesInFlight > 0 }

    // Live-path disk checkpoint. The board only buffers while we're AWAY (it skips the buffer
    // entirely while a client is connected), so during a connected drive RAM is the only copy of
    // the session: not on the board, not on disk. A jetsam, a swipe-away or a reboot took the
    // whole drive with it. persistDetections() re-encodes the entire store (up to liveFeedCap
    // rows, a few MB), so this cannot run per detection at an airport-density notify rate. 30 s
    // bounds the exposure to well under a minute while keeping the write rate in the same order
    // as the replay path's every-200-records batch. The tail is covered by the disconnect and
    // background checkpoints, which is where a kill actually happens.
    private var liveCheckpointTimer: Timer?
    private var lastLiveCheckpoint = Date.distantPast
    private let liveCheckpointInterval: TimeInterval = 30

    private func scheduleLiveCheckpoint() {
        guard liveCheckpointTimer == nil else { return }   // a trailing checkpoint is already queued
        guard let delay = liveCheckpointDelay(elapsed: Date().timeIntervalSince(lastLiveCheckpoint),
                                              interval: liveCheckpointInterval,
                                              writeInFlight: checkpointInFlight) else {
            checkpointLive()
            return
        }
        // Not due yet, or due while a write is in flight: decide again when the timer fires.
        liveCheckpointTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            self?.liveCheckpointTimer = nil
            self?.scheduleLiveCheckpoint()
        }
    }

    /// The background-time assertion the didEnterBackground checkpoint holds until its write
    /// reports back (or iOS calls the expiration handler). `.invalid` when none is open.
    private var checkpointBackgroundTask = UIBackgroundTaskIdentifier.invalid
    private func endCheckpointBackgroundTask() {
        guard checkpointBackgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(checkpointBackgroundTask)
        checkpointBackgroundTask = .invalid
    }
    #if targetEnvironment(macCatalyst)

    /// The Dock badge: the rows the Log counts as new (its "new · N" with no filter). None in
    /// sample data, and none while no seen watermark exists yet (a new install): every row then
    /// reads as new, and the Log's first ordinary open marks them all seen (seedSeenWatermarkOnce).
    /// A View New visit before that shows them as new while the badge stays 0, until the Log is
    /// left. Sent only on a change, as publishDetections runs about 3 times a second. Without
    /// notification permission the Dock shows nothing; no prompt is added for it.
    private func macUpdateDockBadge() {
        let count = demoMode || seenWatermark == nil
            ? 0 : logDetections.reduce(0) { (n: Int, d: Detection) in isUnseen(d) ? n + 1 : n }
        guard count != macDockBadgeSent else { return }
        macDockBadgeSent = count
        UNUserNotificationCenter.current().setBadgeCount(count, withCompletionHandler: nil)
    }

    /// The Mac quits as soon as willTerminate returns, 13-27 ms after didEnterBackground started
    /// the checkpoint (macOS 27.2, measured 2026-12-09), and the background task does not hold
    /// it open. So wait, capped, for that write to land, then take the number off the Dock.
    /// Never wait for a completion that hops to main: this blocks main.
    private func macBeforeQuit() {
        // Write what the last write does not hold: rows since its snapshot, taken at the hide for
        // a quit while hidden or minimized, or in didEnterBackground a moment ago. Also retries a
        // write that failed. Does nothing when the file already holds this store, in sample data,
        // or while a load or a Clear is pending.
        if persistWritesInFlight == 0 || storeRevision != macEnqueuedRevision { checkpointLive() }
        let waited = Date()
        if persistWritesInFlight > 0 {
            let landed = DispatchSemaphore(value: 0)
            // The queue is serial, so this runs once the write is done. The higher QoS lifts the
            // utility queue meanwhile.
            persistQueue.async(qos: .userInitiated, flags: .enforceQoS) { landed.signal() }
            _ = landed.wait(timeout: .now() + 5)
            BLETrace.log("quit waited \(Int(Date().timeIntervalSince(waited) * 1000)) ms for the log")
        }
        macDockBadgeSent = 0
        let cleared = DispatchSemaphore(value: 0)
        UNUserNotificationCenter.current().setBadgeCount(0) { (_: Error?) in cleared.signal() }
        _ = cleared.wait(timeout: .now() + 0.5)
    }
    #endif

    /// Checkpoint the live session now. Safe to call from the teardown paths: the empty-store
    /// and demo guards in persistDetections() keep it from destroying anything. `completion` is
    /// persistDetections' (main thread, whether the store is on disk).
    private func checkpointLive(completion: ((Bool) -> Void)? = nil) {
        liveCheckpointTimer?.invalidate()
        liveCheckpointTimer = nil
        lastLiveCheckpoint = Date()
        persistDetections(completion: completion)
    }

    /// Per-row tolerant wrapper for the load path. Decoding the store as a plain `[StoredRow]`
    /// is all-or-nothing: ONE row the current build can't parse (a record written by a newer
    /// app that changed a field's shape, or a row corrupted by a kill mid-write) threw, `try?`
    /// swallowed it, and the WHOLE saved history blanked. This never throws, so a bad element
    /// costs exactly that element and the outer array decode always completes.
    private struct LenientStoredRow: Decodable {
        let row: StoredRow?
        init(from decoder: Decoder) throws { row = try? StoredRow(from: decoder) }
    }

    private func loadPersistedDetections() {
        // A durable Clear tombstone outranks whatever bytes remain at this path. Launch attempts its
        // deletion before reaching here; if that failed, do not even enqueue a decode. Foregrounding
        // retries, and exitDemo's reload observes the same gate.
        guard persistedDetectionLoadAllowed(
            clearPending: persistedDetectionClearTombstone.isPending
        ) else { return }
        let loadToken = persistedDetectionLoadGate.beginLoad()
        persistedLoadPendingToken = loadToken   // checkpoints wait for this load (persistDetections)
        // Decode + sort OFF the main thread, then populate the store back ON it. The file holds about
        // liveFeedCap (5000) rows / ~5MB (a checkpoint can overshoot until the next publish; see
        // NO CAP HERE below), so doing this inline in init() on the main thread is a
        // launch-watchdog (0x8badf00d) risk on a full log - Android already runs it off-main. CB is
        // created queue: nil (every callback lands on main), so applying the rows back on main keeps
        // store access main-confined and needs no locks. Routed through persistQueue so a load can't
        // race a checkpoint write of the same file. exitDemo() re-runs this after clearing the tour.
        persistQueue.async { [weak self] in
            guard let self else { return }
            #if targetEnvironment(macCatalyst)
            // The screen can lock between the launch check and this read, and exitDemo's reload
            // makes no check of its own. An unreadable file is not a missing one: leave the load
            // barrier up (no finishPersistedLoad), so no checkpoint replaces the file, and run the
            // whole load again once the files open.
            guard self.protectedFilesReadable() else {
                DispatchQueue.main.async {
                    self.protectedFilesLoaded = false
                    self.scheduleProtectedLoadRetry()
                }
                return
            }
            #endif
            guard let url = self.persistURL, let data = try? Data(contentsOf: url) else {
                // No file (a fresh install), or a read that failed outright (a decode failure is
                // the arm below): nothing will land, so the store is all there is and checkpoints
                // may go ahead.
                DispatchQueue.main.async { self.finishPersistedLoad(loadToken) }
                return
            }
            guard let decoded = try? JSONDecoder().decode([LenientStoredRow].self, from: data)
            else {
                // Present but not a row array at all (a bad row alone is skipped below, not this).
                // This used to start fresh with the file left in place, and the next checkpoint
                // overwrote it: evidence destroyed in silence. Move it aside instead, on this
                // serial queue so no checkpoint lands in between, and say so once. A failed rename
                // leaves the file and raises nothing, as does a token staled meanwhile (a Clear,
                // which by then deleted the kept file, or a newer load). The barrier always lowers.
                // TWIN: the setAsideUnreadableLog arm of Android loadPersistedDetections.
                let kept = setAsideUnreadableLog(url, now: Date())
                DispatchQueue.main.async {
                    if kept != nil, self.persistedDetectionLoadGate.accepts(loadToken) {
                        self.unreadableLogNotice = BLEManager.unreadableLogNoticeText
                    }
                    self.finishPersistedLoad(loadToken)
                }
                return
            }
            let rows = decoded.compactMap(\.row)
            #if DEBUG
            // Skipped rows signal the on-disk shape drifted; surface the count (DEBUG only).
            let skipped = decoded.count - rows.count
            if skipped > 0 {
                print("[ACAB-store] skipped \(skipped) unreadable row(s) of \(decoded.count); kept \(rows.count)")
            }
            #endif
            // NO CAP HERE. A checkpoint can hold a few rows past liveFeedCap (it snapshots the store
            // between an ingest and the coalesced publish), and applyLoadedRows ends in
            // publishDetections, whose storeEvictionVictims is the one owner of which rows go. This
            // used to cut the file with a second copy of the old rule, which drifted from it: it
            // dropped watched rows before older unwatched ones.
            let newest = rows.sorted { ($0.lastSeen ?? .distantPast) > ($1.lastSeen ?? .distantPast) }
            DispatchQueue.main.async {
                defer { self.finishPersistedLoad(loadToken) }   // every arm, after the rows land
                guard self.persistedDetectionLoadGate.accepts(loadToken),
                      persistedDetectionLoadAllowed(
                        clearPending: self.persistedDetectionClearTombstone.isPending
                      ) else { return }
                self.applyLoadedRows(newest)
            }
        }
    }

    /// Lift the load barrier `token` raised (a no-op when a newer load owns it), then run the one
    /// checkpoint it refused, against the now-complete store. MAIN THREAD.
    private func finishPersistedLoad(_ token: UInt64) {
        guard persistedLoadPendingToken == token else { return }
        persistedLoadPendingToken = nil
        guard checkpointRefusedDuringLoad else { return }
        checkpointRefusedDuringLoad = false
        checkpointLive()
    }

    #if DEBUG
    /// Load-barrier hooks for PersistenceSafetyTests. `testCheckpointEmptyStore` runs a real
    /// persistDetections ONLY while the store is empty, so with the barrier working it is refused
    /// and with the barrier broken it stops at the empty-store guard: no test can write the host
    /// app's log through it. Right after init(defaults:) the store is empty and the launch load has
    /// not landed (it hops through persistQueue and back to main).
    var testPersistedLoadPending: Bool { persistedLoadPendingToken != nil }
    var testCheckpointRefusedDuringLoad: Bool { checkpointRefusedDuringLoad }
    func testCheckpointEmptyStore(completion: @escaping (Bool?) -> Void) {
        guard store.isEmpty else { completion(nil); return }
        persistDetections { completion($0) }
    }
    #endif

    /// Checkpoint-boundary twin of the wire-side `at` clamp in Detection.init(from:). A file
    /// written by a build BEFORE that clamp can carry a poisoned Date (the wire `at` was decoded
    /// unchecked and checkpointed), and StoredRow's own Date fields never pass through
    /// Detection.init(from:), so the load path must guard them itself or the poisoned stamp
    /// reaches the same trapping Int conversions the wire clamp exists to protect.
    private static func sanitizedStoredDate(_ d: Date?) -> Date? {
        guard let d else { return nil }
        let t = d.timeIntervalSince1970
        return t.isFinite && (0...4_294_967_295).contains(t) ? d : nil
    }

    /// Populate the store from a decoded, recency-sorted batch; the closing publishDetections
    /// applies the cap. MAIN THREAD only (the store
    /// is main-confined; CB runs queue: nil). Split out of loadPersistedDetections so the heavy
    /// decode + sort can run off-main without moving store access off it.
    private func applyLoadedRows(_ newest: [StoredRow]) {
        // A load landing mid-tour must not inject real history into the sample store; exitDemo()
        // re-runs the load once the tour ends, so skipping here loses nothing.
        guard !demoMode else { return }
        for r in newest {
            let d = r.detection
            // Fresh live ingest (a connect inside the ~1s load window) wins for the ROW and its
            // timestamps. The persisted observer-coordinate/RSSI pair still competes below: it
            // can be the only location we have, or stronger than the packet that won this race.
            // Skipping that pair with the row lost strongest-across-relaunch exactly when startup
            // happened to be fast enough to hear the board before disk decode finished.
            if store[d.id] != nil {
                restoreObserverPin(from: r)
                continue
            }
            store[d.id] = d
            // Clamped, not raw: see sanitizedStoredDate. A poisoned stamp is dropped entirely,
            // which degrades the row to "time unknown" instead of a crash-on-open.
            let rowFirstSeen = Self.sanitizedStoredDate(r.firstSeen)
            if let f = rowFirstSeen { firstSeenAt[d.id] = f }
            if let l = Self.sanitizedStoredDate(r.lastSeen) { lastSeen[d.id] = l }
            if let b = r.timeBasis, let s = Self.sanitizedStoredDate(r.basisStamp) {
                histBasis[d.id] = HistoryStamp(stamp: s, boot: r.basisBoot, seq: r.basisSeq ?? 0, basis: b)
            } else if d.offline, let f = rowFirstSeen, !isApproxTime(f) {
                // A row checkpointed before TimeBasis existed carries no basis, and leaving
                // histBasis empty makes timeBasis(for:) fall through isApproxTime to .exact,
                // labelling a board-derived time as a phone-clock measurement. Its instant IS real
                // (the board reconstructed it from an uptime anchor), but its error bar was never
                // written down, so call it reconstructed and let the precision widen with age: an
                // old row gets a deliberately wide bar rather than a fabricated tight one.
                // Mirrors the Android reload, which already covers this boundary. Live rows are
                // untouched, they are not offline.
                // The !isApproxTime guard is the axis test that keeps this honest: a pre-basis
                // APPROX row carries only the seq-derived pseudo stamp (no instant was ever
                // reconstructed for it), and calling THAT reconstructed would export a confident
                // near-epoch date with time_basis=reconstructed in the evidence CSV - the exact
                // fabricated timestamp this model exists to prevent. Left basis-less, it falls
                // through isApproxTime to .unknown, which the CSV correctly blanks.
                histBasis[d.id] = HistoryStamp(stamp: f, boot: d.bootCount, seq: d.seq ?? 0,
                                               basis: .reconstructed(precisionSec: reconstructedPrecision(at: f)))
            }
            // Rebuild the cross-session boot anchors off the reloaded log, so a drain in THIS
            // session can bracket against boots anchored in an earlier one. Reconstructed rows
            // only: their stamp is the board-resolved instant (never rekeyed), which is exactly
            // what an anchor is. Matches the Android reload's bootMinAt/bootMaxAt rebuild.
            if let h = histBasis[d.id], case .reconstructed = h.basis, let boot = h.boot {
                let span = histAnchoredBoots[boot]
                histAnchoredBoots[boot] = (min: min(span?.min ?? h.stamp, h.stamp),
                                           max: max(span?.max ?? h.stamp, h.stamp))
            }
            restoreObserverPin(from: r)
        }
        publishDetections()
    }

    /// Merge the spatial half of a checkpoint independently from its row/timestamp half. This is
    /// also used for the rare startup race where a live row already occupies the id, which is why
    /// no arm replaces a held pin it does not outrank. The whole decision (a saved pair only with
    /// its saved peak, otherwise the row's own wire coordinate, `gage` and replay flag) is the
    /// pure `checkpointObserverPin`; this only writes its result, so a live row whose stale fix the
    /// ingest refused comes back pinless, as it was before the relaunch.
    /// Then the iOS-only legacy step: a row that carries a shipped peakless pair keeps it in
    /// `legacyObserverPair`, for the checkpoint write-back and the standard export only, exactly as
    /// the pure `legacyObserverPairToKeep` returns, whether or not the row also ends up pinned.
    /// The write is additive on purpose: the kept pair leaves only with the row (evictKey and the
    /// wholesale clears), never because a restore of the same id carried none.
    /// Android has no shipped pair, so its load has no step.
    /// TWIN: the checkpoint pin in Android loadPersistedDetections.
    private func restoreObserverPin(from row: StoredRow) {
        let d = row.detection
        if let pin = checkpointObserverPin(
            type: d.type, pairLat: row.lat, pairLon: row.lon, peak: row.bestRssi,
            wire: d.coordinate, rssi: d.rssi, gpsAgeSec: d.gpsAgeSec, replayed: d.isHistory,
            existingCoordinate: capturedLoc[d.id], existingRSSI: bestRssi[d.id]) {
            capturedLoc[d.id] = pin.coordinate
            bestRssi[d.id] = pin.rssi
        }
        if let kept = legacyObserverPairToKeep(
            pairLat: row.lat, pairLon: row.lon, pairHasPeak: row.bestRssi != nil,
            keptLat: row.keptLat, keptLon: row.keptLon) {
            legacyObserverPair[d.id] = kept
        }
    }

    #if DEBUG
    /// Regression hooks for the kept legacy pair, whose wiring lives only in private tables. They
    /// touch no disk, publish nothing and schedule no checkpoint, so a hosted test cannot rewrite
    /// the host app's saved log. `testRestoreCheckpointRow` files one row's detection and spatial
    /// half the way applyLoadedRows does, without its dates or its publish.
    /// `testConsiderObserverPin` offers one ranked located sample the way the ingest does.
    /// `testObserverPairState` reads the kept pair, and every spatial field the next checkpoint
    /// would store for the id through `checkpointRow(for:)`, the builder persistDetections maps,
    /// so a test can feed that stored shape straight back into `testRestoreCheckpointRow`.
    func testRestoreCheckpointRow(_ d: Detection, lat: Double?, lon: Double?, peak: Int?,
                                  keptLat: Double? = nil, keptLon: Double? = nil) {
        store[d.id] = d
        restoreObserverPin(from: StoredRow(detection: d, firstSeen: nil, lastSeen: nil,
                                           lat: lat, lon: lon, bestRssi: peak,
                                           keptLat: keptLat, keptLon: keptLon, timeBasis: nil,
                                           basisStamp: nil, basisBoot: nil, basisSeq: nil))
    }

    func testConsiderObserverPin(for id: String, coordinate: CLLocationCoordinate2D, rssi: Int) {
        considerObserverPin(for: id, coordinate: coordinate, rssi: rssi)
    }

    func testObserverPairState(for id: String)
        -> (legacyPair: CLLocationCoordinate2D?,
            stored: (lat: Double?, lon: Double?, peak: Int?,
                     keptLat: Double?, keptLon: Double?))? {
        guard let d = store[id] else { return nil }
        let row = checkpointRow(for: d)
        return (legacyObserverPair[id],
                (row.lat, row.lon, row.bestRssi, row.keptLat, row.keptLon))
    }
    #endif

    /// Serialize with every checkpoint AND wait for a confirmed outcome. A pre-clear checkpoint may
    /// already own persistQueue and atomically replace the file after its snapshot was taken; sync
    /// puts deletion after that write and prevents Clear from returning while only a best-effort
    /// block is queued. This method is main-thread-only at all call sites.
    private func deletePersistedDetectionsSynchronously() -> Bool {
        guard let url = persistURL else { return false }
        // The set-aside unreadable logs go with the file (deletePersistedLogFiles).
        return persistQueue.sync { deletePersistedLogFiles(url) }
    }

    /// Resolve a durable Clear intent on the real store. Called at the tap, before launch loading,
    /// and on every foreground. The tombstone survives every failure/process-death boundary and is
    /// retired only after confirmed absence; a failed retirement remains pending too.
    @discardableResult
    private func retryPendingDetectionClear(
        checkpointCurrentStoreOnSuccess: Bool = false
    ) -> Bool {
        guard persistedDetectionClearTombstone.isPending else { return true }
        persistedDetectionLoadGate.invalidate()
        guard deletePersistedDetectionsSynchronously(),
              persistedDetectionClearTombstone.retire() else { return false }
        // Rows captured AFTER a failed clear were deliberately held in memory while the tombstone
        // owned the path. Once the old file is gone, a foreground retry may safely seal them.
        if checkpointCurrentStoreOnSuccess, !demoMode, !store.isEmpty { checkpointLive() }
        return true
    }

    // MARK: - Decoding

    // Hot path: every detection notify from the board lands here. This carries both
    // live detections and, during a buffer drain, replayed history records plus a
    // closing sentinel.
    // The drain sentinels carry `hist` as a STRING, so their compact JSON always contains the
    // `"hist":"` byte sequence; live + history records (hist as a bool) never do. Byte-scan for
    // it before paying for a JSONSerialization pass on every notify.
    private static let histStringMarker = Data("\"hist\":\"".utf8)

    private func ingestDetection(_ data: Data) {
        // The drain brackets its records with sentinels: {"hist":"begin","n":N} up front (so we
        // can show a determinate "X of N"), and {"hist":"end","n":N} to verify the count. Both
        // carry `hist` as a STRING (live/history records use a bool), so catch those first. The
        // byte-scan prefilter keeps JSONSerialization off the hot path for the common record case.
        if data.range(of: Self.histStringMarker) != nil,
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let phase = obj["hist"] as? String {
            if phase == "begin" {
                histBeginSeen = true
                // Clamp to the uint32 wire range: n and the derived arithmetic (promised -
                // expected in handleHistEnd) must stay overflow-safe against an impostor board
                // sending Int.max/Int.min.
                offlineSyncTotal = min(4_294_967_295, max(0, (obj["n"] as? Int) ?? 0))
                if offlineSyncTotal > 0 { syncingOfflineLog = true }   // a real replay is starting
                // "from" is the first sequence in this drain; "gen" is the board's unpredictable
                // record-generation token. A changed generation gives every numeric sequence a
                // new meaning, even when from is ABOVE the old cursor, so rebase to from-1 and do
                // not make the new tuple durable until the detection store checkpoint lands.
                // Older firmware omits gen; its downward-from fallback remains supported.
                // Read the original JSON numeric token, not Foundation's rounded NSNumber: a
                // precision-hidden fraction such as 1.0000000000000000001 is not an integer cursor.
                let from = Detection.exactWireUInt32(forKey: "from", in: data)
                let generation = Detection.exactWireUInt32(forKey: "gen", in: data)
                let rebased = from.flatMap { $0 >= 1 ? $0 - 1 : nil } ?? 0
                if obj.keys.contains("gen"), generation == nil || generation == 0 {
                    activeLogGeneration = 0
                    replayCursorEpoch &+= 1
                    lastGoodSeq = rebased
                    histHighestSeq = rebased
                } else if let generation, generation > 0, generation != activeLogGeneration {
                    // A wipe gives numeric seqs a new meaning even if this fresh generation has
                    // already grown beyond the old cursor. Keep the rebase in memory until the
                    // store checkpoint lands; a crash leaves the persisted generation mismatched
                    // and firmware safely offers the full window again.
                    replayCursorEpoch &+= 1
                    activeLogGeneration = generation
                    lastGoodSeq = rebased
                    histHighestSeq = rebased
                } else if let from, from >= 1, rebased < lastGoodSeq {
                    replayCursorEpoch &+= 1
                    lastGoodSeq = rebased
                    histHighestSeq = rebased   // clean-end cursor advances to this; must drop too
                    lastSeq = rebased          // legacy firmware has no generation to reject stale syncs
                }
            } else if phase == "end" {
                // Same uint32 clamp as begin: keeps promised - expected inside safe Int range.
                handleHistEnd(expected: min(4_294_967_295, max(0, (obj["n"] as? Int) ?? histReceived)))
            }
            return
        }

        guard let d = try? Detection.decodeWireJSON(data) else {
            // Undecodable record - a garbled/truncated frame. (Unknown wire TYPES no longer land
            // here: Detection files them as .unknown rows now.) During a buffer drain it must
            // STILL run the drain bookkeeping: the board's end sentinel counts every record it
            // sent, so exiting before the count left histReceived short and handleHistEnd burned
            // its full histResyncCap budget re-requesting a tail that can never decode, on every
            // reconnect, for the life of the buffer. Pull just the bits the bookkeeping needs
            // off the raw frame; live frames keep the plain drop.
            // THE SECOND DECODE BOUNDARY for `seq`, and it clamps exactly like the first one
            // (Detection.decodeWireJSON): exact raw numeric lexeme for the wire type, then drop the
            // firmware's own empty-slot sentinels 0 and 0xFFFFFFFF, which det_log.cpp's
            // slotValid() rejects so a genuine board can never send either. A garbled frame is
            // the ONE frame an impostor gets to choose the bytes of, so the boundary that reads
            // it raw must not be the softer of the two: an accepted 0xFFFFFFFF rides
            // histHighestSeq into lastGoodSeq, gets checkpointed into `acab.lastSeq`, and then
            // traps the next record on lastGoodSeq + 1 - a crash that survives relaunch because
            // the poison is on disk. The record is still received and still counted toward the
            // drain tally; it just moves no cursor. Android twin: Detection.fromJson's seq clamp
            // in Models.kt, whose "no seq" sentinel is 0 rather than nil.
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               (obj["hist"] as? Bool) == true {
                recordHistoryProgress(seq: Detection.exactWireUInt32(forKey: "seq", in: data)
                    .flatMap { $0 == 0 || $0 == UInt32.max ? nil : $0 })
                schedulePublish()   // the syncing pill's count still climbs, at the coalesced rate
            }
            return
        }
        // The set lookups isIgnored and isWatched make, on the strings Detection already stored at
        // decode, so a busy feed does not build a String per packet. By address or by id:
        // isListed(in:). The gate IS the projection rule (activeProjectionIncludes), so a current
        // star outranks a current mute here as it does in the Log and on the Map: the two lists are
        // kept exclusive, but a row starred by its id can still sit under a rule on its address,
        // and dropping its frames here left a row the Log showed watched with no sightings and no
        // alerts. TWIN: managedIndexSaysMuted in AcabBleManager.kt.
        if !d.isHistory,
           !activeProjectionIncludes(d, watched: watchedMacSet, activeIgnored: activeIgnoredMacSet) {
            // Muted: a live frame files nothing and alerts on nothing. A replayed HISTORY record
            // is filed like any other (history never alerts). The board buffered it while the
            // phone was away, so no timed or place rule was in force then, and a record buffered
            // before the mute existed is history the user keeps ("Existing log history is kept").
            // publishDetections still hides the row from active surfaces while the rule holds;
            // logDetections keeps it. ingestHistory also runs the drain bookkeeping, which must
            // see EVERY replayed record or the gap retry re-requests the same tail forever.
            // TWIN: Android AcabBleManager.fileHistory.
            return
        }

        let firstTime = store[d.id] == nil
        storeRevision &+= 1   // every path below may change what a checkpoint stores (see storeRevision)

        // The sparkline keeps every sample independently of whether it carried a location. The
        // closest-approach peak below must never read this history as its baseline: an unlocated
        // loud sample cannot disqualify a later located one.
        var h = rssiHistory[d.id] ?? []
        h.append(d.rssi); if h.count > 48 { h.removeFirst(h.count - 48) }  // keep the last 48
        rssiHistory[d.id] = h

        if d.isHistory {
            // Replayed buffered record: file it with its original time, no alert.
            ingestHistory(d, firstTime: firstTime)
        } else {
            // One clock read names this live sighting everywhere. Stop deliberately pairs ledger
            // row, lastSeen, and observer fix at this exact instant; separate Date() calls can
            // straddle a millisecond boundary and erase a valid capture-local fix.
            let observedAt = Date()
            if firstTime { firstSeenAt[d.id] = observedAt }
            // Prefer the phone's current CoreLocation fix. A live non-drone wire coordinate is
            // also an observer/detector fix and remains a valid paired fallback when CoreLocation
            // is unavailable here; a drone's wire coordinate is the AIRCRAFT and must never enter
            // capturedLoc. History takes its own separate path in ingestHistory below.
            let wireObserverCoord = d.type != .drone
                && liveWireObserverFixIsCurrent(gpsAgeSec: d.gpsAgeSec) ? d.coordinate : nil
            let observerCoord = freshCoord ?? wireObserverCoord
            if let coord = observerCoord {
                // Acquire an observer fix for every type. Once one exists, keep refining it for
                // non-drones (whose wire coordinate is also the detector) and for vendor-only /
                // positionless drones whose map pin needs the observer fallback. A Remote ID
                // aircraft with its own position continues to map there; its observer coordinate
                // remains separately available for export without chasing an unrelated RSSI.
                if capturedLoc[d.id] == nil || d.type != .drone || d.coordinate == nil {
                    considerObserverPin(for: d.id, coordinate: coord, rssi: d.rssi)
                }
            }
            store[d.id] = d
            lastSeen[d.id] = observedAt
            recordContributionObservation(d, observedAt: observedAt,
                                           observerLocation: freshCoord)
        }

        if d.type == .drone, let c = d.coordinate {       // grow the drone's flight path
            var t = trackHistory[d.id] ?? []
            if t.last?.latitude != c.latitude || t.last?.longitude != c.longitude {
                t.append(c); if t.count > 60 { t.removeFirst(t.count - 60) }
                trackHistory[d.id] = t
            }
        }
        // Tracker breadcrumb: drop a crumb of the PHONE's position while a separated tracker
        // (with-owner tags are hushed upstream) stays with us. LIVE only - a replayed record's
        // "now" position is meaningless. Gated so a parked phone doesn't pile crumbs on one spot:
        // at least 60 s since the last crumb AND at least 25 m of real movement from it. Capped at
        // 120, oldest dropped, session-only like trackHistory.
        if !d.isHistory, d.type == .tracker, let coord = freshCoord {
            let now = Date()
            let farEnough = crumbHistory[d.id]?.last.map {
                CLLocation(latitude: $0.latitude, longitude: $0.longitude)
                    .distance(from: CLLocation(latitude: coord.latitude, longitude: coord.longitude)) >= 25
            } ?? true
            let longEnough = lastCrumbAt[d.id].map { now.timeIntervalSince($0) >= 60 } ?? true
            if farEnough, longEnough {
                var c = crumbHistory[d.id] ?? []
                c.append(coord); if c.count > 120 { c.removeFirst(c.count - 120) }
                crumbHistory[d.id] = c
                lastCrumbAt[d.id] = now
                // Only when absent, so this stays the START of the window rather than tracking the
                // latest crumb. Set here and nowhere else: the follow scorer's duration is only
                // honest if its opening stamp is the moment a crumb actually landed.
                // Known limit, stated rather than hidden: the 120 cap above can drop the crumb this
                // stamp names (120 crumbs at 60 s minimum spacing is a run over two hours long), and
                // the stamp is deliberately NOT advanced with it. Erring long here only ever makes
                // the mean-gap test stricter and the run look older, both of which under-claim.
                if firstCrumbAt[d.id] == nil { firstCrumbAt[d.id] = now }
            }
        }
        schedulePublish()   // coalesced: a Desert-mode firehose updates the feed a few Hz, not per-record
        // (Replayed-history persistence is BATCHED in ingestHistory + handleHistEnd, NOT per record:
        // a full-store disk write on every one of thousands of replayed records jams the main thread.
        // Live rows get their own, slower checkpoint: the board does not buffer while we're
        // connected, so nothing else is holding this session.)
        if !d.isHistory { scheduleLiveCheckpoint() }
        // Live sightings buzz, past their per-device cooldown; replayed history never does.
        // `hapticDue` RECORDS, so it stays LAST: the cheap gates short-circuit ahead of it, so a
        // buzz they suppress never starts a cooldown. There is no Focus gate on iPhone: Apple scopes
        // Focus status (INFocusStatusCenter) to communication apps, and on 2026-09-18 an iOS 27
        // phone read isFocused false through 300+ readings with a Focus on, although the build
        // carried the Communication Notifications entitlement, Focus access was granted, Share
        // Focus Status was on and the app was not in that Focus's allowed list. Android's twin
        // gate, AcabBleManager.focusSuppressed, reads Do Not Disturb, which needs no capability.
        // A place rule waiting for a usable fix still holds back both phone alerts (the row above
        // was filed and shows): see placeRuleSuppressesAlerts.
        // The same rule as the gate above, over the alert set: a current star outranks it.
        let alertsHeld = !activeProjectionIncludes(d, watched: watchedMacSet,
                                                   activeIgnored: alertSuppressedMacSet)
        if !d.isHistory, !alertsHeld, alertMode == .vibrate, hapticDue(d.alertKey) { alertHaptic(for: d.type) }
        // Phone notification, per category, opt-in. Deliberately INDEPENDENT of alertMode: that
        // governs the board's buzzer, and choosing a silent board is not the same as choosing a
        // silent phone. Ignored devices never reach here (dropped above), so one cannot notify,
        // and neither can a row listed in alertSuppressedMacSet.
        //
        // NOT gated on `firstTime`, deliberately. `firstTime` is `store[d.id] == nil`, and the store
        // is PERSISTED across launches, so a device seen in any previous session was never first
        // again and could never notify. The notifier owns the dedup via its per-device cooldown,
        // which is what the settings copy actually promises.
        if !d.isHistory, !alertsHeld, DetectionNotifier.anyEnabled {
            // isWatched(d), the row and not its MAC: a star on a drone or body cam is stored
            // under its id key (Detection.isListed(in:)). TWIN: Android fileLive.
            notifier.notifyIfNeeded(d, watched: isWatched(d), redact: settingsRedactLockScreen)
        }
        // Drive mode: push the live count to the Dynamic Island / Lock Screen. History never
        // updates. A brand-new device escalates (immediate), but only for the categories that
        // change what the activity shows (the six counter buckets - Desert-mode .nearbyDevice and
        // a starred .watched row both fill none, so escalating for them spent the gap on a
        // ContentState nothing had changed; network cameras have had a bucket since 2026-07-31,
        // when the columns became toggle-driven) and
        // at most one escalation per escalateMinGap: everything else rides the controller's
        // coalescer, so the counts still land within its window.
        if !d.isHistory {
            if driveModeOn {
                var escalate = false
                if firstTime && d.type.onDriveSurface {
                    escalate = Date().timeIntervalSince(lastEscalatedPush) >= escalateMinGap
                }
                if escalate {
                    lastEscalatedPush = Date()
                    publishDetections()   // an immediate push must carry the fresh bucket counts, not the coalesced ones
                    liveActivity.update(liveState(), escalate: true)
                }
            }
        }
    }

    /// File one replayed buffered record. Uses the record's own timestamp ("at") when
    /// the board knew it; otherwise a synthetic monotonically-DECREASING pseudo-time
    /// derived from seq, so the newest-first sort in publishDetections() leaves history
    /// behind live hits instead of pulling it to "now".
    private func ingestHistory(_ d: Detection, firstTime: Bool) {
        let stamp: Date
        let basis: TimeBasis
        if let at = d.capturedAt {
            stamp = at                       // absolute time the board reconstructed for it
            basis = .reconstructed(precisionSec: reconstructedPrecision(at: at))
            // Remember the boot this proves was anchored, and how far the anchored window
            // reaches, so the boots that were never anchored can be bounded at the end sentinel.
            if let boot = d.bootCount {
                let span = histAnchoredBoots[boot]
                histAnchoredBoots[boot] = (min: min(span?.min ?? at, at), max: max(span?.max ?? at, at))
            }
        } else {
            // approx: the phone never connected during that boot, so the board holds no anchor to
            // date it against. Fabricate a strictly-decreasing ordering key well in the past, and
            // file it as UNKNOWN. resolveBracketedHistory() upgrades it to a real bracket at the
            // end of the drain, once the anchored boots on both sides are known.
            histPseudoTick += 1
            stamp = histPseudoBase.addingTimeInterval(-Double(histPseudoTick))
            basis = .unknown
        }
        // Replay order and timestamp-row selection are independent of closest approach: a genuine
        // non-drone capture coordinate can still improve the pin when this record is older than
        // the row already filed. Never substitute today's phone position for replay - the wire
        // coordinate is the only observer fix that belongs to that historical sighting - and let
        // the `gage` that arrived WITH the coordinate decide which contest it enters, through the
        // pure replayPinContest so the split is pinned by MuteAndNearbyPolicyTests. A fix still
        // inside the live freshness window was current when the board recorded it, so it is an
        // ordinary observer sample and competes on raw RSSI; one already stale at capture is only
        // a floor-ranked fallback (considerStaleObserverPin says why). Both keep the coordinate;
        // only the ranking differs. TWIN: the same `when (replayPinContest(...))` in Android
        // fileHistory.
        if d.type != .drone, let coord = d.coordinate {
            switch replayPinContest(gpsAgeSec: d.gpsAgeSec) {
            case .ranked: considerObserverPin(for: d.id, coordinate: coord, rssi: d.rssi)
            case .floor:  considerStaleObserverPin(for: d.id, coordinate: coord)
            }
        }
        // Don't let a replayed record clobber a fresher live entry or a newer history record for
        // the same id (replayReplacesRow; TWIN: Android fileHistory files through the same rule).
        if firstTime {
            firstSeenAt[d.id] = stamp
            store[d.id] = d
            lastSeen[d.id] = stamp
            noteHistoryBasis(d, stamp: stamp, basis: basis)
        } else if !replayReplacesRow(stamp: stamp, rowLastSeen: lastSeen[d.id]) {
            // keep the newer of the two as the sort key, but make sure the record exists
            if store[d.id] == nil { store[d.id] = d }
            // ...but a buffered record that genuinely PREDATES the stored first-seen has to pull
            // it back, or first-seen ends up order-dependent. A device still present when you
            // reconnect emits a live advert while the drain is still running, so the live record
            // usually wins the race, stamps firstSeenAt at the reconnect moment, and this branch
            // then discarded the earlier record entirely: the row claimed it was first heard when
            // you walked back into range, not when the board actually logged it.
            //
            // The axis guard is what makes this safe, and it is why the naive "stamp < f" version
            // would be a BUG: an unanchored record is stamped histPseudoBase - tick, which sorts
            // below every real capture by construction, so without the guard a pseudo-time would
            // always beat a real first-seen and replace a measured time with a synthetic one.
            // Only compare stamps on the same axis. Mirrors Android's rule in AcabBleManager.
            let prevFirst = firstSeenAt[d.id]
            if prevFirst == nil || (isApproxTime(prevFirst) == isApproxTime(stamp) && stamp < prevFirst!) {
                firstSeenAt[d.id] = stamp
                noteHistoryBasis(d, stamp: stamp, basis: basis)
            }
        } else {
            store[d.id] = d
            lastSeen[d.id] = stamp
            // The basis describes how firstSeenAt was DERIVED, and timeBasis(for:) looks it up by
            // that exact stamp, so it may only be rebound when firstSeenAt itself moves. Rebinding
            // it to this newer record's stamp (which the old code did unconditionally) left
            // histBasis.stamp != firstSeenAt, the lookup guard then missed, and the row fell
            // through to isApproxTime, which sees a real reconstructed date and answers .exact.
            // A second buffered record for the same device therefore silently PROMOTED a
            // reconstructed first-seen to a measured one: the log row lost its RECON tag, the
            // dossier lost the "~" and the +/- note, and the CSV wrote time_basis=exact with an
            // empty precision for a time derived from an uptime counter.
            // It also stranded the reverse case: an id whose first record was unanchored and whose
            // second was anchored stopped being .unknown, so resolveBracketedHistory skipped it and
            // it showed "time unknown" forever instead of getting bracketed.
            if firstSeenAt[d.id] == nil {
                firstSeenAt[d.id] = stamp
                noteHistoryBasis(d, stamp: stamp, basis: basis)
            }
        }

        recordHistoryProgress(d)
    }

    private func noteHistoryBasis(_ d: Detection, stamp: Date, basis: TimeBasis) {
        histBasis[d.id] = HistoryStamp(stamp: stamp, boot: d.bootCount, seq: d.seq ?? 0, basis: basis)
    }

    /// Error bar on a board-reconstructed timestamp, in whole seconds.
    ///
    /// The board resolves a record as anchor.epochUnix - (anchor.atMs - whenMs)/1000, and the
    /// crystal it counted those milliseconds on drifts. We are not told anchor.atMs, so we
    /// approximate the drifting interval as (this sync's epoch push -> the reconstructed time).
    ///
    /// Why that errs WIDE, which is the only acceptable direction for a number read as evidence:
    /// the real drifting interval is (anchorTime - captureTime); ours is (pushTime - captureTime).
    /// Ours is the larger of the two exactly when pushTime >= anchorTime, i.e. when the anchor is
    /// OLDER than or equal to this push. That always holds, because the board writes an anchor at
    /// the moment it receives an epoch push (det_log.cpp detLogSetEpoch), so the newest anchor it
    /// can hold for a record's boot is the one from this very push. Never NEWER than the push.
    /// (An earlier version of this note had the condition backwards, saying "whenever the anchor
    /// is more recent than the push". The conclusion was right and the code was right; only the
    /// stated reason was inverted, and this comment is the sole written justification for the
    /// error bar's direction, so it needs to argue for the direction it actually takes.)
    ///
    /// One term this does NOT yet include: the pushed epoch is whole unix seconds on the wire
    /// (acab_ble_service.cpp takes a uint32), so every anchor is quantized to 1 s. That is inside
    /// the 2 s floor in ReconstructedTime, so it never changes the answer today, but it is a real
    /// term and it would matter if the floor were ever lowered.
    private func reconstructedPrecision(at: Date) -> Int {
        let anchorMoment = syncStartedAt ?? Date()
        return ReconstructedTime.precisionSec(elapsedSec: anchorMoment.timeIntervalSince(at))
    }

    /// Bound the boots the phone never anchored against the boots it did.
    ///
    /// Runs once, at the end sentinel, because a boot's UPPER bound can only come from a boot
    /// replayed AFTER it. The firmware increments and persists gBoot every boot, so boot counters
    /// are monotonic and "an earlier boot" is exactly "a lower boot number".
    ///
    /// Rows left over from an earlier drain are re-checked too: a boot number ordered against
    /// this drain's anchors just as soundly as against its own, so a later sync can tighten a row
    /// that was undateable when it first arrived.
    private func resolveBracketedHistory() {
        let anchoredBoots = histAnchoredBoots.keys.sorted()
        // Group the still-unknown rows by the boot that captured them, then walk each group in
        // seq order so the ordering keys we hand out below stay in capture order.
        var pendingByBoot: [UInt32: [String]] = [:]
        for (id, h) in histBasis where h.basis == .unknown {
            guard let boot = h.boot else { continue }      // pre-"boot" firmware: nothing to order by
            pendingByBoot[boot, default: []].append(id)
        }
        var stillUnknown: [(boot: UInt32, seq: UInt32, id: String)] = []
        for (boot, ids) in pendingByBoot {
            let after  = anchoredBoots.filter { $0 < boot }.compactMap { histAnchoredBoots[$0]?.max }.max()
            // The HIGHEST unanchored boot has no anchored boot above it, so the anchored-boots
            // scan alone always leaves it open-ended ("after X"). But a buffered record was
            // necessarily captured BEFORE we connected to collect it, and syncStartedAt is exactly
            // that moment, so the sync itself is a sound upper bound. Using it turns the weakest,
            // most-recent, most-likely-to-matter bracket from "after X" into "between X and <sync>".
            // Not using a bound we hold understates what is actually known, which in an evidence
            // log is a real loss, not just a cosmetic one.
            let before = anchoredBoots.filter { $0 > boot }.compactMap { histAnchoredBoots[$0]?.min }.min()
                      ?? syncStartedAt
            let ordered = ids.sorted { (histBasis[$0]?.seq ?? 0) < (histBasis[$1]?.seq ?? 0) }
            guard after != nil || before != nil else {
                stillUnknown += ordered.map { (boot: boot, seq: histBasis[$0]?.seq ?? 0, id: $0) }
                continue
            }
            for (i, id) in ordered.enumerated() {
                guard let h = histBasis[id] else { continue }
                let key = orderingKey(index: i, of: ordered.count, after: after, before: before)
                rekey(id, from: h, to: key, basis: .bracketed(after: after, before: before))
            }
        }
        // Rows nothing can bound stay unknown, and stay in the pseudo-time band just above the
        // epoch: with no anchored boot on either side there is no honest place to put them, and
        // the bottom of the log claims the least. Re-key the band anyway so it reads in boot then
        // seq order, because the ingest tick hands out DECREASING stamps and a newest-first list
        // shows that backwards.
        guard !stillUnknown.isEmpty else { return }
        let band = stillUnknown.sorted { ($0.boot, $0.seq) < ($1.boot, $1.seq) }
        for (i, e) in band.enumerated() {
            guard let h = histBasis[e.id] else { continue }
            rekey(e.id, from: h, to: histPseudoBase.addingTimeInterval(-Double(band.count - i)), basis: .unknown)
        }
    }

    /// Move a history row onto a new ordering key. Only the stamps this record actually wrote are
    /// touched: if the live path has since stamped the row, that stamp is a real clock reading and
    /// must survive untouched.
    private func rekey(_ id: String, from h: HistoryStamp, to key: Date, basis: TimeBasis) {
        storeRevision &+= 1   // a re-key with no new record still changes the stored row
        if firstSeenAt[id] == h.stamp { firstSeenAt[id] = key }
        if lastSeen[id] == h.stamp { lastSeen[id] = key }
        histBasis[id] = HistoryStamp(stamp: key, boot: h.boot, seq: h.seq, basis: basis)
    }

    /// A sort position for a bracketed row, and ONLY a sort position. The row renders its range,
    /// never this value, so spreading the group evenly across the bracket claims nothing: it just
    /// keeps the rows contiguous, in capture order, and sitting between the anchored boots that
    /// bound them instead of piled at the unix epoch. One-sided brackets step off their single
    /// bound in milliseconds, which is far below any real gap between boots.
    private func orderingKey(index i: Int, of count: Int, after: Date?, before: Date?) -> Date {
        let step: TimeInterval = 0.001
        switch (after, before) {
        case let (a?, b?):
            let share = Double(i + 1) / Double(count + 1)
            return a.addingTimeInterval(b.timeIntervalSince(a) * share)
        case let (a?, nil):
            return a.addingTimeInterval(step * Double(i + 1))
        case let (nil, b?):
            return b.addingTimeInterval(-step * Double(count - i))
        default:
            return histPseudoBase
        }
    }

    /// How `stamp` on row `id` came to be, for anything that prints or exports a time.
    ///
    /// Asked per STAMP, not per row, because one row can carry both a buffered stamp and a live
    /// one (see HistoryStamp). A stamp we have no history record for was written by the live
    /// path and is a real clock reading, EXCEPT for rows checkpointed by a build that predates
    /// this model: those carry only the near-epoch pseudo stamp, which isApproxTime still
    /// recognises. Mirrors Android's timeBasis().
    func timeBasis(for id: String, stamp: Date?) -> TimeBasis {
        // A nil stamp is not a measured clock reading - it is the absence of one - so it must
        // not come back certified .exact. .unknown is the same answer a near-epoch pseudo stamp
        // gets, and it can only reach a caller that has no time to print in the first place.
        // Android's twin cannot hit this case: its stamps are non-null by type.
        guard let stamp else { return .unknown }
        guard let h = histBasis[id], h.stamp == stamp else {
            return isApproxTime(stamp) ? .unknown : .exact
        }
        return h.basis
    }

    /// The basis on the row's first-sighting stamp, which is the one the log and the export
    /// lead with.
    func timeBasis(for id: String) -> TimeBasis { timeBasis(for: id, stamp: firstSeenAt[id]) }

    /// Drain bookkeeping for ONE replayed record, filed or not. Ignored-MAC records run this
    /// too - they were received, only their filing is filtered - so the count can converge on
    /// the board's end sentinel instead of resyncing forever. Undecodable records go through
    /// the seq-only overload below: received is received, whatever the app made of the bytes.
    private func recordHistoryProgress(_ d: Detection) { recordHistoryProgress(seq: d.seq) }

    private func recordHistoryProgress(seq: UInt32?) {
        histReceived += 1
        // offlineSyncCount (the pill's live count) is mirrored from histReceived inside
        // publishDetections(), i.e. at the coalesced ~3 Hz cadence: a per-record @Published
        // write here defeated the coalescer and re-rendered every mounted tab per record.
        // A record whose begin notify was lost is retained as evidence, but cannot move a cursor
        // whose generation was never established. The fresh-envelope retry re-files it safely.
        if historyEnvelopeAuthorizesCheckpoint(beginSeen: histBeginSeen), let s = seq {
            // Advance the contiguous high-water mark only on an in-order seq (mid-drain
            // checkpoints and the gap retry resume from it), but also remember the highest seq
            // actually RECEIVED: the clean-end cursor advances to that, or a legacy board-side
            // skip/torn slot would pin a full-tail re-replay on every reconnect forever. Current
            // firmware does not skip an over-MTU row: it leaves that row uncommitted and ends the
            // attempt short so it remains eligible for a later retry.
            // `lastGoodSeq < .max` before the + 1: the cursor is restored from UserDefaults on
            // every connect, so an out-of-range value already on disk must not trap arithmetic
            // here. Detection's decoder rejects the 0xFFFFFFFF sentinel, so this guard can only
            // fire on a poisoned stored cursor, and at the ceiling there is no next seq anyway.
            if lastGoodSeq < .max, s == lastGoodSeq + 1 { lastGoodSeq = s }
            if s > histHighestSeq { histHighestSeq = s }
        }
        // Batch the disk write: persisting the whole (up to 5000-row) store on EVERY replayed record
        // jams the main thread on a big drain. Checkpoint every ~200 instead; handleHistEnd does the
        // final persist, and a re-drained record is idempotent by id, so a crash mid-drain loses nothing.
        // The persisted resume cursor rides the SAME checkpoint (see checkpointHistory) so it can
        // never move ahead of the write it depends on; without any mid-drain checkpoint, lastSeq only
        // advances at a clean end and a disconnect partway through a long replay restarts the lot.
        // It adopts a changed generation too (the begin sentinel named it), so that also holds on
        // a first sync with a board and on the drain after a Clear.
        // Mid-drain checkpoint, guarded. Each one re-encodes the WHOLE store, so without a guard a
        // long replay queues N/200 whole-store encodes into a serial queue that cannot keep up, and
        // every pending block retains its own multi-MB rows array. Today's ring is tiny (Desert rows
        // are never buffered, so a 113-minute drive leaves ~74 records and this never even fires),
        // but that is a property of the current data, not of the code. Skip if one is still in
        // flight; handleHistEnd's final checkpoint is the one that has to be complete.
        if historyEnvelopeAuthorizesCheckpoint(beginSeen: histBeginSeen),
           histReceived % 200 == 0, !checkpointInFlight { checkpointHistory(adoptsGeneration: true) }
    }

    /// End-of-drain sentinel. Verify we got every record the board promised; if a seq
    /// gap dropped some, re-issue {sync} from the last contiguous seq to refill - at most
    /// histResyncCap times per connection, because a record the phone can never receive
    /// would otherwise loop the drain forever. At the cap, stop this connection's retry loop but
    /// retain the contiguous cursor so the missing sequence remains eligible on reconnect.
    private func handleHistEnd(expected: Int) {
        let received = histReceived
        let beginSeen = histBeginSeen
        let disposition = historyEndDisposition(
            received: received, expected: expected,
            resyncAttempts: histResyncs, resyncCap: histResyncCap,
            beginSeen: beginSeen)
        if disposition != .retryNow {
            // Advance the cursor to the highest seq actually RECEIVED, not just the highest
            // contiguous one: a matching count proves nothing was lost on the wire, so any
            // remaining seq gap is a legacy board-side skip/torn slot that this drain cannot
            // refill - a contiguous-only cursor would pin below it and re-replay the full tail on
            // every reconnect for the life of the buffer. Current firmware's over-MTU path stops
            // before committing the blocked row, so that case appears as begin.n > end.n instead
            // and the row remains eligible for a later larger-MTU/corrected attempt. At the retry
            // cap a wire gap is different: keep lastGoodSeq contiguous, checkpoint
            // the idempotently filed rows, and retry the missing sequence on a later connection.
            if beginSeen, disposition == .complete, histHighestSeq > lastGoodSeq {
                lastGoodSeq = histHighestSeq
            }
            // Bound the undateable boots BEFORE the checkpoint, or the brackets we just worked
            // out are the one thing the on-disk copy is missing. It re-keys sort stamps, so the
            // feed has to be re-sorted after it.
            if historyEnvelopeAuthorizesCheckpoint(beginSeen: beginSeen) {
                resolveBracketedHistory()
                publishDetections()
                // Persist the detection store first, then its generation+cursor tuple; see
                // checkpointHistory. At the retry cap this checkpoint adopts no new generation,
                // so reconnect requests the envelope again, unless a mid-drain checkpoint of this
                // drain already adopted it (equally safe; checkpointHistory says why).
                checkpointHistory(adoptsGeneration: disposition == .complete)
            }
            // Drain complete: land the final tally (the per-record mirror is coalesced, so
            // the last publish may not have caught it), drop the syncing indicator and, only
            // when the board actually buffered something, raise the one-shot count banner. A
            // bare reconnect with nothing buffered (expected == 0) clears silently, no banner.
            if offlineSyncCount != received { offlineSyncCount = received }
            // Third number: begin.n promised vs end.n sent. A shortfall means this attempt stopped
            // before every promised row was queued (for example, an over-MTU row). Current firmware
            // leaves that row uncommitted in the ring for a later larger-MTU/corrected attempt;
            // disclose the present shortfall instead of passing received == end.n off as complete.
            // promised == 0 means the begin sentinel never landed, so no judgement.
            let promised = offlineSyncTotal
            let unreplayed = replayUnreplayedCount(
                promised: promised, sent: expected, received: received,
                transportComplete: disposition == .complete)
            syncingOfflineLog = false
            offlineSyncTotal = 0
            if disposition == .complete { histResyncs = 0 }
            if expected > 0 || unreplayed > 0 {
                offlineSyncBanner = OfflineSyncSummary(count: expected, unreplayed: unreplayed)
            }
        } else {
            // Gap: ask the board to replay again from the last good contiguous seq. Stay
            // in the syncing state; a fresh end sentinel will settle it.
            histResyncs += 1
            histBeginSeen = false
            offlineSyncTotal = 0
            writeConfig(replaySyncConfig(cursor: lastGoodSeq))
        }
        histReceived = 0
        histPseudoTick = 0
        histBeginSeen = false
    }

    /// Clear the reconnect count banner (after the user taps view or dismisses it).
    func clearOfflineSyncBanner() { offlineSyncBanner = nil }

    private func ingestStatus(_ data: Data) {
        if let s = try? JSONDecoder().decode(DeviceStatus.self, from: data) {
            BLETrace.log("status frame \(data.count) B: \(BLETrace.fields(s))")
            // "wiping" rides the frame while the board is still sweeping a deferred buffer erase
            // (absent = idle); the UI shows a brief "clearing buffer" state instead of the
            // about-to-be-zero count. "moto" is the broad Motorola-OUI sub-toggle. Absent =
            // pre-split firmware, where the broad match had no switch of its own, so report it on
            // but unsupported. Both are decoded with the rest of the frame (DeviceStatus), once.
            bufferWiping = s.wiping
            let moto = s.moto
            motorolaSupported = moto != nil
            motorolaOn = moto ?? true
            let previousEnabled = lastPushedEnabled
            statusFrames &+= 1
            status = s
            stampRememberedBoardKind(from: s)   // a prefix check per frame; writes once per board
            nrfHandleStatusUpdate(s)
            otaSawFreshStatus = true      // a frame off THIS link; the post-reboot check keys on it
            bufferingOn = s.bufferingOn   // keep the toggle in step with the board
            reconcileBuzzer(s)            // and the buzzer, which used to be the one that drifted
            reconcileDesert(s)            // rare since firmware persists Desert; still needed for older boards / NVS wipe
            // Reconcile every authoritative list against the board's count. Empty replacements
            // remain gated by an explicit pending clear, while a failed nonempty write is retried
            // instead of remaining wrong until the next reconnect.
            reconcileBoardList("ignore", localCount: boardIgnoredMacs.count,
                               boardCount: s.ignoreCount)
            reconcileBoardList("watch", localCount: boardWatchEntries(watched).count,
                               boardCount: s.watchCount)
            // The drive-mode columns follow the board's detector toggles, and the Live Activity is
            // otherwise only pushed from publishDetections(). Without this, flipping a detector did
            // nothing visible until the NEXT detection arrived, which in a quiet area is minutes,
            // and is worst exactly when you turn a detector ON to watch for something. Push only on
            // an actual change so a 1 Hz status frame is not a 1 Hz activity update.
            let nowEnabled = enabledWidgetCategories()
            if driveModeOn, nowEnabled != previousEnabled {
                lastPushedEnabled = nowEnabled
                _ = recomputeLiveCounts()
                liveActivity.update(liveState())
            }
        } else {
            BLETrace.log("status frame \(data.count) B did not decode: \(String(decoding: data, as: UTF8.self))")
        }
    }

    #if DEBUG
    /// The DEBUG `-boardKind` launch value (boardKindLaunchArgument), set once by
    /// applyDebugBoardKind. seedDemoData reads it, so every entry to sample data in the process
    /// keeps the swapped label.
    private(set) var debugLaunchBoardKind: BoardKind?

    /// DEBUG `-boardKind ouiSpy|meshDetect|beacon`, for screenshots and UI checks. Called once from
    /// ACABApp next to `-demo`, BEFORE it seeds sample data.
    ///  - With `-demo`: only records the kind, so seedDemoData swaps the sample `fw` label and
    ///    the Beacon hero shows the kind.
    ///  - Without it: shows a display-only remembered row (a fixed synthetic id, the kind's
    ///    advertised name, the kind stored, no live signal), so the connect screen reads as that
    ///    kind. It lives in memory only: the real remembered record and UserDefaults are untouched,
    ///    and a tap on it is inert, because connect(pickerEntryID:) finds neither a scanned
    ///    peripheral nor a retrieved one for its id.
    func applyDebugBoardKind(_ kind: BoardKind, demo: Bool) {
        debugLaunchBoardKind = kind
        guard !demo else { return }
        debugRememberedBoard = RememberedBoard(
            id: UUID(uuidString: "00000000-0000-4000-8000-00000000B0A7")!,
            name: kind.advertisedName, kind: kind)
    }

    /// DEBUG `-demoStream`, with `-demo`: from 10 s after launch, re-hears one sample row every
    /// 0.5 s and publishes, as a streaming board does. Sample data otherwise publishes once, so
    /// without this the simulator cannot reproduce a bug that needs a live feed (2026-10-12: Log
    /// tools > Category collapsed on every refresh while a board streamed; LogToolsMenuUITests
    /// runs on it). The delay leaves time to open a menu before the feed starts. Sample data only.
    func startDebugDemoStream() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
                guard let self, self.demoMode, let id = self.store.keys.min() else { return }
                self.lastSeen[id] = Date()
                self.publishDetections()
            }
        }
    }
    #endif

    /// The product the sample board reports: always the beacon, unless the DEBUG `-demo
    /// -boardKind ouiSpy|meshDetect` hook swapped it so the Beacon hero can be shot per kind. The
    /// sample tour's own copy stays beacon either way (sample data is always a beacon).
    private var sampleBoardKind: BoardKind {
        #if DEBUG
        return debugLaunchBoardKind ?? .beacon
        #else
        return .beacon
        #endif
    }

    /// Fill the app with sample detections so you can explore the whole UI without a
    /// board. Used by the connect screen's "Continue without pairing" and the `-demo`
    /// launch argument in debug builds.
    func seedDemoData(showTour: Bool = true) {
        // Stop radio work before sample state becomes .connected. Once that synthetic state lands,
        // the scan timeout and background guard deliberately stop looking for .scanning, so a
        // low-latency CoreBluetooth scan left alive here would otherwise have no remaining owner.
        let scanActive = connectionState == .scanning || central?.isScanning == true
        if demoEntryNeedsScanCancellation(isScanning: scanActive,
                                          scanDeferred: scanWhenCentralIsReady) {
            scanWhenCentralIsReady = false
            stopScan()
        }
        cancelSecureReadinessWatchdog()
        cancelUpdatesForLinkTeardown(reason: "Update cancelled before entering the demo.")
        resetConfigWriteQueue()
        retireSessionCharacteristics()
        // A pending auto-reconnect from an earlier unexpected drop must NOT survive into the tour.
        // If the board re-advertises mid-demo, the armed central.connect fires didConnect, adopts
        // the peripheral over the demo, and its live detection notifies file into (or get dropped
        // by) the sample store, silently losing real hits. Cancel the parked connect and clear the
        // reconnect bookkeeping BEFORE seeding, exactly as disconnect() does. Setting
        // reconnectTarget = nil also clears isReconnecting via its didSet.
        if let target = reconnectTarget {
            BLETrace.log("cancel -> \(target.identifier) (sample tour: pending auto-reconnect)")
            central?.cancelPeripheralConnection(target)
        }
        reconnectTarget = nil
        // A parked FRESH connect must not survive into the tour either (the connect screen
        // stays reachable while .connecting): if the board turned up mid-demo, the armed
        // connect would fire didConnect under the sample store. Cancel it and drop the
        // handle; didDisconnectPeripheral ignores a peripheral we no longer hold.
        connectTimeoutTimer?.invalidate(); connectTimeoutTimer = nil
        if connectionState == .connecting, let pending = peripheral {
            BLETrace.log("cancel -> \(pending.identifier) (sample tour: connect in progress)")
            central?.cancelPeripheralConnection(pending)
            peripheral = nil
        }
        intentionalDisconnectID = nil
        if !demoMode {
            demoIgnoredSnapshot = ignored
            demoWatchedSnapshot = watched
            demoAlertModeSnapshot = alertMode
            samplePhoneSettings = SamplePhoneSettings(
                liveModeWanted: driveModeWanted,
                redactLockScreen: redactLockScreen,
                notificationTypes: enabledPhoneNotificationTypes)
            demoSeenWatermarkSnapshot = SeenWatermarkSnapshot(
                watermark: seenWatermark, approxSeq: approxSeenSeq)
        }
        // A sample toggle is only a preview, and sample data must never own a system surface.
        // End both the local handle and any matching orphan before synthetic state becomes active,
        // preserving the user's real persisted preference for the next genuine session.
        stopDriveModeActivity(rememberOff: false, updateWidget: false)
        setSessionReady(false)   // sample .connected is a UI fixture, never an encrypted real session
        // A trailing real-session write must not wake after sample edits have changed the in-memory
        // arrays. The next genuine connection re-states any nonempty/pending real list.
        for timer in listPushTimers.values { timer.invalidate() }
        listPushTimers.removeAll()
        demoTourRequested = showTour
        demoMode = true
        demoAlertModeBeforeDesert = nil
        connectionState = .connected
        // "axon": true so the body-cam category shows ON and the Motorola sub-row below is not
        // dimmed - the demo forces motorolaSupported precisely to introduce that control, and a
        // dimmed sub-toggle under an off parent defeats the tour. Matches the Android seed.
        demoStatusPayload = [
            "fw": "\(sampleBoardKind.sampleFirmwareLabel) 2.2.2", "up": 4920, "total": 6, "ble": true, "wifi": true,
            "axon": true, "tracker": true, "glasses": true, "ncam": true,
            "buzzer": true, "vol": 70, "gps": true, "bat": 82,
        ]
        status = decodeJSON(DeviceStatus.self, demoStatusPayload)
        // The sample board is a current one. Without this the tour would read it as pre-split
        // firmware and hide the Motorola sub-toggle (the demo never runs a real status frame).
        motorolaSupported = true
        motorolaOn = true
        placeDemoDetections(around: lastCoord)       // cluster the sample hits around the user
        demoNeedsRelocate = (lastCoord == nil)       // no fix yet? re-place once one arrives
        // Demo data already carries Remote ID and canned observer coordinates. Do not surprise a
        // user who chose the no-hardware tour with a location prompt; an existing grant can still
        // re-center the samples around them.
        startLocationIfNeeded()   // already-authorized: get a fix so the samples land around the user
    }

    /// Place (or re-place) the demo detections around `base` (the user), preserving their
    /// relative spread. Falls back to the canned San Francisco coords when there's no fix yet.
    private func placeDemoDetections(around base: CLLocationCoordinate2D?) {
        let sfLat = 37.7799, sfLon = -122.4188        // coords the samples were authored at
        // The demo replaces the WHOLE store, so clear every per-id side map - the same twelve-map
        // list as evictKey/resetDetectionState. Leaving capturedLoc/bestRssi/crumb trails alive
        // under the sample store let a real session's pins and trails bleed into the tour.
        store.removeAll(); lastSeen.removeAll(); firstSeenAt.removeAll(); rssiHistory.removeAll()
        trackHistory.removeAll(); crumbHistory.removeAll()
        lastCrumbAt.removeAll(); firstCrumbAt.removeAll()   // both crumb stamps die with the crumbs
        capturedLoc.removeAll(); bestRssi.removeAll(); legacyObserverPair.removeAll()
        histBasis.removeAll()   // the tour's stamps are all live-path; no buffered basis survives it
        // One seed instant per call, so the flagged rows, the unflagged rows and the watermark all
        // derive from the same clock reading (sampleFirstSeen / sampleSeenWatermark).
        let seededAt = Date()
        for var dict in demoSampleRows() {
            if let base, let lat = dict["lat"] as? Double, let lon = dict["lon"] as? Double {
                dict["lat"] = base.latitude  + (lat - sfLat)   // keep each hit's relative offset, re-based on the user
                dict["lon"] = base.longitude + (lon - sfLon)
                if let plat = dict["plat"] as? Double { dict["plat"] = base.latitude  + (plat - sfLat) }
                if let plon = dict["plon"] as? Double { dict["plon"] = base.longitude + (plon - sfLon) }
            }
            guard let data = try? JSONSerialization.data(withJSONObject: dict),
                  let d = try? JSONDecoder().decode(Detection.self, from: data) else { continue }
            store[d.id] = d
            lastSeen[d.id] = seededAt
            firstSeenAt[d.id] = sampleFirstSeen(flaggedNew: d.isNew, seededAt: seededAt)
            let r = d.rssi
            rssiHistory[d.id] = [-6, -3, -7, -1, -4, 2, -2, 1, -3, 0, -1, 1, -2, 0]
                .map { max(-99, min(-30, r + $0)) }
        }
        // The sample log's one "new" baseline: the rows the seed flags new read New (4 of 6), the
        // rest read seen. In memory only: nothing here writes UserDefaults, and exitDemo restores
        // the real watermark from the snapshot seedDemoData took. approxSeenSeq is left alone:
        // every sample row is on the live axis. A re-place after the first GPS fix
        // (demoNeedsRelocate) re-applies this baseline once. TWIN: Android placeDemoDetections.
        seenWatermark = sampleSeenWatermark(seededAt: seededAt)
        publishDetections()   // sort the feed + populate the live category counts
    }

    /// Drop demo mode and go back to the connect screen.
    func exitDemo() {
        // End defensively while demoMode is still true, so an ActivityKit callback cannot infer a
        // real preference change from anything the user did in the preview.
        stopDriveModeActivity(rememberOff: false, updateWidget: false)
        demoMode = false
        demoTourRequested = false
        samplePhoneSettings = nil
        driveModeWanted = DriveModeState.wanted
        if let snapshot = demoSeenWatermarkSnapshot {
            seenWatermark = snapshot.watermark
            approxSeenSeq = snapshot.approxSeq
        }
        demoSeenWatermarkSnapshot = nil
        // Throw away every sample-mode Watch/Mute/Rename/Bulk edit and restore the real managed
        // lists before a future connection can re-state them to a board.
        if let snapshot = demoIgnoredSnapshot { ignored = snapshot }
        else { ignored = []; loadIgnored() }
        if let snapshot = demoWatchedSnapshot { watched = snapshot }
        else { watched = []; loadWatched() }
        demoIgnoredSnapshot = nil
        demoWatchedSnapshot = nil
        if let realAlertMode = demoAlertModeSnapshot { alertMode = realAlertMode }
        demoAlertModeSnapshot = nil
        demoAlertModeBeforeDesert = nil
        demoStatusPayload.removeAll()
        watchlistFull = false
        // seedDemoData() forces this true so the tour can show the Motorola sub-toggle. Reset it
        // with the rest of the demo state: otherwise a user who runs the tour and then connects a
        // real PRE-SPLIT board keeps being shown a control that board has no key to write to.
        // The next real status frame recomputes it either way, this just closes the gap before one arrives.
        motorolaSupported = false
        status = nil
        // The tour is not a reason to destroy real data. Its sample hits do have to leave the
        // store (a later checkpoint would otherwise file them to disk as genuine detections), but
        // they leave via an in-memory reset plus a reload of what was already on disk, NOT via
        // clearDetections(), which deletes the file. Board off is exactly when the user is offered
        // the tour, so this one-tap path used to be the unguarded way to lose a real log.
        resetDetectionState()
        loadPersistedDetections()
        if let radioState = central?.state {
            switch radioState {
            case .poweredOn:
                connectionState = .idle
                // centralManagerDidUpdateState returns early in demo, so a .poweredOn that landed
                // during the tour never fetched the remembered row.
                refreshRememberedPeripheral()
            case .poweredOff:   connectionState = .poweredOff
            case .unauthorized: connectionState = .unauthorized
            default:            connectionState = .unknown
            }
        } else {
            // The no-hardware tour can run before first Bluetooth use. Returning from it must
            // restore the rationale + CTA, not strand an uninitialized manager on "Starting".
            switch bluetoothAuthorization {
            case .notDetermined:          connectionState = .idle
            case .denied, .restricted:    connectionState = .unauthorized
            case .allowedAlways:          initializeCentral()
            @unknown default:             connectionState = .unknown
            }
        }
        stopLocationIfIdle()
        writeWidgetSummary(force: true)   // out of the tour: connected flag + real count restored
    }

    private func decodeJSON<T: Decodable>(_ type: T.Type, _ dict: [String: Any]) -> T? {
        guard let data = try? JSONSerialization.data(withJSONObject: dict) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
}

// MARK: - CBCentralManagerDelegate

extension BLEManager: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        BLETrace.log("central state \(BLETrace.name(central.state)), " +
                     "authorization \(BLETrace.name(CBManager.authorization))")
        if demoMode { return }      // demo mode pins us as connected
        switch central.state {
        case .poweredOn:
            // Before any branch below can break out: the remembered row must be offered on every
            // .poweredOn, including a cold launch that lands on .idle with no scan.
            refreshRememberedPeripheral()
            adoptRestoredPeripherals(central)   // may set reconnectTarget, which the branch below arms
            // A live session only predates this callback via a redundant .poweredOn while still
            // connected, so leave that alone. Otherwise the radio just came back: land on a clean
            // .idle, the same place a cold launch starts. The old code preserved the prior state
            // whenever a stale peripheral survived the power-off, which pinned the UI on
            // "Bluetooth is off" until the app was force-quit.
            if connectionState == .connected { break }
            // We dropped while the radio was off but are still holding a peripheral to auto-reconnect
            // to: re-arm the pending connect now that the radio is back, instead of falling through to
            // a plain rescan. (armReconnect deferred here because central.connect needs .poweredOn.)
            if reconnectTarget != nil {
                connectionState = .connecting
                armReconnect()
                break
            }
            if scanWhenCentralIsReady {
                // Consume the intent either way: nothing else expires it, and re-arming it for
                // "later" is what let one Scan tap start a scan an unbounded time afterwards.
                // Honour it in the foreground only - the same guard the recovering branch below
                // carries. A deferred scan fired while backgrounded is exactly the unowned,
                // service-filtered scan the didEnterBackground park was written to eliminate
                // ("board off, tapped Scan, pressed Home"), and on a counter-surveillance tool an
                // unrequested scan is an RF emission, not only battery.
                scanWhenCentralIsReady = false
                connectionState = .idle
                if UIApplication.shared.applicationState != .background { startScan() }
                break
            }
            let recovering = (connectionState == .poweredOff)
            connectionState = .idle
            // Already used a board this session and Bluetooth is granted? Resume the scan so it
            // reappears without a manual tap. Guarded so a first launch still shows the
            // pre-permission rationale instead of silently firing the system prompt. Foreground
            // only: a Bluetooth off/on cycle while backgrounded must not re-arm exactly the
            // background scan the didEnterBackground observer parks.
            if recovering && bluetoothAuthorization == .allowedAlways
                && UIApplication.shared.applicationState != .background { startScan() }
        case .poweredOff:
            // Powering the radio off invalidates every peripheral, and iOS may never deliver a
            // didDisconnect for the live link, so tear the session down here or a dead handle
            // lingers and blocks recovery. The deferred scan intent dies with the radio too, the
            // same way .unauthorized retires it below: it has no expiry, so leaving it armed on a
            // first-ever use with Bluetooth off meant the eventual power-on honoured a tap the
            // user made in a session that has read "bluetooth is off" ever since.
            scanWhenCentralIsReady = false
            clearConnection()
            rememberedPeripheral = nil   // invalidated with the radio; re-fetched on .poweredOn
            connectionState = .poweredOff
        case .unauthorized:
            scanWhenCentralIsReady = false
            clearConnection()
            rememberedPeripheral = nil
            connectionState = .unauthorized
        default:
            clearConnection()
            rememberedPeripheral = nil
            connectionState = .unknown
        }
        stopLocationIfIdle()   // after the state assign, so needsLocation reads the settled value
        writeWidgetSummary(force: true)   // radio state settled; keep the home widget's connected flag honest
    }

    /// iOS relaunched the app after ending it for memory and is handing back what this central
    /// held: the board's live link (kept up while the process was gone) or the parked
    /// auto-reconnect. Only stored here; adoptRestoredPeripherals acts on it at .poweredOn.
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        BLETrace.log("willRestoreState: \((dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral])?.map(\.identifier) ?? [])")
        restoredPeripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
    }

    /// Resume the remembered board through the unexpected-drop path. Setting reconnectTarget makes
    /// .poweredOn arm a connect: a link iOS kept up answers at once with didConnect and the full
    /// handshake re-runs on it (the session state died with the old process; a repeated sync is
    /// idempotent, docs/ble-protocol.md), and a parked connect stays parked until the board
    /// advertises. Anything else held, such as a fresh connect that never reached ready, is
    /// cancelled, as the user's Disconnect or the connect timeout would have done.
    private func adoptRestoredPeripherals(_ central: CBCentralManager) {
        let restored = restoredPeripherals
        restoredPeripherals = []
        let board = restored.first { $0.identifier == rememberedBoard?.id }
        for other in restored where other !== board {
            BLETrace.log("cancel -> \(other.identifier) (restored link, not the remembered board)")
            central.cancelPeripheralConnection(other)
        }
        guard let board else { return }
        reconnectTarget = board
        connectTarget = ConnectTarget(id: board.identifier, carriedKind: rememberedBoard?.kind)
        adoptLiveActivityInBackground()   // the Lock Screen counter the killed process left up
    }

    /// Drop every handle tied to a live connection. Used when the radio itself goes away
    /// (power-off / unauthorized / resetting), where the OS invalidates the peripheral and may
    /// never send a didDisconnect. Mirrors the teardown in didDisconnectPeripheral, without the
    /// reconnect bookkeeping, since there is nothing to reconnect to until the radio is back.
    private func clearConnection() {
        resetConfigWriteQueue()
        appHeldAlertModeThisLink = false   // radio-off/reset can end a link with no didDisconnect
        checkpointLive()   // the session's only copy is in RAM; get it to disk before the link state goes
        stopStatusPolling()
        connectTimeoutTimer?.invalidate(); connectTimeoutTimer = nil
        cancelSecureReadinessWatchdog()
        // CoreBluetooth may provide no disconnect callback when its radio becomes unavailable.
        // Retaining any update state here would let a later board inherit this board's transfer or
        // confirmation. Settle every asynchronous owner before dropping the handle.
        let wasAwaitingOtaReboot = otaAwaitingReboot != nil
        cancelUpdatesForLinkTeardown(reason: wasAwaitingOtaReboot
            ? "Bluetooth became unavailable before the app could confirm the update. Reconnect and check the board's firmware."
            : "Bluetooth became unavailable during the update. Turn it back on, reconnect, and try again.")
        setSessionReady(false)   // whatever readiness this session had died with the radio
        intentionalDisconnectID = nil   // there may be no didDisconnect callback to consume it
        otaQuarantinedPeripheralID = nil
        nrfQuarantinedPeripheralID = nil
        peripheral = nil
        retireSessionCharacteristics()
        otaCapable = false
        status = nil
        syncingOfflineLog = false
        histBeginSeen = false
        histResyncs = 0   // the gap-retry budget is per connection
        driveModeLinkLost()   // -> "Reconnecting…", then auto-end if the radio never returns
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        BLETrace.log("discover \(peripheral.identifier) rssi \(RSSI) " +
                     "name \(advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name ?? "-") " +
                     "connectable \(advertisementData[CBAdvertisementDataIsConnectable] as? Bool ?? false) " +
                     "mfg \((advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data)?.count ?? 0) B")
        let advertisedName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let name = advertisedName ?? peripheral.name ?? ACABProfile.advertisedName
        // The kind hint reads the REAL advertised name only, never the fallbacks above.
        let kindHint = BoardKind.fromAdvertName(advertisedName)
        let fw = parseFirmwareVersion(advertisementData)
        #if DEBUG
        // ONCE PER PERIPHERAL, not once per advertisement. This callback runs on the MAIN thread
        // (the central is created with queue: nil), a board advertises many times a second, and the
        // old unconditional version did a hex map+join over the manufacturer data, a keys join, and
        // a print() on every single one. With the Xcode debugger attached each print round-trips to
        // the debugger, so a scan screen sitting next to two boards generated a sustained main
        // thread load that made the app feel slow and, worse, polluted every timing measurement
        // taken while trying to diagnose an unrelated stall. The payload is identical on every
        // advert from a given board, so repeating it carried no information at all.
        if name.uppercased().contains("ACAB"), !loggedScanIDs.contains(peripheral.identifier) {
            loggedScanIDs.insert(peripheral.identifier)
            let raw = (advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data)?
                .map { String(format: "%02X", $0) }.joined() ?? "none"
            print("[ACAB-scan] name=\(name) mfg=\(raw) parsedFW=\(fw ?? "nil") " +
                  "keys=[\(advertisementData.keys.joined(separator: ","))]")
        }
        #endif
        let dev = DiscoveredDevice(id: peripheral.identifier, peripheral: peripheral,
                                   name: name, rssi: RSSI.intValue, firmware: fw, kindHint: kindHint)
        let now = Date()
        lastAdvertAt[dev.id] = now
        if let i = discovered.firstIndex(where: { $0.id == dev.id }) {
            // Allow-duplicates exists to catch the LATE scan-response manufacturer data (the
            // firmware version), but republishing on every advert re-rendered ConnectView
            // 10-20x/s per advertising board. Only publish a meaningful change: the version
            // landing, a new kind hint landing, or the RSSI moving by a visible step. (The
            // freshness stamp above is NOT a meaningful change: it lives outside the published row
            // precisely so it can be written every time without costing a render.) A nameless
            // frame never clears the hint an earlier frame carried.
            let hintLanded = kindHint != nil && discovered[i].kindHint != kindHint
            if (fw != nil && discovered[i].firmware == nil) || hintLanded
                || abs(discovered[i].rssi - dev.rssi) >= 3 {
                discovered[i].rssi = dev.rssi
                if let fw { discovered[i].firmware = fw }
                if let kindHint { discovered[i].kindHint = kindHint }
            }
        } else {
            discovered.append(dev)
        }
        pruneStaleDiscovered(now)
    }

    /// Drop picker rows we have not heard an advertisement from in `foundStaleInterval`.
    ///
    /// WHY THIS EXISTS ON IOS AT ALL, since the list is keyed on peripheral.identifier and that is
    /// a CoreBluetooth per-host UUID rather than the board's BLE address. The question is whether
    /// CoreBluetooth collapses a peripheral whose advertised address rotates (a bench firmware
    /// build advertised a Resolvable Private Address, re-rolled every CONFIG_BT_NIMBLE_RPA_TIMEOUT
    /// = 900 s; that build option is removed and released firmware keeps a fixed address, see
    /// docs/ble-protocol.md) onto ONE identifier. It does not, and cannot, before the board is
    /// bonded:
    ///
    ///   - An RPA is only resolvable with the advertiser's Identity Resolving Key, and a central
    ///     receives that key during bonding (Bluetooth Core Spec; the firmware distributes it
    ///     explicitly via BLE_SM_PAIR_KEY_DIST_ID in acab_ble_service.cpp).
    ///     CoreBluetooth exposes no API to hand it an IRK, so before the first pair iOS has nothing
    ///     to resolve WITH: each new address is a device it has never met.
    ///   - Apple documents the identifier only as "The unique, persistent identifier associated
    ///     with the peer" (CBPeer.h) and promises nothing about an unresolvable address change.
    ///     Punch Through's Core Bluetooth guide is blunter: the UUID "isn't guaranteed to stay the
    ///     same across scanning sessions and should not be 100% relied upon for peripheral
    ///     re-identification", and their iOS 18 write-up states the mechanism directly: "If a
    ///     device is unbonded and rotates its BLE address, it may become unconnectable. Without
    ///     bonding, the BLE central cannot identify a device with a new address."
    ///
    /// So iOS is exposed in the same way Android is, and Android's prune is NOT redundant: for an
    /// unbonded board a rotation mid-scan mints a second identifier and the old row would sit in
    /// the picker as a phantom duplicate of the same physical unit. Once bonded, the OS resolves
    /// the rotation with the IRK it holds and the identifier stays put, so the exposure is the
    /// first-pair window (and any board the user has since forgotten). It is narrower here than on
    /// Android only because a scan window is bounded at 45 s and startScan() empties the list, so
    /// a 900 s rotation has to land inside that window; narrower is not absent.
    ///
    /// Advert-driven, like Android's: nothing prunes while no results arrive, so a scan that ends
    /// with the boards it found still shows them. That is the resting screen behaviour both
    /// platforms already document, not an accident of where the call sits.
    private func pruneStaleDiscovered(_ now: Date) {
        // An id with no stamp is treated as fresh, mirroring Android's `seenAt == 0L ||` guard:
        // absent bookkeeping must never be a reason to delete a row the user can see.
        let isStale = { (d: DiscoveredDevice) in
            now.timeIntervalSince(self.lastAdvertAt[d.id] ?? now) >= self.foundStaleInterval
        }
        let goners = Set(discovered.filter(isStale).map(\.id))
        guard !goners.isEmpty else { return }   // never republish for nothing
        // Take the ids FIRST. Clearing the stamps before the removal would make isStale read the
        // absent-is-fresh branch above and quietly delete nothing.
        discovered.removeAll { goners.contains($0.id) }
        for id in goners { lastAdvertAt[id] = nil }
    }

    /// Pull the firmware version out of our scan-response manufacturer data (company id 0xACAB).
    private func parseFirmwareVersion(_ adv: [String: Any]) -> String? {
        guard let data = adv[CBAdvertisementDataManufacturerDataKey] as? Data,
              data.count > 2, data[0] == 0xAB, data[1] == 0xAC else { return nil }
        return String(data: data.subdata(in: 2..<data.count), encoding: .utf8)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        BLETrace.log("didConnect \(peripheral.identifier)")
        BLETrace.linkUp(peripheral)
        // Demo guard: a parked auto-reconnect can still fire a didConnect after the user entered
        // the tour, when the board's re-advertise raced seedDemoData's cancel. Adopting it here
        // would tear the demo out from under the user and file live notifies into the sample store.
        // Drop the connection and leave demo mode intact; the user pairs for real by exiting the tour.
        if demoMode {
            BLETrace.log("cancel -> \(peripheral.identifier) (sample tour running)")
            central.cancelPeripheralConnection(peripheral); return
        }
        // Global `.connecting` is not identity. A delayed callback from board A may arrive after
        // the user has started connecting board B, so accept only the exact object held for the
        // fresh attempt, pending reconnect, or OTA reboot.
        let fresh = connectionState == .connecting && self.peripheral === peripheral
        let reconnect = connectionState == .connecting && reconnectTarget === peripheral
        let ota = otaAwaitingReboot != nil && self.peripheral === peripheral
            && otaOwnerPeripheralID == peripheral.identifier
        guard fresh || reconnect || ota else {
            BLETrace.log("cancel -> \(peripheral.identifier) (no connect attempt for this board)")
            central.cancelPeripheralConnection(peripheral)
            return
        }
        // Defensive session boundary: a dropped with-response Config write may never receive its
        // callback. No in-flight tag or queued payload from the retired link may block/inherit the
        // new link's KEY write.
        resetConfigWriteQueue()
        appHeldAlertModeThisLink = false   // a new link never inherits an app-set mode (see its doc)
        // A CBPeripheral object and its cached services can be reused across reconnects. Retire
        // every old channel now; fresh discovery installs the only identities callbacks may use.
        retireSessionCharacteristics()
        // Adopt the handle. The auto-reconnect path holds the peripheral in reconnectTarget (not
        // self.peripheral) while the connect is pending, so on a successful reconnect self.peripheral
        // is nil here - set it now, or every peripheral.* call downstream (status reads, config
        // writes, OTA) would no-op. The scan-connect and OTA-reboot paths already set it; re-assigning
        // the same object is harmless. Then clear reconnectTarget: the pending reconnect is fulfilled.
        self.peripheral = peripheral
        peripheral.delegate = self
        connectTimeoutTimer?.invalidate(); connectTimeoutTimer = nil   // transport resolved
        armSecureReadinessWatchdog(peripheral)
        if reconnectTarget === peripheral { reconnectTarget = nil }
        sessionDiscoveryPhase = .awaitingServices
        peripheral.discoverServices([ACABProfile.service])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral,
                        error: Error?) {
        BLETrace.log("didFailToConnect \(peripheral.identifier) \(BLETrace.err(error))")
        // A no-timeout pending auto-reconnect shouldn't normally fail, but if the OS reports one for
        // our reconnect target, re-arm rather than silently giving up on the board coming back.
        if reconnectTarget === peripheral {
            armReconnect()
            return
        }
        guard self.peripheral === peripheral else { return }
        connectTimeoutTimer?.invalidate(); connectTimeoutTimer = nil
        cancelSecureReadinessWatchdog()
        if otaAwaitingReboot != nil {
            // The reboot wait owns this exact handle and has its own overall timeout. A transient
            // failed reconnect should retry rather than clear the handle and strand confirmation.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self, self.peripheral === peripheral,
                      self.otaAwaitingReboot != nil else { return }
                self.otaReconnectPeripheral()
            }
            return
        }
        guard connectionState == .connecting else { return }
        resetConfigWriteQueue()
        retireSessionCharacteristics()
        connectionState = .idle
        // A bond-gone refusal from the remembered board is a pairing problem, not a radio one:
        // forget the row and show the existing secure-pairing guidance instead of "keep it nearby".
        // The kind is read BEFORE the forget, which would drop the stored kind it may rest on.
        let kind = targetKind
        connectHint = forgetRememberedBoardIfBondGone(peripheral, error: error)
            ? .failure(.securePairing, kind: kind)
            : .failure(.transport, kind: kind)
        self.peripheral = nil
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        // error nil = this app cancelled the link; otherwise the code says who dropped it.
        BLETrace.log("didDisconnect \(peripheral.identifier) \(BLETrace.err(error))")
        // A disconnect for a peripheral we no longer hold is finished business: the connect
        // timeout / cancel-pending / demo-entry cleanup already cancelled it and settled
        // connectionState inline (a cancelled connect guarantees no didDisconnect, so they
        // couldn't wait for this one). Arming the auto-reconnect below would resurrect a
        // connect the user or the watchdog just tore down. The stray-connect reject in
        // didConnect can cancel a peripheral it never adopted. Its later callback must not
        // consume the adopted session's intentional-disconnect intent: doing so could turn the
        // current
        // board's user-requested disconnect into an unexpected drop and reconnect it. Stop here:
        // the teardown below is scoped to the ADOPTED session. Running it for a stray used to force
        // connectionState to
        // .idle (and end Drive mode) out from under whatever the app was actually doing, e.g.
        // orphaning a live scan the background park then never stopped (it only parks
        // .scanning), leaving the radio lit indefinitely.
        if self.peripheral !== peripheral {
            return
        }
        // What this board was, read while its status frame and remembered record still stand: the
        // teardown below clears `status`, and the not-ready branch may forget the record. The
        // reconnect panel and banner, and a failure hint, name the board by it.
        let droppedKind = boardKind(for: peripheral.identifier)
        appHeldAlertModeThisLink = false   // an app-set mode holds for its link only (see its doc)
        // Includes the OTA-reboot early-return below. CoreBluetooth need not answer an in-flight
        // Config write after link loss, so carrying that tag would wedge the reconnect handshake.
        resetConfigWriteQueue()
        retireSessionCharacteristics()
        cancelSecureReadinessWatchdog()
        if otaQuarantinedPeripheralID == peripheral.identifier {
            otaQuarantinedPeripheralID = nil
        }
        if nrfQuarantinedPeripheralID == peripheral.identifier {
            nrfQuarantinedPeripheralID = nil
        }
        stopStatusPolling()   // link is down; a reconnect restarts it in didDiscoverCharacteristicsFor
        // An OTA in the "rebooting" phase EXPECTS this disconnect (the board just reflashed and
        // restarted). Kick off the reconnect-and-confirm instead of tearing everything down.
        if otaHandleDisconnect(peripheral) {
            // Readiness must reset even though the rest of the teardown is skipped:
            // didUpdateNotificationStateFor runs the ready chain (status polling, list resync,
            // otaHandleReconnected, buffer handshake) only while !sessionWasReady. Left true, the
            // rebooted board's CCCD success would be swallowed as a duplicate and the reboot
            // timeout would falsely report the board never came back.
            setSessionReady(false)
            return
        }
        cancelUpdatesForLinkTeardown(
            reason: "The connection to the board was lost during the update. Reconnect and try again.")
        checkpointLive()   // session over: the board buffered nothing while we were connected, so RAM was the only copy
        self.peripheral = nil
        otaCapable = false
        status = nil
        // A drop mid-drain never delivers the end sentinel; don't leave the indicator
        // stuck on. The next reconnect re-runs the handshake and re-enters the state.
        syncingOfflineLog = false
        histBeginSeen = false
        histResyncs = 0   // the gap-retry budget is per connection
        let wasReady = sessionWasReady   // the auto-reconnect decision below judges THIS session
        setSessionReady(false)
        // Decide whether to auto-reconnect. A user-initiated disconnect() must stay disconnected;
        // anything else is an UNEXPECTED drop (the board was unplugged / power-cycled), and THAT is
        // the bug we're fixing: keep the CBPeripheral handle and arm a pending auto-reconnect so the
        // link, widget, and Live Activity resync the instant the board re-advertises - no manual tap.
        if intentionalDisconnectID == peripheral.identifier {
            intentionalDisconnectID = nil   // consume this board's intentional-disconnect target
            reconnectTarget = nil    // and make sure no stale pending reconnect survives
            connectionState = (central.state == .poweredOn) ? .idle : .unknown
            // The user chose to disconnect: there is nothing to reconnect to, so end Drive mode /
            // the Live Activity right now instead of flipping it to "Reconnecting…" and arming the
            // 120s grace (which would leave a stale counter on the Lock Screen for two minutes).
            // Only the unexpected-drop path below wants the grace. End the current activity but
            // preserve the counter preference for the next ready board session.
            if driveModeOn { suspendDriveModeForLinkEnd() }
        } else if wasReady {
            reconnectTarget = peripheral   // retain the handle we just lost; a pending connect needs it alive
            connectTarget = ConnectTarget(id: peripheral.identifier, carriedKind: droppedKind)
            // .connecting (not .idle) keeps the UI + the "Reconnecting…" Live Activity truthful, and
            // lets driveModeLinkLost()'s grace timer coexist: a reconnect that lands inside the window
            // runs driveModeLinkRestored() from didDiscoverCharacteristicsFor and cancels the auto-end.
            connectionState = .connecting
            armReconnect()   // no-op if the radio is off; centralManagerDidUpdateState re-arms on .poweredOn
            driveModeLinkLost()   // -> "Reconnecting…", then auto-end if the board never comes back
        } else {
            // A connect that NEVER reached ready dropped us: the user declined the pairing
            // prompt, or the board holds stale bond keys and cut the link during setup. Arming
            // the indefinite reconnect here is what created the endless connect -> pairing
            // prompt -> drop -> reconnect loop (CoreBluetooth re-fires the parked connect the
            // moment the board re-advertises). Fail to the resting screen instead, exactly like
            // Android's sessionWasReady gate; the user retries with a tap when they're ready.
            reconnectTarget = nil
            // The board dropping a remembered phone during setup with peerRemovedPairingInformation
            // means it no longer holds our keys: forget the row. A drop with no such error could
            // be range or power, so the row stays.
            forgetRememberedBoardIfBondGone(peripheral, error: error)
            if connectHint == nil {
                connectHint = .failure(.securePairing, kind: droppedKind)
            }
            connectionState = (central.state == .poweredOn) ? .idle : .unknown
        }
        writeWidgetSummary(force: true)   // home widget goes to "not connected" until the reconnect handshake completes
        stopLocationIfIdle()   // no-op while Drive mode is on: a dropout must not cost us the residency
    }
}

// MARK: - CBPeripheralDelegate

extension BLEManager: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        BLETrace.log("didDiscoverServices \(peripheral.services?.map { BLETrace.name($0.uuid) } ?? []) " +
                     BLETrace.err(error))
        BLETrace.mtu(peripheral)
        switch sessionServiceDiscoveryDisposition(
            callbackOwner: peripheral,
            currentOwner: self.peripheral,
            awaitingServices: sessionDiscoveryPhase == .awaitingServices,
            error: error
        ) {
        case .ignore:
            return
        case .fail:
            failSessionDiscovery(
                peripheral,
                hint: .failure(.secureServiceDiscovery,
                               kind: boardKind(for: peripheral.identifier)))
            return
        case .accept:
            break
        }
        guard let svc = peripheral.services?.first(where: { $0.uuid == ACABProfile.service }) else {
            failSessionDiscovery(peripheral, hint: .failure(
                .missingService, kind: boardKind(for: peripheral.identifier)))
            return
        }
        sessionService = svc
        sessionDiscoveryPhase = .awaitingCharacteristics
        peripheral.discoverCharacteristics(
            [ACABProfile.detections, ACABProfile.config, ACABProfile.status, ACABProfile.ota], for: svc)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService,
                    error: Error?) {
        BLETrace.log("didDiscoverCharacteristics " +
                     "\(service.characteristics?.map { "\(BLETrace.name($0.uuid)) props 0x\(String($0.properties.rawValue, radix: 16))" } ?? []) " +
                     BLETrace.err(error))
        BLETrace.mtu(peripheral)
        switch sessionCharacteristicDiscoveryDisposition(
            callbackOwner: peripheral,
            currentOwner: self.peripheral,
            awaitingCharacteristics: sessionDiscoveryPhase == .awaitingCharacteristics,
            callbackService: service,
            currentService: sessionService,
            error: error
        ) {
        case .ignore:
            return
        case .fail:
            failSessionDiscovery(
                peripheral,
                hint: .failure(.secureChannelDiscovery,
                               kind: boardKind(for: peripheral.identifier)))
            return
        case .accept:
            break
        }
        var discoveredDetections: CBCharacteristic?
        var discoveredConfig: CBCharacteristic?
        var discoveredStatus: CBCharacteristic?
        var discoveredOTA: CBCharacteristic?
        for ch in service.characteristics ?? [] {
            switch ch.uuid {
            case ACABProfile.detections: discoveredDetections = ch
            // Status can enqueue reconciliation writes when decoded. Its subscription and first
            // read therefore begin only after key -> epoch -> sync has been ACKed.
            case ACABProfile.status:     discoveredStatus = ch
            case ACABProfile.config:     discoveredConfig = ch
            // Keep the characteristic, but subscribe in the same post-sync chain as Android.
            case ACABProfile.ota:        discoveredOTA = ch
            default: break
            }
        }
        // REQUIRED CHARACTERISTICS. Detections is the entire product and Config is how every
        // setting, list and OTA trigger is sent; without either, "connected" is a lie. This used to
        // mark the link connected regardless, so a board advertising our service UUID with a
        // truncated or wrong profile produced a healthy-looking session that could never report
        // anything. Mirrors the Android policy in AcabBleManager.onSubscribeFailed, where a dead
        // Detections subscription is fatal and Status merely degrades to polling.
        //
        // OTA is deliberately NOT required: released 1.7 boards do not carry acab0104, and refusing
        // them would strand working hardware.
        guard let discoveredDetections, let discoveredConfig else {
            retireSessionCharacteristics()
            let missing = [discoveredDetections == nil ? "detections" : nil,
                           discoveredConfig == nil ? "config" : nil]
                .compactMap { $0 }.joined(separator: " + ")
            connectHint = .failure(.missingChannel(missing),
                                   kind: boardKind(for: peripheral.identifier))
            cancelSecureReadinessWatchdog()
            intentionalDisconnectID = peripheral.identifier
            BLETrace.log("cancel -> \(peripheral.identifier) (board lacks \(missing))")
            central?.cancelPeripheralConnection(peripheral)
            // Keep this unresolved attempt non-idle until its own disconnect callback consumes the
            // scoped intent. Exposing idle here allowed a replacement board to start while the old
            // callback was still pending.
            return
        }
        // Install identities atomically before issuing the first subscribe. These are the only
        // callback channels trusted for this connection generation; `peripheral.services` may
        // still contain characteristic objects retained from the prior link.
        detectionsChar = discoveredDetections
        configChar = discoveredConfig
        statusChar = discoveredStatus
        otaChar = discoveredOTA
        sessionDiscoveryPhase = .installed
        BLETrace.log("subscribe -> detections")
        peripheral.setNotifyValue(true, for: discoveredDetections)
        // Merely discovering acab0104 is not enough. OTA waits exclusively for notifications on
        // that characteristic, so capability becomes true only after its CCCD succeeds below.
        otaCapable = false
        // Stay in .connecting until the encrypted Detections subscription succeeds. Calling the
        // public session connected here used to open the first-run tour underneath the iOS pairing
        // request and could consume onboarding even when the user declined it.
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic,
                    error: Error?) {
        BLETrace.log("subscribed \(BLETrace.name(characteristic.uuid)) notifying " +
                     "\(characteristic.isNotifying) \(BLETrace.err(error))")
        // CoreBluetooth may deliver a CCCD completion after the old link has already torn down.
        // CBPeripheral itself is reused across reconnects, so compare the characteristic object
        // from fresh discovery too. No retired callback may mark its replacement ready, expose
        // OTA, or send a buffer handshake through the new session's Config characteristic.
        guard callbackBelongsToCurrentSession(
            callbackOwner: peripheral, currentOwner: self.peripheral,
            callbackChannel: characteristic,
            currentChannel: currentSessionCharacteristic(for: characteristic.uuid)) else { return }
        if let error {
            // A refused CCCD write is how a pairing decline (or a board holding stale bond keys
            // for another phone) actually surfaces: the characteristics are READ_ENC/WRITE_ENC,
            // so iOS raises the pairing prompt on the subscribe, and a decline lands here as
            // insufficient encryption/authentication. Ignoring it silently was what let the
            // session look connected until the board dropped us. If the DETECTIONS subscribe
            // failed the session can never stream, so tear down now; sessionWasReady was never
            // set, so the drop falls to the resting screen instead of arming a reconnect that
            // would re-fire the pairing prompt forever.
            #if DEBUG
            print("[ACAB-ble] notify subscribe failed for \(characteristic.uuid): \(error.localizedDescription)")
            #endif
            // Identity-guarded: if the board already dropped us (its own reaction to the refused
            // encryption) the teardown ran and a second disconnect would be redundant.
            if characteristic.uuid == ACABProfile.detections {
                // An ATT insufficient-encryption/authentication refusal from the remembered board
                // means the bond is gone on one side: forget the row before tearing down. The
                // hint's kind is read first, while the record it may rest on still stands.
                let kind = boardKind(for: peripheral.identifier)
                forgetRememberedBoardIfBondGone(peripheral, error: error)
                connectHint = .failure(.securePairing, kind: kind)
                disconnect()
            } else if characteristic.uuid == ACABProfile.status,
                      readySubscriptionStep == .subscribeStatus {
                // Status notify is optional because periodic reads cover it. The read is still
                // post-sync, and a failed CCCD cannot block READY indefinitely.
                readyStatusSettled = true
                readStatusValue()
                advancePostSyncReadyChain()
            } else if characteristic.uuid == ACABProfile.ota {
                // OTA is optional. A refused OTA CCCD must hide only the updater, not tear down a
                // working detection link or let a transfer arm the board and wait forever.
                otaCapable = false
                if readySubscriptionStep == .subscribeOTA {
                    readyOTASettled = true
                    advancePostSyncReadyChain()
                }
            }
            return
        }
        if characteristic.uuid == ACABProfile.status {
            guard readySubscriptionStep == .subscribeStatus else { return }
            readyStatusSettled = true
            // The first authoritative status read cannot trigger reconciliation until all three
            // replay-control writes have received successful responses.
            readStatusValue()
            advancePostSyncReadyChain()
            return
        }
        if characteristic.uuid == ACABProfile.ota {
            otaCapable = characteristic.isNotifying
            if readySubscriptionStep == .subscribeOTA {
                readyOTASettled = true
                advancePostSyncReadyChain()
            }
            return
        }
        // Once the Detections characteristic is actually subscribed, run the buffer
        // handshake (key, epoch, sync) so the board can replay anything it buffered
        // while we were away. Order matters: this must come AFTER the subscribe.
        guard characteristic.uuid == ACABProfile.detections, characteristic.isNotifying else { return }
        // Subscribe success opens secure setup; READY is published only after the ACK-gated
        // key -> epoch -> sync transaction and post-sync Status/OTA subscription chain settle.
        guard !sessionWasReady else { return }
        // Resolve (and, on first use, read back) a DURABLE key before this session becomes ready
        // or any handshake write is queued. A generated-but-uncommitted key would let the board
        // encrypt evidence that becomes permanently unreadable after this process exits.
        guard let bufferKey = bufferKeyHex() else {
            #if targetEnvironment(macCatalyst)
            connectHint = .secureSetup(
                "Secure buffer key storage is unavailable. Unlock this Mac and reconnect.")
            #else
            connectHint = .secureSetup(
                "Secure buffer key storage is unavailable. Unlock your phone and reconnect.")
            #endif
            disconnect()
            return
        }
        guard startBufferHandshake(key: bufferKey, completion: .startup) else {
            failBufferHandshake(at: .key)
            return
        }
        // READY is published from the sync write's successful response, never merely because
        // CoreBluetooth accepted three writes into its local queue.
    }

    private func finishReadyAfterBufferHandshake() {
        guard !sessionWasReady, peripheral?.state == .connected else { return }
        setSessionReady(true)
        // REMEMBER here and nowhere earlier: the encrypted Detections CCCD succeeded (so the link
        // is encrypted with a bond) and the ACAB service answered the ACK-gated key/epoch/sync
        // handshake (so the board is genuine). Demo never reaches this (no real peripheral).
        if let peripheral { rememberSecureReadyBoard(peripheral) }
        connectHint = nil   // link is usable; the hint no longer applies
        connectionState = .connected
        startLocationIfNeeded()   // an existing grant can now stamp detections; this never prompts
        startStatusPolling()   // periodic READ fallback for status frames too big for a small MTU notify
        driveModeLinkRestored()   // back from a dropout: cancel the auto-end, resume the live counter
        writeWidgetSummary(force: true)   // home widget goes to "connected"
        resyncListsOnConnect()   // re-state ignore then watch, skipping a list we never emptied
        buzzerReassertAttempts = 0               // fresh link: the first status frame is pre-write, don't count it
        lastBuzzerMuteWrite = .distantPast       // and the slow mute retry starts over with it
        listPushAttempts.removeAll()             // and a fresh board gets a fresh convergence budget
        lastPushedEnabled = nil                  // force the next status frame to re-push the columns
        // Only a stored quiet mode (a mute) or a pick made while no board was ready writes the
        // buzzer here. Every other phone (fresh install, reinstall, second phone, a stored Buzzer)
        // mirrors the board from its first status frame instead, so a board muted elsewhere stays
        // muted. See connectBuzzerWrite. The pick made while away is then held for this link like
        // a pick made on it.
        appHeldAlertModeThisLink = false   // already cleared in didConnect; repeated at the session edge
        if let on = connectTimeBuzzerWrite { setBuzzerEnabled(on) }
        if alertModePickedWhileAway { alertModePickedWhileAway = false; appHeldAlertModeThisLink = true }
        lastGpsSent = .distantPast; sendPhoneLocation()   // push an existing fix to the freshly-connected beacon
        // Background: keep the "latest"/OTA gate current. Hop to the main actor explicitly
        // (the store is @MainActor); CB callbacks already run on main, so this is immediate.
        Task { @MainActor in FirmwareManifestStore.shared.refreshIfNeeded() }
        otaHandleReconnected()   // if we just came back from an OTA reboot, confirm or report rollback
        // The live counter preference defaults on, but the surface starts only after a real board
        // has completed its encrypted Detections subscription. A stored false is an explicit user
        // choice and is never overwritten. If this reconnect happened in the background,
        // scene-phase reconciliation starts the activity when the app next becomes active; a
        // counter a killed process left showing is taken back now (adoptLiveActivityInBackground).
        if DriveModeState.wanted,
           automaticLiveModeCanRun(hasReadySession: sessionHeldForUpdate, isDemoMode: demoMode,
                                   locationAuthorized: locationAuthorized,
                                   firstRunOnboardingActive: firstRunOnboardingActive),
           UIApplication.shared.applicationState == .active {
            resumeDriveModeIfWanted()
        }
        adoptLiveActivityInBackground()
        // The startup SYNC callback deliberately pauses the Config queue while Status/OTA
        // subscriptions settle. Resume any clear/settings writes only after READY owns the link.
        postSyncConfigDispatchPaused = false
        dispatchNextConfigWrite()
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        BLETrace.value(peripheral, characteristic, error)
        // The peripheral object survives a reconnect, but its discovered characteristic objects
        // do not. Reject a late value/read callback from the retired link by both identities.
        guard callbackBelongsToCurrentSession(
            callbackOwner: peripheral, currentOwner: self.peripheral,
            callbackChannel: characteristic,
            currentChannel: currentSessionCharacteristic(for: characteristic.uuid)) else { return }
        guard error == nil else {
            #if DEBUG
            if let error {
                print("[ACAB-ble] value update failed for \(characteristic.uuid): \(error.localizedDescription)")
            }
            #endif
            return
        }
        guard let data = characteristic.value else { return }
        switch characteristic.uuid {
        case ACABProfile.detections: ingestDetection(data)
        case ACABProfile.status:     ingestStatus(data)
        case ACABProfile.ota:        if !handlePwrNotify(data) { otaHandleNotify(data) }
        default: break
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        BLETrace.log("write done <- \(BLETrace.name(characteristic.uuid)) \(BLETrace.err(error))")
        // CoreBluetooth reuses the CBPeripheral object across reconnects. Characteristic identity
        // is the session boundary here: a delayed response carrying the retired characteristic
        // must not consume the replacement session's in-flight KEY tag and falsely open the ACK
        // barrier. didConnect clears configChar until fresh discovery installs the new object.
        guard characteristic.uuid == ACABProfile.config,
              callbackBelongsToCurrentSession(
                callbackOwner: peripheral, currentOwner: self.peripheral,
                callbackChannel: characteristic, currentChannel: configChar) else { return }
        guard let completed = configWriteInFlight else {
            if error != nil { retryManagedListsAfterConfigWriteFailure() }
            return
        }
        configWriteInFlight = nil
        let shouldContinue = handleConfigWriteResult(
            completed.purpose, success: error == nil)
        if shouldContinue { dispatchNextConfigWrite() }
    }

    private func handleConfigWriteResult(_ purpose: ConfigWritePurpose,
                                         success: Bool) -> Bool {
        switch purpose {
        case .normal:
            if !success { retryManagedListsAfterConfigWriteFailure() }
            return true

        case .handshake(let completed):
            let transition = bufferHandshakeTransition(completed: completed, success: success)
            if transition.failed {
                failBufferHandshake(at: completed)
                return false
            }
            if let next = transition.next, !enqueueBufferHandshakeWrite(next) {
                failBufferHandshake(at: next)
                return false
            }
            if transition.complete {
                let completion = bufferHandshakeCompletion
                bufferHandshakeCompletion = nil
                switch completion {
                case .startup:
                    // Keep later Config work (including a clear queued during KEY) parked until
                    // the post-sync Status/OTA chain reaches READY. Otherwise a clear could start
                    // its rekey transaction while the startup readiness callbacks are still live.
                    postSyncConfigDispatchPaused = true
                    advancePostSyncReadyChain()
                    return false
                case .rekeyAfterClear: readStatusValue()
                case nil:
                    failBufferHandshake(at: completed)
                    return false
                }
            }
            return true

        case .clearLog:
            guard success else {
                resetConfigWriteQueue()
                connectHint = .secureSetup("Offline history was not cleared. Reconnect and try again.")
                disconnect()
                return false
            }
            resetReplayCursorAfterClearAck()
            guard let key = bufferKeyHex(),
                  startBufferHandshake(key: key, completion: .rekeyAfterClear) else {
                failBufferHandshake(at: .key)
                return false
            }
            return true
        }
    }

    /// Write-without-response back-pressure: CoreBluetooth calls this when its send buffer
    /// has room again. The OTA streamer parks here when a write returns "not ready" and
    /// resumes from this callback, so we never overrun the link.
    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        BLETrace.log("ready to send write without response")
        guard self.peripheral === peripheral else { return }
        otaResumeStreaming()
    }
}

// MARK: - CLLocationManagerDelegate

extension BLEManager: CLLocationManagerDelegate {
    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let hadCurrentFix = currentLocationCoord != nil
        lastFix = locations.last
        if demoMode, demoNeedsRelocate, let c = lastCoord {   // snap the demo hits onto the user once a fix arrives
            demoNeedsRelocate = false
            placeDemoDetections(around: c)
        }
        // A permanent-only rule set cannot change with a fix, so skip the per-sample O(rules)
        // rebuild unless some rule is time- or place-scoped (Drive mode delivers ~1 fix/s for
        // hours); refreshMutePolicy's minute timer still re-evaluates scoped rules regardless.
        // Android guards its location-driven republish the same way.
        if ignored.contains(where: { $0.expiresAt != nil || $0.isPlaceScoped }) {
            rebuildActiveIgnoredMacSet()
        }
        let after = activeIgnoredMacSet
        if awaitingHereFix, currentLocationCoord != nil {
            awaitingHereFix = false
            updateLocationDesiredAccuracy()
        }
        if after != publishedActiveIgnoredMacs {
            publishDetections()
        } else if hadCurrentFix != (currentLocationCoord != nil) {
            // `lastFix` is intentionally not @Published (publishing every GPS sample would redraw
            // the entire app). The first usable fix still has to wake a waiting HERE-mute dialog.
            objectWillChange.send()
        }
        sendPhoneLocation()
    }
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        locationAuthorizationStatus = manager.authorizationStatus
        switch manager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            // Just-granted, mid-session: start only if something is actually waiting on a fix.
            // This callback also fires the moment the delegate is assigned in init(), which is why
            // it must never start unconditionally.
            startLocationIfNeeded()
            if DriveModeState.wanted,
               automaticLiveModeCanRun(hasReadySession: sessionHeldForUpdate, isDemoMode: demoMode,
                                       locationAuthorized: locationAuthorized,
                                       firstRunOnboardingActive: firstRunOnboardingActive),
               UIApplication.shared.applicationState == .active {
                resumeDriveModeIfWanted()
            }
        default:
            awaitingHereFix = false
            updateLocationDesiredAccuracy()
            manager.stopUpdatingLocation()   // revoked mid-session
            manager.allowsBackgroundLocationUpdates = false
            // A real Live Activity without the Location residency guarantee can outlive the app's
            // reconnect timer and freeze on a stale state. End the surface but preserve wanted so
            // restoring permission can start it again.
            if driveModeOn, !demoMode { suspendDriveModeForLinkEnd() }
        }
        // Revoking Location makes every place rule inactive immediately; reveal its retained rows
        // and refresh Live Mode instead of waiting for an unrelated BLE publication.
        rebuildActiveIgnoredMacSet()
        if activeIgnoredMacSet != publishedActiveIgnoredMacs { publishDetections() }
    }
}

extension BLEManager {
    /// Can a fresh status frame be asked of the board now? Never in sample data, which has no
    /// board to ask. The Beacon page's refresh button and the Mac's menu bar both read it.
    var canRefreshBoardStatus: Bool {
        !demoMode && connectionState == .connected && sessionReady
            && !isReconnecting && !combinedState.isRunning
    }

    /// Board writes require the authenticated config session and a current status baseline. Phone
    /// preferences remain available while this is false, which is the practical value of splitting
    /// the two groups instead of dimming the whole page during reconnect/update windows.
    var hardwareControlsEnabled: Bool {
        demoMode || (connectionState == .connected && sessionReady
            && !isReconnecting && status != nil && !combinedState.isRunning
            && status?.nrfUpdating != true)
    }
}
