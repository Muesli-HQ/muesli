import Foundation
import MuesliCore
import TinyASR

protocol TinyASRIncrementalSession: AnyObject, Sendable {
    var isLanguageLocked: Bool { get }
    func push(_ samples: [Float]) -> TinyASRStreamingUpdate
    func finish() -> TinyASRTranscription
}

extension TinyASRStreamingSession: TinyASRIncrementalSession {}

/// Drives TinyASR's native incremental `tinyasr_session` in 320 ms chunks (5,120 samples
/// at 16 kHz) with progressive local-agreement word promotion so live editors receive
/// smooth word-by-word updates without waiting for sentence boundaries.
final class TinyASRNativeStreamingSession: LiveTranscriptionSession, @unchecked Sendable {
    /// Native TinyASR streaming step size (320 ms at 16 kHz).
    static let chunkSamples = 5_120
    /// Upper backlog limit (45 s at 16 kHz) matching `BufferedTranscriptionSession`.
    static let maximumBufferedSamples = 720_000
    /// Agreement timestamp tolerance between consecutive `openWords` re-decodes (seconds).
    private static let agreementTimestampTolerance = 0.35
    /// Alignment timestamp tolerance when matching already-published word anchors (seconds).
    private static let anchorTimestampTolerance = 0.5
    /// Minimum audio elapsed since an `openWords` snapshot changed before maturity promotes it.
    private static let maturityHoldSamples = 12_800 // 0.8 s at 16 kHz
    private static let maturityRightMarginSeconds = 0.8
    private static let maturityLastWordMarginSeconds = 1.2

    private let lock = NSLock()
    private let openSession: @Sendable () async throws -> any TinyASRIncrementalSession
    private let onUpdate: @Sendable (BufferedTranscriptionUpdate) -> Void
    private let onFailure: @Sendable (Error) -> Void
    private let onDiagnostic: @Sendable (String) -> Void

    private struct State {
        var streamSession: (any TinyASRIncrementalSession)?
        var pendingSamples: [Float] = []
        var receivedSamples = 0
        var decodedThroughSample = 0
        var decodeCount = 0
        var revision: UInt64 = 0
        var lastPublishedCommitted = ""
        var lastPublishedTail = ""
        var publishedWords: [TinyASRWord] = []
        var previousOpenSnapshot: [TinyASRWord] = []
        var previousOpenObservedAtSample = 0
        var committedWordCount = 0
        var agreedWordCount = 0
        var finalText: String?
        var finishing = false
        var running = false
        var closed = false
        /// Structural failures that prevent reusing the final transcript.
        var reuseTerminalReason: BufferedTranscriptionSession.ReuseFallbackReason?
        /// Non-blocking telemetry (e.g. `tinypar` inserting paragraph breaks at finish).
        var reuseQualityConcern: BufferedTranscriptionSession.ReuseFallbackReason?
        var task: Task<Void, Never>?
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private var state = State()

    init(
        openSession: @escaping @Sendable () async throws -> any TinyASRIncrementalSession,
        onUpdate: @escaping @Sendable (BufferedTranscriptionUpdate) -> Void,
        onFailure: @escaping @Sendable (Error) -> Void,
        onDiagnostic: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.openSession = openSession
        self.onUpdate = onUpdate
        self.onFailure = onFailure
        self.onDiagnostic = onDiagnostic
    }

    var knownReuseFallbackReason: BufferedTranscriptionSession.ReuseFallbackReason? {
        synchronized { state.reuseTerminalReason }
    }

    var currentTranscript: String {
        synchronized { state.finalText ?? (state.lastPublishedCommitted + state.lastPublishedTail) }
    }

    var reuseDiagnostics: BufferedTranscriptionSession.ReuseDiagnostics {
        synchronized { reuseResultLocked(cancelled: false).diagnostics }
    }

    var diagnostics: BufferedTranscriptionSession.Diagnostics {
        synchronized {
            BufferedTranscriptionSession.Diagnostics(
                receivedSamples: state.receivedSamples,
                decodeCount: state.decodeCount,
                revision: state.revision,
                closed: state.closed
            )
        }
    }

    func bodhanMeasurement(for text: String) -> BodhanWBCSMeasurement? { nil }

    func enqueue(_ samples: [Float]) {
        synchronized {
            guard !state.closed, !state.finishing, !samples.isEmpty else { return }
            guard samples.count <= Self.maximumBufferedSamples - state.pendingSamples.count,
                  samples.allSatisfy(\.isFinite) else {
                onDiagnostic("audio_buffer_overrun:retained=\(state.pendingSamples.count):incoming=\(samples.count):limit=\(Self.maximumBufferedSamples)")
                failLocked(BufferedTranscriptionSession.Failure.audioOverrun)
                return
            }
            let clamped = samples.map { min(1, max(-1, $0)) }
            state.pendingSamples.append(contentsOf: clamped)
            state.receivedSamples += clamped.count
            startIfNeededLocked()
        }
    }

    func cancel() {
        let (task, waiters) = synchronized { () -> (Task<Void, Never>?, [CheckedContinuation<Void, Never>]) in
            closeLocked(reason: .cancelled)
        }
        task?.cancel()
        for waiter in waiters { waiter.resume() }
    }

    func finish() async {
        await withCheckedContinuation { continuation in
            synchronized {
                guard !state.closed else {
                    continuation.resume()
                    return
                }
                state.finishing = true
                state.waiters.append(continuation)
                startIfNeededLocked()
            }
        }
    }

    func finishForReuse() async -> BufferedTranscriptionSession.ReuseResult {
        await withTaskCancellationHandler {
            await finish()
            return synchronized { reuseResultLocked(cancelled: Task.isCancelled) }
        } onCancel: {
            self.cancel()
        }
    }

    /// Finds the index in `words` immediately after the already-published prefix `published`.
    /// Ignores newline pseudo-tokens (`\n`, `\n\n`) so `tinypar` paragraph breaks never cause
    /// duplicate emission or lost alignment.
    static func unemittedStartIndex(in words: [TinyASRWord], after published: [TinyASRWord]) -> Int {
        let publishedEntries = published.filter { !isNewlineToken($0) }
        guard let lastPublished = publishedEntries.last else { return 0 }

        let wordEntries = words.enumerated().filter { !isNewlineToken($0.element) }
        guard !wordEntries.isEmpty else { return words.count }

        let expectedCount = publishedEntries.count

        // Fast path: match trailing anchor of up to 3 non-newline words by lexical identity + time.
        let anchorLen = min(3, publishedEntries.count)
        let anchor = Array(publishedEntries.suffix(anchorLen))
        func matchesAnchor(endingAtEntryIndex endExclusive: Int) -> Bool {
            guard endExclusive >= anchorLen else { return false }
            let start = endExclusive - anchorLen
            for offset in 0..<anchorLen {
                let pub = anchor[offset]
                let cur = wordEntries[start + offset].element
                guard lexicalKey(pub.text) == lexicalKey(cur.text),
                      abs(pub.end - cur.end) <= anchorTimestampTolerance,
                      abs(pub.start - cur.start) <= anchorTimestampTolerance else {
                    return false
                }
            }
            return true
        }

        if expectedCount <= wordEntries.count, matchesAnchor(endingAtEntryIndex: expectedCount) {
            return expectedCount < wordEntries.count ? wordEntries[expectedCount].offset : words.count
        }

        let searchLow = max(anchorLen, expectedCount - 4)
        let searchHigh = min(wordEntries.count, expectedCount + 4)
        if searchLow <= searchHigh {
            var bestEnd: Int?
            for endExclusive in searchLow...searchHigh where matchesAnchor(endingAtEntryIndex: endExclusive) {
                if let existing = bestEnd {
                    if abs(endExclusive - expectedCount) < abs(existing - expectedCount) {
                        bestEnd = endExclusive
                    }
                } else {
                    bestEnd = endExclusive
                }
            }
            if let bestEnd {
                return bestEnd < wordEntries.count ? wordEntries[bestEnd].offset : words.count
            }
        }

        // Fallback 1: single-word anchor matching `published.last` anywhere by lexical text + end time.
        let targetKey = lexicalKey(lastPublished.text)
        var bestSingleIdx: Int?
        for (entryIdx, entry) in wordEntries.enumerated() {
            if lexicalKey(entry.element.text) == targetKey,
               abs(entry.element.end - lastPublished.end) <= anchorTimestampTolerance {
                if let existing = bestSingleIdx {
                    if abs(entryIdx - (expectedCount - 1)) < abs(existing - (expectedCount - 1)) {
                        bestSingleIdx = entryIdx
                    }
                } else {
                    bestSingleIdx = entryIdx
                }
            }
        }
        if let bestSingleIdx {
            let nextEntryIdx = bestSingleIdx + 1
            return nextEntryIdx < wordEntries.count ? wordEntries[nextEntryIdx].offset : words.count
        }

        // Fallback 2: audio timestamp frontier when the last published word was lexically revised.
        if lastPublished.end > lastPublished.start {
            if let next = wordEntries.first(where: { $0.element.start >= lastPublished.end - 0.05 }) {
                return next.offset
            }
        } else if let next = wordEntries.first(where: { $0.element.end > lastPublished.end + 0.05 }) {
            return next.offset
        }
        return words.count
    }

    /// Formats `words` as a suffix to append directly onto `prefix`, honoring `join` flags
    /// and newline tokens without trimming a required leading separator space.
    static func formatSuffix(_ words: [TinyASRWord], after prefix: String) -> String {
        guard !words.isEmpty else { return "" }
        var appended = ""
        var previousTailChar = prefix.last
        var hasContent = !prefix.isEmpty

        for word in words {
            if isNewlineToken(word) {
                if hasContent {
                    appended.append(word.text)
                    previousTailChar = word.text.last
                }
                continue
            }
            if hasContent && !word.join && previousTailChar != "\n" && previousTailChar != " " {
                appended.append(" ")
            }
            appended.append(word.text)
            previousTailChar = word.text.last
            hasContent = true
        }
        return appended
    }

    private static func isNewlineToken(_ word: TinyASRWord) -> Bool {
        word.text == "\n" || word.text == "\n\n"
    }

    private static func lexicalKey(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let stripped = trimmed.trimmingCharacters(in: .punctuationCharacters)
        return stripped.isEmpty ? trimmed : stripped
    }

    private func synchronized<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    private func startIfNeededLocked() {
        guard !state.running, !state.closed else { return }
        guard state.finishing || state.pendingSamples.count >= Self.chunkSamples else { return }
        state.running = true
        state.task = Task.detached(priority: .userInitiated) { [weak self] in
            await self?.drain()
        }
    }

    private func drain() async {
        while true {
            let nextAction = synchronized { () -> DrainAction in
                if state.closed {
                    return .stop
                }
                if state.streamSession == nil {
                    if state.receivedSamples == 0 && state.finishing {
                        state.finalText = ""
                        return .completeEmpty
                    }
                    if state.finishing || state.pendingSamples.count >= Self.chunkSamples {
                        return .openSession
                    }
                    state.running = false
                    state.task = nil
                    return .stop
                }
                if state.pendingSamples.count >= Self.chunkSamples
                    || (state.finishing && !state.pendingSamples.isEmpty) {
                    let chunk = state.pendingSamples
                    state.pendingSamples.removeAll(keepingCapacity: true)
                    return .push(state.streamSession!, chunk)
                }
                if state.finishing {
                    return .finish(state.streamSession!)
                }
                state.running = false
                state.task = nil
                return .stop
            }

            switch nextAction {
            case .stop:
                return

            case .completeEmpty:
                let waiters = synchronized { () -> [CheckedContinuation<Void, Never>] in
                    state.closed = true
                    state.running = false
                    state.task = nil
                    let w = state.waiters
                    state.waiters.removeAll()
                    return w
                }
                for waiter in waiters { waiter.resume() }
                return

            case .openSession:
                do {
                    try Task.checkCancellation()
                    let created = try await openSession()
                    let aborted = synchronized { () -> Bool in
                        if state.closed {
                            return true
                        }
                        state.streamSession = created
                        return false
                    }
                    if aborted {
                        return
                    }
                } catch {
                    handleFailure(error)
                    return
                }

            case .push(let session, let chunk):
                guard !Task.isCancelled else {
                    cancel()
                    return
                }
                let update = session.push(chunk)
                let (published, diagnostic) = synchronized { () -> (BufferedTranscriptionUpdate?, String?) in
                    guard !state.closed else { return (nil, nil) }
                    state.decodedThroughSample += chunk.count
                    state.decodeCount += 1

                    let sourceWords = update.committedWords + update.openWords
                    let unemittedStart = Self.unemittedStartIndex(in: sourceWords, after: state.publishedWords)
                    let decodedAudioSeconds = Double(state.decodedThroughSample) / Double(TinyASRRuntime.sampleRate)
                    let openChanged = update.openWords != state.previousOpenSnapshot

                    var frozenCount = 0
                    var openCommitCount = 0
                    let commitCount: Int
                    if !session.isLanguageLocked {
                        commitCount = 0
                    } else {
                        let rawFrozenCount = max(0, update.committedWords.count - unemittedStart)
                        frozenCount = sourceWords[unemittedStart..<(unemittedStart + rawFrozenCount)]
                            .prefix { !$0.text.hasSuffix("...") }
                            .count
                        let frozenAllClean = frozenCount == rawFrozenCount

                        let openStartInSource = max(unemittedStart, update.committedWords.count)
                        let openOffset = openStartInSource - update.committedWords.count
                        let unemittedOpen = Array(update.openWords.dropFirst(openOffset))

                        var openCommitByAgreement = 0
                        if frozenAllClean, openChanged, !state.previousOpenSnapshot.isEmpty {
                            var prevSearchStart = 0
                            var agreedPrefix = 0
                            for word in unemittedOpen {
                                guard !word.text.hasSuffix("...") else { break }
                                guard let matchIdx = state.previousOpenSnapshot[prevSearchStart...].firstIndex(where: {
                                    $0.text == word.text && abs($0.end - word.end) <= Self.agreementTimestampTolerance
                                }) else {
                                    break
                                }
                                agreedPrefix += 1
                                prevSearchStart = matchIdx + 1
                            }
                            let maxByAgreement = update.tailWords.isEmpty
                                ? max(0, unemittedOpen.count - 1)
                                : unemittedOpen.count
                            openCommitByAgreement = min(agreedPrefix, maxByAgreement)
                        }

                        var openCommitByMaturity = 0
                        if frozenAllClean,
                           !openChanged,
                           state.decodedThroughSample - state.previousOpenObservedAtSample >= Self.maturityHoldSamples {
                            for (index, word) in unemittedOpen.enumerated() {
                                guard !word.text.hasSuffix("...") else { break }
                                let isLast = index == unemittedOpen.count - 1
                                let requiredMargin = isLast
                                    ? Self.maturityLastWordMarginSeconds
                                    : Self.maturityRightMarginSeconds
                                guard word.end <= decodedAudioSeconds - requiredMargin else { break }
                                openCommitByMaturity += 1
                            }
                        }

                        openCommitCount = max(openCommitByAgreement, openCommitByMaturity)
                        commitCount = frozenAllClean ? (frozenCount + openCommitCount) : frozenCount
                    }

                    if openChanged {
                        state.previousOpenSnapshot = update.openWords
                        state.previousOpenObservedAtSample = state.decodedThroughSample
                    }

                    var commitDiagnostic: String?
                    if commitCount > 0 {
                        let newlyCommitted = Array(sourceWords[unemittedStart..<(unemittedStart + commitCount)])
                        let delta = Self.formatSuffix(newlyCommitted, after: state.lastPublishedCommitted)
                        state.lastPublishedCommitted += delta
                        state.publishedWords.append(contentsOf: newlyCommitted)
                        state.committedWordCount += newlyCommitted.count
                        state.agreedWordCount += openCommitCount
                        let pendingCount = sourceWords.count - unemittedStart - commitCount
                        commitDiagnostic = "tinyasr_commit:count=\(commitCount):frozen=\(frozenCount):open=\(openCommitCount):pending=\(pendingCount)"
                    }

                    let remainingSource = Array(sourceWords.dropFirst(unemittedStart + commitCount))
                    let tail = Self.formatSuffix(remainingSource + update.tailWords, after: state.lastPublishedCommitted)
                    let committed = state.lastPublishedCommitted

                    guard tail != state.lastPublishedTail || commitCount > 0 else {
                        return (nil, commitDiagnostic)
                    }
                    state.lastPublishedTail = tail
                    state.revision += 1
                    let out = BufferedTranscriptionUpdate(
                        committedText: committed,
                        tail: tail,
                        revision: state.revision
                    )
                    return (out, commitDiagnostic)
                }
                if let diagnostic {
                    onDiagnostic(diagnostic)
                }
                if let published {
                    onUpdate(published)
                }

            case .finish(let session):
                guard !Task.isCancelled else {
                    cancel()
                    return
                }
                let finished = session.finish()
                let normalizedFinal = TinyASRBackend.normalizeFinalEllipsis(
                    finished.text,
                    language: finished.language
                )
                let (published, waiters) = synchronized { () -> (BufferedTranscriptionUpdate?, [CheckedContinuation<Void, Never>]) in
                    guard !state.closed else { return (nil, []) }
                    state.finalText = normalizedFinal
                    let committed = state.lastPublishedCommitted
                    let tail: String
                    if normalizedFinal.hasPrefix(committed) {
                        tail = String(normalizedFinal.dropFirst(committed.count))
                    } else {
                        // Expected finalization revisions (e.g. `tinypar` inserting `\n\n`
                        // or full-context punctuation/casing refinement) are recorded as
                        // non-blocking telemetry and never invalidate transcript reuse.
                        if state.reuseQualityConcern == nil {
                            state.reuseQualityConcern = .committedTranscriptChanged
                        }
                        var finalWords = finished.words
                        if let lastIdx = finalWords.indices.last {
                            let last = finalWords[lastIdx]
                            let normalizedLast = TinyASRBackend.normalizeFinalEllipsis(last.text, language: finished.language)
                            if normalizedLast != last.text {
                                finalWords[lastIdx] = TinyASRWord(
                                    text: normalizedLast,
                                    start: last.start,
                                    end: last.end,
                                    join: last.join
                                )
                            }
                        }
                        let start = Self.unemittedStartIndex(in: finalWords, after: state.publishedWords)
                        tail = Self.formatSuffix(Array(finalWords.dropFirst(start)), after: committed)
                    }

                    let update: BufferedTranscriptionUpdate?
                    if tail != state.lastPublishedTail {
                        state.lastPublishedTail = tail
                        state.revision += 1
                        update = BufferedTranscriptionUpdate(
                            committedText: committed,
                            tail: tail,
                            revision: state.revision
                        )
                    } else {
                        update = nil
                    }
                    state.streamSession = nil
                    state.closed = true
                    state.running = false
                    state.task = nil
                    let w = state.waiters
                    state.waiters.removeAll()
                    return (update, w)
                }
                if let published {
                    onUpdate(published)
                }
                for waiter in waiters { waiter.resume() }
                return
            }
        }
    }

    private enum DrainAction {
        case stop
        case completeEmpty
        case openSession
        case push(any TinyASRIncrementalSession, [Float])
        case finish(any TinyASRIncrementalSession)
    }

    private func handleFailure(_ error: Error) {
        let isCancellation = error is CancellationError
        let reason: BufferedTranscriptionSession.ReuseFallbackReason = isCancellation
            ? .cancelled
            : .transcriptionFailed
        let (waiters, shouldNotify) = synchronized { () -> ([CheckedContinuation<Void, Never>], Bool) in
            guard !state.closed else { return ([], false) }
            let (_, w) = closeLocked(reason: reason)
            return (w, !isCancellation)
        }
        for waiter in waiters { waiter.resume() }
        if shouldNotify {
            onFailure(error)
        }
    }

    private func failLocked(_ error: Error) {
        guard !state.closed else { return }
        let (task, waiters) = closeLocked(reason: .transcriptionFailed)
        task?.cancel()
        DispatchQueue.global(qos: .userInitiated).async { [onFailure] in
            for waiter in waiters { waiter.resume() }
            onFailure(error)
        }
    }

    @discardableResult
    private func closeLocked(
        reason: BufferedTranscriptionSession.ReuseFallbackReason
    ) -> (Task<Void, Never>?, [CheckedContinuation<Void, Never>]) {
        state.closed = true
        state.running = false
        state.pendingSamples.removeAll(keepingCapacity: false)
        state.streamSession = nil
        if state.reuseTerminalReason == nil {
            state.reuseTerminalReason = reason
        }
        let task = state.task
        state.task = nil
        let waiters = state.waiters
        state.waiters.removeAll()
        return (task, waiters)
    }

    private func reuseResultLocked(cancelled: Bool) -> BufferedTranscriptionSession.ReuseResult {
        let completed = state.finalText != nil
            && state.closed
            && state.reuseTerminalReason == nil
            && state.decodedThroughSample == state.receivedSamples
        let reason: BufferedTranscriptionSession.ReuseFallbackReason? = cancelled
            ? .cancelled
            : state.reuseTerminalReason ?? (completed ? nil : .incompleteCoverage)
        let text = state.finalText ?? (state.lastPublishedCommitted + state.lastPublishedTail)
        return BufferedTranscriptionSession.ReuseResult(
            text: text,
            canReuse: completed && reason == nil,
            completed: completed && !cancelled,
            fallbackReason: reason,
            receivedSamples: state.receivedSamples,
            decodedThroughSample: state.decodedThroughSample,
            diagnostics: .init(
                qualityConcern: state.reuseQualityConcern,
                committedWordCount: state.committedWordCount,
                agreedWordCount: state.agreedWordCount,
                unagreedWordCount: 0,
                missingConfidenceCount: 0,
                invalidConfidenceCount: 0,
                lowConfidenceCount: 0,
                minimumConfidence: nil,
                maximumUnagreedSpan: 0,
                discardedSamples: 0,
                firstLowConfidenceEvidence: nil,
                lastLowConfidenceEvidence: nil
            )
        )
    }
}
