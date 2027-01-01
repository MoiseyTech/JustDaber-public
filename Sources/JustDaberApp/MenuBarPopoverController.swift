import SwiftUI
import AppKit
import JustDaberCore
import JustDaberAudio
import JustDaberProcessing

/// The voice in the open menu. Separate, so a new level redraws the bars and not the whole menu.
@MainActor
final class MenuWave: ObservableObject {
    static let barCount = 14
    @Published private(set) var bars = Array(HUDWaveformNormalizer.restingBars.suffix(barCount))

    func take(_ levels: [Double]) {
        let latest = Array(levels.suffix(Self.barCount))
        if latest.count == Self.barCount, latest != bars { bars = latest }
    }
}

@MainActor
public final class MenuBarPopoverViewModel: ObservableObject {
    @Published public var phase: SessionPhase = .idle
    @Published public var isModelWarmReady: Bool = false
    @Published var modelLoadFailed = false
    @Published public var isTemporarilyMuted: Bool = false
    @Published public var temporaryMuteEnabled: Bool = true
    @Published public var activeLanguage: DictationLanguageMode = .hebrew
    @Published public var primaryHotkey: HotkeyBinding = .defaultPrimary
    @Published public var polishHotkey: HotkeyBinding = .defaultPolish
    @Published public var aiPolishEnabled: Bool = true
    @Published public var permissionsOK: Bool = true
    @Published var microphones: [AudioInputDevice] = []
    @Published var microphoneUID: String?
    /// What the next dictation records with.
    @Published var nextMicName: String?
    /// The chosen microphone is not there, so another one records.
    @Published var usesStandIn = false
    /// The input being recorded right now. It can differ from the choice, which applies to the next recording.
    @Published var recordingMicName: String?
    var currentInputName: (() -> String?)?
    @Published var micAuthorized = false
    var selectMicrophone: ((String?) -> Void)?
    func refreshInputs() {
        let devices = LiveAudioCapture.availableInputDevices()
        if microphones != devices { microphones = devices }
        let next = MicrophoneRoute.nextInput(preferredUID: microphoneUID, from: devices)
        if nextMicName != next?.name { nextMicName = next?.name }
        let standIn = next.map { !MicrophoneRoute.isChosen($0, preferredUID: microphoneUID) } ?? false
        if usesStandIn != standIn { usesStandIn = standIn }
        let recording = currentInputName?()
        if recordingMicName != recording { recordingMicName = recording }
    }
    @Published var offer: CorrectionOffer?
    /// The button under the pointer. Kept here, because a menu that closes never hears the pointer leave.
    @Published var hoveredItem: String?
    /// Grows to its full size when it opens.
    @Published var isPresented = false
    let wave = MenuWave()
    var onAnswerOffer: ((CorrectionOffer, Bool) -> Void)?
    var onOpen: (() -> Void)?

    public var onToggleDictation: (() -> Void)?
    public var onToggleMute: (() -> Void)?
    public var onCancelDictation: (() -> Void)?
    public var onSelectLanguage: ((DictationLanguageMode) -> Void)?
    public var onCompare: (() -> Void)?
    public var onSmartCheck: (() -> Void)?
    public var onHistory: (() -> Void)?
    public var onCopyOrShowLast: (() -> Void)?
    var onCopyRecent: ((RecentRange) -> Void)?
    public var onPolishLast: (() -> Void)?
    public var onOpenSettings: (() -> Void)?
    public var onRequestPermissions: (() -> Void)?
    public var onQuit: (() -> Void)?

    public init() {}

    var isRecordingOrStarting: Bool {
        switch phase {
        case .starting, .recording: return true
        default: return false
        }
    }

    /// The light follows the language that records now, and while idle the one that will.
    var glow: Theme.Glow {
        switch phase {
        case .idle: return .language(mixed: activeLanguage == .mixed)
        case .starting(_, let language), .recording(_, let language, _),
             .finalizing(_, let language), .delivering(_, let language): return .language(mixed: language == .mixed)
        }
    }

    var statusText: String {
        switch phase {
        case .idle:
            return isModelWarmReady ? "Ready" : modelLoadFailed ? "Model not available" : "Warming up…"
        case .starting:
            return "Starting mic…"
        case .recording:
            return isTemporarilyMuted ? "Muted" : "Listening…"
        case .finalizing, .delivering:
            return "Finalizing…"
        }
    }

    var statusDotColor: Color {
        switch phase {
        case .idle:
            return isModelWarmReady ? Color(red: 0.18, green: 0.80, blue: 0.48) : Color.orange
        case .starting:
            return Color.orange
        case .recording:
            return isTemporarilyMuted ? Color.orange : Color(red: 0.95, green: 0.27, blue: 0.27)
        case .finalizing, .delivering:
            return Color(red: 0.20, green: 0.72, blue: 0.96)
        }
    }
}

private struct MenuWaveView: View {
    @ObservedObject var wave: MenuWave
    let count: Int

    var body: some View {
        WaveBars(levels: wave.bars.suffix(count)).fill(.white)
            .frame(width: WaveBars.width(count), height: WaveBars.highest).accessibilityHidden(true)
    }
}

struct MenuBarPopoverRootView: View {
    static let width: CGFloat = 280
    private static let languages: [DictationLanguageMode] = [.hebrew, .russian, .english, .mixed]
    @ObservedObject var vm: MenuBarPopoverViewModel
    /// The size of the menu itself, whatever size its window has at that moment.
    var onResize: (CGSize) -> Void = { _ in }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: Theme.Space.row) {
            HStack(spacing: 7) {
                Circle().fill(vm.statusDotColor).frame(width: 7, height: 7)
                Text(vm.statusText).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.Ink.primary).lineLimit(1).fixedSize()
                Spacer(minLength: Theme.Space.edge)
                microphoneMenu
            }.font(.system(size: 12)).frame(height: 20)

            if !vm.permissionsOK {
                HStack {
                    Label(vm.micAuthorized ? "Auto-paste is off" : "Microphone is off", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(Theme.Ink.warning)
                    Spacer()
                    smallButton("Enable", height: 24) { vm.onRequestPermissions?() }
                }.font(.system(size: 12))
            }

            Button { vm.onToggleDictation?() } label: {
                // A long shortcut leaves less room. The bars give way, never the words.
                ViewThatFits(in: .horizontal) {
                    mainRow(bars: MenuWave.barCount)
                    mainRow(bars: 7)
                    mainRow(bars: 0)
                }
                .foregroundStyle(Theme.Ink.primary).frame(maxWidth: .infinity).frame(height: 48)
                .card("main", rest: Theme.Fill.prominent, radius: Theme.Corner.card, hovered: $vm.hoveredItem)
            }.buttonStyle(.plain)

            if vm.isRecordingOrStarting {
                HStack(spacing: Theme.Space.tight) {
                    if vm.temporaryMuteEnabled {
                        wideButton(vm.isTemporarilyMuted ? "Resume" : "Mute", id: "mute") { vm.onToggleMute?() }
                    }
                    wideButton("Cancel", id: "cancel") { vm.onCancelDictation?() }
                }
            }

            Segments(title: "Language", options: Self.languages.map { .init(value: $0, name: $0.englishShortBadge, help: $0.displayNameEnglish) },
                     selected: vm.activeLanguage, hovered: $vm.hoveredItem) { vm.onSelectLanguage?($0) }

            if let offer = vm.offer, vm.phase == .idle {
                HStack(spacing: Theme.Space.tight) {
                    Text("Always write “\(offer.to)” for “\(offer.from)”?").foregroundStyle(Theme.Ink.label).lineLimit(2)
                    Spacer(minLength: 0)
                    smallButton("Yes", height: 24) { vm.onAnswerOffer?(offer, true) }
                    smallButton("No", height: 24) { vm.onAnswerOffer?(offer, false) }
                }.font(.system(size: 12))
            }

            HStack(spacing: 4) {
                footerButton("Last", "doc.on.doc", help: "Copy or show the last dictation") { vm.onCopyOrShowLast?() }
                footerButton("History", "clock", help: "Saved dictations and audio files") { vm.onHistory?() }
                    .disabled(vm.phase != .idle)
                footerButton("Settings", "gearshape", help: "Open Settings") { vm.onOpenSettings?() }
                moreMenu
            }
        }
        .padding(Theme.Space.edge)
        .frame(width: Self.width)
        .fixedSize(horizontal: false, vertical: true)
        .background(GlowSurface(shape: Theme.rounded(Theme.Corner.surface), glow: vm.glow))
        .background(GeometryReader { box in Color.clear.onChange(of: box.size, initial: true) { _, size in onResize(size) } })
        .scaleEffect(vm.isPresented || reduceMotion ? 1 : 0.96, anchor: .top)
        .frame(maxHeight: .infinity, alignment: .top)
        .environment(\.colorScheme, .dark)
    }

    private func mainRow(bars: Int) -> some View {
        HStack(spacing: 7) {
            Image(systemName: vm.isRecordingOrStarting ? "stop.fill" : "mic").font(.system(size: vm.isRecordingOrStarting ? 12 : 15)).frame(width: 14)
            Text(vm.isRecordingOrStarting ? "Stop & Paste" : "Dictate").font(.system(size: 13, weight: .semibold)).lineLimit(1).fixedSize()
                .frame(maxWidth: .infinity, alignment: .leading)
            if vm.isRecordingOrStarting, bars > 0 { MenuWaveView(wave: vm.wave, count: bars) }
            KeycapShortcutView(binding: vm.primaryHotkey, compact: true, onAccentBackground: true).fixedSize()
        }.padding(.horizontal, Theme.Space.edge)
    }

    private func wideButton(_ title: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 13)).foregroundStyle(Theme.Ink.primary).frame(maxWidth: .infinity).frame(height: 32)
                .card(id, rest: Theme.Fill.card, radius: Theme.Corner.small, hovered: $vm.hoveredItem)
        }.buttonStyle(.plain)
    }

    private func smallButton(_ title: String, height: CGFloat, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.Ink.primary).lineLimit(1).fixedSize()
                .padding(.horizontal, 10).frame(height: height)
                .card(title, rest: Theme.Fill.card, radius: Theme.Corner.small, hovered: $vm.hoveredItem)
        }.buttonStyle(.plain)
    }

    private var moreMenu: some View {
        Menu {
            Menu("Copy recent dictations") {
                ForEach(RecentRange.allCases) { range in Button(range.rawValue) { vm.onCopyRecent?(range) } }
            }.disabled(vm.phase != .idle)
            Divider()
            Button("Smart Check last dictation") { vm.onSmartCheck?() }.disabled(vm.phase != .idle)
            if vm.aiPolishEnabled {
                Button("Polish last dictation  \(vm.polishHotkey.compactDisplay)") { vm.onPolishLast?() }
                    .disabled(vm.isRecordingOrStarting)
            }
            Button("Compare models…") { vm.onCompare?() }.disabled(vm.phase != .idle)
            Divider()
            Button("Quit JustDaber") { vm.onQuit?() }
        } label: { footerLabel("More", "ellipsis.circle") }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
            .help("More actions")
    }

    private var microphoneMenu: some View {
        let isListed = vm.microphoneUID == nil || vm.microphones.contains { $0.uid == vm.microphoneUID }
        let name = vm.recordingMicName ?? vm.nextMicName ?? "No microphone"
        // "MacBook Pro Microphone" does not fit beside the status, and the last word says nothing here.
        let label = name.count > 16 && name.hasSuffix(" Microphone") ? String(name.dropLast(11)) : name
        let needsAttention = vm.recordingMicName == nil && (vm.nextMicName == nil || vm.usesStandIn)
        return Menu {
            Picker("Microphone", selection: Binding(
                get: { vm.microphoneUID ?? AppSettings.systemDefaultDeviceKey },
                set: { uid in vm.selectMicrophone?(uid == AppSettings.systemDefaultDeviceKey ? nil : uid) }
            )) {
                Text("Automatic").tag(AppSettings.systemDefaultDeviceKey)
                if !isListed, let uid = vm.microphoneUID { Text("Chosen microphone, not connected").tag(uid).disabled(true) }
                ForEach(vm.microphones) { entry in Text(entry.name).tag(entry.uid) }
            }.pickerStyle(.inline)
        } label: {
            HStack(spacing: 4) {
                if needsAttention { Image(systemName: vm.nextMicName == nil ? "mic.slash.fill" : "arrow.triangle.swap") }
                Text(label).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
            }.foregroundStyle(needsAttention ? Theme.Ink.warning : Theme.Ink.secondary)
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .help(vm.phase != .idle ? "Change input for the next dictation"
              : vm.usesStandIn ? "The chosen microphone is not connected. This one records until it is back" : "Choose microphone")
    }

    private func footerLabel(_ title: String, _ symbol: String) -> some View {
        VStack(spacing: 4) {
            Image(systemName: symbol).font(.system(size: 16, weight: .light)).frame(height: 18)
                .foregroundStyle(vm.hoveredItem == title ? Theme.Ink.primary : Theme.Ink.secondary)
            Text(title).font(.system(size: 11)).foregroundStyle(Theme.Ink.label)
        }
        .frame(maxWidth: .infinity).frame(height: 46)
        .card(title, rest: 0, hover: Theme.Fill.card, radius: Theme.Corner.card, hovered: $vm.hoveredItem)
    }

    private func footerButton(_ title: String, _ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { footerLabel(title, symbol) }.buttonStyle(.plain).help(help)
    }
}

/// Where the menu opens and which clicks close it. No windows here, so it can be tested.
enum MenuPlacement {
    static let gap: CGFloat = 6, margin: CGFloat = 8

    /// The menu bar item that was clicked. macOS shows the item on every screen but may report the place of only one,
    /// so a click elsewhere stands for its own copy. Without a click, from the keyboard or VoiceOver, it is the reported place.
    static func item(reported: CGRect, click: CGPoint?) -> CGRect {
        guard let click, !reported.insetBy(dx: -2, dy: -2).contains(click) else { return reported }
        return CGRect(x: click.x - reported.width / 2, y: click.y - reported.height / 2, width: reported.width, height: reported.height)
    }

    /// Under the item, centred on it, and inside the visible part of the screen.
    static func frame(size: CGSize, under item: CGRect, visible: CGRect) -> CGRect {
        let x = min(max(item.midX - size.width / 2, visible.minX + margin), visible.maxX - margin - size.width)
        let top = min(item.minY, visible.maxY) - gap
        return CGRect(x: x, y: max(top - size.height, visible.minY + margin), width: size.width, height: size.height)
    }

    /// A click on the item is left to the item, which closes the menu itself. Closing here too would open it again.
    static func closes(clickAt point: CGPoint, item: CGRect, insideMenu: Bool) -> Bool {
        !insideMenu && !item.insetBy(dx: -2, dy: -2).contains(point)
    }
}

/// Takes the keyboard without bringing JustDaber to the front, so the app that was typed in stays active.
private final class MenuPanel: NSPanel {
    var onEscape: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { onEscape?() }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onEscape?() } else { super.keyDown(with: event) }
    }
}

/// The menu under the menu bar item. A panel of its own, because a popover draws its own frame, arrow and corners.
@MainActor
public final class MenuBarPopoverController: NSObject {
    public let viewModel = MenuBarPopoverViewModel()
    /// The levels the capsule shows now.
    var levels: (() -> [Double])?
    private(set) var panel: NSPanel?
    private var item = CGRect.zero
    private var visible = CGRect.zero
    private var clickMonitors: [Any] = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var inputTimer: Timer?

    public var isShown: Bool { panel?.isVisible ?? false }

    public func toggle(relativeTo button: NSStatusBarButton) {
        if isShown {
            close()
        } else {
            show(relativeTo: button)
        }
    }

    public func show(relativeTo button: NSStatusBarButton) {
        guard let window = button.window else { return }
        let clicked = [.leftMouseUp, .rightMouseUp, .leftMouseDown, .rightMouseDown].contains(NSApp.currentEvent?.type)
        let item = MenuPlacement.item(reported: window.convertToScreen(button.convert(button.bounds, to: nil)),
                                      click: clicked ? NSEvent.mouseLocation : nil)
        let middle = CGPoint(x: item.midX, y: item.midY)
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(middle) }) ?? window.screen ?? .main else { return }
        open(under: item, visible: screen.visibleFrame)
    }

    /// Tests open it beyond every screen and leave the keyboard where it is.
    func open(under item: CGRect, visible: CGRect, takesKeyboard: Bool = true) {
        self.item = item
        self.visible = visible
        viewModel.refreshInputs()
        viewModel.onOpen?()
        if let levels { viewModel.wave.take(levels()) }
        inputTimer?.invalidate()
        inputTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.viewModel.refreshInputs() }
        }

        let panel = panel ?? makePanel()
        self.panel = panel
        panel.contentView?.layoutSubtreeIfNeeded()
        place(panel.contentView?.fittingSize ?? .zero)
        if takesKeyboard { panel.makeKeyAndOrderFront(nil) } else { panel.orderFrontRegardless() }
        withAnimation(Theme.motion(reduced: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)) {
            viewModel.isPresented = true
        } completion: { [weak self] in
            self?.panel?.invalidateShadow()
        }
        watchForClosing()
    }

    /// Leaves at once. A fading panel would keep the keyboard while the dictation looks for the field to paste into.
    public func close() {
        clickMonitors.forEach(NSEvent.removeMonitor)
        clickMonitors = []
        workspaceObservers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        workspaceObservers = []
        inputTimer?.invalidate()
        inputTimer = nil
        viewModel.hoveredItem = nil
        viewModel.isPresented = false
        panel?.orderOut(nil)
    }

    /// Called with every level of the capsule. A closed menu takes none.
    func refreshWave() {
        guard isShown, let levels else { return }
        viewModel.wave.take(levels())
    }

    private func makePanel() -> NSPanel {
        let panel = MenuPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = "JustDaber"
        panel.level = .statusBar
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.isMovable = false
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        // JustDaber is never the active app here, and without this its tooltips would not show.
        panel.allowsToolTipsWhenApplicationIsInactive = true
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.onEscape = { [weak self] in self?.close() }
        let hosting = NSHostingView(rootView: MenuBarPopoverRootView(vm: viewModel) { [weak self] size in
            // After the layout pass that reported it.
            Task { @MainActor in if self?.isShown == true { self?.place(size) } }
        })
        // The controller sizes the window, with its top edge fixed.
        hosting.sizingOptions = [.intrinsicContentSize]
        panel.contentView = hosting
        return panel
    }

    private func place(_ size: CGSize) {
        guard let panel, size.height > 0 else { return }
        let frame = MenuPlacement.frame(size: size, under: item, visible: visible)
        guard panel.frame != frame else { return }
        panel.setFrame(frame, display: true)
        panel.invalidateShadow()
    }

    private func watchForClosing() {
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown]
        if let others = NSEvent.addGlobalMonitorForEvents(matching: clicks, handler: { [weak self] _ in
            let point = NSEvent.mouseLocation
            Task { @MainActor in self?.clicked(at: point, insideMenu: false) }
        }) { clickMonitors.append(others) }
        // JustDaber's own windows. A list that opened from the menu lies above it and belongs to it.
        if let own = NSEvent.addLocalMonitorForEvents(matching: clicks, handler: { [weak self] event in
            let isOurs = event.window == nil || event.window === self?.panel || event.window!.level >= .popUpMenu
            self?.clicked(at: NSEvent.mouseLocation, insideMenu: isOurs)
            return event
        }) { clickMonitors.append(own) }
        for name in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didActivateApplicationNotification] {
            workspaceObservers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.close() }
            })
        }
    }

    private func clicked(at point: CGPoint, insideMenu: Bool) {
        if MenuPlacement.closes(clickAt: point, item: item, insideMenu: insideMenu) { close() }
    }
}
