import CoreGraphics
import Testing
@testable import Docky

/// Which WindowServer windows get added to what the app itself reports.
struct WindowMergeTests {
    private func listed(_ id: CGWindowID) -> WindowSnapshot {
        WindowSnapshot(id: id, pid: 1, title: "w", frame: .zero, isMinimized: false)
    }
    private func server(_ id: CGWindowID, title: String = "w", width: CGFloat = 800,
                        elsewhere: Bool = true) -> WindowScanner.ServerWindow {
        .init(id: id, title: title, frame: CGRect(x: 0, y: 0, width: width, height: 600),
              isElsewhere: elsewhere)
    }

    @Test func addsWindowsFromOtherDesktops() {
        #expect(WindowScanner.missing(from: [listed(1)], server: [server(1), server(2)]).map(\.id) == [2])
    }
    @Test func trustsAResponsiveAppAboutTheCurrentDesktop() {
        #expect(WindowScanner.missing(from: [], server: [server(1, elsewhere: false)]).isEmpty)
    }
    @Test func keepsShowingWindowsOfAnAppThatDoesNotAnswer() {
        #expect(WindowScanner.missing(from: nil, server: [server(1, elsewhere: false)]).map(\.id) == [1])
    }
    @Test func skipsHelperWindows() {
        #expect(WindowScanner.missing(from: nil, server: [server(1, title: ""), server(2, width: 40)]).isEmpty)
    }
}
