import AppKit
import SwiftUI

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
    private let switcher = Switcher()
    private let switcherTap = SwitcherTap()
    private var statusItem: NSStatusItem?
    private var hideWorkItem: DispatchWorkItem?
    private var permissionTimer: Timer?
    private var hoverGeneration = 0

    func applicationDidFinishLaunching(_ notification: Notification) {
        makeStatusItem()

        // Process-global AX timeout floor. Per-element timeouts cover the
        // elements we remember to set them on; this catches every other AX
        // message, which would otherwise run at the system's ~6 s default.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 1.0)

        // Accessibility is required to read the Dock's AX tree. This prompts
        // on first run; the grant sticks because our signing identity is stable.
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(options)
        if !trusted {
            NSLog("[Docky] waiting for Accessibility grant")
            // Poll until granted, then attach. (No notification exists for this.)
            permissionTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, AXIsProcessTrusted() else { return }
                    self.permissionTimer?.invalidate()
                    self.permissionTimer = nil
                    self.startWatching()
                }
            }
        } else {
            startWatching()
        }

        // Screen Recording is needed for real thumbnails. Trigger the system
        // prompt once; without it previews show placeholders, not nothing.
        if !CGPreflightScreenCaptureAccess() {
            CGRequestScreenCaptureAccess()
        }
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
        dockWatcher.start()

        // Touch Recency so it seeds and starts observing before first use.
        _ = Recency.shared

        // Live cache maintenance: apps tell us when their windows change.
        WindowObservers.shared.start()

        // Option+Tab switcher. The tap thread classifies; we act on main.
        switcher.tap = switcherTap
        switcherTap.onCommand = { [weak self] command in
            MainActor.assumeIsolated {
                self?.switcher.handle(command)
            }
        }
        switcherTap.start()
        NSLog("[Docky] watching the Dock; Option+Tab armed")
    }

    private func hoverChanged(_ item: DockWatcher.HoveredItem?) {
        hideWorkItem?.cancel()
        hideWorkItem = nil

        guard let item, let app = item.runningApp else {
            hoverGeneration += 1
            // Small grace period so the pointer can travel from icon to panel
            // without the panel vanishing en route.
            let work = DispatchWorkItem { [weak self] in
                self?.previewPanel.hide()
            }
            hideWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
            return
        }

        // Read-then-refresh: show whatever the store has instantly (stale
        // thumbnails beat a hitch), then reconcile against reality async.
        // The generation guard stops a slow refresh from resurrecting the
        // panel after the pointer has already moved on.
        hoverGeneration += 1
        let generation = hoverGeneration
        let pid = app.processIdentifier
        Task { @MainActor [previewPanel] in
            let cached = await WindowStore.shared.cached(for: pid)
            guard generation == self.hoverGeneration else { return }
            if !cached.isEmpty {
                previewPanel.show(app: app, windows: cached, nearIconFrame: item.iconFrame)
            } else {
                // Moving from a cached app to an uncached one must not leave
                // the previous app's panel up — clicks would act on it.
                previewPanel.hide()
            }
            let fresh = await WindowStore.shared.refresh(pid: pid)
            guard generation == self.hoverGeneration else { return }
            // Nothing to preview → no panel. An empty card on hover is noise.
            if fresh.isEmpty {
                previewPanel.hide()
            } else {
                previewPanel.show(app: app, windows: fresh, nearIconFrame: item.iconFrame)
            }
        }
    }

    // MARK: - Menu bar

    private func makeStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let image = NSImage(systemSymbolName: "dock.rectangle",
                            accessibilityDescription: "Docky")
        image?.isTemplate = true
        item.button?.image = image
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
