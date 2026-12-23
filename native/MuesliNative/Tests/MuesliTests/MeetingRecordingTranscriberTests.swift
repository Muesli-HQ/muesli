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

    @Test("a looping Bodhan window is skipped while the rest of the recording is kept")
    func skippedWindow() async throws {
        let url = try recording(seconds: 12)
        defer { try? FileManager.default.removeItem(at: url) }
        let probe = RecordingWindowProbe()
        let skipped = SkippedWindowProbe()
        let result = try await MeetingRecordingTranscriber().transcribe(url: url, infer: { chunk in
            let window = try await probe.infer(chunk)
            if await probe.count == 2 { throw BodhanDecodingPolicy.tokenLimitError }
            return window
        }, skipWindow: { error, start, end in
            guard BodhanDecodingPolicy.isTokenLimitError(error) else { return false }
            await skipped.record(start: start, end: end)
            return true
        }, progress: { value, preview in
            await probe.progress(value, preview: preview)
        })
        #expect(await probe.count == 3)
        #expect(result.text == "window 1 window 3")
        #expect(result.segments.map(\.start) == [0, 9.2])
        let windows = await skipped.windows
        #expect(windows.count == 1)
        #expect(abs((windows.first?.start ?? 0) - 4.6) < 0.001)
        #expect(abs((windows.first?.end ?? 0) - 9.6) < 0.001)
        #expect(await probe.fraction == 1)
        let directory = try #require(await probe.directory)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }

    @Test("only the Bodhan token-limit failure is confined to its window")
    func unrelatedFailureStillEndsReplay() async throws {
        #expect(BodhanDecodingPolicy.isTokenLimitError(BodhanDecodingPolicy.tokenLimitError))
        #expect(throws: (any Error).self) { try BodhanDecodingPolicy.batch.validateCompletion(endedWithEOS: false) }
        #expect(!BodhanDecodingPolicy.isTokenLimitError(CocoaError(.fileReadUnknown)))
        #expect(!BodhanDecodingPolicy.isTokenLimitError(NSError(domain: "BodhanASR", code: 4)))
        #expect(!BodhanDecodingPolicy.isTokenLimitError(CancellationError()))
        let url = try recording(seconds: 12)
        defer { try? FileManager.default.removeItem(at: url) }
        let probe = RecordingWindowProbe()
        do {
            _ = try await MeetingRecordingTranscriber().transcribe(url: url, infer: { chunk in
                _ = try await probe.infer(chunk)
                throw CocoaError(.fileReadUnknown)
            }, skipWindow: { error, _, _ in
                BodhanDecodingPolicy.isTokenLimitError(error)
            }, progress: { _, _ in })
            Issue.record("Expected injected inference failure")
        } catch {}
        #expect(await probe.count == 1)
    }

    @Test("recorded-audio replay drops a looping Bodhan window and reports it")
    func recordedAudioSkipsLoopingWindow() async throws {
        let url = try recording(seconds: 12)
        defer { try? FileManager.default.removeItem(at: url) }
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let skipped = SkippedWindowProbe()
        let coordinator = TranscriptionCoordinator()
        await coordinator.testingInstallASR(prepare: { _ in }, infer: { _, _ in
            let call = calls.withLock { $0 += 1; return $0 }
            if call == 2 { throw BodhanDecodingPolicy.tokenLimitError }
            return SpeechTranscriptionResult(text: call == 1 ? "opening remarks" : "closing remarks", segments: [])
        })
        let result = try await coordinator.transcribeRecordedAudio(
            at: url, backend: .bodhanFlex,
            onSkippedWindow: { start, end in await skipped.record(start: start, end: end) })
        #expect(calls.withLock { $0 } == 3)
        #expect(result.text.localizedCaseInsensitiveContains("opening remarks"))
        #expect(result.text.localizedCaseInsensitiveContains("closing remarks"))
        let windows = await skipped.windows
        #expect(windows.count == 1)
        #expect(abs((windows.first?.start ?? 0) - 4.6) < 0.001)
    }

    @Test("recorded-audio replay reports the token limit when every window loops")
    func recordedAudioFailsWhenEveryWindowLoops() async throws {
        let url = try recording(seconds: 12)
        defer { try? FileManager.default.removeItem(at: url) }
        let skipped = SkippedWindowProbe()
        let coordinator = TranscriptionCoordinator()
        await coordinator.testingInstallASR(prepare: { _ in }, infer: { _, _ in
            throw BodhanDecodingPolicy.tokenLimitError
        })
        do {
            _ = try await coordinator.transcribeRecordedAudio(
                at: url, backend: .bodhanFlex,
                onSkippedWindow: { start, end in await skipped.record(start: start, end: end) })
            Issue.record("Expected the token-limit failure")
        } catch {
            #expect(BodhanDecodingPolicy.isTokenLimitError(error))
        }
        #expect(await skipped.windows.count == 3)
    }

    @Test("recorded-audio replay still ends on an unrelated failure")
    func recordedAudioEndsOnUnrelatedFailure() async throws {
        let url = try recording(seconds: 12)
        defer { try? FileManager.default.removeItem(at: url) }
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let skipped = SkippedWindowProbe()
        let coordinator = TranscriptionCoordinator()
        await coordinator.testingInstallASR(prepare: { _ in }, infer: { _, _ in
            calls.withLock { $0 += 1 }
            throw CocoaError(.fileReadUnknown)
        })
        await #expect(throws: CocoaError.self) {
            try await coordinator.transcribeRecordedAudio(
                at: url, backend: .bodhanFlex,
                onSkippedWindow: { start, end in await skipped.record(start: start, end: end) })
        }
        #expect(calls.withLock { $0 } == 1)
        #expect(await skipped.windows.isEmpty)
    }

    @Test("a looping Bodhan chunk works through its fallback retries", arguments: [
        // loops, language, fallback, other script allowed, language of the failed decode, requests made, recovers
        (1, BodhanLanguage.automatic, BodhanLanguage?.some(.hindi), false, String?.some("en"), ["auto/romanized", "hi/romanized"], true),
        (2, .automatic, .hindi, false, "en", ["auto/romanized", "hi/romanized"], false),
        (1, .automatic, .hindi, false, "hi", ["auto/romanized"], false),
        (1, .hindi, .english, false, "hi", ["hi/romanized", "en/romanized"], true),
        (1, .hindi, .hindi, false, "hi", ["hi/romanized"], false),
        (1, .hindi, nil, false, "hi", ["hi/romanized"], false),
        (2, .automatic, .hindi, true, "en", ["auto/romanized", "hi/romanized", "hi/mixed"], true),
        (3, .automatic, .hindi, true, "en", ["auto/romanized", "hi/romanized", "hi/mixed"], false),
        (1, .hindi, nil, true, "hi", ["hi/romanized", "hi/mixed"], true),
        (1, .automatic, nil, true, "en", ["auto/romanized"], false),
    ])
    func loopingChunkRetries(loops: Int, language: BodhanLanguage, fallback: BodhanLanguage?, script: Bool, failed: String?,
                             requested: [String], recovers: Bool) async throws {
        let url = try recording(seconds: 2)
        defer { try? FileManager.default.removeItem(at: url) }
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let requests = OSAllocatedUnfairLock(initialState: [String]())
        let coordinator = TranscriptionCoordinator()
        await coordinator.testingObserveBodhanRequests { language, mode in
            requests.withLock { $0.append("\(language.rawValue)/\(mode.rawValue)") }
        }
        await coordinator.testingInstallASR(prepare: { _ in }, infer: { _, _ in
            let call = calls.withLock { $0 += 1; return $0 }
            if call <= loops { throw BodhanDecodingPolicy.tokenLimitError(language: failed) }
            return SpeechTranscriptionResult(text: "recovered speech", segments: [])
        })
        do {
            let result = try await coordinator.transcribeMeetingChunk(
                at: url, backend: .bodhanFlex, bodhanLanguage: language,
                bodhanFallbackLanguage: fallback, bodhanFallbackScriptChange: script, bodhanOutputMode: .romanized)
            #expect(recovers)
            #expect(result.text.localizedCaseInsensitiveContains("recovered speech"))
        } catch {
            #expect(!recovers)
            #expect(BodhanDecodingPolicy.isTokenLimitError(error))
        }
        #expect(requests.withLock { $0 } == requested)
    }

    @Test("a fallback retry that fails differently reports the original token-limit failure")
    func fallbackRetryFailureKeepsOriginalError() async throws {
        let url = try recording(seconds: 2)
        defer { try? FileManager.default.removeItem(at: url) }
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let coordinator = TranscriptionCoordinator()
        await coordinator.testingInstallASR(prepare: { _ in }, infer: { _, _ in
            let call = calls.withLock { $0 += 1; return $0 }
            if call == 1 { throw BodhanDecodingPolicy.tokenLimitError(language: "en") }
            throw NSError(domain: "BodhanASR", code: 7)
        })
        do {
            _ = try await coordinator.transcribeMeetingChunk(
                at: url, backend: .bodhanFlex, bodhanLanguage: .automatic,
                bodhanFallbackLanguage: .hindi, bodhanOutputMode: .romanized)
            Issue.record("Expected the token-limit failure")
        } catch {
            #expect(BodhanDecodingPolicy.isTokenLimitError(error))
        }
        #expect(calls.withLock { $0 } == 2)
    }

    @Test("an empty fallback retry leaves the chunk failed so it is still counted as lost")
    func emptyFallbackRetryIsNotARecovery() async throws {
        let url = try recording(seconds: 2)
        defer { try? FileManager.default.removeItem(at: url) }
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let coordinator = TranscriptionCoordinator()
        await coordinator.testingInstallASR(prepare: { _ in }, infer: { _, _ in
            let call = calls.withLock { $0 += 1; return $0 }
            if call == 1 { throw BodhanDecodingPolicy.tokenLimitError(language: "en") }
            return SpeechTranscriptionResult(text: "  ", segments: [])
        })
        do {
            _ = try await coordinator.transcribeMeetingChunk(
                at: url, backend: .bodhanFlex, bodhanLanguage: .automatic,
                bodhanFallbackLanguage: .hindi, bodhanOutputMode: .romanized)
            Issue.record("Expected the token-limit failure")
        } catch {
            #expect(BodhanDecodingPolicy.isTokenLimitError(error))
        }
        #expect(calls.withLock { $0 } == 2)
    }

    @Test("an unrelated chunk failure is not retried")
    func unrelatedChunkFailureIsNotRetried() async throws {
        let url = try recording(seconds: 2)
        defer { try? FileManager.default.removeItem(at: url) }
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let coordinator = TranscriptionCoordinator()
        await coordinator.testingInstallASR(prepare: { _ in }, infer: { _, _ in
            calls.withLock { $0 += 1 }
            throw CocoaError(.fileReadUnknown)
        })
        await #expect(throws: CocoaError.self) {
            try await coordinator.transcribeMeetingChunk(
                at: url, backend: .bodhanFlex, bodhanLanguage: .automatic,
                bodhanFallbackLanguage: .hindi, bodhanOutputMode: .romanized)
        }
        #expect(calls.withLock { $0 } == 1)
    }

    @Test("recorded-audio replay keeps a looping window that its fallback language recovers")
    func recordedAudioRecoversLoopingWindow() async throws {
        let url = try recording(seconds: 12)
        defer { try? FileManager.default.removeItem(at: url) }
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let skipped = SkippedWindowProbe()
        let coordinator = TranscriptionCoordinator()
        await coordinator.testingInstallASR(prepare: { _ in }, infer: { _, _ in
            let call = calls.withLock { $0 += 1; return $0 }
            if call == 2 { throw BodhanDecodingPolicy.tokenLimitError(language: "en") }
            return SpeechTranscriptionResult(text: ["opening remarks", "", "middle remarks", "closing remarks"][call - 1], segments: [])
        })
        let result = try await coordinator.transcribeRecordedAudio(
            at: url, backend: .bodhanFlex, bodhanLanguage: .automatic, bodhanFallbackLanguage: .hindi,
            onSkippedWindow: { start, end in await skipped.record(start: start, end: end) })
        #expect(calls.withLock { $0 } == 4)
        for part in ["opening remarks", "middle remarks", "closing remarks"] {
            #expect(result.text.localizedCaseInsensitiveContains(part))
        }
        #expect(await skipped.windows.isEmpty)
    }

    @Test("skipped windows are reported beside speaker notices")
    func skippedWindowWarning() {
        #expect(MeetingRetranscriptionProgress.warning(
            diarization: nil, skippedWindows: 2, hint: "Set a fallback language in Settings → Meetings to retry them.")
            == "Skipped 2 short segments the model could not transcribe. Set a fallback language in Settings → Meetings to retry them.")
        #expect(MeetingRetranscriptionProgress.warning(diarization: "Speakers unavailable.", skippedWindows: 0, hint: "Unused.")
            == "Speakers unavailable.")
        #expect(MeetingRetranscriptionProgress.skippedSegmentsNotice(0) == nil)
        #expect(MeetingRetranscriptionProgress.skippedSegmentsNotice(1)
            == "Skipped 1 short segment the model could not transcribe.")
        #expect(MeetingRetranscriptionProgress.warning(diarization: nil, skippedWindows: 0) == nil)
        #expect(MeetingRetranscriptionProgress.warning(diarization: "Speakers unavailable.", skippedWindows: 0) == "Speakers unavailable.")
        #expect(MeetingRetranscriptionProgress.warning(diarization: "Speakers unavailable.", skippedWindows: 5)
            == "Speakers unavailable. Skipped 5 short segments the model could not transcribe.")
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
}

private actor RecordingWindowProbe {
    var count = 0
    var maximumDuration: Double = 0
    var maximumFiles = 0
    var maximumPreview = 0
    var fraction: Double = 0
    var directory: URL?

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

private actor SkippedWindowProbe {
    var windows: [(start: Double, end: Double)] = []

    func record(start: Double, end: Double) {
        windows.append((start, end))
    }
}
