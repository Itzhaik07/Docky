import AppKit
import ApplicationServices

/// An accessibility element that may cross threads. AXUIElement is an
/// immutable token for a remote object and its calls are plain IPC; it only
/// lacks the annotation.
struct AXHandle: @unchecked Sendable {
    let element: AXUIElement
}

/// Finds every window an app has, on every desktop.
///
/// Accessibility alone is not enough: `kAXWindows` omits windows on other
/// desktops and in fullscreen spaces, and fails outright when an app is too
/// busy to answer. So its answer is merged with the WindowServer's, which
/// always knows what is on screen where.
enum WindowScanner {

    struct Result: Sendable {
        var snapshots: [WindowSnapshot]
        var handles: [CGWindowID: AXHandle]
    }

    /// A window as the WindowServer describes it.
    struct ServerWindow: Sendable, Equatable {
        let id: CGWindowID
        let title: String
        let frame: CGRect
        let isElsewhere: Bool
    }

    /// Blocking. Call off the main thread.
    static func scan(pid: pid_t, known: [CGWindowID: AXHandle]) -> Result {
        let listed = accessibilityWindows(pid: pid)
        let server = serverWindows(pid: pid)
        let extra = missing(from: listed?.snapshots, server: server)

        var result = listed ?? Result(snapshots: [], handles: [:])
        guard !extra.isEmpty else { return result }

        // Elements stay valid across desktops, so reuse any we already hold
        // and only search for the rest.
        var handles = known.filter { entry in extra.contains { $0.id == entry.key } }
        let unknown = Set(extra.map(\.id)).subtracting(handles.keys)
        if !unknown.isEmpty, SearchCooldown.shared.mayStart(pid: pid, windows: unknown) {
            handles.merge(search(pid: pid, for: unknown)) { old, _ in old }
        }
        for window in extra {
            result.snapshots.append(WindowSnapshot(
                id: window.id, pid: pid, title: window.title, frame: window.frame,
                isMinimized: false, isElsewhere: window.isElsewhere,
                isControllable: handles[window.id] != nil))
        }
        result.handles.merge(handles) { old, _ in old }
        return result
    }

    /// Which server windows to add to the accessibility list. `listed` is nil
    /// when the app did not answer.
    ///
    /// On the current desktop a responsive app's own list is authoritative:
    /// anything extra there is an overlay or helper, not a window. Untitled
    /// windows are skipped for the same reason.
    static func missing(from listed: [WindowSnapshot]?, server: [ServerWindow]) -> [ServerWindow] {
        let have = Set((listed ?? []).map(\.id))
        return server.filter {
            !have.contains($0.id) && !$0.title.isEmpty
                && $0.frame.width >= 100 && $0.frame.height >= 100
                && (listed == nil || $0.isElsewhere)
        }
    }

    // MARK: - WindowServer

    private static func serverWindows(pid: pid_t) -> [ServerWindow] {
        let connection = CGSMainConnectionID()
        guard let displays = CGSCopyManagedDisplaySpaces(connection) as? [[String: Any]]
        else { return [] }

        // Option 2 returns windows that are really ordered in, which leaves
        // out hidden helper windows and background tabs.
        var here: Set<CGWindowID> = [], elsewhere: Set<CGWindowID> = []
        for display in displays {
            let current = ((display["Current Space"] as? [String: Any])?["id64"] as? NSNumber)?.uint64Value
            for space in display["Spaces"] as? [[String: Any]] ?? [] {
                guard let id = (space["id64"] as? NSNumber)?.uint64Value else { continue }
                var set: UInt64 = 0, clear: UInt64 = 0
                let ids = CGSCopyWindowsWithOptionsAndTags(
                    connection, 0, [NSNumber(value: id)] as CFArray, 2, &set, &clear)
                    as? [NSNumber] ?? []
                let windows = ids.map { CGWindowID($0.uint32Value) }
                if id == current { here.formUnion(windows) } else { elsewhere.formUnion(windows) }
            }
        }

        let info = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
        return info.compactMap { entry in
            guard entry[kCGWindowOwnerPID as String] as? pid_t == pid,
                  entry[kCGWindowLayer as String] as? Int == 0,
                  let id = entry[kCGWindowNumber as String] as? CGWindowID,
                  here.contains(id) || elsewhere.contains(id),
                  let bounds = entry[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds)
            else { return nil }
            return ServerWindow(id: id, title: entry[kCGWindowName as String] as? String ?? "",
                                frame: frame, isElsewhere: !here.contains(id))
        }
    }

    // MARK: - Accessibility

    /// Nil when the app failed to answer, which is not the same as having no
    /// windows: treating the two alike used to wipe a busy app's previews.
    private static func accessibilityWindows(pid: pid_t) -> Result? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var ref: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &ref)
        guard error == .success, let windows = ref as? [AXUIElement] else {
            return error == .cannotComplete || error == .apiDisabled
                ? nil : Result(snapshots: [], handles: [:])
        }

        var result = Result(snapshots: [], handles: [:])
        // Four reads in one round trip instead of four.
        let names = [kAXPositionAttribute, kAXSizeAttribute,
                     kAXMinimizedAttribute, kAXTitleAttribute] as CFArray
        for window in windows {
            // Timeouts are per element, not inherited from the app.
            AXUIElementSetMessagingTimeout(window, 0.25)
            var id = CGWindowID(0)
            guard _AXUIElementGetWindow(window, &id) == .success, id != 0 else { continue }

            var valuesRef: CFArray?
            let read = AXUIElementCopyMultipleAttributeValues(window, names, [], &valuesRef)
            // The app hung partway: don't pay the timeout once per window.
            if read == .cannotComplete { return nil }
            let values = valuesRef as? [AnyObject] ?? []
            func value(_ index: Int) -> AnyObject? {
                values.indices.contains(index) ? values[index] : nil
            }

            // A failed decode means unknown, not zero, so it must not trip
            // the size gate below.
            var position = CGPoint.zero, size = CGSize.zero
            let hasFrame = axValue(value(0)).map { AXValueGetValue($0, .cgPoint, &position) } == true
                && axValue(value(1)).map { AXValueGetValue($0, .cgSize, &size) } == true
            let isMinimized = (value(2) as? Bool) ?? false
            if hasFrame && !isMinimized && (size.width < 100 || size.height < 100) { continue }

            result.handles[id] = AXHandle(element: window)
            result.snapshots.append(WindowSnapshot(
                id: id, pid: pid, title: (value(3) as? String) ?? "",
                frame: hasFrame ? CGRect(origin: position, size: size) : .zero,
                isMinimized: isMinimized))
        }
        return result
    }

    private static func axValue(_ value: AnyObject?) -> AXValue? {
        guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        return (value as! AXValue)
    }

    /// Find elements for windows the app won't list, by trying element ids in
    /// turn. Time-boxed: the ids are small in most apps, and without a match
    /// the window still previews and focuses.
    private static func search(pid: pid_t, for ids: Set<CGWindowID>) -> [CGWindowID: AXHandle] {
        var found: [CGWindowID: AXHandle] = [:]
        let deadline = Date().addingTimeInterval(0.2)
        var token = Data(count: 20)
        withUnsafeBytes(of: pid) { token.replaceSubrange(0..<4, with: $0) }
        withUnsafeBytes(of: Int32(0x636f_636f)) { token.replaceSubrange(8..<12, with: $0) }

        for candidate in UInt64(0)..<2000 {
            guard found.count < ids.count, Date() < deadline else { break }
            withUnsafeBytes(of: candidate) { token.replaceSubrange(12..<20, with: $0) }
            guard let element = _AXUIElementCreateWithRemoteToken(token as CFData)?.takeRetainedValue()
            else { continue }
            AXUIElementSetMessagingTimeout(element, 0.05)
            var role: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role) == .success,
                  role as? String == kAXWindowRole else { continue }
            var id = CGWindowID(0)
            guard _AXUIElementGetWindow(element, &id) == .success, ids.contains(id) else { continue }
            AXUIElementSetMessagingTimeout(element, 0.25)
            found[id] = AXHandle(element: element)
        }
        return found
    }
}

/// Stops a fruitless element search from repeating on every hover.
private final class SearchCooldown: @unchecked Sendable {
    static let shared = SearchCooldown()
    private let lock = NSLock()
    private var last: [pid_t: (windows: Set<CGWindowID>, at: Date)] = [:]

    func mayStart(pid: pid_t, windows: Set<CGWindowID>) -> Bool {
        lock.withLock {
            if let previous = last[pid], windows.isSubset(of: previous.windows),
               Date().timeIntervalSince(previous.at) < 20 { return false }
            last[pid] = (windows, Date())
            return true
        }
    }
}
