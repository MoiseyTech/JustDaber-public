import Foundation
import Accelerate

/// Lightweight real-time Voice Activity Detector for 16 kHz mono Float32 frames (§5, §7.2, B03, B10).
public struct EnergyVAD: Sendable {
    public var speechRMSThreshold: Float
    public var silenceRMSThreshold: Float
    private var adaptiveNoiseFloor: Float = 0.0025
    private var consecutiveSpeechFrames: Int = 0
    private var consecutiveSilenceFrames: Int = 0
    public private(set) var totalSpeechFrames: Int = 0
    public private(set) var hadNonZeroSample: Bool = false

    public init(speechRMSThreshold: Float = 0.011, silenceRMSThreshold: Float = 0.0065) {
        self.speechRMSThreshold = speechRMSThreshold
        self.silenceRMSThreshold = silenceRMSThreshold
    }

    public mutating func reset() {
        adaptiveNoiseFloor = 0.0025
        consecutiveSpeechFrames = 0
        consecutiveSilenceFrames = 0
        totalSpeechFrames = 0
        hadNonZeroSample = false
    }

    /// Evaluates one frame (typically 320 samples = 20ms at 16 kHz) and returns `(rms, isSpeech)`.
    public mutating func analyze(samples: [Float]) -> (rms: Float, isSpeech: Bool) {
        guard !samples.isEmpty else { return (0, false) }

        var rms: Float = 0
        vDSP_rmsqv(samples, 1, &rms, vDSP_Length(samples.count))

        if !hadNonZeroSample {
            var maxMag: Float = 0
            vDSP_maxmgv(samples, 1, &maxMag, vDSP_Length(samples.count))
            if maxMag > 1e-6 {
                hadNonZeroSample = true
            }
        }

        // Adapt noise floor gently during quiet frames so steady low fan hum doesn't trigger speech (B10).
        let dynamicSpeechGate = max(speechRMSThreshold, adaptiveNoiseFloor * 2.8)
        let dynamicSilenceGate = max(silenceRMSThreshold, adaptiveNoiseFloor * 1.8)

        let isSpeech: Bool
        if rms >= dynamicSpeechGate {
            consecutiveSpeechFrames += 1
            consecutiveSilenceFrames = 0
            totalSpeechFrames += 1
            isSpeech = true
        } else if rms <= dynamicSilenceGate {
            consecutiveSilenceFrames += 1
            consecutiveSpeechFrames = 0
            // Smoothly update ambient floor when clearly below speech gate (clamped to avoid swallowing soft speech).
            adaptiveNoiseFloor = min(0.012, adaptiveNoiseFloor * 0.96 + rms * 0.04)
            isSpeech = false
        } else {
            // Hysteresis band: keep current state briefly so soft trailing consonants (ס׳, ש׳, פ׳) aren't clipped.
            isSpeech = consecutiveSpeechFrames > 0 && consecutiveSilenceFrames < 3
            if isSpeech {
                totalSpeechFrames += 1
            } else {
                consecutiveSilenceFrames += 1
            }
        }

        return (rms, isSpeech)
    }

    /// True if at least ~60ms of speech energy was observed (preserves short "כן" / "да" / "yes" while rejecting clicks/silence, B10).
    public var hasConfirmedSpeech: Bool {
        totalSpeechFrames >= 3
    }

}
