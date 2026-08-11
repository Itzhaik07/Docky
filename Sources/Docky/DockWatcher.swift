import AppKit
import ApplicationServices

/// Reports which Dock icon the pointer is over, live.
///
/// ## The idea (DockDoor's single best one)
///
/// We never compute icon geometry ourselves. The Dock highlights whichever
/// icon the pointer is over, and exposes that as the *selected child* of its
/// accessibility list. Subscribing to `kAXSelectedChildrenChangedNotification`
/// on that list means Apple's own hit-testing works for us — magnification,
/// auto-hide, position, and multi-display all behave correctly for free,
/// because the Dock itself is doing the math.
///
/// This is a reimplementation of the approach in DockDoor's `DockObserver`
/// (GPL-3, © 2024 ejbills), not a copy of its code.
///
/// ## What a hover costs
///
/// Two synchronous cross-process AX calls into the Dock (read selection, read
/// item attributes) — measured healthy at well under a millisecond. The AX
/// messaging timeout is capped low so a wedged Dock degrades to a missed
/// hover, not a beachball.
@MainActor
final class DockWatcher {

    struct HoveredItem {
        let title: String
        let bundleURL: URL?
        /// Icon frame in **AppKit screen coordinates** (bottom-left origin).
        let iconFrame: CGRect
        let runningApp: NSRunningApplication?
    }

    /// Fires with the hovered item, or nil when the pointer leaves the Dock.
    var onHoverChange: ((HoveredItem?) -> Void)?

    private var observer: AXObserver?
    private var dockListElement: AXUIElement?
    private var dockPID: pid_t = 0
    private var healthTimer: Timer?

    func start() {
        attachToDock()
        // The Dock can be killed and relaunches with a new PID; our observer
        // dies silently with it. Cheap periodic revalidation, same approach
        // DockDoor settled on after years of "previews stopped working" bugs.
        healthTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkHealth() }
        }
    }

    func stop() {
        healthTimer?.invalidate()
        healthTimer = nil
        detach()
    }

    // MARK: - Attachment

    private func attachToDock() {
        guard let dock = NSRunningApplication
            .runningApplications(withBundleIdentifier: "com.apple.dock").first
        else {
            NSLog("[Docky] Dock process not found")
            return
        }
        dockPID = dock.processIdentifier

        let dockElement = AXUIElementCreateApplication(dockPID)
        // A wedged Dock must cost us a missed hover, not a stall. 250 ms cap.
        AXUIElementSetMessagingTimeout(dockElement, 0.25)

        guard let list = firstChild(of: dockElement, role: kAXListRole) else {
            NSLog("[Docky] Dock AXList not found (is Accessibility granted?)")
            return
        }
        dockListElement = list

        var obs: AXObserver?
        let callback: AXObserverCallback = { _, _, _, refcon in
            guard let refcon else { return }
            let watcher = Unmanaged<DockWatcher>.fromOpaque(refcon).takeUnretainedValue()
            MainActor.assumeIsolated { watcher.selectionChanged() }
        }
        guard AXObserverCreate(dockPID, callback, &obs) == .success, let obs else {
            NSLog("[Docky] AXObserverCreate failed")
            return
        }

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let err = AXObserverAddNotification(
            obs, list, kAXSelectedChildrenChangedNotification as CFString, refcon)
        guard err == .success else {
            NSLog("[Docky] AXObserverAddNotification failed: \(err.rawValue)")
            return
        }

        CFRunLoopAddSource(
            CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        observer = obs
    }

    private func detach() {
        if let obs = observer {
            CFRunLoopRemoveSource(
                CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        }
        observer = nil
        dockListElement = nil
    }

    private func checkHealth() {
        // If the Dock died or its AX tree was rebuilt, our list element goes
        // stale: attribute reads start failing. Reattach when that happens.
        guard let list = dockListElement else {
            attachToDock()
            return
        }
        var role: CFTypeRef?
        if AXUIElementCopyAttributeValue(list, kAXRoleAttribute as CFString, &role) != .success {
            NSLog("[Docky] Dock AX element went stale; reattaching")
            detach()
            attachToDock()
        }
    }

    // MARK: - Selection handling

    private func selectionChanged() {
        guard let list = dockListElement else { return }

        var selectedRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(
            list, kAXSelectedChildrenAttribute as CFString, &selectedRef)
        guard err == .success,
              let selected = selectedRef as? [AXUIElement],
              let item = selected.first
        else {
            onHoverChange?(nil)
            return
        }

        onHoverChange?(resolve(item))
    }

    private func resolve(_ item: AXUIElement) -> HoveredItem? {
        func attr(_ name: String) -> CFTypeRef? {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(item, name as CFString, &value) == .success
            else { return nil }
            return value
        }

        let title = (attr(kAXTitleAttribute) as? String) ?? ""
        let url = attr(kAXURLAttribute) as? URL

        // Icon frame: AX reports top-left-origin global coordinates; AppKit
        // wants bottom-left. Convert against the full desktop bounds.
        var iconFrame = CGRect.zero
        if let posValue = attr(kAXPositionAttribute), let sizeValue = attr(kAXSizeAttribute) {
            var position = CGPoint.zero
            var size = CGSize.zero
            AXValueGetValue(posValue as! AXValue, .cgPoint, &position)
            AXValueGetValue(sizeValue as! AXValue, .cgSize, &size)
            let desktopTop = NSScreen.screens.map { $0.frame.maxY }.max() ?? 0
            iconFrame = CGRect(
                x: position.x,
                y: desktopTop - position.y - size.height,
                width: size.width,
                height: size.height)
        }

        // Resolve to a running app via the bundle behind the icon. Only real,
        // foreground-capable apps count: without the activationPolicy check the
        // name fallback can match a background helper that shares the app's
        // name, making a not-running app look hoverable.
        var running: NSRunningApplication?
        if let url,
           let bundleID = Bundle(url: url)?.bundleIdentifier {
            running = NSRunningApplication
                .runningApplications(withBundleIdentifier: bundleID)
                .first { $0.activationPolicy == .regular && !$0.isTerminated }
        }
        if running == nil, !title.isEmpty {
            // Fallback for items whose AXURL is missing: match by name.
            running = NSWorkspace.shared.runningApplications.first {
                $0.activationPolicy == .regular && !$0.isTerminated
                    && $0.localizedName == title
            }
        }

        return HoveredItem(
            title: title, bundleURL: url, iconFrame: iconFrame, runningApp: running)
    }

    // MARK: - AX helpers

    private func firstChild(of element: AXUIElement, role: String) -> AXUIElement? {
        var childrenRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
            let children = childrenRef as? [AXUIElement]
        else { return nil }

        for child in children {
            var roleRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(child, kAXRoleAttribute as CFString, &roleRef) == .success,
               (roleRef as? String) == role {
                return child
            }
        }
        return nil
    }
}
