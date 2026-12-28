import AppKit
import ApplicationServices

/// Keeps the WindowStore fresh by listening, not polling.
///
/// One AXObserver per regular app, watching window creation, destruction,
/// and (de)miniaturization. Events are debounced per-app and trigger a store
/// refresh, so the cache tracks reality within ~300 ms of it changing —
/// which is what makes hover previews and the switcher correct on first
/// glance rather than one-interaction stale.
///
/// Callbacks arrive on the main run loop (the observers' sources are added
/// there); the actual refresh work happens in the store, off main.
@MainActor
final class WindowObservers {
    static let shared = WindowObservers()

    private var observers: [pid_t: AXObserver] = [:]
    private var pendingRefresh: [pid_t: DispatchWorkItem] = [:]

    private static let notifications: [String] = [
        kAXWindowCreatedNotification,
        kAXUIElementDestroyedNotification,
        kAXWindowMiniaturizedNotification,
        kAXWindowDeminiaturizedNotification,
    ]

    /// Focus changes update window recency immediately and cost nothing —
    /// no refresh, no capture. Kept separate from the list above so it
    /// bypasses the 300 ms window-churn debounce.
    private static let focusNotification = kAXFocusedWindowChangedNotification

    private init() {}

    private var started = false

    func start() {
        guard !started else { return }
        started = true
        for app in NSWorkspace.shared.runningApplications
        where app.activationPolicy == .regular && !app.isTerminated {
            attach(to: app.processIdentifier)
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil, queue: .main
        ) { note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey]
                    as? NSRunningApplication,
                  app.activationPolicy == .regular else { return }
            let pid = app.processIdentifier
            MainActor.assumeIsolated {
                // A freshly launched app takes a moment to stand up its AX
                // tree; attaching instantly often yields a dead observer.
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    WindowObservers.shared.attach(to: pid)
                }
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
                WindowObservers.shared.detach(from: pid)
            }
        }
    }

    // MARK: - Per-app attachment

    func attachIfNeeded(_ app: NSRunningApplication) {
        guard started, app.activationPolicy == .regular else { return }
        attach(to: app.processIdentifier)
    }

    private func attach(to pid: pid_t) {
        guard observers[pid] == nil else { return }

        var observer: AXObserver?
        let callback: AXObserverCallback = { _, _, notification, refcon in
            // refcon carries the pid directly — no object lifetime to manage.
            let pid = pid_t(Int(bitPattern: refcon))
            let name = notification as String
            MainActor.assumeIsolated {
                if name == WindowObservers.focusNotification {
                    Recency.shared.noteFocusedWindow()
                } else {
                    WindowObservers.shared.windowsChanged(for: pid)
                }
            }
        }
        guard AXObserverCreate(pid, callback, &observer) == .success,
              let observer else { return }

        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, 0.25)
        let refcon = UnsafeMutableRawPointer(bitPattern: Int(pid))

        var added = false
        _ = AXObserverAddNotification(observer, element,
                                      Self.focusNotification as CFString, refcon)
        for name in Self.notifications {
            if AXObserverAddNotification(observer, element, name as CFString, refcon) == .success {
                added = true
            }
        }
        guard added else { return }

        CFRunLoopAddSource(
            CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        observers[pid] = observer
    }

    private func detach(from pid: pid_t) {
        if let observer = observers.removeValue(forKey: pid) {
            CFRunLoopRemoveSource(
                CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        pendingRefresh.removeValue(forKey: pid)?.cancel()
    }

    // MARK: - Debounced refresh

    private func windowsChanged(for pid: pid_t) {
        // Window churn comes in bursts (a closing window fires destroyed
        // notifications for its whole subtree). One refresh per burst.
        pendingRefresh[pid]?.cancel()
        let work = DispatchWorkItem {
            Task { _ = await WindowStore.shared.refresh(pid: pid, capture: false) }
        }
        pendingRefresh[pid] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }
}
