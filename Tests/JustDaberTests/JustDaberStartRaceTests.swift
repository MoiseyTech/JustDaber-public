import Foundation
import Testing
@testable import JustDaberCore
@testable import JustDaberProcessing
@testable import JustDaberEngines

// Regression tests for interruptions while resolving the paste target.
// No actual lock, keyboard input, clipboard, model or microphone access.
private actor StartupInput: AudioCaptureProvider {
    private(set) var open = false
    private(set) var starts = 0

    func startCapture(sessionID: SessionID, preferredDeviceUID: String?, enableRNNoise: Bool,
                      onChunk: @escaping @Sendable (AudioChunk) -> Void,
                      onGapOrHardwareChange: @escaping @Sendable (String) -> Void) async throws {
        starts += 1
        open = true
    }
    func stopAndDrain(sessionID: SessionID) async -> (endSample: Int64, hadGap: Bool, hadNonZeroSignal: Bool) {
        open = false
        return (0, false, false)
    }
    func cancelCapture(sessionID: SessionID) async { open = false }
}

private actor StartupPool: ModelLeaseManaging {
    func acquireAdapter(modelID: String) async throws -> (adapter: ASRAdapter, descriptor: ModelDescriptor, wasWarm: Bool) {
        let descriptor = ModelDescriptor(id: modelID, displayNameHebrew: "Mock", version: "1",
            engine: .mock, architecture: "mock", files: [], sourceURL: "local", license: "MIT",
            supportedLanguages: DictationLanguageMode.allCases, quantization: "F16",
            isVerifiedSource: true, folderPath: "/tmp")
        return (MockASRAdapter(), descriptor, true)
    }
    func releaseLease(modelID: String) async {}
}

private actor StartupTarget: TextDeliveryProvider {
    private var blocked: CheckedContinuation<Void, Never>?
    private var released = false
    private(set) var deliveries = 0
    var waiting: Bool { blocked != nil }

    func captureTargetAtStart(sessionID: SessionID) async -> String? {
        if !released {
            await withCheckedContinuation { blocked = $0 }
        }
        return nil
    }
    func release() {
        released = true
        blocked?.resume()
        blocked = nil
    }
    func clearTarget(sessionID: SessionID) async {}
    func deliver(text: String, sessionID: SessionID, allowClipboardFallback: Bool,
                 smartSpacingEnabled: Bool) async -> DeliveryOutcome {
        deliveries += 1
        return DeliveryOutcome(status: .verified, blockReason: nil, usedClipboard: false, deliveryDurationMs: 1)
    }
}

@Suite struct JustDaberStartRaceTests {
    enum Interruption: String, Sendable, CaseIterable { case keyUp, cancel, lock }

    @Test(arguments: Interruption.allCases)
    func interruptionDuringTargetLookup(_ event: Interruption) async throws {
        let input = StartupInput()
        let target = StartupTarget()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let coordinator = SessionCoordinator(settingsStore: SettingsStore(directory: dir),
            audioCapture: input, modelPool: StartupPool(), textProcessor: LocalTextProcessor(),
            deliveryService: target, recoveryStore: RecoveryStore(), metricsStore: MetricsStore())

        let start = Task { await coordinator.handleHoldKeyDown() }
        // Wait for the explicit gate. The timeout only guards against a broken test setup.
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !(await target.waiting) && ContinuousClock.now < deadline {
            await Task.yield()
        }
        guard await target.waiting else {
            await target.release()
            await start.value
            await coordinator.cancelDictation()
            Issue.record("Target lookup did not reach the test gate")
            return
        }
        let before = await input.starts
        switch event {
        case .keyUp: await coordinator.handleHoldKeyUp()
        case .cancel: await coordinator.cancelDictation()
        case .lock: await coordinator.handleScreenLocked()
        }
        await target.release()
        await start.value

        let after = await input.starts
        let stillOpen = await input.open
        let deliveries = await target.deliveries
        #expect(after == before, "The microphone must not start after the interruption")
        #expect(!stillOpen, "Input remained open after the interruption")
        #expect(deliveries == 0)
        await coordinator.cancelDictation()
    }

    /// Bluetooth headphones deliver digital silence until their link is up. Words said then are lost,
    /// so the capsule and the start sound must wait for the first real sound.
    @Test func listeningIsShownOnlyOnceTheMicrophoneHears() async throws {
        final class Phases: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [SessionPhase] = []
            func add(_ p: SessionPhase) { lock.withLock { items.append(p) } }
            var isListening: Bool { lock.withLock { items.contains { if case .recording = $0 { true } else { false } } } }
        }
        actor SlowInput: AudioCaptureProvider {
            var send: (@Sendable (AudioChunk) -> Void)?
            var count: Int64 = 0
            func startCapture(sessionID: SessionID, preferredDeviceUID: String?, enableRNNoise: Bool,
                              onChunk: @escaping @Sendable (AudioChunk) -> Void,
                              onGapOrHardwareChange: @escaping @Sendable (String) -> Void) async throws { send = onChunk }
            func deliver(_ id: SessionID, _ chunks: Int, level: Float) {
                for _ in 0..<chunks {
                    send?(AudioChunk(sessionID: id, sequenceNumber: count, startSample: count * 320,
                                     samples: [Float](repeating: level, count: 320), rmsEnergy: level, isSpeechFrame: level > 0.01))
                    count += 1
                }
            }
            func stopAndDrain(sessionID: SessionID) async -> (endSample: Int64, hadGap: Bool, hadNonZeroSignal: Bool) { (count * 320, false, true) }
            func cancelCapture(sessionID: SessionID) async {}
        }
        // A muted microphone never gives a sound. After two seconds the capsule appears all the same.
        for (silent, level, expected) in [(10, Float(0.0003), true), (60, 0, false), (101, 0, true)] {
            let phases = Phases(), input = SlowInput(), target = StartupTarget()
            await target.release()
            let coordinator = SessionCoordinator(
                settingsStore: SettingsStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)),
                audioCapture: input, modelPool: StartupPool(), textProcessor: LocalTextProcessor(),
                deliveryService: target, recoveryStore: RecoveryStore(), metricsStore: MetricsStore())
            await coordinator.setUIObserver { if case .phaseChanged(let p) = $0 { phases.add(p) } }
            await coordinator.startDictation()
            guard case .starting(let id, _) = await coordinator.currentPhase() else { Issue.record("not starting"); return }
            await input.deliver(id, silent, level: 0)
            try await Task.sleep(for: .milliseconds(100))
            if silent <= 100 { #expect(!phases.isListening) }
            await input.deliver(id, 1, level: level)
            try await Task.sleep(for: .milliseconds(100))
            #expect(phases.isListening == expected, "after \(silent) silent frames")
            await coordinator.cancelDictation()
        }
    }
}
