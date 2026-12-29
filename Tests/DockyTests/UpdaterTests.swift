import Testing
@testable import Docky

struct UpdaterTests {
    @Test(arguments: [("0.3.1", "0.3.0"), ("0.10.0", "0.9.9"), ("1.0", "0.9.9"), ("0.3.0.1", "0.3")])
    func newer(_ pair: (String, String)) {
        #expect(Updater.isNewer(pair.0, than: pair.1))
        #expect(!Updater.isNewer(pair.1, than: pair.0))
    }
    @Test func sameVersionWrittenTwoWays() {
        #expect(!Updater.isNewer("0.3.0", than: "0.3"))
        #expect(!Updater.isNewer("0.3", than: "0.3.0"))
    }
}
