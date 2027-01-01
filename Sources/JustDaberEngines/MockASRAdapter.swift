import Foundation
import JustDaberCore

/// Programmable mock engine for deterministic race, cancellation, and fault-injection testing (§12, §16 B01–B16).
public actor MockASRAdapter: ASRAdapter {
    public nonisolated let capabilities = ASRCapabilities(
        engine: .mock,
        supportsStreaming: true,
        supportsAutoLanguage: true,
        supportsInitialPrompt: true,
        supportedLanguages: Set(DictationLanguageMode.allCases)
    )

    public var scriptedText: String
    public var simulatedFinishDelayMs: UInt64
    private var currentModel: ModelDescriptor?
    private var warmed: Bool = false
    private var activeSession: SessionID?
    private var cancelledSessions: Set<SessionID> = []
    private var receivedSamples: Int64 = 0
    private var sawSpeech: Bool = false
    private var voiceCommands = false

    public init(scriptedText: String = "בדיקה", simulatedFinishDelayMs: UInt64 = 10) {
        self.scriptedText = scriptedText
        self.simulatedFinishDelayMs = simulatedFinishDelayMs
    }

    public func setScriptedOutput(text: String, delayMs: UInt64 = 10) {
        self.scriptedText = text
        self.simulatedFinishDelayMs = delayMs
    }

    public var loadedModel: ModelDescriptor? { currentModel }
    public var isWarm: Bool { warmed }

    public func validate(_ descriptor: ModelDescriptor) async throws -> ModelDescriptor {
        descriptor
    }

    public func load(_ model: ModelDescriptor) async throws {
        currentModel = model
    }

    public func warmUp() async throws {
        warmed = true
    }

    public func begin(_ session: SessionID, options: DecodeOptions) async throws {
        activeSession = session
        voiceCommands = options.voiceCommands
        receivedSamples = 0
        sawSpeech = false
    }

    public func consume(_ chunk: AudioChunk, session: SessionID) async throws -> PartialResult? {
        guard activeSession == session, !cancelledSessions.contains(session) else { return nil }
        receivedSamples = max(receivedSamples, chunk.endSample)
        if chunk.isSpeechFrame { sawSpeech = true }
        return PartialResult(sessionID: session, stablePrefix: "", tentativeTail: scriptedText, processedEndSample: chunk.endSample)
    }

    public func finish(_ session: SessionID, endSample: Int64) async throws -> ASRResult {
        if simulatedFinishDelayMs > 0 {
            try? await Task.sleep(nanoseconds: simulatedFinishDelayMs * 1_000_000)
        }
        guard activeSession == session, !cancelledSessions.contains(session) else {
            return ASRResult(sessionID: session, rawText: "", coveredEndSample: endSample, detectedLanguage: "he", hadSpeechActivity: false, decodeDurationMs: Double(simulatedFinishDelayMs))
        }
        activeSession = nil
        var result = ASRResult(
            sessionID: session,
            rawText: sawSpeech ? VoiceCommands.strip(scriptedText) : "",
            coveredEndSample: max(endSample, receivedSamples),
            detectedLanguage: "he",
            hadSpeechActivity: sawSpeech,
            decodeDurationMs: Double(simulatedFinishDelayMs)
        )
        if voiceCommands, sawSpeech, scriptedText != result.rawText { result.markedText = scriptedText }
        return result
    }

    public func cancel(sessionID: SessionID) async {
        cancelledSessions.insert(sessionID)
        if activeSession == sessionID {
            activeSession = nil
        }
    }

    public func unload() async {
        currentModel = nil
        warmed = false
        activeSession = nil
    }
}
