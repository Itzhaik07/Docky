import AppKit
import SwiftUI
import ServiceManagement

@main
struct DockyApp {
    static func main() {
        let app = NSApplication.shared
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
    private let dockBadges = DockBadges()
    private let dockClicks = DockClicks()
    /// Pid captured at mouse-down for the click-to-hide gesture, acted on at
    /// mouse-up. Nil whenever the click isn't a candidate.
    private var hideCandidate: pid_t?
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

        // Clicking the Dock icon of the already-frontmost app hides it.
        // Listen-only: the click is never swallowed, so the Dock keeps
        // behaving exactly as it does today and this rides on top.
        dockClicks.onClick = { [weak self] edge, location in
            MainActor.assumeIsolated { self?.dockClick(edge, at: location) }
        }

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
        observePreferences()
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
        switcherTap.setSticky(prefs.stickySwitcher)
        switcherTap.setTypeToFilter(prefs.typeToFilter)
        switcherTap.setPreviewHotkeyEnabled(prefs.previewHotkeyEnabled)

        if prefs.clickDockIconToHide {
            dockClicks.start()
        } else {
            dockClicks.stop()
        }

        if prefs.showDockBadges && prefs.previewsEnabled {
            dockBadges.start()
        } else {
            dockBadges.stop()
        }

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
            _ = prefs.stickySwitcher
            _ = prefs.typeToFilter
            _ = prefs.hapticFeedback
            _ = prefs.soundFeedback
            _ = prefs.showMenuBarIcon
            _ = prefs.showDockBadges
            _ = prefs.previewHotkeyEnabled
            _ = prefs.clickDockIconToHide
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                guard let self else { return }
                self.applyPreferences()
                self.observePreferences()
            }
        }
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
    private func dockClick(_ edge: DockClicks.Edge, at location: CGPoint) {
        guard prefs.clickDockIconToHide else { return }

        switch edge {
        case .down:
            // Decide at mouse-DOWN, while the pre-click frontmost app is
            // still frontmost — by mouse-up macOS may already have activated
            // something. Compare pids rather than reading isActive, which is
            // a cached property and lags.
            hideCandidate = nil
            guard let item = dockWatcher.currentHoveredItem(),
                  let app = item.runningApp,
                  !app.isTerminated,
                  app.bundleIdentifier != Bundle.main.bundleIdentifier,
                  // A hidden app's icon click is a SHOW, not a hide. macOS
                  // activates it as part of that click, so by the time we
                  // look it is already frontmost — without this the gesture
                  // hid the very window the user just asked to see, which is
                  // why showing an app took two clicks.
                  !app.isHidden,
                  // What was frontmost BEFORE this click. macOS activates on
                  // mouse-down, so reading frontmostApplication here would
                  // report the app you are switching TO as already frontmost
                  // and promptly hide it — the two-clicks-to-show bug.
                  Recency.shared.frontmostPID(before: 0.4) == app.processIdentifier,
                  // It must also have something visible to hide. With every
                  // window minimized, the click is a restore.
                  hasVisibleWindow(app),
                  // The pointer must genuinely be on that icon, not merely
                  // hovering the Dock somewhere near it.
                  item.iconFrame.insetBy(dx: -4, dy: -4).contains(
                      CGPoint(x: location.x,
                              y: (NSScreen.screens.first?.frame.maxY ?? 0) - location.y))
            else { return }
            hideCandidate = app.processIdentifier

        case .up:
            guard let pid = hideCandidate else { return }
            hideCandidate = nil
            guard let app = NSRunningApplication(processIdentifier: pid),
                  !app.isTerminated else { return }
            // Let macOS finish its own click handling first. Hiding at
            // mouse-down (the first version) was promptly undone by the
            // activation that follows on mouse-up — which is exactly why it
            // "barely worked".
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                // Re-check on the way out: anything that hid or un-hid the
                // app in the meantime means this click was not a hide.
                guard let self, !app.isTerminated, !app.isHidden else { return }
                self.previewPanel.hide()
                self.folderPanel.hide()
                DockKeeper.shared.restoreBeforeActivating()
                app.hide()
                Feedback.shared.commit()
            }
        }
    }

    /// Whether the app has at least one window that isn't minimized, using
    /// the counts the store already maintains — no enumeration on the click
    /// path.
    private func hasVisibleWindow(_ app: NSRunningApplication) -> Bool {
        let pid = app.processIdentifier
        // Lenient by design: only block when we AFFIRMATIVELY know there is
        // nothing on screen. The count is populated by hovering or the badge
        // poll, so with previews disabled it may never have been seeded —
        // and an unseeded app must not silently disable the gesture.
        guard WindowCountCache.shared.has(pid) else { return true }
        return WindowCountCache.shared.visibleCount(for: pid) > 0
    }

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
            let windows = await WindowStore.shared.presentable(
                for: pid, sort: self.prefs.windowSort,
                includeMinimized: self.prefs.includeMinimized,
                recency: Recency.shared.windowIDs)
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
                self?.previewPanel.hide()
                self?.folderPanel.hide()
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
            let cached = await WindowStore.shared.presentable(
                for: pid, sort: self.prefs.windowSort,
                includeMinimized: self.prefs.includeMinimized,
                recency: Recency.shared.windowIDs)
            guard generation == self.hoverGeneration else { return }
            if !cached.isEmpty {
                previewPanel.show(app: app, windows: cached, nearIconFrame: item.iconFrame, dockFrame: item.dockFrame)
            } else {
                // Moving from a cached app to an uncached one must not leave
                // the previous app's panel up — clicks would act on it.
                previewPanel.hide()
            }
            _ = await WindowStore.shared.refresh(pid: pid)
            let fresh = await WindowStore.shared.presentable(
                for: pid, sort: self.prefs.windowSort,
                includeMinimized: self.prefs.includeMinimized,
                recency: Recency.shared.windowIDs)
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
    private static func statusGlyph() -> NSImage {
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
            NSGraphicsContext.current?.compositingOperation = .sourceOver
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
        item.button?.image = Self.statusGlyph()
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
