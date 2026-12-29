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

    /// How long the pointer must rest on an icon before a panel appears.
    /// Zero feels instant but flashes panels at you while you sweep across
    /// the Dock on the way somewhere else.
    public var hoverDelay: Double = 0.18 { didSet { save("hoverDelay", hoverDelay) } }

    /// Show each window's title beneath its thumbnail.
    public var showTitles: Bool = true { didSet { save("showTitles", showTitles) } }

    /// Number each card so 1-9 jumps straight to a window.
    public var showNumbers: Bool = true { didSet { save("showNumbers", showNumbers) } }

    /// Apps that get no previews at all.
    public var excludedBundleIDs: [String] = [] {
        didSet { save("excludedBundleIDs", excludedBundleIDs) }
    }

    public func isExcluded(_ app: NSRunningApplication) -> Bool {
        guard let id = app.bundleIdentifier else { return false }
        return excludedBundleIDs.contains(id)
    }

    public func toggleExcluded(_ bundleID: String) {
        if let index = excludedBundleIDs.firstIndex(of: bundleID) {
            excludedBundleIDs.remove(at: index)
        } else {
            excludedBundleIDs.append(bundleID)
        }
    }

    // MARK: - Appearance

    /// Panel background opacity, 0.3…1. Below 1 the material shows more of
    /// what's behind it.
    public var panelOpacity: Double = 1.0 { didSet { save("panelOpacity", panelOpacity) } }

    /// Panel corner radius in points.
    public var cornerRadius: Double = 14 { didSet { save("cornerRadius", cornerRadius) } }

    /// "app" (tint from each app's icon), "accent" (system accent), or a
    /// fixed colour name.
    public var accentSource: String = "app" { didSet { save("accentSource", accentSource) } }

    /// "recency", "app" (the order the app reports), or "title".
    public var windowSort: String = "recency" { didSet { save("windowSort", windowSort) } }

    /// Include minimized windows in previews and the switcher.
    public var includeMinimized: Bool = true { didSet { save("includeMinimized", includeMinimized) } }

    /// Include windows on other desktops and in fullscreen spaces.
    public var includeElsewhere: Bool = true { didSet { save("includeElsewhere", includeElsewhere) } }

    /// Keep thumbnails updating while a panel is open.
    public var livePreviews: Bool = true { didSet { save("livePreviews", livePreviews) } }

    /// "place" shows the peeked window where it really is, like Windows;
    /// "side" shows it large beside the panel.
    public var peekStyle: String = "place" { didSet { save("peekStyle", peekStyle) } }

    /// An app's windows, filtered and sorted the way the user asked. The one
    /// path every panel uses, so settings mean the same thing everywhere.
    func windows(for pid: pid_t) async -> [WindowSnapshot] {
        await WindowStore.shared.presentable(
            for: pid, sort: windowSort, includeMinimized: includeMinimized,
            includeElsewhere: includeElsewhere, recency: Recency.shared.windowIDs)
    }

    /// Clicking a card focuses the window (false) or also raises the whole
    /// app so its other windows come forward (true).
    public var clickRaisesApp: Bool = false { didSet { save("clickRaisesApp", clickRaisesApp) } }

    /// Modifier+P shows the frontmost app's windows without hovering.
    public var previewHotkeyEnabled: Bool = true { didSet { save("previewHotkeyEnabled", previewHotkeyEnabled) } }

    /// Per-app layout overrides: bundle id → "auto" | "horizontal" | "vertical".
    public var appLayouts: [String: String] = [:] {
        didSet { save("appLayouts", appLayouts) }
    }

    public func layout(for app: NSRunningApplication) -> String {
        guard let id = app.bundleIdentifier, let override = appLayouts[id] else {
            return previewLayout
        }
        return override
    }

    public func setLayout(_ layout: String, for bundleID: String) {
        if layout == "default" {
            appLayouts.removeValue(forKey: bundleID)
        } else {
            appLayouts[bundleID] = layout
        }
    }

    /// Show Docky's own menu bar icon. Hiding it is a common ask for menu
    /// bar apps; relaunching Docky reopens Settings so it stays reachable.
    public var showMenuBarIcon: Bool = true { didSet { save("showMenuBarIcon", showMenuBarIcon) } }

    // MARK: - Switcher

    public var switcherEnabled: Bool = true { didSet { save("switcherEnabled", switcherEnabled) } }

    /// "option" or "control".
    public var switcherModifier: String = "option" { didSet { save("switcherModifier", switcherModifier) } }

    /// Modifier+` cycles the current app's windows.
    public var appCycleEnabled: Bool = true { didSet { save("appCycleEnabled", appCycleEnabled) } }

    // MARK: - General

    public var launchAtLogin: Bool = false { didSet { save("launchAtLogin", launchAtLogin) } }

    /// Ask GitHub once a day whether there is a newer version.
    public var checkForUpdates: Bool = true { didSet { save("checkForUpdates", checkForUpdates) } }

    /// Install a found update without asking, while Docky isn't in use.
    public var installUpdates: Bool = false { didSet { save("installUpdates", installUpdates) } }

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

        // Load each key independently. The previous version gated the whole
        // block on `previewsEnabled` existing — but that key is only written
        // when the value CHANGES, and it defaults to true, so for most users
        // it never existed and NOTHING was ever restored. Every setting
        // silently reset on relaunch.
        func bool(_ key: String, _ fallback: Bool) -> Bool {
            defaults.object(forKey: key) == nil ? fallback : defaults.bool(forKey: key)
        }
        func number(_ key: String, _ fallback: Double) -> Double {
            defaults.object(forKey: key) == nil ? fallback : defaults.double(forKey: key)
        }

        previewsEnabled = bool("previewsEnabled", true)
        thumbnailSize = number("thumbnailSize", 140)
        hideDelay = number("hideDelay", 0.3)
        previewLayout = defaults.string(forKey: "previewLayout") ?? "auto"
        hoverDelay = number("hoverDelay", 0.18)
        showTitles = bool("showTitles", true)
        showNumbers = bool("showNumbers", true)
        showMenuBarIcon = bool("showMenuBarIcon", true)
        excludedBundleIDs = defaults.stringArray(forKey: "excludedBundleIDs") ?? []
        previewHotkeyEnabled = bool("previewHotkeyEnabled", true)
        appLayouts = (defaults.dictionary(forKey: "appLayouts") as? [String: String]) ?? [:]
        panelOpacity = number("panelOpacity", 1.0)
        cornerRadius = number("cornerRadius", 14)
        accentSource = defaults.string(forKey: "accentSource") ?? "app"
        windowSort = defaults.string(forKey: "windowSort") ?? "recency"
        includeMinimized = bool("includeMinimized", true)
        includeElsewhere = bool("includeElsewhere", true)
        livePreviews = bool("livePreviews", true)
        peekStyle = defaults.string(forKey: "peekStyle") ?? "place"
        clickRaisesApp = bool("clickRaisesApp", false)
        peekEnabled = bool("peekEnabled", true)
        peekDelay = number("peekDelay", 0.6)

        switcherEnabled = bool("switcherEnabled", true)
        switcherModifier = defaults.string(forKey: "switcherModifier") ?? "option"
        appCycleEnabled = bool("appCycleEnabled", true)
        typeToFilter = bool("typeToFilter", true)

        hapticFeedback = bool("hapticFeedback", true)
        soundFeedback = bool("soundFeedback", false)
        animatePanel = bool("animatePanel", true)

        launchAtLogin = bool("launchAtLogin", false)
        checkForUpdates = bool("checkForUpdates", true)
        installUpdates = bool("installUpdates", false)
        hasSeenWelcome = bool("hasSeenWelcome", false)
        blurredBundleIDs = defaults.stringArray(forKey: "blurredBundleIDs") ?? []

        // Guard against a corrupt domain.
        if thumbnailSize < 80 || thumbnailSize > 400 { thumbnailSize = 140 }
        if hideDelay < 0.15 || hideDelay > 2.0 { hideDelay = 0.3 }
        if peekDelay < 0.2 || peekDelay > 2.0 { peekDelay = 0.6 }
        if hoverDelay < 0 || hoverDelay > 1.0 { hoverDelay = 0.18 }
        if panelOpacity < 0.3 || panelOpacity > 1.0 { panelOpacity = 1.0 }
        if cornerRadius < 0 || cornerRadius > 32 { cornerRadius = 14 }
        if !["place", "side"].contains(peekStyle) { peekStyle = "place" }
        if !["app", "accent"].contains(accentSource) { accentSource = "app" }
        if !["recency", "app", "title"].contains(windowSort) { windowSort = "recency" }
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
        hoverDelay = 0.18
        showTitles = true
        showNumbers = true
        showMenuBarIcon = true
        excludedBundleIDs = []
        panelOpacity = 1.0
        cornerRadius = 14
        accentSource = "app"
        windowSort = "recency"
        includeMinimized = true
        includeElsewhere = true
        livePreviews = true
        peekStyle = "place"
        clickRaisesApp = false
        previewHotkeyEnabled = true
        appLayouts = [:]
        switcherEnabled = true
        switcherModifier = "option"
        appCycleEnabled = true
        hapticFeedback = true
        soundFeedback = false
        typeToFilter = true
        animatePanel = true
        peekEnabled = true
        peekDelay = 0.6
        blurredBundleIDs = []
        checkForUpdates = true
        installUpdates = false
        loading = false
        for key in ["previewsEnabled", "thumbnailSize", "hideDelay",
                    "switcherEnabled", "switcherModifier", "appCycleEnabled", "previewLayout",
                    "hapticFeedback", "soundFeedback", "typeToFilter",
                    "animatePanel", "blurredBundleIDs", "peekEnabled", "peekDelay",
                    "hoverDelay", "showTitles", "showNumbers", "showMenuBarIcon",
                    "excludedBundleIDs", "panelOpacity", "cornerRadius", "accentSource",
                    "windowSort", "includeMinimized",
                    "includeElsewhere", "livePreviews", "peekStyle",
                    "checkForUpdates", "installUpdates",
                    "clickRaisesApp", "previewHotkeyEnabled", "appLayouts",
                    ] {
            defaults.removeObject(forKey: key)
        }
    }
}
