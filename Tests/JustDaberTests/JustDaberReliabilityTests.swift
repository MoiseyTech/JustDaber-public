import Foundation
import Testing
@testable import JustDaberCore
@testable import JustDaberProcessing
@testable import JustDaberEngines
@testable import JustDaberDelivery

// MARK: - Deterministic Test Doubles (explicit coordination, zero load-dependent timing assumptions)

private final class StepClock: MonotonicClockProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var currentMs: Double = 1000.0

    func nowMilliseconds() -> Double {
        lock.lock()
        defer { lock.unlock() }
        return currentMs
    }

    func advance(by ms: Double) {
        lock.lock()
        defer { lock.unlock() }
        currentMs += ms
    }
}

private actor Gate {
    private var open = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if open { return }
        await withCheckedContinuation { cont in
            if open {
                cont.resume()
            } else {
                waiters.append(cont)
            }
        }
    }

    func signal() {
        open = true
        let list = waiters
        waiters.removeAll()
        for w in list { w.resume() }
    }
}

private actor OrderedCaptureDouble: AudioCaptureProvider {
    private var onChunk: (@Sendable (AudioChunk) -> Void)?
    private var activeSession: SessionID?
    private(set) var isOpen = false
    private var seq: Int64 = 0
    private let initialChunkCount: Int
    private let tailChunkCount: Int

    init(initialChunkCount: Int = 1, tailChunkCount: Int = 1) {
        self.initialChunkCount = initialChunkCount
        self.tailChunkCount = tailChunkCount
    }

    func startCapture(
        sessionID: SessionID,
        preferredDeviceUID: String?,
        enableRNNoise: Bool,
        onChunk: @escaping @Sendable (AudioChunk) -> Void,
        onGapOrHardwareChange: @escaping @Sendable (String) -> Void
    ) async throws {
        self.activeSession = sessionID
        self.onChunk = onChunk
        self.isOpen = true
        self.seq = 0
        for _ in 0..<initialChunkCount {
            emitChunk(sessionID: sessionID)
        }
    }

    func emitLiveChunk() {
        guard isOpen, let id = activeSession else { return }
        emitChunk(sessionID: id)
    }

    private func emitChunk(sessionID: SessionID) {
        let currentSeq = seq
        seq += 1
        onChunk?(AudioChunk(
            sessionID: sessionID,
            sequenceNumber: currentSeq,
            startSample: currentSeq * 320,
            samples: [Float](repeating: 0.12, count: 320),
            rmsEnergy: 0.12,
            isSpeechFrame: true
        ))
    }

    func stopAndDrain(sessionID: SessionID) async -> (endSample: Int64, hadGap: Bool, hadNonZeroSignal: Bool) {
        isOpen = false
        for _ in 0..<tailChunkCount {
            emitChunk(sessionID: sessionID)
        }
        onChunk = nil
        return (seq * 320, false, true)
    }

    func cancelCapture(sessionID: SessionID) async {
        isOpen = false
        onChunk = nil
    }
}

private enum SyntheticEngineError: Error, LocalizedError {
    case consumeBroken
    var errorDescription: String? { "Synthetic consume failure" }
}

private actor StrictSequenceEngine: ASRAdapter {
    nonisolated let capabilities = ASRCapabilities(
        engine: .mock,
        supportsStreaming: true,
        supportsAutoLanguage: true,
        supportsInitialPrompt: true,
        supportedLanguages: Set(DictationLanguageMode.allCases)
    )
    var loadedModel: ModelDescriptor? { nil }
    var isWarm: Bool { true }

    private(set) var consumedSequences: [Int64] = []
    private(set) var consumedSamples: Int64 = 0
    private(set) var finishRequestedEndSample: Int64 = 0
    private let failConsumeAtSequence: Int64?
    private let artificialCoveredEndSample: Int64?

    init(failConsumeAtSequence: Int64? = nil, artificialCoveredEndSample: Int64? = nil) {
        self.failConsumeAtSequence = failConsumeAtSequence
        self.artificialCoveredEndSample = artificialCoveredEndSample
    }

    func validate(_ descriptor: ModelDescriptor) async throws -> ModelDescriptor { descriptor }
    func load(_ model: ModelDescriptor) async throws {}
    func warmUp() async throws {}
    func begin(_ session: SessionID, options: DecodeOptions) async throws {
        consumedSequences = []
        consumedSamples = 0
        finishRequestedEndSample = 0
    }
    func consume(_ chunk: AudioChunk, session: SessionID) async throws -> PartialResult? {
        if let failAt = failConsumeAtSequence, chunk.sequenceNumber == failAt {
            throw SyntheticEngineError.consumeBroken
        }
        consumedSequences.append(chunk.sequenceNumber)
        consumedSamples += Int64(chunk.samples.count)
        return nil
    }
    func finish(_ session: SessionID, endSample: Int64) async throws -> ASRResult {
        finishRequestedEndSample = endSample
        return ASRResult(
            sessionID: session,
            rawText: "תמלול בדיקה סופי",
            coveredEndSample: artificialCoveredEndSample ?? consumedSamples,
            detectedLanguage: "he",
            hadSpeechActivity: true,
            decodeDurationMs: 5
        )
    }
    func cancel(sessionID: SessionID) async {}
    func unload() async {}
}

private actor GatedPoolDouble: ModelLeaseManaging {
    let engine: StrictSequenceEngine
    let acquireStarted = Gate()
    let allowAcquireFinish = Gate()
    private(set) var activeLeases = 0

    init(engine: StrictSequenceEngine, pauseAcquire: Bool = false) {
        self.engine = engine
        if !pauseAcquire {
            Task { await allowAcquireFinish.signal() }
        }
    }

    func acquireAdapter(modelID: String) async throws -> (adapter: ASRAdapter, descriptor: ModelDescriptor, wasWarm: Bool) {
        await acquireStarted.signal()
        await allowAcquireFinish.wait()
        activeLeases += 1
        let desc = ModelDescriptor(
            id: modelID,
            displayNameHebrew: "Test",
            version: "1",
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
        return (engine, desc, false)
    }

    func releaseLease(modelID: String) async {
        activeLeases = max(0, activeLeases - 1)
    }
}

private actor GatedDeliveryDouble: TextDeliveryProvider {
    private(set) var delivered: [(SessionID, String)] = []
    private var gateBySession: [SessionID: Gate] = [:]
    private var startedByCall = 0
    let firstDeliveryEntered = Gate()
    let allowFirstDeliveryReturn = Gate()

    init(pauseFirstDelivery: Bool = false) {
        if !pauseFirstDelivery {
            Task { await allowFirstDeliveryReturn.signal() }
        }
    }

    func captureTargetAtStart(sessionID: SessionID) async -> String? { nil }
    func clearTarget(sessionID: SessionID) async {}

    func deliver(text: String, sessionID: SessionID, allowClipboardFallback: Bool, smartSpacingEnabled: Bool) async -> DeliveryOutcome {
        startedByCall += 1
        let isFirst = (startedByCall == 1)
        if isFirst {
            await firstDeliveryEntered.signal()
            await allowFirstDeliveryReturn.wait()
        }
        delivered.append((sessionID, text))
        return DeliveryOutcome(status: .verified, blockReason: nil, usedClipboard: false, deliveryDurationMs: 2)
    }

    func count() -> Int { delivered.count }
}

// MARK: - Comprehensive Reliability & Safety Test Suite

@Suite("JustDaber Reliability, Insertion Safety & Semantic FactGuard")
struct JustDaberReliabilityTests {

    @Test("2A: Strict FIFO ordering across buffered-while-loading, live, and drained tail chunks (each consumed exactly once)")
    func testOrderedFIFOAndZeroDropTail() async throws {
        let clock = StepClock()
        let engine = StrictSequenceEngine()
        let pool = GatedPoolDouble(engine: engine, pauseAcquire: true)
        let input = OrderedCaptureDouble(initialChunkCount: 2, tailChunkCount: 2)
        let delivery = GatedDeliveryDouble()
        let metrics = MetricsStore()
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

        let coordinator = SessionCoordinator(
            settingsStore: SettingsStore(directory: tempDir),
            audioCapture: input,
            modelPool: pool,
            textProcessor: LocalTextProcessor(),
            deliveryService: delivery,
            recoveryStore: RecoveryStore(clock: clock),
            metricsStore: metrics,
            clock: clock
        )

        let startTask = Task { await coordinator.startDictation(overrideLanguage: .hebrew) }
        await pool.acquireStarted.wait()

        // Emit 1 extra live chunk while model is still loading (chunks 0, 1, 2 buffered before adapter ready)
        await input.emitLiveChunk()

        // Press stop while model is STILL loading -> input must close immediately and freeze stop timestamp!
        clock.advance(by: 50) // stop at t=1050
        await coordinator.stopDictation()
        let inputOpenAfterStop = await input.isOpen
        #expect(inputOpenAfterStop == false)

        // Advance clock by 250ms while model finishes loading — metric MUST include this model wait time!
        clock.advance(by: 250)
        await pool.allowAcquireFinish.signal()
        await startTask.value

        let seqs = await engine.consumedSequences
        // 2 initial + 1 live + 2 drained tail = 5 chunks strictly ordered [0, 1, 2, 3, 4], consumed ONCE each!
        #expect(seqs == [0, 1, 2, 3, 4])
        #expect(await engine.consumedSamples == 5 * 320)
        #expect(await engine.finishRequestedEndSample == 5 * 320)
        #expect(await pool.activeLeases == 0)

        let recs = await metrics.allRecords()
        try #require(recs.count == 1)
        #expect(recs[0].stopToDoneMs >= 250.0)
    }

    @Test("2A: Consume error mid-stream triggers manual partial recovery instead of silent auto-paste")
    func testConsumeErrorRoutesToPartialManualRecovery() async throws {
        let engine = StrictSequenceEngine(failConsumeAtSequence: 2)
        let pool = GatedPoolDouble(engine: engine)
        let input = OrderedCaptureDouble(initialChunkCount: 2, tailChunkCount: 2)
        let delivery = GatedDeliveryDouble()
        let recovery = RecoveryStore()
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

        let coordinator = SessionCoordinator(
            settingsStore: SettingsStore(directory: tempDir),
            audioCapture: input,
            modelPool: pool,
            textProcessor: LocalTextProcessor(),
            deliveryService: delivery,
            recoveryStore: recovery,
            metricsStore: MetricsStore()
        )

        await coordinator.startDictation()
        await coordinator.stopDictation()

        // Never auto-pasted partial result!
        #expect(await delivery.count() == 0)
        // Partial transcript safely saved in recovery for manual copy!
        let saved = await recovery.current()
        #expect(saved?.processedText == "תמלול בדיקה סופי")
        #expect(await pool.activeLeases == 0)
    }

    @Test("2A: Unprocessed engine coverage gap triggers manual partial recovery instead of auto-paste")
    func testUnprocessedTailCoverageGapRoutesToRecovery() async throws {
        // Engine claims it only covered 320 samples when 1280 were accepted -> gap > 320 -> manual recovery!
        let engine = StrictSequenceEngine(artificialCoveredEndSample: 320)
        let pool = GatedPoolDouble(engine: engine)
        let input = OrderedCaptureDouble(initialChunkCount: 2, tailChunkCount: 2)
        let delivery = GatedDeliveryDouble()
        let recovery = RecoveryStore()
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

        let coordinator = SessionCoordinator(
            settingsStore: SettingsStore(directory: tempDir),
            audioCapture: input,
            modelPool: pool,
            textProcessor: LocalTextProcessor(),
            deliveryService: delivery,
            recoveryStore: recovery,
            metricsStore: MetricsStore()
        )

        await coordinator.startDictation()
        await coordinator.stopDictation()

        #expect(await delivery.count() == 0)
        #expect(await recovery.current()?.processedText == "תמלול בדיקה סופי")
    }

    @Test("2C: Cancelled old session late delivery cannot overwrite a newer session or repopulate RecoveryStore")
    func testStaleDeliveryCannotOverwriteNewSession() async throws {
        let engine = StrictSequenceEngine()
        let pool = GatedPoolDouble(engine: engine)
        let input = OrderedCaptureDouble(initialChunkCount: 1, tailChunkCount: 1)
        let delivery = GatedDeliveryDouble(pauseFirstDelivery: true)
        let recovery = RecoveryStore()
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

        let coordinator = SessionCoordinator(
            settingsStore: SettingsStore(directory: tempDir),
            audioCapture: input,
            modelPool: pool,
            textProcessor: LocalTextProcessor(),
            deliveryService: delivery,
            recoveryStore: recovery,
            metricsStore: MetricsStore()
        )

        // Session 1 enters slow delivery
        await coordinator.startDictation()
        let stop1 = Task { await coordinator.stopDictation() }
        await delivery.firstDeliveryEntered.wait()

        // Cancel Session 1 (e.g. Esc / sleep) and immediately start + complete Session 2!
        await coordinator.cancelDictation(clearSavedRecovery: true)
        await coordinator.startDictation(overrideLanguage: .english)
        await coordinator.stopDictation()

        let session2Recovered = await recovery.current()
        try #require(session2Recovered != nil)
        #expect(session2Recovered?.languageUsed == .english)

        // Now Session 1's late delivery finishes — it MUST NOT overwrite Session 2!
        await delivery.allowFirstDeliveryReturn.signal()
        await stop1.value

        let afterLateReturn = await recovery.current()
        #expect(afterLateReturn?.sessionID == session2Recovered?.sessionID)
        #expect(afterLateReturn?.languageUsed == .english)
    }

    @Test("3.1: TargetGuard detects same-PID tab/chat/field switches, ignores unread badges, avoids browser over-blocking, and prevents double-paste/clipboard clobber")
    func testInsertionSafetyPolicies() {
        // 1. Same PID, different window/tab/chat title -> BLOCKED!
        #expect(TargetGuardPolicy.evaluate(
            originalPID: 500, currentPID: 500,
            originalWindowSignature: "WhatsApp — Daniel", currentWindowSignature: "WhatsApp — Michael",
            originalElementSignature: nil, currentElementSignature: nil,
            wasSecureAtStart: false, isSecureInputEnabledNow: false, isCurrentAXElementSecure: false
        ) == .block(.focusChangedDuringDictation))

        // 2. Same PID, volatile unread badge prefix "(3) WhatsApp — Daniel" -> normalized, ALLOWED!
        #expect(TargetGuardPolicy.evaluate(
            originalPID: 500, currentPID: 500,
            originalWindowSignature: "WhatsApp — Daniel", currentWindowSignature: "(3) WhatsApp — Daniel",
            originalElementSignature: nil, currentElementSignature: nil,
            wasSecureAtStart: false, isSecureInputEnabledNow: false, isCurrentAXElementSecure: false
        ) == .allow)

        // 3. Same PID, browser with partial/nil AX signatures -> ALLOWED (no false over-blocking)!
        #expect(TargetGuardPolicy.evaluate(
            originalPID: 500, currentPID: 500,
            originalWindowSignature: "Chrome — Inbox", currentWindowSignature: nil,
            originalElementSignature: nil, currentElementSignature: nil,
            wasSecureAtStart: false, isSecureInputEnabledNow: false, isCurrentAXElementSecure: false
        ) == .allow)

        // 4. Same PID & same window, but switched from message box to search field -> BLOCKED!
        #expect(TargetGuardPolicy.evaluate(
            originalPID: 500, currentPID: 500,
            originalWindowSignature: "Slack — #general", currentWindowSignature: "Slack — #general",
            originalElementSignature: "AXTextArea|id:composer", currentElementSignature: "AXTextField|id:search",
            wasSecureAtStart: false, isSecureInputEnabledNow: false, isCurrentAXElementSecure: false
        ) == .block(.focusChangedDuringDictation))

        // 5. Direct AX write reported .success but verification was delayed/inconclusive -> DO NOT fallback to clipboard Cmd+V!
        #expect(DirectInsertionDecision.resolve(setStatusSuccess: true, verified: true) == .returnVerified)
        #expect(DirectInsertionDecision.resolve(setStatusSuccess: true, verified: false) == .returnUnverifiedDoNotFallback)
        #expect(DirectInsertionDecision.resolve(setStatusSuccess: false, verified: false) == .fallbackToClipboard)

        // 6. Clipboard ownership guard: user copied new content OR session cancelled -> abort paste AND skip restore!
        #expect(ClipboardGuardPolicy.shouldProceedWithPaste(currentChangeCount: 10, expectedChangeCount: 10, isSessionStillValid: true) == true)
        #expect(ClipboardGuardPolicy.shouldProceedWithPaste(currentChangeCount: 10, expectedChangeCount: 10, isSessionStillValid: false) == false)
        #expect(ClipboardGuardPolicy.shouldProceedWithPaste(currentChangeCount: 11, expectedChangeCount: 10, isSessionStillValid: true) == false)
        #expect(ClipboardGuardPolicy.shouldRestoreClipboard(currentChangeCount: 10, expectedChangeCount: 10) == true)
        #expect(ClipboardGuardPolicy.shouldRestoreClipboard(currentChangeCount: 11, expectedChangeCount: 10) == false)

        // 7. Pre-write validation gate: cancellation or cleared snapshot blocks AX write & Cmd+V even when target matches!
        #expect(PreWriteValidationPolicy.evaluateBeforeWrite(
            isSessionCancelled: true, hasActiveSnapshot: true, targetDecision: .allow, clipboardChangeCountMatches: true
        ) == .block(.sessionCancelled))
        #expect(PreWriteValidationPolicy.evaluateBeforeWrite(
            isSessionCancelled: false, hasActiveSnapshot: false, targetDecision: .allow, clipboardChangeCountMatches: true
        ) == .block(.sessionCancelled))
        #expect(PreWriteValidationPolicy.evaluateBeforeWrite(
            isSessionCancelled: false, hasActiveSnapshot: true, targetDecision: .allow, clipboardChangeCountMatches: false
        ) == .block(.focusChangedDuringDictation))
        #expect(PreWriteValidationPolicy.evaluateBeforeWrite(
            isSessionCancelled: false, hasActiveSnapshot: true, targetDecision: .block(.securePasswordField), clipboardChangeCountMatches: true
        ) == .block(.securePasswordField))
        #expect(PreWriteValidationPolicy.evaluateBeforeWrite(
            isSessionCancelled: false, hasActiveSnapshot: true, targetDecision: .allow, clipboardChangeCountMatches: true
        ) == .allow)
    }

    @Test("Start-race & mid-delivery cancel: clearTarget immediately prevents MacTextInsertionService from writing after cancel")
    func testMidDeliveryClearTargetCancelsInsertion() async {
        let insertion = MacTextInsertionService()
        let sid = UUID()
        _ = await insertion.captureTargetAtStart(sessionID: sid)
        // Simulate Esc / Screen Lock cancelling the session before deliver() executes its write
        await insertion.clearTarget(sessionID: sid)
        let outcome = await insertion.deliver(
            text: "לא להדביק אחרי ביטול",
            sessionID: sid,
            allowClipboardFallback: true,
            smartSpacingEnabled: false
        )
        #expect(outcome.status == .blocked)
        #expect(outcome.blockReason == .sessionCancelled)
        #expect(outcome.usedClipboard == false)
    }

    @Test("3.3: Qwen3/DictaLM reasoning cleanup, technical tag preservation, suspicious output isolation, and semantic FactGuard counter-tests")
    func testQwenDictaCleaningAndSemanticFactGuard() async throws {
        // 1. Multiple multiline <think> and <thinking> blocks (mixed case) cleaned cleanly
        let multiThink = """
        <THINK>
        step 1: check Hebrew
        step 2: fix comma
        </THINK>
        <thinking>
        double check
        </thinking>
        לשלוח את ההודעה לדניאל מחר.
        """
        let cleaned1 = FactGuardValidator.cleanModelOutputDetailed(multiThink, original: "לשלוח את ההודעה לדניאל מחר")
        #expect(cleaned1.isSuspicious == false)
        #expect(cleaned1.text == "לשלוח את ההודעה לדניאל מחר.")

        // 2. Leading Think: / Thought: preamble stripped, while Answer: prefix cleaned
        let thoughtPreamble = "Thought: User wants punctuation fixed.\nAnswer: לשלוח את ההודעה לדניאל מחר."
        let cleaned2 = FactGuardValidator.cleanModelOutputDetailed(thoughtPreamble, original: "לשלוח את ההודעה לדניאל מחר")
        #expect(cleaned2.isSuspicious == false)
        #expect(cleaned2.text == "לשלוח את ההודעה לדניאל מחר.")

        // 3. Legitimate user prose containing "I think:" is NOT mangled
        let prose = "I think: we should meet at 09:00 tomorrow."
        let cleanedProse = FactGuardValidator.cleanModelOutputDetailed(prose, original: "I think we should meet at 09:00 tomorrow")
        #expect(cleanedProse.isSuspicious == false)
        #expect(cleanedProse.text == prose)

        // 4. User dictated technical text containing literal <think> tags -> preserved intact!
        let techInput = "Make sure the parser strips <think> tags safely."
        let cleanedTech = FactGuardValidator.cleanModelOutputDetailed(techInput, original: techInput)
        #expect(cleanedTech.isSuspicious == false)
        #expect(cleanedTech.text == techInput)

        // 5. Truncated unclosed <think> -> flagged suspicious; LocalAIPolishService NEVER exposes raw reasoning even in preview!
        let suspiciousService = LocalAIPolishService { _, _, _ in
            return "<think>\nHmm I am still thinking about how to rewrite..."
        }
        let suspiciousOutcome = try await suspiciousService.polish(
            text: "לשלוח את ההודעה לדניאל מחר",
            mode: .quickClean,
            model: .qwen3Multilingual
        )
        #expect(suspiciousOutcome.isOutputSuspicious == true)
        #expect(suspiciousOutcome.factGuard.passed == false)
        #expect(suspiciousOutcome.previewText == "לשלוח את ההודעה לדניאל מחר")
        #expect(suspiciousOutcome.safeOutputText == "לשלוח את ההודעה לדניאל מחר")
        #expect(!suspiciousOutcome.previewText.contains("<think>"))

        // 6. Counter-tests: punctuation-only, filler removal, stutter collapse, and email framing PASS cleanly!
        let punctOnly = FactGuardValidator.validate(
            original: "להגיע ב-09:00 ולצאת ב-17:00",
            rewritten: "להגיע ב-09:00, ולצאת ב-17:00."
        )
        #expect(punctOnly.passed == true)
        #expect(punctOnly.summaryMessage.contains("please review before applying"))

        let fillerAndStutter = FactGuardValidator.validate(
            original: "אממ אני אני רוצה כאילו לשלוח את ההודעה לדניאל מחר",
            rewritten: "אני רוצה לשלוח את ההודעה לדניאל מחר."
        )
        #expect(fillerAndStutter.passed == true)

        let emailFormat = FactGuardValidator.validate(
            original: "לשלוח את ההודעה לדניאל מחר",
            rewritten: "שלום,\n\nלשלוח את ההודעה לדניאל מחר.\n\nתודה,"
        )
        #expect(emailFormat.passed == true)

        // 7. Semantic traps: bare Hebrew name change, prefixed Hebrew name change, dictionary term change, and swapped numbers ALL fail!
        #expect(!FactGuardValidator.validate(
            original: "דניאל ביקש שנבדוק את הקובץ",
            rewritten: "יוסי ביקש שנבדוק את הקובץ"
        ).passed)

        #expect(!FactGuardValidator.validate(
            original: "להזמין 3 ספרים ו-5 מחברות",
            rewritten: "להזמין 5 ספרים ו-3 מחברות"
        ).passed)

        let dict = [DictionaryEntry(spokenForms: ["דניאל"], writtenForm: "דניאל")]
        #expect(!FactGuardValidator.validate(
            original: "דיברתי עם דניאל",
            rewritten: "דיברתי עם חבר",
            dictionaryEntries: dict
        ).passed)
    }

    @Test("Permission Diagnostics & Preflight: separates AX vs PostEvent blocks, throttles repeated prompts, and collects in-process diagnostics")
    func testPermissionSeparationThrottleAndInProcessDiagnostics() {
        // 1. Separate Accessibility vs PostEvent failures cleanly
        #expect(PermissionPreflightPolicy.evaluate(axTrusted: false, postEventTrusted: false, requiresPostEvent: false) == .accessibilityPermissionMissing)
        #expect(PermissionPreflightPolicy.evaluate(axTrusted: false, postEventTrusted: true, requiresPostEvent: true) == .accessibilityPermissionMissing)
        #expect(PermissionPreflightPolicy.evaluate(axTrusted: true, postEventTrusted: false, requiresPostEvent: true) == .postEventPermissionMissing)
        #expect(PermissionPreflightPolicy.evaluate(axTrusted: true, postEventTrusted: false, requiresPostEvent: false) == nil)
        #expect(PermissionPreflightPolicy.evaluate(axTrusted: true, postEventTrusted: true, requiresPostEvent: true) == nil)

        // 2. Throttle prevents nagging on every dictation when permission is already known missing
        var throttle = PermissionPromptThrottle()
        #expect(throttle.shouldPromptForMissingAccessibility(isCurrentlyTrusted: false) == true)
        #expect(throttle.shouldPromptForMissingAccessibility(isCurrentlyTrusted: false) == false)
        #expect(throttle.shouldPromptForMissingAccessibility(isCurrentlyTrusted: false) == false)
        #expect(throttle.shouldPromptForMissingAccessibility(isCurrentlyTrusted: true) == false)
        #expect(throttle.shouldPromptForMissingAccessibility(isCurrentlyTrusted: false) == true)

        #expect(throttle.shouldPromptForMissingPostEvent(isCurrentlyTrusted: false) == true)
        #expect(throttle.shouldPromptForMissingPostEvent(isCurrentlyTrusted: false) == false)

        // 3. In-process diagnostics reflect the actual running process PID
        let diag = MacTextInsertionService.collectInProcessDiagnostics()
        #expect(diag.processID == ProcessInfo.processInfo.processIdentifier)
        #expect(!diag.appPath.isEmpty)
        #expect(!diag.bundleID.isEmpty)
    }
}
