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
        case engage          // modifier+Tab pressed while idle: all windows
        case engageApp       // modifier+` pressed while idle: current app only
        case next            // Tab / Right while engaged
        case previous        // Shift+Tab / Left while engaged
        case commit          // modifier released (or Return in sticky mode)
        case cancel          // Escape while engaged
        case closeWindow     // W while engaged
        case minimizeWindow  // M while engaged
        case hideApp         // H while engaged
        case filter(String)  // a typed character appended to the filter
        case backspace       // Delete while engaged
        case clearFilter     // filter emptied
    }

    var onCommand: (@Sendable (Command) -> Void)?

    private var thread: Thread?
    private var runLoop: CFRunLoop?
    private var tap: CFMachPort?

    /// Owned by the tap thread exclusively — no lock needed.
    private var engaged = false

    /// Configuration, written from main rarely, read on the tap thread per
    /// key event. Lock-guarded; the read is nanoseconds against a key-rate
    /// event stream.
    private let configLock = NSLock()
    private var _modifier: CGEventFlags = .maskAlternate
    private var _appCycleEnabled = true
    private var _sticky = false
    private var _typeToFilter = true

    /// "option" or "control".
    func setModifier(_ name: String) {
        configLock.lock()
        _modifier = (name == "control") ? .maskControl : .maskAlternate
        configLock.unlock()
    }

    func setAppCycleEnabled(_ enabled: Bool) {
        configLock.lock()
        _appCycleEnabled = enabled
        configLock.unlock()
    }

    /// Sticky: releasing the modifier leaves the switcher up instead of
    /// committing, so it becomes a palette you can mouse around in.
    func setSticky(_ sticky: Bool) {
        configLock.lock()
        _sticky = sticky
        configLock.unlock()
    }

    func setTypeToFilter(_ enabled: Bool) {
        configLock.lock()
        _typeToFilter = enabled
        configLock.unlock()
    }

    private var config: (modifier: CGEventFlags, appCycle: Bool, sticky: Bool, typing: Bool) {
        configLock.lock()
        defer { configLock.unlock() }
        return (_modifier, _appCycleEnabled, _sticky, _typeToFilter)
    }

    /// True once the user has typed a filter — while filtering, plain letters
    /// keep going to the filter even after the modifier is released.
    private var filtering = false

    /// Length of the filter as the tap understands it, so emptying it by
    /// backspace can drop out of filtering mode. Without this the tap stayed
    /// latched after the filter was cleared, silently killing W/M/H and
    /// commit-on-release for the rest of the session.
    private var filterLength = 0

    private static let tabKey: Int64 = 48
    private static let backtickKey: Int64 = 50
    private static let escapeKey: Int64 = 53
    private static let returnKey: Int64 = 36
    private static let deleteKey: Int64 = 51
    private static let leftKey: Int64 = 123
    private static let rightKey: Int64 = 124
    private static let wKey: Int64 = 13
    private static let mKey: Int64 = 46
    private static let hKey: Int64 = 4

    func start() {
        // `thread` is cleared when the run loop exits, so a stopped or failed
        // tap can be started again — previously a single failure left the
        // switcher permanently dead with no way back.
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
            self?.filtering = false
            self?.filterLength = 0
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
        let (modifier, appCycle, sticky, typing) = config

        if type == .keyDown {
            let key = event.getIntegerValueField(.keyboardEventKeycode)

            if !engaged {
                // modifier+Tab / modifier+` (no Command — that's Apple's).
                if flags.contains(modifier), !flags.contains(.maskCommand) {
                    if key == Self.tabKey {
                        engaged = true
                        filtering = false
                        filterLength = 0
                        send(.engage)
                        return nil   // swallow
                    }
                    if key == Self.backtickKey, appCycle {
                        engaged = true
                        filtering = false
                        filterLength = 0
                        send(.engageApp)
                        return nil
                    }
                }
                return Unmanaged.passUnretained(event)
            }

            // Self-heal: if we believe we're engaged but the modifier isn't
            // held, we missed the release (sleep mid-gesture, tap disabled at
            // the wrong moment). Sticky mode and active filtering legitimately
            // outlive the modifier, so they're exempt.
            if !flags.contains(modifier), !sticky, !filtering,
               key != Self.escapeKey, key != Self.returnKey {
                engaged = false
                send(.cancel)
                return Unmanaged.passUnretained(event)
            }

            // Navigation and actions are ours.
            switch key {
            case Self.tabKey, Self.backtickKey:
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
                filtering = false
                filterLength = 0
                send(.cancel)
                return nil
            case Self.returnKey:
                engaged = false
                filtering = false
                filterLength = 0
                send(.commit)
                return nil
            case Self.deleteKey where typing:
                if filterLength > 0 { filterLength -= 1 }
                if filterLength == 0 { filtering = false }
                send(.backspace)
                return nil
            default:
                break
            }

            // W/M/H act on the selected window ONLY while the modifier is
            // still held. Without that condition a sticky session turns a
            // bare `w` typed into your editor into "close that window" —
            // destructive keystrokes from writing prose.
            if !filtering, flags.contains(modifier), !flags.contains(.maskCommand) {
                switch key {
                case Self.wKey: send(.closeWindow); return nil
                case Self.mKey: send(.minimizeWindow); return nil
                case Self.hKey: send(.hideApp); return nil
                default: break
                }
            }

            // Type-to-filter: printable characters narrow the list.
            if typing, !flags.contains(.maskCommand) {
                var length = 0
                var chars = [UniChar](repeating: 0, count: 4)
                // Strip modifiers before decoding: with Option held the OS
                // composes accented glyphs (Option+a → "å"), so the filter
                // never saw the letter the user actually pressed.
                let plain = event.copy() ?? event
                plain.flags = []
                plain.keyboardGetUnicodeString(maxStringLength: 4, actualStringLength: &length,
                                               unicodeString: &chars)
                if length > 0 {
                    let text = String(utf16CodeUnits: chars, count: length)
                    if let scalar = text.unicodeScalars.first,
                       !CharacterSet.controlCharacters.contains(scalar) {
                        filtering = true
                        filterLength += 1
                        send(.filter(text))
                        return nil
                    }
                }
            }

            return Unmanaged.passUnretained(event)
        }

        if type == .flagsChanged, engaged, !flags.contains(modifier) {
            if sticky || filtering {
                // Stay up; the user drives with keys or the mouse now.
                return Unmanaged.passUnretained(event)
            }
            // Modifier released → commit.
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
