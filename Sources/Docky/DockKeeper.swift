import AppKit

/// Repairs a Dock left pinned open by Docky 0.3.0 or earlier.
///
/// Those versions switched the Dock's auto-hide off while a preview was up,
/// so the Dock wouldn't slide away under it. But a Dock that isn't hiding
/// claims screen space: macOS moved and resized every window that touched its
/// edge, on every hover. `DockHolder` keeps the Dock out without touching the
/// setting. Don't bring this back.
///
/// If an old version crashed mid-hover, its marker is still in UserDefaults
/// and auto-hide is still off. Turn it back on, once.
@MainActor
enum DockKeeper {
    private static let sentinelKey = "dockAutoHideSuppressed"

    static func repairAfterOldVersion() {
        guard UserDefaults.standard.bool(forKey: sentinelKey) else { return }
        UserDefaults.standard.removeObject(forKey: sentinelKey)
        let path = "/System/Library/Frameworks/ApplicationServices.framework/"
            + "Versions/A/Frameworks/HIServices.framework/Versions/A/HIServices"
        guard let handle = dlopen(path, RTLD_LAZY),
              let symbol = dlsym(handle, "CoreDockSetAutoHideEnabled") else { return }
        unsafeBitCast(symbol, to: (@convention(c) (Bool) -> Void).self)(true)
    }
}
