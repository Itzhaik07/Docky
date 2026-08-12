import AppKit

/// Physical feedback for switcher steps.
///
/// Docky's sibling app, Scrolly, exists because trackpad detents feel good.
/// The same engines drive this: each step through the switcher fires a real
/// haptic tap under your fingers, so cycling windows feels like turning a
/// dial with detents rather than pressing a key repeatedly.
///
/// Both channels are optional and independent. Haptics need a Force Touch
/// trackpad and the system-wide haptics preference; sound needs nothing.
@MainActor
final class Feedback {
    static let shared = Feedback()

    private let haptics = TrackpadHaptics()
    private let player = ClickPlayer()
    private var loaded = false

    var hapticsEnabled = true
    var soundEnabled = false {
        didSet {
            guard soundEnabled != oldValue else { return }
            // Don't keep an audio engine running for a disabled feature.
            if soundEnabled { loadIfNeeded() } else { player.stop(); loaded = false }
        }
    }
    var volume: Double = 0.45 {
        didSet { player.volume = volume }
    }

    /// Whether this Mac can do haptics at all.
    var hapticsAvailable: Bool { haptics != nil }

    private init() {
        player.volume = volume
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        if let url = Bundle.main.url(forResource: "step", withExtension: "wav") {
            try? player.load(url)
            try? player.start()
        }
    }

    /// Pointer gliding across Dock icons or preview cards. The one context
    /// where haptics are guaranteed to be felt — the finger is on the pad,
    /// because it's what's moving the pointer. Soft, so sliding along the
    /// whole Dock feels like detents rather than a drumroll.
    func glide() {
        if hapticsEnabled, TrackpadHaptics.systemHapticsEnabled {
            haptics?.tap(.soft)
        }
    }

    /// One step through the switcher, or one card hovered.
    ///
    /// Strengths run one notch firmer than feels obvious in testing, because
    /// haptics are physical: the actuator moves the trackpad surface, so
    /// they're felt through a fingertip resting on the pad — often lightly.
    /// The lightest strength (amplitude 23/50) vanished under a light touch.
    func step() {
        if hapticsEnabled, TrackpadHaptics.systemHapticsEnabled {
            haptics?.tap(.medium)
        }
        if soundEnabled {
            loadIfNeeded()
            player.play(intensity: 0.85)
        }
    }

    /// Landing on a window — firmer than a step.
    func commit() {
        if hapticsEnabled, TrackpadHaptics.systemHapticsEnabled {
            haptics?.tap(.strong)
        }
        if soundEnabled {
            loadIfNeeded()
            player.play(intensity: 1.0)
        }
    }
}
