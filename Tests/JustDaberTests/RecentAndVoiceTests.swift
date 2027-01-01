import Foundation
import Testing
@testable import JustDaberCore
@testable import JustDaberProcessing
@testable import JustDaberEngines

@Suite struct RecentAndVoiceTests {
    // MARK: Copy recent

    private var utc: Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; return c }
    private func entry(_ text: String, _ date: Date) -> HistoryEntry { HistoryEntry(id: UUID(), text: text, status: .verified, date: date) }

    @Test func recentTextIsOldestFirstWithTimes() {
        let now = Date(timeIntervalSince1970: 1_798_375_800) // 2026-12-27 12:50 UTC
        let rows = [entry("Third", now.addingTimeInterval(-600)), entry("Второй", now.addingTimeInterval(-5400)),
                    entry("ראשון\nשורה שנייה", now.addingTimeInterval(-7000)), entry("old", now.addingTimeInterval(-90_000))]
        let two = RecentDictations.collect(rows, range: .twoHours, now: now, calendar: utc)
        #expect(two.text == "10:53\nראשון\nשורה שנייה\n\n11:20\nВторой\n\n12:40\nThird")
        #expect(two.count == 3 && !two.mayBeCut && two.notice(for: .twoHours) == "Copied 3 dictations")
        #expect(RecentDictations.collect(rows, range: .hour, now: now, calendar: utc).notice(for: .hour) == "Copied 1 dictation")
        #expect(RecentDictations.collect(rows, range: .today, now: now, calendar: utc).count == 3)
        let none = RecentDictations.collect([rows[3]], range: .hour, now: now, calendar: utc)
        #expect(none.text.isEmpty && none.notice(for: .hour) == "No dictations: last hour")
    }

    @Test func recentSaysWhenTheListWasCut() {
        let now = Date()
        let full = (0..<TranscriptHistory.dayLimit).map { entry("\($0)", now.addingTimeInterval(-Double($0))) }
        let cut = RecentDictations.collect(full, range: .twoHours, now: now)
        #expect(cut.mayBeCut && cut.notice(for: .twoHours).contains("earlier ones may be missing"))
        #expect(!RecentDictations.collect(full + [entry("old", now.addingTimeInterval(-90_000))], range: .hour, now: now).mayBeCut)
    }

    @Test func historyKeepsTheLastDayAndAtLeastAHundred() {
        let now = Date()
        let busy = (0..<1500).map { entry("\($0)", now.addingTimeInterval(-Double($0) * 20)) }
        #expect(TranscriptHistory.retained(busy, now: now).count == 1000)
        let quiet = (0..<300).map { entry("\($0)", now.addingTimeInterval(-Double($0) * 3600)) }
        #expect(TranscriptHistory.retained(quiet, now: now).count == 100)
        let mixed = (0..<300).map { entry("\($0)", now.addingTimeInterval(-Double($0) * 360)) }
        #expect(TranscriptHistory.retained(mixed, now: now).count == 251)
    }

    @Test func longHistoryIsCheapAndDeletable() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = TranscriptHistory(directory: dir)
        let folder = dir.appendingPathComponent("History")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let text = String(repeating: "משפט לדוגמה באורך רגיל. ", count: 8)
        let rows = (0..<999).map { entry(text, Date().addingTimeInterval(-Double($0 + 1))) }
        try JSONEncoder().encode(rows).write(to: folder.appendingPathComponent("transcripts.json"))
        let new = entry(text, Date())
        let took = ContinuousClock().measure { store.append(new) { Issue.record("save") }; store.finishPendingWrites() }
        print("history write with 1000 items:", took)
        #expect(try await store.list().count == 1000)
        try await store.delete(new.id)
        #expect(try await store.list().map(\.id) == rows.map(\.id))
        try await store.delete(nil)
        #expect(try await store.list().isEmpty)
    }

    // MARK: Voice commands

    /// "|" stands for the mark that the recogniser adds after checking the pauses.
    private func format(_ text: String, protected: [String] = []) -> String? {
        VoiceCommands.format(text.replacingOccurrences(of: "|", with: String(VoiceCommands.mark)), protected: protected) { s, last in
            LocalTextProcessor().process(rawText: s, language: .mixed, dictionary: [], naturalPunctuation: true, forceTrailingPeriod: last).processed
        }
    }

    @Test func linesAndLists() {
        #expect(format("שלום דניאל, |שורה חדשה, נתראה שם.") == "שלום דניאל\nנתראה שם.")
        #expect(format("Первая часть. |Новый абзац. Вторая часть.") == "Первая часть.\n\nВторая часть.")
        #expect(format("לקנות: |רשימה ממוספרת, חלב, |סעיף הבא, לחם, |סוף רשימה, תודה.") == "לקנות:\n1. חלב\n2. לחם\nתודה.")
        #expect(format("|Numbered list. One. |Next item. |Next item. Two") == "1. One.\n2. Two")
        #expect(format("|רשימה ממוספירט חלב |סעיף הבא לחם") == "1. חלב\n2. לחם")
        #expect(format("|Нумерованный список. Нумерованный список. Молоко. |Следующий пункт. Хлеб") == "1. Молоко.\n2. Хлеб")
        #expect(format("Send v2.1 to a@b.com |new line see https://a.co/x.y") == "Send v2.1 to a@b.com\nsee https://a.co/x.y.")
        #expect(format("|Numbered list. One. |New line. More. |Next item. Two.") == "1. One.\nMore.\n2. Two.")
    }

    @Test func unconfirmedOrMeaninglessCuesStayAsSpoken() {
        #expect(format("תוסיף שורה חדשה בטבלה") == nil)
        #expect(format("קודם זה |סעיף הבא ואז זה") == nil)
        #expect(format("זה |סוף רשימה שלי") == nil)
        #expect(format("|רשימה ממוספרת |סוף רשימה") == nil)
        #expect(format("|שורה חדשה") == nil)
        #expect(format("א |סעיף הבא ב |שורה חדשה ג") == "א סעיף הבא ב\nג.")
        #expect(format("א |שורה חדשה ב", protected: ["שורה חדשה"]) == nil)
        for text in ["רשימה של שלושה דברים, ראשון, שני ושלישי", "first, second, third", "один, два, три", "הסעיף הבא", "שורה, חדשה", "newline"] {
            #expect(VoiceCommands.candidates(in: text).isEmpty)
        }
        #expect(!VoiceCommands.isOnlyCommand("A new line", like: "new line"))
        #expect(VoiceCommands.isOnlyCommand(" New line.", like: "new line"))
        #expect(!VoiceCommands.isOnlyCommand("סעיף הבא", like: "שורה חדשה"))
        #expect(!VoiceCommands.matches("numbers", "numbered") && !VoiceCommands.matches("חדשות", "חדשה"))
    }

    /// Speech is a tone, pauses are silence. "אחת | שורה חדשה | שתיים" with a chosen pause.
    private func marked(pause: Double, phrase: Double = 0.8, text: String = "משפט ראשון. שורה חדשה. משפט שני.", heard: String? = nil) -> (Bool, Int) {
        let spans = [("s", 1.0), ("q", pause), ("s", phrase), ("q", pause), ("s", 1.0)]
        var samples = [Float](), edges = [Int]()
        for (kind, seconds) in spans {
            edges.append(samples.count)
            samples += (0..<Int(seconds * 16000)).map { kind == "s" ? 0.1 * sin(Float($0) * 0.2) : 0 }
        }
        edges.append(samples.count)
        let parts = text.split(separator: " ")
        let words = parts.enumerated().map { i, w -> CommandPauses.Word in
            let block = [0, 0, 2, 2, 4, 4][i], half = (edges[block + 1] - edges[block]) / 2, a = edges[block] + (i % 2) * half
            return .init(range: w.startIndex..<w.endIndex, start: a, end: a + half)
        }
        var calls = 0
        let out = CommandPauses.mark(text, words: words, samples: samples, startsDictation: true, endsDictation: true) { _ in calls += 1; return heard }
        return (out.contains(VoiceCommands.mark), calls)
    }

    @Test func commandsNeedRealPauses() {
        #expect(marked(pause: 0.6) == (true, 0))
        #expect(marked(pause: 0.2) == (false, 0))
        #expect(marked(pause: 0) == (false, 0))
        // Too long to be just these two words.
        #expect(marked(pause: 0.6, phrase: 1.8) == (false, 0))
        // No punctuation around it: the short stretch itself must be exactly the command.
        let bare = "משפט ראשון שורה חדשה משפט שני"
        #expect(marked(pause: 0.6, text: bare, heard: "שורה חדשה.") == (true, 1))
        #expect(marked(pause: 0.6, text: bare, heard: "זו שורה חדשה") == (false, 1))
        #expect(marked(pause: 0.6, text: bare, heard: nil) == (false, 1))
    }

    @Test func markNeverReachesOrdinaryText() throws {
        let m = String(VoiceCommands.mark)
        #expect(SegmentMerger.merge(committedPrefix: "a b \(m)new line", newSegment: "new line c") == "a b \(m)new line c")
        #expect(VoiceCommands.strip("a \(m)new line") == "a new line")
        #expect(DictationOutput.isTerminal("com.apple.Terminal") && !DictationOutput.isTerminal("net.whatsapp.WhatsApp") && !DictationOutput.isTerminal(nil))
        #expect(try JSONDecoder().decode(AppSettings.self, from: Data(#"{"voiceCommands":false}"#.utf8)).voiceCommands == false)
        #expect(try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8)).voiceCommands == AppSettings().voiceCommands)
    }
}
