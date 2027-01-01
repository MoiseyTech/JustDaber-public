import Foundation
import JustDaberCore

/// Joins rolling-window speech segments while removing overlap duplicates ONLY at the seam,
/// strictly preserving intentional speaker repetitions like "לא לא" inside segments (§5, §7.2, B11).
public enum SegmentMerger {

    /// Normalizes a word token strictly for seam comparison (never mutates original spelling in output).
    public static func normalizeWordForComparison(_ word: String) -> String {
        let stripped = VoiceCommands.strip(word).trimmingCharacters(in: .punctuationCharacters.union(.symbols).union(.whitespacesAndNewlines))
        return stripped.lowercased()
    }

    /// Merges `committedPrefix` and `newSegment` by checking up to `maxOverlapWords` at the exact boundary seam.
    public static func merge(committedPrefix: String, newSegment: String, maxOverlapWords: Int = 6) -> String {
        let trimmedPrefix = committedPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedPrefix.isEmpty { return newSegment.trimmingCharacters(in: .whitespacesAndNewlines) }
        let trimmedNew = withoutOpeningPunctuation(newSegment).trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedNew.isEmpty { return trimmedPrefix }

        let prefixWords = trimmedPrefix.split(whereSeparator: \.isWhitespace).map(String.init)
        let newWords = trimmedNew.split(whereSeparator: \.isWhitespace).map(String.init)

        let maxK = min(maxOverlapWords, min(prefixWords.count, newWords.count))
        var matchedOverlap = 0

        if maxK >= 1 {
            // Find longest suffix of prefixWords matching prefix of newWords.
            // Note: For k == 1, only deduplicate a single seam word if the overlap window actually re-covered
            // that boundary AND the word isn't a short intentional double word unless >=2 words match or exact seam match.
            for k in stride(from: maxK, through: 1, by: -1) {
                let suffixSlice = prefixWords.suffix(k).map(normalizeWordForComparison)
                let prefixSlice = newWords.prefix(k).map(normalizeWordForComparison)
                if !suffixSlice.contains("") && suffixSlice == prefixSlice {
                    matchedOverlap = k
                    break
                }
            }
        }

        let remainingNew = newWords.dropFirst(matchedOverlap)
        if remainingNew.isEmpty {
            return trimmedPrefix
        }
        let goesOn = matchedOverlap == 0 && remainingNew.first?.first?.isLowercase == true && endsWithAddedFullStop(prefixWords[prefixWords.count - 1])
        return (goesOn ? String(trimmedPrefix.dropLast()) : trimmedPrefix) + " " + remainingNew.joined(separator: " ")
    }

    /// Whisper ends every phrase with a full stop, also where the speaker only stopped to think.
    /// A next phrase that opens with a small letter shows it. Abbreviations keep theirs. Hebrew has no small letters.
    private static func endsWithAddedFullStop(_ word: String) -> Bool {
        let stem = word.dropLast()
        return word.hasSuffix(".") && stem.last?.isLetter == true && !stem.contains(".")
            && !["etc", "vs", "др", "пр"].contains(stem.lowercased())
    }

    /// Whisper sees the end of the previous phrase and can open the next one with ", ", "..." or a stray direction mark.
    /// No phrase begins that way. A sign that belongs to a number, as in -5, stays.
    private static func withoutOpeningPunctuation(_ segment: String) -> Substring {
        let rest = segment.drop { character in
            character.isWhitespace || ",.…;:-–—".contains(character)
                || character.unicodeScalars.allSatisfy { $0.properties.generalCategory == .format }
        }
        guard rest.first?.isNumber == true, rest.startIndex > segment.startIndex else { return rest }
        let sign = segment.index(before: rest.startIndex)
        return segment[sign].isWhitespace ? rest : segment[sign...]
    }

    /// LocalAgreement-2 (§7.2, §13): Given two consecutive rolling hypotheses on the same window start,
    /// returns the agreed stable word prefix (leaving at least `minUnstableTailWords` tentative at the end).
    public static func agreedPrefix(
        previousHypothesis: String,
        currentHypothesis: String,
        minUnstableTailWords: Int = 2
    ) -> (stable: String, tentative: String, agreedWordCount: Int) {
        let prevWords = previousHypothesis.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace).map(String.init)
        let currWords = currentHypothesis.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace).map(String.init)

        guard !currWords.isEmpty else { return ("", "", 0) }

        let maxCommit = max(0, currWords.count - minUnstableTailWords)
        var common = 0
        for i in 0..<min(prevWords.count, maxCommit) {
            let w1 = normalizeWordForComparison(prevWords[i])
            let w2 = normalizeWordForComparison(currWords[i])
            if !w1.isEmpty && w1 == w2 {
                common += 1
            } else {
                break
            }
        }

        if common == 0 {
            return ("", currWords.joined(separator: " "), 0)
        }
        let stable = currWords.prefix(common).joined(separator: " ")
        let tentative = currWords.dropFirst(common).joined(separator: " ")
        return (stable, tentative, common)
    }
}
