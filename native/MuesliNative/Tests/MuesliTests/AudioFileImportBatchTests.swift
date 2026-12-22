import Foundation
import Testing
@testable import MuesliNativeApp

@MainActor
@Suite("Audio file import batch")
struct AudioFileImportBatchTests {
    private let files = ["Review.m4a", "Lunch call.MP3", "Planning.wav"].map {
        URL(fileURLWithPath: "/tmp/meetings/\($0)")
    }

    @Test("one import finishes before the next starts, in selection order")
    func sequentialImports() async {
        var events: [String] = []
        let batch = await AudioFileImportBatch.run(files) { item in
            events.append(item.progressLabel(item.title))
            await Task.yield()
            events.append("Saved")
            return Int64(item.number)
        }
        #expect(events == ["1 of 3 · Review", "Saved", "2 of 3 · Lunch call", "Saved", "3 of 3 · Planning", "Saved"])
        #expect(batch.meetingIDs == [1, 2, 3])
        #expect(batch.failureMessage == nil)
    }

    @Test("a failed recording is named once without losing the other meetings")
    func partialFailure() async {
        let batch = await AudioFileImportBatch.run(files) { item in
            if item.url == files[1] { throw TestError.noAudio }
            return Int64(item.number)
        }
        #expect(batch.meetingIDs == [1, 3])
        #expect(batch.failureMessage == "Imported 2 of 3 files.\nLunch call.MP3 — No audio")
    }

    @Test("a large failed batch reports the total without overflowing the alert")
    func allFailed() async throws {
        let urls = (1...8).map { URL(fileURLWithPath: "/tmp/recording-\($0).wav") }
        let batch = await AudioFileImportBatch.run(urls) { _ in throw TestError.noAudio }
        let message = try #require(batch.failureMessage)
        #expect(message.hasPrefix("Imported 0 of 8 files."))
        #expect(message.contains("recording-5.wav"))
        #expect(!message.contains("recording-6.wav"))
        #expect(message.hasSuffix("And 3 more."))
    }

    @Test("cancelling during a file keeps completed meetings and skips the rest")
    func cancelInFlight() async {
        var started: [Int] = []
        let batch = await AudioFileImportBatch.run(files) { item in
            started.append(item.number)
            if item.number == 2 { throw CancellationError() }
            return Int64(item.number)
        }
        #expect(started == [1, 2])
        #expect(batch.meetingIDs == [1])
        #expect(batch.failureMessage == nil)
    }

    @Test("cancellation also stops the queue when a model call returns normally")
    func cancelledTask() async {
        let batch = await Task { @MainActor in
            await AudioFileImportBatch.run(files) { item in
                withUnsafeCurrentTask { $0?.cancel() }
                return Int64(item.number)
            }
        }.value
        #expect(batch.meetingIDs == [1])
        #expect(batch.failureMessage == nil)
    }

    @Test("shutdown stops queued imports while keeping already-saved meetings")
    func shutdownStopsRemainingFiles() async {
        var isShuttingDown = false
        var started: [Int] = []
        let batch = await AudioFileImportBatch.run(files) { item in
            guard !isShuttingDown else { throw CancellationError() }
            started.append(item.number)
            if item.number == 1 {
                isShuttingDown = true
                return Int64(item.number)
            }
            return Int64(item.number)
        }
        #expect(started == [1])
        #expect(batch.meetingIDs == [1])
        #expect(batch.failureMessage == nil)
    }

    @Test("single-file progress and errors keep their original wording")
    func singleImport() async {
        let batch = await AudioFileImportBatch.run([files[0]]) { item in
            #expect(item.progressLabel("Saving...") == "Saving...")
            throw TestError.noAudio
        }
        #expect(batch.meetingIDs.isEmpty)
        #expect(batch.failureMessage == "No audio")
    }

    @Test("batch preload runs once per backend and Apple Speech language")
    func batchPreloadKeyPolicy() {
        let first = AudioFileImportController.PreloadKey(
            backend: .parakeetUnified,
            appleSpeechLanguage: "en-US"
        )
        let same = AudioFileImportController.PreloadKey(
            backend: .parakeetUnified,
            appleSpeechLanguage: "en-US"
        )
        let differentModel = AudioFileImportController.PreloadKey(
            backend: .parakeetMultilingual,
            appleSpeechLanguage: "en-US"
        )
        let differentLanguage = AudioFileImportController.PreloadKey(
            backend: .parakeetUnified,
            appleSpeechLanguage: "de-DE"
        )

        #expect(AudioFileImportController.shouldPreloadModel(for: first, alreadyPreloaded: nil))
        #expect(!AudioFileImportController.shouldPreloadModel(for: same, alreadyPreloaded: first))
        #expect(AudioFileImportController.shouldPreloadModel(for: differentModel, alreadyPreloaded: first))
        #expect(AudioFileImportController.shouldPreloadModel(for: differentLanguage, alreadyPreloaded: first))
    }

    @Test("dropped file URLs filter non-file links and resolve file-reference URLs")
    func droppedFileURLResolution() throws {
        let tempFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("batch-drop-\(UUID().uuidString).m4a")
        try Data().write(to: tempFile)
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let referenceURL = try #require((tempFile as NSURL).fileReferenceURL())
        let webURL = try #require(URL(string: "https://example.com/call.m4a"))
        let notesURL = URL(fileURLWithPath: "/tmp/notes.txt")

        let dropped = AudioFileImportController.droppedFileURLs(from: [webURL, referenceURL, notesURL])
        #expect(dropped.count == 2)
        #expect(dropped[0].pathExtension == "m4a")
        #expect(AudioFileImportController.isSupportedFileURL(dropped[0]))
        #expect(dropped[1].lastPathComponent == "notes.txt")
    }

    private enum TestError: LocalizedError {
        case noAudio
        var errorDescription: String? { "No audio" }
    }
}
