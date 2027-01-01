import Foundation
import JustDaberAudio
import JustDaberCore
import JustDaberEngines

/// Reads the kept dictations again with this version, and shows where the text differs from what was heard then.
/// Uses the settings of now, so a changed dictionary can also change a text.
enum RecordingReread {
    static func run(folder: URL?, only: String?) async throws {
        setenv("GGML_METAL_NO_RESIDENCY", "1", 1)
        let folder = folder ?? RecordingLog().folder
        let names = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" && (only == nil || $0.lastPathComponent.contains(only!)) }.sorted { $0.path < $1.path }
        let saved = (try? Data(contentsOf: SettingsStore.defaultAppSupportDirectory.appendingPathComponent("settings.json")))
            .flatMap { try? JSONDecoder().decode(AppSettings.self, from: $0) } ?? AppSettings()
        let pool = ModelPool(registry: ModelRegistry())
        var same = 0
        for name in names {
            let info = try JSONDecoder().decode(RecordingInfo.self, from: Data(contentsOf: name))
            guard let language = DictationLanguageMode(rawValue: info.language) else { continue }
            let samples = try RealtimeAudioReplayer.loadAudioFileAs16kHzMono(url: name.deletingPathExtension().appendingPathExtension("flac"))
            try await pool.preloadAndWarmUp(modelID: info.model)
            let lease = try await pool.acquireAdapter(modelID: info.model), id = UUID()
            var options = DecodeOptions(language: language, translate: false, useBeamSearch: false, promptHints: saved.recognitionHints(for: language),
                                        rollingConfig: saved.whisperRolling, enableBackgroundRolling: true)
            options.voiceCommands = saved.voiceCommands
            options.checkTerms(saved)
            try await lease.adapter.begin(id, options: options)
            var vad = EnergyVAD(), sequence: Int64 = 0
            for at in stride(from: 0, to: samples.count, by: 320) {
                let slice = Array(samples[at..<min(samples.count, at + 320)]), (rms, speech) = vad.analyze(samples: slice)
                _ = try await lease.adapter.consume(AudioChunk(sessionID: id, sequenceNumber: sequence, startSample: Int64(at), samples: slice,
                                                               rmsEnergy: rms, isSpeechFrame: speech), session: id)
                sequence += 1
                // Five times faster than speech, and still slow enough for the readings at pauses.
                try? await Task.sleep(for: .milliseconds(4))
            }
            let result = try await lease.adapter.finish(id, endSample: Int64(samples.count))
            await pool.releaseLease(modelID: info.model)
            if result.rawText == info.heard { same += 1; continue }
            print("\(name.deletingPathExtension().lastPathComponent)\n  \(info.version): \(info.heard)\n  now: \(result.rawText)")
        }
        print("\(names.count) recordings, \(same) read the same")
    }
}
