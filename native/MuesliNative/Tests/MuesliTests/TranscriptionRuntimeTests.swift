import Testing
import Foundation
import FluidAudio
import MuesliCore
@testable import MuesliNativeApp

@Suite("SpeechSegment")
struct SpeechSegmentTests {

    @Test("stores start, end, text")
    func basicConstruction() {
        let segment = SpeechSegment(start: 1.5, end: 3.0, text: "Hello world")
        #expect(segment.start == 1.5)
        #expect(segment.end == 3.0)
        #expect(segment.text == "Hello world")
    }
}

@Suite("SpeechTranscriptionResult")
struct SpeechTranscriptionResultTests {

    @Test("stores text and segments")
    func basicConstruction() {
        let result = SpeechTranscriptionResult(
            text: "Full text",
            segments: [
                SpeechSegment(start: 0, end: 1, text: "Full"),
                SpeechSegment(start: 1, end: 2, text: "text"),
            ]
        )
        #expect(result.text == "Full text")
        #expect(result.segments.count == 2)
    }

    @Test("Traditional output preserves native glyphs and converts mixed ASR phrases")
    func traditionalChineseOutput() {
        for (input, expected) in [
            ("头发发展，后台软件，干杯。", "頭髮發展，後台軟件，乾杯。"),
            ("頭发", "頭髮"), ("头髮", "頭髮"), ("發展软件", "發展軟件"),
            ("剃髮", "剃髮"), ("他們了解這件事", "他們了解這件事"),
            ("Hello, world. 日本語の発表です。", "Hello, world. 日本語の発表です。"),
            ("  开会\nOK ✅", "  開會\nOK ✅"), ("", ""),
        ] {
            let output = ChineseTranscriptionOutput.apply(input, language: "zh-TW")
            #expect(output == expected)
            #expect(ChineseTranscriptionOutput.apply(output, language: "zh-TW") == output)
        }
    }

    @Test("mixed Han probes preserve native Traditional glyphs across a contextual run")
    func mixedHanRunPreservesTraditionalGlyphs() {
        #expect(ChineseTranscriptionOutput.apply("了解头发", language: "zh-TW") == "了解頭髮")
        #expect(ChineseTranscriptionOutput.apply("頭发剃髮發展软件", language: "zh-TW") == "頭髮剃髮發展軟件")
        #expect(ChineseTranscriptionOutput.apply("他們了解這件事头发剃髮", language: "zh-TW") == "他們了解這件事頭髮剃髮")
    }

    @Test("output conversion is opt-in for every generated Unicode string")
    func otherLanguagesAreIdentity() {
        // Deterministic generated coverage across the Unicode scalar domain; no new dependency.
        var seed: UInt64 = 0x17_10_2026
        for _ in 0..<256 {
            var input = ""
            for _ in 0..<32 {
                seed = seed &* 6364136223846793005 &+ 1
                if let scalar = Unicode.Scalar(UInt32(seed % 0x110000)) { input.unicodeScalars.append(scalar) }
            }
            let codes: [String?] = [nil, "auto", "zh", "en", "ja", "zh-CN"]
            for code in codes {
                #expect(ChineseTranscriptionOutput.apply(input, language: code) == input)
            }
        }
    }

    @Test("foreign words do not disable conversion of separate Chinese phrases")
    func mixedChineseAndForeignWords() {
        for suffix in ["カ", "한글", "日本語の発表です", "👩🏽‍💻", "e\u{301}", "\0", "\u{20000}"] {
            let input = "头发，" + suffix
            #expect(ChineseTranscriptionOutput.apply(input, language: "zh-TW") == "頭髮，" + suffix)
        }
    }

    @Test("Traditional replay joins an adjacent Han boundary without spaces")
    func joinsHanBoundary() {
        #expect(ChineseTranscriptionOutput.joinsHanBoundary(previous: "头", next: "发"))
        #expect(!ChineseTranscriptionOutput.joinsHanBoundary(previous: "Hello", next: "world"))
        #expect(!ChineseTranscriptionOutput.joinsHanBoundary(previous: "头", next: "かな"))
    }

    @Test("generated mixed Chinese phrases are stable after one conversion")
    func generatedChineseIdempotence() {
        let phrases = ["头发", "頭髮", "發展软件", "後臺", "剃髮", "他們了解這件事", "，", " ", "OK"]
        var seed: UInt64 = 771
        for _ in 0..<128 {
            let input = (0..<12).map { _ in
                seed = seed &* 6364136223846793005 &+ 1
                return phrases[Int(seed % UInt64(phrases.count))]
            }.joined()
            let once = ChineseTranscriptionOutput.apply(input, language: "zh-TW")
            #expect(ChineseTranscriptionOutput.apply(once, language: "zh-TW") == once)
        }
    }

    @Test("segment partitioning does not change contextual conversion")
    func allSegmentPartitions() {
        let text = "头发，頭发 OK ✅"
        let scalars = Array(text.unicodeScalars)
        for split in 0...scalars.count {
            let left = String(String.UnicodeScalarView(scalars[..<split]))
            let right = String(String.UnicodeScalarView(scalars[split...]))
            let result = SpeechTranscriptionResult(text: text, segments: [
                SpeechSegment(start: -0.0, end: 2, text: left),
                SpeechSegment(start: 2, end: 3, text: right),
            ]).convertingChineseOutput(language: "zh-TW")
            #expect(result.segments.map(\.text).joined() == result.text)
            #expect(result.segments[0].start.bitPattern == (-0.0 as Double).bitPattern)
        }
    }

    @Test("Traditional output preserves artifact cleanup spacing and paste spacing")
    func traditionalFiltersAndSpacing() {
        let cleaned = FillerWordFilter.apply(TranscriptionEngineArtifactsFilter.apply("头发 [music] 发展。"))
        let output = ChineseTranscriptionOutput.apply(cleaned, language: "zh-TW")
        #expect(cleaned == "头发 发展。")
        #expect(output == "頭髮 發展。")
        #expect(DictationPasteSpacing.trailingSeparator(after: output) == "")
        #expect(ChineseTranscriptionOutput.apply(cleaned, language: "zh") == "头发 发展。")
    }

    @Test("Traditional conversion uses context across segments and retains timing")
    func traditionalSegments() {
        let words = [
            SpeechSegment(start: 1, end: 2, text: "头", isCompleteWord: true),
            SpeechSegment(start: 2, end: 3, text: "发", isCompleteWord: true),
        ]
        let result = SpeechTranscriptionResult(text: "头发", segments: words, words: words)
            .convertingChineseOutput(language: "zh-TW")
        #expect(result.words?.map(\.text) == ["頭", "髮"])
        #expect(result.segments.map(\.isCompleteWord) == [true, true])
        #expect(result.text == "頭髮")
        #expect(result.segments.map(\.text) == ["頭", "髮"])
        #expect(result.segments.map(\.start) == [1, 2])
        #expect(result.segments.map(\.end) == [2, 3])

        let repairedBoundary = SpeechTranscriptionResult(text: "发型", segments: [
            SpeechSegment(start: 3, end: 4, text: "发"),
            SpeechSegment(start: 4, end: 5, text: "型"),
        ]).convertingChineseOutput(language: "zh-TW")
        #expect(repairedBoundary.text == "髮型")
        #expect(repairedBoundary.segments.map(\.text) == ["髮", "型"])
    }

    @Test("empty result")
    func emptyResult() {
        let result = SpeechTranscriptionResult(text: "", segments: [])
        #expect(result.text.isEmpty)
        #expect(result.segments.isEmpty)
    }
}

@Suite("Inference serialization gate")
struct InferenceGateTests {

    @Test("cancelled waiter is removed before next slot")
    func cancelledWaiterDoesNotConsumeSlot() async throws {
        let gate = InferenceGate()
        try await gate.acquire()

        let cancelled = Task {
            try await gate.acquire()
            await gate.release()
            return true
        }

        // Poll instead of fixed sleeps: on a loaded runner a waiter can take
        // longer than 10 ms to enqueue, and cancellation removes it asynchronously.
        try await waitForQueuedWaiters(1, in: gate)

        cancelled.cancel()
        try await waitForQueuedWaiters(0, in: gate)

        let next = Task {
            try await gate.acquire()
            await gate.release()
            return true
        }

        // Release only once `next` is queued so the hand-off path is exercised.
        try await waitForQueuedWaiters(1, in: gate)
        await gate.release()
        #expect(try await next.value)

        do {
            _ = try await cancelled.value
            Issue.record("Cancelled waiter unexpectedly acquired the inference slot")
        } catch is CancellationError {
            // Expected path.
        } catch {
            Issue.record("Cancelled waiter failed with unexpected error: \(error)")
        }
    }

    private func waitForQueuedWaiters(_ count: Int, in gate: InferenceGate) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while await gate.queuedWaiterCount() != count, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await gate.queuedWaiterCount() == count)
    }
}

@Suite("TranscriptionCoordinator routing")
struct TranscriptionCoordinatorTests {

    @Test("Downloading a Gemma model verifies files without preparing the runtime",
          arguments: Gemma4LiteRTModel.allCases)
    func gemmaLibraryDownload(_ model: Gemma4LiteRTModel) async throws {
        let downloads = TranscriptionLifecycleTestCounter()
        let coordinator = TranscriptionCoordinator(modelLibraryFileDownload: { backend, modelID, _, _ in
            #expect(backend == "gemma4-litert" && modelID == model.repoID)
            await downloads.increment()
        })
        await coordinator.testingInstallASR(prepare: { _ in
            Issue.record("A library download tried to load the Gemma engine")
        }, infer: { _, _ in .init(text: "", segments: []) })
        try await coordinator.preloadRequired(backend: .gemma4LiteRT(model),
            includeMeetingHelpers: false, meetingHelperTrigger: .modelLibrary)
        #expect(await downloads.value == 1)
    }

    @Test("Gemma library downloads propagate file verification failures")
    func gemmaLibraryVerificationFailure() async {
        enum Failure: Error { case invalidChecksum }
        let coordinator = TranscriptionCoordinator(modelLibraryFileDownload: { _, _, _, _ in
            throw Failure.invalidChecksum
        })
        await #expect(throws: Failure.invalidChecksum) {
            try await coordinator.preloadRequired(backend: .gemma4LiteRT(.medGemma2),
                includeMeetingHelpers: false, meetingHelperTrigger: .modelLibrary)
        }
    }

    @Test("self-preparing file backends route without coordinator preparation",
          arguments: ["bodhan", "apple-speech", "nemotron35", "cohere", "gemma4-litert"])
    func selfPreparingFileRouting(backend: String) async throws {
        let coordinator = TranscriptionCoordinator(), trace = RequestedModelTrace()
        await coordinator.testingInstallASR(prepare: { await trace.prepare($0.model) }, infer: { _, _ in .init(text: "accepted", segments: []) })
        let option = BackendOption(backend: backend, model: "synthetic", label: "Mock backend",
            sizeLabel: "test", description: "Synthetic routing fixture", recommended: false)
        #expect(try await coordinator.transcribeDictation(at: URL(fileURLWithPath: "/synthetic.wav"), backend: option).text == "Accepted")
        #expect(await trace.prepared.isEmpty)
    }

    @Test("warming at release never loads a model")
    func releaseWarmupNeverLoads() async {
        let coordinator = TranscriptionCoordinator(), trace = RequestedModelTrace()
        await coordinator.testingInstallASR(prepare: { await trace.prepare($0.model) }, infer: { _, _ in .init(text: "", segments: []) })
        #expect(await !coordinator.warmUpLoadedASR(backend: .parakeetEnglish))
        #expect(await !coordinator.warmUpLoadedASR(backend: .cohereTranscribeNano))
        if #available(macOS 15, *) {
            #expect(await !CohereTranscribeTranscriber().keepWarmIfLoaded(model: .nano))
        }
        #expect(await trace.prepared.isEmpty)
    }

    @Test("requested models retain ownership while independent backends progress",
          arguments: ["same-whisper", "different-whisper", "gemma-meeting", "gemma-dictation", "whisper-parakeet", "parakeet-whisper", "whisper-apple", "apple-whisper", "cancelled-whisper"])
    func concurrentRequestedModels(scenario: String) async throws {
        let coordinator = TranscriptionCoordinator()
        let entered = TranscriptionLifecycleTestLatch(), release = TranscriptionLifecycleTestLatch()
        let models = RequestedModelTrace(), waiting = AsyncStream<Void>.makeStream()
        defer { waiting.continuation.finish() }
        let cancelled = scenario == "cancelled-whisper"
        let independent = !scenario.hasSuffix("whisper") || scenario == "parakeet-whisper" || scenario == "apple-whisper"
        let meeting: BackendOption = scenario == "gemma-meeting" ? .gemma4E2BLiteRT
            : (scenario == "apple-whisper" ? .appleSpeechAnalyzer : (scenario == "parakeet-whisper" || scenario == "gemma-dictation" ? .parakeetEnglish : .whisperSmall))
        let dictation: BackendOption = scenario == "gemma-dictation" ? .gemma4E2BLiteRT
            : (scenario == "whisper-apple" ? .appleSpeechAnalyzer : (scenario == "whisper-parakeet" || scenario == "gemma-meeting" ? .parakeetEnglish : (scenario == "same-whisper" ? meeting : .whisperTiny)))
        let inferred = TranscriptionLifecycleTestCounter(), preloaded = TranscriptionLifecycleTestCounter()
        await coordinator.testingInstallASR(onWait: { waiting.continuation.yield(()) }, prepare: { await models.prepare($0.model) }, infer: { backend, url in
            if url.lastPathComponent == "meeting.wav" { await entered.signal(); await release.wait() }
            if !independent { #expect(await models.loaded == backend.model) }
            return .init(text: independent ? "accepted" : backend.model, segments: [])
        })
        let first = Task { try await coordinator.transcribeMeeting(at: URL(fileURLWithPath: "/meeting.wav"), backend: meeting) }
        await entered.wait()
        var second = Task {
            let result = try await coordinator.transcribeDictation(at: URL(fileURLWithPath: "/dictation.wav"), backend: dictation)
            await inferred.increment()
            return result
        }
        let preload = Task {
            if cancelled { return }
            try await coordinator.preloadRequired(backend: dictation, includeMeetingHelpers: false)
            await preloaded.increment()
        }
        let unloaded = TranscriptionLifecycleTestCounter()
        let unload = Task {
            if meeting == .parakeetEnglish { await coordinator.unloadFluidAudioTranscriber(ifLoadedModelID: meeting.model); await unloaded.increment() }
        }
        if independent {
            for _ in 0..<100 {
                if await inferred.value == 1, await preloaded.value == 1 { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(await inferred.value == 1, "Independent dictation must finish while meeting inference is held")
            #expect(await preloaded.value == 1, "Independent preload must finish while meeting inference is held")
        } else {
            var arrivals = waiting.stream.makeAsyncIterator()
            _ = await arrivals.next()
            if cancelled {
                second.cancel()
                await #expect(throws: CancellationError.self) { try await second.value }
                second = Task { try await coordinator.transcribeDictation(at: URL(fileURLWithPath: "/dictation.wav"), backend: dictation) }
            } else {
                _ = await arrivals.next()
            }
            #expect(await models.prepared == [meeting.model])
        }
        #expect(await unloaded.value == 0)
        await release.signal()
        await unload.value
        #expect(await unloaded.value == (meeting == .parakeetEnglish ? 1 : 0))
        #expect(try await first.value.text == (independent ? "Accepted" : meeting.model.capitalized))
        let dictationResult = try await second.value
        #expect(dictationResult.text == (independent ? "Accepted" : dictation.model.capitalized))
        try await preload.value

    }

    @Test("coordinator initializes without crash")
    func initDoesNotCrash() {
        let _ = TranscriptionCoordinator()
    }

    @Test("backend routing covers all known backends")
    func allBackendsCovered() {
        var backends = Set(BackendOption.all.map(\.backend))
        backends.insert(BackendOption.appleSpeechAnalyzer.backend)
        #expect(backends == TranscriptionCoordinator.explicitlyRoutedBackendIdentifiers.union(["fluidaudio"]))
    }

    @Test("Chinese output conversion uses the request language selection")
    func chineseOutputLanguageUsesExplicitSelections() {
        let qwen = BackendOption.all.first { $0.backend == "qwen" }!
        let nemotron = BackendOption.all.first { $0.backend == "nemotron35" }!

        #expect(TranscriptionCoordinator.chineseOutputLanguage(
            backend: qwen,
            whisper: .defaultLanguage,
            qwen: .chineseTraditional,
            cohere: .defaultLanguage,
            nemotron: .chinese
        ) == "zh-TW")
        #expect(TranscriptionCoordinator.chineseOutputLanguage(
            backend: nemotron,
            whisper: .defaultLanguage,
            qwen: .auto,
            cohere: .defaultLanguage,
            nemotron: .chineseTraditional
        ) == "zh-TW")
        #expect(TranscriptionCoordinator.chineseOutputLanguage(
            backend: nemotron,
            whisper: .defaultLanguage,
            qwen: .auto,
            cohere: .defaultLanguage,
            nemotron: .chinese
        ) == "zh")
    }

    @Test("Apple Speech cleanup waits for an active use")
    func appleSpeechCleanupWaitsForActiveUse() async {
        let lifecycle = AppleSpeechUseLifecycle()
        let cleanupCount = TranscriptionLifecycleTestCounter()

        await lifecycle.beginUse()
        await lifecycle.requestCleanup {
            await cleanupCount.increment()
        }

        #expect(await lifecycle.snapshot() == .init(
            activeUseCount: 1,
            hasDeferredCleanup: true,
            isCleaningUp: false
        ))
        #expect(await cleanupCount.value == 0)

        await lifecycle.endUse()
        #expect(await cleanupCount.value == 1)
    }

    @Test("Apple Speech cleanup waits for dictation and meeting uses")
    func appleSpeechCleanupWaitsForCombinedUses() async {
        let lifecycle = AppleSpeechUseLifecycle()
        let cleanupCount = TranscriptionLifecycleTestCounter()

        await lifecycle.beginUse()
        await lifecycle.beginUse()
        await lifecycle.requestCleanup {
            await cleanupCount.increment()
        }

        await lifecycle.endUse()
        #expect(await cleanupCount.value == 0)
        await lifecycle.endUse()
        #expect(await cleanupCount.value == 1)
    }

    @Test("a newer Apple Speech use cancels a deferred stale cleanup")
    func newerAppleSpeechUseCancelsDeferredCleanup() async {
        let lifecycle = AppleSpeechUseLifecycle()
        let cleanupCount = TranscriptionLifecycleTestCounter()

        await lifecycle.beginUse()
        await lifecycle.requestCleanup {
            await cleanupCount.increment()
        }
        await lifecycle.beginUse()

        await lifecycle.endUse()
        await lifecycle.endUse()

        #expect(await cleanupCount.value == 0)
        #expect(await lifecycle.snapshot() == .init(
            activeUseCount: 0,
            hasDeferredCleanup: false,
            isCleaningUp: false
        ))
    }

    @Test("a new Apple Speech use waits for in-flight cleanup")
    func appleSpeechUseWaitsForCleanup() async {
        let lifecycle = AppleSpeechUseLifecycle()
        let cleanupStarted = TranscriptionLifecycleTestLatch()
        let allowCleanup = TranscriptionLifecycleTestLatch()
        let useStarted = TranscriptionLifecycleTestCounter()

        let cleanupTask = Task {
            await lifecycle.requestCleanup {
                await cleanupStarted.signal()
                await allowCleanup.wait()
            }
        }
        await cleanupStarted.wait()

        let useTask = Task {
            await lifecycle.beginUse()
            await useStarted.increment()
        }
        for _ in 0..<100 {
            if (await lifecycle.snapshot()).activeUseCount > 0 { break }
            await Task.yield()
        }

        #expect((await lifecycle.snapshot()).activeUseCount == 1)
        #expect(await useStarted.value == 0)
        #expect((await lifecycle.snapshot()).isCleaningUp)

        await allowCleanup.signal()
        await cleanupTask.value
        await useTask.value

        #expect(await useStarted.value == 1)
        await lifecycle.endUse()
    }

    @Test("a newer cleanup request survives an older in-flight cleanup")
    func newerAppleSpeechCleanupIsNotDropped() async {
        let lifecycle = AppleSpeechUseLifecycle()
        let firstCleanupStarted = TranscriptionLifecycleTestLatch()
        let allowFirstCleanup = TranscriptionLifecycleTestLatch()
        let secondCleanupCount = TranscriptionLifecycleTestCounter()

        let firstCleanupTask = Task {
            await lifecycle.requestCleanup {
                await firstCleanupStarted.signal()
                await allowFirstCleanup.wait()
            }
        }
        await firstCleanupStarted.wait()

        let useTask = Task {
            await lifecycle.beginUse()
        }
        for _ in 0..<100 {
            if (await lifecycle.snapshot()).activeUseCount > 0 { break }
            await Task.yield()
        }
        #expect((await lifecycle.snapshot()).activeUseCount == 1)

        let secondCleanupTask = Task {
            await lifecycle.requestCleanup {
                await secondCleanupCount.increment()
            }
        }
        for _ in 0..<100 {
            if (await lifecycle.snapshot()).hasDeferredCleanup { break }
            await Task.yield()
        }
        #expect((await lifecycle.snapshot()).hasDeferredCleanup)

        await allowFirstCleanup.signal()
        await firstCleanupTask.value
        await useTask.value
        await secondCleanupTask.value

        #expect(await secondCleanupCount.value == 0)
        #expect((await lifecycle.snapshot()).hasDeferredCleanup)

        await lifecycle.endUse()
        #expect(await secondCleanupCount.value == 1)
    }
}

private actor TranscriptionLifecycleTestCounter {
    private(set) var value = 0

    func increment() {
        value += 1
    }
}

private actor TranscriptionLifecycleTestLatch {
    private var isSignaled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isSignaled { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func signal() {
        isSignaled = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }
}

@Suite("CohereTranscribeLanguage")
struct CohereTranscribeLanguageTests {

    @Test("auto and english prompt ids match Cohere Transcribe 2.0 template")
    func englishPromptIds() {
        #expect(CohereTranscribeLanguage.auto.promptIds == [13764, 7, 4, 5, 222, 21])
        #expect(CohereTranscribeLanguage.english.promptIds == [13764, 7, 4, 5, 222, 62])
        #expect(CohereTranscribeLanguage.english.promptIds(mode: .verbatim) == [13764, 7, 4, 5, 221, 62])
    }

    @Test("german prompt ids swap in the german language token")
    func germanPromptIds() {
        #expect(
            CohereTranscribeLanguage.german.promptIds == [13764, 7, 4, 5, 222, 76]
        )
    }

    @Test("unset and unsupported codes fall back to auto")
    func resolvedFallbacks() {
        #expect(CohereTranscribeLanguage.resolved(nil) == .auto)
        #expect(CohereTranscribeLanguage.resolved("xx") == .auto)
        #expect(CohereTranscribeLanguage.resolved("auto") == .auto)
    }
}

@Suite("CohereTranscribeUtils")
struct CohereTranscribeUtilsTests {

    @Test("pauseAlignedChunkRanges handles empty and short audio")
    func pauseAlignedShortAudio() {
        #expect(CohereTranscribeUtils.pauseAlignedChunkRanges(samples: [], maxChunkSamples: 1000).isEmpty)
        let short = [Float](repeating: 0.5, count: 800)
        #expect(CohereTranscribeUtils.pauseAlignedChunkRanges(samples: short, maxChunkSamples: 1000) == [0..<800])
    }

    @Test("pauseAlignedChunkRanges cuts at lowest-energy valley without overlap")
    func pauseAlignedCutsAtEnergyValley() {
        let sampleRate = 1_000
        let maxChunk = 35 * sampleRate
        let search = 10 * sampleRate
        let window = sampleRate / 10 // 100 samples
        var samples = [Float](repeating: 0.5, count: 60 * sampleRate)
        // Plant a 400-sample silence valley centered at 29.0s (inside [25s, 35s] search window).
        let valleyStart = 28_800
        let valleyEnd = 29_200
        for i in valleyStart..<valleyEnd {
            samples[i] = 0.0
        }

        let ranges = CohereTranscribeUtils.pauseAlignedChunkRanges(
            samples: samples,
            maxChunkSamples: maxChunk,
            searchSamples: search,
            energyWindowSamples: window
        )

        #expect(ranges.count == 2)
        #expect(ranges[0].lowerBound == 0)
        #expect(ranges[0].upperBound >= valleyStart && ranges[0].upperBound <= valleyEnd)
        #expect(ranges[1].lowerBound == ranges[0].upperBound)
        #expect(ranges[1].upperBound == samples.count)
        for range in ranges {
            #expect(range.count <= maxChunk)
        }
    }

    @Test("pauseAlignedChunkRanges covers multi-chunk audio contiguously")
    func pauseAlignedMultiChunkContiguous() {
        let samples = [Float](repeating: 0.25, count: 10_000)
        let ranges = CohereTranscribeUtils.pauseAlignedChunkRanges(
            samples: samples,
            maxChunkSamples: 3_500,
            searchSamples: 1_000,
            energyWindowSamples: 100
        )

        #expect(ranges.count >= 3)
        #expect(ranges.first?.lowerBound == 0)
        #expect(ranges.last?.upperBound == samples.count)
        for idx in 0..<ranges.count {
            #expect(ranges[idx].count > 0)
            #expect(ranges[idx].count <= 3_500)
            if idx > 0 {
                #expect(ranges[idx].lowerBound == ranges[idx - 1].upperBound)
            }
        }
    }

    @Test("joinChunkTranscripts preserves repeated phrases and distinct numbers")
    func joinChunkTranscriptsSpaced() {
        #expect(CohereTranscribeUtils.joinChunkTranscripts([]) == "")
        #expect(CohereTranscribeUtils.joinChunkTranscripts(["Hello world"]) == "Hello world")
        let result = CohereTranscribeUtils.joinChunkTranscripts([
            "Ship 10 boxes.",
            "Ship 20 boxes.",
            "Ship 20 boxes.",
        ])
        #expect(result == "Ship 10 boxes. Ship 20 boxes. Ship 20 boxes.")
    }

    @Test("joinChunkTranscripts omits spaces for CJK boundaries while separating Latin and digits")
    func joinChunkTranscriptsCJKAndMixedBoundaries() {
        #expect(
            CohereTranscribeUtils.joinChunkTranscripts(["今天天气很好。", "我们去公园吧。"])
                == "今天天气很好。我们去公园吧。"
        )
        #expect(
            CohereTranscribeUtils.joinChunkTranscripts(["今日はいい天気です。", "公園に行きましょう。"])
                == "今日はいい天気です。公園に行きましょう。"
        )
        #expect(
            CohereTranscribeUtils.joinChunkTranscripts(["今天去New", "York出差。"])
                == "今天去New York出差。"
        )
        #expect(
            CohereTranscribeUtils.joinChunkTranscripts(["编号是10", "20是备用编号。"])
                == "编号是10 20是备用编号。"
        )
    }

    @Test("metalPlan and bundle detection distinguish Metal 4 and MLX bundles")
    func metalPlanAndBundleDetection() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let fullMetal = CohereTranscribeModel.standard.metalPlan(modelsRoot: root)
        let nanoMetal = CohereTranscribeModel.nano.metalPlan(modelsRoot: root)
        #expect(fullMetal.repository == "Muesli-HQ/cohere-transcribe-2.0-metal-q8q4")
        #expect(nanoMetal.repository == "Muesli-HQ/cohere-transcribe-2.0-nano-metal-q8q4")
        #expect(CohereTranscribeLanguage.chineseTraditional.metalLanguageCode == "zh")
        #expect(CohereTranscribeLanguage.auto.metalLanguageCode == "auto")

        let metalDir = root.appendingPathComponent("metal", isDirectory: true)
        try FileManager.default.createDirectory(at: metalDir, withIntermediateDirectories: true)
        for name in ["weights.bin", "index.json", "vocab.json", "alignment.json"] {
            try Data().write(to: metalDir.appendingPathComponent(name))
        }
        #expect(CohereTranscribeModelStore.isMetalBundle(at: metalDir))
        #expect(!CohereTranscribeModelStore.isMLXBundle(at: metalDir))

        let mlxDir = root.appendingPathComponent("mlx", isDirectory: true)
        try FileManager.default.createDirectory(at: mlxDir, withIntermediateDirectories: true)
        for name in ["model.safetensors", "config.json"] {
            try Data().write(to: mlxDir.appendingPathComponent(name))
        }
        #expect(CohereTranscribeModelStore.isMLXBundle(at: mlxDir))
        #expect(!CohereTranscribeModelStore.isMetalBundle(at: mlxDir))
    }

    @Test func cohereDistinguishesModelIDsFromSpelledControls() throws {
        let json = """
        {
          "model": {
            "vocab": {
              "<|": 255,
              "spltoken33": 256,
              "|>": 257,
              "▁applause": 258
            }
          },
          "added_tokens": [
            { "id": 254, "content": "<|spltoken33|>", "special": true }
          ]
        }
        """
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(json.utf8).write(to: url)
        let decoder = try CohereV2Tokenizer(url: url)
        #expect(decoder.decode([254, 255, 256, 257, 258]) == "<|spltoken33|> applause")
    }

    @Test func coherePreservesSpelledControlsAfterDecoding() {
        let text = "Hello <|endoftext|> and <|pnc|> world"
        #expect(CohereTranscribeUtils.cleanTranscript(text) == text)
    }

    @Test("cleanTranscript trims repeated suffix")
    func trimsRepeatedSuffix() {
        // Split on ". " produces: ["First", "Second", "Third", "Fourth", "Second", "more"]
        // Position 4 "Second" matches position 1 "Second", i-j=3 ≤ 3 → truncate at position 4
        let result = CohereTranscribeUtils.cleanTranscript(
            "First. Second. Third. Fourth. Second. more text"
        )
        #expect(result == "First. Second. Third. Fourth.")
    }

    @Test("cleanTranscript passes normal text unchanged")
    func normalTextUnchanged() {
        #expect(CohereTranscribeUtils.cleanTranscript("Normal transcription text.") == "Normal transcription text.")
    }
}

@Suite("TranscriptionEngineArtifactsFilter")
struct TranscriptionEngineArtifactsFilterTests {
    @Test func reportedBodhanArtifactsAreRemovedFromTimestampedSpeech() {
        let loop = Array(repeating: "ji haan", count: 22).joined(separator: " ")
        let expected = Array(repeating: "ji haan", count: 8).joined(separator: " ")
        let segments = TranscriptionEngineArtifactsFilter.apply(to: [
            SpeechSegment(start: 0, end: 1, text: "REDACTED REDACTED."),
            SpeechSegment(start: 2, end: 4, text: "हाँ REDACTED \(loop), done.")
        ])
        #expect(segments.map(\.text) == ["हाँ \(expected), done."])
        #expect(segments.map(\.start) == [2])
        #expect(segments.map(\.end) == [4])
        #expect(TranscriptionEngineArtifactsFilter.stableRecognitionPrefix(expected + " ji") == expected)
        #expect(TranscriptionEngineArtifactsFilter.apply(Array(repeating: "accha", count: 94).joined(separator: " "))
                == Array(repeating: "accha", count: 8).joined(separator: " "))
    }

    @Test func preservesOrdinaryWordsAndLiteralTags() {
        let literal = "Redacted, redacted, UNREDACTED, REDACTED_ID, [REDACTED], <REDACTED>, <|user_tag|>, yes yes yes."
        #expect(TranscriptionEngineArtifactsFilter.apply(literal) == literal)
        #expect(TranscriptionEngineArtifactsFilter.applyPreservingLayout(literal) == literal)
        #expect(TranscriptionEngineArtifactsFilter.applyPreservingLayout("REDACTED") == "REDACTED")
        #expect(TranscriptionEngineArtifactsFilter.apply("<|0.02|>hi <|30.00|><|30.02|>") == "<|0.02|>hi <|30.00|><|30.02|>")
    }


    @Test(arguments: ["*crickets*", "*cheers*", "**APPLAUSE**", "[Cheering]", "(laughter)",
                      "[background_music]", "*crickets chirping*", "(audience laughing)",
                      "* cheers and applause! *"])
    func removesDecoratedSoundCues(cue: String) {
        #expect(TranscriptionEngineArtifactsFilter.apply(cue).isEmpty)
        #expect(TranscriptionEngineArtifactsFilter.apply("Hello \(cue) world.") == "Hello world.")
        #expect(TranscriptionEngineArtifactsFilter.apply("Hello \(cue), world.") == "Hello, world.")
        let segments = TranscriptionEngineArtifactsFilter.apply(to: [
            SpeechSegment(start: 0, end: 1, text: cue),
            SpeechSegment(start: 1, end: 2, text: "Hello \(cue) world.")])
        #expect(segments.map(\.text) == ["Hello world."])
        #expect(segments.map(\.start) == [1])
    }

    @Test(arguments: ["<music>", "applause", "Cheers, everyone!", "I heard crickets and cheers.", "Thank you.",
                      "We study music and laughter.", "*music theory*", "(cheers from my friends)",
                      "[a useful note]", "a * b", "a < b > c"])
    func preservesSpokenWordsAndUnrelatedMarkup(text: String) {
        #expect(TranscriptionEngineArtifactsFilter.apply(text) == text)
    }

    @Test(arguments: ["Hello *crickets* world.", "Hello **cheers** world.",
                      "Hello [crickets chirping], world.", "Hello (laughter) again.",
                      "Hello *music theory* again.", "Hello *bold* [cheers] again.",
                      "வணக்கம் *crickets* நண்பர்களே."])
    func cueSplitAcrossUpdatesNeverRevisesAnEmittedPrefix(text: String) {
        var raw = ""
        var prior = ""
        for character in text {
            raw.append(character)
            let visible = TranscriptionEngineArtifactsFilter.applyToCommittedText(raw)
            #expect(visible.hasPrefix(prior), "Revised visible prefix: \(prior) -> \(visible)")
            prior = visible
        }
        #expect(prior == TranscriptionEngineArtifactsFilter.apply(text))
    }

    @Test func incompleteCueStaysInternalUntilRecognizedOrDisambiguated() {
        #expect(TranscriptionEngineArtifactsFilter.applyToCommittedText("Hello *cric") == "Hello")
        #expect(TranscriptionEngineArtifactsFilter.applyToPartialText("Hello [cheer") == "Hello")
        #expect(TranscriptionEngineArtifactsFilter.applyToCommittedText("Hello *cricket bat*") == "Hello *cricket bat*")
        // Final cleanup preserves unmatched markup rather than guessing away speech.
        #expect(TranscriptionEngineArtifactsFilter.apply("Hello *cricket bat") == "Hello *cricket bat")
    }

    @Test("returns empty string for known artifact")
    func blankAudioArtifact() {
        #expect(TranscriptionEngineArtifactsFilter.apply("[blank_audio]") == "")
    }

    @Test("matching is case-insensitive")
    func caseInsensitive() {
        #expect(TranscriptionEngineArtifactsFilter.apply("[BLANK_AUDIO]") == "")
    }

    @Test("trims surrounding whitespace before matching")
    func trailingWhitespace() {
        #expect(TranscriptionEngineArtifactsFilter.apply("  [blank_audio]  \n") == "")
    }

    @Test("passes through normal transcription unchanged")
    func normalTextUnchanged() {
        #expect(TranscriptionEngineArtifactsFilter.apply("Hello world") == "Hello world")
    }

    @Test("passes through empty string unchanged")
    func emptyTextUnchanged() {
        #expect(TranscriptionEngineArtifactsFilter.apply("") == "")
    }

    @Test("strips artifact when it appears mid-sentence")
    func midSentenceArtifact() {
        let text = "Hello [blank_audio] world"
        #expect(TranscriptionEngineArtifactsFilter.apply(text) == "Hello world")
    }

    @Test("strips decorated streaming blank-audio artifact")
    func decoratedStreamingArtifact() {
        #expect(TranscriptionEngineArtifactsFilter.apply(">> [BLANK_AUDIO]") == "")
        #expect(TranscriptionEngineArtifactsFilter.apply(">> [BLANK_AUDIO] Hello") == "Hello")
        #expect(TranscriptionEngineArtifactsFilter.apply(">> Hello") == ">> Hello")
    }

    @Test func decoderIDsDistinguishControlsFromLiteralSpeech() {
        let tokens = [(1, "<|nospeech|>"), (500, "<|"), (501, "nospeech"), (502, "|>"), (234, "!")]
        let timings = tokens.map { TokenTiming(token: $0.1, tokenId: $0.0, startTime: 0, endTime: 1, confidence: 1) }
        let result = ASRResult(text: tokens.map { $0.1 }.joined(), confidence: 1, duration: 2, processingTime: 1, tokenTimings: timings)
        for model in [BackendOption.parakeetRedux, .phonon25, .parakeetMultilingual] {
            let speech = FluidAudioTranscriber.speechResult(result, modelID: model.model)
            #expect(speech.text == "<|nospeech|>!")
            #expect(speech.tokenTimings?.map(\.tokenId) == [500, 501, 502, 234])
        }
        #expect(FluidAudioTranscriber.speechResult(result, modelID: BackendOption.parakeetEnglish.model).text == result.text)
        let pieces = [(24885, "<|en|>"), (400, "<"), (401, "|en|> &lt; applause")]
        let joined = pieces.map { SenseVoiceTranscriber.decoderPiece(id: $0.0, piece: $0.1) }.joined()
        #expect(!joined.contains("<"))
        #expect(SenseVoiceTranscriber.restoreLiteralText(joined) == "<|en|> &lt; applause")
        #expect(nemotronDecodeTokens([2947, 500, 501], tokenizer: [2947: "<en-US>", 500: "<en-", 501: "US>"],
            stripAngleBracketTags: true, trim: true) == "<en-US>")
    }

    @Test("strips foreign-language placeholders without removing ordinary sentences")
    func foreignLanguagePlaceholder() {
        #expect(TranscriptionEngineArtifactsFilter.apply("[SPEAKING IN FOREIGN LANGUAGE]") == "")
        #expect(
            TranscriptionEngineArtifactsFilter.apply("Speaking in a foreign language.") ==
                "Speaking in a foreign language."
        )
        #expect(TranscriptionEngineArtifactsFilter.apply("Hello [speaking in foreign language] world") == "Hello world")
        #expect(TranscriptionEngineArtifactsFilter.apply("[screaming]") == "")
        #expect(
            TranscriptionEngineArtifactsFilter.apply("We discussed speaking in foreign language classes.") ==
                "We discussed speaking in foreign language classes."
        )
    }

    @Test func textOnlyStagesPreserveLiteralControlSpellings() {
        let text = "<EOU> <|no|> <|nocaptions|> <unk> <applause> applause"
        #expect(TranscriptionEngineArtifactsFilter.apply(text) == text)
        #expect(TranscriptionEngineArtifactsFilter.applyToPartialText(text) == text)
        #expect(TranscriptionEngineArtifactsFilter.applyToCommittedText(text) == text)
        #expect(TranscriptionEngineArtifactsFilter.applyPreservingLayout(text) == text)
    }

    @Test("cleans segment text and drops segments left empty")
    func cleansSegments() {
        let segments = [
            SpeechSegment(start: 0, end: 1, text: "[silence]"),
            SpeechSegment(start: 1, end: 2, text: "Hei <|nospeech|> alle"),
            SpeechSegment(start: 2, end: 3, text: "Det er bra"),
        ]
        let cleaned = TranscriptionEngineArtifactsFilter.apply(to: segments)
        #expect(cleaned.map(\.text) == ["Hei <|nospeech|> alle", "Det er bra"])
        #expect(cleaned.map(\.start) == [1, 2])
        #expect(cleaned.map(\.end) == [2, 3])
        #expect(TranscriptionEngineArtifactsFilter.apply(to: [segments[0]]).isEmpty)
    }

    @Test("strips leaked prompt suffix from transcript")
    func stripsLeakedPromptSuffix() {
        let text = """
        I'm testing local dictation. If a word is unclear, use the most likely word that fits well within the context of the overall sentence transcription.
        """
        #expect(
            TranscriptionEngineArtifactsFilter.apply(text) ==
                "I'm testing local dictation."
        )
    }

    @Test("strips leaked prompt prefix from transcript")
    func stripsLeakedPromptPrefix() {
        let text = "Transcribe the spoken audio accurately. Testing whether this works or not."
        #expect(
            TranscriptionEngineArtifactsFilter.apply(text) ==
                "Testing whether this works or not."
        )
    }

    @Test("removes pure prompt leakage entirely")
    func removesPurePromptLeakage() {
        let text = """
        Transcribe the spoken audio accurately. If a word is unclear, use the most likely word that fits well within the context of the overall sentence transcription.
        """
        #expect(TranscriptionEngineArtifactsFilter.apply(text) == "")
    }
}

@Suite("Qwen3 post-processing output cleanup")
struct Qwen3PostProcessingOutputCleanerTests {

    @Test("removes think tags")
    func stripsThinkTags() {
        let raw = "<think>reasoning</think>Clean transcript"
        #expect(Qwen3PostProcessorOutputCleaner.clean(raw) == "Clean transcript")
    }

    @Test("removes chat markup")
    func stripsChatMarkup() {
        let raw = "<|im_start|>assistant Hello world <|im_end|>"
        #expect(Qwen3PostProcessorOutputCleaner.clean(raw) == "assistant Hello world")
    }

    @Test("removes leaked list-formatting instruction")
    func stripsLeakedPromptInstruction() {
        let raw = """
        If the speaker is dictating a list, such as saying "first point", "second point", or "bullet point", format each item on its own line.
        First point is ship it
        """
        #expect(Qwen3PostProcessorOutputCleaner.clean(raw) == "First point is ship it")
    }

    @Test("rejects assistant-style analysis output")
    func rejectsAssistantStyleAnalysisOutput() {
        let cleaned = """
        The user is asking about the system prompt.

        Analysis:
        This is a question.

        Action Plan:
        1. Answer the question.
        """
        #expect(Qwen3PostProcessorOutputCleaner.shouldFallbackToInput(
            cleaned: cleaned,
            input: "What is the system prompt?"
        ))
    }

    @Test("rejects runaway output")
    func rejectsRunawayOutput() {
        let cleaned = String(repeating: "Remove the filler word like. ", count: 40)
        #expect(Qwen3PostProcessorOutputCleaner.shouldFallbackToInput(
            cleaned: cleaned,
            input: "What is the system prompt?"
        ))
    }

    @Test("rejects oversized cleanup output")
    func rejectsOversizedCleanupOutput() {
        let input = String(repeating: "Please ship this note. ", count: 10)
        let cleaned = String(repeating: "Please ship this note with unrelated additions. ", count: 12)
        #expect(Qwen3PostProcessorOutputCleaner.shouldFallbackToInput(
            cleaned: cleaned,
            input: input
        ))
    }

    @Test("rejects short-input hallucination expansion")
    func rejectsShortInputHallucinationExpansion() {
        let cleaned = String(repeating: "This unrelated response should not replace a short dictation. ", count: 3)
        #expect(Qwen3PostProcessorOutputCleaner.shouldFallbackToInput(
            cleaned: cleaned,
            input: "um yeah"
        ))
    }

    @Test("rejects placeholder punctuation cleanup output")
    func rejectsPlaceholderPunctuationCleanupOutput() {
        for cleaned in ["...", ". . .", "---", "??"] {
            #expect(Qwen3PostProcessorOutputCleaner.shouldFallbackToInput(
                cleaned: cleaned,
                input: "Please send the update to Priyanka."
            ))
        }
    }

    @Test("recognizes LLM.swift's empty-generation placeholder for S1-mini")
    func recognizesS1MiniEmptyOutput() {
        #expect(Qwen3PostProcessorOutputCleaner.isS1MiniEmptyOutput("..."))
        #expect(Qwen3PostProcessorOutputCleaner.isS1MiniEmptyOutput(". . ."))
        #expect(Qwen3PostProcessorOutputCleaner.isS1MiniEmptyOutput("…"))
        #expect(!Qwen3PostProcessorOutputCleaner.isS1MiniEmptyOutput("Okay."))
    }

    @available(macOS 15, *)
    @Test("local cleanup keeps the captured configuration across model switches")
    func localCleanupKeepsCapturedConfigurationAcrossModelSwitches() async {
        let configurableURL = URL(fileURLWithPath: "/tmp/muesli-configurable-cleanup-test.gguf")
        let s1MiniURL = URL(fileURLWithPath: "/tmp/muesli-s1-mini-cleanup-test.gguf")
        let configurable = Qwen3PostProcessor.Configuration(
            modelURL: configurableURL,
            systemPrompt: "Configurable prompt",
            inputFormat: .configurable
        )
        let s1Mini = Qwen3PostProcessor.Configuration(
            modelURL: s1MiniURL,
            systemPrompt: PostProcessorOption.s1MiniSystemPrompt,
            inputFormat: .s1Mini
        )
        let processor = Qwen3PostProcessor(
            modelURL: configurable.modelURL,
            systemPrompt: configurable.systemPrompt,
            inputFormat: configurable.inputFormat
        )

        // Configurable -> S1-mini: the active configuration changes, but the
        // already captured configurable request must still use its own model.
        await processor.reconfigure(
            modelURL: s1Mini.modelURL,
            systemPrompt: s1Mini.systemPrompt,
            inputFormat: s1Mini.inputFormat
        )
        await assertMissingModel(
            processor: processor,
            configuration: configurable,
            expectedPath: configurableURL.path
        )

        // S1-mini -> configurable follows the same rule in the other direction.
        await processor.reconfigure(
            modelURL: configurable.modelURL,
            systemPrompt: configurable.systemPrompt,
            inputFormat: configurable.inputFormat
        )
        await assertMissingModel(
            processor: processor,
            configuration: s1Mini,
            expectedPath: s1MiniURL.path
        )
    }

    @available(macOS 15, *)
    @Test("effective local generation configuration preserves the token budget")
    func effectiveConfigurationPreservesTokenBudget() {
        let configuration = Qwen3PostProcessor.Configuration(
            modelURL: URL(fileURLWithPath: "/tmp/muesli-quill-budget-test.gguf"),
            systemPrompt: QuilTransformationPrompt.system,
            inputFormat: .configurable,
            maxTokenCount: Qwen3PostProcessorConfig.quilMaxContextTokens
        )

        let effective = Qwen3PostProcessor.effectiveConfiguration(for: configuration)

        #expect(effective.maxTokenCount == Qwen3PostProcessorConfig.quilMaxContextTokens)
    }

    @available(macOS 15, *)
    private func assertMissingModel(
        processor: Qwen3PostProcessor,
        configuration: Qwen3PostProcessor.Configuration,
        expectedPath: String
    ) async {
        do {
            _ = try await processor.process("test", configuration: configuration)
            Issue.record("Expected the test-only missing cleanup model to fail loading")
        } catch {
            #expect(error.localizedDescription.contains(expectedPath))
        }
    }

    @Test("accepts short legitimate cleanup output")
    func acceptsShortLegitimateCleanupOutput() {
        for cleaned in ["OK.", "Sure.", "No."] {
            #expect(!Qwen3PostProcessorOutputCleaner.shouldFallbackToInput(
                cleaned: cleaned,
                input: "okay sounds good"
            ))
        }
    }

    @Test("rejects catastrophic paragraph truncation on long dictations")
    func rejectsCatastrophicParagraphTruncation() {
        let paragraph = """
        Start the booklet with the captions. Readers who pick up a guide to drawing clouds often want to try something with a pencil before they learn the names of the shapes. A small sketch in the margin can show how to soften an edge without rubbing a hole in the paper. The discussion of light belongs on the facing page because it explains why the brightest part of a cloud can sit beside the darkest shadow. Leave a few blank lines under each sketch so readers can write down what they noticed on their own walk. Actually, change the opening sentence to put the captions first.
        """
        #expect(Qwen3PostProcessorOutputCleaner.shouldFallbackToInput(
            cleaned: "Start the booklet with the captions.",
            input: paragraph
        ))
        #expect(Qwen3PostProcessorOutputCleaner.shouldFallbackToInput(
            cleaned: "Frida, change the deadline in the first sentence to Wednesday.",
            input: paragraph
        ))
    }

    @Test("truncation guard allows formulas, regexes, explicit retractions, and heavy compression")
    func truncationGuardAllowsLegitimateShortOutputs() {
        let longFormulaDictation = String(
            repeating: "so on the quarterly revenue summary sheet for the finance presentation we want the total cell to calculate ",
            count: 3
        ) + "equals sum open paren c four colon c fifteen close paren divided by twelve"
        #expect(!Qwen3PostProcessorOutputCleaner.shouldFallbackToInput(
            cleaned: "=SUM(C4:C15)/12",
            input: longFormulaDictation
        ))

        let longRegexDictation = String(
            repeating: "in the validation filter box match invoice identifiers starting with ",
            count: 5
        ) + "capital a through z three times dash four digits dash three digits"
        #expect(!Qwen3PostProcessorOutputCleaner.shouldFallbackToInput(
            cleaned: "^[A-Z]{3}-\\d{4}-\\d{3}$",
            input: longRegexDictation
        ))

        let longWithRetraction = String(repeating: "Draft sentence about the budget timeline and team owners. ", count: 8)
            + "Scratch that, let's meet tomorrow."
        #expect(!Qwen3PostProcessorOutputCleaner.shouldFallbackToInput(
            cleaned: "Let's meet tomorrow.",
            input: longWithRetraction
        ))

        let longWithStartOver = String(repeating: "Draft sentence about the launch checklist and owners. ", count: 8)
            + "Start over. Ship on Friday."
        #expect(!Qwen3PostProcessorOutputCleaner.shouldFallbackToInput(
            cleaned: "Ship on Friday.",
            input: longWithStartOver
        ))

        let fillerHeavy = String(repeating: "um uh like basically you know ", count: 10)
            + "first call Michael second meet with Jason third reach out to James"
        let compressed = "1. Call Michael.\n2. Meet with Jason.\n3. Reach out to James."
        #expect(!Qwen3PostProcessorOutputCleaner.shouldFallbackToInput(
            cleaned: compressed,
            input: fillerHeavy
        ))

        let prefacedFormula = String(
            repeating: "okay for the notes the formula is ",
            count: 9
        ) + "equals sum if s open paren c two colon c five hundred close paren"
        #expect(!Qwen3PostProcessorOutputCleaner.shouldFallbackToInput(
            cleaned: #"Okay, =SUMIFS(C2:C500,B2:B500,"paid_social")"#,
            input: prefacedFormula
        ))

        let mediumSelfCorrection = "I put the exchange rate in the margin cell. No, sorry, I put the exchange rate in the assumptions cell. The margin calculation itself looks fine."
        #expect(!Qwen3PostProcessorOutputCleaner.shouldFallbackToInput(
            cleaned: "I put the exchange rate in the assumptions cell. The margin calculation itself looks fine.",
            input: mediumSelfCorrection
        ))
    }

    @Test("truncation guard resists incidental phrases, early retractions, punctuated prose, and exact boundaries")
    func truncationGuardResistsBypassesAndEnforcesBoundaries() {
        let baseParagraph = String(
            repeating: "Readers who pick up a guide to drawing clouds often want to try something with a pencil before they learn the names of the shapes. ",
            count: 3
        )
        for incidental in [
            "It is clear that the reviewers need more time to inspect every chapter. ",
            "We cannot ignore that risk during the final review window. ",
            "I will never forget that trip to the observatory last spring. ",
            "Start overall planning early so the schedule holds firm. ",
            "Start over on the budget section while keeping the rest intact. ",
            "Draft one, scratch that, real opening. ",
        ] {
            let input = incidental + baseParagraph
            #expect(Qwen3PostProcessorOutputCleaner.shouldFallbackToInput(
                cleaned: "Real opening sentence only.",
                input: input
            ), "Expected fallback for incidental phrase: \(incidental)")
        }

        for shortProse in [
            "Meet at 9:30 (PT).",
            "Ship on 04/05/26 (firm)",
            "Note: (see @Frida)",
        ] {
            #expect(Qwen3PostProcessorOutputCleaner.shouldFallbackToInput(
                cleaned: shortProse,
                input: baseParagraph
            ), "Expected fallback for short prose output: \(shortProse)")
        }

        // Exact boundary checks (no fillers, no retraction cues, no symbols).
        let input299 = String(repeating: "a", count: 299)
        let input300 = String(repeating: "a", count: 300)
        #expect(!Qwen3PostProcessorOutputCleaner.isSevereTruncation(cleaned: String(repeating: "b", count: 70), input: input299))
        #expect(Qwen3PostProcessorOutputCleaner.isSevereTruncation(cleaned: String(repeating: "b", count: 74), input: input300))
        #expect(!Qwen3PostProcessorOutputCleaner.isSevereTruncation(cleaned: String(repeating: "b", count: 75), input: input300))

        let input294 = String(repeating: "a", count: 300)
        #expect(!Qwen3PostProcessorOutputCleaner.isSevereTruncation(cleaned: String(repeating: "b", count: 81), input: input294))
        // droppedChars 219 vs 220 with retention strictly below 0.25 (use 300 -> 80 is 0.266; use 300 -> 74 is 226 dropped).
        // For droppedChars boundary directly: input 300 => retention < 0.25 requires out <= 74 (dropped >= 226).
        // Use input 293? No, input >= 300; so test retention 74/300 (0.247) vs 75/300 (0.25) above.
    }

    @Test("hosted cleanup allows short outputs for custom prompts while protecting the default prompt")
    func hostedCleanupRespectsCustomPromptLengthPolicy() async throws {
        let paragraph = """
        Start the booklet with the captions. Readers who pick up a guide to drawing clouds often want to try something with a pencil before they learn the names of the shapes. A small sketch in the margin can show how to soften an edge without rubbing a hole in the paper. The discussion of light belongs on the facing page because it explains why the brightest part of a cloud can sit beside the darkest shadow. Leave a few blank lines under each sketch so readers can write down what they noticed on their own walk. Actually, change the opening sentence to put the captions first.
        """
        var config = AppConfig()
        config.postProcessorBackend = TranscriptCleanupBackendOption.hosted(.ollama).backend
        config.postProcessorOllamaModel = "qwen4:35b-a3b"
        config.ollamaURL = "http://localhost:11434"
        let mockSend: @Sendable (URLRequest) async throws -> (Data, URLResponse) = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(#"{"message":{"content":"Start the booklet with the captions."}}"#.utf8), response)
        }

        let summary = try await TranscriptCleanupClient.clean(
            text: paragraph,
            systemPrompt: "Summarize the transcript in one short sentence.",
            appContext: nil,
            backend: .hosted(.ollama),
            config: config,
            send: mockSend
        )
        #expect(summary.cleanedOutput == "Start the booklet with the captions.")

        await #expect(throws: TranscriptCleanupError.self) {
            _ = try await TranscriptCleanupClient.clean(
                text: paragraph,
                systemPrompt: PostProcessorOption.defaultSystemPrompt,
                appContext: nil,
                backend: .hosted(.ollama),
                config: config,
                send: mockSend
            )
        }
    }

    @Test("hosted cleanup sanitizer preserves dictated labels and quotes")
    func hostedCleanupSanitizerPreservesLabelsAndQuotes() {
        let raw = """
        Subject: "Muesli launch notes"

        Body: Ask Priyanka to review the "AI Models" settings copy.
        """

        let cleaned = TranscriptCleanupClient.cleanOutput(raw)

        #expect(cleaned.contains(#"Subject: "Muesli launch notes""#))
        #expect(cleaned.contains(#"Body: Ask Priyanka to review the "AI Models" settings copy."#))
        #expect(!Qwen3PostProcessorOutputCleaner.shouldFallbackToInput(
            cleaned: cleaned,
            input: #"Subject quote Muesli launch notes body ask Priyanka to review the quote AI Models quote settings copy"#
        ))
    }
}

private actor RequestedModelTrace {
    private(set) var prepared: [String] = []
    private(set) var loaded: String?
    func prepare(_ model: String) { prepared.append(model); loaded = model }
}
