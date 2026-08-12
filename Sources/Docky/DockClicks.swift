import AppKit
import CoreGraphics

/// Notices clicks on Dock icons, so clicking the active app's icon can hide it.
///
/// **Listen-only, deliberately.** An active tap could swallow the click, but
/// swallowing Dock clicks incorrectly would break the Dock itself — the most
/// load-bearing UI on the machine. Instead this observes, and the decision to
/// hide happens after macOS has already done whatever it was going to do.
/// That is safe because clicking the *already-frontmost* app's icon is the one
/// case where macOS does essentially nothing, so there is no behaviour to
/// fight with.
///
/// The tap sees every left click system-wide, so the callback is a bare
/// coordinate hand-off with no work in it.
final class DockClicks: @unchecked Sendable {

    var onClick: (@Sendable (CGPoint) -> Void)?

    private var thread: Thread?
    private var runLoop: CFRunLoop?
    private var tap: CFMachPort?

    func start() {
        guard thread == nil else { return }
        let thread = Thread { [weak self] in self?.run() }
        thread.name = "com.itzhaik07.docky.dockclicks"
        thread.qualityOfService = .userInitiated
        thread.stackSize = 256 << 10
        self.thread = thread
        thread.start()
    }

    func stop() {
        if let runLoop { CFRunLoopStop(runLoop) }
    }

    private func run() {
        let mask: CGEventMask = 1 << CGEventType.leftMouseDown.rawValue
        let refcon = Unmanaged.passUnretained(self).toOpaque()

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,          // never modify or delay a Dock click
            eventsOfInterest: mask,
            callback: { _, _, event, refcon in
                guard let refcon else { return nil }
                let watcher = Unmanaged<DockClicks>.fromOpaque(refcon).takeUnretainedValue()
                watcher.report(event.location)
                return nil
            },
            userInfo: refcon)
        else {
            NSLog("[Docky] dock click tap creation failed")
            return
        }

        self.tap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        let loop = CFRunLoopGetCurrent()
        runLoop = loop
        CFRunLoopAddSource(loop, source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        CFRunLoopRun()

        CGEvent.tapEnable(tap: tap, enable: false)
        CFRunLoopRemoveSource(loop, source, .commonModes)
        CFMachPortInvalidate(tap)
        self.tap = nil
        runLoop = nil
        thread = nil
    }

    private func report(_ location: CGPoint) {
        guard let onClick else { return }
        DispatchQueue.main.async { onClick(location) }
    }
}
