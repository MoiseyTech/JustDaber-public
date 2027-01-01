import CWhisper
import JustDaberCore
import Testing
@testable import JustDaberEngines

/// What lets Mix answer sooner without reading the same speech twice.
@Suite struct MixWaitTests {
    @Test func otherLanguageIsReusedOnlyWhenClear() {
        func guess(ru: Float, en: Float) -> DictationLanguageMode? {
            var p = [Float](repeating: 0, count: Int(whisper_lang_max_id()) + 1)
            p[Int(whisper_lang_id("ru"))] = ru
            p[Int(whisper_lang_id("en"))] = en
            p[Int(whisper_lang_id("he"))] = 1 - ru - en
            return WhisperRollingAdapter.clearOtherLanguage(p)
        }
        #expect(guess(ru: 0.1, en: 0.01) == .russian)
        #expect(guess(ru: 0.01, en: 0.1) == .english)
        #expect(guess(ru: 0.1, en: 0.05) == nil)
        #expect(guess(ru: 0, en: 0) == nil)
        #expect(WhisperRollingAdapter.clearOtherLanguage([]) == nil)
    }

    @Test func manyChangesOfScriptAreNotAHeardSwitch() {
        #expect(MixSecondReading.hasOneCleanSwitch("Я сегодня дома, תכתוב לי"))
        #expect(MixSecondReading.hasOneCleanSwitch("תכתוב לי в Google завтра"))
        #expect(!MixSecondReading.hasOneCleanSwitch("Привет, תכתב לי завтра шוב"))
        #expect(!MixSecondReading.hasOneCleanSwitch("שלום Google"))
    }

    @Test func oneWordLoopThatStopsInsideTheWord() {
        #expect(DictationOutput.hasRecognitionLoop("GitHub, Superwhisper, Superwhisper, Superwhisper, Superwhisper, Superwh"))
        #expect(!DictationOutput.hasRecognitionLoop("GitHub, Superwhisper, Superwhisper, Superwh"))
        #expect(!DictationOutput.hasRecognitionLoop("לא לא לא לא לאט"))
        #expect(!DictationOutput.hasRecognitionLoop("да да да да давай."))
    }
}
