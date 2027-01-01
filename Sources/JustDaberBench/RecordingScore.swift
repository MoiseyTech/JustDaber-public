import Foundation
import JustDaberCore
import JustDaberEngines

/// The sentences to read aloud, one voice note for each group.
struct RecordingScript {
    struct Line { let text: String; var terms: [String] = [] }
    let number: Int, title: String, lines: [Line]
    /// Read as one dictation, because the commands build one list.
    var single = false
    /// The formatted text the commands should produce.
    var formatted: String?

    static let all = [
        RecordingScript(number: 1, title: "Hebrew", lines: [
            .init(text: "תסביר לי בפשטות מה ההבדל בין מיטוזה למיוזה.", terms: ["מיטוזה", "למיוזה"]),
            .init(text: "המיטוכונדריה מייצרת ATP, והריבוזום מייצר חלבונים.", terms: ["המיטוכונדריה", "ATP", "והריבוזום"]),
            .init(text: "ה־DNA נמצא בגרעין, וה־RNA יוצא לציטופלזמה.", terms: ["DNA", "RNA", "לציטופלזמה"]),
            .init(text: "שלחתי לך את הסיכום בוואטסאפ, תבדוק אותו ב־ChatGPT או ב־Gemini.", terms: ["WhatsApp", "ChatGPT", "Gemini"]),
            .init(text: "אל תשנה את התאריך, המבחן ביום שלישי בשעה עשר וחצי.", terms: ["שלישי", "10:30"])
        ]),
        RecordingScript(number: 2, title: "Mix, fast switches", lines: [
            .init(text: "תבדוק לי את הסיכום, потому что я не уверен, что всё правильно."),
            .init(text: "Я сегодня на лекции, אז תכתוב לי בוואטסאפ.", terms: ["WhatsApp"]),
            .init(text: "מה זה ממברנה? Объясни простыми словами.", terms: ["ממברנה"])
        ]),
        RecordingScript(number: 3, title: "Voice commands", lines: [
            .init(text: "רשימה ממוספרת. לקרוא את הפרק על התא. סעיף הבא. לפתור תרגילים. סעיף הבא. לשלוח את העבודה. סוף רשימה. שורה חדשה. זה הכול להיום.")
        ], single: true, formatted: "1. לקרוא את הפרק על התא\n2. לפתור תרגילים\n3. לשלוח את העבודה\n\nזה הכול להיום."),
        RecordingScript(number: 4, title: "Must not trigger commands", lines: [
            .init(text: "תכין לי רשימה ממוספרת של שלבי המיטוזה."),
            .init(text: "יש לי שלושה דברים לעשות: ראשון לקרוא, שני לכתוב."),
            .init(text: "תוסיף שורה חדשה בטבלה.")
        ])
    ]
}

/// Compares recognised text with what was read. Pure functions, no audio.
enum RecordingScore {
    /// Spellings that mean the same thing count as equal.
    static func normalized(_ text: String) -> String {
        var s = text.lowercased().precomposedStringWithCompatibilityMapping
            .replacingOccurrences(of: #"[\u0591-\u05C7]"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "ё", with: "е")
            .replacingOccurrences(of: #"['׳’"״”]"#, with: "", options: .regularExpression)
        for (pattern, same) in [
            (#"וו?א?טסאפ|ווצאפ|ватсап|вотсап|whats app"#, "whatsapp"),
            (#"צאט ?גי?י? ?פי ?טי|צאט ?gpt|chat gpt"#, "chatgpt"), (#"גמיני|גמני"#, "gemini"),
            (#"די ?אן ?איי|דנא"#, "dna"), (#"אר ?אן ?איי|רנא"#, "rna"), (#"איי ?טי ?פי"#, "atp"),
            (#"עשר וחצי"#, "10:30"), (#"הכול"#, "הכל"), (#"(?<!\p{L})שלושה(?!\p{L})"#, "3")
        ] { s = s.replacingOccurrences(of: pattern, with: same, options: .regularExpression) }
        // "ה־DNA", "ה-DNA" and "הDNA" are one spelling.
        return s.replacingOccurrences(of: #"(?<=[\u05D0-\u05EA])(?=[a-z0-9])"#, with: " ", options: .regularExpression)
    }

    static func words(_ text: String) -> [String] {
        normalized(text).split { !$0.isLetter && !$0.isNumber && $0 != ":" }
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ":")) }.filter { !$0.isEmpty }
    }

    static func edits(_ reference: String, _ output: String) -> (edits: Int, words: Int) {
        let a = words(reference), b = words(output)
        let score = ComparisonScore.measure(reference: a.joined(separator: " "), output: b.joined(separator: " "))
        return (score?.edits ?? max(a.count, b.count), a.count)
    }

    static func missed(_ terms: [String], in output: String) -> [String] {
        let heard = words(output)
        return terms.filter { !heard.contains(words($0).joined(separator: " ")) }
    }

    /// H, C and nothing else: Latin names appear inside both languages.
    static func switches(_ text: String) -> String {
        var runs = ""
        for word in words(text) {
            guard let first = word.unicodeScalars.first?.value else { continue }
            let kind: Character? = (0x05D0...0x05EA).contains(first) ? "H" : (0x0400...0x04FF).contains(first) ? "C" : nil
            if let kind, runs.last != kind { runs.append(kind) }
        }
        return runs
    }

    /// Phrases said once but written twice in a row.
    static func duplicates(_ reference: String, _ output: String) -> [String] {
        func repeats(_ w: [String]) -> [String] {
            var found = [String](), i = 0
            while i < w.count {
                if let n = (1...8).reversed().first(where: { i + 2 * $0 <= w.count && w[i..<i + $0] == w[i + $0..<i + 2 * $0] }) {
                    found.append(w[i..<i + n].joined(separator: " "))
                    i += n
                } else { i += 1 }
            }
            return found
        }
        let real = repeats(words(reference))
        return repeats(words(output)).filter { !real.contains($0) }
    }

    /// Formatting appears in the text only after a command was accepted.
    static func hasFormatting(_ output: String) -> Bool {
        output.contains("\n") || output.range(of: #"^\d+\. "#, options: .regularExpression) != nil
    }

    /// The five commands of file 3, judged by what they did to the text.
    static func commands(_ output: String) -> (hit: [String], missed: [String]) {
        let rows = output.components(separatedBy: "\n")
        func item(_ n: Int) -> Int? { rows.firstIndex { $0.hasPrefix("\(n). ") } }
        let lastItem = rows.lastIndex { $0.range(of: #"^\d+\. "#, options: .regularExpression) != nil }
        let after = lastItem.map { Array(rows[($0 + 1)...]) } ?? []
        let results = [("numbered list", item(1) != nil), ("next item", item(2) != nil), ("next item (second)", item(3) != nil),
                       ("end of list", after.contains { !$0.isEmpty }), ("new line", after.count > 1 && after.first == "")]
        return (results.filter(\.1).map(\.0), results.filter { !$0.1 }.map(\.0))
    }

    /// Cuts at every pause of `minimum` seconds. A quarter second of the pause stays on both sides.
    static func split(_ pcm: [Float], minimum: Double = 1.2) -> [Range<Int>] {
        let frame = 320, keep = 12
        let levels = stride(from: 0, to: pcm.count - frame + 1, by: frame).map { start in
            (pcm[start..<start + frame].reduce(Float(0)) { $0 + $1 * $1 } / Float(frame)).squareRoot()
        }
        guard !levels.isEmpty else { return [] }
        // Voice notes differ in level, so the limit sits between this note's own noise and its speech.
        let order = levels.sorted(), noise = order[order.count / 10], speech = order[order.count * 9 / 10]
        let limit = max(0.0015, min(noise * 4, speech * 0.25), speech * 0.06)
        var parts = [Range<Int>](), start: Int?, last = 0, loud = 0
        func close() {
            // Shorter than 0.2 s of sound is a click, not a sentence.
            if let s = start, loud >= 10 { parts.append(max(0, s - keep) * frame..<min(pcm.count, (last + 1 + keep) * frame)) }
            start = nil; loud = 0
        }
        for (i, level) in levels.enumerated() where level > limit {
            if start != nil, Double(i - last) * 0.02 >= minimum { close() }
            if start == nil { start = i }
            last = i; loud += 1
        }
        close()
        return parts
    }

    /// The line each part should be. In order when the counts match, otherwise the closest text (a repeated take, a cut sentence).
    static func match(_ output: String, index: Int, count: Int, lines: [RecordingScript.Line]) -> Int {
        if count == lines.count { return index }
        func rate(_ i: Int) -> Double { let e = edits(lines[i].text, output); return Double(e.edits) / Double(max(1, e.words)) }
        return lines.indices.min { rate($0) < rate($1) } ?? 0
    }
}
