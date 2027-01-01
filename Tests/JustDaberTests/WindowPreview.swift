import AppKit
import SwiftUI
import Testing
@testable import JustDaberApp
@testable import JustDaberCore
@testable import JustDaberEngines
@testable import JustDaberProcessing

/// Draws the windows to PNG files with made-up text, from temporary folders, without opening anything on the screen:
/// JUSTDABER_WINDOWS=.build/redesign-windows-preview swift test -c release --filter WindowPreview
@Suite("WindowPreview", .enabled(if: ProcessInfo.processInfo.environment["JUSTDABER_WINDOWS"] != nil))
@MainActor
struct WindowPreview {
    private static let hebrew = "שלחתי לדנה את הטיוטה של המאמר, ועכשיו צריך לעבור על הטבלאות ולבדוק שהמספרים בעמוד 12 מתאימים לגרף. אם הכול בסדר, נגיש ביום חמישי."
    private static let russian = "Завтра в 16:30 встречаемся в лаборатории, чтобы обсудить результаты эксперимента и распределить задачи на следующую неделю."
    private static let english = "Please send the final report to Daniel before Friday."
    private static let mixed = "תפתח pull request ב-GitHub ותעדכן את ה-README לפני ה-release."
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("JustDaberPreview-" + UUID().uuidString)

    /// The window with its title bar, in the style the app gives it.
    private func save(_ name: String, _ view: some View, title: String = "", size: NSSize? = nil, fullSize: Bool = false,
                      settle: () -> Void = {}) async throws {
        let out = URL(fileURLWithPath: ProcessInfo.processInfo.environment["JUSTDABER_WINDOWS"]!)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let hosting = NSHostingView(rootView: view)
        let mask: NSWindow.StyleMask = fullSize ? [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView] : [.titled, .closable, .resizable]
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size ?? hosting.fittingSize), styleMask: mask, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = title
        if fullSize { window.titleVisibility = .hidden }
        Theme.dress(window)
        window.contentView = hosting
        if let size { window.setContentSize(size) }
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        settle()
        try await Task.sleep(for: .milliseconds(200))
        let frame = try #require(hosting.superview)
        try write(frame, to: out.appendingPathComponent(name + ".png"))
        window.contentView = nil
    }

    /// Shows what a closed group holds.
    private struct Opened: DisclosureGroupStyle {
        func makeBody(configuration: Configuration) -> some View { VStack(alignment: .leading) { configuration.label; configuration.content } }
    }

    private func write(_ view: NSView, to file: URL) throws {
        view.layoutSubtreeIfNeeded()
        let size = view.bounds.size
        let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2), bitsPerSample: 8,
                                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = size
        view.cacheDisplay(in: view.bounds, to: rep)
        try #require(rep.representation(using: .png, properties: [:])).write(to: file)
    }

    private func settings() -> SettingsViewModel {
        let store = SettingsStore(directory: folder)
        store.update {
            $0.dictionary = [DictionaryEntry(spokenForms: ["גיטהאב", "גיט האב"], writtenForm: "GitHub"),
                             DictionaryEntry(spokenForms: ["דניאל כהן"], writtenForm: "Daniel Cohen", isPromptHintOnly: true),
                             DictionaryEntry(spokenForms: ["ридми"], writtenForm: "README", isEnabled: false)]
            $0.snippetsEnabled = true
            $0.snippets = [SnippetEntry(triggerPhrase: "הכתובת שלי", expansionText: "רחוב הדוגמה 1, תל אביב"), SnippetEntry(triggerPhrase: "my signature", expansionText: "Best regards,\nSample Name")]
            $0.appProfilesEnabled = true
            $0.appProfiles = [AppProfileOverride(bundleID: "com.example.mail", appDisplayName: "Mail", languageOverride: .english),
                              AppProfileOverride(bundleID: "com.example.chat", appDisplayName: "Chat", isEnabled: false)]
            $0.aiPolishEnabled = true
            $0.polishPreferences.instructions = "Keep my sentences short. אל תשנה שמות של אנשים."
            $0.recordingsUntil = Date().addingTimeInterval(9 * 86400)
        }
        return SettingsViewModel(settingsStore: store, registry: ModelRegistry(), onSettingsUpdated: {})
    }

    @Test func settingsPages() async throws {
        for section in SettingsSidebarSection.allCases {
            let vm = settings()
            vm.selectedSection = section
            vm.refreshSystemState()
            try await save("settings-\(section.rawValue)", SettingsRootView(vm: vm), size: SettingsRootView.minimumSize, fullSize: true) {
                vm.recordingsUsage = (42, 118_000_000)
                if section == .keybinds { vm.toggleShortcutCapture(for: .recovery) }
                if section == .dictionary { vm.newSpokenWord = "ג'ירה"; vm.newWrittenWord = "Jira"; vm.previewInput = "תפתח ג'ירה" }
            }
            vm.stopShortcutCapture()
        }
        for section in [SettingsSidebarSection.general, .text] {
            let vm = settings()
            vm.selectedSection = section
            vm.refreshSystemState()
            try await save("settings-\(section.rawValue)-open", SettingsRootView(vm: vm).disclosureGroupStyle(Opened()), size: NSSize(width: 780, height: 760), fullSize: true)
        }
        for section in [SettingsSidebarSection.polish, .keybinds, .dictionary] {
            let vm = settings()
            vm.selectedSection = section
            try await save("settings-\(section.rawValue)-tall", SettingsRootView(vm: vm), size: NSSize(width: 960, height: 900), fullSize: true)
        }
    }

    @Test func history() async throws {
        func view(_ vm: HistoryModel, _ store: TranscriptHistory, _ settings: AppSettings = AppSettings()) -> some View {
            HistoryView(settings: settings, vm: vm, store: store, recovery: RecoveryStore(), smart: { _ in }, polish: { _ in }, fix: { _ in }, hideCard: {})
        }
        let full = TranscriptHistory(directory: folder)
        let texts = [Self.english, Self.hebrew + " " + Self.hebrew, Self.russian + " " + Self.russian, Self.mixed, "שורה ראשונה\nSecond line\nТретья строка", Self.hebrew]
        for (i, text) in texts.enumerated() {
            full.append(HistoryEntry(id: UUID(), text: text, status: i == 1 ? .unverified : i == 3 ? .blocked : .verified,
                                     date: Date(timeIntervalSince1970: 1_798_000_000 + Double(i) * 4_000)), onError: {})
        }
        let empty = TranscriptHistory(directory: folder.appendingPathComponent("empty"))
        var on = AppSettings()
        on.saveTranscriptHistory = true
        try await save("history-full", view(HistoryModel(), full, on), title: "Dictation History", size: NSSize(width: 620, height: 480))
        try await save("history-minimum", view(HistoryModel(), full, on), title: "Dictation History", size: NSSize(width: 560, height: 310))
        try await save("history-empty", view(HistoryModel(), empty, on), title: "Dictation History", size: NSSize(width: 620, height: 480))
        // A long history opens at once: only the cards on screen are built.
        let long = TranscriptHistory(directory: folder.appendingPathComponent("long"))
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("long/History"), withIntermediateDirectories: true)
        let now = Date()
        for i in 0..<1_000 { long.append(HistoryEntry(id: UUID(), text: "\(i) " + Self.hebrew, status: .verified, date: now.addingTimeInterval(Double(i) - 2_000)), onError: {}) }
        #expect(try await long.list().count == 1_000)
        let start = ContinuousClock.now
        try await save("history-1000", view(HistoryModel(), long, on), title: "Dictation History", size: NSSize(width: 620, height: 480))
        print("1,000 entries drawn in", ContinuousClock.now - start, "including 0.4 s of waiting")
        let file = HistoryModel()
        try await save("history-file", view(file, full, on), title: "Dictation History", size: NSSize(width: 620, height: 480)) {
            file.fileText = Self.hebrew + "\n" + Self.russian
            file.notice = "Copied"
        }
    }

    @Test func cardAndNotices() async throws {
        let out = URL(fileURLWithPath: ProcessInfo.processInfo.environment["JUSTDABER_WINDOWS"]!)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        func hud(_ change: (HUDViewModel) -> Void) -> HUDViewModel {
            let vm = HUDViewModel()
            vm.isPresented = true
            change(vm)
            return vm
        }
        func card(_ text: String, raw: String? = nil, reason: DeliveryBlockReason? = nil) -> HUDViewModel.Mode {
            .recoveryCard(item: RecoveredDictation(sessionID: SessionID(), rawText: raw ?? text, processedText: text, deliveryStatus: .blocked, blockReason: reason,
                                                   createdAtMs: 0, expiresAtMs: 1e12, audioRetryExpiresAtMs: 1e12), reason: "Last Dictation", showingRaw: false)
        }
        let states: [(String, HUDViewModel)] = [
            ("card", hud { $0.mode = card(Self.hebrew, raw: "x", reason: .accessibilityPermissionMissing) }),
            ("card-alternate", hud { $0.mode = card(Self.hebrew + "\n" + Self.english); $0.retryResultText = Self.russian; $0.retryResultLanguage = .russian }),
            ("card-failed-retry", hud { $0.mode = card(Self.russian); $0.retryFailure = "No text in EN. Try:" }),
            ("notice-long", hud { $0.mode = .noticeBanner(message: String(repeating: "The model could not be loaded because a file is missing. ", count: 3), isWarning: true) }),
            ("notice-success", hud { $0.mode = .noticeBanner(message: "Polished text copied to clipboard", isWarning: false) }),
            ("notice-warning", hud { $0.mode = .noticeBanner(message: "Offline AI Polish is turned off. Turn it on in Settings → Polish.", isWarning: true) })
        ]
        for (name, vm) in states {
            for (tone, white) in [("light", 0.93), ("dark", 0.16)] {
                let hosting = NSHostingView(rootView: FloatingHUDRootView(vm: vm).background(Color(white: white)))
                let window = NSWindow(contentRect: NSRect(origin: .zero, size: hosting.fittingSize), styleMask: .borderless, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = hosting
                try await Task.sleep(for: .milliseconds(100))
                try write(hosting, to: out.appendingPathComponent("\(name)-\(tone).png"))
            }
        }
    }

    @Test func smallWindows() async throws {
        let fix = FixAndRememberViewModel(originalText: Self.hebrew, onSaveRule: { _, _ in }, onClose: {})
        fix.editedText = Self.hebrew.replacingOccurrences(of: "הטיוטה", with: "הגרסה")
        try await save("fix", FixAndRememberRootView(vm: fix), title: "Fix & Remember") { fix.updateExtractionFromEdit() }
        let hint = FixAndRememberViewModel(originalText: Self.russian, onSaveRule: { _, _ in }, onClose: {})
        try await save("fix-message", FixAndRememberRootView(vm: hint), title: "Fix & Remember") {
            hint.feedbackMessage = "Tip: edit a single word or short phrase (up to 4 words), or fill in the rule fields below."
        }

        // No model is there, and no helper runs: the state is set by hand.
        func polish(_ mode: AIPolishMode, _ text: String, _ state: AIPolishViewModel.State, _ name: String) async throws {
            let vm = AIPolishViewModel(originalText: text, model: .qwen3Multilingual, polishService: LocalAIPolishService(modelsRoot: folder),
                                       onApplyPolished: { _ in }, onUseOriginal: {})
            vm.selectedMode = mode
            try await save(name, AIPolishRootView(vm: vm), title: mode == .smartCheck ? "Smart Check" : "Polish") {
                vm.cancelRunning()
                vm.state = state
            }
        }
        func outcome(_ from: String, _ to: String, _ mode: AIPolishMode, _ guardReport: FactGuardReport = FactGuardReport(passed: true)) -> AIPolishViewModel.State {
            .ready(AIPolishOutcome(originalText: from, candidateText: to, safeOutputText: to, mode: mode, model: .qwen3Multilingual, factGuard: guardReport, durationMs: 1840))
        }
        try await polish(.quickClean, Self.hebrew, outcome(Self.hebrew, Self.hebrew, .quickClean), "polish")
        try await polish(.quickClean, Self.russian, outcome(Self.russian, Self.russian, .quickClean, FactGuardReport(passed: false, violations: ["number 16:30 changed"])), "polish-blocked")
        try await polish(.formatMessage, Self.english, .failed("The model file is missing."), "polish-failed")
        try await polish(.smartCheck, Self.english, outcome(Self.english, Self.english.replacingOccurrences(of: "Friday", with: "Thursday"), .smartCheck), "smart-check")

        func microphone(_ step: MicrophoneCheckViewModel.Step, _ name: String) async throws {
            let vm = MicrophoneCheckViewModel(deviceUID: nil, deviceDisplayName: "MacBook Pro Microphone", transcribe16k: { _ in "" }, onSaveChoice: { _ in }, onClose: {})
            vm.step = step
            vm.liveLevel = 0.09
            vm.detectedClippingLive = true
            try await save(name, MicrophoneCheckRootView(vm: vm), title: "Noise Reduction Test")
        }
        try await microphone(.ready, "microphone-ready")
        try await microphone(.recording(secondsElapsed: 7), "microphone-recording")
        try await microphone(.results(cleanText: Self.hebrew, filteredText: Self.russian, hadClipping: true), "microphone-results")
        try await microphone(.failed("The microphone could not be opened."), "microphone-failed")

        let store = SettingsStore(directory: folder)
        let compare = ComparisonViewModel(store: store, apply: { _, _ in })
        try await save("compare-ready", ComparisonView(vm: compare), title: "Compare Models", size: NSSize(width: 620, height: 490))
        try await save("compare-recording", ComparisonView(vm: compare), title: "Compare Models", size: NSSize(width: 620, height: 490)) {
            compare.stage = .recording
            compare.averageLevel = 0.5
            compare.progress = 6.2
            compare.status = "Listening · stops after 15 seconds"
        }
        try await save("compare-results", ComparisonView(vm: compare), title: "Compare Models", size: NSSize(width: 680, height: 615)) {
            compare.stage = .results
            compare.trials = [ModelTrial(id: "ivrit-turbo-q8", text: Self.hebrew, decodeMs: 412, error: nil), ModelTrial(id: "ivrit-turbo-f16", text: Self.mixed, decodeMs: 530, error: nil)]
            compare.reference = Self.hebrew
            compare.status = "4.1s sample · Times cover decoding only, excluding load and paste."
        }

        try await save("vocabulary", VocabularySheet(vm: settings()))
    }
}
