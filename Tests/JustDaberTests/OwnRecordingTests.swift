import Foundation
import Testing
@testable import JustDaberBench
@testable import JustDaberCore
@testable import JustDaberEngines

/// Rules that came out of checking a real voice note. All material here is made up.
@Suite struct OwnRecordingTests {
    // MARK: Lists read with short pauses. "|" is a full pause, "~" a short one.

    private func format(_ text: String) -> String? {
        VoiceCommands.format(text.replacingOccurrences(of: "|", with: String(VoiceCommands.mark))
            .replacingOccurrences(of: "~", with: String(VoiceCommands.shortPauseMark))) { s, _ in s }
    }

    @Test func shortPausesCountOnlyInAWholeList() {
        #expect(format("~רשימה ממוספרת לחם ~סעיף הבא חלב ~סוף רשימה ~שורה חדשה תודה") == "1. לחם\n2. חלב\n\nתודה")
        #expect(format("~numbered list one ~next item two ~next item three") == "1. one\n2. two\n3. three")
        // An item said in one breath belongs to the list that was already proven.
        #expect(format("~רשימה ממוספרת לחם ~סעיף הבא חלב, סעיף הבא מים ~סוף רשימה תודה") == "1. לחם\n2. חלב\n3. מים\nתודה")
        for text in ["תכין ~רשימה ממוספרת של השלבים", "כתוב ~שורה חדשה בטבלה", "יש ~רשימה ממוספרת ואחריה ~סעיף הבא בתאים",
                     "זה ~סעיף הבא וגם ~סעיף הבא", "~רשימה ממוספרת שלי ~סוף רשימה ~שורה חדשה כן"] {
            #expect(format(text) == nil)
        }
        // A short pause next to a full one changes nothing on its own.
        #expect(format("א |שורה חדשה ב ~שורה חדשה ג") == "א\nב שורה חדשה ג")
        #expect(VoiceCommands.strip("a \(VoiceCommands.shortPauseMark)b") == "a b")
        #expect(VoiceCommands.isOnlyCommand("סייף הבא.", like: "סעיף הבא", loosely: true))
        #expect(!VoiceCommands.isOnlyCommand("סייף הבא.", like: "סעיף הבא"))
        #expect(!VoiceCommands.isOnlyCommand("זה סעיף הבא", like: "סעיף הבא", loosely: true))
    }

    // MARK: Mix, second reading

    @Test func cutFallsWhereTheSurerModelChanges() throws {
        // Two seconds of speech. Hebrew is sure in the first, the other model in the second.
        let energy = [Double](repeating: 0.1, count: 100)
        let first = (0..<100).map { $0 < 50 ? 0.05 : 0.9 }, second = (0..<100).map { $0 < 50 ? 0.9 : 0.05 }
        let cut = try #require(MixSecondReading.cuts(hebrew: first, other: second, energy: energy, quietBelow: 0.007).first)
        #expect(cut.hebrewFirst && cut.sample == 50 * 320)
        let other = try #require(MixSecondReading.cuts(hebrew: second, other: first, energy: energy, quietBelow: 0.007).first)
        #expect(!other.hebrewFirst && other.sample == 50 * 320)
        #expect(MixSecondReading.cuts(hebrew: [0.1], other: [0.1], energy: [0.1], quietBelow: 0.007).isEmpty)
    }

    @Test func missingWordsAndSilence() {
        let energy = [0.1, 0.1, 0.001, 0.1]
        // One word over the first frame. The second frame has speech and no word, the third is silent.
        let costs = MixSecondReading.costs([.init(start: 0, end: 320, cost: 0.2)], energy: energy, quietBelow: 0.007)
        #expect(costs == [0.2, MixSecondReading.missingCost, MixSecondReading.missingCost])
        #expect(MixSecondReading.worst([]) == 0)
        #expect(abs(MixSecondReading.worst([Double](repeating: 0, count: 60) + [Double](repeating: 1, count: 20)) - 0.5) < 1e-9)
    }

    @Test func textHelpers() {
        #expect(MixSecondReading.hasBothScripts("שלום привет") && !MixSecondReading.hasBothScripts("שלום Google"))
        #expect(MixSecondReading.lengthWithoutRepeats("Дай пример. Дай пример. Дай пример.") == MixSecondReading.lengthWithoutRepeats("Дай пример."))
        #expect(RecordingCheck.ranges("1=0-5.5,6-7;x;3=9-8") == [1: [0...5.5, 6...7], 3: []])
        #expect(WhisperRollingAdapter.selectMixedLanguage(probabilities: [Float](repeating: 0.1, count: 100), among: ["ru"]) == "ru")
    }

    // MARK: The Hebrew model is borrowed only when it is already in memory

    @Test func poolLendsOnlyALoadedModel() async throws {
        let pool = ModelPool(registry: StandInModels.registry, secondaryIdleSeconds: 0.1) { _ in MockASRAdapter() }
        let hebrew = "ivrit-turbo-f16"
        #expect(await pool.acquireIfLoaded(modelID: hebrew) == nil)
        #expect(await pool.loadedModelIDs().isEmpty)
        await pool.setPrimaryModel("whisper-turbo-q8")
        try await pool.preloadAndWarmUp(modelID: hebrew)
        #expect(await pool.acquireIfLoaded(modelID: hebrew) != nil)
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(await pool.loadedModelIDs() == [hebrew])
        await pool.releaseLease(modelID: hebrew)
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(await pool.loadedModelIDs().isEmpty)
    }
}
