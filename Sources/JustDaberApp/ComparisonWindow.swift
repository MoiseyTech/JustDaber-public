import AppKit
import SwiftUI
import JustDaberCore
import JustDaberAudio
import JustDaberEngines

// LiveAudioCapture serializes callbacks. Take the final buffer only after stopAndDrain.
private final class SampleBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var pcm = [Float]()
    func append(_ chunk: AudioChunk) {
        lock.lock()
        defer { lock.unlock() }
        pcm.append(contentsOf: chunk.samples.prefix(max(0, ModelComparison.limit - pcm.count)))
    }
    func take() -> [Float] {
        lock.lock()
        defer { pcm = []; lock.unlock() }
        return pcm
    }
}

@MainActor
final class ComparisonViewModel: ObservableObject {
    enum Stage: Equatable { case ready, opening, recording, draining, decoding, results }
    @Published var stage: Stage = .ready
    @Published var models: [ModelDescriptor] = []
    @Published var selected = Set<String>()
    @Published var language: DictationLanguageMode
    @Published var trials: [ModelTrial] = []
    @Published var reference = ""
    @Published var saved = false
    @Published var status = ""
    @Published var progress: Double = 0
    @Published var averageLevel: Float = 0
    @Published var totals = [String: ComparisonScore]()
    @Published var confirmReset = false
    @Published var defaultID = ""
    private static let scoreKey = "modelComparison.numericScores.v1"
    private var job: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var session: UUID?
    private var capture = LiveAudioCapture()
    private var buffer = SampleBuffer()
    private let store: SettingsStore
    private var settings: AppSettings
    private let apply: (String, DictationLanguageMode) -> Void
    let mic: String

    init(store: SettingsStore, apply: @escaping (String, DictationLanguageMode) -> Void) {
        self.store = store
        self.apply = apply
        let snapshot = store.settings
        settings = snapshot
        language = snapshot.defaultLanguage
        if let uid = snapshot.selectedMicrophoneUID {
            mic = LiveAudioCapture.availableInputDevices().first(where: { $0.uid == uid })?.name ?? "Disconnected"
        } else { mic = "Automatic" }
        if let data = UserDefaults.standard.data(forKey: Self.scoreKey),
           let decoded = try? JSONDecoder().decode([String:ComparisonScore].self, from: data) { totals = decoded }
    }

    var available: [ModelDescriptor] {
        models.filter { $0.supportedLanguages.contains(language) &&
            (language == .hebrew || $0.supportedLanguages.contains(.mixed)) }
    }

    func load() async {
        let registry = ModelRegistry()
        models = await registry.allHealthStatuses().filter(\.isHealthy).map(\.descriptor)
        chooseDefaults()
    }

    func chooseDefaults() {
        defaultID = store.settings.modelID(for: language)
        selected = Set(available.prefix(2).map(\.id))
        if available.contains(where: { $0.id == defaultID }) { selected.insert(defaultID) }
        status = available.count < 2 ? "Install two compatible models in Settings → Models." : ""
    }

    func record() {
        guard stage == .ready, selected.count >= 2 else { return }
        let snapshot = store.settings
        guard snapshot.selectedMicrophoneUID == settings.selectedMicrophoneUID else {
            status = "The microphone changed. Reopen Compare to use the new selection."
            return
        }
        settings = snapshot
        let id = UUID()
        session = id
        let source = LiveAudioCapture(), samples = SampleBuffer()
        capture = source
        buffer = samples
        stage = .opening
        status = "Opening microphone…"
        job = Task { [weak self] in
            do {
                try Task.checkCancellation()
                try await source.startCapture(sessionID: id, preferredDeviceUID: snapshot.selectedMicrophoneUID,
                    enableRNNoise: snapshot.isNoiseFilterEnabled(forDeviceUID: snapshot.selectedMicrophoneUID),
                    onChunk: { [weak self] chunk in
                        samples.append(chunk)
                        let rms = chunk.rmsEnergy
                        let count = chunk.endSample
                        if chunk.sequenceNumber % 5 == 0 || count >= ModelComparison.limit {
                            Task { @MainActor [weak self] in
                                guard let self, self.session == id, self.stage == .recording else { return }
                                self.progress = min(15, Double(count) / 16000)
                                self.averageLevel = min(1, sqrt(max(0, rms)) * 3)
                                if count >= ModelComparison.limit { self.stop() }
                            }
                        }
                    }, onGapOrHardwareChange: { [weak self] _ in
                        Task { @MainActor [weak self] in
                            guard let self, self.session == id else { return }
                            self.reset()
                            self.status = "Microphone interrupted. Check the input and try again."
                        }
                    })
                guard let self, self.session == id, !Task.isCancelled else {
                    await source.cancelCapture(sessionID: id)
                    return
                }
                self.stage = .recording
                self.status = "Listening · stops after 15 seconds"
                self.timer = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 15_000_000_000)
                    if !Task.isCancelled, self?.session == id { self?.stop() }
                }
            } catch {
                guard let self, self.session == id else { return }
                self.reset()
                self.status = error.localizedDescription
            }
        }
    }

    func stop() {
        guard let id = session, stage == .recording else { return }
        timer?.cancel()
        stage = .draining
        status = "Finishing audio…"
        let source = capture, samples = buffer
        job = Task { [weak self] in
            let summary = await source.stopAndDrain(sessionID: id)
            let pcm = samples.take()
            guard let self, self.session == id, !Task.isCancelled else { return }
            guard !summary.hadGap, summary.hadNonZeroSignal, pcm.count >= 4000,
                  pcm.contains(where: { abs($0) > 0.001 }) else {
                self.reset()
                self.status = "No clear sample. Try a complete sentence."
                return
            }
            self.stage = .decoding
            for model in self.available where self.selected.contains(model.id) {
                guard self.session == id, !Task.isCancelled else { return }
                self.status = "Testing " + ModelComparison.name(model) + "…"
                do {
                    let trial = try await ModelComparison.run(model: model, language: self.language,
                                                             samples: pcm, settings: self.settings)
                    guard self.session == id, !Task.isCancelled else { return }
                    self.trials.append(trial)
                } catch {
                    guard self.session == id, !Task.isCancelled else { return }
                    self.status = error.localizedDescription
                    self.stage = .results
                    return
                }
            }
            self.status = String(format: "%.1fs sample · Times cover decoding only, excluding load and paste.", Double(pcm.count)/16000)
            self.stage = .results
            self.job = nil
        }
    }

    func reset() {
        let id = session, source = capture
        session = nil
        timer?.cancel()
        job?.cancel()
        job = nil
        if let id { Task { await source.cancelCapture(sessionID: id) } }
        _ = buffer.take()
        reference = ""
        trials = []
        progress = 0
        averageLevel = 0
        saved = false
        status = ""
        stage = .ready
    }

    func score(_ trial: ModelTrial) -> ComparisonScore? {
        guard trial.error == nil else { return nil }
        return ComparisonScore.measure(reference: reference, output: trial.text)
    }

    func key(_ id: String) -> String { language.rawValue + "/" + id }

    func save() {
        guard stage == .results, !saved, trials.compactMap(score).count >= 2 else { return }
        var updated = totals
        for trial in trials {
            if let value = score(trial) { updated[key(trial.id), default: .init()].add(value) }
        }
        guard let data = try? JSONEncoder().encode(updated) else { return }
        UserDefaults.standard.set(data, forKey: Self.scoreKey)
        totals = updated
        saved = true
    }

    func clearScores() {
        saved = false
        UserDefaults.standard.removeObject(forKey: Self.scoreKey)
        totals = [:]
    }

    func use(_ trial: ModelTrial) {
        guard stage == .results, trial.error == nil, !trial.text.isEmpty,
              available.contains(where: { $0.id == trial.id }) else { return }
        apply(trial.id, language)
        defaultID = trial.id
    }
}

@MainActor
struct ComparisonView: View {
    @ObservedObject var vm: ComparisonViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label(vm.mic, systemImage: "mic").lineLimit(1).foregroundStyle(Theme.Ink.secondary)
                Spacer()
                WindowSegments(title: "Language", options: DictationLanguageMode.allCases.map { ($0, $0.englishShortBadge) },
                               selected: vm.language) { vm.language = $0 }.frame(width: 240)
                    .disabled(vm.stage != .ready)
                    .onChange(of: vm.language) { _, _ in vm.chooseDefaults() }
            }
            if vm.stage == .ready {
                Text("Choose at least two models and record one sentence for all of them. The recording is not kept or pasted.").foregroundStyle(Theme.Ink.secondary)
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(vm.available) { model in
                            HStack {
                                Toggle(ModelComparison.name(model), isOn: Binding(get: { vm.selected.contains(model.id) },
                                    set: { enabled in
                                        if enabled { vm.selected.insert(model.id) } else { vm.selected.remove(model.id) }
                                    }))
                                if model.id == vm.defaultID { Text("Current").font(Theme.Font.detail).foregroundStyle(Theme.Ink.success) }
                                Spacer()
                                if let stats = vm.totals[vm.key(model.id)], stats.words > 0 {
                                    Text(String(format:"%d tests · %.1f%% word error", stats.runs, Double(stats.edits)*100/Double(stats.words)))
                                        .font(Theme.Font.detail).monospacedDigit().foregroundStyle(Theme.Ink.secondary)
                                }
                            }.row()
                        }
                    }.padding(.horizontal, Theme.Space.edge).padding(.vertical, 2).group()
                }
            } else if vm.stage == .recording || vm.stage == .opening || vm.stage == .draining {
                Spacer()
                HStack {
                    Image(systemName: "mic").font(.system(size: 22)).foregroundStyle(Theme.Ink.primary)
                    ProgressView(value: Double(vm.averageLevel))
                    Text(String(format: "%.1f / 15 s",vm.progress)).monospacedDigit()
                }.padding(Theme.Space.group).group()
                Spacer()
            } else {
                ScrollView {
                    VStack(spacing: 9) {
                        ForEach(vm.trials) { trial in
                            result(trial)
                        }
                    }
                }
                if vm.stage == .results {
                    Text("What did you say?").font(Theme.Font.group)
                    HintField("Edit a result or type the exact words", text: $vm.reference, axis: .vertical,
                              isRightToLeft: DictationOutput.rightToLeft(vm.reference))
                        .lineLimit(1...4)
                        .disabled(vm.saved)
                    Text("Case and punctuation are ignored. Only totals are saved.")
                        .font(Theme.Font.detail).foregroundStyle(Theme.Ink.secondary)
                }
            }
            HStack {
                if vm.stage == .decoding || vm.stage == .opening { ProgressView().controlSize(.small) }
                Text(vm.status).foregroundStyle(Theme.Ink.secondary).lineLimit(2)
            }
            HStack {
                if vm.stage == .ready {
                    if !vm.totals.isEmpty { Button("Reset scores…") { vm.confirmReset = true } }
                    Spacer()
                    Button("Record sample") { vm.record() }.buttonStyle(.themeMain)
                        .disabled(vm.selected.count < 2)
                } else if vm.stage == .results {
                    Button("New sample") { vm.reset() }
                    Spacer()
                    Button(vm.saved ? "Scores saved" : "Save scores") { vm.save() }
                        .disabled(vm.saved || vm.trials.compactMap(vm.score).count < 2).buttonStyle(.themeMain)
                } else {
                    Button("Cancel") { vm.reset() }
                    Spacer()
                    if vm.stage == .recording {
                        Button("Stop & compare") { vm.stop() }.buttonStyle(.themeMain)
                    }
                }
            }
        }
        .padding(.horizontal, 20).padding(.top, Theme.Space.tight).padding(.bottom, 20).frame(minWidth: 620, minHeight: 490)
        .themedWindow()
        .task { await vm.load() }
        .alert("Reset comparison scores for all languages?", isPresented: $vm.confirmReset) {
            Button("Cancel", role: .cancel) {}
            Button("Reset", role: .destructive) { vm.clearScores() }
        }
    }

    private func result(_ trial: ModelTrial) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(vm.models.first(where: { $0.id == trial.id }).map(ModelComparison.name) ?? trial.id).font(Theme.Font.group)
                if let score = vm.score(trial) {
                    Text(score.edits == 0 ? "Match" : score.edits == 1 ? "1 word edit" : "\(score.edits) word edits")
                        .foregroundStyle(score.edits == 0 ? Theme.Ink.success : Theme.Ink.caution).fontWeight(.medium)
                }
                Spacer()
                if trial.error == nil { Text("\(trial.decodeMs) ms").monospacedDigit().foregroundStyle(Theme.Ink.secondary) }
            }
            DictationParagraphs(text: trial.error ?? (trial.text.isEmpty ? "No speech detected" : trial.text)).font(Theme.Font.reading)
            if trial.error == nil && !trial.text.isEmpty && vm.stage == .results {
                HStack {
                    Button("Edit as reference") { vm.reference = trial.text }.disabled(vm.saved)
                    Spacer()
                    let current = vm.defaultID == trial.id
                    Button(current ? "Current" : vm.language == .hebrew ? "Use for Hebrew" : "Use for RU / EN / Mix") {
                        vm.use(trial)
                    }.disabled(current)
                }
            }
        }.padding(Theme.Space.edge).group()
    }
}

@MainActor
final class ComparisonWindow: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private var model: ComparisonViewModel?
    func show(store: SettingsStore, apply: @escaping (String, DictationLanguageMode) -> Void) {
        if let window { NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil); return }
        let vm = ComparisonViewModel(store: store, apply: apply)
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 615),
            styleMask: [.titled,.closable,.resizable], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.isRestorable = false
        w.title = "Compare Models"
        w.delegate = self
        Theme.dress(w)
        w.contentView = NSHostingView(rootView: ComparisonView(vm: vm))
        w.contentMinSize = NSSize(width: 620, height: 490)
        w.center()
        model = vm
        window = w
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }
    func close() { window?.close() }
    func windowWillClose(_ notification: Notification) {
        model?.reset()
        model = nil
        window?.contentView = nil
        window = nil
    }
}
