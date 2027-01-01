import Accelerate
import AVFoundation

/// Finds the channel the voice is on. An interface has a channel for every socket, and the microphone can be in any of them.
/// Mixing them all would add the noise of the empty ones, and the sound the Mac itself plays on a loopback channel.
struct VoiceChannel {
    /// Another channel has to be this much louder to take over, so a stereo microphone stays on one side.
    private static let margin: Float = 2.5
    /// Below this a channel carries nothing.
    private static let audible: Float = 0.0001
    /// How long a channel is remembered as loud, in seconds. Longer than the pauses between words.
    private static let memory: Double = 1

    private let candidates: [Int]
    private var current: Int
    private var levels: [Float]
    private var output: AVAudioPCMBuffer?

    /// One name for each channel, empty where the device gives none.
    init(deviceName: String, channelNames: [String]) throws {
        if MicrophoneRoute.usesSoloMic(deviceName) {
            // USB inputs: 1 = instrument, 2 = XLR, 3 and 4 = loopback.
            guard channelNames.count >= 2 else { throw MicrophoneRoute.Failure.channelUnavailable }
            candidates = [1]
        } else {
            let sockets = channelNames.indices.filter { i in
                !["loop", "virtual", "playback", "mix"].contains { channelNames[i].lowercased().contains($0) }
            }
            candidates = sockets.isEmpty ? Array(channelNames.indices) : sockets
        }
        guard let first = candidates.first else { throw MicrophoneRoute.Failure.channelUnavailable }
        current = first
        levels = Array(repeating: 0, count: candidates.count)
    }

    /// The returned buffer is reused by the next call.
    mutating func mono(from source: AVAudioPCMBuffer) -> AVAudioPCMBuffer {
        guard source.format.channelCount > 1, let input = source.floatChannelData else { return source }
        let frames = source.frameLength
        if output == nil || output!.frameCapacity < frames {
            guard let format = AVAudioFormat(standardFormatWithSampleRate: source.format.sampleRate, channels: 1),
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: source.frameCapacity) else { return source }
            output = buffer
        }
        guard let output, let mono = output.floatChannelData?[0] else { return source }
        output.frameLength = frames
        let previous = current
        if candidates.count > 1 { choose(input, frames: Int(frames), rate: source.format.sampleRate) }
        let count = vDSP_Length(frames)
        if previous == current {
            mono.update(from: input[current], count: Int(frames))
        } else {
            // Half a buffer of fading in is enough to avoid a click, and keeps the first syllable.
            let fade = vDSP_Length(max(1, min(Int(frames), 240)))
            var start: Float = 0, step = 1 / Float(fade)
            mono.update(from: input[current], count: Int(count))
            vDSP_vrampmul(input[current], 1, &start, &step, mono, 1, fade)
            start = 1; step = -step
            vDSP_vrampmuladd(input[previous], 1, &start, &step, mono, 1, fade)
        }
        return output
    }

    private mutating func choose(_ input: UnsafePointer<UnsafeMutablePointer<Float>>, frames: Int, rate: Double) {
        guard frames > 0, rate > 0 else { return }
        let decay = Float(exp(-Double(frames) / rate / Self.memory))
        for (i, channel) in candidates.enumerated() {
            var rms: Float = 0
            vDSP_rmsqv(input[channel], 1, &rms, vDSP_Length(frames))
            levels[i] = max(rms, levels[i] * decay)
        }
        guard let now = candidates.firstIndex(of: current),
              let loudest = levels.indices.max(by: { levels[$0] < levels[$1] }),
              levels[loudest] > max(Self.audible, levels[now] * Self.margin) else { return }
        current = candidates[loudest]
    }
}
