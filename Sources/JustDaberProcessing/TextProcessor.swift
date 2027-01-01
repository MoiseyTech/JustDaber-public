import Foundation
import JustDaberCore

/// Deterministic local text post-processor per §8 & B15:
/// 1. Protects URLs, emails, version numbers (`v2.1`), decimals/times (`3.14`, `14:30`), and code tokens (`C++`).
/// 2. Applies approved whole-phrase Personal Dictionary rules (longest match first, single-pass so rules never chain-loop per F01).
/// 3. Cleans spacing and natural punctuation without altering scripts (Hebrew/Cyrillic/Latin) or logical RTL/LTR order.
public struct LocalTextProcessor: TextProcessingProvider, Sendable {

    private static let protectedPatterns: [NSRegularExpression] = {
        let patterns = [
            #"\x60[^\x60\n]+\x60"#,
            #"https?://[^\s]+"#,
            #"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#,
            // Lowercase ending only, so "done.Next" is still separated into two sentences.
            #"(?<![A-Za-z0-9.-])[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[a-z]{2,}(?![A-Za-z0-9])(?:/[^\s]*)?"#,
            #"\bv?\d+(?:\.\d+)+\b"#,
            #"\b\d{1,2}:\d{2}(?::\d{2})?\b"#,
            #"\b[A-Za-z]+\+\+|C#"#,
            #"\+?\d[\d\-\s]{6,}\d"#
        ]
        return patterns.compactMap { try? NSRegularExpression(pattern: $0, options: []) }
    }()

    private static let clockHalf = try! NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}])((?:ב|ל|מ|ה)שעה)(\s+)([01]?[0-9]|2[0-3])\.5(?=\s|$|[!?,;:]|\.(?:\s|$))"#)

    public init() {}

    private static let repeatedSound = try! NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}])(א?([\p{L}])\2{2,})(?:[\s,.]+א?\2{3,})+(?![\p{L}\p{N}])"#, options: .caseInsensitive)
    private static let hebrewEh = try! NSRegularExpression(pattern: #"(?<![\p{L}\p{N}])אה{2,}(?![\p{L}\p{N}"״])"#)

    /// "ו" or "ש" and then a pause: the model leaves the letter alone, sometimes with a full stop. A letter after such a word
    /// ("סעיף ו"), or in a list of letters, is a name and stays.
    private static let loneLetter = try! NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}"'׳״])(?!(?:[ובהלמכש]{0,2}(?:סעיף|פרק|שאלה|תשובה|תרגיל|כיתה|כתה|קומה|אות|חלק|יום|ימי|קבוצה|נספח|שורה|טור|טבלה|בניין|רמה|אפשרות|מקטע))[,]?\s)([\p{L}\p{N}"'׳״-]{2,}[,?]?) ([וש])[-.]? (?=[א-ת]{2})(?!ו?או )"#)
    private static let restarted = try! NSRegularExpression(pattern: #"(?<![\p{L}\p{N}])([א-ת]{2,}) ה,? \1 "#)

    static func joinLoneLetters(_ text: String) -> String {
        var out = restarted.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "$1 ")
        for m in loneLetter.matches(in: out, range: NSRange(out.startIndex..., in: out)).reversed() {
            guard let all = Range(m.range, in: out), let before = Range(m.range(at: 1), in: out), let letter = Range(m.range(at: 2), in: out) else { continue }
            let next = out[all.upperBound], own = out[letter]
            // "ש ותגיד" is two sentences that met, not one word.
            if next == "ו" && own == "ש" { continue }
            out.replaceSubrange(all, with: out[before] + " " + (String(next) == own ? "" : own))
        }
        return out
    }

    /// "בשעה 430", "בשעה 14.00", "в 16.30": only after the word for a time, and only for minutes that people say.
    private static let hebrewTime = try! NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}])((?:ב|ל|מ|ה)שעה) ([01]?[0-9]|2[0-3])\.?([0-5][05])(?![\p{N}:%]|[.,]\d| ?(?:קילו|ק"מ|קמ|מטר|אנשים|שקל|אחוז))"#)
    private static let russianTime = try! NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}])([вк]) ([01]?[0-9]|2[0-3])\.([0-5][05])(?![\p{N}:%]|[.,]\d| ?(?:раз|процент|метр|кило|тысяч|миллион|рубл|доллар))"#, options: .caseInsensitive)

    static func writeTimes(_ text: String, _ language: DictationLanguageMode) -> String {
        var out = text
        if language == .hebrew || language == .mixed {
            out = hebrewTime.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "$1 $2:$3")
        }
        if language == .russian || language == .mixed {
            out = russianTime.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "$1 $2:$3")
        }
        return out
    }

    /// A sound drawn out while thinking is written once, and "אההה" as "אה".
    static func shortHesitations(_ text: String) -> String {
        let once = repeatedSound.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "$1")
        return hebrewEh.stringByReplacingMatches(in: once, range: NSRange(once.startIndex..., in: once), withTemplate: "אה")
    }

    public func process(
        rawText: String,
        language: DictationLanguageMode,
        dictionary: [DictionaryEntry],
        naturalPunctuation: Bool,
        forceTrailingPeriod: Bool,
        stripTrailingPeriodOnShortMessage: Bool = false,
        snippetsEnabled: Bool = false,
        snippets: [SnippetEntry] = [],
        vocabulary: VocabularyPreferences = .init()
    ) -> (processed: String, appliedRules: [String]) {
        // Whisper sometimes writes invisible marks that force a direction and never ends them, or half of a letter.
        var text = String(String.UnicodeScalarView(rawText.unicodeScalars.filter { !(0x202A...0x202E).contains($0.value) && $0 != "\u{FFFD}" }))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return ("", []) }
        text = Self.shortHesitations(text)

        // 0. Voice Snippets (§14.2 #6, F07): evaluated ONCE directly against raw transcript before dictionary/punctuation.
        // If matched, returns expanded literal text immediately without further mutation or recursive command loops!
        if snippetsEnabled && !snippets.isEmpty {
            let expanded = SnippetExpander.expandIfMatched(rawText: text, snippets: snippets, dictionary: dictionary)
            if expanded.didExpand {
                return (expanded.text, ["snippet:expanded"])
            }
        }

        var appliedRules: [String] = []

        // Convert a decimal half only in an explicit Hebrew clock expression. Never infer AM/PM.
        if naturalPunctuation && (language == .hebrew || language == .mixed) &&
            text.contains(".5") && text.contains("שעה") {
            let updated = Self.clockHalf.stringByReplacingMatches(in: text,
                range: NSRange(text.startIndex..., in: text), withTemplate: "$1$2$3:30")
            if updated != text { appliedRules.append("time:halfHour") }
            text = updated
        }

        if naturalPunctuation {
            if language == .hebrew || language == .mixed { text = Self.joinLoneLetters(text) }
            text = Self.writeTimes(text, language)
        }

        // 1. Protect technical spans, URLs, emails, versions, times, phone numbers (§8, B15).
        var placeholders: [(token: String, original: String)] = []
        text = protectTechnicalSpans(in: text, placeholders: &placeholders)

        // 2. Single-pass longest-match-first approved dictionary replacement (§8, F01).
        let activeReplacements = dictionary.filter { $0.isEnabled && !$0.isPromptHintOnly && !$0.writtenForm.isEmpty }
        var builtIn = [DictionaryEntry]()
        if naturalPunctuation && (vocabulary.brands || vocabulary.biology) {
            let personal = Set(dictionary.flatMap(\.spokenForms).map { $0.lowercased() })
            let canonical = Set(dictionary.filter { !$0.isEnabled || $0.isPromptHintOnly }.map { $0.writtenForm.lowercased() })
            let lower = text.lowercased()
            let rules = (vocabulary.brands ? Vocabulary.brands : []) + (vocabulary.biology ? Vocabulary.studyRules : [])
            for var item in rules where !canonical.contains(item.writtenForm.lowercased()) {
                item.spokenForms.removeAll {
                    let key = $0.lowercased()
                    return personal.contains(key) || !lower.contains(key)
                }
                if !item.spokenForms.isEmpty { builtIn.append(item) }
            }
        }
        if !activeReplacements.isEmpty || !builtIn.isEmpty {
            text = applyDictionarySinglePass(to: text, personal: activeReplacements, builtIn: builtIn, appliedRules: &appliedRules)
        }

        // 3. Natural punctuation & spacing cleanup (§8).
        if naturalPunctuation {
            text = normalizeSpacingAndPunctuation(text, forceTrailingPeriod: forceTrailingPeriod)
            appliedRules.append("punctuation:natural")
        } else {
            // Even in verbatim mode, collapse accidental multi-spaces from segment concatenation.
            text = text.replacingOccurrences(of: #"[ \t]{2,}"#, with: " ", options: .regularExpression)
        }

        // Optional per-app chat rule (§14.2 #3): strip trailing period on a short single-sentence message
        // (while keeping ?, !, ..., protected technical versions like v2.1, and multi-sentence paragraphs intact!).
        if stripTrailingPeriodOnShortMessage {
            text = Self.stripTrailingPeriodIfShortSingleSentence(text)
        }

        // 4. Restore protected technical spans in exact original form.
        for item in placeholders.reversed() {
            text = text.replacingOccurrences(of: item.token, with: item.original)
        }

        return (text.trimmingCharacters(in: .whitespacesAndNewlines), appliedRules)
    }

    private func protectTechnicalSpans(in input: String, placeholders: inout [(token: String, original: String)]) -> String {
        var working = input
        var counter = 0

        for regex in Self.protectedPatterns {
            let ns = working as NSString
            let matches = regex.matches(in: working, options: [], range: NSRange(location: 0, length: ns.length))
            guard !matches.isEmpty else { continue }

            for match in matches.reversed() {
                let original = ns.substring(with: match.range)
                if original.contains("⟦JDPROT_") { continue }
                let token = "⟦JDPROT_\(counter)⟧"
                counter += 1
                placeholders.append((token: token, original: original))
                working = (working as NSString).replacingCharacters(in: match.range, with: token)
            }
        }
        return working
    }

    private func applyDictionarySinglePass(
        to input: String,
        personal: [DictionaryEntry],
        builtIn: [DictionaryEntry],
        appliedRules: inout [String]
    ) -> String {
        struct CompiledPhrase {
            let spoken: String
            let written: String
            let regex: NSRegularExpression
            let capturesHebrewPrefix: Bool
            let isPersonal: Bool
        }

        // Flatten and sort spoken forms longest-first (§8: "להעדיף את ההתאמה הארוכה ביותר בגבולות מילים, בלי שרשרת החלפות").
        var phrases: [CompiledPhrase] = []
        for (entry, isPersonal) in personal.map({ ($0, true) }) + builtIn.map({ ($0, false) }) {
            let writtenStartsLatin = entry.writtenForm.unicodeScalars.first.map {
                CharacterSet.letters.contains($0) && $0.isASCII
            } ?? false
            // Built-in Hebrew terms may carry a prefix. A personal Hebrew rule keeps matching
            // only the exact form the user approved, as before.
            let useHebPrefix = entry.allowHebrewPrefixes && (writtenStartsLatin || !isPersonal)

            for rawSpoken in entry.spokenForms {
                let spoken = rawSpoken.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !spoken.isEmpty, input.range(of: spoken, options: .caseInsensitive) != nil else { continue }
                let escaped = NSRegularExpression.escapedPattern(for: spoken)
                // Explicit Hebrew preposition prefix rule (§8: "תחיליות בעברית יטופלו רק בכלל מפורש"):
                // e.g. "לגיט האב" -> "ל-GitHub", while bare "גיט האב" -> "GitHub".
                let pattern: String
                if useHebPrefix {
                    pattern = "(?<![\\p{L}\\p{N}])(ו?[בהכלמש]|ו)?\(escaped)(?![\\p{L}\\p{N}])"
                } else {
                    pattern = "(?<![\\p{L}\\p{N}])\(escaped)(?![\\p{L}\\p{N}])"
                }
                if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                    phrases.append(CompiledPhrase(
                        spoken: spoken,
                        written: entry.writtenForm,
                        regex: regex,
                        capturesHebrewPrefix: useHebPrefix,
                        isPersonal: isPersonal
                    ))
                }
            }
        }

        // Personal rules claim their words first, then the longest match wins.
        phrases.sort { $0.isPersonal == $1.isPersonal ? $0.spoken.count > $1.spoken.count : $0.isPersonal }
        guard !phrases.isEmpty else { return input }

        // Find non-overlapping matches across original text so replacements NEVER trigger chained replacements (F01!).
        let ns = input as NSString
        var acceptedMatches: [(range: NSRange, replacement: String, spoken: String)] = []

        for phrase in phrases {
            let matches = phrase.regex.matches(in: input, options: [], range: NSRange(location: 0, length: ns.length))
            for m in matches {
                let overlaps = acceptedMatches.contains { existing in
                    NSIntersectionRange(existing.range, m.range).length > 0
                }
                if !overlaps {
                    var rep = phrase.written
                    if phrase.capturesHebrewPrefix && m.numberOfRanges > 1 {
                        let prefixRange = m.range(at: 1)
                        if prefixRange.location != NSNotFound && prefixRange.length > 0 {
                            let hebPrefix = ns.substring(with: prefixRange)
                            let joiner = phrase.written.first?.isASCII == true ? "-" : ""
                            rep = hebPrefix + joiner + phrase.written
                        }
                    }
                    acceptedMatches.append((range: m.range, replacement: rep, spoken: phrase.spoken))
                }
            }
        }

        guard !acceptedMatches.isEmpty else { return input }
        acceptedMatches.sort { $0.range.location > $1.range.location }

        var mutable = input as NSString
        for match in acceptedMatches {
            mutable = mutable.replacingCharacters(in: match.range, with: match.replacement) as NSString
            appliedRules.append("dict:\(match.spoken)->\(match.replacement)")
        }
        return mutable as String
    }

    private func normalizeSpacingAndPunctuation(_ input: String, forceTrailingPeriod: Bool) -> String {
        var s = input
        // Whisper can continue the hint list with a comma before the first word.
        if s.first == "," { s = String(s.drop { $0 == "," || $0.isWhitespace }) }

        // Collapse multiple horizontal spaces
        s = s.replacingOccurrences(of: #"[ \t]{2,}"#, with: " ", options: .regularExpression)

        // Remove space before closing punctuation (, . ? ! ; :)
        s = s.replacingOccurrences(of: #"\s+([,\.\?!;:])"#, with: "$1", options: .regularExpression)

        // Collapse accidental duplicate commas, period+comma seam (".,"), or duplicate single periods (preserve ellipsis "...")
        s = s.replacingOccurrences(of: #"([\.!\?]),+"#, with: "$1", options: .regularExpression)
        s = s.replacingOccurrences(of: #",{2,}"#, with: ",", options: .regularExpression)
        s = s.replacingOccurrences(of: #"(?<!\.)\.{2}(?!\.)"#, with: ".", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\?{2,}"#, with: "?", options: .regularExpression)
        s = s.replacingOccurrences(of: #"!{2,}"#, with: "!", options: .regularExpression)

        // Ensure a space after punctuation when followed immediately by a letter (any script)
        s = s.replacingOccurrences(of: #"([,\.\?!;:])([\p{L}])"#, with: "$1 $2", options: .regularExpression)

        s = s.trimmingCharacters(in: .whitespacesAndNewlines)

        if forceTrailingPeriod, let last = s.last, !".?!,:;…".contains(last) {
            s.append(".")
        }
        return s
    }

    private static func stripTrailingPeriodIfShortSingleSentence(_ input: String) -> String {
        guard input.hasSuffix("."), !input.hasSuffix("..") else { return input }
        let withoutTrailingDot = String(input.dropLast())
        // Keep period if this is a multi-sentence paragraph (contains an earlier `. `, `? `, `! `, or newline)
        if withoutTrailingDot.contains("\n")
            || withoutTrailingDot.contains(". ")
            || withoutTrailingDot.contains("? ")
            || withoutTrailingDot.contains("! ") {
            return input
        }
        return withoutTrailingDot.trimmingCharacters(in: .whitespaces)
    }
}
