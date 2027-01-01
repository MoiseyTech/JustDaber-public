import Foundation
import Testing
@testable import JustDaberApp
@testable import JustDaberCore
@testable import JustDaberDelivery
@testable import JustDaberEngines
@testable import JustDaberProcessing

/// Speech followed by a device that drops out. No real microphone.
actor BrokenInput: AudioCaptureProvider {
    func startCapture(sessionID: SessionID, preferredDeviceUID: String?, enableRNNoise: Bool,
                      onChunk: @escaping @Sendable (AudioChunk) -> Void,
                      onGapOrHardwareChange: @escaping @Sendable (String) -> Void) async throws {
        for i in 0..<20 {
            onChunk(AudioChunk(sessionID: sessionID, sequenceNumber: Int64(i), startSample: Int64(i * 320),
                               samples: [Float](repeating: 0.1, count: 320), rmsEnergy: 0.1, isSpeechFrame: true))
        }
    }
    func stopAndDrain(sessionID: SessionID) async -> (endSample: Int64, hadGap: Bool, hadNonZeroSignal: Bool) { (6400, true, true) }
    func cancelCapture(sessionID: SessionID) async {}
}

actor OneModel: ModelLeaseManaging {
    func acquireAdapter(modelID: String) async throws -> (adapter: ASRAdapter, descriptor: ModelDescriptor, wasWarm: Bool) {
        (MockASRAdapter(scriptedText: "חצי הרצאה שנשמרה", simulatedFinishDelayMs: 0),
         ModelDescriptor(id: modelID, displayNameHebrew: "Mock", version: "1", engine: .mock, architecture: "mock", files: [],
                         sourceURL: "local", license: "MIT", supportedLanguages: DictationLanguageMode.allCases,
                         quantization: "F16", isVerifiedSource: true, folderPath: "/tmp"), true)
    }
    func releaseLease(modelID: String) async {}
}

actor NoPaste: TextDeliveryProvider {
    private(set) var deliveries = 0
    func captureTargetAtStart(sessionID: SessionID) async -> String? { nil }
    func clearTarget(sessionID: SessionID) async {}
    func deliver(text: String, sessionID: SessionID, allowClipboardFallback: Bool, smartSpacingEnabled: Bool) async -> DeliveryOutcome {
        deliveries += 1
        return DeliveryOutcome(status: .verified, blockReason: nil, usedClipboard: false, deliveryDurationMs: 1)
    }
}

@Suite struct EverydayDefectTests {
    private func folder() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("JustDaberTest-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func damagedHistoryDoesNotStopSaving() async throws {
        let dir = try folder(), history = dir.appendingPathComponent("History")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: history, withIntermediateDirectories: true)
        let damaged = Data(#"[{"id":"cut off"#.utf8)
        try damaged.write(to: history.appendingPathComponent("transcripts.json"))

        let store = TranscriptHistory(directory: dir)
        store.append(HistoryEntry(id: UUID(), text: "after", status: .verified)) { Issue.record("Nothing was saved") }
        store.finishPendingWrites()
        #expect(try await store.list().map(\.text) == ["after"])
        // The damaged file is kept for rescue, privately, until everything is deleted.
        let aside = history.appendingPathComponent("transcripts-damaged.json")
        #expect(try Data(contentsOf: aside) == damaged)
        #expect(try FileManager.default.attributesOfItem(atPath: aside.path)[.posixPermissions] as? Int == 0o600)
        try await store.delete(nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: history.path).isEmpty)
    }

    @Test func damagedSettingsAreKeptAside() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let damaged = Data(#"{"dictionary":[{"writtenForm":"GitHub""#.utf8)
        try damaged.write(to: dir.appendingPathComponent("settings.json"))
        #expect(SettingsStore(directory: dir).settings == AppSettings())
        #expect(try Data(contentsOf: dir.appendingPathComponent("settings-damaged.json")) == damaged)
        // A normal start keeps no copy.
        let clean = try folder()
        defer { try? FileManager.default.removeItem(at: clean) }
        _ = SettingsStore(directory: clean)
        _ = SettingsStore(directory: clean)
        #expect(try FileManager.default.contentsOfDirectory(atPath: clean.path) == ["settings.json"])
    }

    @Test func nextSentenceIsSpacedAfterAnEnglishFullStop() {
        func add(_ text: String, after left: String) -> String { SmartCursorSpacer.adjust(text: text, leftContext: left, rightContext: nil) }
        #expect(add("Then I left.", after: "I went home.") == " Then I left.")
        #expect(add("ה־RNA יוצא לציטופלזמה.", after: "בגרעין נמצא ה־DNA.") == " ה־RNA יוצא לציטופלזמה.")
        #expect(add("המבחן קשה.", after: "זה היה ב־2026.") == " המבחן קשה.")
        #expect(add("then I left", after: "I went home.") == " then I left")
        // Still one token: a version, a web address, a file name.
        #expect(add("5", after: "v2.") == "5")
        #expect(add("Com", after: "www.example.") == "Com")
        #expect(add("txt", after: "notes.") == "txt")
    }

    @Test func partialDictationIsKeptInHistory() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let history = TranscriptHistory(directory: dir), settings = SettingsStore(directory: dir), target = NoPaste()
        for saving in [false, true] {
            settings.update { $0.saveTranscriptHistory = saving }
            let coordinator = SessionCoordinator(settingsStore: settings, audioCapture: BrokenInput(), modelPool: OneModel(),
                textProcessor: LocalTextProcessor(), deliveryService: target, recoveryStore: RecoveryStore(),
                history: history, metricsStore: MetricsStore())
            await coordinator.startDictation()
            await coordinator.stopDictation()
            history.finishPendingWrites()
            #expect(try await history.list().map(\.status) == (saving ? [.blocked] : []))
        }
        #expect(await target.deliveries == 0)
    }

    @MainActor @Test func noticeDuringRecordingReturnsToTheCapsule() async throws {
        let hud = FloatingHUDController(showsPanel: false)
        hud.updatePhase(.recording(UUID(), .hebrew, isModelWarming: false))
        let capsule = hud.viewModel.mode
        hud.showNotice("Microphone saved for next dictation", seconds: 0.05)
        #expect(hud.viewModel.mode != capsule)
        try await Task.sleep(for: .milliseconds(500))
        #expect(hud.viewModel.mode == capsule)
        // While idle it simply goes away, even if another idle event arrives meanwhile.
        hud.updatePhase(.idle)
        hud.showNotice("Copied", seconds: 0.05)
        hud.updatePhase(.idle)
        try await Task.sleep(for: .milliseconds(500))
        #expect(hud.viewModel.mode == .hidden)
    }
}
