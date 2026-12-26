import AVFoundation
import Foundation
import FluidAudio
import MuesliCore
import os
import Testing
@testable import MuesliNativeApp

@Suite("Bounded meeting recording transcription")
struct MeetingRecordingTranscriberTests {
    @Test("Muesli Lite transcribes synthetic speech through saved-meeting replay",
          .enabled(if: ProcessInfo.processInfo.environment["MUESLI_LITE_REPLAY_FIXTURE"] != nil))
    func liteReplayFixture() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["MUESLI_LITE_REPLAY_FIXTURE"])
        let result = try await MeetingRecordingTranscriber().transcribe(url: URL(fileURLWithPath: path)) { chunk in
            let text = try await MuesliProASR.transcribe(url: chunk, model: .lite, cleanup: false)
            return SpeechTranscriptionResult(text: text, segments: [])
        } progress: { _, _ in }
        #expect(result.text.localizedCaseInsensitiveContains("meeting"))
    }

    @Test("Long Canary translation uses the installed model and a speech fixture",
          .enabled(if: ProcessInfo.processInfo.environment["MUESLI_CANARY_TRANSLATION_WAV"] != nil))
    func canaryTranslationFixture() async throws {
        guard #available(macOS 15, *) else { return }
        let env = ProcessInfo.processInfo.environment
        let clip = URL(fileURLWithPath: try #require(env["MUESLI_CANARY_TRANSLATION_WAV"]))
        let audio = try AVAudioFile(forReading: clip)
        try #require(Double(audio.length) / audio.fileFormat.sampleRate > 15)
        let directory = URL(fileURLWithPath: try #require(env["MUESLI_CANARY_MODEL_DIR"]))
        // Optionally exercise a fresh install without touching the user's shared models.
        let plan = env["MUESLI_CANARY_TEST_MODELS_ROOT"].map {
            FluidCatalogModel.sileroPlan(modelsRoot: URL(fileURLWithPath: $0))
        } ?? FluidCatalogModel.sileroPlan()
        _ = try await ManagedASRModelDownloader.downloadIfNeeded(plan)
        try #require(plan.isAvailableLocally())
        let model = try await FluidCatalogRuntime(.canary, directory: directory, sileroPlan: plan)
        for pair in ["en-en", "en-fr"] {
            let result = try await ManagedASRModelDownloader.$localOnly.withValue(true) {
                try await model.decode(clip, pair)
            }
            #expect(!result.text.isEmpty)
        }
    }

    @Test("Filler cleanup keeps source word timing through punctuation and overlap trimming")
    func cleanedWordIdentity() throws {
        func clean(_ tokens: [String]) -> SpeechTranscriptionResult {
            let words = tokens.enumerated().map { index, token in
                SpeechSegment(start: Double(index), end: Double(index) + 0.04, text: token, isCompleteWord: true)
            }
            return FillerWordFilter.cleanMeetingWords(.init(text: TranscriptionEngineArtifactsFilter.apply(tokens.joined(separator: " ")), segments: words))
        }
        let repeated = clean(["before", "kind", "kind", "of,", "yes"])
        #expect(repeated.text == "Before kind, yes")
        let rest = MeetingRecordingTranscriber.removingOverlap(previous: "before", next: repeated.text)
        let timed = try #require(MeetingRecordingTranscriber.timedWords(for: rest, in: repeated.segments, offset: 60))
        #expect(timed.map(\.text) == ["kind,", "yes"])
        #expect(timed.map(\.start) == [61, 64])
        let separateComma = clean(["before", "kind", "of", ",", "yes"])
        #expect(separateComma.text == "Before, yes")
        #expect(separateComma.segments.map(\.start) == [0, 4])
        let leading = clean(["kind", "of,", "yes"])
        #expect(leading.text == "Yes")
        #expect(leading.segments.map(\.start) == [2])
    }

    @Test("Retained words preserve absolute turn times after overlap and filler removal")
    func preserveWordTimes() throws {
        let words = ["hello", "hello", "um", "again"].enumerated().map {
            SpeechSegment(start: Double($0.offset), end: Double($0.offset + 1), text: $0.element)
        }
        let timed = try #require(MeetingRecordingTranscriber.timedWords(for: "Hello again", in: words, offset: 59.6))
        #expect(timed.map(\.text) == ["Hello", "again"])
        #expect(timed.map(\.start) == [60.6, 62.6])
        let adjacent = [SpeechSegment(start: 0, end: 0.2, text: "in", isCompleteWord: true),
                        SpeechSegment(start: 0.19, end: 0.4, text: "New")]
        let transcript = TranscriptFormatter.merge(micSegments: [], systemSegments: adjacent, meetingStart: .now)
        #expect(transcript.hasSuffix("in New"))
        #expect(MeetingRecordingTranscriber.timedWords(for: "missing", in: words, offset: 0) == nil)
    }

    @Test("Meeting replay and diarization decode mono and stereo PCM at common recording rates",
          arguments: [16_000.0, 44_100.0, 48_000.0])
    func directPCM(rate: Double) throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("direct-pcm-\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let channels: AVAudioChannelCount = rate == 16_000 ? 1 : 2
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels))
        let frames = Int(rate * 20.25)
        func sample(_ i: Int) -> Float { Float(sin(Double(i) * 2 * .pi * 200 / rate) * 0.25) }
        do {
            let writer = try AVAudioFile(forWriting: url, settings: format.settings)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096))
            var offset = 0
            while offset < frames {
                let count = min(4096, frames - offset)
                buffer.frameLength = AVAudioFrameCount(count)
                for channel in 0..<Int(channels) {
                    for i in 0..<count { buffer.floatChannelData![channel][i] = sample(offset + i) }
                }
                try writer.write(from: buffer)
                offset += count
            }
        }
        let replay = try RecordingAudioWindowReader(url: url, seconds: 1, overlapSeconds: 0)
        defer { replay.close() }
        let chunk = try #require(try replay.next())
        let asrSamples = try MuesliProASR.loadAudioSamples(from: chunk.url)
        try #require(abs(asrSamples.count - 16_000) <= 1)
        #expect(abs(asrSamples[2_020] - 0.25) < 0.02)

        let reader = try DiarizationPCMWindowReader(url: url)
        var end = 0.0
        var count = 0
        while let window = try reader.next() {
            #expect(window.start == end)
            #expect(window.samples.count <= 160_000)
            #expect(abs(Double(window.samples.count) / 16_000 - (window.end - window.start)) < 0.01)
            #expect(window.samples.allSatisfy { $0.isFinite })
            if rate == 16_000 {
                let start = Int((window.start * rate).rounded())
                #expect(window.samples.enumerated().allSatisfy { $0.element == sample(start + $0.offset) })
            }
            end = window.end
            count += 1
        }
        #expect(count == 3)
        #expect(abs(end - 20.25) < 0.0001)
        #expect(try reader.next() == nil)
    }

    @Test("direct PCM reader honors cancellation before reading")
    func directPCMCancellation() async throws {
        let url = try recording(seconds: 1)
        defer { try? FileManager.default.removeItem(at: url) }
        let task = Task {
            let reader = try DiarizationPCMWindowReader(url: url)
            withUnsafeCurrentTask { $0?.cancel() }
            #expect(throws: CancellationError.self) { try reader.next() }
        }
        try await task.value
    }

    @Test("replay windows preserve every PCM sample without duplication", arguments: [5.0, 10.0])
    func windowSampleIntegrity(seconds: Double) throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sample-integrity-\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        func sample(_ index: Int) -> Float { Float(index % 8191) / 8192 }
        do {
            let writer = try AVAudioFile(forWriting: url, settings: format.settings)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000))
            buffer.frameLength = 16_000
            for second in 0..<21 {
                for i in 0..<16_000 { buffer.floatChannelData![0][i] = sample(second * 16_000 + i) }
                try writer.write(from: buffer)
            }
        }
        let reader = try RecordingAudioWindowReader(url: url, seconds: seconds, overlapSeconds: seconds == 5 ? 0.4 : 0)
        defer { reader.close() }
        while let window = try reader.next() {
            let file = try AVAudioFile(forReading: window.url)
            let start = Int((window.start * 16_000).rounded())
            #expect(file.length == AVAudioFramePosition(((window.end - window.start) * 16_000).rounded()))
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096))
            while file.framePosition < file.length {
                let offset = Int(file.framePosition)
                try file.read(into: buffer, frameCount: 4096)
                try #require(buffer.frameLength > 0)
                #expect((0..<Int(buffer.frameLength)).allSatisfy { buffer.floatChannelData![0][$0] == sample(start + offset + $0) })
            }
        }
    }

    @Test("optional diarization failures preserve successful ASR with a warning")
    func optionalDiarizationFallback() async throws {
        let transcription = SpeechTranscriptionResult(text: "Recovered transcript", segments: [])
        for error in [DiarizerError.notInitialized, .processingFailed("timeout"), .memoryAllocationFailed] {
            let result = try await RecordedTranscriptDiarization.apply(to: transcription) { throw error }
            #expect(result.transcript == transcription.text)
            #expect(result.warning?.contains("without speaker labels") == true)
        }
    }

    @Test("diarization cancellation never becomes successful raw-text fallback")
    func optionalDiarizationCancellation() async {
        let transcription = SpeechTranscriptionResult(text: "Do not save", segments: [])
        do {
            _ = try await RecordedTranscriptDiarization.apply(to: transcription) { throw CancellationError() }
            Issue.record("Expected cancellation")
        } catch { #expect(error is CancellationError) }
        let task = Task {
            try await RecordedTranscriptDiarization.apply(to: transcription) {
                withUnsafeCurrentTask { $0?.cancel() }
                throw DiarizerError.processingFailed("cancelled backend operation")
            }
        }
        do {
            _ = try await task.value
            Issue.record("Expected wrapped cancellation")
        } catch { #expect(error is CancellationError) }
    }

    @Test("successful speaker identification returns labelled text without a warning")
    func optionalDiarizationSuccess() async throws {
        let transcription = SpeechTranscriptionResult(text: "Hello Goodbye", segments: [
            SpeechSegment(start: 0, end: 2, text: "Hello"),
            SpeechSegment(start: 3, end: 5, text: "Goodbye"),
        ])
        let result = try await RecordedTranscriptDiarization.apply(to: transcription) {
            [
                TimedSpeakerSegment(speakerId: "1", embedding: [], startTimeSeconds: 0, endTimeSeconds: 2, qualityScore: 1),
                TimedSpeakerSegment(speakerId: "2", embedding: [], startTimeSeconds: 3, endTimeSeconds: 5, qualityScore: 1),
            ]
        }
        #expect(result.transcript.contains("Speaker 1: Hello"))
        #expect(result.transcript.contains("Speaker 2: Goodbye"))
        #expect(result.warning == nil)
    }

    private func recording(seconds: Int) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("retry-test-\(UUID()).wav")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000))
        buffer.frameLength = 16_000
        buffer.floatChannelData![0].initialize(repeating: 0, count: 16_000)
        let writer = try AVAudioFile(forWriting: url, settings: format.settings)
        for _ in 0..<seconds { try writer.write(from: buffer) }
        return url
    }

    @Test("an hour recording is decoded sequentially into bounded temporary windows")
    func hourRecording() async throws {
        let url = try recording(seconds: 3_600)
        defer { try? FileManager.default.removeItem(at: url) }
        let probe = RecordingWindowProbe()
        let result = try await MeetingRecordingTranscriber().transcribe(url: url, infer: { chunk in
            try await probe.infer(chunk)
        }, progress: { value, preview in
            await probe.progress(value, preview: preview)
        })
        #expect(await probe.count > 720)
        #expect(await probe.maximumDuration <= 5.001)
        #expect(await probe.maximumFiles == 1)
        #expect(await probe.fraction == 1)
        #expect(await probe.maximumPreview <= 2_000)
        #expect(result.segments.last?.end == 3_600)
        let directory = try #require(await probe.directory)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }

    @Test("inference failure cleans temporary windows and keeps source audio")
    func failureCleanup() async throws {
        let url = try recording(seconds: 12)
        defer { try? FileManager.default.removeItem(at: url) }
        let probe = RecordingWindowProbe()
        do {
            _ = try await MeetingRecordingTranscriber().transcribe(url: url, infer: { chunk in
                _ = try await probe.infer(chunk)
                throw CocoaError(.fileReadUnknown)
            }, progress: { _, _ in })
            Issue.record("Expected injected inference failure")
        } catch {}
        #expect(await probe.count == 1)
        #expect(FileManager.default.fileExists(atPath: url.path))
        let directory = try #require(await probe.directory)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }

    @Test("cancellation stops before another window is decoded")
    func cancellation() async throws {
        let url = try recording(seconds: 12)
        defer { try? FileManager.default.removeItem(at: url) }
        let probe = RecordingWindowProbe()
        let task = Task {
            try await MeetingRecordingTranscriber().transcribe(url: url, infer: { chunk in
                _ = try await probe.infer(chunk)
                try await Task.sleep(for: .seconds(30))
                return SpeechTranscriptionResult(text: "unexpected", segments: [])
            }, progress: { _, _ in })
        }
        for _ in 0..<200 {
            if await probe.count > 0 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        task.cancel()
        do { _ = try await task.value; Issue.record("Expected cancellation") }
        catch { #expect(error is CancellationError) }
        #expect(await probe.count == 1)
        let directory = try #require(await probe.directory)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }

    @Test("overlap joins shared boundary words without removing a later repetition")
    func overlap() {
        #expect(MeetingRecordingTranscriber.removingOverlap(previous: "we will review this tomorrow.", next: "this tomorrow and review this tomorrow again") == "and review this tomorrow again")
        #expect(MeetingRecordingTranscriber.removingOverlap(previous: "first topic", next: "second topic") == "second topic")
        #expect(MeetingRecordingTranscriber.removingOverlap(previous: "我们喜欢头发", next: "头发设计", outputLanguage: "zh-TW") == "设计")
        #expect(MeetingRecordingTranscriber.removingOverlap(previous: "我们使用ChatGPT", next: "使用ChatGPT继续", outputLanguage: "zh-TW") == "继续")
        #expect(MeetingRecordingTranscriber.removingOverlap(previous: "我们喜欢头发。", next: "头发！设计", outputLanguage: "zh-TW") == "设计")
        #expect(MeetingRecordingTranscriber.removingOverlap(previous: "这是 beta", next: "and 中文", outputLanguage: "zh-TW") == "and 中文")
        #expect(MeetingRecordingTranscriber.removingOverlap(previous: "我们用 model", next: "let's 继续", outputLanguage: "zh-TW") == "let's 继续")
        #expect(MeetingRecordingTranscriber.removingOverlap(previous: "我们说 some time", next: "sometime 再讨论", outputLanguage: "zh") == "sometime 再讨论")
        #expect(MeetingRecordingTranscriber.removingOverlap(previous: "我们看了", next: "了后来", outputLanguage: "zh-TW") == "了后来")
        #expect(MeetingRecordingTranscriber.removingOverlap(previous: "我们喜欢头发", next: "头发设计", outputLanguage: "zh") == "设计")
        #expect(MeetingRecordingTranscriber.removingOverlap(previous: "我们喜欢头发", next: "头发设计", outputLanguage: "en") == "头发设计")
    }

    @Test("Traditional replay converts phrase context across windows and retains timing")
    func traditionalReplayWindowBoundary() async throws {
        let url = try recording(seconds: 11)
        defer { try? FileManager.default.removeItem(at: url) }
        let probe = ReplayPhraseProbe(texts: ["头", "发", ""])

        let result = try await MeetingRecordingTranscriber().transcribe(
            url: url,
            outputLanguage: "zh-TW",
            infer: { _ in await probe.next() },
            progress: { _, _ in }
        )

        #expect(result.text == "頭髮")
        #expect(result.segments.map(\.text) == ["頭", "髮"])
        #expect(result.segments.map(\.start) == [0, 4.6])
        #expect(result.segments.map(\.end) == [5, 9.6])
    }

    @Test("Simplified replay deduplicates and joins Han window boundaries")
    func simplifiedReplayWindowBoundary() async throws {
        let url = try recording(seconds: 11)
        defer { try? FileManager.default.removeItem(at: url) }
        let probe = ReplayPhraseProbe(texts: ["我们喜欢头发", "头发设计", ""])

        let result = try await MeetingRecordingTranscriber().transcribe(
            url: url,
            outputLanguage: "zh",
            infer: { _ in await probe.next() },
            progress: { _, _ in }
        )

        #expect(result.text == "我们喜欢头发设计")
        #expect(result.segments.map(\.text) == ["我们喜欢头发", "设计"])
        #expect(result.segments.map(\.start) == [0, 4.6])
        #expect(result.segments.map(\.end) == [5, 9.6])
    }

    @Test("diarization reads an hour in ten-second windows without overlap or retained PCM")
    func diarizationWindows() throws {
        let url = try recording(seconds: 3_601)
        defer { try? FileManager.default.removeItem(at: url) }
        let reader = try DiarizationPCMWindowReader(url: url)
        var end: Double = 0
        var count = 0
        while let window = try reader.next() {
            #expect(window.start == end)
            #expect(window.end - window.start <= 10)
            #expect(window.samples.count <= 160_000)
            #expect(window.samples.count == Int(((window.end - window.start) * 16_000).rounded()))
            end = window.end
            count += 1
        }
        #expect(count == 361)
        #expect(end == 3_601)
    }

    @Test("diarization clips padded tail, drops embeddings and bounds speaker tracking")
    func diarizationBounds() throws {
        let segments = [
            TimedSpeakerSegment(speakerId: "1", embedding: [1, 2], startTimeSeconds: 9, endTimeSeconds: 20, qualityScore: 1),
            TimedSpeakerSegment(speakerId: "2", embedding: [3, 4], startTimeSeconds: 15, endTimeSeconds: 20, qualityScore: 1),
        ]
        let result = RecordedAudioDiarizationSession.clippedSegments(segments, start: 10, end: 11)
        #expect(result.count == 1)
        #expect(result.first?.startTimeSeconds == 10)
        #expect(result.first?.endTimeSeconds == 11)
        #expect(result.first?.embedding.isEmpty == true)
        try RecordedAudioDiarizationSession.validateSpeakerCount(128)
        #expect(throws: (any Error).self) { try RecordedAudioDiarizationSession.validateSpeakerCount(129) }
        #expect(MeetingRetranscriptionProgress(phase: .diarizing).isRunning)
    }

    @Test("mixed-speaker ASR windows are not attributed entirely to one voice")
    func mixedSpeakerWindow() {
        let result = AudioFileImportController.formatTranscriptWithSpeakers(
            transcription: SpeechTranscriptionResult(text: "hello goodbye", segments: [
                SpeechSegment(start: 0, end: 5, text: "hello goodbye"),
            ]),
            diarizationSegments: [
                TimedSpeakerSegment(speakerId: "1", embedding: [], startTimeSeconds: 0, endTimeSeconds: 2, qualityScore: 1),
                TimedSpeakerSegment(speakerId: "2", embedding: [], startTimeSeconds: 2, endTimeSeconds: 5, qualityScore: 1),
            ], meetingStart: Date(timeIntervalSince1970: 0)
        )
        #expect(result.contains("Multiple speakers: hello goodbye"))
        #expect(!result.contains("Speaker 1: hello goodbye"))
    }

    @Test("speaker identities persist within replay but are isolated from other recordings")
    func speakerIsolation() throws {
        let manager = DiarizerManager()
        let embedding = [Float](repeating: 1, count: 256)
        manager.speakerManager.upsertSpeaker(id: "existing", currentEmbedding: embedding, duration: 10)
        let first = RecordedAudioDiarizationSession(manager: manager)
        let id = try first.withSpeakerState { model in
            #expect(model.speakerManager.speakerCount == 0)
            return try #require(model.speakerManager.assignSpeaker(embedding, speechDuration: 3)?.id)
        }
        #expect(manager.speakerManager.speakerIds == ["existing"])
        try first.withSpeakerState { model in
            #expect(model.speakerManager.assignSpeaker(embedding, speechDuration: 3)?.id == id)
            #expect(model.speakerManager.speakerCount == 1)
        }
        let second = RecordedAudioDiarizationSession(manager: manager)
        try second.withSpeakerState { model in #expect(model.speakerManager.speakerCount == 0) }
        #expect(throws: (any Error).self) {
            try first.withSpeakerState { model in
                model.speakerManager.reset()
                throw CocoaError(.fileReadUnknown)
            }
        }
        #expect(manager.speakerManager.speakerIds == ["existing"])
        try first.withSpeakerState { model in #expect(model.speakerManager.speakerIds == [id]) }
    }

    @Test("diarizer limit and cancellation restore shared model state")
    func speakerStateFailure() throws {
        let manager = DiarizerManager()
        let session = RecordedAudioDiarizationSession(manager: manager)
        #expect(throws: (any Error).self) {
            try session.withSpeakerState { model in
                for index in 0...RecordedAudioDiarizationSession.maximumSpeakers {
                    model.speakerManager.upsertSpeaker(id: String(index), currentEmbedding: [Float](repeating: 1, count: 256), duration: 2)
                }
            }
        }
        #expect(manager.speakerManager.speakerCount == 0)
        #expect(throws: CancellationError.self) {
            try session.withSpeakerState { _ in throw CancellationError() }
        }
        try session.withSpeakerState { model in #expect(model.speakerManager.speakerCount == 0) }
    }

    @Test("retained M4A replay fills bounded windows and preserves its final tail")
    func compressedReplay() async throws {
        let source = try recording(seconds: 23)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("diarization-m4a-\(UUID())")
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: directory)
        }
        let compressed = try await MeetingRecordingWriter.persistTemporaryRecordingAsync(
            from: source, meetingTitle: "Test", startedAt: Date(), supportDirectory: directory, fileFormat: .m4a
        )
        let reader = try DiarizationPCMWindowReader(url: compressed)
        var end: Double = 0
        var count = 0
        while let window = try reader.next() {
            #expect(window.start == end)
            #expect(window.end - window.start <= 10)
            #expect(!window.samples.isEmpty && window.samples.count <= 160_000)
            end = window.end
            count += 1
        }
        #expect(count == 3)
        #expect(abs(end - 23) < 0.1)
    }

    @Test("skipping a looping window keeps neighbors, resets overlap boundary, and cleans temp dir")
    func skipWindowResetsOverlapAndCleansUp() async throws {
        let url = try recording(seconds: 15)
        defer { try? FileManager.default.removeItem(at: url) }
        let probe = RecordingWindowProbe()
        let skipped = OSAllocatedUnfairLock<[(Double, Double)]>(initialState: [])
        let result = try await MeetingRecordingTranscriber().transcribe(
            url: url,
            infer: { chunk in
                let index = try await probe.recordWindow(chunk)
                switch index {
                case 1: return SpeechTranscriptionResult(text: "alpha beta", segments: [])
                case 2: throw BodhanDecodingPolicy.tokenLimitError
                case 3: return SpeechTranscriptionResult(text: "beta gamma", segments: [])
                default: return SpeechTranscriptionResult(text: "", segments: [])
                }
            },
            skipWindow: { error, start, end in
                guard BodhanDecodingPolicy.isTokenLimitError(error) else { return false }
                skipped.withLock { $0.append((start, end)) }
                return true
            },
            progress: { _, _ in }
        )
        #expect(skipped.withLock { $0.count } == 1)
        // Because window 2 was skipped, previousWindowText was reset so "beta" is not deduplicated.
        #expect(result.text == "alpha beta beta gamma")
        let directory = try #require(await probe.directory)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }

    @Test("unrelated failure and cancellation abort replay")
    func unrelatedAndCancellationAbortEvenWithSkipWindow() async throws {
        let url = try recording(seconds: 12)
        defer { try? FileManager.default.removeItem(at: url) }
        let skipCalled = OSAllocatedUnfairLock(initialState: false)
        do {
            _ = try await MeetingRecordingTranscriber().transcribe(
                url: url,
                infer: { _ in throw CocoaError(.fileReadUnknown) },
                skipWindow: { error, _, _ in
                    skipCalled.withLock { $0 = true }
                    return BodhanDecodingPolicy.isTokenLimitError(error)
                },
                progress: { _, _ in }
            )
            Issue.record("Expected CocoaError")
        } catch let error as CocoaError {
            #expect(error.code == .fileReadUnknown)
        }
        #expect(skipCalled.withLock { $0 })

        let cancelSkipCalled = OSAllocatedUnfairLock(initialState: false)
        do {
            _ = try await MeetingRecordingTranscriber().transcribe(
                url: url,
                infer: { _ in throw CancellationError() },
                skipWindow: { _, _, _ in
                    cancelSkipCalled.withLock { $0 = true }
                    return true
                },
                progress: { _, _ in }
            )
            Issue.record("Expected CancellationError")
        } catch is CancellationError {}
        #expect(!cancelSkipCalled.withLock { $0 })
    }

    @Test("Bodhan Flex replay uses 12s quiet-cut windows, skips looping window, throws on all-loop, and propagates unrelated errors")
    func bodhanFlexReplayIntegration() async throws {
        let url = try recording(seconds: 25)
        defer { try? FileManager.default.removeItem(at: url) }

        // 1. 25s WAV uses 3 quiet-cut 12s windows (not 6 windows of 5s)
        let coordinator1 = TranscriptionCoordinator()
        let windowCount = OSAllocatedUnfairLock(initialState: 0)
        await coordinator1.testingInstallASR(prepare: { _ in }, infer: { _, _ in
            let n = windowCount.withLock { $0 += 1; return $0 }
            return SpeechTranscriptionResult(text: "segment \(n)", segments: [])
        })
        let ok = try await coordinator1.transcribeRecordedAudio(at: url, backend: .bodhanFlex)
        #expect(windowCount.withLock { $0 } == 3)
        #expect(ok.text == "Segment 1 Segment 2 Segment 3")

        // 2. Skips one looping window and reports via onSkippedWindow and onReplayStats
        let coordinator2 = TranscriptionCoordinator()
        let call2 = OSAllocatedUnfairLock(initialState: 0)
        let skipped2 = OSAllocatedUnfairLock<[(Double, Double)]>(initialState: [])
        let stats2 = OSAllocatedUnfairLock<RecordedAudioReplayStats?>(initialState: nil)
        await coordinator2.testingInstallASR(prepare: { _ in }, infer: { _, _ in
            let n = call2.withLock { $0 += 1; return $0 }
            if n == 2 { throw BodhanDecodingPolicy.tokenLimitError }
            return SpeechTranscriptionResult(text: "kept \(n)", segments: [])
        })
        let partial = try await coordinator2.transcribeRecordedAudio(
            at: url, backend: .bodhanFlex,
            onSkippedWindow: { start, end in skipped2.withLock { $0.append((start, end)) } },
            onReplayStats: { stats in stats2.withLock { $0 = stats } }
        )
        #expect(partial.text == "Kept 1 Kept 3")
        #expect(skipped2.withLock { $0.count } == 1)
        #expect(stats2.withLock { $0 } == RecordedAudioReplayStats(processedWindows: 3, skippedWindows: 1))

        // 3. Throws tokenLimitError when every window loops and reports stats
        let coordinator3 = TranscriptionCoordinator()
        let stats3 = OSAllocatedUnfairLock<RecordedAudioReplayStats?>(initialState: nil)
        await coordinator3.testingInstallASR(prepare: { _ in }, infer: { _, _ in
            throw BodhanDecodingPolicy.tokenLimitError
        })
        do {
            _ = try await coordinator3.transcribeRecordedAudio(
                at: url, backend: .bodhanFlex,
                onReplayStats: { stats in stats3.withLock { $0 = stats } }
            )
            Issue.record("Expected tokenLimitError")
        } catch {
            #expect(BodhanDecodingPolicy.isTokenLimitError(error))
        }
        #expect(stats3.withLock { $0 } == RecordedAudioReplayStats(processedWindows: 3, skippedWindows: 3))

        // 4. Propagates unrelated error without calling onSkippedWindow
        let coordinator4 = TranscriptionCoordinator()
        let skipped4 = OSAllocatedUnfairLock(initialState: 0)
        await coordinator4.testingInstallASR(prepare: { _ in }, infer: { _, _ in
            throw CocoaError(.fileReadUnknown)
        })
        do {
            _ = try await coordinator4.transcribeRecordedAudio(
                at: url, backend: .bodhanFlex,
                onSkippedWindow: { _, _ in skipped4.withLock { $0 += 1 } }
            )
            Issue.record("Expected CocoaError")
        } catch let error as CocoaError {
            #expect(error.code == .fileReadUnknown)
        }
        #expect(skipped4.withLock { $0 } == 0)
    }

    @Test("Bodhan replay propagates partial loss once per window without double counting or false cross-window dedup")
    func bodhanReplayPartialLossPropagation() async throws {
        let url = try recording(seconds: 25)
        defer { try? FileManager.default.removeItem(at: url) }

        // 1. Window 2 returns salvaged partial text -> counted once (processed=3, skipped=1), onSkippedWindow called once,
        // and repeated opening word in window 3 is NOT deduplicated against partial window 2.
        let coordinator1 = TranscriptionCoordinator()
        let call1 = OSAllocatedUnfairLock(initialState: 0)
        let skipped1 = OSAllocatedUnfairLock<[(Double, Double)]>(initialState: [])
        let stats1 = OSAllocatedUnfairLock<RecordedAudioReplayStats?>(initialState: nil)
        await coordinator1.testingInstallASR(prepare: { _ in }, infer: { _, _ in
            let n = call1.withLock { $0 += 1; return $0 }
            if n == 2 {
                return SpeechTranscriptionResult(text: "partial repeat", segments: [], hasPartialLoss: true)
            }
            if n == 3 {
                return SpeechTranscriptionResult(text: "repeat continues", segments: [])
            }
            return SpeechTranscriptionResult(text: "opening line", segments: [])
        })
        let result1 = try await coordinator1.transcribeRecordedAudio(
            at: url, backend: .bodhanFlex,
            onSkippedWindow: { start, end in skipped1.withLock { $0.append((start, end)) } },
            onReplayStats: { stats in stats1.withLock { $0 = stats } }
        )
        #expect(result1.hasPartialLoss)
        #expect(result1.text == "Opening line Partial repeat Repeat continues")
        #expect(skipped1.withLock { $0.count } == 1)
        #expect(stats1.withLock { $0 } == RecordedAudioReplayStats(processedWindows: 3, skippedWindows: 1))

        // 2. All windows return empty partial loss -> throws tokenLimitError with processed=3, skipped=3
        let coordinator2 = TranscriptionCoordinator()
        let stats2 = OSAllocatedUnfairLock<RecordedAudioReplayStats?>(initialState: nil)
        await coordinator2.testingInstallASR(prepare: { _ in }, infer: { _, _ in
            SpeechTranscriptionResult(text: "", segments: [], hasPartialLoss: true)
        })
        do {
            _ = try await coordinator2.transcribeRecordedAudio(
                at: url, backend: .bodhanFlex,
                onReplayStats: { stats in stats2.withLock { $0 = stats } }
            )
            Issue.record("Expected tokenLimitError")
        } catch {
            #expect(BodhanDecodingPolicy.isTokenLimitError(error))
        }
        #expect(stats2.withLock { $0 } == RecordedAudioReplayStats(processedWindows: 3, skippedWindows: 3))
    }

    @Test("usesBodhanAutoLIDPrior enables rolling prior when Core falls back from Flex-only languages")
    func bodhanAutoLIDPriorCoreFallback() {
        #expect(TranscriptionCoordinator.usesBodhanAutoLIDPrior(backend: .bodhanCore, language: .haryanvi))
        #expect(TranscriptionCoordinator.usesBodhanAutoLIDPrior(backend: .bodhanCoreInt8, language: .haryanvi))
        #expect(TranscriptionCoordinator.usesBodhanAutoLIDPrior(backend: .bodhanCore, language: .chhattisgarhi))
        #expect(TranscriptionCoordinator.usesBodhanAutoLIDPrior(backend: .bodhanCoreInt8, language: .chhattisgarhi))
        #expect(TranscriptionCoordinator.usesBodhanAutoLIDPrior(backend: .bodhanCore, language: .automatic))
        #expect(TranscriptionCoordinator.usesBodhanAutoLIDPrior(backend: .bodhanFlex, language: .automatic))
        #expect(TranscriptionCoordinator.usesBodhanAutoLIDPrior(backend: .bodhanFlexInt8, language: .automatic))

        #expect(!TranscriptionCoordinator.usesBodhanAutoLIDPrior(backend: .bodhanFlex, language: .haryanvi))
        #expect(!TranscriptionCoordinator.usesBodhanAutoLIDPrior(backend: .bodhanFlexInt8, language: .chhattisgarhi))
        #expect(!TranscriptionCoordinator.usesBodhanAutoLIDPrior(backend: .bodhanCore, language: .hindi))
        #expect(!TranscriptionCoordinator.usesBodhanAutoLIDPrior(backend: .whisperSmall, language: .automatic))
    }

    @Test("exceedsHighSkipRatio requires at least 3 skips and strictly more than 30%")
    func highSkipRatioThresholds() {
        #expect(!MeetingRecordingTranscriber.exceedsHighSkipRatio(skippedWindows: 0, processedWindows: 1))
        #expect(!MeetingRecordingTranscriber.exceedsHighSkipRatio(skippedWindows: 2, processedWindows: 2))
        #expect(!MeetingRecordingTranscriber.exceedsHighSkipRatio(skippedWindows: 2, processedWindows: 3))
        #expect(!MeetingRecordingTranscriber.exceedsHighSkipRatio(skippedWindows: 3, processedWindows: 10))
        #expect(MeetingRecordingTranscriber.exceedsHighSkipRatio(skippedWindows: 3, processedWindows: 9))
        #expect(MeetingRecordingTranscriber.exceedsHighSkipRatio(skippedWindows: 4, processedWindows: 10))
    }

    @Test("skipped segments notices format singular, plural, and combined diarization warnings")
    func skippedSegmentsNotices() {
        #expect(MeetingRetranscriptionProgress.skippedSegmentsNotice(0) == nil)
        #expect(MeetingRetranscriptionProgress.skippedSegmentsNotice(1)
                == "Skipped 1 short segment the model could not transcribe.")
        #expect(MeetingRetranscriptionProgress.skippedSegmentsNotice(5)
                == "Skipped 5 short segments the model could not transcribe.")

        #expect(MeetingRetranscriptionProgress.warning(diarization: nil, skippedWindows: 0) == nil)
        #expect(MeetingRetranscriptionProgress.warning(diarization: "No speakers.", skippedWindows: 0) == "No speakers.")
        #expect(MeetingRetranscriptionProgress.warning(diarization: nil, skippedWindows: 1)
                == "Skipped 1 short segment the model could not transcribe.")
        #expect(MeetingRetranscriptionProgress.warning(diarization: "No speakers.", skippedWindows: 5)
                == "No speakers. Skipped 5 short segments the model could not transcribe.")
    }
}

private actor RecordingWindowProbe {
    var count = 0
    var maximumDuration: Double = 0
    var maximumFiles = 0
    var maximumPreview = 0
    var fraction: Double = 0
    var directory: URL?

    func recordWindow(_ url: URL) throws -> Int {
        count += 1
        directory = url.deletingLastPathComponent()
        return count
    }

    func infer(_ url: URL) throws -> SpeechTranscriptionResult {
        let file = try AVAudioFile(forReading: url)
        count += 1
        maximumDuration = max(maximumDuration, Double(file.length) / file.processingFormat.sampleRate)
        directory = url.deletingLastPathComponent()
        maximumFiles = max(maximumFiles, try FileManager.default.contentsOfDirectory(atPath: directory!.path).count)
        return SpeechTranscriptionResult(text: "window \(count)", segments: [])
    }

    func progress(_ value: Double, preview: String) {
        #expect(value >= fraction)
        fraction = value
        maximumPreview = max(maximumPreview, preview.count)
    }
}

private actor ReplayPhraseProbe {
    private let texts: [String]
    private var index = 0

    init(texts: [String]) {
        self.texts = texts
    }

    func next() -> SpeechTranscriptionResult {
        defer { index += 1 }
        let text = index < texts.count ? texts[index] : ""
        return SpeechTranscriptionResult(text: text, segments: [])
    }
}
