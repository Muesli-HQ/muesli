import Testing
import Foundation
@testable import MuesliCore

@Suite("Jaro-Winkler Similarity")
struct JaroWinklerTests {

    @Test("identical strings return 1.0")
    func identical() {
        #expect(CustomWordMatcher.jaroWinklerSimilarity("hello", "hello") == 1.0)
    }

    @Test("completely different strings return low score")
    func different() {
        let score = CustomWordMatcher.jaroWinklerSimilarity("abc", "xyz")
        #expect(score < 0.5)
    }

    @Test("similar strings score high")
    func similar() {
        let score = CustomWordMatcher.jaroWinklerSimilarity("pranav", "pranab")
        #expect(score > 0.85)
    }

    @Test("empty strings")
    func empty() {
        #expect(CustomWordMatcher.jaroWinklerSimilarity("", "") == 1.0)
        #expect(CustomWordMatcher.jaroWinklerSimilarity("hello", "") == 0.0)
        #expect(CustomWordMatcher.jaroWinklerSimilarity("", "hello") == 0.0)
    }

    @Test("single character strings don't crash")
    func singleChar() {
        let score = CustomWordMatcher.jaroWinklerSimilarity("a", "b")
        #expect(score >= 0 && score <= 1)
        let score2 = CustomWordMatcher.jaroWinklerSimilarity("a", "a")
        #expect(score2 == 1.0)
        let score3 = CustomWordMatcher.jaroWinklerSimilarity("I", "muesli")
        #expect(score3 >= 0 && score3 <= 1)
    }

    @Test("short vs long strings don't crash")
    func shortVsLong() {
        let score = CustomWordMatcher.jaroWinklerSimilarity("a", "abcdefghij")
        #expect(score >= 0 && score <= 1)
    }

    @Test("common prefix boosts score")
    func prefixBoost() {
        let withPrefix = CustomWordMatcher.jaroWinklerSimilarity("muesli", "muesly")
        let noPrefix = CustomWordMatcher.jaroWinklerSimilarity("xuesli", "muesly")
        #expect(withPrefix > noPrefix)
    }
}

@Suite("Custom Word Matcher")
struct CustomWordMatcherApplyTests {

    @Test("exact match replaces word")
    func exactMatch() {
        let words = [CustomWord(word: "museli", replacement: "muesli")]
        let result = CustomWordMatcher.apply(text: "I love museli", customWords: words)
        #expect(result == "I love muesli")
    }

    @Test("case-insensitive exact match")
    func caseInsensitive() {
        let words = [CustomWord(word: "Pranav", replacement: "Pranav")]
        let result = CustomWordMatcher.apply(text: "hello pranav", customWords: words)
        #expect(result == "hello Pranav")
    }

    @Test("preserves punctuation")
    func preservesPunctuation() {
        let words = [CustomWord(word: "museli", replacement: "muesli")]
        let result = CustomWordMatcher.apply(text: "I love museli!", customWords: words)
        #expect(result == "I love muesli!")
    }

    @Test("fuzzy match replaces similar word")
    func fuzzyMatch() {
        let words = [CustomWord(word: "kubernetes", replacement: "Kubernetes", matchingThreshold: 0.85)]
        let result = CustomWordMatcher.apply(text: "deploy to kubernete", customWords: words)
        // "kubernete" vs "kubernetes" should be > 0.85 Jaro-Winkler
        #expect(result == "deploy to Kubernetes")
    }

    @Test("no match leaves word unchanged")
    func noMatch() {
        let words = [CustomWord(word: "muesli", replacement: "Muesli")]
        let result = CustomWordMatcher.apply(text: "hello world", customWords: words)
        #expect(result == "hello world")
    }

    @Test("empty text returns empty")
    func emptyText() {
        let words = [CustomWord(word: "test", replacement: "Test")]
        #expect(CustomWordMatcher.apply(text: "", customWords: words) == "")
    }

    @Test("empty custom words returns original")
    func emptyWords() {
        #expect(CustomWordMatcher.apply(text: "hello", customWords: []) == "hello")
    }

    @Test("word with no replacement uses word itself")
    func noReplacement() {
        let words = [CustomWord(word: "muesli", replacement: nil, matchingThreshold: 0.85)]
        let result = CustomWordMatcher.apply(text: "I love museli", customWords: words)
        // "museli" fuzzy matches "muesli", replacement is nil so uses word "muesli"
        #expect(result == "I love muesli")
    }

    @Test("per-word lower threshold allows aggressive fuzzy correction")
    func lowerThresholdAllowsCorrection() {
        let words = [CustomWord(word: "Caivex", replacement: "Caivex", matchingThreshold: 0.70)]
        let result = CustomWordMatcher.apply(text: "talk to Kvex tomorrow", customWords: words)
        #expect(result == "talk to Caivex tomorrow")
    }

    @Test("higher threshold blocks over-eager fuzzy correction")
    func higherThresholdPreventsCorrection() {
        let words = [CustomWord(word: "Caivex", replacement: "Caivex", matchingThreshold: 0.92)]
        let result = CustomWordMatcher.apply(text: "talk to Kvex tomorrow", customWords: words)
        #expect(result == "talk to Kvex tomorrow")
    }

    @Test("multi-word exact match replaces the full phrase")
    func multiWordExactMatch() {
        let words = [CustomWord(word: "open telemetry", replacement: "OpenTelemetry", matchingThreshold: 0.85)]
        let result = CustomWordMatcher.apply(text: "ship open telemetry traces", customWords: words)
        #expect(result == "ship OpenTelemetry traces")
    }

    @Test("multi-word fuzzy match replaces only same-length phrase windows")
    func multiWordFuzzyMatch() {
        let words = [CustomWord(word: "open telemetry", replacement: "Open Telemetry", matchingThreshold: 0.85)]
        let result = CustomWordMatcher.apply(text: "ship open telemtry traces", customWords: words)
        #expect(result == "ship Open Telemetry traces")
    }

    @Test("multi-word entries do not partial-match shorter utterances")
    func multiWordDoesNotPartialMatchShorterUtterance() {
        let words = [CustomWord(word: "new york city", matchingThreshold: 0.85)]
        let result = CustomWordMatcher.apply(text: "book new york", customWords: words)
        #expect(result == "book new york")
    }

    @Test("multi-word fuzzy match requires each token to match")
    func multiWordFuzzyMatchRequiresEachTokenToMatch() {
        let words = [CustomWord(word: "new york city", matchingThreshold: 0.85)]
        let result = CustomWordMatcher.apply(text: "book new york flights", customWords: words)
        #expect(result == "book new york flights")
    }

    @Test("three-word exact match replaces the full phrase")
    func threeWordExactMatch() {
        let words = [CustomWord(word: "new york city", replacement: "NYC", matchingThreshold: 0.85)]
        let result = CustomWordMatcher.apply(text: "book new york city flights", customWords: words)
        #expect(result == "book NYC flights")
    }

    @Test("longest phrase match wins before shorter word match")
    func longestPhraseWinsBeforeShorterWord() {
        let words = [
            CustomWord(word: "open", replacement: "Open"),
            CustomWord(word: "open telemetry", replacement: "OpenTelemetry", matchingThreshold: 0.85),
        ]
        let result = CustomWordMatcher.apply(text: "open telemetry helps open systems", customWords: words)
        #expect(result == "OpenTelemetry helps Open systems")
    }

    @Test("multi-word phrase replacement preserves trailing punctuation")
    func multiWordPreservesTrailingPunctuation() {
        let words = [CustomWord(word: "open telemetry", replacement: "OpenTelemetry", matchingThreshold: 0.85)]
        let result = CustomWordMatcher.apply(text: "try open telemetry, please", customWords: words)
        #expect(result == "try OpenTelemetry, please")
    }

    @Test("multi-word phrase replacement does not drop internal punctuation")
    func multiWordDoesNotDropInternalPunctuation() {
        let words = [CustomWord(word: "open telemetry", replacement: "OpenTelemetry", matchingThreshold: 0.85)]
        let result = CustomWordMatcher.apply(text: "try open, telemetry now", customWords: words)
        #expect(result == "try open, telemetry now")
    }

    @Test("a shared prefix cannot expand an ordinary word into a much longer term",
          arguments: [0.70, 0.85])
    func rejectsPartialWords(threshold: Double) {
        let words = [CustomWord(word: "TypeScript", replacement: nil, matchingThreshold: threshold)]
        let text = "type, typed, and types: the function returns two types"
        #expect(CustomWordMatcher.apply(text: text, customWords: words) == text)
    }

    @Test("whole-word coverage applies to every word of a phrase")
    func rejectsPartialPhraseToken() {
        let words = [CustomWord(word: "typescript compiler", matchingThreshold: 0.85)]
        #expect(CustomWordMatcher.apply(text: "typscrpt compiler", customWords: words) == "typescript compiler")
        #expect(CustomWordMatcher.apply(text: "types compiler", customWords: words) == "types compiler")
    }

    @Test("a close misspelling and an explicit phrase alias still resolve")
    func correctsWholeTermAndPhraseAlias() {
        let words = [
            CustomWord(word: "TypeScript", replacement: nil, matchingThreshold: 0.85),
            CustomWord(word: "type script", replacement: "TypeScript"),
        ]
        let result = CustomWordMatcher.apply(text: "typscrpt, type script, and two types", customWords: words)
        #expect(result == "TypeScript, TypeScript, and two types")
    }

    @Test("vocabulary words correct close spellings and explicit aliases")
    func preferredWordAndAliases() {
        let words = [CustomWord(word: "TypeScript", aliases: ["type script", "tea ess"])]
        let text = "typscrpt, typescript, TYPE SCRIPT, tea ess, and types"
        #expect(CustomWordMatcher.apply(text: text, customWords: words) == "TypeScript, TypeScript, TypeScript, TypeScript, and types")
        #expect(CustomWordMatcher.apply(text: "type, script and tea less", customWords: words) == "type, script and tea less")
    }

    @Test("vocabulary corrects a one-letter omission and preserves similar ordinary words")
    func exactDictionary() {
        let entries = [CustomWord(word: "muesli"), CustomWord(word: "my email", replacement: "person@example.org", kind: .shortcut)]
        let text = "Musli, music, muslin, mussel, my emails, and my email"
        #expect(CustomWordMatcher.apply(text: text, customWords: entries) == "muesli, music, muslin, mussel, my emails, and person@example.org")
    }

    @Test("a shortcut stays literal across export even when its output is the same spelling")
    func verbatimShortcut() throws {
        let word = CustomWord(word: "Script", replacement: "Script", kind: .shortcut)
        let entries = try CustomWordDictionaryCodec.decode(CustomWordDictionaryCodec.encode([word]))
        #expect(CustomWordMatcher.apply(text: "run scripts or SCRIPT.", customWords: entries) == "run scripts or Script.")
    }

    @Test("punctuation inside a shortcut belongs to its trigger")
    func literalPunctuation() {
        let entries = [CustomWord(word: "ready, set", replacement: "go", kind: .shortcut)]
        #expect(CustomWordMatcher.apply(text: "ready set; ready, set!", customWords: entries) == "ready set; go!")
    }

    @Test func formattedPreferredValueIsAppliedOnce() {
        let formatted = "  Best regards\n"
        let words = [CustomWord(word: "signature", replacement: formatted)]
        #expect(CustomWordMatcher.apply(text: "signature", customWords: words) == formatted)
        #expect(CustomWordMatcher.apply(text: "Best regards", customWords: words) == formatted)
        let paragraph = "Intro.\n" + formatted + "Footer."
        #expect(CustomWordMatcher.apply(text: paragraph, customWords: words) == paragraph)
        #expect(CustomWordMatcher.apply(text: formatted, customWords: words) == formatted)
    }

    @Test("shortcuts and aliases preserve surrounding paragraph breaks and tabs")
    func formattedTranscriptBoundaries() {
        let entries = [CustomWord(word: "my email", replacement: "user@example.org", kind: .shortcut),
                       CustomWord(word: "TypeScript", aliases: ["type script"])]
        let input = "\tUse my email.\n\nThanks!\r\ntype script\tmy email\nmy\nemail"
        let expected = "\tUse user@example.org.\n\nThanks!\r\nTypeScript\tuser@example.org\nmy\nemail"
        #expect(CustomWordMatcher.apply(text: input, customWords: entries) == expected)
    }

    @Test("an existing shortcut takes precedence over an identical alias")
    func explicitShortcutWins() {
        let words = [
            CustomWord(word: "Mail", aliases: ["my email"]),
            CustomWord(word: "my email", replacement: "person@example.org", kind: .shortcut),
        ]
        #expect(CustomWordMatcher.apply(text: "use my email.", customWords: words) == "use person@example.org.")
    }

    @Test("a preferred word wins a tie with an alternate shortcut phrase")
    func preferredWordWinsOverShortcutAlias() {
        let word = CustomWord(word: "Mail")
        let shortcut = CustomWord(word: "my email", replacement: "person@example.org",
                                  aliases: ["mail", "email address"], kind: .shortcut)
        for entries in [[word, shortcut], [shortcut, word]] {
            #expect(CustomWordMatcher.apply(text: "mail, my email, email address.", customWords: entries)
                    == "Mail, person@example.org, person@example.org.")
        }
    }
}
