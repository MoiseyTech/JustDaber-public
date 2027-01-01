import Foundation
import AVFoundation
import JustDaberCore

/// Replays pre-recorded 16 kHz mono Float32 audio at real wall-clock 1x speed (20ms chunks every 20ms)
/// for true stop-latency benchmarking (§11.2, §12) and deterministic fault-injection testing (§16).
public actor RealtimeAudioReplayer: AudioCaptureProvider {
    private var samplesToReplay: [Float] = []
    private var paceRealtime: Bool = true
    private var simulateGapAtChunk: Int?
    private var activeTask: Task<Void, Never>?
    private var activeSession: SessionID?
    private var emittedSamples: Int64 = 0
    private var hadNonZero: Bool = false
    private var gapTriggered: Bool = false
    private var remainingAtStop: [Float] = []
    private var chunkCallback: (@Sendable (AudioChunk) -> Void)?

    public init() {}

    public func configure(samples: [Float], realtime: Bool = true, simulateGapAtChunk: Int? = nil) {
        self.samplesToReplay = samples
        self.paceRealtime = realtime
        self.simulateGapAtChunk = simulateGapAtChunk
    }

    /// Loads any audio file (WAV, AIFF, M4A, CAF) and converts offline to 16 kHz mono Float32 PCM for replay.
    public static func loadAudioFileAs16kHzMono(url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let srcFormat = file.processingFormat
        let dstFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000.0, channels: 1, interleaved: false)!

        let frameCount = AVAudioFrameCount(file.length)
        guard frameCount > 0,
              let srcBuffer = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: frameCount) else {
            return []
        }
        try file.read(into: srcBuffer)

        if srcFormat.sampleRate == 16000.0 && srcFormat.channelCount == 1,
           let ch = srcBuffer.floatChannelData?[0] {
            return Array(UnsafeBufferPointer(start: ch, count: Int(srcBuffer.frameLength)))
        }

        guard let converter = AVAudioConverter(from: srcFormat, to: dstFormat) else {
            throw AudioCaptureError.converterCreationFailed
        }

        let ratio = 16000.0 / max(1.0, srcFormat.sampleRate)
        let outCap = AVAudioFrameCount(ceil(Double(srcBuffer.frameLength) * ratio) + 256)
        guard let dstBuffer = AVAudioPCMBuffer(pcmFormat: dstFormat, frameCapacity: outCap) else {
            return []
        }

        var fed = false
        var err: NSError?
        _ = converter.convert(to: dstBuffer, error: &err) { _, outStatus in
            if !fed {
                fed = true
                outStatus.pointee = .haveData
                return srcBuffer
            } else {
                outStatus.pointee = .endOfStream
                return nil
            }
        }
        if let err { throw err }
        guard let outCh = dstBuffer.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: outCh, count: Int(dstBuffer.frameLength)))
    }

    public func startCapture(
        sessionID: SessionID,
        preferredDeviceUID: String?,
        enableRNNoise: Bool = false,
        onChunk: @escaping @Sendable (AudioChunk) -> Void,
        onGapOrHardwareChange: @escaping @Sendable (String) -> Void
    ) async throws {
        activeTask?.cancel()
        activeSession = sessionID
        emittedSamples = 0
        hadNonZero = false
        gapTriggered = false
        chunkCallback = onChunk

        let allSamples = samplesToReplay
        let isRealtime = paceRealtime
        let gapChunkIndex = simulateGapAtChunk
        remainingAtStop = []

        activeTask = Task {
            var vad = EnergyVAD(), gain = MicrophoneGain()
            let frameSize = 320 // 20ms @ 16kHz
            var offset = 0
            var seq: Int64 = 0
            let clock = ContinuousClock()
            let startInstant = clock.now

            while offset < allSamples.count && !Task.isCancelled {
                if let gapIdx = gapChunkIndex, Int(seq) == gapIdx {
                    self.markGap()
                    onGapOrHardwareChange("Simulated audio configuration change")
                    break
                }

                let end = min(offset + frameSize, allSamples.count)
                let slice = gain.apply(to: Array(allSamples[offset..<end]))
                let (rms, isSpeech) = vad.analyze(samples: slice)
                if vad.hadNonZeroSample {
                    self.markNonZero()
                }
                let chunk = AudioChunk(
                    sessionID: sessionID,
                    sequenceNumber: seq,
                    startSample: Int64(offset),
                    samples: slice,
                    rmsEnergy: rms,
                    isSpeechFrame: isSpeech
                )
                self.recordEmitted(endSample: chunk.endSample)
                onChunk(chunk)

                offset = end
                seq += 1

                if isRealtime && offset < allSamples.count {
                    let nextDeadline = startInstant.advanced(by: .milliseconds(seq * 20))
                    try? await clock.sleep(until: nextDeadline)
                } else {
                    await Task.yield()
                }
            }
        }
    }

    /// Waits until all configured samples have been emitted in real time (used by benchmark harness so stop fires 0–25ms after last word).
    public func waitUntilReplayEmittedAllSamples() async {
        await activeTask?.value
    }

    public func stopAndDrain(sessionID: SessionID) async -> (endSample: Int64, hadGap: Bool, hadNonZeroSignal: Bool) {
        activeTask?.cancel()
        _ = await activeTask?.value
        activeTask = nil
        let end = emittedSamples
        let gap = gapTriggered
        let nz = hadNonZero
        activeSession = nil
        chunkCallback = nil
        return (end, gap, nz)
    }

    public func cancelCapture(sessionID: SessionID) async {
        activeTask?.cancel()
        activeTask = nil
        activeSession = nil
        chunkCallback = nil
    }

    private func recordEmitted(endSample: Int64) {
        emittedSamples = max(emittedSamples, endSample)
    }

    private func markNonZero() {
        hadNonZero = true
    }

    private func markGap() {
        gapTriggered = true
    }
}
