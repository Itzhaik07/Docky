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
        /// Icon frame in **AppKit screen coordinates** (bottom-left origin).
        let iconFrame: CGRect
        /// The whole Dock strip, same coordinate space. With auto-hide the
        /// Dock may still be sliding when we're asked to place a panel, so
        /// callers must clear this rect rather than merely clearing the icon.
        let dockFrame: CGRect
        let runningApp: NSRunningApplication?
        /// Set when the hovered item is a folder (or the Trash): the
        /// directory to preview.
        let folderURL: URL?
    }

    /// Convert an AX element's position/size to AppKit screen coordinates.
    /// AX reports top-left origin relative to the primary screen.
    private func frame(of element: AXUIElement) -> CGRect? {
        func attr(_ name: String) -> CFTypeRef? {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success
            else { return nil }
            return value
        }
        guard let posValue = attr(kAXPositionAttribute),
              let sizeValue = attr(kAXSizeAttribute),
              CFGetTypeID(posValue) == AXValueGetTypeID(),
              CFGetTypeID(sizeValue) == AXValueGetTypeID()
        else { return nil }
        var position = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posValue as! AXValue, .cgPoint, &position),
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &size)
        else { return nil }
        let primaryTop = NSScreen.screens.first?.frame.maxY ?? 0
        return CGRect(x: position.x, y: primaryTop - position.y - size.height,
                      width: size.width, height: size.height)
    }

    /// Fires with the hovered item, or nil when the pointer leaves the Dock.
    var onHoverChange: ((HoveredItem?) -> Void)?

    private var observer: AXObserver?
    private var dockListElement: AXUIElement?
    private var dockPID: pid_t = 0
    private var healthTimer: Timer?

    func start() {
        // Idempotent: applyPreferences calls this on every preference change,
        // and the old version stacked a new health timer each time. Those
        // orphans kept re-attaching the Dock observer, so turning previews
        // OFF silently turned itself back on.
        guard healthTimer == nil else { return }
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

    /// All-or-nothing: every step must succeed or all state is rolled back,
    /// so the health timer keeps retrying. The earlier version stored the
    /// list element before observer registration — if registration then
    /// failed, `checkHealth` saw a valid-looking element and never repaired,
    /// leaving hover permanently dead.
    private func attachToDock() {
        guard let dock = NSRunningApplication
            .runningApplications(withBundleIdentifier: "com.apple.dock").first
        else {
            NSLog("[Docky] Dock process not found")
            return
        }
        dockPID = dock.processIdentifier

        let dockElement = AXUIElementCreateApplication(dockPID)
        // A wedged Dock must cost us a missed hover, not a stall. The timeout
        // is per-element (it does NOT inherit to children), so it's set again
        // on every element we message.
        AXUIElementSetMessagingTimeout(dockElement, 0.25)

        guard let list = firstChild(of: dockElement, role: kAXListRole) else {
            NSLog("[Docky] Dock AXList not found (is Accessibility granted?)")
            return
        }
        AXUIElementSetMessagingTimeout(list, 0.25)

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
        // Commit state only now, with everything wired.
        dockListElement = list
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
        // Also treat a half-attached state (element without observer, or
        // vice versa) as broken — partial success must never look healthy.
        guard let list = dockListElement, observer != nil else {
            detach()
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

    /// A fresh read of whatever the pointer is over right now.
    ///
    /// The click-to-hide gesture must not trust the last hover event: that is
    /// delivered behind the hover delay, so a quick click can land while the
    /// remembered item is still the previous one — or nil.
    func currentHoveredItem() -> HoveredItem? {
        guard let list = dockListElement else { return nil }
        var selectedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            list, kAXSelectedChildrenAttribute as CFString, &selectedRef) == .success,
            let selected = selectedRef as? [AXUIElement],
            let item = selected.first
        else { return nil }
        return resolve(item, dockFrame: frame(of: list) ?? .zero)
    }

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

        let dockFrame = dockListElement.flatMap { frame(of: $0) } ?? .zero
        onHoverChange?(resolve(item, dockFrame: dockFrame))
    }

    private func resolve(_ item: AXUIElement, dockFrame: CGRect) -> HoveredItem? {
        AXUIElementSetMessagingTimeout(item, 0.25)
        func attr(_ name: String) -> CFTypeRef? {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(item, name as CFString, &value) == .success
            else { return nil }
            return value
        }

        let title = (attr(kAXTitleAttribute) as? String) ?? ""

        // Only application dock items resolve to apps. Folders, documents,
        // the Trash, and minimized-window tiles must not be name-matched to
        // whatever running app happens to share their title (a folder named
        // "Music" is not the Music app).
        let subrole = attr(kAXSubroleAttribute) as? String
        let isAppItem = subrole == "AXApplicationDockItem"

        // Folders and the Trash get a contents preview instead of windows.
        //
        // The Trash is special-cased because its dock item reports **no URL
        // at all** (verified by probing a live Dock) — the general
        // "non-app item whose URL is a directory" test can never match it.
        // Everything else is identified by asking the filesystem rather than
        // trusting subrole names, since only some of them are real.
        var folderURL: URL?
        if subrole == "AXTrashDockItem" {
            folderURL = FileManager.default
                .urls(for: .trashDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".Trash")
        } else if !isAppItem, let url = attr(kAXURLAttribute) as? URL,
                  url.pathExtension != "app",
                  (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
            folderURL = url
        }

        let iconFrame = frame(of: item) ?? .zero

        // Resolve to a running app via the bundle behind the icon. Only real,
        // foreground-capable apps count: without the activationPolicy check the
        // name fallback can match a background helper that shares the app's
        // name, making a not-running app look hoverable.
        var running: NSRunningApplication?
        if isAppItem {
            if let url = attr(kAXURLAttribute) as? URL,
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
        }

        return HoveredItem(title: title, iconFrame: iconFrame,
                           dockFrame: dockFrame, runningApp: running,
                           folderURL: folderURL)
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
