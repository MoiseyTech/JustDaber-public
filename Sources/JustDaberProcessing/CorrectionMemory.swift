import Foundation
import JustDaberCore

/// Short word pairs from "Copy once" edits, with how often each was made. Never the surrounding dictation.
public struct CorrectionMemory: Codable, Sendable {
    struct Pair: Codable, Sendable { var from: String, to: String, count: Int, declined = false }
    private(set) var pairs: [Pair] = []
    public init() {}

    public mutating func record(original: String, edited: String) {
        guard case .valid(let from, let to) = WordCorrectionExtractor.extract(originalText: original, editedText: edited),
              from.count <= 48, to.count <= 48,
              (from + to).allSatisfy({ $0.isLetter || $0.isWhitespace || "'׳-".contains($0) }) else { return }
        let key = from.lowercased()
        var pair = pairs.first { $0.from == key && $0.to == to } ?? Pair(from: key, to: to, count: 0)
        pair.count += 1
        // One destination for each spelling, newest last.
        pairs.removeAll { $0.from == key }
        pairs.append(pair)
        if pairs.count > 100 { pairs.removeFirst() }
    }

    public mutating func decline(_ offer: CorrectionOffer) {
        pairs.removeAll { $0.from == offer.from }
        pairs.append(Pair(from: offer.from, to: offer.to, count: 2, declined: true))
    }
}

/// One dictionary rule to approve or decline. Nothing is saved without the user's click.
public struct CorrectionOffer: Sendable, Equatable {
    public let from: String, to: String

    /// The newest correction that was made at least twice. `isRealWord` keeps ordinary words out: a rule for one would change it in every later dictation.
    public static func next(memory: CorrectionMemory, dictionary: [DictionaryEntry], isRealWord: (String) -> Bool) -> Self? {
        let taken = Set(dictionary.flatMap(\.spokenForms).map { $0.lowercased() })
        // Approving would switch such an entry on again, with all its other spellings.
        let off = Set(dictionary.filter { !$0.isEnabled || $0.isPromptHintOnly }.map { $0.writtenForm.lowercased() })
        return memory.pairs.reversed().filter { $0.count >= 2 && !$0.declined }.map { Self(from: $0.from, to: $0.to) }.first { offer in
            !taken.contains(offer.from) && !off.contains(offer.to.lowercased())
                && !offer.from.split(whereSeparator: { $0.isWhitespace || $0 == "-" }).allSatisfy { isRealWord(String($0)) }
        }
    }
}

/// Kept beside the history, under the same privacy settings. "Delete all" in History removes it.
public struct CorrectionStore: Sendable {
    private let file: URL
    public init(directory: URL = SettingsStore.defaultAppSupportDirectory) {
        file = directory.appendingPathComponent("History", isDirectory: true).appendingPathComponent(TranscriptHistory.correctionsFile)
    }

    public func read() -> CorrectionMemory {
        (try? JSONDecoder().decode(CorrectionMemory.self, from: Data(contentsOf: file))) ?? CorrectionMemory()
    }

    public func update(_ change: (inout CorrectionMemory) -> Void) {
        var memory = read()
        change(&memory)
        let fm = FileManager.default
        try? fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard let data = try? JSONEncoder().encode(memory), (try? data.write(to: file, options: .atomic)) != nil else { return }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    public func clear() { try? FileManager.default.removeItem(at: file) }
}
