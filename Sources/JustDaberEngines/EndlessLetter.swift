import Foundation

/// A drawn-out "ehh" can trap Whisper: it writes the same letter again and again until its length limit,
/// and the words that come after the sound are lost with it. Three in a row is as far as it may go.
enum EndlessLetter {
    static let most = 3

    /// The letter that `text` ends with `most` times or more. Digits are not letters: 1000 is a number.
    static func stuck(in text: String) -> Character? {
        guard let last = text.last, last.isLetter, let letter = key(last),
              text.suffix(most).count == most, text.suffix(most).allSatisfy({ key($0) == letter }) else { return nil }
        return letter
    }

    /// The letter, when the last two words are both nothing but that letter drawn out: "ЭЭЭ, ЭЭЭ".
    static func repeated(in text: String) -> Character? {
        let words = text.split { !$0.isLetter && !$0.isNumber }.suffix(2)
        guard words.count == 2, let letter = words.last.flatMap({ stuck(in: String($0)) }),
              words.allSatisfy({ $0.count >= most && isOnly(letter, String($0)) }) else { return nil }
        return letter
    }

    static func isOnly(_ letter: Character, _ token: String) -> Bool {
        let word = token.drop { $0 == " " }
        return !word.isEmpty && word.allSatisfy { key($0) == letter }
    }

    /// One token that alone holds a longer run.
    static func isLongRun(_ token: String) -> Bool {
        var run = 0, previous: Character?
        for c in token {
            let letter = c.isLetter ? key(c) : nil
            run = letter != nil && letter == previous ? run + 1 : 1
            previous = letter
            if run > most { return true }
        }
        return false
    }

    static func key(_ c: Character) -> Character? { c.lowercased().first }
}

/// The same trap with whole words: "она, она, она, …" twenty times for a word that was said twice.
enum EndlessPhrase {
    static let most = 4
    static let longest = 24
    /// A row this long is a clause, and three times in a row is already a loop.
    static let clause = 6

    /// The token that would go on with the loop, when the last tokens are the same row `most` times.
    static func next(after tokens: [Int32]) -> Int32? {
        let end = tokens.count
        for row in 1...longest {
            let times = row < clause ? most : most - 1
            guard end >= row * times else { continue }
            if (end - row * (times - 1)..<end).allSatisfy({ tokens[$0] == tokens[$0 - row] }) { return tokens[end - row] }
        }
        return nil
    }
}

/// Whisper learned Russian from films, and over noise it writes the line that subtitles end with.
enum SubtitleCredit {
    private static let line = try! NSRegularExpression(
        pattern: #"^\s*(субтитры (с?делал|создавал|подогнал|подготовил)[аи]? dimatorzok|редактор субтитров .{0,30}корректор .{0,30})[.!]?\s*$"#, options: .caseInsensitive)

    static func isCredit(_ text: String) -> Bool { line.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil }
}
