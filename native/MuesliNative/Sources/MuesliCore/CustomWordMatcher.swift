import Foundation

/// A user-defined dictionary entry: a word or phrase Muesli's ASR output should be
/// corrected to, applied post-transcription by `CustomWordMatcher`.
public struct CustomWord: Codable, Equatable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case vocabulary, shortcut
    }

    public var kind: Kind
    public var id = UUID()
    public var word: String
    public var aliases: [String]
    public var replacement: String?
    public var matchingThreshold: Double

    enum CodingKeys: String, CodingKey {
        case id, kind
        case word, aliases
        case replacement
        case matchingThreshold = "matching_threshold"
    }

    public init(id: UUID = UUID(), word: String, replacement: String? = nil, matchingThreshold: Double = 0.85, aliases: [String] = [], kind: Kind? = nil) {
        self.kind = kind ?? (replacement == "" ? .shortcut : .vocabulary)
        self.id = id
        self.aliases = aliases
        self.word = word
        self.replacement = replacement
        self.matchingThreshold = Self.clampedThreshold(matchingThreshold)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(UUID.self, forKey: .id)) ?? UUID()
        word = try c.decode(String.self, forKey: .word)
        aliases = (try? c.decode([String].self, forKey: .aliases)) ?? []
        replacement = try c.decodeIfPresent(String.self, forKey: .replacement)
        kind = (try? c.decode(Kind.self, forKey: .kind)) ?? (replacement == "" ? .shortcut : .vocabulary)
        matchingThreshold = Self.clampedThreshold(try c.decodeIfPresent(Double.self, forKey: .matchingThreshold) ?? 0.85)
    }

    /// Older spelling pairs store the mishearing in word and the preferred spelling in replacement.
    var spellingCorrection: CustomWord? {
        guard kind == .vocabulary, let replacement else { return nil }
        let source = word.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = replacement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !source.isEmpty, !target.isEmpty, source.caseInsensitiveCompare(target) != .orderedSame else { return nil }
        var preferred = CustomWord(id: id, word: replacement, matchingThreshold: matchingThreshold)
        preferred.addAliases([source] + aliases)
        return preferred
    }

    public mutating func addAliases(_ additional: [String]) {
        var known = Set(([word, targetWord] + aliases).map { $0.lowercased() })
        aliases += additional.filter { known.insert($0.lowercased()).inserted }
    }

    public func encode(to encoder: Encoder) throws {
        try encode(to: encoder, includeID: true)
    }

    func encode(to encoder: Encoder, includeID: Bool) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        if includeID { try c.encode(id, forKey: .id) }
        try c.encode(word, forKey: .word)
        if !aliases.isEmpty { try c.encode(aliases, forKey: .aliases) }
        try c.encodeIfPresent(replacement, forKey: .replacement)
        try c.encode(kind, forKey: .kind)
        if kind == .vocabulary || matchingThreshold != 0.85 {
            try c.encode(matchingThreshold, forKey: .matchingThreshold)
        }
    }

    public var displayLabel: String {
        if kind == .vocabulary { return targetWord }
        if let replacement, !replacement.isEmpty {
            return "\(word) → \(replacement)"
        }
        return word
    }

    public var targetWord: String {
        replacement ?? word
    }

    private static func clampedThreshold(_ value: Double) -> Double {
        min(max(value, 0.70), 0.95)
    }
}

/// Post-processing step that replaces transcribed words with entries from
/// the user's personal dictionary. Only vocabulary entries participate in fuzzy matching.
///
/// Matching stages (first match wins):
/// 1. Exact case-insensitive match
/// 2. Fuzzy agreement across whole tokens at the entry's configured threshold
public struct CustomWordMatcher {

    struct Entry {
        let replacement: String
        let matchingThreshold: Double?
        let tokens: [String]
        let normalizedPhrase: String

        let hasBoundaryPunctuation: Bool

        init?(word: String, replacement: String, matchingThreshold: Double?) {
            let phrase = word.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let first = phrase.first, let last = phrase.last else { return nil }
            self.replacement = replacement
            self.matchingThreshold = matchingThreshold
            normalizedPhrase = phrase.lowercased()
            tokens = normalizedPhrase.components(separatedBy: " ")
            hasBoundaryPunctuation = CustomWordMatcher.isBoundaryPunctuation(first)
                || CustomWordMatcher.isBoundaryPunctuation(last)
        }

        /// Layout outside the matched tokens may already be part of the preferred value.
        func alreadyPresent(at matched: Substring) -> Bool {
            if matched == replacement { return true }
            guard replacement.first?.isWhitespace == true || replacement.last?.isWhitespace == true else { return false }
            let leading = replacement.prefix(while: \.isWhitespace)
            let afterLeading = replacement.dropFirst(leading.count)
            guard afterLeading.hasPrefix(matched) else { return false }
            let trailing = afterLeading.dropFirst(matched.count)
            return trailing.allSatisfy(\.isWhitespace)
                && matched.base[..<matched.startIndex].hasSuffix(leading)
                && matched.base[matched.endIndex...].hasPrefix(trailing)
        }
    }

    /// Apply custom word replacements to transcribed text.
    public static func apply(text: String, customWords: [CustomWord]) -> String {
        guard !text.isEmpty, !customWords.isEmpty else { return text }

        let wordsToMatch = customWords.map { $0.spellingCorrection ?? $0 }
        let primaryEntries = wordsToMatch.compactMap {
            Entry(word: $0.word, replacement: $0.targetWord, matchingThreshold: $0.kind == .vocabulary ? $0.matchingThreshold : nil)
        }
        let aliases = wordsToMatch.flatMap { word in
            word.aliases.compactMap { alias in
                Entry(word: alias, replacement: word.targetWord, matchingThreshold: nil)
            }
        }
        // Explicit shortcut triggers win ties, followed by vocabulary words and aliases.
        let entries = primaryEntries.filter { $0.matchingThreshold == nil }
            + primaryEntries.filter { $0.matchingThreshold != nil } + aliases
        guard !entries.isEmpty else { return text }

        let entriesByTokenCount = Dictionary(grouping: entries, by: { $0.tokens.count })
        let tokenCounts = entriesByTokenCount.keys.sorted(by: >)
        // Preserve layout outside each run, and never expand a phrase across a paragraph or tab.
        var output = ""
        var start = text.startIndex
        for run in text.split(whereSeparator: { $0.isWhitespace && $0 != " " }) {
            output += text[start..<run.startIndex]
            output += apply(in: run, tokenCounts: tokenCounts, entriesByTokenCount: entriesByTokenCount)
            start = run.endIndex
        }
        output += text[start...]
        return output
    }

    private static func apply(in run: Substring, tokenCounts: [Int], entriesByTokenCount: [Int: [Entry]]) -> String {
        let words = run.split(separator: " ", omittingEmptySubsequences: false)
        var result: [String] = []
        var index = 0

        while index < words.count {
            guard let match = bestMatch(in: words, startingAt: index, tokenCounts: tokenCounts, entriesByTokenCount: entriesByTokenCount) else {
                result.append(String(words[index]))
                index += 1
                continue
            }

            result.append(match.text)
            index += match.consumed
        }

        return result.joined(separator: " ")
    }

    private struct TokenParts {
        let prefix: String
        let core: String
        let suffix: String
    }

    private struct Match {
        let text: String
        let consumed: Int
    }

    private static let boundaryPunctuation = CharacterSet(charactersIn: ".,!?;:\"'()[]{}")

    private static func bestMatch(
        in words: [Substring],
        startingAt index: Int,
        tokenCounts: [Int],
        entriesByTokenCount: [Int: [Entry]]
    ) -> Match? {
        var longestFuzzyMatch: Match?
        for count in tokenCounts {
            guard count > 0, index + count <= words.count, let entries = entriesByTokenCount[count] else { continue }
            let window = Array(words[index..<(index + count)])
            let phrase = words[index].base[words[index].startIndex..<words[index + count - 1].endIndex]
            let corePhrase = phrase.trimmingCharacters(in: boundaryPunctuation).lowercased()
            var exactMatch: Match?
            for entry in entries {
                guard entry.hasBoundaryPunctuation || entry.normalizedPhrase == corePhrase else { continue }
                guard let range = phrase.range(of: entry.normalizedPhrase, options: .caseInsensitive),
                      phrase[..<range.lowerBound].allSatisfy(isBoundaryPunctuation),
                      phrase[range.upperBound...].allSatisfy(isBoundaryPunctuation) else { continue }
                // Shortcuts come first. Among case variants of a vocabulary term,
                // prefer its existing literal spelling (e.g. distinct URL paths).
                if entry.matchingThreshold != nil && entry.alreadyPresent(at: phrase[range]) {
                    return Match(text: String(phrase), consumed: count)
                }
                if exactMatch == nil {
                    exactMatch = Match(text: phrase.replacingCharacters(in: range, with: entry.replacement), consumed: count)
                    if entry.matchingThreshold == nil { return exactMatch }
                }
            }
            if let exactMatch { return exactMatch }

            guard longestFuzzyMatch == nil else { continue }
            let parts = window.compactMap(tokenParts)
            guard parts.count == count, preservesPhraseBoundaryPunctuation(parts) else { continue }
            let candidateTokens = parts.map { $0.core.lowercased() }
            var bestEntry: Entry?
            var bestScore = 0.0
            for entry in entries {
                guard let score = similarity(candidateTokens: candidateTokens, entry: entry) else { continue }
                if score > bestScore {
                    bestScore = score
                    bestEntry = entry
                }
            }

            if let bestEntry {
                longestFuzzyMatch = Match(
                    text: parts[0].prefix + bestEntry.replacement + parts[count - 1].suffix,
                    consumed: count
                )
            }
        }

        return longestFuzzyMatch
    }

    private static func preservesPhraseBoundaryPunctuation(_ parts: [TokenParts]) -> Bool {
        guard parts.count > 1 else { return true }

        for i in 0..<parts.count {
            if i > 0, !parts[i].prefix.isEmpty { return false }
            if i < parts.count - 1, !parts[i].suffix.isEmpty { return false }
        }

        return true
    }

    private static func similarity(candidateTokens: [String], entry: Entry) -> Double? {
        guard let threshold = entry.matchingThreshold, candidateTokens.count == entry.tokens.count else { return nil }

        var total = 0.0
        for (candidate, target) in zip(candidateTokens, entry.tokens) {
            // Even if every character in the shorter token matched, this is the
            // largest fraction of the combined characters those pairs could cover.
            let candidateLength = candidate.count
            let targetLength = target.count
            let maximumCoverage = 2.0 * Double(min(candidateLength, targetLength))
                / Double(candidateLength + targetLength)
            guard maximumCoverage >= threshold else { return nil }

            let score = jaroWinklerSimilarity(candidate, target)
            guard score >= threshold else { return nil }
            let edits = spellingEdits(candidate, target)
            let editScore = 1 - Double(edits) / Double(candidateLength + targetLength)
            guard editScore >= threshold else { return nil }
            total += min(score, editScore)
        }
        return total / Double(entry.tokens.count)
    }

    /// Optimal string alignment distance counts a swapped adjacent pair as one edit.
    private static func spellingEdits(_ candidate: String, _ target: String) -> Int {
        let source = Array(candidate)
        let destination = Array(target)
        var previous = Array(0...destination.count)
        var beforePrevious = previous
        var row = previous
        for i in source.indices {
            row[0] = i + 1
            for j in destination.indices {
                let substitution = source[i] == destination[j] ? 0 : 1
                row[j + 1] = min(row[j] + 1, previous[j + 1] + 1, previous[j] + substitution)
                if i > 0, j > 0, source[i] == destination[j - 1], source[i - 1] == destination[j] {
                    row[j + 1] = min(row[j + 1], beforePrevious[j - 1] + 1)
                }
            }
            swap(&beforePrevious, &previous)
            swap(&previous, &row)
        }
        return previous[destination.count]
    }

    private static func tokenParts(for token: Substring) -> TokenParts? {
        var start = token.startIndex
        var end = token.endIndex

        while start < end, isBoundaryPunctuation(token[start]) {
            start = token.index(after: start)
        }

        while start < end {
            let beforeEnd = token.index(before: end)
            guard isBoundaryPunctuation(token[beforeEnd]) else { break }
            end = beforeEnd
        }

        let core = String(token[start..<end])
        guard !core.isEmpty else { return nil }

        return TokenParts(
            prefix: String(token[..<start]),
            core: core,
            suffix: String(token[end...])
        )
    }

    private static func isBoundaryPunctuation(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy { boundaryPunctuation.contains($0) }
    }

    // MARK: - Jaro-Winkler Similarity

    /// Computes Jaro-Winkler similarity between two strings (0.0 to 1.0).
    public static func jaroWinklerSimilarity(_ s1: String, _ s2: String) -> Double {
        let jaro = jaroSimilarity(s1, s2)
        guard jaro > 0 else { return 0 }

        // Winkler modification: boost for common prefix (up to 4 chars)
        let chars1 = Array(s1)
        let chars2 = Array(s2)
        let prefixLen = min(4, min(chars1.count, chars2.count))
        var commonPrefix = 0
        for i in 0..<prefixLen {
            if chars1[i] == chars2[i] {
                commonPrefix += 1
            } else {
                break
            }
        }

        return jaro + Double(commonPrefix) * 0.1 * (1.0 - jaro)
    }

    /// Computes Jaro similarity between two strings.
    private static func jaroSimilarity(_ s1: String, _ s2: String) -> Double {
        let chars1 = Array(s1)
        let chars2 = Array(s2)

        if chars1.isEmpty && chars2.isEmpty { return 1.0 }
        if chars1.isEmpty || chars2.isEmpty { return 0.0 }
        if chars1 == chars2 { return 1.0 }

        let matchWindow = max(chars1.count, chars2.count) / 2 - 1
        guard matchWindow >= 0 else { return 0.0 }

        var s1Matches = [Bool](repeating: false, count: chars1.count)
        var s2Matches = [Bool](repeating: false, count: chars2.count)

        var matches: Double = 0
        var transpositions: Double = 0

        // Find matches
        for i in 0..<chars1.count {
            let start = max(0, i - matchWindow)
            let end = min(chars2.count - 1, i + matchWindow)
            guard start <= end else { continue }

            for j in start...end {
                if s2Matches[j] || chars1[i] != chars2[j] { continue }
                s1Matches[i] = true
                s2Matches[j] = true
                matches += 1
                break
            }
        }

        guard matches > 0 else { return 0.0 }

        // Count transpositions
        var k = 0
        for i in 0..<chars1.count {
            guard s1Matches[i] else { continue }
            while !s2Matches[k] { k += 1 }
            if chars1[i] != chars2[k] { transpositions += 1 }
            k += 1
        }

        let m = matches
        let t = transpositions / 2.0
        return (m / Double(chars1.count) + m / Double(chars2.count) + (m - t) / m) / 3.0
    }
}
