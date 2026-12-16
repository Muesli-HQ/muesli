import Foundation

extension CustomWordMatcher {
    /// Meetings use exact vocabulary only. Compile the dictionary once for all speaker turns.
    public static func exactVocabularyCorrection(for words: [CustomWord]) -> ((String) -> String)? {
        // SQLite binds meeting text as a null-terminated string.
        let vocabulary = words.filter { $0.kind == .vocabulary && !$0.targetWord.utf8.contains(0) }
        let terms = vocabulary.flatMap { word in
            let preferred = word.spellingCorrection ?? word
            return ([preferred.word] + preferred.aliases).enumerated().compactMap { index, source -> MeetingVocabularyMatcher.Term? in
                let phrase = source.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !phrase.isEmpty, !phrase.contains(where: { $0.isWhitespace && $0 != " " }) else { return nil }
                return .init(phrase: phrase, replacement: preferred.targetWord, isPreferred: index == 0)
            }
        }
        guard !terms.isEmpty else { return nil }
        return { MeetingVocabularyMatcher.correct($0, terms: terms) }
    }
}

private enum MeetingVocabularyMatcher {
    struct Term {
        let phrase: String
        let replacement: String
        let isPreferred: Bool
    }

    private struct Candidate {
        let range: Range<String.Index>
        let length: Int
        let replacement: String
        let alreadyPreferred: Bool
        let preferredTerm: Bool
    }

    private static let links = try! NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    // NSDataDetector can return just the domain of an internationalized email.
    private static let email = try! NSRegularExpression(
        pattern: #"(?:"(?:[^"\\]|\\.)*"|[\p{L}\p{M}\p{N}.!#$%&'*+/=?^_`{|}~-]+)@[\p{L}\p{M}\p{N}-]+(?:\.[\p{L}\p{M}\p{N}-]+)*"#
    )

    /// Union overlapping detections (such as an email and its domain) into one address.
    private static func addresses(in text: String) -> IndexSet {
        var addresses = IndexSet()
        let full = NSRange(text.startIndex..., in: text)
        for detector in [links as NSRegularExpression, email] {
            for match in detector.matches(in: text, range: full) {
                addresses.insert(integersIn: match.range.location..<NSMaxRange(match.range))
            }
        }
        return addresses
    }

    static func correct(_ text: String, terms: [Term]) -> String {
        let original = text as NSString
        let addresses = addresses(in: text)
        var candidates: [Candidate] = []
        for term in terms {
            var start = 0
            while start < original.length {
                let match = original.range(of: term.phrase, options: .caseInsensitive,
                                           range: NSRange(location: start, length: original.length - start))
                guard match.location != NSNotFound, match.length > 0 else { break }
                // Advance by one character so overlapping occurrences are also candidates.
                start = NSMaxRange(original.rangeOfComposedCharacterSequence(at: match.location))
                guard let range = Range(match, in: text) else { continue }
                let offsets = match.location..<NSMaxRange(match)
                let source = text[range]
                var ending: Substring?
                if addresses.intersects(integersIn: offsets) {
                    guard addresses.contains(integersIn: offsets),
                          !addresses.contains(offsets.lowerBound - 1), !addresses.contains(offsets.upperBound) else { continue }
                } else {
                    let suffix = text[range.upperBound...].prefix(2)
                    if ["'s", "’s"].contains(suffix.lowercased()), hasTrailingBoundary(after: suffix) {
                        ending = suffix
                    }
                    guard hasBoundaries(source, possessive: ending) else { continue }
                }
                let alreadyPreferred = term.isPreferred && CustomWordMatcher.alreadyPresent(term.replacement, at: source)
                let renderRange = range.lowerBound..<(ending?.endIndex ?? range.upperBound)
                let replacement = alreadyPreferred ? String(text[renderRange])
                    : CustomWordMatcher.applyingPossessive(ending, to: term.replacement, isDelimiter: isDelimiter)
                candidates.append(Candidate(range: renderRange, length: source.count, replacement: replacement,
                                            alreadyPreferred: alreadyPreferred, preferredTerm: term.isPreferred))
            }
        }
        guard !candidates.isEmpty else { return text }
        // Resolve overlaps globally: a longer name can begin after a shorter name.
        // Stable ordering preserves dictionary order for otherwise identical aliases.
        candidates.sort {
            if $0.length != $1.length { return $0.length > $1.length }
            if $0.alreadyPreferred != $1.alreadyPreferred { return $0.alreadyPreferred }
            if $0.preferredTerm != $1.preferredTerm { return $0.preferredTerm }
            return $0.range.lowerBound < $1.range.lowerBound
        }
        var occupied = IndexSet()
        let accepted = candidates.filter { candidate in
            let span = NSRange(candidate.range, in: text)
            let offsets = span.location..<NSMaxRange(span)
            guard !occupied.intersects(integersIn: offsets) else { return false }
            occupied.insert(integersIn: offsets)
            return true
        }
        var result = ""
        var cursor = text.startIndex
        for match in accepted.sorted(by: { $0.range.lowerBound < $1.range.lowerBound }) {
            result += text[cursor..<match.range.lowerBound]
            result += match.replacement
            cursor = match.range.upperBound
        }
        return result + text[cursor...]
    }

    private static func isHan(_ character: Character) -> Bool {
        character.unicodeScalars.first?.properties.isIdeographic == true
    }

    private static func isDelimiter(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy { scalar in
            if scalar.isASCII { return ".,!?;:\"'()[]{}".unicodeScalars.contains(scalar) }
            let properties = scalar.properties
            return scalar == "…" || properties.isTerminalPunctuation || properties.isQuotationMark
                || properties.generalCategory == .openPunctuation || properties.generalCategory == .closePunctuation
        }
    }

    // A list comma ends the word even without a space. Look past surrounding
    // quotes or brackets, but keep a period inside an unspaced token.
    private static func hasWordBoundary(_ neighbors: some Sequence<Character>) -> Bool {
        for character in neighbors {
            if character == "," || character.isWhitespace || isHan(character) { return true }
            if !isDelimiter(character) { return false }
        }
        return true
    }

    private static func hasTrailingBoundary(after source: Substring) -> Bool {
        hasWordBoundary(source.base[source.endIndex...])
    }

    private static func hasBoundaries(_ source: Substring, possessive: Substring?) -> Bool {
        // At each edge Han can adjoin speech directly. A Latin edge must end its
        // word, including when it is the Latin half of a mixed-script name.
        let text = source.base
        if let first = source.first, !isHan(first) {
            guard hasWordBoundary(text[..<source.startIndex].reversed()) else { return false }
        }
        return source.last.map(isHan) == true || possessive != nil || hasTrailingBoundary(after: source)
    }
}
