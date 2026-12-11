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
        builder.insertChild(inline([key("Export Shown Rows as CSV…", "e", .export)]), atStartOfMenu: .file)
        // The connect screen's own row (ConnectView.savedLogCard), for a hand on the keyboard.
        builder.insertChild(inline([UICommand(title: "View Saved Log…", action: #selector(macMenu(_:)),
                                              propertyList: MacMenuCommand.savedLog.rawValue)]),
                            atStartOfMenu: .file)
        // Edit > Find's text-view items find nothing here; ⌘F is the Log's search.
        builder.remove(menu: .find)
        builder.insertSibling(inline([key("Find in Log", "f", .find)]), afterMenu: .standardEdit)
        // The toolbar holds the shown tab's own buttons, so it neither hides nor customizes.
        builder.remove(menu: .toolbar)
        builder.insertChild(inline([key("Status", "1", .status), key("Map", "2", .map),
                                    key("Log", "3", .log), key("Beacon", "4", .beacon),
                                    inline([key("Refresh Beacon Status", "r", .refresh)])]),
                            atStartOfMenu: .view)
        // No ⌘?: macOS keeps ⇧⌘/ for the Help menu's own search, and Catalyst shows no ⌘? here.
        builder.replaceChildren(ofMenu: .help) { _ in
            [UICommand(title: "Beacons Help", action: #selector(macMenu(_:)),
                       propertyList: MacMenuCommand.help.rawValue)]
        }
    }

    @objc func macMenu(_ sender: UICommand) {
        guard let raw = sender.propertyList as? String, Self.macMenuAllows(raw),
              let command = MacMenuCommand(rawValue: raw) else { return }
        NotificationCenter.default.post(name: MacMenu.notification, object: command)
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        guard action == #selector(macMenu(_:)) else { return super.canPerformAction(action, withSender: sender) }
        guard let raw = (sender as? UICommand)?.propertyList as? String else { return false }
        return Self.macMenuAllows(raw)
    }

    /// Each item works where its MacMenuCommand.scope says: most need the tabs on screen. None
    /// while a sheet, alert or save dialog covers the window: they would act on the tabs behind
    /// it, or ask for a second sheet that SwiftUI holds and shows once the first one closes.
    /// macMenu asks too, not only canPerformAction: an item pressed through accessibility
    /// without its menu opening fired with no check at all (macOS 27.2, 2026-12-09).
    private static func macMenuAllows(_ raw: String) -> Bool {
        guard !MacMenu.covered, let command = MacMenuCommand(rawValue: raw) else { return false }
        switch command.scope {
        case .always: return true
        case .tabs: return MacMenu.tabsShown
        // View Saved Log… is the connect screen's one item so far.
        case .connectScreen: return !MacMenu.tabsShown && MacMenu.savedLogShown
        }
    }
    #endif
}

#if targetEnvironment(macCatalyst)
/// What a Mac menu item asks of the window: MainTabView acts on the tab ones (find and export go
/// on to DetectionsView), RootView on help and settings, ConnectView on savedLog. Posted as the
/// object of MacMenu.notification.
enum MacMenuCommand: String {
    // One case per menu item: UIKit drops a second item with the same action and value.
    case settings, status, map, log, beacon, refresh, find, export, help, savedLog

    /// MainTabView's tag for a tab item.
    var tab: Int? {
        switch self {
        case .status: 0
        case .map: 1
        case .log, .find, .export: 2
        case .beacon, .refresh: 3
        case .settings, .help, .savedLog: nil
        }
    }

    /// Where an item works: on the main tabs, on the connect screen that covers them, or both.
    /// LaunchDelegate.macMenuAllows enforces it, for the menu's greyed items and for the action.
    enum Scope { case tabs, connectScreen, always }

    var scope: Scope {
        switch self {
        case .help, .settings: .always
        case .savedLog: .connectScreen
        case .status, .map, .log, .beacon, .refresh, .find, .export: .tabs
        }
    }
}

enum MacMenu {
    static let notification = Notification.Name("acabMacMenu")
    /// RootView.mainIsUsable, mirrored for LaunchDelegate.canPerformAction.
    static var tabsShown = false
    /// Does the connect screen draw its saved-log row (ConnectView.connectRows)? File > View Saved
    /// Log… works exactly then. Never in sample data, whose store must not be exported there.
    @MainActor static var savedLogShown: Bool {
        !BLEManager.shared.demoMode && !BLEManager.shared.logDetections.isEmpty
    }
    /// Is a window under a sheet, alert or save dialog? Every window, not the key one, which a
    /// background app does not have. The menu items ask, and Return on the connect screen.
    @MainActor static var covered: Bool {
        UIApplication.shared.connectedScenes.contains { scene in
            (scene as? UIWindowScene)?.windows.contains { $0.rootViewController?.presentedViewController != nil } == true
        }
    }
}
#endif
