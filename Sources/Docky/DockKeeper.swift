import AppKit

/// Holds an auto-hiding Dock open while a Docky panel is up.
///
/// Without this, stepping from a Dock icon onto the preview panel takes the
/// pointer out of the Dock's reveal zone and the Dock slides away beneath
/// the panel — visually jarring, and it makes returning to another icon a
/// two-step dance.
///
/// Mechanism: `CoreDockSetAutoHideEnabled` (private, exported by HIServices —
/// verified resolving on macOS 27). Auto-hide is suppressed while any panel
/// is visible and restored shortly after the last one hides. Because this
/// temporarily rewrites a *user setting*, restoration is guarded three ways:
/// a debounced restore on panel hide, a restore on app termination, and a
/// sentinel in UserDefaults so a crash while suppressed is repaired on the
/// next launch instead of leaving the user's Dock pinned forever.
@MainActor
final class DockKeeper {
    static let shared = DockKeeper()

    private typealias GetFn = @convention(c) () -> Bool
    private typealias SetFn = @convention(c) (Bool) -> Void

    private let getAutoHide: GetFn?
    private let setAutoHide: SetFn?

    private var suppressed = false
    private var restoreWork: DispatchWorkItem?

    private static let sentinelKey = "dockAutoHideSuppressed"

    private init() {
        let path = "/System/Library/Frameworks/ApplicationServices.framework/"
            + "Versions/A/Frameworks/HIServices.framework/Versions/A/HIServices"
        if let handle = dlopen(path, RTLD_LAZY) {
            getAutoHide = dlsym(handle, "CoreDockGetAutoHideEnabled")
                .map { unsafeBitCast($0, to: GetFn.self) }
            setAutoHide = dlsym(handle, "CoreDockSetAutoHideEnabled")
                .map { unsafeBitCast($0, to: SetFn.self) }
        } else {
            getAutoHide = nil
            setAutoHide = nil
        }

        // Crash recovery: if a previous run died while suppressing, the
        // user's Dock is stuck visible. Put it back.
        if UserDefaults.standard.bool(forKey: Self.sentinelKey) {
            setAutoHide?(true)
            UserDefaults.standard.removeObject(forKey: Self.sentinelKey)
        }
    }

    /// Reconcile suppression against whether ANY panel is currently on screen.
    ///
    /// Call sites used to pair keepRevealed/release per panel, which broke as
    /// soon as two panels existed: hiding the folder panel released
    /// suppression that the preview panel still needed, scheduling a restore
    /// that raced the next show. Suppression is global, so the decision must
    /// be too.
    func sync(anyPanelVisible: Bool) {
        if anyPanelVisible { keepRevealed() } else { release() }
    }

    /// A panel is up: keep the Dock out. No-op when auto-hide is off.
    func keepRevealed() {
        #if DEBUG
        if DebugRender.isActive { return }
        #endif
        restoreWork?.cancel()
        restoreWork = nil
        guard !suppressed, let get = getAutoHide, let set = setAutoHide, get() else { return }
        UserDefaults.standard.set(true, forKey: Self.sentinelKey)
        set(false)
        suppressed = true
    }

    /// The last panel hid: restore auto-hide, debounced so hopping between
    /// icons doesn't make the Dock flap.
    func release() {
        guard suppressed else { return }
        restoreWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.restoreNow() }
        }
        restoreWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    /// Restore auto-hide *now*, before an action that brings a window
    /// forward.
    ///
    /// While suppression is on, the Dock occupies screen space and
    /// `visibleFrame` is correspondingly smaller. An app unhidden or focused
    /// in that moment lays itself out for the smaller frame — and stays that
    /// size after the Dock tucks away again, so windows visibly shrink. Every
    /// path that focuses, unhides or activates something must call this
    /// first, so the app only ever sees the resting screen geometry.
    func restoreBeforeActivating() {
        restoreNow()
    }

    /// Immediate restore — for app termination.
    func restoreNow() {
        restoreWork?.cancel()
        restoreWork = nil
        guard suppressed else { return }
        setAutoHide?(true)
        suppressed = false
        UserDefaults.standard.removeObject(forKey: Self.sentinelKey)
    }
}
