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

    private enum Mode { case dictation, meetingVocabulary }
    private let mode: Mode

    private struct Entry {
        let replacement: String
        let matchingThreshold: Double?
        let tokens: [String]
        let normalizedPhrase: String

        let kind: CustomWord.Kind
        let extraWords: Int
        let hasPossessive: Bool
        let hasBoundaryPunctuation: Bool

        init?(word: String, replacement: String, kind: CustomWord.Kind, matchingThreshold: Double?, matcher: CustomWordMatcher) {
            let phrase = word.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let first = phrase.first, let last = phrase.last else { return nil }
            self.kind = kind
            self.replacement = replacement
            self.matchingThreshold = matchingThreshold
            normalizedPhrase = phrase.lowercased()
            tokens = normalizedPhrase.components(separatedBy: " ")
            hasPossessive = CustomWordMatcher.possessiveSuffix(of: normalizedPhrase) != nil
            let outputWords = replacement.components(separatedBy: " ")
            // Reuse only plain vocabulary phrases. Formatted expansions are literal.
            if kind == .vocabulary, outputWords.count > tokens.count,
               outputWords.allSatisfy({ !$0.isEmpty && !$0.contains(where: \.isWhitespace) }) {
                extraWords = outputWords.count - tokens.count
            } else {
                extraWords = 0
            }
            hasBoundaryPunctuation = matcher.isBoundaryPunctuation(first)
                || matcher.isBoundaryPunctuation(last)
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

        return Self(mode: .dictation).correction(for: customWords)(text)
    }

    /// Prepare exact vocabulary matches once for all the speaker turns in a meeting.
    public static func exactVocabularyCorrection(for customWords: [CustomWord]) -> ((String) -> String)? {
        // Meeting storage binds text as a null-terminated string. A malformed imported
        // spelling must never discard the rest of the transcript.
        let vocabulary = customWords.filter { $0.kind == .vocabulary && !$0.targetWord.utf8.contains(0) }
        guard !vocabulary.isEmpty else { return nil }
        return Self(mode: .meetingVocabulary).correction(for: vocabulary)
    }

    private func correction(for customWords: [CustomWord]) -> (String) -> String {
        let wordsToMatch = customWords.map { $0.spellingCorrection ?? $0 }
        let primaryEntries = wordsToMatch.compactMap {
            Entry(word: $0.word, replacement: $0.targetWord, kind: $0.kind, matchingThreshold: $0.kind == .vocabulary ? $0.matchingThreshold : nil, matcher: self)
        }
        let aliases = wordsToMatch.flatMap { word in
            word.aliases.compactMap { alias in
                Entry(word: alias, replacement: word.targetWord, kind: word.kind, matchingThreshold: nil, matcher: self)
            }
        }
        // Explicit shortcut triggers win ties, followed by vocabulary words and aliases.
        let entries = primaryEntries.filter { $0.matchingThreshold == nil }
            + primaryEntries.filter { $0.matchingThreshold != nil } + aliases
        guard !entries.isEmpty else { return { $0 } }

        let entriesByTokenCount = Dictionary(grouping: entries, by: { $0.tokens.count })
        let tokenCounts = entriesByTokenCount.keys.sorted(by: >)
        // A saved transcript must retain speech on either side of a matched alias.
        let checkOverlap = mode == .dictation && entries.contains { $0.extraWords > 0 }
        let hanEntries = mode == .meetingVocabulary ? Self.embeddedHanEntries(entries) : [:]
        let preferredHanTerms = hanEntries.isEmpty ? [] : primaryEntries.map(\.replacement).filter {
            $0.unicodeScalars.contains { $0.properties.isIdeographic }
        }
        return { text in
            // Preserve layout outside each run, and never expand a phrase across a paragraph or tab.
            var output = ""
            var start = text.startIndex
            for run in text.split(whereSeparator: { $0.isWhitespace && $0 != " " }) {
                output += text[start..<run.startIndex]
                output += apply(in: run, tokenCounts: tokenCounts, entriesByTokenCount: entriesByTokenCount,
                                checkOverlap: checkOverlap, hanEntries: hanEntries, preferredHanTerms: preferredHanTerms)
                start = run.endIndex
            }
            output += text[start...]
            return output
        }
    }

    /// Han terms can appear without word separators. Prefer the longest saved term at
    /// each position, retaining the ordinary preferred-word priority for equal terms.
    private static func embeddedHanEntries(_ entries: [Entry]) -> [Character: [Entry]] {
        let terms = entries.filter { entry in
            entry.normalizedPhrase.allSatisfy { $0.unicodeScalars.first?.properties.isIdeographic == true }
        }.sorted { $0.normalizedPhrase.count > $1.normalizedPhrase.count }
        return Dictionary(grouping: terms, by: { $0.normalizedPhrase.first! })
    }

    private static let links = try! NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    // NSDataDetector can recognize just the domain of an internationalized email address.
    private static let email = try! NSRegularExpression(
        pattern: #"(?:"(?:[^"\\]|\\.)*"|[\p{L}\p{M}\p{N}.!#$%&'*+/=?^_`{|}~-]+)@[\p{L}\p{M}\p{N}-]+(?:\.[\p{L}\p{M}\p{N}-]+)*"#
    )

    /// Index the original speech so an embedded alias cannot rewrite a preferred
    /// spelling, URL, or email. Offsets stay valid when earlier replacements grow.
    private static func protectedHanRanges(in run: Substring, preferred: [String]) -> [Range<String.Index>] {
        guard run.unicodeScalars.contains(where: { $0.properties.isIdeographic }) else { return [] }
        var ranges: [Range<String.Index>] = []
        for term in preferred where !term.isEmpty {
            var start = run.startIndex
            while let range = run.range(of: term, options: .caseInsensitive, range: start..<run.endIndex) {
                ranges.append(range)
                start = range.upperBound
            }
        }
        let extent = NSRange(run.startIndex..<run.endIndex, in: run)
        let text = String(run)
        for detector in [links as NSRegularExpression, email] {
            for match in detector.matches(in: text, range: extent) {
                if let range = Range(match.range, in: run) { ranges.append(range) }
            }
        }
        return ranges.sorted { $0.lowerBound < $1.lowerBound }
    }

    private func correctingEmbeddedHan(in token: Substring, entries: [Character: [Entry]]) -> String {
        guard !entries.isEmpty else { return String(token) }
        var result = ""
        var remaining = token
        while let first = remaining.first {
            if let match = entries[first]?.first(where: { remaining.hasPrefix($0.normalizedPhrase) }) {
                let source = remaining.prefix(match.normalizedPhrase.count)
                result += match.alreadyPresent(at: source) ? String(source) : match.replacement
                remaining = remaining[source.endIndex...]
            } else {
                result.append(first)
                remaining = remaining.dropFirst()
            }
        }
        return result
    }

    private func correctingEmbeddedHan(in word: Substring, entries: [Character: [Entry]],
                                       preserving protected: ArraySlice<Range<String.Index>>) -> String {
        guard let first = protected.first, first.lowerBound < word.endIndex else {
            return correctingEmbeddedHan(in: word, entries: entries)
        }
        var start = word.startIndex
        var result = ""
        for range in protected.prefix(while: { $0.lowerBound < word.endIndex }) where range.upperBound > start {
            let lower = max(start, range.lowerBound)
            result += correctingEmbeddedHan(in: word[start..<lower], entries: entries)
            start = min(word.endIndex, range.upperBound)
            result += word[lower..<start]
        }
        return result + correctingEmbeddedHan(in: word[start...], entries: entries)
    }

    // An explicitly matched whole address can still be corrected. A match
    // covering only part of a protected multiword spelling must leave it intact.
    private func splitsProtectedRange(_ span: Range<String.Index>, in protected: ArraySlice<Range<String.Index>>) -> Bool {
        protected.prefix(while: { $0.lowerBound < span.upperBound }).contains { range in
            range.overlaps(span) && (range.lowerBound < span.lowerBound || range.upperBound > span.upperBound)
        }
    }

    private func apply(in run: Substring, tokenCounts: [Int], entriesByTokenCount: [Int: [Entry]],
                       checkOverlap: Bool, hanEntries: [Character: [Entry]], preferredHanTerms: [String]) -> String {
        let words = run.split(separator: " ", omittingEmptySubsequences: false)
        var output: [String] = []
        var reusable: [Neighbor] = []
        var expansions: [Expansion] = []
        var index = 0

        var protected = (hanEntries.isEmpty ? [] : Self.protectedHanRanges(in: run, preferred: preferredHanTerms))[...]
        while index < words.count {
            let word = words[index]
            while let first = protected.first, first.upperBound <= word.startIndex { protected.removeFirst() }
            guard let match = bestMatch(in: words, startingAt: index, tokenCounts: tokenCounts,
                                        entriesByTokenCount: entriesByTokenCount),
                  !splitsProtectedRange(word.startIndex..<words[index + match.consumed - 1].endIndex, in: protected) else {
                output.append(correctingEmbeddedHan(in: word, entries: hanEntries, preserving: protected))
                if checkOverlap { reusable.append(.spoken) }
                index += 1
                continue
            }

            if checkOverlap {
                let source = run[words[index].startIndex..<words[index + match.consumed - 1].endIndex]
                let spoken = match.entry.kind == .vocabulary && source.caseInsensitiveCompare(match.text) == .orderedSame
                let start = output.count
                let rendered = match.text.components(separatedBy: " ")
                output.append(contentsOf: rendered)
                let neighbor: Neighbor
                if spoken { neighbor = .spoken }
                else if match.entry.kind == .vocabulary && rendered.count <= match.consumed { neighbor = .corrected }
                else { neighbor = .protected }
                reusable.append(contentsOf: repeatElement(neighbor, count: rendered.count))
                if match.entry.extraWords > 0 {
                    expansions.append(Expansion(range: start..<output.count, extra: match.entry.extraWords,
                                                allowsFollowing: !match.possessive))
                }
            } else {
                output.append(match.text)
            }
            index += match.consumed
        }

        guard !expansions.isEmpty else { return output.joined(separator: " ") }
        var omitted = Set<Int>()
        for expansion in expansions {
            expansion.reuseNeighbors(matcher: self, in: &output, reusable: reusable, omitted: &omitted)
        }
        return output.indices.filter { !omitted.contains($0) }.map { output[$0] }.joined(separator: " ")
    }

    private enum Neighbor { case spoken, corrected, protected }

    /// Compare the actual results of neighboring matches, so shortcuts and words that
    /// will be rewritten can never be swallowed by a vocabulary expansion.
    private struct Expansion {
        let range: Range<Int>
        let extra: Int
        let allowsFollowing: Bool

        func reuseNeighbors(matcher: CustomWordMatcher, in output: inout [String], reusable: [Neighbor], omitted: inout Set<Int>) {
            let parts = output[range].compactMap { matcher.tokenParts(for: $0[...]) }
            guard parts.count == range.count, preservesPhraseBoundaryPunctuation(parts) else { return }

            // Match the prefix and suffix independently: "New nyc" supplies
            // only one of the two extra words in "New York City".
            func matchingLengths(before: Bool, limit: Int) -> [Int] {
                guard limit > 0 else { return [0] }
                var lengths = [0]
                for count in 1...limit {
                    let neighbors = before ? (range.lowerBound - count)..<range.lowerBound
                                           : range.upperBound..<(range.upperBound + count)
                    let copied = before ? range.prefix(count) : range.suffix(count)
                    let matches = zip(neighbors, copied).allSatisfy { neighbor, target in
                        guard !omitted.contains(neighbor), reusable[neighbor] != .protected,
                              before || reusable[neighbor] == .spoken,
                              let part = matcher.tokenParts(for: output[neighbor][...]) else { return false }
                        return (part.prefix.isEmpty || (before && neighbor == neighbors.lowerBound))
                            && (part.suffix.isEmpty || (!before && neighbor == neighbors.upperBound - 1))
                            && part.core.caseInsensitiveCompare(output[target]) == .orderedSame
                    }
                    if matches { lengths.append(count) }
                }
                return lengths
            }

            let leftLimit = parts[0].prefix.isEmpty ? min(extra, range.lowerBound) : 0
            let rightLimit = allowsFollowing && parts[parts.count - 1].suffix.isEmpty
                ? min(extra, output.count - range.upperBound) : 0
            let left = matchingLengths(before: true, limit: leftLimit)
            let right = matchingLengths(before: false, limit: rightLimit)
            var best = (left: 0, right: 0)
            var rightIndex = 0
            for leftCount in left.reversed() {
                while rightIndex + 1 < right.count && leftCount + right[rightIndex + 1] <= extra {
                    rightIndex += 1
                }
                let rightCount = right[rightIndex]
                if leftCount + rightCount > best.left + best.right { best = (leftCount, rightCount) }
            }

            if best.left > 0 {
                let start = range.lowerBound - best.left
                output[range.lowerBound] = (matcher.tokenParts(for: output[start][...])?.prefix ?? "") + output[range.lowerBound]
                omitted.formUnion(start..<range.lowerBound)
            }
            if best.right > 0 {
                let end = range.upperBound + best.right
                output[range.upperBound - 1] += matcher.tokenParts(for: output[end - 1][...])?.suffix ?? ""
                omitted.formUnion(range.upperBound..<end)
            }
        }
    }

    private struct TokenParts {
        let prefix: String
        let core: String
        let suffix: String
    }

    private struct Match {
        let text: String
        let consumed: Int
        let entry: Entry
        var possessive = false
    }

    private static let boundaryPunctuation = CharacterSet(charactersIn: ".,!?;:\"'()[]{}")

    private func bestMatch(
        in words: [Substring],
        startingAt index: Int,
        tokenCounts: [Int],
        entriesByTokenCount: [Int: [Entry]]
    ) -> Match? {
        var possessiveMatch: Match?
        var longestFuzzyMatch: Match?
        for count in tokenCounts {
            guard count > 0, index + count <= words.count, let entries = entriesByTokenCount[count] else { continue }
            let window = Array(words[index..<(index + count)])
            let phrase = words[index].base[words[index].startIndex..<words[index + count - 1].endIndex]
            if let exact = exactMatch(in: phrase, entries: entries, count: count) { return exact }

            let parts = window.compactMap(tokenParts)
            guard parts.count == count else { continue }
            let ending = Self.possessiveSuffix(of: parts[count - 1].core)
            if possessiveMatch == nil, let ending {
                let trailing = parts[count - 1].suffix
                let base = phrase.dropLast(ending.count + trailing.count)
                if let baseMatch = exactMatch(in: base, entries: entries, count: count, vocabularyOnly: true) {
                    possessiveMatch = withPossessive(baseMatch, ending: ending, trailing: trailing)
                }
            }

            guard mode == .dictation, longestFuzzyMatch == nil, possessiveMatch == nil, Self.preservesPhraseBoundaryPunctuation(parts) else { continue }
            let candidateTokens = parts.map { $0.core.lowercased() }
            var baseTokens = candidateTokens
            if let ending { baseTokens[count - 1].removeLast(ending.count) }
            var bestEntry: Entry?
            var bestScore = 0.0
            for entry in entries {
                let tokens = entry.hasPossessive ? candidateTokens : baseTokens
                guard let score = Self.similarity(candidateTokens: tokens, entry: entry) else { continue }
                if score > bestScore {
                    bestScore = score
                    bestEntry = entry
                }
            }

            if let bestEntry {
                let base = Match(text: parts[0].prefix + bestEntry.replacement, consumed: count, entry: bestEntry)
                longestFuzzyMatch = withPossessive(base, ending: bestEntry.hasPossessive ? nil : ending,
                                                    trailing: parts[count - 1].suffix)
            }
        }

        return possessiveMatch ?? longestFuzzyMatch
    }

    private func exactMatch(in phrase: Substring, entries: [Entry], count: Int, vocabularyOnly: Bool = false) -> Match? {
        let corePhrase = mode == .dictation
            ? phrase.trimmingCharacters(in: Self.boundaryPunctuation).lowercased()
            : tokenParts(for: phrase)?.core.lowercased()
        var exactMatch: Match?
        for entry in entries {
            if vocabularyOnly && entry.kind != .vocabulary { continue }
            guard entry.hasBoundaryPunctuation || entry.normalizedPhrase == corePhrase else { continue }
            guard let range = phrase.range(of: entry.normalizedPhrase, options: .caseInsensitive),
                  phrase[..<range.lowerBound].allSatisfy(isBoundaryPunctuation),
                  phrase[range.upperBound...].allSatisfy(isBoundaryPunctuation) else { continue }
            // Shortcuts come first. Among case variants of a vocabulary term,
            // prefer its existing literal spelling (e.g. distinct URL paths).
            if entry.matchingThreshold != nil && entry.alreadyPresent(at: phrase[range]) {
                return Match(text: String(phrase), consumed: count, entry: entry)
            }
            if exactMatch == nil {
                exactMatch = Match(text: phrase.replacingCharacters(in: range, with: entry.replacement), consumed: count, entry: entry)
                if entry.matchingThreshold == nil { return exactMatch }
            }
        }
        return exactMatch
    }

    private static func possessiveSuffix(of word: String) -> Substring? {
        let suffix = word.suffix(2)
        guard word.count > 2, suffix.lowercased() == "'s" || suffix.lowercased() == "’s" else { return nil }
        return suffix
    }

    private func withPossessive(_ base: Match, ending: Substring?, trailing: String) -> Match {
        var text = base.text
        if let ending {
            // Put the suffix on the final word, inside saved punctuation or whitespace.
            let end = text.lastIndex { !$0.isWhitespace && !isBoundaryPunctuation($0) }
            if let end {
                let insertion = text.index(after: end)
                if Self.possessiveSuffix(of: String(text[..<insertion])) == nil {
                    text.insert(contentsOf: ending, at: insertion)
                }
            }
        }
        return Match(text: text + trailing, consumed: base.consumed, entry: base.entry, possessive: ending != nil)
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

    private func tokenParts(for token: Substring) -> TokenParts? {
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

    private func isBoundaryPunctuation(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy { scalar in
            if scalar.isASCII { return Self.boundaryPunctuation.contains(scalar) }
            guard mode == .meetingVocabulary else { return false }
            let properties = scalar.properties
            return scalar == "…" || properties.isTerminalPunctuation || properties.isQuotationMark
                || properties.generalCategory == .openPunctuation || properties.generalCategory == .closePunctuation
        }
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
