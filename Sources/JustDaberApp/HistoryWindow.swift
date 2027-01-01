import AppKit
import SwiftUI
import JustDaberCore
import JustDaberEngines
import UniformTypeIdentifiers

@MainActor
final class HistoryWindow: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private var model: HistoryModel?

    /// Closing with the red button must also stop a file that is still being transcribed, and free the views.
    func windowWillClose(_ notification: Notification) {
        model?.cancelImport()
        model = nil
        window?.contentView = nil
        window = nil
    }
    func present(settings: AppSettings, store: TranscriptHistory, recovery: RecoveryStore, smart: @escaping (String) -> Void, polish: @escaping (String) -> Void, fix: @escaping (String) -> Void, hideCard: @escaping () -> Void) {
        close()
        let vm = HistoryModel()
        model = vm
        let content = HistoryView(settings: settings, vm: vm, store: store, recovery: recovery, smart: smart, polish: polish, fix: fix, hideCard: hideCard)
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 480),
                         styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        w.title = "Dictation History"
        w.isReleasedWhenClosed = false
        w.isRestorable = false
        Theme.dress(w)
        w.contentView = NSHostingView(rootView: content)
        w.contentMinSize = NSSize(width: 560, height: 310)
        w.delegate = self
        w.center()
        window = w
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    func close() { window?.close() }
}

@MainActor
final class HistoryModel: ObservableObject {
    @Published var rows: [HistoryEntry] = []
    @Published var search = ""
    @Published var notice = ""
    @Published var clearRequested = false
    @Published var importTask: Task<Void, Never>?
    @Published var fileText = ""
    @Published var fileToken = UUID()

    @Published var busy = false

    func cancelImport() {
        fileToken = UUID()
        importTask?.cancel()
        importTask = nil
        fileText = ""
    }
}

struct HistoryView: View {
    let settings: AppSettings
    private func cancelImport() { vm.cancelImport() }

    private func openAudio(_ url: URL) {
        cancelImport()
        let token = vm.fileToken
        vm.notice = ""
        vm.importTask = Task { @MainActor in
            do {
                let content = try await LocalFileTranscription.run(url: url, settings: settings)
                guard !Task.isCancelled, vm.fileToken == token else { return }
                vm.fileText = content
            } catch {
                guard !Task.isCancelled, vm.fileToken == token else { return }
                vm.notice = error.localizedDescription
            }
            vm.importTask = nil
        }
    }

    private func chooseAudio() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.audio] + ["ogg","opus","oga"].compactMap { UTType(filenameExtension: $0) }
        if panel.runModal() == .OK, let url = panel.url { openAudio(url) }
    }

    /// Visible only while a file is being transcribed or its text is waiting.
    @ViewBuilder private var fileControls: some View {
        if vm.importTask != nil {
            HStack {
                ProgressView().controlSize(.small)
                Text("Transcribing file…").foregroundStyle(Theme.Ink.secondary)
                Spacer()
                Button("Cancel") { cancelImport() }
            }
        } else if !vm.fileText.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ScrollView { DictationParagraphs(text: vm.fileText).font(Theme.Font.reading).textSelection(.enabled) }.frame(height: 105)
                HStack {
                    Button("Copy transcript") { copy(vm.fileText) }
                    Text("Not saved").font(Theme.Font.detail).foregroundStyle(Theme.Ink.secondary)
                    Spacer()
                    Button("Dismiss") { cancelImport() }
                }
            }.padding(Theme.Space.edge).group()
        }
    }

    private func copy(_ text: String) {
        let pb = NSPasteboard.general
        _ = pb.prepareForNewContents(with: [.currentHostOnly])
        vm.notice = pb.setString(text, forType: .string) ? "Copied" : "Could not copy"
    }

    private func copyRecent(_ range: RecentRange) {
        guard settings.saveTranscriptHistory, !settings.strictZeroRetentionAfterDelivery else {
            vm.notice = RecentDictations.savingOff
            return
        }
        Task { @MainActor in
            do {
                // Read again: something may have been dictated while this window was open.
                vm.rows = try await store.list()
                let recent = RecentDictations.collect(vm.rows, range: range)
                if recent.count > 0 { copy(recent.text) }
                if recent.count == 0 || vm.notice == "Copied" { vm.notice = recent.notice(for: range) }
            } catch { vm.notice = "Cannot read local history." }
        }
    }

    private func row(_ item: HistoryEntry) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            DictationParagraphs(text: item.text).font(Theme.Font.reading).textSelection(.enabled)
            HStack(spacing: 4) {
                HStack(spacing: Theme.Space.edge) {
                    Text(item.date, format: .dateTime.month().day().hour().minute()).monospacedDigit()
                    if item.status != .verified {
                        Text(item.status == .unverified ? "Check paste" : "Manual copy").foregroundStyle(Theme.Ink.caution)
                    }
                }
                Spacer()
                Button { copy(item.text) } label: { Image(systemName: "doc.on.doc") }.buttonStyle(.themeIcon).help("Copy")
                Menu {
                    Button("Smart Check") { smart(item.text) }
                    if settings.aiPolishEnabled { Button("Polish") { polish(item.text) } }
                    Button("Fix & Remember") { fix(item.text) }
                    Divider()
                    Button("Delete", role: .destructive) { remove(item.id) }
                } label: { Image(systemName: "ellipsis.circle") }
                    .themedMenu(icon: true).help("Check, polish, fix or delete")
            }.font(Theme.Font.detail).foregroundStyle(Theme.Ink.secondary)
        }
        .padding(.horizontal, Theme.Space.edge).padding(.top, Theme.Space.row).padding(.bottom, 6)
        .group()
    }

    @ObservedObject var vm: HistoryModel
    let store: TranscriptHistory
    let recovery: RecoveryStore
    let smart: (String) -> Void
    let polish: (String) -> Void
    let fix: (String) -> Void
    let hideCard: () -> Void
    private var filtered: [HistoryEntry] {
        vm.search.isEmpty ? vm.rows : vm.rows.filter { $0.text.localizedCaseInsensitiveContains(vm.search) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                HintField("Search", text: $vm.search)
                Menu {
                    ForEach(RecentRange.allCases) { range in Button(range.rawValue) { copyRecent(range) } }
                } label: { MenuTitle(text: "Copy recent") }.themedMenu().help("Copy everything from a period, with times")
                Menu {
                    Button("Transcribe audio file… (up to 30 min)") { chooseAudio() }.disabled(vm.importTask != nil)
                    Divider()
                    Button("Delete all…", role: .destructive) { vm.clearRequested = true }.disabled(vm.busy || vm.rows.isEmpty)
                } label: { Image(systemName: "ellipsis.circle") }
                    .themedMenu(icon: true)
                    .help("Transcribe a file or delete all")
            }
            fileControls
            if filtered.isEmpty {
                Spacer()
                VStack(spacing: 4) {
                    Text(vm.rows.isEmpty ? "No saved dictations" : "No matches")
                    if vm.rows.isEmpty {
                        Text(settings.saveTranscriptHistory && !settings.strictZeroRetentionAfterDelivery
                             ? "The last 100 and everything from the last day stay on this Mac. You can also drop an audio file here."
                             : "Saving is off. Turn it on in Settings → Privacy.").font(Theme.Font.detail).multilineTextAlignment(.center)
                    }
                }.foregroundStyle(Theme.Ink.secondary).frame(maxWidth: .infinity)
                Spacer()
            } else {
                // Lazy: only the cards on screen are built.
                // The scroll bar sits in the window's margin, so the cards keep the width of the search row.
                GeometryReader { area in
                    ScrollView {
                        LazyVStack(spacing: Theme.Space.tight) { ForEach(filtered) { row($0) } }
                            .frame(width: max(0, area.size.width - Theme.Space.group))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }.padding(.trailing, -Theme.Space.group).disabled(vm.busy)
            }
            if !vm.notice.isEmpty { Text(vm.notice).font(Theme.Font.detail).foregroundStyle(Theme.Ink.secondary) }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard vm.importTask == nil, vm.fileText.isEmpty, let url = urls.first, url.isFileURL else { return false }
            openAudio(url)
            return true
        }
        .onDisappear { cancelImport() }
        .padding(.horizontal, Theme.Space.group).padding(.top, 4).padding(.bottom, Theme.Space.group)
        .themedWindow()
        .task {
            do { vm.rows = try await store.list() }
            catch { vm.notice = "Cannot read local history." }
        }
        .alert("Delete all saved dictations?", isPresented: $vm.clearRequested) {
            Button("Cancel", role: .cancel) {}
            Button("Delete All", role: .destructive) { remove(nil) }
        } message: { Text("This also clears the last dictation in memory.") }
    }

    private func remove(_ id: UUID?) {
        vm.busy = true
        Task { @MainActor in
            defer { vm.busy = false }
            do {
                try await store.delete(id)
                if let id {
                    if await recovery.clearIfCurrent(id) { hideCard() }
                } else {
                    await recovery.clear()
                    hideCard()
                }
                vm.rows = try await store.list()
                vm.notice = "Deleted"
            } catch { vm.notice = "Could not update local history." }
        }
    }
}
