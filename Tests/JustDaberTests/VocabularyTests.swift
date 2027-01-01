import Foundation
import Testing
@testable import JustDaberCore
@testable import JustDaberProcessing
@testable import JustDaberEngines

@Suite struct VocabularyTests {
    private func process(_ text: String, dictionary: [DictionaryEntry] = [], language: DictationLanguageMode = .hebrew,
                         natural: Bool = true, vocabulary: VocabularyPreferences = .init()) -> String {
        LocalTextProcessor().process(rawText: text, language: language, dictionary: dictionary,
            naturalPunctuation: natural, forceTrailingPeriod: false, vocabulary: vocabulary).processed
    }

    @Test func brandAliasesInThreeLanguages() {
        #expect(process("תפתח את צ׳אט ג׳י פי טי") == "תפתח את ChatGPT")
        #expect(process("ביקשתי מג'מיני עזרה") == "ביקשתי מ-Gemini עזרה")
        #expect(process("открой гугл драйв и чат джипити", language: .russian) == "открой Google Drive и ChatGPT")
        #expect(process("send it on whatsapp", language: .english) == "send it on WhatsApp")
        #expect(process("חיפשתי בפאבמד ובגוגל סקולר") == "חיפשתי ב-PubMed וב-Google Scholar")
    }

    @Test func misheardWhatsAppSpellings() {
        // Non-words the recognisers produced for WhatsApp in synthetic speech.
        #expect(process("תשלח לדני הודעה בווצעף") == "תשלח לדני הודעה ב-WhatsApp")
        #expect(process("תפתח ווצאפ") == "תפתח WhatsApp")
        #expect(process("הייתה הצעה יפה בבצעה") == "הייתה הצעה יפה בבצעה")
    }

    @Test func everydayWordsAreNotBrands() {
        #expect(process("I have a notion that obsidian is a rock", language: .english) == "I have a notion that obsidian is a rock")
        #expect(process("זה מודל מתמטי") == "זה מודל מתמטי")
        #expect(process("קראתי על מיילין בעיתון") == "קראתי על מיילין בעיתון")
    }

    @Test func biologyAliases() {
        #expect(process("השעתוק של די.אן.איי") == "השעתוק של DNA")
        #expect(process("כמה איי טי פי יש") == "כמה ATP יש")
        #expect(process("אמ אר אן איי יוצא מהגרעין") == "mRNA יוצא מהגרעין")
        #expect(process("מה תפקיד הניפרון") == "מה תפקיד הנפרון")
        #expect(process("אות מגיע לדנדרית") == "אות מגיע לדנדריט")
    }

    @Test func hebrewPrefixes() {
        #expect(process("ההבדל בין די אן איי לאר אן איי") == "ההבדל בין DNA ל-RNA")
        #expect(process("ווואטסאפ וגוגל דרייב") == "ו-WhatsApp ו-Google Drive")
        #expect(process("במיטו כונדריה ובציטו פלזמה") == "במיטוכונדריה ובציטופלזמה")
        // A letter that is not a prefix must not match inside a longer word.
        #expect(process("טגמיני") == "טגמיני")
    }

    @Test func personalRulesComeFirst() {
        let meet = DictionaryEntry(spokenForms: ["גוגל"], writtenForm: "GOOG")
        #expect(process("פגישה בגוגל מיט", dictionary: [meet]) == "פגישה ב-GOOG מיט")
        let dna = DictionaryEntry(spokenForms: ["די אן איי"], writtenForm: "דנ״א")
        #expect(process("מבנה די אן איי", dictionary: [dna]) == "מבנה דנ״א")
        let off = DictionaryEntry(spokenForms: ["משהו"], writtenForm: "WhatsApp", isEnabled: false)
        #expect(process("שלחתי בוואטסאפ", dictionary: [off]) == "שלחתי בוואטסאפ")
        // A personal Hebrew rule still matches only its exact form.
        let name = DictionaryEntry(spokenForms: ["שם"], writtenForm: "שמעון")
        #expect(process("השם שם", dictionary: [name]) == "השם שמעון")
    }

    @Test func togglesTurnEachListOff() {
        var v = VocabularyPreferences()
        v.brands = false
        #expect(process("די אן איי בוואטסאפ", vocabulary: v) == "DNA בוואטסאפ")
        v = .init(); v.biology = false
        #expect(process("די אן איי בוואטסאפ", vocabulary: v) == "די אן איי ב-WhatsApp")
        #expect(process("די אן איי בוואטסאפ", natural: false) == "די אן איי בוואטסאפ")
    }

    @Test func similarTermsAreNeverSwapped() {
        for text in ["ההבדל בין מיטוזה למיוזה", "גנוטיפ ופנוטיפ", "אנדוציטוזה ואקסוציטוזה", "ריבוזום וליזוזום", "ATP ו-ADP"] {
            #expect(process(text) == text)
        }
        #expect(!FactGuardValidator.validate(original: "מה קורה במיטוזה", rewritten: "מה קורה במיוזה").passed)
        #expect(!FactGuardValidator.validate(original: "גנוטיפ ופנוטיפ", rewritten: "פנוטיפ וגנוטיפ").passed)
        for a in Vocabulary.terms { for b in Vocabulary.terms where a.name != b.name {
            #expect(!b.variants.contains(a.name), "\(a.name) must not rewrite to \(b.name)")
        } }
    }

    @Test func technicalTextStaysUntouched() {
        for text in ["https://notion.so/whatsapp", "docs.google.com/whatsapp", "me@whatsapp.com", "`dna whatsapp`", "main.swift"] {
            #expect(process(text, language: .english) == text)
        }
        #expect(process("Done.Next one", language: .english) == "Done. Next one")
        #expect(process(", מחר יש שיעור") == "מחר יש שיעור")
        #expect(process(", 3 ימים") == "3 ימים")
    }

    @Test func oldAndDamagedSettingsDecode() throws {
        let old = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"schemaVersion":2,"defaultLanguage":"he"}"#.utf8))
        #expect(old.vocabulary == VocabularyPreferences())
        #expect(old.vocabulary.focus == .general)
        #expect(old.savedWritingStyle == nil)
        let partial = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"vocabulary":{"brands":false,"focus":"Astronomy"}}"#.utf8))
        #expect(!partial.vocabulary.brands && partial.vocabulary.biology && partial.vocabulary.focus == .general)
        var changed = AppSettings()
        changed.vocabulary.focus = .genetics
        changed.vocabulary.biology = false
        #expect(try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(changed)) == changed)
    }

    @Test func hintsChangeOnlyForASelectedTopic() {
        var s = AppSettings()
        #expect(s.recognitionHints(for: .hebrew) == ["GitHub", "Superwhisper", "Zoom"])
        s.vocabulary.focus = .genetics
        #expect(s.recognitionHints(for: .hebrew).contains("מיטוזה"))
        #expect(s.recognitionHints(for: .russian).contains("митоз"))
        #expect(s.recognitionHints(for: .hebrew).count <= 12)
        s.vocabulary.biology = false
        #expect(s.recognitionHints(for: .hebrew) == ["GitHub", "Superwhisper", "Zoom"])
    }

    private func offer(_ memory: CorrectionMemory, dictionary: [DictionaryEntry] = [],
                       realWords: Set<String> = []) -> CorrectionOffer? {
        .next(memory: memory, dictionary: dictionary) { realWords.contains($0) }
    }

    @Test func aCorrectionIsOfferedOnlyAfterTheSecondTime() {
        var memory = CorrectionMemory()
        memory.record(original: "למדנו על מתווזה", edited: "למדנו על מיטוזה")
        #expect(offer(memory) == nil)
        memory.record(original: "מה זה מתווזה?", edited: "מה זה מיטוזה?")
        #expect(offer(memory) == CorrectionOffer(from: "מתווזה", to: "מיטוזה"))
        // A different correction of the same word starts again.
        memory.record(original: "מתווזה", edited: "מיוזה")
        #expect(offer(memory) == nil)
    }

    @Test func ordinaryWordsNegationsAndKnownRulesAreNotOffered() {
        var memory = CorrectionMemory()
        for _ in 0..<3 {
            memory.record(original: "קניתי שלוש תפוחים", edited: "קניתי שלושה תפוחים")
            memory.record(original: "אני לא בא", edited: "אני כן בא")
        }
        #expect(offer(memory, realWords: ["שלוש", "שלושה"]) == nil)
        memory = CorrectionMemory()
        for _ in 0..<2 { memory.record(original: "מתווזה", edited: "מיטוזה") }
        let rule = DictionaryEntry(spokenForms: ["מתווזה"], writtenForm: "מיטוזה")
        #expect(offer(memory, dictionary: [rule]) == nil)
        #expect(offer(memory, dictionary: [DictionaryEntry(spokenForms: ["אחר"], writtenForm: "מיטוזה", isEnabled: false)]) == nil)
    }

    @Test func aDeclinedOfferStaysAwayAndIsNotStoredWithItsSentence() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = CorrectionStore(directory: dir), file = dir.appendingPathComponent("History/\(TranscriptHistory.correctionsFile)")
        for _ in 0..<2 { store.update { $0.record(original: "סיפור פרטי על מתווזה", edited: "סיפור פרטי על מיטוזה") } }
        #expect(!(try String(contentsOf: file, encoding: .utf8)).contains("פרטי"))
        #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
        let first = try #require(offer(store.read()))
        store.update { $0.decline(first) }
        #expect(offer(store.read()) == nil)
        // Making it once more does not bring it back.
        store.update { $0.record(original: "מתווזה", edited: "מיטוזה") }
        #expect(offer(store.read()) == nil)
        try await TranscriptHistory(directory: dir).delete(nil)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func importNeverMovesASpellingBetweenRules() throws {
        let existing = [DictionaryEntry(spokenForms: ["קלוד"], writtenForm: "Claude"),
                        DictionaryEntry(spokenForms: ["קלאוד"], writtenForm: "Cloud")]
        let json = try DictionaryImportExport.exportJSONData(entries: [DictionaryEntry(spokenForms: ["קלאוד", "קלודי"], writtenForm: "Claude")])
        let result = try DictionaryImportExport.mergeImported(existing: existing, incomingData: json)
        #expect(result.mergedEntries.first { $0.writtenForm == "Claude" }?.spokenForms == ["קלוד", "קלודי"])
        #expect(result.mergedEntries.first { $0.writtenForm == "Cloud" }?.spokenForms == ["קלאוד"])
        #expect(!result.conflictWarnings.isEmpty)
    }

    @Test func reviewOptionsNeedStudyContext() {
        let s = AppSettings()
        func option(_ t: String) -> String? { TerminologyReview.option(in: t, settings: s)?.text }
        // Spellings from local recognition of sentences not used while writing the rules.
        #expect(option("מה קורה בתא בזמן מתווזה") == "מה קורה בתא בזמן מיטוזה")
        #expect(option("איך R&I שליח עובר מהגרעין") == "איך RNA שליח עובר מהגרעין")
        #expect(option("מיטוכון בריאה וריבוזום") == "מיטוכונדריה וריבוזום")
        #expect(option("מה עושה ETP בתא") == "מה עושה ATP בתא")
        // No clue, no suggestion. Correct text and technical text stay alone.
        #expect(option("קיבלתי מייל מחברת ETP") == nil)
        #expect(option("מה ההבדל בין מיטוזה למיוזה") == nil)
        #expect(option("השעתוק של DNA בתוך גרעין התא") == nil)
        #expect(option("https://a.b/ETP בתא") == nil)
        var off = s; off.vocabulary.biology = false
        #expect(TerminologyReview.option(in: "מה עושה ETP בתא", settings: off) == nil)
    }

    @Test func smartCheckKeepsQuestionsAndAllowsATermRepair() async throws {
        func check(_ text: String, _ answer: String) async throws -> AIPolishOutcome {
            try await LocalAIPolishService(customRunner: { _, _, _ in answer })
                .polish(text: text, mode: .smartCheck, model: .dictaLMFastHebrew)
        }
        let q = "מה ההבדל בין DNA ל-RNA"
        let labelled = try await check(q, "הנה התמלול המתוקן:\n\n" + q)
        #expect(labelled.factGuard.passed && labelled.safeOutputText == q)
        let essay = try await check(q, "ההבדל העיקרי בין DNA ל-RNA הוא ש-DNA הוא מולקולה דו-גדילית")
        #expect(!essay.factGuard.passed && essay.safeOutputText == q)
        let repaired = try await check("מה קורה במתווזה של התא", "מה קורה במיטוזה של התא")
        #expect(repaired.factGuard.passed && repaired.safeOutputText == "מה קורה במיטוזה של התא")
        #expect(FactGuardValidator.validate(original: "ה-DNA DNA נמצא בגרעין", rewritten: "ה-DNA נמצא בגרעין").passed)
        let prompt = LocalAIPolishService.buildChatMLPrompt(text: q, mode: .smartCheck, model: .dictaLMFastHebrew)
        #expect(prompt.components(separatedBy: "<|im_start|>assistant").count == 5)
        #expect(prompt.hasSuffix("<|im_start|>assistant\n"))
    }
}
