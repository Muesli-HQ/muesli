import Foundation
import Testing
@testable import MuesliCore

@Suite("Custom word dictionary portability")
struct CustomWordDictionaryTests {
    @Test("old and new vocabulary entries use the same rule after export")
    func exactAndLegacyMatchingRoundTrip() throws {
        let old = try JSONDecoder().decode(CustomWord.self, from: Data(#"{"word":"Script"}"#.utf8))
        let entries = [old, CustomWord(word: "muesli", aliases: ["musli"])]
        let config = try JSONDecoder().decode([CustomWord].self, from: JSONEncoder().encode(entries))
        let portable = try CustomWordDictionaryCodec.decode(CustomWordDictionaryCodec.encode(config))
        #expect(portable.map(\.matchingThreshold) == [0.85, 0.85])
        #expect(CustomWordMatcher.apply(text: "scripts muslin musli", customWords: portable) == "Script muslin muesli")
    }

    @Test("new aliases round-trip alongside explicit shortcuts and empty replacements")
    func mixedDictionary() throws {
        let data = Data(#"{"custom_words":[{"word":"TypeScript","aliases":["type script","tea ess"]},{"kind":"shortcut","word":"my email","replacement":"person@example.org"},{"word":"omit","replacement":""}]}"#.utf8)
        let decoded = try CustomWordDictionaryCodec.decode(data)
        let portable = try CustomWordDictionaryCodec.decode(CustomWordDictionaryCodec.encode(decoded))
        let original = CustomWord(word: "TypeScript", aliases: ["old alias"])
        let imported = CustomWordDictionaryCodec.merge(portable, into: [original]).words
        #expect(imported[0].id == original.id)
        #expect(imported[0].aliases == ["type script", "tea ess"])
        #expect(imported.map(\.kind) == [.vocabulary, .shortcut, .shortcut])
        #expect(imported[1].aliases.isEmpty)
        #expect(imported[2].replacement == "")
        #expect(CustomWordMatcher.apply(text: "type script via my email", customWords: imported) == "TypeScript via person@example.org")
    }

    @Test func malformedOptionalAliasesDoNotDiscardOtherWords() throws {
        let data = Data(#"[{"word":"muesli","aliases":"musli"},{"word":"TypeScript","aliases":["type script"]}]"#.utf8)
        let words = try CustomWordDictionaryCodec.decode(data)
        #expect(words.map(\.word) == ["muesli", "TypeScript"])
        #expect(words.map(\.aliases) == [[], ["type script"]])
    }

    @Test func importPreservesShortcutFormatting() throws {
        let entry = CustomWord(word: "signature", replacement: "\tThanks,\n  Team\n", kind: .shortcut)
        let decoded = try CustomWordDictionaryCodec.decodeForImport(CustomWordDictionaryCodec.encode([entry]))
        let imported = CustomWordDictionaryCodec.merge(decoded, into: [CustomWord(word: "signature", replacement: "old", kind: .shortcut)])
        #expect(imported.words.first?.replacement == entry.replacement)
    }

    @Test("decodes a portable dictionary array")
    func decodesPortableArray() throws {
        let data = Data(
            #"[{"word":"museli","replacement":"muesli","matching_threshold":0.9}]"#.utf8
        )

        let words = try CustomWordDictionaryCodec.decode(data)

        #expect(words.count == 1)
        #expect(words[0].word == "muesli")
        #expect(words[0].aliases == ["museli"])
        #expect(words[0].targetWord == "muesli")
        #expect(words[0].kind == .vocabulary)
    }

    @Test("decodes the app config dictionary shape")
    func decodesConfigShape() throws {
        let data = Data(
            #"{"custom_words":[{"word":"kubernete","replacement":"Kubernetes"}],"other_config_key":true}"#.utf8
        )

        let words = try CustomWordDictionaryCodec.decode(data)

        #expect(words.map(\.targetWord) == ["Kubernetes"])
    }

    @Test("spelling pairs group by preferred word and explicit shortcuts have their own namespace")
    func legacyPairsAndExplicitShortcut() throws {
        let json = Data(#"[{"word":"newzly","replacement":"muesli"},{"word":"musley","replacement":"Muesli"},{"kind":"shortcut","word":"muesli","replacement":"my saved phrase"}]"#.utf8)
        let decoded = try CustomWordDictionaryCodec.decode(json)
        #expect(decoded.filter { $0.kind == .vocabulary }.map(\.aliases) == [["newzly", "musley"]])
        #expect(CustomWordMatcher.apply(text: "musley and muesli", customWords: decoded) == "muesli and my saved phrase")

        let saved = CustomWord(word: "muesli", matchingThreshold: 0.92, aliases: ["muselee"])
        let raw = try CustomWordDictionaryCodec.decodeForImport(json)
        let result = CustomWordDictionaryCodec.merge(raw, into: [saved])
        #expect(result.words[0].aliases == ["muselee", "newzly", "musley"])
        #expect(result.words[0].id == saved.id)
        #expect(result.words[0].matchingThreshold == 0.92)
        #expect(result.words[1].kind == .shortcut)
        #expect(CustomWordDictionaryCodec.merge(raw, into: result.words).words == result.words)
    }

    @Test("exports portable entries without app-specific IDs")
    func exportsPortableEntries() throws {
        let words = [
            CustomWord(word: "museli", replacement: "muesli", matchingThreshold: 0.9),
        ]

        let data = try CustomWordDictionaryCodec.encode(words)
        let json = String(decoding: data, as: UTF8.self)

        #expect(!json.contains("\"id\""))
        #expect(json.contains("\"matching_threshold\""))
        let decoded = try CustomWordDictionaryCodec.decode(data)
        #expect(decoded.count == 1)
        #expect(decoded[0].word == "muesli")
        #expect(decoded[0].aliases == ["museli"])
        #expect(decoded[0].matchingThreshold == words[0].matchingThreshold)
    }

    @Test("merges imported entries by normalized match word")
    func mergesEntries() {
        let existingID = UUID()
        let existing = CustomWord(
            id: existingID,
            word: "Muesli",
            replacement: "Muesli",
            matchingThreshold: 0.85
        )
        let imported = [
            CustomWord(word: " muesli ", replacement: "Muesli", matchingThreshold: 0.9),
            CustomWord(word: "kubernete", replacement: "Kubernetes"),
            CustomWord(word: "   ", replacement: "ignored"),
        ]

        let result = CustomWordDictionaryCodec.merge(imported, into: [existing])

        #expect(result.addedCount == 1)
        #expect(result.updatedCount == 1)
        #expect(result.skippedCount == 1)
        #expect(result.words.count == 2)
        #expect(result.words[0].id == existingID)
        #expect(result.words[0].word == "muesli")
        #expect(result.words[0].matchingThreshold == 0.9)
        #expect(result.words[1].targetWord == "Kubernetes")
    }

    @Test("new imported entries receive fresh IDs")
    func newEntriesDoNotReuseImportedIDs() {
        let importedID = UUID()
        let imported = [
            CustomWord(id: importedID, word: "kubernete", replacement: "Kubernetes"),
        ]

        let result = CustomWordDictionaryCodec.merge(imported, into: [])

        #expect(result.words.count == 1)
        #expect(result.words[0].id != importedID)
    }

    @Test("preserves explicit empty replacements through app import")
    func preservesExplicitEmptyReplacement() throws {
        let data = Data(
            #"[{"word":"delete","replacement":""}]"#.utf8
        )

        let imported = try CustomWordDictionaryCodec.decode(data)
        let result = CustomWordDictionaryCodec.merge(imported, into: [])

        #expect(imported[0].replacement == "")
        #expect(result.words[0].replacement == "")
        #expect(CustomWordMatcher.apply(text: "delete", customWords: result.words) == "")
    }

    @Test("an empty shortcut only removes its literal trigger")
    func emptyReplacementKeepsUnmatchedPossessive() {
        let words = [CustomWord(word: "delete", replacement: "")]
        #expect(CustomWordMatcher.apply(text: "delete's", customWords: words) == "delete's")
        #expect(CustomWordMatcher.apply(text: "delete\u{2019}s", customWords: words) == "delete\u{2019}s")
    }
}
