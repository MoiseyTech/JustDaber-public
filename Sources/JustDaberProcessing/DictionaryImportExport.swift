import Foundation
import JustDaberCore

public enum DictionaryImportError: LocalizedError {
    case invalidJSONFormat

    public var errorDescription: String? {
        switch self {
        case .invalidJSONFormat:
            return "Invalid dictionary file — your existing dictionary was left unchanged."
        }
    }
}

public struct DictionaryImportOutcome: Sendable, Equatable {
    public let mergedEntries: [DictionaryEntry]
    public let addedCount: Int
    public let updatedOrSkippedDuplicates: Int
    public let conflictWarnings: [String]

    public var summaryMessageHebrew: String {
        var msg = "Import complete: added \(addedCount) new \(addedCount == 1 ? "entry" : "entries")"
        if updatedOrSkippedDuplicates > 0 {
            msg += " (\(updatedOrSkippedDuplicates) merged)"
        }
        if !conflictWarnings.isEmpty {
            msg += " · Note: \(conflictWarnings.first!)"
        }
        return msg
    }
}

/// Safe local JSON export & import for the Personal Dictionary (§8, F01).
/// - Normalizes spaces so importing the same dictionary twice with whitespace variations never creates duplicates.
/// - Detects spoken-form collisions and replacement cycles without crashing or mutating existing data on error.
public enum DictionaryImportExport {

    private struct WrappedExportPayload: Codable {
        let formatVersion: Int
        let dictionary: [DictionaryEntry]
    }

    public static func normalizeWhitespace(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
    }

    public static func exportJSONData(entries: [DictionaryEntry]) throws -> Data {
        let payload = WrappedExportPayload(formatVersion: 1, dictionary: entries)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(payload)
    }

    public static func mergeImported(existing: [DictionaryEntry], incomingData: Data) throws -> DictionaryImportOutcome {
        let rawIncoming: [DictionaryEntry]
        let decoder = JSONDecoder()
        if let wrapped = try? decoder.decode(WrappedExportPayload.self, from: incomingData) {
            rawIncoming = wrapped.dictionary
        } else if let directArray = try? decoder.decode([DictionaryEntry].self, from: incomingData) {
            rawIncoming = directArray
        } else {
            throw DictionaryImportError.invalidJSONFormat
        }

        var working = existing
        var added = 0
        var skippedOrMerged = 0
        var warnings: [String] = []

        // Build lookup of existing spoken forms (lowercased, normalized whitespace) -> index
        func normalizedKey(_ s: String) -> String {
            normalizeWhitespace(s).lowercased()
        }

        for item in rawIncoming {
            let cleanWritten = normalizeWhitespace(item.writtenForm)
            guard !cleanWritten.isEmpty else { continue }

            var cleanSpokenList: [String] = []
            for sp in item.spokenForms {
                let norm = normalizeWhitespace(sp)
                if !norm.isEmpty && !cleanSpokenList.contains(where: { $0.caseInsensitiveCompare(norm) == .orderedSame }) {
                    cleanSpokenList.append(norm)
                }
            }
            if cleanSpokenList.isEmpty {
                cleanSpokenList = [cleanWritten]
            }

            // Check if any spoken form collides with a DIFFERENT writtenForm in `working` (F01)
            var conflictingSpoken: [String] = []
            for sp in cleanSpokenList {
                if let conflictEntry = working.first(where: { entry in
                    normalizedKey(entry.writtenForm) != normalizedKey(cleanWritten) && entry.spokenForms.contains { normalizedKey($0) == normalizedKey(sp) }
                }) {
                    warnings.append("'\(sp)' is already mapped to '\(conflictEntry.writtenForm)' (existing rule kept)")
                    conflictingSpoken.append(normalizedKey(sp))
                }
            }

            let nonConflictingSpoken = cleanSpokenList.filter { !conflictingSpoken.contains(normalizedKey($0)) }
            if let same = working.firstIndex(where: { normalizedKey($0.writtenForm) == normalizedKey(cleanWritten) }) {
                for form in nonConflictingSpoken where !working[same].spokenForms.contains(where: { normalizedKey($0) == normalizedKey(form) }) {
                    working[same].spokenForms.append(form)
                }
                skippedOrMerged += 1
                continue
            }
            guard !nonConflictingSpoken.isEmpty else {
                skippedOrMerged += 1
                continue
            }

            // Warn if writtenForm equals another rule's spokenForm (potential chain notice, though TextProcessor is single-pass!)
            if working.contains(where: { entry in entry.spokenForms.contains { normalizedKey($0) == normalizedKey(cleanWritten) } }) {
                warnings.append("'\(cleanWritten)' also appears as a spoken form in another rule (single-pass prevents loops)")
            }

            working.append(DictionaryEntry(
                spokenForms: nonConflictingSpoken,
                writtenForm: cleanWritten,
                isPromptHintOnly: item.isPromptHintOnly,
                allowHebrewPrefixes: item.allowHebrewPrefixes,
                isEnabled: item.isEnabled
            ))
            added += 1
        }

        return DictionaryImportOutcome(
            mergedEntries: working,
            addedCount: added,
            updatedOrSkippedDuplicates: skippedOrMerged,
            conflictWarnings: warnings
        )
    }
}
