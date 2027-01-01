import Foundation
import JustDaberCore

/// Used only by explicit review. Similar spelling is not permission to change a name.
public enum TerminologyReview {
    private static let protectedNames: NSRegularExpression = {
        let forms = Vocabulary.terms.flatMap { [$0.name, $0.english, $0.russian] } +
            Vocabulary.brands.map(\.writtenForm)
        let terms = Set(forms).sorted { $0.count > $1.count }
            .map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
        return try! NSRegularExpression(
            pattern: #"(?<![\p{L}\p{N}_])(?:ו?[בהכלמש]|ו)?("# + terms + #")(?![\p{L}\p{N}_])"#,
            options: .caseInsensitive)
    }()

    public static func terms(in text: String) -> [String] {
        let ns = text as NSString
        return protectedNames.matches(in: text, range: NSRange(location: 0, length: ns.length))
            .map { ns.substring(with: $0.range(at: 1)) }
    }

    /// True when every known term of the source appears in the candidate, in the same order.
    /// An immediate stutter ("DNA DNA") counts once.
    public static func keepsTerms(of source: String, in candidate: String) -> Bool {
        var needed = [String]()
        for term in terms(in: source).map({ $0.lowercased() }) where term != needed.last { needed.append(term) }
        var next = 0
        for term in terms(in: candidate) where next < needed.count && term.lowercased() == needed[next] { next += 1 }
        return next == needed.count
    }

    /// A misheard word may become a known term only when both sound the same (מתווזה → מיטוזה).
    static func repairsTerm(_ source: String, to candidate: String) -> Bool {
        let key = soundKey(source)
        return key.count >= 3 && key == soundKey(candidate) && terms(in: source).isEmpty && terms(in: candidate).count == 1
    }

    public struct Option: Sendable {
        public let label: String
        public let text: String
    }

    /// One-off, contextual alternatives for review, never a change to the ASR output.
    public static func option(in text: String, settings: AppSettings) -> Option? {
        guard text.count <= 900, !text.contains("://"), !text.contains("@"), !text.contains("\u{60}"),
              !DictationOutput.containsArabic(text) else { return nil }
        if settings.vocabulary.brands, let edited = possibleWhatsApp(in: text, dictionary: settings.dictionary) {
            return Option(label: "WhatsApp", text: edited)
        }
        guard settings.vocabulary.biology else { return nil }
        var labels = [String]()
        var edited = text
        replaceAbbreviations(in: &edited, original: text, labels: &labels, dictionary: settings.dictionary)
        replaceSoundAlikes(in: &edited, labels: &labels, dictionary: settings.dictionary)
        return labels.isEmpty ? nil : Option(label: labels.joined(separator: " / "), text: edited)
    }

    private static func allows(_ target: String, from source: String, _ dictionary: [DictionaryEntry]) -> Bool {
        !dictionary.contains { entry in
            entry.spokenForms.contains { $0.caseInsensitiveCompare(source) == .orderedSame } || entry.writtenForm == source ||
                (entry.writtenForm == target && (!entry.isEnabled || entry.isPromptHintOnly))
        }
    }

    // Spelled-out letters that Whisper hears wrong. Ambiguous on their own, so each needs a clue.
    private static let abbreviations: [(NSRegularExpression, String, String)] = [
        ("ETP|A\\. ?T\\. ?P\\.?", "ATP", #"תא(?![\p{L}])|מיטוכונדר|גליקוליזה|אנרגיה|ADP"#),
        ("D[. ]{1,2}N[. ]{1,2}[AI](?:\\.(?=[ ]))?", "DNA", #"R[. ]{0,2}N|RNA|שעתוק|כרומוזומ|גרעין|גנטי"#),
        ("R[. ]{1,2}N[. ]{1,2}[AI](?:\\.(?=[ ]))?|R&I|rני", "RNA", #"D[. ]{0,2}N|DNA|שעתוק|ריבוזומ?|שליח|גרעין"#)
    ].map { pattern, target, clue in
        (try! NSRegularExpression(pattern: #"(?<![\p{L}\p{N}_])([בלמוהכש]?)(-?)("# + pattern + #")(?![\p{L}\p{N}_])"#), target, clue)
    }

    private static func replaceAbbreviations(in edited: inout String, original: String, labels: inout [String],
                                             dictionary: [DictionaryEntry]) {
        for (regex, target, clue) in abbreviations where original.range(of: clue, options: .regularExpression) != nil {
            let ns = edited as NSString
            let hits = regex.matches(in: edited, range: NSRange(location: 0, length: ns.length))
            guard hits.count == 1, let match = hits.first,
                  allows(target, from: ns.substring(with: match.range(at: 3)), dictionary) else { continue }
            let prefix = ns.substring(with: match.range(at: 1))
            edited = ns.replacingCharacters(in: match.range, with: prefix + (prefix.isEmpty ? "" : "-") + target)
            labels.append(target)
        }
    }

    /// Consonants only, with letters that sound alike folded together: מתווזה and מיטוזה share a
    /// key, while מיוזה does not.
    static func soundKey(_ word: String) -> String {
        String(word.compactMap { c -> Character? in
            switch c {
            case "א", "ה", "ו", "י", "ע", "'", "׳", " ": return nil
            case "ט": return "ת"
            case "ק", "ח", "ך": return "כ"
            case "ם": return "מ"
            case "ן": return "נ"
            case "ף": return "פ"
            case "ץ": return "צ"
            default: return c
            }
        })
    }

    private static let soundTerms: [(name: String, key: String)] = {
        let all = Vocabulary.terms.filter { term in
            term.name.allSatisfy { ("א"..."ת").contains($0) || $0 == "'" }
        }.map { (name: $0.name, key: soundKey($0.name)) }.filter { $0.key.count >= 3 && $0.name.count >= 5 }
        let counts = Dictionary(grouping: all, by: \.key)
        return all.filter { counts[$0.key]?.count == 1 }
    }()

    private static let hebrewWords = try! NSRegularExpression(pattern: #"[א-ת'׳]+"#)

    /// A misheard term is offered only next to another known term, or when it was split into pieces of
    /// a long term. One or two words are compared, with at most one attached prefix letter.
    private static func replaceSoundAlikes(in edited: inout String, labels: inout [String], dictionary: [DictionaryEntry]) {
        let ns = edited as NSString
        let words = hebrewWords.matches(in: edited, range: NSRange(location: 0, length: ns.length)).map(\.range)
        let hasContext = !terms(in: edited).isEmpty || edited.range(of: studyClue, options: .regularExpression) != nil
        guard hasContext else { return }
        var changes = [(range: NSRange, text: String, name: String)]()
        var i = 0
        while i < words.count {
            var found = false
            for n in [2, 1] where i + n <= words.count && !found {
                let range = NSUnionRange(words[i], words[i + n - 1])
                let source = ns.substring(with: range)
                guard n == 1 || ns.substring(with: NSRange(location: NSMaxRange(words[i]), length: words[i + 1].location - NSMaxRange(words[i]))) == " ",
                      terms(in: source).isEmpty else { continue }
                for prefix in ["", String(source.prefix(1))] {
                    guard prefix.isEmpty || "בהוכלמש".contains(prefix) else { continue }
                    let body = String(source.dropFirst(prefix.count))
                    let key = soundKey(body)
                    guard key.count >= 3, let term = soundTerms.first(where: { matches(key, $0.key) }),
                          abs(body.count - term.name.count) <= 3,
                          allows(term.name, from: body, dictionary) else { continue }
                    changes.append((range, prefix + term.name, term.name))
                    found = true
                    i += n
                    break
                }
            }
            if !found { i += 1 }
        }
        guard !changes.isEmpty, changes.count <= 3 else { return }
        for change in changes.reversed() {
            edited = (edited as NSString).replacingCharacters(in: change.range, with: change.text)
        }
        labels += changes.map(\.name)
    }

    private static let studyClue = #"(?<![\p{L}])ו?[בהלמכש]?(?:תא|תאים|כרומוזומים|גנים|חלבון|חלבונים|אברון|אברונים|כליה|כליות|עצב|עצבים|ביולוגיה)(?![\p{L}])"#

    private static func matches(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        // One different sound is allowed only in a long term, such as מיטוכון בריאה.
        guard a.count == b.count, a.count >= 6 else { return false }
        return zip(a, b).filter { $0 != $1 }.count == 1
    }

    /// Narrow pattern seen in local tests. Requires explicit confirmation in Smart Check.
    private static let possibleChat = try! NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}])(?:שלחתי|שלחת|שלחנו|תשלח|תשלחי|אשלח|קיבלתי|כתבתי)(?:[ \t]+[\p{L}'׳]{1,18}){0,6}[ \t]+(בווצעה|בווצעת|בוותסאה|בבצעת)(?=$|[\s,.;!?])"#)

    public static func possibleWhatsApp(in text: String, dictionary: [DictionaryEntry]) -> String? {
        guard text.count <= 900, !text.contains("://"), !text.contains("@"), !text.contains("\u{60}"),
              !text.localizedCaseInsensitiveContains("WhatsApp"), !DictationOutput.containsArabic(text) else { return nil }
        let ns = text as NSString
        let hits = possibleChat.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard hits.count == 1, let hit = hits.first else { return nil }
        let original = ns.substring(with: hit.range(at: 1))
        guard allows("WhatsApp", from: original, dictionary),
              allows("WhatsApp", from: String(original.dropFirst()), dictionary) else { return nil }
        return ns.replacingCharacters(in: hit.range(at: 1), with: "ב-WhatsApp")
    }
}
