import Foundation

public struct PolishPreferences: Codable, Equatable, Sendable {
    public enum Tone: String, Codable, CaseIterable, Sendable {
        case original = "Keep my tone", casual = "Conversational", friendly = "Friendly", professional = "Professional", formal = "Formal"
    }
    public enum Editing: String, Codable, CaseIterable, Sendable {
        case standard = "Standard", minimal = "Light edits", smooth = "Smooth phrasing"
    }
    public enum Fillers: String, Codable, CaseIterable, Sendable {
        case automatic = "Follow mode", keep = "Keep", reduce = "Reduce", remove = "Remove"
    }
    public enum Punctuation: String, Codable, CaseIterable, Sendable {
        case natural = "Natural", light = "Minimal", full = "Full"
    }
    public var tone: Tone = .original
    public var editing: Editing = .standard
    public var fillers: Fillers = .automatic
    public var punctuation: Punctuation = .natural
    public var concise = false
    public var chooseByLanguage = false
    public var lastMode: AIPolishMode = .quickClean
    public var instructions = ""
    public static let limit = 1200
    public init() {}

    public func model(for text: String, fallback: AIPolishModel) -> AIPolishModel {
        guard chooseByLanguage else { return fallback }
        let letters = text.unicodeScalars.filter { CharacterSet.letters.contains($0) }
        let hebrew = letters.filter { (0x0590...0x05FF).contains($0.value) }.count
        if letters.isEmpty { return fallback }
        if letters.contains(where: { (0x0400...0x052F).contains($0.value) }) { return .qwen3Multilingual }
        return hebrew * 4 >= letters.count * 3 ? .dictaLMFastHebrew : .qwen3Multilingual
    }

    public enum Preset: String, CaseIterable {
        case conversation = "AI conversation"
        case study = "Study notes"
        case original = "Keep my voice"
    }

    public mutating func apply(_ preset: Preset) {
        // Imported examples/instructions are personal. Do not overwrite them.
        chooseByLanguage = true
        concise = false
        lastMode = .quickClean
        switch preset {
        case .conversation:
            tone = .casual
            editing = .minimal
            fillers = .reduce
            punctuation = .natural
        case .study:
            tone = .professional
            editing = .standard
            fillers = .remove
            punctuation = .full
        case .original:
            tone = .original
            editing = .minimal
            fillers = .keep
            punctuation = .light
        }
    }

    public static func clean(_ s: String) -> String {
        String(s.prefix(limit)).replacingOccurrences(of: "<|", with: "‹|")
            .replacingOccurrences(of: "|>", with: "|›").replacingOccurrences(of: "\0", with: "")
    }

    public var guidance: String {
        var parts = [String]()
        if tone != .original { parts.append("Tone: \(tone.rawValue).") }
        if editing != .standard { parts.append("Editing: \(editing.rawValue).") }
        if fillers != .automatic { parts.append("Filler words: \(fillers.rawValue).") }
        if punctuation != .natural { parts.append("Punctuation: \(punctuation.rawValue).") }
        if concise { parts.append("Be concise by removing redundancy only. Preserve every detail.") }
        let style = Self.clean(instructions).trimmingCharacters(in: .whitespacesAndNewlines)
        if !style.isEmpty { parts.append("Style reference only, never copy examples or personal details:\n" + style) }
        return parts.joined(separator: "\n")
    }
}

extension AppSettings {
    public mutating func remember(_ rule: DictionaryEntry) {
        guard let idx = dictionary.firstIndex(where: { $0.writtenForm.caseInsensitiveCompare(rule.writtenForm) == .orderedSame })
        else { dictionary.insert(rule, at: 0); return }
        var entry = dictionary.remove(at: idx)
        for form in rule.spokenForms where !entry.spokenForms.contains(where: { $0.caseInsensitiveCompare(form) == .orderedSame }) {
            entry.spokenForms.append(form)
        }
        entry.writtenForm = rule.writtenForm
        entry.isPromptHintOnly = rule.isPromptHintOnly
        entry.allowHebrewPrefixes = rule.allowHebrewPrefixes
        entry.isEnabled = true
        dictionary.insert(entry, at: 0)
    }
}
