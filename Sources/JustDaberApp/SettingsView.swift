import SwiftUI
import AppKit
import JustDaberCore
import JustDaberAudio
import JustDaberProcessing
import JustDaberEngines

/// The Settings window: a sidebar with one page for each subject. Every page is a column of groups.
public struct SettingsRootView: View {
    public static let minimumSize = NSSize(width: 780, height: 600)

    @ObservedObject var vm: SettingsViewModel
    @StateObject private var hover = Hover()
    @FocusState private var sidebarFocused: Bool

    public init(vm: SettingsViewModel) {
        self.vm = vm
    }

    public var body: some View {
        HStack(spacing: 0) {
            sidebar
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline) {
                    Text(vm.selectedSection.title)
                        .font(Theme.Font.title)
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    // Up here it is visible whichever shortcut was changed.
                    if vm.selectedSection == .keybinds, let message = vm.shortcutFeedbackMessage {
                        Text(message).lineLimit(1)
                            .foregroundStyle(vm.shortcutFeedbackIsProblem ? Theme.Ink.caution : Theme.Ink.secondary)
                    }
                }
                .padding(.horizontal, 24).padding(.top, 20).padding(.bottom, Theme.Space.group)
                ScrollView {
                    VStack(alignment: .leading, spacing: Theme.Space.group) { page }
                        .labeledContentStyle(ThemeRowStyle())
                        .padding(.horizontal, 24).padding(.bottom, 24)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .ignoresSafeArea(edges: .top)
        }
        .frame(minWidth: Self.minimumSize.width, maxWidth: .infinity, minHeight: Self.minimumSize.height, maxHeight: .infinity)
        .themedWindow()
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            vm.refreshSystemState()
        }
        .onDisappear { vm.stopShortcutCapture() }
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(SettingsSidebarSection.groups.indices, id: \.self) { index in
                let group = SettingsSidebarSection.groups[index]
                if let title = group.title {
                    Text(title).font(Theme.Font.detail).foregroundStyle(Theme.Ink.secondary).accessibilityAddTraits(.isHeader)
                        .padding(.leading, 10).padding(.top, Theme.Space.edge).padding(.bottom, 4)
                }
                ForEach(group.sections) { sidebarRow($0) }
            }
            Spacer(minLength: 0)
            Text("JustDaber \(vm.permissionDiagnostics.appVersion.prefix { $0 != " " })")
                .font(Theme.Font.detail).foregroundStyle(Theme.Ink.secondary).padding(.leading, 10)
        }
        .padding(.horizontal, 10).padding(.top, Theme.Space.tight).padding(.bottom, Theme.Space.edge)
        .frame(width: 196)
        .contentShape(Rectangle())
        // The arrow keys and the first letter move through it, as in a system sidebar.
        .focusable(interactions: .edit).focused($sidebarFocused).focusEffectDisabled()
        .onAppear { sidebarFocused = true }
        .onMoveCommand { direction in
            if direction == .up { open(vm.selectedSection.next(by: -1)) } else if direction == .down { open(vm.selectedSection.next(by: 1)) }
        }
        .onKeyPress(characters: .letters) { press in
            guard let section = vm.selectedSection.next(startingWith: press.characters) else { return .ignored }
            open(section)
            return .handled
        }
        .accessibilityElement(children: .contain)
    }

    private func open(_ section: SettingsSidebarSection) {
        guard section != vm.selectedSection else { return }
        vm.stopShortcutCapture()
        vm.selectedSection = section
    }

    private func sidebarRow(_ section: SettingsSidebarSection) -> some View {
        let isSelected = vm.selectedSection == section
        return Button {
            open(section)
            sidebarFocused = true
        } label: {
            HStack(spacing: 9) {
                Image(systemName: section.symbolName).font(.system(size: 14)).frame(width: 20)
                    .foregroundStyle(isSelected ? Theme.Ink.primary : Theme.Ink.secondary)
                Text(section.title).fontWeight(isSelected ? .semibold : .regular)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Theme.Space.tight).frame(height: 32)
            .card(section.rawValue, rest: isSelected ? Theme.Fill.prominent : 0, hover: isSelected ? Theme.Fill.prominent : Theme.Fill.group,
                  radius: Theme.Corner.small, hovered: $hover.id)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    @ViewBuilder private var page: some View {
        switch vm.selectedSection {
        case .general: generalPage
        case .keybinds: shortcutsPage
        case .audio: audioPage
        case .text: textPage
        case .dictionary: dictionaryPage
        case .snippets: snippetsPage
        case .apps: appProfilesPage
        case .polish: polishPage
        case .models: modelsPage
        case .privacy: privacyPage
        }
    }

    // MARK: - Shared rows

    private func rowLabel(_ title: String, _ detail: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            if let detail {
                Text(detail).font(Theme.Font.detail).foregroundStyle(Theme.Ink.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func toggleRow(_ title: String, _ detail: String? = nil, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) { rowLabel(title, detail) }.toggleStyle(ThemeSwitchStyle()).row(detail: detail != nil)
    }

    private func choiceRow<Value: Hashable>(_ title: String, _ detail: String?, _ selection: Binding<Value>,
                                            _ options: [(value: Value, name: String)]) -> some View {
        LabeledContent { ChoiceMenu(title: title, selection: selection, options: options) } label: { rowLabel(title, detail) }
            .row(detail: detail != nil)
    }

    private func choiceRow<Value: Hashable>(_ title: String, _ selection: Binding<Value>, _ options: [(value: Value, name: String)]) -> some View {
        choiceRow(title, nil, selection, options)
    }

    private func note(_ text: String) -> some View {
        Text(text).font(Theme.Font.detail).foregroundStyle(Theme.Ink.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func deleteButton(_ name: String, action: @escaping () -> Void) -> some View {
        Button(role: .destructive, action: action) { Image(systemName: "trash") }
            .buttonStyle(.themeIcon).help("Delete").accessibilityLabel("Delete \(name)")
    }

    private func emptyRow(_ text: String) -> some View {
        Text(text).foregroundStyle(Theme.Ink.secondary).multilineTextAlignment(.center)
            .frame(maxWidth: .infinity).padding(.vertical, 18)
    }

    // MARK: - General

    @ViewBuilder private var generalPage: some View {
        CardGroup {
            choiceRow("Language", vm.setting(\.defaultLanguage), DictationLanguageMode.allCases.map { ($0, $0.displayNameEnglish) })
            toggleRow("Open at login", isOn: Binding(get: { vm.draft.launchAtLogin }, set: { vm.setLaunchAtLogin($0) }))
        }

        CardGroup("On screen") {
            choiceRow("Recording indicator", vm.setting(\.hudPosition),
                      [(.bottomCenter, "Bottom of the screen"), (.topCenter, "Top of the screen")])
            toggleRow("Show language in menu bar", isOn: vm.setting(\.showLanguageInMenuBar))
        }

        CardGroup("Permissions") {
            accessRow("Microphone", "Records only while you dictate", ready: vm.micAuthorized,
                      action: vm.openMicrophoneSettings)
            accessRow("Accessibility", "Pastes the text into other apps", ready: vm.axAuthorized && vm.postEventAuthorized,
                      action: vm.openAccessibilitySettingsAndWatch)
        }

        CardGroup {
            DisclosureGroup("Troubleshooting") {
                VStack(alignment: .leading, spacing: Theme.Space.edge) {
                    autoPasteTest
                    diagnostics
                }.padding(.top, Theme.Space.tight).padding(.bottom, Theme.Space.tight)
            }.row()
        }
    }

    private func accessRow(_ title: String, _ detail: String, ready: Bool, action: @escaping () -> Void) -> some View {
        LabeledContent {
            if ready {
                HStack(spacing: 5) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.Ink.success)
                    Text("Allowed")
                }
            } else {
                Button("Allow…", action: action)
            }
        } label: { rowLabel(title, detail) }.row(detail: true)
    }

    private var autoPasteTest: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                AutoPasteTestFieldRepresentable(text: $vm.autoPasteTestFieldText, focusTrigger: vm.autoPasteFocusTrigger,
                                                placeholder: "A test phrase will appear here")
                    .frame(height: 18).field()
                Button(vm.isRunningAutoPasteTest ? "Testing…" : "Test auto-paste") { vm.runAutoPasteSelfTest() }
                    .disabled(vm.isRunningAutoPasteTest)
            }
            if let status = vm.autoPasteTestStatus {
                Text(status).font(Theme.Font.detail).foregroundStyle(vm.autoPasteTestSucceeded == false ? Theme.Ink.caution : Theme.Ink.secondary)
            }
        }
    }

    private var diagnostics: some View {
        let d = vm.permissionDiagnostics
        return VStack(alignment: .leading, spacing: 3) {
            Text("Accessibility \(d.axTrusted ? "on" : "off") · Paste events \(d.postEventTrusted ? "on" : "off")")
            Text("\(d.appPath) · \(d.bundleID) · PID \(d.processID)")
            Text("\(d.signatureStatus) · CDHash \(d.cdHashShort)")
            Text(d.designatedRequirement).lineLimit(2)
            if !d.isTCCStableSignature {
                Text("This build has a temporary signature. Accessibility must be allowed again after every update.")
                    .foregroundStyle(Theme.Ink.caution)
            }
        }
        .font(.system(size: 10.5, design: .monospaced))
        .foregroundStyle(Theme.Ink.secondary)
        .textSelection(.enabled)
    }

    // MARK: - Shortcuts

    private func shortcutRow(_ slot: SettingsViewModel.RecordingSlot, _ detail: String, enabled: Binding<Bool>? = nil) -> some View {
        let recording = vm.activeShortcutCapture == slot
        let current = vm.draft[keyPath: slot.setting]
        return HStack(spacing: 10) {
            rowLabel(slot.title, detail)
            Spacer()
            if vm.lastSavedShortcutSlot == slot {
                Image(systemName: "checkmark").foregroundStyle(Theme.Ink.success).accessibilityLabel("Saved")
            }
            if !recording && current != slot.standard {
                Button { vm.resetSingleShortcut(slot) } label: { Image(systemName: "arrow.uturn.backward") }
                    .buttonStyle(.themeIcon)
                    .help("Back to \(slot.standard.compactDisplay)").accessibilityLabel("Reset \(slot.title)")
            }
            Button { vm.toggleShortcutCapture(for: slot) } label: {
                Group {
                    if recording { Text("Press keys…").foregroundStyle(Theme.Ink.accent) }
                    else { KeycapShortcutView(binding: current, compact: true) }
                }
                .padding(.horizontal, 6).frame(height: 28)
                .card(slot.title, rest: recording ? Theme.Fill.card : 0, hover: Theme.Fill.card,
                      radius: Theme.Corner.icon, hovered: $hover.id)
            }
            .buttonStyle(.plain)
            .help(recording ? "Click to stop" : "Click to change")
            .accessibilityLabel("\(slot.title) shortcut, \(current.compactDisplay)")
            .opacity(enabled?.wrappedValue == false ? 0.4 : 1)
            if let enabled {
                Toggle(slot.title, isOn: enabled).toggleStyle(ThemeSwitchStyle(showsLabel: false))
            }
        }.row(detail: true)
    }

    @ViewBuilder private var shortcutsPage: some View {
        CardGroup("Dictation") {
            shortcutRow(.primary, "Works in every app")
            choiceRow("How it works", vm.setting(\.interactionMode), [(.toggle, "Press to start and stop"), (.holdToTalk, "Hold while speaking")])
            if vm.draft.primaryHotkey.isSingleModifier && vm.draft.interactionMode == .toggle {
                toggleRow("Require a double tap", "Avoids starting by accident when the key is part of another shortcut",
                          isOn: vm.setting(\.doubleTapPrimary))
            }
            shortcutRow(.mixed, "Hebrew, Russian and English in one dictation")
            choiceRow("Mouse button", vm.draft.mouseButton == -1 ? nil : "The button keeps its normal action too", vm.setting(\.mouseButton),
                      [(-1, "Off"), (2, "Middle click"), (3, "Side button 1"), (4, "Side button 2")])
        }
        CardGroup("While dictating") {
            shortcutRow(.cancel, "Stops without pasting")
            shortcutRow(.mute, "Pauses the microphone in a long dictation", enabled: vm.setting(\.temporaryMuteEnabled))
        }
        CardGroup("After dictating") {
            shortcutRow(.recovery, "Copy, fix or retry it")
            shortcutRow(.polish, "Cleans up the last dictation", enabled: vm.setting(\.aiPolishEnabled))
        } footer: {
            HStack {
                Text("Click a shortcut to change it. A single key, such as Right ⌥, works too.").foregroundStyle(Theme.Ink.secondary)
                Spacer()
                Button("Reset all") { vm.resetShortcutsToDefaults() }
            }
        }
    }

    // MARK: - Audio

    private var microphoneNote: String? {
        if let uid = vm.draft.selectedMicrophoneUID {
            guard let input = vm.inputDevices.first(where: { $0.uid == uid }) else {
                return MicrophoneRoute.nextInput(preferredUID: uid, from: vm.inputDevices).map { "Not connected. \($0.name) records until it is back" }
                    ?? "Reconnect it, or choose another one"
            }
            return MicrophoneRoute.usesSoloMic(input.name) ? "Uses input 2, the XLR microphone, only" : nil
        }
        return MicrophoneRoute.passesOverBluetooth(in: vm.inputDevices)
            ? "The Mac’s own microphone records, so Bluetooth headphones keep their sound quality" : nil
    }

    private var microphoneChoices: [(value: String, name: String)] {
        var choices = [(value: AppSettings.systemDefaultDeviceKey, name: "Automatic")]
        if let uid = vm.draft.selectedMicrophoneUID, !vm.inputDevices.contains(where: { $0.uid == uid }) {
            choices.append((uid, "Disconnected microphone"))
        }
        return choices + vm.inputDevices.map { ($0.uid, $0.isBluetooth ? "\($0.name) (Bluetooth)" : $0.name) }
    }

    @ViewBuilder private var audioPage: some View {
        CardGroup("Microphone") {
            choiceRow("Input", microphoneNote, Binding(
                get: { vm.draft.selectedMicrophoneUID ?? AppSettings.systemDefaultDeviceKey },
                set: { value in
                    vm.draft.selectedMicrophoneUID = value == AppSettings.systemDefaultDeviceKey ? nil : value
                    vm.persist()
                }
            ), microphoneChoices)

            toggleRow("Reduce background noise", "Saved for this microphone. Best left off in a quiet room", isOn: Binding(
                get: { vm.draft.isNoiseFilterEnabled(forDeviceUID: vm.draft.selectedMicrophoneUID) },
                set: { vm.draft.setNoiseFilterEnabled($0, forDeviceUID: vm.draft.selectedMicrophoneUID); vm.persist() }
            ))
            toggleRow("Keep a USB interface ready", "Next dictation starts without the half-second wait. Lasts 5 minutes, microphone off",
                      isOn: vm.setting(\.keepInterfaceReady))
            LabeledContent {
                Button("Test…") {
                    let uid = vm.draft.selectedMicrophoneUID
                    let name = vm.inputDevices.first { $0.uid == uid }?.name ?? (uid == nil ? "Automatic" : "Disconnected")
                    vm.onOpenMicrophoneCheck?(uid, name) { enable in
                        vm.draft.setNoiseFilterEnabled(enable, forDeviceUID: uid)
                        vm.persist()
                    }
                }
            } label: { rowLabel("Compare with and without", "Records up to 20 seconds and shows both results") }.row(detail: true)
        }

        CardGroup("While dictating") {
            choiceRow("Music and other sound", Binding<Int>(
                get: { !vm.draft.muteSystemAudioDuringRecording ? 0 : vm.draft.duckOutput ? 1 : 2 },
                set: { choice in
                    vm.draft.muteSystemAudioDuringRecording = choice != 0
                    if choice != 0 { vm.draft.duckOutput = choice == 1 }
                    vm.persist()
                }
            ), [(0, "Leave as is"), (1, "Lower to 30%"), (2, "Mute")])
            toggleRow("Start and stop sounds", isOn: vm.setting(\.playSoundCuesEnabled))
        }
    }

    // MARK: - Text

    @ViewBuilder private var textPage: some View {
        CardGroup("Writing") {
            toggleRow("Clean up spacing and punctuation", isOn: vm.setting(\.naturalPunctuationEnabled))
            toggleRow("Voice commands", "New line, new paragraph and numbered lists", isOn: vm.setting(\.voiceCommands))
            if vm.draft.voiceCommands {
                DisclosureGroup("What to say") {
                    VStack(alignment: .leading, spacing: 10) {
                        Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 5) {
                            ForEach(VoiceCommands.help, id: \.self) { row in
                                GridRow { ForEach(row, id: \.self) { Text($0) } }
                            }
                        }.textSelection(.enabled)
                        note("Pause for about half a second before and after the phrase. Without the pauses, and always in terminals, it stays ordinary text.")
                    }.padding(.vertical, Theme.Space.tight)
                }.row()
            }
        }
        CardGroup("Pasting") {
            toggleRow("Add spaces around text at the cursor", isOn: vm.setting(\.smartSpacingEnabled))
            toggleRow("Paste through the clipboard when needed", "Your previous clipboard is put back afterwards",
                      isOn: vm.setting(\.allowClipboardFallback))
        }
    }

    // MARK: - Dictionary

    private var filteredDictionary: [DictionaryEntry] {
        let query = vm.dictionarySearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return vm.draft.dictionary }
        return vm.draft.dictionary.filter { item in
            item.writtenForm.lowercased().contains(query) || item.spokenForms.contains { $0.lowercased().contains(query) }
        }
    }

    @ViewBuilder private var dictionaryPage: some View {
        CardGroup("Add a word") {
            HStack(spacing: 8) {
                HintField("Heard as", text: $vm.newSpokenWord).onSubmit { vm.addDictionaryWord() }
                    .help("Separate several spellings with commas")
                Image(systemName: "arrow.right").foregroundStyle(Theme.Ink.secondary)
                HintField("Write as", text: $vm.newWrittenWord).onSubmit { vm.addDictionaryWord() }
                Button("Add") { vm.addDictionaryWord() }
                    .disabled(vm.newWrittenWord.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }.row(detail: true)
            // Options and a preview appear only while a word is being added.
            if !vm.newSpokenWord.isEmpty || !vm.newWrittenWord.isEmpty {
                HStack(spacing: 18) {
                    Toggle("Match Hebrew prefixes (ל, ב, מ, ה)", isOn: $vm.newAllowHebrewPrefixes).disabled(vm.newHintOnly)
                    Toggle("Hint only", isOn: $vm.newHintOnly).help("Helps recognition without replacing anything")
                }.row()
                HStack {
                    HintField("Try it in a sentence", text: $vm.previewInput)
                    Text(vm.newHintOnly ? "No replacement" : vm.rulePreview).lineLimit(1).foregroundStyle(Theme.Ink.secondary)
                        .frame(maxWidth: 220, alignment: .leading)
                }.row(detail: true)
            }
        } footer: {
            if let message = vm.dictionaryStatusMessage { note(message) }
        }

        CardGroup("Your words") {
            let words = filteredDictionary
            if words.isEmpty {
                emptyRow(vm.draft.dictionary.isEmpty ? "No words yet" : "No matches")
            }
            LazyVStack(spacing: 0) { ForEach(words) { item in
                HStack(spacing: 10) {
                    Toggle(item.writtenForm, isOn: vm.itemSetting(\.dictionary, item, \.isEnabled))
                        .toggleStyle(ThemeCheckStyle(showsLabel: false))
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(item.writtenForm).fontWeight(.medium)
                            if item.isPromptHintOnly { Text("Hint only").font(Theme.Font.detail).foregroundStyle(Theme.Ink.secondary) }
                        }
                        Text(item.spokenForms.joined(separator: ", ")).font(Theme.Font.detail).foregroundStyle(Theme.Ink.secondary)
                    }
                    Spacer()
                    deleteButton(item.writtenForm) {
                        vm.draft.dictionary.removeAll { $0.id == item.id }
                        vm.dictionaryStatusMessage = "Removed “\(item.writtenForm)”."
                        vm.persist()
                    }
                }.row(detail: true)
            } }
        } accessory: {
            HStack(spacing: Theme.Space.tight) {
                HintField("Search", text: $vm.dictionarySearchText).font(Theme.Font.body).frame(width: 170)
                Menu {
                    Button("Import…") { vm.importDictionaryFromFile() }
                    Button("Export…") { vm.exportDictionaryToFile() }.disabled(vm.draft.dictionary.isEmpty)
                } label: { Image(systemName: "ellipsis.circle") }
                    .themedMenu(icon: true).help("Import or export")
            }
        }

        CardGroup("Ready-made lists") {
            LabeledContent {
                Button("Open…") {
                    vm.vocabularyQuery = ""
                    vm.vocabularyVisible = true
                }.sheet(isPresented: $vm.vocabularyVisible) { VocabularySheet(vm: vm) }
            } label: {
                rowLabel("Biology and brands", vm.draft.vocabulary.biology && vm.draft.vocabulary.focus != .general
                         ? "Topic: \(vm.draft.vocabulary.focus.rawValue)" : "Spellings of study terms and product names")
            }.row(detail: true)
        }
    }

    // MARK: - Snippets

    @ViewBuilder private var snippetsPage: some View {
        CardGroup {
            toggleRow("Use snippets", "Say a short phrase, such as “my address”, and a text you saved is typed instead", isOn: vm.setting(\.snippetsEnabled))
        }
        if vm.draft.snippetsEnabled {
            CardGroup("Add a snippet") {
                HintField("Phrase to say", text: $vm.newSnippetTrigger).padding(.top, 10)
                HStack(alignment: .bottom, spacing: 8) {
                    HintField("Text to insert", text: $vm.newSnippetExpansion, axis: .vertical).lineLimit(1...4)
                    Button("Add") { vm.addSnippet() }
                        .disabled(vm.newSnippetTrigger.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                  || vm.newSnippetExpansion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }.padding(.top, Theme.Space.tight).padding(.bottom, 10)
            } footer: {
                if let message = vm.snippetStatusMessage { note(message) }
            }
            CardGroup("Your snippets") {
                if vm.draft.snippets.isEmpty { emptyRow("No snippets yet") }
                ForEach(vm.draft.snippets) { item in
                    HStack(spacing: 10) {
                        Toggle(item.triggerPhrase, isOn: vm.itemSetting(\.snippets, item, \.isEnabled))
                            .toggleStyle(ThemeCheckStyle(showsLabel: false))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.triggerPhrase).fontWeight(.medium)
                            Text(item.expansionText).font(Theme.Font.detail).foregroundStyle(Theme.Ink.secondary).lineLimit(2)
                        }
                        Spacer()
                        deleteButton(item.triggerPhrase) {
                            vm.draft.snippets.removeAll { $0.id == item.id }
                            vm.persist()
                        }
                    }.row(detail: true)
                }
            } accessory: {
                Button("Add study prompts") { vm.addStudySnippets() }
                    .help("Adds ready-made Hebrew prompts for studying with AI. Your own snippets are not changed.")
            }
        }
    }

    // MARK: - App profiles

    @ViewBuilder private var appProfilesPage: some View {
        CardGroup {
            toggleRow("Use app profiles", "Different behavior in one app, such as always English in Mail or no final period in WhatsApp",
                      isOn: vm.setting(\.appProfilesEnabled))
        }
        if vm.draft.appProfilesEnabled {
            ForEach(vm.draft.appProfiles) { profile in
                CardGroup {
                    HStack {
                        Toggle(isOn: vm.itemSetting(\.appProfiles, profile, \.isEnabled)) {
                            Text(profile.appDisplayName).fontWeight(.medium)
                        }.toggleStyle(ThemeSwitchStyle())
                        deleteButton(profile.appDisplayName) {
                            vm.draft.appProfiles.removeAll { $0.id == profile.id }
                            vm.persist()
                        }
                    }.row()
                    if profile.isEnabled {
                        choiceRow("Language", vm.itemSetting(\.appProfiles, profile, \.languageOverride),
                                  [(nil, "Same as in General")] + DictationLanguageMode.allCases.map { ($0, $0.displayNameEnglish) })
                        choiceRow("Final period", vm.itemSetting(\.appProfiles, profile, \.trailingPeriodPolicy),
                                  TrailingPeriodPolicy.allCases.map { ($0, $0.displayNameEnglish) })
                        toggleRow("Leave punctuation as recognized", "For code",
                                  isOn: vm.itemSetting(\.appProfiles, profile, \.disablePunctuationCleanup))
                    }
                }
            }
            VStack(alignment: .leading, spacing: Theme.Space.tight) {
                Menu {
                    ForEach(vm.runningAppsForProfiles, id: \.bundleID) { app in
                        Button(app.name) { vm.addOrFocusAppProfile(bundleID: app.bundleID, displayName: app.name) }
                    }
                    Divider()
                    Button("Choose from Applications…") { vm.chooseAppFromDiskForProfile() }
                } label: { MenuTitle(text: "Add app") }.themedMenu()
                note("The Mix shortcut always overrides an app profile.")
            }
        }
    }

    // MARK: - Polish

    private var polishPage: some View {
        polishGroups.onChange(of: vm.draft.polishPreferences) { _, _ in vm.saveStyle() }
    }

    @ViewBuilder private var polishGroups: some View {
        CardGroup {
            toggleRow("Polish", "Cleans up or formats a dictation when you ask for it", isOn: vm.setting(\.aiPolishEnabled))
            choiceRow("Model", "Also used by Smart Check", vm.setting(\.aiPolishModel), AIPolishModel.allCases.map { model in
                (model, model.displayNameEnglish + (vm.polishModelInstalled[model] == false ? " · not installed" : ""))
            })
        } footer: {
            note("Runs on this Mac. Numbers, names, links and negations are checked before you copy.")
        }
        if vm.draft.aiPolishEnabled {
            CardGroup {
                toggleRow("Pick the model by language", "DictaLM for Hebrew, Qwen3 for everything else",
                          isOn: $vm.draft.polishPreferences.chooseByLanguage)
                choiceRow("Start in", $vm.draft.polishPreferences.lastMode, AIPolishMode.polishModes.map { ($0, $0.displayNameEnglish) })
            }
            writingStyle
            personalInstructions
        }
    }

    private var writingStyle: some View {
        CardGroup("Writing style") {
            choiceRow("Tone", $vm.draft.polishPreferences.tone, PolishPreferences.Tone.allCases.map { ($0, $0.rawValue) })
            choiceRow("Editing", $vm.draft.polishPreferences.editing, PolishPreferences.Editing.allCases.map { ($0, $0.rawValue) })
            choiceRow("Filler words", $vm.draft.polishPreferences.fillers, PolishPreferences.Fillers.allCases.map { ($0, $0.rawValue) })
            choiceRow("Punctuation", $vm.draft.polishPreferences.punctuation, PolishPreferences.Punctuation.allCases.map { ($0, $0.rawValue) })
            toggleRow("Shorten repeated ideas", isOn: $vm.draft.polishPreferences.concise)
        } accessory: {
                Menu {
                    ForEach(PolishPreferences.Preset.allCases, id: \.self) { preset in
                        Button(preset.rawValue) {
                            vm.draft.polishPreferences.apply(preset)
                            vm.styleNotice = "\(preset.rawValue) · Your personal instructions were kept."
                        }
                    }
                    Divider()
                    Button("Save my style") {
                        vm.draft.savedWritingStyle = vm.draft.polishPreferences
                        vm.settingsStore.update { $0.savedWritingStyle = vm.draft.savedWritingStyle }
                        vm.styleNotice = "Style saved on this Mac, including your instructions."
                    }
                    Button("Restore my style") {
                        if let saved = vm.draft.savedWritingStyle {
                            vm.draft.polishPreferences = saved
                            vm.styleNotice = "Personal style restored."
                        }
                    }.disabled(vm.draft.savedWritingStyle == nil)
                    Button("Forget saved style") {
                        vm.draft.savedWritingStyle = nil
                        vm.settingsStore.update { $0.savedWritingStyle = nil }
                        vm.styleNotice = "Saved copy removed. The current settings still apply."
                    }.disabled(vm.draft.savedWritingStyle == nil)
                } label: { MenuTitle(text: "Presets") }.themedMenu()
        } footer: {
            if !vm.styleNotice.isEmpty { note(vm.styleNotice) }
        }
    }

    private var personalInstructions: some View {
        CardGroup("Personal instructions") {
            TextEditor(text: Binding(get: { vm.draft.polishPreferences.instructions }, set: {
                vm.draft.polishPreferences.instructions = PolishPreferences.clean($0)
                vm.styleNotice = ""
            })).font(Theme.Font.body).frame(height: 90).scrollContentBackground(.hidden).field().padding(.top, 10)
            HStack {
                Button("Import .md or .txt…") { vm.loadStyle() }
                Button("Clear") { vm.draft.polishPreferences.instructions = ""; vm.styleNotice = "" }
                    .disabled(vm.draft.polishPreferences.instructions.isEmpty)
                Spacer()
                note("\(vm.draft.polishPreferences.instructions.count) of 1,200").monospacedDigit()
            }.padding(.vertical, Theme.Space.tight)
        }
    }

    // MARK: - Models

    private func modelPicker(_ title: String, _ key: WritableKeyPath<AppSettings, String>, _ language: DictationLanguageMode) -> some View {
        choiceRow(title, vm.setting(key), vm.modelChoices(for: language, chosen: vm.draft[keyPath: key]).map { ($0.id, $0.name) })
    }

    @ViewBuilder private var modelsPage: some View {
        CardGroup("Speech recognition") {
            modelPicker("Hebrew", \.hebrewModelID, .hebrew)
            modelPicker("Russian, English, Mix", \.multilingualModelID, .mixed)
            toggleRow("Free memory when idle",
                      "Unloads the main model after 10 quiet minutes. The next dictation starts about half a second later",
                      isOn: vm.setting(\.unloadIdleModel))
        }
        CardGroup("Speech models") {
            ForEach(vm.modelStatuses, id: \.descriptor.id) { status in
                LabeledContent {
                    HStack(spacing: 10) {
                        if status.isHealthy {
                            let bytes = status.descriptor.files.compactMap(\.expectedBytes).reduce(0, +)
                            Text(bytes > 0 ? ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) : "Imported")
                        } else {
                            Text(status.statusMessageHebrew).foregroundStyle(status.isInstalled ? Theme.Ink.caution : Theme.Ink.secondary)
                        }
                        if !status.descriptor.isVerifiedSource {
                            Button("Remove") { vm.removeCustomModel(id: status.descriptor.id) }
                        }
                    }
                } label: {
                    Text(status.descriptor.displayNameHebrew).foregroundStyle(status.isHealthy ? Theme.Ink.primary : Theme.Ink.secondary)
                }.row()
            }
        } accessory: {
            Button("Import model…") { vm.importModelFromDisk() }
        } footer: {
            if let message = vm.importMessage { note(message) }
        }
    }

    // MARK: - Privacy

    private var recordingsNote: String {
        let kept = "Only on this Mac, at most \(ByteCountFormatter.string(fromByteCount: Int64(RecordingLog.maxBytes), countStyle: .file)). Each one is deleted after two weeks."
        guard vm.draft.keepsRecordings(), let end = vm.draft.recordingsUntil else { return kept }
        return "Stops by itself on \(end.formatted(.dateTime.day().month(.wide).locale(Locale(identifier: "en_US")))). " + kept
    }

    @ViewBuilder private var privacyPage: some View {
        CardGroup {
            toggleRow("Keep recent dictations", "Text only: the last 100, and everything from the last day",
                      isOn: vm.setting(\.saveTranscriptHistory))
                .disabled(vm.draft.strictZeroRetentionAfterDelivery)
            toggleRow("Keep audio for 30 seconds", "Lets you retry the last dictation in another language",
                      isOn: vm.setting(\.keepTransientAudioForRetry))
        } footer: {
            note("Everything stays on this Mac. Turning history off keeps earlier dictations until you delete them in History.")
        }
        CardGroup {
            toggleRow("Forget everything right after pasting", "Nothing is added to History or to the recordings, even if they are on",
                      isOn: vm.setting(\.strictZeroRetentionAfterDelivery))
        }
        CardGroup {
            toggleRow("Keep recordings for two weeks", "The sound and the text of each dictation, to find out why a text came out wrong",
                      isOn: Binding(get: { vm.draft.keepsRecordings() }, set: { on in
                          vm.setting(\.recordingsUntil).wrappedValue = on ? Date().addingTimeInterval(RecordingLog.days * 86400) : nil
                      }))
                .disabled(vm.draft.strictZeroRetentionAfterDelivery)
            if vm.recordingsUsage.count > 0 {
                LabeledContent {
                    HStack(spacing: 8) {
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([RecordingLog().folder]) }
                        Button("Delete all", role: .destructive) { vm.confirmsRecordingDeletion = true }
                    }
                } label: {
                    rowLabel("\(vm.recordingsUsage.count) saved", ByteCountFormatter.string(fromByteCount: Int64(vm.recordingsUsage.bytes), countStyle: .file))
                }.row(detail: true)
            }
        } footer: {
            note(recordingsNote)
        }
        .onAppear { vm.recordingsUsage = RecordingLog().usage() }
        .confirmationDialog("Delete all recordings?", isPresented: $vm.confirmsRecordingDeletion) {
            Button("Delete", role: .destructive) {
                try? RecordingLog.remove(nil, in: SettingsStore.defaultAppSupportDirectory)
                vm.recordingsUsage = RecordingLog().usage()
            }
        } message: { Text("The text in History stays.") }
    }
}

private struct AutoPasteTestFieldRepresentable: NSViewRepresentable {
    @Binding var text: String
    let focusTrigger: Int
    let placeholder: String

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: AutoPasteTestFieldRepresentable
        var lastFocusTrigger: Int = 0

        init(_ parent: AutoPasteTestFieldRepresentable) {
            self.parent = parent
        }

        func controlTextDidChange(_ obj: Notification) {
            if let field = obj.object as? NSTextField {
                parent.text = field.stringValue
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.placeholderAttributedString = NSAttributedString(string: placeholder, attributes: [
            .foregroundColor: NSColor(Theme.Ink.secondary), .font: NSFont.systemFont(ofSize: 13)])
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.textColor = .white
        field.font = .systemFont(ofSize: 13)
        field.delegate = context.coordinator
        field.stringValue = text
        return field
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        context.coordinator.parent = self
        if nsView.stringValue != text {
            nsView.stringValue = text
        }
        if context.coordinator.lastFocusTrigger != focusTrigger {
            context.coordinator.lastFocusTrigger = focusTrigger
            DispatchQueue.main.async {
                nsView.window?.makeFirstResponder(nsView)
            }
        }
    }
}

