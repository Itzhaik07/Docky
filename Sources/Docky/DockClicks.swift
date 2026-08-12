import AppKit
import CoreGraphics

/// Notices clicks on Dock icons, so clicking the active app's icon can hide it.
///
/// **Listen-only, deliberately.** An active tap could swallow the click, but
/// swallowing Dock clicks incorrectly would break the Dock itself — the most
/// load-bearing UI on the machine. This observes instead, and acts only in the
/// one case where the click has no effect of its own to fight with: the app
/// under the pointer is already frontmost.
///
/// Both edges are reported. The first version acted on mouse-DOWN, which is
/// why it barely worked: macOS handles a Dock click on mouse-UP, so hiding at
/// down was promptly undone by the activation that followed. The decision is
/// captured at down (while the pre-click frontmost app is still frontmost)
/// and executed after up.
final class DockClicks: @unchecked Sendable {

    enum Edge: Sendable { case down, up }

    var onClick: (@Sendable (Edge, CGPoint) -> Void)?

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
        let mask: CGEventMask =
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.leftMouseUp.rawValue)
        let refcon = Unmanaged.passUnretained(self).toOpaque()

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,          // never modify or delay a Dock click
            eventsOfInterest: mask,
            callback: { _, type, event, refcon in
                guard let refcon else { return nil }
                let watcher = Unmanaged<DockClicks>.fromOpaque(refcon).takeUnretainedValue()
                watcher.report(type == .leftMouseDown ? .down : .up, event.location)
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

    private func report(_ edge: Edge, _ location: CGPoint) {
        guard let onClick else { return }
        DispatchQueue.main.async { onClick(edge, location) }
    }
}
