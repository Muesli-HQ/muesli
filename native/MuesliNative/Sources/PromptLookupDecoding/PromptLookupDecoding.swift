import Foundation

/// Tuning parameters for Prompt Lookup Decoding (PLD), a draft-free speculative
/// decoding strategy for edit/cleanup tasks where most output tokens are copied
/// verbatim from a source token sequence (such as raw ASR output).
public struct PromptLookupConfig: Sendable, Equatable {
    /// Maximum number of draft tokens proposed alongside the verified current token
    /// (`batchSize = 1 + draft.count`).
    public var maxDraftTokens: Int
    /// Maximum n-gram length matched against the source sequence (searched longest-first down to 1).
    public var maxNGramLength: Int
    /// Forward window around the running source cursor searched before falling back to a full scan.
    public var localSearchWindow: Int
    /// Minimum source token count required to activate PLD (short 1-3 word inputs skip directly to standard decode).
    public var minSourceTokens: Int
    /// Whether to propose the primary stop token once the matched cursor reaches the end of the source.
    public var speculateStopAtEnd: Bool
    /// Consecutive zero-acceptance verify passes before shrinking draft width to avoid wasting compute
    /// on non-copying tasks (such as creative rewrites or translations).
    public var adaptiveThrottleThreshold: Int

    public init(
        maxDraftTokens: Int = 15,
        maxNGramLength: Int = 3,
        localSearchWindow: Int = 24,
        minSourceTokens: Int = 8,
        speculateStopAtEnd: Bool = true,
        adaptiveThrottleThreshold: Int = 2
    ) {
        self.maxDraftTokens = max(0, maxDraftTokens)
        self.maxNGramLength = max(1, maxNGramLength)
        self.localSearchWindow = max(0, localSearchWindow)
        self.minSourceTokens = max(1, minSourceTokens)
        self.speculateStopAtEnd = speculateStopAtEnd
        self.adaptiveThrottleThreshold = max(1, adaptiveThrottleThreshold)
    }

    public static let `default` = PromptLookupConfig()
}

/// Telemetry from a single Prompt Lookup Decoding generation run.
public struct PromptLookupStats: Sendable, Equatable {
    public let tokens: [Int]
    public let stoppedByStopToken: Bool
    public let verifyPasses: Int
    public let proposedDraftTokens: Int
    public let acceptedDraftTokens: Int

    public init(
        tokens: [Int],
        stoppedByStopToken: Bool,
        verifyPasses: Int,
        proposedDraftTokens: Int,
        acceptedDraftTokens: Int
    ) {
        self.tokens = tokens
        self.stoppedByStopToken = stoppedByStopToken
        self.verifyPasses = verifyPasses
        self.proposedDraftTokens = proposedDraftTokens
        self.acceptedDraftTokens = acceptedDraftTokens
    }

    public var tokensPerPass: Double {
        guard verifyPasses > 0 else { return 0 }
        return Double(tokens.count) / Double(verifyPasses)
    }

    public var acceptanceRate: Double {
        guard proposedDraftTokens > 0 else { return 0 }
        return Double(acceptedDraftTokens) / Double(proposedDraftTokens)
    }
}

/// Model-agnostic contract for any causal inference engine (Metal, MLX, CoreML, etc.)
/// that wants exact greedy Prompt Lookup Decoding.
///
/// Implementing these two methods is sufficient to plug any existing or future LLM
/// backend (pure attention, hybrid ShortConv, Gated DeltaNet, Mamba/SSM) into
/// `PromptLookupRunner`.
public protocol PromptLookupVerifiableEngine: AnyObject {
    /// Maximum tokens accepted in a single `verifyBatch(tokens:at:)` call (`1 + draft.count`).
    var maxVerifyBatchSize: Int { get }

    /// Runs one causal forward pass on `tokens` (`1...maxVerifyBatchSize`) starting at `position`,
    /// returning the exact greedy argmax next-token ID after each position (`count == tokens.count`).
    ///
    /// Engines with recurrent or convolutional state must snapshot what they need so a subsequent
    /// `rewindRecurrentState(committedCount:)` call can restore the exact state after any prefix
    /// `1..<tokens.count`. Pure attention KV caches need no snapshot because the next call starts
    /// at `position + committedCount` and overwrites rejected KV slots.
    func verifyBatch(tokens: [Int], at position: Int) throws -> [Int]

    /// Restores recurrent/conv state to the exact state after `committedCount` (`1..<lastBatchSize`)
    /// tokens of the most recent `verifyBatch(tokens:at:)` call.
    func rewindRecurrentState(committedCount: Int) throws
}

/// Outcome of verifying one draft batch against the target engine's exact greedy predictions.
public struct PromptLookupStepOutcome: Sendable, Equatable {
    /// Newly accepted output tokens from this pass (accepted draft tokens + bonus token, excluding stop tokens).
    public let newlyEmitted: [Int]
    /// The next verified token to feed as `batch[0]` of the following pass (nil when generation finished).
    public let nextToken: Int?
    /// Number of input rows from `[currentToken] + draft` whose KV/recurrent state must be committed (`1...batchSize`).
    public let committedCount: Int
    /// Number of proposed draft tokens accepted verbatim (excludes the bonus token).
    public let acceptedDraftCount: Int
    /// True when generation terminated because a stop token was predicted.
    public let stoppedByStopToken: Bool
    /// True when generation reached `maxTokens` without hitting a stop token.
    public let hitLengthLimit: Bool
}

/// Pure, model-agnostic state machine that proposes n-gram drafts from a source token
/// sequence and verifies greedy predictions with adaptive throttling.
public struct PromptLookupProposer: Sendable {
    public let sourceTokens: [Int]
    public let primaryStopTokenID: Int?
    public let config: PromptLookupConfig

    public private(set) var cursor: Int = 0
    private var pendingSourceStart: Int? = nil
    private var consecutiveZeroAcceptPasses: Int = 0
    private var activeDraftWidth: Int

    public init(
        sourceTokens: [Int],
        primaryStopTokenID: Int?,
        config: PromptLookupConfig = .default
    ) {
        self.sourceTokens = sourceTokens
        self.primaryStopTokenID = primaryStopTokenID
        self.config = config
        self.activeDraftWidth = config.maxDraftTokens
    }

    /// Proposes up to `min(maxDraftTokens, remainingBudget - 1)` draft tokens predicted to
    /// follow `emitted.last`.
    public mutating func propose(
        emitted: [Int],
        remainingBudget: Int,
        maxDraftCap: Int
    ) -> [Int] {
        pendingSourceStart = nil
        let cap = min(activeDraftWidth, min(maxDraftCap, max(0, remainingBudget - 1)))
        guard cap > 0, !sourceTokens.isEmpty, !emitted.isEmpty else { return [] }

        let nSrc = sourceTokens.count
        let nOut = emitted.count
        let maxN = min(config.maxNGramLength, min(nOut, nSrc))

        // 1. Try longest n-gram match of emitted suffix inside sourceTokens.
        if maxN >= 1 {
            for n in stride(from: maxN, through: 1, by: -1) {
                if let matchEnd = findMatchEnd(emitted: emitted, endCount: nOut, n: n) {
                    cursor = matchEnd
                    return sliceDraft(from: matchEnd, cap: cap)
                }
            }
        }

        // 2. No direct suffix match (e.g. freshly inserted comma/period or capitalized word).
        //    Check if the token immediately preceding emitted.last anchors in the source, so
        //    we stay locked to the right continuation right after punctuation insertion.
        if nOut >= 2 {
            let prevMaxN = min(config.maxNGramLength, min(nOut - 1, nSrc))
            for n in stride(from: prevMaxN, through: 1, by: -1) {
                if let matchEnd = findMatchEnd(emitted: emitted, endCount: nOut - 1, n: n) {
                    cursor = matchEnd
                    if consecutiveZeroAcceptPasses == 0 {
                        return sliceDraft(from: matchEnd, cap: min(cap, 8))
                    }
                    break
                }
            }
        }

        // 3. Cursor-based continuation probe when not throttled.
        if consecutiveZeroAcceptPasses == 0 {
            if cursor < nSrc {
                return sliceDraft(from: cursor, cap: min(cap, 8))
            }
            if config.speculateStopAtEnd, let stop = primaryStopTokenID {
                return [stop]
            }
        }
        return []
    }

    private mutating func sliceDraft(from start: Int, cap: Int) -> [Int] {
        let nSrc = sourceTokens.count
        if start >= nSrc {
            if config.speculateStopAtEnd, let stop = primaryStopTokenID {
                return [stop]
            }
            return []
        }
        pendingSourceStart = start
        let take = min(cap, nSrc - start)
        var draft = Array(sourceTokens[start..<(start + take)])
        if start + take == nSrc,
           draft.count < cap,
           config.speculateStopAtEnd,
           let stop = primaryStopTokenID {
            draft.append(stop)
        }
        return draft
    }

    /// Verifies `draft` against `predictedNext` (`count == 1 + draft.count`), maintaining
    /// exact greedy equivalence and updating adaptive draft width.
    public mutating func verify(
        draft: [Int],
        predictedNext: [Int],
        stopTokenIDs: Set<Int>,
        remainingBudget: Int
    ) -> PromptLookupStepOutcome {
        precondition(predictedNext.count == draft.count + 1, "predictedNext must have 1 + draft.count elements")
        var newlyEmitted: [Int] = []
        newlyEmitted.reserveCapacity(draft.count + 1)

        var accepted = 0
        while accepted < draft.count && predictedNext[accepted] == draft[accepted] {
            let tok = draft[accepted]
            if stopTokenIDs.contains(tok) {
                recordAcceptance(accepted: accepted + 1, proposed: draft.count, lastToken: nil)
                return PromptLookupStepOutcome(
                    newlyEmitted: newlyEmitted,
                    nextToken: nil,
                    committedCount: 1 + accepted,
                    acceptedDraftCount: accepted + 1,
                    stoppedByStopToken: true,
                    hitLengthLimit: false
                )
            }
            newlyEmitted.append(tok)
            accepted += 1
            if newlyEmitted.count >= remainingBudget {
                recordAcceptance(accepted: accepted, proposed: draft.count, lastToken: tok)
                return PromptLookupStepOutcome(
                    newlyEmitted: newlyEmitted,
                    nextToken: nil,
                    committedCount: 1 + accepted,
                    acceptedDraftCount: accepted,
                    stoppedByStopToken: false,
                    hitLengthLimit: true
                )
            }
        }

        // Exact greedy bonus token predicted after the last accepted position.
        let bonus = predictedNext[accepted]
        if stopTokenIDs.contains(bonus) {
            recordAcceptance(accepted: accepted, proposed: draft.count, lastToken: nil)
            return PromptLookupStepOutcome(
                newlyEmitted: newlyEmitted,
                nextToken: nil,
                committedCount: 1 + accepted,
                acceptedDraftCount: accepted,
                stoppedByStopToken: true,
                hitLengthLimit: false
            )
        }

        newlyEmitted.append(bonus)
        let hitLimit = newlyEmitted.count >= remainingBudget
        recordAcceptance(accepted: accepted, proposed: draft.count, lastToken: bonus)
        return PromptLookupStepOutcome(
            newlyEmitted: newlyEmitted,
            nextToken: hitLimit ? nil : bonus,
            committedCount: 1 + accepted,
            acceptedDraftCount: accepted,
            stoppedByStopToken: false,
            hitLengthLimit: hitLimit
        )
    }

    private mutating func recordAcceptance(accepted: Int, proposed: Int, lastToken: Int?) {
        if let start = pendingSourceStart {
            cursor = min(sourceTokens.count, start + accepted)
            pendingSourceStart = nil
        }
        if proposed == 0 {
            // Re-enable probing if the single emitted token matches the source again.
            if let lastToken, config.maxDraftTokens > 0, matchesSourceNearCursor(lastToken) {
                consecutiveZeroAcceptPasses = 0
                activeDraftWidth = min(config.maxDraftTokens, 8)
            }
            return
        }
        if accepted > 0 {
            consecutiveZeroAcceptPasses = 0
            // Ramp back up smoothly to full draft width once drafts are hitting (overflow-safe).
            let doubled = activeDraftWidth <= config.maxDraftTokens / 2
                ? activeDraftWidth * 2
                : config.maxDraftTokens
            activeDraftWidth = min(config.maxDraftTokens, max(doubled, 8))
        } else {
            consecutiveZeroAcceptPasses += 1
            if consecutiveZeroAcceptPasses >= config.adaptiveThrottleThreshold {
                // Step down 15 -> 4 -> 0 so non-copying tasks fall back to 1-token GEMV with zero waste.
                activeDraftWidth = activeDraftWidth > 4 ? 4 : 0
            }
        }
    }

    private func matchesSourceNearCursor(_ token: Int) -> Bool {
        let nSrc = sourceTokens.count
        guard nSrc > 0 else { return false }
        let lo = max(0, cursor - 2)
        let hi = min(nSrc - 1, cursor + config.localSearchWindow)
        if lo <= hi {
            for i in lo...hi where sourceTokens[i] == token { return true }
        }
        return false
    }

    private func findMatchEnd(emitted: [Int], endCount: Int, n: Int) -> Int? {
        let nSrc = sourceTokens.count
        let tailStart = endCount - n

        // 1. Search nearby forward window around cursor first for monotonic editing locality.
        let lo = max(0, cursor - 2)
        let hi = min(nSrc - n, cursor + config.localSearchWindow)
        if lo <= hi {
            for i in lo...hi {
                var ok = true
                for j in 0..<n where sourceTokens[i + j] != emitted[tailStart + j] {
                    ok = false
                    break
                }
                if ok { return i + n }
            }
        }

        // 2. Fallback: scan entire source (prefer earliest match >= cursor, else latest < cursor).
        var bestBeforeCursor: Int? = nil
        for i in 0...(nSrc - n) {
            var ok = true
            for j in 0..<n where sourceTokens[i + j] != emitted[tailStart + j] {
                ok = false
                break
            }
            if ok {
                if i >= cursor {
                    return i + n
                }
                bestBeforeCursor = i + n
            }
        }
        return bestBeforeCursor
    }
}

/// Reusable Prompt Lookup Decoding loop shared by all conforming inference engines.
public enum PromptLookupRunner {
    /// Runs exact greedy Prompt Lookup Decoding starting from `firstToken` (the token emitted
    /// by prefill at `startPosition - 1`).
    public static func decode<Engine: PromptLookupVerifiableEngine>(
        engine: Engine,
        firstToken: Int,
        startPosition: Int,
        sourceTokens: [Int],
        stopTokenIDs: Set<Int>,
        primaryStopTokenID: Int? = nil,
        maxTokens: Int,
        config: PromptLookupConfig = .default,
        isCancelled: () -> Bool = { Task<Never, Never>.isCancelled }
    ) throws -> PromptLookupStats {
        guard maxTokens > 0 else {
            return PromptLookupStats(tokens: [], stoppedByStopToken: false, verifyPasses: 0, proposedDraftTokens: 0, acceptedDraftTokens: 0)
        }
        if stopTokenIDs.contains(firstToken) {
            return PromptLookupStats(tokens: [], stoppedByStopToken: true, verifyPasses: 0, proposedDraftTokens: 0, acceptedDraftTokens: 0)
        }

        var emitted: [Int] = [firstToken]
        emitted.reserveCapacity(min(maxTokens, max(sourceTokens.count + 16, 64)))
        if maxTokens == 1 {
            return PromptLookupStats(tokens: emitted, stoppedByStopToken: false, verifyPasses: 0, proposedDraftTokens: 0, acceptedDraftTokens: 0)
        }

        let maxDraftCap = max(0, min(config.maxDraftTokens, engine.maxVerifyBatchSize - 1))
        var proposer = PromptLookupProposer(
            sourceTokens: sourceTokens,
            primaryStopTokenID: primaryStopTokenID ?? stopTokenIDs.first,
            config: config
        )

        var currentToken = firstToken
        var position = startPosition
        var passes = 0
        var totalProposed = 0
        var totalAccepted = 0

        while emitted.count < maxTokens {
            if isCancelled() { throw CancellationError() }

            let remaining = maxTokens - emitted.count
            let draft = proposer.propose(emitted: emitted, remainingBudget: remaining, maxDraftCap: maxDraftCap)
            var batch: [Int] = []
            batch.reserveCapacity(1 + draft.count)
            batch.append(currentToken)
            batch.append(contentsOf: draft)

            let predicted = try engine.verifyBatch(tokens: batch, at: position)
            passes += 1
            totalProposed += draft.count

            let outcome = proposer.verify(
                draft: draft,
                predictedNext: predicted,
                stopTokenIDs: stopTokenIDs,
                remainingBudget: remaining
            )
            emitted.append(contentsOf: outcome.newlyEmitted)
            totalAccepted += outcome.acceptedDraftCount

            if outcome.stoppedByStopToken {
                return PromptLookupStats(
                    tokens: emitted,
                    stoppedByStopToken: true,
                    verifyPasses: passes,
                    proposedDraftTokens: totalProposed,
                    acceptedDraftTokens: totalAccepted
                )
            }
            if outcome.hitLengthLimit || outcome.nextToken == nil {
                break
            }

            if outcome.committedCount < batch.count {
                try engine.rewindRecurrentState(committedCount: outcome.committedCount)
            }
            position += outcome.committedCount
            currentToken = outcome.nextToken!
        }

        return PromptLookupStats(
            tokens: emitted,
            stoppedByStopToken: false,
            verifyPasses: passes,
            proposedDraftTokens: totalProposed,
            acceptedDraftTokens: totalAccepted
        )
    }
}
