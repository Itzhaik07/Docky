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
        case pick(Int)       // 1-9 while engaged: jump to that window
        case previewFront    // modifier+P while idle: preview the front app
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
    private var _previewHotkey = true
    private var _previewPanelUp = false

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

    func setPreviewHotkeyEnabled(_ enabled: Bool) {
        configLock.lock()
        _previewHotkey = enabled
        configLock.unlock()
    }

    /// Whether a hover preview panel is currently on screen. When it is,
    /// modifier+1-9 picks from THAT panel — the number badges on its cards
    /// would otherwise advertise a shortcut nothing handled.
    func setPreviewPanelUp(_ up: Bool) {
        configLock.lock()
        _previewPanelUp = up
        configLock.unlock()
    }

    func setTypeToFilter(_ enabled: Bool) {
        configLock.lock()
        _typeToFilter = enabled
        configLock.unlock()
    }

    private var config: (modifier: CGEventFlags, appCycle: Bool, sticky: Bool,
                         typing: Bool, previewHotkey: Bool, panelUp: Bool) {
        configLock.lock()
        defer { configLock.unlock() }
        return (_modifier, _appCycleEnabled, _sticky, _typeToFilter,
                _previewHotkey, _previewPanelUp)
    }

    /// True once the user has typed a filter — while filtering, plain letters
    /// keep going to the filter even after the modifier is released.
    private var filtering = false

    /// Length of the filter as the tap understands it, so emptying it by
    /// backspace can drop out of filtering mode. Without this the tap stayed
    /// latched after the filter was cleared, silently killing W/M/H and
    /// commit-on-release for the rest of the session.
    private var filterLength = 0

    /// The character a key produces with no modifiers applied.
    ///
    /// With Option held the OS composes accented glyphs (Option+a → "å"), so
    /// reading the event directly gives the wrong letter for both filtering
    /// and key matching. Copying the event and clearing its flags recovers
    /// what the user actually pressed.
    private static func unmodifiedCharacter(of event: CGEvent) -> String? {
        guard let plain = event.copy() else { return nil }
        plain.flags = []
        var length = 0
        var chars = [UniChar](repeating: 0, count: 4)
        plain.keyboardGetUnicodeString(maxStringLength: 4,
                                       actualStringLength: &length,
                                       unicodeString: &chars)
        guard length > 0 else { return nil }
        return String(utf16CodeUnits: chars, count: length)
    }

    /// The "cycle within this app" key: backtick where a layout has one,
    /// otherwise the key in that physical position — which is what users of
    /// non-US layouts reach for, since the binding is muscle memory about
    /// where the key *is*.
    private static func isAppCycleCharacter(_ character: String?, keyCode: Int64) -> Bool {
        if let character, ["`", "~", "§", "±", "^", "²", "<", ">"].contains(character) {
            return true
        }
        // Fall back to the physical position (US backtick / ISO section key).
        return keyCode == backtickKey || keyCode == isoSectionKey
    }

    private static let tabKey: Int64 = 48
    private static let backtickKey: Int64 = 50
    /// The extra key ISO keyboards have beside Left Shift / above Tab.
    private static let isoSectionKey: Int64 = 10
    private static let escapeKey: Int64 = 53
    private static let returnKey: Int64 = 36
    private static let deleteKey: Int64 = 51
    private static let leftKey: Int64 = 123
    private static let rightKey: Int64 = 124
    /// Which digit a key means, matched by the character it produces rather
    /// than by keycode. On a French AZERTY layout the top row is punctuation
    /// unshifted, and on others the digits sit elsewhere entirely — the same
    /// bug already fixed for the app-cycle binding, which this inherited.
    private static func digit(from character: String?, keyCode: Int64) -> Int? {
        if let character, let value = Int(character), (1...9).contains(value) {
            return value
        }
        // Fall back to the US physical positions, so a layout whose digits
        // need Shift still responds where the numbers are printed.
        return usDigitKeys[keyCode]
    }

    /// US keycodes for the top-row digits 1…9.
    private static let usDigitKeys: [Int64: Int] = [
        18: 1, 19: 2, 20: 3, 21: 4, 23: 5, 22: 6, 26: 7, 28: 8, 25: 9,
    ]

    private static let pKey: Int64 = 35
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
        let (modifier, appCycle, sticky, typing, previewHotkey, panelUp) = config

        if type == .keyDown {
            let key = event.getIntegerValueField(.keyboardEventKeycode)
            let plainChar = Self.unmodifiedCharacter(of: event)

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
                    // Match the app-cycle key by CHARACTER, not keycode.
                    // Keycode 50 is backtick only on US-style layouts; on a
                    // German keyboard it is the caret, on French the
                    // superscript-two. Comparing the produced character makes
                    // the binding mean the same key everywhere.
                    if appCycle, Self.isAppCycleCharacter(plainChar, keyCode: key) {
                        engaged = true
                        filtering = false
                        filterLength = 0
                        send(.engageApp)
                        return nil
                    }
                    // modifier+P: preview the frontmost app's windows with no
                    // hovering. Does NOT set `engaged` — the preview panel is
                    // not a switcher session, so the tap must not start
                    // swallowing navigation keys afterwards.
                    if previewHotkey, key == Self.pKey {
                        send(.previewFront)
                        return nil
                    }
                    // modifier+1-9 while a preview panel is up picks from it,
                    // matching the number badges drawn on its cards.
                    if panelUp, let digit = Self.digit(from: plainChar, keyCode: key) {
                        send(.pick(digit))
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
            case Self.tabKey:
                send(flags.contains(.maskShift) ? .previous : .next)
                return nil
            case _ where Self.isAppCycleCharacter(plainChar, keyCode: key):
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

            // W/M/H and 1-9 act on the selection ONLY while the modifier is
            // still held. Without that condition a sticky session turns a
            // bare `w` typed into your editor into "close that window" —
            // destructive keystrokes from writing prose. These must also come
            // BEFORE type-to-filter, or the digits become filter text.
            if !filtering, flags.contains(modifier), !flags.contains(.maskCommand) {
                switch key {
                case Self.wKey: send(.closeWindow); return nil
                case Self.mKey: send(.minimizeWindow); return nil
                case Self.hKey: send(.hideApp); return nil
                default: break
                }
                if let digit = Self.digit(from: plainChar, keyCode: key) {
                    send(.pick(digit))
                    return nil
                }
            }

            // Type-to-filter: printable characters narrow the list.
            if typing, !flags.contains(.maskCommand), let text = plainChar,
               let scalar = text.unicodeScalars.first,
               !CharacterSet.controlCharacters.contains(scalar) {
                filtering = true
                filterLength += 1
                send(.filter(text))
                return nil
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
