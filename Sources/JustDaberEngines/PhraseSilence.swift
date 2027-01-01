import Foundation

/// What a pause for thought does to Whisper: it ends the sentence there, writes three dots, or loses or repeats the word after it.
enum PhraseSilence {
    private static let frame = 320
    /// 250 ms on each side of the pause. Together still longer than the 400 ms that set off a voice command.
    private static let keptFrames = 13

    /// The same phrase with every silence inside it cut down to half a second. Silence at both ends stays.
    /// Only what is as quiet as the room is cut, so a soft word inside a pause is never lost.
    static func shortened(_ samples: [Float]) -> [Float] {
        let count = samples.count / frame
        guard count > 2 * keptFrames else { return samples }
        let levels = (0..<count).map { k -> Float in
            var power: Float = 0
            for i in (k * frame)..<((k + 1) * frame) { power += samples[i] * samples[i] }
            return (power / Float(frame)).squareRoot()
        }
        let room = levels.sorted()[count / 20]
        let limit = min(0.007, max(0.002, 2 * room))
        var out = [Float](), copied = 0, k = 0
        while k < count {
            guard levels[k] < limit else { k += 1; continue }
            var end = k
            while end < count, levels[end] < limit { end += 1 }
            if k > 0, end < count, end - k > 2 * keptFrames {
                out += samples[copied..<((k + keptFrames) * frame)]
                copied = (end - keptFrames) * frame
            }
            k = end
        }
        return copied == 0 ? samples : out + samples[copied...]
    }

    /// Whisper writes these where a speaker hesitates. Without them it writes a comma, a full stop or nothing.
    static func isRowOfDots(_ token: String) -> Bool { token.contains("..") || token.contains("…") }
}
