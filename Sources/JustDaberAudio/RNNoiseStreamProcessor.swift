import Foundation
import CRNNoise

/// Stateful 48 kHz RNNoise stream processor with exact delay compensation, PCM16 scaling,
/// finite/saturation clamping, sub-frame tail flushing, and zero-leakage state reset (§17.3, F05).
public final class RNNoiseStreamProcessor: @unchecked Sendable {
    public let frameSize48k: Int
    private var statePtr: OpaquePointer?
    private var residual48k: [Float] = []
    private var framesProcessed: Int = 0
    private var totalInputSamples48k: Int = 0
    private var totalEmittedSamples48k: Int = 0

    // 3:1 low-pass decimation state for 48 kHz -> 16 kHz conversion
    private var decimationBuffer48k: [Float] = []
    private var prevSample48k: Float = 0.0

    public var isAvailable: Bool {
        statePtr != nil && frameSize48k > 0
    }

    public init() {
        let queriedSize = Int(rnnoise_get_frame_size())
        self.frameSize48k = queriedSize > 0 ? queriedSize : 480
        self.statePtr = rnnoise_create(nil)
        self.residual48k.reserveCapacity(self.frameSize48k * 3)
        self.decimationBuffer48k.reserveCapacity(self.frameSize48k * 2)
    }

    deinit {
        if let st = statePtr {
            rnnoise_destroy(st)
        }
    }

    /// Completely wipes internal RNN hidden state and residual buffers (called on session start, mute, cancel, or device change per §17.3 & F05).
    public func reset() {
        if let st = statePtr {
            rnnoise_destroy(st)
        }
        statePtr = rnnoise_create(nil)
        residual48k.removeAll(keepingCapacity: true)
        decimationBuffer48k.removeAll(keepingCapacity: true)
        framesProcessed = 0
        totalInputSamples48k = 0
        totalEmittedSamples48k = 0
        prevSample48k = 0.0
    }

    /// Feeds normalized `[-1, 1]` 48 kHz mono samples and returns delay-compensated denoised 48 kHz samples currently ready.
    public func process48kHz(samples: [Float]) -> [Float] {
        guard let st = statePtr, !samples.isEmpty else { return [] }

        totalInputSamples48k += samples.count
        residual48k.append(contentsOf: samples)

        var out48k: [Float] = []
        let n = frameSize48k
        var inScaled = [Float](repeating: 0, count: n)
        var outScaled = [Float](repeating: 0, count: n)

        while residual48k.count >= n {
            for i in 0..<n {
                let raw = residual48k[i]
                let safe = raw.isFinite ? max(-1.0, min(1.0, raw)) : 0.0
                inScaled[i] = safe * 32768.0
            }
            residual48k.removeFirst(n)

            _ = rnnoise_process_frame(st, &outScaled, &inScaled)

            if framesProcessed == 0 {
                // Drop 1st lookahead warmup frame (10ms = 480 samples @ 48kHz) per Xiph reference (§17.3)
                framesProcessed += 1
            } else {
                framesProcessed += 1
                out48k.reserveCapacity(out48k.count + n)
                for i in 0..<n {
                    let v = outScaled[i] / 32768.0
                    let clamped = v.isFinite ? max(-1.0, min(1.0, v)) : 0.0
                    out48k.append(clamped)
                }
                totalEmittedSamples48k += n
            }
        }

        return out48k
    }

    /// Flushes remaining sub-frame samples + 1-frame lookahead tail using in-memory zeros (zero wall-clock sleep!),
    /// returning the exact remaining denoised 48 kHz samples so `emitted == totalInputSamples48k` (`F05`).
    public func flushTail48kHz() -> [Float] {
        guard let st = statePtr, totalInputSamples48k > totalEmittedSamples48k else {
            return []
        }

        let needed = totalInputSamples48k - totalEmittedSamples48k
        let n = frameSize48k
        // Pad enough zeros to clear partial frame + 1 full lookahead frame
        let padCount = (n - (residual48k.count % n)) + n
        residual48k.append(contentsOf: repeatElement(Float(0.0), count: padCount))

        var flushed: [Float] = []
        var inScaled = [Float](repeating: 0, count: n)
        var outScaled = [Float](repeating: 0, count: n)

        while residual48k.count >= n && flushed.count < needed {
            for i in 0..<n {
                let raw = residual48k[i]
                let safe = raw.isFinite ? max(-1.0, min(1.0, raw)) : 0.0
                inScaled[i] = safe * 32768.0
            }
            residual48k.removeFirst(n)

            _ = rnnoise_process_frame(st, &outScaled, &inScaled)

            if framesProcessed == 0 {
                framesProcessed += 1
            } else {
                framesProcessed += 1
                for i in 0..<n {
                    let v = outScaled[i] / 32768.0
                    let clamped = v.isFinite ? max(-1.0, min(1.0, v)) : 0.0
                    flushed.append(clamped)
                    if flushed.count == needed { break }
                }
            }
        }

        totalEmittedSamples48k += flushed.count
        return flushed
    }

    /// Streaming 48 kHz -> 16 kHz anti-aliased 3:1 decimator (`[0.25, 0.5, 0.25]` triangular FIR filter before 3x downsample).
    public func processTo16kHz(samples48k: [Float]) -> [Float] {
        let denoised48k = process48kHz(samples: samples48k)
        return decimate48kTo16k(denoised48k, flushRemainder: false)
    }

    /// Flushes tail at 48 kHz and drains final 16 kHz decimated samples.
    public func flushTailTo16kHz() -> [Float] {
        let tail48k = flushTail48kHz()
        return decimate48kTo16k(tail48k, flushRemainder: true)
    }

    /// Convenience offline batch helper (used by the 20s Personal Microphone Check to compare raw vs denoised on the exact same recording!).
    public static func denoiseOffline48kTo16k(samples48k: [Float]) -> [Float] {
        let proc = RNNoiseStreamProcessor()
        var out = proc.processTo16kHz(samples48k: samples48k)
        out.append(contentsOf: proc.flushTailTo16kHz())
        return out
    }

    public static func downsampleCleanOffline48kTo16k(samples48k: [Float]) -> [Float] {
        let proc = RNNoiseStreamProcessor()
        return proc.decimate48kTo16k(samples48k, flushRemainder: true)
    }

    private func decimate48kTo16k(_ incoming48k: [Float], flushRemainder: Bool) -> [Float] {
        if !incoming48k.isEmpty {
            decimationBuffer48k.append(contentsOf: incoming48k)
        }
        var out16k: [Float] = []
        out16k.reserveCapacity(decimationBuffer48k.count / 3 + 2)

        var idx = 0
        while idx + 3 <= decimationBuffer48k.count {
            let s0 = idx == 0 ? prevSample48k : decimationBuffer48k[idx - 1]
            let s1 = decimationBuffer48k[idx]
            let s2 = decimationBuffer48k[idx + 1]
            // Gentle 3-tap `[0.25, 0.50, 0.25]` anti-aliasing low-pass filter preserving crisp sibilants (ס׳, ש׳, פ׳) below 8 kHz
            let filtered = 0.25 * s0 + 0.50 * s1 + 0.25 * s2
            out16k.append(max(-1.0, min(1.0, filtered)))
            idx += 3
        }

        if idx > 0 {
            prevSample48k = decimationBuffer48k[idx - 1]
            decimationBuffer48k.removeFirst(idx)
        }

        if flushRemainder && !decimationBuffer48k.isEmpty {
            let avg = decimationBuffer48k.reduce(0, +) / Float(decimationBuffer48k.count)
            out16k.append(max(-1.0, min(1.0, avg)))
            decimationBuffer48k.removeAll(keepingCapacity: true)
        }

        return out16k
    }

    /// Clipping / saturation detector per §17.1: returns true if a cluster of raw samples hits `>= 0.98` full-scale.
    public static func detectClipping(in samples: [Float], threshold: Float = 0.98, minClippedSamples: Int = 12) -> Bool {
        var hits = 0
        for s in samples where s.isFinite && abs(s) >= threshold {
            hits += 1
            if hits >= minClippedSamples { return true }
        }
        return false
    }
}
