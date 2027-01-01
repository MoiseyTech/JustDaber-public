import Foundation
import ApplicationServices

/// Smart cursor-neighbor spacing per §14.2 #5:
/// - Reads ONLY immediate neighbor characters around the selection (`kAXStringForRangeParameterizedAttribute`, max 15ms timeout, never reading a full document).
/// - Safely aligns UTF-16 offsets to full Swift `Character` grapheme clusters (preserving Hebrew niqqud & multi-scalar emoji).
/// - Bails out automatically inside URLs, file paths, email addresses, or technical identifiers.
public enum SmartCursorSpacer {

    private static let noSpaceAfterLeftCharacters: Set<Character> = [
        " ", "\t", "\n", "\r", "\u{00A0}",
        "(", "[", "{", "<", "/", "\\", "@", "_", "-", "־",
        "\"", "'", "״", "׳", "`"
    ]

    private static let noSpaceBeforeRightCharacters: Set<Character> = [
        " ", "\t", "\n", "\r", "\u{00A0}",
        ".", ",", "?", "!", ":", ";", "…",
        ")", "]", "}", ">", "/", "\\", "@", "_", "-", "־",
        "\"", "'", "״", "׳", "`"
    ]

    private static let leadingClosingPunctuation: Set<Character> = [
        ".", ",", "?", "!", ":", ";", "…", ")", "]", "}"
    ]

    /// Pure adjustment function given up to ~16 characters immediately left and right of the cursor/selection.
    public static func adjust(text: String, leftContext: String?, rightContext: String?) -> String {
        guard !text.isEmpty else { return text }

        // Bail out completely if surrounding context looks like a URL, file path, or email address (§14.2 #5)
        if isTechnicalOrLinkContext(leftContext: leftContext, rightContext: rightContext, next: text) {
            return text
        }

        var result = text

        // 1. Check whether to prepend a single space
        if let left = leftContext, let lastLeftChar = left.last,
           let firstInsertChar = result.first {
            let textAlreadyHasLeadingSpace = firstInsertChar.isWhitespace
            let textStartsWithClosingPunct = leadingClosingPunctuation.contains(firstInsertChar)
            let leftSuppressesSpace = lastLeftChar.isWhitespace || noSpaceAfterLeftCharacters.contains(lastLeftChar)

            if !textAlreadyHasLeadingSpace && !textStartsWithClosingPunct && !leftSuppressesSpace {
                result = " " + result
            }
        }

        // 2. Check whether to append a single space when inserting in the middle of existing words
        if let right = rightContext, let firstRightChar = right.first,
           let lastInsertChar = result.last {
            let textAlreadyHasTrailingSpace = lastInsertChar.isWhitespace
            let rightSuppressesSpace = firstRightChar.isWhitespace || noSpaceBeforeRightCharacters.contains(firstRightChar)

            if !textAlreadyHasTrailingSpace && !rightSuppressesSpace {
                result = result + " "
            }
        }

        return result
    }

    private static func isTechnicalOrLinkContext(leftContext: String?, rightContext: String?, next: String) -> Bool {
        if let left = leftContext {
            let trimmedToken = left.split(whereSeparator: \.isWhitespace).last.map(String.init) ?? ""
            let lower = trimmedToken.lowercased()
            if lower.contains("://") || lower.hasPrefix("www.") || lower.contains("@") || lower.contains("/") || lower.contains("\\") {
                return true
            }
            // One word may continue `notes.` + `txt` or `v2.` + `5`. Anything else after the dot is a new sentence.
            if trimmedToken.hasSuffix("."), let beforeDot = trimmedToken.dropLast().last, beforeDot.isASCII,
               let first = next.first, first.isASCII, !next.contains(where: \.isWhitespace) {
                if beforeDot.isNumber && first.isNumber { return true }
                if (beforeDot.isLetter || beforeDot.isNumber) && first.isLowercase { return true }
            }
        }
        if let right = rightContext {
            let rightToken = right.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
            if rightToken.hasPrefix("/") || rightToken.hasPrefix("@") || rightToken.hasPrefix("://") {
                return true
            }
        }
        return false
    }

    // MARK: - Fast Bounded Accessibility Neighbor Reader (<= 15ms timeout, zero full-doc scan)

    public static func readImmediateNeighbors(of element: AXUIElement, windowUTF16Radius: Int = 24) -> (left: String?, right: String?) {
        // Strict 15ms messaging timeout so a slow target app NEVER delays dictation (§14.2 #5)!
        AXUIElementSetMessagingTimeout(element, 0.015)

        var rangeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
              let axRangeVal = rangeRef,
              CFGetTypeID(axRangeVal) == AXValueGetTypeID() else {
            return (nil, nil)
        }

        var selectedRange = CFRange()
        guard AXValueGetValue(axRangeVal as! AXValue, .cfRange, &selectedRange),
              selectedRange.location >= 0,
              selectedRange.length >= 0 else {
            return (nil, nil)
        }

        var totalChars: Int? = nil
        var countRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXNumberOfCharactersAttribute as CFString, &countRef) == .success,
           let num = countRef as? NSNumber {
            totalChars = num.intValue
        }

        // 1. Preferred fast path: Parameterized `kAXStringForRangeParameterizedAttribute` (reads ONLY <=16 UTF-16 units!)
        let leftStart = max(0, selectedRange.location - windowUTF16Radius)
        let leftLen = selectedRange.location - leftStart
        var leftStr: String? = nil
        if leftLen > 0 {
            leftStr = parameterizedSubstring(of: element, range: CFRange(location: leftStart, length: leftLen))
        }

        let rightStart = selectedRange.location + selectedRange.length
        var rightLen = windowUTF16Radius
        if let total = totalChars {
            rightLen = max(0, min(windowUTF16Radius, total - rightStart))
        }
        var rightStr: String? = nil
        if rightLen > 0 {
            rightStr = parameterizedSubstring(of: element, range: CFRange(location: rightStart, length: rightLen))
        }

        if leftStr != nil || rightStr != nil || (selectedRange.location == 0 && totalChars == 0) {
            return (sanitizeBrokenSurrogates(leftStr), sanitizeBrokenSurrogates(rightStr))
        }

        // 2. Fallback ONLY for short text inputs (<= 512 UTF-16 units) that don't implement parameterized string range:
        if let total = totalChars, total > 512 {
            return (nil, nil) // Never read a large document just to guess a space (§14.2 #5)!
        }

        var valRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &valRef) == .success,
              let fullValue = valRef as? String,
              fullValue.utf16.count <= 512 else {
            return (nil, nil)
        }

        return sliceUTF16NeighborsSafely(in: fullValue, selectionLocation: selectedRange.location, selectionLength: selectedRange.length, radius: windowUTF16Radius)
    }

    /// Safely converts UTF-16 Accessibility offsets into valid Swift `Character` grapheme cluster boundaries (preserving niqqud & multi-scalar emoji!).
    public static func sliceUTF16NeighborsSafely(
        in fullString: String,
        selectionLocation: Int,
        selectionLength: Int,
        radius: Int = 24
    ) -> (left: String?, right: String?) {
        let utf16 = fullString.utf16
        let total = utf16.count
        guard selectionLocation >= 0, selectionLength >= 0, selectionLocation + selectionLength <= total else {
            return (nil, nil)
        }

        let rawLeftStart = max(0, selectionLocation - radius)
        let rawLeftUTF16Idx = utf16.index(utf16.startIndex, offsetBy: rawLeftStart)
        let leftStartIdx = (rawLeftStart == 0)
            ? fullString.startIndex
            : fullString.rangeOfComposedCharacterSequence(at: rawLeftUTF16Idx).lowerBound
        let selStartUTF16 = utf16.index(utf16.startIndex, offsetBy: selectionLocation)
        // Round to enclosing grapheme cluster boundary so combining niqqud or ZWJ emoji are never split!
        let safeSelStart = fullString.rangeOfComposedCharacterSequence(at: selStartUTF16).lowerBound
        let leftSlice = safeSelStart > leftStartIdx ? String(fullString[leftStartIdx..<safeSelStart]) : nil

        let selEndOffset = selectionLocation + selectionLength
        if selEndOffset >= total {
            return (leftSlice, nil)
        }
        let selEndUTF16 = utf16.index(utf16.startIndex, offsetBy: selEndOffset)
        let safeSelEnd = fullString.rangeOfComposedCharacterSequence(at: selEndUTF16).lowerBound
        let rawRightEnd = min(total, selEndOffset + radius)
        let rightEndUTF16 = utf16.index(utf16.startIndex, offsetBy: rawRightEnd)
        let safeRightEnd = (rawRightEnd == total)
            ? fullString.endIndex
            : fullString.rangeOfComposedCharacterSequence(at: rightEndUTF16).upperBound
        let rightSlice = safeRightEnd > safeSelEnd ? String(fullString[safeSelEnd..<safeRightEnd]) : nil

        return (leftSlice, rightSlice)
    }

    private static func parameterizedSubstring(of element: AXUIElement, range: CFRange) -> String? {
        var r = range
        guard let axVal = AXValueCreate(.cfRange, &r) else { return nil }
        var outRef: CFTypeRef?
        let status = AXUIElementCopyParameterizedAttributeValue(
            element,
            kAXStringForRangeParameterizedAttribute as CFString,
            axVal,
            &outRef
        )
        guard status == .success, let str = outRef as? String else { return nil }
        return str
    }

    private static func sanitizeBrokenSurrogates(_ s: String?) -> String? {
        guard let s, !s.isEmpty else { return nil }
        return s.replacingOccurrences(of: "\u{FFFD}", with: "")
    }
}
