import AVFoundation
import AudioToolbox
import CoreAudio

/// What a capture needs from a microphone. `DeviceInput` in the app, a scripted input in tests.
protocol CaptureInput: AnyObject {
    var format: AVAudioFormat { get }
    var deviceID: AudioDeviceID { get }
    var deviceName: String { get }
    /// False once the device was unplugged or switched off.
    var isConnected: Bool { get }
    /// Records in place of the chosen microphone, which is not there.
    var isStandIn: Bool { get }
    func converter(to output: AVAudioFormat) throws -> AVAudioConverter
    func start(onFailure: @escaping (_ lostSound: Bool) -> Void, receive: @escaping (AVAudioPCMBuffer) -> Void) throws
    func stop()
}

/// Input-only AUHAL. Never constructs an AVAudioEngine graph around the system
/// default (opening AirPods there can reconfigure Bluetooth before we can pin).
public final class DeviceInput: @unchecked Sendable {
    /// What `receive` gets: one channel at the rate of the device.
    public let format: AVAudioFormat
    private let native: AVAudioFormat
    private var voice: VoiceChannel
    public let route: MicrophoneRoute
    private let unit: AudioUnit
    private var running = false
    private var receive: ((AVAudioPCMBuffer) -> Void)?
    private var buffers: [AVAudioPCMBuffer] = []
    private let available = DispatchSemaphore(value: 16)
    private var cursor = 0
    private let queue: DispatchQueue
    private var initialized = false
    private var fail: ((Bool) -> Void)?
    private var watch: Unmanaged<Watch>?
    private static let watched = [kAudioDevicePropertyDeviceIsAlive, kAudioDevicePropertyNominalSampleRate]

    public init(preferredUID: String?, excluding failed: AudioDeviceID? = nil, queue: DispatchQueue) throws {
        let selected = try MicrophoneRoute.select(preferredUID: preferredUID, excluding: failed)
        self.route = selected
        self.queue = queue
        var desc = AudioComponentDescription(componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput, componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0, componentFlagsMask: 0)
        var instance: AudioUnit?
        guard let component = AudioComponentFindNext(nil, &desc),
              AudioComponentInstanceNew(component, &instance) == noErr, let au = instance
        else { throw MicrophoneRoute.Failure.selectionFailed }
        unit = au
        var configured = false
        defer { if !configured { AudioComponentInstanceDispose(au) } }
        var on: UInt32 = 1, off: UInt32 = 0
        try Self.check(AudioUnitSetProperty(au, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &on, 4))
        try Self.check(AudioUnitSetProperty(au, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &off, 4))
        try selected.bind(au)
        var native = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout.size(ofValue: native))
        try Self.check(AudioUnitGetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &native, &size))
        guard native.mSampleRate > 0, native.mChannelsPerFrame > 0 else {
            throw AudioCaptureError.engineStartFailed("No hardware stream (\(native.mSampleRate) Hz, \(native.mChannelsPerFrame) channels)")
        }
        let pcm: AVAudioFormat
        if native.mChannelsPerFrame <= 2 {
            guard let standard = AVAudioFormat(standardFormatWithSampleRate: native.mSampleRate, channels: native.mChannelsPerFrame)
            else { throw AudioCaptureError.invalidHardwareFormat }
            pcm = standard
        } else {
            guard let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | native.mChannelsPerFrame)
            else { throw AudioCaptureError.invalidHardwareFormat }
            pcm = AVAudioFormat(standardFormatWithSampleRate: native.mSampleRate, channelLayout: layout)
        }
        var stream = pcm.streamDescription.pointee
        try Self.check(AudioUnitSetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &stream, size))
        guard let mono = AVAudioFormat(standardFormatWithSampleRate: native.mSampleRate, channels: 1)
        else { throw AudioCaptureError.invalidHardwareFormat }
        self.native = pcm
        self.format = mono
        voice = try VoiceChannel(deviceName: selected.device.name,
                                 channelNames: Self.channelNames(selected.device.id, count: Int(native.mChannelsPerFrame)))
        configured = true
    }

    private static func channelNames(_ device: AudioDeviceID, count: Int) -> [String] {
        (1...count).map { channel in
            var address = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyElementName,
                mScope: kAudioObjectPropertyScopeInput, mElement: AudioObjectPropertyElement(channel))
            var name: Unmanaged<CFString>?
            var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &name) == noErr else { return "" }
            return (name?.takeRetainedValue() as String?) ?? ""
        }
    }

    private static func check(_ code: OSStatus) throws {
        if code != noErr { throw AudioCaptureError.engineStartFailed("Core Audio (\(code))") }
    }

    /// Start and stop on the owner queue. Buffer delivery must be serial and synchronous.
    public func start(onFailure: @escaping (_ lostSound: Bool) -> Void, receive: @escaping (AVAudioPCMBuffer) -> Void) throws {
        guard !initialized else { throw MicrophoneRoute.Failure.selectionFailed }
        self.receive = receive
        self.fail = onFailure
        var frames: UInt32 = 0, size: UInt32 = 4
        try Self.check(AudioUnitGetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &frames, &size))
        for _ in 0..<16 {
            guard let buf = AVAudioPCMBuffer(pcmFormat: native, frameCapacity: max(4096, frames)) else {
                throw AudioCaptureError.invalidHardwareFormat
            }
            buffers.append(buf)
        }
        var cb = AURenderCallbackStruct(inputProc: { raw, flags, time, _, count, _ in
            let source = Unmanaged<DeviceInput>.fromOpaque(raw).takeUnretainedValue()
            return source.render(flags, time, count)
        }, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        try Self.check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0,
                                           &cb, UInt32(MemoryLayout.size(ofValue: cb))))
        try Self.check(AudioUnitInitialize(unit))
        initialized = true
        try route.verify(unit)
        try Self.check(AudioOutputUnitStart(unit))
        running = true
        do { try route.verify(unit) } catch { stop(); throw error }
        watchDevice()
    }

    /// Handed to Core Audio as a C callback. A Swift closure cannot be taken back: macOS reports success and keeps calling it.
    private final class Watch {
        weak var input: DeviceInput?
        let queue: DispatchQueue
        init(_ input: DeviceInput) { self.input = input; queue = input.queue }
        static let changed: AudioObjectPropertyListenerProc = { _, _, _, raw in
            guard let raw else { return noErr }
            let watch = Unmanaged<Watch>.fromOpaque(raw).takeUnretainedValue()
            watch.queue.async { watch.input?.checkDevice() }
            return noErr
        }
    }

    /// An unplugged device just goes silent, and one whose sample rate changed delivers at the wrong speed.
    private func watchDevice() {
        let watch = Unmanaged.passRetained(Watch(self))
        self.watch = watch
        for selector in Self.watched {
            var address = Self.address(selector)
            AudioObjectAddPropertyListener(route.device.id, &address, Watch.changed, watch.toOpaque())
        }
    }

    private func checkDevice() {
        if running, !isConnected || nominalRate != format.sampleRate { reportFailure(lostSound: false) }
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    public var isConnected: Bool {
        var address = Self.address(kAudioDevicePropertyDeviceIsAlive), alive: UInt32 = 0, size: UInt32 = 4
        return AudioObjectGetPropertyData(route.device.id, &address, 0, nil, &size, &alive) == noErr && alive != 0
    }

    private var nominalRate: Double {
        var address = Self.address(kAudioDevicePropertyNominalSampleRate), rate = 0.0, size: UInt32 = 8
        return AudioObjectGetPropertyData(route.device.id, &address, 0, nil, &size, &rate) == noErr ? rate : 0
    }

    private func render(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                        _ time: UnsafePointer<AudioTimeStamp>, _ frames: UInt32) -> OSStatus {
        guard frames > 0 else { return noErr }
        guard available.wait(timeout: .now()) == .success else {
            queue.async { [weak self] in self?.reportFailure() }
            return noErr
        }
        let buffer = buffers[cursor]
        cursor = (cursor + 1) % buffers.count
        let status: OSStatus
        if frames <= buffer.frameCapacity {
            buffer.frameLength = frames
            status = AudioUnitRender(unit, flags, time, 1, frames, buffer.mutableAudioBufferList)
        } else { status = kAudioUnitErr_TooManyFramesToProcess }
        queue.async { [weak self, available] in
            defer { available.signal() }
            guard let self, self.running else { return }
            if status == noErr { self.receive?(self.voice.mono(from: buffer)) } else { self.reportFailure() }
        }
        return status
    }

    public func converter(to output: AVAudioFormat) throws -> AVAudioConverter {
        guard let converter = AVAudioConverter(from: format, to: output) else { throw MicrophoneRoute.Failure.converter }
        return converter
    }

    private func reportFailure(lostSound: Bool = true) {
        let handler = fail
        fail = nil
        handler?(lostSound)
    }

    public func stop() {
        if let watch {
            self.watch = nil
            for selector in Self.watched {
                var address = Self.address(selector)
                AudioObjectRemovePropertyListener(route.device.id, &address, Watch.changed, watch.toOpaque())
            }
            // A callback that is already under way still uses it.
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) { watch.release() }
        }
        if running { AudioOutputUnitStop(unit); running = false }
        if initialized { AudioUnitUninitialize(unit); initialized = false }
        receive = nil
        fail = nil
    }

    deinit {
        stop()
        AudioComponentInstanceDispose(unit)
    }
}

extension DeviceInput: CaptureInput {
    var deviceID: AudioDeviceID { route.device.id }
    var deviceName: String { route.device.name }
    var isStandIn: Bool { route.isStandIn }
}
