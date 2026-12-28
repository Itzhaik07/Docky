import AppKit
import ApplicationServices
import Observation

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
    /// Lives on another desktop, or in its own fullscreen space.
    var isElsewhere = false
    /// False when the app gave us no accessibility element for the window:
    /// it can still be previewed and focused, but not closed or minimized.
    var isControllable = true
}

@MainActor
@Observable
final class ThumbnailBox {
    var image: CGImage?
    init(image: CGImage?) { self.image = image }
}

/// Main-actor table of the live, non-Sendable things a snapshot may need
/// acted upon: the AX element for close/minimize/raise, and the thumbnail.
@MainActor
final class HandleTable {
    static let shared = HandleTable()

    private(set) var handles: [CGWindowID: AXHandle] = [:]
    private var boxes: [CGWindowID: ThumbnailBox] = [:]
    private let images = NSCache<NSNumber, CGImage>()

    private init() {
        // Thumbnails are downsampled at capture (see WindowCapture), so this
        // holds a great many of them. DockDoor has no eviction at all and
        // retains full-resolution images forever (~7.7 MB per window).
        images.totalCostLimit = 24 << 20
        images.countLimit = 120
    }

    func setHandle(_ handle: AXHandle, for id: CGWindowID) {
        handles[id] = handle
    }

    /// The observable thumbnail a visible card watches. Live captures land
    /// here, so only that card redraws rather than the whole panel.
    func box(for id: CGWindowID) -> ThumbnailBox {
        if let box = boxes[id] { return box }
        let box = ThumbnailBox(image: image(for: id))
        boxes[id] = box
        return box
    }

    /// Boxes hold images strongly, past the cache's budget, so they only
    /// live as long as a panel is showing them.
    func releaseBoxes(except keep: [CGWindowID] = []) {
        for (id, box) in boxes where !keep.contains(id) {
            box.image = nil
            boxes[id] = nil
        }
    }

    func element(for id: CGWindowID) -> AXUIElement? {
        handles[id]?.element
    }

    func setImage(_ image: CGImage, for id: CGWindowID) {
        images.setObject(image, forKey: NSNumber(value: id),
                         cost: image.bytesPerRow * image.height)
        boxes[id]?.image = image
    }

    func image(for id: CGWindowID) -> CGImage? {
        images.object(forKey: NSNumber(value: id))
    }

    func forget(_ id: CGWindowID) {
        handles.removeValue(forKey: id)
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
                     includeElsewhere: Bool, recency: [CGWindowID]) -> [WindowSnapshot] {
        var windows = byApp[pid] ?? []
        if !includeMinimized { windows.removeAll(where: \.isMinimized) }
        if !includeElsewhere { windows.removeAll(where: \.isElsewhere) }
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

    /// Re-enumerate an app's windows and refresh thumbnails.
    ///
    /// Coalesced by *joining*, not skipping: a second caller awaits the
    /// in-flight refresh's real result. The earlier skip-and-return-cache
    /// version handed callers stale (often empty) data that they then treated
    /// as ground truth — hiding panels that should have shown.
    ///
    /// `capture` takes pictures of the windows, so only pass true when
    /// previews are on screen or about to be. Background bookkeeping must
    /// never record the screen.
    func refresh(pid: pid_t, capture: Bool = true) async -> [WindowSnapshot] {
        let snapshots = await refreshList(pid: pid)
        if capture { await Self.captureThumbnails(snapshots.map(\.id)) }
        return snapshots
    }

    private func refreshList(pid: pid_t) async -> [WindowSnapshot] {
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
        // Detached, so neither the main thread nor this actor waits on a slow
        // app: hovers over other icons keep reading the cache meanwhile.
        let known = await MainActor.run { HandleTable.shared.handles }
        let found = await Task.detached(priority: .userInitiated) {
            WindowScanner.scan(pid: pid, known: known)
        }.value

        // The app may have died while we were enumerating.
        guard !tombstones.contains(pid) else { return [] }

        // Prune handles for windows that no longer exist, or the handle
        // table grows monotonically until the app quits.
        let snapshots = found.snapshots
        let gone = Set((byApp[pid] ?? []).map(\.id)).subtracting(snapshots.map(\.id))
        byApp[pid] = snapshots
        await MainActor.run {
            for id in gone { HandleTable.shared.forget(id) }
            for (id, handle) in found.handles { HandleTable.shared.setHandle(handle, for: id) }
        }

        return snapshots
    }

    /// Capture several windows at once, a few at a time. One capture can take
    /// 30-150 ms on a busy GPU, so doing them in sequence made an app with
    /// many windows visibly fill in card by card.
    static func captureThumbnails(_ ids: [CGWindowID], maxHeight: CGFloat = 600) async {
        await withTaskGroup(of: Void.self) { group in
            var pending = ids.makeIterator()
            func addNext() {
                guard let id = pending.next() else { return }
                group.addTask(priority: .userInitiated) {
                    guard !Task.isCancelled,
                          let image = WindowCapture.capture(id, maxHeight: maxHeight) else { return }
                    await HandleTable.shared.setImage(image, for: id)
                }
            }
            for _ in 0..<3 { addNext() }
            while await group.next() != nil { addNext() }
        }
    }

    func evict(pid: pid_t) async {
        tombstones.insert(pid)
        inFlight[pid]?.cancel()
        inFlight[pid] = nil
        let ids = (byApp.removeValue(forKey: pid) ?? []).map(\.id)
        await MainActor.run {
            for id in ids { HandleTable.shared.forget(id) }
        }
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
        // May be nil for a window on another desktop. The WindowServer calls
        // below need only the window id, so those still come forward.
        let element = HandleTable.shared.element(for: id)

        // Un-minimize first if needed; raising a minimized window does nothing.
        if let element {
            var minRef: CFTypeRef?
            AXUIElementCopyAttributeValue(element, kAXMinimizedAttribute as CFString, &minRef)
            if (minRef as? Bool) == true {
                AXUIElementSetAttributeValue(
                    element, kAXMinimizedAttribute as CFString, false as CFBoolean)
            }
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

        if let element { AXUIElementPerformAction(element, kAXRaiseAction as CFString) }
    }
}

extension WindowActions {
    enum Arrangement { case fill, left, right }

    /// Move and resize a window within the screen it is on.
    static func arrange(_ window: WindowSnapshot, _ arrangement: Arrangement) {
        guard let element = HandleTable.shared.element(for: window.id) else { return }
        let frame = window.frame.flippedForAppKit
        let screen = NSScreen.screens.first { $0.frame.contains(CGPoint(x: frame.midX, y: frame.midY)) }
            ?? NSScreen.main
        guard var target = screen?.visibleFrame else { return }
        if arrangement != .fill { target.size.width = (target.width / 2).rounded(.down) }
        if arrangement == .right { target.origin.x += target.width }
        target = target.flippedForAppKit

        AXUIElementSetAttributeValue(element, kAXMinimizedAttribute as CFString, false as CFBoolean)
        func setPosition() {
            var origin = target.origin
            if let value = AXValueCreate(.cgPoint, &origin) {
                AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value)
            }
        }
        // Position twice: an app may clamp the first move while the window is
        // still its old size.
        setPosition()
        var size = target.size
        if let value = AXValueCreate(.cgSize, &size) {
            AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, value)
        }
        setPosition()
    }

    static func toggleFullScreen(_ id: CGWindowID) {
        guard let element = HandleTable.shared.element(for: id) else { return }
        var ref: CFTypeRef?
        AXUIElementCopyAttributeValue(element, "AXFullScreen" as CFString, &ref)
        let on = (ref as? Bool) ?? false
        AXUIElementSetAttributeValue(element, "AXFullScreen" as CFString, (!on) as CFBoolean)
    }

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
