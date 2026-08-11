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
    let capturedAt: ContinuousClock.Instant?
}

/// Main-actor table of the live, non-Sendable things a snapshot may need
/// acted upon: the AX element for close/minimize/raise, and the thumbnail.
@MainActor
final class HandleTable {
    static let shared = HandleTable()

    private var axElements: [CGWindowID: AXUIElement] = [:]
    private let images = NSCache<NSNumber, CGImage>()

    private init() {
        // ~24 windows of retina thumbnails, evicted under memory pressure.
        // DockDoor has no eviction at all (~7.7 MB per window, forever).
        images.totalCostLimit = 64 << 20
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
    private var refreshing: Set<pid_t> = []

    /// Instant read for the hover path. Returns whatever we have now —
    /// possibly stale, possibly empty — and the caller pairs it with
    /// `refresh(pid:)` to reconcile.
    func cached(for pid: pid_t) -> [WindowSnapshot] {
        byApp[pid] ?? []
    }

    /// Re-enumerate an app's windows and refresh thumbnails. Coalesced: a
    /// refresh already in flight for this pid makes this a no-op.
    func refresh(pid: pid_t) async -> [WindowSnapshot] {
        guard !refreshing.contains(pid) else { return byApp[pid] ?? [] }
        refreshing.insert(pid)
        defer { refreshing.remove(pid) }

        // AX enumeration must happen on the main actor (AXUIElement is not
        // Sendable); keep that hop small — enumerate, snapshot, return.
        let snapshots = await Self.enumerate(pid: pid)
        byApp[pid] = snapshots

        // Capture thumbnails off the main actor, one IPC round trip per
        // window, storing into the main-actor cache as each completes.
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
        let ids = (byApp.removeValue(forKey: pid) ?? []).map(\.id)
        await MainActor.run {
            for id in ids { HandleTable.shared.forget(id) }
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
            var windowID = CGWindowID(0)
            guard _AXUIElementGetWindow(axWindow, &windowID) == .success, windowID != 0
            else { continue }

            func attr(_ name: String) -> CFTypeRef? {
                var value: CFTypeRef?
                guard AXUIElementCopyAttributeValue(axWindow, name as CFString, &value) == .success
                else { return nil }
                return value
            }

            var frame = CGRect.zero
            if let posValue = attr(kAXPositionAttribute), let sizeValue = attr(kAXSizeAttribute) {
                var position = CGPoint.zero
                var size = CGSize.zero
                AXValueGetValue(posValue as! AXValue, .cgPoint, &position)
                AXValueGetValue(sizeValue as! AXValue, .cgSize, &size)
                frame = CGRect(origin: position, size: size)
            }

            let isMinimized = (attr(kAXMinimizedAttribute) as? Bool) ?? false

            // Size gate: skip palettes and helper slivers, but never gate
            // minimized windows on size — their AX frame can be degenerate.
            if !isMinimized && (frame.width < 100 || frame.height < 100) { continue }

            HandleTable.shared.setElement(axWindow, for: windowID)
            snapshots.append(WindowSnapshot(
                id: windowID,
                pid: pid,
                title: (attr(kAXTitleAttribute) as? String) ?? "",
                frame: frame,
                isMinimized: isMinimized,
                capturedAt: nil))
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
