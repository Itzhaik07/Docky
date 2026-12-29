import CoreGraphics
import Testing
@testable import Docky

/// The Dock must keep hearing about a pointer that is on it, and only that.
struct DockHolderTests {
    let screen = CGRect(x: 0, y: 0, width: 1728, height: 1117)

    @Test func leftDockStillSlidingOut() {
        // Reported mid-slide, at x -40; at rest it covers 10...85.
        let zone = DockHolder.zone(dock: CGRect(x: -40, y: 200, width: 75, height: 700),
                                   side: .left, screen: screen)
        #expect(zone.contains(CGPoint(x: 0, y: 500)))
        #expect(zone.contains(CGPoint(x: 84, y: 500)))
        #expect(!zone.contains(CGPoint(x: 95, y: 500)))
    }
    @Test func bottomAndRight() {
        let bottom = DockHolder.zone(dock: CGRect(x: 400, y: 10, width: 900, height: 75),
                                     side: .bottom, screen: screen)
        #expect(bottom.contains(CGPoint(x: 800, y: 0)))
        #expect(!bottom.contains(CGPoint(x: 800, y: 95)))
        let right = DockHolder.zone(dock: CGRect(x: 1643, y: 200, width: 75, height: 700),
                                    side: .right, screen: screen)
        #expect(right.contains(CGPoint(x: 1727, y: 500)))
        #expect(!right.contains(CGPoint(x: 1630, y: 500)))
    }

    /// What the Dock reports when the pointer hits the edge before it slides out.
    @Test func iconOfAHiddenDockStillHasAScreen() {
        let second = CGRect(x: 1728, y: 0, width: 1920, height: 1080)
        #expect(DockGap.nearest(to: CGRect(x: -85, y: 400, width: 75, height: 65),
                                among: [second, screen]) == 1)
        #expect(DockGap.nearest(to: CGRect(x: 2500, y: -85, width: 65, height: 75),
                                among: [screen, second]) == 1)
    }
}
