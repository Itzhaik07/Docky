import CoreGraphics
import Testing
@testable import Docky

/// Crossing from an icon to its panel must not dismiss it.
struct DockGapTests {
    let icon = CGRect(x: 10, y: 400, width: 60, height: 60)

    @Test func crossingFromALeftDock() {
        let panel = CGRect(x: 230, y: 330, width: 240, height: 200)
        #expect(DockGap.near(CGPoint(x: 150, y: 430), icon: icon, panel: panel))
        #expect(!DockGap.near(CGPoint(x: 150, y: 600), icon: icon, panel: panel))
        #expect(!DockGap.near(CGPoint(x: 40, y: 330), icon: icon, panel: panel))
    }
    @Test func crossingFromARightDock() {
        let right = CGRect(x: 1650, y: 400, width: 60, height: 60)
        let panel = CGRect(x: 1250, y: 330, width: 240, height: 200)
        #expect(DockGap.near(CGPoint(x: 1570, y: 430), icon: right, panel: panel))
        #expect(!DockGap.near(CGPoint(x: 1570, y: 700), icon: right, panel: panel))
    }
    @Test func crossingFromABottomDock() {
        let low = CGRect(x: 800, y: 5, width: 60, height: 60)
        let panel = CGRect(x: 700, y: 120, width: 260, height: 200)
        #expect(DockGap.near(CGPoint(x: 830, y: 85), icon: low, panel: panel))
        #expect(!DockGap.near(CGPoint(x: 1000, y: 30), icon: low, panel: panel))
    }

    // Numbers from a real 1728x1117 screen with the Dock on the left. The
    // Dock's own label starts at about x = 95.
    let screen = CGRect(x: 0, y: 0, width: 1728, height: 1117)
    let size = CGSize(width: 244, height: 201)

    private func leftOrigin(dockX: CGFloat, visibleX: CGFloat) -> CGPoint {
        DockGap.origin(size: size, icon: CGRect(x: dockX - 5, y: 480, width: 85, height: 69),
                       dock: CGRect(x: dockX, y: 70, width: 85, height: 944), side: .left,
                       screen: screen,
                       visible: CGRect(x: visibleX, y: 0, width: 1728 - visibleX, height: 1083))
    }
    @Test func coversTheLabelWithTheDockOut() {
        let x = leftOrigin(dockX: 4, visibleX: 89).x
        #expect(x >= 89 && x <= 93)
    }
    @Test func coversTheLabelWhileTheDockIsStillSliding() {
        let x = leftOrigin(dockX: -60, visibleX: 0).x
        #expect(x == leftOrigin(dockX: 4, visibleX: 89).x)
    }
    @Test func sitsOnABottomDockAndStaysOnScreen() {
        let origin = DockGap.origin(size: size, icon: CGRect(x: 20, y: 0, width: 70, height: 85),
                                    dock: CGRect(x: 10, y: 4, width: 1700, height: 85), side: .bottom,
                                    screen: screen, visible: CGRect(x: 0, y: 89, width: 1728, height: 994))
        #expect(origin == CGPoint(x: 8, y: 91))
    }
}
