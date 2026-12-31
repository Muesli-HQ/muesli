import Foundation
import Testing
@testable import MuesliNativeApp
@testable import PromptLookupDecoding

/// Deterministic stateful mock engine that maintains a running rolling state (simulating
/// ShortConv / Gated DeltaNet recurrent state) and asserts that `verifyBatch` + `rewindRecurrentState`
/// always keep exact prefix state synchronization with single-token greedy decoding.
private final class MockRecurrentOracleEngine: PromptLookupVerifiableEngine {
    let maxVerifyBatchSize: Int
    /// Complete target sequence emitted after `startPosition - 1`: `target[0]` is `firstToken`,
    /// `target[i]` is the greedy token predicted after feeding `target[0..<i]`.
    let targetSequence: [Int]
    let startPosition: Int
    let stopToken: Int

    /// Simulated recurrent state = exact token history committed since `startPosition`.
    private(set) var recurrentHistory: [Int] = []
    private var preBatchHistorySnapshot: [Int] = []
    private var lastBatchTokens: [Int] = []

    private(set) var verifyCalls: [[Int]] = []
    private(set) var rewindCounts: [Int] = []

    init(targetSequence: [Int], startPosition: Int = 100, stopToken: Int = 999, maxVerifyBatchSize: Int = 16) {
        self.targetSequence = targetSequence
        self.startPosition = startPosition
        self.stopToken = stopToken
        self.maxVerifyBatchSize = maxVerifyBatchSize
    }

    func verifyBatch(tokens: [Int], at position: Int) throws -> [Int] {
        #expect(tokens.count >= 1 && tokens.count <= maxVerifyBatchSize)
        // Verify caller's position matches our exact recurrent history length!
        #expect(position == startPosition + recurrentHistory.count)

        verifyCalls.append(tokens)
        preBatchHistorySnapshot = recurrentHistory
        lastBatchTokens = tokens

        var predictions: [Int] = []
        predictions.reserveCapacity(tokens.count)

        for tok in tokens {
            recurrentHistory.append(tok)
            // Compute exact greedy next token given `recurrentHistory`:
            // `recurrentHistory` holds tokens emitted starting at `firstToken` (`targetSequence[0]`).
            // If the prefix matches `targetSequence`, predict the next token in `targetSequence` (or `stopToken`).
            // If it diverged (because of a wrong draft token), return a deterministic sentinel token.
            let k = recurrentHistory.count
            if k <= targetSequence.count && Array(targetSequence.prefix(k)) == recurrentHistory {
                if k < targetSequence.count {
                    predictions.append(targetSequence[k])
                } else {
                    predictions.append(stopToken)
                }
            } else {
                // Diverged speculative token: prediction is arbitrary (won't be accepted).
                predictions.append(88888 + k)
            }
        }
        return predictions
    }

    func rewindRecurrentState(committedCount: Int) throws {
        #expect(committedCount >= 1 && committedCount < lastBatchTokens.count)
        rewindCounts.append(committedCount)
        recurrentHistory = preBatchHistorySnapshot + Array(lastBatchTokens.prefix(committedCount))
    }
}

struct PromptLookupDecodingTests {
    @Test func verbatimCopyMatchesOracleInMinimalPasses() throws {
        let source = Array(10..<60) // 50 tokens copied verbatim
        let oracle = MockRecurrentOracleEngine(targetSequence: source, startPosition: 100, stopToken: 999)

        let stats = try PromptLookupRunner.decode(
            engine: oracle,
            firstToken: source[0],
            startPosition: 100,
            sourceTokens: source,
            stopTokenIDs: [999],
            primaryStopTokenID: 999,
            maxTokens: 128,
            config: .default
        )

        #expect(stats.tokens == source)
        #expect(stats.stoppedByStopToken)
        #expect(stats.verifyPasses <= 5) // 50 tokens in ~4 passes (16 tok/pass)
        #expect(stats.tokensPerPass > 10.0)
        #expect(stats.acceptanceRate == 1.0)
        // Full acceptance on every pass -> zero rewinds needed!
        #expect(oracle.rewindCounts.isEmpty)
    }

    @Test func cleanupEditsWithRemovalsInsertionsAndSubstitutionsPreserveExactParity() throws {
        // Simulate noisy ASR source with fillers (700, 701), repair, and missing punctuation.
        let source = [
            700, 701, 10, 11, 12, 13, 14, 15, 700, 16, 17, 18, 19, 20,
            21, 22, 23, 701, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35,
        ]
        // Cleaned target drops fillers (700, 701), capitalizes 10->110, adds punctuation (500, 501),
        // and replaces 21->221.
        let target = [
            110, 11, 12, 13, 14, 15, 500, 16, 17, 18, 19, 20,
            221, 22, 23, 500, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35, 501,
        ]
        let oracle = MockRecurrentOracleEngine(targetSequence: target, startPosition: 200, stopToken: 999)

        let stats = try PromptLookupRunner.decode(
            engine: oracle,
            firstToken: target[0],
            startPosition: 200,
            sourceTokens: source,
            stopTokenIDs: [999],
            primaryStopTokenID: 999,
            maxTokens: 128,
            config: .default
        )

        #expect(stats.tokens == target)
        #expect(stats.stoppedByStopToken)
        #expect(stats.verifyPasses < target.count / 2)
        #expect(stats.acceptedDraftTokens >= 18)
        #expect(!oracle.rewindCounts.isEmpty)
    }

    @Test func repeatedNGramsUseLocalCursorLocality() throws {
        // Source contains "10, 11" twice; after passing the first occurrence, cursor locality
        // should propose the continuation of the second occurrence rather than looping back.
        let source = [10, 11, 12, 13, 14, 15, 16, 17, 18, 10, 11, 40, 41, 42, 43, 44, 45]
        let oracle = MockRecurrentOracleEngine(targetSequence: source, startPosition: 50, stopToken: 999)

        let stats = try PromptLookupRunner.decode(
            engine: oracle,
            firstToken: source[0],
            startPosition: 50,
            sourceTokens: source,
            stopTokenIDs: [999],
            primaryStopTokenID: 999,
            maxTokens: 64,
            config: .default
        )

        #expect(stats.tokens == source)
        #expect(stats.stoppedByStopToken)
        #expect(stats.verifyPasses <= 3)
    }

    @Test func nonCopyingRewriteAutoThrottlesToSingleTokenDecode() throws {
        // Source and target share zero tokens (simulates creative rewrite / translation).
        let source = Array(100..<140)
        let target = Array(500..<530)
        let oracle = MockRecurrentOracleEngine(targetSequence: target, startPosition: 80, stopToken: 999)

        let stats = try PromptLookupRunner.decode(
            engine: oracle,
            firstToken: target[0],
            startPosition: 80,
            sourceTokens: source,
            stopTokenIDs: [999],
            primaryStopTokenID: 999,
            maxTokens: 64,
            config: .default
        )

        #expect(stats.tokens == target)
        #expect(stats.stoppedByStopToken)
        // After adaptive throttling kicks in, later passes must run batch.count == 1 (pure GEMV).
        let tailBatchSizes = oracle.verifyCalls.suffix(15).map(\.count)
        #expect(tailBatchSizes.allSatisfy { $0 == 1 })
    }

    @Test func respectsMaxTokensAndStopEdgeCases() throws {
        let source = Array(10..<40)

        // 1. maxTokens == 0
        let oracle0 = MockRecurrentOracleEngine(targetSequence: source, startPosition: 10, stopToken: 999)
        let r0 = try PromptLookupRunner.decode(
            engine: oracle0, firstToken: 10, startPosition: 10,
            sourceTokens: source, stopTokenIDs: [999], maxTokens: 0
        )
        #expect(r0.tokens.isEmpty)
        #expect(!r0.stoppedByStopToken)
        #expect(oracle0.verifyCalls.isEmpty)

        // 2. firstToken is already a stop token
        let oracleStop = MockRecurrentOracleEngine(targetSequence: source, startPosition: 10, stopToken: 999)
        let rStop = try PromptLookupRunner.decode(
            engine: oracleStop, firstToken: 999, startPosition: 10,
            sourceTokens: source, stopTokenIDs: [999], maxTokens: 32
        )
        #expect(rStop.tokens.isEmpty)
        #expect(rStop.stoppedByStopToken)
        #expect(oracleStop.verifyCalls.isEmpty)

        // 3. maxTokens == 1
        let oracleOne = MockRecurrentOracleEngine(targetSequence: source, startPosition: 10, stopToken: 999)
        let rOne = try PromptLookupRunner.decode(
            engine: oracleOne, firstToken: 10, startPosition: 10,
            sourceTokens: source, stopTokenIDs: [999], maxTokens: 1
        )
        #expect(rOne.tokens == [10])
        #expect(!rOne.stoppedByStopToken)
        #expect(oracleOne.verifyCalls.isEmpty)

        // 4. maxTokens truncates mid-draft cleanly without exceeding budget
        let oracleCap = MockRecurrentOracleEngine(targetSequence: source, startPosition: 10, stopToken: 999)
        let rCap = try PromptLookupRunner.decode(
            engine: oracleCap, firstToken: source[0], startPosition: 10,
            sourceTokens: source, stopTokenIDs: [999], maxTokens: 7
        )
        #expect(rCap.tokens == Array(source.prefix(7)))
        #expect(!rCap.stoppedByStopToken)
        // Batch size must never exceed remainingBudget (7 - 1 = 6 -> batch <= 6)
        #expect(oracleCap.verifyCalls.allSatisfy { $0.count <= 6 })
    }

    @Test func cancellationAbortsDecodeLoop() throws {
        let source = Array(10..<40)
        let oracle = MockRecurrentOracleEngine(targetSequence: source, startPosition: 10, stopToken: 999)
        do {
            _ = try PromptLookupRunner.decode(
                engine: oracle,
                firstToken: source[0],
                startPosition: 10,
                sourceTokens: source,
                stopTokenIDs: [999],
                maxTokens: 32,
                isCancelled: { true }
            )
            Issue.record("Expected CancellationError")
        } catch is CancellationError {
            #expect(oracle.verifyCalls.isEmpty)
        }
    }

    @Test func cleanupMetalEvaluationResolvesPLDEnvironmentOverrides() {
        let def = CleanupMetalEvaluation.resolvedPLDConfig(environment: [:])
        #expect(def.maxDraftTokens == PromptLookupConfig.default.maxDraftTokens)

        for flag in ["0", "false", "FALSE", "no", "off"] {
            let disabled = CleanupMetalEvaluation.resolvedPLDConfig(environment: ["MUESLI_CLEANUP_PLD": flag])
            #expect(disabled.maxDraftTokens == 0)
        }

        let custom = CleanupMetalEvaluation.resolvedPLDConfig(environment: ["MUESLI_CLEANUP_PLD_K": "8"])
        #expect(custom.maxDraftTokens == 8)

        let clampedHi = CleanupMetalEvaluation.resolvedPLDConfig(environment: ["MUESLI_CLEANUP_PLD_K": "99"])
        #expect(clampedHi.maxDraftTokens == 15)

        let clampedLo = CleanupMetalEvaluation.resolvedPLDConfig(environment: ["MUESLI_CLEANUP_PLD_K": "-5"])
        #expect(clampedLo.maxDraftTokens == 0)
    }

    @Test func oversizedMaxDraftTokensDoesNotOverflow() throws {
        let source = Array(10..<40)
        let oracle = MockRecurrentOracleEngine(targetSequence: source, startPosition: 100, stopToken: 999)
        let stats = try PromptLookupRunner.decode(
            engine: oracle,
            firstToken: source[0],
            startPosition: 100,
            sourceTokens: source,
            stopTokenIDs: [999],
            primaryStopTokenID: 999,
            maxTokens: 64,
            config: PromptLookupConfig(maxDraftTokens: Int.max)
        )
        #expect(stats.tokens == source)
        #expect(stats.stoppedByStopToken)
    }
}
