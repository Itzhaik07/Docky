import AppKit
import ApplicationServices

/// Draws a small window-count badge on each Dock icon.
///
/// One transparent, click-through overlay window spanning the Dock — not one
/// per icon, which would mean dozens of windows and a redraw storm whenever
/// the Dock moves. The overlay is repositioned and repainted only when
/// something actually changes: window counts, the Dock's geometry, or the
/// screen configuration.
///
/// Deliberately opt-in. It is the one feature here that paints on top of
/// another app's UI, and it costs a periodic Dock geometry read.
@MainActor
final class DockBadges {

    private var overlay: NSWindow?
    private var hosting: NSHostingViewWrapper?
    private var refreshTimer: Timer?
    private var dockPID: pid_t = 0

    struct Badge {
        let frame: CGRect      // icon frame, AppKit coords
        let count: Int
    }

    private var badges: [Badge] = []

    func start() {
        guard refreshTimer == nil else { return }
        rebuild()
        // The Dock's geometry has no change notification (magnification,
        // auto-hide, adding items). A slow poll is the honest option; it only
        // reads geometry when the counts or the Dock rect actually differ.
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.rebuild() }
        }
    }

    func stop() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        overlay?.orderOut(nil)
        overlay = nil
        hosting = nil
        badges = []
    }

    // MARK: - Building

    private func rebuild() {
        guard let dock = NSRunningApplication
            .runningApplications(withBundleIdentifier: "com.apple.dock").first
        else { return }
        dockPID = dock.processIdentifier

        let dockElement = AXUIElementCreateApplication(dockPID)
        AXUIElementSetMessagingTimeout(dockElement, 0.25)
        guard let list = firstList(of: dockElement) else { return }
        AXUIElementSetMessagingTimeout(list, 0.25)

        var childrenRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            list, kAXChildrenAttribute as CFString, &childrenRef) == .success,
            let items = childrenRef as? [AXUIElement]
        else { return }

        // Map bundle id → window count from what the store already knows.
        var counts: [String: Int] = [:]
        for app in NSWorkspace.shared.runningApplications
        where app.activationPolicy == .regular && !app.isTerminated {
            guard let id = app.bundleIdentifier else { continue }
            counts[id] = WindowCountCache.shared.count(for: app.processIdentifier)
        }

        // Seed counts for apps nothing has enumerated yet. Without this the
        // feature is dead on arrival: WindowCountCache is only written by a
        // refresh, which only happens on hover, switcher use, or a window
        // event — so enabling badges with apps already open showed nothing.
        // Driven from the poll rather than once at start, so it also covers
        // apps launched later whose windows predate their observer.
        let unseeded = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && !$0.isTerminated
                && !WindowCountCache.shared.has($0.processIdentifier)
        }.prefix(4).map(\.processIdentifier)
        if !unseeded.isEmpty {
            Task { for pid in unseeded { await WindowStore.shared.refreshCount(pid: pid) } }
        }

        var found: [Badge] = []
        let primaryTop = NSScreen.screens.first?.frame.maxY ?? 0
        for item in items {
            AXUIElementSetMessagingTimeout(item, 0.25)
            func attr(_ name: String) -> CFTypeRef? {
                var value: CFTypeRef?
                guard AXUIElementCopyAttributeValue(item, name as CFString, &value) == .success
                else { return nil }
                return value
            }
            guard (attr(kAXSubroleAttribute) as? String) == "AXApplicationDockItem",
                  let url = attr(kAXURLAttribute) as? URL,
                  let bundleID = Bundle(url: url)?.bundleIdentifier,
                  let count = counts[bundleID], count > 1
            else { continue }

            guard let posValue = attr(kAXPositionAttribute),
                  let sizeValue = attr(kAXSizeAttribute),
                  CFGetTypeID(posValue) == AXValueGetTypeID(),
                  CFGetTypeID(sizeValue) == AXValueGetTypeID()
            else { continue }
            var position = CGPoint.zero
            var size = CGSize.zero
            guard AXValueGetValue(posValue as! AXValue, .cgPoint, &position),
                  AXValueGetValue(sizeValue as! AXValue, .cgSize, &size)
            else { continue }

            found.append(Badge(
                frame: CGRect(x: position.x, y: primaryTop - position.y - size.height,
                              width: size.width, height: size.height),
                count: count))
        }

        // An auto-hidden Dock reports its items fully off-screen. Painting
        // those coordinates strands badges over the user's content until the
        // next tick, so drop anything not actually on a screen.
        found.removeAll { badge in
            !NSScreen.screens.contains { $0.frame.intersects(badge.frame) }
        }

        guard found.count != badges.count
            || zip(found, badges).contains(where: { $0.frame != $1.frame || $0.count != $1.count })
        else { return }   // nothing changed; don't repaint
        badges = found
        present()
    }

    private func present() {
        guard !badges.isEmpty else {
            overlay?.orderOut(nil)
            return
        }
        // One overlay spanning every badge, inset generously.
        let union = badges.dropFirst().reduce(badges[0].frame) { $0.union($1.frame) }
            .insetBy(dx: -14, dy: -14)

        let window: NSWindow
        if let existing = overlay {
            window = existing
        } else {
            window = NSWindow(contentRect: .zero,
                              styleMask: [.borderless],
                              backing: .buffered, defer: false)
            window.isOpaque = false
            window.backgroundColor = .clear
            window.hasShadow = false
            window.ignoresMouseEvents = true   // never intercept a Dock click
            window.level = .statusBar
            // NOT .canJoinAllSpaces: badges must not float over a
            // full-screen app, where the Dock itself is not shown.
            window.collectionBehavior = [.stationary, .ignoresCycle]
            overlay = window
        }

        let view = BadgeCanvas(frame: NSRect(origin: .zero, size: union.size))
        view.badges = badges.map {
            BadgeCanvas.Item(
                center: CGPoint(x: $0.frame.maxX - union.minX - 9,
                                y: $0.frame.maxY - union.minY - 9),
                count: $0.count)
        }
        window.contentView = view
        window.setFrame(union, display: true)
        window.orderFrontRegardless()
    }

    private func firstList(of element: AXUIElement) -> AXUIElement? {
        var childrenRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
            let children = childrenRef as? [AXUIElement]
        else { return nil }
        for child in children {
            var roleRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(child, kAXRoleAttribute as CFString, &roleRef) == .success,
               (roleRef as? String) == kAXListRole {
                return child
            }
        }
        return nil
    }
}

/// Placeholder so the class can hold a typed reference without importing
/// SwiftUI here; the canvas is plain AppKit drawing.
private typealias NSHostingViewWrapper = NSView

/// Draws the badges. Plain Core Graphics — a SwiftUI hierarchy for a handful
/// of circles would cost more than it saves.
private final class BadgeCanvas: NSView {
    struct Item {
        let center: CGPoint
        let count: Int
    }

    var badges: [Item] = []
    override var isFlipped: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        for badge in badges {
            let radius: CGFloat = 9
            let rect = CGRect(x: badge.center.x - radius, y: badge.center.y - radius,
                              width: radius * 2, height: radius * 2)

            context.setFillColor(NSColor.controlAccentColor.cgColor)
            context.fillEllipse(in: rect)
            context.setStrokeColor(NSColor.white.withAlphaComponent(0.9).cgColor)
            context.setLineWidth(1.5)
            context.strokeEllipse(in: rect.insetBy(dx: 0.75, dy: 0.75))

            let text = "\(min(badge.count, 99))" as NSString
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 10, weight: .bold),
                .foregroundColor: NSColor.white,
            ]
            let size = text.size(withAttributes: attributes)
            text.draw(at: CGPoint(x: badge.center.x - size.width / 2,
                                  y: badge.center.y - size.height / 2),
                      withAttributes: attributes)
        }
    }
}

/// Window counts, kept current by the store's own refreshes so the badge
/// overlay never has to enumerate anything itself.
@MainActor
final class WindowCountCache {
    static let shared = WindowCountCache()
    private var total: [pid_t: Int] = [:]
    private var visible: [pid_t: Int] = [:]

    func set(_ count: Int, visible visibleCount: Int, for pid: pid_t) {
        total[pid] = count
        visible[pid] = visibleCount
    }

    /// Honours the same includeMinimized preference the panels use, so a
    /// badge never disagrees with the panel it annotates.
    func count(for pid: pid_t) -> Int {
        Preferences.shared.includeMinimized ? (total[pid] ?? 0) : (visible[pid] ?? 0)
    }

    /// Non-minimized windows only, regardless of the includeMinimized
    /// preference — callers asking "is anything actually on screen" need the
    /// fact, not the display setting.
    func visibleCount(for pid: pid_t) -> Int { visible[pid] ?? 0 }

    /// Distinguishes a real zero from never-seeded.
    func has(_ pid: pid_t) -> Bool { total[pid] != nil }

    func forget(_ pid: pid_t) {
        total.removeValue(forKey: pid)
        visible.removeValue(forKey: pid)
    }
}
