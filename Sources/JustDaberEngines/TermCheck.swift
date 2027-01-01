import CWhisper
import Foundation
import JustDaberCore

/// Finds words that sound like one known term, then lets the recogniser itself decide: the same audio
/// is scored once with the words it wrote and once with the term. Similar sound alone changes nothing.
struct TermCheck {
    struct Candidate: Equatable {
        let range: Range<String.Index>
        let term: String
        let text: String
        /// How the term may be spelled when scored. Several spellings, one meaning.
        let spellings: [String]
        let distance: Double
        /// Several words become one, as in מיה לין and מיאלין. Names do that too, so it needs more evidence.
        var joins = false
    }

    struct Fix: Equatable { let old: String, new: String }

    static let nearDistance = 0.15, farDistance = 0.25
    /// The recogniser wrote what it found likeliest, so the term nearly always scores lower. It may be
    /// this much less likely (log probability) and still win; a looser match gets less room.
    static let nearGain = -6.0, farGain = -4.0
    /// Two terms that both fit (מיטוזה and מיוזה) are left alone.
    static let clearLead = 1.0
    static let maxCandidates = 8

    private struct Form { let key: [UInt8], text: String, spelling: String, prefix: String, term: Int, length: Double, limit: Double }
    private let terms: [SpokenTerm]
    private let forms: [Form]
    private let protected: Set<String>
    private let known: [String]

    private static let prefixes = ["", "ה", "ב", "ל", "מ", "ו", "כ", "ש", "וה", "שה", "וב", "ול"]

    init(terms: [SpokenTerm], protected: [String]) {
        self.terms = terms
        self.protected = Set(protected.map { $0.lowercased() })
        known = terms.flatMap { [$0.written] + $0.sounds }.map { $0.lowercased() }
        var forms = [Form]()
        for (i, term) in terms.enumerated() {
            let latin = term.written.first?.isASCII == true
            // Three or four capitals read out as letters. Any looser match could be another abbreviation.
            let isAbbreviation = latin && term.written.count <= 4 && term.written.dropFirst().allSatisfy(\.isUppercase)
            for sound in term.sounds {
                let size = Self.key(sound).count, length = Double(max(3, size))
                // A very short term has everyday words that sound exactly like it: אנקי and ענקי.
                guard isAbbreviation || size >= 5 else { continue }
                for prefix in Self.prefixes {
                    forms.append(Form(key: Self.key(prefix + sound), text: prefix + (latin && !prefix.isEmpty ? "-" : "") + term.written,
                                      spelling: prefix + sound, prefix: prefix, term: i, length: length,
                                      limit: isAbbreviation ? Self.nearDistance : Self.farDistance))
                }
            }
        }
        self.forms = forms
    }

    // MARK: Sound

    private static let letters: [Character: UInt8] = {
        var map = [Character: UInt8]()
        for (from, to) in [("אהע", "0"), ("טת", "t"), ("קכך", "k"), ("ח", "h"), ("ס", "s"), ("מם", "m"), ("נן", "n"), ("פף", "p"), ("צץ", "c"),
                           ("ב", "b"), ("ו", "w"), ("י", "y"), ("ש", "S"), ("ג", "g"), ("ד", "d"), ("ז", "z"), ("ל", "l"), ("ר", "r"),
                           ("aeiou", "0"), ("ckq", "k"), ("f", "p"), ("j", "g"), ("v", "b"), ("x", "k")] {
            for c in from { map[c] = to.utf8.first! }
        }
        for c in "bdghlmnprstwyz" where map[c] == nil { map[c] = c.asciiValue! }
        return map
    }()

    /// English letter names as they sound inside Hebrew speech. I stands for A, which is how "איי" is often written.
    private static let letterNames: [Character: String] = [
        "a": "0yy", "b": "by", "c": "sy", "d": "dy", "e": "0y", "g": "gy", "h": "0yS", "i": "0yy", "m": "0m", "n": "0n", "p": "py",
        "r": "0r", "t": "ty", "l": "0l", "s": "0s", "o": "0w", "u": "yw", "x": "0ks"
    ]
    private static let hebrewLetterNames: [Character: String] = ["נ": "0n", "ן": "0n", "ר": "0r", "מ": "0m", "ם": "0m", "ד": "dy", "ט": "ty", "ת": "ty", "פ": "py"]

    /// Capitals, or one or two letters on their own, are read out letter by letter.
    private static func isSpelled(_ word: Substring) -> Bool {
        let latin = word.filter(\.isASCII)
        guard !latin.isEmpty, latin.allSatisfy(\.isLetter) else { return word.count == 1 && word.first != "ו" }
        return latin.count <= 2 || (latin.count <= 5 && latin.allSatisfy(\.isUppercase))
    }

    static func key(_ text: String) -> [UInt8] {
        var out = [UInt8]()
        for word in text.split(whereSeparator: { " .-,־".contains($0) }) {
            let spelled = isSpelled(word)
            for c in word {
                let low = Character(c.lowercased())
                if spelled, c.isASCII, let name = letterNames[low] { out += name.utf8 }
                else if spelled, word.count == 1, let name = hebrewLetterNames[c] { out += name.utf8 }
                else if let k = letters[low] { out.append(k) }
            }
        }
        return out
    }

    private static func weak(_ c: UInt8) -> Bool { c == 48 || c == 119 || c == 121 } // 0 w y

    private static let near: Set<[UInt8]> = Set(["kh", "sz", "dt", "bp", "Ss", "cs", "bw", "cz", "gk", "ct"].map { Array($0.utf8).sorted() })

    static func distance(_ a: [UInt8], _ b: [UInt8]) -> Double {
        func gap(_ c: UInt8) -> Double { weak(c) ? 0.35 : 1 }
        var row = [0.0]
        for c in b { row.append(row.last! + gap(c)) }
        for x in a {
            var next = [row[0] + gap(x)]
            for (j, y) in b.enumerated() {
                let change = x == y ? 0 : weak(x) && weak(y) ? 0.3 : near.contains([min(x, y), max(x, y)]) ? 0.5 : 1
                next.append(min(row[j + 1] + gap(x), next[j] + gap(y), row[j] + change))
            }
            row = next
        }
        return row.last!
    }

    // MARK: Matching

    private static let wordPattern = try! NSRegularExpression(pattern: #"[\p{L}\p{M}'׳״"]+"#)

    func candidates(in text: String) -> [Candidate] {
        guard text.count <= 900, !text.contains("://"), !text.contains("@"), !text.contains("`") else { return [] }
        let words = Self.wordPattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { Range($0.range, in: text) }
        var found = [Candidate]()
        for i in words.indices {
            for n in 1...6 where i + n <= words.count {
                let range = words[i].lowerBound..<words[i + n - 1].upperBound, source = String(text[range])
                let parts = (i..<(i + n)).map { text[words[$0]] }
                let spelled = parts.contains(where: Self.isSpelled)
                guard n <= 4 || spelled else { break }
                let between = n == 1 ? "" : (i..<(i + n - 1)).map { String(text[words[$0].upperBound..<words[$0 + 1].lowerBound]) }.joined()
                guard between.allSatisfy({ $0 == " " || $0 == "-" || $0 == "־" || (spelled && ($0 == "." || $0 == ",")) }) else { break }
                if parts.contains(where: { protected.contains($0.lowercased()) }) || protected.contains(source.lowercased()) { continue }
                if isKnown(source, parts: parts) { continue }
                let key = Self.key(source)
                guard key.count >= 3 else { continue }
                var best = [Int: [(Double, Form)]]()
                for form in forms where Double(abs(key.count - form.key.count)) * 0.35 <= form.limit * form.length {
                    // A prefix has to be heard: the first sound must agree.
                    if !form.prefix.isEmpty, Self.first(key) != Self.first(form.key) { continue }
                    let d = Self.distance(key, form.key) / form.length
                    // Letters have to be read out: דינה is a person, not DNA.
                    if form.limit < Self.farDistance, !spelled { continue }
                    if d <= form.limit { best[form.term, default: []].append((d, form)) }
                }
                for (term, all) in best {
                    var seen = Set<String>()
                    for (d, form) in all.sorted(by: { ($0.0, $0.1.text.count) < ($1.0, $1.1.text.count) }) where seen.insert(form.text).inserted && seen.count <= 2 {
                        guard form.text != source else { continue }
                        found.append(Candidate(range: range, term: terms[term].written, text: form.text,
                                               spellings: form.spelling == form.text ? [form.text] : [form.text, form.spelling], distance: d, joins: n > terms[term].written.split(separator: " ").count && !spelled))
                    }
                }
            }
        }
        // Taking in a neighbour that the term does not need would delete it.
        found = found.filter { c in !found.contains { $0.term == c.term && $0.range != c.range && $0.distance < c.distance && c.range.contains($0.range.lowerBound) && $0.range.upperBound <= c.range.upperBound } }
        return Array(found.sorted { $0.distance < $1.distance }.prefix(Self.maxCandidates))
    }

    private static func first(_ key: [UInt8]) -> UInt8 { key[0] == 119 ? 98 : key[0] } // ו and ב sound alike

    /// Already a known term, or its plural.
    private func isKnown(_ source: String, parts: [Substring]) -> Bool {
        let low = source.lowercased()
        return known.contains { term in
            if low.contains(term) { return true }
            guard let head = term.split(separator: " ").first, head.count >= 4, term.first?.isASCII == false else { return false }
            let stem = head.last == "ה" || head.last == "ת" ? head.dropLast() : head
            return parts.contains { w in
                let w = w.replacingOccurrences(of: "ם", with: "מ"), s = stem.replacingOccurrences(of: "ם", with: "מ").replacingOccurrences(of: "ן", with: "נ")
                return (w.hasSuffix("ימ") || w.hasSuffix("ות")) && w.dropLast(2).hasSuffix(s)
            }
        }
    }

    /// Keeps the changes the audio supports. `gain` is how much better the best spelling explains it.
    static func accepted(_ scored: [(candidate: Candidate, gain: Double)]) -> [Candidate] {
        var out = [Candidate]()
        for (c, gain) in scored.sorted(by: { $0.gain > $1.gain }) {
            guard gain >= (c.distance <= nearDistance && !c.joins ? nearGain : farGain) else { continue }
            let rivals = scored.filter { $0.candidate.term != c.term && $0.candidate.range.overlaps(c.range) }
            guard !rivals.contains(where: { gain - $0.gain < clearLead }), !out.contains(where: { $0.range.overlaps(c.range) }) else { continue }
            out.append(c)
        }
        return out
    }
}

/// Splits text exactly as the model's own vocabulary does. The library's tokenizer takes the longest
/// match instead, which gives Hebrew other pieces than the model writes and makes scores meaningless.
struct ModelPieces: Sendable {
    private var rank = [[UInt8]: Int32]()
    private static let split = try! NSRegularExpression(pattern: #" ?\p{L}+| ?\p{N}+| ?[^\s\p{L}\p{N}]+|\s+"#)

    init(_ ctx: OpaquePointer) {
        for i in 0..<whisper_token_eot(ctx) {
            guard let c = whisper_token_to_str(ctx, i) else { continue }
            let bytes = Array(UnsafeBufferPointer(start: c, count: strlen(c)).map { UInt8(bitPattern: $0) })
            if !bytes.isEmpty, rank[bytes] == nil { rank[bytes] = i }
        }
    }

    func ids(_ text: String) -> [Int32] {
        let ns = text as NSString
        return Self.split.matches(in: text, range: NSRange(location: 0, length: ns.length)).flatMap { match -> [Int32] in
            var parts = Array(ns.substring(with: match.range).utf8).map { [$0] }
            while parts.count > 1 {
                var best: (id: Int32, at: Int)?
                for i in 0..<(parts.count - 1) {
                    if let id = rank[parts[i] + parts[i + 1]], id < best?.id ?? .max { best = (id, i) }
                }
                guard let best else { break }
                parts[best.at] += parts.remove(at: best.at + 1)
            }
            return parts.compactMap { rank[$0] }
        }
    }
}

extension TermCheck {
    /// Runs right after a decode, while the context still holds that audio. `windows` is how many parts it was read in.
    func fixes(ctx: OpaquePointer, pieces: ModelPieces, language: Int32, threads: Int32, windows: Int, isAborted: () -> Bool) -> [Fix] {
        var ids = [Int32](), ends = [Int](), bytes = [UInt8]()
        for s in 0..<whisper_full_n_segments(ctx) {
            for k in 0..<whisper_full_n_tokens(ctx, s) {
                let id = whisper_full_get_token_id(ctx, s, k)
                if id < whisper_token_eot(ctx), let c = whisper_token_to_str(ctx, id) {
                    bytes += UnsafeBufferPointer(start: c, count: strlen(c)).map { UInt8(bitPattern: $0) }
                } else if id < whisper_token_beg(ctx) { continue }
                ids.append(id); ends.append(bytes.count)
            }
        }
        let text = String(decoding: bytes, as: UTF8.self)
        guard text.utf8.count == bytes.count, ids.count < 200 else { return [] }
        let found = candidates(in: text)
        guard !found.isEmpty, windows == 1 || whisper_encode(ctx, 0, threads) == 0 else { return [] }

        let head = [whisper_token_sot(ctx), whisper_token_lang(ctx, language), whisper_token_transcribe(ctx)]
        let vocabulary = Int(whisper_token_beg(ctx)), eot = whisper_token_eot(ctx)
        /// Log probability of `next` after the first `kept` pieces of the recogniser's own text.
        func score(_ next: [Int32], after kept: Int) -> Double? {
            var feed = head + ids[..<kept], past: Int32 = 0, sum = 0.0
            for id in next {
                guard !isAborted(), whisper_decode(ctx, feed, Int32(feed.count), past, threads) == 0, let rows = whisper_get_logits(ctx) else { return nil }
                let logits = rows + (feed.count - 1) * Int(whisper_n_vocab(ctx)) // one row per token fed, the last one is next
                past += Int32(feed.count)
                feed = [id]
                guard id <= eot else { continue } // times are not words
                var top = -Float.infinity
                for i in 0..<vocabulary where logits[i] > top { top = logits[i] }
                var total = 0.0
                for i in 0..<vocabulary where logits[i] > top - 20 { total += exp(Double(logits[i] - top)) }
                sum += Double(logits[Int(id)] - top) - log(total)
            }
            return sum
        }

        var own = [Range<Int>: Double](), scored = [(Candidate, Double)]()
        for c in found {
            let from = text.utf8.distance(from: text.startIndex, to: c.range.lowerBound), to = text.utf8.distance(from: text.startIndex, to: c.range.upperBound)
            guard let first = ends.firstIndex(where: { $0 > from }), let last = ends.firstIndex(where: { $0 >= to }) else { continue }
            let start = first == 0 ? 0 : ends[first - 1]
            // A few words after the change show whether the rest still fits.
            let after = Array((ids + [eot])[(last + 1)...].prefix(4))
            let lead = String(decoding: bytes[start..<from], as: UTF8.self), rest = String(decoding: bytes[to..<ends[last]], as: UTF8.self)
            if own[first..<(last + 1)] == nil { own[first..<(last + 1)] = score(Array(ids[first...last]) + after, after: first) }
            guard let base = own[first..<(last + 1)] else { return [] }
            var best = -Double.infinity
            for spelling in c.spellings {
                guard let s = score(pieces.ids(lead + spelling + rest) + after, after: first) else { return [] }
                best = max(best, s)
            }
            scored.append((c, best - base))
        }
        return Self.accepted(scored.map { (candidate: $0.0, gain: $0.1) }).map { Fix(old: String(text[$0.range]), new: $0.text) }
    }

    static func apply(_ fixes: [Fix], to text: String) -> String {
        fixes.reduce(text) { out, fix in
            guard let hit = out.range(of: fix.old) else { return out }
            return out.replacingCharacters(in: hit, with: fix.new)
        }
    }
}
