import Foundation

/// Pure-Swift token-level repetition loop detector and retry-only repetition guard
/// shared across the Metal, MLX, and CoreML Bodhan decoders.
///
/// Kept unconditional on macOS 14.2+ so callers and unit tests do not require
/// availability guards.
public enum BodhanTokenLoopDetector {
    public struct Detection: Equatable, Sendable {
        public let loopStartIndex: Int
        public let period: Int
        public let repeats: Int

        public init(loopStartIndex: Int, period: Int, repeats: Int) {
            self.loopStartIndex = loopStartIndex
            self.period = period
            self.repeats = repeats
        }
    }

    /// Detects a consecutive repeating suffix cycle anchored at the end of `tokens`.
    ///
    /// Thresholds are conservative so natural 2–3× Indian-language reduplication
    /// (e.g. "haan haan", "chalte chalte", "no no no") never triggers:
    /// - period 1: ≥ 10 consecutive repeats
    /// - period 2–4: ≥ 6 consecutive cycles and ≥ 16 repeated tokens
    /// - period 5–24: ≥ 4 consecutive cycles and ≥ 20 repeated tokens
    public static func detect(in tokens: [Int]) -> Detection? {
        detect(in: tokens[...])
    }

    public static func detect(in tokens: ArraySlice<Int>) -> Detection? {
        let count = tokens.count
        let base = tokens.startIndex
        guard count >= 10 else { return nil }

        for period in 1...24 {
            let minRepeats: Int
            let minTokens: Int
            if period == 1 {
                minRepeats = 10
                minTokens = 10
            } else if period <= 4 {
                minRepeats = 6
                minTokens = 16
            } else {
                minRepeats = 4
                minTokens = 20
            }
            guard count >= max(period * minRepeats, minTokens) else { continue }

            var repeats = 1
            let anchorStart = count - period
            while anchorStart - repeats * period >= 0 {
                let candidateStart = anchorStart - repeats * period
                var matches = true
                for offset in 0..<period {
                    if tokens[base + candidateStart + offset] != tokens[base + anchorStart + offset] {
                        matches = false
                        break
                    }
                }
                if !matches { break }
                repeats += 1
            }

            let repeatedTokens = repeats * period
            if repeats >= minRepeats && repeatedTokens >= minTokens {
                var loopStart = count - repeatedTokens
                while loopStart > 0 && tokens[base + loopStart - 1] == tokens[base + loopStart - 1 + period] {
                    loopStart -= 1
                }
                return Detection(
                    loopStartIndex: loopStart,
                    period: period,
                    repeats: repeats
                )
            }
        }
        return nil
    }

    /// Scans prefixes of `tokens` from `max(10, minLength)` through `tokens.count`
    /// and returns the earliest prefix length where a repetition loop triggers.
    /// Used by batched decoders to match step-by-step detection even when EOS or
    /// a stray token follows the loop inside the same batch.
    public static func detectFirst(
        in tokens: [Int],
        startingAtLength minLength: Int = 10
    ) -> (prefixLength: Int, detection: Detection)? {
        let start = max(10, minLength)
        guard start <= tokens.count else { return nil }
        for length in start...tokens.count {
            if let detection = detect(in: tokens[..<length]) {
                return (length, detection)
            }
        }
        return nil
    }

    /// Returns the clean prefix generated before a tail loop when it is long enough
    /// to preserve meaningful speech.
    public static func salvageablePrefix(
        from tokens: [Int],
        detection: Detection,
        minimumPrefixTokens: Int = 8
    ) -> [Int]? {
        guard detection.loopStartIndex >= minimumPrefixTokens,
              detection.loopStartIndex <= tokens.count else {
            return nil
        }
        return Array(tokens[..<detection.loopStartIndex])
    }

    /// Returns next-token candidates that would extend a recent repetition loop
    /// during the retry-only repetition-guarded decode.
    ///
    /// - Period 1: blocks a 4th consecutive identical token.
    /// - Period 2–`maxPeriod`: blocks completing a 3rd consecutive cycle of the n-gram.
    public static func bannedNextTokens(for tokens: [Int], maxPeriod: Int = 8) -> Set<Int> {
        let count = tokens.count
        guard count >= 3 else { return [] }
        var banned: Set<Int> = []

        let last = tokens[count - 1]
        if tokens[count - 2] == last && tokens[count - 3] == last {
            banned.insert(last)
        }

        if maxPeriod >= 2 {
            for period in 2...maxPeriod {
                let needed = 3 * period - 1
                guard count >= needed else { continue }
                let suffixStart = count - (period - 1)
                let block2Start = suffixStart - period
                let block1Start = block2Start - period
                if tokens[block1Start..<block2Start].elementsEqual(tokens[block2Start..<suffixStart])
                    && tokens[suffixStart..<count].elementsEqual(tokens[block1Start..<(block1Start + period - 1)]) {
                    banned.insert(tokens[block1Start + period - 1])
                }
            }
        }
        return banned
    }

    /// Selects the next token during the retry-only repetition-guarded decode.
    /// Never bans or penalizes `eosID`.
    public static func selectGuardedNextToken(
        logits: UnsafePointer<Float>,
        count: Int,
        generatedTokens: [Int],
        eosID: Int,
        specialCount: Int
    ) -> Int {
        selectGuarded(
            count: count,
            generatedTokens: generatedTokens,
            eosID: eosID,
            specialCount: specialCount,
            logitAt: { logits[$0] }
        )
    }

    public static func selectGuardedNextToken(
        logits: UnsafePointer<Float16>,
        count: Int,
        generatedTokens: [Int],
        eosID: Int,
        specialCount: Int
    ) -> Int {
        selectGuarded(
            count: count,
            generatedTokens: generatedTokens,
            eosID: eosID,
            specialCount: specialCount,
            logitAt: { Float(logits[$0]) }
        )
    }

    public static func selectGuardedNextToken(
        logits: [Float],
        generatedTokens: [Int],
        eosID: Int,
        specialCount: Int
    ) -> Int {
        logits.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return eosID }
            return selectGuardedNextToken(
                logits: base,
                count: buffer.count,
                generatedTokens: generatedTokens,
                eosID: eosID,
                specialCount: specialCount
            )
        }
    }

    private static func selectGuarded(
        count: Int,
        generatedTokens: [Int],
        eosID: Int,
        specialCount: Int,
        logitAt: (Int) -> Float
    ) -> Int {
        guard count > 0 else { return eosID }
        let banned = bannedNextTokens(for: generatedTokens)

        var recentCounts: [Int: Int] = [:]
        let windowStart = max(0, generatedTokens.count - 32)
        for index in windowStart..<generatedTokens.count {
            let token = generatedTokens[index]
            guard token != eosID else { continue }
            recentCounts[token, default: 0] += 1
        }

        let penalty: Float = 1.25
        var bestIdx = -1
        var bestScore = -Float.infinity

        for index in 0..<count {
            if index != eosID && banned.contains(index) { continue }
            var score = logitAt(index)
            guard score.isFinite else { continue }
            if index != eosID, let occurrences = recentCounts[index], occurrences >= 4 {
                score = score > 0 ? score / penalty : score * penalty
            }
            if score > bestScore {
                bestScore = score
                bestIdx = index
            }
        }

        if bestIdx >= 0 { return bestIdx }

        // Fallback if every unbanned candidate was non-finite.
        var fallbackIdx = 0
        var fallbackScore = -Float.infinity
        for index in 0..<count {
            if index != eosID && banned.contains(index) { continue }
            let score = logitAt(index)
            if score > fallbackScore {
                fallbackScore = score
                fallbackIdx = index
            }
        }
        return fallbackIdx
    }
}
