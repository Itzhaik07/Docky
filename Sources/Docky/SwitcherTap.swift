import AppKit
import CoreGraphics

/// The Option+Tab interception tap.
///
/// Unlike a passive observer this must be an **active** tap (`.defaultTap`):
/// when the switcher is engaged, Tab and friends have to be swallowed so they
/// never reach the frontmost app. That puts us on the keyboard latency path,
/// so the callback does nothing but classify the event against a thread-local
/// state flag and forward a command to the main actor. No AX, no UI, no
/// preference reads — the WindowServer's tap timeout is unforgiving, and an
/// overrun means macOS disables the tap mid-gesture.
///
/// Default binding: **Option+Tab**. Cmd+Tab stays Apple's.
final class SwitcherTap: @unchecked Sendable {

    enum Command: Sendable {
        case engage          // Option+Tab pressed while idle
        case next            // Tab / Right while engaged
        case previous        // Shift+Tab / Left while engaged
        case commit          // Option released while engaged
        case cancel          // Escape while engaged
    }

    var onCommand: (@Sendable (Command) -> Void)?

    private var thread: Thread?
    private var runLoop: CFRunLoop?
    private var tap: CFMachPort?

    /// Owned by the tap thread exclusively — no lock needed.
    private var engaged = false

    private static let tabKey: Int64 = 48
    private static let escapeKey: Int64 = 53
    private static let leftKey: Int64 = 123
    private static let rightKey: Int64 = 124

    func start() {
        guard thread == nil else { return }
        let thread = Thread { [weak self] in self?.run() }
        thread.name = "com.itzhaik07.docky.switchertap"
        thread.qualityOfService = .userInteractive
        thread.stackSize = 512 << 10
        self.thread = thread
        thread.start()
    }

    func stop() {
        if let runLoop { CFRunLoopStop(runLoop) }
    }

    /// Called from main when the switcher closes for a reason the tap can't
    /// see (e.g. no windows to show). Hops to the tap thread's run loop so
    /// `engaged` stays single-threaded.
    func disengage() {
        guard let runLoop else { return }
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) { [weak self] in
            self?.engaged = false
        }
        CFRunLoopWakeUp(runLoop)
    }

    private func run() {
        let mask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.flagsChanged.rawValue)

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, refcon in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let tap = Unmanaged<SwitcherTap>.fromOpaque(refcon).takeUnretainedValue()
                return tap.handle(type: type, event: event)
            },
            userInfo: refcon)
        else {
            NSLog("[Docky] switcher tap creation failed (Accessibility?)")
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

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }

        let flags = event.flags

        if type == .keyDown {
            let key = event.getIntegerValueField(.keyboardEventKeycode)

            if !engaged {
                // Option+Tab (no Command — that's Apple's switcher).
                if key == Self.tabKey,
                   flags.contains(.maskAlternate),
                   !flags.contains(.maskCommand) {
                    engaged = true
                    send(.engage)
                    return nil   // swallow
                }
                return Unmanaged.passUnretained(event)
            }

            // Self-heal: if we believe we're engaged but Option isn't held,
            // we missed the release (sleep mid-gesture, tap disabled at the
            // wrong moment). Without this, plain Tab/arrows/Escape would be
            // swallowed globally until the next Option+Tab.
            if !flags.contains(.maskAlternate), key != Self.escapeKey {
                engaged = false
                send(.cancel)
                return Unmanaged.passUnretained(event)
            }

            // Engaged: navigation keys are ours, everything else passes.
            switch key {
            case Self.tabKey:
                send(flags.contains(.maskShift) ? .previous : .next)
                return nil
            case Self.rightKey:
                send(.next)
                return nil
            case Self.leftKey:
                send(.previous)
                return nil
            case Self.escapeKey:
                engaged = false
                send(.cancel)
                return nil
            default:
                return Unmanaged.passUnretained(event)
            }
        }

        if type == .flagsChanged, engaged, !flags.contains(.maskAlternate) {
            // Option released → commit.
            engaged = false
            send(.commit)
            // Modifier releases aren't swallowed; apps should see reality.
            return Unmanaged.passUnretained(event)
        }

        return Unmanaged.passUnretained(event)
    }

    private func send(_ command: Command) {
        guard let onCommand else { return }
        DispatchQueue.main.async { onCommand(command) }
    }
}
