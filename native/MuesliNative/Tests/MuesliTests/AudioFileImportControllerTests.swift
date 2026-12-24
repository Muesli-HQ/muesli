import Testing
import Foundation
import AVFoundation
import FluidAudio
import MuesliCore
@testable import MuesliNativeApp

@Suite("AudioFileImportController")
struct AudioFileImportControllerTests {
    @Test("floating import progress shows stages rather than percentages")
    func floatingProgressStages() {
        for percent in [0, 1, 50, 88, 100] {
            #expect(AudioFileImportController.floatingProgressLabel("Transcribing audio · \(percent)%") == "Transcribing audio…")
            #expect(AudioFileImportController.floatingProgressLabel("Identifying speakers · \(percent)%") == "Identifying speakers…")
        }
        #expect(AudioFileImportController.floatingProgressLabel("Generating summary...") == "Generating summary...")
    }

    @Test("a finished import reports failures and the files whose transcripts have skipped segments")
    func completionAlert() throws {
        typealias Controller = AudioFileImportController
        let one = "Skipped 1 short segment the model could not transcribe."
        let five = "Skipped 5 short segments the model could not transcribe."
        #expect(Controller.completionAlert(
            failureMessage: nil, selectedCount: 1, importedCount: 1, skipped: [("standup.m4a", 0)]) == nil)
        #expect(Controller.completionAlert(
            failureMessage: nil, selectedCount: 0, importedCount: 0, skipped: []) == nil)

        // One selected file needs no name.
        let single = try #require(Controller.completionAlert(
            failureMessage: nil, selectedCount: 1, importedCount: 1, skipped: [("standup.m4a", 5)]))
        #expect(single.title == "Import Finished With Gaps")
        #expect(single.message == five)

        // A batch names each file with gaps and leaves out the complete ones.
        let batch = try #require(Controller.completionAlert(
            failureMessage: nil, selectedCount: 3, importedCount: 3,
            skipped: [("standup.m4a", 5), ("review.m4a", 0), ("planning.m4a", 1)]))
        #expect(batch.title == "Import Finished With Gaps")
        #expect(batch.message == "standup.m4a: \(five)\nplanning.m4a: \(one)")

        let partial = try #require(Controller.completionAlert(
            failureMessage: "notes.mp3 could not be read.", selectedCount: 3, importedCount: 2,
            skipped: [("standup.m4a", 1), ("review.m4a", 0)]))
        #expect(partial.title == "Some Files Couldn’t Be Imported")
        #expect(partial.message == "notes.mp3 could not be read.\n\nstandup.m4a: \(one)")

        // The only file that imported is still named when others in the batch failed.
        let oneOfTwo = try #require(Controller.completionAlert(
            failureMessage: "notes.mp3 could not be read.", selectedCount: 2, importedCount: 1,
            skipped: [("standup.m4a", 1)]))
        #expect(oneOfTwo.title == "Some Files Couldn’t Be Imported")
        #expect(oneOfTwo.message == "notes.mp3 could not be read.\n\nstandup.m4a: \(one)")

        let failed = try #require(Controller.completionAlert(
            failureMessage: "notes.mp3 could not be read.", selectedCount: 1, importedCount: 0, skipped: []))
        #expect(failed.title == "Import Failed")
        #expect(failed.message == "notes.mp3 could not be read.")
    }

    // MARK: - WAV Conversion Tests

    @Test("convertToWAV produces valid 16kHz mono WAV from valid audio")
    func convertToWAVProducesValidOutput() async throws {
        let sourceURL = try createTestAudioFile(duration: 2.0, sampleRate: 44100, channels: 2)
        defer { try? FileManager.default.removeItem(at: sourceURL) }

        let (wavURL, duration) = try await AudioFileImportController.convertToWAV(sourceURL: sourceURL)
        defer { try? FileManager.default.removeItem(at: wavURL) }

        #expect(duration > 0)
        #expect(duration <= 2.5)  // allow small tolerance

        // Verify the output is a valid WAV with expected format
        let file = try AVAudioFile(forReading: wavURL)
        let format = file.fileFormat
        #expect(format.sampleRate == 16000)
        #expect(format.channelCount == 1)
        #expect(format.commonFormat == .pcmFormatInt16)
        #expect(file.length > 0)
    }

    @Test("convertToWAV throws noAudioTracks for file without audio")
    func convertToWAVThrowsForNoAudio() async throws {
        // Create a minimal file that has no audio tracks (just a temp empty file)
        let tempDir = FileManager.default.temporaryDirectory
        let emptyURL = tempDir.appendingPathComponent("empty_test_\(UUID().uuidString).txt")
        try "not audio".write(to: emptyURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: emptyURL) }

        do {
            _ = try await AudioFileImportController.convertToWAV(sourceURL: emptyURL)
            Issue.record("Expected convertToWAV to throw for non-audio file")
        } catch let error as AudioFileImportController.ImportError {
            #expect(error == .noAudioTracks || error.localizedDescription.contains("audio"))
        } catch {
            // AVAsset may throw other errors for non-media files, which is acceptable
        }
    }

    @Test("convertToWAV handles mono source audio")
    func convertToWAVHandlesMonoSource() async throws {
        let sourceURL = try createTestAudioFile(duration: 1.0, sampleRate: 48000, channels: 1)
        defer { try? FileManager.default.removeItem(at: sourceURL) }

        let (wavURL, duration) = try await AudioFileImportController.convertToWAV(sourceURL: sourceURL)
        defer { try? FileManager.default.removeItem(at: wavURL) }

        #expect(duration > 0)
        let file = try AVAudioFile(forReading: wavURL)
        #expect(file.fileFormat.channelCount == 1)
        #expect(file.fileFormat.sampleRate == 16000)
    }

    @Test("convertToWAV handles already normalized Muesli WAV")
    func convertToWAVHandlesAlreadyNormalizedWAV() async throws {
        let sourceURL = try createTestAudioFile(duration: 1.0, sampleRate: 16000, channels: 1)
        defer { try? FileManager.default.removeItem(at: sourceURL) }

        let (wavURL, duration) = try await AudioFileImportController.convertToWAV(sourceURL: sourceURL)
        defer { try? FileManager.default.removeItem(at: wavURL) }

        #expect(duration > 0.9)
        let file = try AVAudioFile(forReading: wavURL)
        #expect(file.fileFormat.channelCount == 1)
        #expect(file.fileFormat.sampleRate == 16000)
        #expect(file.fileFormat.commonFormat == .pcmFormatInt16)
    }

    @Test("convertToWAV handles short audio clips")
    func convertToWAVHandlesShortAudio() async throws {
        let sourceURL = try createTestAudioFile(duration: 0.5, sampleRate: 44100, channels: 1)
        defer { try? FileManager.default.removeItem(at: sourceURL) }

        let (wavURL, duration) = try await AudioFileImportController.convertToWAV(sourceURL: sourceURL)
        defer { try? FileManager.default.removeItem(at: wavURL) }

        #expect(duration > 0)
        #expect(duration < 1.0)
    }

    @Test("supported file URL validation accepts only importable audio extensions")
    func supportedFileURLValidation() {
        #expect(AudioFileImportController.isSupportedFileURL(URL(fileURLWithPath: "/tmp/test.wav")))
        #expect(AudioFileImportController.isSupportedFileURL(URL(fileURLWithPath: "/tmp/test.MP3")))
        #expect(!AudioFileImportController.isSupportedFileURL(URL(fileURLWithPath: "/tmp/test.txt")))
    }

    // MARK: - Speaker Formatting Tests

    @Test("conversion streams a longer stereo file without duration drift")
    func convertLongStereoFile() async throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("long-import-\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: source) }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000))
        buffer.frameLength = 48_000
        for channel in 0..<2 { buffer.floatChannelData![channel].initialize(repeating: 0.1, count: 48_000) }
        do {
            let writer = try AVAudioFile(forWriting: source, settings: format.settings)
            for _ in 0..<120 { try writer.write(from: buffer) }
        }
        let (wav, _) = try await AudioFileImportController.convertToWAV(sourceURL: source)
        defer { try? FileManager.default.removeItem(at: wav) }
        let result = try AVAudioFile(forReading: wav)
        #expect(abs(Double(result.length) / result.fileFormat.sampleRate - 120) < 0.05)
        #expect(result.fileFormat.commonFormat == .pcmFormatInt16)
        #expect(result.fileFormat.channelCount == 1)
    }

    @Test("incremental conversion supports compressed M4A audio")
    func convertCompressedAudio() async throws {
        let source = try createTestAudioFile(duration: 2, sampleRate: 16_000, channels: 1)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("compressed-import-\(UUID())")
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: directory)
        }
        let compressed = try await MeetingRecordingWriter.persistTemporaryRecordingAsync(from: source, meetingTitle: "Test", startedAt: Date(), supportDirectory: directory, fileFormat: .m4a)
        let (wav, _) = try await AudioFileImportController.convertToWAV(sourceURL: compressed)
        defer { try? FileManager.default.removeItem(at: wav) }
        let result = try AVAudioFile(forReading: wav)
        #expect(abs(Double(result.length) / result.fileFormat.sampleRate - 2) < 0.1)
        #expect(result.fileFormat.commonFormat == .pcmFormatInt16)
    }

    @Test("cancelled conversion leaves its source intact")
    func cancelledConversion() async throws {
        let source = try createTestAudioFile(duration: 1, sampleRate: 48_000, channels: 1)
        defer { try? FileManager.default.removeItem(at: source) }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await AudioFileImportController.convertToWAV(sourceURL: source)
        }
        do { _ = try await task.value; Issue.record("Expected cancellation") }
        catch { #expect(error is CancellationError) }
        #expect(FileManager.default.fileExists(atPath: source.path))
    }

    @Test("formatTranscriptWithSpeakers returns raw text when no segments")
    func formatTranscriptWithSpeakersNoSegments() {
        let result = AudioFileImportController.formatTranscriptWithSpeakers(
            rawText: "Hello world",
            diarizationSegments: [],
            duration: 10.0
        )
        #expect(result == "Hello world")
    }

    @Test("formatTranscriptWithSpeakers returns raw text for single speaker")
    func formatTranscriptWithSpeakersSingleSpeaker() {
        let segments = [
            makeDiarSeg(speakerId: "SPEAKER_0", start: 0, end: 5),
            makeDiarSeg(speakerId: "SPEAKER_0", start: 5, end: 10),
        ]
        let result = AudioFileImportController.formatTranscriptWithSpeakers(
            rawText: "Hello world",
            diarizationSegments: segments,
            duration: 10.0
        )
        #expect(result == "Hello world")
    }

    @Test("formatTranscriptWithSpeakers adds speaker labels for multiple speakers")
    func formatTranscriptWithSpeakersMultipleSpeakers() {
        let segments = [
            makeDiarSeg(speakerId: "SPEAKER_0", start: 0, end: 5),
            makeDiarSeg(speakerId: "SPEAKER_1", start: 5, end: 10),
        ]
        let transcription = SpeechTranscriptionResult(
            text: "Hello world\nHi there",
            segments: [
                SpeechSegment(start: 0, end: 4, text: "Hello world"),
                SpeechSegment(start: 6, end: 9, text: "Hi there"),
            ]
        )
        let result = AudioFileImportController.formatTranscriptWithSpeakers(
            transcription: transcription,
            diarizationSegments: segments,
            meetingStart: localMidnight()
        )
        #expect(result.contains("Speaker 1: Hello world"))
        #expect(result.contains("Speaker 2: Hi there"))
        #expect(!result.contains("## Speaker Segments"))
    }

    @Test("formatTranscriptWithSpeakers falls back to raw text without ASR segments")
    func formatTranscriptWithSpeakersFallsBackWithoutASRSegments() {
        let segments = [
            makeDiarSeg(speakerId: "SPEAKER_0", start: 0, end: 5),
            makeDiarSeg(speakerId: "SPEAKER_1", start: 5, end: 10),
        ]
        let result = AudioFileImportController.formatTranscriptWithSpeakers(
            transcription: SpeechTranscriptionResult(text: "Hello world", segments: []),
            diarizationSegments: segments,
            meetingStart: Date(timeIntervalSince1970: 0)
        )
        #expect(result == "Hello world")
    }

    @Test("formatTranscriptWithSpeakers preserves timestamped text")
    func formatTranscriptWithSpeakersPreservesTimestampedText() {
        let segments = [
            makeDiarSeg(speakerId: "SPEAKER_0", start: 0, end: 5),
            makeDiarSeg(speakerId: "SPEAKER_1", start: 5, end: 10),
        ]
        let timestampedText = "[00:00] Speaker 1: Hello\n[00:05] Speaker 2: Hi there"
        let result = AudioFileImportController.formatTranscriptWithSpeakers(
            rawText: timestampedText,
            diarizationSegments: segments,
            duration: 10.0
        )
        // Should preserve the original timestamped text
        #expect(result == timestampedText)
    }

    // MARK: - Time Formatting Tests

    @Test("format time interval under one hour")
    func formatTimeIntervalUnderHour() {
        // Test via formatTranscriptWithSpeakers which uses internal formatting
        let segments = [
            makeDiarSeg(speakerId: "SPEAKER_0", start: 65.0, end: 125.0),
            makeDiarSeg(speakerId: "SPEAKER_1", start: 125.0, end: 185.0),
        ]
        let transcription = SpeechTranscriptionResult(
            text: "First\nSecond",
            segments: [
                SpeechSegment(start: 65, end: 66, text: "First"),
                SpeechSegment(start: 125, end: 126, text: "Second"),
            ]
        )
        let result = AudioFileImportController.formatTranscriptWithSpeakers(
            transcription: transcription,
            diarizationSegments: segments,
            meetingStart: localMidnight()
        )
        #expect(result.contains("00:01:05"))
        #expect(result.contains("00:02:05"))
    }

    @Test("format time interval over one hour")
    func formatTimeIntervalOverHour() {
        let segments = [
            makeDiarSeg(speakerId: "SPEAKER_0", start: 3661.0, end: 3720.0),
            makeDiarSeg(speakerId: "SPEAKER_1", start: 7200.0, end: 7260.0),
        ]
        let transcription = SpeechTranscriptionResult(
            text: "First\nSecond",
            segments: [
                SpeechSegment(start: 3661, end: 3662, text: "First"),
                SpeechSegment(start: 7200, end: 7201, text: "Second"),
            ]
        )
        let result = AudioFileImportController.formatTranscriptWithSpeakers(
            transcription: transcription,
            diarizationSegments: segments,
            meetingStart: localMidnight()
        )
        #expect(result.contains("01:01:01"))
        #expect(result.contains("02:00:00"))
    }

    @Test("raw-text compatibility formatter preserves text without timestamped ASR segments")
    func rawTextCompatibilityFormatterPreservesText() {
        let segments = [
            makeDiarSeg(speakerId: "SPEAKER_0", start: 0, end: 5),
            makeDiarSeg(speakerId: "SPEAKER_1", start: 5, end: 10),
        ]
        let result = AudioFileImportController.formatTranscriptWithSpeakers(
            rawText: "Test transcript",
            diarizationSegments: segments,
            duration: 10.0
        )
        #expect(result.contains("Test transcript"))
    }

    // MARK: - Helpers

    /// Creates a test audio file with a sine wave tone.
    private func createTestAudioFile(
        duration: TimeInterval,
        sampleRate: Double,
        channels: Int
    ) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("test_audio_\(UUID().uuidString).wav")

        let format = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: sampleRate,
            channels: AVAudioChannelCount(channels),
            interleaved: false
        )!

        let frameCount = AVAudioFrameCount(duration * sampleRate)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
            throw NSError(domain: "Test", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to create buffer"])
        }
        buffer.frameLength = frameCount

        // Fill with a 440Hz sine wave
        let frequency: Float = 440.0
        if let channelData = buffer.int16ChannelData {
            for frame in 0..<Int(frameCount) {
                let sample = Int16(sin(2.0 * .pi * frequency * Float(frame) / Float(sampleRate)) * 16000)
                for ch in 0..<channels {
                    channelData[ch][frame] = sample
                }
            }
        }

        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: false)
        try file.write(from: buffer)

        return url
    }

    private func makeDiarSeg(speakerId: String, start: Float, end: Float) -> TimedSpeakerSegment {
        TimedSpeakerSegment(
            speakerId: speakerId,
            embedding: [],
            startTimeSeconds: start,
            endTimeSeconds: end,
            qualityScore: 1.0
        )
    }

    private func localMidnight() -> Date {
        Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 0))
    }
}
