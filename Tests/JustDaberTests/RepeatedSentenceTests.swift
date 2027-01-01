import Foundation
import Testing
@testable import JustDaberCore
@testable import JustDaberEngines

@Suite struct RepeatedSentenceTests {
    private let sentence = "מחר בשעה שתיים וחצי יש לי פגישה, ואחריה אני צריך להתקשר לשלושה אנשים."
    private let cut = "מחר בשעה שתיים וחצי יש לי פגישה, ואחריה אני צריך להתקשר לש"

    private func voice(_ seconds: Double, silence: Double = 0) -> [Float] {
        (0..<Int(seconds * 16000)).map { 0.1 * sin(Float($0) * 0.1) } + [Float](repeating: 0, count: Int(silence * 16000))
    }
    private func kept(_ texts: [String], _ starts: [Double], _ audio: [Float]) -> [Int] {
        WhisperRollingAdapter.segmentsWithoutImpossibleRepeats(texts: texts, starts: starts.map { Int($0 * 16000) }, samples: audio)
    }

    @Test func dropsACopyThatHasNoAudioOfItsOwn() {
        #expect(kept([sentence, cut], [0, 5.28], voice(5.43)) == [0])
        #expect(kept([sentence, sentence, cut], [0, 5.28, 5.28], voice(5.43)) == [0])
        // Silence after the sentence is not time in which it could have been said again.
        #expect(kept([sentence, cut], [0, 5.4], voice(5.4, silence: 3)) == [0])
        // The copy may begin after the opening word.
        #expect(kept(["טוב תקשיב, אני חושב שבגדול הכול עובד מצוין.", "תקשיב, אני חושב שבגדול הכול עו"], [0, 2.9], voice(3)) == [0])
    }

    @Test func keepsEverythingASpeakerCouldHaveSaid() {
        // The same sentence said twice.
        #expect(kept([sentence, sentence], [0, 5.3], voice(10.6)) == [0, 1])
        // Wrong timestamps, but there was enough time for both.
        #expect(kept([sentence, sentence], [0, 10.5], voice(10.6)) == [0, 1])
        // Different words at the end, and short emphasis.
        #expect(kept([sentence, "ואז אני חוזר הביתה לישון"], [0, 5.3], voice(5.43)) == [0, 1])
        #expect(kept(["לא, לא.", "לא, לא."], [0, 0.9], voice(1)) == [0, 1])
        #expect(kept([sentence], [0], voice(5)) == [0])
    }

    @Test func aRepeatCutInsideAWordGoesToReview() {
        #expect(DictationOutput.hasTruncatedRepeat(sentence + " " + cut))
        #expect(DictationOutput.hasTruncatedRepeat("Please send the report to the whole team today. Please send the report to the who"))
        #expect(!DictationOutput.hasTruncatedRepeat(sentence))
        #expect(!DictationOutput.hasTruncatedRepeat(sentence + " " + sentence))
        // Restarting a sentence stops between words.
        #expect(!DictationOutput.hasTruncatedRepeat("I want to go to the store tomorrow. I want to go to the"))
        #expect(!DictationOutput.hasTruncatedRepeat("תשלח את זה מחר בבוקר לדניאלה. לא, תשלח את זה מחר בבוקר לדניאל."))
        #expect(!DictationOutput.hasTruncatedRepeat("לא לא לא, אני אמרתי לא"))
    }

    @Test func aShortPhraseLoopCutInsideAWordGoesToReview() {
        // Heard in Mix after a fast switch. The phrase was said once.
        let loop = "Masem am Brana. Объясни простыми словами. Объясни простыми словами. Объясни простыми словами. Объясни прост"
        #expect(DictationOutput.hasTruncatedRepeat(loop) && DictationOutput.hasRecognitionLoop(loop))
        // People do say things three times, and restart, but they finish their words.
        for said in ["Объясни простыми словами. Объясни простыми словами. Объясни простыми словами.",
                     "I need to go, I need to go, I need", "כן, בסדר גמור, כן, בסדר גמור, כן, בסדר", "אני רוצה לישון, אני רוצה לישון, אני רוצה ללמוד"] {
            #expect(!DictationOutput.hasTruncatedRepeat(said) && !DictationOutput.hasRecognitionLoop(said), "\(said)")
        }
    }

    @Test func sparseMixTextIsWorthARetry() {
        #expect(WhisperRollingAdapter.looksIncomplete("Скажи ему что я опоздаю на 10 минут.", samples: voice(4.4)))
        #expect(!WhisperRollingAdapter.looksIncomplete(sentence, samples: voice(5.4)))
        #expect(!WhisperRollingAdapter.looksIncomplete("כן", samples: voice(0.6)))
        #expect(!WhisperRollingAdapter.looksIncomplete(sentence, samples: voice(5.4, silence: 10)))
    }
}
