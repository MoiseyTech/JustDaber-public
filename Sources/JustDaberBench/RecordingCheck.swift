import Foundation
import JustDaberAudio
import JustDaberCore
import JustDaberEngines
import JustDaberProcessing

/// Plays voice notes through the app's own SessionCoordinator at natural speed and compares the text with the script.
/// Everything stays in memory and on standard output. Nothing is pasted, saved or sent.
enum RecordingCheck {
    private actor Catcher: TextDeliveryProvider {
        private(set) var text: String?
        func captureTargetAtStart(sessionID: SessionID) async -> String? { nil }
        func clearTarget(sessionID: SessionID) async {}
        func deliver(text: String, sessionID: SessionID, allowClipboardFallback: Bool, smartSpacingEnabled: Bool) async -> DeliveryOutcome {
            self.text = text
            return DeliveryOutcome(status: .verified, blockReason: nil, usedClipboard: false, deliveryDurationMs: 0)
        }
    }
    private final class Notes: @unchecked Sendable {
        private let lock = NSLock()
        private var held: (text: String, why: String)?
        func set(_ text: String, _ why: String) { lock.withLock { held = (text, why) } }
        var value: (text: String, why: String)? { lock.withLock { held } }
    }

    static let help = """
    Usage: JustDaberBench --recordings <folder> [--only 1,3]
           JustDaberBench --recordings <file> --ranges "1=0-5.9,5.9-10.6;3=51-68" [--hebrew <model>] [--mix <model>]
    The second form reads one recording that holds several parts. Ranges are seconds, one for each sentence.
    The folder holds up to four voice notes whose names start with 1, 2, 3 and 4 (1.ogg, 2.opus, 3.m4a, 4 test.mp3).
    """

    static func files(in folder: URL) throws -> [Int: URL] {
        let types: Set = ["ogg", "opus", "oga", "m4a", "mp3", "aac", "wav", "aif", "aiff", "flac"]
        var found = [Int: URL]()
        for url in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).sorted(by: { $0.path < $1.path }) {
            let name = Array(url.lastPathComponent)
            guard types.contains(url.pathExtension.lowercased()), let number = name.first?.wholeNumberValue, (1...4).contains(number),
                  name.count > 1, !name[1].isNumber else { continue }
            if let other = found[number] {
                throw NSError(domain: "Recordings", code: 1, userInfo: [NSLocalizedDescriptionKey:
                    "Two files start with \(number): \(other.lastPathComponent) and \(url.lastPathComponent). Keep one."])
            }
            found[number] = url
        }
        return found
    }

    /// Reads the user's settings for the dictionary and models. The file itself is never written.
    private static func userSettings() -> AppSettings {
        let file = SettingsStore.defaultAppSupportDirectory.appendingPathComponent("settings.json")
        return (try? JSONDecoder().decode(AppSettings.self, from: Data(contentsOf: file))) ?? AppSettings()
    }

    /// "1=0-5.9,5.9-10.6;3=51-68" as seconds for each part.
    static func ranges(_ text: String) -> [Int: [ClosedRange<Double>]] {
        var out = [Int: [ClosedRange<Double>]]()
        for part in text.split(separator: ";") {
            let sides = part.split(separator: "=")
            guard sides.count == 2, let number = Int(sides[0]) else { continue }
            out[number] = sides[1].split(separator: ",").compactMap {
                let ends = $0.split(separator: "-").compactMap { Double($0) }
                return ends.count == 2 && ends[0] < ends[1] ? ends[0]...ends[1] : nil
            }
        }
        return out
    }

    static func run(folder: URL, only: Set<Int>, ranges: [Int: [ClosedRange<Double>]] = [:], hebrew: String? = nil, mix: String? = nil) async throws {
        setenv("GGML_METAL_NO_RESIDENCY", "1", 1)
        let found = (ranges.isEmpty ? try files(in: folder) : ranges.mapValues { _ in folder }).filter { only.contains($0.key) }
        guard !found.isEmpty else { print(help); return }
        var user = userSettings()
        if let hebrew { user.hebrewModelID = hebrew }
        if let mix { user.multilingualModelID = mix }
        var plans = [(script: RecordingScript, parts: [[Float]])]()
        for script in RecordingScript.all {
            guard let url = found[script.number] else { print("File \(script.number) (\(script.title)): not in the folder"); continue }
            let pcm = try LocalFileTranscription.readPCM(url)
            if let given = ranges[script.number] {
                plans.append((script, given.map { Array(pcm[min(pcm.count, Int($0.lowerBound * 16000))..<min(pcm.count, Int($0.upperBound * 16000))]) }))
                continue
            }
            let split = RecordingScore.split(pcm)
            guard let first = split.first, let last = split.last else { print("File \(script.number): no speech found"); continue }
            let parts = script.single ? [first.lowerBound..<last.upperBound] : split
            if parts.count != script.lines.count {
                print("File \(script.number): found \(parts.count) parts for \(script.lines.count) sentences, so each is compared with the closest one.")
            }
            plans.append((script, parts.map { Array(pcm[$0]) }))
        }

        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("JustDaberRecordings-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        var summary = [String]()
        // Hebrew mode with its own model, then Mix. The multilingual model also reads the Hebrew file, for comparison.
        let runs: [(mode: DictationLanguageMode, model: String, files: Set<Int>)] = [
            (.hebrew, user.hebrewModelID, [1, 3, 4]), (.hebrew, user.multilingualModelID, [1]), (.mixed, user.multilingualModelID, [1, 2, 3, 4])
        ]
        for model in runs.map(\.model).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } } {
            let pool = ModelPool(registry: ModelRegistry())
            for run in runs where run.model == model && plans.contains(where: { run.files.contains($0.script.number) }) {
                // In the app the Hebrew model is already in memory when Mix starts.
                if run.mode == .mixed { try await pool.preloadAndWarmUp(modelID: user.hebrewModelID) }
                try await pool.preloadAndWarmUp(modelID: model)
                let store = SettingsStore(directory: temporary)
                store.update {
                    $0 = user
                    $0.hebrewModelID = run.mode == .mixed ? user.hebrewModelID : model
                    $0.multilingualModelID = model
                }
                for plan in plans where run.files.contains(plan.script.number) {
                    let mode = run.mode == .mixed ? "Mix" : "Hebrew"
                    print("\n== File \(plan.script.number), \(plan.script.title) | \(mode) | \(model)")
                    summary.append(try await check(plan.script, plan.parts, mode: run.mode, store: store, pool: pool,
                                                   label: "File \(plan.script.number) | \(mode) | \(model)"))
                }
            }
            await pool.unloadAllIdle()
        }
        print("\n== Summary\n" + summary.joined(separator: "\n"))
    }

    private static func check(_ script: RecordingScript, _ parts: [[Float]], mode: DictationLanguageMode, store: SettingsStore,
                              pool: ModelPool, label: String) async throws -> String {
        var edits = 0, words = 0, missed = 0, terms = 0, duplicates = 0, falseTriggers = 0, review = 0, times = [Double]()
        var kept = 0, switched = 0, heard = Set<Int>(), commands = ""
        for (i, samples) in parts.enumerated() {
            let replay = RealtimeAudioReplayer(), target = Catcher(), notes = Notes(), metrics = MetricsStore()
            await replay.configure(samples: samples, realtime: true)
            let coordinator = SessionCoordinator(settingsStore: store, audioCapture: replay, modelPool: pool,
                textProcessor: LocalTextProcessor(), deliveryService: target, recoveryStore: RecoveryStore(), metricsStore: metrics)
            await coordinator.setUIObserver { event in
                switch event {
                case .needsManualRecovery(let item, let why): notes.set(item.processedText, why)
                case .errorOccurred(let why): notes.set("", why)
                default: break
                }
            }
            await coordinator.startDictation(overrideLanguage: mode)
            await replay.waitUntilReplayEmittedAllSamples()
            let stop = SystemMonotonicClock().nowMilliseconds()
            await coordinator.stopDictation()
            let time = SystemMonotonicClock().nowMilliseconds() - stop
            times.append(time)
            let delivered = await target.text, output = delivered ?? notes.value?.text ?? ""

            let at = RecordingScore.match(output, index: i, count: parts.count, lines: script.lines), line = script.lines[at]
            heard.insert(at)
            let reference = script.formatted ?? line.text
            let score = RecordingScore.edits(reference, output), lost = RecordingScore.missed(line.terms, in: output)
            let twice = RecordingScore.duplicates(reference, output)
            edits += score.edits; words += score.words; missed += lost.count; terms += line.terms.count; duplicates += twice.count
            print(String(format: "%d. %.1f s, text after %.0f ms, %d of %d words wrong", at + 1, Double(samples.count) / 16000, time, score.edits, score.words))
            print("   " + output.replacingOccurrences(of: "\n", with: "\n   "))
            if !lost.isEmpty { print("   Missed: " + lost.joined(separator: ", ")) }
            if !twice.isEmpty { print("   Written twice: " + twice.joined(separator: " | ")) }
            if delivered == nil { review += 1; print("   Not pasted: " + (notes.value?.why ?? "no text")) }
            let expected = RecordingScore.switches(reference)
            if expected.count > 1 {
                switched += 1
                let got = RecordingScore.switches(output)
                if got == expected { kept += 1 } else { print("   Languages: said \(expected), wrote \(got.isEmpty ? "-" : got)") }
            }
            if script.formatted != nil {
                let result = RecordingScore.commands(output)
                commands = ", commands \(result.hit.count)/\(result.hit.count + result.missed.count)"
                if !result.missed.isEmpty { print("   Commands missed: " + result.missed.joined(separator: ", ")) }
            } else if RecordingScore.hasFormatting(output) {
                falseTriggers += 1
                print("   FALSE TRIGGER")
            }
        }
        for i in script.lines.indices where !heard.contains(i) { print("\(i + 1). Not found in the recording: \(script.lines[i].text)") }
        times.sort()
        return label + ": \(edits)/\(words) words wrong"
            + (terms > 0 ? ", names missed \(missed)/\(terms)" : "") + (switched > 0 ? ", language order right \(kept)/\(switched)" : "")
            + commands + ", false triggers \(falseTriggers), written twice \(duplicates), held for review \(review)"
            + String(format: ", text after %.0f ms (slowest %.0f)", times.isEmpty ? 0 : times[times.count / 2], times.last ?? 0)
    }
}
