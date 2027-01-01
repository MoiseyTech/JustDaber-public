import SwiftUI
import AppKit
import JustDaberCore
import JustDaberProcessing

@MainActor
final class FixAndRememberViewModel: ObservableObject {
    let originalText: String
    @Published var editedText: String
    @Published var manualSpoken: String = ""
    @Published var manualWritten: String = ""
    @Published var hintOnly: Bool = false
    @Published var allowHebrewPrefixes: Bool = true
    @Published var feedbackMessage: String?

    var existingRules = [DictionaryEntry]()
    var copyOnce: ((String) -> Void)?
    let onSaveRule: (DictionaryEntry, String) -> Void
    let onClose: () -> Void

    init(
        originalText: String,
        onSaveRule: @escaping (DictionaryEntry, String) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.originalText = originalText
        self.editedText = originalText
        self.onSaveRule = onSaveRule
        self.onClose = onClose
    }

    func updateExtractionFromEdit() {
        manualSpoken = ""
        manualWritten = ""
        switch WordCorrectionExtractor.extract(originalText: originalText, editedText: editedText) {
        case .valid(let spoken, let written):
            manualSpoken = spoken
            manualWritten = written
            feedbackMessage = nil
        case .noChangeDetected:
            feedbackMessage = nil
        case .tooManyWordsChanged:
            feedbackMessage = "Tip: edit a single word or short phrase (up to 4 words), or fill in the rule fields below."
        case .negationSafetyBlocked:
            feedbackMessage = "For safety, negation words (like 'לא'/'אל'/'not') cannot be saved as automatic replacements."
            manualSpoken = ""
            manualWritten = ""
        }
    }

    func commitSave() {
        let spoken = DictionaryImportExport.normalizeWhitespace(manualSpoken)
        let written = DictionaryImportExport.normalizeWhitespace(manualWritten)
        guard !spoken.isEmpty, !written.isEmpty else {
            feedbackMessage = "Edit the misrecognized word above or fill in both fields below."
            return
        }
        if case .negationSafetyBlocked = WordCorrectionExtractor.extract(originalText: spoken, editedText: written) {
            feedbackMessage = "Negation words cannot be saved as permanent dictionary replacements."
            return
        }

        if existingRules.contains(where: { item in
            item.writtenForm.caseInsensitiveCompare(written) != .orderedSame &&
            item.spokenForms.contains { $0.caseInsensitiveCompare(spoken) == .orderedSame }
        }) {
            feedbackMessage = "That spelling has a different rule. Use Copy once or review the Dictionary."
            return
        }
        let entry = DictionaryEntry(
            spokenForms: [spoken],
            writtenForm: written,
            isPromptHintOnly: hintOnly,
            allowHebrewPrefixes: allowHebrewPrefixes,
            isEnabled: true
        )
        let copy: String
        if editedText == originalText && !hintOnly {
            copy = LocalTextProcessor().process(rawText: originalText, language: .mixed, dictionary: [entry],
                                                naturalPunctuation: false, forceTrailingPeriod: false).processed
        } else {
            copy = editedText
        }
        onSaveRule(entry, copy)
    }
}

struct FixAndRememberRootView: View {
    @ObservedObject var vm: FixAndRememberViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HintField("Dictated text", text: $vm.editedText, axis: .vertical, isRightToLeft: DictationOutput.rightToLeft(vm.editedText))
                .lineLimit(1...5)
                .font(Theme.Font.reading)
                .onChange(of: vm.editedText) { _, _ in vm.updateExtractionFromEdit() }

            VStack(alignment: .leading, spacing: 6) {
                Text("Correct the word above, or fill in the rule").font(Theme.Font.detail).foregroundStyle(Theme.Ink.secondary)
                HStack(spacing: 8) {
                    HintField("Heard as", text: $vm.manualSpoken)
                    Image(systemName: "arrow.right").foregroundStyle(Theme.Ink.secondary)
                    HintField("Write as", text: $vm.manualWritten)
                }
            }

            DisclosureGroup("Options") {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("Also match Hebrew prefixes (ל, ב, מ, ה)", isOn: $vm.allowHebrewPrefixes).disabled(vm.hintOnly)
                    Toggle("Only a hint, no automatic replacement", isOn: $vm.hintOnly)
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, Theme.Space.tight)
            }
            if let msg = vm.feedbackMessage {
                Text(msg)
                    .font(Theme.Font.detail)
                    .foregroundStyle(Theme.Ink.caution)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Button("Cancel") {
                    vm.onClose()
                }
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                Spacer()
                Button("Copy once") {
                    vm.copyOnce?(vm.editedText)
                }.disabled(vm.editedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Save & Copy") {
                    vm.commitSave()
                }
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .buttonStyle(.themeMain)
            }
        }
        .padding(Theme.Space.group)
        .frame(width: 470)
        .themedWindow()
    }
}

@MainActor
public final class FixAndRememberWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?

    public func close() { window?.close() }

    public func windowWillClose(_ notification: Notification) {
        window?.contentView = nil
        window = nil
    }

    public func present(
        originalText: String,
        settings: AppSettings,
        onCopyOnce: @escaping (String) -> Void,
        onSaveRule: @escaping (DictionaryEntry, String) -> Void
    ) {
        window?.close()
        window = nil

        let vm = FixAndRememberViewModel(
            originalText: originalText,
            onSaveRule: { [weak self] entry, updatedSentence in
                onSaveRule(entry, updatedSentence)
                self?.window?.close()
                self?.window = nil
            },
            onClose: { [weak self] in
                self?.window?.close()
                self?.window = nil
            }
        )

        vm.existingRules = settings.dictionary
        vm.copyOnce = { [weak self] edited in
            onCopyOnce(edited)
            self?.close()
        }
        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 470, height: 270),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        w.title = "Fix & Remember"
        w.delegate = self
        w.isRestorable = false
        w.center()
        w.isReleasedWhenClosed = false
        Theme.dress(w)
        w.contentView = NSHostingView(rootView: FixAndRememberRootView(vm: vm))
        self.window = w

        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }
}
