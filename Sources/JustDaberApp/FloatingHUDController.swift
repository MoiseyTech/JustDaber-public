import SwiftUI
import AppKit
import JustDaberCore

private final class NonActivatingHUDPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override var acceptsFirstResponder: Bool { false }
}

@MainActor
public final class HUDViewModel: ObservableObject {
    public enum CapsuleState: Equatable {
        /// The microphone is waking up and does not hear yet.
        case starting
        case recording
        case quiet
        case muted
        case processing
    }

    public enum Mode: Equatable {
        case hidden
        case capsule(state: CapsuleState, isMixedLanguage: Bool)
        case recoveryCard(item: RecoveredDictation, reason: String, showingRaw: Bool)
        case noticeBanner(message: String, isWarning: Bool)
    }

    @Published public var mode: Mode = .hidden
    @Published public var isPresented: Bool = false
    @Published var noticeSymbol = "checkmark.circle.fill"
    @Published public var position: HUDPosition = .bottomCenter
    @Published public var waveformBars: [Double] = HUDWaveformNormalizer.restingBars
    @Published public var retryResultText: String? = nil
    @Published public var retryResultLanguage: DictationLanguageMode? = nil
    @Published public var isRetryingLanguage: Bool = false
    @Published var retryFailure: String?
    @Published public var aiPolishEnabled: Bool = true

    public var onCopyRecoveryClicked: ((String) -> Void)?
    public var onPolishRecoveryClicked: ((RecoveredDictation) -> Void)?
    public var onFixAndRememberClicked: ((RecoveredDictation) -> Void)?
    public var onRetryInLanguageClicked: ((DictationLanguageMode) -> Void)?
    public var onDeleteRecoveryClicked: (() -> Void)?
    public var onDismissClicked: (() -> Void)?
    public var onOpenPermissionsClicked: (() -> Void)?
}

/// What the capsule shows in each state.
struct CapsuleLook: Equatable {
    enum Content: Equatable {
        case wave([Double], opacity: Double)
        case crossedMic(warning: Bool)
    }
    let content: Content
    let glow: Theme.Glow
    let strength: Double

    init(state: HUDViewModel.CapsuleState, isMixed: Bool, bars: [Double]) {
        glow = state == .quiet ? .quiet : .language(mixed: isMixed)
        switch state {
        case .starting: (content, strength) = (.wave(HUDWaveformNormalizer.restingBars, opacity: 0.5), 0.35)
        case .recording: (content, strength) = (.wave(bars, opacity: 1), Self.strength(of: bars))
        case .quiet: (content, strength) = (.crossedMic(warning: true), 0.7)
        case .muted: (content, strength) = (.crossedMic(warning: false), 0)
        case .processing: (content, strength) = (.wave(bars, opacity: 0.55), 0.6)
        }
    }

    /// The last four levels, a quarter of a second, so the light follows the voice and not every syllable.
    private static func strength(of bars: [Double]) -> Double {
        let recent = bars.suffix(4), rest = HUDWaveformNormalizer.rest
        guard !recent.isEmpty else { return 0.62 }
        let voice = (recent.reduce(0, +) / Double(recent.count) - rest) / (1 - rest)
        return 0.62 + 0.38 * min(1, max(0, voice))
    }
}

/// The recording capsule, 76x32 pt: no text and no buttons. It changes only with the voice or the state.
struct RecordingCapsuleView: View {
    let bars: [Double]
    let state: HUDViewModel.CapsuleState
    let isMixedLanguage: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var spokenState: String {
        switch state {
        case .starting: return "Starting microphone"
        case .recording: return "Listening"
        case .quiet: return "Microphone signal very low"
        case .muted: return "Muted"
        case .processing: return "Writing"
        }
    }

    var body: some View {
        let look = CapsuleLook(state: state, isMixed: isMixedLanguage, bars: bars)
        ZStack {
            // On its own, so the shadow is not drawn again with every level.
            Capsule().fill(.black).shadow(color: .black.opacity(0.25), radius: 5, x: 0, y: 2)
            GlowSurface(shape: Capsule(), glow: look.glow, strength: look.strength, shade: 0.30)
                .animation(Theme.motion(reduced: reduceMotion), value: state)
            switch look.content {
            case .wave(let levels, let opacity):
                WaveBars(levels: levels).fill(.white.opacity(opacity))
            case .crossedMic(let warning):
                Image(systemName: "mic.slash").font(.system(size: 15))
                    .foregroundStyle(warning ? Theme.Ink.warning : Theme.Ink.secondary)
            }
        }
        .frame(width: 76, height: 32)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spokenState)
    }
}

struct FloatingHUDRootView: View {
    @ObservedObject var vm: HUDViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private func cardButton(_ title: String, _ symbol: String? = nil, prominent: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let symbol { Image(systemName: symbol) }
                Text(title)
            }.fixedSize()
        }.buttonStyle(ThemeButtonStyle(kind: prominent ? .main : .normal, height: 28, size: 12))
    }

    @ViewBuilder private func mainButtons(_ item: RecoveredDictation, _ text: String) -> some View {
        cardButton("Copy", "doc.on.doc", prominent: true) { vm.onCopyRecoveryClicked?(text) }
        if item.blockReason == .accessibilityPermissionMissing || item.blockReason == .postEventPermissionMissing {
            cardButton("Allow pasting", "lock.open") { vm.onOpenPermissionsClicked?() }
        }
    }

    @ViewBuilder private func otherButtons(_ item: RecoveredDictation, _ reason: String, _ showingRaw: Bool) -> some View {
        cardButton("Fix & Remember") { vm.onFixAndRememberClicked?(item) }
        if vm.aiPolishEnabled { cardButton("Polish") { vm.onPolishRecoveryClicked?(item) } }
        if item.rawText != item.processedText || showingRaw {
            cardButton(showingRaw ? "Final" : "Raw") {
                vm.mode = .recoveryCard(item: item, reason: reason, showingRaw: !showingRaw)
            }
        }
    }

    private var deleteButton: some View {
        Button { vm.onDeleteRecoveryClicked?() } label: { Image(systemName: "trash") }
            .buttonStyle(.themeIcon).help("Delete").accessibilityLabel("Delete")
    }

    var body: some View {
        Group {
            switch vm.mode {
            case .hidden:
                EmptyView()

            case .capsule(let state, let isMixedLanguage):
                RecordingCapsuleView(
                    bars: vm.waveformBars,
                    state: state,
                    isMixedLanguage: isMixedLanguage
                )
                .scaleEffect(vm.isPresented || reduceMotion ? 1.0 : 0.78)
                .opacity(vm.isPresented ? 1.0 : 0.0)
                .offset(y: vm.isPresented || reduceMotion ? 0 : (vm.position == .bottomCenter ? 10 : -10))
                .animation(Theme.motion(reduced: reduceMotion), value: vm.isPresented)
                .padding(16)

            case .recoveryCard(let item, let reason, let showingRaw):
                let shownText = showingRaw ? item.rawText : item.processedText

                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .top, spacing: 8) {
                        Text(reason)
                            .font(Theme.Font.group)
                            .foregroundStyle(Theme.Ink.primary)
                            .padding(.top, 6)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        Button(action: { vm.onDismissClicked?() }) {
                            Image(systemName: "xmark").font(.system(size: 12))
                        }
                        .buttonStyle(.themeIcon).help("Close").accessibilityLabel("Close")
                    }

                    ScrollView {
                        DictationParagraphs(text: shownText)
                            .font(Theme.Font.reading)
                            .foregroundStyle(Theme.Ink.primary)
                    }
                    .frame(minHeight: 36, maxHeight: 130)

                    if let altText = vm.retryResultText, let altLang = vm.retryResultLanguage {
                        VStack(alignment: .leading, spacing: 5) {
                            HStack {
                                Text("Alternate (\(altLang.englishShortBadge)):")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(Theme.Ink.success)
                                    .lineLimit(1)
                                Spacer()
                                cardButton("Copy Alt") { vm.onCopyRecoveryClicked?(altText) }
                            }
                            DictationParagraphs(text: altText)
                                .font(Theme.Font.body)
                                .foregroundStyle(Theme.Ink.primary)
                                .lineLimit(3)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(Theme.Space.row)
                        .group()
                    }

                    if item.audioRetryExpiresAtMs != nil {
                        HStack(spacing: 6) {
                            Text(vm.isRetryingLanguage ? "Re-transcribing…" : vm.retryFailure ?? "Retry in:")
                                .font(Theme.Font.detail)
                                .foregroundStyle(Theme.Ink.secondary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                            ForEach(DictationLanguageMode.allCases) { lang in
                                if lang != item.languageUsed {
                                    cardButton(lang.englishShortBadge) { vm.onRetryInLanguageClicked?(lang) }
                                    .disabled(vm.isRetryingLanguage)
                                }
                            }
                        }
                    }

                    // With "Allow pasting" and "Raw" the buttons need a second row.
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) {
                            mainButtons(item, shownText)
                            otherButtons(item, reason, showingRaw)
                            Spacer(minLength: 0)
                            deleteButton
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) { mainButtons(item, shownText) }
                            HStack(spacing: 8) {
                                otherButtons(item, reason, showingRaw)
                                Spacer(minLength: 0)
                                deleteButton
                            }
                        }
                    }
                }
                .padding(14)
                .frame(width: 460)
                .background(surface(Theme.Corner.surface, .dictation, Theme.Strength.card))
                .scaleEffect(vm.isPresented || reduceMotion ? 1.0 : 0.94)
                .opacity(vm.isPresented ? 1.0 : 0.0)
                .animation(Theme.motion(reduced: reduceMotion), value: vm.isPresented)
                .padding(14)

            case .noticeBanner(let message, let isWarning):
                HStack(spacing: 10) {
                    Image(systemName: isWarning ? "exclamationmark.triangle" : vm.noticeSymbol)
                        .font(.system(size: 15))
                        .foregroundStyle(isWarning ? Theme.Ink.caution : Theme.Ink.success)
                    Text(message)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Theme.Ink.primary)
                        // One line, and two or more only for a long error.
                        .frame(width: message.count > 90 ? 560 : nil, alignment: .leading)
                        .fixedSize(horizontal: message.count <= 90, vertical: true)
                    Button(action: { vm.onDismissClicked?() }) {
                        Image(systemName: "xmark").font(.system(size: 11))
                    }
                    .buttonStyle(.themeIcon).accessibilityLabel("Close")
                }
                .padding(.leading, 14).padding(.trailing, 6)
                .padding(.vertical, message.count > 90 ? 8 : 0)
                .frame(minHeight: 40)
                .background(surface(Theme.Corner.notice, isWarning ? .quiet : .success, isWarning ? Theme.Strength.warning : Theme.Strength.success))
                .scaleEffect(vm.isPresented || reduceMotion ? 1.0 : 0.92)
                .opacity(vm.isPresented ? 1.0 : 0.0)
                .animation(Theme.motion(reduced: reduceMotion), value: vm.isPresented)
                .padding(14)
            }
        }
        .environment(\.colorScheme, .dark)
    }

    private func surface(_ corner: CGFloat, _ glow: Theme.Glow, _ strength: Double) -> some View {
        GlowSurface(shape: Theme.rounded(corner), glow: glow, strength: strength)
            .background(Theme.rounded(corner).fill(.black).shadow(color: .black.opacity(0.3), radius: 8, x: 0, y: 3))
    }
}

/// Manages the ultra-minimalist, click-through, non-focus-stealing floating HUD capsule & recovery card.
@MainActor
public final class FloatingHUDController {
    public let viewModel = HUDViewModel()
    private var panel: NonActivatingHUDPanel?
    private var autoHideTask: Task<Void, Never>?
    private var hideOrderOutTask: Task<Void, Never>?
    private var visibilityGeneration: UInt64 = 0
    private var lastPhase: SessionPhase = .idle
    private var isTemporarilyMuted: Bool = false
    public var hudPosition: HUDPosition {
        get { viewModel.position }
        set {
            viewModel.position = newValue
            repositionPanelIfVisible()
        }
    }

    private let showsPanel: Bool

    /// Tests pass false, so nothing appears on the screen.
    public init(showsPanel: Bool = true) { self.showsPanel = showsPanel }

    /// A notice about the dictation that is running, such as another microphone in use. It stays for its time.
    private var noticeIsForDictation = false

    public func updatePhase(_ phase: SessionPhase, isMuted: Bool? = nil) {
        quietFrames = 0
        lastPhase = phase
        if let m = isMuted {
            isTemporarilyMuted = m
        } else if case .idle = phase {
            isTemporarilyMuted = false
        } else if case .starting = phase {
            isTemporarilyMuted = false
        }

        if case .recording = phase, noticeIsForDictation, autoHideTask != nil, case .noticeBanner = viewModel.mode { return }

        // A notice shown while idle keeps its timer, or it would stay on the screen.
        if phase != .idle {
            autoHideTask?.cancel()
            autoHideTask = nil
        }

        switch phase {
        case .idle:
            viewModel.waveformBars = HUDWaveformNormalizer.restingBars
            if case .capsule = viewModel.mode {
                hide()
            }

        case .starting(_, let lang):
            viewModel.waveformBars = HUDWaveformNormalizer.restingBars
            show(mode: .capsule(state: .starting, isMixedLanguage: lang == .mixed))

        case .recording(_, let lang, _):
            if isTemporarilyMuted {
                viewModel.waveformBars = HUDWaveformNormalizer.restingBars
                show(mode: .capsule(state: .muted, isMixedLanguage: lang == .mixed))
            } else {
                show(mode: .capsule(state: .recording, isMixedLanguage: lang == .mixed))
            }

        case .finalizing(_, let lang):
            // The last wave stays, without moving.
            show(mode: .capsule(state: .processing, isMixedLanguage: lang == .mixed))

        case .delivering:
            break
        }
    }

    public func setTemporaryMuteState(_ muted: Bool) {
        isTemporarilyMuted = muted
        updatePhase(lastPhase, isMuted: muted)
    }

    private var quietFrames = 0
    private var levelFrames = 0
    private var levelPeak: Float = 0
    public func updateAudioLevel(_ rms: Float) {
        if case .recording = lastPhase, !isTemporarilyMuted,
           case .capsule(let state, let mixed) = viewModel.mode {
            quietFrames = rms < 0.00008 ? quietFrames + 1 : 0
            if quietFrames >= 150 && state == .recording {
                viewModel.mode = .capsule(state: .quiet, isMixedLanguage: mixed)
            } else if quietFrames == 0 && state == .quiet {
                viewModel.mode = .capsule(state: .recording, isMixedLanguage: mixed)
            }
        }
        guard case .recording = lastPhase else { return }
        // Levels arrive 50 times a second. Redrawing for a third of them looks the same and costs far less.
        levelPeak = max(levelPeak, rms)
        levelFrames += 1
        guard levelFrames >= 3 else { return }
        let bars = HUDWaveformNormalizer.nextBars(previous: viewModel.waveformBars, rms: levelPeak, isMuted: isTemporarilyMuted)
        levelFrames = 0
        levelPeak = 0
        if bars != viewModel.waveformBars { viewModel.waveformBars = bars }
    }

    public func showDeliverySuccess() {
        // Ultra-minimalist: text already landed at cursor, smoothly retract the capsule without noisy banners.
        hide()
    }

    public func showRecoveryCard(item: RecoveredDictation, reason: String) {
        autoHideTask?.cancel()
        viewModel.retryResultText = nil
        viewModel.retryResultLanguage = nil
        viewModel.isRetryingLanguage = false
        viewModel.retryFailure = nil
        show(mode: .recoveryCard(item: item, reason: reason, showingRaw: false))
    }

    func showRetryFailure(language: DictationLanguageMode) {
        viewModel.isRetryingLanguage = false
        viewModel.retryFailure = "No text in \(language.englishShortBadge). Try:"
        repositionPanelIfVisible()
    }

    public func updateRetryComparisonResult(text: String?, language: DictationLanguageMode) {
        viewModel.retryFailure = nil
        viewModel.isRetryingLanguage = false
        viewModel.retryResultText = text
        viewModel.retryResultLanguage = language
        repositionPanelIfVisible()
    }

    public func showError(_ message: String) {
        showBanner(message, isWarning: true, durationSeconds: 4.5)
    }

    public func showNotice(_ message: String, seconds: Double = 2.0, symbol: String = "checkmark.circle.fill") {
        viewModel.noticeSymbol = symbol
        showBanner(message, isWarning: false, durationSeconds: seconds)
    }

    private func showBanner(_ message: String, isWarning: Bool, durationSeconds: Double) {
        autoHideTask?.cancel()
        noticeIsForDictation = lastPhase != .idle
        show(mode: .noticeBanner(message: message, isWarning: isWarning))
        autoHideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(durationSeconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            guard let self, case .noticeBanner = self.viewModel.mode else { return }
            self.autoHideTask = nil
            // While recording, the capsule must come back. It is the only sign that the microphone is on.
            if self.lastPhase == .idle { self.hide() } else { self.updatePhase(self.lastPhase, isMuted: self.isTemporarilyMuted) }
        }
    }

    public func hide() {
        autoHideTask?.cancel()
        autoHideTask = nil
        hideOrderOutTask?.cancel()
        visibilityGeneration &+= 1
        let gen = visibilityGeneration

        guard viewModel.mode != .hidden else {
            panel?.orderOut(nil)
            return
        }

        withAnimation(Theme.motion(reduced: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)) {
            viewModel.isPresented = false
        }

        hideOrderOutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 230_000_000)
            guard !Task.isCancelled, let self, self.visibilityGeneration == gen else { return }
            self.viewModel.mode = .hidden
            self.panel?.orderOut(nil)
        }
    }

    private func show(mode: HUDViewModel.Mode) {
        if showsPanel { ensurePanelCreated() }
        hideOrderOutTask?.cancel()
        hideOrderOutTask = nil
        visibilityGeneration &+= 1

        let isClickThrough: Bool = {
            switch mode {
            case .capsule, .hidden:
                return true
            case .recoveryCard, .noticeBanner:
                return false
            }
        }()

        let wasHidden = (viewModel.mode == .hidden || !viewModel.isPresented)
        viewModel.mode = mode
        guard let panel else { return }

        panel.ignoresMouseEvents = isClickThrough
        repositionPanel(panel, mode: mode)
        panel.orderFrontRegardless()

        if wasHidden {
            viewModel.isPresented = false
            DispatchQueue.main.async { [weak self] in
                guard let self, self.viewModel.mode != .hidden else { return }
                withAnimation(Theme.motion(reduced: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)) {
                    self.viewModel.isPresented = true
                }
            }
        } else {
            viewModel.isPresented = true
        }
    }

    private func repositionPanelIfVisible() {
        guard let panel, viewModel.mode != .hidden else { return }
        repositionPanel(panel, mode: viewModel.mode)
    }

    private func repositionPanel(_ panel: NonActivatingHUDPanel, mode: HUDViewModel.Mode) {
        panel.contentView?.layoutSubtreeIfNeeded()
        let fitting: NSSize
        switch mode {
        case .capsule:
            // Fixed clean geometry: 76x32 capsule + 16pt padding on each side for unclipped soft shadow
            fitting = NSSize(width: 108, height: 64)
        case .hidden, .recoveryCard, .noticeBanner:
            fitting = panel.contentView?.fittingSize ?? NSSize(width: 300, height: 64)
        }

        let screen = Self.resolveActiveScreen()
        guard let vf = screen?.visibleFrame else { return }
        let x = vf.midX - (fitting.width / 2.0)
        let y: CGFloat
        switch viewModel.position {
        case .bottomCenter:
            // visibleFrame.minY sits right above the Dock; +4pt plus 16pt shadow padding floats cleanly ~20pt above Dock
            y = vf.minY + 4
        case .topCenter:
            y = vf.maxY - fitting.height - 4
        }
        panel.setFrame(NSRect(x: x, y: y, width: fitting.width, height: fitting.height), display: true)
    }

    /// Resolves the screen the user is actively working on (supports multi-monitor & full-screen Spaces cleanly).
    private static func resolveActiveScreen() -> NSScreen? {
        let mouseLoc = NSEvent.mouseLocation
        if let mouseScreen = NSScreen.screens.first(where: { $0.frame.contains(mouseLoc) }) {
            return mouseScreen
        }
        return NSScreen.main ?? NSScreen.screens.first
    }

    private func ensurePanelCreated() {
        guard panel == nil else { return }
        let p = NonActivatingHUDPanel(
            contentRect: NSRect(x: 0, y: 0, width: 108, height: 64),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isFloatingPanel = true
        p.becomesKeyOnlyIfNeeded = true
        p.worksWhenModal = true
        p.level = .statusBar
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = false
        p.ignoresMouseEvents = true
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        p.contentView = NSHostingView(rootView: FloatingHUDRootView(vm: viewModel))
        self.panel = p
    }
}
