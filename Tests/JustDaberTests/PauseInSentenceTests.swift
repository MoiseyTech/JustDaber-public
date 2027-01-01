import Foundation
import JustDaberCore
import JustDaberProcessing
import Testing
@testable import JustDaberEngines

/// A speaker who stops to think in the middle of a sentence still says one sentence.
@Suite struct PauseInSentenceTests {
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
    private func seconds(_ audio: [Float]) -> Double { Double(audio.count) / 16000 }

    @Test func aLongPauseIsReadAsHalfASecond() {
        let short = PhraseSilence.shortened(noise(0.2) + tone(2, 0.05) + noise(1.5) + tone(0.4, 0.05) + noise(0.2))
        #expect(abs(seconds(short) - 3.3) < 0.05)
        #expect(short.filter { abs($0) > 0.03 }.count > 20000, "every spoken sample stays")
    }

    @Test func aSoftWordInsideThePauseStays() {
        let word = tone(0.3, 0.005)
        let short = PhraseSilence.shortened(tone(2, 0.05) + noise(1) + word + noise(1) + tone(1, 0.05))
        #expect(abs(seconds(short) - 4.3) < 0.1)
        #expect(short.contains(word[1000...1040]))
    }

    @Test func ordinarySpeechIsNotTouched() {
        let audio = noise(0.8) + tone(1, 0.05) + noise(0.45) + tone(1, 0.05) + noise(0.9)
        #expect(PhraseSilence.shortened(audio) == audio, "a short pause, and the silence at both ends")
        let fan = tone(1, 0.05) + noise(1.5, 0.009) + tone(1, 0.05)
        #expect(PhraseSilence.shortened(fan) == fan, "too loud to tell noise from a soft voice")
        #expect(PhraseSilence.shortened([]) == [])
    }

    @Test func onlyRowsOfDotsAreBlocked() {
        #expect(["...", " ...", "…", "...\"", ".."].allSatisfy(PhraseSilence.isRowOfDots))
        #expect(![".", " .", ",", "?", "3.5", " ש", ""].contains(where: PhraseSilence.isRowOfDots))
    }

    /// A drawn-out "ehh" came out as hundreds of the same letter: "אהההההה…".
    @Test func aLetterThatNeverEndsIsNoticedAfterThree() {
        #expect(EndlessLetter.stuck(in: "לראות אההה") == "ה")
        #expect(EndlessLetter.stuck(in: "you, AaaA") == "a")
        #expect(EndlessLetter.stuck(in: "тебя, ЭЭЭ") == "э")
        for fine in ["לראות אהה", "אההה ", "אההה.", "1000", "...", "", "ה ה ה", "www.site"] {
            #expect(EndlessLetter.stuck(in: fine) == nil, "\(fine)")
        }
        #expect(["הההה", " אהההה", "AAAA", "hhhhh"].allSatisfy { EndlessLetter.isLongRun($0) })
        #expect(!["ההה", " www", "0000", "----", "    ", "ה"].contains { EndlessLetter.isLongRun($0) })
    }

    @Test func theSameSoundMayComeTwiceButNotForever() {
        #expect(EndlessLetter.repeated(in: "тебя, ЭЭЭ ЭЭЭ") == "э")
        #expect(EndlessLetter.repeated(in: "тебя, ЭЭЭ, эээ, ") == "э")
        for fine in ["тебя, ЭЭЭ", "ЭЭЭ, это", "אההה, אההה", "www www2", "000 000", ""] {
            #expect(EndlessLetter.repeated(in: fine) == nil, "\(fine)")
        }
        #expect([" Э", "ээ", " ЭЭЭ"].allSatisfy { EndlessLetter.isOnly("э", $0) })
        #expect(!["это", " Эх", " ", ","].contains { EndlessLetter.isOnly("э", $0) })
    }

    @Test func aWordThatNeverEndsIsStoppedAfterFourTimes() {
        // 1 = "она", 2 = ",": the next token of the loop is the one that may not come.
        #expect(EndlessPhrase.next(after: [9, 1, 2, 1, 2, 1, 2, 1, 2]) == 1)
        #expect(EndlessPhrase.next(after: [9, 1, 2, 1, 2, 1, 2, 1, 2, 1]) == 2)
        #expect(EndlessPhrase.next(after: [5, 5, 5, 5]) == 5)
        #expect(EndlessPhrase.next(after: [1, 2, 3, 4, 1, 2, 3, 4, 1, 2, 3, 4, 1, 2, 3, 4]) == 1)
        // A whole clause is a loop sooner: nobody says the same six pieces three times over.
        let clause: [Int32] = [1, 2, 3, 4, 5, 6]
        #expect(EndlessPhrase.next(after: clause + clause + clause) == 1)
        #expect(EndlessPhrase.next(after: clause + clause) == nil)
        for fine: [Int32] in [[], [5], [5, 5, 5], [1, 2, 1, 2, 1, 2], [1, 2, 1, 2, 1, 2, 1, 3], [5, 5, 5, 5, 6]] {
            #expect(EndlessPhrase.next(after: fine) == nil, "\(fine)")
        }
    }

    @Test func russianIsShownWhatWrittenRussianLooksLike() {
        let prompt = WhisperRollingAdapter.buildInitialPrompt(hints: ["GitHub", "Zoom"], committedPrefix: "смотри это", language: .russian)
        #expect(prompt == "Да, хорошо, я понимаю. Но почему?. GitHub, Zoom. смотри это")
        #expect(WhisperRollingAdapter.buildInitialPrompt(hints: [], committedPrefix: "", language: .russian)?.isEmpty == false)
        for other in [DictationLanguageMode.hebrew, .english, .mixed] {
            #expect(WhisperRollingAdapter.buildInitialPrompt(hints: ["GitHub", "Zoom"], committedPrefix: "a b", language: other) == "GitHub, Zoom. a b")
            #expect(WhisperRollingAdapter.buildInitialPrompt(hints: [], committedPrefix: "", language: other) == nil)
        }
    }

    private func written(_ raw: String, _ language: DictationLanguageMode = .hebrew) -> String {
        LocalTextProcessor().process(rawText: raw, language: language, dictionary: [], naturalPunctuation: true, forceTrailingPeriod: false).processed
    }

    @Test func aLetterLeftAloneByAPauseJoinsItsWord() {
        #expect(written("כדאי לנסות שוב ו. אם זה לא יעבוד נחזור") == "כדאי לנסות שוב ואם זה לא יעבוד נחזור")
        #expect(written("עברית, אנגלית ו וגם צרפתית") == "עברית, אנגלית וגם צרפתית")
        #expect(written("מה שאמרו לי ש שהיה את השאלות") == "מה שאמרו לי שהיה את השאלות")
        #expect(written("מה דעתך? ו- האם זה נכון") == "מה דעתך? והאם זה נכון")
        #expect(written("האמת ש. אם הייתי יודע") == "האמת שאם הייתי יודע")
        #expect(written("תקרא את ה את המילים האלה") == "תקרא את המילים האלה")
        for fine in ["בסעיף ו צריך לסמן", "ביום ו אנחנו בבית", "בתרגיל ש. יש טעות", "אפשרות א, ב, ו או ז", "התמונות ש ותגיד לי", "זה הסוף. ו עם מישהו"] {
            #expect(written(fine) == fine, "\(fine)")
        }
        #expect(written("a ו. אם", .english) == "a ו. אם")
    }

    @Test func gitHubIsWrittenInEnglish() {
        #expect(written("אני אעלה אותו לגיטהאפ", .mixed) == "אני אעלה אותו ל-GitHub")
        #expect(written("загрузи код на гитхаб", .russian) == "загрузи код на GitHub")
    }

    @Test func aTimeIsWrittenAsATime() {
        #expect(written("ב-14 בינואר בשעה 430 בחדר 205") == "ב-14 בינואר בשעה 4:30 בחדר 205")
        #expect(written("נפגש בשעה 14.00 בערב") == "נפגש בשעה 14:00 בערב")
        #expect(written("Встреча будет в 16.30 в кабинете 205", .russian) == "Встреча будет в 16:30 в кабинете 205")
        for (fine, language) in [("בשעה 120 קילומטר", DictationLanguageMode.hebrew), ("בשעה 5 בחדר 430", .hebrew), ("בשעה 299 לערך", .hebrew),
                                 ("это в 2.50 раза больше", .russian), ("в версии 16.30", .russian), ("в 16.37 было", .russian)] {
            #expect(written(fine, language) == fine, "\(fine)")
        }
    }

    @Test func creditsOfSubtitlesAreNotSpeech() {
        #expect(["Субтитры сделал DimaTorzok", " Субтитры создавал DimaTorzok.", "Редактор субтитров А.Семкин Корректор А.Егорова"].allSatisfy(SubtitleCredit.isCredit))
        #expect(!["Субтитры к фильму сделал мой брат", "Мне нужны субтитры", "субтитры", ""].contains(where: SubtitleCredit.isCredit))
    }

    @Test func aDrawnOutSoundIsWrittenShortAndOnce() {
        #expect(written("אתה יכול לראות אההה, מה נראה טוב") == "אתה יכול לראות אה, מה נראה טוב")
        #expect(written("אההה אההה, אז ככה") == "אה, אז ככה")
        #expect(written("Я хочу спросить, ЭЭЭ, ЭЭЭ, про вопрос", .russian) == "Я хочу спросить, ЭЭЭ, про вопрос")
        #expect(written("אהה, הבנתי. היא אהבה את זה") == "אה, הבנתי. היא אהבה את זה")
        #expect(written("ליד www 1000 1000") == "ליד www 1000 1000")
    }

    /// The end of the word before the pause was read again and came out as a word nobody said: "בערך. ערך מאה".
    @Test func aPhraseThatBeginsInAPauseReadsNothingTwice() {
        #expect(WhisperRollingAdapter.overlap(before: 96000, inPause: true, language: .hebrew, milliseconds: 400) == 0)
        #expect(WhisperRollingAdapter.overlap(before: 96000, inPause: false, language: .hebrew, milliseconds: 400) == 6400, "a cut inside speech can go through a word")
        #expect(WhisperRollingAdapter.overlap(before: 3200, inPause: false, language: .hebrew, milliseconds: 400) == 3200)
        #expect(WhisperRollingAdapter.overlap(before: 96000, inPause: false, language: .mixed, milliseconds: 400) == 0)
    }

    @Test func aFullStopThatThePauseMadeGoesWhenTheSentenceGoesOn() {
        func join(_ a: String, _ b: String) -> String { SegmentMerger.merge(committedPrefix: a, newSegment: b, maxOverlapWords: 0) }
        #expect(join("Посмотри на вопрос номер.", "два, и скажи") == "Посмотри на вопрос номер два, и скажи")
        #expect(join("Look at question number.", "three and tell me") == "Look at question number three and tell me")
        #expect(join("It is ready.", "Tell Daniel") == "It is ready. Tell Daniel")
        #expect(join("Is it ready?", "yes") == "Is it ready? yes")
        #expect(join("Bring pens, paper, etc.", "and a book") == "Bring pens, paper, etc. and a book")
        #expect(join("книги, тетради и т.д.", "и ручку") == "книги, тетради и т.д. и ручку")
        #expect(join("הוא אמר לי לא.", "לא רוצה") == "הוא אמר לי לא. לא רוצה", "a word said on both sides of a pause stays twice")
    }

    /// Whisper writes some letters in two halves and can leave one out: "U\u{FFFD}יטיים".
    @Test func halfALetterIsNotWritten() {
        let out = LocalTextProcessor().process(rawText: "בשם U\u{FFFD}יטיים קראתי לו", language: .hebrew,
            dictionary: [], naturalPunctuation: true, forceTrailingPeriod: false)
        #expect(out.processed == "בשם Uיטיים קראתי לו")
    }

    @Test func invisibleDirectionMarksOfTheModelAreRemoved() {
        let out = LocalTextProcessor().process(rawText: "\u{202B}הייתי רוצה, \u{202B}כלומר, ל-WhatsApp\u{202C}", language: .hebrew,
            dictionary: [], naturalPunctuation: true, forceTrailingPeriod: false)
        #expect(out.processed == "הייתי רוצה, כלומר, ל-WhatsApp")
    }
}
