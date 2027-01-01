import Foundation
import Testing
@testable import JustDaberCore
@testable import JustDaberProcessing
@testable import JustDaberEngines

// Standalone regression probes for JustDaber c3cd162.
// Copy into Tests/JustDaberTests/ and run swift test --filter JustDaberReviewTests.
// No microphone, clipboard, network, speech weights or GUI required by these probes.
private actor ReviewInput: AudioCaptureProvider {
    private var send: (@Sendable (AudioChunk) -> Void)?
    private(set) var open = false
    private let drainTail: Bool
    init(drainTail: Bool) { self.drainTail = drainTail }
    func startCapture(sessionID: SessionID, preferredDeviceUID: String?, enableRNNoise: Bool,
                      onChunk: @escaping @Sendable (AudioChunk) -> Void,
                      onGapOrHardwareChange: @escaping @Sendable (String) -> Void) async throws {
        open = true
        send = onChunk
        emit(sessionID, seq: 0)
    }
    private func emit(_ id: SessionID, seq: Int64) {
        send?(AudioChunk(sessionID: id, sequenceNumber: seq, startSample: 320 * seq,
                         samples: [Float](repeating: 0.15, count: 320),
                         rmsEnergy: 0.15, isSpeechFrame: true))
    }
    func stopAndDrain(sessionID: SessionID) async -> (endSample: Int64, hadGap: Bool, hadNonZeroSignal: Bool) {
        open = false
        if drainTail {
            emit(sessionID, seq: 1)
            // Allow the coordinator to receive the final callback before returning from drain.
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        send = nil
        return (drainTail ? 640 : 320, false, true)
    }
    func cancelCapture(sessionID: SessionID) async { open = false; send = nil }
}

private actor ReviewEngine: ASRAdapter {
    nonisolated let capabilities = ASRCapabilities(engine: .mock, supportsStreaming: true,
        supportsAutoLanguage: true, supportsInitialPrompt: false,
        supportedLanguages: Set(DictationLanguageMode.allCases))
    var loadedModel: ModelDescriptor? { nil }
    var isWarm: Bool { true }
    private(set) var consumed: Int64 = 0
    private(set) var requestedEnd: Int64 = 0
    func validate(_ descriptor: ModelDescriptor) async throws -> ModelDescriptor { descriptor }
    func load(_ model: ModelDescriptor) async throws {}
    func warmUp() async throws {}
    func begin(_ session: SessionID, options: DecodeOptions) async throws { consumed = 0 }
    func consume(_ chunk: AudioChunk, session: SessionID) async throws -> PartialResult? {
        consumed += Int64(chunk.samples.count)
        return nil
    }
    func finish(_ session: SessionID, endSample: Int64) async throws -> ASRResult {
        requestedEnd = endSample
        return ASRResult(sessionID: session, rawText: "דוגמה", coveredEndSample: consumed,
                         detectedLanguage: "he", hadSpeechActivity: true, decodeDurationMs: 1)
    }
    func cancel(sessionID: SessionID) async {}
    func unload() async {}
}

private actor ReviewPool: ModelLeaseManaging {
    let engine = ReviewEngine()
    var paused: Bool
    private(set) var requested = false
    init(paused: Bool) { self.paused = paused }
    func resume() { paused = false }
    func acquireAdapter(modelID: String) async throws -> (adapter: ASRAdapter, descriptor: ModelDescriptor, wasWarm: Bool) {
        requested = true
        for _ in 0..<500 where paused { try await Task.sleep(nanoseconds: 5_000_000) }
        let model = ModelDescriptor(id: modelID, displayNameHebrew: "Test", version: "1",
            engine: .mock, architecture: "mock", files: [], sourceURL: "local", license: "MIT",
            supportedLanguages: DictationLanguageMode.allCases, quantization: "F16",
            isVerifiedSource: true, folderPath: "/tmp")
        return (engine, model, true)
    }
    func releaseLease(modelID: String) async {}
}

private actor ReviewOutput: TextDeliveryProvider {
    private(set) var requested = false
    var paused: Bool
    init(paused: Bool) { self.paused = paused }
    func resume() { paused = false }
    func captureTargetAtStart(sessionID: SessionID) async -> String? { nil }
    func clearTarget(sessionID: SessionID) async {}
    func deliver(text: String, sessionID: SessionID, allowClipboardFallback: Bool, smartSpacingEnabled: Bool) async -> DeliveryOutcome {
        requested = true
        for _ in 0..<500 where paused { try? await Task.sleep(nanoseconds: 5_000_000) }
        return DeliveryOutcome(status: .verified, blockReason: nil, usedClipboard: false, deliveryDurationMs: 1)
    }
}

private struct ReviewRig {
    let input: ReviewInput
    let pool: ReviewPool
    let output: ReviewOutput
    let recovery = RecoveryStore()
    let coordinator: SessionCoordinator
    init(drainTail: Bool = false, slowModel: Bool = false, slowOutput: Bool = false) {
        input = ReviewInput(drainTail: drainTail)
        pool = ReviewPool(paused: slowModel)
        output = ReviewOutput(paused: slowOutput)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        coordinator = SessionCoordinator(settingsStore: SettingsStore(directory: directory),
            audioCapture: input, modelPool: pool, textProcessor: LocalTextProcessor(),
            deliveryService: output, recoveryStore: recovery, metricsStore: MetricsStore())
    }
    func waitForRecording() async throws {
        for _ in 0..<200 {
            if case .recording = await coordinator.currentPhase() { return }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        throw ReviewError.didNotStart
    }
    enum ReviewError: Error { case didNotStart }
}

@Suite struct JustDaberReviewTests {
    @Test func drainTailReachesEngine() async throws {
        let rig = ReviewRig(drainTail: true)
        await rig.coordinator.startDictation()
        try await rig.waitForRecording()
        await rig.coordinator.stopDictation()
        let consumed = await rig.pool.engine.consumed
        let requested = await rig.pool.engine.requestedEnd
        #expect(consumed == 640)
        #expect(requested == consumed)
    }

    @Test func stopClosesInputEvenWhenModelIsNotReady() async throws {
        let rig = ReviewRig(slowModel: true)
        let start = Task { await rig.coordinator.startDictation() }
        try await rig.waitForRecording()
        for _ in 0..<100 {
            if await rig.pool.requested { break }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        try #require(await rig.pool.requested)
        let stop = Task { await rig.coordinator.stopDictation() }
        try await Task.sleep(nanoseconds: 100_000_000)
        let stillOpen = await rig.input.open
        await rig.pool.resume()
        await stop.value
        await start.value
        #expect(!stillOpen)
    }

    /// Speech captured while an unloaded model loads again must all reach the engine.
    @Test func speechDuringModelLoadIsKept() async throws {
        let rig = ReviewRig(drainTail: true, slowModel: true)
        let start = Task { await rig.coordinator.startDictation() }
        try await rig.waitForRecording()
        let stop = Task { await rig.coordinator.stopDictation() }
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(await rig.pool.engine.consumed == 0)
        await rig.pool.resume()
        await stop.value
        await start.value
        #expect(await rig.pool.engine.consumed == 640)
        #expect(await rig.pool.engine.requestedEnd == 640)
    }

    @Test func lateDeliveryCannotRepopulateRecoveryAfterLock() async throws {
        let rig = ReviewRig(slowOutput: true)
        await rig.coordinator.startDictation()
        try await rig.waitForRecording()
        let stop = Task { await rig.coordinator.stopDictation() }
        for _ in 0..<200 {
            if await rig.output.requested { break }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        try #require(await rig.output.requested)
        await rig.coordinator.handleScreenLocked()
        await rig.output.resume()
        await stop.value
        let restored = await rig.recovery.current()
        #expect(restored == nil)
    }

    @Test func hebrewNameChangeNeedsReview() {
        let verdict = FactGuardValidator.validate(original: "לשלוח את ההודעה לדניאל מחר",
                                                  rewritten: "לשלוח את ההודעה למיכאל מחר")
        #expect(!verdict.passed)
    }

    @Test func reassignedTimesNeedReview() {
        let verdict = FactGuardValidator.validate(original: "להגיע ב-09:00 ולצאת ב-17:00",
                                                  rewritten: "להגיע ב-17:00 ולצאת ב-09:00")
        #expect(!verdict.passed)
    }
}

