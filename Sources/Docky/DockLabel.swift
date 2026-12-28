import AppKit

/// Room for the name label the Dock itself shows beside a hovered icon.
///
/// The Dock doesn't publish the label's frame, so its size is worked out from
/// the text. Erring slightly wide is fine: a few points of extra gap look
/// better than a clipped name.
@MainActor
enum DockLabel {
    /// Distance from the Dock's edge to where a panel can start.
    static func clearance(for title: String, besideSideDock: Bool) -> CGFloat {
        guard !title.isEmpty else { return 12 }
        // Above a bottom Dock the label is one line, whatever the name.
        guard besideSideDock else { return 46 }
        let text = (title as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13)])
        return min(ceil(text.width) + 44, 280)
    }

    /// True while the pointer is on the icon, on the panel, or crossing the
    /// gap between them, where the label is.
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
