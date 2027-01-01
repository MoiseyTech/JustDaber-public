import Foundation
import Testing
@testable import JustDaberAudio

/// A microphone that is far too quiet used to end with "No speech detected", whatever was said.
@Suite struct MicrophoneGainTests {
    private func noise(_ seconds: Double, _ level: Float) -> [Float] {
        (0..<Int(seconds * 16000)).map { _ in Float.random(in: -1...1) * level * 1.73 }
    }

    /// Syllables of a 120 Hz voice with its harmonics, 160 ms on and 60 ms off. `level` is the RMS while on.
    private func voice(_ seconds: Double, _ level: Float) -> [Float] {
        (0..<Int(seconds * 16000)).map { i in
            guard i % 3520 < 2560 else { return 0 }
            let t = 2 * Float.pi * 120 * Float(i) / 16000
            return level * 1.1 * (sinf(t) + 0.6 * sinf(2 * t) + 0.4 * sinf(3 * t) + 0.2 * sinf(5 * t))
        }
    }

    private func mix(_ a: [Float], _ b: [Float]) -> [Float] { zip(a, b).map(+) }

    /// Speech frames that the detector finds, and the gain at the end.
    private func listen(_ samples: [Float], gain: Float = 1) -> (speech: Int, gain: Float, output: [Float]) {
        var level = MicrophoneGain(gain: gain), vad = EnergyVAD(), output: [Float] = []
        for i in stride(from: 0, to: samples.count - 319, by: 320) {
            let frame = level.apply(to: Array(samples[i..<i + 320]))
            _ = vad.analyze(samples: frame)
            output += frame
        }
        return (vad.totalSpeechFrames, level.gain, output)
    }

    @Test(arguments: [Float(0.0015), 0.003, 0.006])
    func aWeakVoiceIsLifted(level: Float) {
        let quiet = mix(noise(4, level / 20), noise(0.5, 0) + voice(3, level) + noise(0.5, 0))
        #expect(listen(quiet).speech > 60)
        #expect(listen(quiet).gain > 3)
    }

    @Test(arguments: [Float(0.014), 0.05, 0.2])
    func aNormalVoiceIsNotTouched(level: Float) {
        let samples = mix(noise(4, 0.0004), noise(0.5, 0) + voice(3, level) + noise(0.5, 0))
        #expect(listen(samples).output == Array(samples.prefix(samples.count / 320 * 320)))
    }

    @Test func roomNoiseBreathAndHumStayQuiet() {
        let hum = (0..<64000).map { 0.004 * sinf(2 * .pi * 100 * Float($0) / 16000) }
        let breath = noise(4, 0.004).enumerated().map { $1 * max(0, sinf(Float($0) / 16000 * .pi)) }
        for sound in [noise(4, 0.001), noise(4, 0.005), hum, mix(breath, noise(4, 0.0003))] {
            #expect(listen(sound).gain == 1)
            #expect(listen(sound).speech == 0)
        }
    }

    @Test func aGainThatIsTooHighComesDownAtOnce() {
        let result = listen(mix(noise(3, 0.0004), voice(3, 0.08)), gain: 20)
        #expect(result.gain < 2)
        #expect(result.output.map(abs).max()! < 1)
    }
}
