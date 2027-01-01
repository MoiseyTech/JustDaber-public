import Foundation
import Darwin

/// Monotonic clock protocol for deterministic testing and accurate sub-millisecond timing (§11.1, §12).
public protocol MonotonicClockProtocol: Sendable {
    func nowMilliseconds() -> Double
}

public struct SystemMonotonicClock: MonotonicClockProtocol {
    private static let timebaseInfo: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    public init() {}

    public func nowMilliseconds() -> Double {
        let ticks = mach_continuous_time()
        let nanos = Double(ticks) * Double(Self.timebaseInfo.numer) / Double(Self.timebaseInfo.denom)
        return nanos / 1_000_000.0
    }
}

public typealias SessionID = UUID

public enum DictationLanguageMode: String, Codable, CaseIterable, Sendable, Identifiable {
    case hebrew = "he"
    case russian = "ru"
    case english = "en"
    case mixed = "auto"

    public var id: String { rawValue }

    public var displayNameHebrew: String {
        switch self {
        case .hebrew: return "עברית"
        case .russian: return "רוסית (Русский)"
        case .english: return "אנגלית (English)"
        case .mixed: return "מעורב (עברית + רוסית + אנגלית)"
        }
    }

    public var displayNameEnglish: String {
        switch self {
        case .hebrew: return "Hebrew (עברית)"
        case .russian: return "Russian (Русский)"
        case .english: return "English"
        case .mixed: return "Mixed (HE + RU + EN)"
        }
    }

    public var englishShortBadge: String {
        switch self {
        case .hebrew: return "HE"
        case .russian: return "RU"
        case .english: return "EN"
        case .mixed: return "Mix"
        }
    }

    public var compactHUDBadge: String {
        switch self {
        case .hebrew: return "עב"
        case .russian: return "RU"
        case .english: return "EN"
        case .mixed: return "מעורב"
        }
    }

    public var whisperLanguageCode: String {
        rawValue
    }
}

public enum InteractionMode: String, Codable, CaseIterable, Sendable {
    case toggle = "toggle"
    case holdToTalk = "hold"

    public var displayNameHebrew: String {
        switch self {
        case .toggle: return "לחיצה להתחלה ולחיצה לסיום"
        case .holdToTalk: return "החזקה לדיבור ושחרור לסיום"
        }
    }
}

public enum EngineFamily: String, Codable, Sendable {
    case whisperCpp = "whisper.cpp"
    case sherpaOnnxZipformer2 = "sherpa-onnx-zipformer2"
    case mock = "mock"
}

public struct ASRCapabilities: Sendable, Equatable {
    public let engine: EngineFamily
    public let supportsStreaming: Bool
    public let supportsAutoLanguage: Bool
    public let supportsInitialPrompt: Bool
    public let supportedLanguages: Set<DictationLanguageMode>

    public init(
        engine: EngineFamily,
        supportsStreaming: Bool,
        supportsAutoLanguage: Bool,
        supportsInitialPrompt: Bool,
        supportedLanguages: Set<DictationLanguageMode>
    ) {
        self.engine = engine
        self.supportsStreaming = supportsStreaming
        self.supportsAutoLanguage = supportsAutoLanguage
        self.supportsInitialPrompt = supportsInitialPrompt
        self.supportedLanguages = supportedLanguages
    }
}

public struct ModelFileSpec: Codable, Sendable, Equatable {
    public let relativePath: String
    public let expectedBytes: Int64?
    public let expectedSHA256: String?

    public init(relativePath: String, expectedBytes: Int64? = nil, expectedSHA256: String? = nil) {
        self.relativePath = relativePath
        self.expectedBytes = expectedBytes
        self.expectedSHA256 = expectedSHA256
    }
}

public struct ModelDescriptor: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let displayNameHebrew: String
    public let version: String
    public let engine: EngineFamily
    public let architecture: String
    public let files: [ModelFileSpec]
    public let sourceURL: String
    public let license: String
    public let supportedLanguages: [DictationLanguageMode]
    public let quantization: String
    public let sampleRate: Int
    public let isVerifiedSource: Bool
    public let folderPath: String

    public init(
        id: String,
        displayNameHebrew: String,
        version: String,
        engine: EngineFamily,
        architecture: String,
        files: [ModelFileSpec],
        sourceURL: String,
        license: String,
        supportedLanguages: [DictationLanguageMode],
        quantization: String,
        sampleRate: Int = 16000,
        isVerifiedSource: Bool,
        folderPath: String
    ) {
        self.id = id
        self.displayNameHebrew = displayNameHebrew
        self.version = version
        self.engine = engine
        self.architecture = architecture
        self.files = files
        self.sourceURL = sourceURL
        self.license = license
        self.supportedLanguages = supportedLanguages
        self.quantization = quantization
        self.sampleRate = sampleRate
        self.isVerifiedSource = isVerifiedSource
        self.folderPath = folderPath
    }
}

public struct AudioChunk: Sendable {
    public let sessionID: SessionID
    public let sequenceNumber: Int64
    /// Half-open sample range [startSample, endSample) at 16 kHz.
    public let startSample: Int64
    public let endSample: Int64
    public let samples: [Float]
    public let rmsEnergy: Float
    public let isSpeechFrame: Bool

    public init(
        sessionID: SessionID,
        sequenceNumber: Int64,
        startSample: Int64,
        samples: [Float],
        rmsEnergy: Float,
        isSpeechFrame: Bool
    ) {
        self.sessionID = sessionID
        self.sequenceNumber = sequenceNumber
        self.startSample = startSample
        self.endSample = startSample + Int64(samples.count)
        self.samples = samples
        self.rmsEnergy = rmsEnergy
        self.isSpeechFrame = isSpeechFrame
    }
}

public struct PartialResult: Sendable, Equatable {
    public let sessionID: SessionID
    public let stablePrefix: String
    public let tentativeTail: String
    public let processedEndSample: Int64

    public init(sessionID: SessionID, stablePrefix: String, tentativeTail: String, processedEndSample: Int64) {
        self.sessionID = sessionID
        self.stablePrefix = stablePrefix
        self.tentativeTail = tentativeTail
        self.processedEndSample = processedEndSample
    }
}

public struct ASRResult: Sendable, Equatable {
    public let sessionID: SessionID
    public let rawText: String
    public let coveredEndSample: Int64
    public let detectedLanguage: String?
    public let hadSpeechActivity: Bool
    public let decodeDurationMs: Double
    public let draftLagAtStopMs: Double
    /// `rawText` with `VoiceCommands.mark` before each confirmed command. Nil when there is none.
    public var markedText: String?

    public init(
        sessionID: SessionID,
        rawText: String,
        coveredEndSample: Int64,
        detectedLanguage: String?,
        hadSpeechActivity: Bool,
        decodeDurationMs: Double,
        draftLagAtStopMs: Double = 0
    ) {
        self.sessionID = sessionID
        self.rawText = rawText
        self.coveredEndSample = coveredEndSample
        self.detectedLanguage = detectedLanguage
        self.hadSpeechActivity = hadSpeechActivity
        self.decodeDurationMs = decodeDurationMs
        self.draftLagAtStopMs = draftLagAtStopMs
    }
}

public struct WhisperRollingConfig: Codable, Sendable, Equatable {
    public var firstDraftMs: Int
    public var intervalMs: Int
    public var pauseMs: Int
    public var windowMs: Int
    public var overlapMs: Int
    public var unstableTailMs: Int

    public init(
        firstDraftMs: Int = 1200,
        intervalMs: Int = 600,
        pauseMs: Int = 300,
        windowMs: Int = 4000,
        overlapMs: Int = 400,
        unstableTailMs: Int = 600
    ) {
        self.firstDraftMs = firstDraftMs
        self.intervalMs = intervalMs
        self.pauseMs = pauseMs
        self.windowMs = windowMs
        self.overlapMs = overlapMs
        self.unstableTailMs = unstableTailMs
    }
}

/// A name or study term with the Hebrew spellings of how it sounds.
public struct SpokenTerm: Sendable, Equatable {
    public let written: String
    public let sounds: [String]

    public init(written: String, sounds: [String]) {
        self.written = written
        self.sounds = sounds
    }
}

public struct DecodeOptions: Sendable, Equatable {
    public let language: DictationLanguageMode
    public let translate: Bool
    public let useBeamSearch: Bool
    public let promptHints: [String]
    public let rollingConfig: WhisperRollingConfig
    public let enableBackgroundRolling: Bool
    public var voiceCommands = false
    /// Words to check against the sound when something close to them was written. Empty turns the check off.
    public var checkedTerms: [SpokenTerm] = []
    /// Spoken forms of personal rules. The check never touches them.
    public var protectedWords: [String] = []

    public init(
        language: DictationLanguageMode,
        translate: Bool = false,
        useBeamSearch: Bool = false,
        promptHints: [String] = [],
        rollingConfig: WhisperRollingConfig = WhisperRollingConfig(),
        enableBackgroundRolling: Bool = true
    ) {
        self.language = language
        self.translate = translate
        self.useBeamSearch = useBeamSearch
        self.promptHints = promptHints
        self.rollingConfig = rollingConfig
        self.enableBackgroundRolling = enableBackgroundRolling
    }
}

public struct DictionaryEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var spokenForms: [String]
    public var writtenForm: String
    public var isPromptHintOnly: Bool
    public var allowHebrewPrefixes: Bool
    public var isEnabled: Bool

    public init(
        id: UUID = UUID(),
        spokenForms: [String],
        writtenForm: String,
        isPromptHintOnly: Bool = false,
        allowHebrewPrefixes: Bool = true,
        isEnabled: Bool = true
    ) {
        self.id = id
        self.spokenForms = spokenForms
        self.writtenForm = writtenForm
        self.isPromptHintOnly = isPromptHintOnly
        self.allowHebrewPrefixes = allowHebrewPrefixes
        self.isEnabled = isEnabled
    }

    enum CodingKeys: String, CodingKey {
        case id
        case spokenForms
        case writtenForm
        case isPromptHintOnly
        case allowHebrewPrefixes
        case isEnabled
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        self.spokenForms = try c.decode([String].self, forKey: .spokenForms)
        self.writtenForm = try c.decode(String.self, forKey: .writtenForm)
        self.isPromptHintOnly = try c.decodeIfPresent(Bool.self, forKey: .isPromptHintOnly) ?? false
        self.allowHebrewPrefixes = try c.decodeIfPresent(Bool.self, forKey: .allowHebrewPrefixes) ?? true
        self.isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
    }
}

public enum AIPolishMode: String, Codable, CaseIterable, Sendable, Identifiable {
    case quickClean = "quick_clean"
    case formatMessage = "format_message"
    case smartCheck = "smart_check"

    public static var polishModes: [Self] { [.quickClean, .formatMessage] }

    public var id: String { rawValue }

    public var displayNameEnglish: String {
        switch self {
        case .quickClean: return "Quick Clean"
        case .formatMessage: return "Format Message / Email"
        case .smartCheck: return "Smart Check"
        }
    }

}

public enum AIPolishModel: String, Codable, CaseIterable, Sendable, Identifiable {
    case dictaLMFastHebrew = "dictalm-3.0-1.7b-q4km"
    case qwen3Multilingual = "qwen3-4b-q4km"

    public var id: String { rawValue }

    public var displayNameEnglish: String {
        switch self {
        case .dictaLMFastHebrew: return "DictaLM 3.0 1.7B (Fast Hebrew)"
        case .qwen3Multilingual: return "Qwen3 4B (Multilingual)"
        }
    }

    public var relativeModelPath: String {
        switch self {
        case .dictaLMFastHebrew: return "dictalm-3.0-1.7b-q4km/dictalm-1.7b-q4km.gguf"
        case .qwen3Multilingual: return "qwen3-4b-q4km/Qwen3-4B-Q4_K_M.gguf"
        }
    }
}

public enum HUDPosition: String, Codable, CaseIterable, Sendable, Identifiable {
    case bottomCenter = "bottom"
    case topCenter = "top"

    public var id: String { rawValue }

    public var displayNameEnglish: String {
        switch self {
        case .bottomCenter: return "Bottom Center (above Dock)"
        case .topCenter: return "Top Center"
        }
    }
}

public enum HUDWaveformNormalizer {
    public static let barCount = 17
    public static let rest = 0.18
    public static let restingBars: [Double] = Array(repeating: rest, count: barCount)

    /// Converts incoming 16kHz RMS energy into a 17-bar history of the voice, newest last (`0.18 ... 1.0`).
    /// When `isMuted` is true, immediately flattens bars to resting height so user sees zero audio is being ingested.
    public static func nextBars(previous: [Double], rms: Float, isMuted: Bool) -> [Double] {
        if isMuted {
            return restingBars
        }
        var bars = previous.count == barCount ? previous : restingBars
        // Perceptual log-like boost so normal conversational speech (RMS ~0.015–0.12) moves the wave clearly
        let boosted = min(1.0, max(0.0, Double(rms) * 9.5))
        let shaped = rest + (1 - rest) * pow(boosted, 0.72)
        bars.removeFirst()
        bars.append(min(1.0, max(rest, shaped)))
        return bars
    }
}

public enum TrailingPeriodPolicy: String, Codable, CaseIterable, Sendable {
    case keepDefault = "default"
    case stripOnShortMessage = "stripShort"
    case forcePeriod = "force"

    public var displayNameHebrew: String {
        switch self {
        case .keepDefault: return "רגיל (לפי פיסוק המנוע)"
        case .stripOnShortMessage: return "בלי נקודה בסוף הודעה קצרה (לצ׳אט)"
        case .forcePeriod: return "הוסף נקודה בסוף משפט (למייל/מסמך)"
        }
    }

    public var displayNameEnglish: String {
        switch self {
        case .keepDefault: return "Default (engine punctuation)"
        case .stripOnShortMessage: return "No period on short messages (Chat)"
        case .forcePeriod: return "Always add trailing period (Email / Docs)"
        }
    }
}

public struct AppProfileOverride: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var bundleID: String
    public var appDisplayName: String
    public var languageOverride: DictationLanguageMode?
    public var trailingPeriodPolicy: TrailingPeriodPolicy
    public var disablePunctuationCleanup: Bool
    public var isEnabled: Bool

    public init(
        id: UUID = UUID(),
        bundleID: String,
        appDisplayName: String,
        languageOverride: DictationLanguageMode? = nil,
        trailingPeriodPolicy: TrailingPeriodPolicy = .stripOnShortMessage,
        disablePunctuationCleanup: Bool = false,
        isEnabled: Bool = true
    ) {
        self.id = id
        self.bundleID = bundleID
        self.appDisplayName = appDisplayName
        self.languageOverride = languageOverride
        self.trailingPeriodPolicy = trailingPeriodPolicy
        self.disablePunctuationCleanup = disablePunctuationCleanup
        self.isEnabled = isEnabled
    }
}

public struct SnippetEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var triggerPhrase: String
    public var expansionText: String
    public var isEnabled: Bool

    public init(
        id: UUID = UUID(),
        triggerPhrase: String,
        expansionText: String,
        isEnabled: Bool = true
    ) {
        self.id = id
        self.triggerPhrase = triggerPhrase
        self.expansionText = expansionText
        self.isEnabled = isEnabled
    }
}

public enum DeliveryStatus: String, Codable, Sendable, Equatable {
    case verified
    case unverified
    case blocked
    case notAttempted
    case failed
}

public enum DeliveryBlockReason: String, Codable, Sendable, Equatable {
    case accessibilityPermissionMissing
    case postEventPermissionMissing
    case securePasswordField
    case focusChangedDuringDictation
    case noActiveTargetApp
    case pasteEventFailed
    case pasteVerificationFailed
    case sessionCancelled
    case screenLocked
    case emptySpeech
    case recognitionLoop
}

public struct DeliveryOutcome: Sendable, Equatable {
    public let status: DeliveryStatus
    public let blockReason: DeliveryBlockReason?
    public let usedClipboard: Bool
    public let deliveryDurationMs: Double

    public init(
        status: DeliveryStatus,
        blockReason: DeliveryBlockReason? = nil,
        usedClipboard: Bool = false,
        deliveryDurationMs: Double = 0
    ) {
        self.status = status
        self.blockReason = blockReason
        self.usedClipboard = usedClipboard
        self.deliveryDurationMs = deliveryDurationMs
    }
}

/// Session lifecycle states per §15.1.
public enum SessionPhase: Equatable, Sendable {
    case idle
    case starting(SessionID, DictationLanguageMode)
    case recording(SessionID, DictationLanguageMode, isModelWarming: Bool)
    case finalizing(SessionID, DictationLanguageMode)
    case delivering(SessionID, DictationLanguageMode)
}

/// Strictly non-personal timing telemetry per §11.1 & §15.3 (zero audio, zero transcript text, zero app titles).
public struct SessionMetricRecord: Codable, Sendable, Equatable {
    public let sessionID: UUID
    public let languageMode: String
    public let modelID: String
    public let isWarm: Bool
    public let audioDurationMs: Double
    public let startToFirstSampleMs: Double
    public let stopDrainMs: Double
    public let finalDecodeMs: Double
    public let textProcessMs: Double
    public let deliveryMs: Double
    public let stopToRequestMs: Double
    public let stopToDoneMs: Double
    public let draftLagAtStopMs: Double
    public let deliveryStatus: String
    public let hadCaptureGap: Bool

    public init(
        sessionID: UUID,
        languageMode: String,
        modelID: String,
        isWarm: Bool,
        audioDurationMs: Double,
        startToFirstSampleMs: Double,
        stopDrainMs: Double,
        finalDecodeMs: Double,
        textProcessMs: Double,
        deliveryMs: Double,
        stopToRequestMs: Double,
        stopToDoneMs: Double,
        draftLagAtStopMs: Double,
        deliveryStatus: String,
        hadCaptureGap: Bool
    ) {
        self.sessionID = sessionID
        self.languageMode = languageMode
        self.modelID = modelID
        self.isWarm = isWarm
        self.audioDurationMs = audioDurationMs
        self.startToFirstSampleMs = startToFirstSampleMs
        self.stopDrainMs = stopDrainMs
        self.finalDecodeMs = finalDecodeMs
        self.textProcessMs = textProcessMs
        self.deliveryMs = deliveryMs
        self.stopToRequestMs = stopToRequestMs
        self.stopToDoneMs = stopToDoneMs
        self.draftLagAtStopMs = draftLagAtStopMs
        self.deliveryStatus = deliveryStatus
        self.hadCaptureGap = hadCaptureGap
    }
}
