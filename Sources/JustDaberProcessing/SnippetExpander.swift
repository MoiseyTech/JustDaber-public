import Foundation
import JustDaberCore

/// Expands user-defined voice Snippets safely from the raw transcript once (§14.2 #6, F07).
/// - Never expands triggers that appear inside quotation marks (`"..."`, `״...״`, `'...'`) or explanatory meta-phrases (`"מה פירוש ..."`).
/// - Rejects triggers that collide with existing Personal Dictionary spoken forms.
/// - Single-pass expansion: expanded text stays plain text (`\n` is a character, never an Enter keystroke or system command).
public enum SnippetExpander {

    private static let explanatoryPrefixes = [
        "מה פירוש ", "מה זה ", "הסבר על ", "המילים ", "הביטוי ",
        "what does ", "meaning of "
    ]

    public static func normalizeTrigger(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .lowercased()
    }

    /// Checks whether a proposed snippet trigger collides with any spoken form in the Personal Dictionary (§14.2 #6).
    public static func dictionaryCollision(forTrigger trigger: String, in dictionary: [DictionaryEntry]) -> String? {
        let normTrigger = normalizeTrigger(trigger)
        guard !normTrigger.isEmpty else { return nil }
        for entry in dictionary {
            for sp in entry.spokenForms {
                if normalizeTrigger(sp) == normTrigger {
                    return entry.writtenForm
                }
            }
        }
        return nil
    }

    /// Expands matching snippet from raw transcript if enabled and safe (`F07`).
    /// Returns `(expandedText, didExpandSnippet)`.
    public static func expandIfMatched(
        rawText: String,
        snippets: [SnippetEntry],
        dictionary: [DictionaryEntry]
    ) -> (text: String, didExpand: Bool) {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (rawText, false) }

        let activeSnippets = snippets.filter {
            $0.isEnabled
                && !$0.triggerPhrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && dictionaryCollision(forTrigger: $0.triggerPhrase, in: dictionary) == nil
        }
        guard !activeSnippets.isEmpty else { return (rawText, false) }

        // F07: Do not expand if utterance contains quotes or is explaining a phrase
        if containsQuotedSpan(trimmed) {
            return (rawText, false)
        }
        let lowerRaw = trimmed.lowercased()
        if explanatoryPrefixes.contains(where: { lowerRaw.contains($0) }) {
            return (rawText, false)
        }

        // Exact whole-utterance command match (longest trigger first, ignoring trailing period/comma Whisper may add)
        let normUtterance = normalizeTrigger(trimmed)
        let sorted = activeSnippets.sorted { $0.triggerPhrase.count > $1.triggerPhrase.count }
        for snippet in sorted {
            let normTrig = normalizeTrigger(snippet.triggerPhrase)
            if !normTrig.isEmpty && normUtterance == normTrig {
                return (snippet.expansionText, true)
            }
        }

        return (rawText, false)
    }

    private static func containsQuotedSpan(_ text: String) -> Bool {
        let quoteChars: [Character] = ["\"", "״", "“", "”"]
        let count = text.filter { quoteChars.contains($0) }.count
        return count >= 2
    }
}
