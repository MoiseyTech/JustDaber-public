import Foundation
import Testing
@testable import JustDaberCore
@testable import JustDaberProcessing
@testable import JustDaberEngines

@Suite struct StudyToolsTests {
    @Test func studyPromptsNeverReplaceExistingSnippets() {
        let mine = SnippetEntry(triggerPhrase: "תבחן אותי.", expansionText: "שלי")
        let dictionary = [DictionaryEntry(spokenForms: ["סיכום למבחן"], writtenForm: "Summary")]
        let added = StudySnippets.missing(from: [mine], dictionary: dictionary)
        #expect(added.count == StudySnippets.all.count - 2)
        #expect(!added.contains { $0.triggerPhrase == "תבחן אותי" || $0.triggerPhrase == "סיכום למבחן" })
        #expect(StudySnippets.missing(from: added + [mine], dictionary: dictionary).isEmpty)
        #expect(AppSettings().snippets.isEmpty && !AppSettings().snippetsEnabled)
        for item in StudySnippets.all {
            let entry = [SnippetEntry(triggerPhrase: item.phrase, expansionText: item.text)]
            #expect(SnippetExpander.expandIfMatched(rawText: item.phrase + ".", snippets: entry, dictionary: []).text == item.text)
            // The phrase inside a longer sentence stays ordinary dictation.
            #expect(!SnippetExpander.expandIfMatched(rawText: item.phrase + " על התא", snippets: entry, dictionary: []).didExpand)
        }
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/ffmpeg")))
    func audioOverThirtyMinutesIsRefused() throws {
        // Silent 8-bit WAV at 1 kHz, so the files stay small. Nothing is transcribed.
        func wav(seconds: Int) throws -> URL {
            let count = seconds * 1000
            var data = Data("RIFF".utf8)
            func add<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
            add(UInt32(36 + count)); data.append(Data("WAVEfmt ".utf8)); add(UInt32(16)); add(UInt16(1)); add(UInt16(1))
            add(UInt32(1000)); add(UInt32(1000)); add(UInt16(1)); add(UInt16(8)); data.append(Data("data".utf8)); add(UInt32(count))
            data.append(Data(repeating: 128, count: count))
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
            try data.write(to: url)
            return url
        }
        let long = try wav(seconds: 1802), allowed = try wav(seconds: 1795)
        defer { for url in [long, allowed] { try? FileManager.default.removeItem(at: url) } }
        do {
            _ = try LocalFileTranscription.readPCM(long)
            Issue.record("A file over 30 minutes was accepted")
        } catch LocalFileTranscription.Failure.long {}
        #expect(LocalFileTranscription.Failure.long.errorDescription == "Choose a recording up to 30 minutes long.")
        #expect(try abs(LocalFileTranscription.readPCM(allowed).count - 1795 * 16000) < 1000)
    }

    @Test func idleSecondaryModelIsUnloadedButPrimaryAndActiveStay() async throws {
        let pool = ModelPool(registry: StandInModels.registry, maxCachedModels: 2, secondaryIdleSeconds: 0.15) { _ in MockASRAdapter() }
        let primary = "ivrit-turbo-f16", other = "whisper-turbo-q8"
        await pool.setPrimaryModel(primary)
        try await pool.preloadAndWarmUp(modelID: primary)
        _ = try await pool.acquireAdapter(modelID: other)
        try await Task.sleep(nanoseconds: 400_000_000)
        #expect(await Set(pool.loadedModelIDs()) == [primary, other])
        await pool.releaseLease(modelID: other)
        // Used again before the limit, so the first timer must not unload it.
        try await Task.sleep(nanoseconds: 50_000_000)
        _ = try await pool.acquireAdapter(modelID: other)
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(await Set(pool.loadedModelIDs()) == [primary, other])
        await pool.releaseLease(modelID: other)
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(await pool.loadedModelIDs() == [primary])
        // Changing the default language swaps which model may be unloaded.
        try await pool.preloadAndWarmUp(modelID: other)
        await pool.setPrimaryModel(other)
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(await pool.loadedModelIDs() == [other])
    }

    @Test func idlePrimaryIsUnloadedOnlyWhenAsked() async throws {
        #expect(!AppSettings().unloadIdleModel)
        #expect(try !JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8)).unloadIdleModel)
        #expect(try !JSONDecoder().decode(AppSettings.self, from: Data(#"{"unloadIdleModel":"x"}"#.utf8)).unloadIdleModel)
        var on = AppSettings()
        on.unloadIdleModel = true
        #expect(try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(on)).unloadIdleModel)

        let pool = ModelPool(registry: StandInModels.registry, maxCachedModels: 2, secondaryIdleSeconds: 0.1) { _ in MockASRAdapter() }
        let primary = "ivrit-turbo-f16"
        await pool.setPrimaryModel(primary)
        try await pool.preloadAndWarmUp(modelID: primary)
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(await pool.loadedModelIDs() == [primary])
        await pool.setPrimaryModel(primary, unloadWhenIdle: true)
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(await pool.loadedModelIDs().isEmpty)
        // A running dictation keeps it, and turning the option off again stops the timer.
        _ = try await pool.acquireAdapter(modelID: primary)
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(await pool.loadedModelIDs() == [primary])
        await pool.releaseLease(modelID: primary)
        await pool.setPrimaryModel(primary)
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(await pool.loadedModelIDs() == [primary])
    }
}
