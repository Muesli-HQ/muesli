import AppKit
import ApplicationServices
import Foundation
import MuesliCore
import NaturalLanguage

/// Bounded plain text immediately before and after the cursor (or active selection).
struct CursorSurroundingText: Equatable, Sendable {
    let before: String
    let after: String

    static let empty = CursorSurroundingText(before: "", after: "")
    static let defaultWindowUTF16Length = 128

    /// Extracts up to `windowLength` UTF-16 units before `selection.location` and after
    /// `NSMaxRange(selection)`, snapping outer edges to composed-character boundaries so
    /// multi-code-unit characters (such as emoji) are never split.
    static func from(
        text: String,
        selection: NSRange,
        windowLength: Int = defaultWindowUTF16Length
    ) -> CursorSurroundingText? {
        guard windowLength >= 0,
              selection.location >= 0,
              selection.length >= 0 else { return nil }
        let ns = text as NSString
        guard selection.location <= ns.length,
              selection.length <= ns.length - selection.location else { return nil }

        let beforeEnd = selection.location
        var beforeStart = max(0, beforeEnd - windowLength)
        if beforeStart > 0, beforeStart < beforeEnd {
            let seq = ns.rangeOfComposedCharacterSequence(at: beforeStart)
            if seq.location < beforeStart && NSMaxRange(seq) > beforeStart {
                beforeStart = min(NSMaxRange(seq), beforeEnd)
            }
        }
        let before = beforeStart < beforeEnd
            ? ns.substring(with: NSRange(location: beforeStart, length: beforeEnd - beforeStart))
            : ""

        let afterStart = selection.location + selection.length
        var afterEnd = min(ns.length, afterStart + windowLength)
        if afterEnd > afterStart, afterEnd < ns.length {
            let seq = ns.rangeOfComposedCharacterSequence(at: afterEnd)
            if seq.location < afterEnd && NSMaxRange(seq) > afterEnd {
                afterEnd = max(seq.location, afterStart)
            }
        }
        let after = afterStart < afterEnd
            ? ns.substring(with: NSRange(location: afterStart, length: afterEnd - afterStart))
            : ""

        return CursorSurroundingText(before: before, after: after)
    }

    /// Treats AX placeholder strings reported in `AXValue` at `{0, 0}` as an empty field.
    static func resolvingPlaceholder(
        value: String,
        selection: NSRange,
        placeholder: String?,
        characterCount: Int?,
        windowLength: Int = defaultWindowUTF16Length
    ) -> CursorSurroundingText? {
        if selection == NSRange(location: 0, length: 0) {
            if characterCount == 0 {
                return .empty
            }
            if let placeholder, !placeholder.isEmpty, value.utf16.elementsEqual(placeholder.utf16) {
                return .empty
            }
        }
        return from(text: value, selection: selection, windowLength: windowLength)
    }
}

/// Reads bounded surrounding text around the caret from either Muesli's own NSTextView
/// or an external Accessibility element. Never reads secure text fields.
enum DictationCursorContextReader {
    private static let maxFallbackValueUTF16Length = 5_000

    @MainActor
    static func readFromOwnTextView(_ textView: NSTextView) -> CursorSurroundingText? {
        guard textView.isEditable, !isSecureTextView(textView) else { return nil }
        return CursorSurroundingText.from(text: textView.string, selection: textView.selectedRange())
    }

    @MainActor
    private static func isSecureTextView(_ textView: NSTextView) -> Bool {
        // A secure field's field editor reports the secure field as its delegate.
        if textView.delegate is NSSecureTextField { return true }
        if textView.superview is NSSecureTextField
            || textView.enclosingScrollView?.superview is NSSecureTextField {
            return true
        }
        if NSStringFromClass(type(of: textView)).contains("Secure") { return true }
        if textView.accessibilitySubrole() == .secureTextField { return true }
        return false
    }

    static func readFromAXElement(
        _ element: AXUIElement,
        subrole: String?,
        budget: TimeInterval = 0.035,
        windowLength: Int = CursorSurroundingText.defaultWindowUTF16Length
    ) -> CursorSurroundingText? {
        readFromAXElement(
            element,
            subrole: subrole,
            deadline: Date().addingTimeInterval(budget),
            windowLength: windowLength
        )
    }

    static func readFromAXElement(
        _ element: AXUIElement,
        subrole: String?,
        deadline: Date,
        windowLength: Int = CursorSurroundingText.defaultWindowUTF16Length
    ) -> CursorSurroundingText? {
        guard subrole != (kAXSecureTextFieldSubrole as String) else { return nil }

        guard let selection = readSelectedRange(element, deadline: deadline),
              selection.location >= 0,
              selection.length >= 0 else { return nil }
        let charCount = readCharacterCount(element, deadline: deadline)

        if selection.location == 0 && selection.length == 0 && charCount == 0 {
            return .empty
        }

        // Preferred path: parameterized range reads avoid copying large document buffers.
        let before: String?
        if selection.location == 0 {
            before = ""
        } else {
            let start = max(0, selection.location - windowLength)
            let length = selection.location - start
            before = readStringForRange(element, location: start, length: length, deadline: deadline)
                .map(trimmingLeadingLoneSurrogate)
        }

        let afterStart = selection.location + selection.length
        let after: String?
        if let charCount {
            let remaining = max(0, charCount - afterStart)
            let length = min(remaining, windowLength)
            if length == 0 {
                after = ""
            } else {
                after = readStringForRange(element, location: afterStart, length: length, deadline: deadline)
                    .map(trimmingTrailingLoneSurrogate)
            }
        } else if before != nil {
            let readResult = readStringForRangeWithError(
                element,
                location: afterStart,
                length: windowLength,
                deadline: deadline
            )
            switch readResult {
            case .success(let text):
                after = trimmingTrailingLoneSurrogate(text)
            case .failure(.noValue):
                after = ""
            case .failure:
                after = nil
            }
        } else {
            after = nil
        }

        if let before, let after {
            if selection.location == 0 && selection.length == 0 && !after.isEmpty,
               let placeholder = readString(element, attribute: kAXPlaceholderValueAttribute as String, deadline: deadline),
               !placeholder.isEmpty {
                let matchesPrefix = (charCount == placeholder.utf16.count)
                    && placeholder.utf16.starts(with: after.utf16)
                if after.utf16.elementsEqual(placeholder.utf16) || matchesPrefix {
                    return .empty
                }
            }
            return CursorSurroundingText(before: before, after: after)
        }

        // Fallback: read full value only when character count is known to be small.
        guard let charCount, charCount <= maxFallbackValueUTF16Length else {
            return nil
        }
        guard let value = readString(element, attribute: kAXValueAttribute as String, deadline: deadline),
              value.utf16.count <= maxFallbackValueUTF16Length else {
            return nil
        }
        let placeholder: String?
        if selection.location == 0 && selection.length == 0 {
            placeholder = readString(element, attribute: kAXPlaceholderValueAttribute as String, deadline: deadline)
        } else {
            placeholder = nil
        }
        return CursorSurroundingText.resolvingPlaceholder(
            value: value,
            selection: NSRange(location: selection.location, length: selection.length),
            placeholder: placeholder,
            characterCount: charCount,
            windowLength: windowLength
        )
    }

    private static func setTimeout(_ element: AXUIElement, deadline: Date) -> Bool {
        let remaining = Float(deadline.timeIntervalSinceNow)
        guard remaining > 0 else { return false }
        return AXUIElementSetMessagingTimeout(element, remaining) == .success
    }

    private static func readSelectedRange(_ element: AXUIElement, deadline: Date) -> CFRange? {
        guard setTimeout(element, deadline: deadline) else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &value) == .success,
              let value,
              CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange(location: 0, length: 0)
        return AXValueGetValue(value as! AXValue, .cfRange, &range) ? range : nil
    }

    private static func readCharacterCount(_ element: AXUIElement, deadline: Date) -> Int? {
        guard setTimeout(element, deadline: deadline) else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXNumberOfCharactersAttribute as CFString, &value) == .success,
              let number = value as? NSNumber else { return nil }
        let count = number.intValue
        return count >= 0 ? count : nil
    }

    private static func readString(_ element: AXUIElement, attribute: String, deadline: Date) -> String? {
        guard setTimeout(element, deadline: deadline) else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    private static func readStringForRange(
        _ element: AXUIElement,
        location: Int,
        length: Int,
        deadline: Date
    ) -> String? {
        if case .success(let text) = readStringForRangeWithError(
            element,
            location: location,
            length: length,
            deadline: deadline
        ) {
            return text
        }
        return nil
    }

    private enum RangeReadResult {
        case success(String)
        case failure(AXError)
    }

    private static func readStringForRangeWithError(
        _ element: AXUIElement,
        location: Int,
        length: Int,
        deadline: Date
    ) -> RangeReadResult {
        guard location >= 0, length >= 0 else { return .failure(.illegalArgument) }
        if length == 0 { return .success("") }
        guard setTimeout(element, deadline: deadline) else { return .failure(.cannotComplete) }
        var cfRange = CFRange(location: location, length: length)
        guard let axRange = AXValueCreate(.cfRange, &cfRange) else { return .failure(.failure) }
        var value: CFTypeRef?
        let error = AXUIElementCopyParameterizedAttributeValue(
            element,
            kAXStringForRangeParameterizedAttribute as CFString,
            axRange,
            &value
        )
        guard error == .success else { return .failure(error) }
        guard let text = value as? String else { return .failure(.noValue) }
        return .success(text)
    }

    private static func trimmingLeadingLoneSurrogate(_ text: String) -> String {
        guard let first = text.utf16.first, UTF16.isTrailSurrogate(first) else { return text }
        let rest = text.utf16.dropFirst()
        return String(decoding: rest, as: UTF16.self)
    }

    private static func trimmingTrailingLoneSurrogate(_ text: String) -> String {
        guard let last = text.utf16.last, UTF16.isLeadSurrogate(last) else { return text }
        let head = text.utf16.dropLast()
        return String(decoding: head, as: UTF16.self)
    }
}

protocol ProperNounDetecting: Sendable {
    func shouldPreserveCapitalization(firstWord: String, utterance: String, precedingText: String) -> Bool
}

/// On-device proper noun and capitalization-sensitive word detector using NaturalLanguage
/// (and NSSpellChecker when invoked on the main thread).
struct NaturalLanguageProperNounDetector: ProperNounDetecting {
    private static let englishHonorifics: Set<String> = ["Dr", "Mr", "Mrs", "Ms", "Prof"]

    func shouldPreserveCapitalization(firstWord: String, utterance: String, precedingText: String) -> Bool {
        if Self.englishHonorifics.contains(firstWord),
           utterance.dropFirst(firstWord.count).first == "." {
            return true
        }

        // Using a neutral lowercase preposition prevents NLTagger from treating
        // index 0 as a sentence start and preserves multi-word brand/place names
        // (e.g. "Apple Watch", "Google Docs") regardless of the preceding clause.
        let utterancePrefix = Self.boundedOpeningPrefix(of: utterance, maxCharacters: 160)
        let probePrefix = "for "
        let probe = probePrefix + utterancePrefix
        let tagger = NLTagger(tagSchemes: [.nameType, .lexicalClass, .language])
        tagger.string = probe
        let utteranceStart = probe.index(probe.startIndex, offsetBy: probePrefix.count)
        let (nameTag, _) = tagger.tag(at: utteranceStart, unit: .word, scheme: .nameType)
        if nameTag == .personalName || nameTag == .placeName || nameTag == .organizationName {
            return true
        }
        // Only treat capitalized nouns as German when the full surrounding context is
        // confidently German; short two-word probes like "for Unable" can misidentify as German.
        let precedingSuffix = Self.boundedTrailingSuffix(of: precedingText, maxCharacters: 128)
        let languageSample = precedingSuffix.isEmpty ? utterancePrefix : "\(precedingSuffix) \(utterancePrefix)"
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(languageSample)
        let hypotheses = recognizer.languageHypotheses(withMaximum: 1)
        let confidentLanguage = hypotheses.first.flatMap { $0.value >= 0.85 ? $0.key : nil }
        if confidentLanguage == .german {
            let (lexTag, _) = tagger.tag(at: utteranceStart, unit: .word, scheme: .lexicalClass)
            if lexTag == .noun {
                return true
            }
        }
        let dominantLanguage = confidentLanguage ?? .english

        if Thread.isMainThread {
            let languageCode = dominantLanguage.rawValue
            let checker = NSSpellChecker.shared
            let lowered = firstWord.lowercased()
            let lowerMisspelled = checker.checkSpelling(
                of: lowered,
                startingAt: 0,
                language: languageCode,
                wrap: false,
                inSpellDocumentWithTag: 0,
                wordCount: nil
            ).location != NSNotFound
            if lowerMisspelled {
                let originalMisspelled = checker.checkSpelling(
                    of: firstWord,
                    startingAt: 0,
                    language: languageCode,
                    wrap: false,
                    inSpellDocumentWithTag: 0,
                    wordCount: nil
                ).location != NSNotFound
                if !originalMisspelled {
                    return true
                }
            }
        }

        return false
    }

    private static func boundedOpeningPrefix(of text: String, maxCharacters: Int) -> String {
        guard text.count > maxCharacters else { return text }
        let cutoff = text.index(text.startIndex, offsetBy: maxCharacters)
        let slice = text[..<cutoff]
        if let lastSpace = slice.lastIndex(where: \.isWhitespace) {
            return String(slice[..<lastSpace])
        }
        return String(slice)
    }

    private static func boundedTrailingSuffix(of text: String, maxCharacters: Int) -> String {
        guard text.count > maxCharacters else { return text }
        let start = text.index(text.endIndex, offsetBy: -maxCharacters)
        let slice = text[start...]
        if let firstSpace = slice.firstIndex(where: \.isWhitespace) {
            return String(slice[slice.index(after: firstSpace)...])
        }
        return String(slice)
    }
}

struct CursorFormattedInsertion: Equatable, Sendable {
    /// Text without boundary spacing adjustments (used for History and correction monitoring).
    let contentText: String
    /// Full text to insert at the caret, including leading/trailing spacing adjustments.
    let insertionText: String
}

/// Deterministic cursor-aware formatting for dictation insertions.
/// Leaves recognition transcripts and Quill/verbatim pastes untouched.
enum DictationCursorFormatter {
    enum SentenceBoundary: Equatable, Sendable {
        case startOfSentence
        case midSentence
        case neutral
    }

    enum CaseAction: Equatable, Sendable {
        case unchanged
        case lowercaseFirst
        case uppercaseFirst
    }

    /// Locked at the start of a live-streaming session so growing committed prefixes
    /// remain monotonic and never invalidate owned text ranges.
    struct OpeningAdjustment: Equatable, Sendable {
        let leadingPrefix: String
        let caseAction: CaseAction
    }

    private static let sentenceTerminal = try! NSRegularExpression(pattern: #"[\p{Sentence_Terminal}…]"#)
    private static let unspacedScript = try! NSRegularExpression(pattern: #"[\p{Han}\p{Hiragana}\p{Katakana}\p{Bopomofo}]"#)
    private static let listPrefix = try! NSRegularExpression(pattern: #"^(?:[-*•–—]|\d+[.)])$"#)
    private static let midSentenceAbbreviations: Set<String> = ["e.g.", "i.e.", "vs.", "etc."]
    private static let trailingPeriodAbbreviations: Set<String> = [
        "u.s.", "u.s.a.", "u.k.", "e.g.", "i.e.", "vs.", "etc.", "dr.", "mr.", "mrs.", "ms.", "prof.", "jr.", "sr.",
        "a.m.", "p.m.", "ph.d.", "inc.", "ltd.", "corp.",
    ]

    private static let openingAttachChars: Set<Character> = [
        "(", "[", "{", "“", "‘", "/", "\\", "-", "—", "–", "@", "#", "$", "€", "£", "¥", "_", "=",
    ]
    private static let closingAttachChars: Set<Character> = [
        ".", ",", "!", "?", ";", ":", ")", "]", "}", "”", "’", "…", "。", "、", "，", "！", "？",
    ]
    private static let apostropheSuffixes: [String] = ["s", "t", "re", "ve", "ll", "d", "m"]
    private static let afterContinuationPunctuation: Set<Character> = [
        ",", ";", ":", ".", "!", "?", ")", "]", "}", "”", "’", "—", "–", "-",
    ]
    private static let neutralBoundaryChars: Set<Character> = [":", "/", "\\", "@", "#", "_", "="]
    private static let closingQuoteOrBracketChars: Set<Character> = ["\"", "'", "”", "’", ")", "]", "}"]
    private static let openingQuoteOrBracketChars: Set<Character> = ["\"", "'", "“", "‘", "(", "[", "{"]

    static func sentenceBoundary(before text: String) -> SentenceBoundary {
        let trimmed = trimTrailingHorizontalWhitespace(text[...])
        guard let last = trimmed.last else { return .startOfSentence }
        if last.isNewline { return .startOfSentence }

        // Check whether the current line before the cursor is just a list bullet / number.
        if isBareListMarkerLine(trimmed) {
            return .startOfSentence
        }

        // Opening quote or bracket inherits the boundary preceding it.
        var withoutOpenings = trimmed
        while let ch = withoutOpenings.last, openingQuoteOrBracketChars.contains(ch) {
            withoutOpenings.removeLast()
            withoutOpenings = trimTrailingHorizontalWhitespace(withoutOpenings)
        }
        if withoutOpenings.count < trimmed.count {
            guard let prev = withoutOpenings.last else { return .startOfSentence }
            if prev.isNewline { return .startOfSentence }
            return sentenceBoundary(before: String(withoutOpenings))
        }

        // Strip closing quotes/brackets when checking for a sentence terminal.
        var ending = trimmed
        while let ch = ending.last, closingQuoteOrBracketChars.contains(ch) {
            ending.removeLast()
        }
        if let terminal = ending.last, matches(sentenceTerminal, terminal) {
            // Decimal dot like "3." or abbreviations like "e.g." are not sentence breaks.
            let beforeTerminal = ending.dropLast()
            if terminal == ".", let digit = beforeTerminal.last, digit.isNumber {
                return .neutral
            }
            if let token = lastToken(in: ending)?.lowercased(),
               midSentenceAbbreviations.contains(token) {
                return .midSentence
            }
            return .startOfSentence
        }

        if neutralBoundaryChars.contains(last) {
            return .neutral
        }
        return .midSentence
    }

    static func openingAdjustment(
        for text: String,
        surrounding: CursorSurroundingText?,
        customWords: [CustomWord] = [],
        forcePreserveCase: Bool = false,
        properNounDetector: any ProperNounDetecting = NaturalLanguageProperNounDetector()
    ) -> OpeningAdjustment {
        guard !text.isEmpty, let surrounding else {
            return OpeningAdjustment(leadingPrefix: "", caseAction: .unchanged)
        }
        let caseAction: CaseAction
        if forcePreserveCase {
            caseAction = .unchanged
        } else {
            caseAction = resolvedCaseAction(
                for: text,
                surrounding: surrounding,
                customWords: customWords,
                properNounDetector: properNounDetector
            )
        }
        let adjustedFirst = applyCaseAction(caseAction, to: text)
        let leadingPrefix = leadingSeparator(before: surrounding.before, nextText: adjustedFirst)
        return OpeningAdjustment(leadingPrefix: leadingPrefix, caseAction: caseAction)
    }

    static func applyOpeningAdjustment(_ adjustment: OpeningAdjustment, to text: String) -> String {
        guard !text.isEmpty else { return text }
        let cased = applyCaseAction(adjustment.caseAction, to: text)
        return adjustment.leadingPrefix + cased
    }

    static func format(
        _ text: String,
        surrounding: CursorSurroundingText?,
        customWords: [CustomWord] = [],
        appendSentenceSpace: Bool = true,
        fallbackTrailingSeparatorText: String? = nil,
        forcePreserveCase: Bool = false,
        isFinal: Bool = true,
        properNounDetector: any ProperNounDetecting = NaturalLanguageProperNounDetector()
    ) -> CursorFormattedInsertion {
        guard !text.isEmpty else {
            return CursorFormattedInsertion(contentText: "", insertionText: "")
        }
        guard let surrounding else {
            let separator = (appendSentenceSpace && isFinal)
                ? resolvedTrailingSeparator(for: text, fallbackText: fallbackTrailingSeparatorText)
                : ""
            return CursorFormattedInsertion(contentText: text, insertionText: text + separator)
        }

        let caseAction: CaseAction = forcePreserveCase
            ? .unchanged
            : resolvedCaseAction(
                for: text,
                surrounding: surrounding,
                customWords: customWords,
                properNounDetector: properNounDetector
            )
        var content = applyCaseAction(caseAction, to: text)

        if isFinal, shouldStripTrailingPeriod(content: content, after: surrounding.after) {
            content.removeLast()
        }

        let leading = leadingSeparator(before: surrounding.before, nextText: content)
        let trailing: String
        if !isFinal {
            trailing = ""
        } else if surrounding.after.isEmpty {
            trailing = appendSentenceSpace
                ? resolvedTrailingSeparator(for: content, fallbackText: fallbackTrailingSeparatorText)
                : ""
        } else {
            trailing = trailingSeparator(afterContent: content, beforeFollowing: surrounding.after)
        }

        return CursorFormattedInsertion(
            contentText: content,
            insertionText: leading + content + trailing
        )
    }

    // MARK: - Helpers

    private static func resolvedTrailingSeparator(for text: String, fallbackText: String?) -> String {
        let separator = DictationPasteSpacing.trailingSeparator(after: text)
        if !separator.isEmpty { return separator }
        guard let fallbackText else { return "" }
        return DictationPasteSpacing.trailingSeparator(after: fallbackText)
    }

    private static func resolvedCaseAction(
        for text: String,
        surrounding: CursorSurroundingText,
        customWords: [CustomWord],
        properNounDetector: any ProperNounDetecting
    ) -> CaseAction {
        guard let first = text.first, first.isLetter else { return .unchanged }
        let word = leadingWord(in: text)
        guard !word.isEmpty else { return .unchanged }

        switch sentenceBoundary(before: surrounding.before) {
        case .neutral:
            return .unchanged

        case .midSentence:
            guard first.isUppercase else { return .unchanged }
            if word == "I" || word.hasPrefix("I'") || word.hasPrefix("I\u{2019}") {
                return .unchanged
            }
            if word.dropFirst().contains(where: \.isUppercase) {
                return .unchanged
            }
            if word.count == 1 {
                let afterFirst = text.dropFirst()
                if let next = afterFirst.first, next == "." || next == "-" || next.isNumber {
                    return .unchanged
                }
            }
            if let canonical = matchingVocabularyEntry(atStartOf: text, in: customWords),
               canonical.first?.isUppercase == true {
                return .unchanged
            }
            if properNounDetector.shouldPreserveCapitalization(
                firstWord: word,
                utterance: text,
                precedingText: surrounding.before
            ) {
                return .unchanged
            }
            return .lowercaseFirst

        case .startOfSentence:
            guard first.isLowercase else { return .unchanged }
            if word.dropFirst().contains(where: \.isUppercase) {
                return .unchanged
            }
            let lowered = text.lowercased()
            if lowered.hasPrefix("http://") || lowered.hasPrefix("https://") || lowered.hasPrefix("www.") {
                return .unchanged
            }
            if let canonical = matchingVocabularyEntry(atStartOf: text, in: customWords),
               canonical.first?.isLowercase == true {
                return .unchanged
            }
            return .uppercaseFirst
        }
    }

    static func applyCaseAction(_ action: CaseAction, to text: String) -> String {
        guard let first = text.first else { return text }
        switch action {
        case .unchanged:
            return text
        case .lowercaseFirst:
            guard first.isUppercase else { return text }
            return first.lowercased() + text.dropFirst()
        case .uppercaseFirst:
            guard first.isLowercase else { return text }
            return first.uppercased() + text.dropFirst()
        }
    }

    private static func shouldStripTrailingPeriod(content: String, after: String) -> Bool {
        guard content.count >= 2, content.last == "." else { return false }
        let beforePeriod = content[content.index(content.endIndex, offsetBy: -2)]
        guard beforePeriod != "." else { return false }

        let meaningfulAfter = after.drop(while: { $0 == " " || $0 == "\t" || $0 == "\u{00A0}" })
        guard let nextChar = meaningfulAfter.first, !nextChar.isNewline else { return false }
        guard nextChar.isLowercase || afterContinuationPunctuation.contains(nextChar) else { return false }

        if let token = lastToken(in: content[...])?.lowercased(),
           trailingPeriodAbbreviations.contains(token) {
            return false
        }
        return true
    }

    private static func leadingSeparator(before: String, nextText: String) -> String {
        guard let beforeLast = before.last, let nextFirst = nextText.first else { return "" }
        if beforeLast.isWhitespace || nextFirst.isWhitespace { return "" }
        if startsWithClosingAttach(nextText) { return "" }
        if matches(unspacedScript, beforeLast) || matches(unspacedScript, nextFirst) { return "" }
        if isBareListMarkerLine(before[...]) { return " " }
        if endsWithOpeningAttach(before) { return "" }
        return " "
    }

    private static func trailingSeparator(afterContent content: String, beforeFollowing after: String) -> String {
        guard let contentLast = content.last, let afterFirst = after.first else { return "" }
        if afterFirst.isWhitespace || contentLast.isWhitespace { return "" }
        if startsWithClosingAttach(after) || endsWithOpeningAttach(content) { return "" }
        if matches(unspacedScript, contentLast) || matches(unspacedScript, afterFirst) { return "" }
        return " "
    }

    private static func endsWithOpeningAttach(_ text: String) -> Bool {
        guard let last = text.last else { return false }
        if openingAttachChars.contains(last) { return true }
        if last == "\"" || last == "'" {
            guard let prev = text.dropLast().last else { return true }
            return prev.isWhitespace || openingAttachChars.contains(prev)
        }
        return false
    }

    private static func startsWithClosingAttach(_ text: String) -> Bool {
        guard let first = text.first else { return false }
        if closingAttachChars.contains(first) { return true }
        if first == "\"" {
            guard let next = text.dropFirst().first else { return true }
            return next.isWhitespace || closingAttachChars.contains(next)
        }
        if first == "'" {
            let rest = text.dropFirst()
            guard let next = rest.first else { return true }
            if next.isWhitespace || closingAttachChars.contains(next) { return true }
            let lowered = rest.lowercased()
            for suffix in apostropheSuffixes where lowered.hasPrefix(suffix) {
                let boundary = rest.index(rest.startIndex, offsetBy: suffix.count)
                if boundary == rest.endIndex || !(rest[boundary].isLetter || rest[boundary].isNumber) {
                    return true
                }
            }
            return false
        }
        return false
    }

    static func leadingWord(in text: String) -> String {
        var result = ""
        for ch in text {
            if ch.isLetter || ch.isNumber || ch == "'" || ch == "\u{2019}" {
                result.append(ch)
            } else {
                break
            }
        }
        return result
    }

    private static func isBareListMarkerLine(_ text: Substring) -> Bool {
        let lineStart = text.lastIndex(where: \.isNewline).map { text.index(after: $0) } ?? text.startIndex
        let currentLine = String(text[lineStart...]).trimmingCharacters(in: .whitespaces)
        return !currentLine.isEmpty && matchesWhole(listPrefix, currentLine)
    }

    static func hasPendingVocabularyPhrasePrefix(
        for partialText: String,
        in customWords: [CustomWord]
    ) -> Bool {
        let trimmed = partialText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        for entry in customWords where entry.isEnabled && entry.kind == .vocabulary {
            let target = entry.targetWord.trimmingCharacters(in: .whitespacesAndNewlines)
            guard target.count > trimmed.count,
                  let range = target.range(of: trimmed, options: [.anchored, .caseInsensitive]) else {
                continue
            }
            let nextChar = target[range.upperBound]
            if !(nextChar.isLetter || nextChar.isNumber) {
                return true
            }
        }
        return false
    }

    private static func matchingVocabularyEntry(atStartOf text: String, in customWords: [CustomWord]) -> String? {
        var best: String?
        for entry in customWords where entry.isEnabled && entry.kind == .vocabulary {
            let target = entry.targetWord.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !target.isEmpty,
                  let range = text.range(of: target, options: [.anchored, .caseInsensitive]) else {
                continue
            }
            let atWordBoundary = range.upperBound == text.endIndex
                || !(text[range.upperBound].isLetter || text[range.upperBound].isNumber)
            guard atWordBoundary else { continue }
            if best == nil || target.count > best!.count {
                best = target
            }
        }
        return best
    }

    private static func lastToken(in text: Substring) -> String? {
        let trimmed = trimTrailingHorizontalWhitespace(text)
        guard !trimmed.isEmpty else { return nil }
        if let space = trimmed.lastIndex(where: \.isWhitespace) {
            return String(trimmed[trimmed.index(after: space)...])
        }
        return String(trimmed)
    }

    private static func trimTrailingHorizontalWhitespace(_ text: Substring) -> Substring {
        var slice = text
        while let last = slice.last, last == " " || last == "\t" || last == "\u{00A0}" {
            slice.removeLast()
        }
        return slice
    }

    private static func matches(_ expression: NSRegularExpression, _ character: Character) -> Bool {
        let str = String(character)
        return expression.firstMatch(in: str, range: NSRange(str.startIndex..., in: str)) != nil
    }

    private static func matchesWhole(_ expression: NSRegularExpression, _ string: String) -> Bool {
        expression.firstMatch(in: string, range: NSRange(string.startIndex..., in: string)) != nil
    }
}
