import Foundation

public enum TinyASRError: Error, LocalizedError, Sendable, Equatable {
    case loadFailed(String)
    case sessionCreationFailed(String)
    case fileCreationFailed(String)
    case invalidState(String)
    case gzipFailed(String)

    public var errorDescription: String? {
        switch self {
        case .loadFailed(let reason):
            "TinyASR failed to load model: \(reason)"
        case .sessionCreationFailed(let reason):
            "TinyASR failed to start streaming session: \(reason)"
        case .fileCreationFailed(let reason):
            "TinyASR failed to start transcription: \(reason)"
        case .invalidState(let reason):
            reason
        case .gzipFailed(let reason):
            "Failed to unpack TinyASR model file: \(reason)"
        }
    }
}

public struct TinyASRWord: Codable, Equatable, Sendable {
    public let text: String
    public let start: Double
    public let end: Double
    public let join: Bool

    public init(text: String, start: Double, end: Double, join: Bool = false) {
        self.text = text
        self.start = start
        self.end = end
        self.join = join
    }

    private enum CodingKeys: String, CodingKey {
        case text, start, end, join
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        text = try container.decode(String.self, forKey: .text)
        start = try container.decode(Double.self, forKey: .start)
        end = try container.decode(Double.self, forKey: .end)
        join = try container.decodeIfPresent(Bool.self, forKey: .join) ?? false
    }
}

public enum TinyASREvent: Equatable, Sendable {
    case commit([TinyASRWord])
    case replace([TinyASRWord])
    case partial(open: [TinyASRWord], tail: [TinyASRWord])
    case eou(at: Double, probability: Double)
}

public struct TinyASRContext: Equatable, Sendable {
    public var title: String?
    public var description: String?
    public var caption: String?
    public var score: Float

    public init(
        title: String? = nil,
        description: String? = nil,
        caption: String? = nil,
        score: Float = 0
    ) {
        self.title = title
        self.description = description
        self.caption = caption
        self.score = score
    }

    public var isEmpty: Bool {
        let values = [title, description, caption]
        return values.allSatisfy { ($0?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) }
    }
}

public struct TinyASRTranscription: Equatable, Sendable {
    public let text: String
    public let words: [TinyASRWord]
    public let language: String

    public init(text: String, words: [TinyASRWord], language: String) {
        self.text = text
        self.words = words
        self.language = language
    }
}

public struct TinyASRLanguageDetection: Equatable, Sendable {
    public let code: String
    public let probability: Float
    public let didDetectSpeech: Bool

    public init(code: String, probability: Float, didDetectSpeech: Bool) {
        self.code = code
        self.probability = probability
        self.didDetectSpeech = didDetectSpeech
    }
}

public struct TinyASRStreamingUpdate: Equatable, Sendable {
    public let text: String
    public let committedWords: [TinyASRWord]
    public let openWords: [TinyASRWord]
    public let tailWords: [TinyASRWord]
    public let events: [TinyASREvent]
    public let language: String

    public init(
        text: String,
        committedWords: [TinyASRWord],
        openWords: [TinyASRWord],
        tailWords: [TinyASRWord],
        events: [TinyASREvent],
        language: String
    ) {
        self.text = text
        self.committedWords = committedWords
        self.openWords = openWords
        self.tailWords = tailWords
        self.events = events
        self.language = language
    }
}

public enum TinyASRTextFormatting {
    /// Formats TinyASR word tokens honoring `join` (for CJK characters, Khmer syllables,
    /// and paragraph markers) without inserting stray spaces after line breaks.
    public static func format(_ words: [TinyASRWord]) -> String {
        var result = ""
        for word in words {
            if word.text == "\n" || word.text == "\n\n" {
                result.append(word.text)
                continue
            }
            if !result.isEmpty && !word.join && !result.hasSuffix("\n") {
                result.append(" ")
            }
            result.append(word.text)
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func parseEvents(json: String) -> [TinyASREvent] {
        guard let data = json.data(using: .utf8),
              let rawEvents = try? JSONDecoder().decode([RawEvent].self, from: data)
        else { return [] }
        return rawEvents.compactMap { raw in
            switch raw.type {
            case "commit":
                return .commit(raw.words ?? [])
            case "replace":
                return .replace(raw.words ?? [])
            case "partial":
                return .partial(open: raw.open ?? [], tail: raw.tail ?? [])
            case "eou":
                return .eou(at: raw.at ?? 0, probability: raw.p ?? 0)
            default:
                return nil
            }
        }
    }

    public static func parseWords(json: String) -> [TinyASRWord] {
        guard let data = json.data(using: .utf8),
              let words = try? JSONDecoder().decode([TinyASRWord].self, from: data)
        else { return [] }
        return words
    }

    private struct RawEvent: Decodable {
        let type: String
        let words: [TinyASRWord]?
        let open: [TinyASRWord]?
        let tail: [TinyASRWord]?
        let at: Double?
        let p: Double?
    }
}
