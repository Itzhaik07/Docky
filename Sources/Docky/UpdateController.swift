import AppKit
import Observation

/// Decides when to look for updates and what to do with one. `Updater` does
/// the actual checking, verifying and installing.
@MainActor
@Observable
final class UpdateController {
    static let shared = UpdateController()

    enum State: Equatable {
        case idle, checking, upToDate, installing
        case available(Updater.Release)
        case failed(String)
    }

    private(set) var state: State = .idle
    var available: Updater.Release? {
        if case .available(let release) = state { return release }
        return nil
    }

    /// Set by the app: true while a panel or window is open, when restarting
    /// would pull something out from under the user.
    @ObservationIgnored var isBusy: () -> Bool = { false }
    @ObservationIgnored private var timer: Timer?
    private static let lastCheckKey = "lastUpdateCheck"

    private init() {}

    func start() {
        guard timer == nil else { return }
        // Hourly, but only once a day reaches the network. A 24-hour timer
        // would never fire on a Mac that sleeps every night.
        let timer = Timer(timeInterval: 3600, repeats: true) { _ in
            MainActor.assumeIsolated { UpdateController.shared.checkIfDue() }
        }
        timer.tolerance = 600
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { self.checkIfDue() }
    }

    private func checkIfDue() {
        guard Preferences.shared.checkForUpdates else { return }
        let last = UserDefaults.standard.object(forKey: Self.lastCheckKey) as? Date ?? .distantPast
        guard Date().timeIntervalSince(last) > 86_400 || available != nil else { return }
        Task {
            if available == nil { await check(quietly: true) }
            if Preferences.shared.installUpdates, available != nil, !isBusy() {
                await install()
            }
        }
    }

    /// `quietly` keeps background failures (offline, nothing published) from
    /// showing up as errors.
    func check(quietly: Bool = false) async {
        guard state != .checking, state != .installing else { return }
        state = .checking
        do {
            let release = try await Updater.check()
            UserDefaults.standard.set(Date(), forKey: Self.lastCheckKey)
            state = release.map(State.available) ?? .upToDate
        } catch {
            state = quietly ? .idle : .failed(error.localizedDescription)
        }
    }

    /// Install the update that was found and restart into it.
    func install() async {
        guard let release = available else { return }
        state = .installing
        do {
            try await Updater.install(release)
            Updater.relaunch()
        } catch {
            NSLog("[Docky] update: \(error.localizedDescription)")
            state = .failed(error.localizedDescription)
        }
    }

    /// The menu's "Check for Updates…": the same steps, with dialogs.
    func checkFromMenu() async {
        if available == nil { await check() }
        switch state {
        case .available(let release):
            let choice = ask("Docky \(release.version) is available",
                             "You have \(Updater.currentVersion). Docky will restart after updating.",
                             ["Update and Restart", "Later", "What's New"])
            if choice == 0 {
                await install()
                if case .failed(let reason) = state { showFailure(reason) }
            } else if choice == 2 {
                NSWorkspace.shared.open(release.page)
            }
        case .upToDate:
            _ = ask("You're up to date", "Docky \(Updater.currentVersion) is the latest version.", ["OK"])
        case .failed(let reason):
            showFailure(reason)
        case .idle, .checking, .installing:
            break
        }
    }

    private func showFailure(_ reason: String) {
        if ask("Couldn't update Docky", reason, ["OK", "Open Download Page"]) == 1,
           let page = Updater.releasesPage {
            NSWorkspace.shared.open(page)
        }
    }

    private func ask(_ title: String, _ text: String, _ buttons: [String]) -> Int {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        buttons.forEach { alert.addButton(withTitle: $0) }
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
    }
}
