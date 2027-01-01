import Foundation
import AppKit
import Darwin
import JustDaberCore
import JustDaberAudio
import JustDaberProcessing
import JustDaberEngines
import JustDaberDelivery

/// Instrumented AppKit target window that records exact `t_full_text_visible` after `NSTextField` updates and draws (§11.1).
@MainActor
final class InstrumentedTargetWindow {
    private let window: NSWindow
    private let textField: NSTextField
    private let clock: SystemMonotonicClock
    private(set) var lastVisibleTimestampMs: Double = 0
    private(set) var currentValue: String = ""

    init(clock: SystemMonotonicClock) {
        self.clock = clock
        self.textField = NSTextField(frame: NSRect(x: 20, y: 20, width: 480, height: 80))
        self.textField.isEditable = true
        self.textField.font = .systemFont(ofSize: 15)

        self.window = NSWindow(
            contentRect: NSRect(x: 120, y: 120, width: 520, height: 120),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        self.window.title = "JustDaber Benchmark Target Field"
        self.window.contentView?.addSubview(self.textField)
        self.window.orderBack(nil)
    }

    func reset() {
        textField.stringValue = ""
        currentValue = ""
        window.contentView?.displayIfNeeded()
    }

    func insertAndDraw(_ text: String) -> Double {
        textField.stringValue = text
        currentValue = text
        textField.display()
        window.displayIfNeeded()
        CATransaction.flush()
        let tVisible = clock.nowMilliseconds()
        lastVisibleTimestampMs = tVisible
        return tVisible
    }

    func close() {
        window.close()
    }
}

/// Delivery provider wired straight to `InstrumentedTargetWindow` so we measure true `stopToRequestMs` and `stopToVisibleMs` (§11.1).
actor InstrumentedBenchDelivery: TextDeliveryProvider {
    private let targetWindow: InstrumentedTargetWindow
    private let clock: SystemMonotonicClock
    private(set) var lastVisibleMs: Double? = nil
    private(set) var lastDeliveredText: String = ""
    private(set) var deliveryCount: Int = 0

    init(targetWindow: InstrumentedTargetWindow, clock: SystemMonotonicClock) {
        self.targetWindow = targetWindow
        self.clock = clock
    }

    func reset() async {
        lastVisibleMs = nil
        lastDeliveredText = ""
        deliveryCount = 0
        await MainActor.run { targetWindow.reset() }
    }

    func captureTargetAtStart(sessionID: SessionID) async -> String? { nil }
    func clearTarget(sessionID: SessionID) async {}

    func deliver(text: String, sessionID: SessionID, allowClipboardFallback: Bool, smartSpacingEnabled: Bool) async -> DeliveryOutcome {
        let t0 = clock.nowMilliseconds()
        deliveryCount += 1
        let tVis = await MainActor.run {
            targetWindow.insertAndDraw(text)
        }
        lastVisibleMs = tVis
        lastDeliveredText = text
        return DeliveryOutcome(status: .verified, blockReason: nil, usedClipboard: false, deliveryDurationMs: max(0, tVis - t0))
    }
}

struct BenchClip {
    let id: String
    let category: String
    let language: DictationLanguageMode
    let referenceText: String
    let mustPreserveTokens: [String]
    let samples: [Float]

    var durationSeconds: Double {
        Double(samples.count) / 16000.0
    }
}

struct BenchRunResult {
    let trackName: String
    let modelID: String
    let clipID: String
    let category: String
    let audioSeconds: Double
    let isColdStart: Bool
    let isLanguageSwitch: Bool
    let stopToDecodeDoneMs: Double?
    let stopToRequestMs: Double?
    /// Observed appearance in the internal AppKit comparison field (nil -> "לא נמדד", NEVER defaulted to 0!).
    let internalVisibleMs: Double?
    /// Observed appearance in a real external target app (nil -> "לא נמדד" during internal engine benchmark).
    let externalVisibleMs: Double?
    let draftLagMs: Double?
    let deliveryAttempts: Int
    let isUnverified: Bool
    let outputText: String
    let referenceText: String
    let wer: Double
    let preservedCriticalTokens: Bool
}

enum SpeechFixtureGenerator {
    static func synthesizeSaySegment(text: String, voice: String, tempDir: URL) throws -> [Float] {
        let fileURL = tempDir.appendingPathComponent("tts_\(UUID().uuidString).aiff")
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        proc.arguments = ["-v", voice, "-o", fileURL.path, text]
        try proc.run()
        proc.waitUntilExit()

        let raw = try RealtimeAudioReplayer.loadAudioFileAs16kHzMono(url: fileURL)
        return trimTrailingSilence(from: raw)
    }

    /// Trims trailing TTS silence so `t_stop_event` occurs within 0–40ms of the last spoken phoneme (§11.2)!
    static func trimTrailingSilence(from samples: [Float], threshold: Float = 0.008) -> [Float] {
        guard !samples.isEmpty else { return [] }
        var lastActive = samples.count - 1
        while lastActive > 1600 && abs(samples[lastActive]) < threshold {
            lastActive -= 1
        }
        // Keep at most 25ms (400 samples) after last phoneme so stop is strictly 0–25ms after speech end!
        let end = min(samples.count, lastActive + 400)
        return Array(samples[0..<end])
    }

    static func buildBenchmarkClips(tempDir: URL) throws -> [BenchClip] {
        var clips: [BenchClip] = []

        // 1. Short Hebrew negation & last word (§11 table)
        let heNeg = try synthesizeSaySegment(
            text: "תזכיר לי לא לשלוח את הקובץ לפני יום חמישי",
            voice: "Carmit",
            tempDir: tempDir
        )
        clips.append(BenchClip(
            id: "he_negation_short",
            category: "עברית 2–8 שניות",
            language: .hebrew,
            referenceText: "תזכיר לי לא לשלוח את הקובץ לפני יום חמישי",
            mustPreserveTokens: ["לא", "חמישי"],
            samples: heNeg
        ))

        // 2. Hebrew with English term ("GitHub") via spoken Hebrew + dictionary (§4 & §8)
        let heGit = try synthesizeSaySegment(text: "שלחתי לדניאל את הקישור לגיט האב", voice: "Carmit", tempDir: tempDir)
        clips.append(BenchClip(
            id: "he_english_term",
            category: "עברית עם מונח באנגלית (GitHub)",
            language: .hebrew,
            referenceText: "שלחתי לדניאל את הקישור ל-GitHub",
            mustPreserveTokens: ["GitHub"],
            samples: heGit
        ))

        // 3. Very short 1-word Hebrew ("כן") — B10
        let heYes = try synthesizeSaySegment(text: "כן", voice: "Carmit", tempDir: tempDir)
        clips.append(BenchClip(
            id: "he_one_word_yes",
            category: "מילה בודדת (כן)",
            language: .hebrew,
            referenceText: "כן",
            mustPreserveTokens: ["כן"],
            samples: heYes
        ))

        // 4. Medium Hebrew 8–15s (§11.2)
        let heMed = try synthesizeSaySegment(
            text: "אנחנו בודקים עכשיו הכתבה מקומית על המחשב בלי שום חיבור לענן, וחשוב מאוד שכל מילה במשפט תופיע בשדה הטקסט מיד אחרי הלחיצה השנייה כולל המילה האחרונה",
            voice: "Carmit",
            tempDir: tempDir
        )
        clips.append(BenchClip(
            id: "he_medium_12s",
            category: "עברית 8–15 שניות",
            language: .hebrew,
            referenceText: "אנחנו בודקים עכשיו הכתבה מקומית על המחשב בלי שום חיבור לענן וחשוב מאוד שכל מילה במשפט תופיע בשדה הטקסט מיד אחרי הלחיצה השנייה כולל המילה האחרונה",
            mustPreserveTokens: ["בלי", "האחרונה"],
            samples: heMed
        ))

        // 5. Long Hebrew ~30s continuous with natural pauses (§7, §11.2)
        let pause360ms = [Float](repeating: 0, count: 5760)
        let segA = try synthesizeSaySegment(text: "זהו מבחן הכתבה ארוכה של חצי דקה ברצף כדי לבדוק שהעיבוד ברקע עובד תוך כדי הדיבור", voice: "Carmit", tempDir: tempDir)
        let segB = try synthesizeSaySegment(text: "כאשר המשתמש מדבר משפט אחרי משפט המערכת מקבעת את החלקים שכבר התייצבו בזיכרון", voice: "Carmit", tempDir: tempDir)
        let segC = try synthesizeSaySegment(text: "וברגע שלוחצים לעצור נשאר לפענח רק את הסיום הקצר בלי לאבד אף מילה בסוף המשפט", voice: "Carmit", tempDir: tempDir)
        clips.append(BenchClip(
            id: "he_long_30s",
            category: "עברית ארוכה (~25–30 שניות)",
            language: .hebrew,
            referenceText: "זהו מבחן הכתבה ארוכה של חצי דקה ברצף כדי לבדוק שהעיבוד ברקע עובד תוך כדי הדיבור כאשר המשתמש מדבר משפט אחרי משפט המערכת מקבעת את החלקים שכבר התייצבו בזיכרון וברגע שלוחצים לעצור נשאר לפענח רק את הסיום הקצר בלי לאבד אף מילה בסוף המשפט",
            mustPreserveTokens: ["בזיכרון", "המשפט"],
            samples: segA + pause360ms + segB + pause360ms + segC
        ))

        // 6. Russian (§11 table)
        let ruClip = try synthesizeSaySegment(
            text: "Встреча в пятницу в половине третьего",
            voice: "Milena",
            tempDir: tempDir
        )
        clips.append(BenchClip(
            id: "ru_short",
            category: "רוסית 2–8 שניות",
            language: .russian,
            referenceText: "Встреча в пятницу в половине третьего",
            mustPreserveTokens: ["пятницу", "третьего"],
            samples: ruClip
        ))

        // 7. English (§11 table)
        let enClip = try synthesizeSaySegment(
            text: "Please send the final report to Daniel before Friday",
            voice: "Samantha",
            tempDir: tempDir
        )
        clips.append(BenchClip(
            id: "en_short",
            category: "אנגלית 2–8 שניות",
            language: .english,
            referenceText: "Please send the final report to Daniel before Friday",
            mustPreserveTokens: ["Daniel", "Friday"],
            samples: enClip
        ))

        // 8. Mixed Russian -> Hebrew (§11 table)
        let mixRu = try synthesizeSaySegment(text: "Я отправил тебе ссылку", voice: "Milena", tempDir: tempDir)
        let mixHe = try synthesizeSaySegment(text: "תבדוק שזה נפתח", voice: "Carmit", tempDir: tempDir)
        clips.append(BenchClip(
            id: "mixed_ru_he",
            category: "מעורב (רוסית + עברית)",
            language: .mixed,
            referenceText: "Я отправил тебе ссылку תבדוק שזה נפתח",
            mustPreserveTokens: ["נפתח"],
            samples: mixRu + pause360ms + mixHe
        ))

        return clips
    }
}

enum MetricsMath {
    static func wordErrorRate(reference: String, hypothesis: String) -> Double {
        let refWords = tokenize(reference)
        let hypWords = tokenize(hypothesis)
        guard !refWords.isEmpty else { return hypWords.isEmpty ? 0.0 : 1.0 }

        var dp = Array(repeating: Array(repeating: 0, count: hypWords.count + 1), count: refWords.count + 1)
        for i in 0...refWords.count { dp[i][0] = i }
        for j in 0...hypWords.count { dp[0][j] = j }

        for i in 1...refWords.count {
            for j in 1...hypWords.count {
                if refWords[i - 1] == hypWords[j - 1] {
                    dp[i][j] = dp[i - 1][j - 1]
                } else {
                    dp[i][j] = 1 + min(dp[i - 1][j - 1], min(dp[i - 1][j], dp[i][j - 1]))
                }
            }
        }
        return Double(dp[refWords.count][hypWords.count]) / Double(refWords.count)
    }

    static func tokenize(_ s: String) -> [String] {
        s.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }

    static func currentResidentMemoryMB() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
        let kerr: kern_return_t = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        guard kerr == KERN_SUCCESS else { return 0 }
        return Double(info.resident_size) / (1024.0 * 1024.0)
    }
}

/// Custom single-model pool wrapper allowing us to toggle `enableBackgroundRolling` on/off for controlled baseline vs Track A comparison (§11.2).
actor BenchFixedModelPool: ModelLeaseManaging {
    let descriptor: ModelDescriptor
    let adapter: ASRAdapter

    init(descriptor: ModelDescriptor, adapter: ASRAdapter) {
        self.descriptor = descriptor
        self.adapter = adapter
    }

    func acquireAdapter(modelID: String) async throws -> (adapter: ASRAdapter, descriptor: ModelDescriptor, wasWarm: Bool) {
        let w = await adapter.isWarm
        return (adapter, descriptor, w)
    }

    func releaseLease(modelID: String) async {}
}

/// Adapter decorator that forces `enableBackgroundRolling = false` to measure Post-Stop Full Whisper baseline (§11.2).
actor PostStopOnlyWhisperWrapper: ASRAdapter {
    private let inner: WhisperRollingAdapter
    nonisolated let capabilities: ASRCapabilities
    init(_ inner: WhisperRollingAdapter) {
        self.inner = inner
        self.capabilities = inner.capabilities
    }
    var loadedModel: ModelDescriptor? { get async { await inner.loadedModel } }
    var isWarm: Bool { get async { await inner.isWarm } }
    func validate(_ descriptor: ModelDescriptor) async throws -> ModelDescriptor { try await inner.validate(descriptor) }
    func load(_ model: ModelDescriptor) async throws { try await inner.load(model) }
    func warmUp() async throws { try await inner.warmUp() }
    func begin(_ session: SessionID, options: DecodeOptions) async throws {
        let disabled = DecodeOptions(
            language: options.language,
            translate: options.translate,
            useBeamSearch: options.useBeamSearch,
            promptHints: options.promptHints,
            rollingConfig: options.rollingConfig,
            enableBackgroundRolling: false
        )
        try await inner.begin(session, options: disabled)
    }
    func consume(_ chunk: AudioChunk, session: SessionID) async throws -> PartialResult? {
        try await inner.consume(chunk, session: session)
    }
    func finish(_ session: SessionID, endSample: Int64) async throws -> ASRResult {
        try await inner.finish(session, endSample: endSample)
    }
    func cancel(sessionID: SessionID) async { await inner.cancel(sessionID: sessionID) }
    func unload() async { await inner.unload() }
}

@main
struct JustDaberBenchMain {
    static func main() async {
        let args = CommandLine.arguments
        // A mistyped option used to run the full benchmark and overwrite Benchmark-Report.md.
        let known: Set = ["--recordings", "--reread", "--only", "--ranges", "--hebrew", "--mix", "--external-target-host",
                          "--self-test-ipc", "--external", "--runs"]
        if let unknown = args.dropFirst().first(where: { $0.hasPrefix("--") && !known.contains($0) }) {
            fputs("Unknown option \(unknown). Known: \(known.sorted().joined(separator: " "))\n", stderr)
            exit(2)
        }

        // Dictations kept with "Keep recordings for two weeks", read again by this version.
        if let at = args.firstIndex(of: "--reread") {
            do {
                try await RecordingReread.run(folder: at + 1 < args.count && !args[at + 1].hasPrefix("--") ? URL(fileURLWithPath: args[at + 1], isDirectory: true) : nil,
                                              only: args.firstIndex(of: "--only").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil })
                fflush(stdout)
                _exit(0)
            } catch {
                fputs("Reading again failed: \(error.localizedDescription)\n", stderr)
                _exit(1)
            }
        }
        // Your own voice notes against the fixed script. See RecordingCheck.
        if let at = args.firstIndex(of: "--recordings") {
            guard at + 1 < args.count else { print(RecordingCheck.help); exit(2) }
            func option(_ name: String) -> String? { args.firstIndex(of: name).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
            let only = option("--only") ?? "1,2,3,4", ranges = option("--ranges").map(RecordingCheck.ranges) ?? [:]
            do {
                try await RecordingCheck.run(folder: URL(fileURLWithPath: args[at + 1], isDirectory: ranges.isEmpty),
                                             only: Set(only.split(separator: ",").compactMap { Int($0) }), ranges: ranges,
                                             hebrew: option("--hebrew"), mix: option("--mix"))
                fflush(stdout)
                _exit(0)
            } catch {
                fputs("Recording check failed: \(error.localizedDescription)\n", stderr)
                _exit(1)
            }
        }

        // Mode A: Separate-process isolated external target host (launched by --external / --self-test-ipc)
        if args.contains("--external-target-host") {
            await MainActor.run {
                IsolatedExternalTargetHost.runProcessLoop()
            }
        }

        // Mode B: Deterministic cross-process IPC self-test (no Accessibility permission required)
        if args.contains("--self-test-ipc") {
            do {
                try await ExternalBenchmarkRunner.runSelfTestIPC(executablePath: args[0])
                exit(0)
            } catch {
                fputs("External IPC self-test failed: \(error)\n", stderr)
                exit(1)
            }
        }

        // Mode C: Real End-to-End External-Process Benchmark (uses real MacTextInsertionService -> separate macOS process!)
        if args.contains("--external") {
            let runs: Int = {
                if let idx = args.firstIndex(of: "--runs"), idx + 1 < args.count, let n = Int(args[idx + 1]), n > 0 {
                    return n
                }
                return 5
            }()
            if !MacTextInsertionService.isAutoPasteFullyTrusted(promptIfNeeded: false) {
                try? await ExternalBenchmarkRunner.runExternalSuite(executablePath: args[0], clips: [], warmRepeats: runs)
                exit(0)
            }
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("JustDaberBenchExt_\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            do {
                let clips = try SpeechFixtureGenerator.buildBenchmarkClips(tempDir: tempDir)
                try await ExternalBenchmarkRunner.runExternalSuite(executablePath: args[0], clips: clips, warmRepeats: runs)
                exit(0)
            } catch {
                fputs("External benchmark failed: \(error)\n", stderr)
                exit(1)
            }
        }

        // Default Mode: Internal Engine Comparison Benchmark
        // Initialize NSApplication in accessory mode so InstrumentedTargetWindow can draw real AppKit frames!
        await MainActor.run {
            _ = NSApplication.shared
            NSApp.setActivationPolicy(.accessory)
        }

        let clock = SystemMonotonicClock()
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("JustDaberBench_\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        print("=== JustDaber Real-Time Benchmark on Apple Silicon ===")
        print("Generating offline multi-language spoken fixtures...")

        let clips: [BenchClip]
        do {
            clips = try SpeechFixtureGenerator.buildBenchmarkClips(tempDir: tempDir)
        } catch {
            fputs("Failed to generate speech fixtures: \(error)\n", stderr)
            exit(1)
        }

        let targetWindow = await MainActor.run { InstrumentedTargetWindow(clock: clock) }
        let delivery = InstrumentedBenchDelivery(targetWindow: targetWindow, clock: clock)
        let registry = ModelRegistry()
        let processor = LocalTextProcessor()

        var allResults: [BenchRunResult] = []
        var memoryByModel: [String: Double] = [:]

        // Helper to run a list of clips against a loaded warm adapter at 1x REALTIME wall-clock replay!
        func evaluateTrack(
            trackName: String,
            modelID: String,
            adapter: ASRAdapter,
            descriptor: ModelDescriptor,
            testClips: [BenchClip]
        ) async throws {
            try await adapter.load(descriptor)
            try await adapter.warmUp()
            memoryByModel[trackName] = MetricsMath.currentResidentMemoryMB()

            let settingsDir = tempDir.appendingPathComponent("settings_\(UUID().uuidString)", isDirectory: true)
            let settingsStore = SettingsStore(directory: settingsDir)
            settingsStore.update {
                $0.hebrewModelID = modelID
                $0.multilingualModelID = modelID
            }

            let replayer = RealtimeAudioReplayer()
            let pool = BenchFixedModelPool(descriptor: descriptor, adapter: adapter)
            let recovery = RecoveryStore(clock: clock)
            let metrics = MetricsStore()
            let coordinator = SessionCoordinator(
                settingsStore: settingsStore,
                audioCapture: replayer,
                modelPool: pool,
                textProcessor: processor,
                deliveryService: delivery,
                recoveryStore: recovery,
                metricsStore: metrics,
                clock: clock
            )

            var previousLanguage: DictationLanguageMode? = nil
            for clip in testClips {
                await delivery.reset()
                await replayer.configure(samples: clip.samples, realtime: true)

                let isLangSwitch = (previousLanguage != nil && previousLanguage != clip.language)
                previousLanguage = clip.language

                await coordinator.startDictation(overrideLanguage: clip.language)
                // Stream 100% of spoken frames at exact 1x real-time pace, then press Stop within ~20ms of last phoneme (§11.2)!
                await replayer.waitUntilReplayEmittedAllSamples()
                try? await Task.sleep(nanoseconds: 20_000_000)

                let tStop = clock.nowMilliseconds()
                await coordinator.stopDictation()

                let tVisOpt = await delivery.lastVisibleMs
                let attempts = await delivery.deliveryCount
                let outText = await delivery.lastDeliveredText
                let recs = await metrics.allRecords()
                let lastMetric = recs.last

                // Strict honesty rule: if visibility was not observed after tStop, keep nil ("לא נמדד") — NEVER substitute 0 or internal finish time!
                let internalVisible: Double? = {
                    guard let tVis = tVisOpt, tVis >= tStop else { return nil }
                    return tVis - tStop
                }()
                let stopToReq: Double? = lastMetric?.stopToRequestMs
                let decodeMs: Double? = lastMetric?.finalDecodeMs
                let lagMs: Double? = lastMetric?.draftLagAtStopMs
                let isCold = !(lastMetric?.isWarm ?? true)
                let isUnverified = (lastMetric?.deliveryStatus == DeliveryStatus.unverified.rawValue) || (internalVisible == nil)

                let wer = MetricsMath.wordErrorRate(reference: clip.referenceText, hypothesis: outText)
                let normOut = outText.lowercased()
                let preserved = clip.mustPreserveTokens.allSatisfy { token in
                    normOut.contains(token.lowercased())
                }

                let run = BenchRunResult(
                    trackName: trackName,
                    modelID: modelID,
                    clipID: clip.id,
                    category: clip.category,
                    audioSeconds: clip.durationSeconds,
                    isColdStart: isCold,
                    isLanguageSwitch: isLangSwitch,
                    stopToDecodeDoneMs: decodeMs,
                    stopToRequestMs: stopToReq,
                    internalVisibleMs: internalVisible,
                    externalVisibleMs: nil, // Internal engine comparison only; real external targets measured separately.
                    draftLagMs: lagMs,
                    deliveryAttempts: attempts,
                    isUnverified: isUnverified,
                    outputText: outText,
                    referenceText: clip.referenceText,
                    wer: wer,
                    preservedCriticalTokens: preserved
                )
                allResults.append(run)
                let visLabel = internalVisible.map { String(format: "%.0fms", $0) } ?? "לא נמדד"
                let decLabel = decodeMs.map { String(format: "%.0fms", $0) } ?? "לא נמדד"
                print(String(format: "[%@ · internal] %@ (%.1fs) -> internalVisible=%@ (decode=%@, attempts=%d) WER=%.1f%% preserved=%@ | \"%@\"",
                             trackName, clip.id, clip.durationSeconds, visLabel, decLabel, attempts, wer * 100.0,
                             preserved ? "YES" : "NO", outText))
            }

            await adapter.unload()
        }

        let hebrewClips = clips.filter { $0.language == .hebrew }
        let multiClips = clips.filter { $0.language != .hebrew }

        do {
            // 1. Track A: Whisper Hebrew Rolling-Window (ivrit-turbo-f16 on Metal)
            if let desc = await registry.descriptor(for: "ivrit-turbo-f16") {
                print("\n--- Evaluating Track A: ivrit.ai Whisper Large v3 Turbo (Rolling Window + Metal) ---")
                try await evaluateTrack(
                    trackName: "Whisper-He-Rolling (Track A)",
                    modelID: "ivrit-turbo-f16",
                    adapter: WhisperRollingAdapter(clock: clock),
                    descriptor: desc,
                    testClips: hebrewClips
                )

                // 2. Baseline: Whisper Hebrew Post-Stop Only (no rolling work during speech) on medium & 30s clips
                print("\n--- Evaluating Baseline: ivrit.ai Whisper Post-Stop Only ---")
                let longSub = hebrewClips.filter { $0.id == "he_medium_12s" || $0.id == "he_long_30s" }
                try await evaluateTrack(
                    trackName: "Whisper-He-PostStop-Baseline",
                    modelID: "ivrit-turbo-f16",
                    adapter: PostStopOnlyWhisperWrapper(WhisperRollingAdapter(clock: clock)),
                    descriptor: desc,
                    testClips: longSub
                )
            }

            // 3. Track B: Zipformer2 66M Streaming Hebrew (sherpa-onnx INT8)
            if let desc = await registry.descriptor(for: "zipformer2-he-sherpa-int8") {
                print("\n--- Evaluating Track B: Zipformer2 66M Streaming Hebrew (sherpa-onnx INT8) ---")
                try await evaluateTrack(
                    trackName: "Zipformer2-He-Streaming (Track B)",
                    modelID: "zipformer2-he-sherpa-int8",
                    adapter: SherpaStreamingAdapter(clock: clock),
                    descriptor: desc,
                    testClips: hebrewClips
                )
            }

            // 4. Multilingual Q8 (RU, EN, Mixed)
            if let desc = await registry.descriptor(for: "whisper-turbo-q8") {
                print("\n--- Evaluating Multilingual: Whisper Large v3 Turbo Q8_0 (RU / EN / Mixed) ---")
                try await evaluateTrack(
                    trackName: "Whisper-Multi-Q8 (RU/EN/Mixed)",
                    modelID: "whisper-turbo-q8",
                    adapter: WhisperRollingAdapter(clock: clock),
                    descriptor: desc,
                    testClips: multiClips
                )
            }
        } catch {
            fputs("Benchmark error: \(error)\n", stderr)
            exit(2)
        }

        await MainActor.run { targetWindow.close() }

        // Write structured Markdown report to Benchmark-Report.md in the current folder
        let reportURL = URL(fileURLWithPath: "Benchmark-Report.md")
        let reportMD = buildReportMarkdown(results: allResults, memoryByModel: memoryByModel)
        try? reportMD.write(to: reportURL, atomically: true, encoding: .utf8)
        print("\n[OK] Benchmark report written to: \(reportURL.path)")
    }

    private static func formatOptionalMs(_ value: Double?) -> String {
        guard let v = value else { return "לא נמדד" }
        return String(format: "%.0f מ״ש", v)
    }

    private static func buildReportMarkdown(results: [BenchRunResult], memoryByModel: [String: Double]) -> String {
        var lines: [String] = []
        lines.append("# דוח מדידות מהירות ואיכות מקומי — JustDaber")
        lines.append("")
        lines.append("> **הבהרת שיטת מדידה:** ריצה זו היא **השוואת מנועים פנימית** בשדה AppKit פנימי (`internalVisibleMs`). היא אינה מחליפה מדידת הופעת טקסט ביישומים חיצוניים (Notes / Chrome / WhatsApp), שמדווחת בנפרד או מסומנת **״לא נמדד״** כאשר אין תצפית חיצונית.")
        lines.append("")
        lines.append("## 1. סיכום השוואת מנועים פנימית (מודל חם)")
        lines.append("")
        lines.append("| מסלול | ניסיונות | חציון p50 פנימי | p95 פנימי | הופעה חיצונית | כפילויות | לא מאומתים | WER ממוצע | שימור מפתח | זיכרון RSS |")
        lines.append("|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|")

        let trackOrder = [
            "Whisper-He-Rolling (Track A)",
            "Zipformer2-He-Streaming (Track B)",
            "Whisper-He-PostStop-Baseline",
            "Whisper-Multi-Q8 (RU/EN/Mixed)"
        ]

        for track in trackOrder {
            let group = results.filter { $0.trackName == track }
            guard !group.isEmpty else { continue }
            let observedInternal = group.compactMap(\.internalVisibleMs).sorted()
            let observedExternal = group.compactMap(\.externalVisibleMs).sorted()
            let p50Int = observedInternal.isEmpty ? nil : MetricsStore.nearestRankPercentile(sorted: observedInternal, percentile: 50)
            let p95Int = observedInternal.isEmpty ? nil : MetricsStore.nearestRankPercentile(sorted: observedInternal, percentile: 95)
            let p50Ext = observedExternal.isEmpty ? nil : MetricsStore.nearestRankPercentile(sorted: observedExternal, percentile: 50)
            let duplicates = group.filter { $0.deliveryAttempts > 1 }.count
            let unverified = group.filter(\.isUnverified).count
            let avgWer = group.map(\.wer).reduce(0, +) / Double(group.count) * 100.0
            let preservedRate = Double(group.filter(\.preservedCriticalTokens).count) / Double(group.count) * 100.0
            let mem = memoryByModel[track] ?? 0
            lines.append(String(
                format: "| %@ | %d | %@ | %@ | %@ | %d | %d | %.1f%% | %.0f%% | %.0f MB |",
                track, group.count, formatOptionalMs(p50Int), formatOptionalMs(p95Int), formatOptionalMs(p50Ext),
                duplicates, unverified, avgWer, preservedRate, mem
            ))
        }

        lines.append("")
        lines.append("## 2. פירוט כל תרחישי הבדיקה (שדה פנימי מול חיצוני)")
        lines.append("")
        lines.append("| מסלול | תרחיש | סוג ריצה | פענוח | בקשת הדבקה | הופעה פנימית | הופעה חיצונית | WER | שימור מפתח |")
        lines.append("|---|---|---|---:|---:|---:|---:|---:|:---:|")

        for r in results {
            let runKind = r.isColdStart ? "טעינה קרה" : (r.isLanguageSwitch ? "מעבר שפה" : "מודל חם")
            lines.append(String(
                format: "| %@ | %@ | %@ | %@ | %@ | %@ | %@ | %.1f%% | %@ |",
                r.trackName,
                r.category,
                runKind,
                formatOptionalMs(r.stopToDecodeDoneMs),
                formatOptionalMs(r.stopToRequestMs),
                formatOptionalMs(r.internalVisibleMs),
                formatOptionalMs(r.externalVisibleMs),
                r.wer * 100.0,
                r.preservedCriticalTokens ? "✓" : "✗"
            ))
        }

        lines.append("")
        lines.append("## 3. יעד חיצוני שטרם נמדד מול מדידה פנימית")
        lines.append("- **יעד למודל חם ביעד חיצוני:** חציון `<= 500 מ״ש` ולפחות `95/100` ניסיונות שבהם הטקסט המלא מופיע פעם אחת ביעד הנכון בתוך פחות משנייה (Notes / Chrome / WhatsApp).")
        lines.append("- **סטטוס מדידה חיצונית (Notes / Chrome / WhatsApp):** **לא נמדד** בריצה פנימית זו — אין להסיק ממדידות פנימיות על עמידה ביעד ההדבקה החיצונית.")
        lines.append("")
        return lines.joined(separator: "\n")
    }
}
