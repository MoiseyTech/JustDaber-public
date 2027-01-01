import AVFAudio
import Foundation
import Testing
@testable import JustDaberCore
@testable import JustDaberDelivery
@testable import JustDaberEngines
@testable import JustDaberProcessing

/// Recordings kept for two weeks to find the cause of a wrong text. Only when switched on, only on this Mac.
@Suite struct RecordingLogTests {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rec-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private func info(_ text: String = "שלום", id: UUID = UUID(), date: Date = Date()) -> RecordingInfo {
        RecordingInfo(id: id, date: date, language: "hebrew", model: "m", version: "1", status: "verified", heard: text, written: text, stopToDoneMs: 200)
    }
    private func files(_ log: RecordingLog) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: log.folder, includingPropertiesForKeys: nil)) ?? []).sorted { $0.path < $1.path }
    }

    @Test func soundAndTextComeBackAsTheyWere() throws {
        let dir = try folder(), log = RecordingLog(directory: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        let samples = (0..<16000).map { Float(0.3 * sin(Double($0) * 0.05)) }
        log.save(samples, info: info("סעיף ג'"))
        log.finishPendingWrites()
        let saved = files(log)
        #expect(saved.map(\.pathExtension).sorted() == ["flac", "json"])
        let sound = try #require(saved.first { $0.pathExtension == "flac" })
        let file = try AVAudioFile(forReading: sound)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 20000))
        try file.read(into: buffer)
        #expect(file.fileFormat.sampleRate == 16000 && buffer.frameLength == 16000)
        let back = Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: 16000))
        #expect(zip(samples, back).allSatisfy { abs($0 - $1) < 0.0001 })
        let text = try #require(saved.first { $0.pathExtension == "json" })
        #expect(try JSONDecoder().decode(RecordingInfo.self, from: Data(contentsOf: text)).written == "סעיף ג'")
        #expect(try FileManager.default.attributesOfItem(atPath: sound.path)[.posixPermissions] as? Int == 0o600)
        #expect(try FileManager.default.attributesOfItem(atPath: log.folder.path)[.posixPermissions] as? Int == 0o700)
        #expect(try log.folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    }

    @Test func oldOnesGoAndTheFolderStaysUnderItsLimit() throws {
        let dir = try folder(), log = RecordingLog(directory: dir, maxBytes: 40_000)
        defer { try? FileManager.default.removeItem(at: dir) }
        var state: UInt32 = 1
        let noise = (0..<8000).map { _ -> Float in state = state &* 1_664_525 &+ 1_013_904_223; return Float(state >> 16) / 65536 - 0.5 }
        let now = Date(), old = UUID(), ids = (0..<4).map { _ in UUID() }
        log.save(noise, info: info(id: old, date: now.addingTimeInterval(-15 * 86400)))
        for (i, id) in ids.enumerated() { log.save(noise, info: info(id: id, date: now.addingTimeInterval(Double(i - 10)))) }
        log.purge(now: now)
        log.finishPendingWrites()
        let left = files(log)
        #expect(!left.contains { $0.path.contains(old.uuidString) })
        #expect(!left.contains { $0.path.contains(ids[0].uuidString) }, "the oldest goes first")
        #expect(left.filter { $0.path.contains(ids[3].uuidString) }.count == 2)
        #expect(left.reduce(0) { $0 + ((try? Data(contentsOf: $1).count) ?? 0) } <= 40_000)
    }

    @Test func deletingFromHistoryDeletesTheRecordingToo() async throws {
        let dir = try folder(), log = RecordingLog(directory: dir), history = TranscriptHistory(directory: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = UUID(), b = UUID()
        for id in [a, b] { log.save([Float](repeating: 0.1, count: 3200), info: info(id: id)) }
        try await history.delete(a)
        log.finishPendingWrites()
        #expect(files(log).count == 2 && files(log).allSatisfy { $0.path.contains(b.uuidString) })
        try await history.delete(nil)
        #expect(files(log).isEmpty)
    }

    @Test func itStopsByItselfAndIsOffAtFirst() throws {
        #expect(!AppSettings().keepsRecordings())
        var on = AppSettings()
        on.recordingsUntil = Date().addingTimeInterval(RecordingLog.days * 86400)
        let back = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(on))
        #expect(back.keepsRecordings())
        #expect(!back.keepsRecordings(now: Date().addingTimeInterval(14.1 * 86400)))
    }

    @Test func aDictationIsRecordedOnlyWhenAsked() async throws {
        let dir = try folder(), log = RecordingLog(directory: dir), settings = SettingsStore(directory: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        for (on, strict, expected) in [(false, false, 0), (true, true, 0), (true, false, 2)] {
            settings.update { $0.recordingsUntil = on ? Date().addingTimeInterval(1000) : nil; $0.strictZeroRetentionAfterDelivery = strict }
            let coordinator = SessionCoordinator(settingsStore: settings, audioCapture: BrokenInput(), modelPool: OneModel(),
                textProcessor: LocalTextProcessor(), deliveryService: NoPaste(), recoveryStore: RecoveryStore(),
                recordings: log, metricsStore: MetricsStore())
            await coordinator.startDictation()
            await coordinator.stopDictation()
            log.finishPendingWrites()
            #expect(files(log).count == expected)
        }
        let sound = try #require(files(log).first { $0.pathExtension == "flac" })
        #expect(try AVAudioFile(forReading: sound).length == 6400)
    }

    @Test func aCancelledDictationIsNotRecorded() async throws {
        let dir = try folder(), log = RecordingLog(directory: dir), settings = SettingsStore(directory: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        settings.update { $0.recordingsUntil = Date().addingTimeInterval(1000) }
        let coordinator = SessionCoordinator(settingsStore: settings, audioCapture: BrokenInput(), modelPool: OneModel(),
            textProcessor: LocalTextProcessor(), deliveryService: NoPaste(), recoveryStore: RecoveryStore(),
            recordings: log, metricsStore: MetricsStore())
        await coordinator.startDictation()
        await coordinator.cancelDictation()
        log.finishPendingWrites()
        #expect(files(log).isEmpty)
    }
}
