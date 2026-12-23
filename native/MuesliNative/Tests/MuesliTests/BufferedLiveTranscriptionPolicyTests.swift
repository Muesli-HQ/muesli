import Foundation
import FluidAudio
import WhisperKit
import Testing
@testable import MuesliNativeApp

@Suite("Buffered live transcription eligibility and settings")
struct BufferedLiveTranscriptionPolicyTests {
    @Test("Parakeet reloads the requested dictation model after meeting preload for final and preview decoding")
    func parakeetRequestedModelAfterMeetingPreload() async throws {
        let loads = BufferedBackendLoadRecorder()
        let transcriber = FluidAudioTranscriber(modelLoader: { version, allowDownload, _, _ in
            let count = await loads.record(String(describing: FluidAudioModel.version(for: version)), allowDownload: allowDownload)
            // Empty managers keep this test entirely offline. The sentinel on
            // reload proves selection happens before touching either decoder.
            if count > 2 { throw BufferedBackendLoadRecorder.Failure.requestedReload }
            return AsrManager(config: .default)
        })
        try await transcriber.loadModels(version: .v3)
        try await transcriber.loadModels(version: .v3)
        try await transcriber.loadModels(version: .v2)
        await #expect(throws: BufferedBackendLoadRecorder.Failure.requestedReload) {
            _ = try await transcriber.transcribe(wavURL: URL(fileURLWithPath: "/unused.wav"), expectedVersion: .v3)
        }
        await #expect(throws: BufferedBackendLoadRecorder.Failure.requestedReload) {
            _ = try await transcriber.transcribePreview(samples: [0], expectedVersion: .v3)
        }
        #expect(await loads.values == ["v3", "v2", "v3", "v3"])
        #expect(await loads.downloadPermissions == [true, true, true, false])
        await transcriber.shutdown()
    }

    @Test("Whisper reloads the requested dictation model after meeting preload for final and preview decoding")
    func whisperRequestedModelAfterMeetingPreload() async throws {
        let loads = BufferedBackendLoadRecorder()
        let transcriber = WhisperKitTranscriber(modelLoader: { name, allowDownload, _, _ in
            let count = await loads.record(name, allowDownload: allowDownload)
            if count > 2 { throw BufferedBackendLoadRecorder.Failure.requestedReload }
            return try await WhisperKit(WhisperKitConfig(prewarm: false, load: false, download: false))
        })
        try await transcriber.loadModel(modelName: "tiny")
        try await transcriber.loadModel(modelName: "tiny")
        try await transcriber.loadModel(modelName: "large-v3")
        await #expect(throws: BufferedBackendLoadRecorder.Failure.requestedReload) {
            _ = try await transcriber.transcribe(wavURL: URL(fileURLWithPath: "/unused.wav"), expectedModel: "tiny")
        }
        await #expect(throws: BufferedBackendLoadRecorder.Failure.requestedReload) {
            _ = try await transcriber.transcribePreview(samples: [0], expectedModel: "tiny")
        }
        #expect(await loads.values == ["tiny", "large-v3", "tiny", "tiny"])
        #expect(await loads.downloadPermissions == [true, true, true, false])
        await transcriber.shutdown()
    }

    @Test("Cancelled preview requests do not reload models and release the decode permit")
    func cancelledPreviewsDoNotReload() async {
        let loads = BufferedBackendLoadRecorder()
        let parakeet = FluidAudioTranscriber(modelLoader: { version, allowDownload, _, _ in
            _ = await loads.record(String(describing: FluidAudioModel.version(for: version)), allowDownload: allowDownload)
            throw BufferedBackendLoadRecorder.Failure.requestedReload
        })
        let whisper = WhisperKitTranscriber(modelLoader: { name, allowDownload, _, _ in
            _ = await loads.record(name, allowDownload: allowDownload)
            throw BufferedBackendLoadRecorder.Failure.requestedReload
        })
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await #expect(throws: CancellationError.self) {
                _ = try await parakeet.transcribePreview(samples: [0], expectedVersion: .v3)
            }
            await #expect(throws: CancellationError.self) {
                _ = try await whisper.transcribePreview(samples: [0], expectedModel: "tiny")
            }
        }
        await cancelled.value
        #expect(await loads.values.isEmpty)
        // These calls must acquire the permits released by cancelled requests.
        await #expect(throws: BufferedBackendLoadRecorder.Failure.requestedReload) {
            _ = try await parakeet.transcribePreview(samples: [0], expectedVersion: .v3)
        }
        await #expect(throws: BufferedBackendLoadRecorder.Failure.requestedReload) {
            _ = try await whisper.transcribePreview(samples: [0], expectedModel: "tiny")
        }
        #expect(await loads.values == ["v3", "tiny"])
        #expect(await loads.downloadPermissions == [false, false])
    }

    @Test("Parakeet adapters defer text alignment mismatches without dropping recognized words", arguments: [false, true])
    func parakeetAlignmentDeferral(unified: Bool) throws {
        let align = unified ? ParakeetUnifiedTranscriber.previewWindow : FluidAudioTranscriber.previewWindow
        let words: [BufferedTranscriptionWord] = [.init(text: "hello", start: 0, end: 0.5, confidence: 0.9)]
        #expect(throws: BufferedTranscriptionPreviewDeferral.textAlignmentMismatch) {
            _ = try align("hello world", words)
        }
        #expect(throws: BufferedTranscriptionPreviewDeferral.textAlignmentMismatch) {
            _ = try align("hello", [])
        }
        let valid = try align("hello", words)
        #expect(valid.text == "hello")
        #expect(valid.words == words)
        let empty = try align("", [])
        #expect(empty.text.isEmpty)
        #expect(empty.words.isEmpty)
    }

    @Test("Whisper previews use one decode attempt while preserving language and final decode policy",
          arguments: [WhisperKitLanguage.auto, .tamil])
    func whisperPreviewDecodePolicy(language: WhisperKitLanguage) {
        for model in ["tiny", "tiny.en"] {
            let final = WhisperKitTranscriber.makeDecodeOptions(language: language, modelName: model)
            let preview = WhisperKitTranscriber.makePreviewDecodeOptions(language: language, modelName: model)
            #expect(preview.wordTimestamps)
            #expect(preview.temperatureFallbackCount == 0)
            #expect(preview.language == final.language)
            #expect(preview.detectLanguage == final.detectLanguage)
            #expect(final.temperatureFallbackCount == 5)
            #expect(!final.wordTimestamps)
        }
    }

    @Test("Whisper continuity decoding skips alignment without changing language or adding retries",
          arguments: [WhisperKitLanguage.auto, .tamil])
    func whisperContinuityDecodePolicy(language: WhisperKitLanguage) {
        for model in ["tiny", "tiny.en", "large-v3-v20240930_626MB"] {
            let timed = WhisperKitTranscriber.makePreviewDecodeOptions(language: language, modelName: model)
            let untimed = WhisperKitTranscriber.makePreviewDecodeOptions(
                language: language, modelName: model, requiresWordTimings: false)
            #expect(!untimed.wordTimestamps)
            #expect(untimed.temperatureFallbackCount == 0)
            #expect(untimed.language == timed.language)
            #expect(untimed.detectLanguage == timed.detectLanguage)
            if model.hasSuffix(".en") {
                #expect(untimed.language == nil && !untimed.detectLanguage)
            } else if language == .auto {
                #expect(untimed.detectLanguage)
            } else {
                #expect(untimed.language == "ta")
            }
        }
    }

    @Test("Whisper preview validation preserves timed Tamil, punctuation, and whitespace")
    func whisperPreviewPreservesValidScriptAndTiming() throws {
        let text = "வணக்கம் உலகம்."
        let words: [BufferedTranscriptionWord] = [
            .init(text: "வணக்கம்", start: 0.1, end: 0.5),
            .init(text: " உலகம்.", start: 0.6, end: 1)
        ]
        let window = try WhisperKitTranscriber.previewWindow(text: text, words: words, sampleCount: 16_000)
        #expect(window.text.utf16.elementsEqual(text.utf16))
        #expect(window.words.map(\.text).joined().utf16.elementsEqual(text.utf16))
        #expect(window.words.map(\.start) == [0.1, 0.6])
        #expect(window.words.map(\.end) == [0.5, 1])
        let empty = try WhisperKitTranscriber.previewWindow(text: "", words: [], sampleCount: 16_000)
        #expect(empty.text.isEmpty && empty.words.isEmpty)
    }

    @Test("Whisper missing words and text mismatch defer instead of inventing alignment")
    func whisperPreviewAlignmentDeferrals() {
        #expect(throws: BufferedTranscriptionPreviewDeferral.missingWordTimings) {
            try WhisperKitTranscriber.previewWindow(text: "keep every word", words: [], sampleCount: 16_000)
        }
        #expect(throws: BufferedTranscriptionPreviewDeferral.textAlignmentMismatch) {
            try WhisperKitTranscriber.previewWindow(text: "keep every word", words: [
                .init(text: "keep", start: 0, end: 0.5)
            ], sampleCount: 16_000)
        }
        #expect(throws: BufferedTranscriptionPreviewDeferral.textAlignmentMismatch) {
            try WhisperKitTranscriber.previewWindow(text: "Hello!", words: [
                .init(text: "Hello", start: 0, end: 0.5)
            ], sampleCount: 16_000)
        }
    }

    @Test("Whisper rejects padded thirty-second timestamps and nonfinite or reversed timing")
    func whisperPreviewNumericDeferrals() {
        let invalid: [(Double, Double)] = [(.nan, 1), (0, .infinity), (-0.01, 1), (1, 0.5), (0, 29.98)]
        for (start, end) in invalid {
            #expect(throws: BufferedTranscriptionPreviewDeferral.invalidWordTimings) {
                try WhisperKitTranscriber.previewWindow(text: "word", words: [
                    .init(text: "word", start: start, end: end)
                ], sampleCount: 16 * 16_000)
            }
        }
        #expect(throws: BufferedTranscriptionPreviewDeferral.invalidWordTimings) {
            try WhisperKitTranscriber.previewWindow(text: "first second", words: [
                .init(text: "first", start: 1, end: 1.5),
                .init(text: "second", start: 0.5, end: 1)
            ], sampleCount: 2 * 16_000)
        }
    }

    @Test("Whisper timing tolerance is bounded and does not clamp padded results")
    func whisperPreviewTimingTolerance() throws {
        let accepted = try WhisperKitTranscriber.previewWindow(text: "word", words: [
            .init(text: "word", start: 0, end: 1.25)
        ], sampleCount: 16_000)
        #expect(accepted.words.first?.end == 1.25)
        #expect(throws: BufferedTranscriptionPreviewDeferral.invalidWordTimings) {
            try WhisperKitTranscriber.previewWindow(text: "word", words: [
                .init(text: "word", start: 0, end: 1.251)
            ], sampleCount: 16_000)
        }
    }

    @Test("Whisper defers lexical runs collapsed onto one timestamp", arguments: [3, 6, 10])
    func whisperPreviewDefersCollapsedLexicalRun(zeroWords: Int) {
        var words: [BufferedTranscriptionWord] = [.init(text: "What", start: 2.6, end: 3.44)]
        let spellings = ["is", "the", "difference?"]
        for index in 0..<zeroWords {
            words.append(.init(text: spellings[index % spellings.count], start: 3.44, end: 3.44))
            // Punctuation has no independent acoustic support and cannot hide
            // a collapsed lexical run merely by becoming a separate token.
            if index == 1 { words.append(.init(text: ",", start: 3.44, end: 3.44)) }
        }
        words += [.init(text: "Diff", start: 3.44, end: 3.62),
                  .init(text: "means", start: 3.62, end: 3.94)]
        #expect(throws: BufferedTranscriptionPreviewDeferral.collapsedWordTimings) {
            try WhisperKitTranscriber.previewWindow(text: words.map(\.text).joined(separator: " "),
                words: words, sampleCount: 8 * 16_000)
        }
    }

    @Test("Whisper preserves isolated zero words, pairs, distinct times, and short positive multilingual timing")
    func whisperPreviewAcceptsNoncollapsedQuantizedWords() throws {
        let variants: [[BufferedTranscriptionWord]] = [
            [.init(text: "and", start: 0.1, end: 0.1), .init(text: "then", start: 0.1, end: 0.4)],
            [.init(text: "is", start: 0.1, end: 0.1), .init(text: "the", start: 0.1, end: 0.1), .init(text: "difference", start: 0.1, end: 0.5)],
            [.init(text: "one", start: 0.1, end: 0.1), .init(text: "two", start: 0.2, end: 0.2), .init(text: "three", start: 0.3, end: 0.3)],
            [.init(text: "வணக்கம்", start: 0.1, end: 0.1), .init(text: "உலகம்", start: 0.1, end: 0.12), .init(text: "இன்று", start: 0.12, end: 0.14)],
            [.init(text: "fast", start: 0.1, end: 0.12), .init(text: "spoken", start: 0.12, end: 0.14), .init(text: "words", start: 0.14, end: 0.16)],
            [.init(text: "-", start: 0.1, end: 0.1), .init(text: ",", start: 0.1, end: 0.1), .init(text: "!", start: 0.1, end: 0.1)]
        ]
        for words in variants {
            let text = words.map(\.text).joined(separator: " ")
            let window = try WhisperKitTranscriber.previewWindow(text: text, words: words, sampleCount: 16_000)
            #expect(window.text == text)
            #expect(window.words.map(\.start) == words.map(\.start))
            #expect(window.words.map(\.end) == words.map(\.end))
        }
    }

    @Test("All fast local catalog models support buffered previews with analytics routes")
    func supportedModels() {
        let supported = [
            BackendOption.parakeetMultilingual, .parakeetEnglish, .parakeetRedux, .parakeetUnified,
            .phonon25, .medASR, .senseVoiceSmall,
            FluidCatalogModel.unified.option, FluidCatalogModel.barkClean.option, FluidCatalogModel.speechPro.option,
        ] + BackendOption.whisperFamily + BackendOption.bodhanFamily + BackendOption.cohereFamily
        for model in supported {
            #expect(model.supportsBufferedLiveTranscription)
            #expect(!model.isStreamingDictationBackend)
            #expect(model.bufferedLiveAnalyticsRoute != .unknown)
        }
        for model in BackendOption.all where !supported.contains(model) {
            #expect(!model.supportsBufferedLiveTranscription)
            #expect(model.bufferedLiveAnalyticsRoute == .unknown)
        }
    }

    @Test("Coordinator creates buffered sessions for every eligible model and rejects ineligible ones")
    func coordinatorSessionCreation() throws {
        let coordinator = TranscriptionCoordinator()
        let eligible = BackendOption.all.filter(\.supportsBufferedLiveTranscription)
        #expect(eligible.count == 22)
        for model in eligible {
            let session = try coordinator.makeBufferedTranscriptionSession(
                backend: model,
                whisperLanguage: .auto,
                parakeetLanguage: .auto,
                onUpdate: { _ in },
                onFailure: { _ in }
            )
            session.cancel()
        }
        for model in BackendOption.all where !model.supportsBufferedLiveTranscription {
            #expect(throws: (any Error).self) {
                let session = try coordinator.makeBufferedTranscriptionSession(
                    backend: model,
                    whisperLanguage: .auto,
                    parakeetLanguage: .auto,
                    onUpdate: { _ in },
                    onFailure: { _ in }
                )
                session.cancel()
            }
        }
    }

    @Test("Phonon-2.5 buffered session passes its exact modelID and allowDownload false")
    func phonon25BufferedSessionPassesExpectedModelID() async throws {
        let loads = BufferedBackendLoadRecorder()
        let coordinator = TranscriptionCoordinator(fluidAudioTranscriberFactory: {
            FluidAudioTranscriber(modelLoader: { modelID, allowDownload, _, _ in
                _ = await loads.record(modelID, allowDownload: allowDownload)
                throw BufferedBackendLoadRecorder.Failure.requestedReload
            })
        })
        let failureReceived = AsyncStream<Error>.makeStream()
        let session = try coordinator.makeBufferedTranscriptionSession(
            backend: .phonon25,
            whisperLanguage: .auto,
            parakeetLanguage: .auto,
            onUpdate: { _ in },
            onFailure: { error in
                failureReceived.continuation.yield(error)
                failureReceived.continuation.finish()
            }
        )
        session.enqueue([Float](repeating: 0.25, count: 32_000))
        var iterator = failureReceived.stream.makeAsyncIterator()
        let error = await iterator.next()
        #expect((error as? BufferedBackendLoadRecorder.Failure) == .requestedReload)
        #expect(await loads.values == [BackendOption.phonon25.model])
        #expect(await loads.downloadPermissions == [false])
        session.cancel()
    }

    @Test("SenseVoice preview disallows downloads, respects cancellation, and releases its permit")
    func senseVoicePreviewPolicy() async {
        let loads = BufferedBackendLoadRecorder()
        let transcriber = SenseVoiceTranscriber(modelLoader: { allowDownload, _, _ in
            _ = await loads.record("sensevoice", allowDownload: allowDownload)
            throw BufferedBackendLoadRecorder.Failure.requestedReload
        })
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await #expect(throws: CancellationError.self) {
                _ = try await transcriber.transcribePreview(samples: [Float](repeating: 0.1, count: 16_000))
            }
        }
        await cancelled.value
        #expect(await loads.values.isEmpty)
        // Second call also verifies the cancelled request released the decode permit.
        await #expect(throws: BufferedBackendLoadRecorder.Failure.requestedReload) {
            _ = try await transcriber.transcribePreview(samples: [Float](repeating: 0.1, count: 16_000))
        }
        #expect(await loads.values == ["sensevoice"])
        #expect(await loads.downloadPermissions == [false])
        await transcriber.shutdown()
    }

    @Test("Fluid Speech Pro preview filters v3 controls, aligns 80 ms frames, and defers mismatches")
    func fluidSpeechMLXPreviewWindow() throws {
        let pieces: [FluidSpeechMLX.TimedPiece] = [
            .init(tokenID: 0, piece: "<unk>", startFrame: 0, durationFrames: 0),
            .init(tokenID: 1, piece: "<|nospeech|>", startFrame: 0, durationFrames: 1),
            .init(tokenID: 244, piece: "<|spltoken0|>", startFrame: 0, durationFrames: 1),
            .init(tokenID: 300, piece: "▁Hello", startFrame: 2, durationFrames: 4),
            .init(tokenID: 301, piece: "▁wor", startFrame: 6, durationFrames: 2),
            .init(tokenID: 302, piece: "ld", startFrame: 8, durationFrames: 2),
            .init(tokenID: 303, piece: "▁.", startFrame: 10, durationFrames: 0),
        ]
        #expect(FluidSpeechMLX.renderText(from: pieces) == "Hello world.")
        let window = try FluidSpeechMLX.previewWindow(from: pieces, sampleCount: 32_000)
        #expect(window.text == "Hello world.")
        #expect(window.words.count == 3)
        #expect(window.words[0].text == "Hello")
        #expect(abs(window.words[0].start - 0.16) < 0.0001)
        #expect(abs(window.words[0].end - 0.48) < 0.0001)
        #expect(window.words[0].confidence == nil)
        #expect(window.words[1].text == " world")
        #expect(abs(window.words[1].start - 0.48) < 0.0001)
        #expect(abs(window.words[1].end - 0.80) < 0.0001)
        #expect(window.words[2].text == ".")
        #expect(abs(window.words[2].start - 0.80) < 0.0001)
        #expect(abs(window.words[2].end - 0.88) < 0.0001)

        let untimed = try FluidSpeechMLX.previewWindow(from: pieces, sampleCount: 32_000, requiresWordTimings: false)
        #expect(untimed.text == "Hello world.")
        #expect(untimed.words.isEmpty)

        let empty = try FluidSpeechMLX.previewWindow(from: [], sampleCount: 16_000)
        #expect(empty.text.isEmpty && empty.words.isEmpty)
    }

    @Test("Bark 3.0 Clean and Nemotron Unified strip reserved control tokens")
    func barkAndUnifiedControlTokenFiltering() {
        let timings = [
            TokenTiming(token: "<unk>", tokenId: 0, startTime: 0, endTime: 0.1, confidence: 1),
            TokenTiming(token: "<|nospeech|>", tokenId: 1, startTime: 0.1, endTime: 0.2, confidence: 1),
            TokenTiming(token: "<|spltoken0|>", tokenId: 244, startTime: 0.2, endTime: 0.3, confidence: 1),
            TokenTiming(token: "▁Hello", tokenId: 300, startTime: 0.3, endTime: 0.6, confidence: 0.9),
            TokenTiming(token: "▁world", tokenId: 301, startTime: 0.6, endTime: 0.9, confidence: 0.9),
        ]
        let raw = ASRResult(
            text: timings.map(\.token).joined(),
            confidence: 0.9, duration: 1.0, processingTime: 0.1, tokenTimings: timings
        )
        let barkFiltered = FluidAudioTranscriber.speechResult(raw, modelID: FluidCatalogModel.barkClean.rawValue)
        #expect(barkFiltered.text == "Hello world")
        #expect(barkFiltered.tokenTimings?.map(\.tokenId) == [300, 301])

        let unifiedRaw = UnifiedAsrManager.TranscriptionWithTimings(
            text: "<unk>Hello world",
            tokenTimings: [
                TokenTiming(token: "<unk>", tokenId: 0, startTime: 0, endTime: 0.1, confidence: 1),
                TokenTiming(token: "Hello", tokenId: 10, startTime: 0.1, endTime: 0.5, confidence: 0.9),
                TokenTiming(token: " world", tokenId: 11, startTime: 0.5, endTime: 0.9, confidence: 0.9),
            ]
        )
        let unifiedFiltered = ParakeetUnifiedTranscriber.filterSpeechResult(unifiedRaw)
        #expect(unifiedFiltered.text == "Hello world")
        #expect(unifiedFiltered.tokenTimings.map(\.tokenId) == [10, 11])
    }

    @Test("FluidCatalogRuntime warmup runs once, retries after failure, and honors cancellation")
    func fluidCatalogRuntimeWarmupLifecycle() async throws {
        let counter = WarmupCounter()
        var shouldFail = true
        let runtime = FluidCatalogRuntime(
            entry: .unified,
            decode: { _, _ in .init(text: "", segments: []) },
            warmup: {
                let count = await counter.increment()
                if shouldFail && count == 1 {
                    throw BufferedBackendLoadRecorder.Failure.requestedReload
                }
            }
        )
        #expect(runtime.supportsWarmup)
        #expect(!runtime.hasCompletedWarmup)

        // Pre-cancelled call does not invoke warmup or mark complete
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await #expect(throws: CancellationError.self) {
                try await runtime.warmup()
            }
        }
        await cancelled.value
        #expect(await counter.value == 0)
        #expect(!runtime.hasCompletedWarmup)

        // First attempt throws and leaves hasCompletedWarmup false
        await #expect(throws: BufferedBackendLoadRecorder.Failure.requestedReload) {
            try await runtime.warmup()
        }
        #expect(await counter.value == 1)
        #expect(!runtime.hasCompletedWarmup)

        // Retry succeeds and subsequent calls are no-ops
        shouldFail = false
        try await runtime.warmup()
        try await runtime.warmup()
        #expect(await counter.value == 2)
        #expect(runtime.hasCompletedWarmup)

        // In-flight cancellation prevents marking complete
        let cancellingRuntime = FluidCatalogRuntime(
            entry: .barkClean,
            decode: { _, _ in .init(text: "", segments: []) },
            warmup: {
                withUnsafeCurrentTask { $0?.cancel() }
            }
        )
        await #expect(throws: CancellationError.self) {
            try await cancellingRuntime.warmup()
        }
        #expect(!cancellingRuntime.hasCompletedWarmup)
    }

    @Test("ParakeetUnifiedTranscriber warmup is opt-in, non-repeating, clears failed fresh loads, and resets on shutdown")
    func parakeetUnifiedWarmupLifecycle() async throws {
        let loads = WarmupCounter()
        let warmups = WarmupCounter()
        let failWarmup = WarmupFlag()
        let transcriber = ParakeetUnifiedTranscriber(
            modelLoader: { _, _, _, _ in
                _ = await loads.increment()
                return UnifiedAsrManager()
            },
            warmupRunner: { _ in
                _ = await warmups.increment()
                if await failWarmup.value {
                    throw BufferedBackendLoadRecorder.Failure.requestedReload
                }
            }
        )

        // warmup: false loads without running warmup
        try await transcriber.loadModels(localOnly: true, warmup: false)
        #expect(await loads.value == 1)
        #expect(await warmups.value == 0)
        #expect(!(await transcriber.hasCompletedWarmup))

        // Calling again with warmup: true warms the loaded manager once
        try await transcriber.loadModels(localOnly: true, warmup: true)
        try await transcriber.loadModels(localOnly: true, warmup: true)
        #expect(await loads.value == 1)
        #expect(await warmups.value == 1)
        #expect(await transcriber.hasCompletedWarmup)

        // shutdown() resets warmup state so reload with warmup: true warms again
        await transcriber.shutdown()
        #expect(!(await transcriber.hasCompletedWarmup))

        // Warmup failure on a freshly loaded manager clears it so preview throws .notLoaded
        await failWarmup.set(true)
        await #expect(throws: BufferedBackendLoadRecorder.Failure.requestedReload) {
            try await transcriber.loadModels(localOnly: true, warmup: true)
        }
        #expect(await loads.value == 2)
        #expect(await warmups.value == 2)
        #expect(!(await transcriber.hasCompletedWarmup))
        await #expect(throws: ParakeetUnifiedTranscriber.TranscriberError.self) {
            _ = try await transcriber.transcribePreview(samples: [0])
        }

        // Subsequent clean load + warmup succeeds
        await failWarmup.set(false)
        try await transcriber.loadModels(localOnly: true, warmup: true)
        #expect(await loads.value == 3)
        #expect(await warmups.value == 3)
        #expect(await transcriber.hasCompletedWarmup)
        await transcriber.shutdown()
    }

    @Test("Cohere CTC word timings align exact and compound words with full spans")
    func coherePreviewWindowAlignment() throws {
        let ctcWords = [
            SpeechSegment(start: 0.16, end: 0.40, text: "okay"),
            SpeechSegment(start: 0.48, end: 0.72, text: "i'm"),
            SpeechSegment(start: 0.72, end: 1.04, text: "eating"),
            SpeechSegment(start: 1.04, end: 1.28, text: "ice"),
            SpeechSegment(start: 1.32, end: 1.60, text: "cream"),
            SpeechSegment(start: 1.64, end: 1.88, text: "please"),
        ]
        let window = try CohereTranscribeUtils.alignPreviewWindow(
            text: "Okay, I'm eating ice-cream please.",
            ctcWords: ctcWords,
            sampleCount: 32_000
        )
        #expect(window.text == "Okay, I'm eating ice-cream please.")
        #expect(window.words.count == 5)
        #expect(window.words[0].text == "Okay,")
        #expect(window.words[0].start == 0.16)
        // Compound "ice-cream" spans both "ice" (1.04) through "cream" (1.60).
        #expect(window.words[3].text == " ice-cream")
        #expect(window.words[3].start == 1.04)
        #expect(window.words[3].end == 1.60)
        #expect(window.words[4].text == " please.")
        #expect(window.words[4].start == 1.64)
        #expect(window.words[4].end == 1.88)

        // Exact matching never fuzzy-matches "the" to "they".
        let prefixCTC = [
            SpeechSegment(start: 0.10, end: 0.30, text: "they"),
            SpeechSegment(start: 0.40, end: 0.60, text: "the"),
            SpeechSegment(start: 0.65, end: 0.90, text: "cat"),
        ]
        let exactWindow = try CohereTranscribeUtils.alignPreviewWindow(
            text: "The cat.",
            ctcWords: prefixCTC,
            sampleCount: 16_000
        )
        #expect(exactWindow.words[0].start == 0.40)
        #expect(exactWindow.words[1].start == 0.65)

        // Unspaced CJK with multiple CTC pieces defers to untimed continuity mode.
        let cjkCTC = [
            SpeechSegment(start: 0.10, end: 0.40, text: "你好"),
            SpeechSegment(start: 0.45, end: 0.80, text: "世界"),
        ]
        #expect(throws: BufferedTranscriptionPreviewDeferral.textAlignmentMismatch) {
            _ = try CohereTranscribeUtils.alignPreviewWindow(text: "你好，世界。", ctcWords: cjkCTC, sampleCount: 16_000)
        }

        #expect(throws: BufferedTranscriptionPreviewDeferral.missingWordTimings) {
            _ = try CohereTranscribeUtils.alignPreviewWindow(text: "Hello", ctcWords: [], sampleCount: 16_000)
        }
    }

    @Test("Unified previews require loaded models and release their permit after cancellation")
    func unifiedPreviewPreconditions() async {
        let transcriber = ParakeetUnifiedTranscriber()
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try await transcriber.transcribePreview(samples: [0])
                Issue.record("Cancelled preview unexpectedly succeeded")
            } catch is CancellationError {
                // Cancellation is checked before touching Core ML.
            } catch {
                Issue.record("Expected cancellation, got \(error)")
            }
        }
        await cancelled.value
        do {
            _ = try await transcriber.transcribePreview(samples: [0])
            Issue.record("Unloaded preview unexpectedly succeeded")
        } catch ParakeetUnifiedTranscriber.TranscriberError.notLoaded {
            // This second call also proves the cancelled call released its permit.
        } catch {
            Issue.record("Expected notLoaded, got \(error)")
        }
        await transcriber.shutdown()
    }

    @Test("Old and malformed configurations do not enable live field mutation")
    func defaultOff() throws {
        #expect(!AppConfig().enableBufferedLiveDictation)
        for json in ["{}", #"{"enable_buffered_live_dictation":"true"}"#] {
            #expect(!(try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))).enableBufferedLiveDictation)
        }
    }

    @Test("Opt-in and meeting model persist independently")
    func persistence() throws {
        var config = AppConfig()
        config.enableBufferedLiveDictation = true
        config.enableLiveStreamingPartials = true
        config.meetingLiveCaptionBackend = MeetingLiveCaptionBackend.selectedModelBuffered.rawValue
        let restored = try JSONDecoder().decode(AppConfig.self, from: JSONEncoder().encode(config))
        #expect(restored.enableBufferedLiveDictation)
        #expect(restored.enableLiveStreamingPartials)
        #expect(restored.resolvedMeetingLiveCaptionBackend == .selectedModelBuffered)
        #expect(!restored.resolvedMeetingLiveCaptionBackend.producesFinalTranscript)
        config.enableBufferedLiveDictation = false
        #expect(config.enableLiveStreamingPartials)
    }
}

private actor BufferedBackendLoadRecorder {
    enum Failure: Error, Equatable { case requestedReload }
    private(set) var values: [String] = []
    private(set) var downloadPermissions: [Bool] = []

    func record(_ value: String, allowDownload: Bool) -> Int {
        values.append(value)
        downloadPermissions.append(allowDownload)
        return values.count
    }
}

private actor WarmupCounter {
    private(set) var value = 0
    func increment() -> Int {
        value += 1
        return value
    }
}

private actor WarmupFlag {
    private(set) var value = false
    func set(_ newValue: Bool) { value = newValue }
}
