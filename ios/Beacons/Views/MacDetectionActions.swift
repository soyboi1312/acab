#if targetEnvironment(macCatalyst)
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// Mac only. What a menu outside the details page needs: a Log row's and a map pin's right-click
// menu mute, watch and copy with the page's own rules and words. Also the modifier keys a click
// in the Log was made with.

/// Puts text on the pasteboard the way the details page's Copy MAC Address does on an iPhone: kept
/// off Universal Clipboard and gone after 60 s. macOS does not honour a pasteboard item's expiry
/// date (27.2, 2026-12-09), so the Mac empties the pasteboard itself, unless something else has
/// been copied since.
func macCopyPrivately(_ text: String) {
    _ = macClearPrivateCopyAtQuit
    let board = UIPasteboard.general
    board.setItems([[UTType.utf8PlainText.identifier: text]], options: [.localOnly: true])
    let mine = board.changeCount
    macPrivateCopy = mine
    DispatchQueue.main.asyncAfter(deadline: .now() + 60) {
        if board.changeCount == mine { board.items = [] }
    }
}

/// The pasteboard's change count right after this app's last private copy.
private var macPrivateCopy: Int?
/// Set up by the first private copy. The 60 s timer ends with the app, so a quit (closing the
/// window is one) empties the pasteboard too, by the timer's rule.
private let macClearPrivateCopyAtQuit: Void = {
    _ = NotificationCenter.default.addObserver(forName: UIApplication.willTerminateNotification,
                                               object: nil, queue: .main) { (_: Notification) in
        let board = UIPasteboard.general
        if board.changeCount == macPrivateCopy { board.items = [] }
    }
}()

extension BLEManager {
    /// Rows as CSV text for the pasteboard, with no place in it: where this Mac was, where an
    /// aircraft was and where its operator stood are blank. An exported file keeps them.
    static func macRowsText(_ rows: [CSVRowInput]) -> String {
        ContributionCsv.redact(buildCSV(rows), blankColumns: ContributionCsv.blankColumns(
            includeObserverLocation: false, includeDroneLocation: false, includeOperatorLocation: false))
    }

    /// Mutes from a menu. Nil when there is nothing to say, otherwise what to tell the user: a
    /// refusal in the details page's words, or the one caveat that makes a mute that landed look
    /// broken. A menu has no room for the page's footnote, so a permanent mute of a body cam by
    /// its serial says, in the batch mute's words, that an older beacon keeps sounding for it.
    func macMute(_ d: Detection, scope: MuteScope) -> MacDetectionPrompt? {
        // Read before the mute: the caveat is about the entry this mute writes (muteEntryCaveats).
        let bySerial = muteEntryCaveats(for: d, replacing: muteRule(for: d)).boardNeedsUpdate
        guard ignoreDevice(d, scope: scope) else {
            return .notice(title: "Couldn't mute device",
                           message: DetectionDetailView.muteRefusalText(muteRefusal(for: d, scope: scope)))
        }
        guard bySerial, case .permanent = scope else { return nil }
        return .notice(title: "Device muted",
                       message: batchMuteMessage(muted: 1, refused: 0, bodyCamBySerial: true))
    }

    /// Watch or stop watching from a menu, by the details page's rule: a rotating address is
    /// confirmed first (`confirmed` is the answer to that prompt). Nil when there is nothing to
    /// ask or say.
    func macToggleWatch(_ d: Detection, confirmed: Bool = false) -> MacDetectionPrompt? {
        if isWatched(d) { unwatch(d); return nil }
        if !confirmed, DetectionDetailView.watchNeedsConfirm(d) { return .rotatingWatch(d) }
        watchDevice(d)
        guard watchlistFull else { return nil }
        // Taken here, in the same pass that set it: a details page shows its own alert for this
        // flag, and with no page open the flag would wait for the next one.
        watchlistFull = false
        return .notice(title: "Watchlist full", message: DetectionDetailView.watchlistFullText)
    }
}

/// What a menu's action has to ask or say once the menu has closed.
enum MacDetectionPrompt {
    case notice(title: String, message: String)
    case rotatingWatch(Detection)
}

/// Shows a `MacDetectionPrompt`. On the view that owns the menus, not on a row: a row can scroll
/// away or leave the list while its prompt is up.
struct MacDetectionPrompts: ViewModifier {
    @Binding var prompt: MacDetectionPrompt?
    let ble: BLEManager

    private var notice: (title: String, message: String)? {
        if case .notice(let title, let message)? = prompt { return (title, message) }
        return nil
    }
    private var candidate: Detection? {
        if case .rotatingWatch(let d)? = prompt { return d }
        return nil
    }

    func body(content: Content) -> some View {
        content
            .alert(notice?.title ?? "", isPresented: Binding(
                get: { notice != nil }, set: { if !$0, notice != nil { prompt = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(notice?.message ?? "")
            }
            // Clears only its own prompt: Watch Anyway can leave a notice (a full list) in the
            // slot, which must outlive this dialog's dismissal.
            .confirmationDialog("Watch a rotating address?", isPresented: Binding(
                get: { candidate != nil }, set: { if !$0, candidate != nil { prompt = nil } }
            ), titleVisibility: .visible, presenting: candidate) { (d: Detection) in
                Button("Watch Anyway") { prompt = ble.macToggleWatch(d, confirmed: true) }
                Button("Cancel", role: .cancel) {}
            } message: { (d: Detection) in
                Text(DetectionDetailView.watchWarningBody(for: d.type))
            }
    }
}

/// A detection's right-click menu: watch, mute by scope, copy the address. The same items on a
/// Log row and on a map pin. Reads the live row when the menu opens, as the details page does.
struct MacDetectionMenu: View {
    let detection: Detection
    @ObservedObject var ble: BLEManager
    @Binding var prompt: MacDetectionPrompt?

    var body: some View {
        let d = ble.detection(for: detection.id) ?? detection
        let watched = ble.isWatched(d)
        Button(watched ? "Stop Watching" : "Watch", systemImage: watched ? "star.slash" : "star") {
            prompt = ble.macToggleWatch(d)
        }
        // The scopes stay with a rule in place: a rule that is not in force now (a place left
        // behind, a timed mute just over) leaves the row unmuted, and a scope edits that rule.
        let ruled = ble.muteRule(for: d) != nil
        if ruled { Button("Unmute", systemImage: "bell") { ble.unignore(d) } }
        Menu(ruled ? "Change Mute" : "Mute", systemImage: "bell.slash") {
            Button("Permanently") { prompt = ble.macMute(d, scope: .permanent) }
            Button("For 1 Hour") { prompt = ble.macMute(d, scope: .oneHour) }
            Button("For 24 Hours") { prompt = ble.macMute(d, scope: .oneDay) }
            // Only with a fix in hand. The details page offers the ways to get one.
            if ble.currentLocationCoord != nil {
                Button("At This Place (50 m)") { prompt = ble.macMute(d, scope: .here) }
            }
        }
        Divider()
        Button("Copy MAC Address", systemImage: "doc.on.doc") { macCopyPrivately(d.mac) }
    }
}

/// The modifier keys held for the last click or arrow key in the window. SwiftUI's list reports a
/// new selection without them, and on Mac Catalyst it never holds more than one row outside its
/// edit mode (macOS 27.2, 2026-12-09), so the Log reads them here and keeps its own selection.
/// What the list writes for each kind of click is at DetectionsView.macCursorMoved.
/// A right-click is not asked about here, and the list writes nothing for one.
/// A passive recognizer on the window: it is asked about every event first and takes none.
final class MacInputModifiers: NSObject, UIGestureRecognizerDelegate {
    static let shared = MacInputModifiers()
    /// Posted for every event with Shift held and without .numericPad, which an arrow key
    /// carries: the Shift key going down, a click. The key goes down one event before a
    /// Shift-click, which is in time for a view to change what the list holds for that click.
    /// The click's own event is too late (macOS 27.2, measured 2026-12-10).
    static let shiftDown = Notification.Name("MacInputModifiers.shiftDown")
    private var flags: UIKeyModifierFlags = []
    private var arrow = false
    /// -1 for the Up arrow key, 1 for Down, 0 for anything else.
    private var step = 0
    private var stamp: TimeInterval = 0

    func install(on window: UIWindow) {
        guard window.gestureRecognizers?.contains(where: { $0.delegate === self }) != true else { return }
        let tap = UITapGestureRecognizer()
        tap.allowedPressTypes = [UIPress.PressType.upArrow, .downArrow].map { NSNumber(value: $0.rawValue) }
        tap.delegate = self
        window.addGestureRecognizer(tap)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive event: UIEvent) -> Bool {
        // A click is a touch event. A key press is asked about as an event of another type, which
        // carries its modifier keys the same way (macOS 27.2, measured 2026-12-10).
        flags = event.modifierFlags
        arrow = event.type != .touches
        let keys = (event as? UIPressesEvent)?.allPresses.compactMap { $0.key?.keyCode } ?? []
        step = keys.contains(.keyboardUpArrow) ? -1 : keys.contains(.keyboardDownArrow) ? 1 : 0
        stamp = ProcessInfo.processInfo.systemUptime
        // An arrow key carries .numericPad; the Shift key itself and a click do not.
        if flags.contains(.shift), !flags.contains(.numericPad) {
            NotificationCenter.default.post(name: Self.shiftDown, object: nil)
        }
        return false
    }

    /// The keys of an event no older than `seconds`; none for anything older, so a selection that
    /// no click or key made (VoiceOver, the app itself) is a plain one.
    func recent(within seconds: TimeInterval = 1) -> (keys: UIKeyModifierFlags, arrow: Bool, step: Int) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - stamp <= seconds else { return ([], false, 0) }
        // A held arrow key repeats with no new key-down, so each read renews the keys.
        // ponytail: a key-repeat delay set over 1 s drops Shift before the first repeat.
        stamp = now
        return (flags, arrow, step)
    }
}
/// Keeps MacMenu's copy of what a Log shows current while that Log is on screen: the Log tab's
/// while its tab is the shown one, the saved-log sheet's while its Log half is.
struct MacLogMenuPublisher: ViewModifier {
    let state: MacLogMenuState
    @State private var shown = false

    func body(content: Content) -> some View {
        content
            .onAppear { shown = true; set(state) }
            .onDisappear { shown = false; set(nil) }
            // A Log on a tab that is not shown still redraws.
            .onChange(of: state) { (_: MacLogMenuState, now: MacLogMenuState) in if shown { set(now) } }
    }

    private func set(_ now: MacLogMenuState?) {
        if state.inSheet { MacMenu.sheetLog = now } else { MacMenu.tabLog = now }
    }
}

/// One write the list made to its own selection, numbered. A click on the row the list already
/// holds writes that row again, which a change of the value alone would not show.
struct MacListWrite: Equatable {
    var n = 0
    var old: Set<String> = []
    var new: Set<String> = []
}
#endif
