import Foundation
import LocalVQEBridge
import Testing
@testable import MuesliNativeApp

@Suite("MeetingNeuralAec")
struct MeetingNeuralAecTests {

    @Test("LocalVQE defaults to one inference thread")
    func localVQEDefaultsToOneInferenceThread() {
        #expect(LocalVQEAudioProcessor.defaultThreadCount == 1)
    }

    @Test("bundle candidates prefer Contents/Resources in packaged apps")
    func candidateURLsPreferResourceDirectory() throws {
        let fixture = try makeTemporaryAppBundle()
        defer { fixture.cleanup() }
        let appBundle = fixture.bundle
        let candidates = MeetingAecModelBundle.candidateURLs(mainBundle: appBundle)

        #expect(candidates.count >= 2)
        #expect(candidates[0].path == appBundle.resourceURL?
            .appendingPathComponent(MeetingAecModelBundle.bundleName, isDirectory: true).path)
        #expect(candidates[1].path == appBundle.bundleURL
            .appendingPathComponent(MeetingAecModelBundle.bundleName, isDirectory: true).path)
    }

    @Test("resolver loads packaged app bundle from Contents/Resources")
    func resolverLoadsResourceBundle() throws {
        let fixture = try makeTemporaryAppBundle()
        defer { fixture.cleanup() }
        let appBundle = fixture.bundle
        let resourceBundleURL = try createResourceBundle(
            at: appBundle.resourceURL!.appendingPathComponent(MeetingAecModelBundle.bundleName, isDirectory: true)
        )

        let resolved = try MeetingAecModelBundle.resolve(mainBundle: appBundle)

        #expect(resolved.bundleURL.standardizedFileURL == resourceBundleURL.standardizedFileURL)
    }

    @Test("resolver falls back to app-root bundle when needed")
    func resolverFallsBackToBundleRoot() throws {
        let fixture = try makeTemporaryAppBundle()
        defer { fixture.cleanup() }
        let appBundle = fixture.bundle
        let rootBundleURL = try createResourceBundle(
            at: appBundle.bundleURL.appendingPathComponent(MeetingAecModelBundle.bundleName, isDirectory: true)
        )

        let resolved = try MeetingAecModelBundle.resolve(mainBundle: appBundle)

        #expect(resolved.bundleURL.standardizedFileURL == rootBundleURL.standardizedFileURL)
    }

    @Test("delay estimator finds delayed mic echo")
    func delayEstimatorFindsDelayedMicEcho() throws {
        let estimator = MeetingAecDelayEstimator()
        let delaySamples = 3_840 // 240ms at 16kHz
        let sampleCount = estimator.windowSamples + estimator.maxCandidateDelaySamples + 4_000
        var system = [Float](repeating: 0, count: sampleCount)
        var mic = [Float](repeating: 0, count: sampleCount)

        for start in stride(from: 4_000, to: estimator.windowSamples - 8_000, by: 12_000) {
            for offset in 0..<3_200 {
                let value = Float(sin(Double(offset) * 0.04)) * 0.25
                system[start + offset] = value
                mic[start + delaySamples + offset] += value * 0.55
            }
        }

        let result = try #require(estimator.estimate(
            micHistory: mic,
            micHistoryStartSample: 0,
            systemHistory: system,
            systemHistoryStartSample: 0,
            comparableEndSample: estimator.windowSamples
        ))

        #expect(result.delayMs == 240)
        #expect(result.score > 0.9)
    }

    @Test("delay estimator median smooths recent estimates")
    func delayEstimatorMedianSmoothsRecentEstimates() {
        #expect(MeetingAecDelayEstimator.recencyWeightedMedianDelay(from: [
            makeDelayResult(delayMs: 0),
            makeDelayResult(delayMs: 240),
            makeDelayResult(delayMs: 240),
        ]) == 3_840)
        #expect(MeetingAecDelayEstimator.recencyWeightedMedianDelay(from: [
            makeDelayResult(delayMs: 80),
            makeDelayResult(delayMs: 80),
            makeDelayResult(delayMs: 400),
        ]) == 6_400)
    }

    @Test("micHistory stays bounded at retentionSamples when system audio is absent")
    func micHistoryBoundedWithoutSystemAudio() {
        let processor = PassthroughAecProcessor(frameSize: 256)
        let aec = MeetingNeuralAec(preloadedProcessor: processor)
        aec.resetForStreaming()
        let estimator = MeetingAecDelayEstimator()
        let retentionSamples = estimator.windowSamples + estimator.maxCandidateDelaySamples
        let chunkSize = 1_600
        let chunk = [Float](repeating: 0.1, count: chunkSize)

        for _ in 0..<((retentionSamples * 5) / chunkSize) {
            _ = aec.processStreamingMic(chunk)
        }

        #expect(aec.micHistoryCount <= retentionSamples + chunkSize)
    }

    @Test("systemHistory stays bounded at retentionSamples when mic audio is absent")
    func systemHistoryBoundedWithoutMicAudio() {
        let aec = MeetingNeuralAec()
        let estimator = MeetingAecDelayEstimator()
        let retentionSamples = estimator.windowSamples + estimator.maxCandidateDelaySamples
        let chunkSize = 1_600
        let chunk = [Float](repeating: 0.1, count: chunkSize)

        for _ in 0..<((retentionSamples * 5) / chunkSize) {
            aec.feedSystemSamples(chunk)
        }

        #expect(aec.diagnosticsSnapshot.bufferedSystemSamples <= retentionSamples + chunkSize)
    }

    @Test("delay estimator exposes finer shared candidate grid")
    func delayEstimatorCandidateGridIncludesFineRange() {
        let candidates = MeetingAecDelayEstimator.defaultCandidateDelaysMs
        #expect(candidates.contains(360))
        #expect(candidates.contains(400))
        #expect(candidates.contains(440))
        #expect(candidates.contains(480))
        #expect(candidates.contains(520))
        #expect(candidates.contains(560))
        #expect(candidates.contains(600))
    }

    @Test("LocalVQE bridge rejects empty model path")
    func localVQEBridgeRejectsEmptyModelPath() {
        var error = [CChar](repeating: 0, count: 512)
        let context = muesli_localvqe_create("", "", 2, &error, Int32(error.count))
        #expect(context == nil)
        #expect(String(cString: error).contains("model path"))
    }

    @Test("LocalVQE bridge reports missing library path")
    func localVQEBridgeReportsMissingLibraryPath() throws {
        let modelURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("missing-\(UUID().uuidString).gguf")
        try Data().write(to: modelURL)
        var error = [CChar](repeating: 0, count: 512)
        let context = muesli_localvqe_create(
            modelURL.path,
            "/tmp/muesli-missing-localvqe-\(UUID().uuidString).dylib",
            2,
            &error,
            Int32(error.count)
        )
        #expect(context == nil)
        #expect(String(cString: error).contains("Could not load LocalVQE library"))
    }

    @Test("streaming AEC emits original sample count after flush")
    func streamingAecFlushPreservesSampleCount() {
        let processor = PassthroughAecProcessor(frameSize: 256)
        let aec = MeetingNeuralAec(preloadedProcessor: processor)
        aec.resetForStreaming()
        aec.feedSystemSamples([Float](repeating: 0.1, count: 900))

        let input = (0..<777).map { Float($0 % 64) / 64.0 }
        var output: [Float] = []
        output.append(contentsOf: aec.processStreamingMic(Array(input.prefix(333))))
        output.append(contentsOf: aec.processStreamingMic(Array(input.dropFirst(333))))
        output.append(contentsOf: aec.flushStreamingMic())

        #expect(output.count == input.count)
        #expect(processor.processedFrameCount == 4)
    }

    @Test("streaming AEC waits for delayed system reference")
    func streamingAecWaitsForDelayedSystemReference() {
        let processor = PassthroughAecProcessor(frameSize: 256)
        let aec = MeetingNeuralAec(preloadedProcessor: processor)
        aec.resetForStreaming()

        let input = [Float](repeating: 0.4, count: 640)
        let immediate = aec.processStreamingMic(input)
        #expect(immediate.isEmpty)
        #expect(processor.processedFrameCount == 0)

        aec.feedSystemSamples([Float](repeating: 0.2, count: 640))
        let afterReference = aec.processStreamingMic([])
        let flushed = aec.flushStreamingMic()

        #expect(afterReference.count + flushed.count == input.count)
        #expect(processor.nonZeroReferenceFrameCount > 0)
        #expect(aec.diagnosticsSnapshot.fullReferenceFrames > 0)
    }

    @Test("LocalVQE waits for and uses a future reference, not older audio")
    func localVQEUsesCausalReferenceLead() {
        let processor = PassthroughAecProcessor(name: "localvqe", frameSize: 256)
        let aec = MeetingNeuralAec(preloadedProcessor: processor)
        aec.resetForStreaming()
        aec.feedSystemSamples([Float](repeating: 0.1, count: 2_048))

        let input = [Float](repeating: 0.4, count: 512)
        #expect(aec.processStreamingMic(input).isEmpty)
        #expect(processor.processedFrameCount == 0)

        aec.feedSystemSamples([Float](repeating: 0.2, count: 512))
        #expect(aec.processStreamingMic([]) == input)

        #expect(processor.firstReferenceFrameFirstSample == 0.2)
        #expect(processor.processedFrameCount == 2)
    }

    @Test("LocalVQE flush preserves a short tail without future reference")
    func localVQEFlushWithoutLookahead() {
        let processor = PassthroughAecProcessor(name: "localvqe", frameSize: 256)
        let aec = MeetingNeuralAec(preloadedProcessor: processor)
        let input = [Float](repeating: 0.4, count: 333)
        aec.feedSystemSamples(input)
        #expect(aec.processStreamingMic(input).isEmpty)
        #expect(aec.flushStreamingMic() == input)
        #expect(aec.flushStreamingMic().isEmpty)
    }

    @Test("diagnostics report active processor and frame size")
    func diagnosticsReportActiveProcessorAndFrameSize() {
        let localVQE = MeetingNeuralAec(preloadedProcessor: PassthroughAecProcessor(name: "localvqe", frameSize: 256))
        #expect(localVQE.diagnosticsSnapshot.processor == "localvqe")
        #expect(localVQE.diagnosticsSnapshot.frameSize == 256)
        #expect(localVQE.diagnosticsSnapshot.ready)

        let dtln = MeetingNeuralAec(preloadedProcessor: PassthroughAecProcessor(name: "dtln", frameSize: 512))
        #expect(dtln.diagnosticsSnapshot.processor == "dtln")
        #expect(dtln.diagnosticsSnapshot.frameSize == 512)

        let unloaded = MeetingNeuralAec()
        #expect(unloaded.diagnosticsSnapshot.processor == nil)
        #expect(unloaded.diagnosticsSnapshot.frameSize == 0)
        #expect(unloaded.diagnosticsSnapshot.ready == false)
    }

    @Test("diagnostics decode legacy payload without processor metadata")
    func diagnosticsDecodeLegacyPayloadWithoutProcessorMetadata() throws {
        let legacyPayload = Data("""
        {
          "ready": true,
          "processedFrames": 12,
          "fullReferenceFrames": 10,
          "partialReferenceFrames": 1,
          "missingReferenceFrames": 1,
          "systemSamplesReceived": 4096,
          "micSamplesReceived": 4096,
          "bufferedSystemSamples": 256,
          "bufferedMicSamples": 0,
          "currentDelayMs": 0,
          "delayHistory": [],
          "delaySkipHistory": []
        }
        """.utf8)

        let snapshot = try JSONDecoder().decode(MeetingAecDiagnosticsSnapshot.self, from: legacyPayload)

        #expect(snapshot.processor == nil)
        #expect(snapshot.frameSize == 0)
        #expect(snapshot.processedFrames == 12)
    }

    @Test("diagnostics processor metadata round trips")
    func diagnosticsProcessorMetadataRoundTrips() throws {
        let original = MeetingNeuralAec(
            preloadedProcessor: PassthroughAecProcessor(name: "localvqe", frameSize: 256)
        ).diagnosticsSnapshot

        let encoded = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(MeetingAecDiagnosticsSnapshot.self, from: encoded)

        #expect(decoded.processor == "localvqe")
        #expect(decoded.frameSize == 256)
        #expect(decoded.ready)
    }

    @Test("delay estimator reports missing mic candidate windows")
    func delayEstimatorReportsMissingMicCandidateWindows() throws {
        let estimator = MeetingAecDelayEstimator()
        let sampleCount = estimator.windowSamples + estimator.maxCandidateDelaySamples + 4_000
        var system = [Float](repeating: 0, count: sampleCount)
        let mic = [Float](repeating: 0, count: sampleCount)

        for offset in 0..<3_200 {
            system[4_000 + offset] = 0.25
        }

        let attempt = estimator.estimateAttempt(
            micHistory: Array(mic.suffix(1_000)),
            micHistoryStartSample: sampleCount - 1_000,
            systemHistory: system,
            systemHistoryStartSample: 0,
            comparableEndSample: estimator.windowSamples
        )

        guard case let .failure(failure) = attempt else {
            Issue.record("Expected missing mic candidate windows failure")
            return
        }
        #expect(failure.reason == "missingMicCandidateWindows")
        #expect(failure.missingCandidateCount == estimator.candidateDelaysMs.count)
    }

    private func makeTemporaryAppBundle() throws -> TemporaryAppBundle {
        let appURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("meeting-aec-\(UUID().uuidString)", isDirectory: true)
            .appendingPathExtension("app")
        let contentsURL = appURL.appendingPathComponent("Contents", isDirectory: true)
        let macOSURL = contentsURL.appendingPathComponent("MacOS", isDirectory: true)
        let resourcesURL = contentsURL.appendingPathComponent("Resources", isDirectory: true)

        try FileManager.default.createDirectory(at: macOSURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: resourcesURL, withIntermediateDirectories: true)
        try Data().write(to: macOSURL.appendingPathComponent("TestApp"))

        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
          <key>CFBundlePackageType</key>
          <string>APPL</string>
          <key>CFBundleExecutable</key>
          <string>TestApp</string>
          <key>CFBundleIdentifier</key>
          <string>com.muesli.tests.MeetingAec</string>
          <key>CFBundleName</key>
          <string>TestApp</string>
        </dict>
        </plist>
        """
        try plist.write(to: contentsURL.appendingPathComponent("Info.plist"), atomically: true, encoding: .utf8)

        let bundle = try #require(Bundle(url: appURL))
        return TemporaryAppBundle(url: appURL, bundle: bundle)
    }

    private func createResourceBundle(at url: URL) throws -> URL {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try "{}".write(to: url.appendingPathComponent("Manifest.json"), atomically: true, encoding: .utf8)
        return url
    }

    private func makeDelayResult(delayMs: Int) -> MeetingAecDelayEstimator.Result {
        let delaySamples = Int(round(Double(delayMs) * 16_000.0 / 1_000.0))
        return MeetingAecDelayEstimator.Result(
            delaySamples: delaySamples,
            delayMs: delayMs,
            score: 0.8,
            confidence: 0.01,
            comparedFrames: 100,
            candidateScores: [
                MeetingAecDelayCandidateScore(delayMs: delayMs, score: 0.8, comparedFrames: 100)
            ]
        )
    }
}

private final class PassthroughAecProcessor: MeetingAecProcessor {
    let name: String
    let frameSize: Int
    let sampleRate = 16_000
    private(set) var processedFrameCount = 0
    private(set) var nonZeroReferenceFrameCount = 0
    private(set) var firstReferenceFrameFirstSample: Float?

    init(name: String = "test-passthrough", frameSize: Int) {
        self.name = name
        self.frameSize = frameSize
    }

    func reset() {
        processedFrameCount = 0
        nonZeroReferenceFrameCount = 0
        firstReferenceFrameFirstSample = nil
    }

    func processFrame(mic: [Float], reference: [Float]) throws -> [Float] {
        processedFrameCount += 1
        if firstReferenceFrameFirstSample == nil {
            firstReferenceFrameFirstSample = reference.first
        }
        if reference.contains(where: { abs($0) > 0.0001 }) {
            nonZeroReferenceFrameCount += 1
        }
        return mic
    }
}

private struct TemporaryAppBundle {
    let url: URL
    let bundle: Bundle

    func cleanup() {
        try? FileManager.default.removeItem(at: url)
    }
}
