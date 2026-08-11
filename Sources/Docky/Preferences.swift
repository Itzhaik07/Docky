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
        }

        // Guard against a zeroed or corrupt domain.
        if thumbnailSize < 80 || thumbnailSize > 400 { thumbnailSize = 140 }
        if hideDelay < 0.15 || hideDelay > 2.0 { hideDelay = 0.3 }
        if !["option", "control"].contains(switcherModifier) { switcherModifier = "option" }
        if !["auto", "horizontal", "vertical"].contains(previewLayout) { previewLayout = "auto" }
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
        loading = false
        for key in ["previewsEnabled", "thumbnailSize", "hideDelay",
                    "switcherEnabled", "switcherModifier", "appCycleEnabled", "previewLayout"] {
            defaults.removeObject(forKey: key)
        }
    }
}
