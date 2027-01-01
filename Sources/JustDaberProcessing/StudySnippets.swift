import Foundation
import JustDaberCore

/// Optional prompts for studying with an AI. Added only on request in Settings → Snippets.
/// A snippet replaces a dictation that contains nothing but its phrase.
public enum StudySnippets {
    public static let all: [(phrase: String, text: String)] = [
        ("תסביר לי פשוט", "תסביר לי את הנושא בשפה פשוטה, צעד אחר צעד, כאילו אני שומע עליו בפעם הראשונה. תן דוגמה אחת מהחיים, ובסוף סכם בשלושה משפטים. את המונחים המקצועיים כתוב גם באנגלית."),
        ("תבחן אותי", "תבחן אותי על החומר. שאל שאלה אחת בכל פעם וחכה לתשובה שלי. אחרי כל תשובה תגיד לי אם צדקתי, הסבר בקצרה מה היה חסר, ואז תעבור לשאלה הבאה. התחל קל והעלה את הרמה בהדרגה."),
        ("סיכום למבחן", "סכם לי את החומר למבחן: מושגי מפתח עם הגדרה קצרה, תהליכים לפי שלבים, והבדלים חשובים בטבלה. סמן מה הכי סביר שיופיע במבחן, ואל תוסיף מידע שלא מופיע בחומר בלי לציין זאת."),
        ("תכין כרטיסיות", "תכין לי כרטיסיות לימוד מהחומר בפורמט של שאלה ותשובה. שאלה אחת לכל רעיון, תשובה של משפט או שניים, ומונחים מקצועיים גם באנגלית."),
        ("תשווה בטבלה", "תשווה בין המושגים בטבלה: הגדרה, איפה זה קורה, שלבים עיקריים, מה דומה ומה שונה. בסוף תן דרך קלה לזכור את ההבדל."),
        ("תבדוק את ההבנה שלי", "אני אסביר את הנושא במילים שלי. תגיד לי מה נכון, מה לא מדויק ומה חסר, ואל תסכים איתי אם טעיתי. בסוף שאל אותי שאלה אחת שבודקת את הנקודה הכי חלשה.")
    ]

    public static func missing(from existing: [SnippetEntry], dictionary: [DictionaryEntry]) -> [SnippetEntry] {
        let used = Set(existing.map { SnippetExpander.normalizeTrigger($0.triggerPhrase) })
        return all.filter { !used.contains(SnippetExpander.normalizeTrigger($0.phrase)) &&
                SnippetExpander.dictionaryCollision(forTrigger: $0.phrase, in: dictionary) == nil }
            .map { SnippetEntry(triggerPhrase: $0.phrase, expansionText: $0.text) }
    }
}
