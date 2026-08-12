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
    private var focusTimer: Timer?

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

    private func touch(_ pid: pid_t) {
        pids.removeAll { $0 == pid }
        pids.insert(pid, at: 0)
        noteFocusedWindow()
    }

    /// Record whichever window is focused right now.
    ///
    /// There is no system notification for "the focused window changed within
    /// an app", so this is polled — cheaply, and only for the frontmost app,
    /// which is one accessibility read per tick.
    func startTrackingFocusedWindow() {
        guard focusTimer == nil else { return }
        focusTimer = Timer.scheduledTimer(withTimeInterval: 0.7, repeats: true) { _ in
            MainActor.assumeIsolated { Recency.shared.noteFocusedWindow() }
        }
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
