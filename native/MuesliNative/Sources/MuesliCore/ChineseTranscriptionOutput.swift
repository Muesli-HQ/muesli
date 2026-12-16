import Foundation

/// An explicit output-script preference, separate from the language accepted by ASR models.
public enum ChineseTranscriptionOutput {
    public static let traditionalLanguageCode = "zh-TW"
    public static let whisperPrompt = "以下是普通話的句子。"
    private static let hanRunExpression = try? NSRegularExpression(pattern: #"[\p{Han}\p{Hiragana}\p{Katakana}\p{Hangul}]+"#)
    private static let kanaHangulExpression = try? NSRegularExpression(pattern: #"[\p{Hiragana}\p{Katakana}\p{Hangul}]"#)
    private static let singleHanExpression = try? NSRegularExpression(pattern: #"^\p{Han}$"#)
    // Avoid ICU contextually expanding this shared glyph into a Taiwan vocabulary variant.
    private static let ambiguousSharedScalars = Set("了".unicodeScalars)

    public static func isTraditional(_ language: String?) -> Bool {
        language?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == traditionalLanguageCode.lowercased()
    }

    public static func apply(_ text: String, language: String?) -> String {
        guard isTraditional(language), !text.isEmpty else { return text }
        // Preserve Japanese/Korean words without exempting separate Chinese phrases.
        guard let expression = hanRunExpression else { return text }
        var output = text
        for match in expression.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let range = Range(match.range, in: output) else { continue }
            let run = String(output[range])
            guard !containsKanaOrHangul(run) else { continue }
            output.replaceSubrange(range, with: convertHanRun(run))
        }
        return output
    }

    public static func joinsHanBoundary(previous: String, next: String) -> Bool {
        guard let previousScalar = previous.unicodeScalars.last,
              let nextScalar = next.unicodeScalars.first,
              let expression = singleHanExpression else {
            return false
        }
        func isHan(_ scalar: Unicode.Scalar) -> Bool {
            let value = String(scalar)
            let range = NSRange(value.startIndex..., in: value)
            return expression.firstMatch(in: value, range: range)?.range == range
        }
        return isHan(previousScalar) && isHan(nextScalar)
    }

    private static func transform(_ text: String, _ id: String) -> String {
        text.applyingTransform(StringTransform(id), reverse: false) ?? text
    }

    private static func convertHanRun(_ text: String) -> String {
        let source = Array(text.unicodeScalars)
        let simplified = transform(text, "Hant-Hans")
        let hans = Array(simplified.unicodeScalars)
        let hant = Array(transform(simplified, "Hans-Hant").unicodeScalars)
        guard hans.count == source.count, hant.count == source.count else {
            // ICU may expand a phrase. Preserve scalar alignment for timed text.
            return source.map { scalar in
                let glyph = String(scalar)
                guard !ambiguousSharedScalars.contains(scalar), transform(glyph, "Hant-Hans") == glyph else { return glyph }
                let converted = transform(glyph, "Hans-Hant")
                return converted.unicodeScalars.count == 1 ? converted : glyph
            }.joined()
        }
        // ICU also localizes vocabulary. Only convert a run containing a
        // Simplified glyph and keep any native Traditional characters intact.
        guard source.indices.contains(where: { index in
            let glyph = source[index]
            return glyph == hans[index] && glyph != hant[index] && !ambiguousSharedScalars.contains(glyph)
                && transform(String(glyph), "Hans-Hant") != String(glyph)
        }) else { return text }
        return String(String.UnicodeScalarView(source.indices.map { index in
            source[index] == hans[index] && !ambiguousSharedScalars.contains(source[index]) ? hant[index] : source[index]
        }))
    }

    private static func containsKanaOrHangul(_ text: String) -> Bool {
        guard let expression = kanaHangulExpression else { return true }
        let range = NSRange(text.startIndex..., in: text)
        return expression.firstMatch(in: text, range: range) != nil
    }
}
