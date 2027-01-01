import Foundation

struct UnsupportedTranscriptionScript: LocalizedError {
    var errorDescription: String? { "Unsupported script. Try HE, RU or EN." }
}

/// Shared by transcription, retry, history and polish. Never guess a replacement for a dropped phrase.
public enum DictationOutput {
    /// Signal a possible decode loop for review. Never trim the speaker's words here.
    public static func hasRecognitionLoop(_ text: String) -> Bool {
        let words = text.lowercased().split { !$0.isLetter && !$0.isNumber }
        guard words.count >= 5 else { return false }
        if endsInCutLoop(text) { return true }
        for width in 1...3 {
            let length = width * (width == 1 ? 5 : 4)
            guard words.count >= length else { continue }
            for end in length...words.count {
                let start = end - length
                if words[start..<(end - width)].elementsEqual(words[(start + width)..<end]) {
                    return true
                }
            }
        }
        return false
    }

    /// Number of leading words of `next` that copy a run inside `previous`, if the copy covers
    /// all of `next`. The last word may be cut short, as happens when a decode hits its limit.
    static func copiedRun(of next: [Substring], in previous: [Substring]) -> (words: Int, cutMidWord: Bool)? {
        let n = next.count
        guard n >= 2, previous.count >= n else { return nil }
        for start in 0...(previous.count - n) {
            guard previous[start..<(start + n - 1)].elementsEqual(next[..<(n - 1)]) else { continue }
            let last = previous[start + n - 1], cut = next[n - 1]
            if last == cut { return (n, false) }
            if last.hasPrefix(cut) { return (n, true) }
        }
        return nil
    }

    static func plainWords(_ text: String) -> [Substring] {
        Substring(text.lowercased()).split { !$0.isLetter && !$0.isNumber }
    }

    /// True when `next` only repeats words of `previous`, possibly cut short.
    public static func repeats(_ next: String, after previous: String) -> Bool {
        copiedRun(of: plainWords(next), in: plainWords(previous)) != nil
    }

    /// Two or more full copies of a phrase of three to eight words, or four of one word, then one more that stops inside a word.
    private static func endsInCutLoop(_ text: String) -> Bool {
        guard let end = text.last(where: { !$0.isWhitespace }), !".?!…".contains(end) else { return false }
        let words = plainWords(text)
        // One word four times, then the same word cut short.
        if let cut = words.last, words.count >= 5, cut.count >= 3 {
            let run = words.suffix(5).dropLast()
            if Set(run).count == 1, let whole = run.first, whole != cut, whole.hasPrefix(cut) { return true }
        }
        for width in 3...8 {
            for tail in 1...width where words.count >= 2 * width + tail {
                let start = words.count - tail - 2 * width, last = words.count - 1
                guard words[start..<(last - width)].elementsEqual(words[(start + width)..<last]) else { continue }
                let whole = words[last - width], cut = words[last]
                if whole != cut && whole.hasPrefix(cut) { return true }
            }
        }
        return false
    }

    /// A long sentence immediately followed by a copy of itself that stops in the middle of a
    /// word. People repeat themselves, but do not stop inside a word, so ask for a review.
    /// Never trim here.
    public static func hasTruncatedRepeat(_ text: String) -> Bool {
        // A finished sentence was not cut.
        guard let end = text.last(where: { !$0.isWhitespace }), !".?!…".contains(end) else { return false }
        if endsInCutLoop(text) { return true }
        let words = plainWords(text)
        guard words.count >= 12 else { return false }
        for length in 6...(words.count / 2) {
            let copy = Array(words.suffix(length))
            if copiedRun(of: copy, in: Array(words.dropLast(length)))?.cutMidWord == true { return true }
        }
        return false
    }

    /// A pasted line break can run a command there.
    static func isTerminal(_ bundleID: String?) -> Bool {
        guard let id = bundleID?.lowercased() else { return false }
        return ["com.apple.terminal", "com.googlecode.iterm2", "dev.warp.warp-stable", "com.mitchellh.ghostty",
                "net.kovidgoyal.kitty", "org.alacritty", "io.alacritty", "com.github.wez.wezterm"].contains(id)
    }

    private static let arabic = try! NSRegularExpression(pattern: #"[\p{sc=Arabic}\u0600-\u06ff\u0750-\u077f\u0870-\u08ff\ufb50-\ufdff\ufe70-\ufefc]+"#)

    public static func containsArabic(_ text: String) -> Bool {
        arabic.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    public static func reviewableRemainder(_ text: String) -> String? {
        let remainder = arabic.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: " […] ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return remainder.unicodeScalars.contains(where: { $0.properties.isAlphabetic }) ? remainder : nil
    }

    public static func rightToLeft(_ paragraph: String) -> Bool {
        for scalar in paragraph.unicodeScalars where scalar.properties.isAlphabetic {
            switch scalar.value {
            case 0x05d0...0x05f2, 0xfb1d...0xfb4f: return true
            case 0x0041...0x024f, 0x0400...0x052f: return false
            default: continue
            }
        }
        return false
    }
}
