import Foundation
import JustDaberCore

/// Decides from the audio whether a command phrase was said on its own.
enum CommandPauses {
    struct Word { let range: Range<String.Index>; let start: Int; let end: Int }

    static let frame = 320
    /// 400 ms of silence on each side.
    static let quietFrames = 20
    /// 160 ms, for `VoiceCommands.shortPauseMark`.
    static let shortQuietFrames = 8
    /// Enough at a cut that the rolling decoder made in the middle of a longer pause.
    static let edgeFrames = 7

    /// Extra short decodes allowed for one stretch of audio, so a stop never waits long.
    static let maxChecks = 6

    /// `text` with a mark before every phrase that stands alone. Word times are samples in `samples`.
    /// When punctuation or word times leave a doubt, `listen` transcribes just that short stretch,
    /// and only the exact phrase with no other word counts.
    static func mark(_ text: String, words: [Word], samples: [Float], startsDictation: Bool, endsDictation: Bool,
                     listen: ([Float]) -> String?) -> String {
        let hits = VoiceCommands.candidates(in: text)
        guard !hits.isEmpty, samples.count >= frame else { return text }
        let energy = stride(from: 0, through: samples.count - frame, by: frame).map { i -> Float in
            var power: Float = 0
            for k in i..<(i + frame) { power += samples[k] * samples[k] }
            return (power / Float(frame)).squareRoot()
        }
        var out = text, checks = 0
        var found = [(hit: Range<String.Index>, frames: ClosedRange<Int>, clear: Bool, short: Bool)]()
        for hit in hits {
            let inside = words.filter { $0.range.overlaps(hit) }
            guard let first = inside.first, let last = inside.last else { continue }
            let before = words.last { $0.range.upperBound <= hit.lowerBound }
            let after = words.first { $0.range.lowerBound >= hit.upperBound }
            let letters = text[hit].filter(\.isLetter).count, all = text.filter { $0.isLetter || $0.isNumber }.count
            for quiet in [quietFrames, shortQuietFrames] {
                guard let alone = standsAlone(from: first.start, to: last.end, letters: letters,
                           share: Double(letters) / Double(max(1, all)), before: before?.start, after: after?.end,
                           energy: energy, quiet: quiet, startsDictation: startsDictation, endsDictation: endsDictation) else { continue }
                found.append((hit, alone.frames, alone.clear, quiet < quietFrames))
                break
            }
        }
        for (hit, frames, clear, short) in found.reversed() {
            // One stretch of speech is one command. Several here means the recogniser looped.
            guard found.filter({ $0.frames.overlaps(frames) }).count == 1 else { continue }
            // A short-pause mark counts only inside a whole list, so clear word times are enough for it.
            if short ? !clear : !clear || !isSetOff(hit, in: text) {
                guard checks < maxChecks else { continue }
                checks += 1
                // Keep a little of the silence around it, but never the start of a neighbour.
                let pad = short ? shortQuietFrames - 2 : 10
                let a = max(0, frames.lowerBound - pad) * frame, b = min(samples.count, (frames.upperBound + pad + 1) * frame)
                guard let heard = listen(Array(samples[a..<b])),
                      VoiceCommands.isOnlyCommand(heard, like: String(text[hit]), loosely: short) else { continue }
            }
            out.insert(short ? VoiceCommands.shortPauseMark : VoiceCommands.mark, at: hit.lowerBound)
        }
        return out
    }

    private static func standsAlone(from: Int, to: Int, letters: Int, share: Double, before: Int?, after: Int?, energy: [Float], quiet needed: Int,
                                    startsDictation: Bool, endsDictation: Bool) -> (frames: ClosedRange<Int>, clear: Bool)? {
        let a = max(0, min(energy.count - 1, from / frame)), b = max(a, min(energy.count - 1, to / frame))
        guard let peak = energy[a...b].max(), peak >= 0.01 else { return nil }
        // Room noise is quieter than the phrase itself, whatever the microphone level.
        let limit = max(0.007, 0.12 * peak)
        let loud = energy.map { $0 >= limit }
        guard let seed = (a...b).filter({ loud[$0] }).min(by: { abs($0 - (a + b) / 2) < abs($1 - (a + b) / 2) }) else { return nil }

        func edge(_ step: Int, _ open: Bool) -> Int? {
            var last = seed, quiet = 0, i = seed + step
            while loud.indices.contains(i) {
                if loud[i] { last = i; quiet = 0 } else {
                    quiet += 1
                    if quiet >= needed { return last }
                }
                i += step
            }
            return open || quiet >= edgeFrames ? last : nil
        }
        guard let left = edge(-1, startsDictation), let right = edge(1, endsDictation) else { return nil }
        // Too long for these letters means other words share the same stretch of speech.
        // Compare with a normal pace and with the pace of the rest of this audio.
        let seconds = Double(right - left + 1) * 0.02
        let usual = share * Double(loud.filter { $0 }.count) * 0.02
        guard seconds >= 0.25, seconds <= 0.35 + Double(letters) * 0.09,
              share > 0.8 || seconds <= 0.2 + 1.7 * usual else { return nil }
        // Word times drift into the silence, so only the far side of each neighbour is reliable.
        let clear = before.map { $0 / frame <= left - 5 } ?? true && after.map { $0 / frame >= right + 5 } ?? true
        return (left...right, clear)
    }

    /// Punctuation or the end of the text on both sides.
    private static func isSetOff(_ hit: Range<String.Index>, in text: String) -> Bool {
        let before = text[..<hit.lowerBound].last { !$0.isWhitespace }, after = text[hit.upperBound...].first { !$0.isWhitespace }
        return (before.map { ",.;:!?…".contains($0) } ?? true) && (after.map { ",.;:!?…".contains($0) } ?? true)
    }
}
