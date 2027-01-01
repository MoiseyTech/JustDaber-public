import CoreAudio
import Foundation

/// Lowers what other apps play when the output has no volume control of its own.
public protocol OtherSoundSoftening: Sendable {
    func begin(device: AudioDeviceID, gain: Float)
    func end()
}

/// While it runs, macOS hands the sound of all other apps to this app instead of the output, and it is played on
/// at a lower level. Nothing is kept. When it stops, or if the app dies, macOS plays the sound directly again.
/// Needs the "System Audio Recording" permission, which macOS asks for at the first use.
public final class OtherSoundSoftener: OtherSoundSoftening, @unchecked Sendable {
    /// Marks the temporary device, which also has the inputs of the interface, so that it is never offered as a microphone.
    static let uidPrefix = "local.justdaber.JustDaber.soften."

    /// Opening devices can block, so all of it stays off the main thread and in order.
    private let queue = DispatchQueue(label: "local.justdaber.JustDaber.soften", qos: .userInitiated)
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var aggregate = AudioObjectID(kAudioObjectUnknown)
    private var proc: AudioDeviceIOProcID?
    private var run = 0

    public init() {}

    public func begin(device: AudioDeviceID, gain: Float) {
        queue.async { self.start(device: device, gain: gain) }
    }

    public func end() {
        queue.async { self.stop() }
    }

    private func start(device: AudioDeviceID, gain: Float) {
        guard #available(macOS 14.2, *) else { return }
        stop()
        let own = Self.processObject(getpid())
        guard Self.isAnythingPlaying(except: own), let uid = Self.string(device, kAudioDevicePropertyDeviceUID) else { return }
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: own.map { [$0] } ?? [])
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped
        guard AudioHardwareCreateProcessTap(description, &tap) == noErr else { return stop() }
        let settings: [String: Any] = [
            kAudioAggregateDeviceNameKey: "JustDaber",
            kAudioAggregateDeviceUIDKey: Self.uidPrefix + UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: uid,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: uid]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]],
        ]
        guard AudioHardwareCreateAggregateDevice(settings as CFDictionary, &aggregate) == noErr else { return stop() }
        let mixer = SofteningMixer(gain: gain, rampFrames: 4800)
        // The inputs of the interface itself come first, the other apps' sound last.
        guard AudioDeviceCreateIOProcIDWithBlock(&proc, aggregate, nil, { _, input, _, output, _ in
            mixer.render(from: input, to: output)
        }) == noErr, AudioDeviceStart(aggregate, proc) == noErr else { return stop() }
        run += 1
        let current = run
        // Without the permission macOS delivers only zeros. Then the other apps must not stay silent.
        queue.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, self.run == current, !mixer.heardSound else { return }
            self.stop()
        }
    }

    private func stop() {
        run += 1
        if let proc {
            AudioDeviceStop(aggregate, proc)
            AudioDeviceDestroyIOProcID(aggregate, proc)
        }
        proc = nil
        if aggregate != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregate) }
        aggregate = AudioObjectID(kAudioObjectUnknown)
        if tap != kAudioObjectUnknown, #available(macOS 14.2, *) { AudioHardwareDestroyProcessTap(tap) }
        tap = AudioObjectID(kAudioObjectUnknown)
    }

    // MARK: - Core Audio objects

    private static func processObject(_ pid: pid_t) -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var pid = pid, object = AudioObjectID(kAudioObjectUnknown), size = UInt32(MemoryLayout<AudioObjectID>.size)
        let error = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                               UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
        return error == noErr && object != kAudioObjectUnknown ? object : nil
    }

    /// With nothing playing there is nothing to lower, and no reason to open the output.
    private static func isAnythingPlaying(except own: AudioObjectID?) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return false }
        var processes = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &processes) == noErr else { return false }
        return processes.contains { process in
            guard process != own, process != kAudioObjectUnknown else { return false }
            var address = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyIsRunningOutput,
                                                     mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var running: UInt32 = 0, size = UInt32(MemoryLayout<UInt32>.size)
            return AudioObjectGetPropertyData(process, &address, 0, nil, &size, &running) == noErr && running != 0
        }
    }

    private static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?, size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }
}

/// Copies the last input buffer to the first two output channels at a level that slides down from full.
/// Runs on the audio thread: no locks and no memory.
final class SofteningMixer: @unchecked Sendable {
    private let target: Float
    private let step: Float
    private var level: Float = 1
    /// Written by the audio thread, read once by another. A late answer is harmless.
    private(set) var heardSound = false

    init(gain: Float, rampFrames: Int) {
        target = gain
        step = (1 - gain) / Float(max(1, rampFrames))
    }

    func render(from input: UnsafePointer<AudioBufferList>, to output: UnsafeMutablePointer<AudioBufferList>) {
        let sources = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        let sinks = UnsafeMutableAudioBufferListPointer(output)
        for sink in sinks where sink.mData != nil { memset(sink.mData, 0, Int(sink.mDataByteSize)) }
        guard let source = sources.last, let from = source.mData?.assumingMemoryBound(to: Float.self),
              let sink = sinks.first, let to = sink.mData?.assumingMemoryBound(to: Float.self) else { return }
        let inputs = Int(source.mNumberChannels), outputs = Int(sink.mNumberChannels)
        guard inputs > 0, outputs > 0 else { return }
        let size = MemoryLayout<Float>.size
        let frames = min(Int(source.mDataByteSize) / size / inputs, Int(sink.mDataByteSize) / size / outputs)
        for frame in 0..<frames {
            level = max(target, level - step)
            for channel in 0..<min(2, outputs) {
                let sample = from[frame * inputs + min(channel, inputs - 1)]
                if sample != 0 { heardSound = true }
                to[frame * outputs + channel] = sample * level
            }
        }
    }
}
