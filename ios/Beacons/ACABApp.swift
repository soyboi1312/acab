import SwiftUI

/// App entry point. One BLEManager lives here and flows down as an environment object.
@main
struct ACABApp: App {
    @UIApplicationDelegateAdaptor(LaunchDelegate.self) private var launchDelegate
    @StateObject private var ble = BLEManager.shared
    @StateObject private var manifest = FirmwareManifestStore.shared
    @StateObject private var alpr = ALPRStore.shared
    @StateObject private var contrast = ContrastPreference.shared
    @Environment(\.scenePhase) private var scenePhase
    #if targetEnvironment(macCatalyst) && BLE_TRACE
    @State private var showUSBConsole = false
    #endif

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(ble)
                .environmentObject(manifest)
                .environmentObject(alpr)
                .environmentObject(contrast)
                // Puts the "always use higher contrast" trait override on the window as soon as
                // the window exists; the colours themselves read the trait (see ACABTheme).
                .background(WindowTraitApplier())
                .preferredColorScheme(.dark)
                .tint(ACABTheme.tint)
                .onAppear {
                    // Non-blocking: refresh the firmware manifest in the background so the
                    // Device screen can show the live "latest" and offer OTA when eligible.
                    manifest.refreshIfNeeded()
                    // The known-ALPR map layer freshens itself: ALPRStore.init loads its cache
                    // and then asks for the manifest when a check is due (ALPRStore.autoCheckDue).
                    #if DEBUG
                    // Launch with `-demo` in the scheme to load canned detections.
                    let args = ProcessInfo.processInfo.arguments
                    let demo = args.contains("-demo")
                    // `-boardKind ouiSpy|meshDetect` names the board kind for screenshots: a
                    // display-only remembered row, or with `-demo` the sample frame's label.
                    // Applied before the seed below, which reads it.
                    if let kind = boardKindLaunchArgument(args) {
                        ble.applyDebugBoardKind(kind, demo: demo)
                    }
                    if demo {
                        ble.seedDemoData(showTour: false)
                        if args.contains("-demoStream") { ble.startDebugDemoStream() }
                    }
                    // `-bluetoothIdle` (simulator startup-screen shots) is not parsed here: it has
                    // to act before the manager would create its CBCentralManager, so BLEManager
                    // reads it when it is built (BLEManager.debugBluetoothIdleAtLaunch).
                    #endif
                    // Cold launch: reconcile here too, not only from the scenePhase change below.
                    // This is the launch that has to RESUME Drive mode after a force-quit, and
                    // onChange fires only on a transition, so leaning on it alone would make the
                    // resume depend on SwiftUI delivering .inactive before .active. Harmless
                    // twice over: startDriveMode adopts an already-running activity rather than
                    // opening a second one, and if this call is too early for iOS to permit a
                    // start, the .active pass below retries. Not in the background: a Bluetooth-
                    // restoration relaunch builds this scene too, with no session ready yet, and
                    // reconciling then would end the counter the killed process left up
                    // (BLEManager.adoptLiveActivityInBackground takes it back instead).
                    if UIApplication.shared.applicationState != .background { ble.reconcileDriveMode() }
                }
                .onChange(of: scenePhase) { _, phase in
                    // Back to the foreground: re-sync Drive mode with the system (the Control
                    // Center toggle or the Live Activity End button may have changed it), and
                    // resume it if the user never turned it off (see DriveModeState).
                    if phase == .active { ble.reconcileDriveMode() }
                }
                #if targetEnvironment(macCatalyst) && BLE_TRACE
                .sheet(isPresented: $showUSBConsole) { USBConsoleView().preferredColorScheme(.dark) }
                #endif
                // The Mac's sheets take the window's size (macWindowSheet). Last, so every sheet
                // above, the USB Console's included, is inside it.
                .macWindowSizeReader()
        }
        #if targetEnvironment(macCatalyst) && BLE_TRACE
        // Beacons Dev on the Mac only: a read-only view of a plugged-in board's USB serial port.
        .commands {
            CommandMenu("Debug") {
                Button("USB Console…") { showUSBConsole = true }
                    .keyboardShortcut("u", modifiers: [.command, .option])
            }
        }
        #endif
    }
}

/// Builds BLEManager during launch. When iOS relaunches the app in the background to hand back
/// the Bluetooth links it kept (BLEManager.willRestoreState), it hands them only to a central
/// created while the app launches, and drops them if none checks in within 15 s; the
/// @StateObject above is built only when SwiftUI gets to the scene.
/// A UIResponder, as UIKit's own app delegates are: it shapes the Mac menu bar, and as the last
/// responder in the chain it handles that menu bar's own items.
final class LaunchDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        _ = BLEManager.shared
        return true
    }

    #if targetEnvironment(macCatalyst)
    /// The Mac menu bar. UIKit, not SwiftUI's .commands: on Mac Catalyst a CommandGroup placed at
    /// importExport, newItem or textEditing never shows (macOS 27.2, 2026-12-09).
    override func buildMenu(with builder: UIMenuBuilder) {
        super.buildMenu(with: builder)
        guard builder.system == .main else { return }
        func item(_ title: String, _ command: MacMenuCommand) -> UICommand {
            UICommand(title: title, action: #selector(macMenu(_:)), propertyList: command.rawValue)
        }
        func key(_ title: String, _ input: String, _ command: MacMenuCommand,
                 _ flags: UIKeyModifierFlags = .command) -> UIKeyCommand {
            UIKeyCommand(title: title, action: #selector(macMenu(_:)), input: input,
                         modifierFlags: flags, propertyList: command.rawValue)
        }
        func inline(_ children: [UIMenuElement]) -> UIMenu {
            UIMenu(options: .displayInline, children: children)
        }
        // This Mac's settings, in a sheet (RootView). The board's own stay on the Beacon tab.
        builder.insertSibling(inline([key("Settings…", ",", .settings)]), afterMenu: .about)
        // File > Duplicate, Move, Rename… and Export As… are UIKit's document items; no documents here.
        builder.remove(menu: .document)
        builder.insertChild(inline([key("Export Shown Rows as CSV…", "e", .export),
                                    key("Export Shown Rows as GPX…", "e", .exportGPX, [.command, .shift])]),
                            atStartOfMenu: .file)
        // The connect screen's own row (ConnectView.savedLogCard), for a hand on the keyboard.
        builder.insertChild(inline([item("View Saved Log…", .savedLog)]), atStartOfMenu: .file)
        // Edit > Find's text-view items find nothing here; ⌘F is the Log's search.
        builder.remove(menu: .find)
        // Edit > Copy is greyed out with a Log row selected and never asks this delegate
        // (macOS 27.2, 2026-12-09), so rows get an item of their own. Edit > Select All does ask
        // (selectAll below).
        builder.insertSibling(inline([key("Copy Row", "c", .copyRows, [.command, .shift]),
                                      key("Find in Log", "f", .find)]), afterMenu: .standardEdit)
        // The toolbar holds the shown tab's own buttons, so it neither hides nor customizes.
        builder.remove(menu: .toolbar)
        builder.insertChild(inline([key("Status", "1", .status), key("Map", "2", .map),
                                    key("Log", "3", .log), key("Beacon", "4", .beacon),
                                    inline([key("Refresh Beacon Status", "r", .refresh)]),
                                    // The Map's two display switches (its options popover has
                                    // them too). The camera layers stay there, beside the note
                                    // on what turning them on fetches.
                                    inline([item("Mac Breadcrumb Trails", .mapBreadcrumbs),
                                            item("Icon Labels", .mapLabels)]),
                                    inline([key("Back", "[", .back)])]),
                            atStartOfMenu: .view)
        let log = UIMenu(title: "Log", identifier: UIMenu.Identifier("tech.beacons.menu.log"), children: [
            inline([item("Sort by Newest", .sortNewest), item("Sort by Strongest Signal", .sortStrongest)]),
            inline([item("Offline Only", .offlineOnly)]),
            inline([item("Pause Live Feed", .pauseFeed), item("Mark Seen", .markSeen)]),
            inline([item("Mute Selected Devices", .muteSelected)]),
            inline([item("Clear Log…", .clearLog)]),
        ])
        builder.insertSibling(log, afterMenu: .view)
        let beacon = UIMenu(title: "Beacon", identifier: UIMenu.Identifier("tech.beacons.menu.beacon"), children: [
            inline([item("Scan for Beacons", .scan), item("Disconnect", .disconnect)]),
            inline([item("Store Detections Offline", .bufferToggle), item("Desert Mode", .desertToggle)]),
            inline([item("Check for Firmware Update…", .firmwareCheck)]),
        ])
        builder.insertSibling(beacon, afterMenu: log.identifier)
        // No ⌘?: macOS keeps ⇧⌘/ for the Help menu's own search, and Catalyst shows no ⌘? here.
        builder.replaceChildren(ofMenu: .help) { _ in
            [item("Beacons Help", .help), item("Setup + Pairing Help", .setupHelp),
             item("Report an Issue…", .reportIssue)]
        }
    }

    @objc func macMenu(_ sender: UICommand) {
        guard let raw = sender.propertyList as? String, let command = MacMenuCommand(rawValue: raw),
              MacMenu.allows(command) else { return }
        if MacMenu.perform(command) { return }
        NotificationCenter.default.post(name: MacMenu.notification, object: command)
    }

    /// Edit > Select All, for the rows of the Log in front. A text field in front answers it
    /// first, for its own text.
    override func selectAll(_ sender: Any?) {
        guard MacMenu.allows(.selectAll) else { return }
        NotificationCenter.default.post(name: MacMenu.notification, object: MacMenuCommand.selectAll)
    }

    /// macMenu and selectAll ask MacMenu.allows too, not only this: an item pressed through
    /// accessibility without its menu opening fired with no check at all (macOS 27.2, 2026-12-09).
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(selectAll(_:)) { return MacMenu.allows(.selectAll) }
        guard action == #selector(macMenu(_:)) else { return super.canPerformAction(action, withSender: sender) }
        guard let raw = (sender as? UICommand)?.propertyList as? String,
              let command = MacMenuCommand(rawValue: raw) else { return false }
        return MacMenu.allows(command)
    }

    /// The checkmarks, and the titles that follow what is on screen.
    override func validate(_ command: UICommand) {
        super.validate(command)
        guard command.action == #selector(macMenu(_:)), let raw = command.propertyList as? String,
              let item = MacMenuCommand(rawValue: raw) else { return }
        if let title = MacMenu.title(for: item) { command.title = title }
        if let on = MacMenu.isOn(item) { command.state = on ? .on : .off }
    }
    #endif
}

#if targetEnvironment(macCatalyst)
/// What a Mac menu item asks of the window. MacMenu.perform does the ones that need no view. The
/// rest are posted as the object of MacMenu.notification: MainTabView acts on the tab ones (find
/// and the exports go on to DetectionsView), the Log in front on its own, RootView on the help
/// and settings sheets, ConnectView on savedLog, the Beacon page on its two board switches and
/// firmwareCheck, and a page that asks before it is left on back (MacOwnsBack).
enum MacMenuCommand: String {
    // One case per menu item: UIKit drops a second item with the same action and value.
    case settings, status, map, log, beacon, refresh, find, export, help, savedLog
    case exportGPX, copyRows, selectAll
    case sortNewest, sortStrongest, offlineOnly, pauseFeed, markSeen, muteSelected, clearLog
    case mapBreadcrumbs, mapLabels, back
    case scan, disconnect, bufferToggle, desertToggle, firmwareCheck
    case setupHelp, reportIssue

    /// MainTabView's tag for an item that shows a tab.
    var tab: Int? {
        switch self {
        case .status: 0
        case .map: 1
        case .log, .find, .export, .exportGPX: 2
        case .beacon, .refresh, .bufferToggle, .desertToggle, .firmwareCheck: 3
        default: nil
        }
    }

    /// Where an item works: on the main tabs, on the connect screen that covers them, on a Log
    /// in front (the Log tab, or the saved-log sheet's Log), or anywhere. MacMenu.allows
    /// enforces it, for the menu's greyed items and for the action.
    enum Scope { case tabs, connectScreen, log, tabsOrLog, always }

    var scope: Scope {
        switch self {
        case .help, .settings, .setupHelp, .reportIssue, .back: .always
        case .savedLog, .scan: .connectScreen
        case .find, .export, .exportGPX: .tabsOrLog
        case .copyRows, .selectAll, .sortNewest, .sortStrongest, .offlineOnly, .pauseFeed,
             .markSeen, .muteSelected, .clearLog: .log
        case .status, .map, .log, .beacon, .refresh, .mapBreadcrumbs, .mapLabels, .disconnect,
             .bufferToggle, .desertToggle, .firmwareCheck: .tabs
        }
    }
}

/// What the Log in front shows, for the Log menu's checkmarks, titles and greyed items.
/// DetectionsView keeps MacMenu.log equal to it.
struct MacLogMenuState: Equatable {
    var sort = DetectionLogSort.newest
    var offlineOnly = false
    var paused = false
    /// Rows selected.
    var selected = 0
    /// The log holds rows. The Log's own tools button is greyed without them too.
    var hasRows = false
    /// Rows are shown and can be selected (the two-pane layout).
    var canSelect = false
    /// The saved-log sheet's Log, not the Log tab.
    var inSheet = false
}

@MainActor
enum MacMenu {
    nonisolated static let notification = Notification.Name("acabMacMenu")
    /// RootView.mainIsUsable, mirrored for LaunchDelegate.canPerformAction.
    static var tabsShown = false
    /// What the Log tab shows while it is the shown tab, and the saved-log sheet's Log while it
    /// is that sheet's shown half (MacLogMenuPublisher).
    static var tabLog: MacLogMenuState?
    static var sheetLog: MacLogMenuState?
    /// The Log in front, nil while none is: under a sheet only that sheet's own Log can be.
    static var log: MacLogMenuState? { covered ? sheetLog : tabLog }
    /// MainTabView's shown tab, by its tag.
    static var tab = 0
    /// A Beacon item that the Beacon page does (its two board switches, firmwareCheck), parked
    /// here until the page takes it: the page may not be loaded when the item is chosen.
    static var pendingBeacon: MacMenuCommand?
    /// The pages on screen that ask before they are left (MacOwnsBack), each by how many sheets
    /// were over the window when it appeared.
    static var backOwnerDepths: [Int] = []
    /// Set while such a page on the Beacon tab's stack holds something its question protects (a
    /// capture under way), on screen or with another tab in front. The Beacon items that reopen
    /// the Beacon tab at another page are greyed meanwhile: they would drop the page without its
    /// question. Weak, and the page's own state holds the object, so a page that goes away any
    /// other way leaves nothing set.
    static weak var guardedPage: AnyObject?
    /// Does the connect screen draw its saved-log row (ConnectView.connectRows)? File > View Saved
    /// Log… works exactly then. Never in sample data, whose store must not be exported there.
    static var savedLogShown: Bool {
        !BLEManager.shared.demoMode && !BLEManager.shared.logDetections.isEmpty
    }
    /// How many sheets, alerts or dialogs are stacked over a window. Every window, not the key
    /// one, which a background app does not have.
    static var coverDepth: Int {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        return windows.map { (window: UIWindow) -> Int in
            var depth = 0, top = window.rootViewController?.presentedViewController
            while let over = top { depth += 1; top = over.presentedViewController }
            return depth
        }.max() ?? 0
    }
    /// Is a window under a sheet, alert or save dialog? The menu items ask (allows), and Return
    /// on the connect screen.
    static var covered: Bool { coverDepth > 0 }

    /// The navigation stack on screen that has a page to go back from: the top sheet's when a
    /// sheet is up, else the window's.
    static var backStack: UINavigationController? {
        func deepest(_ vc: UIViewController) -> UINavigationController? {
            guard vc.viewIfLoaded?.window != nil else { return nil }
            for child in vc.children { if let hit = deepest(child) { return hit } }
            return (vc as? UINavigationController).flatMap { $0.viewControllers.count > 1 ? $0 : nil }
        }
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        guard var top = (windows.first { $0.isKeyWindow } ?? windows.first)?.rootViewController else { return nil }
        while let over = top.presentedViewController { top = over }
        return deepest(top)
    }

    /// Is this item live now? Its scope first, then what the item itself needs. No item works
    /// while a sheet, alert or save dialog covers the window: it would act on the tabs behind
    /// it, or ask for a second sheet that SwiftUI holds and shows once the first one closes.
    /// The saved-log sheet's own Log is the one exception, and Back, which goes back in
    /// whatever is on top.
    static func allows(_ command: MacMenuCommand) -> Bool {
        let depth = coverDepth, ble = BLEManager.shared
        // Not on the connect screen: the tabs under it are still loaded, with their pushed pages.
        if command == .back { return (depth > 0 || tabsShown) && backStack != nil }
        let onTabs = tabsShown && depth == 0
        // The saved-log sheet's Log with nothing over that sheet, or the Log tab's.
        let logInFront = log != nil && (depth == 1 || onTabs)
        switch command.scope {
        case .always: guard depth == 0 else { return false }
        case .tabs: guard onTabs else { return false }
        case .connectScreen: guard !tabsShown, depth == 0 else { return false }
        case .log: guard logInFront else { return false }
        case .tabsOrLog: guard onTabs || logInFront else { return false }
        }
        switch command {
        case .savedLog: return savedLogShown
        case .export, .exportGPX: return !ble.logDetections.isEmpty
        case .copyRows, .muteSelected: return (log?.selected ?? 0) > 0
        case .mapBreadcrumbs, .mapLabels: return tab == 1
        case .selectAll: return log?.canSelect == true
        case .sortNewest, .sortStrongest, .offlineOnly, .pauseFeed, .markSeen, .clearLog:
            return log?.hasRows == true
        case .refresh: return ble.canRefreshBoardStatus
        // The two states in which the connect screen has its scan button (ConnectView.showsScanPanel).
        case .scan: return ble.connectionState == .idle || ble.connectionState == .scanning
        // Not during an update, as on the Beacon page's own button (DeviceView.disconnectButton).
        case .disconnect: return ble.demoMode || !(ble.otaState.isRunning || ble.combinedState.isRunning)
        // The Firmware row is a board row too (DeviceView.rowView).
        case .bufferToggle, .desertToggle, .firmwareCheck:
            return ble.hardwareControlsEnabled && guardedPage == nil
        default: return true
        }
    }

    /// The title of an item whose words follow what is on screen; nil for a fixed one.
    static func title(for command: MacMenuCommand) -> String? {
        let ble = BLEManager.shared
        switch command {
        case .pauseFeed: return log?.paused == true ? "Resume Live Feed" : "Pause Live Feed"
        case .clearLog: return ble.demoMode ? "Clear Sample…" : "Clear Log…"
        case .copyRows:
            let n = log?.selected ?? 0
            return n > 1 ? "Copy \(n) Rows" : "Copy Row"
        case .muteSelected: return (log?.selected ?? 0) == 1 ? "Mute Selected Device" : "Mute Selected Devices"
        case .scan: return ble.connectionState == .scanning ? "Stop Scanning" : "Scan for Beacons"
        case .disconnect: return ble.demoMode ? sampleBannerExitLabel : "Disconnect"
        default: return nil
        }
    }

    /// The checkmark of an item that has one; nil for the rest.
    static func isOn(_ command: MacMenuCommand) -> Bool? {
        switch command {
        case .status, .map, .log, .beacon: return tabsShown && command.tab == tab
        case .sortNewest: return log?.sort == .newest
        case .sortStrongest: return log?.sort == .strongest
        case .offlineOnly: return log?.offlineOnly == true
        case .mapBreadcrumbs, .mapLabels: return UserDefaults.standard.bool(forKey: mapKey(command))
        // What the board last reported. The page's own switch is ahead of it between a change
        // and the board's answer, and the page leaves the switch alone when one of these items
        // is chosen in that time (DeviceView.macTakeMenuCommand).
        case .bufferToggle: return BLEManager.shared.status?.bufferingOn == true
        case .desertToggle: return BLEManager.shared.status?.desertMode == true
        default: return nil
        }
    }

    /// MapTabView's own @AppStorage keys for its two display switches, both off by default.
    private static func mapKey(_ command: MacMenuCommand) -> String {
        command == .mapBreadcrumbs ? "map.showBreadcrumbs" : "map.showLabels"
    }

    /// Does the items that need no view, and says so. The others are posted (LaunchDelegate.macMenu).
    static func perform(_ command: MacMenuCommand) -> Bool {
        let ble = BLEManager.shared
        switch command {
        case .mapBreadcrumbs, .mapLabels:
            UserDefaults.standard.set(isOn(command) != true, forKey: mapKey(command))
        case .back:
            // A page in front that asks before it is left takes this as its own Back button.
            if backOwnerDepths.contains(coverDepth) { return false }
            backStack?.popViewController(animated: true)
        case .scan: ble.connectionState == .scanning ? ble.stopScan() : ble.startScanFromUser()
        case .disconnect: ble.demoMode ? ble.exitDemo() : ble.disconnect()
        case .reportIssue:
            if let url = URL(string: "https://github.com/soyboitech/beacons/issues") { UIApplication.shared.open(url) }
        // The Beacon page does these (DeviceView.macTakeMenuCommand). Its own switches flip, so
        // a switch holds what was asked until the board confirms, says so when the board does
        // not, and has its cautions beside it. Nothing here writes to the board.
        case .bufferToggle, .desertToggle, .firmwareCheck:
            pendingBeacon = command
            return false
        default: return false
        }
        return true
    }
}
#endif
