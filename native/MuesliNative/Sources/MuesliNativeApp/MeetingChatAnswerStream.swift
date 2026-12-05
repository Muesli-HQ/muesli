import Foundation

/// Project only the top-level answer string from the structured output. Keep
/// partial escapes (including surrogate pairs) buffered until JSON can decode them.
struct MeetingChatAnswerStream {
    typealias Receiver = @MainActor @Sendable (String) async -> Void
    private var raw = Data()
    private var lastEmission: ContinuousClock.Instant?
    private var emittedText = ""
    private var oversized = false
    private static let header = try! NSRegularExpression(pattern:
        #"^\s*\{\s*(?:"status"\s*:\s*"(?:answered|conversation|external|insufficient_evidence)"\s*,\s*)?"markdown"\s*:\s*""#)

    mutating func append(_ delta: String, to receiver: Receiver?) async {
        guard let receiver, !oversized else { return }
        guard raw.count + delta.utf8.count <= 64_000 else {
            oversized = true
            await receiver("")
            return
        }
        raw.append(contentsOf: delta.utf8)
        let now = ContinuousClock.now
        if let lastEmission, now - lastEmission < .milliseconds(80) { return }
        lastEmission = now
        await flush(to: receiver)
    }

    mutating func flush(to receiver: Receiver?) async {
        guard let receiver, !oversized,
              let text = Self.markdown(in: String(decoding: raw, as: UTF8.self)),
              !text.isEmpty, text != emittedText else { return }
        emittedText = text
        await receiver(text)
    }

    static func markdown(in raw: String) -> String? {
        let range = NSRange(raw.startIndex..., in: raw)
        guard let match = header.firstMatch(in: raw, range: range),
              let prefix = Range(match.range, in: raw) else { return nil }
        let bytes = Array(raw[prefix.upperBound...].utf8)
        var end = 0
        while end < bytes.count {
            if bytes[end] == 34 { break }
            if bytes[end] == 92 {
                guard end + 1 < bytes.count else { break }
                if bytes[end + 1] == 117 {
                    guard end + 6 <= bytes.count else { break }
                    let digits = String(decoding: bytes[end + 2..<end + 6], as: UTF8.self)
                    guard let value = UInt16(digits, radix: 16) else { return nil }
                    if (0xD800...0xDBFF).contains(value) {
                        guard end + 12 <= bytes.count else { break }
                        end += 6
                    }
                    end += 6
                } else { end += 2 }
            } else { end += 1 }
        }
        let literal = Data([34]) + bytes.prefix(end) + Data([34])
        return try? JSONDecoder().decode(String.self, from: literal)
    }
}
