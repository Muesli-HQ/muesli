import AVFoundation
import Foundation
import MuesliCore
import FluidAudio
import MLX
import os
import Testing
@testable import BodhanMetal
@testable import MuesliNativeApp

@Suite("Bodhan compatibility and languages")
struct BodhanBackendTests {
    @Test("streamed language metadata accounts for decoder-skipped silence")
    func streamingMetadataAcrossSilence() async {
        let metadata = BodhanPreviewMetadata()
        let session = BufferedTranscriptionSession(decodeWithoutTimings: { audio in
            metadata.append(.init(startSeconds: 0, endSeconds: Double(audio.count) / 16000,
                languageCode: "ta", wasAutoDetected: true))
            return "தமிழ்"
        }, measurement: { text in
            metadata.measurement(text: text, modelID: BodhanModel.flex.rawValue, outputMode: .mixed)
        }, onSilentAudio: { metadata.advanceSilentAudio(samples: $0) },
        onUpdate: { _ in }, onFailure: { Issue.record("Unexpected stream failure: \($0)") })
        session.enqueue(Array(repeating: 0.2, count: 32_000)
            + Array(repeating: 0, count: 32_000) + Array(repeating: 0.2, count: 8_000))
        let result = await session.finishForReuse()
        #expect(result.canReuse)
        let measurement = session.bodhanMeasurement(for: result.text)
        #expect(measurement?.languageSamples.map(\.startSeconds) == [0, 4])
        #expect(measurement?.languageSamples.map(\.endSeconds) == [2, 4.5])
    }

    @Test("streaming metadata retains absolute language spans and computes switches over the full transcript")
    func previewMetadata() {
        let metadata = BodhanPreviewMetadata()
        metadata.append(.init(startSeconds: 0, endSeconds: 2, languageCode: "ta", wasAutoDetected: true))
        metadata.advanceSilentAudio(samples: 32_000)
        metadata.append(.init(startSeconds: 0, endSeconds: 0.5, languageCode: "en", wasAutoDetected: false))
        let text = "தமிழ் this is English தமிழ்"
        let mixed = metadata.measurement(text: text, modelID: BodhanModel.flex.rawValue, outputMode: .mixed)
        #expect(mixed.languageSamples.map(\.startSeconds) == [0, 4])
        #expect(mixed.languageSamples.map(\.endSeconds) == [2, 4.5])
        #expect(mixed.languageSamples.map(\.languageCode) == ["ta", "en"])
        #expect(mixed.languageSamples.map(\.wasAutoDetected) == [true, false])
        #expect(mixed.runLengths == WordsBeforeCodeSwitch.bodhanMixedRunLengths(in: text))
        #expect(metadata.measurement(text: text, modelID: BodhanModel.flex.rawValue,
                                     outputMode: .romanized).runLengths == nil)
    }

    @Test("live token limits preserve progress while batch still requires EOS")
    func boundedPreviewDecoding() throws {
        for mode in BodhanOutputMode.allCases {
            #expect(BodhanDecodingPolicy.preview.tokenLimit(outputMode: mode) == 64)
            #expect(BodhanDecodingPolicy.batch.tokenLimit(outputMode: mode) == mode.maximumGeneratedTokens)
        }
        try BodhanDecodingPolicy.preview.validateCompletion(endedWithEOS: false)
        try BodhanDecodingPolicy.batch.validateCompletion(endedWithEOS: true)
        #expect(throws: (any Error).self) {
            try BodhanDecodingPolicy.batch.validateCompletion(endedWithEOS: false)
        }
    }

    @Test("opt-in real-time Bodhan replay", .enabled(if: ProcessInfo.processInfo.environment["MUESLI_BODHAN_STREAM_AUDIO"] != nil))
    func realtimeStreamingReplay() async throws {
        guard #available(macOS 15, *) else { return }
        let env = ProcessInfo.processInfo.environment
        if let path = env["MUESLI_MLX_EVAL_METALLIB"] { GPU.metallib = URL(fileURLWithPath: path) }
        let path = try #require(env["MUESLI_BODHAN_STREAM_AUDIO"])
        let model = BodhanModel(rawValue: env["MUESLI_BODHAN_STREAM_MODEL"] ?? "") ?? .flexInt8
        try #require(model.isDownloaded, "Replay requires an existing cached model")
        let backend = try #require(BackendOption.resolve(backend: "bodhan", model: model.rawValue))
        let original = try AudioConverter().resampleAudioFile(URL(fileURLWithPath: path))
        let repeats = Int(env["MUESLI_BODHAN_STREAM_REPEATS"] ?? "4") ?? 4
        let repeated = Array(repeating: original, count: repeats).flatMap { $0 }
        let first = Int(env["MUESLI_BODHAN_STREAM_FIRST_SAMPLE"] ?? "0") ?? 0
        let count = Int(env["MUESLI_BODHAN_STREAM_SAMPLE_COUNT"] ?? "") ?? (repeated.count - first)
        try #require(first >= 0 && count > 0 && first <= repeated.count - count)
        let samples = Array(repeated[first..<first + count])
        let coordinator = TranscriptionCoordinator()
        try await coordinator.preloadRequired(backend: backend, includeMeetingHelpers: false)
        let session = try coordinator.makeBufferedTranscriptionSession(
            backend: backend, whisperLanguage: .auto, parakeetLanguage: .auto,
            bodhanLanguage: .english, bodhanOutputMode: .mixed,
            onUpdate: { update in
                #expect(update.tail.isEmpty)
            }, onFailure: { error in Issue.record("Bodhan replay failed: \(error)") },
            onDiagnostic: { event in
                if event.hasPrefix("continuity_decode:") { print("[bodhan-replay] \(event)") }
            })
        defer { session.cancel() }
        let clock = ContinuousClock()
        let start = clock.now
        for offset in stride(from: 0, to: samples.count, by: 1024) {
            try await clock.sleep(until: start.advanced(by: .milliseconds(offset / 16)))
            try #require(!session.diagnostics.closed, "Session closed before all audio arrived")
            session.enqueue(Array(samples[offset..<min(offset + 1024, samples.count)]))
        }
        let stopped = clock.now
        let result = await session.finishForReuse()
        print("[bodhan-replay] model=\(model.rawValue) samples=\(samples.count) decoded=\(result.decodedThroughSample) updates=\(session.diagnostics.revision) stop=\(stopped.duration(to: clock.now)) reusable=\(result.canReuse)")
        #expect(result.completed && result.canReuse)
        #expect(result.receivedSamples == samples.count)
        #expect(result.decodedThroughSample == samples.count)
        #expect(stopped.duration(to: clock.now) < .seconds(5))
        await coordinator.unloadBodhanTranscriber(ifLoadedModelID: model.rawValue)
    }

    @Test("Bodhan tiers use product names without changing saved model IDs", arguments: BodhanModel.allCases)
    func tierNames(model: BodhanModel) {
        let tier = model.isInt8 ? "Lite" : "Pro"
        #expect(model.tierName == tier)
        #expect(model.name == "Bodhan \(model.isCore ? "Core" : "Flex") \(tier)")
        #expect(BackendOption.resolve(backend: "bodhan", model: model.rawValue)?.label == model.name)
    }

    private let retiredModel = "phequals/indic-conformer-600m-multilingual-coreml-rnnt"

    @Test("Retired Indic model is absent and saved selections resolve to Flex")
    func retiredSelection() {
        #expect(!BackendOption.all.contains { $0.model == retiredModel || $0.backend == "indicasr" })
        #expect(BackendOption.resolve(backend: "indicasr", model: retiredModel) == .bodhanFlex)
        #expect(BackendOption.resolve(backend: "bodhan", model: "missing") == nil)
    }

    @Test("Old Bodhan route preserves Core and Flex selection", arguments: BodhanModel.allCases)
    func oldBodhanRoute(model: BodhanModel) {
        let resolved = BackendOption.resolve(backend: "indicasr", model: model.rawValue)
        #expect(resolved?.backend == "bodhan")
        #expect(resolved?.model == model.rawValue)
    }

    @Test("Persisted dictation and meeting selections migrate without losing language")
    func configMigration() throws {
        let payload: [String: Any] = [
            "stt_backend": "indicasr", "stt_model": retiredModel,
            "meeting_transcription_backend": "indicasr", "meeting_transcription_model": BodhanModel.core.rawValue,
            "indic_asr_language": "ta"
        ]
        let config = try JSONDecoder().decode(AppConfig.self, from: JSONSerialization.data(withJSONObject: payload))
        #expect(config.sttBackend == "bodhan")
        #expect(config.sttModel == BodhanModel.flex.rawValue)
        #expect(config.meetingTranscriptionBackend == "bodhan")
        #expect(config.meetingTranscriptionModel == BodhanModel.core.rawValue)
        #expect(config.resolvedBodhanLanguage == .tamil)
        let roundTrip = try JSONDecoder().decode(AppConfig.self, from: JSONEncoder().encode(config))
        #expect(roundTrip.resolvedBodhanLanguage == .tamil)
        #expect(roundTrip.sttModel == config.sttModel)
    }

    @Test("Language menus reflect the distinct Core and Flex tokenizer prompts")
    func supportedLanguages() {
        let core = BodhanLanguage.choices(for: BodhanModel.core.rawValue)
        let flex = BodhanLanguage.choices(for: BodhanModel.flex.rawValue)
        #expect(core.count == 26) // 25 languages plus auto-detect.
        #expect(flex.count == 28)
        #expect(core.contains(.english) && core.contains(.automatic))
        #expect(!core.contains(.chhattisgarhi) && flex.contains(.chhattisgarhi))
        #expect(!core.contains(.haryanvi) && flex.contains(.haryanvi))
        #expect(BodhanLanguage.choices(for: "missing").isEmpty)
    }

    @Test("Only Flex Mixed output can measure words before a language switch")
    func wbcsOutputEligibility() {
        for model in BodhanModel.allCases {
            for mode in BodhanOutputMode.allCases {
                #expect(mode.supportsWordsBeforeCodeSwitch(modelID: model.rawValue) == (!model.isCore && mode == .mixed))
            }
        }
    }
    @Test("Precision variants have independent downloads and exact artifact sets")
    func variantDownloads() {
        #expect(Set(BodhanModel.allCases.map(\.cacheDirectory)).count == 4)
        #expect(BackendOption.bodhanFamily.count == 4)
        #expect(BackendOption.bodhanFamily.allSatisfy { !BackendOption.experimental.contains($0) })
        for model in BodhanModel.allCases {
            #expect(model.repository == (model.isCore ? BodhanModel.core.rawValue : BodhanModel.flex.rawValue))
            #expect(model.requiredFiles.contains("native-assets/tokenizer.json"))
            #expect(model.requiredFiles.contains("variants/mlx-decoder-int8/config.json") == model.isInt8)
            #expect(!model.requiredFiles.contains("coreml/decoder.mlpackage/Manifest.json"))
            #expect(model.requiredFiles.contains("variants/mlx-decoder/decoder.safetensors") == !model.isInt8)
            #expect(model.requiredFiles.count == (model.isInt8 ? 7 : 6))
            #expect(BodhanLanguage.choices(for: model.rawValue).count == (model.isCore ? 26 : 28))
        }
    }

    @Test("Flex-only languages fall back per model without losing the saved preference",
          arguments: [BodhanLanguage.chhattisgarhi, .haryanvi])
    func languageFallback(language: BodhanLanguage) {
        var config = AppConfig()
        config.bodhanLanguage = language.rawValue
        for model in BodhanModel.allCases {
            let effective = config.resolvedBodhanLanguage.supported(for: model.rawValue)
            #expect(effective == (model.isCore ? .automatic : language))
            #expect(BodhanLanguage.choices(for: model.rawValue).contains(effective))
        }
        #expect(config.resolvedBodhanLanguage == language)
        #expect(BodhanLanguage.english.supported(for: BodhanModel.core.rawValue) == .english)
        #expect(BodhanLanguage.automatic.supported(for: BodhanModel.flex.rawValue) == .automatic)
    }

    @Test("Missing configuration preserves transcription defaults")
    func missingConfiguration() throws {
        let config = try JSONDecoder().decode(AppConfig.self, from: Data("{}".utf8))
        let defaults = AppConfig()
        #expect(config.sttBackend == defaults.sttBackend)
        #expect(config.sttModel == defaults.sttModel)
        #expect(config.meetingTranscriptionBackend == config.sttBackend)
        #expect(config.meetingTranscriptionModel == config.sttModel)
        #expect(config.resolvedBodhanLanguage == .hindi)
    }

    @Test("Bodhan cleanup allows every compatible backend except local S1-mini",
          arguments: BackendOption.bodhanFamily)
    func cleanupRouting(model: BackendOption) {
        for cleanup in TranscriptCleanupBackendOption.all {
            #expect(cleanup.isCompatible(with: model, inputFormat: .configurable))
            #expect(cleanup.isCompatible(with: model, inputFormat: .s1Mini) == (cleanup != .local))
        }
        #expect(!TranscriptCleanupBackendOption.gemma4LiteRT.isCompatible(with: .gemma4E2BLiteRT, inputFormat: .configurable))
    }

    @Test("Output mode persists, defaults to mixed and remains native for Core")
    func outputModes() throws {
        let missing = try JSONDecoder().decode(AppConfig.self, from: Data("{}".utf8))
        #expect(missing.resolvedBodhanOutputMode == .mixed)
        #expect(BodhanOutputMode.resolved("unknown") == .mixed)
        for mode in BodhanOutputMode.allCases {
            var config = AppConfig()
            config.bodhanOutputMode = mode.rawValue
            let restored = try JSONDecoder().decode(AppConfig.self, from: JSONEncoder().encode(config))
            #expect(restored.resolvedBodhanOutputMode == mode)
            for model in BodhanModel.allCases {
                #expect(mode.supported(for: model.rawValue) == (model.isCore ? .native : mode))
            }
        }
        #expect(BodhanOutputMode.romanized.maximumGeneratedTokens >= 281)
        #expect(BodhanOutputMode.mixed.maximumGeneratedTokens == 256)
    }

    @Test("Romanization derives the upstream task token without changing cached prompts")
    func romanizedPrompt() throws {
        guard #available(macOS 15, *) else { return }
        var pieces = [String](repeating: "", count: 32)
        pieces[8] = "<|itn|>"; pieces[9] = "<|noitn|>"
        pieces[10] = "<|romanized|>"; pieces[11] = "<|noromanized|>"
        let native = [7, 4, 18, 20, 20, 5, 9, 11, 13, 15]
        var mixed = native; mixed[6] = 8
        let tokenizer = BodhanCoreML.Tokenizer(pieces: pieces, special_count: 24, eos_id: 3,
            prompts: ["hi": native], mixed_prompts: ["hi": mixed])
        var romanized = native; romanized[7] = 10
        #expect(try tokenizer.prompt(language: "hi", mode: .native) == native)
        #expect(try tokenizer.prompt(language: "hi", mode: .mixed) == mixed)
        #expect(try tokenizer.prompt(language: "hi", mode: .romanized) == romanized)
        #expect(tokenizer.prompts["hi"] == native)
        pieces[10] = ""
        let unsupported = BodhanCoreML.Tokenizer(pieces: pieces, special_count: 24, eos_id: 3,
            prompts: ["hi": native], mixed_prompts: nil)
        #expect(throws: (any Error).self) { try unsupported.prompt(language: "hi", mode: .romanized) }
    }

    @Test("duration-scaled token limits cap short clips and fall back for invalid durations")
    func durationScaledTokenLimits() {
        #expect(BodhanDecodingPolicy.batch.tokenLimit(outputMode: .romanized, audioSeconds: 5) == 168)
        #expect(BodhanDecodingPolicy.batch.tokenLimit(outputMode: .mixed, audioSeconds: 5) == 112)
        #expect(BodhanDecodingPolicy.batch.tokenLimit(outputMode: .native, audioSeconds: 5) == 112)
        #expect(BodhanDecodingPolicy.batch.tokenLimit(outputMode: .romanized, audioSeconds: 28) == 512)
        #expect(BodhanDecodingPolicy.batch.tokenLimit(outputMode: .mixed, audioSeconds: 28) == 256)

        for duration in [0.0, 5.0, 28.0, 120.0] {
            for mode in BodhanOutputMode.allCases {
                #expect(BodhanDecodingPolicy.preview.tokenLimit(outputMode: mode, audioSeconds: duration) == 64)
            }
        }
        for invalid in [0.0, -5.0, Double.nan, Double.infinity] {
            for mode in BodhanOutputMode.allCases {
                #expect(BodhanDecodingPolicy.batch.tokenLimit(outputMode: mode, audioSeconds: invalid) == mode.maximumGeneratedTokens)
            }
        }
    }

    @Test("language ranking stabilizes ambiguous Hindi with priors, clamps merges, and deprioritizes weak sinks")
    func languageRankingAndRecoveryOrder() {
        let prior = BodhanLanguageRanking.normalizedLogPrior(from: ["hi": 6.0, "hne": 0.0, "bgc": 0.0])
        let ambiguousScores: [String: Float] = ["hne": 2.1, "bgc": 2.05, "hi": 2.0]
        #expect(BodhanLanguageRanking.rankedCandidates(scores: ambiguousScores, prior: nil).first == "hne")
        #expect(BodhanLanguageRanking.rankedCandidates(scores: ambiguousScores, prior: prior).first == "hi")

        // A strong logit margin still overrides the prior.
        let strongScores: [String: Float] = ["ta": 10.0, "hi": 2.0]
        #expect(BodhanLanguageRanking.rankedCandidates(scores: strongScores, prior: prior).first == "ta")

        // mergePrior blends priors and clamps to [-3.0, 0.0].
        let extremeExisting: [String: Float] = ["hi": -10.0, "ta": 5.0]
        let merged = BodhanLanguageRanking.mergePrior(existing: extremeExisting, newScores: ["hi": 4.0, "ta": -100.0])
        for value in merged.values {
            #expect(value >= -3.0 && value <= 0.0)
        }
        let hiFresh = BodhanLanguageRanking.normalizedLogPrior(from: ["hi": 4.0, "ta": -100.0])["hi"]!
        #expect(abs(merged["hi"]! - max(-3.0, min(0.0, 0.6 * (-10.0) + 0.4 * hiFresh))) < 0.001)

        // recoveryLanguages excludes failed language, deprioritizes weak confusable dialects, caps at maxRetries.
        let ranked = ["hi", "bgc", "bhb", "hne", "bho", "mr"]
        #expect(BodhanLanguageRanking.recoveryLanguages(afterFailed: "hi", ranked: ranked, maxRetries: 2) == ["mr", "bgc"])
        #expect(BodhanLanguageRanking.recoveryLanguages(afterFailed: "hi", ranked: ranked, maxRetries: 3) == ["mr", "bgc", "bhb"])
        #expect(BodhanLanguageRanking.recoveryLanguages(afterFailed: "bgc", ranked: ["bgc", "bhb", "hne", "bho"], maxRetries: 2) == ["bhb", "hne"])
        #expect(BodhanLanguageRanking.recoveryLanguages(afterFailed: "hi", ranked: ranked, maxRetries: 0).isEmpty)
    }

    @Test("loop recovery runner handles clean EOS, preview, LID retry, guarded decode, salvage, failure, and cancellation")
    func loopRecoveryRunner() throws {
        let loopDetection = BodhanTokenLoopDetector.Detection(loopStartIndex: 10, period: 1, repeats: 10)
        let prefix = Array(100..<110)
        let tailLoopTokens = prefix + Array(repeating: 42, count: 10)
        let zeroStartLoop = Array(repeating: 42, count: 10)
        let zeroDetection = BodhanTokenLoopDetector.Detection(loopStartIndex: 0, period: 1, repeats: 10)

        // 1. Clean Pass 1 EOS -> .none (1 greedy call, 0 guarded calls)
        var greedyCalls: [String] = []
        var guardedCalls: [String] = []
        let clean = try BodhanLoopRecoveryRunner.run(
            policy: .batch, explicitLanguage: "hi", rankedLIDCandidates: ["hi"],
            decodeGreedy: { lang in greedyCalls.append(lang); return .init(tokens: prefix, endedWithEOS: true, loopDetection: nil) },
            decodeGuarded: { lang in guardedCalls.append(lang); return .init(tokens: [], endedWithEOS: false, loopDetection: nil) },
            hasNonEmptyText: { !$0.isEmpty }
        )
        #expect(clean.recoveryStage == .none && clean.endedWithEOS && !clean.loopDetected)
        #expect(greedyCalls == ["hi"] && guardedCalls.isEmpty)

        // 2. .preview non-EOS -> returns immediately without retry or error
        greedyCalls = []; guardedCalls = []
        let preview = try BodhanLoopRecoveryRunner.run(
            policy: .preview, explicitLanguage: nil, rankedLIDCandidates: ["hi", "mr"],
            decodeGreedy: { lang in greedyCalls.append(lang); return .init(tokens: tailLoopTokens, endedWithEOS: false, loopDetection: loopDetection) },
            decodeGuarded: { lang in guardedCalls.append(lang); return .init(tokens: [], endedWithEOS: false, loopDetection: nil) },
            hasNonEmptyText: { !$0.isEmpty }
        )
        #expect(preview.recoveryStage == .none && !preview.endedWithEOS && preview.loopDetected)
        #expect(greedyCalls == ["hi"] && guardedCalls.isEmpty)

        // 3. Auto-detect Pass 1 loop -> Step A runner-up recovers
        greedyCalls = []; guardedCalls = []
        let lidRecovered = try BodhanLoopRecoveryRunner.run(
            policy: .batch, explicitLanguage: nil, rankedLIDCandidates: ["hi", "bgc", "mr"],
            decodeGreedy: { lang in
                greedyCalls.append(lang)
                return lang == "mr"
                    ? .init(tokens: prefix, endedWithEOS: true, loopDetection: nil)
                    : .init(tokens: tailLoopTokens, endedWithEOS: false, loopDetection: loopDetection)
            },
            decodeGuarded: { lang in guardedCalls.append(lang); return .init(tokens: [], endedWithEOS: false, loopDetection: nil) },
            hasNonEmptyText: { !$0.isEmpty }
        )
        #expect(lidRecovered.recoveryStage == .lidRunnerUp && lidRecovered.language == "mr" && lidRecovered.endedWithEOS)
        #expect(greedyCalls == ["hi", "mr"] && guardedCalls.isEmpty)

        // 4. Explicit language Pass 1 loop -> skips Step A, Step B guarded recovers
        greedyCalls = []; guardedCalls = []
        let explicitGuarded = try BodhanLoopRecoveryRunner.run(
            policy: .batch, explicitLanguage: "hi", rankedLIDCandidates: ["hi", "mr"],
            decodeGreedy: { lang in greedyCalls.append(lang); return .init(tokens: tailLoopTokens, endedWithEOS: false, loopDetection: loopDetection) },
            decodeGuarded: { lang in guardedCalls.append(lang); return .init(tokens: prefix, endedWithEOS: true, loopDetection: nil) },
            hasNonEmptyText: { !$0.isEmpty }
        )
        #expect(explicitGuarded.recoveryStage == .repetitionGuard && explicitGuarded.language == "hi" && explicitGuarded.endedWithEOS)
        #expect(greedyCalls == ["hi"] && guardedCalls == ["hi"])

        // 5. Auto-detect weak sink Pass 1 + Step A loop -> Step B prefers non-sink candidate
        greedyCalls = []; guardedCalls = []
        let nonSinkGuarded = try BodhanLoopRecoveryRunner.run(
            policy: .batch, explicitLanguage: nil, rankedLIDCandidates: ["bgc", "bhb", "hi"],
            decodeGreedy: { lang in greedyCalls.append(lang); return .init(tokens: tailLoopTokens, endedWithEOS: false, loopDetection: loopDetection) },
            decodeGuarded: { lang in guardedCalls.append(lang); return .init(tokens: prefix, endedWithEOS: true, loopDetection: nil) },
            hasNonEmptyText: { !$0.isEmpty }
        )
        #expect(nonSinkGuarded.recoveryStage == .repetitionGuard && nonSinkGuarded.language == "hi")
        #expect(guardedCalls == ["hi"])

        // 6. Tail loop where Step A & B fail -> Step C salvages clean prefix
        let salvaged = try BodhanLoopRecoveryRunner.run(
            policy: .batch, explicitLanguage: nil, rankedLIDCandidates: ["hi", "mr"],
            decodeGreedy: { _ in .init(tokens: tailLoopTokens, endedWithEOS: false, loopDetection: loopDetection) },
            decodeGuarded: { _ in .init(tokens: zeroStartLoop, endedWithEOS: false, loopDetection: zeroDetection) },
            hasNonEmptyText: { !$0.isEmpty }
        )
        #expect(salvaged.recoveryStage == .prefixSalvage && !salvaged.endedWithEOS && salvaged.tokens == prefix)

        // 7. Loop from token 0 where Step A & B fail -> throws tokenLimitError
        do {
            _ = try BodhanLoopRecoveryRunner.run(
                policy: .batch, explicitLanguage: nil, rankedLIDCandidates: ["hi", "mr"],
                decodeGreedy: { _ in .init(tokens: zeroStartLoop, endedWithEOS: false, loopDetection: zeroDetection) },
                decodeGuarded: { _ in .init(tokens: zeroStartLoop, endedWithEOS: false, loopDetection: zeroDetection) },
                hasNonEmptyText: { !$0.isEmpty }
            )
            Issue.record("Expected tokenLimitError")
        } catch {
            #expect(BodhanDecodingPolicy.isTokenLimitError(error))
        }

        // 8. CancellationError from Pass 1 or retry propagates immediately
        do {
            _ = try BodhanLoopRecoveryRunner.run(
                policy: .batch, explicitLanguage: "hi", rankedLIDCandidates: ["hi"],
                decodeGreedy: { _ in throw CancellationError() },
                decodeGuarded: { _ in Issue.record("Should not reach guarded"); return .init(tokens: [], endedWithEOS: false, loopDetection: nil) },
                hasNonEmptyText: { !$0.isEmpty }
            )
            Issue.record("Expected CancellationError")
        } catch is CancellationError {}

        do {
            _ = try BodhanLoopRecoveryRunner.run(
                policy: .batch, explicitLanguage: nil, rankedLIDCandidates: ["hi", "mr"],
                decodeGreedy: { lang in
                    if lang == "mr" { throw CancellationError() }
                    return .init(tokens: tailLoopTokens, endedWithEOS: false, loopDetection: loopDetection)
                },
                decodeGuarded: { _ in Issue.record("Should not reach guarded"); return .init(tokens: [], endedWithEOS: false, loopDetection: nil) },
                hasNonEmptyText: { !$0.isEmpty }
            )
            Issue.record("Expected CancellationError from retry")
        } catch is CancellationError {}

        // Token-cap recovery with no loop detection reports loopDetected == false
        let capRecoveredLID = try BodhanLoopRecoveryRunner.run(
            policy: .batch, explicitLanguage: nil, rankedLIDCandidates: ["hi", "mr"],
            decodeGreedy: { lang in
                if lang == "hi" {
                    return .init(tokens: [1, 2, 3], endedWithEOS: false, loopDetection: nil)
                }
                return .init(tokens: [10, 11], endedWithEOS: true, loopDetection: nil)
            },
            decodeGuarded: { _ in Issue.record("Should not reach guarded"); return .init(tokens: [], endedWithEOS: false, loopDetection: nil) },
            hasNonEmptyText: { !$0.isEmpty }
        )
        #expect(capRecoveredLID.recoveryStage == .lidRunnerUp)
        #expect(!capRecoveredLID.loopDetected)

        let capRecoveredGuarded = try BodhanLoopRecoveryRunner.run(
            policy: .batch, explicitLanguage: "hi", rankedLIDCandidates: ["hi"],
            decodeGreedy: { _ in .init(tokens: [1, 2, 3], endedWithEOS: false, loopDetection: nil) },
            decodeGuarded: { _ in .init(tokens: [10, 11], endedWithEOS: true, loopDetection: nil) },
            hasNonEmptyText: { !$0.isEmpty }
        )
        #expect(capRecoveredGuarded.recoveryStage == .repetitionGuard)
        #expect(!capRecoveredGuarded.loopDetected)

        // Loop detected during Step A retry propagates loopDetected == true into Step B success
        let retryLoopThenGuarded = try BodhanLoopRecoveryRunner.run(
            policy: .batch, explicitLanguage: nil, rankedLIDCandidates: ["hi", "mr"],
            decodeGreedy: { lang in
                if lang == "hi" {
                    return .init(tokens: [1, 2, 3], endedWithEOS: false, loopDetection: nil)
                }
                return .init(tokens: tailLoopTokens, endedWithEOS: false, loopDetection: loopDetection)
            },
            decodeGuarded: { _ in .init(tokens: [10, 11], endedWithEOS: true, loopDetection: nil) },
            hasNonEmptyText: { !$0.isEmpty }
        )
        #expect(retryLoopThenGuarded.recoveryStage == .repetitionGuard)
        #expect(retryLoopThenGuarded.loopDetected)
    }

    @Test("mergeTimedTranscripts deduplicates overlaps only and preserves repeated words across gaps")
    func mergeTimedTranscriptsRespectsAudioGaps() {
        // Overlapping chunks deduplicate shared boundary words
        let overlapped = BodhanTranscriptMerger.mergeTimedTranscripts([
            (text: "hello world shared words", startSeconds: 0, endSeconds: 28),
            (text: "shared words next sentence", startSeconds: 27, endSeconds: 55),
        ])
        #expect(overlapped == "hello world shared words next sentence")

        // Non-overlapping chunks (e.g. skipped middle chunk) do NOT deduplicate matching words
        let gapped = BodhanTranscriptMerger.mergeTimedTranscripts([
            (text: "we said yes ok", startSeconds: 0, endSeconds: 28),
            (text: "yes ok then we left", startSeconds: 54, endSeconds: 82),
        ])
        #expect(gapped == "we said yes ok yes ok then we left")

        // Dropped bisected second half breaks overlap with following chunk
        let afterDroppedHalf = BodhanTranscriptMerger.mergeTimedTranscripts([
            (text: "first half done", startSeconds: 0, endSeconds: 14.5),
            (text: "done with next chunk", startSeconds: 27, endSeconds: 55),
        ])
        #expect(afterDroppedHalf == "first half done done with next chunk")

        // Empty/silent piece breaks the overlap boundary even when next piece overlaps its nominal range
        let acrossSilence = BodhanTranscriptMerger.mergeTimedTranscripts([
            (text: "echo phrase", startSeconds: 0, endSeconds: 15),
            (text: "   ", startSeconds: 14, endSeconds: 28),
            (text: "echo phrase continues", startSeconds: 27, endSeconds: 40),
        ])
        #expect(acrossSilence == "echo phrase echo phrase continues")
    }

    @Test("transcriber reports partial loss for dropped bisected half, prefix salvage, and skipped chunks without cross-gap dedup")
    func transcriberPartialLossAccounting() async throws {
        guard #available(macOS 15, *) else { return }

        // 1. Bisection drops second half -> hadPartialLoss == true, skippedChunkCount == 0, no dedup across gap
        let wav1 = try makeSyntheticWAV(segments: [(seconds: 14, amplitude: 0.1), (seconds: 14, amplitude: 0.2), (seconds: 27, amplitude: 0.3)])
        defer { try? FileManager.default.removeItem(at: wav1) }
        let stub1 = StubBodhanRuntime { samples in
            let mid = samples[samples.count / 2]
            if mid < 0.25 {
                if samples.count > 20 * 16_000 { throw BodhanDecodingPolicy.tokenLimitError }
                // First half [0, 14.5] has mid at 7.25s (0.1); second half [13.5, 28] has mid at 20.75s (0.2)
                if mid < 0.15 { return makeStubResult(text: "kept half hello") }
                throw BodhanDecodingPolicy.tokenLimitError
            }
            return makeStubResult(text: "hello next chunk")
        }
        let res1 = try await BodhanTranscriber(runtimeLoader: { _, _, _ in stub1 })
            .transcribe(wavURL: wav1, modelID: BodhanModel.flex.rawValue, language: .hindi, outputMode: .mixed)
        #expect(res1.hadPartialLoss)
        #expect(res1.skippedChunkCount == 0)
        #expect(res1.text == "kept half hello hello next chunk")

        // 2. prefix_salvage result sets hadPartialLoss == true even without throwing
        let wav2 = try makeSyntheticWAV(segments: [(seconds: 5, amplitude: 0.1)])
        defer { try? FileManager.default.removeItem(at: wav2) }
        let stub2 = StubBodhanRuntime { _ in
            makeStubResult(text: "salvaged prefix", endedWithEOS: false, recoveryStage: BodhanRecoveryStage.prefixSalvage.rawValue)
        }
        let res2 = try await BodhanTranscriber(runtimeLoader: { _, _, _ in stub2 })
            .transcribe(wavURL: wav2, modelID: BodhanModel.flex.rawValue, language: .hindi, outputMode: .mixed)
        #expect(res2.hadPartialLoss)
        #expect(res2.skippedChunkCount == 0)
        #expect(res2.text == "salvaged prefix")

        // 3. Clean recovery (lid_runner_up with endedWithEOS == true) keeps hadPartialLoss == false
        let stub3 = StubBodhanRuntime { _ in
            makeStubResult(text: "clean recovery", endedWithEOS: true, recoveryStage: BodhanRecoveryStage.lidRunnerUp.rawValue)
        }
        let res3 = try await BodhanTranscriber(runtimeLoader: { _, _, _ in stub3 })
            .transcribe(wavURL: wav2, modelID: BodhanModel.flex.rawValue, language: .hindi, outputMode: .mixed)
        #expect(!res3.hadPartialLoss)
        #expect(res3.skippedChunkCount == 0)
    }

    @Test("transcriber bisects a looping 28s chunk into overlapping halves and recovers both")
    func transcriberBisects28sChunk() async throws {
        guard #available(macOS 15, *) else { return }
        let wavURL = try makeSyntheticWAV(segments: [(seconds: 14, amplitude: 0.1), (seconds: 14, amplitude: 0.2)])
        defer { try? FileManager.default.removeItem(at: wavURL) }

        let stub = StubBodhanRuntime { samples in
            if samples.count > 20 * 16_000 { throw BodhanDecodingPolicy.tokenLimitError }
            let mid = samples[samples.count / 2]
            return makeStubResult(text: mid < 0.15 ? "first half overlap" : "overlap second half")
        }
        let transcriber = BodhanTranscriber(runtimeLoader: { _, _, _ in stub })
        let result = try await transcriber.transcribe(wavURL: wavURL, modelID: BodhanModel.flex.rawValue, language: .hindi, outputMode: .mixed)

        #expect(result.text == "first half overlap second half")
        #expect(stub.recordedCounts == [28 * 16_000, 232_000, 232_000])
    }

    @Test("transcriber skips one unrecoverable chunk in a multi-chunk recording and keeps the rest")
    func transcriberSkipsFailingChunkInMultiChunkRecording() async throws {
        guard #available(macOS 15, *) else { return }
        let wavURL = try makeSyntheticWAV(segments: [(seconds: 28, amplitude: 0.1), (seconds: 28, amplitude: 0.2)])
        defer { try? FileManager.default.removeItem(at: wavURL) }

        let stub = StubBodhanRuntime { samples in
            let mid = samples[samples.count / 2]
            if mid < 0.15 { throw BodhanDecodingPolicy.tokenLimitError }
            return makeStubResult(text: samples.count > 10 * 16_000 ? "second chunk" : "tail chunk")
        }
        let transcriber = BodhanTranscriber(runtimeLoader: { _, _, _ in stub })
        let result = try await transcriber.transcribe(wavURL: wavURL, modelID: BodhanModel.flex.rawValue, language: .hindi, outputMode: .mixed)

        #expect(result.text == "second chunk tail chunk")
        #expect(result.hadPartialLoss)
        #expect(result.skippedChunkCount == 1)
    }

    @Test("transcriber throws token limit when every chunk in a multi-chunk recording fails")
    func transcriberThrowsWhenEveryChunkFails() async throws {
        guard #available(macOS 15, *) else { return }
        let wavURL = try makeSyntheticWAV(segments: [(seconds: 56, amplitude: 0.1)])
        defer { try? FileManager.default.removeItem(at: wavURL) }

        let stub = StubBodhanRuntime { _ in throw BodhanDecodingPolicy.tokenLimitError }
        let transcriber = BodhanTranscriber(runtimeLoader: { _, _, _ in stub })
        do {
            _ = try await transcriber.transcribe(wavURL: wavURL, modelID: BodhanModel.flex.rawValue, language: .hindi, outputMode: .mixed)
            Issue.record("Expected tokenLimitError")
        } catch {
            #expect(BodhanDecodingPolicy.isTokenLimitError(error))
        }
    }

    @Test("transcriber propagates token limit on short single chunks without bisecting")
    func transcriberDoesNotBisectShortChunk() async throws {
        guard #available(macOS 15, *) else { return }
        let wavURL = try makeSyntheticWAV(segments: [(seconds: 5, amplitude: 0.1)])
        defer { try? FileManager.default.removeItem(at: wavURL) }

        let stub = StubBodhanRuntime { _ in throw BodhanDecodingPolicy.tokenLimitError }
        let transcriber = BodhanTranscriber(runtimeLoader: { _, _, _ in stub })
        do {
            _ = try await transcriber.transcribe(wavURL: wavURL, modelID: BodhanModel.flex.rawValue, language: .hindi, outputMode: .mixed)
            Issue.record("Expected tokenLimitError")
        } catch {
            #expect(BodhanDecodingPolicy.isTokenLimitError(error))
        }
        #expect(stub.recordedCounts == [5 * 16_000])
    }

    private func makeSyntheticWAV(segments: [(seconds: Int, amplitude: Float)]) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("bodhan-stub-\(UUID().uuidString).wav")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let writer = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000))
        buffer.frameLength = 16_000
        for segment in segments {
            buffer.floatChannelData![0].initialize(repeating: segment.amplitude, count: 16_000)
            for _ in 0..<segment.seconds {
                try writer.write(from: buffer)
            }
        }
        return url
    }
}

@available(macOS 15, *)
private func makeStubResult(
    text: String,
    language: String = "hi",
    endedWithEOS: Bool = true,
    recoveryStage: String = BodhanRecoveryStage.none.rawValue
) -> BodhanCoreML.Result {
    BodhanCoreML.Result(
        recoveryStage: recoveryStage,
        text: text, language: language, tokens: 4, endedWithEOS: endedWithEOS,
        frontendSeconds: 0, encoderSeconds: 0, crossSeconds: 0,
        decodeSeconds: 0, predictionSeconds: 0, selectionSeconds: 0,
        encoderPolicy: "gpu"
    )
}

@available(macOS 15, *)
private final class StubBodhanRuntime: BodhanRuntime, @unchecked Sendable {
    private let handler: @Sendable ([Float]) throws -> BodhanCoreML.Result
    private let counts = OSAllocatedUnfairLock<[Int]>(initialState: [])

    var recordedCounts: [Int] { counts.withLock { $0 } }

    init(handler: @escaping @Sendable ([Float]) throws -> BodhanCoreML.Result) {
        self.handler = handler
    }

    func warmup(outputMode: BodhanOutputMode) async throws {}

    func transcribe(samples: [Float], language: String?, outputMode: BodhanOutputMode) throws -> BodhanCoreML.Result {
        counts.withLock { $0.append(samples.count) }
        return try handler(samples)
    }
}
