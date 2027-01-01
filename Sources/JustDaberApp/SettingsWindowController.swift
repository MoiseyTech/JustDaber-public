import SwiftUI
import AppKit
import UniformTypeIdentifiers
import Carbon
import AVFoundation
import JustDaberCore
import JustDaberAudio
import JustDaberProcessing
import JustDaberEngines
import JustDaberDelivery

public enum SettingsSidebarSection: String, CaseIterable, Identifiable {
    case general
    case keybinds
    case audio
    case text
    case dictionary
    case polish
    case models
    case snippets
    case apps
    case privacy

    public var id: String { rawValue }

    static let groups: [(title: String?, sections: [Self])] = [
        (nil, [.general, .keybinds, .audio, .text, .dictionary]),
        ("Advanced", [.polish, .models, .snippets, .apps, .privacy])
    ]

    public var title: String {
        switch self {
        case .general: return "General"
        case .keybinds: return "Shortcuts"
        case .audio: return "Audio"
        case .text: return "Text"
        case .dictionary: return "Dictionary"
        case .snippets: return "Snippets"
        case .apps: return "App Profiles"
        case .polish: return "Polish"
        case .models: return "Models"
        case .privacy: return "Privacy"
        }
    }

    public var symbolName: String {
        switch self {
        case .general: return "gearshape"
        case .keybinds: return "command"
        case .audio: return "mic"
        case .text: return "text.alignleft"
        case .dictionary: return "character.book.closed"
        case .snippets: return "text.badge.plus"
        case .apps: return "square.grid.2x2"
        case .polish: return "wand.and.stars"
        case .models: return "cpu"
        case .privacy: return "hand.raised"
        }
    }
}

extension SettingsSidebarSection {
    private static let inOrder = groups.flatMap(\.sections)

    /// The neighbour in the sidebar, or itself at either end.
    func next(by step: Int) -> Self {
        let order = Self.inOrder
        return order[min(max((order.firstIndex(of: self) ?? 0) + step, 0), order.count - 1)]
    }

    /// The next page whose name starts with the typed letter, round the end.
    func next(startingWith letter: String) -> Self? {
        let order = Self.inOrder, here = order.firstIndex(of: self) ?? 0
        return (1...order.count).map { order[(here + $0) % order.count] }.first { $0.title.lowercased().hasPrefix(letter.lowercased()) }
    }
}

@MainActor
public final class SettingsViewModel: ObservableObject {
    public enum RecordingSlot: Equatable, CaseIterable {
        case primary
        case mixed
        case mute
        case cancel
        case recovery
        case polish

        var title: String {
            switch self {
            case .primary: return "Dictate"
            case .mixed: return "Dictate in Mix"
            case .mute: return "Mute"
            case .cancel: return "Cancel"
            case .recovery: return "Last dictation"
            case .polish: return "Polish"
            }
        }

        var standard: HotkeyBinding {
            switch self {
            case .primary: return .defaultPrimary
            case .mixed: return .defaultMixedOneShot
            case .mute: return .defaultMute
            case .cancel: return .defaultCancel
            case .recovery: return .defaultRecovery
            case .polish: return .defaultPolish
            }
        }

        var setting: WritableKeyPath<AppSettings, HotkeyBinding> {
            switch self {
            case .primary: return \.primaryHotkey
            case .mixed: return \.mixedOneShotHotkey
            case .mute: return \.muteHotkey
            case .cancel: return \.cancelHotkey
            case .recovery: return \.recoveryHotkey
            case .polish: return \.polishHotkey
            }
        }
    }

    let settingsStore: SettingsStore
    let registry: ModelRegistry
    let onSettingsUpdated: () -> Void
    let onOpenMicrophoneCheck: ((String?, String, @escaping (Bool) -> Void) -> Void)?
    let onRunAutoPasteSelfTest: ((String) async -> Bool)?

    /// Called with true before a shortcut is recorded and with false afterwards, so that the app's own
    /// shortcuts do not fire, or swallow the keys, meanwhile. Returns false when recording must not start.
    var onShortcutCapture: ((Bool) -> Bool)?

    @Published var recordingsUsage = (count: 0, bytes: 0)
    @Published var confirmsRecordingDeletion = false
    @Published var selectedSection: SettingsSidebarSection = .general
    @Published var draft: AppSettings
    @Published var polishModelInstalled: [AIPolishModel: Bool] = [:]
    @Published var inputDevices: [AudioInputDevice] = []
    @Published var modelStatuses: [ModelHealthStatus] = []
    @Published var micAuthorized: Bool = false
    @Published var axAuthorized: Bool = false
    @Published var postEventAuthorized: Bool = false
    @Published var permissionDiagnostics: PermissionDiagnosticsSnapshot = MacTextInsertionService.collectInProcessDiagnostics()
    @Published var autoPasteTestFieldText: String = ""
    @Published var autoPasteTestStatus: String? = nil
    @Published var autoPasteTestSucceeded: Bool? = nil
    @Published var isRunningAutoPasteTest: Bool = false
    @Published var autoPasteFocusTrigger: Int = 0
    @Published var vocabularyVisible = false
    @Published var vocabularyQuery = ""
    @Published var showNames = false
    @Published var styleNotice = ""
    @Published var previewInput = ""
    @Published var newSpokenWord: String = ""
    @Published var newWrittenWord: String = ""
    @Published var newHintOnly: Bool = false
    @Published var newAllowHebrewPrefixes: Bool = true
    @Published var dictionarySearchText: String = ""
    @Published var dictionaryStatusMessage: String?
    @Published var newSnippetTrigger: String = ""
    @Published var newSnippetExpansion: String = ""
    @Published var snippetStatusMessage: String?
    @Published var runningAppsForProfiles: [(bundleID: String, name: String)] = []
    @Published var importMessage: String?
    @Published var activeShortcutCapture: RecordingSlot? = nil
    @Published var lastSavedShortcutSlot: RecordingSlot? = nil
    @Published var shortcutFeedbackMessage: String? = nil
    @Published var shortcutFeedbackIsProblem = false

    private var keyDownMonitor: Any?
    private var flagsMonitor: Any?
    private var pendingSoloModifierCode: UInt32? = nil
    private var savedBadgeClearTask: Task<Void, Never>?
    private var axPollTask: Task<Void, Never>?

    public init(
        settingsStore: SettingsStore,
        registry: ModelRegistry,
        onSettingsUpdated: @escaping () -> Void,
        onOpenMicrophoneCheck: ((String?, String, @escaping (Bool) -> Void) -> Void)? = nil,
        onRunAutoPasteSelfTest: ((String) async -> Bool)? = nil
    ) {
        self.settingsStore = settingsStore
        self.registry = registry
        self.onSettingsUpdated = onSettingsUpdated
        self.onOpenMicrophoneCheck = onOpenMicrophoneCheck
        self.onRunAutoPasteSelfTest = onRunAutoPasteSelfTest
        self.draft = settingsStore.settings
    }

    func persist() {
        settingsStore.update { $0 = draft }
        onSettingsUpdated()
    }

    /// A control's binding that saves with every change.
    func setting<Value>(_ key: WritableKeyPath<AppSettings, Value>) -> Binding<Value> {
        Binding(get: { self.draft[keyPath: key] }, set: { self.draft[keyPath: key] = $0; self.persist() })
    }

    /// The same for one field of a list item, found by id.
    func itemSetting<Item: Identifiable, Value>(_ list: WritableKeyPath<AppSettings, [Item]>, _ item: Item,
                                                _ field: WritableKeyPath<Item, Value>) -> Binding<Value> {
        Binding(get: { (self.draft[keyPath: list].first { $0.id == item.id } ?? item)[keyPath: field] }, set: { value in
            guard let index = self.draft[keyPath: list].firstIndex(where: { $0.id == item.id }) else { return }
            self.draft[keyPath: list][index][keyPath: field] = value
            self.persist()
        })
    }

    func refreshSystemState() {
        inputDevices = LiveAudioCapture.availableInputDevices()
        micAuthorized = (AVCaptureDevice.authorizationStatus(for: .audio) == .authorized)
        let diag = MacTextInsertionService.collectInProcessDiagnostics()
        permissionDiagnostics = diag
        axAuthorized = diag.axTrusted
        postEventAuthorized = diag.postEventTrusted
        let actualLoginEnabled = LaunchAtLoginManager.shared.isEnabled()
        if draft.launchAtLogin != actualLoginEnabled {
            draft.launchAtLogin = actualLoginEnabled
        }
        refreshRunningAppsList()
        Task {
            let statuses = await registry.allHealthStatuses()
            let polishSvc = LocalAIPolishService()
            var polishMap: [AIPolishModel: Bool] = [:]
            for m in AIPolishModel.allCases {
                polishMap[m] = await polishSvc.isModelInstalled(m)
            }
            await MainActor.run {
                self.modelStatuses = statuses
                self.polishModelInstalled = polishMap
            }
        }
    }

    func runAutoPasteSelfTest() {
        guard !isRunningAutoPasteTest else { return }
        isRunningAutoPasteTest = true
        autoPasteTestSucceeded = nil
        autoPasteTestStatus = "Testing auto-paste in the field below…"
        autoPasteTestFieldText = ""
        autoPasteFocusTrigger += 1

        let expectedPhrase = "Auto-paste works! ✓"
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard let self else { return }

            let posted = await self.onRunAutoPasteSelfTest?(expectedPhrase) ?? false
            try? await Task.sleep(nanoseconds: 240_000_000)

            let landed = self.autoPasteTestFieldText.contains("Auto-paste works")
            self.isRunningAutoPasteTest = false
            let diag = MacTextInsertionService.collectInProcessDiagnostics()
            self.permissionDiagnostics = diag
            self.axAuthorized = diag.axTrusted
            self.postEventAuthorized = diag.postEventTrusted

            if posted && landed {
                self.autoPasteTestSucceeded = true
                self.autoPasteTestStatus = "Auto-paste is working properly on your Mac ✓"
            } else {
                self.autoPasteTestSucceeded = false
                if !diag.axTrusted {
                    self.autoPasteTestStatus = "Enable JustDaber in Accessibility to allow auto-paste."
                } else if !diag.postEventTrusted {
                    self.autoPasteTestStatus = "Allow JustDaber to paste using keyboard shortcuts in Accessibility."
                } else {
                    self.autoPasteTestStatus = "Access is ready. The test field did not receive text. Try again without holding any keys."
                }
            }
        }
    }

    func openAccessibilitySettingsAndWatch() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
        axPollTask?.cancel()
        axPollTask = Task { @MainActor [weak self] in
            for _ in 0..<150 {
                try? await Task.sleep(nanoseconds: 800_000_000)
                guard !Task.isCancelled, let self else { return }
                let diag = MacTextInsertionService.collectInProcessDiagnostics()
                self.permissionDiagnostics = diag
                self.axAuthorized = diag.axTrusted
                self.postEventAuthorized = diag.postEventTrusted
                if diag.axTrusted && diag.postEventTrusted {
                    self.onSettingsUpdated()
                    self.axPollTask = nil
                    return
                }
            }
            self?.axPollTask = nil
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        let ok = LaunchAtLoginManager.shared.setEnabled(enabled)
        draft.launchAtLogin = ok ? enabled : LaunchAtLoginManager.shared.isEnabled()
        persist()
    }

    func toggleShortcutCapture(for slot: RecordingSlot) {
        if activeShortcutCapture == slot {
            stopShortcutCapture()
            return
        }
        stopShortcutCapture()
        guard onShortcutCapture?(true) != false else {
            showShortcutProblem("Finish the current dictation first.")
            return
        }
        activeShortcutCapture = slot
        pendingSoloModifierCode = nil

        // 1. Standalone modifier taps (e.g. Right Option, Fn)
        flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            guard let self else { return event }
            let code = UInt32(event.keyCode)
            guard HotkeyBinding.isStandaloneModifierKeyCode(code) else { return event }

            let activeMods = event.modifierFlags.intersection([.option, .control, .command, .shift, .function])
            if !activeMods.isEmpty {
                let count = [NSEvent.ModifierFlags.option, .control, .command, .shift, .function].filter { activeMods.contains($0) }.count
                self.pendingSoloModifierCode = (count == 1) ? code : nil
            } else if let soloCode = self.pendingSoloModifierCode, soloCode == code {
                let newBinding = HotkeyBinding(keyCode: soloCode, carbonModifiers: 0, isSingleModifier: true)
                self.assignRecordedBinding(newBinding, to: slot)
                return nil
            }
            return event
        }

        // 2. Regular key combinations (e.g. Option + Space, F5, or bare Esc for cancel slot)
        keyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            self.pendingSoloModifierCode = nil

            var carbonMods: UInt32 = 0
            if event.modifierFlags.contains(.control) { carbonMods |= UInt32(controlKey) }
            if event.modifierFlags.contains(.option)  { carbonMods |= UInt32(optionKey) }
            if event.modifierFlags.contains(.shift)   { carbonMods |= UInt32(shiftKey) }
            if event.modifierFlags.contains(.command) { carbonMods |= UInt32(cmdKey) }

            if event.keyCode == UInt16(kVK_Escape) && carbonMods == 0 {
                if slot == .cancel {
                    self.assignRecordedBinding(HotkeyBinding(keyCode: UInt32(kVK_Escape), carbonModifiers: 0), to: .cancel)
                } else {
                    self.stopShortcutCapture()
                }
                return nil
            }

            // Shift alone does not count: Shift and a letter would stop that capital from being typed anywhere.
            let isFunctionKey = HotkeyBinding.functionKeyCodes.contains(UInt32(event.keyCode))
            guard carbonMods & ~UInt32(shiftKey) != 0 || isFunctionKey || slot == .cancel else {
                self.showShortcutProblem("Add ⌃, ⌥ or ⌘, or use a function key.")
                return nil
            }

            let newBinding = HotkeyBinding(keyCode: UInt32(event.keyCode), carbonModifiers: carbonMods, isSingleModifier: false)
            self.assignRecordedBinding(newBinding, to: slot)
            return nil
        }
    }

    /// The other action that already uses these keys. Two actions on the same keys would leave one of them dead.
    func shortcutOwner(of binding: HotkeyBinding, except slot: RecordingSlot) -> RecordingSlot? {
        RecordingSlot.allCases.first { $0 != slot && draft[keyPath: $0.setting] == binding }
    }

    func assignRecordedBinding(_ newBinding: HotkeyBinding, to slot: RecordingSlot, message: String = "Shortcut saved") {
        stopShortcutCapture()
        if let owner = shortcutOwner(of: newBinding, except: slot) {
            showShortcutProblem("\(newBinding.compactDisplay) is already used for \(owner.title).")
            return
        }
        draft[keyPath: slot.setting] = newBinding
        persist()
        markSlotSaved(slot, message: message)
    }

    func resetSingleShortcut(_ slot: RecordingSlot) {
        assignRecordedBinding(slot.standard, to: slot, message: "Default restored")
    }

    private func showShortcutProblem(_ message: String) {
        lastSavedShortcutSlot = nil
        shortcutFeedbackMessage = message
        shortcutFeedbackIsProblem = true
        scheduleFeedbackClear(after: 5)
    }

    func resetShortcutsToDefaults() {
        stopShortcutCapture()
        for slot in RecordingSlot.allCases { draft[keyPath: slot.setting] = slot.standard }
        persist()
        lastSavedShortcutSlot = nil
        shortcutFeedbackMessage = "All shortcuts are back to their defaults."
        shortcutFeedbackIsProblem = false
        scheduleFeedbackClear()
    }

    private func markSlotSaved(_ slot: RecordingSlot, message: String) {
        lastSavedShortcutSlot = slot
        shortcutFeedbackMessage = message
        shortcutFeedbackIsProblem = false
        scheduleFeedbackClear()
    }

    private func scheduleFeedbackClear(after seconds: Double = 2.6) {
        savedBadgeClearTask?.cancel()
        savedBadgeClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.lastSavedShortcutSlot = nil
            self?.shortcutFeedbackMessage = nil
        }
    }

    func stopShortcutCapture() {
        if activeShortcutCapture != nil { _ = onShortcutCapture?(false) }
        activeShortcutCapture = nil
        pendingSoloModifierCode = nil
        if let m = keyDownMonitor {
            NSEvent.removeMonitor(m)
            keyDownMonitor = nil
        }
        if let f = flagsMonitor {
            NSEvent.removeMonitor(f)
            flagsMonitor = nil
        }
    }

    var rulePreview: String {
        let form = DictionaryImportExport.normalizeWhitespace(newWrittenWord)
        let spoken = newSpokenWord.split(separator: ",").map { DictionaryImportExport.normalizeWhitespace(String($0)) }.filter { !$0.isEmpty }
        var temporary = draft
        if !form.isEmpty {
            temporary.remember(DictionaryEntry(spokenForms: spoken.isEmpty ? [form] : spoken, writtenForm: form,
                isPromptHintOnly: newHintOnly, allowHebrewPrefixes: newAllowHebrewPrefixes))
        }
        let sample = previewInput.isEmpty ? (spoken.first ?? form) : previewInput
        return LocalTextProcessor().process(rawText: sample, language: draft.defaultLanguage, dictionary: temporary.dictionary,
            naturalPunctuation: draft.naturalPunctuationEnabled, forceTrailingPeriod: draft.forceTrailingPeriod, vocabulary: draft.vocabulary).processed
    }

    func loadStyle() {
        let panel = NSOpenPanel()
        panel.title = "Import a writing style"
        panel.allowedContentTypes = [.plainText, UTType(filenameExtension: "md") ?? .text]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let info = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
              info.isRegularFile == true, (info.fileSize ?? Int.max) <= 16384,
              let text = try? String(contentsOf: url, encoding: .utf8),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.count <= PolishPreferences.limit else {
            styleNotice = "Choose a nonempty UTF-8 Markdown or text file up to 1,200 characters."
            return
        }
        draft.polishPreferences.instructions = PolishPreferences.clean(text)
        styleNotice = "Style loaded. Only the text is saved on this Mac."
        saveStyle()
    }

    func saveStyle() {
        let prefs = draft.polishPreferences
        settingsStore.update { $0.polishPreferences = prefs }
    }

    func openMicrophoneSettings() {
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            Task {
                _ = await LiveAudioCapture.ensureMicrophonePermission()
                refreshSystemState()
                onSettingsUpdated()
            }
        } else if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    func addDictionaryWord() {
        let rawSpoken = newSpokenWord.trimmingCharacters(in: .whitespacesAndNewlines)
        let w = DictionaryImportExport.normalizeWhitespace(newWrittenWord)
        guard !w.isEmpty else { return }

        let parsedSpoken = rawSpoken
            .split(separator: ",")
            .map { DictionaryImportExport.normalizeWhitespace(String($0)) }
            .filter { !$0.isEmpty }
        let spokenList = parsedSpoken.isEmpty ? [w] : parsedSpoken

        if !newHintOnly, spokenList.contains(where: { phrase in
            if case .negationSafetyBlocked = WordCorrectionExtractor.extract(originalText: phrase, editedText: w) { return true }
            return false
        }) {
            dictionaryStatusMessage = "Do not replace a negation. Choose Hint only or use another form."
            return
        }
        if let conflict = draft.dictionary.first(where: { entry in
            entry.writtenForm.caseInsensitiveCompare(w) != .orderedSame &&
            entry.spokenForms.contains { old in spokenList.contains { $0.caseInsensitiveCompare(old) == .orderedSame } }
        }) {
            dictionaryStatusMessage = "This spelling already belongs to \(conflict.writtenForm)."
            return
        }
        draft.remember(DictionaryEntry(spokenForms: spokenList, writtenForm: w,
                                       isPromptHintOnly: newHintOnly, allowHebrewPrefixes: newAllowHebrewPrefixes))
        dictionaryStatusMessage = "Saved · \(w)"
        newSpokenWord = ""
        newWrittenWord = ""
        newHintOnly = false
        newAllowHebrewPrefixes = true
        persist()
    }

    func exportDictionaryToFile() {
        let save = NSSavePanel()
        save.title = "Export Personal Dictionary"
        save.nameFieldStringValue = "JustDaber-Dictionary.json"
        guard save.runModal() == .OK, let url = save.url else { return }

        do {
            let data = try DictionaryImportExport.exportJSONData(entries: draft.dictionary)
            try data.write(to: url, options: .atomic)
            dictionaryStatusMessage = "Exported \(draft.dictionary.count) entries."
        } catch {
            dictionaryStatusMessage = "Export failed: \(error.localizedDescription)"
        }
    }

    func importDictionaryFromFile() {
        let open = NSOpenPanel()
        open.title = "Import Dictionary (.json)"
        open.canChooseFiles = true
        open.canChooseDirectories = false
        open.allowsMultipleSelection = false
        guard open.runModal() == .OK, let url = open.url else { return }

        do {
            let data = try Data(contentsOf: url)
            let outcome = try DictionaryImportExport.mergeImported(existing: draft.dictionary, incomingData: data)
            draft.dictionary = outcome.mergedEntries
            dictionaryStatusMessage = outcome.summaryMessageHebrew
            persist()
        } catch {
            dictionaryStatusMessage = error.localizedDescription
        }
    }

    /// Models a picker can offer. A chosen model whose files are missing stays listed, so the choice is never blank.
    func modelChoices(for language: DictationLanguageMode, chosen: String) -> [(id: String, name: String)] {
        var choices = modelStatuses.filter { $0.isHealthy && $0.descriptor.supportedLanguages.contains(language) }
            .map { (id: $0.descriptor.id, name: $0.descriptor.displayNameHebrew) }
        if !choices.contains(where: { $0.id == chosen }) {
            let name = modelStatuses.first { $0.descriptor.id == chosen }?.descriptor.displayNameHebrew
            choices.insert((chosen, modelStatuses.isEmpty ? "…" : (name ?? chosen) + " · not available"), at: 0)
        }
        return choices
    }

    /// Removes an imported model. A language that used it goes back to its standard model.
    func removeCustomModel(id: String) {
        Task {
            try? await registry.deleteCustomModel(id: id)
            let standard = AppSettings()
            if draft.hebrewModelID == id { draft.hebrewModelID = standard.hebrewModelID; persist() }
            if draft.multilingualModelID == id { draft.multilingualModelID = standard.multilingualModelID; persist() }
            refreshSystemState()
        }
    }

    func importModelFromDisk() {
        let panel = NSOpenPanel()
        panel.title = "Select Whisper GGML (.bin) or sherpa-onnx Folder"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }

        importMessage = "Validating model…"
        Task {
            do {
                let imported = try await registry.importCustomModel(from: url, displayName: nil)
                let statuses = await registry.allHealthStatuses()
                await MainActor.run {
                    self.modelStatuses = statuses
                    self.importMessage = "Imported: \(imported.displayNameHebrew)"
                }
            } catch {
                await MainActor.run {
                    self.importMessage = error.localizedDescription
                }
            }
        }
    }

    func refreshRunningAppsList() {
        let apps = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.bundleIdentifier != nil && $0.bundleIdentifier != "local.justdaber.JustDaber" }
            .compactMap { app -> (bundleID: String, name: String)? in
                guard let bid = app.bundleIdentifier else { return nil }
                let name = app.localizedName ?? bid
                return (bid, name)
            }
        var seen = Set<String>()
        runningAppsForProfiles = apps.filter { seen.insert($0.bundleID).inserted }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func addOrFocusAppProfile(bundleID: String, displayName: String) {
        guard !draft.appProfiles.contains(where: { $0.bundleID.caseInsensitiveCompare(bundleID) == .orderedSame }) else {
            return
        }
        draft.appProfiles.append(AppProfileOverride(
            bundleID: bundleID,
            appDisplayName: displayName,
            languageOverride: nil,
            trailingPeriodPolicy: .stripOnShortMessage,
            disablePunctuationCleanup: false,
            isEnabled: true
        ))
        persist()
    }

    func chooseAppFromDiskForProfile() {
        let open = NSOpenPanel()
        open.title = "Choose App from Applications"
        open.directoryURL = URL(fileURLWithPath: "/Applications")
        open.canChooseFiles = true
        open.canChooseDirectories = false
        open.allowsMultipleSelection = false
        guard open.runModal() == .OK, let url = open.url,
              let bundle = Bundle(url: url),
              let bid = bundle.bundleIdentifier else { return }
        let name = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? url.deletingPathExtension().lastPathComponent
        addOrFocusAppProfile(bundleID: bid, displayName: name)
    }

    /// Adds only study prompts whose phrase is not in use. Never edits an existing snippet.
    func addStudySnippets() {
        let new = StudySnippets.missing(from: draft.snippets, dictionary: draft.dictionary)
        draft.snippets.append(contentsOf: new)
        snippetStatusMessage = new.isEmpty ? "All study prompts are already here."
            : "Added \(new.count) study prompts. Say the phrase alone to insert its text."
        if !new.isEmpty { persist() }
    }

    func addSnippet() {
        let trig = DictionaryImportExport.normalizeWhitespace(newSnippetTrigger)
        let exp = newSnippetExpansion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trig.isEmpty, !exp.isEmpty else { return }

        if let collidingWord = SnippetExpander.dictionaryCollision(forTrigger: trig, in: draft.dictionary) {
            snippetStatusMessage = "'\(trig)' already exists in your Dictionary for '\(collidingWord)' — pick a different phrase."
            return
        }

        if let idx = draft.snippets.firstIndex(where: { SnippetExpander.normalizeTrigger($0.triggerPhrase) == SnippetExpander.normalizeTrigger(trig) }) {
            draft.snippets[idx].expansionText = exp
            draft.snippets[idx].isEnabled = true
            snippetStatusMessage = "Updated snippet: \(trig)"
        } else {
            draft.snippets.insert(SnippetEntry(triggerPhrase: trig, expansionText: exp, isEnabled: true), at: 0)
            snippetStatusMessage = "Added snippet: \(trig)"
        }
        newSnippetTrigger = ""
        newSnippetExpansion = ""
        persist()
    }
}

@MainActor
public final class SettingsWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let viewModel: SettingsViewModel

    public init(
        settingsStore: SettingsStore,
        registry: ModelRegistry,
        onSettingsUpdated: @escaping () -> Void,
        onOpenMicrophoneCheck: ((String?, String, @escaping (Bool) -> Void) -> Void)? = nil,
        onRunAutoPasteSelfTest: ((String) async -> Bool)? = nil
    ) {
        self.viewModel = SettingsViewModel(
            settingsStore: settingsStore,
            registry: registry,
            onSettingsUpdated: onSettingsUpdated,
            onOpenMicrophoneCheck: onOpenMicrophoneCheck,
            onRunAutoPasteSelfTest: onRunAutoPasteSelfTest
        )
        super.init()
    }

    var onShortcutCapture: ((Bool) -> Bool)? {
        get { viewModel.onShortcutCapture }
        set { viewModel.onShortcutCapture = newValue }
    }

    /// The app's shortcuts are off while one is being recorded, so they must come back as soon as the person leaves.
    public func windowDidResignKey(_ notification: Notification) { viewModel.stopShortcutCapture() }

    public func stopShortcutCapture() { viewModel.stopShortcutCapture() }

    /// Frees the views, so a closed Settings window costs nothing.
    public func windowWillClose(_ notification: Notification) {
        viewModel.stopShortcutCapture()
        window?.contentView = nil
        window = nil
    }

    public func requestMicrophone() { viewModel.openMicrophoneSettings() }

    public func syncSavedSettings() {
        viewModel.draft = viewModel.settingsStore.settings
        if window?.isVisible == true { viewModel.refreshSystemState() }
    }

    public func refreshPermissionsLive() {
        viewModel.refreshSystemState()
    }

    /// Without a section, Settings opens where it was left.
    public func showWindow(initialSection: SettingsSidebarSection? = nil) {
        viewModel.draft = viewModel.settingsStore.settings
        viewModel.vocabularyVisible = false
        if let initialSection { viewModel.selectedSection = initialSection }
        viewModel.refreshSystemState()

        if let existing = window {
            NSApp.activate(ignoringOtherApps: true)
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let rootView = SettingsRootView(vm: viewModel)
        let w = NSWindow(
            contentRect: NSRect(origin: .zero, size: SettingsRootView.minimumSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        w.title = "JustDaber Settings"
        w.titleVisibility = .hidden
        Theme.dress(w)
        w.contentMinSize = SettingsRootView.minimumSize
        w.isRestorable = false
        w.center()
        w.isReleasedWhenClosed = false
        w.contentView = NSHostingView(rootView: rootView)
        w.delegate = self
        self.window = w

        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }
}
