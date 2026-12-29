import Foundation

extension Engine {
    /// A word and when it was said, in seconds from the start of the audio (10 ms steps).
    public struct Word: Equatable, Codable, Sendable {
        public let text: String
        public let start: Double
        public let end: Double
        /// As in `WordConfidence`; nil unless asked for.
        public let confidence: Double?

        public init(text: String, start: Double, end: Double, confidence: Double? = nil) {
            self.text = text
            self.start = start
            self.end = end
            self.confidence = confidence
        }
    }

    /// A word and how sure the model was of it, from 0 to 1: the geometric mean of the softmax probabilities of the
    /// tokens that spell it. It isn't calibrated, so 0.9 doesn't mean right nine times in ten.
    public struct WordConfidence: Equatable, Codable, Sendable {
        public let text: String
        public let confidence: Double
    }

    /// A transcript with every word's start and end.
    public struct Transcript: Sendable {
        public let text: String
        /// Each word of `text` that has letters or digits, in order (words of punctuation alone have no time).
        /// In Chinese and Japanese, each of the model's tokens: a character or a few, without the punctuation.
        public let words: [Word]
        /// Every word of `text`, those of punctuation alone too; empty unless asked for. In a language written without
        /// spaces, everything between two spaces counts as one word (`words` has them by token).
        public let wordConfidences: [WordConfidence]
        public let timing: Timing
        /// CPU seconds spent aligning the words, on top of `timing.total`.
        public let alignSeconds: Double
        /// Why words were left out or kept the coarser 80 ms times of the word timestamp head, worded as transformers
        /// words it (`alignment_error`); nil when every word was placed.
        public let alignmentError: String?

        /// The geometric mean of `wordConfidences`; nil when there are none.
        public var meanConfidence: Double? {
            guard !wordConfidences.isEmpty else { return nil }
            return exp(wordConfidences.reduce(0) { $0 + log($1.confidence) } / Double(wordConfidences.count))
        }
    }

    /// Transcribes 16 kHz mono samples in [-1, 1) and, with `timestamps`, times every word with the model's own word
    /// timestamp heads, as transformers' `align_word_timestamps` does. Without timestamps this is exactly
    /// `transcribe(_:mode:language:)`. With them every chunk encodes on the GPU (the heads read two of its blocks, which
    /// the Neural Engine encoder doesn't give back), the same pass feeds the two small heads, and each chunk's words are
    /// aligned on the CPU. Silent chunks are skipped and looping ones decoded again as halves, as without timestamps.
    /// Chinese and Japanese, written without spaces, are timed token by token (a character or a few), as in transformers.
    public func transcribe(_ audio: [Float], mode: Mode = .clean, language: String = "en", timestamps: Bool) throws -> Transcript {
        try transcribe(audio, mode: mode, language: language, timestamps: timestamps, confidence: false)
    }

    /// The same, and with `confidence` how sure the model was of each word. The words stay the same either way.
    public func transcribe(_ audio: [Float], mode: Mode = .clean, language: String = "en", timestamps: Bool = false,
                           confidence: Bool) throws -> Transcript {
        guard timestamps || confidence else {
            let (text, timing) = try transcribe(audio, mode: mode, language: language)
            return Transcript(text: text, words: [], wordConfidences: [], timing: timing, alignSeconds: 0, alignmentError: nil)
        }
        if timestamps && alignment == nil {
            alignment = (try AlignmentHeads(gpu: gpu, model: model), try AlignmentTokenizer(folder: model.folder))
        }
        var out = Detail()
        // Each chunk's times start where the frames of the chunks before it end, as transformers offsets them.
        var offset = 0
        for chunk in chunks(audio) {
            try Task.checkCancellation()
            try detailChunk(chunk, mode: mode, language: language, timestamps: timestamps, confidence: confidence,
                            offset: offset, depth: 0, into: &out)
            offset += chunk.count / model.config.mel.hop
        }
        return Transcript(text: out.texts.joined(separator: Engine.separator(language)), words: out.words, wordConfidences: out.confidences,
                          timing: out.timing, alignSeconds: out.alignSeconds,
                          alignmentError: out.errors.isEmpty ? nil : out.errors.joined(separator: " "))
    }

    /// Force-aligns an existing transcript `text` to a single audio clip (up to 35 s, 16 kHz mono float samples) using
    /// the model's word timestamp heads. Skips the decoder completely, so only the GPU encoder and alignment heads run.
    public func align(_ audio: [Float], text: String, language: String = "en") throws
        -> (words: [Word], timing: Timing, alignSeconds: Double, alignmentError: String?) {
        let maxSamples = Int((model.config.mel.max_clip_s * 16000).rounded())
        guard audio.count <= maxSamples else {
            throw EngineError.unsupported("forced alignment supports clips up to \(Int(model.config.mel.max_clip_s)) s (got \(String(format: "%.1f", Double(audio.count) / 16000)) s)")
        }
        if alignment == nil {
            alignment = (try AlignmentHeads(gpu: gpu, model: model), try AlignmentTokenizer(folder: model.folder))
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              Engine.peakAmplitude(audio[...]) >= Engine.silencePeakThreshold else {
            return ([], Timing(), 0, nil)
        }
        let (T, _, _, T3) = frames(audio.count)
        guard T >= 2 else { return ([], Timing(), 0, nil) }
        var out = Detail()
        try timeWords(text, language: language, T: T, T3: T3, offset: 0, into: &out) { classes in
            // The transcript is already known, so both heads can run in the encoder pass.
            try encodeForAlignment(audio[...], heads: alignment!.heads, classes: classes)
        }
        return (out.words, out.timing, out.alignSeconds, out.errors.first)
    }

    private struct Detail {
        var texts: [String] = [], words: [Word] = [], confidences: [WordConfidence] = [], errors: [String] = []
        var timing = Timing(), alignSeconds = 0.0
    }

    /// One chunk starting `offset` frames into the audio: skipped when silent, split in two at its quietest point near
    /// the middle when the decoder loops or runs out of steps (each half then read on its own), otherwise its words
    /// scored and aligned as asked.
    private func detailChunk(_ chunk: ArraySlice<Float>, mode: Mode, language: String, timestamps: Bool, confidence: Bool,
                             offset: Int, depth: Int, into out: inout Detail) throws {
        guard Engine.peakAmplitude(chunk) >= Engine.silencePeakThreshold else { return }
        let hop = model.config.mel.hop
        let r = try readChunk(chunk, mode: mode, language: language, heads: timestamps ? alignment!.heads : nil, confidence: confidence)
        out.timing.add(r.timing)
        if needsRecovery(chunk, text: r.text, hitCap: r.hitCap, depth: depth) {
            let cut = Engine.quietMidpoint(chunk, win: model.config.mel.min_energy_window)
            try detailChunk(chunk[chunk.startIndex..<cut], mode: mode, language: language, timestamps: timestamps, confidence: confidence,
                            offset: offset, depth: depth + 1, into: &out)
            try detailChunk(chunk[cut..<chunk.endIndex], mode: mode, language: language, timestamps: timestamps, confidence: confidence,
                            offset: offset + (cut - chunk.startIndex) / hop, depth: depth + 1, into: &out)
            return
        }
        let (T, _, _, T3) = frames(chunk.count)
        guard !r.text.isEmpty && T >= 2 else { return }
        if timestamps {
            try timeWords(r.text, language: language, ids: r.ids, probs: r.probs, T: T, T3: T3, offset: offset, into: &out) { classes in
                // The boundary head ran with the encoder. Only the CTC rows depend on the decoded text.
                var timing = Timing()
                let submit = Date()
                let cb = gpu.queue.makeCommandBuffer()!
                let pass = Pass(cb, profiler: profiler)
                try alignment!.heads.encodeCTC(pass, classes: classes, T3: T3)
                pass.end()
                cb.commit()
                timing.cpuEncode = Date().timeIntervalSince(submit)
                cb.waitUntilCompleted()
                if let error = cb.error { throw error }
                timing.encoder = Date().timeIntervalSince(submit)
                return timing
            }
        }
        out.texts.append(r.text)
        out.confidences += detok.confidences(r.ids, probs: r.probs)
    }

    /// Keep both heads in encoder time and charge only tokenization and path finding to CPU alignment. `ids` and
    /// `probs`: the tokens `text` was decoded from and how likely each was, for the words' confidences.
    private func timeWords(_ text: String, language: String, ids: [Int] = [], probs: [Float] = [], T: Int, T3: Int,
                           offset: Int, into out: inout Detail, scoreCTC: ([Int]) throws -> Timing) throws {
        let (heads, tokenizer) = alignment!
        let hop = model.config.mel.hop
        let start = Date()
        var gpuTime = Timing()
        let byToken = WordTimes.isTimedByToken(text, language: language)
        let words = byToken ? detok.tokens(of: text) : WordTimes.splitWords(text)
        let (timed, error) = try WordTimes.align(words: words, tokenizer: tokenizer, heads: heads, T: T, T3: T3) { classes in
            gpuTime = try scoreCTC(classes)
        }
        out.timing.add(gpuTime)
        let confidences = byToken ? detok.confidences(ids, probs: probs, of: words) : detok.confidences(ids, probs: probs)
        func seconds(_ frame: Int) -> Double { (Double((offset + frame) * hop) / 16000 * 100).rounded() / 100 }
        out.words += timed.map {
            Word(text: $0.text, start: seconds($0.start), end: seconds($0.end),
                 confidence: confidences.indices.contains($0.index) ? confidences[$0.index].confidence : nil)
        }
        if let error { out.errors.append(error) }
        out.alignSeconds += Date().timeIntervalSince(start) - gpuTime.total
    }
}
