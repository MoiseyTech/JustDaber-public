import Foundation
import JustDaberCore

public struct CleanedModelOutput: Sendable, Equatable {
    public let text: String
    public let isSuspicious: Bool
    public let suspicionReason: String?

    public init(text: String, isSuspicious: Bool = false, suspicionReason: String? = nil) {
        self.text = text
        self.isSuspicious = isSuspicious
        self.suspicionReason = suspicionReason
    }
}

public struct FactGuardReport: Sendable, Equatable {
    public let passed: Bool
    public let violations: [String]

    public init(passed: Bool, violations: [String] = []) {
        self.passed = passed
        self.violations = violations
    }

    /// Honest English status message clearly stating which automated checks ran without overpromising perfection.
    public var summaryMessage: String {
        if passed {
            return "Automated checks passed (numbers, times, links, negations, and key words) — please review before applying."
        }
        return "Review needed: \(violations.joined(separator: "; ")). Original text kept by default."
    }
}

/// Deterministic, sub-millisecond safety guard & output sanitizer for Offline AI Polish (§19).
/// - Cleans Qwen3 / DictaLM reasoning blocks (`<think>`, `<thinking>`, multiline, multiple blocks, truncated tags,
///   leading `Think:`/`Thought:` preambles) while respecting technical user input that literally contains such tags.
/// - Verifies numbers, times & their action-word associations, URLs/emails, HE/EN/RU negations,
///   dictionary terms (with Hebrew prefixes), and substantive word/name substitutions (including Hebrew names).
public enum FactGuardValidator {

    /// Backward-compatible single-string cleaning helper.
    public static func cleanModelOutput(_ raw: String, original: String = "") -> String {
        cleanModelOutputDetailed(raw, original: original).text
    }

    /// Thoroughly isolates the final answer from model reasoning traces (`<think>`, `<thinking>`, `Think:`, `Thought:`)
    /// without corrupting legitimate user text that itself mentions those words or technical tags.
    public static func cleanModelOutputDetailed(_ raw: String, original: String = "") -> CleanedModelOutput {
        let origLower = original.lowercased()
        let origHasThinkTag = origLower.contains("<think>") || origLower.contains("</think>")
            || origLower.contains("<thinking>") || origLower.contains("</thinking>")
        let origStartsWithThinkLabel = matchesFirstLineThinkLabel(original)

        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)

        // 1. Strip closed <think>...</think> and <thinking>...</thinking> blocks (multiline, multiple blocks, case-insensitive)
        //    ONLY if the user's original text did not literally contain those tags.
        if !origHasThinkTag {
            if let closedRegex = try? NSRegularExpression(
                pattern: #"<think(?:ing)?>[\s\S]*?</think(?:ing)?>"#,
                options: [.caseInsensitive]
            ) {
                let range = NSRange(text.startIndex..., in: text)
                text = closedRegex.stringByReplacingMatches(in: text, range: range, withTemplate: "")
            }

            // 2. Handle truncated / unclosed <think> or <thinking> tags.
            if let openRegex = try? NSRegularExpression(pattern: #"<think(?:ing)?>"#, options: [.caseInsensitive]),
               let match = openRegex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
               let swiftRange = Range(match.range, in: text) {
                let beforeOpen = String(text[..<swiftRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                if beforeOpen.isEmpty {
                    // Model output was truncated mid-thought with zero usable answer before the tag!
                    return CleanedModelOutput(
                        text: "",
                        isSuspicious: true,
                        suspicionReason: "model output contained an unclosed reasoning block"
                    )
                }
                text = beforeOpen
            }

            // 3. Handle stray closing </think> or </thinking> where the opening tag was omitted or cut off:
            //    Everything before the last closing tag was reasoning; keep only what follows it.
            if let closeRegex = try? NSRegularExpression(pattern: #"</think(?:ing)?>"#, options: [.caseInsensitive]) {
                let allCloses = closeRegex.matches(in: text, range: NSRange(text.startIndex..., in: text))
                if let lastClose = allCloses.last, let swiftRange = Range(lastClose.range, in: text) {
                    let afterClose = String(text[swiftRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if afterClose.isEmpty {
                        return CleanedModelOutput(
                            text: "",
                            isSuspicious: true,
                            suspicionReason: "model output ended inside a reasoning tag"
                        )
                    }
                    text = afterClose
                }
            }
        }

        text = text.trimmingCharacters(in: .whitespacesAndNewlines)

        // The Hebrew model sometimes announces the result ("הנה התמלול המתוקן:") on its own line.
        if let end = text.firstIndex(of: "\n") {
            let first = text[..<end].trimmingCharacters(in: .whitespaces)
            let rest = text[end...].trimmingCharacters(in: .whitespacesAndNewlines)
            if first.hasSuffix(":"), first.count <= 40, !rest.isEmpty,
               ["הנה", "להלן", "התמלול המתוקן", "תמלול מתוקן"].contains(where: { first.hasPrefix($0) }),
               first.contains("תמלול") || first.contains("הטקסט"), !original.contains(first) {
                text = rest
            }
        }

        // 4. Strip leading chain-of-thought preamble lines like "Think: ..." / "Thought: ..." / "Reasoning: ..."
        //    ONLY when the original did NOT start with such a label, and ONLY at the top of the response.
        if !origStartsWithThinkLabel {
            let lines = text.components(separatedBy: .newlines)
            if lines.count >= 2, matchesFirstLineThinkLabel(lines[0]) {
                var idx = 0
                while idx < lines.count {
                    let line = lines[idx].trimmingCharacters(in: .whitespaces)
                    if line.isEmpty || matchesFirstLineThinkLabel(line) {
                        idx += 1
                    } else {
                        break
                    }
                }
                // Also handle "Answer:" / "Output:" / "Result:" separator right after a Think/Thought block
                if idx < lines.count {
                    var remainder = lines[idx...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                    if let ansPrefix = try? NSRegularExpression(pattern: #"^(?:Answer|Output|Result|Edited|Polished)\s*:\s*"#, options: [.caseInsensitive]) {
                        let r = NSRange(remainder.startIndex..., in: remainder)
                        remainder = ansPrefix.stringByReplacingMatches(in: remainder, range: r, withTemplate: "")
                    }
                    text = remainder.trimmingCharacters(in: .whitespacesAndNewlines)
                } else {
                    return CleanedModelOutput(
                        text: "",
                        isSuspicious: true,
                        suspicionReason: "model output contained only reasoning text"
                    )
                }
            } else if lines.count == 1, matchesFirstLineThinkLabel(lines[0]) {
                return CleanedModelOutput(
                    text: "",
                    isSuspicious: true,
                    suspicionReason: "model output contained only a reasoning line"
                )
            }
        }

        // 5. Strip accidental markdown code fences if original had no fences
        if !original.contains("```"), text.hasPrefix("```") && text.hasSuffix("```") && text.count >= 6 {
            let lines = text.components(separatedBy: .newlines)
            if lines.count >= 3 {
                text = lines.dropFirst().dropLast().joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        // 6. Strip single pair of surrounding quotes if original wasn't quoted
        let origTrimmed = original.trimmingCharacters(in: .whitespacesAndNewlines)
        if !(origTrimmed.hasPrefix("\"") && origTrimmed.hasSuffix("\"")),
           text.hasPrefix("\"") && text.hasSuffix("\"") && text.count >= 2 {
            text = String(text.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // 7. Final safety check: any residual reasoning tags not present in original -> suspicious!
        if !origHasThinkTag {
            let lowerAfter = text.lowercased()
            if lowerAfter.contains("<think") || lowerAfter.contains("</think") {
                return CleanedModelOutput(
                    text: "",
                    isSuspicious: true,
                    suspicionReason: "residual reasoning markup remained in model output"
                )
            }
        }

        if text.isEmpty && !origTrimmed.isEmpty {
            return CleanedModelOutput(
                text: "",
                isSuspicious: true,
                suspicionReason: "could not isolate a clean answer from model output"
            )
        }

        return CleanedModelOutput(text: text, isSuspicious: false, suspicionReason: nil)
    }

    public static func validate(
        original: String,
        rewritten: String,
        dictionaryEntries: [DictionaryEntry] = []
    ) -> FactGuardReport {
        let orig = original.trimmingCharacters(in: .whitespacesAndNewlines)
        let cand = rewritten.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !orig.isEmpty else { return FactGuardReport(passed: true) }

        var violations: [String] = []

        if cand.isEmpty {
            return FactGuardReport(passed: false, violations: ["rewritten output was empty"])
        }

        // 0. Guard against unexpected script corruption (e.g. Arabic injected into Hebrew text)
        if !containsArabicScript(orig) && containsArabicScript(cand) {
            violations.append("unexpected non-source script characters appeared")
        }

        // 1. Times & Dates + action-word association binding (catches swapped times like 09:00 <-> 17:00!)
        let origTimes = matches(in: orig, pattern: #"\b\d{1,2}:\d{2}(?::\d{2})?\b"#)
        let candTimes = matches(in: cand, pattern: #"\b\d{1,2}:\d{2}(?::\d{2})?\b"#)
        if !multisetContainsAll(container: candTimes, required: origTimes) {
            violations.append("time value was altered or dropped")
        } else if Set(origTimes).count >= 2 && hasValueContextReassignment(original: orig, rewritten: cand, values: origTimes) {
            violations.append("time-to-action assignment changed")
        }

        // 2. Numbers (counts + context-anchor binding when 2+ distinct numbers appear)
        let origNumbers = normalizedNumbers(in: orig)
        let candNumbers = normalizedNumbers(in: cand)
        if origNumbers != candNumbers {
            violations.append("number was altered, dropped, or added")
        } else {
            let rawOrigNums = matches(in: orig, pattern: #"\d+(?:[.,]\d+)?"#)
            if Set(rawOrigNums).count >= 2 && hasValueContextReassignment(original: orig, rewritten: cand, values: rawOrigNums) {
                violations.append("number association with surrounding words changed")
            }
        }

        // 3. URLs & Emails
        let origURLs = matches(in: orig, pattern: #"(?:https?://\S+|www\.\S+|\b[\w.\-+]+@[\w.\-]+\.[A-Za-z]{2,}\b)"#)
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?()[]\"'")).lowercased() }
        let candLower = cand.lowercased()
        for url in origURLs {
            if !candLower.contains(url) {
                violations.append("URL or email ('\(url)') was altered or dropped")
                break
            }
        }

        // 4. Negations across Hebrew, English, and Russian
        let origNeg = negationCounts(in: orig)
        let candNeg = negationCounts(in: cand)
        if origNeg.hebrew != candNeg.hebrew || origNeg.english != candNeg.english || origNeg.russian != candNeg.russian {
            violations.append("negation word was altered, added, or dropped")
        }

        // 5. Proper names / Latin & Cyrillic identifiers (e.g. Emma, GitHub, Анна, v2.1)
        let origProtectedTokens = protectedNameAndIdentifierTokens(in: orig)
        for token in origProtectedTokens {
            if !candLower.contains(token.lowercased()) {
                violations.append("name or identifier ('\(token)') was altered or dropped")
                break
            }
        }

        // 6. Personal Dictionary terms (including Hebrew prefixed forms like ל-GitHub or לדניאל)
        for entry in dictionaryEntries where entry.isEnabled {
            let term = entry.writtenForm.trimmingCharacters(in: .whitespacesAndNewlines)
            guard term.count >= 2 else { continue }
            if containsTermOrHebrewPrefixed(term, in: orig) && !containsTermOrHebrewPrefixed(term, in: cand) {
                violations.append("dictionary term ('\(term)') was altered or dropped")
                break
            }
        }

        // Similar terms (mitosis / meiosis) pass a spelling check, so compare them by name.
        // Every original term must survive in order. A repaired spelling may add one.
        if !TerminologyReview.keepsTerms(of: orig, in: cand) {
            violations.append("a study term or product name changed")
        }

        // 7. Substantive word / Hebrew name substitution guard (aligned LCS diff ignoring punctuation, fillers & stutter repeats)
        if let substitution = detectSubstantiveWordSubstitution(original: orig, rewritten: cand) {
            violations.append("key word or name changed ('\(substitution.original)' → '\(substitution.rewritten)')")
        }

        // 8. Runaway expansion check (prevents hallucinated paragraphs)
        if orig.count >= 15 && cand.count > max(orig.count * 3, orig.count + 260) {
            violations.append("output expanded far beyond the original text")
        }

        return FactGuardReport(passed: violations.isEmpty, violations: violations)
    }

    // MARK: - Time & Number Context-Association Guard

    /// Checks whether multiple numeric/time values were reassigned to different surrounding actions/nouns
    /// (e.g. "להגיע ב-09:00 ולצאת ב-17:00" -> "להגיע ב-17:00 ולצאת ב-09:00").
    private static func hasValueContextReassignment(original: String, rewritten: String, values: [String]) -> Bool {
        let origTokens = contentTokensPreservingValues(in: original)
        let candTokens = contentTokensPreservingValues(in: rewritten)

        func anchorMap(in tokens: [String]) -> [String: (left: String?, right: String?)] {
            var map: [String: (left: String?, right: String?)] = [:]
            for (idx, tok) in tokens.enumerated() {
                guard let matchedVal = values.first(where: { tok == $0 || tok.hasSuffix("-\($0)") || stripSingleHebrewPrefix(tok) == $0 }) else {
                    continue
                }
                // Only anchor values that appear uniquely (avoids ambiguity when same number repeats twice)
                if map[matchedVal] != nil {
                    map[matchedVal] = (nil, nil)
                    continue
                }
                let left = nearestNonValueNeighbor(in: tokens, from: idx, step: -1, values: values)
                let right = nearestNonValueNeighbor(in: tokens, from: idx, step: 1, values: values)
                map[matchedVal] = (left, right)
            }
            return map
        }

        let origAnchors = anchorMap(in: origTokens)
        let candAnchors = anchorMap(in: candTokens)

        var mismatchCount = 0
        for val in Set(values) {
            guard let o = origAnchors[val], let c = candAnchors[val] else { continue }
            guard o.left != nil || o.right != nil else { continue }

            let leftSame = (o.left != nil && o.left == c.left)
            let rightSame = (o.right != nil && o.right == c.right)
            if !leftSame && !rightSame {
                mismatchCount += 1
            } else if o.left != nil && c.left != nil && o.left != c.left {
                // Strong signal: the verb/preposition immediately governing this time/number changed to a DIFFERENT word!
                // (e.g., "להגיע" -> "ולצאת")
                if normalizedHebrewStem(o.left!) != normalizedHebrewStem(c.left!) {
                    mismatchCount += 1
                }
            }
        }
        return mismatchCount > 0
    }

    private static func nearestNonValueNeighbor(in tokens: [String], from idx: Int, step: Int, values: [String]) -> String? {
        var i = idx + step
        var hops = 0
        while i >= 0 && i < tokens.count && hops < 3 {
            let t = tokens[i]
            let isVal = values.contains { t == $0 || t.hasSuffix("-\($0)") }
            let lower = t.lowercased()
            if !isVal && !fillerWords.contains(lower) && !weakPrepositions.contains(lower) {
                return normalizedHebrewStem(t)
            }
            i += step
            hops += 1
        }
        return nil
    }

    // MARK: - Substantive Word / Hebrew Name Substitution Guard (LCS Alignment)

    private struct WordSubstitution {
        let original: String
        let rewritten: String
    }

    private static func detectSubstantiveWordSubstitution(original: String, rewritten: String) -> WordSubstitution? {
        let origWords = cleanContentWordsForAlignment(original)
        let candWords = cleanContentWordsForAlignment(rewritten)
        guard !origWords.isEmpty, !candWords.isEmpty else { return nil }

        // Build normalized stems for LCS matching
        let origStems = origWords.map { normalizedHebrewStem($0) }
        let candStems = candWords.map { normalizedHebrewStem($0) }

        let m = origStems.count
        let n = candStems.count
        guard m <= 250 && n <= 250 else { return nil }

        // Standard DP LCS table on stems
        var dp = Array(repeating: Array(repeating: 0, count: n + 1), count: m + 1)
        for i in stride(from: m - 1, through: 0, by: -1) {
            for j in stride(from: n - 1, through: 0, by: -1) {
                if stemsEquivalent(origStems[i], candStems[j]) {
                    dp[i][j] = 1 + dp[i + 1][j + 1]
                } else {
                    dp[i][j] = max(dp[i + 1][j], dp[i][j + 1])
                }
            }
        }

        // Extract aligned mismatch segments between matched LCS anchors
        var i = 0
        var j = 0
        var unmatchedOrig: [String] = []
        var unmatchedCand: [String] = []

        func inspectGap() -> WordSubstitution? {
            defer {
                unmatchedOrig.removeAll()
                unmatchedCand.removeAll()
            }
            guard !unmatchedOrig.isEmpty && !unmatchedCand.isEmpty else { return nil }
            let pairCount = min(unmatchedOrig.count, unmatchedCand.count)
            for k in 0..<pairCount {
                let ow = unmatchedOrig[k]
                let cw = unmatchedCand[k]
                let os = normalizedHebrewStem(ow)
                let cs = normalizedHebrewStem(cw)

                // Ignore common connectors/framing words or high-similarity spelling tweaks (e.g. typos / prefix normalization)
                if commonConnectorWords.contains(ow.lowercased()) && commonConnectorWords.contains(cw.lowercased()) {
                    continue
                }
                if os.count < 2 || cs.count < 2 {
                    continue
                }
                let sim = normalizedLevenshteinSimilarity(os, cs)
                // If an existing content word (especially Hebrew name like דניאל -> מיכאל, similarity ~0.40)
                // was replaced by a genuinely different word in the exact same sentence slot -> flag for review!
                if sim < 0.72, !TerminologyReview.repairsTerm(ow, to: cw) {
                    return WordSubstitution(original: ow, rewritten: cw)
                }
            }
            return nil
        }

        while i < m && j < n {
            if stemsEquivalent(origStems[i], candStems[j]) {
                if let sub = inspectGap() { return sub }
                i += 1
                j += 1
            } else if dp[i + 1][j] >= dp[i][j + 1] {
                unmatchedOrig.append(origWords[i])
                i += 1
            } else {
                unmatchedCand.append(candWords[j])
                j += 1
            }
        }
        while i < m {
            unmatchedOrig.append(origWords[i])
            i += 1
        }
        while j < n {
            unmatchedCand.append(candWords[j])
            j += 1
        }
        return inspectGap()
    }

    private static func cleanContentWordsForAlignment(_ text: String) -> [String] {
        // Split words (keeping Hebrew/Latin/Cyrillic letters & internal hyphens), strip fillers and stutter repeats
        let raw = matches(in: text, pattern: #"[\p{L}]+(?:[-'][\p{L}]+)?"#)
        var filtered: [String] = []
        for w in raw {
            let lower = w.lowercased()
            if fillerWords.contains(lower) { continue }
            // Collapse stutter duplicates ("אני אני" -> "אני") except intentional negations ("לא לא")
            if let prev = filtered.last,
               prev.lowercased() == lower,
               !hebrewNegations.contains(lower),
               !englishNegations.contains(lower),
               !russianNegations.contains(lower) {
                continue
            }
            filtered.append(w)
        }
        return filtered
    }

    private static func contentTokensPreservingValues(in text: String) -> [String] {
        matches(in: text, pattern: #"[\p{L}\p{N}]+(?:[:.,/-][\p{L}\p{N}]+)*"#)
    }

    private static func stripSingleHebrewPrefix(_ word: String) -> String {
        // Strip leading Hebrew prefix + optional hyphen (e.g. "ל-דניאל" or "לדניאל" -> "דניאל")
        if let dash = word.firstIndex(of: "-"), word.distance(from: word.startIndex, to: dash) == 1 {
            let first = word.unicodeScalars.first?.value ?? 0
            if first >= 0x0590 && first <= 0x05FF {
                return String(word[word.index(after: dash)...])
            }
        }
        if word.count >= 4, let firstChar = word.first {
            let hebrewPrefixes: Set<Character> = ["ו", "ה", "ב", "ל", "כ", "מ", "ש"]
            if hebrewPrefixes.contains(firstChar) {
                let rest = String(word.dropFirst())
                if rest.unicodeScalars.first.map({ $0.value >= 0x0590 && $0.value <= 0x05FF }) == true {
                    return rest
                }
            }
        }
        return word
    }

    private static func normalizedHebrewStem(_ word: String) -> String {
        let noHyphen = word.replacingOccurrences(of: "-", with: "").lowercased()
        return stripSingleHebrewPrefix(noHyphen)
    }

    private static func stemsEquivalent(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        // Handle double-prefix vs single-prefix (e.g. "ולדניאל" vs "לדניאל")
        if stripSingleHebrewPrefix(a) == stripSingleHebrewPrefix(b) { return true }
        return false
    }

    private static func normalizedLevenshteinSimilarity(_ a: String, _ b: String) -> Double {
        let arrA = Array(a)
        let arrB = Array(b)
        let maxLen = max(arrA.count, arrB.count)
        guard maxLen > 0 else { return 1.0 }
        var prev = Array(0...arrB.count)
        for (i, ca) in arrA.enumerated() {
            var curr = [i + 1]
            for (j, cb) in arrB.enumerated() {
                let cost = (ca == cb) ? 0 : 1
                curr.append(min(prev[j + 1] + 1, curr[j] + 1, prev[j] + cost))
            }
            prev = curr
        }
        let dist = prev[arrB.count]
        return 1.0 - (Double(dist) / Double(maxLen))
    }

    private static func containsTermOrHebrewPrefixed(_ term: String, in text: String) -> Bool {
        let escaped = NSRegularExpression.escapedPattern(for: term)
        let pattern = #"(?:^|[\s(\["'.,;:!?])(?:[והבלכמש]-?)?"# + escaped + #"(?:$|[\s)\]"'.,;:!?])"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return text.localizedCaseInsensitiveContains(term)
        }
        return regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static func matchesFirstLineThinkLabel(_ text: String) -> Bool {
        let firstLine = text.components(separatedBy: .newlines).first?.trimmingCharacters(in: .whitespaces) ?? ""
        guard let regex = try? NSRegularExpression(pattern: #"^(?:think|thought|thinking|reasoning)\s*:"#, options: [.caseInsensitive]) else {
            return false
        }
        return regex.firstMatch(in: firstLine, range: NSRange(firstLine.startIndex..., in: firstLine)) != nil
    }

    // MARK: - Helpers & Vocabularies

    private static let fillerWords: Set<String> = [
        "אממ", "אמממ", "אמ", "אהה", "אההה", "כאילו", "כזה", "בעצם", "נו",
        "um", "umm", "uh", "uhh", "erm", "hmm", "like", "basically",
        "ну", "ээ", "эээ", "типа", "короче", "вот"
    ]

    private static let weakPrepositions: Set<String> = [
        "ב", "ל", "מ", "את", "של", "על", "אל", "עד", "עם",
        "at", "in", "on", "to", "from", "by", "of", "the", "a", "an",
        "в", "на", "к", "до", "с", "по", "от"
    ]

    private static let commonConnectorWords: Set<String> = [
        "אז", "אבל", "גם", "רק", "עוד", "שלום", "היי", "תודה", "בברכה", "בבקשה",
        "so", "well", "also", "just", "hi", "hello", "thanks", "please", "regards",
        "привет", "здравствуйте", "спасибо", "пожалуйста"
    ]

    private static func matches(in text: String, pattern: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return [] }
        let ns = text as NSString
        let range = NSRange(location: 0, length: ns.length)
        return regex.matches(in: text, range: range).map { ns.substring(with: $0.range) }
    }

    private static func normalizedNumbers(in text: String) -> [String] {
        matches(in: text, pattern: #"\d+(?:[.,]\d+)?"#).sorted()
    }

    private static func multisetContainsAll(container: [String], required: [String]) -> Bool {
        var counts: [String: Int] = [:]
        for item in container { counts[item, default: 0] += 1 }
        for req in required {
            guard let c = counts[req], c > 0 else { return false }
            counts[req] = c - 1
        }
        return true
    }

    private struct NegationCounts {
        var hebrew: Int = 0
        var english: Int = 0
        var russian: Int = 0
    }

    private static let hebrewNegations: Set<String> = [
        "לא", "אל", "אין", "בלי", "ללא", "אינו", "אינה", "אינם", "אינן", "אינני", "אינך",
        "ולא", "שלא", "בלא", "ואין", "שאין", "ובלי", "שבלי", "אל-ת", "אסור"
    ]

    private static let englishNegations: Set<String> = [
        "not", "no", "never", "without", "cannot", "cant", "can't",
        "don't", "dont", "doesn't", "doesnt", "didn't", "didnt",
        "won't", "wont", "wouldn't", "shouldn't", "couldn't",
        "isn't", "aren't", "wasn't", "weren't", "haven't", "hasn't", "hadn't"
    ]

    private static let russianNegations: Set<String> = [
        "не", "нет", "никогда", "без", "нельзя", "ничего", "никто"
    ]

    private static func negationCounts(in text: String) -> NegationCounts {
        let tokens = tokenizeWords(text)
        var out = NegationCounts()
        for raw in tokens {
            let lower = raw.lowercased()
            if hebrewNegations.contains(lower) {
                out.hebrew += 1
            } else if englishNegations.contains(lower) {
                out.english += 1
            } else if russianNegations.contains(lower) {
                out.russian += 1
            }
        }
        return out
    }

    private static func tokenizeWords(_ text: String) -> [String] {
        matches(in: text, pattern: #"[\p{L}\p{N}]+(?:'[\p{L}]+)?"#)
    }

    private static func protectedNameAndIdentifierTokens(in text: String) -> [String] {
        var protectedTokens: [String] = []
        let words = matches(in: text, pattern: #"[\p{L}\p{N}_+\-./]+"#)
        for (idx, raw) in words.enumerated() {
            let cleaned = raw.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?\"'()[]"))
            guard cleaned.count >= 2 else { continue }

            let core: String
            if let dash = cleaned.firstIndex(of: "-"), cleaned.distance(from: cleaned.startIndex, to: dash) == 1 {
                let prefixScalar = cleaned.unicodeScalars.first?.value ?? 0
                if prefixScalar >= 0x0590 && prefixScalar <= 0x05FF {
                    core = String(cleaned[cleaned.index(after: dash)...])
                } else {
                    core = cleaned
                }
            } else {
                core = cleaned
            }

            guard core.count >= 2 else { continue }

            let hasUpper = core.contains(where: { $0.isUppercase })
            let hasDigit = core.contains(where: { $0.isNumber })
            let hasInternalUpper = core.dropFirst().contains(where: { $0.isUppercase })
            let isLatinOrCyrillic = core.unicodeScalars.contains { s in
                (s.value >= 0x0041 && s.value <= 0x007A) || (s.value >= 0x0400 && s.value <= 0x04FF)
            }

            if hasInternalUpper || (isLatinOrCyrillic && hasDigit) || core.contains("++") {
                protectedTokens.append(core)
                continue
            }

            if idx > 0 && isLatinOrCyrillic && hasUpper && core.first?.isUppercase == true {
                let commonNonNames: Set<String> = ["I", "The", "This", "That", "And", "But", "Please", "Thanks", "Hi", "Hello"]
                if !commonNonNames.contains(core) {
                    protectedTokens.append(core)
                }
            }
        }
        return protectedTokens
    }

    private static func containsArabicScript(_ text: String) -> Bool {
        text.unicodeScalars.contains { s in
            (s.value >= 0x0600 && s.value <= 0x06FF) || (s.value >= 0x0750 && s.value <= 0x077F)
        }
    }
}
