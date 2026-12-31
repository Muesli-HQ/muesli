import Foundation
import MuesliCore

/// Removes filler words and verbal disfluencies from transcribed text.
/// Applied as post-processing after ASR, before custom word matching.
struct FillerWordFilter {

    /// Filler words to remove (matched case-insensitively as whole words).
    /// "er" is deliberately absent: it is the Norwegian/Danish verb "is" and must survive meeting cleanup.
    private static let fillers: Set<String> = [
        "uh", "um", "uh,", "um,", "uhh", "umm",
        "err", "ah", "ahh",
        "hmm", "hm", "mm", "mmm",
        "like,",   // "like" as filler only when followed by comma
        "you know,",
    ]

    /// Multi-word filler phrases to remove.
    private static let fillerPhrases: [(pattern: String, replacement: String)] = [
        ("you know,", ""),
        ("i mean,", ""),
        ("sort of", ""),
        ("kind of", ""),
    ]

    /// Complete ASR words carry their own speaker timing. Remove fillers from these
    /// records directly so repeated spellings cannot swap timestamps during cleanup.
    static func cleanMeetingWords(_ result: SpeechTranscriptionResult) -> SpeechTranscriptionResult {
        guard !result.segments.isEmpty, result.segments.allSatisfy({ $0.isCompleteWord && !$0.joinsPrevious }) else {
            return .init(text: apply(result.text), segments: result.segments, hasPartialLoss: result.hasPartialLoss)
        }
        // Mirror the artifact filter’s spacing for standalone punctuation while
        // keeping each displayed word anchored to its spoken onset.
        var words: [SpeechSegment] = []
        for segment in result.segments {
            if let first = segment.text.first, ",.;:!?".contains(first), let last = words.popLast() {
                words.append(.init(start: last.start, end: segment.end, text: last.text + segment.text, isCompleteWord: true))
            } else {
                words.append(segment)
            }
        }
        // Whole-transcript artifact filtering can remove a multi-word cue that
        // survives per-segment filtering. In that case only window timing is known.
        guard words.map(\.text).joined(separator: " ") == result.text else {
            return .init(text: apply(result.text), segments: [], hasPartialLoss: result.hasPartialLoss)
        }

        var retained: [SpeechSegment] = []
        var index = 0
        while index < words.count {
            let word = words[index]
            if index + 1 < words.count {
                let phrase = word.text.lowercased() + " " + words[index + 1].text.lowercased()
                if let match = fillerPhrases.first(where: {
                    phrase.hasPrefix($0.pattern) && phrase.dropFirst($0.pattern.count).allSatisfy(\.isPunctuation)
                }) {
                    // Punctuation attached to a removed phrase has no word onset.
                    // Keep it with the preceding retained word, if there is one.
                    let punctuation = String(phrase.dropFirst(match.pattern.count))
                    if !punctuation.isEmpty, let last = retained.popLast() {
                        retained.append(.init(start: last.start, end: last.end, text: last.text + punctuation, isCompleteWord: true))
                    }
                    index += 2
                    continue
                }
            }
            if !fillers.contains(word.text.lowercased()) {
                var display = word.text
                if retained.isEmpty, let first = display.first, first.isLowercase {
                    display = first.uppercased() + display.dropFirst()
                }
                retained.append(.init(start: word.start, end: word.end, text: display, isCompleteWord: true))
            }
            index += 1
        }
        return .init(text: retained.map(\.text).joined(separator: " "), segments: retained, hasPartialLoss: result.hasPartialLoss)
    }

    /// Remove filler words from transcribed text.
    static func apply(_ text: String, capitalizeSentenceStart: Bool = true) -> String {
        guard !text.isEmpty else { return text }

        var result = text

        // Phase 1: Remove multi-word filler phrases (case-insensitive)
        for phrase in fillerPhrases {
            let range = result.range(of: phrase.pattern, options: [.caseInsensitive])
            while let r = result.range(of: phrase.pattern, options: [.caseInsensitive]) {
                result.replaceSubrange(r, with: phrase.replacement)
            }
            let _ = range // suppress warning
        }

        // Phase 2: Remove single filler words
        let words = result.components(separatedBy: " ")
        let filtered = words.filter { word in
            !fillers.contains(word.lowercased())
        }

        result = filtered.joined(separator: " ")

        // Clean up: collapse multiple spaces, trim
        while result.contains("  ") {
            result = result.replacingOccurrences(of: "  ", with: " ")
        }
        result = result.trimmingCharacters(in: .whitespaces)

        // Fix capitalization after removal (re-capitalize sentence starts)
        if capitalizeSentenceStart, let first = result.first, first.isLowercase {
            result = result.prefix(1).uppercased() + result.dropFirst()
        }

        return result
    }
}
