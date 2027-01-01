import Foundation

public struct HotkeyBinding: Codable, Sendable, Equatable {
    /// Carbon virtual key code (e.g. kVK_Space = 49, kVK_RightOption = 61, kVK_Escape = 53)
    public var keyCode: UInt32
    /// Carbon modifier mask (optionKey = 2048, controlKey = 4096, cmdKey = 256, shiftKey = 512)
    public var carbonModifiers: UInt32
    /// True when bound to a standalone modifier key (e.g. Right Option alone without another key).
    public var isSingleModifier: Bool

    public init(keyCode: UInt32, carbonModifiers: UInt32, isSingleModifier: Bool = false) {
        self.keyCode = keyCode
        self.carbonModifiers = carbonModifiers
        self.isSingleModifier = isSingleModifier
    }

    enum CodingKeys: String, CodingKey {
        case keyCode
        case carbonModifiers
        case isSingleModifier
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.keyCode = try c.decode(UInt32.self, forKey: .keyCode)
        self.carbonModifiers = try c.decode(UInt32.self, forKey: .carbonModifiers)
        self.isSingleModifier = try c.decodeIfPresent(Bool.self, forKey: .isSingleModifier) ?? false
    }

    /// Default primary shortcut: Option + Space (⌥ + רווח)
    public static let defaultPrimary = HotkeyBinding(keyCode: 49, carbonModifiers: 2048)

    /// Default one-shot Mixed language shortcut: Control + Option + Space (⌃ + ⌥ + רווח)
    public static let defaultMixedOneShot = HotkeyBinding(keyCode: 49, carbonModifiers: 4096 | 2048)

    /// Default cancel shortcut during active dictation: Esc
    public static let defaultCancel = HotkeyBinding(keyCode: 53, carbonModifiers: 0)

    /// Default temporary mute shortcut during active dictation: Control + Option + M (⌃ + ⌥ + M)
    public static let defaultMute = HotkeyBinding(keyCode: 46, carbonModifiers: 4096 | 2048)

    /// Default recovery popover shortcut: Control + Option + V (⌃ + ⌥ + V)
    public static let defaultRecovery = HotkeyBinding(keyCode: 9, carbonModifiers: 4096 | 2048)

    /// Default manual AI Polish shortcut: Control + Option + P (⌃ + ⌥ + P)
    public static let defaultPolish = HotkeyBinding(keyCode: 35, carbonModifiers: 4096 | 2048)

    public static func isStandaloneModifierKeyCode(_ keyCode: UInt32) -> Bool {
        [54, 55, 56, 58, 59, 60, 61, 62, 63].contains(keyCode)
    }

    /// F1 to F19. These may be a global shortcut without a modifier.
    public static let functionKeyCodes: Set<UInt32> = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111,
                                                       105, 107, 113, 106, 64, 79, 80]

    /// Crisp, pure LTR keycap tokens for rendering macOS-style keyboard pills (`["⌥", "Space"]`, `["⌃", "⌥", "V"]`, `["Right ⌥"]`).
    public var keycapTokens: [String] {
        if isSingleModifier {
            return Self.singleModifierKeycaps(for: keyCode)
        }
        var parts: [String] = []
        if (carbonModifiers & 4096) != 0 { parts.append("⌃") }
        if (carbonModifiers & 2048) != 0 { parts.append("⌥") }
        if (carbonModifiers & 512) != 0  { parts.append("⇧") }
        if (carbonModifiers & 256) != 0  { parts.append("⌘") }
        parts.append(Self.compactKeyName(for: keyCode))
        return parts
    }

    /// Clean, consistent LTR shortcut label without nested parentheses (e.g. `⌥ Space`, `⌃ ⌥ Space`, `Esc`, `Right ⌥`).
    public var compactDisplay: String {
        keycapTokens.joined(separator: " ")
    }

    /// BiDi-safe isolated LTR string (`U+2066 ... U+2069`) so inline Hebrew sentences NEVER flip modifier order or parentheses.
    public var humanReadableHebrew: String {
        "\u{2066}\(compactDisplay)\u{2069}"
    }

    public static func singleModifierKeycaps(for keyCode: UInt32) -> [String] {
        switch keyCode {
        case 61: return ["Right ⌥"]
        case 58: return ["Left ⌥"]
        case 62: return ["Right ⌃"]
        case 59: return ["Left ⌃"]
        case 54: return ["Right ⌘"]
        case 55: return ["Left ⌘"]
        case 60: return ["Right ⇧"]
        case 56: return ["Left ⇧"]
        case 63: return ["🌐", "Fn"]
        default: return [compactKeyName(for: keyCode)]
        }
    }

    public static func compactKeyName(for keyCode: UInt32) -> String {
        switch keyCode {
        case 49: return "Space"
        case 36: return "Return"
        case 48: return "Tab"
        case 51: return "Delete"
        case 53: return "Esc"
        case 0: return "A"
        case 11: return "B"
        case 8: return "C"
        case 2: return "D"
        case 14: return "E"
        case 3: return "F"
        case 5: return "G"
        case 4: return "H"
        case 34: return "I"
        case 38: return "J"
        case 40: return "K"
        case 37: return "L"
        case 46: return "M"
        case 45: return "N"
        case 31: return "O"
        case 35: return "P"
        case 12: return "Q"
        case 15: return "R"
        case 1: return "S"
        case 17: return "T"
        case 32: return "U"
        case 9: return "V"
        case 13: return "W"
        case 7: return "X"
        case 16: return "Y"
        case 6: return "Z"
        case 122: return "F1"
        case 120: return "F2"
        case 99: return "F3"
        case 118: return "F4"
        case 96: return "F5"
        case 97: return "F6"
        case 98: return "F7"
        case 100: return "F8"
        case 101: return "F9"
        case 109: return "F10"
        case 103: return "F11"
        case 111: return "F12"
        case 105: return "F13"
        case 107: return "F14"
        case 113: return "F15"
        case 106: return "F16"
        case 64: return "F17"
        case 79: return "F18"
        case 80: return "F19"
        case 18: return "1"
        case 19: return "2"
        case 20: return "3"
        case 21: return "4"
        case 23: return "5"
        case 22: return "6"
        case 26: return "7"
        case 28: return "8"
        case 25: return "9"
        case 29: return "0"
        case 27: return "-"
        case 24: return "="
        case 33: return "["
        case 30: return "]"
        case 42: return "\\"
        case 41: return ";"
        case 39: return "'"
        case 43: return ","
        case 47: return "."
        case 44: return "/"
        case 50: return "`"
        case 10: return "§"
        case 123: return "←"
        case 124: return "→"
        case 125: return "↓"
        case 126: return "↑"
        case 115: return "Home"
        case 119: return "End"
        case 116: return "Page Up"
        case 121: return "Page Down"
        case 117: return "Fwd Delete"
        case 76: return "Enter"
        case 114: return "Help"
        case 71: return "Clear"
        case 82: return "Num 0"
        case 83: return "Num 1"
        case 84: return "Num 2"
        case 85: return "Num 3"
        case 86: return "Num 4"
        case 87: return "Num 5"
        case 88: return "Num 6"
        case 89: return "Num 7"
        case 91: return "Num 8"
        case 92: return "Num 9"
        case 65: return "Num ."
        case 67: return "Num *"
        case 69: return "Num +"
        case 75: return "Num /"
        case 78: return "Num -"
        case 81: return "Num ="
        default:
            if isStandaloneModifierKeyCode(keyCode) {
                return singleModifierKeycaps(for: keyCode).joined(separator: " ")
            }
            return "Key \(keyCode)"
        }
    }

}

public struct AppSettings: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var defaultLanguage: DictationLanguageMode
    public static let fullHebrewModelID = "ivrit-turbo-f16"
    public static let compactHebrewModelID = "ivrit-turbo-q8"
    public var hebrewModelID: String
    public var multilingualModelID: String
    public var interactionMode: InteractionMode
    public var primaryHotkey: HotkeyBinding
    public var mixedOneShotHotkey: HotkeyBinding
    public var cancelHotkey: HotkeyBinding
    public var muteHotkey: HotkeyBinding
    public var recoveryHotkey: HotkeyBinding
    public var polishHotkey: HotkeyBinding
    public var temporaryMuteEnabled: Bool
    public var selectedMicrophoneUID: String?
    public var noiseFilterByDeviceUID: [String: Bool]
    public var naturalPunctuationEnabled: Bool
    public var forceTrailingPeriod: Bool
    public var smartSpacingEnabled: Bool
    public var allowClipboardFallback: Bool
    public var recoveryTTLSeconds: Int
    public var keepTransientAudioForRetry: Bool
    public var clearRecoveryOnLock: Bool
    public var saveTranscriptHistory: Bool = false
    /// Keep the sound of dictations until this moment, to find the cause of a wrong text. Nil is off.
    public var recordingsUntil: Date?
    public var strictZeroRetentionAfterDelivery: Bool
    public var showLanguageInMenuBar: Bool
    public var hudPosition: HUDPosition
    public var launchAtLogin: Bool
    public var muteSystemAudioDuringRecording: Bool
    public var playSoundCuesEnabled: Bool
    public var appProfilesEnabled: Bool
    public var appProfiles: [AppProfileOverride]
    public var snippetsEnabled: Bool
    public var snippets: [SnippetEntry]
    public var polishPreferences = PolishPreferences()
    public var vocabulary = VocabularyPreferences()
    public var savedWritingStyle: PolishPreferences?
    public var duckOutput: Bool = false
    public var doubleTapPrimary: Bool = false
    public var mouseButton: Int = -1
    /// Also unload the default speech model after ten idle minutes. Off keeps it ready.
    public var unloadIdleModel: Bool = false
    /// Keep a USB interface awake for five minutes after a dictation, without using the microphone.
    public var keepInterfaceReady: Bool = true
    /// New line, new paragraph and numbered list, said on their own between pauses.
    public var voiceCommands: Bool = true
    public var aiPolishEnabled: Bool
    public var aiPolishModel: AIPolishModel
    public var whisperRolling: WhisperRollingConfig
    public var dictionary: [DictionaryEntry]

    public func keepsRecordings(now: Date = Date()) -> Bool { recordingsUntil.map { now < $0 } ?? false }

    public init(
        schemaVersion: Int = 2,
        defaultLanguage: DictationLanguageMode = .hebrew,
        hebrewModelID: String = Self.fullHebrewModelID,
        multilingualModelID: String = "whisper-turbo-q8",
        interactionMode: InteractionMode = .toggle,
        primaryHotkey: HotkeyBinding = .defaultPrimary,
        mixedOneShotHotkey: HotkeyBinding = .defaultMixedOneShot,
        cancelHotkey: HotkeyBinding = .defaultCancel,
        muteHotkey: HotkeyBinding = .defaultMute,
        recoveryHotkey: HotkeyBinding = .defaultRecovery,
        polishHotkey: HotkeyBinding = .defaultPolish,
        temporaryMuteEnabled: Bool = true,
        selectedMicrophoneUID: String? = nil,
        noiseFilterByDeviceUID: [String: Bool] = [:],
        naturalPunctuationEnabled: Bool = true,
        forceTrailingPeriod: Bool = false,
        smartSpacingEnabled: Bool = true,
        allowClipboardFallback: Bool = true,
        recoveryTTLSeconds: Int = 120,
        keepTransientAudioForRetry: Bool = false,
        clearRecoveryOnLock: Bool = true,
        strictZeroRetentionAfterDelivery: Bool = false,
        showLanguageInMenuBar: Bool = false,
        hudPosition: HUDPosition = .bottomCenter,
        launchAtLogin: Bool = false,
        muteSystemAudioDuringRecording: Bool = true,
        playSoundCuesEnabled: Bool = true,
        appProfilesEnabled: Bool = false,
        appProfiles: [AppProfileOverride] = [],
        snippetsEnabled: Bool = false,
        snippets: [SnippetEntry] = [],
        aiPolishEnabled: Bool = true,
        aiPolishModel: AIPolishModel = .dictaLMFastHebrew,
        whisperRolling: WhisperRollingConfig = WhisperRollingConfig(),
        dictionary: [DictionaryEntry] = Self.defaultDictionary
    ) {
        self.schemaVersion = schemaVersion
        self.defaultLanguage = defaultLanguage
        self.hebrewModelID = hebrewModelID
        self.multilingualModelID = multilingualModelID
        self.interactionMode = interactionMode
        self.primaryHotkey = primaryHotkey
        self.mixedOneShotHotkey = mixedOneShotHotkey
        self.cancelHotkey = cancelHotkey
        self.muteHotkey = muteHotkey
        self.recoveryHotkey = recoveryHotkey
        self.polishHotkey = polishHotkey
        self.temporaryMuteEnabled = temporaryMuteEnabled
        self.selectedMicrophoneUID = selectedMicrophoneUID
        self.noiseFilterByDeviceUID = noiseFilterByDeviceUID
        self.naturalPunctuationEnabled = naturalPunctuationEnabled
        self.forceTrailingPeriod = forceTrailingPeriod
        self.smartSpacingEnabled = smartSpacingEnabled
        self.allowClipboardFallback = allowClipboardFallback
        self.recoveryTTLSeconds = recoveryTTLSeconds
        self.keepTransientAudioForRetry = keepTransientAudioForRetry
        self.clearRecoveryOnLock = clearRecoveryOnLock
        self.strictZeroRetentionAfterDelivery = strictZeroRetentionAfterDelivery
        self.showLanguageInMenuBar = showLanguageInMenuBar
        self.hudPosition = hudPosition
        self.launchAtLogin = launchAtLogin
        self.muteSystemAudioDuringRecording = muteSystemAudioDuringRecording
        self.playSoundCuesEnabled = playSoundCuesEnabled
        self.appProfilesEnabled = appProfilesEnabled
        self.appProfiles = appProfiles
        self.snippetsEnabled = snippetsEnabled
        self.snippets = snippets
        self.aiPolishEnabled = aiPolishEnabled
        self.aiPolishModel = aiPolishModel
        self.whisperRolling = whisperRolling
        self.dictionary = dictionary
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion
        case defaultLanguage
        case hebrewModelID
        case multilingualModelID
        case interactionMode
        case primaryHotkey
        case mixedOneShotHotkey
        case cancelHotkey
        case muteHotkey
        case recoveryHotkey
        case polishHotkey
        case temporaryMuteEnabled
        case selectedMicrophoneUID
        case noiseFilterByDeviceUID
        case naturalPunctuationEnabled
        case forceTrailingPeriod
        case smartSpacingEnabled
        case allowClipboardFallback
        case recoveryTTLSeconds
        case keepTransientAudioForRetry
        case clearRecoveryOnLock
        case saveTranscriptHistory
        case strictZeroRetentionAfterDelivery
        case showLanguageInMenuBar
        case hudPosition
        case launchAtLogin
        case muteSystemAudioDuringRecording
        case playSoundCuesEnabled
        case appProfilesEnabled
        case appProfiles
        case snippetsEnabled
        case snippets
        case polishPreferences, vocabulary, savedWritingStyle
        case duckOutput
        case doubleTapPrimary
        case mouseButton, unloadIdleModel, voiceCommands, keepInterfaceReady, recordingsUntil
        case aiPolishEnabled
        case aiPolishModel
        case whisperRolling
        case dictionary
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 2
        self.defaultLanguage = try c.decodeIfPresent(DictationLanguageMode.self, forKey: .defaultLanguage) ?? .hebrew
        self.hebrewModelID = try c.decodeIfPresent(String.self, forKey: .hebrewModelID) ?? Self.fullHebrewModelID
        self.multilingualModelID = try c.decodeIfPresent(String.self, forKey: .multilingualModelID) ?? "whisper-turbo-q8"
        self.interactionMode = try c.decodeIfPresent(InteractionMode.self, forKey: .interactionMode) ?? .toggle
        self.primaryHotkey = try c.decodeIfPresent(HotkeyBinding.self, forKey: .primaryHotkey) ?? .defaultPrimary
        self.mixedOneShotHotkey = try c.decodeIfPresent(HotkeyBinding.self, forKey: .mixedOneShotHotkey) ?? .defaultMixedOneShot
        self.cancelHotkey = try c.decodeIfPresent(HotkeyBinding.self, forKey: .cancelHotkey) ?? .defaultCancel
        self.muteHotkey = try c.decodeIfPresent(HotkeyBinding.self, forKey: .muteHotkey) ?? .defaultMute
        self.recoveryHotkey = try c.decodeIfPresent(HotkeyBinding.self, forKey: .recoveryHotkey) ?? .defaultRecovery
        self.polishHotkey = try c.decodeIfPresent(HotkeyBinding.self, forKey: .polishHotkey) ?? .defaultPolish
        self.temporaryMuteEnabled = try c.decodeIfPresent(Bool.self, forKey: .temporaryMuteEnabled) ?? true
        self.selectedMicrophoneUID = try c.decodeIfPresent(String.self, forKey: .selectedMicrophoneUID)
        self.noiseFilterByDeviceUID = try c.decodeIfPresent([String: Bool].self, forKey: .noiseFilterByDeviceUID) ?? [:]
        self.naturalPunctuationEnabled = try c.decodeIfPresent(Bool.self, forKey: .naturalPunctuationEnabled) ?? true
        self.forceTrailingPeriod = try c.decodeIfPresent(Bool.self, forKey: .forceTrailingPeriod) ?? false
        self.smartSpacingEnabled = try c.decodeIfPresent(Bool.self, forKey: .smartSpacingEnabled) ?? true
        self.allowClipboardFallback = try c.decodeIfPresent(Bool.self, forKey: .allowClipboardFallback) ?? true
        self.recoveryTTLSeconds = try c.decodeIfPresent(Int.self, forKey: .recoveryTTLSeconds) ?? 120
        self.keepTransientAudioForRetry = try c.decodeIfPresent(Bool.self, forKey: .keepTransientAudioForRetry) ?? false
        self.clearRecoveryOnLock = try c.decodeIfPresent(Bool.self, forKey: .clearRecoveryOnLock) ?? true
        self.saveTranscriptHistory = try c.decodeIfPresent(Bool.self, forKey: .saveTranscriptHistory) ?? false
        self.strictZeroRetentionAfterDelivery = try c.decodeIfPresent(Bool.self, forKey: .strictZeroRetentionAfterDelivery) ?? false
        self.showLanguageInMenuBar = try c.decodeIfPresent(Bool.self, forKey: .showLanguageInMenuBar) ?? false
        self.hudPosition = try c.decodeIfPresent(HUDPosition.self, forKey: .hudPosition) ?? .bottomCenter
        self.launchAtLogin = try c.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? false
        self.muteSystemAudioDuringRecording = try c.decodeIfPresent(Bool.self, forKey: .muteSystemAudioDuringRecording) ?? true
        self.playSoundCuesEnabled = try c.decodeIfPresent(Bool.self, forKey: .playSoundCuesEnabled) ?? true
        self.appProfilesEnabled = try c.decodeIfPresent(Bool.self, forKey: .appProfilesEnabled) ?? false
        self.appProfiles = try c.decodeIfPresent([AppProfileOverride].self, forKey: .appProfiles) ?? []
        self.snippetsEnabled = try c.decodeIfPresent(Bool.self, forKey: .snippetsEnabled) ?? false
        self.snippets = try c.decodeIfPresent([SnippetEntry].self, forKey: .snippets) ?? []
        self.vocabulary = (try? c.decode(VocabularyPreferences.self, forKey: .vocabulary)) ?? .init()
        self.savedWritingStyle = try? c.decode(PolishPreferences.self, forKey: .savedWritingStyle)
        self.polishPreferences = (try? c.decode(PolishPreferences.self, forKey: .polishPreferences)) ?? .init()
        self.duckOutput = try c.decodeIfPresent(Bool.self, forKey: .duckOutput) ?? false
        self.doubleTapPrimary = try c.decodeIfPresent(Bool.self, forKey: .doubleTapPrimary) ?? false
        self.unloadIdleModel = (try? c.decode(Bool.self, forKey: .unloadIdleModel)) ?? false
        self.recordingsUntil = try? c.decode(Date.self, forKey: .recordingsUntil)
        self.keepInterfaceReady = (try? c.decode(Bool.self, forKey: .keepInterfaceReady)) ?? true
        self.voiceCommands = (try? c.decode(Bool.self, forKey: .voiceCommands)) ?? true
        self.mouseButton = try c.decodeIfPresent(Int.self, forKey: .mouseButton) ?? -1
        self.aiPolishEnabled = try c.decodeIfPresent(Bool.self, forKey: .aiPolishEnabled) ?? true
        self.aiPolishModel = try c.decodeIfPresent(AIPolishModel.self, forKey: .aiPolishModel) ?? .dictaLMFastHebrew
        self.whisperRolling = try c.decodeIfPresent(WhisperRollingConfig.self, forKey: .whisperRolling) ?? WhisperRollingConfig()
        self.dictionary = try c.decodeIfPresent([DictionaryEntry].self, forKey: .dictionary) ?? Self.defaultDictionary
    }

    public static let defaultDictionary: [DictionaryEntry] = [
        DictionaryEntry(spokenForms: ["גיט האב", "גית האב", "גיטהאב", "гитхаб"], writtenForm: "GitHub", allowHebrewPrefixes: true),
        DictionaryEntry(spokenForms: ["סופר וויספר"], writtenForm: "Superwhisper", allowHebrewPrefixes: true),
        DictionaryEntry(spokenForms: ["זום"], writtenForm: "Zoom", isPromptHintOnly: true, allowHebrewPrefixes: true)
    ]

    public func modelID(for language: DictationLanguageMode) -> String {
        switch language {
        case .hebrew:
            return hebrewModelID
        case .russian, .english, .mixed:
            return multilingualModelID
        }
    }

    public static let systemDefaultDeviceKey = "__system__"

    public func isNoiseFilterEnabled(forDeviceUID uid: String?) -> Bool {
        let key = (uid?.isEmpty == false) ? uid! : Self.systemDefaultDeviceKey
        return noiseFilterByDeviceUID[key] ?? false
    }

    public mutating func setNoiseFilterEnabled(_ enabled: Bool, forDeviceUID uid: String?) {
        let key = (uid?.isEmpty == false) ? uid! : Self.systemDefaultDeviceKey
        noiseFilterByDeviceUID[key] = enabled
    }
}

public final class SettingsStore: @unchecked Sendable {
    public static let appSupportFolderName = "local.justdaber.JustDaber"

    private let lock = NSLock()
    private let settingsURL: URL
    private var currentSettings: AppSettings

    public static var defaultAppSupportDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent(appSupportFolderName, isDirectory: true)
    }

    public static var defaultModelsDirectory: URL {
        defaultAppSupportDirectory.appendingPathComponent("Models", isDirectory: true)
    }

    public init(directory: URL = SettingsStore.defaultAppSupportDirectory) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.settingsURL = directory.appendingPathComponent("settings.json")
        if let data = try? Data(contentsOf: settingsURL),
           let decoded = try? JSONDecoder().decode(AppSettings.self, from: data) {
            self.currentSettings = Self.sanitizeImportedSettings(decoded)
        } else {
            // Unreadable settings still hold the user's dictionary, so keep them before writing defaults.
            if FileManager.default.fileExists(atPath: settingsURL.path) {
                let aside = directory.appendingPathComponent("settings-damaged.json")
                try? FileManager.default.removeItem(at: aside)
                try? FileManager.default.moveItem(at: settingsURL, to: aside)
            }
            self.currentSettings = AppSettings()
            saveLocked()
        }
    }

    public var settings: AppSettings {
        lock.lock()
        defer { lock.unlock() }
        return currentSettings
    }

    public func update(_ mutate: (inout AppSettings) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        var copy = currentSettings
        mutate(&copy)
        currentSettings = Self.sanitizeImportedSettings(copy)
        saveLocked()
    }

    private static func sanitizeImportedSettings(_ input: AppSettings) -> AppSettings {
        var clean = input
        clean.recoveryTTLSeconds = max(0, min(600, clean.recoveryTTLSeconds))
        return clean
    }

    private func saveLocked() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(currentSettings) {
            try? data.write(to: settingsURL, options: .atomic)
        }
    }
}
