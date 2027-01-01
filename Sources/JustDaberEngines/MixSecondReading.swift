import Foundation
import JustDaberCore

/// Mix, when the multilingual model is unsure of what it wrote: the Hebrew model reads the same audio, and the
/// confidence of both decides whether to keep the text, take the Hebrew one, or join one language from each side of a cut.
/// Quiet moments only make a cut a little cheaper, because people switch language without pausing.
enum MixSecondReading {
    /// `cost` is the mean negative log probability of the word's tokens. Times are samples.
    struct Word: Sendable { let start: Int; let end: Int; let cost: Double; var tokens = 1 }
    struct Cut: Equatable { let sample: Int; let hebrewFirst: Bool; let cost: Double }

    static let frame = 320
    /// Speech that a reading left out counts as badly as very unsure words.
    static let missingCost = 0.6
    static let doubtful = 0.15, sure = 0.2, partLimit = 0.3, lostLimit = 0.35, someGain = 0.02, clearGain = 0.08
    /// Below this a cut is good as it is; above `roughLimit` it is not worth moving.
    static let settledLimit = 0.12, roughLimit = 0.45
    /// 0.4 s of speech on each side of a cut.
    static let sideFrames = 20

    static func energy(_ samples: [Float]) -> [Double] {
        stride(from: 0, through: samples.count - frame, by: frame).map { i in
            var power: Float = 0
            for k in i..<(i + frame) { power += samples[k] * samples[k] }
            return Double((power / Float(frame)).squareRoot())
        }
    }

    /// Cost of each voiced frame.
    static func costs(_ words: [Word], energy: [Double], quietBelow: Double) -> [Double] {
        var cost = [Double](repeating: missingCost, count: energy.count)
        for (k, word) in words.enumerated() {
            // Token times drift, so a word reaches back to a neighbour that ended just before it.
            let from = k > 0 && word.start - words[k - 1].end < 8000 ? words[k - 1].end : word.start
            let a = max(0, min(cost.count, from / frame)), b = max(a, min(cost.count, word.end / frame))
            for f in a..<b { cost[f] = min(1.5, word.cost) }
        }
        return energy.indices.filter { energy[$0] >= quietBelow }.map { cost[$0] }
    }

    static func mean(_ costs: [Double]) -> Double { costs.isEmpty ? 0 : costs.reduce(0, +) / Double(costs.count) }

    /// The least certain 0.8 s of speech.
    static func worst(_ costs: [Double]) -> Double {
        let n = min(40, costs.count)
        guard n > 0 else { return 0 }
        var sum = costs[..<n].reduce(0, +), top = sum
        for i in n..<max(n, costs.count) { sum += costs[i] - costs[i - n]; top = max(top, sum) }
        return top / Double(n)
    }

    /// The best cut for Hebrew first and for Hebrew last, best of the two first.
    static func cuts(hebrew: [Double], other: [Double], energy: [Double], quietBelow: Double) -> [Cut] {
        let total = hebrew.count
        guard total == other.count, total >= 2 * sideFrames else { return [] }
        let allHebrew = hebrew.reduce(0, +), allOther = other.reduce(0, +)
        var best = [Bool: Cut](), h = 0.0, o = 0.0, n = 0
        for f in energy.indices {
            if n >= sideFrames, total - n >= sideFrames {
                let loud = 10 * (energy[max(0, f - 2)..<min(energy.count, f + 3)].max() ?? 0)
                for first in [true, false] {
                    let cost = ((first ? h + allOther - o : o + allHebrew - h) + loud) / Double(total)
                    if cost < best[first]?.cost ?? .infinity { best[first] = Cut(sample: f * frame, hebrewFirst: first, cost: cost) }
                }
            }
            if energy[f] >= quietBelow { h += hebrew[n]; o += other[n]; n += 1 }
        }
        return best.values.sorted { $0.cost < $1.cost }
    }

    /// Both scripts are already there, so the switch was heard.
    static func hasBothScripts(_ text: String) -> Bool {
        hasHebrew(text) && text.unicodeScalars.contains { (0x400...0x4FF).contains($0.value) }
    }

    /// One change between Hebrew and Cyrillic letters. More than that is usually one language spelled in the letters of the other.
    static func hasOneCleanSwitch(_ text: String) -> Bool {
        var last: Bool?, changes = 0
        for c in text.unicodeScalars where (0x5D0...0x5EA).contains(c.value) || (0x400...0x4FF).contains(c.value) {
            let hebrew = c.value >= 0x5D0
            if let last, last != hebrew { changes += 1 }
            last = hebrew
        }
        return changes == 1
    }

    static func hasHebrew(_ text: String) -> Bool { text.unicodeScalars.contains { (0x5D0...0x5EA).contains($0.value) } }

    /// Length without sentences that were already written.
    static func lengthWithoutRepeats(_ text: String) -> Int {
        var seen = [String](), length = 0
        for part in text.components(separatedBy: CharacterSet(charactersIn: ".?!…,")) {
            let key = part.lowercased().filter { $0.isLetter || $0.isNumber }
            if key.isEmpty || seen.contains(where: { $0.hasPrefix(key) || $0.hasSuffix(key) }) { continue }
            seen.append(key)
            length += part.count + 1
        }
        return length
    }
}
