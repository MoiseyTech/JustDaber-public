import Accelerate

/// Lifts a voice that is too quiet for `EnergyVAD`, such as a dynamic microphone on a low input level.
/// A normal microphone passes through unchanged. Only a voice raises the gain, never breath, hum or room noise.
public struct MicrophoneGain: Sendable {
    /// `EnergyVAD` takes this level for speech.
    private static let heard: Float = 0.011
    private static let target: Float = 0.04
    private static let highest: Float = 25
    /// 200 ms of voice before the gain moves, 60 ms to know that none is needed.
    private static let weakFrames = 10, normalFrames = 3
    /// Half a second without a voice starts the count again. Speech has no such holes between its syllables.
    private static let holeFrames = 25

    public private(set) var gain: Float
    private var settled = false
    private var weak = 0, normal = 0, hole = 0
    private var weakSum: Float = 0
    private var noise: Float = .infinity
    private var previous: [Float] = []

    /// Starts from what the same microphone needed last time.
    public init(gain: Float = 1) { self.gain = gain }

    /// One frame of 20 ms at 16 kHz.
    public mutating func apply(to frame: [Float]) -> [Float] {
        if settled && gain == 1 { return frame }
        var rms: Float = 0
        vDSP_rmsqv(frame, 1, &rms, vDSP_Length(frame.count))
        if !settled, rms > 0 { learn(frame, rms) }
        // The input level was turned up since.
        if gain > 1, rms * gain > 0.25 { gain = max(1, 0.1 / rms) }
        guard gain > 1 else { return frame }
        return vDSP.multiply(gain, frame)
    }

    private mutating func learn(_ frame: [Float], _ rms: Float) {
        noise = min(rms, noise * 1.02)
        let both = previous + frame
        previous = frame
        hole += 1
        if hole > Self.holeFrames { weak = 0; weakSum = 0 }
        let isHeard = rms * gain >= Self.heard
        guard isHeard || rms >= max(0.0006, 4 * noise), both.count == 640, Self.isVoiced(both) else { return }
        hole = 0
        if isHeard {
            normal += 1
            settled = normal >= Self.normalFrames
        } else {
            weak += 1
            weakSum += rms
            guard weak >= Self.weakFrames else { return }
            gain = min(Self.highest, max(1, Self.target / (weakSum / Float(weak))))
            weak = 0
            weakSum = 0
        }
    }

    /// True when 40 ms of sound repeat at the pitch of a voice, about 75 to 400 Hz.
    private static func isVoiced(_ samples: [Float]) -> Bool {
        let lags = 40...210, window = samples.count - lags.upperBound
        let centred = vDSP.add(-vDSP.mean(samples), samples)
        var products = [Float](repeating: 0, count: lags.upperBound + 1)
        vDSP_conv(centred, 1, centred, 1, &products, 1, vDSP_Length(products.count), vDSP_Length(window))
        let start = products[0]
        var energy = start, dipped = false
        guard energy > 0 else { return false }
        for lag in 1...lags.upperBound {
            let out = centred[lag - 1], new = centred[lag + window - 1]
            energy += new * new - out * out
            let match = products[lag] / (max(energy, 1e-12) * start).squareRoot()
            // Low rumble also matches itself at short distances. A voice first stops matching, then matches again.
            if match < 0.3 { dipped = true }
            if dipped, lag >= lags.lowerBound, match > 0.55 { return true }
        }
        return false
    }
}
