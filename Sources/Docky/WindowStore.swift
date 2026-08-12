import AppKit
import ApplicationServices

/// Pure-data description of a window. `Sendable` by construction — no AX
/// handles, no images, no live objects — so it crosses threads freely.
///
/// This split (snapshots here, live handles in `HandleTable`) is the single
/// most important architectural decision in Docky. DockDoor fuses both into
/// one struct, which forces its cache behind a global lock, which is why
/// blocking calls end up inside that lock, which is why "restart it" is its
/// most-reported bug. Keeping snapshots pure makes that failure mode
/// unrepresentable rather than merely avoided.
struct WindowSnapshot: Sendable, Identifiable {
    let id: CGWindowID
    let pid: pid_t
    let title: String
    let frame: CGRect
    let isMinimized: Bool
}

/// Main-actor table of the live, non-Sendable things a snapshot may need
/// acted upon: the AX element for close/minimize/raise, and the thumbnail.
@MainActor
final class HandleTable {
    static let shared = HandleTable()

    private var axElements: [CGWindowID: AXUIElement] = [:]
    private let images = NSCache<NSNumber, CGImage>()

    private init() {
        // Thumbnails are downsampled at capture (see WindowCapture), so this
        // holds a great many of them. DockDoor has no eviction at all and
        // retains full-resolution images forever (~7.7 MB per window).
        images.totalCostLimit = 24 << 20
        images.countLimit = 120
    }

    func setElement(_ element: AXUIElement, for id: CGWindowID) {
        axElements[id] = element
    }

    func element(for id: CGWindowID) -> AXUIElement? {
        axElements[id]
    }

    func setImage(_ image: CGImage, for id: CGWindowID) {
        images.setObject(image, forKey: NSNumber(value: id),
                         cost: image.bytesPerRow * image.height)
    }

    func image(for id: CGWindowID) -> CGImage? {
        images.object(forKey: NSNumber(value: id))
    }

    func forget(_ id: CGWindowID) {
        axElements.removeValue(forKey: id)
        images.removeObject(forKey: NSNumber(value: id))
    }
}

/// The window cache. Hover reads it synchronously-fast; refresh work happens
/// here, off the main thread, and never under a lock the UI can contend on.
actor WindowStore {
    static let shared = WindowStore()

    private var byApp: [pid_t: [WindowSnapshot]] = [:]
    private var inFlight: [pid_t: Task<[WindowSnapshot], Never>] = [:]

    /// Apps that terminated. A refresh that was already past enumeration when
    /// the app died must not resurrect its snapshots. Pids are not promptly
    /// reused by the kernel, and a relaunched app gets a fresh pid, so a
    /// tombstone by pid is safe to keep.
    private var tombstones: Set<pid_t> = []

    /// Instant read for the hover path. Returns whatever we have now —
    /// possibly stale, possibly empty — and the caller pairs it with
    /// `refresh(pid:)` to reconcile.
    func cached(for pid: pid_t) -> [WindowSnapshot] {
        byApp[pid] ?? []
    }

    /// Cached windows with the user's sort order and minimized preference
    /// applied. Callers that display windows should use this; the raw
    /// `cached` stays available for bookkeeping.
    func presentable(for pid: pid_t, sort: String, includeMinimized: Bool,
                     recency: [CGWindowID]) -> [WindowSnapshot] {
        var windows = byApp[pid] ?? []
        if !includeMinimized { windows.removeAll(where: \.isMinimized) }
        switch sort {
        case "title":
            windows.sort { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        case "app":
            break   // the order the accessibility API reported
        default:
            let rank = { (id: CGWindowID) in recency.firstIndex(of: id) ?? Int.max }
            windows.sort { rank($0.id) < rank($1.id) }
        }
        return windows
    }

    /// Counts only, for the badge overlay: enumerate, publish the count,
    /// capture nothing.
    ///
    /// Deliberately does NOT populate `byApp` — that would hand the hover
    /// fast path snapshots with no thumbnails behind them, since only
    /// `performRefresh` fills the image cache.
    func refreshCount(pid: pid_t) async {
        guard !tombstones.contains(pid) else { return }
        let snapshots = await Self.enumerate(pid: pid)
        guard !tombstones.contains(pid) else { return }
        let visible = snapshots.filter { !$0.isMinimized }.count
        await MainActor.run {
            WindowCountCache.shared.set(snapshots.count, visible: visible, for: pid)
        }
    }

    /// Re-enumerate an app's windows and refresh thumbnails.
    ///
    /// Coalesced by *joining*, not skipping: a second caller awaits the
    /// in-flight refresh's real result. The earlier skip-and-return-cache
    /// version handed callers stale (often empty) data that they then treated
    /// as ground truth — hiding panels that should have shown.
    func refresh(pid: pid_t) async -> [WindowSnapshot] {
        if let running = inFlight[pid] {
            return await running.value
        }
        guard !tombstones.contains(pid) else { return [] }

        let task = Task { [weak self] in
            await self?.performRefresh(pid: pid) ?? []
        }
        inFlight[pid] = task
        let result = await task.value
        inFlight[pid] = nil
        return result
    }

    private func performRefresh(pid: pid_t) async -> [WindowSnapshot] {
        // AX enumeration must happen on the main actor (AXUIElement is not
        // Sendable); keep that hop small — enumerate, snapshot, return.
        let snapshots = await Self.enumerate(pid: pid)

        // The app may have died while we were enumerating.
        guard !tombstones.contains(pid) else { return [] }

        // Prune handles for windows that no longer exist, or the handle
        // table grows monotonically until the app quits.
        let oldIDs = Set((byApp[pid] ?? []).map(\.id))
        let newIDs = Set(snapshots.map(\.id))
        let goneIDs = oldIDs.subtracting(newIDs)
        byApp[pid] = snapshots
        if !goneIDs.isEmpty {
            await MainActor.run {
                for id in goneIDs { HandleTable.shared.forget(id) }
            }
        }

        // Keep the badge overlay's counts current without it enumerating
        // anything itself.
        let count = snapshots.count
        let visible = snapshots.filter { !$0.isMinimized }.count
        await MainActor.run {
            WindowCountCache.shared.set(count, visible: visible, for: pid)
        }

        // Capture thumbnails, one IPC round trip per window, storing into
        // the main-actor cache as each completes.
        for snapshot in snapshots {
            let image = WindowCapture.capture(snapshot.id)
            if let image {
                await MainActor.run {
                    HandleTable.shared.setImage(image, for: snapshot.id)
                }
            }
        }
        return snapshots
    }

    func evict(pid: pid_t) async {
        tombstones.insert(pid)
        inFlight[pid]?.cancel()
        inFlight[pid] = nil
        let ids = (byApp.removeValue(forKey: pid) ?? []).map(\.id)
        await MainActor.run {
            for id in ids { HandleTable.shared.forget(id) }
            WindowCountCache.shared.forget(pid)
        }
    }

    // MARK: - Enumeration (main-actor hop)

    @MainActor
    private static func enumerate(pid: pid_t) -> [WindowSnapshot] {
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.25)

        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            appElement, kAXWindowsAttribute as CFString, &windowsRef) == .success,
            let axWindows = windowsRef as? [AXUIElement]
        else { return [] }

        var snapshots: [WindowSnapshot] = []
        for axWindow in axWindows {
            // Timeouts are per-element, NOT inherited from the app element —
            // without this, reads on a wedged app's windows run at the ~6 s
            // global default, on the main actor.
            AXUIElementSetMessagingTimeout(axWindow, 0.25)
            var windowID = CGWindowID(0)
            guard _AXUIElementGetWindow(axWindow, &windowID) == .success, windowID != 0
            else { continue }

            func attr(_ name: String) -> CFTypeRef? {
                var value: CFTypeRef?
                guard AXUIElementCopyAttributeValue(axWindow, name as CFString, &value) == .success
                else { return nil }
                return value
            }

            // Decode the frame honestly: a failed decode means unknown, not
            // zero. Gating on a defaulted zero frame silently dropped real
            // windows whenever an app returned an unexpected AXValue shape.
            var frame = CGRect.zero
            var hasFrame = false
            if let posValue = attr(kAXPositionAttribute),
               let sizeValue = attr(kAXSizeAttribute),
               CFGetTypeID(posValue) == AXValueGetTypeID(),
               CFGetTypeID(sizeValue) == AXValueGetTypeID() {
                var position = CGPoint.zero
                var size = CGSize.zero
                let gotPos = AXValueGetValue(posValue as! AXValue, .cgPoint, &position)
                let gotSize = AXValueGetValue(sizeValue as! AXValue, .cgSize, &size)
                if gotPos && gotSize {
                    frame = CGRect(origin: position, size: size)
                    hasFrame = true
                }
            }

            let isMinimized = (attr(kAXMinimizedAttribute) as? Bool) ?? false

            // Size gate: skip palettes and helper slivers — but only when we
            // actually know the size, and never for minimized windows, whose
            // AX frame can be degenerate.
            if hasFrame && !isMinimized && (frame.width < 100 || frame.height < 100) { continue }

            HandleTable.shared.setElement(axWindow, for: windowID)
            snapshots.append(WindowSnapshot(
                id: windowID,
                pid: pid,
                title: (attr(kAXTitleAttribute) as? String) ?? "",
                frame: frame,
                isMinimized: isMinimized))
        }
        return snapshots
    }
}

// MARK: - Window actions

/// Actions on a snapshot, resolved through the handle table on demand.
@MainActor
enum WindowActions {

    static func close(_ id: CGWindowID) {
        guard let element = HandleTable.shared.element(for: id) else { return }
        var buttonRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(
            element, kAXCloseButtonAttribute as CFString, &buttonRef) == .success,
           let button = buttonRef {
            AXUIElementPerformAction(button as! AXUIElement, kAXPressAction as CFString)
        }
    }

    static func minimize(_ id: CGWindowID) {
        guard let element = HandleTable.shared.element(for: id) else { return }
        var current: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXMinimizedAttribute as CFString, &current)
        let minimized = (current as? Bool) ?? false
        AXUIElementSetAttributeValue(
            element, kAXMinimizedAttribute as CFString,
            (!minimized) as CFBoolean)
    }

    static func focus(_ id: CGWindowID, app: NSRunningApplication) {
        guard let element = HandleTable.shared.element(for: id) else { return }

        // Un-minimize first if needed; raising a minimized window does nothing.
        var minRef: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXMinimizedAttribute as CFString, &minRef)
        if (minRef as? Bool) == true {
            AXUIElementSetAttributeValue(
                element, kAXMinimizedAttribute as CFString, false as CFBoolean)
        }

        var psn = ProcessSerialNumber()
        guard GetProcessForPID(app.processIdentifier, &psn) == noErr else { return }
        _ = _SLPSSetFrontProcessWithOptions(&psn, id, SLPSMode.userGenerated.rawValue)

        var bytes = [UInt8](repeating: 0, count: 0xf8)
        bytes[0x04] = 0xf8
        bytes[0x08] = 0x01
        bytes[0x3a] = 0x10
        var windowID = UInt32(id)
        withUnsafeBytes(of: &windowID) { widBytes in
            for i in 0..<4 { bytes[0x3c + i] = widBytes[i] }
        }
        bytes.withUnsafeMutableBufferPointer { buffer in
            _ = SLPSPostEventRecordTo(&psn, buffer.baseAddress!)
        }

        AXUIElementPerformAction(element, kAXRaiseAction as CFString)
    }
}

extension WindowActions {
    /// Ask an app to open a new window by synthesizing Command-N to it.
    /// Universal because virtually every Mac app maps File ▸ New Window there;
    /// apps without the menu item simply ignore it.
    static func sendNewWindow(to app: NSRunningApplication) {
        let source = CGEventSource(stateID: .combinedSessionState)
        let nKey: CGKeyCode = 45
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: nKey, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: nKey, keyDown: false)
        else { return }
        down.flags = .maskCommand
        up.flags = .maskCommand
        let pid = app.processIdentifier
        down.postToPid(pid)
        up.postToPid(pid)
    }
}
