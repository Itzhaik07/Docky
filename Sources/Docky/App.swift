import AppKit
import SwiftUI
import ServiceManagement

@main
struct DockyApp {
    static func main() {
        if CommandLine.arguments.contains("--update") { Updater.runFromCommandLine() }
        let app = NSApplication.shared
        #if DEBUG
        if DebugRender.isActive { DebugRender.run(); return }
        #endif
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {

    private let dockWatcher = DockWatcher()
    private let previewPanel = PreviewPanel()
    private let folderPanel = FolderPanel()
    private let switcher = Switcher()
    private let switcherTap = SwitcherTap()
    private var statusItem: NSStatusItem?
    private var hideWorkItem: DispatchWorkItem?
    private var permissionTimer: Timer?
    private var hoverGeneration = 0
    private var lastHoverPID: pid_t = 0
    private var hoverDelayWork: DispatchWorkItem?
    private var settingsWindow: NSWindow?
    private let welcome = WelcomeWindow()
    private let prefs = Preferences.shared

    func applicationDidFinishLaunching(_ notification: Notification) {
        makeStatusItem()

        // Process-global AX timeout floor. Per-element timeouts cover the
        // elements we remember to set them on; this catches every other AX
        // message, which would otherwise run at the system's ~6 s default.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 1.0)

        // A menu bar app with no window has no way to explain itself. Show
        // the walkthrough on first run, and again whenever a permission is
        // missing — a revoked permission looks identical to a broken app.
        let ready = AXIsProcessTrusted() && CGPreflightScreenCaptureAccess()
        // Show it only when there's something to say: a genuine first run, or
        // a permission actually missing. Once it has been dismissed with
        // everything granted, it never reappears on its own — it stays
        // reachable from the menu.
        if !prefs.hasSeenWelcome || !ready {
            // Fire the system Accessibility prompt too; if it's already been
            // answered macOS stays silent and the walkthrough carries it.
            _ = AXIsProcessTrustedWithOptions(
                ["AXTrustedCheckOptionPrompt": true] as CFDictionary)
            welcome.show()
        }

        // Preference observation must be armed regardless of Accessibility:
        // it lived inside startWatching(), so before the grant NOTHING in
        // Settings did anything — including the toggles that don't need
        // Accessibility at all.
        applyPreferences()
        observePreferences()

        UpdateController.shared.isBusy = { [weak self] in
            guard let self else { return false }
            return self.previewPanel.isVisible || self.folderPanel.isVisible
                || self.switcher.isOpen || (self.settingsWindow?.isVisible ?? false)
        }
        UpdateController.shared.start()
        observeUpdates()

        if AXIsProcessTrusted() {
            startWatching()
        } else {
            // Poll until granted, then attach. (No notification exists.)
            permissionTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, AXIsProcessTrusted() else { return }
                    self.permissionTimer?.invalidate()
                    self.permissionTimer = nil
                    self.startWatching()
                }
            }
        }
    }

    /// Relaunching while the menu bar icon is hidden opens Settings — without
    /// this, hiding the icon would make the app unreachable.
    func applicationShouldHandleReopen(_ sender: NSApplication,
                                       hasVisibleWindows flag: Bool) -> Bool {
        openSettings()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Never leave the user's Dock pinned because we quit mid-hover.
        DockKeeper.shared.restoreNow()
    }

    private func startWatching() {
        dockWatcher.onHoverChange = { [weak self] item in
            self?.hoverChanged(item)
        }
        // The panel's own pointer-poll dismissal must invalidate in-flight
        // hover refreshes too, or a slow one resurrects a dismissed panel.
        previewPanel.onAutoDismiss = { [weak self] in
            self?.hoverGeneration += 1
        }
        // Dock auto-hide suppression is global, so it must be reconciled from
        // whether ANY panel is on screen — not paired per panel, which broke
        // as soon as there were two of them.
        let syncDock: () -> Void = { [weak self] in
            guard let self else { return }
            DockKeeper.shared.sync(
                anyPanelVisible: self.previewPanel.isVisible || self.folderPanel.isVisible)
        }
        previewPanel.onVisibilityChange = { [weak self] in
            syncDock()
            self?.switcherTap.setPreviewPanelUp(self?.previewPanel.isVisible ?? false)
        }
        folderPanel.onVisibilityChange = syncDock
        dockWatcher.start()


        // Touch Recency so it seeds and starts observing before first use,
        // and begin tracking which window is focused (not just which app).
        Recency.shared.startTrackingFocusedWindow()

        // Live cache maintenance: apps tell us when their windows change.
        WindowObservers.shared.start()

        // Option+Tab switcher. The tap thread classifies; we act on main.
        switcher.tap = switcherTap
        switcherTap.onCommand = { [weak self] command in
            MainActor.assumeIsolated {
                guard let self else { return }
                if case .previewFront = command {
                    self.previewFrontmostApp()
                    return
                }
                // A digit while a preview panel is up belongs to that panel,
                // not the switcher.
                if case .pick(let index) = command, self.previewPanel.isVisible {
                    self.previewPanel.pick(index)
                    return
                }
                self.switcher.handle(command)
            }
        }
        applyPreferences()
        NSLog("[Docky] watching the Dock; switcher armed")
    }

    /// Push current preferences into the live subsystems. Everything here is
    /// idempotent, so it's safe to call on any change.
    private func applyPreferences() {
        if prefs.previewsEnabled {
            dockWatcher.start()
        } else {
            dockWatcher.stop()
            previewPanel.hide()
        }

        switcherTap.setModifier(prefs.switcherModifier)
        switcherTap.setAppCycleEnabled(prefs.appCycleEnabled)
        switcherTap.setTypeToFilter(prefs.typeToFilter)
        switcherTap.setPreviewHotkeyEnabled(prefs.previewHotkeyEnabled)



        Feedback.shared.hapticsEnabled = prefs.hapticFeedback
        Feedback.shared.soundEnabled = prefs.soundFeedback
        makeStatusItem()
        if prefs.switcherEnabled {
            switcherTap.start()
        } else {
            switcherTap.stop()
        }

        let service = SMAppService.mainApp
        do {
            if prefs.launchAtLogin && service.status != .enabled {
                try service.register()
            } else if !prefs.launchAtLogin && service.status == .enabled {
                try service.unregister()
            }
        } catch {
            NSLog("[Docky] login item: \(error.localizedDescription)")
        }
    }

    /// Re-applies on every preference change; re-arms itself (observation
    /// tracking fires once per change).
    private func observePreferences() {
        withObservationTracking {
            _ = prefs.previewsEnabled
            _ = prefs.switcherEnabled
            _ = prefs.switcherModifier
            _ = prefs.appCycleEnabled
            _ = prefs.launchAtLogin
            _ = prefs.typeToFilter
            _ = prefs.hapticFeedback
            _ = prefs.soundFeedback
            _ = prefs.showMenuBarIcon
            _ = prefs.previewHotkeyEnabled
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                guard let self else { return }
                self.applyPreferences()
                self.observePreferences()
            }
        }
    }

    /// Keeps the menu bar icon's dot in step with whether an update waits.
    private func observeUpdates() {
        let waiting = withObservationTracking {
            UpdateController.shared.available != nil
        } onChange: { [weak self] in
            DispatchQueue.main.async { self?.observeUpdates() }
        }
        statusItem?.button?.image = Self.statusGlyph(badge: waiting)
        statusItem?.button?.toolTip = waiting ? "Docky: update available" : "Docky"
    }

    @objc private func checkForUpdates() {
        Task { await UpdateController.shared.checkFromMenu() }
    }

    // MARK: - Settings window

    @objc func openSettings() {
        if settingsWindow == nil {
            // Toolbar-style tabs via NSTabViewController — the construction
            // real macOS settings windows use, not a SwiftUI TabView faked
            // into a plain window (which floats a segmented control under
            // the title bar with a visible seam).
            let tabs = NSTabViewController()
            tabs.tabStyle = .toolbar

            func add(_ view: some View, title: String, symbol: String) {
                let hosting = NSHostingController(rootView: AnyView(view))
                hosting.title = title
                let item = NSTabViewItem(viewController: hosting)
                item.label = title
                item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
                tabs.addTabViewItem(item)
            }
            add(PreviewsTab(prefs: prefs), title: "Previews", symbol: "dock.rectangle")
            add(SwitcherTab(prefs: prefs), title: "Switcher", symbol: "arrow.left.arrow.right")
            add(AppearanceTab(prefs: prefs), title: "Appearance", symbol: "paintbrush")
            add(AppsTab(prefs: prefs), title: "Apps", symbol: "square.grid.2x2")
            add(GeneralTab(prefs: prefs), title: "General", symbol: "gearshape")

            let window = NSWindow(contentViewController: tabs)
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.toolbarStyle = .preference
            window.isReleasedWhenClosed = false
            // One height for every tab: NSTabViewController sizes to whatever
            // is selected, so tabs would otherwise jump about, and a short tab
            // left a large dead area under its content.
            window.setContentSize(NSSize(width: 460, height: 520))
            window.center()
            settingsWindow = window
        }
        // An accessory app must ask for focus explicitly, or the window
        // opens behind whatever the user was doing.
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    @objc private func openWelcome() {
        welcome.show()
    }

    /// A Dock icon was clicked. Only act when the pointer is over an icon
    /// whose app is ALREADY frontmost — the one case where macOS itself does
    /// nothing, so hiding cannot conflict with the click's normal effect.
    /// The keyboard route to a preview panel: show the frontmost app's
    /// windows centred, with no hovering at all.
    private func previewFrontmostApp() {
        guard let app = NSWorkspace.shared.frontmostApplication,
              !prefs.isExcluded(app) else { return }
        let pid = app.processIdentifier
        hoverGeneration += 1
        let generation = hoverGeneration
        folderPanel.hide()
        Task { @MainActor [previewPanel] in
            _ = await WindowStore.shared.refresh(pid: pid)
            guard generation == self.hoverGeneration else { return }
            let windows = await Preferences.shared.windows(for: pid)
            guard generation == self.hoverGeneration, !windows.isEmpty else { return }
            DockKeeper.shared.restoreBeforeActivating()
            previewPanel.showCentered(app: app, windows: windows)
            Feedback.shared.glide()
        }
    }

    private func hoverChanged(_ item: DockWatcher.HoveredItem?) {
        hideWorkItem?.cancel()
        hideWorkItem = nil
        hoverDelayWork?.cancel()
        hoverDelayWork = nil

        // Folder or Trash item → contents preview instead of windows.
        if let item, item.runningApp == nil, let folderURL = item.folderURL {
            lastHoverPID = 0
            hoverGeneration += 1
            previewPanel.hide()
            Feedback.shared.glide()
            folderPanel.show(folder: folderURL, title: item.title,
                             nearIconFrame: item.iconFrame, dockFrame: item.dockFrame)
            return
        }

        guard let item, let app = item.runningApp else {
            lastHoverPID = 0
            hoverGeneration += 1
            // Small grace period so the pointer can travel from icon to panel
            // without the panel vanishing en route.
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                // On the way to the panel, or already in it: the panel's own
                // pointer watch takes over from here.
                if !self.previewPanel.pointerIsNear { self.previewPanel.hide() }
                if !self.folderPanel.pointerIsNear { self.folderPanel.hide() }
            }
            hideWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + previewPanel.hideDelay, execute: work)
            return
        }

        // An app hover replaces any folder preview — but only if one is up.
        // Hiding unconditionally fired a visibility change on every single
        // Dock hover, which reconciled the Dock keeper needlessly.
        if folderPanel.isVisible { folderPanel.hide() }

        // Apps the user excluded get nothing at all.
        guard !prefs.isExcluded(app) else {
            lastHoverPID = 0
            hoverGeneration += 1
            previewPanel.hide()
            return
        }

        // A detent as the hover crosses onto a new app's icon — the finger
        // is on the trackpad (it's moving the pointer), so this is always felt.
        if app.processIdentifier != lastHoverPID {
            lastHoverPID = app.processIdentifier
            Feedback.shared.glide()
        }

        // Wait for the pointer to settle before showing anything. Without
        // this, sweeping across the Dock on the way somewhere else flashes a
        // panel per icon. A panel already up for another app updates
        // immediately, since the user is clearly browsing.
        let delay = previewPanel.isVisible ? 0 : prefs.hoverDelay
        guard delay > 0 else {
            beginHover(item, app: app)
            return
        }
        let work = DispatchWorkItem { [weak self] in
            self?.beginHover(item, app: app)
        }
        hoverDelayWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func beginHover(_ item: DockWatcher.HoveredItem, app: NSRunningApplication) {

        // Read-then-refresh: show whatever the store has instantly (stale
        // thumbnails beat a hitch), then reconcile against reality async.
        // The generation guard stops a slow refresh from resurrecting the
        // panel after the pointer has already moved on.
        hoverGeneration += 1
        let generation = hoverGeneration
        let pid = app.processIdentifier
        Task { @MainActor [previewPanel] in
            let cached = await Preferences.shared.windows(for: pid)
            guard generation == self.hoverGeneration else { return }
            if !cached.isEmpty {
                previewPanel.show(app: app, windows: cached, nearIconFrame: item.iconFrame, dockFrame: item.dockFrame)
            } else {
                // Moving from a cached app to an uncached one must not leave
                // the previous app's panel up — clicks would act on it.
                previewPanel.hide()
            }
            _ = await WindowStore.shared.refresh(pid: pid)
            let fresh = await Preferences.shared.windows(for: pid)
            guard generation == self.hoverGeneration else { return }
            // Nothing to preview → no panel. An empty card on hover is noise.
            if fresh.isEmpty {
                previewPanel.hide()
            } else {
                previewPanel.show(app: app, windows: fresh, nearIconFrame: item.iconFrame, dockFrame: item.dockFrame)
            }
        }
    }

    // MARK: - Menu bar

    /// The menu bar glyph: the app icon's composition — preview card with
    /// traffic-light cutouts floating over a dock bar — as a **template**
    /// image, so it adapts to light/dark menu bars and tinting like a native
    /// citizen instead of dropping a full-color bitmap in the menu bar.
    private static func statusGlyph(badge: Bool = false) -> NSImage {
        let size = NSSize(width: 18, height: 16)
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor.black.setFill()

            // Dock bar along the bottom.
            NSBezierPath(roundedRect: NSRect(x: 1.5, y: 0.5, width: 15, height: 3),
                         xRadius: 1.5, yRadius: 1.5).fill()

            // Preview card floating above.
            let card = NSBezierPath(roundedRect: NSRect(x: 3, y: 5.5, width: 12, height: 9),
                                    xRadius: 2.5, yRadius: 2.5)
            card.fill()

            // Traffic-light cutouts in the card header.
            NSGraphicsContext.current?.compositingOperation = .destinationOut
            for i in 0..<3 {
                NSBezierPath(ovalIn: NSRect(x: 4.6 + CGFloat(i) * 2.6, y: 11.6,
                                            width: 1.4, height: 1.4)).fill()
            }
            if badge {
                // Punch a ring out of the card so the dot reads at this size.
                NSBezierPath(ovalIn: NSRect(x: 10.5, y: 8.5, width: 7.5, height: 7.5)).fill()
            }
            NSGraphicsContext.current?.compositingOperation = .sourceOver
            if badge { NSBezierPath(ovalIn: NSRect(x: 12, y: 10, width: 5, height: 5)).fill() }
            return true
        }
        image.isTemplate = true
        return image
    }

    private func makeStatusItem() {
        guard prefs.showMenuBarIcon else {
            if let existing = statusItem {
                NSStatusBar.system.removeStatusItem(existing)
                statusItem = nil
            }
            return
        }
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = Self.statusGlyph(badge: UpdateController.shared.available != nil)
        item.button?.toolTip = "Docky"

        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        statusItem = item
        rebuildMenu(menu)
    }

    /// Rebuilt on every open so permission state is current, not launch-time.
    private func rebuildMenu(_ menu: NSMenu) {
        menu.removeAllItems()

        if !AXIsProcessTrusted() {
            let warn = NSMenuItem(title: "Needs Accessibility permission",
                                  action: #selector(openAccessibilitySettings),
                                  keyEquivalent: "")
            warn.target = self
            warn.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill",
                                 accessibilityDescription: nil)
            menu.addItem(warn)
        }
        if !CGPreflightScreenCaptureAccess() {
            let warn = NSMenuItem(title: "Needs Screen Recording for thumbnails",
                                  action: #selector(openScreenRecordingSettings),
                                  keyEquivalent: "")
            warn.target = self
            warn.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill",
                                 accessibilityDescription: nil)
            menu.addItem(warn)
        }
        if menu.items.count > 0 { menu.addItem(.separator()) }

        let settings = NSMenuItem(title: "Settings…",
                                  action: #selector(openSettings),
                                  keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)

        let help = NSMenuItem(title: "Welcome & Permissions…",
                              action: #selector(openWelcome), keyEquivalent: "")
        help.target = self
        menu.addItem(help)

        let release = UpdateController.shared.available
        let update = NSMenuItem(title: release.map { "Update to Docky \($0.version)…" }
                                    ?? "Check for Updates…",
                                action: #selector(checkForUpdates), keyEquivalent: "")
        update.target = self
        menu.addItem(update)
        menu.addItem(.separator())

        let quit = NSMenuItem(title: "Quit Docky",
                              action: #selector(NSApplication.terminate(_:)),
                              keyEquivalent: "q")
        menu.addItem(quit)
    }

    @objc private func openAccessibilitySettings() {
        let url = URL(string:
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        NSWorkspace.shared.open(url)
    }

    @objc private func openScreenRecordingSettings() {
        let url = URL(string:
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!
        NSWorkspace.shared.open(url)
    }
}

extension AppDelegate: NSMenuDelegate {
    func menuWillOpen(_ menu: NSMenu) {
        rebuildMenu(menu)
    }
}
