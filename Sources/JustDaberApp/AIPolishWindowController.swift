import SwiftUI
import AppKit
import JustDaberCore
import JustDaberProcessing
import JustDaberEngines

@MainActor
final class AIPolishViewModel: ObservableObject {
    enum State: Equatable {
        case running
        case ready(AIPolishOutcome)
        case failed(String)
        case cancelled
    }

    var preferences = PolishPreferences()
    var didSelect: ((AIPolishMode) -> Void)?
    let originalText: String
    let model: AIPolishModel
    let dictionaryEntries: [DictionaryEntry]
    @Published var selectedMode: AIPolishMode = .quickClean
    @Published var state: State = .running
    @Published var confirmAlternative = false
    var alternative: TerminologyReview.Option?

    func copyAlternative() {
        guard let alternative, selectedMode == .smartCheck else { return }
        cancelRunning()
        onApplyPolished(alternative.text)
    }

    private let polishService: LocalAIPolishService
    private let onApplyPolished: (String) -> Void
    private let onUseOriginal: () -> Void
    private var activeTask: Task<Void, Never>?

    init(
        originalText: String,
        model: AIPolishModel,
        dictionaryEntries: [DictionaryEntry] = [],
        polishService: LocalAIPolishService,
        onApplyPolished: @escaping (String) -> Void,
        onUseOriginal: @escaping () -> Void
    ) {
        self.originalText = originalText
        self.model = model
        self.dictionaryEntries = dictionaryEntries
        self.polishService = polishService
        self.onApplyPolished = onApplyPolished
        self.onUseOriginal = onUseOriginal
    }

    func runPolish() {
        activeTask?.cancel()
        state = .running
        let mode = selectedMode
        let text = originalText
        let chosenModel = model
        let dict = dictionaryEntries

        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let outcome = try await self.polishService.polish(
                    text: text,
                    mode: mode,
                    model: chosenModel,
                    preferences: self.preferences,
                    dictionaryEntries: dict
                )
                guard !Task.isCancelled else { return }
                self.state = .ready(outcome)
            } catch let err as AIPolishError {
                guard !Task.isCancelled else { return }
                if case .cancelledForNewDictation = err {
                    self.state = .cancelled
                } else {
                    self.state = .failed(err.localizedDescription)
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.state = .failed(error.localizedDescription)
            }
        }
    }

    func selectMode(_ mode: AIPolishMode) {
        guard selectedMode != mode else { return }
        selectedMode = mode
        didSelect?(mode)
        runPolish()
    }

    func cancelRunning() {
        activeTask?.cancel()
        activeTask = nil
        // The service cancels only the matching run when this task is cancelled.
    }

    func applyPolished() {
        guard case .ready(let outcome) = state, outcome.factGuard.passed else { return }
        cancelRunning()
        onApplyPolished(outcome.safeOutputText)
    }

    func useOriginal() {
        cancelRunning()
        onUseOriginal()
    }
}


struct AIPolishRootView: View {
    private static func changedWords(_ outcome: AIPolishOutcome) -> (String, String) {
        func words(_ s: String) -> [String] {
            s.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        }
        let a = words(outcome.originalText), b = words(outcome.safeOutputText)
        let diff = b.difference(from: a)
        let removed = diff.removals.reversed().compactMap { change -> String? in
            if case .remove(_, let word, _) = change { return word }
            return nil
        }
        let added = diff.insertions.compactMap { change -> String? in
            if case .insert(_, let word, _) = change { return word }
            return nil
        }
        return (removed.joined(separator: " · "), added.joined(separator: " · "))
    }

    @ObservedObject var vm: AIPolishViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if vm.selectedMode == .smartCheck {
                if let alternative = vm.alternative {
                    HStack {
                        Text("Did you mean \(alternative.label)?")
                        Spacer()
                        Button("Review that change…") { vm.confirmAlternative = true }
                            .alert("Copy only this change to the original?", isPresented: $vm.confirmAlternative) {
                                Button("Cancel", role: .cancel) {}
                                Button("Copy reviewed text") { vm.copyAlternative() }
                            } message: { Text(verbatim: alternative.text) }
                    }
                }
            } else {
                WindowSegments(title: "Mode", options: AIPolishMode.polishModes.map { ($0, $0.displayNameEnglish) },
                               selected: vm.selectedMode) { vm.selectMode($0) }
            }

            // Comparison Columns
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Original")
                        .foregroundStyle(Theme.Ink.secondary)
                    ScrollView {
                        DictationParagraphs(text: vm.originalText)
                            .font(Theme.Font.reading)
                            .textSelection(.enabled)
                    }
                    .padding(Theme.Space.edge)
                    .frame(maxWidth: .infinity, minHeight: 110, maxHeight: 180)
                    .group()
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(vm.selectedMode == .smartCheck ? "Suggestion" : "Polished")
                            .foregroundStyle(Theme.Ink.secondary)
                        Spacer()
                        if case .ready(let outcome) = vm.state {
                            Text(String(format: "%.1f s", outcome.durationMs / 1000.0))
                                .font(Theme.Font.detail).monospacedDigit().foregroundStyle(Theme.Ink.secondary)
                                .help(vm.model.displayNameEnglish)
                        }
                    }

                    ZStack {
                        switch vm.state {
                        case .running:
                            VStack(spacing: 8) {
                                ProgressView()
                                    .controlSize(.small)
                                Text(vm.selectedMode == .smartCheck ? "Checking…" : "Polishing…")
                                    .font(Theme.Font.detail)
                                    .foregroundStyle(Theme.Ink.secondary)
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)

                        case .ready(let outcome):
                            // Never render raw suspicious model output even in preview; show Original safely!
                            let shownPolished = outcome.isOutputSuspicious ? outcome.originalText : outcome.previewText
                            ScrollView {
                                DictationParagraphs(text: shownPolished)
                                    .font(Theme.Font.reading)
                                    .foregroundStyle(outcome.factGuard.passed ? Theme.Ink.primary : Theme.Ink.secondary)
                                    .textSelection(.enabled)
                            }
                            .padding(Theme.Space.edge)

                        case .failed(let message):
                            VStack(spacing: 6) {
                                Image(systemName: "exclamationmark.triangle")
                                    .foregroundStyle(Theme.Ink.caution)
                                Text(message)
                                    .font(Theme.Font.detail)
                                    .foregroundStyle(Theme.Ink.caution)
                                    .multilineTextAlignment(.center)
                                Button("Retry") { vm.runPolish() }
                            }
                            .padding(Theme.Space.edge)

                        case .cancelled:
                            Text("Cancelled for new dictation.")
                                .font(Theme.Font.detail)
                                .foregroundStyle(Theme.Ink.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 110, maxHeight: 180)
                    .group()
                }
            }

            if vm.selectedMode == .smartCheck, case .ready(let outcome) = vm.state,
               outcome.factGuard.passed, outcome.safeOutputText != outcome.originalText {
                let changes = Self.changedWords(outcome)
                HStack(spacing: 10) {
                    Text(verbatim: changes.0).foregroundStyle(Theme.Ink.secondary).strikethrough()
                    Image(systemName: "arrow.right").foregroundStyle(Theme.Ink.secondary)
                    Text(verbatim: changes.1).foregroundStyle(Theme.Ink.success).bold()
                }.lineLimit(1)
            }

            // Fact Guard Status Banner
            if case .ready(let outcome) = vm.state {
                HStack(spacing: 8) {
                    Image(systemName: outcome.factGuard.passed ? "checkmark.shield" : "exclamationmark.shield")
                        .foregroundStyle(outcome.factGuard.passed ? Theme.Ink.secondary : Theme.Ink.caution)
                    Text(vm.selectedMode == .smartCheck && outcome.factGuard.passed
                         ? (outcome.originalText == outcome.safeOutputText
                             ? "No clear mistake found. Some can still be missed."
                             : "Check the meaning and names before copying.")
                         : outcome.factGuard.summaryMessage)
                        .foregroundStyle(outcome.factGuard.passed ? Theme.Ink.secondary : Theme.Ink.caution)
                        .lineLimit(2)
                    Spacer()
                }
            }

            // Footer Actions: Always explicit approve ("Apply" / "Use Original")
            HStack(spacing: 10) {
                let canApply: Bool = {
                    if case .ready(let outcome) = vm.state { return outcome.factGuard.passed && (vm.selectedMode != .smartCheck || outcome.originalText != outcome.safeOutputText) }
                    return false
                }()
                let factGuardBlocked: Bool = {
                    if case .ready(let outcome) = vm.state { return !outcome.factGuard.passed }
                    return false
                }()

                if factGuardBlocked {
                    Button("Copy Original") {
                        vm.useOriginal()
                    }
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .buttonStyle(.themeMain)
                    .keyboardShortcut(vm.selectedMode == .smartCheck ? nil : .defaultAction)

                    Spacer()

                    Button(vm.selectedMode == .smartCheck ? "Copy Correction" : "Copy Polished") {
                        vm.applyPolished()
                    }
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(true)
                    .help("Disabled because Fact Guard detected altered facts or negations.")
                } else {
                    Button("Copy Original") {
                        vm.useOriginal()
                    }
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .keyboardShortcut(vm.selectedMode == .smartCheck ? nil : .cancelAction)

                    Spacer()

                    Button(vm.selectedMode == .smartCheck ? "Copy Correction" : "Copy Polished") {
                        vm.applyPolished()
                    }
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .buttonStyle(.themeMain)
                    .disabled(!canApply)
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(Theme.Space.group)
        .frame(width: 560)
        .themedWindow()
        .onAppear {
            vm.runPolish()
        }
        .onDisappear {
            vm.cancelRunning()
        }
    }
}

@MainActor
public final class AIPolishWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private var currentVM: AIPolishViewModel?

    public override init() { super.init() }

    public func windowWillClose(_ notification: Notification) {
        currentVM?.cancelRunning()
        currentVM = nil
        window?.contentView = nil
        window = nil
    }

    public func present(
        originalText: String,
        preferences: PolishPreferences,
        didSelectMode: @escaping (AIPolishMode) -> Void,
        model: AIPolishModel,
        dictionaryEntries: [DictionaryEntry] = [],
        termOption: TerminologyReview.Option? = nil,
        polishService: LocalAIPolishService,
        onApplyPolished: @escaping (String) -> Void,
        onUseOriginal: @escaping () -> Void
    ) {
        cancelForNewDictation()

        let vm = AIPolishViewModel(
            originalText: originalText,
            model: model,
            dictionaryEntries: dictionaryEntries,
            polishService: polishService,
            onApplyPolished: { [weak self] polished in
                onApplyPolished(polished)
                self?.closeWindow()
            },
            onUseOriginal: { [weak self] in
                onUseOriginal()
                self?.closeWindow()
            }
        )
        vm.alternative = termOption
        vm.preferences = preferences
        vm.selectedMode = preferences.lastMode
        vm.didSelect = didSelectMode
        self.currentVM = vm

        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 340),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        w.delegate = self
        w.isRestorable = false
        w.title = vm.selectedMode == .smartCheck ? "Smart Check" : "Polish"
        w.center()
        w.isReleasedWhenClosed = false
        Theme.dress(w)
        w.contentView = NSHostingView(rootView: AIPolishRootView(vm: vm))
        self.window = w

        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    /// Immediately cancels any running polish and closes preview when a new dictation starts (§19).
    public func cancelForNewDictation() {
        currentVM?.cancelRunning()
        closeWindow()
    }

    private func closeWindow() {
        window?.close()
        window = nil
        currentVM = nil
    }
}
