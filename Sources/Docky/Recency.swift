import AppKit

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
