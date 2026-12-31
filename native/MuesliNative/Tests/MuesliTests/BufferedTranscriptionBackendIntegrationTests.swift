import Foundation
import FluidAudio
import MuesliCore
import Testing
import WhisperKit
@testable import MuesliNativeApp

@Suite("Buffered transcription model integration", .serialized)
struct BufferedTranscriptionBackendIntegrationTests {
    // Requires the shared pack and en.wav, ru.wav and uk.wav containing speech.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MUESLI_TINYASR_FIXTURES"] != nil))
    func tinyASRLiveAndRecordedAudio() async throws {
        try await verifyTinyASR(auto: false)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MUESLI_TINYASR_FIXTURES"] != nil
                   && TinyASRBackend.isPackInstalled(TinyASRPackCatalog.defaultPack)))
    func tinyASRAutoDetectMatchesManualLanguage() async throws {
        try await verifyTinyASR(auto: true)
    }

    private func verifyTinyASR(auto: Bool) async throws {
        let path = try #require(ProcessInfo.processInfo.environment["MUESLI_TINYASR_FIXTURES"])
        let pack = TinyASRPackCatalog.defaultPack
        try #require(TinyASRBackend.isPackInstalled(pack))
        let coordinator = TranscriptionCoordinator()
        for code in ["en", "ru", "uk"] {
            let url = URL(fileURLWithPath: path).appendingPathComponent(code + ".wav")
            let samples = try AudioConverter().resampleAudioFile(url)
            let language: String? = auto ? nil : code
            try await coordinator.preloadRequired(
                backend: .tinyASR, includeMeetingHelpers: false, tinyASRPack: pack
            )
            let output = BufferedSmokeOutput()
            let session = try coordinator.makeBufferedTranscriptionSession(
                backend: .tinyASR, whisperLanguage: .auto, parakeetLanguage: .auto,
                tinyASRPack: pack, tinyASRLanguage: language,
                onUpdate: { output.receive($0) }, onFailure: { output.fail($0) })
            session.enqueue(samples)
            for _ in 0..<100 where output.lastText.isEmpty && output.failure == nil {
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(!output.lastText.isEmpty)
            await session.finish()
            #expect(output.failure == nil)
            let saved = try await coordinator.transcribeRecordedAudio(
                at: url, backend: .tinyASR, tinyASRPack: pack, tinyASRLanguage: language
            )
            #expect(!saved.text.isEmpty)
            #expect(!saved.hasPartialLoss)
            if auto {
                let manual = try await coordinator.transcribeRecordedAudio(
                    at: url, backend: .tinyASR, tinyASRPack: pack, tinyASRLanguage: code
                )
                #expect(saved.text == manual.text)
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MUESLI_BUFFERED_PARAKEET_SMOKE"] == "1"
                   && ProcessInfo.processInfo.environment["MUESLI_BUFFERED_SOAK_FIXTURE_DIR"] != nil))
    func parakeetV3ProgressesAcrossMultipleSpeechWindows() async throws {
        let directory = try #require(ProcessInfo.processInfo.environment["MUESLI_BUFFERED_SOAK_FIXTURE_DIR"])
        try #require(ManagedASRModelPlans.parakeetV3().isComplete(), "A validated local v3 installation is required; this test must not download or repair models")
        let converter = AudioConverter()
        var samples: [Float] = []
        for name in ["01-validation-request-21.4s.wav", "02-release-readiness-19.8s.wav", "03-diff-explanation-16.9s.wav"] {
            samples += try converter.resampleAudioFile(URL(fileURLWithPath: directory).appendingPathComponent(name))
            samples += Array(repeating: 0, count: 16_000)
        }
        let transcriber = FluidAudioTranscriber()
        try await transcriber.loadModels(version: .v3)
        let output = BufferedSmokeOutput()
        let session = BufferedTranscriptionSession(decode: {
            try await transcriber.transcribePreview(samples: $0, expectedVersion: .v3)
        }, onUpdate: { output.receive($0) }, onFailure: { output.fail($0) },
        onDiagnostic: { print("[buffered-soak] \($0)") })
        var events = output.stream.makeAsyncIterator()
        var previousEnd = 0
        var committed = ""
        var prefixAt30Seconds = ""
        for end in stride(from: 32_000, through: samples.count, by: 16_000) {
            session.enqueue(Array(samples[previousEnd..<end]))
            previousEnd = end
            let update = try #require(await events.next(), "Soak failed: \(output.failure ?? "unknown")")
            #expect(update.committedText.utf16.starts(with: committed.utf16))
            committed = update.committedText
            if end == 30 * 16_000 { prefixAt30Seconds = committed }
            print("[buffered-soak] seconds=\(end / 16_000) committed=\(committed.count) draft=\(update.tail.count)")
        }
        if previousEnd < samples.count { session.enqueue(Array(samples[previousEnd...])) }
        let reuse = await session.finishForReuse()
        print("[buffered-reuse] parakeet eligible=\(reuse.canReuse) reason=\(String(describing: reuse.fallbackReason)) \(reuse.diagnostics)")
        #expect(reuse.canReuse, "Complete multiwindow speech must not require a second ASR pass")
        #expect(output.failure == nil)
        #expect(!prefixAt30Seconds.isEmpty)
        #expect(committed.count > prefixAt30Seconds.count)
        #expect(session.diagnostics.receivedSamples == samples.count)
        // Each source ends with one of these phrases. Check every recording's
        // tail survives the seams, rather than merely observing a growing count.
        let finalWords = output.lastText.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: " ")
        for phrase in ["help them out", "cutting a release", "in that difference"] {
            #expect(finalWords.contains(phrase))
        }
        await transcriber.shutdown()
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MUESLI_BUFFERED_REUSE_SMOKE"] == "1"
                   && ProcessInfo.processInfo.environment["MUESLI_BUFFERED_SOAK_FIXTURE_DIR"] != nil),
          arguments: ["parakeet", "whisper"])
    func completedClearSpeechCanSkipFullRetranscription(backend: String) async throws {
        let directory = try #require(ProcessInfo.processInfo.environment["MUESLI_BUFFERED_SOAK_FIXTURE_DIR"])
        // These fixtures include low-confidence words and timestamp revisions;
        // those must not disqualify an otherwise complete streaming result.
        let fixture = backend == "parakeet" ? "01-validation-request-21.4s.wav" : "02-release-readiness-19.8s.wav"
        let samples = try AudioConverter().resampleAudioFile(
            URL(fileURLWithPath: directory).appendingPathComponent(fixture))
        if backend == "parakeet" {
            try #require(ManagedASRModelPlans.parakeetV3().isComplete())
            let transcriber = FluidAudioTranscriber()
            try await transcriber.loadModels(version: .v3)
            do {
                try await assertProgressivePreview(samples: samples, label: "parakeet-reuse", requireReuse: true) {
                    try await transcriber.transcribePreview(samples: $0, expectedVersion: .v3)
                }
                await transcriber.shutdown()
            } catch { await transcriber.shutdown(); throw error }
        } else {
            let model = ProcessInfo.processInfo.environment["MUESLI_BUFFERED_WHISPER_MODEL"] ?? "large-v3-v20240930_626MB"
            try #require(ManagedASRModelPlans.whisperKit(modelName: model).isComplete())
            let transcriber = WhisperKitTranscriber()
            try await transcriber.loadModel(modelName: model)
            do {
                try await assertProgressivePreview(samples: samples, label: "whisper-reuse", requireReuse: true,
                                                  smoothWhisperPreviews: true) {
                    try await transcriber.transcribePreview(samples: $0, expectedModel: model)
                }
                await transcriber.shutdown()
            } catch { await transcriber.shutdown(); throw error }
        }
    }

    /// Opt in with a nonprivate speech fixture and an already installed v3 model.
    /// No downloads are permitted by this test's preconditions.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MUESLI_BUFFERED_PARAKEET_SMOKE"] == "1"
                   && ProcessInfo.processInfo.environment["MUESLI_BUFFERED_SPEECH_FIXTURE"] != nil))
    func parakeetV3RealAudioProducesTimedPreviews() async throws {
        let fixture = try #require(ProcessInfo.processInfo.environment["MUESLI_BUFFERED_SPEECH_FIXTURE"])
        try #require(ManagedASRModelPlans.parakeetV3().isComplete(), "A validated local v3 installation is required; this test must not download or repair models")
        let samples = try AudioConverter().resampleAudioFile(URL(fileURLWithPath: fixture))
        #expect(samples.count >= 15 * 16_000)
        let transcriber = FluidAudioTranscriber()
        try await transcriber.loadModels(version: .v3)
        var nonemptyPreviews = 0
        for seconds in [2, 3, 5, 9, 10, 15] {
            let count = min(samples.count, seconds * 16_000)
            do {
                let started = Date()
                let window = try await transcriber.transcribePreview(samples: Array(samples.prefix(count)), expectedVersion: .v3)
                let elapsed = Date().timeIntervalSince(started)
                print("[buffered-smoke] seconds=\(seconds) chars=\(window.text.count) words=\(window.words.count) end=\(window.words.last?.end ?? 0) decode_ms=\(Int(elapsed * 1000))")
                if ProcessInfo.processInfo.environment["MUESLI_BUFFERED_SMOKE_VERBOSE"] == "1" {
                    print("[buffered-smoke] timed_words=\(window.words)")
                }
                // Early prefixes may contain silence or too little context.
                // Empty hypotheses must remain valid and allow later decoding.
                if !window.text.isEmpty {
                    nonemptyPreviews += 1
                    #expect(!window.words.isEmpty)
                }
                #expect(window.words.allSatisfy { $0.start >= 0 && $0.end <= Double(count) / 16_000 + 0.25 })
            } catch {
                Issue.record("Parakeet preview failed at \(seconds) seconds: \(error)")
            }
        }
        #expect(nonemptyPreviews > 0)
        let updates = BufferedSmokeOutput()
        let session = BufferedTranscriptionSession(decode: {
            try await transcriber.transcribePreview(samples: $0, expectedVersion: .v3)
        }, onUpdate: { updates.receive($0) }, onFailure: { updates.fail($0) })
        session.enqueue(Array(samples.prefix(25 * 16_000)))
        await session.finish()
        #expect(updates.failure == nil)
        #expect(updates.lastTextCount > 0)
        #expect(session.diagnostics.decodeCount >= 2)
        print("[buffered-smoke] rolling_received_samples=\(session.diagnostics.receivedSamples) decodes=\(session.diagnostics.decodeCount) updates=\(session.diagnostics.revision)")

        try await assertProgressivePreview(samples: samples, label: "v3") {
            try await transcriber.transcribePreview(samples: $0, expectedVersion: .v3)
        }
        await transcriber.shutdown()
    }

    enum FamilyModel: String, CaseIterable, Sendable {
        case v2, redux, unified

        var plan: ManagedASRModelPlan {
            switch self {
            case .v2: return ManagedASRModelPlans.parakeetV2()
            case .redux: return ManagedASRModelPlans.parakeetRedux()
            case .unified: return ManagedASRModelPlans.parakeetUnified()
            }
        }
    }

    /// Explicitly opt in with a nonprivate speech fixture longer than 15 seconds.
    /// Strict completion markers exclude legacy caches whose failed runtime load
    /// would otherwise trigger an automatic repair/download.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MUESLI_BUFFERED_PARAKEET_FAMILY_SMOKE"] == "1"
                   && ProcessInfo.processInfo.environment["MUESLI_BUFFERED_SPEECH_FIXTURE"] != nil),
          arguments: FamilyModel.allCases)
    func parakeetFamilyRealAudioProducesProgressivePreviews(model: FamilyModel) async throws {
        try #require(model.plan.isComplete(), "Install and validate \(model.rawValue) locally before opting into this no-download smoke test")
        let fixture = try #require(ProcessInfo.processInfo.environment["MUESLI_BUFFERED_SPEECH_FIXTURE"])
        let fixtureURL = URL(fileURLWithPath: fixture)
        let samples = try AudioConverter().resampleAudioFile(fixtureURL)
        try #require(samples.count > 15 * 16_000, "The public speech fixture must cross the 15-second rolling window")
        if model == .unified {
            let transcriber = ParakeetUnifiedTranscriber()
            do {
                try await transcriber.loadModels()
                try await assertProgressivePreview(samples: samples, label: model.rawValue) {
                    try await transcriber.transcribePreview(samples: $0)
                }
                let final = try await transcriber.transcribe(wavURL: fixtureURL)
                #expect(!final.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                print("[buffered-smoke] model=\(model.rawValue) final_chars=\(final.text.count)")
                await transcriber.shutdown()
            } catch {
                await transcriber.shutdown()
                throw error
            }
        } else {
            let version: AsrModelVersion = model == .v2 ? .v2 : .redux
            let transcriber = FluidAudioTranscriber()
            do {
                try await transcriber.loadModels(version: version)
                try await assertProgressivePreview(samples: samples, label: model.rawValue) {
                    try await transcriber.transcribePreview(samples: $0, expectedVersion: version)
                }
                let final = try await transcriber.transcribe(wavURL: fixtureURL, expectedVersion: version)
                #expect(!final.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                print("[buffered-smoke] model=\(model.rawValue) final_chars=\(final.text.count)")
                await transcriber.shutdown()
            } catch {
                await transcriber.shutdown()
                throw error
            }
        }
    }

    /// Whisper is intentionally exercised through the production
    /// adapter. Opt in only with an installed model and a public speech fixture;
    /// optional raw word diagnostics are restricted to this explicit smoke run.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MUESLI_BUFFERED_WHISPER_SMOKE"] == "1"
                   && ProcessInfo.processInfo.environment["MUESLI_BUFFERED_SPEECH_FIXTURE"] != nil))
    func whisperRealAudioProducesTimedProgressivePreviews() async throws {
        let model = ProcessInfo.processInfo.environment["MUESLI_BUFFERED_WHISPER_MODEL"] ?? "tiny"
        let plan = ManagedASRModelPlans.whisperKit(modelName: model)
        try #require(plan.isComplete(), "A validated local Whisper installation is required; this test must not download or repair models")
        let fixture = try #require(ProcessInfo.processInfo.environment["MUESLI_BUFFERED_SPEECH_FIXTURE"])
        let fixtureURL = URL(fileURLWithPath: fixture)
        let samples = try AudioConverter().resampleAudioFile(fixtureURL)
        try #require(samples.count >= 21 * 16_000, "Use the public 21.4-second regression fixture to cover every 2...21-second prefix")
        let verbose = ProcessInfo.processInfo.environment["MUESLI_BUFFERED_SMOKE_VERBOSE"] == "1"
        let transcriber = WhisperKitTranscriber()
        var diagnosticWhisper: WhisperKit?
        do {
            try await transcriber.loadModel(modelName: model)
            var nonemptyPreviews = 0
            var deferredPreviews = 0
            var lastValidPrefix = 0
            var lastDeferredPrefix = 0
            for seconds in 2...21 {
                let chunk = Array(samples.prefix(seconds * 16_000))
                do {
                    let start = Date()
                    let window = try await transcriber.transcribePreview(samples: chunk, expectedModel: model)
                    lastValidPrefix = seconds
                    if !window.text.isEmpty {
                        nonemptyPreviews += 1
                        #expect(!window.words.isEmpty)
                    }
                    #expect(window.words.allSatisfy { $0.start >= 0 && $0.end <= Double(seconds) + 0.25 })
                    print("[buffered-smoke] model=whisper-\(model) seconds=\(seconds) chars=\(window.text.count) words=\(window.words.count) max_end=\(window.words.map(\.end).max() ?? 0) decode_ms=\(Int(Date().timeIntervalSince(start) * 1000))")
                } catch let deferral as BufferedTranscriptionPreviewDeferral {
                    deferredPreviews += 1
                    lastDeferredPrefix = seconds
                    print("[buffered-smoke] model=whisper-\(model) seconds=\(seconds) deferred=\(deferral.rawValue)")
                } catch {
                    Issue.record("Whisper \(model) production preview failed at \(seconds) seconds: \(error)")
                    if verbose {
                        // Diagnose text/word alignment without replacing the
                        // production adapter under test or permitting downloads.
                        do {
                            if diagnosticWhisper == nil {
                                diagnosticWhisper = try await WhisperKit(WhisperKitConfig(
                                    modelFolder: plan.cacheDirectory.path,
                                    computeOptions: ModelComputeOptions(audioEncoderCompute: .cpuAndNeuralEngine,
                                                                        textDecoderCompute: .cpuAndNeuralEngine),
                                    download: false))
                            }
                            var options = WhisperKitTranscriber.makeDecodeOptions(language: .defaultLanguage, modelName: model)
                            options.wordTimestamps = true
                            let results: [TranscriptionResult] = try await diagnosticWhisper!.transcribe(audioArray: chunk, decodeOptions: options)
                            for result in results {
                                let words = result.segments.flatMap { $0.words ?? [] }
                                print("[buffered-smoke] whisper_raw seconds=\(seconds) text=\(String(reflecting: result.text)) words=\(words) max_end=\(words.map(\.end).max() ?? 0)")
                            }
                        } catch {
                            print("[buffered-smoke] whisper_raw_failed seconds=\(seconds) error=\(error)")
                        }
                    }
                }
            }
            #expect(nonemptyPreviews > 0)
            #expect(lastValidPrefix > lastDeferredPrefix, "A later prefix must recover after a temporary alignment deferral")
            print("[buffered-smoke] model=whisper-\(model) deferred_prefixes=\(deferredPreviews)")
            diagnosticWhisper = nil
            let preview = try await assertProgressivePreview(samples: samples, label: "whisper-\(model)", smoothWhisperPreviews: true) {
                try await transcriber.transcribePreview(samples: $0, expectedModel: model)
            }
            // An apparently successful roll can still lose the beginning if
            // unstable timings misclassify already-observed speech as silence.
            // This opt-in test uses the documented public 21.4-second fixture.
            let previewWords = preview.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: " ")
            for phrase in ["before we go", "validate your findings", "help them out"] {
                #expect(previewWords.contains(phrase), "The preview must retain speech on both sides of every audio-window boundary")
            }
            let final = try await transcriber.transcribe(wavURL: fixtureURL, expectedModel: model)
            #expect(!final.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            print("[buffered-smoke] model=whisper-\(model) final_chars=\(final.text.count)")
            await transcriber.shutdown()
        } catch {
            await transcriber.shutdown()
            throw error
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MUESLI_BUFFERED_WHISPER_SMOKE"] == "1"
                   && ProcessInfo.processInfo.environment["MUESLI_BUFFERED_SOAK_FIXTURE_DIR"] != nil))
    func whisperProgressesAcrossMultipleSpeechWindows() async throws {
        let directory = try #require(ProcessInfo.processInfo.environment["MUESLI_BUFFERED_SOAK_FIXTURE_DIR"])
        let model = ProcessInfo.processInfo.environment["MUESLI_BUFFERED_WHISPER_MODEL"] ?? "tiny"
        try #require(ManagedASRModelPlans.whisperKit(modelName: model).isComplete(),
            "Requires an installed validated model; no downloads or repairs")
        let converter = AudioConverter()
        var samples: [Float] = []
        for name in ["01-validation-request-21.4s.wav", "02-release-readiness-19.8s.wav", "03-diff-explanation-16.9s.wav"] {
            samples += try converter.resampleAudioFile(URL(fileURLWithPath: directory).appendingPathComponent(name))
            samples += Array(repeating: 0, count: 16_000)
        }
        let transcriber = WhisperKitTranscriber()
        do {
            try await transcriber.loadModel(modelName: model)
            let preview = try await assertProgressivePreview(samples: samples, label: "whisper-\(model)-soak", requireReuse: true, smoothWhisperPreviews: true) {
                try await transcriber.transcribePreview(samples: $0, expectedModel: model)
            }
            let words = preview.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: " ")
            for phrase in ["before we go", "help them out", "cutting a release", "in that difference"] {
                #expect(words.contains(phrase), "Every source recording must survive the rolling boundaries")
            }
            await transcriber.shutdown()
        } catch {
            await transcriber.shutdown()
            throw error
        }
    }

    /// Public speech delivered at microphone speed, including pauses longer than
    /// a normal preview window. This exercises the engine independently of any
    /// editor viewport; it never accesses the clipboard or the user's composer.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MUESLI_BUFFERED_WHISPER_LONG_PAUSES"] == "1"
                   && ProcessInfo.processInfo.environment["MUESLI_BUFFERED_SOAK_FIXTURE_DIR"] != nil))
    func whisperSustainsFiveMinutesWithLongPauses() async throws {
        let directory = try #require(ProcessInfo.processInfo.environment["MUESLI_BUFFERED_SOAK_FIXTURE_DIR"])
        let model = ProcessInfo.processInfo.environment["MUESLI_BUFFERED_WHISPER_MODEL"] ?? "large-v3-v20240930_626MB"
        try #require(ManagedASRModelPlans.whisperKit(modelName: model).isComplete(), "Requires an installed model; no downloads")
        let converter = AudioConverter()
        let names = ["01-validation-request-21.4s.wav", "02-release-readiness-19.8s.wav", "03-diff-explanation-16.9s.wav"]
        let recordings = try names.map { try converter.resampleAudioFile(URL(fileURLWithPath: directory).appendingPathComponent($0)) }
        var samples: [Float] = []
        var speechRanges: [Range<Int>] = []
        for _ in 0..<4 {
            for (index, recording) in recordings.enumerated() {
                let start = samples.count
                samples += recording
                speechRanges.append(start..<samples.count)
                samples += Array(repeating: 0, count: [2, 8, 18][index] * 16_000)
            }
        }
        try #require(samples.count >= 300 * 16_000)
        let output = BufferedSmokeOutput()
        let configuration = BufferedTranscriptionSession.Configuration.whisper
        let transcriber = WhisperKitTranscriber()
        try await transcriber.loadModel(modelName: model)
        let verbose = ProcessInfo.processInfo.environment["MUESLI_BUFFERED_SMOKE_VERBOSE"] == "1"
        let session = BufferedTranscriptionSession(configuration: configuration, decode: { chunk in
            output.recordDecode(sampleCount: chunk.count)
            let window = try await transcriber.transcribePreview(samples: chunk, expectedModel: model)
            if verbose { print("[long-pause] samples=\(chunk.count) words=\(window.words)") }
            return window
        }, onUpdate: { output.receive($0) }, onFailure: { output.fail($0) },
        onDiagnostic: { print("[long-pause] diagnostic=\($0)") })
        do {
            let clock = ContinuousClock()
            let start = clock.now
            var priorText = ""
            var lastChangedAt = 0
            var checkedUpdates = 0
            var committed = ""
            for offset in stride(from: 0, to: samples.count, by: 1_600) {
                try await clock.sleep(until: start.advanced(by: .milliseconds(offset / 16)))
                try #require(output.failure == nil, "Streaming failed: \(output.failure ?? "unknown")")
                let end = min(offset + 1_600, samples.count)
                session.enqueue(Array(samples[offset..<end]))
                let updates = output.updates
                for update in updates.dropFirst(checkedUpdates) {
                    #expect(update.committedText.utf16.starts(with: committed.utf16))
                    committed = update.committedText
                }
                checkedUpdates = updates.count
                // Cursor delivery publishes committed groups only. Hypothesis
                // changes must not conceal a stalled visible prefix in this test.
                let text = committed
                if text != priorText {
                    print("[long-pause] cursor_update audio_ms=\(end / 16) characters=\(text.utf16.count - priorText.utf16.count)")
                    lastChangedAt = end
                    priorText = text
                }
                if let speech = speechRanges.first(where: { $0.contains(offset) }),
                   end - max(lastChangedAt, speech.lowerBound) > 12 * 16_000 {
                    Issue.record("No visible progress for 12 seconds of resumed speech at audio second \(end / 16_000)")
                    throw BufferedTranscriptionSession.Failure.ownershipUnresolved
                }
                if offset % (10 * 16_000) == 0 {
                    print("[long-pause] audio_s=\(offset / 16_000) text_chars=\(text.count) revisions=\(updates.count)")
                }
            }
            let finishStarted = ContinuousClock.now
            let reuse = await session.finishForReuse()
            #expect(reuse.canReuse, "Successful live recognition must only finish its remaining tail")
            print("[long-pause] finish=\(finishStarted.duration(to: .now))")
            #expect(output.failure == nil)
            #expect(session.diagnostics.receivedSamples == samples.count)
            if verbose { print("[long-pause] final_text=\(output.lastText)") }
            let words = output.lastText.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: " ")
            // Whisper has produced both articles in the recorded hypotheses.
            // Check that every occurrence survives ownership without treating
            // this observed ASR substitution as a missing source repetition.
            for (phrase, variants) in [("before we go", ["before we go"]),
                                       ("help them out", ["help them out"]),
                                       ("cutting a release", ["cutting a release", "cutting it release"]),
                                       ("in that difference", ["in that difference"])] {
                let occurrences = variants.reduce(0) { $0 + words.components(separatedBy: $1).count - 1 }
                if occurrences != 4 {
                    print("[long-pause] content_check_failed occurrences=\(occurrences) expected=4 characters=\(output.lastText.count)")
                }
                #expect(occurrences == 4,
                        "Each of the four source repetitions must survive: \(phrase)")
            }
            #expect(!words.contains("thank you"), "The public sources contain no thank-you phrase")
            print("[long-pause] complete audio_s=\(Double(samples.count) / 16_000) decodes=\(session.diagnostics.decodeCount) characters=\(output.lastTextCount)")
            await transcriber.shutdown()
        } catch {
            session.cancel()
            await transcriber.shutdown()
            throw error
        }
    }

    /// Separate opt-in for neutral Tamil text synthesized locally with macOS
    /// Vani. This is not a private recording or an exact-translation benchmark.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MUESLI_BUFFERED_WHISPER_TAMIL_FIXTURE"] != nil),
          arguments: [WhisperKitLanguage.auto, .tamil])
    func whisperTinySyntheticTamilProgressivePreview(language: WhisperKitLanguage) async throws {
        let model = "tiny"
        try #require(ManagedASRModelPlans.whisperKit(modelName: model).isComplete(),
            "Whisper Tiny must already be validated locally; no model download or repair is permitted")
        let fixture = try #require(ProcessInfo.processInfo.environment["MUESLI_BUFFERED_WHISPER_TAMIL_FIXTURE"])
        let fixtureURL = URL(fileURLWithPath: fixture)
        let samples = try AudioConverter().resampleAudioFile(fixtureURL)
        try #require(samples.count > 15 * 16_000, "Use the completed synthetic Tamil fixture longer than one rolling window")
        let transcriber = WhisperKitTranscriber()
        do {
            try await transcriber.loadModel(modelName: model)
            let preview = try await assertProgressivePreview(samples: samples, label: "whisper-tiny-\(language.rawValue)",
                requireEarlyCommit: false, knownTinyTamilOwnershipInstability: true, smoothWhisperPreviews: true) {
                try await transcriber.transcribePreview(samples: $0, language: language, expectedModel: model)
            }
            let final = try await transcriber.transcribe(wavURL: fixtureURL, language: language, expectedModel: model)
            #expect(!final.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if language == .tamil {
                #expect(preview.unicodeScalars.contains { (0x0B80...0x0BFF).contains($0.value) })
                #expect(final.text.unicodeScalars.contains { (0x0B80...0x0BFF).contains($0.value) })
            }
            print("[buffered-smoke] model=whisper-tiny language=\(language.rawValue) synthetic_tamil_final_chars=\(final.text.count)")
            await transcriber.shutdown()
        } catch {
            await transcriber.shutdown()
            throw error
        }
    }

    // Exercise successive hypotheses and actual window movement, not just one
    // final decode of a long buffer. Shared by v3 and the additional family models.
    @discardableResult
    private func assertProgressivePreview(
        samples: [Float], label: String, requireEarlyCommit: Bool = true, requireReuse: Bool = false,
        knownTinyTamilOwnershipInstability: Bool = false,
        smoothWhisperPreviews: Bool = false, output: BufferedSmokeOutput? = nil,
        configurationOverride: BufferedTranscriptionSession.Configuration? = nil,
        decode: @escaping @Sendable ([Float]) async throws -> BufferedTranscriptionWindow
    ) async throws -> String {
        try #require(samples.count > 15 * 16_000, "The speech fixture must exceed one rolling window")
        let progressive = output ?? BufferedSmokeOutput()
        let recording = BufferedSmokeReplay()
        var configuration = configurationOverride ?? (smoothWhisperPreviews ? .whisper : .init())
        configuration.smoothWhisperPreviews = smoothWhisperPreviews
        let live = BufferedTranscriptionSession(configuration: configuration, decode: { chunk in
            progressive.recordDecode(sampleCount: chunk.count)
            let result: Result<BufferedTranscriptionWindow, Error>
            do { result = .success(try await decode(chunk)) }
            catch { result = .failure(error) }
            if smoothWhisperPreviews { recording.record(sampleCount: chunk.count, result: result) }
            let window = try result.get()
            let duration = Double(chunk.count) / 16_000
            #expect(window.words.allSatisfy { $0.start >= 0 && $0.end <= duration + 0.25 })
            if ProcessInfo.processInfo.environment["MUESLI_BUFFERED_SMOKE_VERBOSE"] == "1" {
                print("[buffered-smoke] model=\(label) progressive_words samples=\(chunk.count) words=\(window.words)")
            }
            return window
        }, onUpdate: { progressive.receive($0) }, onFailure: { progressive.fail($0) },
        onDiagnostic: { print("[buffered-smoke] model=\(label) diagnostic=\($0)") })
        defer { live.cancel() }
        var events = progressive.stream.makeAsyncIterator()
        var previousEnd = 0
        var committed = ""
        var committedBeforeRollover = false
        var textAtEightSeconds = ""
        var textAtFourteenSeconds = ""
        for end in stride(from: 32_000, through: samples.count, by: 16_000) {
            live.enqueue(Array(samples[previousEnd..<end]))
            previousEnd = end
            let update = try #require(await events.next(), "Preview failed: \(progressive.failure ?? "unknown")")
            #expect(update.committedText.utf16.starts(with: committed.utf16))
            committed = update.committedText
            if end == 8 * 16_000 { textAtEightSeconds = update.committedText }
            if end == 14 * 16_000 { textAtFourteenSeconds = update.committedText }
            if end < configuration.windowSamples, !committed.isEmpty { committedBeforeRollover = true }
            print("[buffered-smoke] model=\(label) progressive_seconds=\(end / 16_000) committed=\(committed.count) draft=\(update.tail.count)")
        }
        if requireEarlyCommit {
            #expect(!textAtEightSeconds.isEmpty)
            #expect(textAtFourteenSeconds != textAtEightSeconds, "Live output must keep advancing past the reported five-second freeze")
            #expect(committed != textAtFourteenSeconds, "Live output must advance through the first window boundary before stop")
        }
        if previousEnd < samples.count { live.enqueue(Array(samples[previousEnd...])) }
        let finishStart = ContinuousClock.now
        let reuse = await live.finishForReuse()
        if requireReuse { #expect(reuse.canReuse, "Clear speech should qualify: \(reuse.fallbackReason) \(reuse.diagnostics)") }
        print("[buffered-reuse] model=\(label) finish=\(finishStart.duration(to: .now))")
        print("[buffered-reuse] model=\(label) eligible=\(reuse.canReuse) reason=\(String(describing: reuse.fallbackReason)) \(reuse.diagnostics)")
        if knownTinyTamilOwnershipInstability, progressive.failure == "ownershipUnresolved" {
            // Track the actual model limitation explicitly. Do not classify
            // timestamp validation, overrun, cursor or arbitrary errors as known.
            // The caller separately verifies authoritative full-file decoding.
            withKnownIssue("Whisper Tiny revises Tamil word identity/onsets across windows; continuous Tamil previews remain unresolved") {
                #expect(progressive.failure == nil)
            }
        } else {
            #expect(progressive.failure == nil)
        }
        if requireEarlyCommit { #expect(committedBeforeRollover) }
        #expect(progressive.lastTextCount > 0)
        #expect(progressive.lastText.utf16.starts(with: committed.utf16))
        #expect(live.diagnostics.receivedSamples == samples.count)
        let windows = progressive.decodeSampleCounts
        #expect(zip(windows, windows.dropFirst()).contains { $0.1 < $0.0 }, "The decoder should advance to a shorter rolling window")
        print("[buffered-smoke] model=\(label) received_samples=\(live.diagnostics.receivedSamples) decodes=\(live.diagnostics.decodeCount) final_chars=\(progressive.lastTextCount)")
        if smoothWhisperPreviews, progressive.failure == nil {
            // Decode once, replay precisely the same model hypotheses without
            // smoothing. Presentation must not affect PCM windows or ownership.
            let baseline = BufferedSmokeOutput()
            let baselineFinal = try await assertProgressivePreview(
                samples: samples, label: label + "-baseline", requireEarlyCommit: requireEarlyCommit,
                output: baseline, configurationOverride: configuration,
                decode: { try recording.next(sampleCount: $0.count) })
            #expect(recording.remaining == 0)
            #expect(progressive.decodeSampleCounts == baseline.decodeSampleCounts)
            #expect(progressive.updates.map(\.committedText) == baseline.updates.map(\.committedText))
            #expect(progressive.lastText == baselineFinal, "Final flush must preserve every raw word")
            let smoothCost = progressive.liveRewriteCost
            let baselineCost = baseline.liveRewriteCost
            #expect(smoothCost <= baselineCost, "Smoothing must reduce speculative replacement on the public fixture")
            print("[buffered-smoothing] model=\(label) baseline_rewritten=\(baselineCost) smoothed_rewritten=\(smoothCost) updates=\(progressive.updates.count)")
        }
        return progressive.lastText
    }
}

private final class BufferedSmokeOutput: @unchecked Sendable {
    private let lock = NSLock()
    private var error: String?
    private var textCount = 0
    private var text = ""
    private var sampleCounts: [Int] = []
    private var history: [BufferedTranscriptionUpdate] = []
    let stream: AsyncStream<BufferedTranscriptionUpdate>
    private let continuation: AsyncStream<BufferedTranscriptionUpdate>.Continuation
    init() {
        let pair = AsyncStream<BufferedTranscriptionUpdate>.makeStream()
        stream = pair.stream
        continuation = pair.continuation
    }
    var updates: [BufferedTranscriptionUpdate] { lock.withLock { history } }
    /// Match live cursor suffix replacement; exclude the authoritative final
    /// flush because it is separately applied by the final cleanup path.
    var liveRewriteCost: Int {
        let values = updates.dropLast()
        return zip(values, values.dropFirst()).reduce(0) { total, pair in
            let shared = zip(pair.0.text, pair.1.text).prefix { String($0.0).utf16.elementsEqual(String($0.1).utf16) }.count
            return total + pair.0.text.count - shared
        }
    }
    var failure: String? { lock.withLock { error } }
    var lastTextCount: Int { lock.withLock { textCount } }
    var lastText: String { lock.withLock { text } }
    var decodeSampleCounts: [Int] { lock.withLock { sampleCounts } }
    func recordDecode(sampleCount: Int) { lock.withLock { sampleCounts.append(sampleCount) } }
    func receive(_ update: BufferedTranscriptionUpdate) {
        lock.withLock {
            history.append(update)
            textCount = update.text.count
            text = update.text
        }
        continuation.yield(update)
    }
    func fail(_ failure: Error) {
        lock.withLock { error = String(describing: failure) }
        continuation.finish()
    }
}

/// Model outcomes are replayed in decode order, including expected deferrals.
/// The lock supports the engine's asynchronous decoder without actor reordering.
private final class BufferedSmokeReplay: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [(Int, Result<BufferedTranscriptionWindow, Error>)] = []
    private var index = 0
    var remaining: Int { lock.withLock { values.count - index } }
    func record(sampleCount: Int, result: Result<BufferedTranscriptionWindow, Error>) {
        lock.withLock { values.append((sampleCount, result)) }
    }
    func next(sampleCount: Int) throws -> BufferedTranscriptionWindow {
        try lock.withLock {
            let value = try #require(index < values.count ? values[index] : nil)
            index += 1
            #expect(value.0 == sampleCount, "Presentation must not change audio ownership")
            return try value.1.get()
        }
    }
}
