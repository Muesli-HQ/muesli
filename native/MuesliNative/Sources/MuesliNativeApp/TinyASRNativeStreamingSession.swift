import Foundation
import MuesliCore
import TinyASR

/// Drives TinyASR's native incremental `tinyasr_session` in 320 ms chunks (5,120 samples
/// at 16 kHz) with in-place second-pass revisions, bypassing `BufferedTranscriptionSession`'s
/// windowed re-decode while conforming to the same `LiveTranscriptionSession` contract.
final class TinyASRNativeStreamingSession: LiveTranscriptionSession, @unchecked Sendable {
    /// Native TinyASR streaming step size (320 ms at 16 kHz).
    static let chunkSamples = 5_120
    /// Upper backlog limit (45 s at 16 kHz) matching `BufferedTranscriptionSession`.
    static let maximumBufferedSamples = 720_000

    private let lock = NSLock()
    private let openSession: @Sendable () async throws -> TinyASRStreamingSession
    private let onUpdate: @Sendable (BufferedTranscriptionUpdate) -> Void
    private let onFailure: @Sendable (Error) -> Void
    private let onDiagnostic: @Sendable (String) -> Void

    private struct State {
        var streamSession: TinyASRStreamingSession?
        var pendingSamples: [Float] = []
        var receivedSamples = 0
        var decodedThroughSample = 0
        var decodeCount = 0
        var revision: UInt64 = 0
        var lastPublishedCommitted = ""
        var lastPublishedTail = ""
        var finalText: String?
        var finishing = false
        var running = false
        var closed = false
        var reuseTerminalReason: BufferedTranscriptionSession.ReuseFallbackReason?
        var task: Task<Void, Never>?
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private var state = State()

    init(
        openSession: @escaping @Sendable () async throws -> TinyASRStreamingSession,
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
                let published = synchronized { () -> BufferedTranscriptionUpdate? in
                    guard !state.closed else { return nil }
                    state.decodedThroughSample += chunk.count
                    state.decodeCount += 1

                    let fullText = update.text
                    let rawCommitted = session.isLanguageLocked
                        ? TinyASRTextFormatting.format(update.committedWords)
                        : ""
                    let committed: String
                    let tail: String
                    if !rawCommitted.isEmpty,
                       rawCommitted.hasPrefix(state.lastPublishedCommitted),
                       fullText.hasPrefix(rawCommitted) {
                        committed = rawCommitted
                        tail = String(fullText.dropFirst(rawCommitted.count))
                    } else if fullText.hasPrefix(state.lastPublishedCommitted) {
                        committed = state.lastPublishedCommitted
                        tail = String(fullText.dropFirst(state.lastPublishedCommitted.count))
                    } else {
                        committed = state.lastPublishedCommitted
                        tail = fullText
                        if !state.lastPublishedCommitted.isEmpty && state.reuseTerminalReason == nil {
                            state.reuseTerminalReason = .committedTranscriptChanged
                        }
                    }

                    guard committed != state.lastPublishedCommitted || tail != state.lastPublishedTail else {
                        return nil
                    }
                    state.lastPublishedCommitted = committed
                    state.lastPublishedTail = tail
                    state.revision += 1
                    return BufferedTranscriptionUpdate(
                        committedText: committed,
                        tail: tail,
                        revision: state.revision
                    )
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
                    let update: BufferedTranscriptionUpdate?
                    let committed = state.lastPublishedCommitted
                    if normalizedFinal.hasPrefix(committed) {
                        let tail = String(normalizedFinal.dropFirst(committed.count))
                        if committed != state.lastPublishedCommitted || tail != state.lastPublishedTail {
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
                    } else {
                        if !committed.isEmpty && state.reuseTerminalReason == nil {
                            state.reuseTerminalReason = .committedTranscriptChanged
                        }
                        state.lastPublishedTail = normalizedFinal
                        state.revision += 1
                        update = BufferedTranscriptionUpdate(
                            committedText: committed,
                            tail: normalizedFinal,
                            revision: state.revision
                        )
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
        case push(TinyASRStreamingSession, [Float])
        case finish(TinyASRStreamingSession)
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
                qualityConcern: nil,
                committedWordCount: 0,
                agreedWordCount: 0,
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
