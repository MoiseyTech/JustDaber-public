import SwiftUI
import AppKit
import AVFoundation
import CoreAudio
import AudioToolbox
import JustDaberCore
import JustDaberAudio

@MainActor
final class MicrophoneCheckViewModel: ObservableObject {
    enum Step {
        case ready
        case recording(secondsElapsed: Int)
        case comparing
        case results(cleanText: String, filteredText: String, hadClipping: Bool)
        case failed(String)
    }

    @Published var step: Step = .ready
    @Published var liveLevel: Float = 0
    @Published var detectedClippingLive: Bool = false

    private let deviceUID: String?
    private let deviceDisplayName: String
    private let transcribe16k: ([Float]) async throws -> String
    private let onSaveChoice: (Bool) -> Void
    private let onClose: () -> Void

    private var checkEngine: DeviceInput?
    private var checkConverter: AVAudioConverter?
    private var opening: Task<Void, Never>?
    private var comparing: Task<Void, Never>?
    private var disposed = false
    private var timerTask: Task<Void, Never>?
    // Ephemeral RAM-only 48 kHz buffer — wiped & zeroed immediately on choice or window close (§17.4).
    private var recorded48k: [Float] = []

    init(
        deviceUID: String?,
        deviceDisplayName: String,
        transcribe16k: @escaping ([Float]) async throws -> String,
        onSaveChoice: @escaping (Bool) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.deviceUID = deviceUID
        self.deviceDisplayName = deviceDisplayName
        self.transcribe16k = transcribe16k
        self.onSaveChoice = onSaveChoice
        self.onClose = onClose
    }

    var micTitle: String { deviceDisplayName }

    func start20SecondRecording() {
        guard !disposed, opening == nil, checkEngine == nil else { return }
        opening = Task {
            defer { opening = nil }
            let granted = await LiveAudioCapture.ensureMicrophonePermission()
            guard !disposed, !Task.isCancelled else { return }
            guard granted else {
                step = .failed("Microphone permission is required. Enable it in System Settings.")
                return
            }
            beginHardwareCapture()
        }
    }

    private func beginHardwareCapture() {
        wipeEphemeralAudio()
        detectedClippingLive = false
        liveLevel = 0

        let eng: DeviceInput
        do { eng = try DeviceInput(preferredUID: deviceUID, queue: .main) }
        catch { step = .failed(error.localizedDescription); return }
        let hwFmt = eng.format
        let fmt48 = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000.0, channels: 1, interleaved: false)!
        guard hwFmt.sampleRate > 0, hwFmt.channelCount > 0 else {
            step = .failed("Could not open the selected microphone.")
            return
        }
        let conv: AVAudioConverter
        do { conv = try eng.converter(to: fmt48) }
        catch { step = .failed(error.localizedDescription); return }

        recorded48k.reserveCapacity(48000 * 21)
        self.checkEngine = eng
        self.checkConverter = conv

        do {
            try eng.start(onFailure: { [weak self] _ in
                self?.timerTask?.cancel()
                self?.stopHardwareOnly()
                self?.wipeEphemeralAudio()
                self?.step = .failed("Microphone input interrupted.")
            }) { [weak self] buffer in
                let ratio = 48000.0 / max(1.0, buffer.format.sampleRate)
                let cap = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio) + 64)
                guard let outBuf = AVAudioPCMBuffer(pcmFormat: fmt48, frameCapacity: max(512, cap)) else { return }
                var fed = false
                var err: NSError?
                _ = conv.convert(to: outBuf, error: &err) { _, st in
                    if !fed { fed = true; st.pointee = .haveData; return buffer }
                    st.pointee = .noDataNow; return nil
                }
                guard err == nil, outBuf.frameLength > 0, let ch = outBuf.floatChannelData?[0] else { return }
                let slice = Array(UnsafeBufferPointer(start: ch, count: Int(outBuf.frameLength)))
                let clipped = RNNoiseStreamProcessor.detectClipping(in: slice)
                let rms = sqrt(slice.reduce(0) { $0 + $1 * $1 } / Float(max(1, slice.count)))

                Task { @MainActor [weak self] in
                    guard let self, !self.disposed, case .recording = self.step else { return }
                    self.recorded48k.append(contentsOf: slice)
                    self.liveLevel = rms
                    if clipped { self.detectedClippingLive = true }
                }
            }

            step = .recording(secondsElapsed: 0)
            timerTask = Task { @MainActor [weak self] in
                for sec in 1...20 {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    guard !Task.isCancelled, let self else { return }
                    if sec >= 20 {
                        self.finishRecordingAndCompare()
                        return
                    } else {
                        self.step = .recording(secondsElapsed: sec)
                    }
                }
            }
        } catch {
            stopHardwareOnly()
            step = .failed("Failed to start microphone: \(error.localizedDescription)")
        }
    }

    func finishRecordingAndCompare() {
        timerTask?.cancel()
        timerTask = nil
        stopHardwareOnly()

        let captured = recorded48k
        let hadClip = detectedClippingLive
        guard captured.count >= 16000 else {
            wipeEphemeralAudio()
            step = .failed("Recording was too short — try again and speak a short sentence.")
            return
        }

        step = .comparing
        comparing = Task {
            guard !Task.isCancelled else { return }
            let clean16k = RNNoiseStreamProcessor.downsampleCleanOffline48kTo16k(samples48k: captured)
            let filtered16k = RNNoiseStreamProcessor.denoiseOffline48kTo16k(samples48k: captured)
            await MainActor.run { self.wipeEphemeralAudio() }

            do {
                let cleanTranscript = try await transcribe16k(clean16k)
                guard !Task.isCancelled else { return }
                let filteredTranscript = try await transcribe16k(filtered16k)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    self.step = .results(
                        cleanText: cleanTranscript.isEmpty ? "(No speech detected)" : cleanTranscript,
                        filteredText: filteredTranscript.isEmpty ? "(No speech detected)" : filteredTranscript,
                        hadClipping: hadClip
                    )
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    self.step = .failed("Transcription failed: \(error.localizedDescription)")
                }
            }
        }
    }

    func choosePreference(enableRNNoise: Bool) {
        wipeEphemeralAudio()
        onSaveChoice(enableRNNoise)
    }

    func cancelAndWipe() {
        dispose()
        onClose()
    }

    func dispose() {
        disposed = true
        opening?.cancel()
        comparing?.cancel()
        timerTask?.cancel()
        timerTask = nil
        stopHardwareOnly()
        wipeEphemeralAudio()
    }

    private func stopHardwareOnly() {
        checkEngine?.stop()
        checkEngine = nil
        checkConverter = nil
    }

    private func wipeEphemeralAudio() {
        if !recorded48k.isEmpty {
            for i in recorded48k.indices { recorded48k[i] = 0 }
            recorded48k.removeAll(keepingCapacity: false)
        }
    }
}

struct MicrophoneCheckRootView: View {
    @ObservedObject var vm: MicrophoneCheckViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(vm.micTitle, systemImage: "mic").lineLimit(1).foregroundStyle(Theme.Ink.secondary)

            switch vm.step {
            case .ready:
                Text("Wait a second, then say a sentence or two. You will see the text with and without noise reduction, side by side.")
                    .fixedSize(horizontal: false, vertical: true)
                Text("The recording is deleted right after the comparison.").foregroundStyle(Theme.Ink.secondary)
                Spacer(minLength: 0)
                HStack {
                    Button("Cancel") { vm.cancelAndWipe() }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Button("Record") { vm.start20SecondRecording() }
                        .buttonStyle(.themeMain).keyboardShortcut(.defaultAction)
                }

            case .recording(let sec):
                HStack(spacing: 8) {
                    Circle().fill(Color.red).frame(width: 7, height: 7)
                    Text("Listening…").fontWeight(.medium)
                    Spacer()
                    Text("\(sec) of 20 s").monospacedDigit().foregroundStyle(Theme.Ink.secondary)
                }
                ProgressView(value: min(1.0, Double(vm.liveLevel) * 6.0), total: 1.0)
                    .accessibilityLabel("Input level")
                if vm.detectedClippingLive { tooLoud }
                Spacer(minLength: 0)
                HStack {
                    Button("Cancel") { vm.cancelAndWipe() }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Button("Compare") { vm.finishRecordingAndCompare() }
                        .buttonStyle(.themeMain).keyboardShortcut(.defaultAction)
                }

            case .comparing:
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Comparing…").foregroundStyle(Theme.Ink.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            case .results(let cleanText, let filteredText, let hadClipping):
                HStack(alignment: .top, spacing: 12) {
                    result("Without noise reduction", cleanText)
                    result("With noise reduction", filteredText)
                }
                if hadClipping { tooLoud }
                Spacer(minLength: 0)
                HStack {
                    Button("Cancel") { vm.cancelAndWipe() }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Button("Keep it off") { vm.choosePreference(enableRNNoise: false) }
                    Button("Turn it on") { vm.choosePreference(enableRNNoise: true) }
                }

            case .failed(let err):
                Text(err).foregroundStyle(Theme.Ink.caution).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                HStack {
                    Button("Close") { vm.cancelAndWipe() }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Button("Try Again") { vm.start20SecondRecording() }.buttonStyle(.themeMain).keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(Theme.Space.group)
        .frame(width: 520, height: 250, alignment: .topLeading)
        .themedWindow()
    }

    private var tooLoud: some View {
        Text("Too loud at times. Lower the input level of the microphone.")
            .foregroundStyle(Theme.Ink.caution)
    }

    private func result(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).foregroundStyle(Theme.Ink.secondary)
            ScrollView { DictationParagraphs(text: text).font(Theme.Font.reading).textSelection(.enabled) }
                .padding(Theme.Space.edge).frame(maxWidth: .infinity, maxHeight: 110)
                .group()
        }
    }
}

@MainActor
public final class MicrophoneCheckWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private var model: MicrophoneCheckViewModel?

    func close() { window?.close() }

    public func windowWillClose(_ notification: Notification) {
        model?.dispose()
        model = nil
        window?.contentView = nil
        window = nil
    }

    public func present(
        deviceUID: String?,
        deviceDisplayName: String,
        transcribe16k: @escaping ([Float]) async throws -> String,
        onSaveChoice: @escaping (Bool) -> Void
    ) {
        close()

        let vm = MicrophoneCheckViewModel(
            deviceUID: deviceUID,
            deviceDisplayName: deviceDisplayName,
            transcribe16k: transcribe16k,
            onSaveChoice: { [weak self] enabled in
                onSaveChoice(enabled)
                self?.close()
            },
            onClose: { [weak self] in
                self?.close()
            }
        )

        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 250),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        model = vm
        w.delegate = self
        w.isRestorable = false
        w.title = "Noise Reduction Test"
        w.center()
        w.isReleasedWhenClosed = false
        Theme.dress(w)
        w.contentView = NSHostingView(rootView: MicrophoneCheckRootView(vm: vm))
        self.window = w

        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }
}
