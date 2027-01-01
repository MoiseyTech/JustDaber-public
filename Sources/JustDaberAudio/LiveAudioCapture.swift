import Foundation
import AVFoundation
import CoreAudio
import AudioToolbox
import JustDaberCore

public struct AudioInputDevice: Identifiable, Equatable, Sendable {
    public let id: AudioDeviceID
    public let uid: String
    public let name: String
    public let isBluetooth: Bool
    /// A real device on a cable, not a virtual one such as a loopback, and not a phone nearby.
    public let isWired: Bool

    public init(id: AudioDeviceID, uid: String, name: String, isBluetooth: Bool, isWired: Bool = false) {
        self.id = id
        self.uid = uid
        self.name = name
        self.isBluetooth = isBluetooth
        self.isWired = isWired
    }
}

public enum AudioCaptureError: LocalizedError {
    case microphonePermissionDenied
    case invalidHardwareFormat
    case converterCreationFailed
    case engineStartFailed(String)

    public var errorDescription: String? {
        switch self {
        case .microphonePermissionDenied:
            return "Microphone permission denied."
        case .invalidHardwareFormat:
            return "Invalid microphone hardware audio format."
        case .converterCreationFailed:
            return "Failed to initialize 16kHz audio converter."
        case .engineStartFailed(let msg):
            return "Failed to start audio engine: \(msg)"
        }
    }
}

/// Real-time hardware microphone capture via input-only AUHAL + AVAudioConverter to 16 kHz mono Float32 (§5, §7.1, B01–B03).
public final class LiveAudioCapture: AudioCaptureProvider, @unchecked Sendable {
    public static let targetSampleRate: Double = 16000.0
    public static let frameSizeSamples: Int = 320 // 20ms @ 16kHz (§7.1)

    private let processingQueue = DispatchQueue(label: "local.justdaber.JustDaber.audioCapture", qos: .userInteractive)
    private var engine: (any CaptureInput)?
    private let hold: InterfaceHold
    /// Opens the chosen microphone, or the best other one, never the device that has just failed.
    private let makeInput: (_ preferredUID: String?, _ failed: AudioDeviceID?, DispatchQueue) throws -> any CaptureInput
    private let permission: @Sendable () async -> Bool
    private let startLock = NSLock()
    private var pendingStart: (id: SessionID, callback: CheckedContinuation<Void, Error>)?
    private var recordingName: String?
    private var inputNotice: (@Sendable (String) -> Void)?

    /// Name of the input being recorded now, nil when idle.
    public var currentInputName: String? { startLock.withLock { recordingName } }

    /// Told, in words for the user, when another microphone records than the chosen one.
    public func onInputNotice(_ handler: @escaping @Sendable (String) -> Void) {
        startLock.withLock { inputNotice = handler }
    }

    private func isPending(_ id: SessionID) -> Bool {
        startLock.lock()
        defer { startLock.unlock() }
        return pendingStart?.id == id
    }

    @discardableResult
    private func finishStart(_ id: SessionID, _ result: Result<Void, Error>) -> Bool {
        startLock.lock()
        guard let pending = pendingStart, pending.id == id else { startLock.unlock(); return false }
        pendingStart = nil
        startLock.unlock()
        pending.callback.resume(with: result)
        return true
    }
    private var converter: AVAudioConverter?
    private var rnnoiseProcessor: RNNoiseStreamProcessor?
    private var useRNNoiseActive: Bool = false

    private var currentSessionID: SessionID?
    private var isCapturing: Bool = false
    private var hadGap: Bool = false
    private var vad = EnergyVAD()
    private var pendingSamples: [Float] = []
    private var gain = MicrophoneGain()
    /// What each microphone needed last time, so a weak one is right from its first word.
    private var gains: [String: Float] = [:]
    private var preferredUID: String?
    private var lastBufferAt: DispatchTime = .now()
    private var reopened = 0
    /// The stand-in the user already knows about.
    private var announcedStandIn: String?
    private var nextSequenceNumber: Int64 = 0
    private var nextStartSample: Int64 = 0
    private var chunkHandler: (@Sendable (AudioChunk) -> Void)?
    private var anomalyHandler: (@Sendable (String) -> Void)?

    private let targetFormat16k: AVAudioFormat = {
        AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: LiveAudioCapture.targetSampleRate, channels: 1, interleaved: false)!
    }()

    private let targetFormat48k: AVAudioFormat = {
        AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000.0, channels: 1, interleaved: false)!
    }()

    public convenience init() {
        self.init(hold: InterfaceHold(), permission: Self.ensureMicrophonePermission) {
            try DeviceInput(preferredUID: $0, excluding: $1, queue: $2)
        }
    }

    init(hold: InterfaceHold, permission: @escaping @Sendable () async -> Bool,
         makeInput: @escaping (String?, AudioDeviceID?, DispatchQueue) throws -> any CaptureInput) {
        self.hold = hold
        self.permission = permission
        self.makeInput = makeInput
    }

    /// How long a USB interface stays awake after a dictation. Zero, the default, lets it stop at once.
    public func keepInterfaceReady(seconds: TimeInterval) {
        processingQueue.async { self.hold.setDuration(seconds) }
    }

    /// For screen lock and sleep.
    public func releaseInterface() {
        processingQueue.async { self.hold.release() }
    }

    // MARK: - Device Enumeration

    public static func availableInputDevices() -> [AudioInputDevice] {
        var propAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &propAddress, 0, nil, &dataSize) == noErr,
              dataSize > 0 else {
            return []
        }

        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &propAddress, 0, nil, &dataSize, &deviceIDs) == noErr else {
            return []
        }

        var results: [AudioInputDevice] = []
        for devID in deviceIDs {
            // Check input channels > 0
            var streamAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreamConfiguration,
                mScope: kAudioDevicePropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain
            )
            var streamSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(devID, &streamAddr, 0, nil, &streamSize) == noErr, streamSize > 0 else {
                continue
            }
            let bufferListPtr = UnsafeMutableRawPointer.allocate(byteCount: Int(streamSize), alignment: MemoryLayout<AudioBufferList>.alignment)
            defer { bufferListPtr.deallocate() }
            guard AudioObjectGetPropertyData(devID, &streamAddr, 0, nil, &streamSize, bufferListPtr) == noErr else {
                continue
            }
            let abl = UnsafeMutableAudioBufferListPointer(bufferListPtr.assumingMemoryBound(to: AudioBufferList.self))
            let inputChannels = abl.reduce(0) { $0 + Int($1.mNumberChannels) }
            guard inputChannels > 0 else { continue }

            let uid = deviceStringProperty(devID, selector: kAudioDevicePropertyDeviceUID) ?? "\(devID)"
            guard !uid.hasPrefix(OtherSoundSoftener.uidPrefix) else { continue }
            let name = deviceStringProperty(devID, selector: kAudioObjectPropertyName) ?? "Microphone \(devID)"

            var transportAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyTransportType,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var transport: UInt32 = 0
            var tSize = UInt32(MemoryLayout<UInt32>.size)
            _ = AudioObjectGetPropertyData(devID, &transportAddr, 0, nil, &tSize, &transport)
            let isBT = (transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE)

            let isWired = [kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypeThunderbolt, kAudioDeviceTransportTypeFireWire,
                           kAudioDeviceTransportTypePCI, kAudioDeviceTransportTypeBuiltIn].contains(transport)
            results.append(AudioInputDevice(id: devID, uid: uid, name: name, isBluetooth: isBT, isWired: isWired))
        }
        return results
    }

    private static func deviceStringProperty(_ id: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &cfStr)
        guard status == noErr, let value = cfStr?.takeRetainedValue() else { return nil }
        return value as String
    }

    public static func ensureMicrophonePermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    // MARK: - AudioCaptureProvider

    public func startCapture(
        sessionID: SessionID,
        preferredDeviceUID: String?,
        enableRNNoise: Bool = false,
        onChunk: @escaping @Sendable (AudioChunk) -> Void,
        onGapOrHardwareChange: @escaping @Sendable (String) -> Void
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            startLock.lock()
            let previous = pendingStart
            pendingStart = (sessionID, continuation)
            startLock.unlock()
            previous?.callback.resume(throwing: CancellationError())
            Task { [self] in
                guard await self.permission() else {
                    self.finishStart(sessionID, .failure(AudioCaptureError.microphonePermissionDenied))
                    return
                }
                guard self.isPending(sessionID) else { return }
                // The timer must run outside processingQueue even if a device driver stalls.
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 5) { [weak self] in
                    self?.finishStart(sessionID, .failure(AudioCaptureError.engineStartFailed(
                        "Microphone timed out. Choose another input in the menu.")))
                }
                self.openInput(sessionID, preferredDeviceUID, enableRNNoise, onChunk, onGapOrHardwareChange)
            }
        }
    }

    private func openInput(_ sessionID: SessionID, _ preferredDeviceUID: String?, _ enableRNNoise: Bool,
                           _ onChunk: @escaping @Sendable (AudioChunk) -> Void,
                           _ onGapOrHardwareChange: @escaping @Sendable (String) -> Void) {
        processingQueue.async { [self] in
            guard self.isPending(sessionID) else { return }
            self.teardownEngineLocked()
            do {
                // Single active filter path per session (§17.3): if RNNoise requested and initializes cleanly, convert to 48kHz -> RNNoise -> 16kHz.
                let denoiser = enableRNNoise ? RNNoiseStreamProcessor() : nil
                self.useRNNoiseActive = denoiser?.isAvailable == true
                self.rnnoiseProcessor = self.useRNNoiseActive ? denoiser : nil
                self.currentSessionID = sessionID
                self.preferredUID = preferredDeviceUID
                self.hadGap = false
                self.reopened = 0
                self.vad.reset()
                self.pendingSamples.removeAll(keepingCapacity: true)
                self.pendingSamples.reserveCapacity(Self.frameSizeSamples * 8)
                self.nextSequenceNumber = 0
                self.nextStartSample = 0
                self.chunkHandler = onChunk
                self.anomalyHandler = onGapOrHardwareChange

                try self.connect(sessionID, instead: nil) { self.isPending(sessionID) }
                guard self.finishStart(sessionID, .success(())) else {
                    self.teardownEngineLocked()
                    return
                }
                self.checkFrames(sessionID)
            } catch {
                // Never started, so there is nothing to keep awake. Waking it here would block for half a second.
                self.isCapturing = false
                self.teardownEngineLocked()
                self.finishStart(sessionID, .failure(error))
            }
        }
    }

    /// Opens a microphone for the running session. One that refuses to start gives way to the next.
    private func connect(_ sessionID: SessionID, instead failed: AudioDeviceID?, while isWanted: () -> Bool = { true }) throws {
        let input = try makeInput(preferredUID, failed, processingQueue)
        do {
            let converter = try input.converter(to: useRNNoiseActive ? targetFormat48k : targetFormat16k)
            guard isWanted() else { throw CancellationError() }
            engine = input
            self.converter = converter
            isCapturing = true
            gain = MicrophoneGain(gain: gains[input.deviceName] ?? 1)
            startLock.withLock { recordingName = input.deviceName }
            lastBufferAt = .now()
            try input.start(onFailure: { [weak self, weak input] lostSound in
                guard let self, self.currentSessionID == sessionID, let input, self.engine === input else { return }
                if lostSound { self.hadGap = true }
                self.reconnect(sessionID, avoiding: input.isConnected ? nil : input.deviceID)
            }) { [weak self] buffer in
                self?.processHardwareBufferLocked(buffer, expectedSessionID: sessionID)
            }
        } catch {
            isCapturing = false
            engine = nil
            input.stop()
            // Once only. The second failure is reported.
            guard failed == nil, !(error is CancellationError), isWanted() else { throw error }
            do { try connect(sessionID, instead: input.deviceID, while: isWanted) } catch _ { throw error }
            return
        }
        if reopened == 0 { announce(input, isStandIn: input.isStandIn || failed != nil) }
    }

    /// The microphone was unplugged, changed its format or stopped delivering. The recording goes on, on the same
    /// microphone if it is still there and on another one if not.
    private func reconnect(_ sessionID: SessionID, avoiding failed: AudioDeviceID?) {
        guard isCapturing, currentSessionID == sessionID, let old = engine else { return }
        let lastSound = lastBufferAt, wasRecording = old.deviceName, reason = old.isConnected ? "stopped responding" : "disconnected"
        engine = nil
        old.stop()
        drainConverter()
        emitAvailableFramesLocked(sessionID: sessionID, flushTail: false)
        reopened += 1
        do {
            guard reopened <= 3 else { throw AudioCaptureError.invalidHardwareFormat }
            try connect(sessionID, instead: failed)
            lastBufferAt = lastSound
            if let now = engine?.deviceName, now != wasRecording { notify("\(wasRecording) \(reason). Recording with \(now)") }
        } catch {
            isCapturing = true // What was heard so far is still to be drained.
            hadGap = true
            anomalyHandler?("Microphone input interrupted")
        }
    }

    private func announce(_ input: any CaptureInput, isStandIn: Bool) {
        let name = isStandIn ? input.deviceName : nil
        if let name, name != announcedStandIn { notify("Your microphone is not available. Recording with \(name)") }
        announcedStandIn = name
    }

    private func notify(_ text: String) { startLock.withLock { inputNotice }?(text) }

    private var secondsWithoutSound: Double {
        Double(DispatchTime.now().uptimeNanoseconds &- lastBufferAt.uptimeNanoseconds) / 1e9
    }

    /// macOS can take 0.6 s to report an unplugged device, and never reports one that is stuck.
    private func checkFrames(_ sessionID: SessionID) {
        processingQueue.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, self.isCapturing, self.currentSessionID == sessionID, let engine = self.engine else { return }
            let quiet = self.secondsWithoutSound
            if quiet > 3 || (quiet > 0.2 && !engine.isConnected) { self.reconnect(sessionID, avoiding: engine.deviceID) }
            self.checkFrames(sessionID)
        }
    }

    public func stopAndDrain(sessionID: SessionID) async -> (endSample: Int64, hadGap: Bool, hadNonZeroSignal: Bool) {
        await withCheckedContinuation { continuation in
            processingQueue.async {
                guard self.currentSessionID == sessionID else {
                    continuation.resume(returning: (0, false, false))
                    return
                }
                self.isCapturing = false
                if self.nextSequenceNumber > 0, self.secondsWithoutSound > 1 { self.hadGap = true }

                if let engine = self.engine { self.hold.extend(engine.deviceID) }
                self.engine?.stop()

                self.drainConverter()

                // Flush RNNoise sub-frame remainder & lookahead tail in memory (zero sleep! §17.3, F05)
                if self.useRNNoiseActive, let denoiser = self.rnnoiseProcessor {
                    let tail16k = denoiser.flushTailTo16kHz()
                    self.pendingSamples.append(contentsOf: tail16k)
                }

                // Emit any full 20ms frames plus final partial tail frame so 0 samples are lost!
                self.emitAvailableFramesLocked(sessionID: sessionID, flushTail: true)

                if let engine = self.engine, self.vad.hasConfirmedSpeech { self.gains[engine.deviceName] = self.gain.gain }
                let finalEndSample = self.nextStartSample
                let gap = self.hadGap
                let nonZero = self.vad.hadNonZeroSample

                self.teardownEngineLocked()
                continuation.resume(returning: (finalEndSample, gap, nonZero))
            }
        }
    }

    public func cancelCapture(sessionID: SessionID) async {
        if finishStart(sessionID, .failure(CancellationError())) { return }
        await withCheckedContinuation { continuation in
            processingQueue.async {
                if self.currentSessionID == sessionID {
                    self.teardownEngineLocked()
                }
                continuation.resume(returning: ())
            }
        }
    }

    // MARK: - Internal Helpers

    /// Takes ALL remaining samples out of AVAudioConverter in a bounded loop (§7.4 & §17.3).
    private func drainConverter() {
        guard let conv = converter,
              let outBuf = AVAudioPCMBuffer(pcmFormat: useRNNoiseActive ? targetFormat48k : targetFormat16k, frameCapacity: 2048)
        else { return }
        for _ in 0..<16 {
            outBuf.frameLength = 0
            var convError: NSError?
            let status = conv.convert(to: outBuf, error: &convError) { _, outStatus in
                outStatus.pointee = .endOfStream
                return nil
            }
            if convError != nil || status == .error { break }
            if outBuf.frameLength > 0, let ch = outBuf.floatChannelData?[0] {
                let drained = Array(UnsafeBufferPointer(start: ch, count: Int(outBuf.frameLength)))
                pendingSamples.append(contentsOf: rnnoiseProcessor?.processTo16kHz(samples48k: drained) ?? drained)
            }
            if status == .endOfStream || outBuf.frameLength == 0 { break }
        }
        converter = nil
    }

    private func processHardwareBufferLocked(_ hwBuffer: AVAudioPCMBuffer, expectedSessionID: SessionID) {
        guard isCapturing, currentSessionID == expectedSessionID, let conv = converter else { return }
        // More than a second between two buffers can hide a word, so that text is not pasted unseen.
        if nextSequenceNumber > 0, secondsWithoutSound > 1 { hadGap = true }
        lastBufferAt = .now()

        let dstRate = useRNNoiseActive ? 48000.0 : Self.targetSampleRate
        let dstFmt = useRNNoiseActive ? targetFormat48k : targetFormat16k
        let ratio = dstRate / max(1.0, hwBuffer.format.sampleRate)
        let estimatedOutFrames = AVAudioFrameCount(ceil(Double(hwBuffer.frameLength) * ratio) + 64)
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: dstFmt, frameCapacity: max(512, estimatedOutFrames)) else {
            return
        }

        var suppliedInput = false
        var convError: NSError?
        let status = conv.convert(to: outBuffer, error: &convError) { _, outStatus in
            if !suppliedInput {
                suppliedInput = true
                outStatus.pointee = .haveData
                return hwBuffer
            } else {
                outStatus.pointee = .noDataNow
                return nil
            }
        }

        if convError != nil || status == .error {
            hadGap = true
            return
        }

        if outBuffer.frameLength > 0, let channel = outBuffer.floatChannelData?[0] {
            let count = Int(outBuffer.frameLength)
            let convertedSlice = Array(UnsafeBufferPointer(start: channel, count: count))
            // Check raw non-zero signal BEFORE RNNoise so a quiet silent room isn't misclassified as a dead digital-zero mic (B03)!
            if !vad.hadNonZeroSample && convertedSlice.contains(where: { abs($0) > 1e-6 }) {
                _ = vad.analyze(samples: [0.0001])
            }
            if useRNNoiseActive, let denoiser = rnnoiseProcessor {
                let denoised16k = denoiser.processTo16kHz(samples48k: convertedSlice)
                pendingSamples.append(contentsOf: denoised16k)
            } else {
                pendingSamples.append(contentsOf: convertedSlice)
            }
            emitAvailableFramesLocked(sessionID: expectedSessionID, flushTail: false)
        }
    }

    private func emitAvailableFramesLocked(sessionID: SessionID, flushTail: Bool) {
        guard let handler = chunkHandler else { return }

        func emit(_ frame: [Float]) {
            let samples = gain.apply(to: frame)
            let (rms, isSpeech) = vad.analyze(samples: samples)
            handler(AudioChunk(sessionID: sessionID, sequenceNumber: nextSequenceNumber, startSample: nextStartSample,
                               samples: samples, rmsEnergy: rms, isSpeechFrame: isSpeech))
            nextSequenceNumber += 1
            nextStartSample += Int64(samples.count)
        }

        var taken = 0
        while pendingSamples.count - taken >= Self.frameSizeSamples {
            emit(Array(pendingSamples[taken..<taken + Self.frameSizeSamples]))
            taken += Self.frameSizeSamples
        }
        if flushTail && taken < pendingSamples.count {
            emit(Array(pendingSamples[taken...]))
            taken = pendingSamples.count
        }
        pendingSamples.removeFirst(taken)
    }

    private func teardownEngineLocked() {
        // Cancelled while recording. A normal stop has already extended the hold.
        if isCapturing, let engine { hold.extend(engine.deviceID) }
        isCapturing = false
        startLock.withLock { recordingName = nil }
        engine?.stop()
        engine = nil
        converter = nil
        rnnoiseProcessor?.reset()
        rnnoiseProcessor = nil
        useRNNoiseActive = false
        currentSessionID = nil
        chunkHandler = nil
        anomalyHandler = nil
        pendingSamples.removeAll(keepingCapacity: false)
    }
}
