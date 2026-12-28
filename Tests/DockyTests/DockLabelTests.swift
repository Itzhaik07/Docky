import CoreGraphics
import Testing
@testable import Docky

/// Crossing the Dock's label on the way to a panel must not dismiss it.
struct DockLabelTests {
    let icon = CGRect(x: 10, y: 400, width: 60, height: 60)

    @Test func crossingFromALeftDock() {
        let panel = CGRect(x: 230, y: 330, width: 240, height: 200)
        #expect(DockLabel.near(CGPoint(x: 150, y: 430), icon: icon, panel: panel))
        #expect(!DockLabel.near(CGPoint(x: 150, y: 600), icon: icon, panel: panel))
        #expect(!DockLabel.near(CGPoint(x: 40, y: 330), icon: icon, panel: panel))
    }
    @Test func crossingFromARightDock() {
        let right = CGRect(x: 1650, y: 400, width: 60, height: 60)
        let panel = CGRect(x: 1250, y: 330, width: 240, height: 200)
        #expect(DockLabel.near(CGPoint(x: 1570, y: 430), icon: right, panel: panel))
        #expect(!DockLabel.near(CGPoint(x: 1570, y: 700), icon: right, panel: panel))
    }
    @Test func crossingFromABottomDock() {
        let low = CGRect(x: 800, y: 5, width: 60, height: 60)
        let panel = CGRect(x: 700, y: 120, width: 260, height: 200)
        #expect(DockLabel.near(CGPoint(x: 830, y: 85), icon: low, panel: panel))
        #expect(!DockLabel.near(CGPoint(x: 1000, y: 30), icon: low, panel: panel))
    }
    @Test @MainActor func longerNamesGetMoreRoom() {
        #expect(DockLabel.clearance(for: "Google Chrome", besideSideDock: true)
                > DockLabel.clearance(for: "Mail", besideSideDock: true))
    }
}
