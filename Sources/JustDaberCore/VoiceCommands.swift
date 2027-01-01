import Foundation

/// Fixed spoken formatting commands. The recogniser puts `mark` in front of a phrase only after
/// checking in the audio that it was said on its own, with silence on both sides. Text without a
/// mark is never touched, so the same words inside a sentence stay words.
public enum VoiceCommands {
    public enum Command: Sendable, Equatable { case line, paragraph, listStart, nextItem, listEnd }

    public static let mark: Character = "\u{E000}"
    /// The phrase was said on its own, but with short pauses. It counts only as part of a whole spoken list.
    public static let shortPauseMark: Character = "\u{E001}"

    private static let table: [(String, Command)] = [
        ("שורה חדשה", .line), ("פסקה חדשה", .paragraph), ("רשימה ממוספרת", .listStart),
        ("סעיף הבא", .nextItem), ("סוף רשימה", .listEnd), ("סוף הרשימה", .listEnd),
        ("новая строка", .line), ("новый абзац", .paragraph), ("нумерованный список", .listStart),
        ("следующий пункт", .nextItem), ("конец списка", .listEnd),
        ("new line", .line), ("new paragraph", .paragraph), ("numbered list", .listStart),
        ("next item", .nextItem), ("end of list", .listEnd), ("end list", .listEnd)
    ]
    static let phrases: [(words: [String], command: Command)] = table.map { ($0.0.split(separator: " ").map(String.init), $0.1) }

    /// One row for each command: Hebrew, Russian, English.
    public static let help = [
        ["שורה חדשה", "новая строка", "new line"], ["פסקה חדשה", "новый абзац", "new paragraph"],
        ["רשימה ממוספרת", "нумерованный список", "numbered list"], ["סעיף הבא", "следующий пункт", "next item"],
        ["סוף רשימה", "конец списка", "end of list"]
    ]

    static func words(in text: Substring) -> [(range: Range<String.Index>, word: String)] {
        text.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map { ($0.startIndex..<$0.endIndex, $0.lowercased()) }
    }

    /// Whole-word phrase positions. A phrase cut by punctuation or a line break does not count.
    public static func candidates(in text: String) -> [Range<String.Index>] {
        let all = words(in: text[...])
        var found = [Range<String.Index>](), i = 0
        while i < all.count {
            if let n = phraseLength(all, at: i, in: text)?.count {
                found.append(all[i].range.lowerBound..<all[i + n - 1].range.upperBound)
                i += n
            } else { i += 1 }
        }
        return found
    }

    /// Long words may be slightly misheard ("ממוספירט"). Short ones must be exact.
    static func matches(_ heard: String, _ word: String) -> Bool {
        if heard == word { return true }
        guard word.count >= 7, abs(heard.count - word.count) <= 1, heard.prefix(4) == word.prefix(4) else { return false }
        // Hebrew is often misheard by two letters, a vowel and a homophone.
        let hebrew = word.unicodeScalars.allSatisfy { (0x05D0...0x05EA).contains($0.value) }
        return distance(heard, word) <= (hebrew ? 2 : 1)
    }

    private static func distance(_ heard: String, _ word: String) -> Int {
        let b = Array(word)
        var row = Array(0...b.count)
        for (i, c) in heard.enumerated() {
            var diagonal = row[0]
            row[0] = i + 1
            for j in b.indices {
                let next = min(row[j] + 1, row[j + 1] + 1, diagonal + (c == b[j] ? 0 : 1))
                diagonal = row[j + 1]
                row[j + 1] = next
            }
        }
        return row[b.count]
    }

    private static func phraseLength(_ all: [(range: Range<String.Index>, word: String)], at i: Int, in text: String) -> (count: Int, command: Command)? {
        for p in phrases where i + p.words.count <= all.count {
            let slice = all[i..<(i + p.words.count)]
            guard zip(slice, p.words).allSatisfy({ matches($0.word, $1) }) else { continue }
            let joined = zip(slice, slice.dropFirst()).allSatisfy {
                text[$0.range.upperBound..<$1.range.lowerBound].allSatisfy { $0 == " " }
            }
            if joined { return (p.words.count, p.command) }
        }
        return nil
    }

    /// True when `heard` is the same command as `phrase` and has no other word.
    /// `loosely` lets each word differ by one letter ("סייף הבא").
    public static func isOnlyCommand(_ heard: String, like phrase: String, loosely: Bool = false) -> Bool {
        let a = words(in: heard[...]), b = words(in: phrase[...])
        if loosely, a.count == b.count, !a.isEmpty, zip(a, b).allSatisfy({ distance($0.word, $1.word) <= 1 }) { return true }
        guard let x = phraseLength(a, at: 0, in: heard), let y = phraseLength(b, at: 0, in: phrase) else { return false }
        return x.count == a.count && x.command == y.command
    }

    public static func strip(_ text: String) -> String {
        text.contains { $0 == mark || $0 == shortPauseMark } ? text.filter { $0 != mark && $0 != shortPauseMark } : text
    }

    /// Settles the short-pause marks. People who read a list quickly pause briefly around every command, and a
    /// list start with a next item and an end, or with two next items, is not something a normal sentence contains.
    /// Anything less stays as spoken.
    static func settled(_ marked: String) -> String {
        guard marked.contains(shortPauseMark) else { return marked }
        var cues = [(at: String.Index, command: Command?, endsBare: Bool)]()
        for at in marked.indices where marked[at] == mark || marked[at] == shortPauseMark {
            let rest = marked[marked.index(after: at)...], piece = String(rest.prefix { $0 != mark && $0 != shortPauseMark })
            let all = words(in: piece[...]), hit = phraseLength(all, at: 0, in: piece)
            cues.append((at, hit?.command, hit?.count == all.count))
        }
        var real = Set<String.Index>(), i = 0
        while i < cues.count {
            guard cues[i].command == .listStart else { i += 1; continue }
            var end = cues[(i + 1)...].firstIndex { $0.command == .listEnd || $0.command == .listStart } ?? cues.count
            let closed = end < cues.count && cues[end].command == .listEnd
            let items = cues[i..<end].filter { $0.command == .nextItem }.count
            if items > 1 || (items == 1 && closed) {
                if closed {
                    end += 1
                    // "End of list, new line" is one gesture.
                    while end < cues.count, cues[end - 1].endsBare, cues[end].command == .line || cues[end].command == .paragraph { end += 1 }
                }
                real.formUnion(cues[i..<end].map(\.at))
            }
            i = max(i + 1, end)
        }
        var out = ""
        for at in marked.indices {
            if marked[at] != shortPauseMark { out.append(marked[at]) } else if real.contains(at) { out.append(mark) }
        }
        return out
    }

    /// Inside a list with a confirmed start and next item, the same "next item" said in one breath is an item too.
    static func withEveryItem(_ marked: String) -> String {
        var out = marked, from = marked.startIndex
        while let start = out[from...].firstIndex(of: mark) {
            from = out.index(after: start)
            guard cue(out, after: start) == .listStart else { continue }
            var end = out.endIndex, items = 0, at = from
            while let next = out[at...].firstIndex(of: mark) {
                let command = cue(out, after: next)
                if command == .listEnd || command == .listStart { end = next; break }
                if command == .nextItem { items += 1 }
                at = out.index(after: next)
            }
            guard items > 0 else { continue }
            let body = String(out[from..<end])
            var full = body
            for hit in candidates(in: body).reversed() where cue(body, at: hit.lowerBound) == .nextItem {
                if hit.lowerBound > body.startIndex, body[body.index(before: hit.lowerBound)] == mark { continue }
                full.insert(mark, at: hit.lowerBound)
            }
            let head = String(out[..<from]) + full, tail = String(out[end...])
            out = head + tail
            from = out.index(out.startIndex, offsetBy: head.count)
        }
        return out
    }

    private static func cue(_ text: String, after mark: String.Index) -> Command? { cue(text, at: text.index(after: mark)) }
    private static func cue(_ text: String, at start: String.Index) -> Command? {
        let piece = String(text[start...].prefix { $0 != mark })
        return phraseLength(words(in: piece[...]), at: 0, in: piece)?.command
    }

    private enum Part { case text(String), command(Command) }

    /// Formats a marked transcript, or returns nil when nothing applies and it should stay as spoken.
    /// `protected` holds the user's own dictionary and snippet phrases, which win over a command.
    public static func format(_ marked: String, protected: [String] = [], clean: (String, _ isLast: Bool) -> String) -> String? {
        let marked = withEveryItem(settled(marked))
        guard marked.contains(mark) else { return nil }
        let own = protected.map { words(in: $0[...]).map(\.word) }.filter { !$0.isEmpty }
        func hasText(_ s: String) -> Bool { s.contains { $0.isLetter || $0.isNumber } }

        let pieces = marked.split(separator: mark, omittingEmptySubsequences: false).map(String.init)
        var cues = [(command: Command, spoken: String, after: String)](), lead = pieces[0]
        for text in pieces.dropFirst() {
            let all = words(in: text[...])
            if let hit = phraseLength(all, at: 0, in: text), !own.contains(all.prefix(hit.count).map(\.word)) {
                let end = all[hit.count - 1].range.upperBound
                // The pause check allows one phrase, so an unmarked copy right after it is an echo.
                var next = hit.count, rest = end
                while let echo = phraseLength(all, at: next, in: text), echo.command == hit.command {
                    next += echo.count
                    rest = all[next - 1].range.upperBound
                }
                cues.append((hit.command, String(text[..<end]), String(text[rest...])))
            } else if cues.isEmpty { lead += text } else { cues[cues.count - 1].after += text }
        }

        // Item and end cues mean something only inside a list, and a list needs at least one item.
        // A cue without a meaning here stays in the text as spoken.
        var parts = [Part.text(lead)], inList = false
        for (i, cue) in cues.enumerated() {
            let applies: Bool
            switch cue.command {
            case .line, .paragraph: applies = true
            case .nextItem: applies = inList
            case .listEnd: applies = inList; inList = false
            case .listStart:
                let end = cues[i...].firstIndex { $0.command == .listEnd } ?? cues.count
                applies = !inList && cues[i..<end].contains { hasText($0.after) }
                inList = inList || applies
            }
            if applies {
                parts += [.command(cue.command), .text(cue.after)]
            } else if case .text(let s)? = parts.last {
                parts[parts.count - 1] = .text(s + cue.spoken + cue.after)
            }
        }
        guard parts.count > 1 else { return nil }

        let lastText = parts.lastIndex { if case .text(let s) = $0 { return hasText(s) }; return false }
        var out = "", gap = "", item = 0, itemOpen = false
        inList = false
        for (i, part) in parts.enumerated() {
            switch part {
            case .command(.line): gap = gap.count < 2 ? gap + "\n" : gap
            case .command(.paragraph): gap = "\n\n"
            case .command(.listStart): inList = true; item = 1; itemOpen = true; if gap.isEmpty { gap = "\n" }
            case .command(.nextItem): if !itemOpen { item += 1; itemOpen = true }; gap = "\n"
            case .command(.listEnd): inList = false; itemOpen = false; gap = "\n"
            case .text(let raw):
                guard hasText(raw) else { continue }
                var s = raw
                if i > 0 { s = String(s.drop { $0.isWhitespace || ".,;:!?…-–—".contains($0) }) }
                s = clean(s, i == lastText && !inList).trimmingCharacters(in: .whitespacesAndNewlines)
                if i < parts.count - 1 { while let c = s.last, ",;-–— ".contains(c) { s.removeLast() } }
                guard !s.isEmpty else { continue }
                if !out.isEmpty { out += gap }
                gap = ""
                if inList && itemOpen { out += "\(item). "; itemOpen = false }
                out += s
            }
        }
        return out.isEmpty ? nil : out
    }
}
