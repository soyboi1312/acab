import SwiftUI
import UIKit

/// The in-app "always use higher contrast" switch, and the plumbing that turns it into the
/// `accessibilityContrast` trait every ACABTheme colour already reads.
///
/// Off means "follow the system": the window inherits the iOS Increase Contrast setting. On
/// forces the trait high on every window. So switching this off while the system setting is on
/// leaves higher contrast active, and the settings copy (SettingsView.displayCard) says so.
///
/// Android twin: ContrastMode in ui/theme/ContrastMode.kt. Same two inputs (forced || system),
/// same off-follows-system rule.
@MainActor
final class ContrastPreference: ObservableObject {
    static let shared = ContrastPreference()
    static let key = "display.alwaysHigherContrast"

    @Published var alwaysHigher: Bool {
        didSet {
            UserDefaults.standard.set(alwaysHigher, forKey: Self.key)
            applyToAllWindows()
        }
    }

    /// The SYSTEM Increase Contrast setting. Read from UIAccessibility, never from a window's
    /// trait collection: once the override below is applied, a window reports our override,
    /// not the user's setting.
    @Published private(set) var systemIncreased: Bool

    private init() {
        alwaysHigher = UserDefaults.standard.bool(forKey: Self.key)
        systemIncreased = UIAccessibility.isDarkerSystemColorsEnabled
        NotificationCenter.default.addObserver(
            forName: UIAccessibility.darkerSystemColorsStatusDidChangeNotification, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in
                ContrastPreference.shared.systemIncreased = UIAccessibility.isDarkerSystemColorsEnabled
            }
        }
    }

    /// Force the trait high, or REMOVE the override so the window inherits the system value
    /// again. Setting `.standard` instead of removing would pin the app to normal contrast
    /// even for a user whose iOS setting is on.
    func apply(to window: UIWindow) {
        if alwaysHigher {
            window.traitOverrides.accessibilityContrast = .high
        } else {
            window.traitOverrides.remove(UITraitAccessibilityContrast.self)
        }
    }

    func applyToAllWindows() {
        for scene in UIApplication.shared.connectedScenes {
            guard let ws = scene as? UIWindowScene else { continue }
            for w in ws.windows { apply(to: w) }
        }
    }
}

/// Zero-size view that hands its window to ContrastPreference the moment it joins one, so a
/// freshly created window (cold launch, a new scene) carries the override before the first
/// frame the user sees. applyToAllWindows() covers later changes; this covers windows that did
/// not exist yet when the preference was last applied.
struct WindowTraitApplier: UIViewRepresentable {
    func makeUIView(context: Context) -> ApplierView {
        let v = ApplierView()
        v.isUserInteractionEnabled = false
        v.isAccessibilityElement = false
        return v
    }
    func updateUIView(_ uiView: ApplierView, context: Context) {}

    final class ApplierView: UIView {
        #if targetEnvironment(macCatalyst)
        /// Watches the window's frame until there is one to size from (macSizeFirstWindow).
        private var macSizeWatch: NSKeyValueObservation?
        #endif
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let w = window { ContrastPreference.shared.apply(to: w) }
            #if targetEnvironment(macCatalyst)
            // The smallest Mac window: the sidebar beside the Log's list and details.
            window?.windowScene?.sizeRestrictions?.minimumSize = CGSize(width: 900, height: 600)
            // The Log's Command- and Shift-clicks read their modifier keys from here.
            if let w = window { MacInputModifiers.shared.install(on: w) }
            // The window has no frame yet when it first gets here (macOS 27.2, 2026-12-11).
            if let scene = window?.windowScene, macSizeWatch == nil, !macSizeFirstWindow(scene) {
                macSizeWatch = scene.observe(\.effectiveGeometry) {
                    [weak self] (scene: UIWindowScene, _: NSKeyValueObservedChange<UIWindowScene.Geometry>) in
                    MainActor.assumeIsolated {
                        if macSizeFirstWindow(scene) { self?.macSizeWatch?.invalidate() }
                    }
                }
            }
            #endif
        }
    }
}
#if targetEnvironment(macCatalyst)

/// Set once this process has sized the window or found it needs nothing.
@MainActor private var macFirstSizeDecided = false

/// A window with no remembered frame opens at the 900x600 minimum. Grow it once to 80% of the
/// screen, at most 1400x900, in the screen's centre. A frame macOS remembered is kept: a SwiftUI
/// default size replaced it on every launch. UIKit has no visible frame, so the screen here
/// includes the menu bar and the Dock; on a screen 750 or more tall the 10% left above clears
/// the menu bar, and a shorter one keeps the minimum where macOS put it. False while the window
/// has no frame yet, true once there is nothing left to do.
@MainActor private func macSizeFirstWindow(_ scene: UIWindowScene) -> Bool {
    guard !macFirstSizeDecided else { return true }
    // At first there is no frame, then a placeholder away from where the window opens (macOS
    // 27.2), so the new frame is centred on the screen, not on this one.
    guard scene.effectiveGeometry.systemFrame.width > 0 else { return false }
    macFirstSizeDecided = true
    let defaults = UserDefaults.standard, key = "mac.firstWindowSized"
    // macOS keeps a frame the window has had under this key (macOS 27.2, measured 2026-12-11).
    // The flag still allows one try only, should that key ever be named otherwise.
    let screen = scene.screen.bounds.size
    guard !defaults.bool(forKey: key), defaults.object(forKey: "NSWindow Frame MainSceneWindow") == nil,
          screen.height >= 750 else { return true }
    // Set before the request: if it fails the window stays as before, and a frame the user makes
    // later is never replaced.
    defaults.set(true, forKey: key)
    let size = CGSize(width: min(max(screen.width * 0.8, 900), 1400), height: min(screen.height * 0.8, 900))
    // ponytail: centred from (0, 0) in the screen's own size, measured on one display only. If a
    // first launch opens on a second display and the frame is in desktop space, the window moves
    // to the main display. Measure with two displays if that matters.
    scene.requestGeometryUpdate(.Mac(systemFrame: CGRect(x: (screen.width - size.width) / 2, y: (screen.height - size.height) / 2,
                                                         width: size.width, height: size.height)))
    return true
}
#endif
