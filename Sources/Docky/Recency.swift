import AppKit
import ApplicationServices

/// Most-recently-used app order, maintained live.
///
/// Updated *synchronously* on activation — DockDoor defers its MRU update by
/// 300 ms, which breaks the classic two-window toggle: Alt-Tab, work, Alt-Tab
/// again within the window and you land on the wrong window because the list
/// hasn't caught up yet.
@MainActor
final class Recency {
    static let shared = Recency()

    /// Most recent first.
    private(set) var pids: [pid_t] = []

    /// Window ids, most recent first. App-level recency orders which app you
    /// return to; this orders which *window* within it — so the two-window
    /// toggle lands on the exact window you left, even when both belong to
    /// the same app.
    private(set) var windowIDs: [CGWindowID] = []

    private init() {
        // Seed with the current frontmost so the toggle works immediately
        // after launch rather than after two activations.
        if let front = NSWorkspace.shared.frontmostApplication {
            pids = [front.processIdentifier]
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil, queue: .main
        ) { note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey]
                    as? NSRunningApplication else { return }
            let pid = app.processIdentifier
            MainActor.assumeIsolated {
                Recency.shared.touch(pid)
                // An app too busy to accept an observer when it launched
                // gets another chance once it is in use.
                WindowObservers.shared.attachIfNeeded(app)
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil, queue: .main
        ) { note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey]
                    as? NSRunningApplication else { return }
            let pid = app.processIdentifier
            MainActor.assumeIsolated {
                Recency.shared.pids.removeAll { $0 == pid }
                Task { await WindowStore.shared.evict(pid: pid) }
            }
        }
    }

    /// Which app was frontmost *before* the most recent activation, and when
    /// that activation happened.
    ///
    /// Sampling `frontmostApplication` during a Dock click is useless: macOS
    /// activates the clicked app on mouse-DOWN, so by the time anything can
    /// look, the app you are switching TO already appears to have been
    /// frontmost all along. Keeping the previous value plus a timestamp lets
    /// a caller ask what was true a moment ago.
    private(set) var previousFrontmostPID: pid_t = 0
    private(set) var lastActivation: Date = .distantPast

    /// The app that was frontmost `within` seconds ago — i.e. before a click
    /// that may have just changed it.
    func frontmostPID(before within: TimeInterval) -> pid_t {
        if Date().timeIntervalSince(lastActivation) < within {
            return previousFrontmostPID
        }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
    }

    private func touch(_ pid: pid_t) {
        if pids.first != pid {
            previousFrontmostPID = pids.first ?? 0
            lastActivation = Date()
        }
        pids.removeAll { $0 == pid }
        pids.insert(pid, at: 0)
        noteFocusedWindow()
    }

    /// Record whichever window is focused right now.
    ///
    /// Driven by `kAXFocusedWindowChangedNotification` from WindowObservers,
    /// not polled. An earlier version polled every 0.7 s and was the app's
    /// entire idle CPU cost; a menu bar utility that burns cycles doing
    /// nothing is a menu bar utility people uninstall.
    func startTrackingFocusedWindow() {
        noteFocusedWindow()   // seed with the current front window
    }

    func noteFocusedWindow() {
        guard let app = NSWorkspace.shared.frontmostApplication else { return }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.15)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element, kAXFocusedWindowAttribute as CFString, &focused) == .success,
            let window = focused
        else { return }
        var id = CGWindowID(0)
        guard _AXUIElementGetWindow(window as! AXUIElement, &id) == .success, id != 0
        else { return }
        guard windowIDs.first != id else { return }
        windowIDs.removeAll { $0 == id }
        windowIDs.insert(id, at: 0)
        if windowIDs.count > 200 { windowIDs.removeLast(windowIDs.count - 200) }
    }

    /// Rank for a window: lower is more recent. Unseen windows sort last.
    func rank(of id: CGWindowID) -> Int {
        windowIDs.firstIndex(of: id) ?? Int.max
    }

    /// All regular running apps, MRU first, never-activated ones last.
    func orderedApps() -> [NSRunningApplication] {
        let running = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && !$0.isTerminated }
        var byPid: [pid_t: NSRunningApplication] = [:]
        for app in running { byPid[app.processIdentifier] = app }

        var ordered: [NSRunningApplication] = []
        for pid in pids {
            if let app = byPid.removeValue(forKey: pid) { ordered.append(app) }
        }
        ordered.append(contentsOf: byPid.values)
        return ordered
    }
}
