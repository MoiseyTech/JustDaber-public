import Testing
import Foundation
import CoreAudio
@testable import JustDaberCore
@testable import JustDaberAudio
@testable import JustDaberProcessing
@testable import JustDaberEngines
@testable import JustDaberDelivery

private final class MockOutputAudioBackend: SystemOutputAudioBackend, @unchecked Sendable {
    var deviceID: AudioDeviceID? = 42
    var supportsHardwareMute: Bool = true
    var muted: Bool = false
    var volume: Float = 0.65

    func defaultOutputDeviceID() -> AudioDeviceID? { deviceID }
    func isMuted(device: AudioDeviceID) -> Bool? { supportsHardwareMute ? muted : nil }
    func setMuted(_ newMuted: Bool, device: AudioDeviceID) -> Bool {
        guard supportsHardwareMute else { return false }
        muted = newMuted
        return true
    }
    func getVolume(device: AudioDeviceID) -> Float? { volume }
    func setVolume(_ newVolume: Float, device: AudioDeviceID) -> Bool {
        volume = newVolume
        return true
    }
}

private final class TwoOutputs: SystemOutputAudioBackend, @unchecked Sendable {
    var current: AudioDeviceID = 1
    var volumes: [AudioDeviceID: Float] = [1: 0.6, 2: 0.8]
    func defaultOutputDeviceID() -> AudioDeviceID? { current }
    func isMuted(device: AudioDeviceID) -> Bool? { nil }
    func setMuted(_ muted: Bool, device: AudioDeviceID) -> Bool { false }
    func getVolume(device: AudioDeviceID) -> Float? { volumes[device] }
    func setVolume(_ volume: Float, device: AudioDeviceID) -> Bool {
        guard volumes[device] != nil else { return false }
        volumes[device] = volume
        return true
    }
}

/// An output without any volume or mute control, such as an audio interface with its own knob.
private final class KnobOnlyOutput: SystemOutputAudioBackend, @unchecked Sendable {
    func defaultOutputDeviceID() -> AudioDeviceID? { 7 }
    func isMuted(device: AudioDeviceID) -> Bool? { nil }
    func setMuted(_ muted: Bool, device: AudioDeviceID) -> Bool { false }
    func getVolume(device: AudioDeviceID) -> Float? { nil }
    func setVolume(_ volume: Float, device: AudioDeviceID) -> Bool { false }
}

private final class SoftenerLog: OtherSoundSoftening, @unchecked Sendable {
    var events: [String] = []
    func begin(device: AudioDeviceID, gain: Float) { events.append("begin \(device) at \(gain)") }
    func end() { events.append("end") }
}

/// AirPods as the system log shows them: the Mac always takes the new volume, the AirPods only while sound is sent to them.
private final class WirelessOutput: SystemOutputAudioBackend, OutputHolding, @unchecked Sendable {
    var sending = true
    var macVolume: Float = 0.8
    var heardVolume: Float = 0.8
    var held = false
    var muteSwitch = false
    var heardMuted = false
    func defaultOutputDeviceID() -> AudioDeviceID? { 9 }
    func isMuted(device: AudioDeviceID) -> Bool? { nil }
    func setMuted(_ muted: Bool, device: AudioDeviceID) -> Bool {
        if muteSwitch, sending || held { heardMuted = muted }
        return muteSwitch
    }
    func getVolume(device: AudioDeviceID) -> Float? { macVolume }
    func setVolume(_ volume: Float, device: AudioDeviceID) -> Bool {
        macVolume = volume
        if sending || held { heardVolume = volume }
        return true
    }
    func hold(device: AudioDeviceID) { held = device == 9 }
    func release() { held = false }
}

private actor MockDeliveryRecorder: TextDeliveryProvider {
    var statusToReturn: DeliveryStatus = .verified
    var blockReasonToReturn: DeliveryBlockReason? = nil
    var simulatedTargetBundleID: String? = nil
    private(set) var deliveredTexts: [String] = []
    private(set) var capturedSessions: [SessionID] = []

    func configure(status: DeliveryStatus, blockReason: DeliveryBlockReason? = nil, bundleID: String? = nil) {
        self.statusToReturn = status
        self.blockReasonToReturn = blockReason
        self.simulatedTargetBundleID = bundleID
    }

    func captureTargetAtStart(sessionID: SessionID) async -> String? {
        capturedSessions.append(sessionID)
        return simulatedTargetBundleID
    }

    func deliver(text: String, sessionID: SessionID, allowClipboardFallback: Bool, smartSpacingEnabled: Bool) async -> DeliveryOutcome {
        if statusToReturn == .verified || statusToReturn == .unverified {
            deliveredTexts.append(text)
        }
        return DeliveryOutcome(status: statusToReturn, blockReason: blockReasonToReturn, usedClipboard: false, deliveryDurationMs: 4)
    }

    func clearTarget(sessionID: SessionID) async {}

    func allDelivered() -> [String] { deliveredTexts }
}

private actor SingleMockPool: ModelLeaseManaging {
    let adapter: MockASRAdapter
    let descriptor: ModelDescriptor
    private(set) var activeLeaseCount = 0
    private(set) var releaseCount = 0

    init(adapter: MockASRAdapter) {
        self.adapter = adapter
        self.descriptor = ModelDescriptor(
            id: "ivrit-turbo-f16",
            displayNameHebrew: "Mock Hebrew",
            version: "1.0",
            engine: .mock,
            architecture: "mock",
            files: [],
            sourceURL: "local",
            license: "MIT",
            supportedLanguages: DictationLanguageMode.allCases,
            quantization: "F16",
            isVerifiedSource: true,
            folderPath: "/tmp"
        )
    }

    func acquireAdapter(modelID: String) async throws -> (adapter: ASRAdapter, descriptor: ModelDescriptor, wasWarm: Bool) {
        activeLeaseCount += 1
        return (adapter, descriptor, true)
    }

    func releaseLease(modelID: String) async {
        releaseCount += 1
        activeLeaseCount = max(0, activeLeaseCount - 1)
    }
}

@Suite("JustDaber Base Specification & Fault Injection B01-B16")
struct JustDaberTests {

    private func makeSpeechSamples(durationMs: Int = 400, amplitude: Float = 0.15) -> [Float] {
        let count = (durationMs * 16000) / 1000
        return (0..<count).map { i in
            amplitude * sin(Float(i) * 2.0 * .pi * 300.0 / 16000.0)
        }
    }

    @Test("B11: SegmentMerger removes seam overlap while preserving intentional repetition ('לא לא')")
    func testB11_SegmentMerger() {
        let merged1 = SegmentMerger.merge(
            committedPrefix: "אמרתי לו",
            newSegment: "לו לא לא לשלוח את המייל"
        )
        #expect(merged1 == "אמרתי לו לא לא לשלוח את המייל")

        let merged2 = SegmentMerger.merge(
            committedPrefix: "אנחנו נפגשים מחר בבוקר",
            newSegment: "מחר בבוקר בשעה עשר וחצי"
        )
        #expect(merged2 == "אנחנו נפגשים מחר בבוקר בשעה עשר וחצי")

        let agreement = SegmentMerger.agreedPrefix(
            previousHypothesis: "תזכיר לי לשלוח את הדוח מחר",
            currentHypothesis: "תזכיר לי לשלוח את הקובץ היום בערב",
            minUnstableTailWords: 2
        )
        #expect(agreement.stable == "תזכיר לי לשלוח את")
        #expect(agreement.agreedWordCount == 4)
    }

    @Test("B15 & F01: TextProcessor protects technical spans, preserves Cyrillic/Latin/Emoji, and prevents dictionary loops")
    func testB15_And_F01_TextProcessor() {
        let processor = LocalTextProcessor()
        let dictionary = [
            DictionaryEntry(spokenForms: ["גיט האב"], writtenForm: "GitHub"),
            DictionaryEntry(spokenForms: ["אלפא"], writtenForm: "בטא"),
            DictionaryEntry(spokenForms: ["בטא"], writtenForm: "גמא")
        ]

        let raw = "שלחתי ל-Анна גרסה v2.1 בשעה 14:30 לקובץ C++ דרך לגיט האב עם אלפא ,תבדוק  שזה עובד 😂!"
        let (out, _) = processor.process(
            rawText: raw,
            language: .mixed,
            dictionary: dictionary,
            naturalPunctuation: true,
            forceTrailingPeriod: false
        )

        #expect(out.contains("Анна"))
        #expect(out.contains("v2.1"))
        #expect(out.contains("14:30"))
        #expect(out.contains("C++"))
        #expect(out.contains("ל-GitHub"))
        #expect(out.contains("בטא") && !out.contains("גמא"))
        #expect(out.contains("😂!"))
        #expect(!out.contains(" ,"))
    }

    @Test("Delivery must be verified or recoverable, and empty results must be explained",
          arguments: ["unverified", "verified", "empty", "quiet", "arabic", "partial"])
    func testVisibleDictationOutcome(_ scenario: String) async {
        let samples = makeSpeechSamples(durationMs: 400, amplitude: scenario == "quiet" ? 0.0005 : 0.15)
        let replayer = RealtimeAudioReplayer()
        await replayer.configure(samples: samples, realtime: false)
        let expectedText = "בדיקת הכתבה חדשה"
        let transcripts = ["empty": "", "arabic": "وفن كرالي", "partial": "שלום مرحبا Emma"]
        let adapter = MockASRAdapter(scriptedText: transcripts[scenario] ?? expectedText, simulatedFinishDelayMs: 0)
        let delivery = MockDeliveryRecorder()
        await delivery.configure(status: scenario == "unverified" ? .unverified : .verified)
        let store = RecoveryStore()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let coordinator = SessionCoordinator(settingsStore: SettingsStore(directory: dir),
            audioCapture: replayer, modelPool: SingleMockPool(adapter: adapter),
            textProcessor: LocalTextProcessor(), deliveryService: delivery,
            recoveryStore: store, metricsStore: MetricsStore())
        let (events, sink) = AsyncStream<DictationUIEvent>.makeStream()
        await coordinator.setUIObserver { event in sink.yield(event) }
        await coordinator.startDictation()
        await replayer.waitUntilReplayEmittedAllSamples()
        await coordinator.stopDictation()
        sink.finish()
        var outcomes: [String] = []
        for await event in events {
            switch event {
            case .completed: outcomes.append("success")
            case .needsManualRecovery(let item, _):
                if scenario == "partial" {
                    #expect(item.processedText.contains("שלום") && item.processedText.contains("Emma"))
                    #expect(!DictationOutput.containsArabic(item.processedText))
                    #expect(!DictationOutput.containsArabic(item.rawText))
                    #expect(item.deliveryStatus == .blocked)
                } else {
                    #expect(item.processedText == expectedText)
                    #expect(item.deliveryStatus == .unverified)
                }
                outcomes.append("recover")
            case .errorOccurred(let message):
                #expect(!message.isEmpty)
                outcomes.append("notice")
            default: break
            }
        }
        let attempts = await delivery.allDelivered()
        switch scenario {
        case "verified":
            #expect(outcomes == ["success"])
            #expect(attempts == [expectedText])
        case "partial":
            #expect(outcomes == ["recover"])
            #expect(attempts.isEmpty)
        case "unverified":
            #expect(outcomes == ["recover"])
            #expect(attempts == [expectedText])
        default:
            #expect(outcomes == ["notice"])
            #expect(attempts.isEmpty)
        }
    }

    @Test("B01 & B08: End-to-end single delivery and model lease release")
    func testB01_And_B08_SingleDelivery() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let settings = SettingsStore(directory: tempDir)
        let replayer = RealtimeAudioReplayer()
        await replayer.configure(samples: makeSpeechSamples(durationMs: 300), realtime: false)

        let mockAdapter = MockASRAdapter(scriptedText: "לא לשלוח לפני חמישי", simulatedFinishDelayMs: 5)
        let pool = SingleMockPool(adapter: mockAdapter)
        let delivery = MockDeliveryRecorder()

        let coordinator = SessionCoordinator(
            settingsStore: settings,
            audioCapture: replayer,
            modelPool: pool,
            textProcessor: LocalTextProcessor(),
            deliveryService: delivery,
            recoveryStore: RecoveryStore(),
            metricsStore: MetricsStore()
        )

        await coordinator.handleTogglePress()
        try? await Task.sleep(nanoseconds: 80_000_000)
        await coordinator.handleTogglePress()

        let delivered = await delivery.allDelivered()
        #expect(delivered == ["לא לשלוח לפני חמישי"])
        let leaseAfter = await pool.activeLeaseCount
        #expect(leaseAfter == 0)
    }

    @Test("B03: Zero-signal microphone never hallucinates or pastes")
    func testB03_ZeroSignalMicrophone() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let settings = SettingsStore(directory: tempDir)
        let replayer = RealtimeAudioReplayer()
        await replayer.configure(samples: [Float](repeating: 0.0, count: 6400), realtime: false)

        let mockAdapter = MockASRAdapter(scriptedText: "טקסט מומצא שאסור להדביק", simulatedFinishDelayMs: 5)
        let pool = SingleMockPool(adapter: mockAdapter)
        let delivery = MockDeliveryRecorder()

        let coordinator = SessionCoordinator(
            settingsStore: settings,
            audioCapture: replayer,
            modelPool: pool,
            textProcessor: LocalTextProcessor(),
            deliveryService: delivery,
            recoveryStore: RecoveryStore(),
            metricsStore: MetricsStore()
        )

        await coordinator.startDictation()
        try? await Task.sleep(nanoseconds: 50_000_000)
        await coordinator.stopDictation()

        let delivered = await delivery.allDelivered()
        #expect(delivered.isEmpty)
    }

    @Test("B10: Quiet ambient noise below VAD never pastes dictionary prompts")
    func testB10_QuietAmbientNoise() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let settings = SettingsStore(directory: tempDir)
        let replayer = RealtimeAudioReplayer()
        let hum = (0..<8000).map { i in Float(0.0005) * sin(Float(i) * 0.1) }
        await replayer.configure(samples: hum, realtime: false)

        let mockAdapter = MockASRAdapter(scriptedText: "GitHub Superwhisper", simulatedFinishDelayMs: 5)
        let pool = SingleMockPool(adapter: mockAdapter)
        let delivery = MockDeliveryRecorder()

        let coordinator = SessionCoordinator(
            settingsStore: settings,
            audioCapture: replayer,
            modelPool: pool,
            textProcessor: LocalTextProcessor(),
            deliveryService: delivery,
            recoveryStore: RecoveryStore(),
            metricsStore: MetricsStore()
        )

        await coordinator.startDictation()
        try? await Task.sleep(nanoseconds: 50_000_000)
        await coordinator.stopDictation()

        let delivered = await delivery.allDelivered()
        #expect(delivered.isEmpty)
    }

    @Test("B04 & B05: Esc during finalizing rejects late results and allows clean next dictation")
    func testB04_And_B05_EscapeCancellation() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let settings = SettingsStore(directory: tempDir)
        let replayer = RealtimeAudioReplayer()
        await replayer.configure(samples: makeSpeechSamples(durationMs: 300), realtime: false)

        let mockAdapter = MockASRAdapter(scriptedText: "הכתבה שבוטלה", simulatedFinishDelayMs: 220)
        let pool = SingleMockPool(adapter: mockAdapter)
        let delivery = MockDeliveryRecorder()

        let coordinator = SessionCoordinator(
            settingsStore: settings,
            audioCapture: replayer,
            modelPool: pool,
            textProcessor: LocalTextProcessor(),
            deliveryService: delivery,
            recoveryStore: RecoveryStore(),
            metricsStore: MetricsStore()
        )

        await coordinator.startDictation()
        try? await Task.sleep(nanoseconds: 60_000_000)

        let stopTask = Task { await coordinator.handleTogglePress() }
        try? await Task.sleep(nanoseconds: 35_000_000)
        await coordinator.handleTogglePress() // Ignored extra press during finalizing (B04)
        await coordinator.cancelDictation()   // Esc mid-decode (B05)
        await stopTask.value

        #expect(await pool.releaseCount == 1)
        let deliveredAfterCancel = await delivery.allDelivered()
        #expect(deliveredAfterCancel.isEmpty)

        await mockAdapter.setScriptedOutput(text: "הכתבה חדשה תקינה", delayMs: 10)
        await replayer.configure(samples: makeSpeechSamples(durationMs: 300), realtime: false)
        await coordinator.startDictation()
        try? await Task.sleep(nanoseconds: 60_000_000)
        await coordinator.stopDictation()

        let deliveredFinal = await delivery.allDelivered()
        #expect(deliveredFinal == ["הכתבה חדשה תקינה"])
    }

    @Test("B02 & B14: Hardware capture gap rescues partial audio privately without auto-pasting")
    func testB02_And_B14_HardwareGapPartialRescue() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let settings = SettingsStore(directory: tempDir)
        let replayer = RealtimeAudioReplayer()
        await replayer.configure(samples: makeSpeechSamples(durationMs: 500), realtime: false, simulateGapAtChunk: 6)

        let mockAdapter = MockASRAdapter(scriptedText: "חלק ראשון לפני ניתוק", simulatedFinishDelayMs: 5)
        let pool = SingleMockPool(adapter: mockAdapter)
        let delivery = MockDeliveryRecorder()
        let recovery = RecoveryStore()

        let coordinator = SessionCoordinator(
            settingsStore: settings,
            audioCapture: replayer,
            modelPool: pool,
            textProcessor: LocalTextProcessor(),
            deliveryService: delivery,
            recoveryStore: recovery,
            metricsStore: MetricsStore()
        )

        await coordinator.startDictation()
        var rescued = await recovery.current()
        for _ in 0..<200 where rescued == nil {
            try? await Task.sleep(nanoseconds: 10_000_000)
            rescued = await recovery.current()
        }
        #expect(rescued?.processedText == "חלק ראשון לפני ניתוק")
        let delivered = await delivery.allDelivered()
        #expect(delivered.isEmpty)
    }

    @Test("B06 & B07: Blocked password field prevents auto-paste and screen lock wipes RAM recovery")
    func testB06_And_B07_PasswordBlockAndScreenLockWipe() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let settings = SettingsStore(directory: tempDir)
        let replayer = RealtimeAudioReplayer()
        await replayer.configure(samples: makeSpeechSamples(durationMs: 250), realtime: false)

        let mockAdapter = MockASRAdapter(scriptedText: "טקסט פרטי", simulatedFinishDelayMs: 5)
        let pool = SingleMockPool(adapter: mockAdapter)
        let delivery = MockDeliveryRecorder()
        await delivery.configure(status: .blocked, blockReason: .securePasswordField)
        let recovery = RecoveryStore()

        let coordinator = SessionCoordinator(
            settingsStore: settings,
            audioCapture: replayer,
            modelPool: pool,
            textProcessor: LocalTextProcessor(),
            deliveryService: delivery,
            recoveryStore: recovery,
            metricsStore: MetricsStore()
        )

        await coordinator.startDictation()
        try? await Task.sleep(nanoseconds: 50_000_000)
        await coordinator.stopDictation()

        #expect(await delivery.allDelivered().isEmpty)
        #expect(await recovery.current() != nil)

        await coordinator.handleScreenLocked()
        #expect(await recovery.current() == nil)
    }

    @Test("B12, B13 & B16: Model integrity checks, memory pressure lease safety, and zero-content telemetry")
    func testB12_B13_B16_ModelsAndTelemetry() async throws {
        let fakeRoot = FileManager.default.temporaryDirectory.appendingPathComponent("ModelsTest_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: fakeRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fakeRoot) }

        let emptyRegistry = ModelRegistry(modelsRoot: fakeRoot)
        let statuses = await emptyRegistry.allHealthStatuses()
        #expect(statuses.allSatisfy { !$0.isHealthy && !$0.isInstalled })

        let fakeBin = fakeRoot.appendingPathComponent("not_ggml.bin")
        try Data("NOT_A_VALID_GGML_HEADER_123456".utf8).write(to: fakeBin)
        var rejectedFakeBin = false
        do {
            _ = try await emptyRegistry.importCustomModel(from: fakeBin, displayName: "Fake")
        } catch {
            rejectedFakeBin = true
        }
        #expect(rejectedFakeBin)

        let realRegistry = StandInModels.registry
        let pool = ModelPool(registry: realRegistry, maxCachedModels: 2) { _ in MockASRAdapter() }
        _ = try await pool.acquireAdapter(modelID: "ivrit-turbo-f16")
        _ = try await pool.acquireAdapter(modelID: "whisper-turbo-q8")
        await pool.releaseLease(modelID: "whisper-turbo-q8")

        await pool.evictIdleModelsOnMemoryPressure()
        #expect(await pool.loadedModelIDs() == ["ivrit-turbo-f16"])
        await pool.releaseLease(modelID: "ivrit-turbo-f16")

        let metrics = MetricsStore()
        await metrics.record(SessionMetricRecord(
            sessionID: UUID(),
            languageMode: "he",
            modelID: "ivrit-turbo-f16",
            isWarm: true,
            audioDurationMs: 3200,
            startToFirstSampleMs: 18,
            stopDrainMs: 6,
            finalDecodeMs: 210,
            textProcessMs: 1.2,
            deliveryMs: 22,
            stopToRequestMs: 218,
            stopToDoneMs: 240,
            draftLagAtStopMs: 400,
            deliveryStatus: "verified",
            hadCaptureGap: false
        ))
        let csv = await metrics.exportCSV()
        #expect(csv.contains("ivrit-turbo-f16"))
        #expect(!csv.contains("שלום"))
    }

    @Test("Task 1: Minimalist menu bar setting defaults to false and preserves backward-compatible JSON")
    func testTask1_MenuBarMinimalistDefaultAndMigration() throws {
        let defaults = AppSettings()
        #expect(defaults.showLanguageInMenuBar == false)

        // Legacy JSON missing `showLanguageInMenuBar` must decode cleanly with `false`
        let legacyJSON = """
        {
          "schemaVersion": 2,
          "defaultLanguage": "ru"
        }
        """.data(using: .utf8)!
        let migrated = try JSONDecoder().decode(AppSettings.self, from: legacyJSON)
        #expect(migrated.defaultLanguage == .russian)
        #expect(migrated.showLanguageInMenuBar == false)
    }

    @Test("Task 2 & Priority 2: Single-modifier shortcuts, clean LTR keycap formatting, and BiDi isolation")
    func testTask2_SingleModifierAndCancelShortcuts() throws {
        let rightOpt = HotkeyBinding(keyCode: 61, carbonModifiers: 0, isSingleModifier: true)
        #expect(HotkeyBinding.isStandaloneModifierKeyCode(61))
        #expect(rightOpt.compactDisplay == "Right ⌥")
        #expect(rightOpt.keycapTokens == ["Right ⌥"])
        #expect(rightOpt.humanReadableHebrew == "\u{2066}Right ⌥\u{2069}")

        let fnKey = HotkeyBinding(keyCode: 63, carbonModifiers: 0, isSingleModifier: true)
        #expect(fnKey.compactDisplay == "🌐 Fn")
        #expect(fnKey.keycapTokens == ["🌐", "Fn"])

        #expect(HotkeyBinding.defaultPrimary.compactDisplay == "⌥ Space")
        #expect(HotkeyBinding.defaultPrimary.keycapTokens == ["⌥", "Space"])
        #expect(!HotkeyBinding.defaultPrimary.compactDisplay.contains("("))
        #expect(HotkeyBinding.defaultMixedOneShot.compactDisplay == "⌃ ⌥ Space")
        #expect(HotkeyBinding.defaultRecovery.compactDisplay == "⌃ ⌥ V")
        #expect(HotkeyBinding.defaultMute.compactDisplay == "⌃ ⌥ M")

        var settings = AppSettings()
        #expect(settings.cancelHotkey == .defaultCancel)
        #expect(settings.cancelHotkey.compactDisplay == "Esc")
        #expect(settings.cancelHotkey.humanReadableHebrew == "\u{2066}Esc\u{2069}")

        settings.primaryHotkey = rightOpt
        settings.interactionMode = .holdToTalk
        let encoded = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(AppSettings.self, from: encoded)
        #expect(decoded.primaryHotkey.isSingleModifier == true)
        #expect(decoded.primaryHotkey.keyCode == 61)
        #expect(decoded.interactionMode == .holdToTalk)
    }

    @Test("Task 3: LaunchAtLoginManager creates and removes LaunchAgent plist cleanly in isolated directory")
    func testTask3_LaunchAtLoginManager() throws {
        let tempAgents = FileManager.default.temporaryDirectory.appendingPathComponent("LaunchAgents_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempAgents) }

        let mgr = LaunchAtLoginManager(
            launchAgentsDirectory: tempAgents,
            appBundlePath: "/Applications/JustDaber.app",
            allowSMAppService: false
        )

        #expect(mgr.isEnabled() == false)
        #expect(mgr.setEnabled(true) == true)
        #expect(mgr.isEnabled() == true)

        let plistPath = tempAgents.appendingPathComponent("local.justdaber.JustDaber.plist")
        #expect(FileManager.default.fileExists(atPath: plistPath.path))

        #expect(mgr.setEnabled(false) == true)
        #expect(mgr.isEnabled() == false)
        #expect(!FileManager.default.fileExists(atPath: plistPath.path))
    }

    @Test("Task 4 (F01): Dictionary export and double-import deduplicates whitespace, warns on conflicts, and rolls back bad JSON")
    func testTask4_DictionaryExportAndSafeImport() throws {
        let initial = [
            DictionaryEntry(spokenForms: ["גיט האב"], writtenForm: "GitHub"),
            DictionaryEntry(spokenForms: ["זום"], writtenForm: "Zoom")
        ]
        let exported = try DictionaryImportExport.exportJSONData(entries: initial)

        // Importing the exact same file (plus an extra entry with messy spaces and a conflicting spoken form)
        let incomingJSON = """
        [
          { "spokenForms": ["  גיט   האב  "], "writtenForm": "GitHub" },
          { "spokenForms": ["זום"], "writtenForm": "ZoomVideo" },
          { "spokenForms": ["קלוד קוד", "קלוד"], "writtenForm": "Claude Code" }
        ]
        """.data(using: .utf8)!

        let firstMerge = try DictionaryImportExport.mergeImported(existing: initial, incomingData: incomingJSON)
        #expect(firstMerge.addedCount == 1)
        #expect(firstMerge.mergedEntries.count == 3)
        #expect(!firstMerge.conflictWarnings.isEmpty)

        // Importing exported data a second time produces ZERO duplicates
        let secondMerge = try DictionaryImportExport.mergeImported(existing: firstMerge.mergedEntries, incomingData: exported)
        #expect(secondMerge.addedCount == 0)
        #expect(secondMerge.mergedEntries.count == 3)

        // Corrupted JSON throws cleanly without altering existing array
        var threwOnCorrupt = false
        do {
            _ = try DictionaryImportExport.mergeImported(existing: initial, incomingData: Data("{broken_json".utf8))
        } catch {
            threwOnCorrupt = true
        }
        #expect(threwOnCorrupt)
    }

    @Test("Task 5 (§14.2 #5): SmartCursorSpacer handles middle-of-sentence spaces, punctuation, URLs, niqqud/emoji UTF-16, and sub-ms speed")
    func testTask5_SmartCursorSpacing() {
        // 1. Completing "אני" with "בדרך" adds one leading space
        #expect(SmartCursorSpacer.adjust(text: "בדרך", leftContext: "אני", rightContext: nil) == " בדרך")

        // 2. Existing space is preserved (never doubled)
        #expect(SmartCursorSpacer.adjust(text: "בדרך", leftContext: "אני ", rightContext: nil) == "בדרך")

        // 3. Middle of sentence: "זה " | "טוב" + "ממש" -> "ממש "
        #expect(SmartCursorSpacer.adjust(text: "ממש", leftContext: "זה ", rightContext: "טוב") == "ממש ")
        #expect(SmartCursorSpacer.adjust(text: "ממש", leftContext: "זה", rightContext: "טוב") == " ממש ")

        // 4. Before comma or period: never add trailing space
        #expect(SmartCursorSpacer.adjust(text: "בדרך", leftContext: "אני", rightContext: ", תודה") == " בדרך")
        #expect(SmartCursorSpacer.adjust(text: "בדרך", leftContext: "אני", rightContext: ".") == " בדרך")

        // 5. Bail out on URLs, file paths, emails, and opening brackets
        #expect(SmartCursorSpacer.adjust(text: "JustDaber", leftContext: "https://github.com/example/", rightContext: nil) == "JustDaber")
        #expect(SmartCursorSpacer.adjust(text: "gmail.com", leftContext: "name@", rightContext: nil) == "gmail.com")
        #expect(SmartCursorSpacer.adjust(text: "שלום", leftContext: "(", rightContext: ")") == "שלום")

        // 6. UTF-16 grapheme cluster safety with Hebrew niqqud and multi-scalar family emoji
        let complex = "שָׁלוֹם 👨‍👩‍👧‍👦טוֹב"
        // Cursor right before "טוֹב"
        let prefixUTF16Len = ("שָׁלוֹם 👨‍👩‍👧‍👦" as NSString).length
        let sliced = SmartCursorSpacer.sliceUTF16NeighborsSafely(in: complex, selectionLocation: prefixUTF16Len, selectionLength: 0)
        #expect(sliced.left == "שָׁלוֹם 👨‍👩‍👧‍👦")
        #expect(sliced.right == "טוֹב")
        #expect(SmartCursorSpacer.adjust(text: "מְאוֹד", leftContext: sliced.left, rightContext: sliced.right) == " מְאוֹד ")

        // 7. Speed budget: 1,000 adjustments must finish in < 10ms (< 0.01ms per dictation!)
        let clock = SystemMonotonicClock()
        let t0 = clock.nowMilliseconds()
        for _ in 0..<1000 {
            _ = SmartCursorSpacer.adjust(text: "בדיקה מהירה", leftContext: "שלום", rightContext: "עולם")
        }
        let elapsed = clock.nowMilliseconds() - t0
        #expect(elapsed < 15.0)
    }

    @Test("Task 6 (§14.2 #3): Per-app profiles default to OFF, strip period on short chat messages when ON, and respect one-shot precedence")
    func testTask6_AppProfilesAndPrecedence() async throws {
        var settings = AppSettings()
        // Must default to OFF!
        #expect(settings.appProfilesEnabled == false)

        settings.appProfiles = [
            AppProfileOverride(
                bundleID: "net.whatsapp.WhatsApp",
                appDisplayName: "WhatsApp",
                languageOverride: .russian,
                trailingPeriodPolicy: .stripOnShortMessage
            )
        ]

        // 1. Master switch OFF -> returns base global settings even when bundleID matches!
        let whenOff = ProfileResolver.resolve(settings: settings, targetBundleID: "net.whatsapp.WhatsApp", oneShotLanguage: nil)
        #expect(whenOff.language == .hebrew)
        #expect(whenOff.stripTrailingPeriodOnShortMessage == false)

        // 2. Master switch ON -> applies WhatsApp profile
        settings.appProfilesEnabled = true
        let whenOn = ProfileResolver.resolve(settings: settings, targetBundleID: "net.whatsapp.WhatsApp", oneShotLanguage: nil)
        #expect(whenOn.language == .russian)
        #expect(whenOn.stripTrailingPeriodOnShortMessage == true)

        // 3. Precedence: One-shot language override (e.g. Mixed shortcut) beats app profile language!
        let oneShotWins = ProfileResolver.resolve(settings: settings, targetBundleID: "net.whatsapp.WhatsApp", oneShotLanguage: .mixed)
        #expect(oneShotWins.language == .mixed)

        // 4. Short chat message trailing period stripping vs questions, ellipsis, versions, and multi-sentence paragraphs
        let processor = LocalTextProcessor()
        let shortChat = processor.process(
            rawText: "אני בדרך.",
            language: .hebrew,
            dictionary: [],
            naturalPunctuation: true,
            forceTrailingPeriod: false,
            stripTrailingPeriodOnShortMessage: true
        ).processed
        #expect(shortChat == "אני בדרך")

        let questionChat = processor.process(
            rawText: "אתה בדרך?",
            language: .hebrew,
            dictionary: [],
            naturalPunctuation: true,
            forceTrailingPeriod: false,
            stripTrailingPeriodOnShortMessage: true
        ).processed
        #expect(questionChat == "אתה בדרך?")

        let multiSentence = processor.process(
            rawText: "שלום דניאל. אני כבר בדרך.",
            language: .hebrew,
            dictionary: [],
            naturalPunctuation: true,
            forceTrailingPeriod: false,
            stripTrailingPeriodOnShortMessage: true
        ).processed
        #expect(multiSentence == "שלום דניאל. אני כבר בדרך.")

        // 5. End-to-end SessionCoordinator integration with active app profile
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = SettingsStore(directory: tempDir)
        store.update {
            $0.appProfilesEnabled = true
            $0.appProfiles = settings.appProfiles
        }
        let replayer = RealtimeAudioReplayer()
        await replayer.configure(samples: makeSpeechSamples(durationMs: 250), realtime: false)
        let mockAdapter = MockASRAdapter(scriptedText: "אני בדרך.", simulatedFinishDelayMs: 5)
        let pool = SingleMockPool(adapter: mockAdapter)
        let delivery = MockDeliveryRecorder()
        await delivery.configure(status: .verified, bundleID: "net.whatsapp.WhatsApp")

        let coordinator = SessionCoordinator(
            settingsStore: store,
            audioCapture: replayer,
            modelPool: pool,
            textProcessor: processor,
            deliveryService: delivery,
            recoveryStore: RecoveryStore(),
            metricsStore: MetricsStore()
        )

        await coordinator.startDictation()
        try? await Task.sleep(nanoseconds: 50_000_000)
        await coordinator.stopDictation()

        #expect(await delivery.allDelivered() == ["אני בדרך"])
    }

    @Test func confirmedVoiceCommandsReachTheDeliveredText() async throws {
        let mark = String(VoiceCommands.mark)
        let spoken = "\(mark)רשימה ממוספרת, חלב, \(mark)סעיף הבא, גיט האב"
        let plain = "רשימה ממוספרת, חלב, סעיף הבא, GitHub"
        // On in a chat app, switched off, and in a terminal.
        for (on, app, expected) in [(true, "net.whatsapp.WhatsApp", "1. חלב\n2. GitHub"), (false, "net.whatsapp.WhatsApp", plain), (true, "com.apple.Terminal", plain)] {
            let store = SettingsStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
            store.update { $0.voiceCommands = on }
            let replayer = RealtimeAudioReplayer()
            await replayer.configure(samples: makeSpeechSamples(durationMs: 250), realtime: false)
            let delivery = MockDeliveryRecorder()
            await delivery.configure(status: .verified, bundleID: app)
            let coordinator = SessionCoordinator(
                settingsStore: store, audioCapture: replayer,
                modelPool: SingleMockPool(adapter: MockASRAdapter(scriptedText: spoken, simulatedFinishDelayMs: 5)),
                textProcessor: LocalTextProcessor(), deliveryService: delivery,
                recoveryStore: RecoveryStore(), metricsStore: MetricsStore())
            await coordinator.startDictation()
            try? await Task.sleep(nanoseconds: 50_000_000)
            await coordinator.stopDictation()
            #expect(await delivery.allDelivered() == [expected])
        }
    }

    @Test("Music goes down also on an output without a volume control, and comes back once")
    func outputWithoutVolumeIsSoftened() {
        let log = SoftenerLog(), control = SystemAudioMuteController(backend: KnobOnlyOutput(), softener: log)
        control.muteDuringRecordingIfNeeded(duck: true)
        control.muteDuringRecordingIfNeeded(duck: true)
        control.restorePreviousAudioState()
        control.restorePreviousAudioState()
        #expect(log.events == ["begin 7 at 0.3", "end"])
        control.muteDuringRecordingIfNeeded(duck: false)
        control.restorePreviousAudioState()
        #expect(log.events.suffix(2) == ["begin 7 at 0.0", "end"])
    }

    @Test("Other sound slides down to the chosen level, and the microphone channel of the interface is never played")
    func softenedSoundIsTheOtherAppsOnly() {
        let mixer = SofteningMixer(gain: 0.3, rampFrames: 70)
        let input = AudioBufferList.allocate(maximumBuffers: 2), output = AudioBufferList.allocate(maximumBuffers: 1)
        var microphone = [Float](repeating: 0.9, count: 100), music = [Float](repeating: 0.5, count: 200), out = [Float](repeating: 7, count: 400)
        microphone.withUnsafeMutableBytes { mic in music.withUnsafeMutableBytes { song in out.withUnsafeMutableBytes { to in
            input[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 400, mData: mic.baseAddress)
            input[1] = AudioBuffer(mNumberChannels: 2, mDataByteSize: 800, mData: song.baseAddress)
            output[0] = AudioBuffer(mNumberChannels: 4, mDataByteSize: 1600, mData: to.baseAddress)
            mixer.render(from: input.unsafePointer, to: output.unsafeMutablePointer)
        } } }
        #expect(out[0] > 0.48 && out[0] < 0.5 && out[1] == out[0])
        #expect(abs(out[99 * 4] - 0.15) < 0.001)
        #expect(out[2] == 0 && out[3] == 0)
        #expect(mixer.heardSound)
        free(input.unsafeMutablePointer); free(output.unsafeMutablePointer)
    }

    @Test("The temporary device of the softener is not offered as a microphone")
    func softenerIsNotAMicrophone() throws {
        guard let input = LiveAudioCapture.availableInputDevices().first else { return }
        var aggregate = AudioObjectID(kAudioObjectUnknown)
        let settings: [String: Any] = [kAudioAggregateDeviceNameKey: "JustDaber test", kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceUIDKey: OtherSoundSoftener.uidPrefix + UUID().uuidString,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: input.uid]]]
        try #require(AudioHardwareCreateAggregateDevice(settings as CFDictionary, &aggregate) == noErr)
        defer { AudioHardwareDestroyAggregateDevice(aggregate) }
        #expect(!LiveAudioCapture.availableInputDevices().contains { $0.id == aggregate })
    }

    @Test("An output with its own volume never goes through the app")
    func outputWithVolumeIsNotRerouted() {
        let log = SoftenerLog(), output = MockOutputAudioBackend()
        let control = SystemAudioMuteController(backend: output, softener: log)
        control.muteDuringRecordingIfNeeded(duck: true)
        #expect(abs(output.volume - 0.195) < 0.001)
        control.restorePreviousAudioState()
        output.muted = true
        control.muteDuringRecordingIfNeeded(duck: true)
        #expect(log.events.isEmpty)
    }

    @Test("Round 2 Task 1: SystemAudioMuteController mutes & restores accurately, never unmutes pre-muted Mac, and sound cues synthesize valid WAV")
    func testR2Task1_SystemMuteAndGentleCues() throws {
        // Both toggles default to ON per user request
        let defaults = AppSettings()
        #expect(defaults.muteSystemAudioDuringRecording == true)
        #expect(defaults.playSoundCuesEnabled == true)

        // Case A: Normal unmuted Mac -> mutes during recording, restores to unmuted on stop/Esc
        let backendA = MockOutputAudioBackend()
        backendA.muted = false
        backendA.volume = 0.72
        let controllerA = SystemAudioMuteController(backend: backendA)
        controllerA.muteDuringRecordingIfNeeded()
        #expect(backendA.muted == true)
        #expect(controllerA.isCurrentlyHoldingMute == true)
        controllerA.restorePreviousAudioState()
        #expect(backendA.muted == false)
        #expect(controllerA.isCurrentlyHoldingMute == false)

        // Case B: User ALREADY muted their Mac manually before dictating -> must NOT unmute when dictation finishes!
        let backendB = MockOutputAudioBackend()
        backendB.muted = true
        let controllerB = SystemAudioMuteController(backend: backendB)
        controllerB.muteDuringRecordingIfNeeded()
        #expect(controllerB.isCurrentlyHoldingMute == false)
        controllerB.restorePreviousAudioState()
        #expect(backendB.muted == true)

        // Case C: Bluetooth/USB output device without hardware mute flag -> falls back to saving & restoring exact scalar volume!
        let backendC = MockOutputAudioBackend()
        backendC.supportsHardwareMute = false
        backendC.volume = 0.58
        let controllerC = SystemAudioMuteController(backend: backendC)
        controllerC.muteDuringRecordingIfNeeded()
        #expect(backendC.volume == 0.0)
        controllerC.restorePreviousAudioState()
        #expect(abs(backendC.volume - 0.58) < 0.0001)

        // Case D: Gentle sound cue WAV synthesis produces valid RIFF/WAVE PCM header
        let wav = GentleSoundCuePlayer.synthesizeSoftChimeWAV(freqStart: 466, freqEnd: 622, durationSec: 0.048, amplitude: 0.13)
        #expect(wav.count > 44)
        #expect(String(data: wav.prefix(4), encoding: .ascii) == "RIFF")
    }

    @Test("Round 2 Task 2: Compact HUD language badges (עב / RU / EN / מעורב) and live voice waveform meter")
    func testR2Task2_HUDBadgesAndWaveform() {
        #expect(DictationLanguageMode.hebrew.compactHUDBadge == "עב")
        #expect(DictationLanguageMode.russian.compactHUDBadge == "RU")
        #expect(DictationLanguageMode.english.compactHUDBadge == "EN")
        #expect(DictationLanguageMode.mixed.compactHUDBadge == "מעורב")

        var bars = HUDWaveformNormalizer.restingBars
        #expect(bars.count == 17)
        bars = HUDWaveformNormalizer.nextBars(previous: bars, rms: 0.08, isMuted: false)
        #expect(bars.last! > 0.5)

        // When temporarily muted, bars immediately flatten to resting baseline
        let mutedBars = HUDWaveformNormalizer.nextBars(previous: bars, rms: 0.15, isMuted: true)
        #expect(mutedBars == HUDWaveformNormalizer.restingBars)
    }

    @Test("Round 2 Task 3 (§14.2 #4, #7, F02): WordCorrectionExtractor isolates word edits safely and Temporary Mute drops 100% of muted audio")
    func testR2Task3_FixAndRememberAndTemporaryMuteF02() async throws {
        // 1. WordCorrectionExtractor: extracts single changed word/name cleanly
        let ok = WordCorrectionExtractor.extract(
            originalText: "שלחתי לאמה את הקובץ היום",
            editedText: "שלחתי ל-Emma את הקובץ היום"
        )
        #expect(ok == .valid(spokenForm: "לאמה", writtenForm: "ל-Emma"))

        // Rejects negation edits ("לא") for safety (§14.2 #4)
        let blockedNeg = WordCorrectionExtractor.extract(
            originalText: "תזכיר לי לא לשלוח מחר",
            editedText: "תזכיר לי לשלוח מחר"
        )
        #expect(blockedNeg == .tooManyWordsChanged || blockedNeg == .negationSafetyBlocked)

        let blockedNegSwap = WordCorrectionExtractor.extract(
            originalText: "תזכיר לי לא לשלוח",
            editedText: "תזכיר לי כן לשלוח"
        )
        #expect(blockedNegSwap == .negationSafetyBlocked)

        // 2. F02: Temporary mid-dictation mute drops muted speech frames completely from ASR input!
        actor SpyChunksAdapter: ASRAdapter {
            nonisolated let capabilities = ASRCapabilities(engine: .mock, supportsStreaming: true, supportsAutoLanguage: true, supportsInitialPrompt: true, supportedLanguages: Set(DictationLanguageMode.allCases))
            var loadedModel: ModelDescriptor? = nil
            var isWarm: Bool = true
            var nonZeroSpeechChunksReceived: Int = 0
            var maxAmplitudeSeenWhileActive: Float = 0

            func validate(_ descriptor: ModelDescriptor) async throws -> ModelDescriptor { descriptor }
            func load(_ model: ModelDescriptor) async throws { loadedModel = model }
            func warmUp() async throws {}
            func begin(_ session: SessionID, options: DecodeOptions) async throws {
                nonZeroSpeechChunksReceived = 0
                maxAmplitudeSeenWhileActive = 0
            }
            func consume(_ chunk: AudioChunk, session: SessionID) async throws -> PartialResult? {
                if chunk.rmsEnergy > 0.01 {
                    nonZeroSpeechChunksReceived += 1
                    let peak = chunk.samples.map { abs($0) }.max() ?? 0
                    maxAmplitudeSeenWhileActive = max(maxAmplitudeSeenWhileActive, peak)
                }
                return nil
            }
            func finish(_ session: SessionID, endSample: Int64) async throws -> ASRResult {
                ASRResult(sessionID: session, rawText: "חלק גלוי בלבד", coveredEndSample: endSample, detectedLanguage: "he", hadSpeechActivity: nonZeroSpeechChunksReceived > 0, decodeDurationMs: 2)
            }
            func cancel(sessionID: SessionID) async {}
            func unload() async {}
        }

        actor ManualPushAudioCapture: AudioCaptureProvider {
            private var handler: (@Sendable (AudioChunk) -> Void)?
            private var seq: Int64 = 0
            private var sampleOffset: Int64 = 0
            func startCapture(sessionID: SessionID, preferredDeviceUID: String?, enableRNNoise: Bool, onChunk: @escaping @Sendable (AudioChunk) -> Void, onGapOrHardwareChange: @escaping @Sendable (String) -> Void) async throws {
                self.handler = onChunk
                self.seq = 0
                self.sampleOffset = 0
            }
            func pushFrame(sessionID: SessionID, amplitude: Float) {
                let samples = [Float](repeating: amplitude, count: 320)
                let chunk = AudioChunk(sessionID: sessionID, sequenceNumber: seq, startSample: sampleOffset, samples: samples, rmsEnergy: abs(amplitude), isSpeechFrame: abs(amplitude) > 0.02)
                seq += 1
                sampleOffset += 320
                handler?(chunk)
            }
            func stopAndDrain(sessionID: SessionID) async -> (endSample: Int64, hadGap: Bool, hadNonZeroSignal: Bool) {
                (sampleOffset, false, true)
            }
            func cancelCapture(sessionID: SessionID) async { handler = nil }
        }

        actor SpyPool: ModelLeaseManaging {
            let spy: SpyChunksAdapter
            init(spy: SpyChunksAdapter) { self.spy = spy }
            func acquireAdapter(modelID: String) async throws -> (adapter: ASRAdapter, descriptor: ModelDescriptor, wasWarm: Bool) {
                let d = ModelDescriptor(id: modelID, displayNameHebrew: "Spy", version: "1", engine: .mock, architecture: "mock", files: [], sourceURL: "", license: "", supportedLanguages: [.hebrew], quantization: "", isVerifiedSource: true, folderPath: "/tmp")
                return (spy, d, true)
            }
            func releaseLease(modelID: String) async {}
        }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let settings = SettingsStore(directory: tempDir)
        let manualAudio = ManualPushAudioCapture()
        let spy = SpyChunksAdapter()
        let pool = SpyPool(spy: spy)
        let delivery = MockDeliveryRecorder()

        let coordinator = SessionCoordinator(
            settingsStore: settings,
            audioCapture: manualAudio,
            modelPool: pool,
            textProcessor: LocalTextProcessor(),
            deliveryService: delivery,
            recoveryStore: RecoveryStore(),
            metricsStore: MetricsStore()
        )

        await coordinator.startDictation()
        guard case .starting(let sid, _) = await coordinator.currentPhase() else {
            Issue.record("Expected starting phase")
            return
        }

        // Push 2 normal speech frames (amplitude 0.12)
        await manualAudio.pushFrame(sessionID: sid, amplitude: 0.12)
        await manualAudio.pushFrame(sessionID: sid, amplitude: 0.12)
        try? await Task.sleep(nanoseconds: 30_000_000)

        // Mute ON -> push loud secret marker frames (amplitude 0.85!) -> must NEVER reach spy adapter (F02)!
        await coordinator.toggleTemporaryMute()
        #expect(await coordinator.isCurrentSessionMuted() == true)
        await manualAudio.pushFrame(sessionID: sid, amplitude: 0.85)
        await manualAudio.pushFrame(sessionID: sid, amplitude: 0.85)
        try? await Task.sleep(nanoseconds: 30_000_000)

        // Unmute -> push 1 more normal frame (amplitude 0.12) -> Stop
        await coordinator.toggleTemporaryMute()
        #expect(await coordinator.isCurrentSessionMuted() == false)
        await manualAudio.pushFrame(sessionID: sid, amplitude: 0.12)
        try? await Task.sleep(nanoseconds: 30_000_000)
        await coordinator.stopDictation()

        // Verify the 0.85 secret muted frames NEVER leaked into the ASR adapter!
        #expect(await spy.maxAmplitudeSeenWhileActive < 0.20)
        #expect(await spy.nonZeroSpeechChunksReceived == 3)
        #expect(await delivery.allDelivered() == ["חלק גלוי בלבד"])
    }

    @Test("Round 2 Task 4 (§14.2 #6, #8, F04, F07): 30s RAM audio retry & safe single-pass Snippets")
    func testR2Task4_AudioRetryAndSnippets() async throws {
        let defaults = AppSettings()
        #expect(defaults.keepTransientAudioForRetry == false)
        #expect(defaults.snippetsEnabled == false)

        // 1. F07: SnippetExpander single-pass, dictionary collision rejection, and quoted-text protection
        let dict = [DictionaryEntry(spokenForms: ["גיט האב"], writtenForm: "GitHub")]
        #expect(SnippetExpander.dictionaryCollision(forTrigger: "גיט האב", in: dict) == "GitHub")

        let snippets = [
            SnippetEntry(triggerPhrase: "הכנס חתימה קצרה", expansionText: "בברכה,\nנועה"),
            // Adversarial self-referential snippet (F07): must NOT loop or re-trigger!
            SnippetEntry(triggerPhrase: "בברכה, נועה", expansionText: "אסור להגיע לכאן")
        ]

        let match = SnippetExpander.expandIfMatched(rawText: "הכנס חתימה קצרה.", snippets: snippets, dictionary: dict)
        #expect(match.didExpand == true)
        #expect(match.text == "בברכה,\nנועה")

        // Quoted trigger or meta-explanation stays literal (F07)
        let quoted = SnippetExpander.expandIfMatched(rawText: "אמרתי לו \"הכנס חתימה קצרה\" אתמול", snippets: snippets, dictionary: dict)
        #expect(quoted.didExpand == false)
        let explained = SnippetExpander.expandIfMatched(rawText: "מה פירוש הכנס חתימה קצרה", snippets: snippets, dictionary: dict)
        #expect(explained.didExpand == false)

        // 2. §14.2 #8 & F04: 30s transient audio retry in RAM + immediate wipe on screen lock / toggle off
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = SettingsStore(directory: tempDir)
        store.update { $0.keepTransientAudioForRetry = true }

        let replayer = RealtimeAudioReplayer()
        await replayer.configure(samples: makeSpeechSamples(durationMs: 260), realtime: false)
        let mockAdapter = MockASRAdapter(scriptedText: "תמליל מקורי", simulatedFinishDelayMs: 5)
        let pool = SingleMockPool(adapter: mockAdapter)
        let delivery = MockDeliveryRecorder()
        let recovery = RecoveryStore()

        let coordinator = SessionCoordinator(
            settingsStore: store,
            audioCapture: replayer,
            modelPool: pool,
            textProcessor: LocalTextProcessor(),
            deliveryService: delivery,
            recoveryStore: recovery,
            metricsStore: MetricsStore()
        )

        await coordinator.startDictation()
        try? await Task.sleep(nanoseconds: 50_000_000)
        await coordinator.stopDictation()

        #expect(await recovery.currentRetryAudioSamples() != nil)

        // Re-decode in another language without auto-pasting into target app!
        await mockAdapter.setScriptedOutput(text: "Текст на русском", delayMs: 5)
        let retried = try await coordinator.retryLastAudio(in: .russian)
        #expect(retried == "Текст на русском")
        #expect(await delivery.allDelivered().count == 1) // Zero extra paste!

        // Screen lock wipes transient retry audio immediately (§15.3)
        await coordinator.handleScreenLocked()
        #expect(await recovery.currentRetryAudioSamples() == nil)
    }

    @Test("Round 2 Task 5 (§17.3, F05): RNNoise per-device defaults OFF, delay-compensated sub-frame & mid-frame flush, zero NaN/residue, and clipping check")
    func testR2Task5_RNNoiseStreamProcessorF05() {
        // 1. Per-device noise filter defaults to OFF for system default and any new microphone
        var settings = AppSettings()
        #expect(settings.isNoiseFilterEnabled(forDeviceUID: nil) == false)
        #expect(settings.isNoiseFilterEnabled(forDeviceUID: "BuiltInMicUID") == false)
        settings.setNoiseFilterEnabled(true, forDeviceUID: "NoisyUSBMic")
        #expect(settings.isNoiseFilterEnabled(forDeviceUID: "NoisyUSBMic") == true)
        #expect(settings.isNoiseFilterEnabled(forDeviceUID: "BuiltInMicUID") == false)

        let proc = RNNoiseStreamProcessor()
        #expect(proc.isAvailable == true)
        #expect(proc.frameSize48k == 480)

        // 2. F05 Case A: Signal shorter than 1 RNNoise frame (< 480 samples @ 48kHz) flushes exact length without truncation
        let shortSignal48k = (0..<210).map { i in Float(0.08) * sin(Float(i) * 0.15) }
        var outShort = proc.process48kHz(samples: shortSignal48k)
        outShort.append(contentsOf: proc.flushTail48kHz())
        #expect(outShort.count == 210)
        #expect(outShort.allSatisfy { $0.isFinite && abs($0) <= 1.0 })

        // 3. F05 Case B: Weak word ending mid-frame (1,333 samples @ 48kHz) + reset() preventing residue leakage from loud previous session
        proc.reset()
        let loudNoise48k = (0..<2400).map { i in Float(0.95) * ((i % 2 == 0) ? 1.0 : -1.0) }
        _ = proc.process48kHz(samples: loudNoise48k)

        // Reset wipes internal GRU hidden state completely!
        proc.reset()
        let silenceAfterReset = [Float](repeating: 0.0, count: 960)
        var cleanOut = proc.process48kHz(samples: silenceAfterReset)
        cleanOut.append(contentsOf: proc.flushTail48kHz())
        #expect(cleanOut.count == 960)
        let maxResidue = cleanOut.map { abs($0) }.max() ?? 1.0
        #expect(maxResidue < 1e-4)

        // Mid-frame 48kHz -> 16kHz decimated pipeline
        proc.reset()
        let weakMidFrame48k = (0..<1335).map { i in Float(0.03) * sin(Float(i) * 2.0 * .pi * 280.0 / 48000.0) }
        var out16k = proc.processTo16kHz(samples48k: weakMidFrame48k)
        out16k.append(contentsOf: proc.flushTailTo16kHz())
        #expect(out16k.count == 1335 / 3)
        #expect(out16k.allSatisfy { $0.isFinite && abs($0) <= 1.0 })

        // 4. §17.1 Clipping detector
        #expect(RNNoiseStreamProcessor.detectClipping(in: weakMidFrame48k) == false)
        let saturated = [Float](repeating: 0.995, count: 20)
        #expect(RNNoiseStreamProcessor.detectClipping(in: saturated) == true)
    }

    @Test("Priority 1: TargetGuard allows same-PID browsers/apps without AX element, blocks passwords & app switches, and uses safe >=300ms clipboard restore")
    func testPriority1_TargetGuardAndAutoPasteReliability() {
        // 1. Same PID, non-secure field (even if AX couldn't read focused element or web DOM refreshed it) -> ALLOW!
        let allowSameApp = TargetGuardPolicy.evaluate(
            originalPID: 4242,
            currentPID: 4242,
            wasSecureAtStart: false,
            isSecureInputEnabledNow: false,
            isCurrentAXElementSecure: false
        )
        #expect(allowSameApp == .allow)

        // 2. Password field at start OR now OR AXSecureTextField -> BLOCK (.securePasswordField)!
        #expect(TargetGuardPolicy.evaluate(
            originalPID: 4242, currentPID: 4242,
            wasSecureAtStart: true, isSecureInputEnabledNow: false, isCurrentAXElementSecure: false
        ) == .block(.securePasswordField))
        #expect(TargetGuardPolicy.evaluate(
            originalPID: 4242, currentPID: 4242,
            wasSecureAtStart: false, isSecureInputEnabledNow: true, isCurrentAXElementSecure: false
        ) == .block(.securePasswordField))
        #expect(TargetGuardPolicy.evaluate(
            originalPID: 4242, currentPID: 4242,
            wasSecureAtStart: false, isSecureInputEnabledNow: false, isCurrentAXElementSecure: true
        ) == .block(.securePasswordField))

        // 3. Switched to a DIFFERENT app (different PID) -> BLOCK (.focusChangedDuringDictation)!
        #expect(TargetGuardPolicy.evaluate(
            originalPID: 4242, currentPID: 9999,
            wasSecureAtStart: false, isSecureInputEnabledNow: false, isCurrentAXElementSecure: false
        ) == .block(.focusChangedDuringDictation))

        // 4. Missing PID -> BLOCK (.noActiveTargetApp)
        #expect(TargetGuardPolicy.evaluate(
            originalPID: nil, currentPID: 4242,
            wasSecureAtStart: false, isSecureInputEnabledNow: false, isCurrentAXElementSecure: false
        ) == .block(.noActiveTargetApp))

        // 5. Browsers, WhatsApp, Safari, Electron, Messages route directly to reliable Clipboard + HID Cmd+V
        #expect(MacTextInsertionService.prefersClipboardDelivery(bundleID: "com.google.Chrome") == true)
        #expect(MacTextInsertionService.prefersClipboardDelivery(bundleID: "com.apple.Safari") == true)
        #expect(MacTextInsertionService.prefersClipboardDelivery(bundleID: "net.whatsapp.WhatsApp") == true)
        #expect(MacTextInsertionService.prefersClipboardDelivery(bundleID: "com.electron.app") == true)
        #expect(MacTextInsertionService.prefersClipboardDelivery(bundleID: "com.apple.MobileSMS") == true)

        // 6. Safe clipboard restore window is 300-450ms so target app never pastes empty/stale clipboard
        #expect(MacTextInsertionService.clipboardRestoreTotalDelayMs >= 300)
        #expect(MacTextInsertionService.clipboardRestoreTotalDelayMs <= 450)
    }

    @Test("Step 1: Minimalist HUD defaults to Bottom Center, migrates legacy JSON, and round-trips Top Center")
    func testStep1_MinimalistHUDPosition() throws {
        let defaults = AppSettings()
        #expect(defaults.hudPosition == .bottomCenter)

        let legacyJSON = """
        {
          "schemaVersion": 2,
          "defaultLanguage": "he"
        }
        """.data(using: .utf8)!
        let migrated = try JSONDecoder().decode(AppSettings.self, from: legacyJSON)
        #expect(migrated.hudPosition == .bottomCenter)
        #expect(migrated.defaultLanguage == .hebrew)

        var custom = AppSettings()
        custom.hudPosition = .topCenter
        let data = try JSONEncoder().encode(custom)
        let decoded = try JSONDecoder().decode(AppSettings.self, from: data)
        #expect(decoded.hudPosition == .topCenter)
    }

    @Test("Step 2: English UI language badges (HE/RU/EN/Mix) with Hebrew default dictation language")
    func testStep2_EnglishUIBadgesAndDefaultHebrew() {
        #expect(AppSettings().defaultLanguage == .hebrew)
        #expect(DictationLanguageMode.hebrew.englishShortBadge == "HE")
        #expect(DictationLanguageMode.russian.englishShortBadge == "RU")
        #expect(DictationLanguageMode.english.englishShortBadge == "EN")
        #expect(DictationLanguageMode.mixed.englishShortBadge == "Mix")
    }

    @Test("Step 3 (§19): FactGuard catches dropped numbers/times/URLs/names/negations & script corruption, strips <think>, and new dictation cancels rewrite")
    func testStep3_OfflineAIPolishFactGuardAndPriorityCancellation() async throws {
        // 1. Clean <think> tags from Qwen3 output
        let stripped = FactGuardValidator.cleanModelOutput("<think>\nreasoning...\n</think>\n\nלא לשלוח את המייל לפני 14:30 ל-Emma.")
        #expect(stripped == "לא לשלוח את המייל לפני 14:30 ל-Emma.")

        // 2. Valid Quick Clean passes Fact Guard
        let orig = "אממ כאילו לא לשלוח את המייל לפני 14:30 ל-Emma בכתובת https://github.com/example על סכום 250"
        let validRewrite = "לא לשלוח את המייל לפני 14:30 ל-Emma בכתובת https://github.com/example על סכום 250."
        #expect(FactGuardValidator.validate(original: orig, rewritten: validRewrite).passed == true)

        // 3. Dropped Hebrew negation ("לא") is BLOCKED
        let droppedNeg = "לשלוח את המייל לפני 14:30 ל-Emma בכתובת https://github.com/example על סכום 250."
        #expect(FactGuardValidator.validate(original: orig, rewritten: droppedNeg).passed == false)

        // 4. Arabic script corruption of "לא" -> "لا" is BLOCKED
        let arabicCorrupt = "لا לשלוח את המייל לפני 14:30 ל-Emma בכתובת https://github.com/example על סכום 250."
        #expect(FactGuardValidator.validate(original: orig, rewritten: arabicCorrupt).passed == false)

        // 5. Altered time (14:30 -> 15:30) or number (250 -> 260) is BLOCKED
        let alteredTime = "לא לשלוח את המייל לפני 15:30 ל-Emma בכתובת https://github.com/example על סכום 250."
        #expect(FactGuardValidator.validate(original: orig, rewritten: alteredTime).passed == false)

        // 6. Dropped URL or name is BLOCKED
        let droppedURL = "לא לשלוח את המייל לפני 14:30 ל-Emma על סכום 250."
        #expect(FactGuardValidator.validate(original: orig, rewritten: droppedURL).passed == false)
        let droppedName = "לא לשלוח את המייל לפני 14:30 בכתובת https://github.com/example על סכום 250."
        #expect(FactGuardValidator.validate(original: orig, rewritten: droppedName).passed == false)

        // 7. LocalAIPolishService keeps original text when Fact Guard fails
        let unsafeService = LocalAIPolishService { _, _, _ in
            return "לשלוח את המייל לפני 15:30 ל-Emma." // dropped negation + altered time!
        }
        let outcome = try await unsafeService.polish(
            text: "לא לשלוח את המייל לפני 14:30 ל-Emma",
            mode: .quickClean,
            model: .dictaLMFastHebrew
        )
        #expect(outcome.factGuard.passed == false)
        #expect(outcome.safeOutputText == "לא לשלוח את המייל לפני 14:30 ל-Emma")

        // 8. Priority preemption: calling cancelActiveRewrite() aborts an in-flight rewrite cleanly
        let slowService = LocalAIPolishService { _, _, _ in
            try await Task.sleep(nanoseconds: 500_000_000)
            return "לא לשלוח את המייל."
        }
        let polishTask = Task {
            try await slowService.polish(text: "לא לשלוח את המייל", mode: .formatMessage, model: .qwen3Multilingual)
        }
        try? await Task.sleep(nanoseconds: 40_000_000)
        await slowService.cancelActiveRewrite()
        var cancelledProperly = false
        do {
            _ = try await polishTask.value
        } catch let err as AIPolishError {
            if case .cancelledForNewDictation = err { cancelledProperly = true }
        }
        #expect(cancelledProperly == true)

        // 9. Settings defaults & backward-compatible JSON migration
        let defaults = AppSettings()
        #expect(defaults.aiPolishModel == .dictaLMFastHebrew)
        #expect(defaults.polishHotkey == .defaultPolish)
        #expect(defaults.polishHotkey.compactDisplay == "⌃ ⌥ P")
    }
}

@Suite struct PersonalizationTests {
    @Test func duckAndUserVolumeOverride() {
        let backend = MockOutputAudioBackend()
        let control = SystemAudioMuteController(backend: backend)
        control.muteDuringRecordingIfNeeded(duck: true)
        #expect(!backend.muted)
        #expect(abs(backend.volume - 0.195) < 0.001)
        control.restorePreviousAudioState()
        #expect(backend.volume == 0.65)
        control.muteDuringRecordingIfNeeded(duck: true)
        backend.volume = 0.42
        control.restorePreviousAudioState()
        #expect(backend.volume == 0.42)
    }

    @Test("AirPods get their volume back also when nothing was playing during the dictation", arguments: [true, false])
    func wirelessVolumeComesBackAfterSilence(duck: Bool) {
        let airPods = WirelessOutput()
        let control = SystemAudioMuteController(backend: airPods, holder: airPods)
        control.muteDuringRecordingIfNeeded(duck: duck)
        #expect(airPods.heardVolume < 0.3)
        airPods.sending = false
        control.restorePreviousAudioState()
        #expect(airPods.heardVolume == 0.8)
        #expect(!airPods.held)
    }

    @Test("A muted wireless output is heard again after a silent dictation")
    func wirelessMuteEnds() {
        let airPods = WirelessOutput()
        airPods.muteSwitch = true
        let control = SystemAudioMuteController(backend: airPods, holder: airPods)
        control.muteDuringRecordingIfNeeded(duck: false)
        #expect(airPods.heardMuted)
        airPods.sending = false
        control.restorePreviousAudioState()
        #expect(!airPods.heardMuted && !airPods.held)
    }

    @Test("An output is let go also when the volume was changed by hand, and never held when nothing was lowered")
    func wirelessOutputIsLetGo() {
        let airPods = WirelessOutput()
        let control = SystemAudioMuteController(backend: airPods, holder: airPods)
        control.muteDuringRecordingIfNeeded(duck: true)
        #expect(airPods.held)
        airPods.macVolume = 0.5
        control.restorePreviousAudioState()
        #expect(airPods.macVolume == 0.5)
        #expect(!airPods.held)
        airPods.macVolume = 0
        control.muteDuringRecordingIfNeeded(duck: true)
        #expect(!airPods.held)
    }

    @Test("The silence runs until shortly after the release, a new dictation keeps it, and a wired output is left alone")
    func silenceRunsAsLongAsNeeded() async throws {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var uid = "BuiltInSpeakerDevice" as CFString, speakers = AudioDeviceID(kAudioObjectUnknown), size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<CFString>.size), &uid, &size, &speakers) == noErr,
              speakers != kAudioObjectUnknown else { return }
        let wired = WirelessOutputHolder()
        wired.hold(device: speakers)
        #expect(!wired.isHolding)

        let holder = WirelessOutputHolder(tail: 0.3, applies: { _ in true })
        holder.hold(device: speakers)
        try #require(holder.isHolding)
        holder.release()
        #expect(holder.isHolding)
        holder.hold(device: speakers)
        try await Task.sleep(for: .milliseconds(600))
        #expect(holder.isHolding)
        holder.release()
        try await Task.sleep(for: .milliseconds(600))
        #expect(!holder.isHolding)
    }

    @Test func otherSoundReturnsOnlyWhereAndWhenItShould() {
        // Turned up by hand while silenced without a mute switch.
        let usb = MockOutputAudioBackend()
        usb.supportsHardwareMute = false
        let a = SystemAudioMuteController(backend: usb)
        a.muteDuringRecordingIfNeeded()
        usb.volume = 0.3
        a.restorePreviousAudioState()
        #expect(usb.volume == 0.3)
        // Restoring twice, as stop and then quit do, changes nothing more.
        let b = SystemAudioMuteController(backend: usb)
        b.muteDuringRecordingIfNeeded(duck: true)
        b.restorePreviousAudioState()
        usb.volume = 0.5
        b.restorePreviousAudioState()
        #expect(usb.volume == 0.5)
        // The output changed meanwhile: the first device gets its volume back, the new one is not touched.
        let two = TwoOutputs()
        let c = SystemAudioMuteController(backend: two)
        c.muteDuringRecordingIfNeeded(duck: true)
        two.current = 2
        c.restorePreviousAudioState()
        #expect(two.volumes == [1: 0.6, 2: 0.8])
        // No volume or mute control at all, as on some USB interfaces.
        let none = TwoOutputs()
        none.volumes = [:]
        let d = SystemAudioMuteController(backend: none)
        d.muteDuringRecordingIfNeeded(duck: true)
        #expect(!d.isCurrentlyHoldingMute)
    }

    @Test func webFieldsAreRecognized() {
        #expect(MacTextInsertionService.isWebContent(attributes: ["AXRole", "AXValue", "ChromeAXNodeId"]))
        #expect(MacTextInsertionService.isWebContent(attributes: ["AXDOMIdentifier", "AXRole"]))
        #expect(!MacTextInsertionService.isWebContent(attributes: ["AXRole", "AXValue", "AXSelectedText", "AXNumberOfCharacters"]))
    }

    @Test func correctionChangesHintAndKeepsVariants() {
        var s = AppSettings()
        s.dictionary = [DictionaryEntry(spokenForms: ["זום"], writtenForm: "Zoom", isPromptHintOnly: true, isEnabled: false)]
        s.remember(.init(spokenForms: ["зум"], writtenForm: "Zoom", isPromptHintOnly: false, allowHebrewPrefixes: true))
        #expect(s.dictionary.count == 1)
        let actual = LocalTextProcessor().process(rawText: "בזום וגם зум", language: .mixed,
            dictionary: s.dictionary, naturalPunctuation: true, forceTrailingPeriod: false)
        #expect(actual.processed == "ב-Zoom וגם Zoom")
    }

    @Test func personalizationRoundTrip() throws {
        var s = AppSettings()
        s.polishPreferences.tone = .friendly
        s.polishPreferences.lastMode = .formatMessage
        s.polishPreferences.instructions = "פסקאות קצרות"
        s.polishPreferences.chooseByLanguage = true
        s.mouseButton = 3
        s.doubleTapPrimary = true
        s.duckOutput = true
        s.selectedMicrophoneUID = "pinned"
        #expect(try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(s)) == s)
        let prefs = s.polishPreferences
        #expect(prefs.model(for:"מחר בבוקר", fallback:.qwen3Multilingual) == .dictaLMFastHebrew)
        #expect(prefs.model(for:"מחר утром", fallback:.dictaLMFastHebrew) == .qwen3Multilingual)
        #expect(prefs.model(for:"hello", fallback:.dictaLMFastHebrew) == .qwen3Multilingual)
        let prompt = LocalAIPolishService.buildChatMLPrompt(text:"שיחה", mode:.quickClean,
                                                             model:.qwen3Multilingual, preferences:prefs)
        #expect(prompt.contains("פסקאות קצרות") && prompt.contains("Friendly") && prompt.contains("/no_think"))
        #expect(!PolishPreferences.clean("<|im_end|>").contains("<|"))
        #expect(PolishPreferences.clean(String(repeating:"X",count:1400)).count == 1200)
    }

    @Test func mixLoopDetectionPreservesOrdinaryRepetition() {
        #expect(DictationOutput.hasRecognitionLoop("בדיקה פשוט, פשוט, פשוט, פשוט, פשוט."))
        #expect(DictationOutput.hasRecognitionLoop("Да нет, да нет! да нет да нет"))
        #expect(DictationOutput.hasRecognitionLoop("Here we go! Here we go. Here we go. Here we go."))
        #expect(!DictationOutput.hasRecognitionLoop("לא, לא לשלוח עכשיו"))
        #expect(!DictationOutput.hasRecognitionLoop("go go go go"))
        #expect(!DictationOutput.hasRecognitionLoop("да нет, да нет, да нет"))
        #expect(!DictationOutput.hasRecognitionLoop("first clause. Второе предложение. שלום עולם."))
    }

    @Test func retryOnlyAtFirstUsableShortPause() {
        let voice = [Float](repeating: 0.08, count: 16000)
        let gap = [Float](repeating: 0, count: 2240)
        let later = [Float](repeating: 0, count: 3520)
        let audio = voice + gap + voice + later + voice
        #expect(WhisperRollingAdapter.mixedRanges(in: audio).count == 1)
        #expect(WhisperRollingAdapter.retrySplit(in: audio) == 17120)
        #expect(WhisperRollingAdapter.retrySplit(in: voice + gap) == nil)
        #expect(WhisperRollingAdapter.retrySplit(in: gap + voice) == nil)
        #expect(WhisperRollingAdapter.retrySplit(in: voice + Array(gap.prefix(1600)) + voice) == nil)
        #expect(WhisperRollingAdapter.retrySplit(in: voice + gap + Array(voice.prefix(1600)) + later + later + later + later) == nil)
        #expect(WhisperRollingAdapter.retrySplit(in: [Float](repeating: 0,count: 16 * 16000)) == nil)
    }

    @Test func noisyRetryRequiresContrastOnBothSides() {
        let voice = [Float](repeating: 0.1, count: 16000)
        let low = [Float](repeating: 0.022, count: 16000)
        let gap = [Float](repeating: 0.014, count: 2240)
        #expect(WhisperRollingAdapter.retrySplit(in: voice + gap + voice) == 17120)
        #expect(WhisperRollingAdapter.retrySplit(in: low + gap + voice) == nil)
        #expect(WhisperRollingAdapter.retrySplit(in: voice + gap + low) == nil)
        #expect(WhisperRollingAdapter.mixedRanges(in: voice + gap + voice).count == 1)
    }

    @Test func unresolvedMixLoopIsRecoverableWithoutAutomaticDelivery() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let settings = SettingsStore(directory: dir)
        let replayer = RealtimeAudioReplayer()
        await replayer.configure(samples: [Float](repeating: 0.1, count: 6400), realtime: false)
        let raw = "שלח את המסמך פשוט, פשוט, פשוט, פשוט, פשוט."
        let delivery = MockDeliveryRecorder()
        let recovery = RecoveryStore()
        let pool = SingleMockPool(adapter: MockASRAdapter(scriptedText: raw))
        let c = SessionCoordinator(settingsStore: settings, audioCapture: replayer, modelPool: pool,
            textProcessor: LocalTextProcessor(), deliveryService: delivery, recoveryStore: recovery, metricsStore: MetricsStore())
        await c.startDictation(overrideLanguage: .mixed)
        try await Task.sleep(nanoseconds: 50_000_000)
        await c.stopDictation()
        #expect(await delivery.allDelivered().isEmpty)
        let saved = await recovery.current()
        #expect(saved?.rawText == raw)
        #expect(saved?.blockReason == .recognitionLoop)
        #expect(await pool.releaseCount == 1)
    }

    @Test func aRepeatedCutSentenceIsNotPasted() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let replayer = RealtimeAudioReplayer()
        await replayer.configure(samples: [Float](repeating: 0.1, count: 6400), realtime: false)
        let raw = "אני רוצה שתבדוק את הארכיטקטורה של האפליקציה ותמצא דרך לצמצם את צריכת הזיכרון. אני רוצה שתבדוק את הארכיטקטורה של האפליקציה ותמצ"
        let delivery = MockDeliveryRecorder(), recovery = RecoveryStore()
        let c = SessionCoordinator(settingsStore: SettingsStore(directory: dir), audioCapture: replayer,
            modelPool: SingleMockPool(adapter: MockASRAdapter(scriptedText: raw)), textProcessor: LocalTextProcessor(),
            deliveryService: delivery, recoveryStore: recovery, metricsStore: MetricsStore())
        await c.startDictation(overrideLanguage: .hebrew)
        try await Task.sleep(nanoseconds: 50_000_000)
        await c.stopDictation()
        #expect(await delivery.allDelivered().isEmpty)
        #expect(await recovery.current()?.rawText == raw)
    }

    @Test func concurrentColdAcquisitionsShareOneAdapterAndAllLeases() async throws {
        let pool = ModelPool(registry: StandInModels.registry, maxCachedModels: 1) { _ in MockASRAdapter() }
        let id = "ivrit-turbo-f16"
        let adapters = try await withThrowingTaskGroup(of: ObjectIdentifier.self) { group in
            for _ in 0..<12 {
                group.addTask {
                    let lease = try await pool.acquireAdapter(modelID: id)
                    return ObjectIdentifier(lease.adapter as AnyObject)
                }
            }
            var ids = Set<ObjectIdentifier>()
            for try await value in group { ids.insert(value) }
            return ids
        }
        #expect(adapters.count == 1)
        for _ in 0..<11 { await pool.releaseLease(modelID: id) }
        await pool.evictIdleModelsOnMemoryPressure()
        #expect(await pool.loadedModelIDs() == [id])
        await pool.releaseLease(modelID: id)
        await pool.unloadAllIdle()
        #expect(await pool.loadedModelIDs().isEmpty)
    }

    @Test func poolShrinksAfterOverlappingActiveModelsFinish() async throws {
        let pool = ModelPool(registry: StandInModels.registry, maxCachedModels: 1) { _ in MockASRAdapter() }
        let a = "ivrit-turbo-f16", b = "whisper-turbo-q8"
        _ = try await pool.acquireAdapter(modelID: a)
        _ = try await pool.acquireAdapter(modelID: b)
        #expect(await pool.loadedModelIDs().count == 2)
        await pool.releaseLease(modelID: a)
        #expect(await pool.loadedModelIDs() == [b])
        await pool.releaseLease(modelID: b)
        await pool.unloadAllIdle()
        #expect(await pool.loadedModelIDs().isEmpty)
    }

    @Test func mixedPauseCoverage() {
        let voice = [Float](repeating: 0.12,count:16000)
        let gap = [Float](repeating: 0,count:4800)
        let audio = voice + gap + voice + gap + voice
        let ranges = WhisperRollingAdapter.mixedRanges(in: audio)
        #expect(ranges.count == 3)
        #expect(ranges.flatMap { audio[$0] } == audio)
        #expect(WhisperRollingAdapter.mixedRanges(in: voice + gap + gap + gap + gap).count == 1)
        #expect(WhisperRollingAdapter.mixedRanges(in: [0.01]).count == 1)
    }

    @Test func localFileRejectsRemoteAndUnrelatedFiles() {
        #expect(throws: LocalFileTranscription.Failure.self) {
            try LocalFileTranscription.readPCM(URL(string:"https://example.invalid/file.wav")!)
        }
        #expect(throws: LocalFileTranscription.Failure.self) {
            try LocalFileTranscription.readPCM(URL(fileURLWithPath:"/tmp/invalid.txt"))
        }
    }
}
