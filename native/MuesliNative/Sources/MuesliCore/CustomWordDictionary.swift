import Foundation

/// Portable import/export support for Muesli's personal dictionary.
///
/// The portable format is a JSON array of `{kind, word, aliases, replacement,
/// matching_threshold}` objects. The decoder also accepts an app `config.json`
/// object containing the same array under `custom_words`, which makes the
/// dictionary usable from both the app and `muesli-cli` without duplicating
/// format handling.
public enum CustomWordDictionaryCodec {
    public struct MergeResult: Equatable {
        public let words: [CustomWord]
        public let addedCount: Int
        public let updatedCount: Int
        public let skippedCount: Int

        public init(words: [CustomWord], addedCount: Int, updatedCount: Int, skippedCount: Int) {
            self.words = words
            self.addedCount = addedCount
            self.updatedCount = updatedCount
            self.skippedCount = skippedCount
        }
    }

    public enum Error: Swift.Error, Equatable, LocalizedError {
        case invalidFormat

        public var errorDescription: String? {
            "The file is not a valid muesli dictionary."
        }
    }

    /// Decodes either a portable dictionary array or an app `config.json`.
    public static func decode(_ data: Data) throws -> [CustomWord] {
        normalizeSpellingPairs(try decodeForImport(data))
    }

    /// Keep each original pair until import can attach its alias to the current vocabulary.
    public static func decodeForImport(_ data: Data) throws -> [CustomWord] {
        let decoder = JSONDecoder()
        if let words = try? decoder.decode([CustomWord].self, from: data) {
            return words
        }

        if let config = try? decoder.decode(ConfigShape.self, from: data) {
            return config.customWords
        }

        throw Error.invalidFormat
    }

    /// Preserve explicitly saved entries and attach legacy mishearings to their preferred word.
    public static func normalizeSpellingPairs(_ entries: [CustomWord]) -> [CustomWord] {
        var words = entries.filter { $0.spellingCorrection == nil }
        var indices = [String: Int]()
        for (i, word) in words.enumerated() where word.kind == .vocabulary {
            let key = normalizedWordKey(word.targetWord)
            if indices[key] == nil { indices[key] = i }
        }
        for correction in entries.compactMap(\.spellingCorrection) {
            let key = normalizedWordKey(correction.word)
            if let i = indices[key] {
                words[i].addAliases(correction.aliases)
            } else {
                indices[key] = words.count
                words.append(correction)
            }
        }
        return words
    }

    /// Encodes a portable dictionary array without app-specific IDs.
    public static func encode(_ words: [CustomWord]) throws -> Data {
        let portableWords = normalizeSpellingPairs(words).map(PortableCustomWord.init)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        var data = try encoder.encode(portableWords)
        data.append(Data("\n".utf8))
        return data
    }

    /// Merges imported entries into the current dictionary by normalized match
    /// word. Existing IDs are preserved when an entry is updated.
    public static func merge(_ imported: [CustomWord], into existing: [CustomWord]) -> MergeResult {
        var words = existing
        var indicesByWord: [EntryKey: Int] = [:]
        for (index, word) in words.enumerated() {
            let key = EntryKey(word)
            guard !key.word.isEmpty else { continue }
            indicesByWord[key] = index
        }

        var addedCount = 0
        var updatedCount = 0
        var skippedCount = 0

        // Apply full definitions first, then attach the spelling pairs from the same file.
        let ordered = imported.filter { $0.spellingCorrection == nil } + imported.filter { $0.spellingCorrection != nil }
        for rawWord in ordered {
            let correction = rawWord.spellingCorrection
            let importedWord = correction ?? rawWord
            let word = importedWord.word.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !word.isEmpty else {
                skippedCount += 1
                continue
            }

            var normalizedWord = CustomWord(
                word: word,
                replacement: importedWord.replacement?.trimmingCharacters(in: .whitespacesAndNewlines),
                matchingThreshold: importedWord.matchingThreshold,
                aliases: importedWord.aliases,
                kind: importedWord.kind
            )
            let key = EntryKey(normalizedWord)

            if let index = indicesByWord[key] {
                if let correction {
                    normalizedWord = words[index]
                    normalizedWord.addAliases(correction.aliases)
                }
                normalizedWord.id = words[index].id
                if words[index] == normalizedWord {
                    skippedCount += 1
                } else {
                    words[index] = normalizedWord
                    updatedCount += 1
                }
            } else {
                indicesByWord[key] = words.count
                // IDs in a backup may already belong to entries renamed since export.
                words.append(normalizedWord)
                addedCount += 1
            }
        }

        return MergeResult(
            words: words,
            addedCount: addedCount,
            updatedCount: updatedCount,
            skippedCount: skippedCount
        )
    }

    private struct EntryKey: Hashable {
        let kind: CustomWord.Kind
        let word: String

        init(_ entry: CustomWord) {
            kind = entry.kind
            word = normalizedWordKey(kind == .vocabulary ? entry.targetWord : entry.word)
        }
    }

    private struct ConfigShape: Decodable {
        let customWords: [CustomWord]

        enum CodingKeys: String, CodingKey {
            case customWords = "custom_words"
        }
    }

    private struct PortableCustomWord: Encodable {
        let entry: CustomWord

        func encode(to encoder: Encoder) throws {
            try entry.encode(to: encoder, includeID: false)
        }
    }

    public static func normalizedWordKey(_ word: String) -> String {
        word
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .lowercased()
    }
}
