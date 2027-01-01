import Foundation

/// Engine contract per §6.
public protocol ASRAdapter: Sendable {
    var capabilities: ASRCapabilities { get }
    var loadedModel: ModelDescriptor? { get async }
    var isWarm: Bool { get async }

    func validate(_ descriptor: ModelDescriptor) async throws -> ModelDescriptor
    func load(_ model: ModelDescriptor) async throws
    func warmUp() async throws
    func begin(_ session: SessionID, options: DecodeOptions) async throws
    func consume(_ chunk: AudioChunk, session: SessionID) async throws -> PartialResult?
    func finish(_ session: SessionID, endSample: Int64) async throws -> ASRResult
    func cancel(sessionID: SessionID) async
    func unload() async
}

/// Audio capture contract for live mic and deterministic real-time replay / fault injection (§5, §11, §16).
public protocol AudioCaptureProvider: Sendable {
    func startCapture(
        sessionID: SessionID,
        preferredDeviceUID: String?,
        enableRNNoise: Bool,
        onChunk: @escaping @Sendable (AudioChunk) -> Void,
        onGapOrHardwareChange: @escaping @Sendable (String) -> Void
    ) async throws
    /// Stops hardware input, drains converter buffers, and returns final sample count & whether any gap occurred.
    func stopAndDrain(sessionID: SessionID) async -> (endSample: Int64, hadGap: Bool, hadNonZeroSignal: Bool)
    func cancelCapture(sessionID: SessionID) async
}

public extension AudioCaptureProvider {
    func startCapture(
        sessionID: SessionID,
        preferredDeviceUID: String?,
        onChunk: @escaping @Sendable (AudioChunk) -> Void,
        onGapOrHardwareChange: @escaping @Sendable (String) -> Void
    ) async throws {
        try await startCapture(
            sessionID: sessionID,
            preferredDeviceUID: preferredDeviceUID,
            enableRNNoise: false,
            onChunk: onChunk,
            onGapOrHardwareChange: onGapOrHardwareChange
        )
    }
}

/// Target capture and single-attempt text insertion contract (§10, §15.2).
public protocol TextDeliveryProvider: Sendable {
    func captureTargetAtStart(sessionID: SessionID) async -> String?
    func deliver(
        text: String,
        sessionID: SessionID,
        allowClipboardFallback: Bool,
        smartSpacingEnabled: Bool
    ) async -> DeliveryOutcome
    func clearTarget(sessionID: SessionID) async
}

public extension TextDeliveryProvider {
    func deliver(
        text: String,
        sessionID: SessionID,
        allowClipboardFallback: Bool
    ) async -> DeliveryOutcome {
        await deliver(
            text: text,
            sessionID: sessionID,
            allowClipboardFallback: allowClipboardFallback,
            smartSpacingEnabled: false
        )
    }
}

/// Pure local text post-processor contract (§8).
public protocol TextProcessingProvider: Sendable {
    func process(
        rawText: String,
        language: DictationLanguageMode,
        dictionary: [DictionaryEntry],
        naturalPunctuation: Bool,
        forceTrailingPeriod: Bool,
        stripTrailingPeriodOnShortMessage: Bool,
        snippetsEnabled: Bool,
        snippets: [SnippetEntry],
        vocabulary: VocabularyPreferences
    ) -> (processed: String, appliedRules: [String])
}

public extension TextProcessingProvider {
    func process(
        rawText: String,
        language: DictationLanguageMode,
        dictionary: [DictionaryEntry],
        naturalPunctuation: Bool,
        forceTrailingPeriod: Bool,
        stripTrailingPeriodOnShortMessage: Bool = false
    ) -> (processed: String, appliedRules: [String]) {
        process(
            rawText: rawText,
            language: language,
            dictionary: dictionary,
            naturalPunctuation: naturalPunctuation,
            forceTrailingPeriod: forceTrailingPeriod,
            stripTrailingPeriodOnShortMessage: stripTrailingPeriodOnShortMessage,
            snippetsEnabled: false,
            snippets: [],
            vocabulary: .init()
        )
    }
}

public protocol ModelLeaseManaging: Sendable {
    func acquireAdapter(modelID: String) async throws -> (adapter: ASRAdapter, descriptor: ModelDescriptor, wasWarm: Bool)
    func releaseLease(modelID: String) async
    /// A lease on a model that is already in memory. Never loads one.
    func acquireIfLoaded(modelID: String) async -> ASRAdapter?
}

public extension ModelLeaseManaging {
    func acquireIfLoaded(modelID: String) async -> ASRAdapter? { nil }
}

/// An engine that can ask the Hebrew model about Mix audio it is unsure of.
public protocol MixAssistable: ASRAdapter {
    /// Holds for `session` only.
    func assistMix(with hebrew: ASRAdapter, session: SessionID) async
}

public enum DictationUIEvent: Sendable, Equatable {
    case phaseChanged(SessionPhase)
    case temporaryMuteChanged(SessionID, Bool)
    case audioLevelUpdated(SessionID, Float)
    case partialDraftUpdated(PartialResult)
    case completed(SessionID, text: String, outcome: DeliveryOutcome, totalStopToDoneMs: Double)
    case needsManualRecovery(RecoveredDictation, reasonHebrew: String)
    case errorOccurred(String)
}

/// Central single-source-of-truth state machine per §5 & §15.1.
/// Every asynchronous callback re-verifies `SessionID`, `lockGeneration`, and `SessionPhase` before acting.
public actor SessionCoordinator {
    private let settingsStore: SettingsStore
    private let audioCapture: AudioCaptureProvider
    private let modelPool: ModelLeaseManaging
    private let textProcessor: TextProcessingProvider
    private let deliveryService: TextDeliveryProvider
    private let history: TranscriptHistory?
    private let recordings: RecordingLog?
    private let recoveryStore: RecoveryStore
    private let metricsStore: MetricsStore
    private let clock: MonotonicClockProtocol

    private var phase: SessionPhase = .idle
    private var activeSessionID: SessionID?
    private var activeRetryToken: UUID?
    private var uiObserver: (@Sendable (DictationUIEvent) -> Void)?

    private struct DrainedStopSummary {
        let endSample: Int64
        let hadGap: Bool
        let hadNonZeroSignal: Bool
        let stopDrainMs: Double
    }

    // Active session state frozen at start (§5 ProfileResolver, §15.1)
    private struct ActiveSessionContext {
        let id: SessionID
        var lockGenerationAtStart: UInt64
        let frozenSettings: AppSettings
        var resolvedProfile: ResolvedSessionProfile
        var language: DictationLanguageMode { resolvedProfile.language }
        var modelID: String { resolvedProfile.modelID }
        let startEventMs: Double
        var firstSampleMs: Double?

        // Ordered FIFO ingestion stream: onChunk synchronously yields into continuation (zero out-of-order Tasks).
        var chunkContinuation: AsyncStream<AudioChunk>.Continuation?
        var chunkPumpTask: Task<Void, Never>?
        var targetLookupCompleted: Bool = false
        /// Off in terminals, where a pasted line break can run a command.
        var voiceCommands = false
        var captureStarted: Bool = false
        var captureStoppedAndDrained: Bool = false
        var drainedSummary: DrainedStopSummary?
        var drainWaiters: [CheckedContinuation<Void, Never>] = []
        var isDrainingCapture: Bool = false

        // Serialized adapter feed queue
        var adapter: ASRAdapter?
        var wasWarmAtStart: Bool = false
        var adapterReady: Bool = false
        var pendingChunksForAdapter: [AudioChunk] = []
        var isFlushingToAdapter: Bool = false
        var consumedSamplesCount: Int64 = 0
        var lastConsumedSequence: Int64 = -1
        var consumeError: Error? = nil

        // Accounting & state
        var totalSamplesReceived: Int64 = 0
        var acceptedSamplesCount: Int64 = 0
        var acceptedSequenceNumber: Int64 = 0
        var acceptedRetryAudioSamples: [Float] = []
        /// Decided at the start, so the sound is whole or not kept at all.
        lazy var keepsRecording = frozenSettings.keepsRecordings() && !frozenSettings.strictZeroRetentionAfterDelivery
        var hadNonZeroAcceptedSample: Bool = false
        var isTemporarilyMuted: Bool = false
        var hadAnySpeechFrame: Bool = false
        var hadCaptureGap: Bool = false

        // Early stop requested before model finished loading (preserves original stopEventMs!)
        var earlyStopRequested: Bool = false
        var earlyStopEventMs: Double? = nil
    }

    private var activeContext: ActiveSessionContext?
    // Cancellation and finish can resume in either order. Only the owning session
    // can return its lease, even if another session already uses the same model.
    private var dictationLeases = [SessionID: [String]]()

    private func releaseDictationLease(_ id: SessionID) async {
        for modelID in dictationLeases.removeValue(forKey: id) ?? [] { await modelPool.releaseLease(modelID: modelID) }
    }

    public init(
        settingsStore: SettingsStore,
        audioCapture: AudioCaptureProvider,
        modelPool: ModelLeaseManaging,
        textProcessor: TextProcessingProvider,
        deliveryService: TextDeliveryProvider,
        recoveryStore: RecoveryStore,
        history: TranscriptHistory? = nil,
        recordings: RecordingLog? = nil,
        metricsStore: MetricsStore,
        clock: MonotonicClockProtocol = SystemMonotonicClock()
    ) {
        self.settingsStore = settingsStore
        self.audioCapture = audioCapture
        self.modelPool = modelPool
        self.textProcessor = textProcessor
        self.deliveryService = deliveryService
        self.history = history
        self.recordings = recordings
        self.recoveryStore = recoveryStore
        self.metricsStore = metricsStore
        self.clock = clock
    }

    public func setUIObserver(_ observer: @escaping @Sendable (DictationUIEvent) -> Void) {
        self.uiObserver = observer
    }

    public func currentPhase() -> SessionPhase {
        phase
    }

    /// Toggle shortcut handler (§2.2, B04): starts if idle, stops if starting/recording, ignores repeats during finalizing/delivering.
    public func handleTogglePress(forceLanguage: DictationLanguageMode? = nil) async {
        switch phase {
        case .idle:
            await startDictation(overrideLanguage: forceLanguage)
        case .starting(let id, _), .recording(let id, _, _):
            await stopDictation(expectedSessionID: id)
        case .finalizing, .delivering:
            // Ignore extra presses during finalization to prevent duplicate submission (§7.4, §15.1, B04).
            break
        }
    }

    /// Hold-to-talk keyDown handler (§2.2).
    public func handleHoldKeyDown(forceLanguage: DictationLanguageMode? = nil) async {
        if case .idle = phase {
            await startDictation(overrideLanguage: forceLanguage)
        }
    }

    /// Hold-to-talk keyUp handler (§2.2).
    public func handleHoldKeyUp() async {
        switch phase {
        case .starting(let id, _), .recording(let id, _, _):
            await stopDictation(expectedSessionID: id)
        default:
            break
        }
    }

    /// Start dictation immediately without waiting for double-click detection (§2.2, §15.1).
    /// Claims session ownership and transitions to `.starting` SYNCHRONOUSLY before the very first `await`
    /// so KeyUp / Cancel / Screen Lock arriving during target lookup or startup are never lost.
    public func startDictation(overrideLanguage: DictationLanguageMode? = nil) async {
        guard case .idle = phase, activeSessionID == nil else { return }

        // 1. Synchronously claim session ownership BEFORE any `await` suspension point!
        activeRetryToken = nil
        let tStart = clock.nowMilliseconds()
        let sessionID = UUID()
        let frozen = settingsStore.settings
        let explicitOneShot = overrideLanguage

        let preliminaryProfile = ProfileResolver.resolve(
            settings: frozen,
            targetBundleID: nil,
            oneShotLanguage: explicitOneShot
        )

        let (chunkStream, chunkContinuation) = AsyncStream<AudioChunk>.makeStream()
        var initialCtx = ActiveSessionContext(
            id: sessionID,
            lockGenerationAtStart: 0,
            frozenSettings: frozen,
            resolvedProfile: preliminaryProfile,
            startEventMs: tStart
        )
        initialCtx.chunkContinuation = chunkContinuation

        activeSessionID = sessionID
        activeContext = initialCtx
        transition(to: .starting(sessionID, preliminaryProfile.language))

        // 2. Clear transient retry audio and capture lock generation, re-verifying session validity right after `await`.
        await recoveryStore.clearTransientAudio()
        let lockGen = await recoveryStore.currentLockGeneration()
        guard isSessionActive(sessionID), activeContext?.earlyStopRequested != true else {
            chunkContinuation.finish()
            await cleanupAndReset(sessionID: sessionID)
            return
        }
        activeContext?.lockGenerationAtStart = lockGen

        // 3. Capture paste target at start (§10, B06, B07). If KeyUp / Cancel / Lock arrived while waiting,
        //    abort cleanly BEFORE opening the microphone!
        let targetBundleID = await deliveryService.captureTargetAtStart(sessionID: sessionID)
        guard isSessionActive(sessionID), activeContext?.earlyStopRequested != true else {
            chunkContinuation.finish()
            await deliveryService.clearTarget(sessionID: sessionID)
            await cleanupAndReset(sessionID: sessionID)
            return
        }

        let resolved = ProfileResolver.resolve(
            settings: frozen,
            targetBundleID: targetBundleID,
            oneShotLanguage: explicitOneShot
        )
        activeContext?.resolvedProfile = resolved
        activeContext?.targetLookupCompleted = true
        activeContext?.voiceCommands = frozen.voiceCommands && !DictationOutput.isTerminal(targetBundleID)
        if resolved.language != preliminaryProfile.language {
            transition(to: .starting(sessionID, resolved.language))
            guard isSessionActive(sessionID), activeContext?.earlyStopRequested != true else {
                chunkContinuation.finish()
                await deliveryService.clearTarget(sessionID: sessionID)
                await cleanupAndReset(sessionID: sessionID)
                return
            }
        }

        let pumpTask = Task { [weak self] in
            for await chunk in chunkStream {
                await self?.ingestChunkSequentially(chunk)
            }
        }
        activeContext?.chunkPumpTask = pumpTask

        let chosenLanguage = resolved.language
        let modelID = resolved.modelID

        // 4. Start microphone capture immediately so we don't miss the first syllable while leasing/checking model (§7.1, B01).
        let useRNNoiseForMic = frozen.isNoiseFilterEnabled(forDeviceUID: frozen.selectedMicrophoneUID)
        do {
            try await audioCapture.startCapture(
                sessionID: sessionID,
                preferredDeviceUID: frozen.selectedMicrophoneUID,
                enableRNNoise: useRNNoiseForMic,
                onChunk: { chunk in
                    // Synchronous FIFO yield — guarantees exact chunk ordering and deterministic drain barrier!
                    chunkContinuation.yield(chunk)
                },
                onGapOrHardwareChange: { [weak self] reason in
                    Task { await self?.handleHardwareAnomaly(sessionID: sessionID, reason: reason) }
                }
            )
        } catch {
            guard isSessionActive(sessionID) else { return }
            await cleanupAndReset(sessionID: sessionID)
            let message = (error as? LocalizedError)?.errorDescription ?? "Could not open the microphone. Check Settings → Audio."
            emit(.errorOccurred(message))
            return
        }

        guard isSessionActive(sessionID) else {
            await audioCapture.cancelCapture(sessionID: sessionID)
            chunkContinuation.finish()
            await deliveryService.clearTarget(sessionID: sessionID)
            return
        }
        activeContext?.captureStarted = true

        // If user already pressed stop while `startCapture` was opening, close input immediately now!
        if let earlyStopMs = activeContext?.earlyStopEventMs {
            await stopAndDrainInputIfNeeded(sessionID: sessionID, stopEventMs: earlyStopMs)
            guard isSessionActive(sessionID) else { return }
            if (activeContext?.acceptedSamplesCount ?? 0) == 0 {
                await cleanupAndReset(sessionID: sessionID)
                return
            }
        }

        // Acquire model lease & begin decoding session.
        do {
            let lease = try await modelPool.acquireAdapter(modelID: modelID)
            guard isSessionActive(sessionID) else {
                await modelPool.releaseLease(modelID: modelID)
                return
            }

            let promptHints = frozen.recognitionHints(for: chosenLanguage)
            var decodeOptions = DecodeOptions(
                language: chosenLanguage,
                translate: false,
                useBeamSearch: false,
                promptHints: Array(promptHints),
                rollingConfig: frozen.whisperRolling,
                enableBackgroundRolling: true
            )
            decodeOptions.voiceCommands = activeContext?.voiceCommands ?? false
            decodeOptions.checkTerms(frozen, cleanup: activeContext?.resolvedProfile.naturalPunctuationEnabled ?? true)

            do {
                try await lease.adapter.begin(sessionID, options: decodeOptions)
            } catch {
                await lease.adapter.cancel(sessionID: sessionID)
                await modelPool.releaseLease(modelID: modelID)
                throw error
            }
            var leased = [modelID]
            if chosenLanguage == .mixed, frozen.hebrewModelID != modelID, let mix = lease.adapter as? MixAssistable,
               let hebrew = await modelPool.acquireIfLoaded(modelID: frozen.hebrewModelID) {
                leased.append(frozen.hebrewModelID)
                await mix.assistMix(with: hebrew, session: sessionID)
            }
            guard isSessionActive(sessionID) else {
                await lease.adapter.cancel(sessionID: sessionID)
                for id in leased { await modelPool.releaseLease(modelID: id) }
                return
            }

            dictationLeases[sessionID] = leased
            activeContext?.adapter = lease.adapter
            activeContext?.wasWarmAtStart = lease.wasWarm
            activeContext?.adapterReady = true

            if case .recording(let recID, let lang, _) = phase, recID == sessionID {
                transition(to: .recording(sessionID, lang, isModelWarming: false))
            }

            // Flush all buffered chunks captured while model was loading in strict FIFO order.
            await flushPendingChunksToAdapter(sessionID: sessionID)
            guard isSessionActive(sessionID) else { return }

            // If user stopped while model was loading, finalize now using the ORIGINAL stop timestamp!
            if activeContext?.earlyStopRequested == true {
                let originalStopMs = activeContext?.earlyStopEventMs ?? clock.nowMilliseconds()
                await executeFinalization(sessionID: sessionID, stopEventMs: originalStopMs)
            }
        } catch {
            guard isSessionActive(sessionID) else { return }
            await audioCapture.cancelCapture(sessionID: sessionID)
            await cleanupAndReset(sessionID: sessionID)
            emit(.errorOccurred("Failed to load speech model: \(error.localizedDescription)"))
        }
    }

    /// Stop recording, close audio input IMMEDIATELY (even if model is still loading!), drain remaining samples,
    /// consume every accepted chunk in order, finish decoding, and deliver once (§7.4, §15.1).
    public func stopDictation(expectedSessionID: SessionID? = nil) async {
        let stopEventMs = clock.nowMilliseconds()
        guard let ctx = activeContext else { return }
        if let expected = expectedSessionID, expected != ctx.id { return }

        switch phase {
        case .starting(let id, let lang) where id == ctx.id:
            if !ctx.targetLookupCompleted {
                // Stop / KeyUp arrived before target lookup finished and before microphone opened:
                // abort cleanly right now so the microphone is NEVER opened!
                activeContext?.earlyStopRequested = true
                activeContext?.earlyStopEventMs = stopEventMs
                await cleanupAndReset(sessionID: id)
                return
            }
            if !ctx.captureStarted {
                // Stop arrived while `audioCapture.startCapture` is opening — record original timestamp and let startDictation close immediately.
                activeContext?.earlyStopRequested = true
                activeContext?.earlyStopEventMs = stopEventMs
                transition(to: .finalizing(id, lang))
                return
            }
            if !ctx.adapterReady {
                // Model is still loading: CLOSE INPUT IMMEDIATELY so zero post-stop speech is captured,
                // keep original stopEventMs, and let startDictation finish once the model is ready!
                activeContext?.earlyStopRequested = true
                activeContext?.earlyStopEventMs = stopEventMs
                transition(to: .finalizing(id, lang))
                await stopAndDrainInputIfNeeded(sessionID: id, stopEventMs: stopEventMs)
                return
            }
            await executeFinalization(sessionID: id, stopEventMs: stopEventMs)

        case .recording(let id, let lang, _) where id == ctx.id:
            if !ctx.adapterReady {
                // Model is still loading while mic was already streaming: CLOSE INPUT IMMEDIATELY!
                activeContext?.earlyStopRequested = true
                activeContext?.earlyStopEventMs = stopEventMs
                transition(to: .finalizing(id, lang))
                await stopAndDrainInputIfNeeded(sessionID: id, stopEventMs: stopEventMs)
                return
            }
            await executeFinalization(sessionID: id, stopEventMs: stopEventMs)

        default:
            return
        }
    }

    /// Immediate cancellation via Esc or Screen Lock (§15.1, B05, B07). Zero paste, zero clipboard touch, wipes RAM buffers.
    public func cancelDictation(clearSavedRecovery: Bool = false) async {
        activeRetryToken = nil
        await recoveryStore.clearTransientAudio()
        if clearSavedRecovery {
            await recoveryStore.clearAndInvalidateAll()
        }
        guard let ctx = activeContext else {
            transition(to: .idle)
            return
        }
        let cancelledID = ctx.id
        // Revoke session ownership & transition to idle synchronously BEFORE awaiting cleanup!
        activeSessionID = nil
        activeContext = nil
        ctx.chunkContinuation?.finish()
        for waiter in ctx.drainWaiters { waiter.resume() }
        transition(to: .idle)

        // Immediately notify delivery service FIRST so any in-flight deliver() aborts before AX write or Cmd+V!
        await deliveryService.clearTarget(sessionID: cancelledID)
        await recoveryStore.invalidateSession(cancelledID)
        await audioCapture.cancelCapture(sessionID: cancelledID)
        if let adapter = ctx.adapter {
            await adapter.cancel(sessionID: cancelledID)
            await releaseDictationLease(cancelledID)
        }
    }

    /// Screen lock / sleep handler (B07): cancels any active session AND wipes ephemeral recovery store if configured.
    public func handleScreenLocked() async {
        let clearOnLock = settingsStore.settings.clearRecoveryOnLock
        await cancelDictation(clearSavedRecovery: clearOnLock)
    }

    public func isCurrentSessionMuted() -> Bool {
        activeContext?.isTemporarilyMuted ?? false
    }

    /// Toggles temporary mid-dictation mute (§14.2 #7, F02).
    /// - Closes current speech boundary with clean zero-padding so partial words never glue across the mute interval.
    /// - Drops 100% of microphone samples while muted (zero leakage into drafts, overlap buffers, or final output).
    public func toggleTemporaryMute() async {
        guard var ctx = activeContext,
              ctx.frozenSettings.temporaryMuteEnabled,
              case .recording(let recID, _, _) = phase,
              recID == ctx.id,
              !ctx.captureStoppedAndDrained else {
            return
        }

        let newMuted = !ctx.isTemporarilyMuted
        ctx.isTemporarilyMuted = newMuted

        if newMuted {
            // Append 360ms (5,760 samples @ 16kHz) of clean silence to seal the pre-mute word/clause boundary (§14.2 #7)
            let barrierSamples = [Float](repeating: 0, count: 5760)
            let barrierChunk = AudioChunk(
                sessionID: ctx.id,
                sequenceNumber: ctx.acceptedSequenceNumber,
                startSample: ctx.acceptedSamplesCount,
                samples: barrierSamples,
                rmsEnergy: 0,
                isSpeechFrame: false
            )
            ctx.acceptedSequenceNumber += 1
            ctx.acceptedSamplesCount += Int64(barrierSamples.count)
            if ctx.frozenSettings.keepTransientAudioForRetry || ctx.keepsRecording {
                ctx.acceptedRetryAudioSamples.append(contentsOf: barrierSamples)
            }
            ctx.pendingChunksForAdapter.append(barrierChunk)
            activeContext = ctx
            emit(.temporaryMuteChanged(ctx.id, true))
            emit(.audioLevelUpdated(ctx.id, 0))

            if ctx.adapterReady {
                await flushPendingChunksToAdapter(sessionID: ctx.id)
            }
        } else {
            activeContext = ctx
            emit(.temporaryMuteChanged(ctx.id, false))
        }
    }

    // MARK: - Ordered Audio Ingestion & Serial Adapter Consumption

    private func ingestChunkSequentially(_ chunk: AudioChunk) async {
        // Reject any chunk arriving after capture drain was already finalized.
        guard isSessionActive(chunk.sessionID), activeContext?.captureStoppedAndDrained == false else { return }

        // Digital silence is a microphone that is still waking up, like Bluetooth headphones, and does not hear yet.
        // A muted one never gives a sound, so the wait ends after two seconds.
        if activeContext?.firstSampleMs == nil, chunk.rmsEnergy > 1e-6 || chunk.endSample > 32_000 {
            activeContext?.firstSampleMs = clock.nowMilliseconds()
            if case .starting(let id, _) = phase, let ctx = activeContext, id == ctx.id {
                transition(to: .recording(ctx.id, ctx.language, isModelWarming: !ctx.adapterReady))
            }
        }
        appendAccepted(chunk)
        emit(.audioLevelUpdated(chunk.sessionID, activeContext?.isTemporarilyMuted == true ? 0 : chunk.rmsEnergy))

        if activeContext?.isTemporarilyMuted == false, activeContext?.adapterReady == true {
            await flushPendingChunksToAdapter(sessionID: chunk.sessionID)
        }
    }

    /// Moves the context out of the actor and back. A second copy of it would make every append
    /// copy the whole recording that is kept for a retry. Nothing here may suspend or return in between.
    private func appendAccepted(_ chunk: AudioChunk) {
        guard var ctx = activeContext else { return }
        activeContext = nil
        defer { activeContext = ctx }

        ctx.totalSamplesReceived = max(ctx.totalSamplesReceived, chunk.endSample)

        // F02: While temporarily muted, completely discard incoming audio samples before any buffer or ASR adapter!
        if ctx.isTemporarilyMuted { return }

        if chunk.rmsEnergy > 1e-6 {
            ctx.hadNonZeroAcceptedSample = true
        }
        if chunk.isSpeechFrame {
            ctx.hadAnySpeechFrame = true
        }

        // Remap chunk onto contiguous accepted sample timeline so muted gaps leave zero timestamp discontinuities.
        let contiguousChunk = AudioChunk(
            sessionID: chunk.sessionID,
            sequenceNumber: ctx.acceptedSequenceNumber,
            startSample: ctx.acceptedSamplesCount,
            samples: chunk.samples,
            rmsEnergy: chunk.rmsEnergy,
            isSpeechFrame: chunk.isSpeechFrame
        )
        ctx.acceptedSequenceNumber += 1
        ctx.acceptedSamplesCount = contiguousChunk.endSample
        if ctx.frozenSettings.keepTransientAudioForRetry || ctx.keepsRecording {
            ctx.acceptedRetryAudioSamples.append(contentsOf: chunk.samples)
        }

        // Enqueue into the single serial adapter feed queue — works cleanly during .starting, .recording, AND .finalizing drain!
        ctx.pendingChunksForAdapter.append(contiguousChunk)
    }

    /// Drains `pendingChunksForAdapter` serially so every accepted chunk is consumed EXACTLY ONCE in original sequence order.
    private func flushPendingChunksToAdapter(sessionID: SessionID) async {
        guard isSessionActive(sessionID), let ctx = activeContext else { return }
        guard ctx.adapterReady, ctx.adapter != nil else { return }
        if ctx.isFlushingToAdapter {
            // Another flush loop is already draining the queue and will pick up newly appended items.
            return
        }

        activeContext?.isFlushingToAdapter = true
        defer {
            if isSessionActive(sessionID) {
                activeContext?.isFlushingToAdapter = false
            }
        }

        while isSessionActive(sessionID),
              var current = activeContext,
              let adapter = current.adapter,
              !current.pendingChunksForAdapter.isEmpty {
            // Stop feeding further chunks if a previous consume already failed.
            if current.consumeError != nil {
                current.pendingChunksForAdapter.removeAll()
                activeContext = current
                break
            }

            let nextChunk = current.pendingChunksForAdapter.removeFirst()
            // Strict monotonicity guard: never double-consume a sequence number.
            if nextChunk.sequenceNumber <= current.lastConsumedSequence {
                activeContext = current
                continue
            }
            activeContext = current

            do {
                let partial = try await adapter.consume(nextChunk, session: sessionID)
                guard isSessionActive(sessionID) else { return }
                activeContext?.lastConsumedSequence = nextChunk.sequenceNumber
                activeContext?.consumedSamplesCount += Int64(nextChunk.samples.count)
                if let partial {
                    emit(.partialDraftUpdated(partial))
                }
            } catch {
                guard isSessionActive(sessionID) else { return }
                activeContext?.consumeError = error
                activeContext?.hadCaptureGap = true
                break
            }
        }
    }

    /// Stops hardware capture once, finishes the chunk stream so every drained tail chunk is ingested in FIFO order,
    /// and awaits `chunkPumpTask` completion. Safe to call from both early stop and normal finalization.
    private func stopAndDrainInputIfNeeded(sessionID: SessionID, stopEventMs: Double) async {
        guard isSessionActive(sessionID), let ctx = activeContext else { return }
        if ctx.captureStoppedAndDrained {
            return
        }
        if ctx.isDrainingCapture {
            await withCheckedContinuation { cont in
                activeContext?.drainWaiters.append(cont)
            }
            return
        }

        activeContext?.isDrainingCapture = true

        // 1. Stop capture and drain converter/RNNoise tail buffers synchronously into chunkContinuation.
        let drainInfo = await audioCapture.stopAndDrain(sessionID: sessionID)
        let stopDrainMs = max(0, clock.nowMilliseconds() - stopEventMs)

        // 2. Seal the FIFO stream AFTER stopAndDrain returned (so every chunk yielded during drain is inside the stream!)
        //    and await `chunkPumpTask` so every single tail chunk is ingested before we proceed.
        if let continuation = activeContext?.chunkContinuation, isSessionActive(sessionID) {
            continuation.finish()
            activeContext?.chunkContinuation = nil
        }
        if let pump = activeContext?.chunkPumpTask, isSessionActive(sessionID) {
            await pump.value
            activeContext?.chunkPumpTask = nil
        }

        if isSessionActive(sessionID) {
            activeContext?.captureStoppedAndDrained = true
            activeContext?.isDrainingCapture = false
            activeContext?.drainedSummary = DrainedStopSummary(
                endSample: drainInfo.endSample,
                hadGap: drainInfo.hadGap,
                hadNonZeroSignal: drainInfo.hadNonZeroSignal,
                stopDrainMs: stopDrainMs
            )
            let waiters = activeContext?.drainWaiters ?? []
            activeContext?.drainWaiters.removeAll()
            for w in waiters { w.resume() }
        }
    }

    private func handleHardwareAnomaly(sessionID: SessionID, reason: String) async {
        guard isSessionActive(sessionID), var ctx = activeContext else { return }
        ctx.hadCaptureGap = true
        activeContext = ctx
        // A stalled device may never transition from starting to recording.
        // Preserve the partial-recovery path for failures after audio has arrived.
        switch phase {
        case .starting(let id, _) where id == sessionID && ctx.captureStarted,
             .recording(let id, _, _) where id == sessionID:
            await stopDictation(expectedSessionID: sessionID)
        default: break
        }
    }

    private func executeFinalization(sessionID: SessionID, stopEventMs: Double) async {
        guard isSessionActive(sessionID), let ctxAtStart = activeContext, let adapter = ctxAtStart.adapter else {
            return
        }

        transition(to: .finalizing(sessionID, ctxAtStart.language))

        // 1. Stop capture and drain converter buffers + await ordered chunk pump completion (no-op if already drained by early stop).
        await stopAndDrainInputIfNeeded(sessionID: sessionID, stopEventMs: stopEventMs)

        guard isSessionActive(sessionID) else {
            await adapter.cancel(sessionID: sessionID)
            await releaseDictationLease(sessionID)
            return
        }

        // 2. Ensure ALL ingested chunks (including drained tail!) are consumed by the adapter BEFORE calling `finish`!
        await flushPendingChunksToAdapter(sessionID: sessionID)
        // If another flush was concurrently in flight when we called flushPendingChunksToAdapter, yield until it completes.
        while isSessionActive(sessionID), activeContext?.isFlushingToAdapter == true {
            await Task.yield()
        }
        // One final pass in case any item remained.
        await flushPendingChunksToAdapter(sessionID: sessionID)

        guard isSessionActive(sessionID), let latestCtx = activeContext else {
            await adapter.cancel(sessionID: sessionID)
            await releaseDictationLease(sessionID)
            return
        }

        let drainSummary = latestCtx.drainedSummary ?? DrainedStopSummary(endSample: latestCtx.acceptedSamplesCount, hadGap: false, hadNonZeroSignal: latestCtx.hadNonZeroAcceptedSample, stopDrainMs: 0)
        let effectiveEndSample = latestCtx.acceptedSamplesCount
        let consumedSamples = latestCtx.consumedSamplesCount
        var hadGap = latestCtx.hadCaptureGap || drainSummary.hadGap
        let consumeFailure = latestCtx.consumeError

        // B03: Microphone blocked / streaming pure digital zeros (or 100% muted with zero unmuted audio).
        if effectiveEndSample == 0 || (!drainSummary.hadNonZeroSignal && !latestCtx.hadNonZeroAcceptedSample) {
            await adapter.cancel(sessionID: sessionID)
            await releaseDictationLease(sessionID)
            await cleanupAndReset(sessionID: sessionID)
            emit(.errorOccurred("No audio detected from microphone. Check that the right mic is selected and unmuted."))
            return
        }

        // If consume failed before any samples were consumed, surface the error cleanly without calling finish on empty state.
        if let consumeFailure, consumedSamples == 0 {
            await adapter.cancel(sessionID: sessionID)
            await releaseDictationLease(sessionID)
            await cleanupAndReset(sessionID: sessionID)
            emit(.errorOccurred("Speech transcription error: \(consumeFailure.localizedDescription)"))
            return
        }

        // If some audio was accepted but not consumed by the engine (e.g. mid-stream consume error), mark gap for manual partial recovery.
        if consumedSamples < effectiveEndSample {
            hadGap = true
        }

        // 3. Final ASR decode up to consumedSamples (never asking finish for samples the engine didn't consume).
        let finishTargetSample = consumedSamples
        let asrResult: ASRResult
        do {
            asrResult = try await adapter.finish(sessionID, endSample: finishTargetSample)
        } catch {
            guard isSessionActive(sessionID) else {
                await releaseDictationLease(sessionID)
                return
            }
            await releaseDictationLease(sessionID)
            await cleanupAndReset(sessionID: sessionID)
            emit(.errorOccurred("Speech transcription error: \(error.localizedDescription)"))
            return
        }

        // Release model lease as soon as ASR finishes (§7.4).
        await releaseDictationLease(sessionID)

        // Re-verify session was not cancelled with Esc or locked while decoding (B05, B07!).
        guard isSessionActive(sessionID) else { return }

        // Check actual engine coverage vs accepted audio: if engine left unprocessed tail (> 1 frame = 320 samples), treat as partial gap!
        if asrResult.coveredEndSample > 0 && (asrResult.coveredEndSample + 320) < effectiveEndSample {
            hadGap = true
        }

        // B10: Silence / fan noise with zero speech -> zero paste and zero hallucination!
        if !asrResult.hadSpeechActivity && !latestCtx.hadAnySpeechFrame {
            await cleanupAndReset(sessionID: sessionID)
            if case .idle = phase { emit(.errorOccurred("No speech detected. Check your microphone and try again.")) }
            return
        }

        // 4. Apply local snippets, dictionary & natural punctuation (§8 & §14.2 #3, #6).
        let tProcessStart = clock.nowMilliseconds()
        var (processedText, rules) = textProcessor.process(
            rawText: asrResult.rawText,
            language: latestCtx.language,
            dictionary: latestCtx.frozenSettings.dictionary,
            naturalPunctuation: latestCtx.resolvedProfile.naturalPunctuationEnabled,
            forceTrailingPeriod: latestCtx.resolvedProfile.forceTrailingPeriod,
            stripTrailingPeriodOnShortMessage: latestCtx.resolvedProfile.stripTrailingPeriodOnShortMessage,
            snippetsEnabled: latestCtx.frozenSettings.snippetsEnabled,
            snippets: latestCtx.frozenSettings.snippets,
            vocabulary: latestCtx.frozenSettings.vocabulary
        )
        // Spoken "new line" and list commands that the recogniser confirmed. A whole-phrase snippet wins.
        let config = latestCtx.frozenSettings
        if let marked = asrResult.markedText, !rules.contains("snippet:expanded"),
           let formatted = VoiceCommands.format(marked,
               protected: config.dictionary.filter(\.isEnabled).flatMap(\.spokenForms), clean: { text, isLast in
                   textProcessor.process(rawText: text, language: latestCtx.language, dictionary: config.dictionary,
                       naturalPunctuation: latestCtx.resolvedProfile.naturalPunctuationEnabled,
                       forceTrailingPeriod: isLast && latestCtx.resolvedProfile.forceTrailingPeriod,
                       stripTrailingPeriodOnShortMessage: false, snippetsEnabled: false, snippets: [],
                       vocabulary: config.vocabulary).processed
               }) {
            processedText = formatted
            rules.append("voice:format")
        }
        let textProcessMs = max(0, clock.nowMilliseconds() - tProcessStart)

        let hasExcludedScript = DictationOutput.containsArabic(asrResult.rawText) || DictationOutput.containsArabic(processedText)
        let candidate = processedText.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmed = hasExcludedScript ? (DictationOutput.reviewableRemainder(candidate) ?? "") : candidate
        if trimmed.isEmpty && hasExcludedScript {
            await cleanupAndReset(sessionID: sessionID)
            if case .idle = phase {
                emit(.errorOccurred("Unsupported language. Choose HE, RU, EN or Mix and try again."))
            }
            return
        }
        if trimmed.isEmpty {
            await cleanupAndReset(sessionID: sessionID)
            if case .idle = phase { emit(.errorOccurred("No text to paste. Check the dictation language and try again.")) }
            return
        }

        // Re-check cancellation right before claiming delivery or writing recovery (B05, B07!).
        guard isSessionActive(sessionID) else { return }

        // B02 / B14 / Partial consume gap: do NOT auto-paste partial text — save privately for manual review/copy!
        let cutRepeat = DictationOutput.hasTruncatedRepeat(asrResult.rawText)
        let unresolvedLoop = cutRepeat || (latestCtx.language == .mixed && DictationOutput.hasRecognitionLoop(asrResult.rawText))
        if hadGap || hasExcludedScript || unresolvedLoop {
            let reasonMsg = hasExcludedScript
                ? "Unsupported script omitted. Check the remaining text before copying."
                : cutRepeat && !hadGap
                ? "A sentence appears twice and the second copy is cut short. Review before copying."
                : unresolvedLoop && !hadGap
                ? "Repeated words detected in Mix. Review before copying or try pausing between languages."
                : (consumeFailure != nil)
                ? "Part of the audio could not be processed — partial transcript saved for manual copy."
                : "Microphone changed or audio gap occurred — partial text saved for manual copy."
            await recoveryStore.store(
                sessionID: sessionID,
                rawText: hasExcludedScript ? trimmed : asrResult.rawText,
                processedText: trimmed,
                languageUsed: latestCtx.language,
                deliveryStatus: .blocked,
                blockReason: unresolvedLoop ? .recognitionLoop : .focusChangedDuringDictation,
                ttlSeconds: latestCtx.frozenSettings.recoveryTTLSeconds,
                strictZeroRetention: false,
                expectedLockGeneration: latestCtx.lockGenerationAtStart
            )
            guard isSessionActive(sessionID) else { return }
            saveToHistory(trimmed, status: .blocked, reason: nil, context: latestCtx)
            saveRecording(asrResult.rawText, written: trimmed, status: .blocked, reason: nil, ms: clock.nowMilliseconds() - stopEventMs, context: latestCtx)
            if let item = await recoveryStore.current(), item.sessionID == sessionID {
                emit(.needsManualRecovery(item, reasonHebrew: reasonMsg))
            }
            await cleanupAndReset(sessionID: sessionID)
            return
        }

        // 5. Transition to delivering and perform single delivery attempt (§15.1, §15.2, B08).
        transition(to: .delivering(sessionID, latestCtx.language))
        let stopToRequestMs = max(0, clock.nowMilliseconds() - stopEventMs)

        let outcome = await deliveryService.deliver(
            text: trimmed,
            sessionID: sessionID,
            allowClipboardFallback: latestCtx.frozenSettings.allowClipboardFallback,
            smartSpacingEnabled: latestCtx.frozenSettings.smartSpacingEnabled
        )

        // CRITICAL B05/B07 GUARD: Re-verify session is STILL active after async delivery!
        // If screen locked, sleep triggered, Esc cancelled, or a new session started during deliver(),
        // NEVER repopulate RecoveryStore, NEVER emit stale UI, and NEVER reset the newer session!
        guard isSessionActive(sessionID) else {
            return
        }

        let stopToDoneMs = max(0, clock.nowMilliseconds() - stopEventMs)

        // Store in ephemeral RAM recovery store per user retention policy (§15.3).
        let retryAudioToKeep = latestCtx.frozenSettings.keepTransientAudioForRetry ? latestCtx.acceptedRetryAudioSamples : nil
        let retryTTL = latestCtx.frozenSettings.keepTransientAudioForRetry ? 30 : 0

        await recoveryStore.store(
            sessionID: sessionID,
            rawText: asrResult.rawText,
            processedText: trimmed,
            languageUsed: latestCtx.language,
            deliveryStatus: outcome.status,
            blockReason: outcome.blockReason,
            ttlSeconds: latestCtx.frozenSettings.recoveryTTLSeconds,
            strictZeroRetention: latestCtx.frozenSettings.strictZeroRetentionAfterDelivery,
            retryAudioSamples: retryAudioToKeep,
            audioTTLSeconds: retryTTL,
            expectedLockGeneration: latestCtx.lockGenerationAtStart
        )

        guard isSessionActive(sessionID) else { return }

        // Record strictly non-personal timing telemetry (§11.1, B16).
        let audioMs = Double(effectiveEndSample) * 1000.0 / 16000.0
        let startToFirstMs = latestCtx.firstSampleMs.map { max(0, $0 - latestCtx.startEventMs) } ?? 0
        await metricsStore.record(
            SessionMetricRecord(
                sessionID: sessionID,
                languageMode: latestCtx.language.rawValue,
                modelID: latestCtx.modelID,
                isWarm: latestCtx.wasWarmAtStart,
                audioDurationMs: audioMs,
                startToFirstSampleMs: startToFirstMs,
                stopDrainMs: drainSummary.stopDrainMs,
                finalDecodeMs: asrResult.decodeDurationMs,
                textProcessMs: textProcessMs,
                deliveryMs: outcome.deliveryDurationMs,
                stopToRequestMs: stopToRequestMs,
                stopToDoneMs: stopToDoneMs,
                draftLagAtStopMs: asrResult.draftLagAtStopMs,
                deliveryStatus: outcome.status.rawValue,
                hadCaptureGap: hadGap
            )
        )

        guard isSessionActive(sessionID) else { return }

        saveToHistory(trimmed, status: outcome.status, reason: outcome.blockReason, context: latestCtx)
        saveRecording(asrResult.rawText, written: trimmed, status: outcome.status, reason: outcome.blockReason, ms: stopToDoneMs, context: latestCtx)

        switch outcome.status {
        case .verified:
            emit(.completed(sessionID, text: trimmed, outcome: outcome, totalStopToDoneMs: stopToDoneMs))
        case .unverified, .blocked, .failed, .notAttempted:
            // A write may already have landed. Offer manual recovery, never a second automatic write.
            let recovered = await recoveryStore.current()
            guard isSessionActive(sessionID) else { return }
            if let recovered, recovered.sessionID == sessionID {
                let reason: String
                if outcome.status == .unverified {
                    reason = "Paste unconfirmed. Check the field before copying."
                } else {
                    let fallback: DeliveryBlockReason? = outcome.status == .failed ? .pasteEventFailed : nil
                    reason = Self.hebrewReason(for: outcome.blockReason ?? fallback)
                }
                emit(.needsManualRecovery(recovered, reasonHebrew: reason))
            } else {
                emit(.errorOccurred("Paste not confirmed. Check the destination field."))
            }
        }

        await cleanupAndReset(sessionID: sessionID)
    }

    private func saveToHistory(_ text: String, status: DeliveryStatus, reason: DeliveryBlockReason?, context: ActiveSessionContext) {
        let now = settingsStore.settings, atStart = context.frozenSettings
        guard let history, TranscriptHistory.maySave(
            enabled: atStart.saveTranscriptHistory && now.saveTranscriptHistory,
            strict: atStart.strictZeroRetentionAfterDelivery || now.strictZeroRetentionAfterDelivery,
            reason: reason) else { return }
        history.append(HistoryEntry(id: context.id, text: text, status: status)) { [weak self] in
            Task { await self?.reportHistoryError() }
        }
    }

    /// The same limits as the history: nothing from a password field, a cancelled dictation or a locked screen.
    private func saveRecording(_ heard: String, written: String, status: DeliveryStatus, reason: DeliveryBlockReason?, ms: Double, context: ActiveSessionContext) {
        var context = context
        let now = settingsStore.settings
        guard let recordings else { return }
        guard TranscriptHistory.maySave(enabled: context.keepsRecording && now.recordingsUntil != nil,
                                        strict: now.strictZeroRetentionAfterDelivery, reason: reason) else { return recordings.purge() }
        recordings.save(context.acceptedRetryAudioSamples, info: RecordingInfo(id: context.id, date: Date(), language: context.language.rawValue,
            model: context.modelID, version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
            status: status.rawValue, heard: heard, written: written, stopToDoneMs: ms))
    }

    private static func hebrewReason(for blockReason: DeliveryBlockReason?) -> String {
        switch blockReason {
        case .accessibilityPermissionMissing:
            return "Accessibility permission is off, so auto-paste is blocked. Copy the text below or allow access."
        case .postEventPermissionMissing:
            return "macOS is blocking auto-paste. Copy the text below, or turn JustDaber off and on again under Accessibility."
        case .securePasswordField:
            return "Protected password field — auto-paste blocked for your safety."
        case .focusChangedDuringDictation:
            return "Target window or field changed while speaking — text saved to copy."
        case .noActiveTargetApp:
            return "No active text field found — text ready to copy."
        case .pasteEventFailed:
            return "Auto-paste event failed — text saved for manual copy."
        case .pasteVerificationFailed:
            return "Could not confirm paste landed — text saved for manual copy."
        default:
            return "Text ready to copy."
        }
    }

    private func isSessionActive(_ id: SessionID) -> Bool {
        activeSessionID == id && activeContext?.id == id
    }

    /// Re-decodes the ephemeral 30-second RAM audio in an alternative language for side-by-side preview (§14.2 #8, F04).
    /// Never auto-pastes into external fields and aborts cleanly if a new live dictation starts while running.
    public func retryLastAudio(in targetLanguage: DictationLanguageMode) async throws -> String? {
        guard case .idle = phase else { return nil }
        guard let samples = await recoveryStore.currentRetryAudioSamples(), !samples.isEmpty else {
            return nil
        }

        let retryToken = UUID()
        activeRetryToken = retryToken
        let frozen = settingsStore.settings
        let modelID = frozen.modelID(for: targetLanguage)
        let retrySessionID = UUID()

        let lease = try await modelPool.acquireAdapter(modelID: modelID)
        defer { Task { await self.modelPool.releaseLease(modelID: modelID) } }

        guard activeRetryToken == retryToken, case .idle = phase else {
            return nil
        }

        let hints = frozen.recognitionHints(for: targetLanguage)
        var opts = DecodeOptions(
            language: targetLanguage,
            translate: false,
            useBeamSearch: false,
            promptHints: hints,
            rollingConfig: frozen.whisperRolling,
            enableBackgroundRolling: false
        )

        opts.checkTerms(frozen)
        try await lease.adapter.begin(retrySessionID, options: opts)

        let frameSize = 320
        var offset = 0
        var seq: Int64 = 0
        while offset < samples.count {
            guard activeRetryToken == retryToken, case .idle = phase else {
                await lease.adapter.cancel(sessionID: retrySessionID)
                return nil
            }
            let end = min(offset + frameSize, samples.count)
            let slice = Array(samples[offset..<end])
            let chunk = AudioChunk(
                sessionID: retrySessionID,
                sequenceNumber: seq,
                startSample: Int64(offset),
                samples: slice,
                rmsEnergy: 0.08,
                isSpeechFrame: true
            )
            _ = try await lease.adapter.consume(chunk, session: retrySessionID)
            offset = end
            seq += 1
        }

        let asr = try await lease.adapter.finish(retrySessionID, endSample: Int64(samples.count))
        guard activeRetryToken == retryToken, case .idle = phase else {
            return nil
        }

        let (processed, _) = textProcessor.process(
            rawText: asr.rawText,
            language: targetLanguage,
            dictionary: frozen.dictionary,
            naturalPunctuation: frozen.naturalPunctuationEnabled,
            forceTrailingPeriod: frozen.forceTrailingPeriod,
            stripTrailingPeriodOnShortMessage: false,
            snippetsEnabled: false,
            snippets: [],
            vocabulary: frozen.vocabulary
        )
        guard !DictationOutput.containsArabic(asr.rawText), !DictationOutput.containsArabic(processed) else {
            throw UnsupportedTranscriptionScript()
        }
        return processed.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Runs offline transcription of 16 kHz PCM samples solely for the 20-second Microphone Check comparison (§17.4).
    /// Strictly blocked while live dictation is active and never touches delivery or recovery stores.
    public func transcribeOfflineSamplesForMicCheck(samples16k: [Float]) async throws -> String {
        guard case .idle = phase else { return "" }
        guard !samples16k.isEmpty else { return "" }

        let frozen = settingsStore.settings
        let lang = frozen.defaultLanguage
        let modelID = frozen.modelID(for: lang)
        let checkSessionID = UUID()

        let lease = try await modelPool.acquireAdapter(modelID: modelID)
        defer { Task { await self.modelPool.releaseLease(modelID: modelID) } }

        let hints = frozen.recognitionHints(for: lang)
        var opts = DecodeOptions(
            language: lang,
            translate: false,
            useBeamSearch: false,
            promptHints: hints,
            rollingConfig: frozen.whisperRolling,
            enableBackgroundRolling: false
        )
        opts.checkTerms(frozen)
        try await lease.adapter.begin(checkSessionID, options: opts)

        let frameSize = 320
        var offset = 0
        var seq: Int64 = 0
        while offset < samples16k.count {
            let end = min(offset + frameSize, samples16k.count)
            let slice = Array(samples16k[offset..<end])
            let chunk = AudioChunk(
                sessionID: checkSessionID,
                sequenceNumber: seq,
                startSample: Int64(offset),
                samples: slice,
                rmsEnergy: 0.08,
                isSpeechFrame: true
            )
            _ = try await lease.adapter.consume(chunk, session: checkSessionID)
            offset = end
            seq += 1
        }

        let asr = try await lease.adapter.finish(checkSessionID, endSample: Int64(samples16k.count))
        let (processed, _) = textProcessor.process(
            rawText: asr.rawText,
            language: lang,
            dictionary: frozen.dictionary,
            naturalPunctuation: frozen.naturalPunctuationEnabled,
            forceTrailingPeriod: frozen.forceTrailingPeriod,
            stripTrailingPeriodOnShortMessage: false,
            snippetsEnabled: false,
            snippets: [],
            vocabulary: frozen.vocabulary
        )
        guard !DictationOutput.containsArabic(asr.rawText), !DictationOutput.containsArabic(processed) else {
            throw UnsupportedTranscriptionScript()
        }
        return processed.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func cleanupAndReset(sessionID: SessionID) async {
        guard activeSessionID == sessionID else { return }
        if let ctx = activeContext, ctx.id == sessionID {
            ctx.chunkContinuation?.finish()
            for waiter in ctx.drainWaiters { waiter.resume() }
        }
        activeSessionID = nil
        activeContext = nil
        await deliveryService.clearTarget(sessionID: sessionID)
        transition(to: .idle)
    }

    private func transition(to newPhase: SessionPhase) {
        phase = newPhase
        emit(.phaseChanged(newPhase))
    }

    private func reportHistoryError() {
        if case .idle = phase { emit(.errorOccurred("Could not save to History. The text is still under Last in the menu.")) }
    }

    private func emit(_ event: DictationUIEvent) {
        uiObserver?(event)
    }
}
