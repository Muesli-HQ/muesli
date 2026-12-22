import Foundation
import MuesliCore

/// Deterministic per-chunk cleanup pipeline for append-only canvas targets
/// (Google Docs, Sheets, Slides) where earlier emitted text cannot be selected
/// and rewritten. Full LLM cleanup still runs on stop for History.
struct BufferedAppendOnlyTextPipeline {
    let customWords: [CustomWord]
    let applyFillerFilter: Bool
    let chineseOutputLanguage: String?

    private(set) var consumedRawCommitted = ""
    private(set) var emittedText = ""

    init(
        customWords: [CustomWord] = [],
        applyFillerFilter: Bool = false,
        chineseOutputLanguage: String? = nil
    ) {
        self.customWords = customWords
        self.applyFillerFilter = applyFillerFilter
        self.chineseOutputLanguage = chineseOutputLanguage
    }

    mutating func advance(committedText: String) -> String {
        let clean = TranscriptionEngineArtifactsFilter.applyToCommittedText(committedText)
        let rawDelta = nextSuffix(from: clean)
        guard !rawDelta.isEmpty else { return emittedText }
        let transformed = transformDelta(rawDelta)
        if !transformed.isEmpty {
            emittedText += transformed
        }
        consumedRawCommitted = clean
        return emittedText
    }

    mutating func finalizeCanvasText(rawFinalTranscript: String) -> String {
        let clean: String
        if rawFinalTranscript.contains("\n") || rawFinalTranscript.contains("\r") {
            clean = TranscriptionEngineArtifactsFilter.applyPreservingLayout(
                TranscriptionEngineArtifactsFilter.cleanRecognitionArtifacts(rawFinalTranscript)
            ).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            clean = TranscriptionEngineArtifactsFilter.apply(rawFinalTranscript)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let rawDelta = nextSuffix(from: clean)
        if !rawDelta.isEmpty {
            let transformed = transformDelta(rawDelta)
            if !transformed.isEmpty {
                emittedText += transformed
            }
            consumedRawCommitted = clean
        }
        return emittedText
    }

    private struct WordToken {
        let normalized: String
        let range: Range<String.Index>
    }

    private static func wordTokens(in text: String) -> [WordToken] {
        var tokens: [WordToken] = []
        var index = text.startIndex
        while index < text.endIndex {
            while index < text.endIndex, !text[index].isLetter && !text[index].isNumber {
                index = text.index(after: index)
            }
            guard index < text.endIndex else { break }
            let start = index
            var normalized = ""
            while index < text.endIndex, text[index].isLetter || text[index].isNumber {
                normalized.append(text[index].lowercased())
                index = text.index(after: index)
            }
            tokens.append(WordToken(normalized: normalized, range: start..<index))
        }
        return tokens
    }

    private static func alphanumericUnits(in text: String) -> [WordToken] {
        var units: [WordToken] = []
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(after: index)
            if text[index].isLetter || text[index].isNumber {
                units.append(WordToken(normalized: text[index].lowercased(), range: index..<next))
            }
            index = next
        }
        return units
    }

    private func nextSuffix(from clean: String) -> String {
        guard !clean.isEmpty else { return "" }
        if consumedRawCommitted.isEmpty { return clean }
        if clean.utf16.starts(with: consumedRawCommitted.utf16) {
            let start = clean.utf16.index(clean.utf16.startIndex, offsetBy: consumedRawCommitted.utf16.count)
            return String(decoding: clean.utf16[start...], as: UTF16.self)
        }
        let consumedTokens = Self.wordTokens(in: consumedRawCommitted)
        guard !consumedTokens.isEmpty else { return "" }
        let cleanTokens = Self.wordTokens(in: clean)
        func suffixAfter(tokenIndex endIdx: Int) -> String {
            let consumedTrailing = String(consumedRawCommitted[consumedTokens.last!.range.upperBound...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if endIdx >= cleanTokens.count {
                let trailing = String(clean[cleanTokens[endIdx - 1].range.upperBound...])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trailing.isEmpty else { return "" }
                return consumedTrailing.isEmpty ? trailing : ""
            }
            let gap = String(clean[cleanTokens[endIdx - 1].range.upperBound..<cleanTokens[endIdx].range.lowerBound])
            let tail = String(clean[cleanTokens[endIdx].range.lowerBound...])
            let gapPunctuation = gap.trimmingCharacters(in: .whitespacesAndNewlines)
            if !gapPunctuation.isEmpty && consumedTrailing.isEmpty {
                return gap + tail
            }
            let gapNewlines = String(gap.filter { $0 == "\n" })
            if !gapNewlines.isEmpty {
                return gapNewlines + tail
            }
            return gap.contains(where: \.isWhitespace) ? " " + tail : tail
        }
        if cleanTokens.count >= consumedTokens.count,
           (0..<consumedTokens.count).allSatisfy({ cleanTokens[$0].normalized == consumedTokens[$0].normalized }) {
            return suffixAfter(tokenIndex: consumedTokens.count)
        }
        let anchorLen = min(3, consumedTokens.count)
        if anchorLen >= 2 || consumedTokens.count == 1, cleanTokens.count >= anchorLen {
            let anchor = consumedTokens.suffix(anchorLen).map(\.normalized)
            let minEnd = max(anchorLen, consumedTokens.count - 2)
            let firstStart = max(0, minEnd - anchorLen)
            let lastStart = cleanTokens.count - anchorLen
            if firstStart <= lastStart {
                for matchStart in firstStart...lastStart {
                    if (0..<anchorLen).allSatisfy({ cleanTokens[matchStart + $0].normalized == anchor[$0] }) {
                        return suffixAfter(tokenIndex: matchStart + anchorLen)
                    }
                }
            }
        }
        // Fallback for unspaced scripts (e.g. CJK) where newly inserted
        // punctuation splits a previously single token.
        let consumedUnits = Self.alphanumericUnits(in: consumedRawCommitted)
        if !consumedUnits.isEmpty {
            let cleanUnits = Self.alphanumericUnits(in: clean)
            if cleanUnits.count >= consumedUnits.count,
               (0..<consumedUnits.count).allSatisfy({ cleanUnits[$0].normalized == consumedUnits[$0].normalized }) {
                let consumedTrailing = String(consumedRawCommitted[consumedUnits.last!.range.upperBound...])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if consumedUnits.count == cleanUnits.count {
                    let trailing = String(clean[cleanUnits.last!.range.upperBound...])
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trailing.isEmpty else { return "" }
                    return consumedTrailing.isEmpty ? trailing : ""
                }
                let lastMatchedEnd = cleanUnits[consumedUnits.count - 1].range.upperBound
                let nextUnitStart = cleanUnits[consumedUnits.count].range.lowerBound
                let gap = String(clean[lastMatchedEnd..<nextUnitStart])
                let tail = String(clean[nextUnitStart...])
                let gapPunctuation = gap.trimmingCharacters(in: .whitespacesAndNewlines)
                if !gapPunctuation.isEmpty && consumedTrailing.isEmpty {
                    return gap + tail
                }
                let gapNewlines = String(gap.filter { $0 == "\n" })
                if !gapNewlines.isEmpty {
                    return gapNewlines + tail
                }
                return gap.contains(where: \.isWhitespace) ? " " + tail : tail
            }
        }
        return ""
    }

    private func transformDelta(_ rawDelta: String) -> String {
        let leadingWhitespace = rawDelta.prefix(while: \.isWhitespace)
        let leadingNewlines = String(leadingWhitespace.filter { $0 == "\n" })
        let hadLeadingWhitespace = !leadingWhitespace.isEmpty
        let bodySource = rawDelta.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bodySource.isEmpty else { return "" }
        let trimmedEmitted = emittedText.trimmingCharacters(in: .whitespacesAndNewlines)
        let startsSentence = !leadingNewlines.isEmpty
            || trimmedEmitted.isEmpty
            || trimmedEmitted.last.map { ".!?".contains($0) } == true
        var body = applyFillerFilter
            ? FillerWordFilter.apply(bodySource, capitalizeSentenceStart: startsSentence)
            : bodySource
        body = CustomWordMatcher.apply(text: body, customWords: customWords)
        body = ChineseTranscriptionOutput.apply(body, language: chineseOutputLanguage)
        body = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return "" }
        if !leadingNewlines.isEmpty && !emittedText.isEmpty {
            return leadingNewlines + body
        }
        let needsSpace = hadLeadingWhitespace
            && !emittedText.isEmpty
            && emittedText.last?.isWhitespace != true
        return needsSpace ? " " + body : body
    }
}

@MainActor
final class BufferedAppendOnlyTextPipelineBox {
    private var pipeline: BufferedAppendOnlyTextPipeline

    init(_ pipeline: BufferedAppendOnlyTextPipeline) {
        self.pipeline = pipeline
    }

    func advance(committedText: String) -> String {
        pipeline.advance(committedText: committedText)
    }

    func finalizeCanvasText(rawFinalTranscript: String) -> String {
        pipeline.finalizeCanvasText(rawFinalTranscript: rawFinalTranscript)
    }
}

/// A slow editor must not replay an unbounded queue of obsolete hypotheses.
/// Finish closes admission and drops pending previews; an already-started write
/// is allowed to finish its readback before the target's final replacement.
@MainActor
final class BufferedDictationPreviewDelivery {
    private let deliver: (BufferedTranscriptionUpdate) async -> Bool
    private let onResult: (BufferedTranscriptionUpdate, Bool) -> Void
    private let transformCommitted: (String) -> String
    private var pending: BufferedTranscriptionUpdate?
    private var latestRevision: UInt64 = 0
    private var worker: Task<Void, Never>?
    private var closed = false

    init(
        deliver: @escaping (BufferedTranscriptionUpdate) async -> Bool,
        onResult: @escaping (BufferedTranscriptionUpdate, Bool) -> Void = { _, _ in },
        transformCommitted: @escaping (String) -> String = TranscriptionEngineArtifactsFilter.applyToCommittedText
    ) {
        self.deliver = deliver
        self.onResult = onResult
        self.transformCommitted = transformCommitted
    }

    func offer(_ update: BufferedTranscriptionUpdate) {
        guard !closed, update.revision > latestRevision else { return }
        latestRevision = update.revision
        // Recognition retains its hypothesis for agreement/alignment, but the
        // destination only receives committed groups. Never revise a visible
        // draft while the user is speaking; final cleanup is a separate write.
        pending = BufferedTranscriptionUpdate(committedText: transformCommitted(update.committedText),
                                              tail: "", revision: update.revision)
        guard worker == nil else { return }
        worker = Task { @MainActor in
            while !closed, let update = pending {
                pending = nil
                let accepted = await deliver(update)
                onResult(update, accepted)
                if !accepted { close() }
            }
            worker = nil
        }
    }

    func close() {
        closed = true
        pending = nil
    }

    func waitUntilIdle() async {
        await worker?.value
    }
}
