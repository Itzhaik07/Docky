import AppKit

/// The space between the Dock and a panel.
@MainActor
enum DockGap {
    /// Snug on purpose. The Dock shows its own name label about 8 pt from its
    /// edge and offers no way to turn that off, so the panel starts before the
    /// label and covers it whole. The panel's header carries the name instead.
    static let size: CGFloat = 4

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
