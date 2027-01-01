import Foundation
import Testing
@testable import JustDaberBench

/// The scoring rules of the voice note check. Real recordings never enter the tests.
@Suite struct RecordingScoreTests {
    private typealias Score = RecordingScore

    @Test func equalSpellingsAreNotMistakes() {
        for (a, b) in [("תבדוק בוואטסאפ", "תבדוק ב-WhatsApp."), ("בשעה עשר וחצי.", "בשעה 10:30"), ("זה הכול להיום", "זה הכל להיום"),
                       ("ה־DNA נמצא", "הDNA נמצא"), ("ב־ChatGPT או ב־Gemini", "בצ'אט GPT או בג'מיני"), ("что всё правильно", "что все правильно")] {
            #expect(Score.edits(a, b).edits == 0, "\(a) | \(b)")
        }
        #expect(Score.edits("שלחתי לך בוואטסאפ", "שלחתי לך בווצעה").edits > 0)
        #expect(Score.missed(["DNA", "WhatsApp"], in: "ה-DNA בווצעה") == ["WhatsApp"])
    }

    @Test func switchesDuplicatesAndCommands() {
        #expect(Score.switches("Я сегодня на лекции, אז תכתוב לי ב־WhatsApp") == "CH")
        #expect(Score.duplicates("מה זה", "מה זה מה זה ממברנה") == ["מה זה"])
        #expect(Score.duplicates("очень очень", "очень очень").isEmpty)
        let script = RecordingScript.all[2]
        #expect(Score.commands(script.formatted!).missed.isEmpty)
        #expect(Score.commands(script.lines[0].text).hit.isEmpty)
        #expect(Score.commands("1. לקרוא סעיף הבא לפתור\n2. לשלוח\nזה הכול").missed == ["next item (second)", "new line"])
        #expect(Score.hasFormatting("1. של שלבי") && !Score.hasFormatting("יש לי 3. דברים"))
    }

    @Test func splitsOnLongPausesOnly() {
        func tone(_ s: Double, _ level: Float) -> [Float] { (0..<Int(s * 16000)).map { level * sin(Float($0) * 0.2) } }
        let noise: Float = 0.002
        for level: Float in [0.02, 0.3] {
            let pcm = tone(0.5, noise) + tone(1.5, level) + tone(0.6, noise) + tone(1, level) + tone(2, noise) + tone(1, level) + tone(1, noise)
            let parts = Score.split(pcm)
            #expect(parts.count == 2)
            #expect(parts.first.map { abs(Double($0.count) / 16000 - 3.6) < 0.1 } == true)
        }
        #expect(Score.split([Float](repeating: 0, count: 16000)).isEmpty)
    }

    @Test func repeatedTakeGoesToTheClosestSentence() {
        let lines = RecordingScript.all[3].lines
        #expect(Score.match("תוסיף שורה חדשה בטבלה", index: 1, count: 4, lines: lines) == 2)
        #expect(Score.match("anything", index: 1, count: 3, lines: lines) == 1)
    }
}
