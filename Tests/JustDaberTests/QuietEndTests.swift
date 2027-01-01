import Foundation
import JustDaberCore
import JustDaberProcessing
import Testing
@testable import JustDaberEngines

/// When Stop comes after a pause, the phrase before it has already been read. Reading the silence too costs
/// time and can add a word that nobody said, but anything that was said has to be read.
@Suite struct QuietEndTests {
    private func noise(_ seconds: Double, _ level: Float = 0.0012) -> [Float] {
        var state: UInt32 = 7
        return (0..<Int(seconds * 16000)).map { _ in
            state = state &* 1_664_525 &+ 1_013_904_223
            return (Float(state >> 8) / Float(1 << 23) - 1) * level * 1.732
        }
    }
    private func tone(_ seconds: Double, _ level: Float) -> [Float] {
        (0..<Int(seconds * 16000)).map { level * 1.414 * sin(Float($0) * 0.2) }
    }
    private func quiet(_ audio: [Float]) -> Bool { WhisperRollingAdapter.isOnlyQuiet(audio[...]) }

    @Test func roomNoiseIsQuiet() {
        #expect(quiet(noise(0.16)))
        #expect(quiet(noise(2)))
        #expect(quiet(noise(1, 0.004)), "a steady fan")
        #expect(quiet([Float](repeating: 0, count: 5760)), "muted")
    }

    @Test func anythingSaidIsNotQuiet() {
        #expect(!quiet(noise(0.3) + tone(0.3, 0.05) + noise(0.3)))
        #expect(!quiet(noise(0.3) + tone(0.16, 0.005) + noise(0.3)), "a soft last word, below the pause detector")
        #expect(!quiet(noise(0.4) + tone(0.2, 0.05)), "a new word that Stop cut off")
        #expect(!quiet(noise(1, 0.009)), "too loud to tell noise from speech")
    }

    @Test func theStopKeyIsNotAWord() {
        #expect(quiet(noise(0.4) + tone(0.06, 0.08)))
        #expect(!quiet(noise(0.4) + tone(0.06, 0.08) + noise(0.2)))
    }

    @Test func noAudioDecidesNothing() {
        #expect(!quiet([]))
        #expect(!quiet(noise(0.05)))
    }

    /// After a pause Whisper often opens the next phrase with punctuation, as if it went on with the one before it.
    @Test(arguments: [", רק צריך", "... רק צריך", "...רק צריך", "- רק צריך", "\u{202B}, רק צריך", "רק צריך"])
    func aPhraseDoesNotOpenWithPunctuation(_ next: String) {
        #expect(SegmentMerger.merge(committedPrefix: "הקוד עובד.", newSegment: next) == "הקוד עובד. רק צריך")
    }

    @Test func punctuationAloneAddsNothing() {
        #expect(SegmentMerger.merge(committedPrefix: "מהמכולת.", newSegment: "...") == "מהמכולת.")
        #expect(SegmentMerger.merge(committedPrefix: "מהמכולת.", newSegment: "\u{202B}") == "מהמכולת.")
    }

    @Test func signsThatBelongToTheTextStay() {
        #expect(SegmentMerger.merge(committedPrefix: "בחוץ", newSegment: "-5 מעלות") == "בחוץ -5 מעלות")
        #expect(SegmentMerger.merge(committedPrefix: "מתוך", newSegment: ".5 ליטר") == "מתוך .5 ליטר")
        #expect(SegmentMerger.merge(committedPrefix: "a.", newSegment: "\"Yes\" he said") == "a. \"Yes\" he said")
        #expect(SegmentMerger.merge(committedPrefix: "", newSegment: "...כן") == "...כן")
        let mark = VoiceCommands.mark
        #expect(SegmentMerger.merge(committedPrefix: "חלב.", newSegment: "... \(mark)שורה חדשה") == "חלב. \(mark)שורה חדשה")
    }

    /// The stray comma also hid a word that both phrases contain at the seam.
    @Test func aWordHeardTwiceAtTheSeamIsWrittenOnce() {
        #expect(SegmentMerger.merge(committedPrefix: "אני הולך הביתה", newSegment: ", הביתה ואז לישון") == "אני הולך הביתה ואז לישון")
    }

    /// Heard in a Russian clip: a subtitle credit written over the silence after the last word.
    @Test func aPhraseWrittenOverTheFinalSilenceIsLeftOut() {
        let audio = tone(2.4, 0.05) + noise(0.4), sentence = "Поэтому у меня есть время закончить отчет."
        let texts = [sentence, "Продолжение следует..."]
        #expect(WhisperRollingAdapter.segmentsWithoutImpossibleRepeats(texts: texts, starts: [0, 39000], samples: audio) == [0])
    }

    @Test func aLastWordWithALateTimeStays() {
        let audio = tone(3, 0.05) + noise(0.4), texts = ["אני כבר יוצא מהבית", "בסדר"]
        #expect(WhisperRollingAdapter.segmentsWithoutImpossibleRepeats(texts: texts, starts: [0, 48600], samples: audio) == [0, 1])
        #expect(WhisperRollingAdapter.segmentsWithoutImpossibleRepeats(texts: ["Поэтому у меня есть время закончить отчет.", "Продолжение следует..."],
                                                                        starts: [0, 38400], samples: tone(4, 0.05)) == [0, 1])
    }

    /// 20 ms of sound for each level, in thousandths.
    private func sound(_ levels: [Float]) -> ArraySlice<Float> {
        levels.flatMap { level in (0..<320).map { level / 1000 * Float(2).squareRoot() * sin(Float($0) * 0.4) } }[...]
    }

    /// Levels from a real voice note, where the speech itself was about 70. Whisper wrote "כן" and "תודה רבה" there.
    @Test func breathAfterSpeechIsQuiet() {
        let breath: [Float] = [4.3, 5.1, 3.8, 4.7, 5.9, 5.1, 5.8, 4.8, 4.3, 5.6, 3.3, 1.9] + Array(repeating: 0, count: 17)
        let lips: [Float] = [8.2, 9.2, 4.6, 1, 0, 0, 0, 0, 0]
        #expect(WhisperRollingAdapter.isOnlyQuiet(sound(breath + lips), speech: 0.07))
        #expect(WhisperRollingAdapter.isOnlyQuiet(sound([2.4, 2.9, 2.7, 2.3, 2.6, 3.3, 3.6, 2.9, 2.1] + Array(repeating: 0, count: 20)), speech: 0.07))
    }

    @Test func theSameLevelsFromAQuietSpeakerAreRead() {
        #expect(!WhisperRollingAdapter.isOnlyQuiet(sound([0, 0, 0, 4.3, 5.1, 3.8, 4.7, 5.9, 5.1, 5.8, 4.8, 0, 0, 0, 0, 0, 0, 0, 0]), speech: 0.02))
    }

    @Test func aSoftOrShortWordIsRead() {
        let quiet: [Float] = Array(repeating: 1, count: 12)
        #expect(!WhisperRollingAdapter.isOnlyQuiet(sound(quiet + [8, 12, 14, 13, 11, 9] + quiet), speech: 0.07))
        #expect(!WhisperRollingAdapter.isOnlyQuiet(sound(quiet + [9, 12, 9] + [1, 1, 1] + [10, 12, 9] + quiet), speech: 0.07), "two sounds can be one word")
        #expect(!WhisperRollingAdapter.isOnlyQuiet(sound(quiet + [9, 12, 20] + [30, 40, 50, 60]), speech: 0.07), "a word that Stop cut off")
    }
}
