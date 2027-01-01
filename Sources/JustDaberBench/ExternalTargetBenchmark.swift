import Foundation
import AppKit
import JustDaberCore
import JustDaberAudio
import JustDaberProcessing
import JustDaberEngines
import JustDaberDelivery

// MARK: - Wire Protocol between Bench Driver and Isolated External Target Process

struct ExternalTargetEvent: Codable, Sendable {
    let event: String
    let pid: Int32?
    let text: String?
    let tsMs: Double

    enum CodingKeys: String, CodingKey {
        case event
        case pid
        case text
        case tsMs = "ts_ms"
    }
}

struct ExternalTrialRecord: Sendable {
    let trackName: String
    let modelID: String
    let clipID: String
    let category: String
    let runKind: String // "cold_start" | "warm" | "language_switch"
    let stopToDecodeDoneMs: Double?
    let stopToRequestMs: Double?
    let externalVisibleMs: Double?
    let deliveryStatus: String
    let deliveryFailed: Bool
    let isUnverified: Bool
    let isDuplicate: Bool
    let exactFullTextAppeared: Bool
}

// MARK: - Separate-Process Isolated External macOS Target Host (`--external-target-host`)

@MainActor
final class IsolatedExternalTargetHost: NSObject, NSTextViewDelegate {
    private static var shared: IsolatedExternalTargetHost?
    private let clock = SystemMonotonicClock()
    private var window: NSWindow!
    private var textView: NSTextView!

    static func runProcessLoop() -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let host = IsolatedExternalTargetHost()
        Self.shared = host
        host.start()
        app.run()
        exit(0)
    }

    private func start() {
        let scroll = NSScrollView(frame: NSRect(x: 16, y: 16, width: 528, height: 188))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder

        let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: 528, height: 188))
        tv.isEditable = true
        tv.isSelectable = true
        tv.isRichText = false
        tv.allowsUndo = false
        tv.font = .systemFont(ofSize: 15)
        tv.delegate = self
        scroll.documentView = tv
        self.textView = tv

        let w = NSWindow(
            contentRect: NSRect(x: 180, y: 220, width: 560, height: 220),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        w.title = "JustDaber External Bench Target"
        w.contentView?.addSubview(scroll)
        self.window = w

        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
        w.makeFirstResponder(tv)

        emit(ExternalTargetEvent(
            event: "ready",
            pid: ProcessInfo.processInfo.processIdentifier,
            text: nil,
            tsMs: clock.nowMilliseconds()
        ))

        // Listen for line-delimited commands from the bench driver on stdin.
        // Schedule directly on CFRunLoopGetMain() so commands run inside NSApp.run() even when started from async @main!
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            let mainRL = CFRunLoopGetMain()
            while let line = readLine(strippingNewline: true) {
                let cmd = line.trimmingCharacters(in: .whitespacesAndNewlines)
                CFRunLoopPerformBlock(mainRL, CFRunLoopMode.commonModes.rawValue) {
                    MainActor.assumeIsolated {
                        self?.handleCommand(cmd)
                    }
                }
                CFRunLoopWakeUp(mainRL)
            }
            CFRunLoopPerformBlock(mainRL, CFRunLoopMode.commonModes.rawValue) {
                MainActor.assumeIsolated {
                    NSApp.terminate(nil)
                }
            }
            CFRunLoopWakeUp(mainRL)
        }
    }

    private func handleCommand(_ cmd: String) {
        if cmd == "RESET" {
            textView.string = ""
            window.displayIfNeeded()
            CATransaction.flush()
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            window.makeFirstResponder(textView)
            emit(ExternalTargetEvent(event: "reset_ok", pid: nil, text: "", tsMs: clock.nowMilliseconds()))
        } else if cmd == "FOCUS" {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            window.makeFirstResponder(textView)
            emit(ExternalTargetEvent(event: "focus_ok", pid: nil, text: nil, tsMs: clock.nowMilliseconds()))
        } else if cmd.hasPrefix("SELF_TEST_INJECT:") {
            let payload = String(cmd.dropFirst("SELF_TEST_INJECT:".count))
            textView.insertText(payload, replacementRange: textView.selectedRange())
        } else if cmd == "QUIT" {
            window.close()
            NSApp.terminate(nil)
            exit(0)
        }
    }

    func textDidChange(_ notification: Notification) {
        textView.display()
        window.displayIfNeeded()
        CATransaction.flush()
        let ts = clock.nowMilliseconds()
        emit(ExternalTargetEvent(event: "text", pid: nil, text: textView.string, tsMs: ts))
    }

    private func emit(_ event: ExternalTargetEvent) {
        if let data = try? JSONEncoder().encode(event),
           let str = String(data: data, encoding: .utf8) {
            print(str)
            fflush(stdout)
        }
    }
}

// MARK: - Bench Driver Client for Isolated External Target Process

final class ExternalTargetClient: @unchecked Sendable {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<ExternalTargetEvent?, Never>
    }

    private let process: Process
    private let stdinHandle: FileHandle
    private let lock = NSLock()
    private var eventQueue: [ExternalTargetEvent] = []
    private var waiters: [Waiter] = []
    private var closed = false

    let childPID: Int32

    private init(process: Process, stdinHandle: FileHandle, childPID: Int32) {
        self.process = process
        self.stdinHandle = stdinHandle
        self.childPID = childPID
    }

    static func launch(executablePath: String) async throws -> ExternalTargetClient {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executablePath)
        proc.arguments = ["--external-target-host"]

        let inPipe = Pipe()
        let outPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = Pipe()

        try proc.run()
        let client = ExternalTargetClient(process: proc, stdinHandle: inPipe.fileHandleForWriting, childPID: proc.processIdentifier)

        // Background line reader for stdout JSON events
        DispatchQueue.global(qos: .userInteractive).async {
            let handle = outPipe.fileHandleForReading
            var buffer = Data()
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                while let nl = buffer.firstIndex(of: 0x0A) {
                    let lineData = buffer.subdata(in: buffer.startIndex..<nl)
                    buffer.removeSubrange(buffer.startIndex...nl)
                    if let ev = try? JSONDecoder().decode(ExternalTargetEvent.self, from: lineData) {
                        client.pushEvent(ev)
                    }
                }
            }
            client.markClosed()
        }

        // Wait for "ready" handshake (up to 4s)
        let deadline = Date().addingTimeInterval(4.0)
        while Date() < deadline {
            if let ev = await client.nextEvent(timeoutMs: 500), ev.event == "ready" {
                return client
            }
        }
        client.terminate()
        throw NSError(domain: "JustDaberBench", code: 1, userInfo: [NSLocalizedDescriptionKey: "External target host failed to become ready."])
    }

    func sendCommand(_ cmd: String) {
        if let data = "\(cmd)\n".data(using: .utf8) {
            try? stdinHandle.write(contentsOf: data)
        }
    }

    func resetAndFocus() async -> Bool {
        drainQueuedEvents()
        sendCommand("RESET")
        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline {
            if let ev = await nextEvent(timeoutMs: 300), ev.event == "reset_ok" {
                // Brief settle so macOS finishes frontmost app activation across processes
                try? await Task.sleep(nanoseconds: 80_000_000)
                return true
            }
        }
        return false
    }

    /// Waits for text events from the separate process after `stopDictation()`.
    /// Observes an additional 180ms settle window after first appearance to catch any accidental duplicate paste!
    func observeExternalText(expectedText: String, timeoutMs: Int = 1200) async -> (firstVisibleTsMs: Double?, finalText: String, textEventCount: Int) {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        var firstMatchTs: Double? = nil
        var latestText = ""
        var count = 0

        while Date() < deadline {
            let remainingMs = max(10, Int(deadline.timeIntervalSinceNow * 1000))
            let pollMs = (firstMatchTs != nil) ? min(180, remainingMs) : min(120, remainingMs)
            if let ev = await nextEvent(timeoutMs: pollMs) {
                if ev.event == "text", let txt = ev.text {
                    count += 1
                    latestText = txt
                    if firstMatchTs == nil && !txt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        if txt.contains(expectedText) || txt.trimmingCharacters(in: .whitespacesAndNewlines) == expectedText.trimmingCharacters(in: .whitespacesAndNewlines) {
                            firstMatchTs = ev.tsMs
                        }
                    }
                }
            } else if firstMatchTs != nil {
                // 180ms quiet window after text appeared -> no duplicate paste arrived
                break
            }
        }
        return (firstMatchTs, latestText, count)
    }

    func terminate() {
        sendCommand("QUIT")
        try? stdinHandle.close()
        if process.isRunning {
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { [proc = process] in
                if proc.isRunning { proc.terminate() }
            }
        }
    }

    private func drainQueuedEvents() {
        lock.withLock {
            eventQueue.removeAll()
        }
    }

    private func pushEvent(_ ev: ExternalTargetEvent) {
        let waiter: Waiter? = lock.withLock {
            if !waiters.isEmpty {
                return waiters.removeFirst()
            } else {
                eventQueue.append(ev)
                return nil
            }
        }
        waiter?.continuation.resume(returning: ev)
    }

    private func markClosed() {
        let pending: [Waiter] = lock.withLock {
            closed = true
            let list = waiters
            waiters.removeAll()
            return list
        }
        for w in pending { w.continuation.resume(returning: nil) }
    }

    private func timeoutWaiter(id: UUID) {
        let matched: Waiter? = lock.withLock {
            guard let idx = waiters.firstIndex(where: { $0.id == id }) else { return nil }
            return waiters.remove(at: idx)
        }
        matched?.continuation.resume(returning: nil)
    }

    private func nextEvent(timeoutMs: Int) async -> ExternalTargetEvent? {
        enum Immediate {
            case event(ExternalTargetEvent)
            case closed
            case wait
        }
        let immediate: Immediate = lock.withLock {
            if !eventQueue.isEmpty {
                return .event(eventQueue.removeFirst())
            }
            return closed ? .closed : .wait
        }
        switch immediate {
        case .event(let ev): return ev
        case .closed: return nil
        case .wait: break
        }

        let waiterID = UUID()
        return await withCheckedContinuation { cont in
            var immediateEvent: ExternalTargetEvent? = nil
            var alreadyClosed = false
            lock.withLock {
                if !eventQueue.isEmpty {
                    immediateEvent = eventQueue.removeFirst()
                } else if closed {
                    alreadyClosed = true
                } else {
                    waiters.append(Waiter(id: waiterID, continuation: cont))
                }
            }
            if let ev = immediateEvent {
                cont.resume(returning: ev)
                return
            }
            if alreadyClosed {
                cont.resume(returning: nil)
                return
            }
            DispatchQueue.global(qos: .userInteractive).asyncAfter(
                deadline: .now() + .milliseconds(max(10, timeoutMs))
            ) { [weak self] in
                self?.timeoutWaiter(id: waiterID)
            }
        }
    }
}

// MARK: - End-to-End External Benchmark Runner (`JustDaberBench --external [--runs N]`)

enum ExternalBenchmarkRunner {
    static func runSelfTestIPC(executablePath: String) async throws {
        let clock = SystemMonotonicClock()
        let client = try await ExternalTargetClient.launch(executablePath: executablePath)
        defer { client.terminate() }

        let myPID = ProcessInfo.processInfo.processIdentifier
        guard client.childPID != myPID else {
            throw NSError(domain: "JustDaberBench", code: 2, userInfo: [NSLocalizedDescriptionKey: "Child PID matched driver PID"])
        }

        let resetOK = await client.resetAndFocus()
        guard resetOK else {
            throw NSError(domain: "JustDaberBench", code: 3, userInfo: [NSLocalizedDescriptionKey: "RESET handshake failed"])
        }

        let tSend = clock.nowMilliseconds()
        let probe = "בדיקת IPC חיצונית תקינה"
        client.sendCommand("SELF_TEST_INJECT:\(probe)")
        let obs = await client.observeExternalText(expectedText: probe, timeoutMs: 1000)
        guard let ts = obs.firstVisibleTsMs, ts >= tSend, obs.finalText == probe else {
            throw NSError(domain: "JustDaberBench", code: 4, userInfo: [NSLocalizedDescriptionKey: "External IPC observation failed: '\(obs.finalText)'"])
        }
        print(String(format: "[OK] External separate-process target IPC verified (driverPID=%d, targetPID=%d, roundTrip=%.2fms)",
                     myPID, client.childPID, ts - tSend))
    }

    static func runExternalSuite(executablePath: String, clips: [BenchClip], warmRepeats: Int) async throws {
        let clock = SystemMonotonicClock()
        let hasPermission = MacTextInsertionService.isAutoPasteFullyTrusted(promptIfNeeded: false)
        print("\n=== JustDaber Real External-Process End-to-End Benchmark ===")
        print("Accessibility + PostEvent Trusted for runner: \(hasPermission ? "YES" : "NO")")

        guard hasPermission else {
            print("[BLOCKED] This terminal/runner does not have macOS Accessibility + PostEvent permission.")
            print("Grant Accessibility access to your Terminal (or run from a trusted host) and re-run:")
            print("  swift run -c release JustDaberBench --external --runs 10")
            print("External visibility remains honestly marked as 'לא נמדד' (never substituted with 0 or internal timing).")
            return
        }

        let client = try await ExternalTargetClient.launch(executablePath: executablePath)
        defer { client.terminate() }
        print("[OK] Launched isolated external target process (PID=\(client.childPID), separate from driver PID=\(ProcessInfo.processInfo.processIdentifier))")

        let registry = ModelRegistry()
        let processor = LocalTextProcessor()
        let realDelivery = MacTextInsertionService(clock: clock)
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("JustDaberExtBench_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var records: [ExternalTrialRecord] = []

        func runTrack(trackName: String, modelID: String, adapter: ASRAdapter, descriptor: ModelDescriptor, sequence: [(BenchClip, String)]) async throws {
            let settingsStore = SettingsStore(directory: tempDir.appendingPathComponent(UUID().uuidString, isDirectory: true))
            settingsStore.update {
                $0.hebrewModelID = modelID
                $0.multilingualModelID = modelID
                $0.smartSpacingEnabled = false
                $0.allowClipboardFallback = true
            }

            let replayer = RealtimeAudioReplayer()
            let pool = BenchFixedModelPool(descriptor: descriptor, adapter: adapter)
            let recovery = RecoveryStore(clock: clock)
            let metrics = MetricsStore()
            let coordinator = SessionCoordinator(
                settingsStore: settingsStore,
                audioCapture: replayer,
                modelPool: pool,
                textProcessor: processor,
                deliveryService: realDelivery,
                recoveryStore: recovery,
                metricsStore: metrics,
                clock: clock
            )

            // Load model once; first trial is COLD (before warmUp), subsequent trials are WARM / LANGUAGE_SWITCH!
            try await adapter.load(descriptor)

            for (idx, (clip, kind)) in sequence.enumerated() {
                if idx == 1 {
                    try await adapter.warmUp()
                }
                guard await client.resetAndFocus() else { continue }
                await replayer.configure(samples: clip.samples, realtime: true)

                await coordinator.startDictation(overrideLanguage: clip.language)
                await replayer.waitUntilReplayEmittedAllSamples()
                try? await Task.sleep(nanoseconds: 20_000_000)

                let tStop = clock.nowMilliseconds()
                await coordinator.stopDictation()

                let recs = await metrics.allRecords()
                let lastMetric = recs.last
                let expectedOut = (await recovery.current())?.processedText ?? ""
                let obs = await client.observeExternalText(expectedText: expectedOut, timeoutMs: 1200)

                let extVisibleMs: Double? = {
                    guard let ts = obs.firstVisibleTsMs, ts >= tStop else { return nil }
                    return ts - tStop
                }()
                let trimmedFinal = obs.finalText.trimmingCharacters(in: .whitespacesAndNewlines)
                let trimmedExpected = expectedOut.trimmingCharacters(in: .whitespacesAndNewlines)
                let duplicateByText = !trimmedExpected.isEmpty && (trimmedFinal.components(separatedBy: trimmedExpected).count - 1) > 1
                let exactOnce = !trimmedExpected.isEmpty && trimmedFinal == trimmedExpected
                let status = lastMetric?.deliveryStatus ?? "unknown"
                let failed = (status == DeliveryStatus.blocked.rawValue || status == DeliveryStatus.failed.rawValue || extVisibleMs == nil)
                let unverified = (status == DeliveryStatus.unverified.rawValue && extVisibleMs == nil)

                let rec = ExternalTrialRecord(
                    trackName: trackName,
                    modelID: modelID,
                    clipID: clip.id,
                    category: clip.category,
                    runKind: kind,
                    stopToDecodeDoneMs: lastMetric?.finalDecodeMs,
                    stopToRequestMs: lastMetric?.stopToRequestMs,
                    externalVisibleMs: extVisibleMs,
                    deliveryStatus: status,
                    deliveryFailed: failed,
                    isUnverified: unverified,
                    isDuplicate: duplicateByText,
                    exactFullTextAppeared: exactOnce
                )
                records.append(rec)
                let visStr = extVisibleMs.map { String(format: "%.0fms", $0) } ?? "לא נמדד"
                print(String(format: "[EXT · %@ · %@] %@ -> externalVisible=%@ | status=%@ | exactOnce=%@ | dup=%@",
                             trackName, kind, clip.id, visStr, status, exactOnce ? "YES" : "NO", duplicateByText ? "YES" : "NO"))
            }

            await adapter.unload()
        }

        let heShort = clips.first(where: { $0.id == "he_negation_short" }) ?? clips[0]
        let heEnglish = clips.first(where: { $0.id == "he_english_term" }) ?? heShort
        let ruShort = clips.first(where: { $0.id == "ru_short" })
        let enShort = clips.first(where: { $0.id == "en_short" })
        let mixClip = clips.first(where: { $0.id == "mixed_ru_he" })

        if let desc = await registry.descriptor(for: "ivrit-turbo-f16") {
            var seq: [(BenchClip, String)] = [(heShort, "cold_start")]
            for i in 0..<max(1, warmRepeats) {
                seq.append((i % 2 == 0 ? heShort : heEnglish, "warm"))
            }
            try await runTrack(trackName: "Whisper-He-Rolling", modelID: "ivrit-turbo-f16", adapter: WhisperRollingAdapter(clock: clock), descriptor: desc, sequence: seq)
        }

        if let desc = await registry.descriptor(for: "whisper-turbo-q8"), let ru = ruShort, let en = enShort, let mix = mixClip {
            let seq: [(BenchClip, String)] = [
                (ru, "cold_start"),
                (en, "language_switch"),
                (mix, "language_switch"),
                (ru, "language_switch")
            ]
            try await runTrack(trackName: "Whisper-Multi-Q8", modelID: "whisper-turbo-q8", adapter: WhisperRollingAdapter(clock: clock), descriptor: desc, sequence: seq)
        }

        let reportMD = buildExternalMarkdown(records: records)
        let outURL = URL(fileURLWithPath: "Benchmark-External-Report.md")
        try? reportMD.write(to: outURL, atomically: true, encoding: .utf8)
        print("\n[OK] External end-to-end report written to: \(outURL.path)")
    }

    private static func fmt(_ v: Double?) -> String {
        guard let v else { return "לא נמדד" }
        return String(format: "%.0f מ״ש", v)
    }

    static func buildExternalMarkdown(records: [ExternalTrialRecord]) -> String {
        var lines: [String] = []
        lines.append("# דוח מדידה חיצונית מקצה לקצה — JustDaber (תהליך חיצוני מבודד)")
        lines.append("")
        lines.append("מדידה זו עברה דרך `MacTextInsertionService` האמיתי אל חלון `NSTextView` בתהליך macOS נפרד (`PID` שונה) עם שעון קרנל משותף (`mach_continuous_time`).")
        lines.append("")
        lines.append("| מסלול | סוג ריצה | ניסיונות | p50 חיצוני | p95 חיצוני | מקסימום | < 1 שנ׳ (מלא פעם אחת) | כפילויות | כישלונות | לא מאומתים |")
        lines.append("|---|---|---:|---:|---:|---:|---:|---:|---:|---:|")

        let groups = Dictionary(grouping: records) { "\($0.trackName)|\($0.runKind)" }
        for key in groups.keys.sorted() {
            guard let g = groups[key], let first = g.first else { continue }
            let vals = g.compactMap(\.externalVisibleMs).sorted()
            let p50 = vals.isEmpty ? nil : MetricsStore.nearestRankPercentile(sorted: vals, percentile: 50)
            let p95 = vals.isEmpty ? nil : MetricsStore.nearestRankPercentile(sorted: vals, percentile: 95)
            let mx = vals.last
            let slaOk = g.filter { ($0.externalVisibleMs ?? Double.infinity) < 1000.0 && $0.exactFullTextAppeared && !$0.isDuplicate }.count
            let dups = g.filter(\.isDuplicate).count
            let fails = g.filter(\.deliveryFailed).count
            let unv = g.filter(\.isUnverified).count
            lines.append(String(
                format: "| %@ | %@ | %d | %@ | %@ | %@ | %d/%d | %d | %d | %d |",
                first.trackName, first.runKind, g.count, fmt(p50), fmt(p95), fmt(mx), slaOk, g.count, dups, fails, unv
            ))
        }
        lines.append("")
        return lines.joined(separator: "\n")
    }
}
