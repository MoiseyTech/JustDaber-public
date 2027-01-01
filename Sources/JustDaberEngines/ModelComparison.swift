import Foundation
import JustDaberCore

public struct ComparisonScore: Codable, Sendable, Equatable {
    public private(set) var runs = 0
    public private(set) var words = 0
    public private(set) var edits = 0
    public private(set) var matches = 0

    public init() {}

    private static func words(_ text: String) -> [String] {
        // Ignore sentence punctuation, but preserve digits and clock values.
        text.lowercased().precomposedStringWithCanonicalMapping
            .replacingOccurrences(of: #"(?<=\d):(?=\d)"#, with: "∶", options: .regularExpression)
            .replacingOccurrences(of: #"(?<=\d)\.(?=\d)"#, with: "·", options: .regularExpression)
            .split { !$0.isLetter && !$0.isNumber && $0 != "∶" && $0 != "·" }.map(String.init)
    }

    public static func measure(reference: String, output: String) -> Self? {
        let a = words(reference), b = words(output)
        guard !a.isEmpty, a.count <= 400, b.count <= 800 else { return nil }
        var previous = Array(0...b.count)
        for (i, token) in a.enumerated() {
            var current = [i + 1]
            for (j, other) in b.enumerated() {
                current.append(min(current[j]+1, previous[j+1]+1, previous[j]+(token == other ? 0 : 1)))
            }
            previous = current
        }
        var result = Self()
        result.runs = 1
        result.words = a.count
        result.edits = previous[b.count]
        result.matches = result.edits == 0 ? 1 : 0
        return result
    }

    public mutating func add(_ score: Self) {
        runs += score.runs
        words += score.words
        edits += score.edits
        matches += score.matches
    }
}

public struct ModelTrial: Sendable, Identifiable {
    public let id: String
    public let text: String
    public let decodeMs: Int
    public let error: String?
}

public enum ModelComparison {
    public static let limit = 15 * 16000
    public static func name(_ model: ModelDescriptor) -> String {
        switch model.id {
        case "ivrit-turbo-f16": return "ivrit.ai Turbo"
        case AppSettings.compactHebrewModelID: return "ivrit.ai Turbo Q8"
        case "ivrit-large-v3-f16": return "ivrit.ai Large v3"
        case "zipformer2-he-sherpa-int8": return "Zipformer2"
        case "whisper-turbo-q8": return "Whisper Turbo Q8"
        case "whisper-turbo-f16": return "Whisper Turbo F16"
        default: return model.displayNameHebrew
        }
    }

    // Isolated from dictation. Load one engine at a time and free it even on failure.
    public static func run(model: ModelDescriptor, language: DictationLanguageMode, samples: [Float],
                           settings: AppSettings) async throws -> ModelTrial {
        try Task.checkCancellation()
        guard samples.count <= limit, !samples.isEmpty, model.supportedLanguages.contains(language) else {
            throw LocalFileTranscription.Failure.invalid
        }
        let adapter: ASRAdapter
        switch model.engine {
        case .whisperCpp: adapter = WhisperRollingAdapter()
        case .sherpaOnnxZipformer2: adapter = SherpaStreamingAdapter()
        default: throw LocalFileTranscription.Failure.invalid
        }
        do {
            try await adapter.load(model)
            try Task.checkCancellation()
            try await adapter.warmUp()
            try Task.checkCancellation()
            let hints = settings.recognitionHints(for: language)
            let opts = DecodeOptions(language: language, promptHints: Array(hints),
                                     rollingConfig: settings.whisperRolling, enableBackgroundRolling: false)
            let clock = SystemMonotonicClock()
            let start = clock.nowMilliseconds()
            let output = try await LocalFileTranscription.decode(pcm: samples, range: samples.indices,
                                        adapter: adapter, options: opts, settings: settings)
            let elapsed = Int((clock.nowMilliseconds() - start).rounded())
            await adapter.unload()
            return ModelTrial(id: model.id, text: output, decodeMs: elapsed, error: nil)
        } catch {
            await adapter.unload()
            try Task.checkCancellation()
            return ModelTrial(id: model.id, text: "", decodeMs: 0, error: error.localizedDescription)
        }
    }
}
