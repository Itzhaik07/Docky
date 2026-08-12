import Foundation
import AVFoundation
import CoreAudio

/// Plays short click samples with the lowest latency AVFoundation allows.
///
/// ## Why a pool of players
///
/// The obvious design — one `AVAudioPlayerNode`, schedule a click on each
/// detent — does not work, and the failure is not subtle. A single player node
/// *concatenates* buffers rather than overlapping them: two 10 ms clicks
/// scheduled together play sequentially, never summed, even when scheduled at
/// explicit sample times. Fast scrolling therefore turns into a drum roll that
/// drifts further and further behind your finger. Scheduling with `.interrupts`
/// instead chops each click mid-decay. Neither is acceptable, so each
/// simultaneous click needs its own node, and we round-robin through a pool.
///
/// ## Why pitch variants are pre-rendered
///
/// Identical repeated samples read as a machine gun rather than a mechanism,
/// so each click is detuned slightly. `AVAudioPlayerNode.rate` looks like the
/// way to do that and is a trap: the property exists via `AVAudio3DMixing`
/// inheritance, type-checks fine, and is silently ignored unless connected to
/// an environment node. `AVAudioUnitVarispeed` works but adds ~1 ms of latency
/// per node and re-pitches clicks already sounding through it. So variants are
/// resampled once at load and simply chosen at random.
public final class ClickPlayer: @unchecked Sendable {

    /// How many clicks can overlap. Beyond this the oldest is reused.
    private static let voiceCount = 12

    /// Detune spread, as playback-rate multipliers.
    private static let pitchVariants: [Double] = [0.941, 0.970, 1.0, 1.031, 1.063]

    private let engine = AVAudioEngine()
    private var players: [AVAudioPlayerNode] = []
    private var nextVoice = 0
    private let lock = NSLock()

    /// The click as authored, in the file's own format. Kept because a sample
    /// rate change invalidates every derived buffer and we must rebuild from
    /// source rather than resample a resampling.
    private var sourceBuffer: AVAudioPCMBuffer?
    private var sourceURL: URL?

    /// Pitch variants in the current output format.
    private var variants: [AVAudioPCMBuffer] = []

    /// Master gain, 0…1.
    public var volume: Double = 0.7

    /// True when the current output device is Bluetooth, which adds 100–200 ms
    /// of latency no API can remove. The UI should warn rather than pretend.
    public private(set) var outputIsBluetooth = false

    private var deviceListener: AudioObjectPropertyListenerBlock?

    // MARK: - Lifecycle

    public init() {
        for _ in 0..<Self.voiceCount {
            let player = AVAudioPlayerNode()
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: nil)
            players.append(player)
        }

        // Defaults to false today, but the header warns that auto-shutdown can
        // delay a source node's start while the engine resumes. This app idles
        // for minutes between scrolls and must be instant on the next one.
        engine.isAutoShutdownEnabled = false

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(configurationChanged),
            name: .AVAudioEngineConfigurationChange,
            object: engine)

        watchDefaultOutputDevice()
        refreshBluetoothFlag()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        unwatchDefaultOutputDevice()
        engine.stop()
    }

    // MARK: - Loading

    /// Loads a click sample and prepares its pitch variants.
    public func load(_ url: URL) throws {
        let file = try AVAudioFile(forReading: url)
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: file.processingFormat,
            frameCapacity: AVAudioFrameCount(file.length))
        else { throw ClickPlayerError.bufferAllocationFailed }
        try file.read(into: buffer)

        lock.lock()
        sourceURL = url
        sourceBuffer = buffer
        lock.unlock()

        try rebuildVariants()
    }

    /// Re-derives the playable buffers for the current output format.
    private func rebuildVariants() throws {
        guard let source = sourceBuffer else { return }
        let outputFormat = engine.mainMixerNode.outputFormat(forBus: 0)

        // Match the output's sample rate and channel count first, then detune.
        let converted = try convert(source, to: outputFormat)
        var built: [AVAudioPCMBuffer] = []
        for rate in Self.pitchVariants {
            if abs(rate - 1.0) < 0.0001 {
                built.append(converted)
            } else if let shifted = resample(converted, rate: rate) {
                built.append(shifted)
            }
        }

        lock.lock()
        variants = built
        lock.unlock()
    }

    private func convert(_ buffer: AVAudioPCMBuffer, to format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        if buffer.format == format { return buffer }
        guard let converter = AVAudioConverter(from: buffer.format, to: format) else {
            throw ClickPlayerError.conversionFailed
        }
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
            throw ClickPlayerError.bufferAllocationFailed
        }

        var supplied = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if supplied {
                status.pointee = .noDataNow
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return buffer
        }
        if let error { throw error }
        return out
    }

    /// Resamples by linear interpolation, which shifts pitch and duration
    /// together — exactly the "same click, slightly different" effect wanted.
    private func resample(_ buffer: AVAudioPCMBuffer, rate: Double) -> AVAudioPCMBuffer? {
        guard let input = buffer.floatChannelData else { return nil }
        let channels = Int(buffer.format.channelCount)
        let inFrames = Int(buffer.frameLength)
        let outFrames = Int(Double(inFrames) / rate)
        guard outFrames > 1,
              let out = AVAudioPCMBuffer(pcmFormat: buffer.format,
                                         frameCapacity: AVAudioFrameCount(outFrames)),
              let output = out.floatChannelData
        else { return nil }

        for channel in 0..<channels {
            let src = input[channel]
            let dst = output[channel]
            for i in 0..<outFrames {
                let position = Double(i) * rate
                let index = Int(position)
                let fraction = Float(position - Double(index))
                let a = src[min(index, inFrames - 1)]
                let b = src[min(index + 1, inFrames - 1)]
                dst[i] = a + (b - a) * fraction
            }
        }
        out.frameLength = AVAudioFrameCount(outFrames)
        return out
    }

    // MARK: - Running

    public func start() throws {
        guard !engine.isRunning else { return }
        engine.prepare()
        try engine.start()
        // Player nodes are started once and left running forever; starting a
        // node per click would add its own setup cost on the hot path.
        for player in players where !player.isPlaying {
            player.play()
        }
    }

    public func stop() {
        for player in players { player.stop() }
        engine.stop()
    }

    /// Fires one click. Safe to call from the event tap thread.
    ///
    /// `scheduleBuffer` is not real-time safe — it allocates and takes a lock —
    /// but at a measured p50 of ~5 µs it is three orders of magnitude under the
    /// event tap's budget. It must never be called from an audio render thread.
    public func play(intensity: Double = 1.0) {
        lock.lock()
        guard !variants.isEmpty else { lock.unlock(); return }
        let buffer = variants[Int.random(in: 0..<variants.count)]
        let player = players[nextVoice]
        nextVoice = (nextVoice + 1) % players.count
        let gain = Float(max(0, min(1, intensity)) * max(0, min(1, volume)))
        lock.unlock()

        guard engine.isRunning else { return }
        player.volume = gain
        player.scheduleBuffer(buffer, at: nil, options: .interrupts, completionHandler: nil)
    }

    // MARK: - Device changes

    @objc private func configurationChanged(_ note: Notification) {
        // The header is explicit that this fires on an internal queue and that
        // tearing the engine down synchronously here can deadlock.
        DispatchQueue.main.async { [weak self] in
            self?.recover()
        }
    }

    /// The default output device changing does **not** produce a configuration
    /// change notification — the engine keeps rendering into the old device
    /// with `isRunning` still true. Verified directly. So watch CoreAudio.
    private func watchDefaultOutputDevice() {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)

        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            DispatchQueue.main.async { self?.recover() }
        }
        deviceListener = block
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, DispatchQueue.main, block)
    }

    private func unwatchDefaultOutputDevice() {
        guard let block = deviceListener else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, DispatchQueue.main, block)
        deviceListener = nil
    }

    /// Rebuilds the engine against whatever the output device is now.
    private func recover() {
        let wasRunning = engine.isRunning
        engine.stop()
        refreshBluetoothFlag()
        do {
            try rebuildVariants()
            if wasRunning { try start() }
        } catch {
            NSLog("[Docky] audio recovery failed: \(error.localizedDescription)")
        }
    }

    private func refreshBluetoothFlag() {
        outputIsBluetooth = Self.defaultOutputIsBluetooth()
    }

    static func defaultOutputIsBluetooth() -> Bool {
        var deviceID = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID) == noErr
        else { return false }

        var transport = UInt32(0)
        var transportSize = UInt32(MemoryLayout<UInt32>.size)
        var transportAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(
            deviceID, &transportAddress, 0, nil, &transportSize, &transport) == noErr
        else { return false }

        return transport == kAudioDeviceTransportTypeBluetooth
            || transport == kAudioDeviceTransportTypeBluetoothLE
    }
}

public enum ClickPlayerError: Error {
    case bufferAllocationFailed
    case conversionFailed
}
