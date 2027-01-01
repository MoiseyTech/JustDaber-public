import Foundation
import JustDaberAudio
import JustDaberCore
import JustDaberProcessing

/// Runs only on an explicit local file selection. No microphone, clipboard, history or paste.
public enum LocalFileTranscription {
    public enum Failure: LocalizedError {
        case unavailable, invalid, long, noSpeech
        public var errorDescription: String? {
            switch self {
            case .unavailable: return "Local file import requires Homebrew ffmpeg."
            case .invalid: return "Choose an audio file on this Mac (WAV, M4A, MP3, FLAC, AAC, AIFF, OGG or Opus)."
            case .long: return "Choose a recording up to 30 minutes long."
            case .noSpeech: return "No supported speech found. Check the language in the menu."
            }
        }
    }
    private static let formats = ["m4a":"mov", "mp3":"mp3","wav":"wav","aif":"aiff","aiff":"aiff",
                                  "flac":"flac","ogg":"ogg","opus":"ogg","aac":"aac","oga":"ogg"]
    public static func readPCM(_ url: URL) throws -> [Float] {
        guard url.isFileURL, url.host == nil || url.host == "" || url.host == "localhost",
              let format = formats[url.pathExtension.lowercased()],
              let props = try? url.resourceValues(forKeys: [.isRegularFileKey,.volumeIsLocalKey]),
              props.isRegularFile == true, props.volumeIsLocal == true else { throw Failure.invalid }
        let binary = "/opt/homebrew/bin/ffmpeg"
        guard FileManager.default.isExecutableFile(atPath: binary) else { throw Failure.unavailable }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: binary)
        proc.arguments = ["-nostdin","-v","error","-protocol_whitelist","file","-f",format,"-i",url.path,
                          "-map","0:a:0","-ac","1","-ar","16000","-t","1801","-f","f32le","pipe:1"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardInput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        defer {
            try? pipe.fileHandleForReading.close()
            if proc.isRunning { proc.terminate() }
        }
        var data = Data()
        while true {
            try Task.checkCancellation()
            guard let next = try pipe.fileHandleForReading.read(upToCount: 65536), !next.isEmpty else { break }
            data.append(next)
            if data.count > 1800 * 16000 * 4 { throw Failure.long }
        }
        proc.waitUntilExit()
        guard proc.terminationStatus == 0, !data.isEmpty, data.count % 4 == 0 else { throw Failure.invalid }
        var pcm = [Float](repeating: 0, count: data.count/4)
        _ = pcm.withUnsafeMutableBytes { data.copyBytes(to: $0) }
        return pcm
    }

    public static func run(url: URL, settings: AppSettings) async throws -> String {
        let pcm = try readPCM(url)
        try Task.checkCancellation()
        let lang = settings.defaultLanguage
        let modelID = settings.modelID(for: lang)
        // A file transcriber owns a separate lease so a live hotkey cannot corrupt its ASR state.
        let pool = ModelPool(registry: ModelRegistry(), maxCachedModels: 1)
        let adapter = try await pool.acquireAdapter(modelID: modelID).adapter
        defer { Task { await pool.releaseLease(modelID: modelID); await pool.unloadAllIdle() } }
        let options = DecodeOptions(language: lang, translate: false, useBeamSearch: false,
                                    promptHints: settings.recognitionHints(for: lang),
                                    rollingConfig: settings.whisperRolling, enableBackgroundRolling: false)
        var output = [String]()
        var offset = 0
        while offset < pcm.count {
            try Task.checkCancellation()
            var end = min(pcm.count, offset + 24 * 16000)
            if end < pcm.count {
                // Prefer a quiet boundary in the last four seconds.
                var best = Float.infinity
                for i in stride(from: end - 1600, through: end - 64000, by: -800) {
                    let energy = pcm[i..<(i+1600)].reduce(Float(0)) { $0 + abs($1) }
                    if energy < best { end = i + 800; best = energy }
                }
            }
            let begin = offset
            offset = end
            try Task.checkCancellation()
            if !pcm[begin..<end].contains(where: { abs($0) > 0.0001 }) { continue }
            let processed = try await decode(pcm: pcm, range: begin..<end, adapter: adapter, options: options, settings: settings)
            if !processed.isEmpty { output.append(processed) }
        }
        guard !output.isEmpty else { throw Failure.noSpeech }
        return output.joined(separator: "\n")
    }

    static func decode(pcm: [Float], range: Range<Int>, adapter: ASRAdapter,
                       options: DecodeOptions, settings: AppSettings) async throws -> String {
        let id = UUID(), begin = range.lowerBound, end = range.upperBound
        let lang = options.language
        try Task.checkCancellation()
        let result = try await withTaskCancellationHandler(operation: {
            try await adapter.begin(id, options: options)
            var vad = EnergyVAD(), gain = MicrophoneGain()
            for i in stride(from: begin, to: end, by: 320) {
                try Task.checkCancellation()
                let frame = gain.apply(to: Array(pcm[i..<min(end,i+320)]))
                let analysis = vad.analyze(samples: frame)
                let chunk = AudioChunk(sessionID: id, sequenceNumber: Int64((i-begin)/320), startSample: Int64(i-begin),
                                       samples: frame, rmsEnergy: analysis.rms, isSpeechFrame: analysis.isSpeech)
                _ = try await adapter.consume(chunk, session: id)
            }
            return try await adapter.finish(id, endSample: Int64(end-begin))
        }, onCancel: { Task { await adapter.cancel(sessionID: id) } })
        try Task.checkCancellation()
        let processed = LocalTextProcessor().process(rawText: result.rawText, language: lang,
            dictionary: settings.dictionary, naturalPunctuation: settings.naturalPunctuationEnabled,
            forceTrailingPeriod: settings.forceTrailingPeriod, vocabulary: settings.vocabulary).processed
        guard !DictationOutput.containsArabic(result.rawText), !DictationOutput.containsArabic(processed) else {
            throw Failure.noSpeech
        }
        return processed
    }
}
