import Accelerate
import Foundation

/// What an engine has to do itself: read one chunk, up to 35 s. The rest of a transcription is the same for every model
/// and lives here: cutting long recordings, skipping silence, and reading a chunk again in halves when the decoder loops.
protocol ChunkModel: SpeechModel {
    /// One chunk's text, its timing, and whether the decoder ran to its length cap without an end token.
    func transcribeChunk(_ audio: ArraySlice<Float>, mode: Engine.Mode, language: String) throws -> (String, Engine.Timing, Bool)
    /// `prepareBeamSearch` has been called by then.
    func transcribeChunkBeam(_ audio: ArraySlice<Float>, mode: Engine.Mode, language: String, beamWidth: Int, marginTau: Float,
                             lengthAlpha: Double, maxBeamTokens: Int?, isCancelled: () -> Bool) throws -> Engine.BeamResult
}

extension ChunkModel {
    /// The recording in pieces the model can read.
    func chunks(_ audio: [Float]) -> [ArraySlice<Float>] {
        let limit = Int((config.mel.max_clip_s - config.mel.overlap_s) * 16000)
        return audio.count <= limit ? [audio[...]] : Engine.split(audio, config: config.mel)
    }

    func transcribeChunks(_ chunks: [ArraySlice<Float>], mode: Engine.Mode, language: String) throws -> (text: String, timing: Engine.Timing) {
        var timing = Engine.Timing()
        var texts: [String] = []
        for chunk in chunks {
            try Task.checkCancellation()
            let (text, t) = try transcribeGuarded(chunk, mode: mode, language: language, depth: 0)
            timing.add(t)
            if !text.isEmpty { texts.append(text) }
        }
        return (texts.joined(separator: Engine.separator(language)), timing)
    }

    /// One chunk, skipped when silent, and decoded again as two halves (split at the quietest point near the middle)
    /// when the decoder loops or runs to its length cap without an end token.
    func transcribeGuarded(_ chunk: ArraySlice<Float>, mode: Engine.Mode, language: String, depth: Int) throws -> (String, Engine.Timing) {
        guard Engine.peakAmplitude(chunk) >= Engine.silencePeakThreshold else { return ("", Engine.Timing()) }
        let (text, t, hitCap) = try transcribeChunk(chunk, mode: mode, language: language)
        if needsRecovery(chunk, text: text, hitCap: hitCap, depth: depth) {
            return try recover(chunk, mode: mode, language: language, depth: depth, spent: t)
        }
        return (text, t)
    }

    func needsRecovery(_ chunk: ArraySlice<Float>, text: String, hitCap: Bool, depth: Int) -> Bool {
        (hitCap || (!text.isEmpty && Engine.hasLoop(text))) && depth < Engine.maxRecoveryDepth
            && chunk.count >= 2 * Engine.minRecoverySplitSamples
    }

    func recover(_ chunk: ArraySlice<Float>, mode: Engine.Mode, language: String, depth: Int, spent: Engine.Timing) throws -> (String, Engine.Timing) {
        let cut = Engine.quietMidpoint(chunk, win: config.mel.min_energy_window)
        let (leftText, leftT) = try transcribeGuarded(chunk[chunk.startIndex..<cut], mode: mode, language: language, depth: depth + 1)
        let (rightText, rightT) = try transcribeGuarded(chunk[cut..<chunk.endIndex], mode: mode, language: language, depth: depth + 1)
        var total = spent
        total.add(leftT)
        total.add(rightT)
        total.tokens = leftT.tokens + rightT.tokens
        let combined = [leftText, rightText].filter { !$0.isEmpty }.joined(separator: Engine.separator(language))
        return (combined, total)
    }

    func transcribeChunksBeam(_ chunks: [ArraySlice<Float>], mode: Engine.Mode, language: String, beamWidth: Int, marginTau: Float,
                              lengthAlpha: Double, maxBeamTokens: Int?, isCancelled: () -> Bool) throws -> Engine.BeamResult {
        try prepareBeamSearch()
        var texts: [String] = [], greedyTexts: [String] = []
        var minMargin: Float = 1e9, anyBeam = false
        var totalTiming = Engine.Timing()
        var tokens = 0
        var reachedEnd = true
        for chunk in chunks {
            guard Engine.peakAmplitude(chunk) >= Engine.silencePeakThreshold else { continue }
            if isCancelled() { throw CancellationError() }
            let r = try transcribeChunkBeam(chunk, mode: mode, language: language, beamWidth: beamWidth, marginTau: marginTau,
                                            lengthAlpha: lengthAlpha, maxBeamTokens: maxBeamTokens, isCancelled: isCancelled)
            totalTiming.add(r.timing)
            tokens += r.tokens
            reachedEnd = reachedEnd && r.reachedEnd
            if !r.text.isEmpty { texts.append(r.text) }
            if !r.greedyText.isEmpty { greedyTexts.append(r.greedyText) }
            if r.minMargin < minMargin { minMargin = r.minMargin }
            if r.didBeam { anyBeam = true }
        }
        let sep = Engine.separator(language)
        return Engine.BeamResult(text: texts.joined(separator: sep), greedyText: greedyTexts.joined(separator: sep),
                                 minMargin: minMargin, didBeam: anyBeam, timing: totalTiming, tokens: tokens, reachedEnd: reachedEnd)
    }

    /// `keepWarm`: `transcribe` skips silence, so this reads a second of it and drops the text.
    func transcribeSilence() throws {
        _ = try transcribeChunk([Float](repeating: 0, count: 16000)[...], mode: .clean, language: "en")
    }
}

extension Engine {
    /// Chunk texts join with a space, except in languages written without spaces between words.
    static func separator(_ language: String) -> String { language == "zh" || language == "ja" ? "" : " " }

    static let silencePeakThreshold: Float = 1e-3  // -60 dBFS
    fileprivate static let minRecoverySplitSamples = 4 * 16000

    /// The most tokens a chunk's text can have: 25 a second (two per 80 ms encoder frame), several times faster than
    /// speech, and a few more for very short chunks. A decoder that gets there has lost the audio.
    static func tokenCap(encoderFrames: Int) -> Int { 2 * encoderFrames + 16 }

    fileprivate static let maxRecoveryDepth = 2

    static func peakAmplitude(_ samples: ArraySlice<Float>) -> Float {
        guard !samples.isEmpty else { return 0 }
        var peak: Float = 0
        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            vDSP_maxmgv(base, 1, &peak, vDSP_Length(buf.count))
        }
        return peak
    }

    /// Detects autoregressive repetition loops (e.g. a 1–4 word phrase repeating ≥ 5 times in a row,
    /// or a 1–8 word n-gram repeating enough to dominate the decoded window).
    public static func hasLoop(_ text: String) -> Bool {
        let words = text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" }).map(String.init)
        guard words.count >= 10 else { return false }
        for span in 1...4 where words.count >= span * 5 {
            var run = 1
            var i = span
            while i + span <= words.count {
                if words[i..<(i + span)] == words[(i - span)..<i] {
                    run += 1
                    if run >= 5 { return true }
                    i += span
                } else {
                    run = 1
                    i += 1
                }
            }
        }
        for span in 2...min(8, words.count / 3) {
            var counts: [String: Int] = [:]
            var maxCount = 0
            for i in 0...(words.count - span) {
                let key = words[i..<(i + span)].joined(separator: " ")
                let c = (counts[key] ?? 0) + 1
                counts[key] = c
                if c > maxCount { maxCount = c }
            }
            if maxCount >= 4 && maxCount * span * 2 >= words.count { return true }
        }
        return false
    }

    /// Finds the lowest-energy cut point near the midpoint of `chunk` for loop/cap recovery.
    static func quietMidpoint(_ chunk: ArraySlice<Float>, win: Int) -> Int {
        let base = chunk.startIndex, count = chunk.count
        let mid = base + count / 2
        let halfSearch = min(count / 4, 2 * 16000)
        let start = max(base + count / 4, mid - halfSearch)
        let end = min(base + count - count / 4, mid + halfSearch)
        guard end - start > win else { return mid }
        var best = Float.infinity, split = mid
        var i = start
        while i + win <= end {
            var e: Float = 0
            for j in 0..<win { let v = chunk[i + j]; e += v * v }
            if e < best { best = e; split = i + win / 2 }
            i += win
        }
        return split
    }

    /// Splits long audio at its quietest point near each 35 s boundary, as Cohere's feature extractor does.
    static func split(_ audio: [Float], config c: Model.Config.Mel) -> [ArraySlice<Float>] {
        let chunk = Int((c.max_clip_s * 16000).rounded()), context = Int((c.overlap_s * 16000).rounded())
        let win = c.min_energy_window
        var out: [ArraySlice<Float>] = []
        var idx = 0
        while idx < audio.count {
            if idx + chunk >= audio.count { out.append(audio[idx...]); break }
            let start = max(idx, idx + chunk - context), end = min(idx + chunk, audio.count)
            var split = idx + chunk
            if end > start {
                if end - start <= win {
                    split = (start + end) / 2
                } else {
                    var best = Float.infinity
                    split = start
                    var i = 0
                    while i < end - start - win {
                        var e: Float = 0
                        for j in 0..<win { let v = audio[start + i + j]; e += v * v }
                        e = (e / Float(win)).squareRoot()
                        if e < best { best = e; split = start + i }
                        i += win
                    }
                }
            }
            split = max(idx + 1, min(split, audio.count))
            out.append(audio[idx..<split])
            idx = split
        }
        return out
    }
}
