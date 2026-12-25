import AVFoundation
import FluidAudio
import Foundation
import MuesliCore

/// Disk-backed reader for URL-based ASR. Only one window exists
/// at a time; the caller must finish inference before requesting the next one.
final class RecordingAudioWindowReader {
    struct Window {
        let url: URL
        let start: Double
        let end: Double
        let fraction: Double
    }

    private let file: AVAudioFile
    private let directory: URL
    private let capacity: AVAudioFrameCount
    private let overlap: AVAudioFramePosition
    private var finished = false
    private let quietCuts: Bool
    private let minimumSeconds: Double

    init(url: URL, seconds: Double, overlapSeconds: Double, quietCuts: Bool = false, minimumSeconds: Double = 0) throws {
        self.minimumSeconds = minimumSeconds
        self.quietCuts = quietCuts
        file = try AVAudioFile(forReading: url)
        let rate = file.processingFormat.sampleRate
        guard rate.isFinite, rate > 0, file.length > 0,
              seconds.isFinite, overlapSeconds.isFinite,
              seconds > 0, overlapSeconds >= 0, overlapSeconds < seconds,
              rate * seconds >= 1, rate * seconds < Double(UInt32.max) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        capacity = AVAudioFrameCount(rate * seconds)
        overlap = AVAudioFramePosition(rate * overlapSeconds)
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("meeting-replay-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func close() { try? FileManager.default.removeItem(at: directory) }
    deinit { close() }

    func next() throws -> Window? {
        try Task.checkCancellation()
        guard !finished else { return nil }
        let start = file.framePosition
        let rate = file.processingFormat.sampleRate
        var count = AVAudioFrameCount(min(AVAudioFramePosition(capacity), file.length - start))
        if quietCuts, count == capacity, start + Int64(count) < file.length {
            guard let probe = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count) else {
                throw CocoaError(.fileReadTooLarge)
            }
            var samples: [Float] = []
            while samples.count < Int(count) {
                try Task.checkCancellation()
                try file.read(into: probe, frameCount: count - AVAudioFrameCount(samples.count))
                guard probe.frameLength > 0, let channel = probe.floatChannelData?[0] else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(probe.frameLength)))
            }
            count = AVAudioFrameCount(FeedbackCaptureTranscript.quietCut(samples: samples, sampleRate: rate))
            file.framePosition = start
        }
        let url = directory.appendingPathComponent("chunk.wav")
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        try autoreleasepool {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count) else {
                throw CocoaError(.fileReadTooLarge)
            }
            let writer = try AVAudioFile(forWriting: url, settings: file.processingFormat.settings)
            // AVAudioFile can return a short read before EOF (including WAV).
            // Fill this window without accumulating another PCM buffer or
            // accidentally turning the final decoder tail into a tiny ASR chunk.
            var remaining = count
            while remaining > 0 {
                try Task.checkCancellation()
                try file.read(into: buffer, frameCount: remaining)
                guard buffer.frameLength > 0 else { throw CocoaError(.fileReadCorruptFile) }
                try writer.write(from: buffer)
                remaining -= buffer.frameLength
            }
            // Padding is decoder-only: source positions and capture bounds stay real.
            let padding = max(0, Int(rate * minimumSeconds) - Int(count))
            if padding > 0 {
                guard let silence = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                    frameCapacity: AVAudioFrameCount(padding)) else { throw CocoaError(.fileReadTooLarge) }
                silence.frameLength = silence.frameCapacity
                for buffer in UnsafeMutableAudioBufferListPointer(silence.mutableAudioBufferList) {
                    if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
                }
                try writer.write(from: silence)
            }
        }
        let end = file.framePosition
        finished = end == file.length
        if !finished { file.framePosition = max(start + 1, end - overlap) }
        return Window(url: url, start: Double(start) / rate, end: Double(end) / rate,
                      fraction: Double(end) / Double(file.length))
    }
}

/// Direct PCM reader for diarization. Holds at most one source-format window
/// plus a small decode buffer; never writes intermediate audio files.
final class DiarizationPCMWindowReader {
    struct Window {
        let samples: [Float]
        let start: Double
        let end: Double
        let fraction: Double
    }

    private let file: AVAudioFile
    private let buffer: AVAudioPCMBuffer
    private let scratch: AVAudioPCMBuffer
    private let converter = AudioConverter()

    init(url: URL, seconds: Double = RecordedAudioDiarizationSession.windowSeconds) throws {
        file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        let frames = format.sampleRate * seconds
        guard file.length > 0, frames.isFinite, frames >= 1,
              seconds > 0, seconds <= RecordedAudioDiarizationSession.windowSeconds,
              frames < Double(UInt32.max),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let scratch = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.buffer = buffer
        self.scratch = scratch
    }

    func next() throws -> Window? {
        try Task.checkCancellation()
        guard file.framePosition < file.length else { return nil }
        let start = file.framePosition
        let count = AVAudioFrameCount(min(AVAudioFramePosition(buffer.frameCapacity), file.length - start))
        buffer.frameLength = 0
        while buffer.frameLength < count {
            try Task.checkCancellation()
            try file.read(into: scratch, frameCount: min(scratch.frameCapacity, count - buffer.frameLength))
            guard scratch.frameLength > 0,
                  let source = scratch.floatChannelData,
                  let destination = buffer.floatChannelData else {
                throw CocoaError(.fileReadCorruptFile)
            }
            for channel in 0..<Int(buffer.format.channelCount) {
                destination[channel].advanced(by: Int(buffer.frameLength))
                    .update(from: source[channel], count: Int(scratch.frameLength))
            }
            buffer.frameLength += scratch.frameLength
        }
        // FluidAudio directly extracts 16 kHz mono Float32; other input formats
        // convert only this bounded window, not the entire recording.
        let samples = try converter.resampleBuffer(buffer)
        let end = file.framePosition
        let rate = file.processingFormat.sampleRate
        return Window(samples: samples, start: Double(start) / rate,
                      end: Double(end) / rate, fraction: Double(end) / Double(file.length))
    }
}

/// Reuses the loaded models, but never shares speaker identities across jobs.
/// PCM is bounded to the model's native ten-second window; only lightweight
/// speaker/timing output grows with the transcript, not audio or embeddings.
final class RecordedAudioDiarizationSession {
    static let windowSeconds: Double = 10
    static let maximumSpeakers = 128
    private let manager: DiarizerManager
    private var speakers: SpeakerManager

    init(manager: DiarizerManager) {
        self.manager = manager
        speakers = manager.speakerManager
        speakers.reset()
    }

    func process(_ window: DiarizationPCMWindowReader.Window) throws -> [TimedSpeakerSegment] {
        try Task.checkCancellation()
        return try autoreleasepool {
            let result = try withSpeakerState { model in
                try model.performCompleteDiarization(window.samples, sampleRate: 16_000, atTime: window.start)
            }
            return Self.clippedSegments(result.segments, start: window.start, end: window.end)
        }
    }

    func withSpeakerState<T>(_ infer: (DiarizerManager) throws -> T) throws -> T {
        // No await while swapping the model's speaker state. The coordinator
        // serializes inference; restore even on cancellation/model/limit failure.
        try Task.checkCancellation()
        let previous = manager.speakerManager
        manager.speakerManager = speakers
        defer { manager.speakerManager = previous }
        let result = try infer(manager)
        try Task.checkCancellation()
        try Self.validateSpeakerCount(manager.speakerManager.speakerCount)
        speakers = manager.speakerManager
        return result
    }

    static func validateSpeakerCount(_ count: Int) throws {
        // Fail explicitly rather than merging unrelated voices or allowing a
        // noisy recording to grow the embedding database indefinitely. FluidAudio
        // already limits each speaker's raw embedding history to 50 entries.
        guard count <= maximumSpeakers else {
            throw DiarizerError.processingFailed("Speaker tracking exceeded its safety limit.")
        }
    }

    static func clippedSegments(_ segments: [TimedSpeakerSegment], start: Double, end: Double) -> [TimedSpeakerSegment] {
        segments.compactMap { segment in
            let lower = max(Float(start), segment.startTimeSeconds)
            let upper = min(Float(end), segment.endTimeSeconds)
            guard !segment.speakerId.isEmpty, lower.isFinite, upper.isFinite, upper > lower else { return nil }
            return TimedSpeakerSegment(speakerId: segment.speakerId, embedding: [],
                                       startTimeSeconds: lower, endTimeSeconds: upper,
                                       qualityScore: segment.qualityScore)
        }
    }
}

/// Reads only one bounded window at a time. Awaiting inference before the next
/// read provides backpressure even when decoding is much faster than ASR.
actor MeetingRecordingTranscriber {
    static let windowSeconds: Double = 5
    static let overlapSeconds: Double = 0.4
    private static let overlapTokenExpression = try! NSRegularExpression(pattern: #"\p{Han}|[\p{L}\p{N}&&[^\p{Han}]]+|[^\s]"#)
    private static let hanCharacterExpression = try? NSRegularExpression(pattern: #"\p{Han}"#)
    private static let kanaHangulExpression = try? NSRegularExpression(pattern: #"[\p{Hiragana}\p{Katakana}\p{Hangul}]"#)

    func transcribe(
        url: URL,
        preserveWordTimes: Bool = false,
        outputLanguage: String? = nil,
        infer: @Sendable (URL) async throws -> SpeechTranscriptionResult,
        progress: @Sendable (Double, String) async -> Void
    ) async throws -> SpeechTranscriptionResult {
        let reader = try RecordingAudioWindowReader(url: url, seconds: preserveWordTimes ? 60 : Self.windowSeconds, overlapSeconds: Self.overlapSeconds)
        defer { reader.close() }
        var transcript = ""
        var previousWindowText = ""
        var segments: [SpeechSegment] = []
        var hasTokenTimedSegments = false
        while let window = try reader.next() {
            let result = try await infer(window.url)
            try Task.checkCancellation()
            let addition = Self.removingOverlap(
                previous: previousWindowText,
                next: result.text,
                outputLanguage: outputLanguage
            )
            // A silent window breaks the shared-word boundary. Never match text
            // from an earlier, non-overlapping speech region.
            previousWindowText = String(result.text.suffix(400))
            if !addition.isEmpty {
                let joinsHanRun = Self.isChineseOutput(outputLanguage)
                    && ChineseTranscriptionOutput.joinsHanBoundary(previous: transcript, next: addition)
                let separator = transcript.isEmpty || joinsHanRun ? "" : " "
                transcript += separator + addition
                if preserveWordTimes, let words = Self.timedWords(for: addition, in: result.segments, offset: window.start) {
                    segments.append(contentsOf: words)
                } else if let tokens = Self.alignedTokens(
                    result.segments,
                    to: addition,
                    offset: window.start,
                    prependSpaceToFirstWord: !joinsHanRun
                ) {
                    segments.append(contentsOf: tokens)
                    hasTokenTimedSegments = true
                } else {
                    segments.append(SpeechSegment(start: window.start, end: window.end, text: separator + addition))
                }
            }
            try FileManager.default.removeItem(at: window.url)
            let preview = String(transcript.suffix(2_000))
            await progress(window.fraction, ChineseTranscriptionOutput.apply(preview, language: outputLanguage))
        }
        return SpeechTranscriptionResult(
            text: transcript,
            segments: segments,
            hasTokenTimedSegments: hasTokenTimedSegments
        ).convertingChineseOutput(language: outputLanguage)
    }

    /// Maps a window's timed ASR tokens onto its reconciled text, shifted to the
    /// recording timeline. The text decides where words start, because meeting
    /// cleanup trims token whitespace, and it also drops overlapped words and
    /// removed fillers. Each word's first token gets a leading space. Matching
    /// keeps punctuation and signs, so the tokens rebuild the text exactly. Returns
    /// nil when they cannot, such as whole phrases, tokens missing the text's
    /// punctuation, or the untimed placeholders most backends return.
    static func alignedTokens(
        _ tokens: [SpeechSegment],
        to text: String,
        offset: Double,
        prependSpaceToFirstWord: Bool = true
    ) -> [SpeechSegment]? {
        let originals = text.split(whereSeparator: \.isWhitespace).map(String.init)
        var words = originals.map { $0.lowercased() }
        var aligned: [SpeechSegment] = []
        var wordTokens: [SpeechSegment] = []
        var matched = ""

        for token in tokens.reversed() {
            guard let word = words.last else { break }
            guard token.end > token.start else { return nil }
            let tokenText = token.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !tokenText.isEmpty else { continue }
            let part = tokenText.lowercased()
            if !word.hasSuffix(part + matched) {
                wordTokens = []
                matched = ""
                guard word.hasSuffix(part) else { continue }
            }
            wordTokens.append(SpeechSegment(
                start: token.start + offset,
                end: token.end + offset,
                text: tokenText
            ))
            matched = part + matched
            if matched == word {
                // Take the characters from the reconciled text, so cleanup's
                // capitalization survives, while keeping each token's times.
                let cased = casedTokens(Array(wordTokens.reversed()), from: originals[words.count - 1])
                let first = cased[0]
                aligned.append(contentsOf: cased.dropFirst().reversed())
                let prefix = (words.count > 1 || prependSpaceToFirstWord) ? " " : ""
                aligned.append(SpeechSegment(start: first.start, end: first.end, text: prefix + first.text))
                wordTokens = []
                matched = ""
                words.removeLast()
            }
        }
        guard words.isEmpty, !aligned.isEmpty else { return nil }
        return aligned.reversed()
    }

    /// Rewrites a word's tokens, in spoken order, with the matching characters of
    /// `original`. Keeps the token text when a slice does not match it ignoring case.
    private static func casedTokens(_ tokens: [SpeechSegment], from original: String) -> [SpeechSegment] {
        var rest = Substring(original)
        var cased: [SpeechSegment] = []
        for token in tokens {
            let slice = rest.prefix(token.text.count)
            guard slice.lowercased() == token.text.lowercased() else { return tokens }
            cased.append(SpeechSegment(start: token.start, end: token.end, text: String(slice)))
            rest = rest.dropFirst(slice.count)
        }
        return rest.isEmpty ? cased : tokens
    }

    /// Match backwards so deduplicated overlap words and filtered fillers cannot reappear.
    static func timedWords(for text: String, in segments: [SpeechSegment], offset: Double) -> [SpeechSegment]? {
        var remaining = segments[...]
        var matched: [SpeechSegment] = []
        for token in text.split(whereSeparator: \.isWhitespace).reversed() {
            let display = String(token)
            guard let index = remaining.lastIndex(where: { $0.text.caseInsensitiveCompare(display) == .orderedSame }) else { return nil }
            let segment = remaining[index]
            matched.append(SpeechSegment(start: offset + segment.start, end: offset + segment.end, text: display, isCompleteWord: true))
            remaining = remaining[..<index]
        }
        return matched.reversed()
    }

    /// Only reconcile the short shared boundary; never deduplicate the body of a chunk.
    static func removingOverlap(previous: String, next: String, outputLanguage: String? = nil) -> String {
        let previousTail = String(previous.suffix(400))
        if isChineseOutput(outputLanguage),
           supportsHanOverlap(previousTail), supportsHanOverlap(next) {
            // Compare whole Latin words and individual Han characters. Matching
            // a suffix of an English word would drop real speech ("model"/"let").
            func tokens(_ text: String) -> [Substring] {
                let pattern = Self.overlapTokenExpression
                return pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
                    Range($0.range, in: text).map { text[$0] }
                }
            }
            var old = tokens(previousTail)
            while old.last?.first?.isPunctuation == true { old.removeLast() }
            let new = tokens(next)
            for count in (1...16).reversed() where count <= min(old.count, new.count) {
                let prefix = new.prefix(count)
                guard old.suffix(count).elementsEqual(prefix), let last = prefix.last,
                      prefix.filter({ containsHan(String($0)) }).count >= 2
                        || prefix.contains(where: { $0.first?.isLetter == true && !containsHan(String($0)) })
                else { continue }
                var rest = next[last.endIndex...].drop(while: \.isWhitespace)
                if previousTail.last?.isPunctuation == true, rest.first?.isPunctuation == true {
                    rest = rest.dropFirst()
                }
                return String(rest)
            }
        }

        let old = previousTail.split(whereSeparator: \.isWhitespace)
        let new = next.split(whereSeparator: \.isWhitespace)
        func key(_ word: Substring) -> String {
            word.lowercased().trimmingCharacters(in: .punctuationCharacters)
        }
        let limit = min(8, old.count, new.count)
        if limit > 0 {
            for count in stride(from: limit, through: 1, by: -1) {
                if old.suffix(count).map(key) == new.prefix(count).map(key) {
                    return new.dropFirst(count).joined(separator: " ")
                }
            }
        }
        return next.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func supportsHanOverlap(_ text: String) -> Bool {
        guard containsHan(text), let expression = kanaHangulExpression else {
            return false
        }
        let range = NSRange(text.startIndex..., in: text)
        return expression.firstMatch(in: text, range: range) == nil
    }

    private static func isChineseOutput(_ language: String?) -> Bool {
        guard let language = language?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
            return false
        }
        return language == "zh" || language.hasPrefix("zh-")
    }

    private static func containsHan(_ text: String) -> Bool {
        guard !text.isEmpty, let expression = hanCharacterExpression else {
            return false
        }
        let range = NSRange(text.startIndex..., in: text)
        return expression.firstMatch(in: text, range: range) != nil
    }
}

struct MeetingRetranscriptionProgress: Equatable {
    enum Phase: Equatable { case preparing, transcribing, diarizing, summarizing, completed, cancelled, failed }
    var phase: Phase = .preparing
    var fraction: Double = 0
    var preview: String = ""
    var message: String = "Preparing model…"
    var warning: String?
    var isRunning: Bool { phase == .preparing || phase == .transcribing || phase == .diarizing || phase == .summarizing }
}

enum RecordedTranscriptDiarization {
    struct Outcome: Sendable {
        let transcript: String
        let warning: String?
    }

    /// Speaker identification enriches a successful ASR result; it must not
    /// prevent recovery. Cancellation is never treated as a successful fallback.
    static func apply(
        to transcription: SpeechTranscriptionResult,
        identify: @Sendable () async throws -> [TimedSpeakerSegment]
    ) async throws -> Outcome {
        try Task.checkCancellation()
        do {
            let segments = try await identify()
            try Task.checkCancellation()
            let text = AudioFileImportController.formatTranscriptWithSpeakers(
                transcription: transcription, diarizationSegments: segments,
                meetingStart: AudioFileImportController.importedTranscriptTimelineStart()
            )
            return Outcome(transcript: text, warning: nil)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Backends may report cancellation as an ordinary model/network error.
            try Task.checkCancellation()
            fputs("[retranscription] speaker identification unavailable; keeping ASR transcript: \(error)\n", stderr)
            return Outcome(
                transcript: transcription.text.trimmingCharacters(in: .whitespacesAndNewlines),
                warning: "Speaker identification failed. Transcription continued without speaker labels."
            )
        }
    }
}
