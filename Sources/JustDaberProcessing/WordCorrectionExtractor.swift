import Foundation

public enum WordCorrectionValidationResult: Sendable, Equatable {
    case valid(spokenForm: String, writtenForm: String)
    case noChangeDetected
    case tooManyWordsChanged
    case negationSafetyBlocked
}

/// Extracts a focused word/term correction from a user's inline edit for "תקן וזכור" (§14.2 #4).
/// Blocks full-paragraph rewrites and negation flips ("לא" / "אל" / "אין" / "not" / "не") from becoming global dictionary rules.
public enum WordCorrectionExtractor {
    private static let negationTokens: Set<String> = [
        "לא", "אל", "אין", "בלי", "ללא", "אינני", "אינו", "אינה",
        "no", "not", "never", "dont", "don't", "cannot", "can't",
        "не", "нет", "никогда", "без"
    ]

    public static func extract(originalText: String, editedText: String) -> WordCorrectionValidationResult {
        let origTokens = tokenizePreservingSpelling(originalText)
        let editTokens = tokenizePreservingSpelling(editedText)

        guard origTokens != editTokens else {
            return .noChangeDetected
        }

        // Strip matching leading tokens
        var prefixCount = 0
        while prefixCount < origTokens.count && prefixCount < editTokens.count && origTokens[prefixCount] == editTokens[prefixCount] {
            prefixCount += 1
        }

        // Strip matching trailing tokens without overlapping prefixCount
        var origEnd = origTokens.count
        var editEnd = editTokens.count
        while origEnd > prefixCount && editEnd > prefixCount && origTokens[origEnd - 1] == editTokens[editEnd - 1] {
            origEnd -= 1
            editEnd -= 1
        }

        let changedOrig = Array(origTokens[prefixCount..<origEnd])
        let changedEdit = Array(editTokens[prefixCount..<editEnd])

        guard !changedOrig.isEmpty, !changedEdit.isEmpty else {
            // Pure deletion or pure insertion without a spoken counterpart isn't a dictionary substitution rule
            return .tooManyWordsChanged
        }

        // Per §14.2 #4: paragraph rewrites (> 4 words) are not dictionary rules
        if changedOrig.count > 4 || changedEdit.count > 4 {
            return .tooManyWordsChanged
        }

        // Block negation changes so a user never accidentally maps "לא" or drops negation globally
        let origLower = Set(changedOrig.map { $0.lowercased() })
        let editLower = Set(changedEdit.map { $0.lowercased() })
        let symmetricDiff = origLower.symmetricDifference(editLower)
        if !symmetricDiff.isDisjoint(with: negationTokens) {
            return .negationSafetyBlocked
        }

        let spoken = changedOrig.joined(separator: " ")
        let written = changedEdit.joined(separator: " ")
        return .valid(spokenForm: spoken, writtenForm: written)
    }

    private static func tokenizePreservingSpelling(_ text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace)
            .map { token in
                String(token).trimmingCharacters(in: CharacterSet(charactersIn: ".,?!;:״\"()[]{}"))
            }
            .filter { !$0.isEmpty }
    }
}
