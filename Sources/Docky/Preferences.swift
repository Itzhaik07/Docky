import AppKit
import Foundation
import Observation

/// Everything the user can change, persisted to `UserDefaults`. All values
/// are live — no restart, no apply button. DockDoor wires nine of its
/// settings to quit-and-relaunch; every one of ours takes effect on the next
/// hover or keystroke, which is only possible because every subsystem has a
/// real `start()`/`stop()`.
///
/// Main-actor isolated and read only by the UI and the app delegate. The tap
/// thread never touches this — it gets its configuration pushed via
/// thread-safe setters on the tap itself.
@MainActor
@Observable
public final class Preferences {

    public static let shared = Preferences()

    private let defaults = UserDefaults.standard
    private var loading = false

    // MARK: - Previews

    public var previewsEnabled: Bool = true { didSet { save("previewsEnabled", previewsEnabled) } }

    /// Thumbnail height in points.
    public var thumbnailSize: Double = 140 { didSet { save("thumbnailSize", thumbnailSize) } }

    /// How long the panel lingers after the pointer leaves, in seconds.
    public var hideDelay: Double = 0.3 { didSet { save("hideDelay", hideDelay) } }

    /// "auto" (match the Dock's orientation), "horizontal", or "vertical".
    public var previewLayout: String = "auto" { didSet { save("previewLayout", previewLayout) } }

    // MARK: - Switcher

    public var switcherEnabled: Bool = true { didSet { save("switcherEnabled", switcherEnabled) } }

    /// "option" or "control".
    public var switcherModifier: String = "option" { didSet { save("switcherModifier", switcherModifier) } }

    /// Modifier+` cycles the current app's windows.
    public var appCycleEnabled: Bool = true { didSet { save("appCycleEnabled", appCycleEnabled) } }

    // MARK: - General

    public var launchAtLogin: Bool = false { didSet { save("launchAtLogin", launchAtLogin) } }

    /// Whether the welcome walkthrough has been completed. Kept out of
    /// resetToDefaults on purpose — resetting your settings shouldn't
    /// re-introduce you to the app.
    public var hasSeenWelcome: Bool = false { didSet { save("hasSeenWelcome", hasSeenWelcome) } }

    // MARK: - Feel

    /// A haptic tap on each switcher step — the trick borrowed from Scrolly.
    public var hapticFeedback: Bool = true { didSet { save("hapticFeedback", hapticFeedback) } }

    /// A click sound on each switcher step. Off by default; not everyone
    /// wants their window switcher to be audible.
    public var soundFeedback: Bool = false { didSet { save("soundFeedback", soundFeedback) } }

    /// Releasing the modifier leaves the switcher up as a palette.
    public var stickySwitcher: Bool = false { didSet { save("stickySwitcher", stickySwitcher) } }

    /// Typing while the switcher is open filters the list.
    public var typeToFilter: Bool = true { didSet { save("typeToFilter", typeToFilter) } }

    /// Animate the preview panel in from the Dock icon.
    public var animatePanel: Bool = true { didSet { save("animatePanel", animatePanel) } }

    /// Linger on a card and it blooms to a large, readable preview.
    public var peekEnabled: Bool = true { didSet { save("peekEnabled", peekEnabled) } }

    /// How long to linger before peeking, in seconds.
    public var peekDelay: Double = 0.6 { didSet { save("peekDelay", peekDelay) } }

    // MARK: - Privacy

    /// Bundle identifiers whose thumbnails are blurred everywhere.
    ///
    /// Point it at a password manager or a banking app and its windows stop
    /// being legible in previews, in the switcher, and in any screenshot or
    /// screen share that catches them.
    public var blurredBundleIDs: [String] = [] {
        didSet { save("blurredBundleIDs", blurredBundleIDs) }
    }

    public func isBlurred(_ app: NSRunningApplication) -> Bool {
        guard let id = app.bundleIdentifier else { return false }
        return blurredBundleIDs.contains(id)
    }

    public func toggleBlur(_ bundleID: String) {
        if let index = blurredBundleIDs.firstIndex(of: bundleID) {
            blurredBundleIDs.remove(at: index)
        } else {
            blurredBundleIDs.append(bundleID)
        }
    }

    // MARK: - Persistence

    private init() {
        loading = true
        defer { loading = false }

        if defaults.object(forKey: "previewsEnabled") != nil {
            previewsEnabled = defaults.bool(forKey: "previewsEnabled")
            thumbnailSize = defaults.double(forKey: "thumbnailSize")
            hideDelay = defaults.double(forKey: "hideDelay")
            previewLayout = defaults.string(forKey: "previewLayout") ?? "auto"
            switcherEnabled = defaults.bool(forKey: "switcherEnabled")
            switcherModifier = defaults.string(forKey: "switcherModifier") ?? "option"
            appCycleEnabled = defaults.bool(forKey: "appCycleEnabled")
            launchAtLogin = defaults.bool(forKey: "launchAtLogin")
            hasSeenWelcome = defaults.bool(forKey: "hasSeenWelcome")
            hapticFeedback = defaults.bool(forKey: "hapticFeedback")
            soundFeedback = defaults.bool(forKey: "soundFeedback")
            stickySwitcher = defaults.bool(forKey: "stickySwitcher")
            typeToFilter = defaults.bool(forKey: "typeToFilter")
            animatePanel = defaults.bool(forKey: "animatePanel")
            peekEnabled = defaults.bool(forKey: "peekEnabled")
            peekDelay = defaults.double(forKey: "peekDelay")
            blurredBundleIDs = defaults.stringArray(forKey: "blurredBundleIDs") ?? []
        }

        // Guard against a zeroed or corrupt domain.
        if thumbnailSize < 80 || thumbnailSize > 400 { thumbnailSize = 140 }
        if hideDelay < 0.15 || hideDelay > 2.0 { hideDelay = 0.3 }
        if !["option", "control"].contains(switcherModifier) { switcherModifier = "option" }
        if !["auto", "horizontal", "vertical"].contains(previewLayout) { previewLayout = "auto" }
        if peekDelay < 0.2 || peekDelay > 2.0 { peekDelay = 0.6 }
    }

    private func save(_ key: String, _ value: Any) {
        guard !loading else { return }
        defaults.set(value, forKey: key)
    }

    public func resetToDefaults() {
        loading = true
        previewsEnabled = true
        thumbnailSize = 140
        hideDelay = 0.3
        previewLayout = "auto"
        switcherEnabled = true
        switcherModifier = "option"
        appCycleEnabled = true
        hapticFeedback = true
        soundFeedback = false
        stickySwitcher = false
        typeToFilter = true
        animatePanel = true
        peekEnabled = true
        peekDelay = 0.6
        blurredBundleIDs = []
        loading = false
        for key in ["previewsEnabled", "thumbnailSize", "hideDelay",
                    "switcherEnabled", "switcherModifier", "appCycleEnabled", "previewLayout",
                    "hapticFeedback", "soundFeedback", "stickySwitcher", "typeToFilter",
                    "animatePanel", "blurredBundleIDs", "peekEnabled", "peekDelay"] {
            defaults.removeObject(forKey: key)
        }
    }
}
