import AppKit
import AVFoundation
import Foundation
import JustDaberCore
import Testing
@testable import JustDaberApp
@testable import JustDaberAudio

/// What happens between pressing the key and speaking, and right after stopping.
@Suite struct MicrophoneStartTests {
    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        private var count = 0
        func add(_ s: String) { lock.withLock { items.append(s) } }
        func add(samples n: Int) { lock.withLock { count += n } }
        var all: [String] { lock.withLock { items } }
        var samples: Int { lock.withLock { count } }
    }

    /// A 48 kHz microphone that delivers one second of a 440 Hz tone in 10 ms buffers.
    private final class ToneInput: CaptureInput {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!
        let deviceID: AudioDeviceID
        var deviceName: String { "Microphone \(deviceID)" }
        var isConnected = true
        let isStandIn: Bool
        let log: Log, queue: DispatchQueue, fails: Bool
        private(set) var fail: ((Bool) -> Void)?
        init(_ id: AudioDeviceID = 7, log: Log, queue: DispatchQueue, fails: Bool = false, isStandIn: Bool = false) {
            deviceID = id; self.log = log; self.queue = queue; self.fails = fails; self.isStandIn = isStandIn
        }
        func converter(to output: AVAudioFormat) throws -> AVAudioConverter { AVAudioConverter(from: format, to: output)! }
        func start(onFailure: @escaping (Bool) -> Void, receive: @escaping (AVAudioPCMBuffer) -> Void) throws {
            if fails { throw AudioCaptureError.engineStartFailed("test") }
            fail = onFailure
            for block in 0..<100 {
                let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480)!
                buffer.frameLength = 480
                for i in 0..<480 { buffer.floatChannelData![0][i] = 0.3 * sinf(2 * .pi * 440 * Float(block * 480 + i) / 48000) }
                queue.async { receive(buffer) }
            }
        }
        func stop() { log.add("microphone off") }
    }

    private func capture(_ log: Log, fails: Bool = false) -> LiveAudioCapture {
        let hold = InterfaceHold(open: { log.add("hold \($0)"); return { log.add("let go") } }, schedule: { _, _ in })
        let capture = LiveAudioCapture(hold: hold, permission: { true }) { ToneInput(log: log, queue: $2, fails: fails) }
        capture.keepInterfaceReady(seconds: 300)
        return capture
    }

    /// Every microphone that was opened, in order. `refusing` do not start.
    private final class Desk: @unchecked Sendable {
        var opened: [ToneInput] = []
        var queue: DispatchQueue?
        func capture(_ log: Log, devices: [AudioDeviceID], refusing: Set<AudioDeviceID> = [], pinIsMissing: Bool = false) -> LiveAudioCapture {
            let capture = LiveAudioCapture(hold: InterfaceHold(open: { _ in nil }, schedule: { _, _ in }), permission: { true }) { _, failed, queue in
                self.queue = queue
                guard let id = devices.first(where: { $0 != failed }) else { throw MicrophoneRoute.Failure.disconnected }
                let input = ToneInput(id, log: log, queue: queue, fails: refusing.contains(id), isStandIn: pinIsMissing)
                self.opened.append(input)
                return input
            }
            capture.onInputNotice { log.add($0) }
            return capture
        }
        /// After everything the current microphone delivered.
        func fail(unplugged: Bool, lostSound: Bool = false) {
            queue!.sync { self.opened.last!.isConnected = !unplugged; self.opened.last!.fail?(lostSound) }
        }
    }

    @Test func anUnpluggedMicrophoneHandsOverToTheNext() async throws {
        let log = Log(), id = SessionID(), desk = Desk(), capture = desk.capture(log, devices: [7, 8])
        try await start(capture, id, log)
        desk.fail(unplugged: true)
        #expect(capture.currentInputName == "Microphone 8")
        let end = await capture.stopAndDrain(sessionID: id)
        #expect(abs(log.samples - 32000) <= 32, "one second from each, joined")
        #expect(Int(end.endSample) == log.samples)
        #expect(!end.hadGap)
        #expect(log.all.contains("Microphone 7 disconnected. Recording with Microphone 8"))
        #expect(!log.all.contains("anomaly"))
    }

    @Test func aMicrophoneThatChangedItsFormatIsOpenedAgain() async throws {
        let log = Log(), id = SessionID(), desk = Desk(), capture = desk.capture(log, devices: [7, 8])
        try await start(capture, id, log)
        desk.fail(unplugged: false)
        #expect(desk.opened.map(\.deviceID) == [7, 7])
        desk.fail(unplugged: false, lostSound: true)
        let end = await capture.stopAndDrain(sessionID: id)
        #expect(end.hadGap, "sound was lost, so the text is shown and not pasted")
        #expect(!log.all.contains { $0.contains("Recording with") })
    }

    @Test func withoutAnotherMicrophoneTheTextSoFarIsKept() async throws {
        let log = Log(), id = SessionID(), desk = Desk(), capture = desk.capture(log, devices: [7])
        try await start(capture, id, log)
        desk.fail(unplugged: true)
        #expect(log.all.contains("anomaly"))
        let end = await capture.stopAndDrain(sessionID: id)
        #expect(end.hadGap)
        #expect(abs(log.samples - 16000) <= 32)
    }

    @Test func aMicrophoneThatRefusesToStartIsReplaced() async throws {
        let log = Log(), id = SessionID(), desk = Desk(), capture = desk.capture(log, devices: [7, 8], refusing: [7])
        try await start(capture, id, log)
        #expect(capture.currentInputName == "Microphone 8")
        await capture.cancelCapture(sessionID: id)
        #expect(log.all.contains("Your microphone is not available. Recording with Microphone 8"))
    }

    @Test func aStandInIsAnnouncedOnce() async throws {
        let log = Log(), desk = Desk(), capture = desk.capture(log, devices: [8], pinIsMissing: true)
        for _ in 0..<2 {
            let id = SessionID()
            try await start(capture, id, log)
            _ = await capture.stopAndDrain(sessionID: id)
        }
        #expect(log.all.filter { $0.contains("Recording with Microphone 8") }.count == 1)
    }

    private func start(_ capture: LiveAudioCapture, _ id: SessionID, _ log: Log) async throws {
        try await capture.startCapture(sessionID: id, preferredDeviceUID: nil, enableRNNoise: false,
                                       onChunk: { log.add(samples: $0.samples.count) }, onGapOrHardwareChange: { _ in log.add("anomaly") })
    }

    @Test func theInterfaceIsHeldBeforeTheMicrophoneCloses() async throws {
        for cancel in [false, true] {
            let log = Log(), id = SessionID(), capture = capture(log)
            try await start(capture, id, log)
            if cancel { await capture.cancelCapture(sessionID: id) } else { _ = await capture.stopAndDrain(sessionID: id) }
            #expect(log.all.first == "hold 7")
            #expect(log.all.contains("microphone off"))
            #expect(!log.all.contains("let go"))
        }
    }

    @Test func aMicrophoneThatDidNotStartIsNotHeld() async {
        let log = Log(), capture = capture(log, fails: true)
        await #expect(throws: AudioCaptureError.self) { try await start(capture, SessionID(), log) }
        #expect(!log.all.contains("hold 7"), "waking a sleeping interface here would block for half a second")
    }

    @Test func oneSecondOfSpeechArrivesWhole() async throws {
        let log = Log(), id = SessionID(), capture = capture(log)
        try await start(capture, id, log)
        let end = await capture.stopAndDrain(sessionID: id)
        #expect(abs(log.samples - 16000) <= 16)
        #expect(Int(end.endSample) == log.samples)
        #expect(!end.hadGap)
        #expect(end.hadNonZeroSignal)
    }

    /// The notice comes while the microphone opens. The capsule must not wipe it a moment later.
    @MainActor @Test func aNoticeAboutTheMicrophoneCanBeRead() async throws {
        let hud = FloatingHUDController(showsPanel: false), id = SessionID()
        let listening = SessionPhase.recording(id, .hebrew, isModelWarming: false)
        hud.updatePhase(.starting(id, .hebrew))
        hud.showNotice("Recording with Microphone 8", seconds: 0.2)
        hud.updatePhase(listening)
        #expect(hud.viewModel.mode == .noticeBanner(message: "Recording with Microphone 8", isWarning: false))
        try await Task.sleep(for: .milliseconds(400))
        #expect(hud.viewModel.mode == .capsule(state: .recording, isMixedLanguage: false))

        // An older notice gives way at once: the capsule is the only sign that the microphone is on.
        hud.updatePhase(.idle)
        hud.showNotice("Copied", seconds: 5)
        hud.updatePhase(.starting(id, .hebrew))
        #expect(hud.viewModel.mode == .capsule(state: .starting, isMixedLanguage: false))
    }

    @Test func soundsMarkOnlyARecordingThatHappened() {
        typealias Cue = GentleSoundCuePlayer.CueKind
        let id = SessionID()
        let starting = SessionPhase.starting(id, .hebrew), finalizing = SessionPhase.finalizing(id, .hebrew)
        let warming = SessionPhase.recording(id, .hebrew, isModelWarming: true)
        let ready = SessionPhase.recording(id, .hebrew, isModelWarming: false)
        #expect(Cue.forChange(from: .idle, to: starting) == nil)
        #expect(Cue.forChange(from: starting, to: warming) == .startRecording)
        #expect(Cue.forChange(from: warming, to: ready) == nil)
        #expect(Cue.forChange(from: ready, to: finalizing) == .stopRecording)
        #expect(Cue.forChange(from: ready, to: .idle) == .stopRecording)
        #expect(Cue.forChange(from: finalizing, to: .idle) == nil)
        // Released, or failed, before the microphone was on.
        #expect(Cue.forChange(from: starting, to: finalizing) == nil)
        #expect(Cue.forChange(from: starting, to: .idle) == nil)
    }

    /// Real flag values: 0x100000 any ⌘, 0x08 left ⌘, 0x10 right ⌘.
    @MainActor @Test func rightCommandWorksAfterItWasReleasedWithLeftCommandDown() {
        let manager = GlobalHotkeyManager()
        let right = HotkeyBinding(keyCode: 54, carbonModifiers: 0, isSingleModifier: true)
        manager.applyBindings(primary: right, mixedOneShot: .defaultMixedOneShot, recovery: .defaultRecovery, polishEnabled: false)
        defer { manager.setPaused(true) }
        var presses = 0
        manager.onPrimaryKeyDown = { presses += 1 }
        func key(_ code: UInt16, _ flags: UInt) {
            manager.handleFlagsChanged(NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: .init(rawValue: flags),
                timestamp: 0, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                isARepeat: false, keyCode: code)!)
        }
        key(54, 0x100010); key(55, 0x100018); key(54, 0x100008); key(55, 0)
        #expect(presses == 1)
        usleep(80_000) // longer than the key-bounce guard
        key(54, 0x100010)
        #expect(presses == 2)
    }
}
