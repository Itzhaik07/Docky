import AppKit

/// The space between the Dock and a panel.
@MainActor
enum DockGap {
    /// Snug on purpose. The Dock shows its own name label about 8 pt from its
    /// edge and offers no way to turn that off, so the panel starts before the
    /// label and covers it whole. The panel's header carries the name instead.
    nonisolated static let size: CGFloat = 2

    enum Side { case left, right, bottom }

    /// The screen an icon belongs to. Usually the pointer reaches an
    /// auto-hiding Dock before it has slid out, and then every icon is still
    /// just OFF the screen, so this asks for the nearest, not the containing.
    static func screen(for icon: CGRect) -> NSScreen {
        let screens = NSScreen.screens
        return nearest(to: icon, among: screens.map(\.frame)).map { screens[$0] }
            ?? NSScreen.main ?? screens[0]
    }

    nonisolated static func nearest(to icon: CGRect, among screens: [CGRect]) -> Int? {
        func distance(_ s: CGRect) -> CGFloat {
            let dx = max(s.minX - icon.midX, 0, icon.midX - s.maxX)
            let dy = max(s.minY - icon.midY, 0, icon.midY - s.maxY)
            return hypot(dx, dy)
        }
        return screens.indices.min { distance(screens[$0]) < distance(screens[$1]) }
    }

    /// Which screen edge the Dock hugs: the icon's nearest one.
    nonisolated static func side(of icon: CGRect, on screen: CGRect) -> Side {
        let left = icon.minX - screen.minX, right = screen.maxX - icon.maxX
        let bottom = icon.minY - screen.minY
        if left <= right && left <= bottom { return .left }
        if right <= left && right <= bottom { return .right }
        return .bottom
    }

    /// Where a panel goes: against the Dock, centred on the icon, and at
    /// least 8 pt inside every OTHER edge of the usable screen.
    ///
    /// The Dock's own edge must not get that margin. While the Dock is out,
    /// `visible` already ends at it, so the margin pushed the panel off the
    /// Dock and left a sliver of its label showing.
    nonisolated static func origin(size: CGSize, icon: CGRect, dock: CGRect, side: Side,
                                   screen: CGRect, visible: CGRect) -> CGPoint {
        let margin: CGFloat = 8
        let inset: CGFloat = 4   // the Dock floats this far off the edge
        // An auto-hiding Dock may still be sliding, so work from its width
        // against the screen edge, not only from where it is right now.
        let strip = dock.isEmpty ? icon : dock
        var origin = CGPoint(x: icon.midX - size.width / 2, y: icon.midY - size.height / 2)
        origin.x = max(visible.minX + margin, min(origin.x, visible.maxX - size.width - margin))
        origin.y = max(visible.minY + margin, min(origin.y, visible.maxY - size.height - margin))
        switch side {
        case .left:
            origin.x = max(strip.maxX, screen.minX + inset + strip.width) + self.size
        case .right:
            origin.x = min(strip.minX, screen.maxX - inset - strip.width) - self.size - size.width
        case .bottom:
            origin.y = max(strip.maxY, screen.minY + inset + strip.height) + self.size
        }
        return origin
    }

    /// True while the pointer is on the icon, on the panel, or crossing
    /// between them.
    static func pointerIsNear(icon: CGRect, panel: CGRect) -> Bool {
        near(NSEvent.mouseLocation, icon: icon, panel: panel)
    }

    nonisolated static func near(_ point: CGPoint, icon: CGRect, panel: CGRect) -> Bool {
        if panel.insetBy(dx: -24, dy: -24).contains(point) { return true }
        if icon.insetBy(dx: -16, dy: -16).contains(point) { return true }
        var path = icon.union(panel)
        let slack: CGFloat = 50   // people don't move in straight lines
        if panel.minX >= icon.maxX || panel.maxX <= icon.minX {
            path.origin.y = icon.minY - slack
            path.size.height = icon.height + slack * 2
            // Only the gap itself, not the neighbouring icons.
            path = path.intersection(CGRect(
                x: min(icon.maxX, panel.maxX), y: path.minY,
                width: max(panel.minX - icon.maxX, icon.minX - panel.maxX), height: path.height))
        } else {
            path = CGRect(x: icon.minX - slack, y: icon.maxY,
                          width: icon.width + slack * 2, height: max(0, panel.minY - icon.maxY))
        }
        return path.contains(point)
    }
}
