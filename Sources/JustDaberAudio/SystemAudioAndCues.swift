import Foundation
import AVFoundation
import CoreAudio
import AudioToolbox
import JustDaberCore

/// Abstraction over macOS output device mute/volume hardware for deterministic unit testing and safe state restoration.
public protocol SystemOutputAudioBackend: Sendable {
    func defaultOutputDeviceID() -> AudioDeviceID?
    func isMuted(device: AudioDeviceID) -> Bool?
    func setMuted(_ muted: Bool, device: AudioDeviceID) -> Bool
    func getVolume(device: AudioDeviceID) -> Float?
    func setVolume(_ volume: Float, device: AudioDeviceID) -> Bool
}

public struct CoreAudioSystemOutputBackend: SystemOutputAudioBackend {
    public init() {}

    public func defaultOutputDeviceID() -> AudioDeviceID? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var devID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let err = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devID)
        guard err == noErr, devID != kAudioObjectUnknown else { return nil }
        return devID
    }

    public func isMuted(device: AudioDeviceID) -> Bool? {
        for element: UInt32 in [kAudioObjectPropertyElementMain, 1] {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: element
            )
            guard AudioObjectHasProperty(device, &addr) else { continue }
            var val: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &val) == noErr {
                return val != 0
            }
        }
        return nil
    }

    public func setMuted(_ muted: Bool, device: AudioDeviceID) -> Bool {
        var succeeded = false
        for element: UInt32 in [kAudioObjectPropertyElementMain, 1, 2] {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: element
            )
            guard AudioObjectHasProperty(device, &addr) else { continue }
            var settable = DarwinBoolean(false)
            guard AudioObjectIsPropertySettable(device, &addr, &settable) == noErr, settable.boolValue else { continue }
            var val: UInt32 = muted ? 1 : 0
            let size = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectSetPropertyData(device, &addr, 0, nil, size, &val) == noErr {
                succeeded = true
                if element == kAudioObjectPropertyElementMain { break }
            }
        }
        return succeeded
    }

    public func getVolume(device: AudioDeviceID) -> Float? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(device, &addr) else { return nil }
        var vol: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &vol) == noErr else { return nil }
        return vol
    }

    public func setVolume(_ volume: Float, device: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(device, &addr) else { return false }
        var settable = DarwinBoolean(false)
        guard AudioObjectIsPropertySettable(device, &addr, &settable) == noErr, settable.boolValue else { return false }
        var vol = Float32(max(0.0, min(1.0, volume)))
        let size = UInt32(MemoryLayout<Float32>.size)
        return AudioObjectSetPropertyData(device, &addr, 0, nil, size, &vol) == noErr
    }
}

/// Safely mutes system output audio ONLY for the duration of active recording and restores the exact prior state
/// immediately when recording ends, cancels (Esc), locks screen, or quits.
/// Never unmutes a Mac that was already muted by the user before dictation began!
public final class SystemAudioMuteController: @unchecked Sendable {
    private enum AppliedMuteAction {
        case hardwareMuteFlag(device: AudioDeviceID)
        case lowered(device: AudioDeviceID, prior: Float, applied: Float)
        case savedScalarVolume(device: AudioDeviceID, previousVolume: Float)
        case softened
    }

    private let lock = NSLock()
    private let backend: SystemOutputAudioBackend
    private let softener: OtherSoundSoftening?
    private let holder: OutputHolding?
    private var activeAction: AppliedMuteAction?

    /// `softener` is for an output that has no volume or mute control at all. Without one, such an output is left as is.
    /// `holder` keeps a wireless output listening until its volume is back.
    public init(backend: SystemOutputAudioBackend = CoreAudioSystemOutputBackend(), softener: OtherSoundSoftening? = nil, holder: OutputHolding? = nil) {
        self.backend = backend
        self.softener = softener
        self.holder = holder
    }

    public var isCurrentlyHoldingMute: Bool {
        lock.lock()
        defer { lock.unlock() }
        return activeAction != nil
    }

    public func muteDuringRecordingIfNeeded(duck: Bool = false) {
        lock.lock()
        defer { lock.unlock() }

        // Already muted by us for this recording session -> do not overwrite saved state!
        guard activeAction == nil else { return }
        guard let devID = backend.defaultOutputDeviceID() else { return }

        // If user already had their Mac muted manually, do NOTHING so we never accidentally unmute them afterwards!
        if backend.isMuted(device: devID) == true {
            return
        }
        if let currentVol = backend.getVolume(device: devID), currentVol <= 0.001 {
            return
        }

        if duck {
            guard let volume = backend.getVolume(device: devID) else { return soften(devID, gain: 0.3) }
            let target = volume * 0.30
            if backend.setVolume(target, device: devID) {
                activeAction = .lowered(device: devID, prior: volume, applied: backend.getVolume(device: devID) ?? target)
                holder?.hold(device: devID)
            }
            return
        }

        // Prefer lossless hardware mute flag; fall back to saving/zeroing virtual main volume on USB/Bluetooth devices.
        if backend.setMuted(true, device: devID) {
            activeAction = .hardwareMuteFlag(device: devID)
            holder?.hold(device: devID)
            return
        }

        if let currentVol = backend.getVolume(device: devID), currentVol > 0.001 {
            if backend.setVolume(0.0, device: devID) {
                activeAction = .savedScalarVolume(device: devID, previousVolume: currentVol)
                holder?.hold(device: devID)
            }
            return
        }
        soften(devID, gain: 0)
    }

    private func soften(_ device: AudioDeviceID, gain: Float) {
        guard let softener else { return }
        softener.begin(device: device, gain: gain)
        activeAction = .softened
    }

    public func restorePreviousAudioState() {
        lock.lock()
        guard let action = activeAction else {
            lock.unlock()
            return
        }
        activeAction = nil
        lock.unlock()

        switch action {
        case .lowered(let device, let prior, let applied):
            if let current = backend.getVolume(device: device), abs(current - applied) < 0.001 {
                _ = backend.setVolume(prior, device: device)
            }
            holder?.release()
        case .hardwareMuteFlag(let device):
            _ = backend.setMuted(false, device: device)
            holder?.release()
        case .softened:
            softener?.end()
        case .savedScalarVolume(let device, let previousVolume):
            // Turned up by hand meanwhile: that choice stays.
            if let current = backend.getVolume(device: device), current <= 0.001 {
                _ = backend.setVolume(previousVolume, device: device)
            }
            holder?.release()
        }
    }
}

/// Generates and plays ultra-soft, non-jarring 45ms acoustic start/stop cues 100% offline in memory.
/// Starting playback waits until the output device is awake, over half a second on some USB devices, so it never runs on the main thread.
public final class GentleSoundCuePlayer: @unchecked Sendable {
    public enum CueKind: Sendable {
        case startRecording
        case stopRecording

        /// The sound a phase change calls for, if any.
        public static func forChange(from old: SessionPhase, to new: SessionPhase) -> CueKind? {
            switch (old, new) {
            case (.starting, .recording): return .startRecording
            case (.recording, .finalizing), (.recording, .delivering), (.recording, .idle): return .stopRecording
            default: return nil
            }
        }
    }

    private let queue = DispatchQueue(label: "local.justdaber.JustDaber.cues", qos: .userInitiated)
    private var startPlayer: AVAudioPlayer?
    private var stopPlayer: AVAudioPlayer?

    public init() {
        let startData = Self.synthesizeSoftChimeWAV(freqStart: 466.16, freqEnd: 622.25, durationSec: 0.048, amplitude: 0.13)
        let stopData = Self.synthesizeSoftChimeWAV(freqStart: 587.33, freqEnd: 440.00, durationSec: 0.048, amplitude: 0.12)
        self.startPlayer = try? AVAudioPlayer(data: startData)
        self.stopPlayer = try? AVAudioPlayer(data: stopData)
        self.startPlayer?.prepareToPlay()
        self.stopPlayer?.prepareToPlay()
    }

    /// `started` runs once the sound is playing.
    public func play(_ kind: CueKind, started: (@Sendable () -> Void)? = nil) {
        queue.async { [self] in
            let player = kind == .startRecording ? startPlayer : stopPlayer
            player?.currentTime = 0
            player?.play()
            started?()
        }
    }

    /// Synthesizes a valid 16-bit mono 44.1 kHz WAV buffer with a smooth Hann envelope (zero click/pop).
    public static func synthesizeSoftChimeWAV(
        freqStart: Double,
        freqEnd: Double,
        durationSec: Double,
        amplitude: Double,
        sampleRate: Int = 44100
    ) -> Data {
        let totalSamples = max(64, Int(Double(sampleRate) * durationSec))
        var pcm16 = [Int16](repeating: 0, count: totalSamples)
        var phase: Double = 0.0

        for i in 0..<totalSamples {
            let progress = Double(i) / Double(totalSamples - 1)
            // Smooth raised-cosine (Hann) envelope for soft, organic bloom without any click
            let envelope = 0.5 * (1.0 - cos(2.0 * .pi * progress))
            // Smooth pitch glide mid-way
            let freq = progress < 0.5 ? freqStart : freqEnd
            phase += 2.0 * .pi * freq / Double(sampleRate)
            // Pure warm fundamental + subtle octave harmonic
            let wave = (0.85 * sin(phase) + 0.15 * sin(2.0 * phase)) * amplitude * envelope
            let clamped = max(-1.0, min(1.0, wave))
            pcm16[i] = Int16(clamped * Double(Int16.max))
        }

        let dataSize = UInt32(totalSamples * 2)
        let chunkSize = 36 + dataSize
        var wav = Data(capacity: Int(44 + dataSize))

        func appendASCII(_ s: String) { wav.append(contentsOf: s.utf8) }
        func appendLE16(_ v: UInt16) { var x = v.littleEndian; wav.append(Data(bytes: &x, count: 2)) }
        func appendLE32(_ v: UInt32) { var x = v.littleEndian; wav.append(Data(bytes: &x, count: 4)) }

        appendASCII("RIFF")
        appendLE32(chunkSize)
        appendASCII("WAVE")
        appendASCII("fmt ")
        appendLE32(16) // PCM fmt chunk size
        appendLE16(1)  // AudioFormat = 1 (PCM)
        appendLE16(1)  // NumChannels = 1 (mono)
        appendLE32(UInt32(sampleRate))
        appendLE32(UInt32(sampleRate * 2)) // ByteRate
        appendLE16(2)  // BlockAlign
        appendLE16(16) // BitsPerSample
        appendASCII("data")
        appendLE32(dataSize)

        pcm16.withUnsafeBufferPointer { buf in
            wav.append(UnsafeBufferPointer(
                start: UnsafeRawPointer(buf.baseAddress!)
                    .assumingMemoryBound(to: UInt8.self),
                count: Int(dataSize)
            ))
        }
        return wav
    }
}
