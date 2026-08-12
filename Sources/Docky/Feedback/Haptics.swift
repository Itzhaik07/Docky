import Foundation
import IOKit
import AppKit

/// Fires taps on the built-in Force Touch trackpad.
///
/// ## Why this doesn't use the public API
///
/// `NSHapticFeedbackManager` looks like the right answer and isn't. Its three
/// "patterns" (`.generic`, `.alignment`, `.levelChange`) all emit a byte-identical
/// call — there is exactly one waveform behind them, so selectable click strengths
/// are impossible through it. Worse, in a windowless menu bar app two of its three
/// `performanceTime` values are silent no-ops, because they wait on a Cocoa draw
/// pass that never comes. It stays here only as a last-ditch fallback.
///
/// So actuation goes through four private `MultitouchSupport` symbols, resolved at
/// runtime with `dlsym`. Runtime resolution rather than linking is deliberate: if
/// Apple ever removes the framework, this degrades to audio-only instead of
/// refusing to launch.
///
/// ## Threading
///
/// `MTActuatorActuate` **blocks for ~3.4 ms** — an IOKit round trip to the
/// trackpad. Called from the event tap it would stall scrolling system-wide;
/// called from the audio render thread it would glitch the click. So it lives on
/// its own thread, and `tap()` just bumps a counter and signals a semaphore
/// (~8 µs, measured). A backlog coalesces to a single tap, so haptics can never
/// drift behind the audio.
///
/// Measured ceiling on an M1 Max: ~90–95 taps/sec before saturation.
public final class TrackpadHaptics: @unchecked Sendable {

    // MARK: - Detection (public IOKit only)

    public struct Trackpad: Sendable {
        public let multitouchID: UInt64
        public let product: String
    }

    /// Finds a built-in trackpad that supports actuation, and its device ID.
    ///
    /// The device ID **must** be read from the IORegistry, never hardcoded. The
    /// widely-copied gist hardcodes an Intel-era value; Apple Silicon reports
    /// something entirely different, and the hardcoded one silently does nothing.
    public static func firstHapticTrackpad() -> Trackpad? {
        guard let match = IOServiceMatching("AppleMultitouchDevice") else { return nil }
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, match, &iter) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iter) }

        while case let svc = IOIteratorNext(iter), svc != 0 {
            defer { IOObjectRelease(svc) }
            func property(_ key: String) -> Any? {
                IORegistryEntryCreateCFProperty(svc, key as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue()
            }
            guard (property("ActuationSupported") as? NSNumber)?.boolValue == true,
                  let id = (property("Multitouch ID") as? NSNumber)?.uint64Value
            else { continue }
            return Trackpad(multitouchID: id, product: (property("Product") as? String) ?? "Trackpad")
        }
        return nil
    }

    /// Whether System Settings ▸ Trackpad ▸ "Force Click and haptic feedback" is on.
    ///
    /// The private actuator ignores this preference entirely — it will happily buzz
    /// a user who turned haptics off system-wide. Respecting it is on us.
    public static var systemHapticsEnabled: Bool {
        let defaults = UserDefaults(suiteName: "com.apple.AppleMultitouchTrackpad")
        let suppressed = (defaults?.object(forKey: "ForceSuppressed") as? NSNumber)?.boolValue ?? false
        return !suppressed
    }

    // MARK: - Actuation strengths

    /// Actuation IDs that produce a real waveform, ordered soft → firm.
    ///
    /// These are not guesses. The waveform table was extracted from the
    /// `__TEXT,__tpad_act_plist` section of the loaded MultitouchSupport image
    /// and cross-checked against live actuation, which turned up two traps:
    ///
    /// - **IDs 15 and 16 have `BaseWaveform.Amplitude == 0` in all fifteen
    ///   hardware profiles.** `MTActuatorActuate` returns `kIOReturnSuccess`,
    ///   blocks the usual ~3.5 ms, and produces *nothing*. ID 15 is especially
    ///   tempting because AppKit appears to use it — but that is a WindowServer
    ///   *pattern* ID in a different namespace, unrelated to this one.
    /// - **IDs 3 and 4 are amplitude-duplicates** of 1 and 2 on 13 of 15
    ///   profiles, so they're omitted rather than offered as fake choices.
    ///
    /// IDs 0, 7 and 17+ return `kIOReturnNotFound`.
    ///
    /// Amplitudes on `Actuator_11` (this Mac's profile, from
    /// `AppleActuatorDevice → ActuatorRevision`): 1→20, 5→23, 2→35, 6→50.
    /// That ordering is monotonically non-decreasing on 14 of the 15 profiles.
    public enum Strength: Int32, CaseIterable, Sendable {
        case soft = 1
        case light = 5
        case medium = 2
        case strong = 6

        public var label: String {
            switch self {
            case .soft: return "Soft"
            case .light: return "Light"
            case .medium: return "Medium"
            case .strong: return "Strong"
            }
        }

        /// Soft → firm. Everything that maps intensity onto hardware reads this.
        public static let ladder: [Strength] = [.soft, .light, .medium, .strong]

        /// Picks a strength for a click intensity of 0…1.
        public static func forIntensity(_ intensity: Double) -> Strength {
            let t = min(max(intensity, 0), 1)
            return ladder[Int((t * Double(ladder.count - 1)).rounded())]
        }
    }

    // MARK: - Private symbol table

    private typealias ActuatorRef = UnsafeMutableRawPointer
    private typealias FnCreate  = @convention(c) (UInt64) -> ActuatorRef?
    private typealias FnOpen    = @convention(c) (ActuatorRef) -> Int32
    private typealias FnActuate = @convention(c) (ActuatorRef, Int32, UInt32, Float, Float) -> Int32
    private typealias FnClose   = @convention(c) (ActuatorRef) -> Int32

    private static let frameworkPath =
        "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"

    private let createFn: FnCreate
    private let openFn: FnOpen
    private let actuateFn: FnActuate
    private let closeFn: FnClose

    private let deviceID: UInt64
    public let trackpad: Trackpad

    // MARK: - State (guarded by `lock`)

    private let lock = NSLock()
    private let signal = DispatchSemaphore(value: 0)
    private var ref: ActuatorRef?
    private var pending = 0
    private var pendingStrength: Int32 = Strength.medium.rawValue
    private var running = true
    private var consecutiveFailures = 0

    /// `true` once actuation has failed repeatedly and we've given up on the
    /// private path. The caller can use this to fall back or hide the feature.
    public private(set) var isDegraded = false

    // MARK: - Lifecycle

    /// Fails if there's no actuating trackpad or the private framework is gone.
    /// A `nil` result is normal and expected — e.g. a Mac mini, or an external
    /// keyboard-only setup — and callers should degrade to audio-only.
    public init?() {
        guard let trackpad = Self.firstHapticTrackpad() else { return nil }
        guard let handle = dlopen(Self.frameworkPath, RTLD_LAZY),
              let create  = dlsym(handle, "MTActuatorCreateFromDeviceID"),
              let open    = dlsym(handle, "MTActuatorOpen"),
              let actuate = dlsym(handle, "MTActuatorActuate"),
              let close   = dlsym(handle, "MTActuatorClose")
        else { return nil }

        self.trackpad = trackpad
        self.deviceID = trackpad.multitouchID
        self.createFn  = unsafeBitCast(create,  to: FnCreate.self)
        self.openFn    = unsafeBitCast(open,    to: FnOpen.self)
        self.actuateFn = unsafeBitCast(actuate, to: FnActuate.self)
        self.closeFn   = unsafeBitCast(close,   to: FnClose.self)

        guard let opened = makeActuator() else { return nil }
        self.ref = opened

        let thread = Thread { [weak self] in self?.runLoop() }
        thread.name = "com.itzhaik07.docky.haptics"
        thread.qualityOfService = .userInteractive
        thread.stackSize = 128 << 10
        thread.start()
    }

    deinit { shutdown() }

    private func makeActuator() -> ActuatorRef? {
        guard let r = createFn(deviceID) else { return nil }
        guard openFn(r) == kIOReturnSuccess else {
            _ = closeFn(r)
            return nil
        }
        return r
    }

    // MARK: - Public API

    /// Queues a tap. Non-blocking (~8 µs), safe to call from the event tap callback.
    ///
    /// Silently does nothing if the user disabled trackpad haptics system-wide,
    /// or if the actuator has degraded past recovery.
    public func tap(_ strength: Strength = .medium) {
        guard !isDegraded, Self.systemHapticsEnabled else { return }
        lock.lock()
        pending += 1
        pendingStrength = strength.rawValue
        lock.unlock()
        signal.signal()
    }

    public func shutdown() {
        lock.lock()
        guard running else { lock.unlock(); return }
        running = false
        let r = ref
        ref = nil
        lock.unlock()
        signal.signal()
        if let r { _ = closeFn(r) }
    }

    // MARK: - Actuation thread

    private func runLoop() {
        while true {
            signal.wait()

            lock.lock()
            guard running else { lock.unlock(); return }
            let count = pending
            let strength = pendingStrength
            pending = 0
            var actuator = ref
            lock.unlock()

            guard count > 0 else { continue }

            // The actuator ref goes stale after sleep/wake or trackpad
            // re-enumeration, and then fails *silently* — the only signal is the
            // return code. So check it every time and rebuild when it's bad.
            if actuator == nil {
                actuator = rebuild()
                guard actuator != nil else { continue }
            }

            let rc = actuateFn(actuator!, strength, 0, 0, 0)
            if rc == kIOReturnSuccess {
                consecutiveFailures = 0
            } else {
                handleFailure(rc)
            }
        }
    }

    private func handleFailure(_ rc: Int32) {
        consecutiveFailures += 1

        // Tear down and rebuild once; if it keeps failing, stop trying so we
        // don't burn a 3.4 ms IOKit round trip on every scroll event forever.
        if consecutiveFailures <= 3 {
            _ = rebuild()
        } else {
            lock.lock()
            let r = ref
            ref = nil
            lock.unlock()
            if let r { _ = closeFn(r) }
            isDegraded = true
            NSLog("[Docky] haptics degraded after repeated failures (last rc = 0x%08x)", UInt32(bitPattern: rc))
        }
    }

    private func rebuild() -> ActuatorRef? {
        lock.lock()
        let old = ref
        ref = nil
        lock.unlock()
        if let old { _ = closeFn(old) }

        guard let fresh = makeActuator() else { return nil }
        lock.lock()
        ref = fresh
        lock.unlock()
        return fresh
    }
}

// MARK: - Fallback

extension TrackpadHaptics {
    /// Last resort if the private path is unavailable.
    ///
    /// `.now` is mandatory: in a windowless app the other `performanceTime`
    /// values emit literally nothing, with no error and no log entry.
    public static func systemFallbackTap() {
        NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
    }
}
