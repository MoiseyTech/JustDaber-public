import AppKit
import SwiftUI
import AVFoundation
import JustDaberCore
import JustDaberAudio
import JustDaberProcessing
import JustDaberEngines
import JustDaberDelivery

@MainActor
final class JustDaberAppDelegate: NSObject, NSApplicationDelegate {
    private let settingsStore = SettingsStore()
    private let registry = ModelRegistry()
    private lazy var modelPool = ModelPool(registry: registry, maxCachedModels: 2, secondaryIdleSeconds: 600)
    private let audioCapture = LiveAudioCapture()
    private let textProcessor = LocalTextProcessor()
    private let deliveryService = MacTextInsertionService()
    private let recoveryStore = RecoveryStore()
    private let metricsStore = MetricsStore()
    private let history = TranscriptHistory()
    private let recordings = RecordingLog()
    private let comparisonWindow = ComparisonWindow()
    private var reviewRequest = UUID()
    private let historyWindow = HistoryWindow()

    private lazy var coordinator = SessionCoordinator(
        settingsStore: settingsStore,
        audioCapture: audioCapture,
        modelPool: modelPool,
        textProcessor: textProcessor,
        deliveryService: deliveryService,
        recoveryStore: recoveryStore,
        history: history,
        recordings: recordings,
        metricsStore: metricsStore
    )

    private let hotkeyManager = GlobalHotkeyManager()
    private let hudController = FloatingHUDController()
    private let popoverController = MenuBarPopoverController()
    private let fixAndRememberWindow = FixAndRememberWindowController()
    private let corrections = CorrectionStore()
    private let micCheckWindow = MicrophoneCheckWindowController()
    private let polishService = LocalAIPolishService()
    private let polishWindowController = AIPolishWindowController()
    private let systemAudioMute = SystemAudioMuteController(softener: OtherSoundSoftener(), holder: WirelessOutputHolder())
    private let soundCuePlayer = GentleSoundCuePlayer()
    private var delayedMuteTask: Task<Void, Never>?
    private var isTemporarilyMuted: Bool = false
    private lazy var settingsWindowController = SettingsWindowController(
        settingsStore: settingsStore,
        registry: registry,
        onSettingsUpdated: { [weak self] in
            self?.applyCurrentSettings()
        },
        onOpenMicrophoneCheck: { [weak self] uid, devName, onSave in
            guard let self else { return }
            guard case .idle = self.currentPhase else { return }
            self.comparisonWindow.close()
            self.micCheckWindow.present(
                deviceUID: uid,
                deviceDisplayName: devName,
                transcribe16k: { [weak self] samples16k in
                    guard let self else { return "" }
                    return try await self.coordinator.transcribeOfflineSamplesForMicCheck(samples16k: samples16k)
                },
                onSaveChoice: onSave
            )
        },
        onRunAutoPasteSelfTest: { [weak self] sampleText in
            guard let self else { return false }
            return await self.deliveryService.runLivePasteSelfTest(sampleText: sampleText)
        }
    )

    private var statusItem: NSStatusItem!
    private var currentPhase: SessionPhase = .idle
    private var isModelWarmReady: Bool = false
    private var modelLoadFailed = false
    private var accessibilityPollTask: Task<Void, Never>?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Single-instance guard: never allow two copies of JustDaber to run simultaneously.
        let bundleID = Bundle.main.bundleIdentifier ?? "local.justdaber.JustDaber"
        let myPID = ProcessInfo.processInfo.processIdentifier
        let otherInstances = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != myPID && !$0.isTerminated }
        if !otherInstances.isEmpty {
            NSApp.terminate(nil)
            return
        }

        NSApp.setActivationPolicy(.accessory)
        recordings.purge()
        _ = ExternalAppFocusTracker.shared
        adoptCompactHebrewModel()

        NSApp.mainMenu = AppMenu.make(target: self, settings: #selector(openSettings))
        setupMenuBarItem()
        wirePopoverCallbacks()
        wireHUDCallbacks()
        wireHotkeys()
        installSystemLifecycleObservers()

        Task { [self] in
            await modelPool.installMemoryPressureMonitor()
            await coordinator.setUIObserver { [weak self] event in
                Task { @MainActor in
                    self?.handleCoordinatorEvent(event)
                }
            }
        }
    }

    /// Once, and only from the full-size model it was made from. Settings → Models switches back, and that choice stays.
    private func adoptCompactHebrewModel() {
        let done = "adoptedCompactHebrewModel", id = AppSettings.compactHebrewModelID
        let file = SettingsStore.defaultModelsDirectory.appendingPathComponent(id).appendingPathComponent("ggml-model-q8_0.bin")
        guard !UserDefaults.standard.bool(forKey: done), FileManager.default.fileExists(atPath: file.path) else { return }
        if settingsStore.settings.hebrewModelID == AppSettings.fullHebrewModelID { settingsStore.update { $0.hebrewModelID = id } }
        UserDefaults.standard.set(true, forKey: done)
    }

    // MARK: - Menu Bar Setup and Menu

    private func setupMenuBarItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(statusBarButtonClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        updateStatusBarAppearance()
        rebuildMenu()
    }

    @objc private func statusBarButtonClicked(_ sender: NSStatusBarButton) {
        syncPopoverState()
        popoverController.toggle(relativeTo: sender)
    }

    private func wirePopoverCallbacks() {
        popoverController.viewModel.onToggleDictation = { [weak self] in
            guard let self else { return }
            self.popoverController.close()
            // Return focus smoothly to the user's external app so auto-paste lands right back where they were typing!
            if let lastApp = ExternalAppFocusTracker.shared.lastExternalApp {
                lastApp.activate(options: [])
            }
            Task {
                try? await Task.sleep(nanoseconds: 60_000_000)
                await self.coordinator.handleTogglePress(forceLanguage: nil)
            }
        }
        popoverController.viewModel.onToggleMute = { [weak self] in
            guard let self else { return }
            self.popoverController.close()
            Task { await self.coordinator.toggleTemporaryMute() }
        }
        popoverController.viewModel.onCancelDictation = { [weak self] in
            guard let self else { return }
            self.popoverController.close()
            Task { await self.coordinator.cancelDictation(clearSavedRecovery: false) }
            self.hudController.hide()
        }
        popoverController.viewModel.onSelectLanguage = { [weak self] lang in
            guard let self else { return }
            self.settingsStore.update { $0.defaultLanguage = lang }
            // An open Settings window would otherwise write the old language back with its next change.
            self.settingsWindowController.syncSavedSettings()
            self.applyCurrentSettings()
        }
        popoverController.levels = { [weak self] in self?.hudController.viewModel.waveformBars ?? [] }
        popoverController.viewModel.onOpen = { [weak self] in self?.refreshCorrectionOffer() }
        popoverController.viewModel.onAnswerOffer = { [weak self] offer, accepted in
            guard let self else { return }
            if accepted {
                self.settingsStore.update { $0.remember(DictionaryEntry(spokenForms: [offer.from], writtenForm: offer.to)) }
                self.settingsWindowController.syncSavedSettings()
            } else { self.corrections.update { $0.decline(offer) } }
            self.refreshCorrectionOffer()
        }
        audioCapture.onInputNotice { [weak self] text in
            Task { @MainActor in self?.hudController.showNotice(text, seconds: 3, symbol: "mic.circle.fill") }
        }
        popoverController.viewModel.currentInputName = { [weak self] in self?.audioCapture.currentInputName }
        popoverController.viewModel.selectMicrophone = { [weak self] uid in
            guard let self else { return }
            self.settingsStore.update { $0.selectedMicrophoneUID = uid }
            self.settingsWindowController.syncSavedSettings()
            self.syncPopoverState()
            if self.currentPhase != .idle { self.hudController.showNotice("Microphone saved for next dictation") }
        }
        popoverController.viewModel.onCompare = { [weak self] in
            guard let self, case .idle = self.currentPhase else { return }
            self.popoverController.close()
            self.micCheckWindow.close()
            self.historyWindow.close()
            self.cancelReview()
            self.comparisonWindow.show(store: self.settingsStore) { [weak self] id, language in
                guard let self, case .idle = self.currentPhase else { return }
                self.settingsStore.update {
                    if language == .hebrew { $0.hebrewModelID = id }
                    else { $0.multilingualModelID = id }
                }
                self.settingsWindowController.syncSavedSettings()
                self.applyCurrentSettings()
            }
        }
        popoverController.viewModel.onSmartCheck = { [weak self] in
            self?.popoverController.close()
            self?.triggerManualAIPolish(for: nil, smart: true)
        }
        popoverController.viewModel.onHistory = { [weak self] in
            guard let self else { return }
            self.popoverController.close()
            self.comparisonWindow.close()
            self.historyWindow.present(settings: self.settingsStore.settings, store: self.history, recovery: self.recoveryStore,
                smart: { [weak self] in self?.triggerManualAIPolish(for: nil, savedText: $0, smart: true) },
                polish: { [weak self] in self?.triggerManualAIPolish(for: nil, savedText: $0) },
                fix: { [weak self] in self?.openCorrection($0) }) { [weak self] in
                if case .recoveryCard = self?.hudController.viewModel.mode { self?.hudController.hide() }
            }
        }
        popoverController.viewModel.onCopyOrShowLast = { [weak self] in
            guard let self else { return }
            self.popoverController.close()
            self.menuShowLastDictation()
        }
        popoverController.viewModel.onCopyRecent = { [weak self] range in
            guard let self else { return }
            self.popoverController.close()
            let s = self.settingsStore.settings
            guard s.saveTranscriptHistory, !s.strictZeroRetentionAfterDelivery else {
                self.hudController.showNotice(RecentDictations.savingOff)
                return
            }
            Task { @MainActor in
                do {
                    let recent = RecentDictations.collect(try await self.history.list(), range: range)
                    if recent.count > 0 {
                        let pb = NSPasteboard.general
                        _ = pb.prepareForNewContents(with: [.currentHostOnly])
                        guard pb.setString(recent.text, forType: .string) else {
                            self.hudController.showNotice("Could not copy")
                            return
                        }
                    }
                    self.hudController.showNotice(recent.notice(for: range))
                } catch { self.hudController.showNotice("Cannot read local history.") }
            }
        }
        popoverController.viewModel.onPolishLast = { [weak self] in
            guard let self else { return }
            self.popoverController.close()
            self.triggerManualAIPolish(for: nil)
        }
        popoverController.viewModel.onOpenSettings = { [weak self] in
            guard let self else { return }
            self.popoverController.close()
            self.openSettings()
        }
        popoverController.viewModel.onRequestPermissions = { [weak self] in
            guard let self else { return }
            self.popoverController.close()
            self.menuRequestPermissions()
        }
        popoverController.viewModel.onQuit = { [weak self] in
            guard let self else { return }
            self.popoverController.close()
            self.menuQuit()
        }
    }

    @objc private func openSettings() { settingsWindowController.showWindow() }

    private func syncPopoverState() {
        let s = settingsStore.settings
        let vm = popoverController.viewModel
        vm.phase = currentPhase
        vm.isModelWarmReady = isModelWarmReady
        vm.modelLoadFailed = modelLoadFailed
        vm.isTemporarilyMuted = isTemporarilyMuted
        vm.temporaryMuteEnabled = s.temporaryMuteEnabled
        vm.activeLanguage = s.defaultLanguage
        vm.primaryHotkey = s.primaryHotkey
        vm.polishHotkey = s.polishHotkey
        vm.aiPolishEnabled = s.aiPolishEnabled
        vm.microphoneUID = s.selectedMicrophoneUID
        vm.micAuthorized = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        vm.permissionsOK = vm.micAuthorized
            && MacTextInsertionService.isAutoPasteFullyTrusted(promptIfNeeded: false)
    }

    private func updateStatusBarAppearance() {
        guard let button = statusItem?.button else { return }
        let s = settingsStore.settings
        // Nil while idle: the JD mark is shown instead of a symbol.
        var symbolName: String? = nil
        let activeLang: DictationLanguageMode
        var tintColor: NSColor? = nil

        switch currentPhase {
        case .idle:
            activeLang = s.defaultLanguage
        case .starting(_, let lang):
            symbolName = "mic.fill"
            activeLang = lang
            tintColor = .systemOrange
        case .recording(_, let lang, _):
            symbolName = "mic.fill"
            activeLang = lang
            tintColor = .systemRed
        case .finalizing(_, let lang), .delivering(_, let lang):
            symbolName = "ellipsis.circle.fill"
            activeLang = lang
            tintColor = .systemTeal
        }

        if let symbolName {
            if let baseImg = NSImage(systemSymbolName: symbolName, accessibilityDescription: "JustDaber") {
                let cfg = NSImage.SymbolConfiguration(paletteColors: [tintColor ?? .labelColor])
                let colored = baseImg.withSymbolConfiguration(cfg) ?? baseImg
                colored.isTemplate = false
                button.image = colored
            }
        } else {
            button.image = MenuBarMark.image(modelReady: isModelWarmReady)
        }
        button.imagePosition = .imageLeading

        button.title = s.showLanguageInMenuBar ? " \(activeLang.englishShortBadge)" : ""
    }

    private func rebuildMenu() {
        syncPopoverState()
    }

    // MARK: - Wiring Hotkeys, HUD & Lifecycle

    private func wireHotkeys() {
        applyCurrentSettings()
        settingsWindowController.onShortcutCapture = { [weak self] recording in
            guard let self else { return false }
            if recording, self.currentPhase != .idle { return false }
            self.hotkeyManager.setPaused(recording)
            return true
        }

        hotkeyManager.onMouseToggle = { [weak self] in
            guard let self else { return }
            Task { await self.coordinator.handleTogglePress(forceLanguage: nil) }
        }
        hotkeyManager.onPrimaryKeyDown = { [weak self] in
            guard let self else { return }
            self.cancelAuxiliaryWork()
            let mode = self.settingsStore.settings.interactionMode
            Task {
                if mode == .toggle {
                    await self.coordinator.handleTogglePress(forceLanguage: nil)
                } else {
                    await self.coordinator.handleHoldKeyDown(forceLanguage: nil)
                }
            }
        }

        hotkeyManager.onPrimaryKeyUp = { [weak self] in
            guard let self else { return }
            guard self.settingsStore.settings.interactionMode == .holdToTalk else { return }
            Task {
                await self.coordinator.handleHoldKeyUp()
            }
        }

        hotkeyManager.onMixedKeyDown = { [weak self] in
            guard let self else { return }
            self.cancelAuxiliaryWork()
            let mode = self.settingsStore.settings.interactionMode
            Task {
                if mode == .toggle {
                    await self.coordinator.handleTogglePress(forceLanguage: .mixed)
                } else {
                    await self.coordinator.handleHoldKeyDown(forceLanguage: .mixed)
                }
            }
        }

        hotkeyManager.onMixedKeyUp = { [weak self] in
            guard let self else { return }
            guard self.settingsStore.settings.interactionMode == .holdToTalk else { return }
            Task {
                await self.coordinator.handleHoldKeyUp()
            }
        }

        hotkeyManager.onRecoveryPressed = { [weak self] in
            self?.menuShowLastDictation()
        }

        hotkeyManager.onPolishPressed = { [weak self] in
            self?.triggerManualAIPolish(for: nil)
        }

        hotkeyManager.onEscapePressed = { [weak self] in
            guard let self else { return }
            Task {
                await self.coordinator.cancelDictation(clearSavedRecovery: false)
            }
            self.hudController.hide()
        }

        hotkeyManager.onMutePressed = { [weak self] in
            guard let self else { return }
            Task {
                await self.coordinator.toggleTemporaryMute()
            }
        }
    }

    private func wireHUDCallbacks() {
        hudController.viewModel.onCopyRecoveryClicked = { [weak self] text in
            _ = NSPasteboard.general.prepareForNewContents(with: [.currentHostOnly])
            NSPasteboard.general.setString(text, forType: .string)
            self?.hudController.showDeliverySuccess()
        }
        hudController.viewModel.onPolishRecoveryClicked = { [weak self] item in
            guard let self else { return }
            self.hudController.hide()
            self.triggerManualAIPolish(for: item)
        }
        hudController.viewModel.onFixAndRememberClicked = { [weak self] item in
            guard let self else { return }
            self.openCorrection(item.processedText)
        }
        hudController.viewModel.onDeleteRecoveryClicked = { [weak self] in
            guard let self else { return }
            if case .recoveryCard(let item, _, _) = self.hudController.viewModel.mode {
                Task {
                    await self.recoveryStore.clearIfCurrent(item.sessionID)
                    do { try await self.history.delete(item.sessionID) }
                    catch { self.hudController.showError("Could not delete local history item.") }
                }
            }
            self.hudController.hide()
        }
        hudController.viewModel.onRetryInLanguageClicked = { [weak self] targetLang in
            guard let self else { return }
            self.hudController.viewModel.isRetryingLanguage = true
            Task {
                let alt = try? await self.coordinator.retryLastAudio(in: targetLang)
                await MainActor.run {
                    if let alt, !alt.isEmpty {
                        self.hudController.updateRetryComparisonResult(text: alt, language: targetLang)
                    } else {
                        self.hudController.showRetryFailure(language: targetLang)
                    }
                }
            }
        }
        hudController.viewModel.onDismissClicked = { [weak self] in
            self?.hudController.hide()
        }
        hudController.viewModel.onOpenPermissionsClicked = { [weak self] in
            self?.openAccessibilitySettingsAndWatchForGrant()
        }
    }

    /// Opens macOS Accessibility settings directly and polls every 0.8s (up to 120s) so granting permission
    /// takes effect live without requiring an app restart.
    private func openAccessibilitySettingsAndWatchForGrant() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
        startAccessibilityAutoDetectPolling()
    }

    private func startAccessibilityAutoDetectPolling() {
        accessibilityPollTask?.cancel()
        accessibilityPollTask = Task { @MainActor [weak self] in
            for _ in 0..<150 {
                try? await Task.sleep(nanoseconds: 800_000_000)
                guard !Task.isCancelled, let self else { return }
                if MacTextInsertionService.isAutoPasteFullyTrusted(promptIfNeeded: false) {
                    self.applyCurrentSettings()
                    self.settingsWindowController.refreshPermissionsLive()
                    if case .recoveryCard(let item, _, _) = self.hudController.viewModel.mode,
                       (item.blockReason == .accessibilityPermissionMissing || item.blockReason == .postEventPermissionMissing) {
                        self.hudController.showNotice("Accessibility granted — auto-paste is ready")
                    }
                    self.accessibilityPollTask = nil
                    return
                }
            }
            self?.accessibilityPollTask = nil
        }
    }

    private func installSystemLifecycleObservers() {
        // B07: Cancel dictation, cancel AI polish, & wipe RAM recovery store on screen lock or sleep!
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.cancelAuxiliaryWork()
                self.fixAndRememberWindow.close()
                self.hudController.hide()
                self.historyWindow.close()
                await self.coordinator.handleScreenLocked()
                self.audioCapture.releaseInterface()
            }
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.cancelAuxiliaryWork()
                self.fixAndRememberWindow.close()
                self.hudController.hide()
                self.historyWindow.close()
                await self.coordinator.handleScreenLocked()
                self.audioCapture.releaseInterface()
            }
        }

        // B04: Reset key-down states on system wake!
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.hotkeyManager.resetKeyStatesAfterWake()
            }
        }
    }

    private func applyCurrentSettings() {
        let s = settingsStore.settings
        if !s.saveTranscriptHistory || s.strictZeroRetentionAfterDelivery {
            corrections.clear()
        }
        audioCapture.keepInterfaceReady(seconds: s.keepInterfaceReady ? 300 : 0)
        hudController.hudPosition = s.hudPosition
        hudController.viewModel.aiPolishEnabled = s.aiPolishEnabled
        if !s.keepTransientAudioForRetry {
            Task { await recoveryStore.clearTransientAudio() }
        }
        hotkeyManager.configureExtras(doubleTap: s.doubleTapPrimary && s.interactionMode == .toggle && s.primaryHotkey.isSingleModifier,
                                      mouse: s.mouseButton)
        hotkeyManager.applyBindings(
            primary: s.primaryHotkey,
            mixedOneShot: s.mixedOneShotHotkey,
            recovery: s.recoveryHotkey,
            polish: s.polishHotkey,
            polishEnabled: s.aiPolishEnabled,
            cancel: s.cancelHotkey,
            mute: s.muteHotkey,
            muteEnabled: s.temporaryMuteEnabled
        )
        updateStatusBarAppearance()
        rebuildMenu()
        Task {
            await warmUpPrimaryModelInBackground()
        }
    }

    private func warmUpPrimaryModelInBackground() async {
        let s = settingsStore.settings
        let primaryModelID = s.modelID(for: s.defaultLanguage)
        await modelPool.setPrimaryModel(primaryModelID, unloadWhenIdle: s.unloadIdleModel)
        let ready: Bool
        do {
            try await modelPool.preloadAndWarmUp(modelID: primaryModelID)
            ready = true
        } catch { ready = false }
        let now = settingsStore.settings
        guard now.modelID(for: now.defaultLanguage) == primaryModelID else { return }
        isModelWarmReady = ready
        modelLoadFailed = !ready
        updateStatusBarAppearance()
        rebuildMenu()
    }

    func applicationWillTerminate(_ notification: Notification) {
        comparisonWindow.close()
        micCheckWindow.close()
        history.finishPendingWrites()
        recordings.finishPendingWrites()
        accessibilityPollTask?.cancel()
        delayedMuteTask?.cancel()
        systemAudioMute.restorePreviousAudioState()
        Task { await polishService.cancelActiveRewrite() }
        // A loaded model makes ggml's Metal cleanup abort inside exit(), which macOS reports as a crash.
        // Everything is saved by now, so leave without running those destructors.
        _exit(0)
    }

    private func cancelAuxiliaryWork() {
        comparisonWindow.close()
        micCheckWindow.close()
        cancelReview()
    }

    private func cancelReview() {
        reviewRequest = UUID()
        polishWindowController.cancelForNewDictation()
        Task { await polishService.cancelActiveRewrite() }
    }

    private var mayRememberCorrections: Bool {
        let s = settingsStore.settings
        return s.saveTranscriptHistory && !s.strictZeroRetentionAfterDelivery
    }

    /// Runs when the menu opens, never during a dictation.
    private func refreshCorrectionOffer() {
        let vm = popoverController.viewModel
        guard mayRememberCorrections, case .idle = currentPhase else { vm.offer = nil; return }
        vm.offer = CorrectionOffer.next(memory: corrections.read(), dictionary: settingsStore.settings.dictionary, isRealWord: Self.isRealWord)
    }

    private static func isRealWord(_ word: String) -> Bool {
        let language = word.unicodeScalars.contains { (0x05D0...0x05EA).contains($0.value) } ? "he"
            : word.unicodeScalars.contains { (0x0400...0x04FF).contains($0.value) } ? "ru" : "en"
        let checker = NSSpellChecker.shared
        // Without a dictionary for the language nothing can be told apart, so nothing is offered.
        guard checker.availableLanguages.contains(language) else { return true }
        return checker.checkSpelling(of: word, startingAt: 0, language: language, wrap: false,
                                     inSpellDocumentWithTag: 0, wordCount: nil).length == 0
    }

    private func openCorrection(_ text: String) {
        guard case .idle = currentPhase else { return }
        fixAndRememberWindow.present(originalText: text, settings: settingsStore.settings,
            onCopyOnce: { [weak self] corrected in
                if self?.mayRememberCorrections == true { self?.corrections.update { $0.record(original: text, edited: corrected) } }
                _ = NSPasteboard.general.prepareForNewContents(with: [.currentHostOnly])
                NSPasteboard.general.setString(corrected, forType: .string)
                self?.hudController.showNotice("Correction copied · No rule saved")
            }) { [weak self] rule, corrected in
            guard let self else { return }
            self.settingsStore.update { $0.remember(rule) }
            self.settingsWindowController.syncSavedSettings()
            _ = NSPasteboard.general.prepareForNewContents(with: [.currentHostOnly])
            NSPasteboard.general.setString(corrected, forType: .string)
            self.hudController.showNotice("Rule saved · Correction copied")
        }
    }

    private func triggerManualAIPolish(for explicitItem: RecoveredDictation?, savedText: String? = nil, smart: Bool = false) {
        let s = settingsStore.settings
        guard smart || s.aiPolishEnabled else {
            hudController.showError("Offline AI Polish is turned off. Turn it on in Settings → Polish.")
            return
        }
        guard case .idle = currentPhase else { return }

        comparisonWindow.close()
        let request = UUID()
        reviewRequest = request
        Task { [self] in
            let targetText: String?
            if let savedText { targetText = savedText }
            else if let explicitItem {
                targetText = explicitItem.processedText
            } else if let recent = await recoveryStore.current() {
                targetText = recent.processedText
            } else {
                targetText = nil
            }

            do {
                guard request == reviewRequest else { return }
                guard let text = targetText, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    self.hudController.showError("No recent dictation. Select a saved item in History.")
                    return
                }
                var preferences = s.polishPreferences
                if smart {
                    preferences = PolishPreferences()
                    preferences.lastMode = .smartCheck
                    preferences.chooseByLanguage = true
                }
                let proposed = preferences.model(for: text, fallback: s.aiPolishModel)
                let available = await self.polishService.isModelInstalled(proposed)
                guard request == reviewRequest, case .idle = self.currentPhase else { return }
                self.polishWindowController.present(
                    originalText: text,
                    preferences: preferences,
                    didSelectMode: { [weak self] mode in
                        self?.settingsStore.update { $0.polishPreferences.lastMode = mode }
                        self?.settingsWindowController.syncSavedSettings()
                    },
                    model: available ? proposed : s.aiPolishModel,
                    dictionaryEntries: s.dictionary,
                    termOption: smart ? TerminologyReview.option(in: text, settings: s) : nil,
                    polishService: self.polishService,
                    onApplyPolished: { [weak self] polished in
                        _ = NSPasteboard.general.prepareForNewContents(with: [.currentHostOnly])
                        NSPasteboard.general.setString(polished, forType: .string)
                        self?.hudController.showNotice(smart ? "Correction copied" : "Polished text copied to clipboard")
                    },
                    onUseOriginal: {
                        _ = NSPasteboard.general.prepareForNewContents(with: [.currentHostOnly])
                        NSPasteboard.general.setString(text, forType: .string)
                    }
                )
            }
        }
    }

    private func handleCoordinatorEvent(_ event: DictationUIEvent) {
        switch event {
        case .phaseChanged(let newPhase):
            let previousPhase = currentPhase
            currentPhase = newPhase
            if case .idle = newPhase { isTemporarilyMuted = false }
            if case .starting = newPhase {
                isTemporarilyMuted = false
                settingsWindowController.stopShortcutCapture()
                cancelAuxiliaryWork()
                historyWindow.close()
            }
            handleAudioMuteAndSoundCues(from: previousPhase, to: newPhase)
            let shouldCaptureEsc: Bool = {
                switch newPhase {
                case .starting, .recording, .finalizing: return true
                case .idle, .delivering: return false
                }
            }()
            hotkeyManager.setEscapeCaptureActive(shouldCaptureEsc)
            hudController.updatePhase(newPhase, isMuted: isTemporarilyMuted)
            popoverController.refreshWave()
            updateStatusBarAppearance()
            rebuildMenu()

        case .temporaryMuteChanged(_, let muted):
            isTemporarilyMuted = muted
            hudController.setTemporaryMuteState(muted)
            popoverController.refreshWave()
            rebuildMenu()

        case .audioLevelUpdated(_, let rms):
            hudController.updateAudioLevel(rms)
            popoverController.refreshWave()

        case .partialDraftUpdated:
            break

        case .completed:
            hudController.showDeliverySuccess()

        case .needsManualRecovery(let recovered, let reason):
            hudController.showRecoveryCard(item: recovered, reason: reason)

        case .errorOccurred(let msg):
            hudController.showError(msg)
        }
    }

    private func quietOtherSoundAfterCue(_ s: AppSettings) {
        guard s.muteSystemAudioDuringRecording else { return }
        delayedMuteTask?.cancel()
        delayedMuteTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 55_000_000)
            guard !Task.isCancelled, let self else { return }
            switch self.currentPhase {
            case .starting, .recording: self.systemAudioMute.muteDuringRecordingIfNeeded(duck: s.duckOutput)
            default: break
            }
        }
    }

    private func handleAudioMuteAndSoundCues(from oldPhase: SessionPhase, to newPhase: SessionPhase) {
        let s = settingsStore.settings
        let wasActiveRecording: Bool = {
            switch oldPhase {
            case .starting, .recording: return true
            default: return false
            }
        }()

        switch newPhase {
        case .starting:
            if !wasActiveRecording {
                delayedMuteTask?.cancel()
                if !s.playSoundCuesEnabled, s.muteSystemAudioDuringRecording {
                    systemAudioMute.muteDuringRecordingIfNeeded(duck: s.duckOutput)
                }
            }

        case .recording:
            // Only now is the microphone hearing. Played earlier, the sound also held the microphone back
            // for up to 0.3 s while Bluetooth headphones woke up.
            guard s.playSoundCuesEnabled, let cue = GentleSoundCuePlayer.CueKind.forChange(from: oldPhase, to: newPhase) else { break }
            soundCuePlayer.play(cue) { [weak self] in
                // Other sound goes down after the 48 ms start sound.
                Task { @MainActor in self?.quietOtherSoundAfterCue(s) }
            }

        case .finalizing, .delivering, .idle:
            if wasActiveRecording {
                delayedMuteTask?.cancel()
                delayedMuteTask = nil
                // Restore system audio IMMEDIATELY when recording ends or cancels (Esc), before playing stop cue!
                systemAudioMute.restorePreviousAudioState()
                if s.playSoundCuesEnabled, let cue = GentleSoundCuePlayer.CueKind.forChange(from: oldPhase, to: newPhase) {
                    soundCuePlayer.play(cue)
                }
            } else {
                // Safety guarantee: never stay muted in idle/finalizing
                delayedMuteTask?.cancel()
                systemAudioMute.restorePreviousAudioState()
            }
        }
    }

    // MARK: - Menu Actions

    private func menuShowLastDictation() {
        Task { @MainActor in
            let item = await recoveryStore.current()
            // The card would replace the recording capsule.
            guard case .idle = currentPhase else { return }
            if let item { hudController.showRecoveryCard(item: item, reason: "Last Dictation") }
            else { hudController.showError("No recent dictation saved in memory.") }
        }
    }

    private func menuRequestPermissions() {
        if AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
            settingsWindowController.showWindow(initialSection: .general)
            settingsWindowController.requestMicrophone()
        } else if !MacTextInsertionService.isAutoPasteFullyTrusted(promptIfNeeded: false) {
            openAccessibilitySettingsAndWatchForGrant()
        }
    }

    private func menuQuit() {
        Task {
            await coordinator.cancelDictation(clearSavedRecovery: true)
            // A paste from the last moment still holds the clipboard. Give the previous contents back first.
            await deliveryService.flushPendingClipboardRestoreNow()
            await MainActor.run {
                NSApp.terminate(nil)
            }
        }
    }
}

@main
struct JustDaberMain {
    static func main() {
        // whisper.cpp otherwise keeps a thread that wakes 200 times a second for as long as a model is loaded.
        // Without it an idle app stays asleep, and decode time after a pause measured the same.
        setenv("GGML_METAL_NO_RESIDENCY", "1", 1)
        let app = NSApplication.shared
        let delegate = JustDaberAppDelegate()
        app.delegate = delegate
        app.run()
    }
}
