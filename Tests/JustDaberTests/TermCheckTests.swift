import Foundation
import Testing
@testable import JustDaberCore
@testable import JustDaberEngines

@Suite struct TermCheckTests {
    private func check(_ settings: AppSettings = AppSettings()) -> TermCheck {
        TermCheck(terms: settings.checkedTerms, protected: settings.dictionary.flatMap(\.spokenForms))
    }

    private func targets(_ text: String, _ settings: AppSettings = AppSettings()) -> [String] {
        check(settings).candidates(in: text).map { "\(text[$0.range])>\($0.text)" }
    }

    @Test func nearSoundsAreOfferedWithTheirPrefix() {
        #expect(targets("תאר את המבנה של קרום אתה").contains("קרום אתה>קרום התא"))
        #expect(targets("איפה נמצאת השרעפת").contains("השרעפת>הסרעפת"))
        #expect(targets("איך המיטוכון דריה עובדת").contains("המיטוכון דריה>המיטוכונדריה"))
        #expect(targets("השריר צורך E. T. P.").contains("E. T. P>ATP"))
        #expect(targets("הנגיף הזה מכיל Rני").contains("Rני>RNA"))
    }

    @Test func ordinaryWordsAreNotEvenChecked() {
        for text in ["הוא גר בבניין ענקי", "הלב לב העניין כאן", "דינה איחרה לשיעור", "אני די עייף היום", "תזכיר לי לשלם את החשבון",
                     "היא עשתה עם R.A בבית חולים"] {
            #expect(targets(text).isEmpty, "\(text): \(targets(text))")
        }
    }

    @Test func knownTermsAndTheirPluralsStay() {
        for text in ["כמה חלוקות יש במיוזה", "ההבדל בין מיטוזה למיוזה", "יש ארבעים ושישה כרומוזומים", "כל חומצות האמינו", "DNA ו-RNA"] {
            #expect(!targets(text).contains { $0.hasPrefix("במיוזה") || $0.hasPrefix("מיטוזה") || $0.hasPrefix("כרומוזומים") || $0.hasPrefix("DNA") }, "\(targets(text))")
        }
    }

    @Test func technicalTextIsLeftAlone() {
        #expect(targets("https://a.b/השרעפת").isEmpty)
        #expect(targets("a@b.co השרעפת").isEmpty)
    }

    @Test func listsAndPersonalRulesDecide() {
        var s = AppSettings()
        s.vocabulary.biology = false
        #expect(targets("איפה נמצאת השרעפת", s).isEmpty)
        #expect(!s.checkedTerms.isEmpty && s.checkedTerms.allSatisfy { t in !Vocabulary.terms.contains { $0.name == t.written } })
        s = AppSettings(); s.vocabulary.brands = false
        #expect(!s.checkedTerms.contains { $0.written == "MacBook" })
        s = AppSettings(); s.dictionary.append(DictionaryEntry(spokenForms: ["השרעפת"], writtenForm: "השם שלי"))
        #expect(targets("איפה נמצאת השרעפת", s).isEmpty)
        s = AppSettings(); s.dictionary.append(DictionaryEntry(spokenForms: ["משהו"], writtenForm: "סרעפת", isEnabled: false))
        #expect(!s.checkedTerms.contains { $0.written == "סרעפת" })
    }

    @Test func onlyHebrewWithCleanupIsChecked() {
        for language in DictationLanguageMode.allCases {
            var o = DecodeOptions(language: language)
            o.checkTerms(AppSettings())
            #expect(o.checkedTerms.isEmpty == (language != .hebrew))
        }
        var o = DecodeOptions(language: .hebrew)
        o.checkTerms(AppSettings(), cleanup: false)
        #expect(o.checkedTerms.isEmpty)
    }

    @Test func theAudioDecides() {
        let text = "תאר את שלבי המתעוזה"
        let range = text.range(of: "המתעוזה")!
        func c(_ term: String, _ distance: Double, joins: Bool = false) -> TermCheck.Candidate {
            .init(range: range, term: term, text: "ה" + term, spellings: ["ה" + term], distance: distance, joins: joins)
        }
        func kept(_ scored: [(candidate: TermCheck.Candidate, gain: Double)]) -> [String] { TermCheck.accepted(scored).map(\.term) }
        #expect(kept([(c("מיטוזה", 0.1), -4)]) == ["מיטוזה"])
        #expect(kept([(c("מיטוזה", 0.1), -9)]).isEmpty)
        #expect(kept([(c("מיטוזה", 0.2), -5)]).isEmpty)
        #expect(kept([(c("מיטוזה", 0.1, joins: true), -5)]).isEmpty)
        // Two terms that fit equally well: leave what was recognised.
        #expect(kept([(c("מיטוזה", 0.1), -4), (c("מיוזה", 0.14), -4.5)]).isEmpty)
        #expect(kept([(c("מיטוזה", 0.1), -4), (c("מיוזה", 0.14), -12)]) == ["מיטוזה"])
    }

    @Test func fixesReplaceOnlyWhatWasChecked() {
        #expect(TermCheck.apply([.init(old: "קרום אתה", new: "קרום התא")], to: "מה עובר דרך קרום אתה?") == "מה עובר דרך קרום התא?")
        #expect(TermCheck.apply([.init(old: "קרום אתה", new: "קרום התא")], to: "משהו אחר") == "משהו אחר")
    }
}
