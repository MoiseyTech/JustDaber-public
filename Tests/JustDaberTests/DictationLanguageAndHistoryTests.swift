import Foundation
import Testing
@testable import JustDaberCore
@testable import JustDaberProcessing
@testable import JustDaberDelivery
@testable import JustDaberEngines

@Suite struct DictationLanguageAndHistoryTests {
    @Test func chatEditorsUseSingleClipboardRoute() {
        for id in ["com.openai.codex", "com.openai.chat", "com.google.GeminiMacOS",
                   "net.whatsapp.WhatsApp", "com.google.antigravity", "com.google.antigravity-ide", "com.google.Chrome"] {
            #expect(MacTextInsertionService.prefersClipboardDelivery(bundleID: id))
        }
        #expect(!MacTextInsertionService.prefersClipboardDelivery(bundleID: "com.apple.Notes"))
    }

    @Test func directionAndUnsupportedScript() {
        #expect(DictationOutput.rightToLeft("123… שלום, Google Meet"))
        #expect(!DictationOutput.rightToLeft("2026 Я отправил לך"))
        #expect(!DictationOutput.rightToLeft("Hello שלום"))
        #expect(!DictationOutput.containsArabic("לא לשלוח до 14:30"))
        #expect(DictationOutput.containsArabic("قبل"))
        #expect(DictationOutput.containsArabic("ﺍ"))
        #expect(DictationOutput.reviewableRemainder("وفن كرالي!!") == nil)
        let partial = DictationOutput.reviewableRemainder("לפני قبل 14:30")
        #expect(partial == "לפני  […]  14:30")
    }

    @Test func contextSensitiveTypography() {
        func process(_ text: String, dictionary: [DictionaryEntry] = []) -> String {
            LocalTextProcessor().process(rawText: text, language: .hebrew, dictionary: dictionary,
                naturalPunctuation: true, forceTrailingPeriod: false).processed
        }
        #expect(process("לא לשלוח לפני השעה 2.5.") == "לא לשלוח לפני השעה 2:30.")
        #expect(process("מדדתי 2.5 קילו") == "מדדתי 2.5 קילו")
        #expect(process("קראתי גרסה 2.5.0") == "קראתי גרסה 2.5.0")
        #expect(process("מחר יש לי פגישה בגוגל מיט") == "מחר יש לי פגישה ב-Google Meet")
        #expect(process("תעדכן את הגוגל דרייב") == "תעדכן את ה-Google Drive")
        #expect(process("שלחתי בוואטסאפ") == "שלחתי ב-WhatsApp")
        #expect(process("גוגל מיט", dictionary: [DictionaryEntry(spokenForms: ["גוגל מיט"], writtenForm: "Meet")]) == "Meet")
        #expect(process("Я хотел бы проверить, насколько хорошо работает распознавание речи.") ==
                "Я хотел бы проверить, насколько хорошо работает распознавание речи.")
    }

    @Test func historySurvivesReopeningAndSupportsDeletion() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let writer = TranscriptHistory(directory: dir)
        let first = HistoryEntry(id: UUID(), text: "בדיקת היסטוריה", status: .verified)
        let second = HistoryEntry(id: UUID(), text: "Я отправил לך", status: .unverified)
        for item in [first, first, second, HistoryEntry(id: UUID(), text: "عربي", status: .verified)] {
            writer.append(item) { Issue.record("Failed to save test history") }
        }
        writer.finishPendingWrites()
        let reader = TranscriptHistory(directory: dir)
        let loaded = try await reader.list()
        #expect(loaded.map(\.id) == [second.id, first.id])
        #expect(loaded.map(\.text) == [second.text, first.text])
        try await reader.delete(first.id)
        #expect(try await reader.list().map(\.id) == [second.id])
        try await reader.delete(nil)
        #expect(try await writer.list().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("History/transcripts.json").path))
    }

    @Test func avoidLongHallucinatedRepeats() {
        let sentence = "Я хотел бы проверить, насколько хорошо работает распознавание речи."
        let repeated = sentence + " " + sentence
        #expect(WhisperRollingAdapter.deduplicateShortDecode(repeated, seconds: 4.54) == sentence)
        #expect(WhisperRollingAdapter.deduplicateShortDecode(repeated, seconds: 10) == repeated)
        #expect(WhisperRollingAdapter.deduplicateShortDecode("לא לא", seconds: 0.5) == "לא לא")
    }

    @Test func historyPrivacy() throws {
        #expect(!TranscriptHistory.maySave(enabled: false, strict: false, reason: nil))
        #expect(!TranscriptHistory.maySave(enabled: true, strict: true, reason: nil))
        for reason in [DeliveryBlockReason.securePasswordField, .screenLocked, .sessionCancelled] {
            #expect(!TranscriptHistory.maySave(enabled: true, strict: false, reason: reason))
        }
        #expect(TranscriptHistory.maySave(enabled: true, strict: false, reason: .focusChangedDuringDictation))
        #expect(TranscriptHistory.maySave(enabled: true, strict: false, reason: .pasteVerificationFailed))
        var settings = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        #expect(!settings.saveTranscriptHistory)
        settings.saveTranscriptHistory = true
        #expect(try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings)).saveTranscriptHistory)
    }
}
