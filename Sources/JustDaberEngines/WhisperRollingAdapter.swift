import Foundation
import CWhisper
import JustDaberCore
import JustDaberAudio
import JustDaberProcessing

/// What the model may not write, worked out once when it loads.
/// `@unchecked` because the two flags are read and written on the queue of the model only.
private final class BlockedTokens: @unchecked Sendable {
    /// Rows of dots, and tokens that hold an endless letter by themselves.
    let always: [whisper_token]
    /// Tokens by the letter they begin with, to end a run of that letter.
    let byFirstLetter: [Character: [whisper_token]]
    /// Tokens that are nothing but one letter, with or without a space, to end "ЭЭЭ ЭЭЭ ЭЭЭ".
    let byOnlyLetter: [Character: [whisper_token]]

    /// Mix has its own way out of a loop, which has to see the whole of it.
    var stopsPhrases = false
    /// Set when a loop of words was stopped. Both are used on the queue of the model only.
    var stoppedPhrase = false

    init() { (always, byFirstLetter, byOnlyLetter) = ([], [:], [:]) }

    init(_ ctx: OpaquePointer) {
        var always = [whisper_token](), first = [Character: [whisper_token]](), only = [Character: [whisper_token]]()
        for id in 0..<whisper_token_eot(ctx) {
            guard let text = whisper_token_to_str(ctx, id).map({ String(cString: $0) }) else { continue }
            if PhraseSilence.isRowOfDots(text) || EndlessLetter.isLongRun(text) { always.append(id) }
            if let c = text.first, c.isLetter, let letter = EndlessLetter.key(c) { first[letter, default: []].append(id) }
            if let c = text.first(where: { $0 != " " }), c.isLetter, let letter = EndlessLetter.key(c), EndlessLetter.isOnly(letter, text) {
                only[letter, default: []].append(id)
            }
        }
        (self.always, byFirstLetter, byOnlyLetter) = (always, first, only)
    }

    func apply(to logits: UnsafeMutablePointer<Float>, after tokens: UnsafeBufferPointer<whisper_token_data>, ctx: OpaquePointer) {
        for id in always { logits[Int(id)] = -.infinity }
        let end = whisper_token_eot(ctx)
        // Enough for two drawn-out sounds of single letters with a comma between them.
        let tail = tokens.suffix(3 * EndlessLetter.most).map { $0.id < end ? whisper_token_to_str(ctx, $0.id).map { String(cString: $0) } ?? "" : " " }.joined()
        if let letter = EndlessLetter.stuck(in: tail) { for id in byFirstLetter[letter] ?? [] { logits[Int(id)] = -.infinity } }
        // Digits may repeat: 1000000 is a number.
        if stopsPhrases, let next = EndlessPhrase.next(after: tokens.suffix(EndlessPhrase.most * EndlessPhrase.longest).filter { $0.id < end }.map(\.id)),
           tail.contains(where: \.isLetter) {
            logits[Int(next)] = -.infinity
            stoppedPhrase = true
        }
        if let letter = EndlessLetter.repeated(in: tail) {
            for id in byOnlyLetter[letter] ?? [] { logits[Int(id)] = -.infinity }
            // Nor go on inside the same word with another letter: "ЭЭЭЕЭЭЭ".
            if tail.last?.isLetter == true { for ids in byFirstLetter.values { for id in ids { logits[Int(id)] = -.infinity } } }
        }
    }
}

private final class AtomicAbortBox: @unchecked Sendable {
    private let lock = NSLock()
    private var aborted: Bool = false

    func reset() {
        lock.lock()
        aborted = false
        lock.unlock()
    }

    func triggerAbort() {
        lock.lock()
        aborted = true
        lock.unlock()
    }

    func isAborted() -> Bool {
        lock.lock()
        let val = aborted
        lock.unlock()
        return val
    }
}

private let whisperSilentLogCallback: ggml_log_callback = { _, _, _ in
    // Intentionally silent: zero internal C/C++ logs or personal state written to stderr/system logs (B16).
}

private let whisperCooperativeAbortCallback: ggml_abort_callback = { userData in
    guard let userData else { return false }
    let box = Unmanaged<AtomicAbortBox>.fromOpaque(userData).takeUnretainedValue()
    return box.isAborted()
}

/// Native Apple Metal-accelerated `whisper.cpp` (`v1.9.6`) adapter implementing **Track A Rolling-Window Background Decoding** (§7.2).
/// - Serial dedicated execution queue per context (never invokes `whisper_full` concurrently).
/// - Cooperative `abort_callback` allows an in-flight background draft to abort in milliseconds when the user presses Stop or Esc.
/// - Commits audio on confirmed `>=300ms` VAD pause boundaries AND via LocalAgreement-2 on long non-stop speech, keeping tail latency `< 500ms` even on 60s monologues!
public actor WhisperRollingAdapter: ASRAdapter, MixAssistable {
    public nonisolated let capabilities = ASRCapabilities(
        engine: .whisperCpp,
        supportsStreaming: true,
        supportsAutoLanguage: true,
        supportsInitialPrompt: true,
        supportedLanguages: Set(DictationLanguageMode.allCases)
    )

    private static let installSilentLoggerOnce: Void = {
        whisper_log_set(whisperSilentLogCallback, nil)
    }()

    private let whisperQueue = DispatchQueue(label: "local.justdaber.JustDaber.whisperContextSerial", qos: .userInitiated)
    private let abortBox = AtomicAbortBox()
    private let clock: MonotonicClockProtocol

    private var ctxPointer: OpaquePointer?
    private var descriptor: ModelDescriptor?
    private var warm: Bool = false
    private var pieces: ModelPieces?
    private var blocked = BlockedTokens()
    /// Kept between dictations; rebuilt only when the word lists change.
    private var termCheck: (options: DecodeOptions, check: TermCheck)?

    // Per-session state
    private struct SessionState {
        let id: SessionID
        let options: DecodeOptions
        var allSamples: [Float] = []
        var speechFlagsPerChunk: [Bool] = []
        var hadAnySpeech: Bool = false

        /// Samples `[0 ..< committedSampleOffset]` are finalized in `committedText`.
        var committedSampleOffset: Int = 0
        var committedText: String = ""
        /// The last cut was made in silence, not between two words of running speech.
        var cutInPause = true
        var overlapSamples: Int {
            WhisperRollingAdapter.overlap(before: committedSampleOffset, inPause: cutInPause, language: options.language,
                                          milliseconds: options.rollingConfig.overlapMs)
        }
        /// Only words that were read twice can be there twice by mistake.
        var seamWords: Int { overlapSamples > 0 ? 6 : 0 }

        /// Rolling window tracking for `[committedSampleOffset ..< current]`
        var lastDraftHypothesis: String = ""
        var lastDraftEndSample: Int = 0
        var lastProcessedRealSample: Int = 0
        var lastDraftLaunchedAtSample: Int = 0

        /// Where the phrase that a running draft reads ends. The draft may still finish it after Stop.
        var draftCut: Int?
        /// Stop is waiting for that draft instead of reading the same phrase again.
        var isAwaitingDraft = false
        var isCancelled = false
        /// A phrase too short to commit, read during the pause after it. Used only if nothing else was said.
        var prepared: (from: Int, cut: Int, result: RawWhisperOutput)?
        /// Since the last commit. Bounds the readings that go to waste when the speaker goes on.
        var preparations = 0
        var phraseSpeechFrames = 0
        private var speechFrames = 0
        private var speechSum: Float = 0

        /// Ends the phrase in the pause at `cut`. The next one is read from there.
        mutating func commit(_ text: String, upTo cut: Int) {
            if !text.isEmpty {
                committedText = SegmentMerger.merge(committedPrefix: committedText, newSegment: text, maxOverlapWords: seamWords)
            }
            committedSampleOffset = cut
            cutInPause = true
            prepared = nil
            preparations = 0
            phraseSpeechFrames = 0
            candidatePauseSample = nil
            earlierPauseSample = nil
            lastDraftHypothesis = ""
            lastDraftEndSample = cut
            lastProcessedRealSample = cut
        }

        mutating func heardSpeech(_ level: Float) {
            hadAnySpeech = true
            phraseSpeechFrames += 1
            speechFrames += 1
            speechSum += level
        }

        /// Nothing was said from `sample` on, compared with how loudly this person speaks.
        func isOnlyQuiet(from sample: Int) -> Bool {
            WhisperRollingAdapter.isOnlyQuiet(allSamples[sample...], speech: speechFrames > 0 ? speechSum / Float(speechFrames) : 0)
        }

        /// Latest detected clean `>= pauseMs` silence boundary sample index after sufficient speech
        var trailingSilenceSamples: Int = 0
        var candidatePauseSample: Int?
        /// The last pause in a phrase that was still too short to cut. Used if the speech then runs on without another one.
        var earlierPauseSample: Int?
        var skipPauseUntilSpeech = false
        // Speculative only. Never commit a short pause or expose it as a draft.
        var quietFrames = 0
        var probeAfterSample: Int?
        var didProbe = false
        var mixedPrefix: (split: Int, result: RawWhisperOutput)?
        /// The Hebrew model, when it is in memory anyway.
        var hebrew: WhisperRollingAdapter?

        var isDraftRunning: Bool = false
        var isFinishingOrCancelled: Bool = false
    }

    private static let mixQuietRMS: Float = 0.007
    private static let mixPauseFrames = 13
    private static let mixRetryFrames = 6
    private static let mixRetryNoiseCeiling: Float = 0.018
    private static let maxPreparations = 3
    /// 5 s. A shorter phrase is often half a sentence, and the word after the pause is then read without its beginning.
    private static let minPhraseSamples = 16000 * 5
    private static let minEarlierPauseSamples = 16000 * 3
    /// 6.5 s without a cut. Then the phrase is read while it is still being said.
    private static let runningSpeechSamples = 16000 * 13 / 2
    /// 160 ms. A click or a cough is not worth a reading.
    private static let minPreparedSpeechFrames = 8
    private var sessionState: SessionState?
    private var activeDraftTask: Task<PartialResult?, Never>?

    public init(clock: MonotonicClockProtocol = SystemMonotonicClock()) {
        _ = Self.installSilentLoggerOnce
        self.clock = clock
    }

    deinit {
        if let ptr = ctxPointer {
            whisper_free(ptr)
        }
    }

    public var loadedModel: ModelDescriptor? {
        descriptor
    }

    public var isWarm: Bool {
        warm && ctxPointer != nil
    }

    public func validate(_ descriptor: ModelDescriptor) async throws -> ModelDescriptor {
        guard descriptor.engine == .whisperCpp,
              let firstFile = descriptor.files.first else {
            throw ModelRegistryError.unsupportedFormat("המודל אינו מיועד למנוע Whisper.")
        }
        let modelURL = URL(fileURLWithPath: descriptor.folderPath).appendingPathComponent(firstFile.relativePath)
        guard FileManager.default.fileExists(atPath: modelURL.path) else {
            throw ModelRegistryError.missingFiles([firstFile.relativePath])
        }
        guard ModelRegistry.hasValidGGMLMagic(url: modelURL) else {
            throw ModelRegistryError.corruptedFile("הקובץ \(firstFile.relativePath) אינו קובץ GGML תקין.")
        }
        return descriptor
    }

    public func load(_ model: ModelDescriptor) async throws {
        _ = try await validate(model)
        await unload()

        let fileURL = URL(fileURLWithPath: model.folderPath).appendingPathComponent(model.files[0].relativePath)
        let path = fileURL.path

        let loadedPtr: OpaquePointer? = await withCheckedContinuation { continuation in
            whisperQueue.async {
                var cparams = whisper_context_default_params()
                cparams.use_gpu = true
                cparams.flash_attn = true
                let ptr = path.withCString { cPath in
                    whisper_init_from_file_with_params(cPath, cparams)
                }
                continuation.resume(returning: ptr)
            }
        }

        guard let ptr = loadedPtr else {
            throw ModelRegistryError.loadValidationFailed("whisper_init_from_file_with_params החזיר NULL")
        }

        self.ctxPointer = ptr
        self.pieces = nil
        self.blocked = BlockedTokens(ptr)
        self.descriptor = model
        self.warm = false
    }

    /// Warms up Metal pipelines with a non-private 0.5s synthetic low-amplitude tone (§7.1).
    public func warmUp() async throws {
        guard let ptr = ctxPointer else {
            throw ModelRegistryError.loadValidationFailed("המודל טרם נטען")
        }
        if warm { return }

        var synthetic = [Float](repeating: 0, count: 8000) // 0.5s @ 16kHz
        for i in 0..<synthetic.count {
            synthetic[i] = 0.02 * sin(Float(i) * 2.0 * .pi * 220.0 / 16000.0)
        }

        abortBox.reset()
        _ = await runWhisperDecodeOnQueue(
            ctx: ptr,
            samples: synthetic,
            language: .hebrew,
            useBeamSearch: false,
            initialPrompt: nil,
            enableAbort: false
        )
        warm = true
    }

    public func begin(_ session: SessionID, options: DecodeOptions) async throws {
        guard ctxPointer != nil else {
            throw ModelRegistryError.loadValidationFailed("מודל Whisper אינו טעון בזיכרון")
        }
        // Cancel any stale session work first
        if let old = sessionState {
            await cancel(sessionID: old.id)
        }
        abortBox.reset()
        if options.checkedTerms.isEmpty {
            termCheck = nil
        } else if termCheck?.options.checkedTerms != options.checkedTerms || termCheck?.options.protectedWords != options.protectedWords {
            termCheck = (options, TermCheck(terms: options.checkedTerms, protected: options.protectedWords))
        }
        if termCheck != nil, pieces == nil, let ctxPointer { pieces = ModelPieces(ctxPointer) }
        var state = SessionState(id: session, options: options)
        state.allSamples.reserveCapacity(16000 * 65) // Pre-allocate ~65s (4.1 MB) per §7.1!
        sessionState = state
    }

    public func assistMix(with hebrew: ASRAdapter, session: SessionID) async {
        guard let other = hebrew as? WhisperRollingAdapter, other !== self, sessionState?.id == session else { return }
        sessionState?.hebrew = other
    }

    public func consume(_ chunk: AudioChunk, session: SessionID) async throws -> PartialResult? {
        guard var state = sessionState, state.id == session, !state.isFinishingOrCancelled else {
            return nil
        }

        // Move the value out of the actor before appending. No suspension until it is
        // stored back below. Otherwise Swift copies the growing PCM array every frame.
        sessionState = nil
        state.allSamples.append(contentsOf: chunk.samples)
        state.speechFlagsPerChunk.append(chunk.isSpeechFrame)
        if state.options.language == .mixed, state.options.enableBackgroundRolling,
           !state.didProbe, state.committedSampleOffset == 0, state.probeAfterSample == nil {
            if chunk.rmsEnergy < Self.mixRetryNoiseCeiling {
                state.quietFrames += 1
            } else {
                if (Self.mixRetryFrames..<Self.mixPauseFrames).contains(state.quietFrames),
                   state.allSamples.count - chunk.samples.count - state.quietFrames * 320 >= 12800 {
                    state.probeAfterSample = state.allSamples.count + 12800
                }
                state.quietFrames = 0
            }
        }
        if chunk.isSpeechFrame {
            state.heardSpeech(chunk.rmsEnergy)
        }
        var preparedCut: Int?
        // A dynamically raised VAD floor can turn a mid-clause breath into a cut.
        // Use the same quiet frames and duration as mixedRanges for live Mix too.
        let mixed = state.options.language == .mixed
        let quiet = mixed ? chunk.rmsEnergy < Self.mixQuietRMS : !chunk.isSpeechFrame
        if !quiet {
            state.skipPauseUntilSpeech = false
            state.trailingSilenceSamples = 0
        } else {
            state.trailingSilenceSamples += chunk.samples.count
            let effectivePauseMs = mixed ? Self.mixPauseFrames * 20 : state.options.rollingConfig.pauseMs
            let pauseSamplesNeeded = (effectivePauseMs * 16000) / 1000
            let minSpeechBeforeCommitSamples = (state.options.language == .mixed)
                ? (16000 * 10 / 10) // >=1.0s clause in mixed mode so each language clause commits cleanly (§4)
                : Self.minPhraseSamples
            let undecodedLen = state.allSamples.count - state.committedSampleOffset
            if !state.skipPauseUntilSpeech, state.trailingSilenceSamples >= pauseSamplesNeeded && undecodedLen >= minSpeechBeforeCommitSamples {
                // Place cut safely inside the quiet pause so neither preceding nor upcoming word is clipped!
                state.candidatePauseSample = state.allSamples.count - (state.trailingSilenceSamples / 2)
                state.earlierPauseSample = nil
            } else if !mixed, !state.options.useBeamSearch, state.candidatePauseSample == nil, state.preparations < Self.maxPreparations,
                      state.trailingSilenceSamples >= pauseSamplesNeeded, state.trailingSilenceSamples - chunk.samples.count < pauseSamplesNeeded,
                      state.phraseSpeechFrames >= Self.minPreparedSpeechFrames {
                preparedCut = state.allSamples.count - (state.trailingSilenceSamples / 2)
            }
            if !mixed, state.candidatePauseSample == nil, state.trailingSilenceSamples >= pauseSamplesNeeded, undecodedLen >= Self.minEarlierPauseSamples {
                state.earlierPauseSample = state.allSamples.count - (state.trailingSilenceSamples / 2)
            }
        }
        if state.candidatePauseSample == nil, let earlier = state.earlierPauseSample,
           state.allSamples.count - state.committedSampleOffset >= Self.runningSpeechSamples {
            state.candidatePauseSample = earlier
            state.earlierPauseSample = nil
        }

        sessionState = state

        // Check whether to schedule a background rolling draft (§7.2).
        // Schedule immediately when a clean VAD pause cut point is ready, OR when continuous unpaused speech exceeds 6.5s!
        guard state.options.enableBackgroundRolling,
              state.hadAnySpeech,
              !state.isDraftRunning else {
            return nil
        }

        if let preparedCut {
            state.isDraftRunning = true
            state.preparations += 1
            sessionState = state
            activeDraftTask = Task { [weak self] in
                await self?.preparePhrase(session: session, cut: preparedCut)
                return nil
            }
            return nil
        }

        let cfg = state.options.rollingConfig
        let intervalSamples = (cfg.intervalMs * 16000) / 1000
        let undecodedSamples = state.allSamples.count - state.committedSampleOffset
        let hasReadyPauseCut = (state.candidatePauseSample != nil)
        let exceedsContinuousThreshold = undecodedSamples >= Self.runningSpeechSamples

        // On live Mix, prepare the first side of at most one short pause during
        // speech. A normal decode ignores this entirely. A stop may abort it.
        if !hasReadyPauseCut, !exceedsContinuousThreshold, !state.didProbe,
           state.committedSampleOffset == 0, let after = state.probeAfterSample,
           state.allSamples.count >= after {
            state.didProbe = true
            sessionState = state
            if let cut = Self.retrySplit(in: state.allSamples) {
                state.isDraftRunning = true
                sessionState = state
                activeDraftTask = Task { [weak self] in
                    await self?.prepareMixedPrefix(session: session, split: cut)
                    return nil
                }
                return nil
            }
        }

        guard (hasReadyPauseCut || exceedsContinuousThreshold),
              (hasReadyPauseCut || (state.allSamples.count - state.lastDraftLaunchedAtSample) >= intervalSamples) else {
            return nil
        }

        state.isDraftRunning = true
        state.lastDraftLaunchedAtSample = state.allSamples.count
        sessionState = state

        let task = Task<PartialResult?, Never> { [weak self] in
            await self?.executeBackgroundDraft(sessionID: session)
        }
        activeDraftTask = task
        return nil
    }

    public func finish(_ session: SessionID, endSample: Int64) async throws -> ASRResult {
        guard var state = sessionState, state.id == session, let ptr = ctxPointer else {
            return ASRResult(sessionID: session, rawText: "", coveredEndSample: endSample, detectedLanguage: nil, hadSpeechActivity: false, decodeDurationMs: 0)
        }

        state.isFinishingOrCancelled = true
        let totalAvailableSamples = state.allSamples.count
        let draftLagSamples = max(0, totalAvailableSamples - state.lastProcessedRealSample)
        let draftLagMs = Double(draftLagSamples) * 1000.0 / 16000.0
        sessionState = state

        let tDecodeStart = clock.nowMilliseconds()

        // B10: If zero speech frames were detected across the entire session, return empty immediately without running Whisper (0 hallucinations!).
        if !state.hadAnySpeech || totalAvailableSamples < 640 {
            sessionState = nil
            return ASRResult(
                sessionID: session,
                rawText: "",
                coveredEndSample: Int64(totalAvailableSamples),
                detectedLanguage: nil,
                hadSpeechActivity: false,
                decodeDurationMs: 0,
                draftLagAtStopMs: draftLagMs
            )
        }

        // If a background draft is currently running:
        // - If it covers everything that was said, wait for it. Reading the same phrase again would take longer.
        //   Not in Mix: there the longer silence of a new reading keeps the final period.
        // - Otherwise trigger cooperative `abortBox` so it yields the serial queue in ~5-15ms (§7.4)!
        if let runningDraft = activeDraftTask {
            if let cut = state.draftCut, state.options.language != .mixed, !state.options.useBeamSearch, state.isOnlyQuiet(from: cut) {
                sessionState?.isAwaitingDraft = true
            } else if state.lastDraftLaunchedAtSample < totalAvailableSamples {
                abortBox.triggerAbort()
            }
            _ = await runningDraft.value
            activeDraftTask = nil
        }

        // Re-fetch updated state in case the completed draft committed a clean prefix!
        guard let finalState = sessionState, finalState.id == session else {
            return ASRResult(sessionID: session, rawText: "", coveredEndSample: endSample, detectedLanguage: nil, hadSpeechActivity: false, decodeDurationMs: 0)
        }
        // Esc while waiting. `abortBox.reset()` below would undo it.
        guard !finalState.isCancelled else { throw CancellationError() }

        // Check if draft already decoded the exact full buffer without being aborted!
        if finalState.lastDraftEndSample == totalAvailableSamples && !finalState.lastDraftHypothesis.isEmpty {
            let merged = SegmentMerger.merge(committedPrefix: finalState.committedText, newSegment: finalState.lastDraftHypothesis, maxOverlapWords: finalState.seamWords)
            let decodeMs = max(0, clock.nowMilliseconds() - tDecodeStart)
            sessionState = nil
            return Self.result(
                sessionID: session,
                rawText: merged,
                coveredEndSample: Int64(totalAvailableSamples),
                detectedLanguage: finalState.options.language.rawValue,
                hadSpeechActivity: true,
                decodeDurationMs: decodeMs,
                draftLagAtStopMs: draftLagMs
            )
        }

        // Decode ONLY the remaining undecided tail `[sliceStart ..< totalAvailableSamples]`.
        // In `.mixed` mode (§4), do NOT carry overlap or previous-language prompt across a clean pause boundary,
        // so Whisper re-detects the new language (`he` vs `ru` vs `en`) on the new clause without script transliteration!
        abortBox.reset()
        let isMixedMode = (finalState.options.language == .mixed)
        let sliceStart = finalState.committedSampleOffset - finalState.overlapSamples
        let tailSamples = Array(finalState.allSamples[sliceStart..<totalAvailableSamples])

        let promptString = Self.buildInitialPrompt(
            hints: finalState.options.promptHints,
            committedPrefix: isMixedMode ? "" : finalState.committedText,
            language: finalState.options.language
        )

        var decodedTail: RawWhisperOutput
        let slices = isMixedMode ? Self.mixedRanges(in: tailSamples) : []
        if !finalState.committedText.isEmpty && finalState.isOnlyQuiet(from: finalState.committedSampleOffset)
            || isMixedMode && sliceStart > 0 && tailSamples.count < 16000 && Self.voicedSeconds(tailSamples[...]) == 0 {
            // Nothing was said after the last phrase. Whisper takes as long over silence as over words,
            // and can write a word that nobody said ("תודה").
            decodedTail = RawWhisperOutput(text: "", segments: [], detectedLang: nil, avgNoSpeechProb: 1, wasAborted: false)
        } else if let prepared = finalState.prepared, prepared.from == sliceStart, finalState.isOnlyQuiet(from: prepared.cut) {
            decodedTail = prepared.result
        } else if slices.count > 1 {
            var parts = [RawWhisperOutput]()
            for range in slices {
                let commands = scan(finalState.options, from: sliceStart + range.lowerBound, isFinal: range.upperBound == tailSamples.count)
                var part = await decodePhrase(ctx: ptr, samples: Array(tailSamples[range]),
                    options: finalState.options, useBeamSearch: finalState.options.useBeamSearch,
                    prompt: promptString, hebrew: finalState.hebrew, commands: commands)
                part = await unlooped(part, ctx: ptr, samples: Array(tailSamples[range]), commands: commands)
                guard sessionState?.id == session, !abortBox.isAborted(), !part.wasAborted,
                      !Task.isCancelled else { throw CancellationError() }
                parts.append(part)
            }
            decodedTail = RawWhisperOutput(
                text: parts.map(\.text).filter { !$0.isEmpty }.joined(separator: " "),
                segments: parts.flatMap(\.segments),
                detectedLang: parts.compactMap(\.detectedLang).last,
                avgNoSpeechProb: parts.map(\.avgNoSpeechProb).min() ?? 1,
                wasAborted: parts.contains(where: \.wasAborted)
            )
        } else {
            decodedTail = await decodePhrase(
                ctx: ptr, samples: tailSamples, options: finalState.options,
                useBeamSearch: finalState.options.useBeamSearch, prompt: promptString, hebrew: finalState.hebrew,
                commands: scan(finalState.options, from: sliceStart, isFinal: true)
            )
        }

        guard sessionState?.id == session, !abortBox.isAborted(), !decodedTail.wasAborted,
              !Task.isCancelled else { throw CancellationError() }

        // A short language switch may be missed by the conservative pause detector.
        // Only a suspicious unsplit tail pays for one bounded retry, never normal HE/RU/EN.
        let looped = DictationOutput.hasRecognitionLoop(decodedTail.text)
        if isMixedMode, slices.count == 1, !decodedTail.usedHebrewModel, looped || Self.looksIncomplete(decodedTail.text, samples: tailSamples),
           let split = Self.retrySplit(in: tailSamples) {
            var retry = [RawWhisperOutput]()
            for range in [0..<split, split..<tailSamples.count] {
                let part: RawWhisperOutput
                if range.lowerBound == 0, sliceStart == 0, let cache = finalState.mixedPrefix,
                   cache.split == split, !finalState.options.useBeamSearch {
                    part = cache.result
                } else {
                    part = await runWhisperDecodeOnQueue(ctx: ptr, samples: Array(tailSamples[range]),
                        language: .mixed, useBeamSearch: false, initialPrompt: promptString, enableAbort: true,
                        commands: scan(finalState.options, from: sliceStart + range.lowerBound, isFinal: range.upperBound == tailSamples.count))
                }
                guard sessionState?.id == session, !abortBox.isAborted(), !part.wasAborted,
                      !Task.isCancelled else { throw CancellationError() }
                guard !part.text.isEmpty, part.detectedLang != nil, !DictationOutput.containsArabic(part.text),
                      !DictationOutput.hasRecognitionLoop(part.text) else { break }
                retry.append(part)
            }
            let retriedLength = retry.reduce(0) { $0 + $1.text.count }
            if retry.count == 2, retry[0].detectedLang != retry[1].detectedLang,
               looped || retriedLength * 10 >= decodedTail.text.count * 13 {
                decodedTail = RawWhisperOutput(text: retry.map(\.text).joined(separator: " "),
                    segments: [], detectedLang: retry[1].detectedLang,
                    avgNoSpeechProb: min(retry[0].avgNoSpeechProb, retry[1].avgNoSpeechProb), wasAborted: false)
            }
        }
        if isMixedMode, decodedTail.hebrewFallback == nil {
            decodedTail = await unlooped(decodedTail, ctx: ptr, samples: tailSamples, commands: scan(finalState.options, from: sliceStart, isFinal: true))
            guard sessionState?.id == session, !abortBox.isAborted(), !decodedTail.wasAborted, !Task.isCancelled else { throw CancellationError() }
        }
        if let hebrew = decodedTail.hebrewFallback {
            decodedTail = RawWhisperOutput(text: hebrew, segments: [], detectedLang: "he",
                avgNoSpeechProb: decodedTail.avgNoSpeechProb, wasAborted: false)
        }

        let finalMerged: String
        if finalState.committedSampleOffset > 0 {
            finalMerged = SegmentMerger.merge(committedPrefix: finalState.committedText, newSegment: decodedTail.text, maxOverlapWords: finalState.seamWords)
        } else {
            finalMerged = decodedTail.text
        }

        let cleaned = Self.filterKnownSilenceHallucinations(
            text: finalMerged,
            avgNoSpeechProb: decodedTail.avgNoSpeechProb,
            speechFrameCount: finalState.speechFlagsPerChunk.filter { $0 }.count
        )

        let decodeMs = max(0, clock.nowMilliseconds() - tDecodeStart)
        warm = true
        sessionState = nil

        return Self.result(
            sessionID: session,
            rawText: cleaned,
            coveredEndSample: Int64(totalAvailableSamples),
            detectedLanguage: decodedTail.detectedLang ?? finalState.options.language.rawValue,
            hadSpeechActivity: !cleaned.isEmpty,
            decodeDurationMs: decodeMs,
            draftLagAtStopMs: draftLagMs
        )
    }

    public func cancel(sessionID: SessionID) async {
        guard let state = sessionState, state.id == sessionID else { return }
        sessionState?.isFinishingOrCancelled = true
        sessionState?.isCancelled = true
        abortBox.triggerAbort()
        if let task = activeDraftTask {
            _ = await task.value
            activeDraftTask = nil
        }
        // Fence serial queue so C++ context has completely exited before returning (§5, §7.4).
        await withCheckedContinuation { continuation in
            whisperQueue.async {
                continuation.resume(returning: ())
            }
        }
        if sessionState?.id == sessionID {
            sessionState = nil
        }
    }

    public func unload() async {
        abortBox.triggerAbort()
        if let task = activeDraftTask {
            _ = await task.value
            activeDraftTask = nil
        }
        sessionState = nil
        let ptrToFree = ctxPointer
        ctxPointer = nil
        descriptor = nil
        warm = false

        if let ptr = ptrToFree {
            await withCheckedContinuation { continuation in
                whisperQueue.async {
                    whisper_free(ptr)
                    continuation.resume(returning: ())
                }
            }
        }
    }

    // MARK: - Rolling Window Background Worker (§7.2)

    private func prepareMixedPrefix(session: SessionID, split: Int) async {
        defer {
            if sessionState?.id == session { sessionState?.isDraftRunning = false }
        }
        guard let state = sessionState, state.id == session, !state.isFinishingOrCancelled,
              let ptr = ctxPointer else { return }
        let prompt = Self.buildInitialPrompt(hints: state.options.promptHints, committedPrefix: "", language: state.options.language)
        let result = await runWhisperDecodeOnQueue(ctx: ptr, samples: Array(state.allSamples[..<split]),
            language: .mixed, useBeamSearch: false, initialPrompt: prompt, enableAbort: true,
            commands: scan(state.options, from: 0))
        guard sessionState?.id == session, !result.wasAborted, !abortBox.isAborted() else { return }
        sessionState?.mixedPrefix = (split, result)
    }

    /// Reads the phrase before `cut` without committing it. If more is said, it is read again with the rest.
    private func preparePhrase(session: SessionID, cut: Int) async {
        defer {
            if sessionState?.id == session {
                sessionState?.isDraftRunning = false
                sessionState?.draftCut = nil
            }
        }
        guard let state = sessionState, state.id == session, !state.isFinishingOrCancelled, let ptr = ctxPointer else { return }
        let from = state.committedSampleOffset - state.overlapSamples
        guard cut > from else { return }
        sessionState?.draftCut = cut
        abortBox.reset()
        let result = await decodePhrase(ctx: ptr, samples: Array(state.allSamples[from..<cut]), options: state.options, useBeamSearch: false,
            prompt: Self.buildInitialPrompt(hints: state.options.promptHints, committedPrefix: state.committedText, language: state.options.language), hebrew: nil,
            commands: scan(state.options, from: from))
        guard !result.wasAborted, !result.text.isEmpty, let current = sessionState, current.id == session,
              !current.isFinishingOrCancelled || current.isAwaitingDraft && !current.isCancelled else { return }
        if !current.isFinishingOrCancelled, cut - current.committedSampleOffset >= Self.minEarlierPauseSamples,
           VoiceCommands.strip(result.text) != result.text {
            // A voice command stands alone, so no sentence is cut here. Listening to it again at Stop would take 0.4 s.
            sessionState?.commit(result.text, upTo: cut)
        } else {
            sessionState?.prepared = (from, cut, result)
        }
        warm = true
    }

    private func executeBackgroundDraft(sessionID: SessionID) async -> PartialResult? {
        defer {
            if sessionState?.id == sessionID {
                sessionState?.isDraftRunning = false
                sessionState?.draftCut = nil
            }
        }

        guard let state = sessionState,
              state.id == sessionID,
              !state.isFinishingOrCancelled,
              let ptr = ctxPointer else {
            return nil
        }

        let cfg = state.options.rollingConfig
        let isMixedMode = (state.options.language == .mixed)

        // Strategy 1: If EnergyVAD found a clean silence pause boundary,
        // decode cleanly right up to `pauseSample` and commit that entire phrase! Zero mid-word cut risk!
        let minCommitDelta = isMixedMode ? (16000 * 9 / 10) : (16000 * 2)
        if let pauseSample = state.candidatePauseSample,
           pauseSample > state.committedSampleOffset + minCommitDelta {
            let sliceStart = state.committedSampleOffset - state.overlapSamples
            let chunkSamples = Array(state.allSamples[sliceStart..<pauseSample])
            let prompt = Self.buildInitialPrompt(hints: state.options.promptHints, committedPrefix: isMixedMode ? "" : state.committedText, language: state.options.language)

            sessionState?.draftCut = pauseSample
            abortBox.reset()
            let res: RawWhisperOutput
            if let prepared = state.prepared, prepared.from == sliceStart, prepared.cut <= pauseSample,
               state.isOnlyQuiet(from: prepared.cut) {
                res = prepared.result
            } else {
                res = await decodePhrase(
                    ctx: ptr,
                    samples: chunkSamples,
                    options: state.options,
                    useBeamSearch: false,
                    prompt: prompt,
                    hebrew: state.hebrew,
                    commands: scan(state.options, from: sliceStart)
                )
            }

            guard !res.wasAborted,
                  var current = sessionState,
                  current.id == sessionID,
                  !current.isFinishingOrCancelled || current.isAwaitingDraft && !current.isCancelled else {
                return nil
            }

            if isMixedMode && DictationOutput.hasRecognitionLoop(res.text) {
                // Keep the original PCM for the final retry, but don't keep decoding
                // the same pause on every frame while waiting for the next clause.
                current.candidatePauseSample = nil
                current.skipPauseUntilSpeech = true
                sessionState = current
                return nil
            }
            let text = res.hebrewFallback ?? res.text
            current.commit(text, upTo: pauseSample)
            sessionState = current
            warm = true

            return PartialResult(
                sessionID: sessionID,
                stablePrefix: current.committedText,
                tentativeTail: "",
                processedEndSample: Int64(pauseSample)
            )
        }

        // Strategy 2: Continuous speech with no >=300ms silence pause (e.g. 60s rapid monologue, §7.2 #2–3).
        let snapshotEnd = state.allSamples.count
        let sliceStart = state.committedSampleOffset - state.overlapSamples
        let windowSamples = Array(state.allSamples[sliceStart..<snapshotEnd])
        let prompt = Self.buildInitialPrompt(hints: state.options.promptHints, committedPrefix: isMixedMode ? "" : state.committedText, language: state.options.language)

        abortBox.reset()
        let res = await runWhisperDecodeOnQueue(
            ctx: ptr,
            samples: windowSamples,
            language: state.options.language,
            useBeamSearch: false,
            initialPrompt: prompt,
            enableAbort: true,
            commands: scan(state.options, from: sliceStart),
            terms: state.options.language == .hebrew ? termCheck?.check : nil
        )

        guard !res.wasAborted,
              var current = sessionState,
              current.id == sessionID,
              !current.isFinishingOrCancelled else {
            return nil
        }

        guard !isMixedMode || !DictationOutput.hasRecognitionLoop(res.text) else { return nil }
        let prevHyp = current.lastDraftHypothesis
        current.lastDraftHypothesis = res.text
        current.lastDraftEndSample = snapshotEnd
        current.lastProcessedRealSample = snapshotEnd

        // If continuous unpaused window exceeds `windowMs * 1.8` (~7.2s) and Whisper returned >=2 timestamped segments
        // whose boundary ends at least `unstableTailMs` (600ms) before the window edge AND agrees with previous hypothesis,
        // lock in the first segment(s) safely!
        let maxUncommittedSamples = max(16000 * 7, (cfg.windowMs * 16000 * 2) / 1000)
        let unstableTailSamples = max(9600, (cfg.unstableTailMs * 16000) / 1000)
        if (snapshotEnd - current.committedSampleOffset) >= maxUncommittedSamples,
           let safeBoundary = res.safeCommitBoundary(minTailSamplesFromEnd: unstableTailSamples, totalWindowSamples: windowSamples.count) {
            let agreement = SegmentMerger.agreedPrefix(previousHypothesis: prevHyp, currentHypothesis: res.text, minUnstableTailWords: 2)
            if agreement.agreedWordCount >= 2 {
                let commitSampleInSession = sliceStart + safeBoundary.sampleOffsetInSlice
                if commitSampleInSession > current.committedSampleOffset + 16000 {
                    current.committedText = SegmentMerger.merge(committedPrefix: current.committedText, newSegment: safeBoundary.textBeforeBoundary, maxOverlapWords: current.seamWords)
                    current.committedSampleOffset = commitSampleInSession
                    current.cutInPause = false
                    current.earlierPauseSample = nil
                    current.prepared = nil
                    current.preparations = 0
                    current.lastDraftHypothesis = ""
                    current.lastDraftEndSample = commitSampleInSession
                }
            }
        }

        sessionState = current
        warm = true

        let agreement = SegmentMerger.agreedPrefix(previousHypothesis: prevHyp, currentHypothesis: res.text)
        let fullStable = SegmentMerger.merge(committedPrefix: current.committedText, newSegment: agreement.stable, maxOverlapWords: current.seamWords)
        return PartialResult(
            sessionID: sessionID,
            stablePrefix: fullStable,
            tentativeTail: agreement.tentative,
            processedEndSample: Int64(snapshotEnd)
        )
    }

    // MARK: - Low-level CWhisper Invocation

    private struct RawSegmentInfo: Sendable {
        let text: String
        /// End timestamp in samples relative to slice start (1 centisecond = 160 samples @ 16kHz)
        let endSampleInSlice: Int
        let noSpeechProb: Float
    }

    private struct RawWhisperOutput: Sendable {
        let text: String
        let segments: [RawSegmentInfo]
        let detectedLang: String?
        let avgNoSpeechProb: Float
        let wasAborted: Bool
        /// Only when asked to measure.
        var words: [MixSecondReading.Word] = []
        var usedHebrewModel = false
        /// Russian or English, when the first reading in Mix clearly preferred one of them to the other.
        var otherLanguage: DictationLanguageMode?
        /// The model had to be stopped in the middle of a loop, so what it wrote around it is doubtful too.
        var looped = false
        /// What the Hebrew model wrote, for a looped or sparse result that a retry may still fix.
        var hebrewFallback: String?

        /// Mean negative log probability of all tokens. Lower is surer.
        var uncertainty: Double {
            let n = words.reduce(0) { $0 + $1.tokens }
            return n == 0 ? 2 : words.reduce(0) { $0 + min(3, $1.cost) * Double($1.tokens) } / Double(n)
        }

        func safeCommitBoundary(minTailSamplesFromEnd: Int, totalWindowSamples: Int) -> (sampleOffsetInSlice: Int, textBeforeBoundary: String)? {
            guard segments.count >= 2 else { return nil }
            let cutoffLimit = totalWindowSamples - minTailSamplesFromEnd
            var collected: [String] = []
            var boundarySample = 0
            for idx in 0..<(segments.count - 1) {
                let seg = segments[idx]
                if seg.endSampleInSlice > 16000 && seg.endSampleInSlice <= cutoffLimit {
                    collected.append(seg.text)
                    boundarySample = seg.endSampleInSlice
                } else {
                    break
                }
            }
            guard boundarySample > 0, !collected.isEmpty else { return nil }
            return (boundarySample, collected.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    private struct CommandScan: Sendable { let startsDictation: Bool; let endsDictation: Bool }

    /// Nil when voice commands are off, so nothing extra is computed.
    private func scan(_ options: DecodeOptions, from start: Int, isFinal: Bool = false) -> CommandScan? {
        options.voiceCommands ? CommandScan(startsDictation: start == 0, endsDictation: isFinal) : nil
    }

    /// The last resort in Mix. The name hints themselves can start a loop on speech this model is lost in, so read once more without them.
    private func unlooped(_ result: RawWhisperOutput, ctx: OpaquePointer, samples: [Float], commands: CommandScan?) async -> RawWhisperOutput {
        guard !result.wasAborted, DictationOutput.hasRecognitionLoop(result.hebrewFallback ?? result.text) else { return result }
        let plain = await runWhisperDecodeOnQueue(ctx: ctx, samples: samples, language: .mixed, useBeamSearch: false,
            initialPrompt: nil, enableAbort: true, commands: commands)
        return plain.wasAborted || !plain.text.isEmpty && !DictationOutput.hasRecognitionLoop(plain.text) ? plain : result
    }

    /// One phrase. In Mix, a result this model is unsure of gets a second reading by the Hebrew model.
    private func decodePhrase(ctx: OpaquePointer, samples: [Float], options: DecodeOptions, useBeamSearch: Bool, prompt: String?,
                              hebrew: WhisperRollingAdapter?, commands: CommandScan?) async -> RawWhisperOutput {
        // Mix finds its language changes by the times of the words, so there the audio stays as it is.
        let samples = options.language == .mixed ? samples : PhraseSilence.shortened(samples)
        let hebrew = options.language == .mixed && samples.count <= 15 * 16000 ? hebrew : nil
        let first = await runWhisperDecodeOnQueue(ctx: ctx, samples: samples, language: options.language, useBeamSearch: useBeamSearch,
            initialPrompt: prompt, enableAbort: true, commands: commands, measure: hebrew != nil, terms: options.language == .hebrew ? termCheck?.check : nil)
        func isLoop(_ r: RawWhisperOutput) -> Bool { r.looped || DictationOutput.hasRecognitionLoop(r.text) }
        if options.language != .mixed, !first.wasAborted {
            guard isLoop(first) else { return first }
            // One word over and over. The names given as a hint can start it, so read once more without them.
            let plain = await runWhisperDecodeOnQueue(ctx: ctx, samples: samples, language: options.language, useBeamSearch: useBeamSearch,
                initialPrompt: options.language == .russian ? Self.otherRussianExample : nil, enableAbort: true, commands: commands,
                terms: options.language == .hebrew ? termCheck?.check : nil)
            return plain.wasAborted || !plain.text.isEmpty && !isLoop(plain) ? plain : first
        }
        guard let hebrew, !first.wasAborted, !Task.isCancelled else { return first }

        let energy = MixSecondReading.energy(samples), quiet = Double(Self.mixQuietRMS)
        func costs(_ r: RawWhisperOutput) -> [Double] { MixSecondReading.costs(r.words, energy: energy, quietBelow: quiet) }
        let own = costs(first), looped = DictationOutput.hasRecognitionLoop(first.text) || DictationOutput.hasTruncatedRepeat(first.text)
        let broken = looped || Self.looksIncomplete(first.text, samples: samples)
        guard !own.isEmpty, broken || (MixSecondReading.worst(own) >= MixSecondReading.doubtful
            && !MixSecondReading.hasOneCleanSwitch(first.text)) else { return first }

        let box = abortBox
        guard let whole = await hebrew.readHebrew(samples, prompt: prompt, commands: commands, box: box) else { return first }
        if whole.wasAborted { return whole }
        let other = costs(whole), ownMean = broken ? .infinity : MixSecondReading.mean(own), otherMean = MixSecondReading.mean(other)
        func usable(_ r: RawWhisperOutput) -> Bool {
            r.text.contains(where: \.isLetter) && !DictationOutput.containsArabic(r.text) && !DictationOutput.hasRecognitionLoop(r.text)
        }
        let complete = !Self.looksIncomplete(whole.text, samples: samples)
        func asHebrew() -> RawWhisperOutput {
            var out = whole
            out.usedHebrewModel = true
            return out
        }
        // The Hebrew model can spell Russian in Hebrew letters and be sure of it, so text without any Hebrew
        // is replaced as a whole only when this model was really lost.
        let lost = broken || MixSecondReading.hasHebrew(first.text) || ownMean > MixSecondReading.lostLimit
        if usable(whole), lost, otherMean < ownMean, MixSecondReading.worst(other) < MixSecondReading.sure,
           complete {
            return asHebrew()
        }

        /// Both sides of a cut, each read by its own model. The other side gets no name hints: Latin names pull Russian into Latin letters.
        func read(_ cut: MixSecondReading.Cut) async -> (he: RawWhisperOutput, rest: RawWhisperOutput?)? {
            let head = Array(samples[..<cut.sample]), tail = Array(samples[cut.sample...])
            let headScan = commands.map { CommandScan(startsDictation: $0.startsDictation, endsDictation: false) }
            let tailScan = commands.map { CommandScan(startsDictation: false, endsDictation: $0.endsDictation) }
            // Two models, so both sides can be read at once.
            async let other = runWhisperDecodeOnQueue(ctx: ctx, samples: cut.hebrewFirst ? tail : head, language: first.otherLanguage ?? .mixed,
                useBeamSearch: false, initialPrompt: nil, enableAbort: true, commands: cut.hebrewFirst ? tailScan : headScan,
                measure: true, among: ["ru", "en"])
            guard let he = await hebrew.readHebrew(cut.hebrewFirst ? head : tail, prompt: prompt,
                                                   commands: cut.hebrewFirst ? headScan : tailScan, box: box) else { return nil }
            let rest = await other
            guard !he.wasAborted, usable(he), he.uncertainty < MixSecondReading.roughLimit else { return (he, nil) }
            return (he, rest)
        }
        let limit = min(MixSecondReading.partLimit, ownMean, otherMean + 0.1)
        let cuts = MixSecondReading.cuts(hebrew: other, other: own, energy: energy, quietBelow: quiet)
        let onlyHebrew = MixSecondReading.hasHebrew(first.text) && !MixSecondReading.hasBothScripts(first.text)
        let sameSpeech = Double(whole.text.count) >= 0.8 * Double(MixSecondReading.lengthWithoutRepeats(first.text))
        func hebrewOrRetry() -> RawWhisperOutput {
            // With a usable pause, the retry in `finish` can still recover a language that is missing here.
            guard broken, Self.retrySplit(in: samples) != nil else { return asHebrew() }
            var out = first
            out.hebrewFallback = whole.text
            return out
        }
        // One language explains the audio as well as two do, so there is no switch to look for.
        let gain = (cuts.first?.cost).map { min(MixSecondReading.mean(own), otherMean) - $0 } ?? 0
        let needed = onlyHebrew ? MixSecondReading.clearGain : ownMean > MixSecondReading.lostLimit ? -.infinity : MixSecondReading.someGain
        // A join needs two words on each side, so a shorter phrase cannot have one.
        let words = [first, whole].map { $0.text.split(whereSeparator: \.isWhitespace).count }.max() ?? 0
        guard broken || ownMean >= 0.12 && words >= 4, gain > needed else {
            // Both wrote Hebrew, and the Hebrew model is the better of the two at it.
            return onlyHebrew && sameSpeech && usable(whole) && otherMean < ownMean + 0.05 && otherMean < MixSecondReading.partLimit ? hebrewOrRetry() : first
        }
        for start in cuts {
            var cut = start, best: (score: Double, he: RawWhisperOutput, rest: RawWhisperOutput)?
            // The first cut comes from readings of mixed audio. The clean readings place it better, once.
            for attempt in 0..<2 {
                guard let (he, second) = await read(cut) else { return first }
                if he.wasAborted { return he }
                guard let rest = second else { break }
                if rest.wasAborted { return rest }
                let score = max(he.uncertainty, rest.uncertainty)
                if usable(rest), score < best?.score ?? limit { best = (score, he, rest) }
                guard attempt == 0, score > MixSecondReading.settledLimit else { break }
                func half(_ r: RawWhisperOutput, isHead: Bool, over whole: [Double]) -> [Double] {
                    let part = isHead ? energy.prefix(cut.sample / MixSecondReading.frame) : energy.dropFirst(cut.sample / MixSecondReading.frame)
                    let fresh = MixSecondReading.costs(r.words, energy: Array(part), quietBelow: quiet)
                    return isHead ? fresh + whole.dropFirst(fresh.count) : whole.dropLast(fresh.count) + fresh
                }
                let again = MixSecondReading.cuts(hebrew: half(he, isHead: cut.hebrewFirst, over: other),
                                                  other: half(rest, isHead: !cut.hebrewFirst, over: own), energy: energy, quietBelow: quiet)
                    .first { $0.hebrewFirst == cut.hebrewFirst }
                guard let again, abs(again.sample - cut.sample) >= 1600 else { break }
                cut = again
            }
            guard let best else { continue }
            let parts = cut.hebrewFirst ? [best.he, best.rest] : [best.rest, best.he]
            let text = parts.map(\.text).joined(separator: " ")
            // Never trade words that were heard for a tidier but shorter text.
            guard looped || Double(text.count) >= 0.7 * Double(MixSecondReading.lengthWithoutRepeats(first.text)) else { continue }
            // One word is too little evidence for a change of language.
            guard parts.allSatisfy({ $0.text.split(whereSeparator: \.isWhitespace).count > 1 }) else { continue }
            return RawWhisperOutput(text: text, segments: [], detectedLang: parts[1].detectedLang,
                avgNoSpeechProb: min(best.he.avgNoSpeechProb, best.rest.avgNoSpeechProb), wasAborted: false, usedHebrewModel: true)
        }
        return onlyHebrew && looped && sameSpeech && usable(whole) ? hebrewOrRetry() : first
    }

    /// `box` belongs to the dictation, so Esc stops this reading too.
    private func readHebrew(_ samples: [Float], prompt: String?, commands: CommandScan?, box: AtomicAbortBox) async -> RawWhisperOutput? {
        guard let ctx = ctxPointer, sessionState == nil else { return nil }
        return await runWhisperDecodeOnQueue(ctx: ctx, samples: samples, language: .hebrew, useBeamSearch: false, initialPrompt: prompt,
                                             enableAbort: true, commands: commands, measure: true, box: box)
    }

    private func runWhisperDecodeOnQueue(
        ctx: OpaquePointer,
        samples: [Float],
        language: DictationLanguageMode,
        useBeamSearch: Bool,
        initialPrompt: String?,
        enableAbort: Bool,
        commands: CommandScan? = nil,
        measure: Bool = false,
        terms: TermCheck? = nil,
        among languages: [String] = ["he", "ru", "en"],
        box: AtomicAbortBox? = nil
    ) async -> RawWhisperOutput {
        let box = box ?? self.abortBox
        let modelPieces = terms == nil ? nil : self.pieces
        let blocked = self.blocked
        let threadCount = max(4, min(8, ProcessInfo.processInfo.activeProcessorCount - 2))

        return await withCheckedContinuation { continuation in
            whisperQueue.async {
                if enableAbort && box.isAborted() {
                    continuation.resume(returning: RawWhisperOutput(text: "", segments: [], detectedLang: nil, avgNoSpeechProb: 1.0, wasAborted: true))
                    return
                }

                let strategy: whisper_sampling_strategy = useBeamSearch ? WHISPER_SAMPLING_BEAM_SEARCH : WHISPER_SAMPLING_GREEDY
                var params = whisper_full_default_params(strategy)
                params.n_threads = Int32(threadCount)
                params.translate = false
                params.no_context = true
                params.no_timestamps = false
                params.token_timestamps = commands != nil || measure
                params.single_segment = false
                params.print_special = false
                params.print_progress = false
                params.print_realtime = false
                params.print_timestamps = false
                params.suppress_blank = true
                params.suppress_nst = true
                params.temperature = 0.0
                params.temperature_inc = 0.0 // Critical per §7.5: disable slow multi-temperature fallback retries!
                params.detect_language = false

                // Tight proportional encoder window (`audio_ctx`): 1500 = 30.0s (50 frames/sec).
                // Keep a minimum floor of 512 (~10.2s power-of-2 context) so short 0.3s-2.5s clips always have clean trailing EOT silence
                // and never enter a decoder repetition loop, while still running ~2.8x faster than the 30s (1500) full window!
                let sliceSeconds = Double(samples.count) / 16000.0
                let neededCtx = Int(ceil((sliceSeconds + 2.5) * 50.0))
                let alignedCtx = min(1500, max(512, ((neededCtx + 127) / 128) * 128))
                params.audio_ctx = Int32(alignedCtx)
                params.max_tokens = Int32(min(224, max(20, Int(ceil(sliceSeconds * 10.0)) + 16)))

                if useBeamSearch {
                    params.beam_search.beam_size = 2
                } else {
                    params.greedy.best_of = 1
                }

                params.logits_filter_callback = { ctx, _, tokens, count, logits, blocked in
                    guard let ctx, let logits, let blocked else { return }
                    Unmanaged<BlockedTokens>.fromOpaque(blocked).takeUnretainedValue()
                        .apply(to: logits, after: UnsafeBufferPointer(start: tokens, count: Int(count)), ctx: ctx)
                }
                params.logits_filter_callback_user_data = Unmanaged.passUnretained(blocked).toOpaque()

                if enableAbort {
                    params.abort_callback = whisperCooperativeAbortCallback
                    params.abort_callback_user_data = Unmanaged.passUnretained(box).toOpaque()
                }

                // Use the same language-classification stage as Whisper auto, but rank only
                // our three languages for this clause. Explicit HE/RU/EN bypass this stage.
                let langCode: String
                var otherLanguage: DictationLanguageMode?
                if language == .mixed {
                    let mel = samples.withUnsafeBufferPointer {
                        whisper_pcm_to_mel(ctx, $0.baseAddress, Int32($0.count), params.n_threads)
                    }
                    var probabilities = [Float](repeating: 0, count: Int(whisper_lang_max_id()) + 1)
                    guard mel == 0, !box.isAborted(),
                          whisper_lang_auto_detect(ctx, 0, params.n_threads, &probabilities) >= 0,
                          let choice = Self.selectMixedLanguage(probabilities: probabilities, among: languages) else {
                        continuation.resume(returning: RawWhisperOutput(text: "", segments: [], detectedLang: nil,
                            avgNoSpeechProb: 1.0, wasAborted: box.isAborted()))
                        return
                    }
                    langCode = choice
                    otherLanguage = Self.clearOtherLanguage(probabilities)
                } else {
                    langCode = language.whisperLanguageCode
                }
                let promptForSlice: String?
                if langCode == "he" && language == .mixed && (initialPrompt?.isEmpty ?? true) {
                    promptForSlice = "WhatsApp, Google Meet, Google Drive."
                } else {
                    promptForSlice = initialPrompt
                }
                var windows = 0
                if terms != nil {
                    params.encoder_begin_callback = { _, _, count in
                        count?.assumingMemoryBound(to: Int.self).pointee += 1
                        return true
                    }
                }
                (blocked.stopsPhrases, blocked.stoppedPhrase) = (language != .mixed, false)
                func read(_ params: whisper_full_params, _ buf: UnsafeBufferPointer<Float>) -> Int32 {
                    var params = params
                    return withUnsafeMutablePointer(to: &windows) { count in
                        params.encoder_begin_callback_user_data = UnsafeMutableRawPointer(count)
                        return whisper_full(ctx, params, buf.baseAddress, Int32(buf.count))
                    }
                }
                let rc: Int32 = langCode.withCString { cLang in
                    params.language = cLang
                    if let prompt = promptForSlice, !prompt.isEmpty {
                        return prompt.withCString { cPrompt in
                            params.initial_prompt = cPrompt
                            return samples.withUnsafeBufferPointer { buf in
                                read(params, buf)
                            }
                        }
                    } else {
                        params.initial_prompt = nil
                        return samples.withUnsafeBufferPointer { buf in
                            read(params, buf)
                        }
                    }
                }

                params.encoder_begin_callback = nil // the counter is gone; commands may listen again
                if (enableAbort && box.isAborted()) || rc != 0 {
                    continuation.resume(returning: RawWhisperOutput(text: "", segments: [], detectedLang: nil, avgNoSpeechProb: 1.0, wasAborted: box.isAborted()))
                    return
                }

                let looped = blocked.stoppedPhrase
                let nSegs = Int(whisper_full_n_segments(ctx))
                var segInfos: [RawSegmentInfo] = []
                var pieces: [String] = []
                var starts: [Int] = []
                var segmentIndex: [Int32] = []
                var probSum: Float = 0

                for i in 0..<nSegs {
                    let cText = whisper_full_get_segment_text(ctx, Int32(i))
                    let segText = cText.map { String(cString: $0) }?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let t1Centisec = Int(whisper_full_get_segment_t1(ctx, Int32(i)))
                    let noSpeech = whisper_full_get_segment_no_speech_prob(ctx, Int32(i))
                    probSum += noSpeech
                    if !segText.isEmpty, !SubtitleCredit.isCredit(segText) {
                        pieces.append(segText)
                        segmentIndex.append(Int32(i))
                        starts.append(Int(whisper_full_get_segment_t0(ctx, Int32(i))) * 160)
                        segInfos.append(RawSegmentInfo(text: segText, endSampleInSlice: t1Centisec * 160, noSpeechProb: noSpeech))
                    }
                }
                let kept = Self.segmentsWithoutImpossibleRepeats(texts: pieces, starts: starts, samples: samples)
                pieces = kept.map { pieces[$0] }
                segInfos = kept.map { segInfos[$0] }

                // Before voice commands listen again, which replaces the results in the context.
                let words = measure ? kept.flatMap { Self.measuredWords(ctx, segment: segmentIndex[$0]) } : []

                var fixes = [TermCheck.Fix]()
                if let terms, let modelPieces {
                    fixes = terms.fixes(ctx: ctx, pieces: modelPieces, language: whisper_full_lang_id(ctx), threads: params.n_threads,
                                        windows: windows, isAborted: { enableAbort && box.isAborted() })
                    segInfos = segInfos.map { RawSegmentInfo(text: TermCheck.apply(fixes, to: $0.text), endSampleInSlice: $0.endSampleInSlice, noSpeechProb: $0.noSpeechProb) }
                    if enableAbort && box.isAborted() {
                        continuation.resume(returning: RawWhisperOutput(text: "", segments: [], detectedLang: nil, avgNoSpeechProb: 1.0, wasAborted: true))
                        return
                    }
                }

                let avgNoSpeech = nSegs > 0 ? (probSum / Float(nSegs)) : 1.0
                let langID = whisper_full_lang_id(ctx)
                let detectedLang = langID >= 0 ? whisper_lang_str(langID).map { String(cString: $0) } : nil

                let whole = pieces.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                var joined = Self.deduplicateShortDecode(whole, seconds: sliceSeconds)
                if let commands, joined == whole, !VoiceCommands.candidates(in: joined).isEmpty {
                    // Read every segment first: listening again replaces the results in the context.
                    let timed = kept.map { Self.timedWords(ctx, segment: segmentIndex[$0]) }
                    params.token_timestamps = false
                    params.audio_ctx = 512
                    params.max_tokens = 24
                    params.initial_prompt = nil
                    let listen: ([Float]) -> String? = { clip in
                        langCode.withCString { cLang in
                            params.language = cLang
                            let rc = clip.withUnsafeBufferPointer { whisper_full(ctx, params, $0.baseAddress, Int32($0.count)) }
                            guard rc == 0, !box.isAborted() else { return nil }
                            return (0..<whisper_full_n_segments(ctx)).compactMap {
                                whisper_full_get_segment_text(ctx, $0).map { String(cString: $0) }
                            }.joined(separator: " ")
                        }
                    }
                    joined = timed.map { text, words in
                        CommandPauses.mark(text, words: words, samples: samples, startsDictation: commands.startsDictation,
                                           endsDictation: commands.endsDictation, listen: listen)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                    }.joined(separator: " ")
                    if enableAbort && box.isAborted() {
                        continuation.resume(returning: RawWhisperOutput(text: "", segments: [], detectedLang: nil, avgNoSpeechProb: 1.0, wasAborted: true))
                        return
                    }
                }
                joined = TermCheck.apply(fixes, to: joined)
                continuation.resume(returning: RawWhisperOutput(
                    text: joined,
                    segments: segInfos,
                    detectedLang: detectedLang,
                    avgNoSpeechProb: avgNoSpeech,
                    wasAborted: false,
                    words: words,
                    otherLanguage: otherLanguage,
                    looped: looped
                ))
            }
        }
    }

    private static func result(sessionID: SessionID, rawText: String, coveredEndSample: Int64, detectedLanguage: String?,
                               hadSpeechActivity: Bool, decodeDurationMs: Double, draftLagAtStopMs: Double) -> ASRResult {
        var out = ASRResult(sessionID: sessionID, rawText: VoiceCommands.strip(rawText), coveredEndSample: coveredEndSample,
                            detectedLanguage: detectedLanguage, hadSpeechActivity: hadSpeechActivity,
                            decodeDurationMs: decodeDurationMs, draftLagAtStopMs: draftLagAtStopMs)
        if out.rawText != rawText { out.markedText = rawText }
        return out
    }

    private static func measuredWords(_ ctx: OpaquePointer, segment: Int32) -> [MixSecondReading.Word] {
        var words = [MixSecondReading.Word](), start = 0, end = 0, sum = 0.0, n = 0
        func close() {
            if n > 0 { words.append(.init(start: start, end: end, cost: -sum / Double(n), tokens: n)) }
            sum = 0; n = 0
        }
        for k in 0..<whisper_full_n_tokens(ctx, segment) {
            let data = whisper_full_get_token_data(ctx, segment, k)
            guard data.id < whisper_token_eot(ctx), let c = whisper_full_get_token_text(ctx, segment, k) else { continue }
            if c.pointee == 32 { close() }
            if n == 0 { start = Int(data.t0) * 160 }
            end = Int(data.t1) * 160
            sum += Double(data.plog)
            n += 1
        }
        close()
        return words
    }

    /// Segment text and the time of each word, built from token bytes because one Hebrew or
    /// Russian letter can span two tokens.
    private static func timedWords(_ ctx: OpaquePointer, segment: Int32) -> (String, [CommandPauses.Word]) {
        var bytes = [UInt8](), times = [(start: Int, end: Int)]()
        for k in 0..<whisper_full_n_tokens(ctx, segment) {
            let data = whisper_full_get_token_data(ctx, segment, k)
            guard data.id < whisper_token_eot(ctx), let c = whisper_full_get_token_text(ctx, segment, k) else { continue }
            let piece = Array(String(cString: c).isEmpty ? [] : UnsafeBufferPointer(start: c, count: strlen(c)).map { UInt8(bitPattern: $0) })
            bytes += piece
            times += Array(repeating: (Int(data.t0) * 160, Int(data.t1) * 160), count: piece.count)
        }
        let text = String(decoding: bytes, as: UTF8.self)
        guard text.utf8.count == bytes.count else { return (text, []) }
        let words = text.split(whereSeparator: \.isWhitespace).map { w -> CommandPauses.Word in
            let a = text.utf8.distance(from: text.startIndex, to: w.startIndex), b = a + w.utf8.count - 1
            return .init(range: w.startIndex..<w.endIndex, start: times[a].start, end: times[b].end)
        }
        return (text, words)
    }

    /// Whisper goes on in the style of what it is shown first. After nothing but a few English names it can write Russian
    /// without capitals and full stops, and get lost in one word. One ordinary Russian sentence, with its marks, prevents both.
    /// The wording matters more than it should, down to the mark at its end: measure on real recordings before changing it.
    static let russianExample = "Да, хорошо, я понимаю. Но почему?"

    /// For a second reading, when the first one got caught.
    static let otherRussianExample = "Ну, хорошо. Я думаю, что всё получится, но, если честно, пока не знаю."

    static func buildInitialPrompt(hints: [String], committedPrefix: String, language: DictationLanguageMode) -> String? {
        var parts: [String] = language == .russian ? [russianExample] : []
        let cleanHints = hints.prefix(12).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if !cleanHints.isEmpty {
            parts.append(cleanHints.joined(separator: ", "))
        }
        let tailContext = VoiceCommands.strip(committedPrefix).split(whereSeparator: \.isWhitespace).suffix(14).joined(separator: " ")
        if !tailContext.isEmpty {
            parts.append(tailContext)
        }
        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: ". ")
    }

    /// Room noise and nothing else, from a cut inside a pause up to Stop. Stricter than the pause detector:
    /// a word trailing off can be too soft for it, but still stands out from the noise around it.
    /// The last 80 ms are not judged. No word fits there, and pressing the Stop key can be heard.
    /// `speech` is the usual level of this person's speech, 0 if unknown. Sound 20 dB below it is breath or the room,
    /// and one sound of up to 80 ms that is 12 dB below it is a breath or the lips. Two of them can be a word.
    static func isOnlyQuiet(_ rest: ArraySlice<Float>, speech: Float = 0) -> Bool {
        let frame = 320
        let levels = stride(from: rest.startIndex, through: rest.endIndex - frame, by: frame).map { i -> Float in
            var power: Float = 0
            for k in i..<(i + frame) { power += rest[k] * rest[k] }
            return (power / Float(frame)).squareRoot()
        }.dropLast(4)
        guard let noise = levels.sorted().dropFirst(levels.count / 5).first else { return false }
        let limit = min(mixQuietRMS, max(0.002, 2.5 * noise, 0.1 * speech))
        let sounds = levels.indices.filter { levels[$0] >= limit }
        guard let first = sounds.first, let last = sounds.last else { return true }
        return last - first < 4 && last < levels.endIndex - 1 && sounds.allSatisfy { levels[$0] < 0.25 * speech }
    }

    /// How much sound before a cut is read again. A cut inside speech can go through a word. In a pause there is
    /// nothing to save: the end of the word before it would be read as a word of its own.
    static func overlap(before cut: Int, inPause: Bool, language: DictationLanguageMode, milliseconds: Int) -> Int {
        inPause || language == .mixed ? 0 : min(cut, milliseconds * 16)
    }

    static func voicedSeconds(_ samples: ArraySlice<Float>) -> Double {
        let frame = 320
        var voiced = 0
        for i in stride(from: samples.startIndex, through: samples.endIndex - frame, by: frame) {
            var power: Float = 0
            for k in i..<(i + frame) { power += samples[k] * samples[k] }
            if power >= mixQuietRMS * mixQuietRMS * Float(frame) { voiced += 1 }
        }
        return Double(voiced * frame) / 16000
    }

    /// With the short encoder window, Whisper Turbo can finish a sentence at the end of the audio
    /// and then start a second segment there that repeats it until the token limit cuts it off.
    /// Drop such a segment only when all three hold: it copies the preceding words, the audio left
    /// after its start is far too short to say it, and the whole clip is too short for both.
    /// A sentence the speaker really repeats has its own audio and always stays.
    /// Any other words are dropped only when no sound at all is left after their start and the clip is too short for them.
    static func segmentsWithoutImpossibleRepeats(texts: [String], starts: [Int], samples: [Float]) -> [Int] {
        guard texts.count > 1, texts.count == starts.count else { return Array(texts.indices) }
        var kept = [0]
        for i in 1..<texts.count {
            let before = kept.map { texts[$0] }.joined(separator: " ")
            let start = min(samples.count, max(0, starts[i]))
            let voicedLeft = voicedSeconds(samples[start...])
            let isRepeat = texts[i].split(whereSeparator: \.isWhitespace).count >= 4 && DictationOutput.repeats(texts[i], after: before)
            guard isRepeat || voicedLeft == 0 else { kept.append(i); continue }
            let left = max(0.02, voicedLeft)
            let whole = max(0.02, voicedSeconds(samples[...]))
            if Double(texts[i].count) / left > 35, Double(before.count + texts[i].count) / whole > 20 { continue }
            kept.append(i)
        }
        return kept
    }

    /// Mix can keep one language and silently leave the other clause out. Normal speech gives
    /// clearly more letters per voiced second, so a sparse result is worth one bounded retry.
    static func looksIncomplete(_ text: String, samples: [Float]) -> Bool {
        let voiced = voicedSeconds(samples[...])
        return voiced >= 2 && Double(text.count) / voiced < 10.5
    }

    // Whisper can decode the entire sentence twice on very short audio. Require exact
    // punctuation, two long identical halves and an implausibly high combined rate.
    static func deduplicateShortDecode(_ text: String, seconds: Double) -> String {
        guard seconds > 0, seconds < 6, text.count > 60 else { return text }
        let words = text.split(whereSeparator: \.isWhitespace)
        let n = words.count / 2
        guard n >= 8, words.count == 2 * n, Double(text.count) / seconds > 26,
              let end = words[n - 1].last, ".!?".contains(end),
              words.prefix(n).elementsEqual(words.suffix(n)) else { return text }
        return String(text[..<words[n - 1].endIndex])
    }

    static func selectMixedLanguage(probabilities: [Float], among languages: [String] = ["he", "ru", "en"]) -> String? {
        let ranked = languages.compactMap { code -> (String, Float)? in
            let index = code.withCString { Int(whisper_lang_id($0)) }
            guard probabilities.indices.contains(index), probabilities[index].isFinite,
                  probabilities[index] > 0 else { return nil }
            return (code, probabilities[index])
        }
        return ranked.max { $0.1 < $1.1 }?.0
    }

    /// Asking again for the ru/en side of a cut costs one more pass of the encoder.
    static func clearOtherLanguage(_ probabilities: [Float]) -> DictationLanguageMode? {
        func p(_ code: String) -> Float {
            let i = Int(whisper_lang_id(code))
            return probabilities.indices.contains(i) ? probabilities[i] : 0
        }
        let ru = p("ru"), en = p("en")
        return ru > 4 * en ? .russian : en > 4 * ru ? .english : nil
    }

    /// Retry only a short tail, at its FIRST usable pause. A longer later pause may
    /// already be inside the second language. At 16 kHz, six frames are 120 ms.
    static func retrySplit(in samples: [Float]) -> Int? {
        guard samples.count >= 2 * 12800, samples.count <= 15 * 16000 else { return nil }
        if let split = retrySplit(in: samples, quietBelow: mixQuietRMS, voiceAbove: mixQuietRMS) {
            return split
        }
        // A noisy pause is useful only when both surrounding phrases are much
        // louder. This fallback neither modifies the audio nor commits a cut.
        return retrySplit(in: samples, quietBelow: mixRetryNoiseCeiling, voiceAbove: 3 * mixRetryNoiseCeiling)
    }

    private static func retrySplit(in samples: [Float], quietBelow: Float, voiceAbove: Float) -> Int? {
        let frame = 320
        var quiet = 0, voiced = 0
        var cut: Int?
        for i in stride(from: 0, through: samples.count - frame, by: frame) {
            var power: Float = 0
            for k in i..<(i + frame) { power += samples[k] * samples[k] }
            if power < quietBelow * quietBelow * Float(frame) {
                quiet += 1
                continue
            }
            if cut == nil, quiet >= mixRetryFrames, voiced >= 20, i - quiet * frame >= 12800,
               samples.count - i >= 12800 {
                cut = i - quiet * frame / 2
                voiced = 0
            }
            quiet = 0
            if power >= voiceAbove * voiceAbove * Float(frame) { voiced += 1 }
            if let cut, voiced >= 20 { return cut }
        }
        return nil
    }

    /// Up to three independently detected clauses, with speech on both sides of each pause.
    /// Bound the extra decodes and avoid a spurious language switch on leading/trailing silence.
    static func mixedRanges(in samples: [Float]) -> [Range<Int>] {
        let frame = 320
        var start = 0, speech = 0, gap = 0
        var ranges = [Range<Int>]()
        var candidate: Int?
        for i in stride(from: 0, to: samples.count - frame + 1, by: frame) {
            var energy: Float = 0
            for k in i..<(i + frame) { energy += samples[k] * samples[k] }
            if energy < mixQuietRMS * mixQuietRMS * Float(frame) {
                gap += 1
                continue
            }
            if gap >= mixPauseFrames && speech >= 20 && i - gap * frame - start >= 12800 && candidate == nil {
                candidate = i - gap * frame / 2
                speech = 0
            }
            gap = 0
            speech += 1
            if let split = candidate, speech >= 18, samples.count - split >= 12800 {
                ranges.append(start..<split)
                start = split
                candidate = nil
                if ranges.count == 2 { break }
            }
        }
        if start < samples.count { ranges.append(start..<samples.count) }
        return ranges
    }

    /// Prevents classic Whisper background noise / silence hallucinations while preserving 1-word answers like "כן" / "לא" / "да" / "yes" (B10).
    private static func filterKnownSilenceHallucinations(text: String, avgNoSpeechProb: Float, speechFrameCount: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        let hallucinationPhrases: Set<String> = [
            "תודה שצפיתם", "תודה על הצפייה", "כתוביות על ידי", "הירשמו לערוץ",
            "thank you for watching", "thanks for watching", "subtitles by",
            "субтитры сделал", "продолжение следует", "спасибо за просмотр"
        ]
        let lower = trimmed.lowercased().trimmingCharacters(in: .punctuationCharacters)
        if speechFrameCount < 15 && hallucinationPhrases.contains(where: { lower.contains($0) }) {
            return ""
        }
        if avgNoSpeechProb > 0.90 && speechFrameCount < 4 {
            return ""
        }
        return trimmed
    }
}
