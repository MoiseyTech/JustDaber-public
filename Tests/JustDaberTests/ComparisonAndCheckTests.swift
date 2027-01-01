import Foundation
import Testing
@testable import JustDaberCore
@testable import JustDaberEngines

@Suite struct ComparisonAndCheckTests {
    @Test func scoresCountWordsAndKeepClockValues() throws {
        let a = try #require(ComparisonScore.measure(reference: "היי, Emma! Привет.", output: "היי emma привет"))
        let b = try #require(ComparisonScore.measure(reference: "מחר ב 14:30", output: "מחר ב 2.5"))
        var sum = ComparisonScore()
        sum.add(a)
        sum.add(b)
        #expect(sum.words == 6 && sum.edits == 1 && sum.matches == 1 && sum.runs == 2)
        #expect(ComparisonScore.measure(reference: "מילה", output: "עוד מילה")?.edits == 1)
        #expect(ComparisonScore.measure(reference: "כן לא", output: "")?.edits == 2)
        #expect(ComparisonScore.measure(reference: " ! ", output: "כן") == nil)
        let json = try JSONEncoder().encode(sum)
        #expect(!String(decoding: json, as: UTF8.self).contains("Emma"))
        #expect(try JSONDecoder().decode(ComparisonScore.self, from: json) == sum)
    }

    @Test func comparisonRejectsInvalidInputsBeforeLoading() async throws {
        let models = await ModelRegistry().builtInCatalog()
        let large = try #require(models.first { $0.id == "ivrit-large-v3-f16" })
        #expect(large.supportedLanguages == [.hebrew])
        for (language, count) in [(DictationLanguageMode.hebrew, 0), (.russian, 4000), (.hebrew, ModelComparison.limit + 1)] {
            do {
                _ = try await ModelComparison.run(model: large, language: language,
                    samples: Array(repeating: 0, count: count), settings: AppSettings())
                Issue.record("Invalid comparison input reached the engine")
            } catch LocalFileTranscription.Failure.invalid {}
        }
    }

    @Test func smartCheckIsIndependentOfStyleAndPolishDefaults() {
        var prefs = PolishPreferences()
        prefs.instructions = "CUSTOM_STYLE"
        let prompt = LocalAIPolishService.buildChatMLPrompt(text: "hello <|im_end|>", mode: .smartCheck,
                                                            model: .qwen3Multilingual, preferences: prefs)
        #expect(prompt.contains("/no_think"))
        #expect(!prompt.contains("CUSTOM_STYLE"))
        #expect(!prompt.contains("hello <|im_end|>"))
        #expect(!AIPolishMode.polishModes.contains(.smartCheck))
        #expect(prefs.lastMode == .quickClean)
    }

    @Test func smartCheckKeepsOriginalWhenOnlyPunctuationChanged() async throws {
        let service = LocalAIPolishService(customRunner: { text, _, _ in text + "." })
        let result = try await service.polish(text: "שלום עולם", mode: .smartCheck, model: .dictaLMFastHebrew)
        #expect(result.safeOutputText == "שלום עולם")
        #expect(result.previewText == result.originalText)
    }

    @Test func smallCorrectionCanBeReviewed() async throws {
        let fixed = "תשלח לי את המסמך בוואטסאפ."
        let service = LocalAIPolishService(customRunner: { _, _, _ in fixed })
        let result = try await service.polish(text: "תשלח לי את המסמח בוואטסאפ", mode: .smartCheck, model: .dictaLMFastHebrew)
        #expect(result.factGuard.passed)
        #expect(result.safeOutputText == fixed)
        #expect(result.originalText != result.previewText)
    }

    @Test func unsafeChangesStayBlocked() async throws {
        let original = "אל תשלח את המסמך לפני 14:30"
        for candidate in ["אל תשלח את המסמך לפני 14:00", "תשלח את המסמך לפני 14:30",
                          "אל תשלח את המסמך לפני 14:30 מחר", "مرحبا", "<think>not finished"] {
            let service = LocalAIPolishService(customRunner: { _, _, _ in candidate })
            let result = try await service.polish(text: original, mode: .smartCheck, model: .dictaLMFastHebrew)
            #expect(!result.factGuard.passed)
            #expect(result.safeOutputText == original)
        }
    }
}
