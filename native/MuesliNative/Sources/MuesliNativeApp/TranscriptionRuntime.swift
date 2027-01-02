import FluidAudio
import Foundation
import MuesliCore
import os

struct RecordedAudioReplayStats: Equatable, Sendable {
    let processedWindows: Int
    let skippedWindows: Int
}

struct SpeechSegment: Sendable {
    let start: Double
    let end: Double
    let text: String
    var isCompleteWord = false
    /// Preserves explicit no-space boundaries (e.g. TinyASR CJK characters / Khmer syllables)
    /// across diarization consolidation without relying on gap/length heuristics.
    var joinsPrevious = false
}

struct SpeechTranscriptionResult: Sendable {
    let text: String
    let segments: [SpeechSegment]
    let bodhanMeasurement: BodhanWBCSMeasurement?
    let words: [SpeechSegment]?
    let hasPartialLoss: Bool

    init(
        text: String,
        segments: [SpeechSegment],
        bodhanMeasurement: BodhanWBCSMeasurement? = nil,
        words: [SpeechSegment]? = nil,
        hasPartialLoss: Bool = false
    ) {
        self.text = text
        self.segments = segments
        self.bodhanMeasurement = bodhanMeasurement
        self.words = words
        self.hasPartialLoss = hasPartialLoss
    }
}

extension SpeechTranscriptionResult {
    func convertingChineseOutput(language: String?) -> Self {
        guard ChineseTranscriptionOutput.isTraditional(language) else { return self }
        func convert(_ segments: [SpeechSegment]) -> [SpeechSegment] {
            let combined = segments.map(\.text).joined()
            let combinedCount = combined.unicodeScalars.count
            let converted = Array(ChineseTranscriptionOutput.apply(combined, language: language).unicodeScalars)
            var offset = 0
            return segments.map { segment -> SpeechSegment in
                let count = segment.text.unicodeScalars.count
                let text: String
                if converted.count == combinedCount {
                    text = String(String.UnicodeScalarView(converted[offset..<(offset + count)]))
                } else {
                    text = ChineseTranscriptionOutput.apply(segment.text, language: language)
                }
                offset += count
                return SpeechSegment(start: segment.start, end: segment.end, text: text, isCompleteWord: segment.isCompleteWord, joinsPrevious: segment.joinsPrevious)
            }
        }
        return Self(
            text: ChineseTranscriptionOutput.apply(text, language: language),
            segments: convert(segments),
            bodhanMeasurement: bodhanMeasurement,
            words: words.map(convert),
            hasPartialLoss: hasPartialLoss
        )
    }
}

actor AppleSpeechUseLifecycle {
    typealias Cleanup = @Sendable () async -> Void

    struct Snapshot: Equatable, Sendable {
        let activeUseCount: Int
        let hasDeferredCleanup: Bool
        let isCleaningUp: Bool
    }

    private struct CleanupOperation {
        let id: UUID
        let task: Task<Void, Never>
    }

    private var activeUseCount = 0
    private var deferredCleanup: Cleanup?
    private var cleanupOperation: CleanupOperation?

    func beginUse() async {
        deferredCleanup = nil
        activeUseCount += 1

        if let operation = cleanupOperation {
            await operation.task.value
            finishCleanupIfCurrent(operation.id)
        }
    }

    func endUse() async {
        precondition(activeUseCount > 0, "Apple Speech use ended without a matching begin")
        activeUseCount -= 1
        if activeUseCount == 0 {
            await runDeferredCleanupIfNeeded()
        }
    }

    func requestCleanup(_ cleanup: @escaping Cleanup) async {
        deferredCleanup = cleanup

        if let operation = cleanupOperation {
            await operation.task.value
            finishCleanupIfCurrent(operation.id)
            if activeUseCount == 0 {
                await runDeferredCleanupIfNeeded()
            }
            return
        }

        if activeUseCount == 0 {
            await runDeferredCleanupIfNeeded()
        }
    }

    func snapshot() -> Snapshot {
        Snapshot(
            activeUseCount: activeUseCount,
            hasDeferredCleanup: deferredCleanup != nil,
            isCleaningUp: cleanupOperation != nil
        )
    }

    private func runDeferredCleanupIfNeeded() async {
        guard cleanupOperation == nil, let cleanup = deferredCleanup else { return }
        deferredCleanup = nil

        let id = UUID()
        let task = Task { await cleanup() }
        cleanupOperation = CleanupOperation(id: id, task: task)
        await task.value
        finishCleanupIfCurrent(id)
    }

    private func finishCleanupIfCurrent(_ id: UUID) {
        if cleanupOperation?.id == id {
            cleanupOperation = nil
        }
    }
}

enum ModelLibraryFileDownloader {
    static func download(
        backend: String,
        model: String,
        progress: ((Double, String?) -> Void)?,
        progressSnapshot: ModelDownloadProgressHandler?
    ) async throws {
        if let entry = MuesliProASRModel(rawValue: model) {
            try await entry.ensureDownloaded(progress: progress, progressSnapshot: progressSnapshot)
            return
        }
        if let entry = FluidCatalogModel(rawValue: model) {
            for plan in entry.plans {
                try Task.checkCancellation()
                _ = try await ManagedASRModelDownloader.downloadIfNeeded(plan, progress: progress, progressSnapshot: progressSnapshot)
            }
            return
        }
        switch backend {
        case "whisper":
            _ = try await ManagedASRModelDownloader.downloadIfNeeded(
                ManagedASRModelPlans.whisperKit(modelName: model),
                progress: progress,
                progressSnapshot: progressSnapshot
            )
        case "parakeet-unified":
            _ = try await ManagedASRModelDownloader.downloadIfNeeded(
                ManagedASRModelPlans.parakeetUnified(),
                progress: progress,
                progressSnapshot: progressSnapshot
            )
        case "qwen":
            _ = try await ManagedASRModelDownloader.downloadIfNeeded(
                ManagedASRModelPlans.qwen3ASRInt8(),
                progress: progress,
                progressSnapshot: progressSnapshot
            )
        case "sensevoice":
            _ = try await ManagedASRModelDownloader.downloadIfNeeded(
                ManagedASRModelPlans.senseVoice(),
                progress: progress,
                progressSnapshot: progressSnapshot
            )
        case "nemotron35":
            if ManagedASRModelDownloader.localOnly {
                guard Nemotron35ModelStore.isModelDownloaded() else { throw CocoaError(.fileNoSuchFile) }
            } else {
                _ = try await Nemotron35ModelStore.ensureDownloaded(
                    progress: progress,
                    progressSnapshot: progressSnapshot
                )
            }
        case "cohere":
            _ = try await CohereTranscribeModelStore.resolvedDirectory(
                for: CohereTranscribeModel.resolved(model),
                progress: progress,
                progressSnapshot: progressSnapshot
            )
        case "bodhan":
            guard let selected = BodhanModel(rawValue: model) else {
                throw CocoaError(.fileNoSuchFile)
            }
            if ManagedASRModelDownloader.localOnly {
                guard selected.isDownloaded else { throw CocoaError(.fileNoSuchFile) }
            } else {
                try await selected.download(progress: progress, progressSnapshot: progressSnapshot)
            }
        case "gemma4-litert":
            _ = try await Gemma4LiteRTModelStore.ensureModelDownloaded(
                model: Gemma4LiteRTModel.resolved(model),
                progress: progress,
                progressSnapshot: progressSnapshot
            )
        case "apple-speech":
            // Apple Speech assets are managed by the operating system.
            break
        default:
            break
        }
    }
}

actor TranscriptionCoordinator {
    typealias DiarizerModelLoader = @Sendable (DiarizerRuntimePolicy) async throws -> DiarizerModels
    typealias VADLoader = @Sendable () async throws -> VadManager
    typealias CaptureSpeechDetector = @Sendable (URL) async throws -> Bool
    typealias CaptureSpeechDetectorFactory = @Sendable () async throws -> CaptureSpeechDetector

    private enum DiarizerLoadWaitOutcome {
        case succeeded
        case failed
        case cancelled
        case timedOut
    }

    private struct DiarizerLoadWaiter {
        let continuation: CheckedContinuation<DiarizerLoadWaitOutcome, Never>
        let timeoutTask: Task<Void, Never>
    }

    // Product flows stop waiting after two minutes and continue without optional
    // diarization. The shared background load gets a longer cooperative deadline.
    private static let defaultDiarizerLoadWaitTimeout: Duration = .seconds(120)
    private static let defaultDiarizerLoadOperationTimeout: Duration = .seconds(300)

    static let explicitlyRoutedBackendIdentifiers: Set<String> = [
        "muesli-pro-asr", "fluid-catalog", "whisper", "nemotron35", "parakeet-unified", "qwen", "cohere", "tinyasr", "medasr", "bodhan", "sensevoice", "gemma4-litert", "apple-speech",
    ]

    nonisolated let inferenceGate = InferenceGate()
    private let foregroundActivity: @MainActor @Sendable () -> Bool
    private let fluidTranscriber: FluidAudioTranscriber
    private let fluidAudioTranscriberFactory: @Sendable () -> FluidAudioTranscriber
    typealias LibraryModelDownload = @Sendable (
        String, ((Double, String?) -> Void)?, ModelDownloadProgressHandler?
    ) async throws -> Void
    private let libraryModelDownload: LibraryModelDownload
    typealias ModelLibraryFileDownload = @Sendable (
        String, String, ((Double, String?) -> Void)?, ModelDownloadProgressHandler?
    ) async throws -> Void
    private let modelLibraryFileDownload: ModelLibraryFileDownload
    private let muesliProASRModelsRoot: URL
    typealias MuesliProASRPrepare = @Sendable (MuesliProASRModel, Bool) async throws -> Void
    private let muesliProASRPrepare: MuesliProASRPrepare
    private let libraryModelPreparation: ModelLibraryPreparation
    private let parakeetUnifiedTranscriber: ParakeetUnifiedTranscriber
    private let quillPreviewTranscriber = ParakeetUnifiedTranscriber(cpuOnly: true)
    private let whisperTranscriber = WhisperKitTranscriber()

    /// Constructs a preview session over already-loaded models. No microphone,
    /// download, cleanup, or durable transcript ownership belongs to this layer.
    nonisolated func makeBufferedTranscriptionSession(
        backend: BackendOption,
        whisperLanguage: WhisperKitLanguage,
        parakeetLanguage: ParakeetLanguage,
        bodhanLanguage: BodhanLanguage = .defaultLanguage,
        bodhanOutputMode: BodhanOutputMode = .mixed,
        cohereLanguage: CohereTranscribeLanguage = .defaultLanguage,
        tinyASRPack: TinyASRPack = TinyASRPackCatalog.defaultPack,
        tinyASRLanguage: String? = nil,
        tinyASRCustomWords: [CustomWord] = [],
        onUpdate: @escaping @Sendable (BufferedTranscriptionUpdate) -> Void,
        onFailure: @escaping @Sendable (Error) -> Void,
        onDiagnostic: @escaping @Sendable (String) -> Void = { _ in }
    ) throws -> any LiveTranscriptionSession {
        guard backend.supportsBufferedLiveTranscription else {
            throw NSError(domain: "MuesliBufferedTranscription", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Live previews require a supported local transcription model."])
        }
        if let entry = FluidCatalogModel(rawValue: backend.model) {
            return BufferedTranscriptionSession(decode: { samples in
                try await self.transcribeBufferedFluidCatalog(
                    samples: samples, entry: entry, requiresWordTimings: true
                )
            }, decodeWithoutTimings: { samples in
                try await self.transcribeBufferedFluidCatalog(
                    samples: samples, entry: entry, requiresWordTimings: false
                ).text
            }, onUpdate: onUpdate, onFailure: onFailure, onDiagnostic: onDiagnostic)
        }
        // The engines decode live text themselves, so count it as a use here.
        @Sendable func counted<T: Sendable>(
            _ decode: @escaping @Sendable ([Float]) async throws -> T
        ) -> @Sendable ([Float]) async throws -> T {
            { samples in try await self.using(backend.speechEngine) { try await decode(samples) } }
        }
        if backend.backend == "tinyasr" {
            let transcriber = tinyASR
            return TinyASRNativeStreamingSession(
                openSession: {
                    try await self.using(backend.speechEngine) {
                        try await transcriber.makeStreamingSession(
                            pack: tinyASRPack,
                            language: tinyASRLanguage,
                            customWords: tinyASRCustomWords
                        )
                    }
                },
                onUpdate: onUpdate,
                onFailure: onFailure,
                onDiagnostic: onDiagnostic
            )
        }
        if backend.backend == "medasr" {
            let transcriber = medASRTranscriber
            return BufferedTranscriptionSession(decode: counted { samples in
                try await transcriber.transcribePreview(samples: samples, requiresWordTimings: true)
            }, decodeWithoutTimings: counted { samples in
                try await transcriber.transcribePreview(samples: samples, requiresWordTimings: false).text
            }, onUpdate: onUpdate, onFailure: onFailure, onDiagnostic: onDiagnostic)
        }
        if backend.backend == "sensevoice" {
            let transcriber = senseVoiceTranscriber
            return BufferedTranscriptionSession(decodeWithoutTimings: counted { samples in
                try await transcriber.transcribePreview(samples: samples)
            }, onUpdate: onUpdate, onFailure: onFailure, onDiagnostic: onDiagnostic)
        }
        if backend.backend == "cohere" {
            let model = CohereTranscribeModel.resolved(backend.model)
            return BufferedTranscriptionSession(configuration: .cohere, decode: counted { samples in
                try await self.transcribeBufferedCohere(
                    samples: samples,
                    model: model,
                    language: cohereLanguage,
                    requiresWordTimings: true
                )
            }, decodeWithoutTimings: counted { samples in
                try await self.transcribeBufferedCohere(
                    samples: samples,
                    model: model,
                    language: cohereLanguage,
                    requiresWordTimings: false
                ).text
            }, onUpdate: onUpdate, onFailure: onFailure, onDiagnostic: onDiagnostic)
        }
        if backend.backend == "bodhan" {
            let metadata = BodhanPreviewMetadata()
            return BufferedTranscriptionSession(decodeWithoutTimings: counted { samples in
                try await self.transcribeBufferedBodhan(samples: samples, modelID: backend.model,
                    language: bodhanLanguage, outputMode: bodhanOutputMode,
                    onLanguageSample: { metadata.append($0) })
            }, measurement: { text in
                metadata.measurement(text: text, modelID: backend.model, outputMode: bodhanOutputMode)
            }, onSilentAudio: { metadata.advanceSilentAudio(samples: $0) }, onUpdate: onUpdate, onFailure: onFailure, onDiagnostic: onDiagnostic)
        }
        if backend.backend == "whisper" {
            let transcriber = whisperTranscriber
            let expectedModel = backend.model
            return BufferedTranscriptionSession(configuration: .whisper, decode: counted { samples in
                try await transcriber.transcribePreview(
                    samples: samples, language: whisperLanguage, expectedModel: expectedModel
                )
            }, decodeWithoutTimings: counted { samples in
                try await transcriber.transcribePreview(
                    samples: samples, language: whisperLanguage, expectedModel: expectedModel,
                    requiresWordTimings: false
                ).text
            }, onUpdate: onUpdate, onFailure: onFailure, onDiagnostic: onDiagnostic)
        }
        if backend == .parakeetUnified {
            let transcriber = parakeetUnifiedTranscriber
            // Memory pressure may have released the model since it was prepared.
            return BufferedTranscriptionSession(decode: counted { samples in
                try await transcriber.loadModels(localOnly: true)
                return try await transcriber.transcribePreview(samples: samples)
            }, decodeWithoutTimings: counted { samples in
                try await transcriber.loadModels(localOnly: true)
                return try await transcriber.transcribePreview(samples: samples, requiresWordTimings: false).text
            }, onUpdate: onUpdate, onFailure: onFailure, onDiagnostic: onDiagnostic)
        }
        let transcriber = fluidTranscriber
        let expectedModelID = backend.model
        let version = FluidAudioModel.version(for: expectedModelID)
        return BufferedTranscriptionSession(decode: counted { samples in
            try await transcriber.transcribePreview(
                samples: samples, language: parakeetLanguage == .auto ? nil : parakeetLanguage.rawValue,
                expectedVersion: version, expectedModelID: expectedModelID
            )
        }, decodeWithoutTimings: counted { samples in
            try await transcriber.transcribePreview(
                samples: samples, language: parakeetLanguage == .auto ? nil : parakeetLanguage.rawValue,
                expectedVersion: version, expectedModelID: expectedModelID, requiresWordTimings: false
            ).text
        }, onUpdate: onUpdate, onFailure: onFailure, onDiagnostic: onDiagnostic)
    }
    /// Quill observes the selected local dictation recognizer without inserting text.
    nonisolated func makeQuillQuestionRecognition(backend: BackendOption, config: AppConfig,
        directAudio: Bool, onUpdate: @escaping @Sendable (BufferedTranscriptionUpdate) -> Void,
        onFailure: @escaping @Sendable (Error) -> Void) throws -> QuillQuestionRecognition {
        let preparation = QuillRecognitionPreparation()
        let session: (any LiveTranscriptionSession)?
        if backend.supportsBufferedLiveTranscription {
            session = try makeBufferedTranscriptionSession(backend: backend,
                whisperLanguage: config.resolvedWhisperLanguage, parakeetLanguage: config.resolvedParakeetLanguage,
                bodhanLanguage: config.resolvedBodhanLanguage, bodhanOutputMode: config.resolvedBodhanOutputMode,
                cohereLanguage: config.resolvedCohereLanguage,
                tinyASRPack: config.resolvedTinyASRPack,
                tinyASRLanguage: config.resolvedTinyASRLanguage,
                tinyASRCustomWords: config.customWords,
                onUpdate: onUpdate, onFailure: onFailure)
        } else if backend.backend != "gemma4-litert" {
            // File-oriented local recognizers use the same bounded, coalescing
            // PCM windows as dictation. Only one decode runs at a time.
            session = BufferedTranscriptionSession(decodeWithoutTimings: { samples in
                let url = try WavWriter.writeTemporaryWAV(samples: samples)
                defer { try? FileManager.default.removeItem(at: url) }
                return try await self.transcribeQuillQuestionAudio(at: url, backend: backend, config: config, preparation: preparation, applyDictionary: false)
            }, onUpdate: onUpdate, onFailure: onFailure)
        } else {
            // Do not run another Gemma decode alongside direct-audio reasoning.
            session = nil
        }
        return QuillQuestionRecognition(session: session, finalizeBuffered: { text in
            await self.finalizeQuillQuestion(text, backend: backend, config: config)
        }, transcribeFile: { url in
            if directAudio && backend.backend == "gemma4-litert" {
                let text = try await self.transcribeQuilDisplayAudio(at: url, previewOnly: true)
                return await self.finalizeQuillQuestion(text, backend: backend, config: config)
            }
            return try await self.transcribeQuillQuestionAudio(at: url, backend: backend, config: config, preparation: preparation)
        })
    }

    private func transcribeQuillQuestionAudio(at url: URL, backend: BackendOption, config: AppConfig, preparation: QuillRecognitionPreparation, applyDictionary: Bool = true) async throws -> String {
        try await TranscriptCleanupDebugLogger.$suppressContentLogging.withValue(true) {
            try await transcribeQuillQuestionAudioWithoutLogging(at: url, backend: backend, config: config,
                preparation: preparation, applyDictionary: applyDictionary)
        }
    }

    private func transcribeQuillQuestionAudioWithoutLogging(at url: URL, backend: BackendOption, config: AppConfig,
        preparation: QuillRecognitionPreparation, applyDictionary: Bool) async throws -> String {
        try Task.checkCancellation()
        // Never download an alternate recognizer for an optional display preview.
        let isReady = backend == .tinyASR
            ? TinyASRBackend.isPackInstalled(config.resolvedTinyASRPack)
            : backend.isDownloaded
        guard isReady else { throw QuilTransformationError.modelUnavailable }
        do {
            try await preparation.ensure {
                try await self.preloadRequired(backend: backend, enablePostProcessor: false, includeMeetingHelpers: false,
                    appleSpeechLanguage: config.resolvedAppleSpeechLanguage,
                    tinyASRPack: config.resolvedTinyASRPack)
            }
            try Task.checkCancellation()
            return try await transcribeDictation(at: url, backend: backend, canaryPair: config.canaryPair,
                cohereLanguage: config.resolvedCohereLanguage,
                tinyASRPack: config.resolvedTinyASRPack,
                tinyASRLanguage: config.resolvedTinyASRLanguage,
                bodhanLanguage: config.resolvedBodhanLanguage, bodhanOutputMode: config.resolvedBodhanOutputMode,
                whisperLanguage: config.resolvedWhisperLanguage, qwen3AsrLanguage: config.resolvedQwen3AsrLanguage,
                parakeetLanguage: config.resolvedParakeetLanguage, appleSpeechLanguage: config.resolvedAppleSpeechLanguage,
                enablePostProcessor: false, customWords: applyDictionary ? quillCustomWords(config) : []).text
        } catch {
            try Task.checkCancellation()
            guard backend == .parakeetUnified else { throw error }
            // Recover the observed ANE failure using the same selected model on CPU.
            let text = try await transcribeQuilDisplayAudio(at: url, previewOnly: true)
            return await finalizeQuillQuestion(text, backend: backend, config: config)
        }
    }

    private func quillCustomWords(_ config: AppConfig) -> [[String: Any]] {
        config.customWords.map(\.runtimeDictionary)
    }

    func finalizeQuillQuestion(_ text: String, backend: BackendOption, config: AppConfig) async -> String {
        await TranscriptCleanupDebugLogger.$suppressContentLogging.withValue(true) {
            await finalizeDictationTranscript(.init(text: text, segments: []), backend: backend,
                outputLanguage: Self.chineseOutputLanguage(backend: backend, whisper: config.resolvedWhisperLanguage,
                    qwen: config.resolvedQwen3AsrLanguage, cohere: config.resolvedCohereLanguage,
                    nemotron: config.resolvedNemotron35Language),
                enablePostProcessor: false, customWords: quillCustomWords(config)).text
        }
    }

    private func transcribeBufferedFluidCatalog(
        samples: [Float],
        entry: FluidCatalogModel,
        requiresWordTimings: Bool
    ) async throws -> BufferedTranscriptionWindow {
        guard #available(macOS 15, *) else {
            throw NSError(domain: "MuesliBufferedTranscription", code: 2,
                userInfo: [NSLocalizedDescriptionKey: "\(entry.option.label) requires macOS 15 or later."])
        }
        try Task.checkCancellation()
        if speechModelRoles == nil, muesliProASRLoaded {
            await unloadMuesliProASR()
        }
        beginUse(of: "fluid-catalog")
        defer { endUse(of: "fluid-catalog") }
        return try await withModelReservation(for: "fluid-catalog") {
            if self.fluidCatalogRuntime?.entry != entry {
                self.fluidCatalogRuntime = nil
                self.fluidCatalogRuntime = try await ManagedASRModelDownloader.loadValidated(
                    entry.plan, allowDownload: false
                ) { directory in
                    try await FluidCatalogRuntime(entry, directory: directory)
                }
            }
            guard let runtime = self.fluidCatalogRuntime,
                  runtime.entry == entry,
                  let decodePreview = runtime.decodePreview else {
                throw CocoaError(.featureUnsupported)
            }
            return try await decodePreview(samples, requiresWordTimings)
        }
    }

    private func transcribeBufferedCohere(
        samples: [Float],
        model: CohereTranscribeModel,
        language: CohereTranscribeLanguage,
        requiresWordTimings: Bool
    ) async throws -> BufferedTranscriptionWindow {
        guard #available(macOS 15, *) else {
            throw NSError(domain: "CohereTranscribe", code: 32,
                          userInfo: [NSLocalizedDescriptionKey: "Cohere Transcribe 2 requires macOS 15 or later."])
        }
        return try await cohereTranscriber.transcribePreview(
            samples: samples,
            model: model,
            language: language,
            requiresWordTimings: requiresWordTimings,
            convertChineseOutput: false
        )
    }

    private func transcribeBufferedBodhan(samples: [Float], modelID: String,
                                         language: BodhanLanguage, outputMode: BodhanOutputMode,
                                         onLanguageSample: @Sendable (BodhanLanguageSample) -> Void) async throws -> String {
        guard #available(macOS 15, *) else {
            throw NSError(domain: "BodhanASR", code: 32,
                          userInfo: [NSLocalizedDescriptionKey: "Bodhan requires macOS 15 or later."])
        }
        return try await bodhanTranscriber.transcribePreview(samples: samples, modelID: modelID,
                                                            language: language, outputMode: outputMode, onLanguageSample: onLanguageSample)
    }

    private var _qwen3Transcriber: Any?
    private var _qwen3PostProcessor: Any?
    private var _cohereTranscriber: Any?
    private var _bodhanTranscriber: Any?
    private var _gemma4LiteRTTranscriber: Any?
    private var nativeGemmaEngines: [Gemma4LiteRTModel: Any] = [:]
    private var _appleSpeechTranscriber: Any?
    private let appleSpeechLifecycle = AppleSpeechUseLifecycle()
    private let senseVoiceTranscriber = SenseVoiceTranscriber()
    private let tinyASR = TinyASRBackend()
    private let medASRTranscriber = MedASRTranscriber()
    private var vadManager: VadManager?
    private var diarizerManager: DiarizerManager?
    private var isDiarizerLoadInProgress = false
    private var activeDiarizerLoadID: UUID?
    private var diarizerLoadTask: Task<Void, Never>?
    private var diarizerLoadTimeoutTask: Task<Void, Never>?
    private var didDiarizerLoadTimeOut = false
    private var diarizerLoadWaiters: [UUID: DiarizerLoadWaiter] = [:]
    private let diarizerModelLoader: DiarizerModelLoader
    private let vadLoader: VADLoader
    private let captureSpeechDetectorFactory: CaptureSpeechDetectorFactory
    private let diarizerLoadOperationTimeout: Duration
    private let diarizerDiagnostics: DiarizerPreloadDiagnostics
    private let modelUseGates = [
        "muesli-pro-asr": InferenceGate(), "whisper": InferenceGate(), "fluidaudio": InferenceGate(), "parakeet-unified": InferenceGate(),
        "qwen": InferenceGate(), "sensevoice": InferenceGate(), "bodhan": InferenceGate(),
        "cohere": InferenceGate(), "tinyasr": InferenceGate(), "medasr": InferenceGate(), "fluid-catalog": InferenceGate(),
    ]
    private var muesliProASRLoaded = false
    func unloadMuesliProASR() async {
        _ = try? await withModelReservation(for: MuesliProASRModel.backendID) {
            await MuesliProASR.unload()
            self.muesliProASRLoaded = false
        }
    }
    private var fluidCatalogRuntime: FluidCatalogRuntime?
    func releaseFluidCatalogModel() async {
        _ = try? await withModelReservation(for: "fluid-catalog") { self.fluidCatalogRuntime = nil }
    }

    private var activeBackend: String?
    private let nativeGemmaReadinessInvalidated: @MainActor @Sendable () -> Void
    /// Nil without an app around the coordinator (CLI, benchmarks): only Muesli Pro and the Fluid catalog
    /// then make room for each other.
    private let speechModelRoles: (@MainActor @Sendable () -> SpeechModelRoles?)?
    private let memoryPressureMonitor: MemoryPressureMonitor?
    private var memoryPressure = MemoryPressure.normal
    /// Engines that may hold a loaded model, with the end of their last use.
    private var engineLastUse: [String: ContinuousClock.Instant] = [:]
    private var enginesInUse: [String: Int] = [:]
    private var idleReleaseTask: Task<Void, Never>?

    init(
        foregroundActivity: @escaping @MainActor @Sendable () -> Bool = { false },
        diarizerModelLoader: @escaping DiarizerModelLoader = { policy in
            try await DiarizerModels.download(configuration: policy.modelConfiguration)
        },
        vadLoader: @escaping VADLoader = { try await VadManager() },
        captureSpeechDetectorFactory: @escaping CaptureSpeechDetectorFactory = {
            let vad = try await GemmaNativeAudioModels.loadVAD()
            return { url in try await NativeFileTranscriber.containsCohereSpeech(url, vad: vad) }
        },
        diarizerLoadOperationTimeout: Duration = TranscriptionCoordinator.defaultDiarizerLoadOperationTimeout,
        diarizerDiagnostics: DiarizerPreloadDiagnostics = DiarizerPreloadDiagnostics(),
        nativeGemmaReadinessInvalidated: @escaping @MainActor @Sendable () -> Void = {},
        speechModelRoles: (@MainActor @Sendable () -> SpeechModelRoles?)? = nil,
        fluidAudioTranscriberFactory: @escaping @Sendable () -> FluidAudioTranscriber = { FluidAudioTranscriber() },
        parakeetUnifiedTranscriberFactory: @escaping @Sendable () -> ParakeetUnifiedTranscriber = { ParakeetUnifiedTranscriber() },
        libraryModelPreparation: ModelLibraryPreparation = .shared,
        libraryModelDownload: @escaping LibraryModelDownload = { modelID, progress, progressSnapshot in
            _ = try await ManagedASRModelDownloader.downloadIfNeeded(FluidAudioModel.plan(for: modelID),
                progress: progress, progressSnapshot: progressSnapshot)
        },
        modelLibraryFileDownload: @escaping ModelLibraryFileDownload = { backend, model, progress, progressSnapshot in
            try await ModelLibraryFileDownloader.download(
                backend: backend,
                model: model,
                progress: progress,
                progressSnapshot: progressSnapshot
            )
        },
        muesliProASRModelsRoot: URL = ManagedASRModelPlans.fluidAudioModelsRoot(),
        muesliProASRPrepare: @escaping MuesliProASRPrepare = { model, warmup in
            try await MuesliProASR.prepare(model: model, warmup: warmup)
        }
    ) {
        self.foregroundActivity = foregroundActivity
        self.libraryModelDownload = libraryModelDownload
        self.modelLibraryFileDownload = modelLibraryFileDownload
        self.muesliProASRModelsRoot = muesliProASRModelsRoot
        self.muesliProASRPrepare = muesliProASRPrepare
        self.libraryModelPreparation = libraryModelPreparation
        self.fluidAudioTranscriberFactory = fluidAudioTranscriberFactory
        self.fluidTranscriber = fluidAudioTranscriberFactory()
        self.parakeetUnifiedTranscriber = parakeetUnifiedTranscriberFactory()
        self.diarizerModelLoader = diarizerModelLoader
        self.vadLoader = vadLoader
        self.captureSpeechDetectorFactory = captureSpeechDetectorFactory
        self.diarizerLoadOperationTimeout = diarizerLoadOperationTimeout
        self.diarizerDiagnostics = diarizerDiagnostics
        self.nativeGemmaReadinessInvalidated = nativeGemmaReadinessInvalidated
        self.speechModelRoles = speechModelRoles
        memoryPressureMonitor = speechModelRoles == nil ? nil : MemoryPressureMonitor()
        memoryPressureMonitor?.start { [weak self] pressure in
            Task { await self?.memoryPressureChanged(to: pressure) }
        }
    }

    private var _nemotron35Transcriber: Any?
    /// Selected Nemotron 3.5 language prompt id (101 = auto). Stored so it survives
    /// lazy (re)creation of the transcriber and is applied whenever it loads.
    private var nemotron35Language: Nemotron35Language = .defaultLanguage

    @available(macOS 15, *)
    private var nemotron35Transcriber: Nemotron35StreamingTranscriber {
        if _nemotron35Transcriber == nil {
            _nemotron35Transcriber = Nemotron35StreamingTranscriber()
        }
        return _nemotron35Transcriber as! Nemotron35StreamingTranscriber
    }

    /// Loaded accessor for production dictation paths. Preload normally warms the
    /// model, but direct hold-to-talk or early double-tap after relaunch must not
    /// reach the actor while its CoreML models are still unloaded. This observes
    /// readiness only; native inference validates again after any later unload.
    @available(macOS 15, *)
    func getLoadedNemotron35Transcriber(
        language: Nemotron35Language? = nil,
        progress: ((Double, String?) -> Void)? = nil,
        progressSnapshot: ModelDownloadProgressHandler? = nil
    ) async throws -> Nemotron35StreamingTranscriber {
        let transcriber = nemotron35Transcriber
        await transcriber.setPromptId((language ?? nemotron35Language).promptId)
        beginUse(of: "nemotron35")
        defer { endUse(of: "nemotron35") }
        try await transcriber.loadModels(progress: progress, progressSnapshot: progressSnapshot)
        return transcriber
    }

    /// Retain the output script as well as the decoder hint. Applies to the
    /// live transcriber if it already exists.
    func setNemotron35Language(_ language: Nemotron35Language) async {
        nemotron35Language = language
        if #available(macOS 15, *), let t = _nemotron35Transcriber as? Nemotron35StreamingTranscriber {
            await t.setPromptId(language.promptId)
        }
    }

    /// Drops loaded cleanup engines so the next request loads freshly installed weights.
    /// In-flight requests keep the manager they already hold.
    /// Waits for in-flight loads of the cleanup model in `directory` before an update replaces it.
    func waitForLocalPostProcessorLoads(modelDirectory directory: URL) async {
        if #available(macOS 15, *), let postProcessor = _qwen3PostProcessor as? Qwen3PostProcessor {
            await postProcessor.waitForLoads(in: directory)
        }
    }

    /// Drops cached engines for the cleanup model in `directory` after an update replaced it.
    func invalidateLocalPostProcessor(modelDirectory directory: URL) async {
        if #available(macOS 15, *), let postProcessor = _qwen3PostProcessor as? Qwen3PostProcessor {
            await postProcessor.invalidateModels(in: directory)
        }
    }

    func unloadNemotron35Transcriber() async {
        if #available(macOS 15, *), let transcriber = _nemotron35Transcriber as? Nemotron35StreamingTranscriber {
            await transcriber.shutdown()
        }
    }

    func unloadBodhanTranscriber(ifLoadedModelID modelID: String) async {
        _ = try? await withModelReservation(for: "bodhan") {
            if #available(macOS 15, *), let transcriber = _bodhanTranscriber as? BodhanTranscriber {
                await transcriber.shutdown(ifLoadedModelID: modelID)
            }
        }
    }

    func unloadGemma4LiteRTTranscriber() async {
        // Invalidate before suspension so a cached plan cannot admit recording.
        await nativeGemmaReadinessInvalidated()
        if #available(macOS 15, *) {
            nativeGemmaEngines.removeAll()
            // The planner can load a shared engine without creating this facade.
            await Gemma4LiteRTTranscriber.shared.shutdown()
            _gemma4LiteRTTranscriber = nil
        }
        // Also discard preparation that raced with the asynchronous teardown.
        await nativeGemmaReadinessInvalidated()
    }

    func unloadFluidAudioTranscriber(ifLoadedModelID modelID: String) async {
        _ = try? await withModelReservation(for: "fluidaudio") {
            await fluidTranscriber.shutdown(ifLoadedModelID: modelID)
        }
    }

    func unloadParakeetUnifiedTranscriber() async {
        _ = try? await withModelReservation(for: "parakeet-unified") {
            await parakeetUnifiedTranscriber.shutdown()
        }
        await quillPreviewTranscriber.shutdown()
    }

    func unloadQwen3Transcriber() async {
        _ = try? await withModelReservation(for: "qwen") {
            if #available(macOS 15, *), let transcriber = _qwen3Transcriber as? Qwen3AsrTranscriber {
                await transcriber.shutdown()
                _qwen3Transcriber = nil
            }
        }
    }

    func unloadAppleSpeechTranscriber() async {
        if #available(macOS 26.0, *) {
            await appleSpeechLifecycle.requestCleanup { [weak self] in
                await self?.releaseAppleSpeechTranscriber()
            }
        }
    }

    @available(macOS 26.0, *)
    private func releaseAppleSpeechTranscriber() async {
        guard let transcriber = _appleSpeechTranscriber as? AppleSpeechAnalyzerTranscriber else { return }
        // Runtime unloading must not unsubscribe the app's selected language
        // or a live meeting's assets. The shared owner retires only unused locales.
        guard let current = _appleSpeechTranscriber as? AppleSpeechAnalyzerTranscriber,
              current === transcriber else { return }
        _appleSpeechTranscriber = nil
    }

    @available(macOS 15, *)
    private var qwen3Transcriber: Qwen3AsrTranscriber {
        if _qwen3Transcriber == nil {
            _qwen3Transcriber = Qwen3AsrTranscriber()
        }
        return _qwen3Transcriber as! Qwen3AsrTranscriber
    }

    private var postProcessorModelURL: URL = PostProcessorOption.defaultOption.modelURL
    private var postProcessorSystemPrompt: String = PostProcessorOption.defaultSystemPrompt
    private var postProcessorInputFormat: PostProcessorOption.InputFormat = PostProcessorOption.defaultOption.inputFormat
    private var postProcessorModelId: String = PostProcessorOption.defaultOption.id
    private var postProcessorBackend: TranscriptCleanupBackendOption = .local
    private var postProcessorConfig: AppConfig = AppConfig()

    private struct PostProcessorSnapshot {
        let backend: TranscriptCleanupBackendOption
        let modelURL: URL
        let systemPrompt: String
        let modelId: String
        let inputFormat: PostProcessorOption.InputFormat
        let config: AppConfig
    }

    @available(macOS 15, *)
    private var qwen3PostProcessor: Qwen3PostProcessor {
        if _qwen3PostProcessor == nil {
            _qwen3PostProcessor = Qwen3PostProcessor(
                modelURL: postProcessorModelURL,
                systemPrompt: postProcessorSystemPrompt,
                inputFormat: postProcessorInputFormat
            )
        }
        return _qwen3PostProcessor as! Qwen3PostProcessor
    }

    @available(macOS 15, *)
    func setActivePostProcessor(option: PostProcessorOption, systemPrompt: String) async {
        await configurePostProcessor(
            backend: .local,
            option: option,
            systemPrompt: systemPrompt,
            config: postProcessorConfig
        )
    }

    func configurePostProcessor(
        backend: TranscriptCleanupBackendOption,
        option: PostProcessorOption?,
        systemPrompt: String,
        config: AppConfig
    ) async {
        postProcessorBackend = backend
        postProcessorSystemPrompt = systemPrompt
        postProcessorConfig = config

        if backend == .gemma4LiteRT {
            postProcessorModelId = Gemma4LiteRTModel.resolved(config.postProcessorGemmaModel).repoID
        } else if let option {
            postProcessorModelURL = option.modelURL
            postProcessorModelId = option.id
            postProcessorInputFormat = option.inputFormat
            let effectiveSystemPrompt = option.effectiveSystemPrompt(configuredSystemPrompt: systemPrompt)
            postProcessorSystemPrompt = effectiveSystemPrompt
            if #available(macOS 15, *), let existing = _qwen3PostProcessor as? Qwen3PostProcessor {
                await existing.reconfigure(
                    modelURL: option.modelURL,
                    systemPrompt: effectiveSystemPrompt,
                    inputFormat: option.inputFormat
                )
            }
        } else if backend.llmBackend != nil {
            postProcessorModelId = TranscriptCleanupClient.configuredModel(for: backend, config: config)
        }
    }

    /// Local ASR for short-audio display previews and required long-audio text fallback.
    /// Never downloads artifacts; callers decide whether failure is optional or fatal.
    func transcribeQuilDisplayAudio(at url: URL, previewOnly: Bool = false) async throws -> String {
        let transcriber = previewOnly ? quillPreviewTranscriber : parakeetUnifiedTranscriber
        guard BackendOption.parakeetUnified.isDownloaded else {
            throw ParakeetUnifiedTranscriber.TranscriberError.notLoaded
        }
        try Task.checkCancellation()
        let engine = previewOnly ? SpeechModelRoles.quillPreviewEngine : "parakeet-unified"
        beginUse(of: engine)
        defer { endUse(of: engine) }
        try await transcriber.loadModels(localOnly: true)
        try Task.checkCancellation()
        let result = try await transcriber.transcribe(wavURL: url)
        try Task.checkCancellation()
        return result.text
    }

    func respondToQuill(_ request: QuillAssistantRequest, audioURL: URL?, model: String,
                        config: AppConfig) async throws -> QuillAssistantAction {
        let backend = TranscriptCleanupBackendOption.resolved(config.quilBackend)
        let request = request.bounded(for: backend)
        try QuilModelPolicy.validate(selectedText: request.selectedText, backend: backend, model: model)
        let prompt = try request.prompt()
        if backend == .gemma4LiteRT {
            guard #available(macOS 15, *) else { throw QuilTransformationError.unsupportedModel }
            let gemma = Gemma4LiteRTModel.resolved(model)
            guard Gemma4LiteRTModelStore.isAvailableLocally(model: gemma) else { throw QuilTransformationError.modelUnavailable }
            let tools = request.tools.map { ["type": "function", "function": $0.filter { ["name", "description", "parameters"].contains($0.key) }] as [String: Any] }
            let schema = String(decoding: try JSONSerialization.data(withJSONObject: tools), as: UTF8.self)
            let raw: String
            if let audioURL {
                let result = try await nativeGemma(for: gemma).transcribe(wavURL: audioURL, model: gemma,
                    systemPrompt: QuillAssistantRequest.system + "\nThe attached audio is the current user request. Understand it directly; do not transcribe it.",
                    userPrompt: prompt, maxOutputTokens: 4096, toolsJSON: schema)
                guard !result.skippedSilence else { throw QuilTransformationError.emptyInstruction }
                raw = result.text
            } else {
                raw = try await nativeGemma(for: gemma).generateToolResponse(systemPrompt: QuillAssistantRequest.system,
                    userPrompt: prompt, model: gemma, toolsJSON: schema, maxOutputTokens: 4096)
            }
            try Task.checkCancellation()
            return try request.decodeNative(raw)
        }
        return try await QuillAssistantClient.generate(request, config: config, model: model)
    }

    func transformAudioForQuil(
        wavURL: URL, selectedText: String, appContext: String?, model: String
    ) async throws -> String {
        guard #available(macOS 15, *) else { throw QuilTransformationError.unsupportedModel }
        let gemmaModel = Gemma4LiteRTModel.resolved(model)
        guard Gemma4LiteRTModelStore.isAvailableLocally(model: gemmaModel) else {
            throw QuilTransformationError.modelUnavailable
        }
        try QuilModelPolicy.validate(selectedText: selectedText, backend: .gemma4LiteRT, model: model)
        let prompt = QuilTransformationPrompt.userPrompt(
            selectedText: selectedText,
            instruction: "Carry out the spoken instruction in the attached audio.",
            appContext: appContext
        )
        let raw: String
        if GemmaNativeAudioPolicy.isEnabled(for: gemmaModel) {
            raw = try await nativeGemma(for: gemmaModel).generateFromAudio(wavURL: wavURL,
                systemPrompt: QuilTransformationPrompt.audioSystem, userPrompt: prompt, model: gemmaModel,
                maxOutputTokens: QuilModelPolicy.gemmaMaximumOutputTokens)
        } else {
            raw = try await gemma4LiteRTTranscriber.generateFromAudio(
            wavURL: wavURL, systemPrompt: QuilTransformationPrompt.audioSystem,
            userPrompt: prompt, model: gemmaModel,
            maxOutputTokens: QuilModelPolicy.gemmaMaximumOutputTokens
        )
        }
        try Task.checkCancellation()
        // Do not run an ASR fallback or corrective second generation on this path.
        return try QuilTransformationOutput.validated(raw)
    }

    func transformSelectedTextForQuil(
        selectedText: String,
        instruction: String,
        appContext: String?,
        backend: TranscriptCleanupBackendOption,
        model: String,
        config: AppConfig,
        localOnly: Bool = false
    ) async throws -> String {
        let trimmedInstruction = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedInstruction.isEmpty else { throw QuilTransformationError.emptyInstruction }
        let resolvedModel = model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (backend == .local
                ? PostProcessorOption.defaultQuilOption.id
                : TranscriptCleanupClient.defaultModel(for: backend))
            : model
        try QuilModelPolicy.validate(selectedText: selectedText, backend: backend, model: resolvedModel)
        let userPrompt = QuilTransformationPrompt.userPrompt(
            selectedText: selectedText,
            instruction: trimmedInstruction,
            appContext: appContext,
            maxAppContextCharacters: QuilModelPolicy.appContextCharacterLimit(for: backend)
        )
        let raw = try await generateQuilReplacement(
            userPrompt: userPrompt,
            backend: backend,
            resolvedModel: resolvedModel,
            config: config, localOnly: localOnly
        )
        do {
            return try QuilTransformationOutput.validated(raw)
        } catch QuilTransformationError.nonReplacementResponse {
            let correctivePrompt = QuilTransformationPrompt.correctiveUserPrompt(userPrompt)
            let correctedRaw = try await generateQuilReplacement(
                userPrompt: correctivePrompt,
                backend: backend,
                resolvedModel: resolvedModel,
                config: config, localOnly: localOnly
            )
            return try QuilTransformationOutput.validated(correctedRaw)
        }
    }

    private func generateQuilReplacement(
        userPrompt: String,
        backend: TranscriptCleanupBackendOption,
        resolvedModel: String,
        config: AppConfig,
        localOnly: Bool
    ) async throws -> String {
        switch backend {
        case .local:
            guard #available(macOS 15, *) else {
                throw QuilTransformationError.unsupportedModel
            }
            let option = PostProcessorOption.resolve(id: resolvedModel)
            guard option.supportsQuil else { throw QuilTransformationError.unsupportedModel }
            guard option.isDownloaded || Qwen3PostProcessorConfig.devOverrideURL() != nil else {
                throw QuilTransformationError.modelUnavailable
            }
            let configuration = Qwen3PostProcessor.Configuration(
                modelURL: option.modelURL,
                systemPrompt: QuilTransformationPrompt.system,
                inputFormat: .configurable,
                maxTokenCount: Qwen3PostProcessorConfig.quilMaxContextTokens
            )
            beginUse(of: SpeechModelRoles.localCleanupEngine)
            defer { endUse(of: SpeechModelRoles.localCleanupEngine) }
            return try await qwen3PostProcessor.generate(userPrompt, configuration: configuration)
        case .gemma4LiteRT:
            guard #available(macOS 15, *) else { throw QuilTransformationError.unsupportedModel }
            let gemmaModel = Gemma4LiteRTModel.resolved(resolvedModel)
            guard Gemma4LiteRTModelStore.isAvailableLocally(model: gemmaModel) else {
                throw QuilTransformationError.modelUnavailable
            }
            if GemmaNativeAudioPolicy.isEnabled(for: gemmaModel) {
                return try await nativeGemma(for: gemmaModel).generateText(systemPrompt: QuilTransformationPrompt.system,
                    userPrompt: userPrompt, model: gemmaModel, maxOutputTokens: QuilModelPolicy.gemmaMaximumOutputTokens)
            }
            return try await gemma4LiteRTTranscriber.generateText(
                systemPrompt: QuilTransformationPrompt.system,
                userPrompt: userPrompt,
                model: gemmaModel,
                maxOutputTokens: QuilModelPolicy.gemmaMaximumOutputTokens,
                localOnly: localOnly
            )
        default:
            return try await TranscriptCleanupClient.generate(
                systemPrompt: QuilTransformationPrompt.system,
                userPrompt: userPrompt,
                backend: backend,
                model: resolvedModel,
                config: config,
                maxOutputTokens: QuilModelPolicy.remoteMaximumOutputTokens,
                logCategory: "quil"
            )
        }
    }

    private struct PostProcPairLogEntry: Encodable {
        let ts: String
        let raw: String
        let processed: String
        let model: String
        let asr: String
    }

    private func logPostProcPair(raw: String, processed: String, model: String, asr: String) {
        guard Qwen3PostProcessorLogging.isPairLoggingEnabled else { return }
        do { try ContentPrivacy.shared.beginWrite() } catch { return }
        defer { ContentPrivacy.shared.endWrite() }
        let logURL = AppIdentity.supportDirectoryURL.appendingPathComponent("postproc-pairs.jsonl")
        let iso8601 = ISO8601DateFormatter()
        iso8601.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let ts = iso8601.string(from: Date())
        let entry = PostProcPairLogEntry(
            ts: ts,
            raw: raw,
            processed: processed,
            model: model,
            asr: asr
        )
        guard var data = try? JSONEncoder().encode(entry) else { return }
        data.append(0x0A)
        try? FileManager.default.createDirectory(
            at: logURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if FileManager.default.fileExists(atPath: logURL.path) {
            if let fh = try? FileHandle(forWritingTo: logURL) {
                defer { try? fh.close() }
                _ = try? fh.seekToEnd()
                try? fh.write(contentsOf: data)
            }
        } else {
            try? data.write(to: logURL, options: .atomic)
        }
    }

    /// The GPU slows down within seconds of its last use, including while the user is
    /// still speaking, so warming at key-down is too early. Call this at release: it runs
    /// while the recorder drains its last buffers. Only Cohere's Metal engine supports it.
    @discardableResult
    func warmUpLoadedASR(backend: BackendOption) async -> Bool {
        guard #available(macOS 15, *), backend.backend == "cohere",
              let transcriber = _cohereTranscriber as? CohereTranscribeTranscriber else { return false }
        return await transcriber.keepWarmIfLoaded(model: CohereTranscribeModel.resolved(backend.model))
    }

    @available(macOS 15, *)
    private var cohereTranscriber: CohereTranscribeTranscriber {
        if _cohereTranscriber == nil {
            _cohereTranscriber = CohereTranscribeTranscriber()
        }
        return _cohereTranscriber as! CohereTranscribeTranscriber
    }

    @available(macOS 15, *)
    private var bodhanTranscriber: BodhanTranscriber {
        if _bodhanTranscriber == nil {
            _bodhanTranscriber = BodhanTranscriber()
        }
        return _bodhanTranscriber as! BodhanTranscriber
    }

    @available(macOS 15, *)
    private func nativeGemma(for model: Gemma4LiteRTModel) -> GemmaNativeAudioTranscriber {
        if let engine = nativeGemmaEngines[model] as? GemmaNativeAudioTranscriber { return engine }
        let engine = GemmaNativeAudioTranscriber.shared(for: model)
        nativeGemmaEngines[model] = engine
        return engine
    }

    func prepareNativeGemmaModels(_ plan: GemmaPreparationPlan, progress: @escaping @Sendable (String) -> Void) async throws {
        guard #available(macOS 15, *) else { return }
        try await plan.prepare(optionalModelAvailable: { Gemma4LiteRTModelStore.isAvailableLocally(model: $0) }, using: { entry in
            progress("Preparing \(entry.model.label)… Dictation mic off")
            try await nativeGemma(for: entry.model).prepareForInteraction(model: entry.model, audio: entry.audio, text: entry.text)
        }, optionalFailure: { entry, error in
            fputs("[gemma-preparation] optional \(entry.model.rawValue) unavailable: \(ContentPrivacy.shared.logDescription(error))\n", stderr)
        })
    }

    @available(macOS 15, *)
    private var gemma4LiteRTTranscriber: Gemma4LiteRTTranscriber {
        if _gemma4LiteRTTranscriber == nil {
            _gemma4LiteRTTranscriber = Gemma4LiteRTTranscriber.shared
        }
        return _gemma4LiteRTTranscriber as! Gemma4LiteRTTranscriber
    }

    @available(macOS 26.0, *)
    private var appleSpeechTranscriber: AppleSpeechAnalyzerTranscriber {
        if _appleSpeechTranscriber == nil {
            _appleSpeechTranscriber = AppleSpeechAnalyzerTranscriber.shared
        }
        return _appleSpeechTranscriber as! AppleSpeechAnalyzerTranscriber
    }

    @available(macOS 26.0, *)
    private func prepareAppleSpeech(
        languageIdentifier: String,
        progress: ((Double, String?) -> Void)?,
        progressSnapshot: ModelDownloadProgressHandler?
    ) async throws {
        await appleSpeechLifecycle.beginUse()
        let transcriber = appleSpeechTranscriber
        do {
            try Task.checkCancellation()
            _ = try await transcriber.prepare(
                requestedLocale: AppleSpeechLanguageOption.requestedLocale(for: languageIdentifier),
                progress: progress,
                progressSnapshot: progressSnapshot
            )
            await appleSpeechLifecycle.endUse()
        } catch {
            await appleSpeechLifecycle.endUse()
            throw error
        }
    }

    @available(macOS 26.0, *)
    private func transcribeWithAppleSpeech(
        url: URL,
        languageIdentifier: String,
        wordTiming: Bool = false
    ) async throws -> SpeechTranscriptionResult {
        await appleSpeechLifecycle.beginUse()
        let transcriber = appleSpeechTranscriber
        do {
            try Task.checkCancellation()
            let result = try await transcriber.transcribe(
                wavURL: url,
                requestedLocale: AppleSpeechLanguageOption.requestedLocale(for: languageIdentifier),
                wordTiming: wordTiming
            )
            await appleSpeechLifecycle.endUse()
            return result
        } catch {
            await appleSpeechLifecycle.endUse()
            throw error
        }
    }

    func preload(
        backend: BackendOption,
        enablePostProcessor: Bool = false,
        includeMeetingHelpers: Bool = true,
        meetingHelperTrigger: DiarizerPreloadTrigger = .unspecified,
        appleSpeechLanguage: String = AppleSpeechLanguageOption.systemIdentifier,
        tinyASRPack: TinyASRPack = TinyASRPackCatalog.defaultPack,
        preserveActiveDictationModels: Bool = false,
        progress: ((Double, String?) -> Void)? = nil,
        progressSnapshot: ModelDownloadProgressHandler? = nil
    ) async {
        do {
            try await preloadRequired(
                backend: backend,
                enablePostProcessor: enablePostProcessor,
                includeMeetingHelpers: includeMeetingHelpers,
                meetingHelperTrigger: meetingHelperTrigger,
                appleSpeechLanguage: appleSpeechLanguage,
                tinyASRPack: tinyASRPack,
                preserveActiveDictationModels: preserveActiveDictationModels,
                progress: progress,
                progressSnapshot: progressSnapshot
            )
        } catch {
            fputs("[muesli-native] preload failed for \(backend.backend)/\(backend.model): \(ContentPrivacy.shared.logDescription(error))\n", stderr)
        }
    }

    func preloadRequired(
        backend: BackendOption,
        enablePostProcessor: Bool = false,
        includeMeetingHelpers: Bool = true,
        meetingHelperTrigger: DiarizerPreloadTrigger = .unspecified,
        appleSpeechLanguage: String = AppleSpeechLanguageOption.systemIdentifier,
        tinyASRPack: TinyASRPack = TinyASRPackCatalog.defaultPack,
        preserveActiveDictationModels: Bool = false,
        progress: ((Double, String?) -> Void)? = nil,
        progressSnapshot: ModelDownloadProgressHandler? = nil,
        permitHeld: Bool = false
    ) async throws {
        return try await AnalyticsAttempt.measure(
            [.onboarding, .modelLibrary].contains(meetingHelperTrigger) ? .model_setup : nil,
            fields: [.stage: .setup], model: .catalog(provider: backend.backend, model: backend.model)) {

        if meetingHelperTrigger == .modelLibrary, backend.backend == "gemma4-litert" {
            // Downloading from a model card must not replace the engine serving the selected model.
            try Task.checkCancellation()
            try await modelLibraryFileDownload(backend.backend, backend.model, progress, progressSnapshot)
            try Task.checkCancellation()
            return
        }
        if backend.backend == "tinyasr", meetingHelperTrigger == .modelLibrary {
            try await TinyASRBackend.download(pack: tinyASRPack, progress: progress, progressSnapshot: progressSnapshot)
            return
        }
        if backend.backend == "medasr" { try MedASRLicense.shared.requireAcceptance() }
        if backend.backend == "medasr", meetingHelperTrigger == .modelLibrary {
            try await libraryModelPreparation.run {
                _ = try await ManagedASRModelDownloader.downloadIfNeeded(MedASRModel.plan(),
                    progress: progress, progressSnapshot: progressSnapshot)
            } onQueued: {
                progressSnapshot?(.preparing(modelID: backend.model, message: "Waiting to prepare MedASR..."))
            } prepare: {
                let transcriber = MedASRTranscriber()
                do {
                    try await transcriber.prepare(progress: progress, progressSnapshot: progressSnapshot)
                    await transcriber.shutdown()
                } catch {
                    await transcriber.shutdown()
                    throw error
                }
            }
            return
        }
        if backend.backend == "fluidaudio", meetingHelperTrigger == .modelLibrary {
            // A library download is not a selection: validate in a disposable runtime
            // so independent downloads cannot cancel or replace the active manager.
            try await libraryModelPreparation.run {
                try await self.libraryModelDownload(backend.model, progress, progressSnapshot)
            } onQueued: {
                progressSnapshot?(.preparing(modelID: backend.model,
                    message: "Waiting to prepare \(backend.label)..."))
            } prepare: {
                let downloadTranscriber = self.fluidAudioTranscriberFactory()
                do {
                    try await downloadTranscriber.loadModels(modelID: backend.model,
                        progress: progress, progressSnapshot: progressSnapshot)
                    await downloadTranscriber.shutdown()
                } catch {
                    await downloadTranscriber.shutdown()
                    throw error
                }
            }
            return
        }
        if includeMeetingHelpers {
            await preloadMeetingHelpers(trigger: meetingHelperTrigger)
        }
        var shouldDownload = true
        #if DEBUG
        shouldDownload = testingASRPreparation == nil
        #endif
        if shouldDownload, backend.backend != "fluidaudio",
           (meetingHelperTrigger == .modelLibrary || !ManagedASRModelDownloader.localOnly) {
            try Task.checkCancellation()
            try await modelLibraryFileDownload(backend.backend, backend.model, progress, progressSnapshot)
            try Task.checkCancellation()
        }
        if speechModelRoles != nil {
            // The roles keep the dictation model through a meeting preload; anything no role needs makes room.
            await releaseIdleEngines(before: backend)
        } else if !preserveActiveDictationModels {
            await releaseOtherExclusiveASRModels(before: backend)
        }
        let prepare = {
            try await self.prepareASR(backend: backend, appleSpeechLanguage: appleSpeechLanguage,
                tinyASRPack: tinyASRPack,
                progress: progress, progressSnapshot: progressSnapshot, warmup: !ManagedASRModelDownloader.localOnly)
        }
        beginUse(of: backend.speechEngine)
        defer { endUse(of: backend.speechEngine) }
        try await withModelReservation(for: backend.backend, prepare)

        await preloadPostProcessorIfNeeded(enabled: enablePostProcessor, transcriptionBackend: backend)
        }
    }

    private func withModelReservation<T>(for backend: String, _ operation: () async throws -> T) async throws -> T {
        if ["apple-speech", "gemma4-litert", "nemotron35", SpeechModelRoles.quillPreviewEngine,
            SpeechModelRoles.localCleanupEngine].contains(backend) {
            return try await operation()
        }
        let gate = modelUseGates[backend] ?? modelUseGates["fluidaudio"]!
        return try await gate.withReservation(onWait: testingASROnWait, operation)
    }

    private var testingASROnWait: (@Sendable () -> Void)?
    #if DEBUG
    @available(macOS 15, *)
    func testingInstallNemotron(_ transcriber: Nemotron35StreamingTranscriber) {
        _nemotron35Transcriber = transcriber
    }
    private var testingASRPreparation: (@Sendable (BackendOption) async throws -> Void)?
    private var testingASRInference: (@Sendable (BackendOption, URL) async throws -> SpeechTranscriptionResult)?
    func testingInstallASR(onWait: (@Sendable () -> Void)? = nil, prepare: @escaping @Sendable (BackendOption) async throws -> Void,
                           infer: @escaping @Sendable (BackendOption, URL) async throws -> SpeechTranscriptionResult) {
        testingASROnWait = onWait
        testingASRPreparation = prepare
        testingASRInference = infer
    }
    var testingLoadedEngines: Set<String> { Set(engineLastUse.keys) }
    func testingAgeEngines(by idle: Duration) { engineLastUse = engineLastUse.mapValues { $0 - idle } }
    #endif

    // MARK: - Releasing speech engines

    static let releasableEngines = [
        MuesliProASRModel.backendID, "fluid-catalog", "fluidaudio", "parakeet-unified", "whisper", "sensevoice",
        "nemotron35", "qwen", "cohere", "bodhan", SpeechModelRoles.quillPreviewEngine, "tinyasr", "medasr",
        SpeechModelRoles.localCleanupEngine,
    ]

    /// Keeps the engine loaded until the matching `endUse`. Uses can overlap and nest.
    private func beginUse(of engine: String) {
        enginesInUse[engine, default: 0] += 1
        noteUse(of: engine)
    }

    private func endUse(of engine: String) {
        let remaining = enginesInUse[engine, default: 1] - 1
        enginesInUse[engine] = remaining > 0 ? remaining : nil
        noteUse(of: engine)
        scheduleIdleRelease()
    }

    private func using<T: Sendable>(_ engine: String, _ operation: @Sendable () async throws -> T) async rethrows -> T {
        beginUse(of: engine)
        defer { endUse(of: engine) }
        return try await operation()
    }

    private func noteUse(of engine: String) {
        if Self.releasableEngines.contains(engine) { engineLastUse[engine] = .now }
    }

    /// One check a while after an engine was used, repeated only while there may be something left to release.
    private func scheduleIdleRelease(after delay: Duration = SpeechEngineReleasePolicy.oneOffIdleTime) {
        guard speechModelRoles != nil, idleReleaseTask == nil else { return }
        idleReleaseTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            await self?.runScheduledIdleRelease()
        }
    }

    private func runScheduledIdleRelease() async {
        idleReleaseTask = nil
        await releaseIdleEngines()
    }

    func memoryPressureChanged(to pressure: MemoryPressure) async {
        memoryPressure = pressure
        guard pressure != .normal else { return }
        fputs("[muesli-native] memory pressure: \(pressure)\n", stderr)
        await releaseIdleEngines()
    }

    /// `next` is the model about to load, if that is why this runs. After a settings change, models
    /// nothing needs any more go at once.
    /// Never call this while holding a model reservation: it waits for those of other engines.
    func releaseIdleEngines(before next: BackendOption? = nil, settingsChanged: Bool = false) async {
        guard let roles = await speechModelRoles?() else { return }
        var idleTimes = engineLastUse.mapValues { ContinuousClock.now - $0 }
        if #available(macOS 15, *) {
            // Cleanup, Quill and chat share these engines, so only the engines know when they were last used.
            for model in [Gemma4LiteRTModel.e2b, .e4b, .muesliCleanupV2] {
                idleTimes[model.speechEngine] = await GemmaNativeAudioTranscriber.shared(for: model).idleTime
            }
        }
        var nextCheck: Duration? = memoryPressure == .critical ? SpeechEngineReleasePolicy.oneOffIdleTime : nil
        var releasedSelected = false
        for (engine, idle) in idleTimes where engine != next?.speechEngine {
            let role = roles.role(of: engine)
            // Asked each time: a recording can start while another engine is being released.
            let isForegroundActive = await foregroundActivity()
            if SpeechEngineReleasePolicy.shouldRelease(
                role, inUse: enginesInUse[engine] != nil, idle: idle, pressure: memoryPressure,
                isSwitchingModel: next != nil || settingsChanged, isBusy: isForegroundActive || !enginesInUse.isEmpty
            ), await releaseEngine(engine, idleFor: idle) {
                fputs("[muesli-native] released \(role) speech engine \(engine) after \(idle.components.seconds)s idle, memory pressure \(memoryPressure)\n", stderr)
                if role == .selected { releasedSelected = true }
            } else if role == .unneeded, enginesInUse[engine] == nil {
                // Look again as soon as this one has settled, not a whole interval later.
                // The end of a use schedules its own check.
                let remaining = max(.seconds(1), SpeechEngineReleasePolicy.oneOffIdleTime - idle)
                nextCheck = min(nextCheck ?? remaining, remaining)
            }
        }
        // A cached "ready" must not admit a recording to a model that is gone.
        if releasedSelected { await nativeGemmaReadinessInvalidated() }
        if let nextCheck { scheduleIdleRelease(after: nextCheck) }
    }

    /// False if something used the engine since the caller measured `idle`.
    private func releaseEngine(_ engine: String, idleFor idle: Duration) async -> Bool {
        if #available(macOS 15, *), let model = Gemma4LiteRTModel.allCases.first(where: { $0.speechEngine == engine }) {
            return await GemmaNativeAudioTranscriber.shared(for: model).shutdownIfIdle(for: idle)
        }
        return (try? await withModelReservation(for: engine) {
            guard enginesInUse[engine] == nil, let lastUse = engineLastUse[engine],
                  ContinuousClock.now - lastUse >= idle else { return false }
            engineLastUse[engine] = nil
            await shutdownEngine(engine)
            return true
        }) ?? false
    }

    /// Callers hold the engine's reservation.
    private func shutdownEngine(_ engine: String) async {
        switch engine {
        case MuesliProASRModel.backendID:
            await MuesliProASR.unload()
            muesliProASRLoaded = false
        case "fluid-catalog":
            let usedMLX = fluidCatalogRuntime?.entry == .speechPro
            fluidCatalogRuntime = nil
            if usedMLX { AutoTypeEngine.releaseCachedMemory() }
        case "fluidaudio": await fluidTranscriber.shutdown()
        case "parakeet-unified": await parakeetUnifiedTranscriber.shutdown()
        case SpeechModelRoles.quillPreviewEngine: await quillPreviewTranscriber.shutdown()
        case "whisper": await whisperTranscriber.shutdown()
        case "sensevoice": await senseVoiceTranscriber.shutdown()
        case "tinyasr": await tinyASR.shutdown()
        case "medasr": await medASRTranscriber.shutdown()
        case "nemotron35": await unloadNemotron35Transcriber()
        default:
            guard #available(macOS 15, *) else { return }
            if engine == "qwen", let transcriber = _qwen3Transcriber as? Qwen3AsrTranscriber {
                await transcriber.shutdown()
            } else if engine == "cohere", let transcriber = _cohereTranscriber as? CohereTranscribeTranscriber {
                await transcriber.shutdown()
            } else if engine == SpeechModelRoles.localCleanupEngine, let postProcessor = _qwen3PostProcessor as? Qwen3PostProcessor {
                await postProcessor.releaseLoadedModels()
            } else if engine == "bodhan", let transcriber = _bodhanTranscriber as? BodhanTranscriber {
                await transcriber.shutdown()
                AutoTypeEngine.releaseCachedMemory()
            }
        }
    }

    private func releaseOtherExclusiveASRModels(before backend: BackendOption) async {
        if muesliProASRLoaded && !backend.isMuesliProASR {
            await unloadMuesliProASR()
        }
        if fluidCatalogRuntime != nil && backend.isMuesliProASR {
            await releaseFluidCatalogModel()
        }
    }

    private func prepareASR(backend: BackendOption, appleSpeechLanguage: String,
                            tinyASRPack: TinyASRPack = TinyASRPackCatalog.defaultPack,
                            progress: ((Double, String?) -> Void)? = nil,
                            progressSnapshot: ModelDownloadProgressHandler? = nil,
                            warmup: Bool = false) async throws {
        activeBackend = backend.backend
        #if DEBUG
        if let testingASRPreparation { try await testingASRPreparation(backend); return }
        #endif
        if let entry = MuesliProASRModel(rawValue: backend.model) {
            guard #available(macOS 15, *) else { throw CocoaError(.featureUnsupported) }
            try await entry.ensureDownloaded(
                modelsRoot: muesliProASRModelsRoot,
                progress: progress,
                progressSnapshot: progressSnapshot
            )
            try await muesliProASRPrepare(entry, warmup)
            muesliProASRLoaded = true
            return
        }
        if let entry = FluidCatalogModel(rawValue: backend.model) {
            var loadedFreshly = false
            if fluidCatalogRuntime?.entry != entry {
                fluidCatalogRuntime = nil
                guard #available(macOS 15, *) else { throw CocoaError(.featureUnsupported) }
                fluidCatalogRuntime = try await ManagedASRModelDownloader.loadValidated(
                    entry.plan, progress: progress, progressSnapshot: progressSnapshot
                ) { directory in
                    let loading = ModelDownloadProgress.preparing(
                        modelID: entry.plan.modelID,
                        message: "Loading \(entry.option.label)..."
                    )
                    progress?(0.95, loading.message)
                    progressSnapshot?(loading)
                    return try await FluidCatalogRuntime(entry, directory: directory)
                }
                loadedFreshly = true
            }
            if warmup, let runtime = fluidCatalogRuntime, runtime.entry == entry, !runtime.hasCompletedWarmup {
                if runtime.supportsWarmup {
                    let warming = ModelDownloadProgress.preparing(
                        modelID: entry.plan.modelID,
                        message: "Warming up \(entry.option.label)..."
                    )
                    progress?(0.98, warming.message)
                    progressSnapshot?(warming)
                    fputs("[muesli-native] \(entry.option.label) warmup: running silent audio for graph compilation...\n", stderr)
                }
                do {
                    try await runtime.warmup()
                    if runtime.supportsWarmup {
                        fputs("[muesli-native] \(entry.option.label) warmup complete\n", stderr)
                    }
                } catch {
                    if loadedFreshly, self.fluidCatalogRuntime === runtime {
                        self.fluidCatalogRuntime = nil
                    }
                    throw error
                }
            }
            if loadedFreshly || warmup {
                let ready = ModelDownloadProgress.preparing(
                    modelID: entry.plan.modelID,
                    message: "Model ready"
                ).replacing(phase: .ready, message: "Model ready")
                progress?(1.0, nil)
                progressSnapshot?(ready)
            }
            return
        }
        if speechModelRoles == nil, fluidCatalogRuntime != nil { await releaseFluidCatalogModel() }
        switch backend.backend {
        case "fluidaudio":
            try await fluidTranscriber.loadModels(
                modelID: backend.model,
                progress: progress,
                progressSnapshot: progressSnapshot
            )
        case "parakeet-unified":
            try await parakeetUnifiedTranscriber.loadModels(
                warmup: warmup,
                progress: progress,
                progressSnapshot: progressSnapshot
            )
        case "whisper":
            try await whisperTranscriber.loadModel(
                modelName: backend.model,
                progress: progress,
                progressSnapshot: progressSnapshot
            )
            guard warmup else { return }
            // Warmup ANE/GPU so first dictation doesn't pay CoreML compilation cost
            fputs("[muesli-native] WhisperKit warmup: running silent audio for CoreML compilation...\n", stderr)
            let warming = ModelDownloadProgress.preparing(
                modelID: backend.model,
                message: "Warming up model..."
            )
            progress?(0.9, warming.message)
            progressSnapshot?(warming)
            try await whisperTranscriber.warmup()
            fputs("[muesli-native] WhisperKit warmup complete\n", stderr)
            progress?(1.0, nil)
            progressSnapshot?(warming.replacing(phase: .ready, message: "Model ready"))
        case "nemotron35":
            if #available(macOS 15, *) {
                let transcriber = try await getLoadedNemotron35Transcriber(progress: progress, progressSnapshot: progressSnapshot)
                guard warmup else { return }
                // Warmup ANE so first dictation starts instantly
                fputs("[muesli-native] Nemotron 3.5 warmup: running silent chunk for ANE compilation...\n", stderr)
                var state = try await transcriber.makeStreamState()
                let silence = [Float](repeating: 0, count: transcriber.chunkSamples)
                _ = try await transcriber.transcribeChunk(samples: silence, state: &state)
                fputs("[muesli-native] Nemotron 3.5 warmup complete\n", stderr)
            } else {
                throw NSError(domain: "MuesliTranscriptionRuntime", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "Nemotron 3.5 requires macOS 15 or later.",
                ])
            }
        case "qwen":
            if #available(macOS 15, *) {
                try await qwen3Transcriber.loadModels(
                    progress: progress,
                    progressSnapshot: progressSnapshot
                )
            } else {
                throw NSError(domain: "MuesliTranscriptionRuntime", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "Qwen3 ASR requires macOS 15 or later.",
                ])
            }
        case "tinyasr":
            try await tinyASR.prepare(pack: tinyASRPack, allowDownload: !ManagedASRModelDownloader.localOnly,
                progress: progress, progressSnapshot: progressSnapshot)
        case "medasr":
            try await medASRTranscriber.prepare(progress: progress, progressSnapshot: progressSnapshot)
        case "cohere":
            if #available(macOS 15, *) {
                try await cohereTranscriber.prepare(
                    model: CohereTranscribeModel.resolved(backend.model),
                    progress: progress,
                    progressSnapshot: progressSnapshot,
                    warmup: warmup
                )
            } else {
                throw NSError(domain: "MuesliTranscriptionRuntime", code: 4, userInfo: [
                    NSLocalizedDescriptionKey: "Cohere Transcribe requires macOS 15 or later.",
                ])
            }
        case "bodhan":
            if #available(macOS 15, *) {
                try await bodhanTranscriber.prepare(modelID: backend.model, progress: progress, progressSnapshot: progressSnapshot)
            } else {
                throw NSError(domain: "MuesliTranscriptionRuntime", code: 6, userInfo: [
                    NSLocalizedDescriptionKey: "Bodhan requires macOS 15 or later.",
                ])
            }
        case "sensevoice":
            try await senseVoiceTranscriber.loadModels(
                progress: progress,
                progressSnapshot: progressSnapshot
            )
        case "gemma4-litert":
            if #available(macOS 15, *) {
                let model = Gemma4LiteRTModel.resolved(backend.model)
                // The compatibility facade performs managed target + drafter downloads
                // before preparing the shared native engine, including progress snapshots.
                try await gemma4LiteRTTranscriber.prepare(model: model, progress: progress, progressSnapshot: progressSnapshot)
            } else {
                throw NSError(domain: "MuesliTranscriptionRuntime", code: 7, userInfo: [
                    NSLocalizedDescriptionKey: "\(backend.label) requires macOS 15 or later.",
                ])
            }
        case "apple-speech":
            if #available(macOS 26.0, *) {
                try await prepareAppleSpeech(
                    languageIdentifier: appleSpeechLanguage,
                    progress: progress,
                    progressSnapshot: progressSnapshot
                )
            } else {
                throw AppleSpeechAnalyzerError.unavailable
            }
        default:
            throw NSError(domain: "MuesliTranscriptionRuntime", code: 5, userInfo: [
                NSLocalizedDescriptionKey: "Unknown transcription backend: \(backend.backend)",
            ])
        }
    }

    func preloadMeetingHelpers(trigger: DiarizerPreloadTrigger = .unspecified) async {
        await preloadMeetingVAD()
        await preloadDiarizer(trigger: trigger)
    }

    func preloadMeetingVAD() async {
        if vadManager == nil {
            do {
                vadManager = try await vadLoader()
                fputs("[muesli-native] Silero VAD loaded\n", stderr)
            } catch {
                fputs("[muesli-native] VAD load failed (non-critical): \(ContentPrivacy.shared.logDescription(error))\n", stderr)
            }
        }
    }

    func preloadDiarizer(
        trigger: DiarizerPreloadTrigger = .unspecified,
        waitTimeout: Duration = TranscriptionCoordinator.defaultDiarizerLoadWaitTimeout
    ) async {
        let policy = DiarizerRuntimePolicy.resolve(for: .current())
        let context = DiarizerPreloadContext(
            trigger: trigger,
            policy: policy,
            cacheState: .resolve()
        )

        if diarizerManager != nil {
            diarizerDiagnostics.skipped(context, reason: "already_loaded")
            return
        }

        let startedLoad = !isDiarizerLoadInProgress
        if startedLoad {
            startDiarizerLoad(policy: policy, context: context)
        }

        let outcome = await waitForActiveDiarizerLoad(timeout: waitTimeout)
        let resolvedOutcome: DiarizerLoadWaitOutcome = Task.isCancelled ? .cancelled : outcome
        switch (startedLoad, resolvedOutcome) {
        case (true, .succeeded), (true, .failed):
            // The load lifecycle itself emits the terminal diagnostic.
            break
        case (false, .succeeded):
            diarizerDiagnostics.skipped(context, reason: "joined_load_succeeded")
        case (false, .failed):
            diarizerDiagnostics.skipped(context, reason: "joined_load_failed")
        case (true, .cancelled):
            diarizerDiagnostics.skipped(context, reason: "load_wait_cancelled")
        case (false, .cancelled):
            diarizerDiagnostics.skipped(context, reason: "joined_load_cancelled")
        case (true, .timedOut):
            diarizerDiagnostics.skipped(context, reason: "load_wait_timed_out")
        case (false, .timedOut):
            diarizerDiagnostics.skipped(context, reason: "joined_load_timed_out")
        }
    }

    private func startDiarizerLoad(
        policy: DiarizerRuntimePolicy,
        context: DiarizerPreloadContext
    ) {
        isDiarizerLoadInProgress = true
        didDiarizerLoadTimeOut = false
        let loadID = UUID()
        activeDiarizerLoadID = loadID
        let startedAt = diarizerDiagnostics.begin(context)

        let loader = diarizerModelLoader
        diarizerLoadTask = Task { [weak self] in
            do {
                let models = try await loader(policy)
                try Task.checkCancellation()
                await self?.finishDiarizerLoad(
                    id: loadID,
                    result: .success(models),
                    policy: policy,
                    context: context,
                    startedAt: startedAt
                )
            } catch {
                await self?.finishDiarizerLoad(
                    id: loadID,
                    result: .failure(error),
                    policy: policy,
                    context: context,
                    startedAt: startedAt
                )
            }
        }

        let operationTimeout = diarizerLoadOperationTimeout
        diarizerLoadTimeoutTask = Task { [weak self] in
            do {
                try await Task.sleep(for: operationTimeout)
            } catch {
                return
            }
            await self?.timeoutDiarizerLoad(id: loadID)
        }
    }

    private func finishDiarizerLoad(
        id: UUID,
        result: Result<DiarizerModels, Error>,
        policy: DiarizerRuntimePolicy,
        context: DiarizerPreloadContext,
        startedAt: Date
    ) {
        guard activeDiarizerLoadID == id else { return }

        let didTimeOut = didDiarizerLoadTimeOut
        diarizerLoadTimeoutTask?.cancel()
        diarizerLoadTimeoutTask = nil
        diarizerLoadTask = nil
        activeDiarizerLoadID = nil
        isDiarizerLoadInProgress = false
        didDiarizerLoadTimeOut = false

        let outcome: DiarizerLoadWaitOutcome
        switch result {
        case .success(let models):
            let diarizer = DiarizerManager()
            diarizer.initialize(models: models)
            diarizerManager = diarizer
            diarizerDiagnostics.ready(context, startedAt: startedAt)
            fputs(
                "[muesli-native] Speaker diarization loaded (compute: \(policy.computePolicy.rawValue))\n",
                stderr
            )
            outcome = .succeeded
        case .failure(let error):
            let reportedError: Error = didTimeOut ? DiarizerPreloadFailure.operationTimedOut : error
            diarizerDiagnostics.failed(context, startedAt: startedAt, error: reportedError)
            fputs("[muesli-native] Diarization load failed (non-critical): \(reportedError)\n", stderr)
            outcome = .failed
        }

        resumeAllDiarizerLoadWaiters(with: outcome)
    }

    private func timeoutDiarizerLoad(id: UUID) {
        guard activeDiarizerLoadID == id else { return }
        didDiarizerLoadTimeOut = true
        diarizerLoadTask?.cancel()
        // A third-party model load may not observe cancellation while CoreML is
        // compiling. Release product callers immediately while retaining the
        // active-load guard so another expensive load cannot start in parallel.
        resumeAllDiarizerLoadWaiters(with: .timedOut)
    }

    private func waitForActiveDiarizerLoad(timeout: Duration) async -> DiarizerLoadWaitOutcome {
        if didDiarizerLoadTimeOut { return .timedOut }

        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: .cancelled)
                    return
                }

                let timeoutTask = Task { [weak self] in
                    do {
                        try await Task.sleep(for: timeout)
                    } catch {
                        return
                    }
                    await self?.resumeDiarizerLoadWaiter(id: waiterID, with: .timedOut)
                }
                diarizerLoadWaiters[waiterID] = DiarizerLoadWaiter(
                    continuation: continuation,
                    timeoutTask: timeoutTask
                )
            }
        } onCancel: { [weak self] in
            Task {
                await self?.resumeDiarizerLoadWaiter(id: waiterID, with: .cancelled)
            }
        }
    }

    private func resumeDiarizerLoadWaiter(id: UUID, with outcome: DiarizerLoadWaitOutcome) {
        guard let waiter = diarizerLoadWaiters.removeValue(forKey: id) else { return }
        waiter.timeoutTask.cancel()
        waiter.continuation.resume(returning: outcome)
    }

    private func resumeAllDiarizerLoadWaiters(with outcome: DiarizerLoadWaitOutcome) {
        let waiters = diarizerLoadWaiters.values
        diarizerLoadWaiters.removeAll()
        for waiter in waiters {
            waiter.timeoutTask.cancel()
            waiter.continuation.resume(returning: outcome)
        }
    }

    #if DEBUG
    func diarizerPreloadStateForTesting() -> (isActive: Bool, waiterCount: Int) {
        (isDiarizerLoadInProgress, diarizerLoadWaiters.count)
    }
    #endif

    /// Required, visible preparation. Unlike optional startup preload, failures
    /// propagate to the recording gate so it never announces a failed load as ready.
    func prepareLocalCleanupForRecording(option: PostProcessorOption, config: AppConfig) async throws {
        guard #available(macOS 15, *) else { return }
        try Task.checkCancellation()
        await configurePostProcessor(backend: .local, option: option,
                                     systemPrompt: config.postProcessorSystemPrompt, config: config)
        beginUse(of: SpeechModelRoles.localCleanupEngine)
        defer { endUse(of: SpeechModelRoles.localCleanupEngine) }
        try await qwen3PostProcessor.prepare()
        try Task.checkCancellation()
    }

    func preloadPostProcessorIfNeeded(
        enabled: Bool,
        transcriptionBackend: BackendOption? = nil
    ) async {
        guard enabled, transcriptionBackend != FluidCatalogModel.speechPro.option,
              !(transcriptionBackend?.isMuesliProASR ?? false),
              transcriptionBackend.map({ postProcessorBackend.isCompatible(with: $0) }) ?? true,
              #available(macOS 15, *) else { return }
        do {
            switch postProcessorBackend {
            case .local:
                beginUse(of: SpeechModelRoles.localCleanupEngine)
                defer { endUse(of: SpeechModelRoles.localCleanupEngine) }
                try await qwen3PostProcessor.prepare()
            case .gemma4LiteRT:
                let model = Gemma4LiteRTModel.resolved(postProcessorModelId)
                if GemmaNativeAudioPolicy.isEnabled(for: model) { try await nativeGemma(for: model).prepare(model: model) }
                else { try await gemma4LiteRTTranscriber.prepare(model: model) }
            default:
                return
            }
        } catch {
            if postProcessorBackend == .local {
                Qwen3PostProcessorLogging.logVerbose("Qwen3 post-processor preload failed: \(error)")
            } else {
                Gemma4LiteRTLogging.log("Gemma cleanup preload failed: \(error)")
            }
        }
    }

    private func currentPostProcessorSnapshot() -> PostProcessorSnapshot {
        PostProcessorSnapshot(
            backend: postProcessorBackend,
            modelURL: postProcessorModelURL,
            systemPrompt: postProcessorSystemPrompt,
            modelId: postProcessorModelId,
            inputFormat: postProcessorInputFormat,
            config: postProcessorConfig
        )
    }

    func transcribeDictation(
        at url: URL,
        backend: BackendOption,
        canaryPair: String = "en-en",
        cohereLanguage: CohereTranscribeLanguage = CohereTranscribeLanguage.defaultLanguage,
        tinyASRPack: TinyASRPack = TinyASRPackCatalog.defaultPack,
        tinyASRLanguage: String? = nil,
        bodhanLanguage: BodhanLanguage = BodhanLanguage.defaultLanguage,
        bodhanOutputMode: BodhanOutputMode = .mixed,
        whisperLanguage: WhisperKitLanguage = WhisperKitLanguage.defaultLanguage,
        qwen3AsrLanguage: Qwen3AsrLanguage = Qwen3AsrLanguage.defaultLanguage,
        parakeetLanguage: ParakeetLanguage = ParakeetLanguage.defaultLanguage,
        appleSpeechLanguage: String = AppleSpeechLanguageOption.systemIdentifier,
        enablePostProcessor: Bool = false,
        muesliProCleanup: Bool = true,
        customWords: [[String: Any]] = [],
        appContext: String? = nil,
        timingRequestID: String? = nil
    ) async throws -> SpeechTranscriptionResult {
        let nemotronLanguage = nemotron35Language
        let outputLanguage = Self.chineseOutputLanguage(
            backend: backend,
            whisper: whisperLanguage,
            qwen: qwen3AsrLanguage,
            cohere: cohereLanguage,
            nemotron: nemotronLanguage
        )

        return try await TranscriptCleanupDebugLogger.$requestID.withValue(timingRequestID ?? UUID().uuidString) {
            let totalStart = ProcessInfo.processInfo.systemUptime
            defer { TranscriptCleanupDebugLogger.timing("dictation_processing_total", since: totalStart) }
            if let entry = MuesliProASRModel(rawValue: backend.model) {
                let keyTerms = MuesliProASR.extractKeyTerms(from: customWords)
                beginUse(of: backend.speechEngine)
                defer { endUse(of: backend.speechEngine) }
                let text = try await withModelReservation(for: backend.backend) {
                    self.muesliProASRLoaded = true
                    return try await MuesliProASR.transcribe(
                        url: url,
                        model: entry,
                        cleanup: muesliProCleanup,
                        appContext: appContext,
                        keyTerms: keyTerms
                    )
                }
                let result = SpeechTranscriptionResult(text: text, segments: [])
                return removeArtifacts(applyCustomWords(result, customWords: customWords), preservingLayout: true)
            }
            // Qwen3 post-processing is intentionally dictation-only. Meeting transcription should keep raw backend/Parakeet output.
            // Cohere decodes hallucinated text from silence — skip if VAD detects no speech
            if backend.backend == "cohere", let vadManager {
                do {
                    let vadResults = try await vadManager.process(url)
                    let hasSpeech = vadResults.contains { $0.probability > 0.5 }
                    if !hasSpeech {
                        fputs("[muesli-native] VAD: dictation is silent, skipping Cohere transcription\n", stderr)
                        return SpeechTranscriptionResult(text: "", segments: [])
                    }
                } catch {
                    fputs("[muesli-native] VAD check failed, transcribing anyway: \(ContentPrivacy.shared.logDescription(error))\n", stderr)
                }
            }
            let asrStart = ProcessInfo.processInfo.systemUptime
            var asrSucceeded = false
            defer {
                if !asrSucceeded {
                    TranscriptCleanupDebugLogger.timing("asr_failed", since: asrStart, detail: backend.backend)
                }
            }
            let result = try await route(
                url: url,
                backend: backend, canaryPair: canaryPair,
                cohereLanguage: cohereLanguage,
                tinyASRPack: tinyASRPack,
                tinyASRLanguage: tinyASRLanguage,
                tinyASRCustomWords: Self.customWordsFromDictionaries(customWords),
                bodhanLanguage: bodhanLanguage,
                bodhanOutputMode: bodhanOutputMode,
                whisperLanguage: whisperLanguage,
                qwen3AsrLanguage: qwen3AsrLanguage,
                parakeetLanguage: parakeetLanguage,
                appleSpeechLanguage: appleSpeechLanguage, nemotronPromptId: nemotronLanguage.promptId
            )
            asrSucceeded = true
            TranscriptCleanupDebugLogger.timing("asr_completed", since: asrStart, detail: backend.backend)
            return await finalizeDictationTranscript(
                result, backend: backend, outputLanguage: outputLanguage, enablePostProcessor: enablePostProcessor,
                customWords: customWords, appContext: appContext,
                timingRequestID: timingRequestID
            )
        }
    }

    /// Both full-recording ASR and a verified, drained stream use exactly the
    /// same artifact removal, optional local cleanup, and custom dictionary.
    func finalizeDictationTranscript(
        _ transcript: SpeechTranscriptionResult,
        backend: BackendOption,
        outputLanguage: String? = nil,
        enablePostProcessor: Bool = false,
        customWords: [[String: Any]] = [],
        appContext: String? = nil,
        timingRequestID: String? = nil
    ) async -> SpeechTranscriptionResult {
        noteUse(of: backend.speechEngine) // A live transcript reaches this without another decode.
        return await TranscriptCleanupDebugLogger.$requestID.withValue(
            timingRequestID ?? TranscriptCleanupDebugLogger.requestID ?? UUID().uuidString
        ) {
            // WBCS describes the original Bodhan transcription of spoken words.
            // Cleanup and custom-word replacement can change displayed text, so
            // preserve the ASR measurement separately from that final text.
            var result = transcript
            let rawASRText = result.text
            let bodhanMeasurement = result.bodhanMeasurement
            result = removeArtifacts(result)
            if !result.text.isEmpty {
                Qwen3PostProcessorLogging.logVerbose("Dictation raw transcript after artifact cleanup: \(result.text)")
            }
            // Capture this after recognition finishes. The snapshot is then passed through the
            // complete cleanup path, so a model switch cannot change the model or
            // empty-output policy for this dictation.
            let postProcessorSnapshot = currentPostProcessorSnapshot()
            let cleanupStart = ProcessInfo.processInfo.systemUptime
            if backend != FluidCatalogModel.speechPro.option {
                result = await postProcessDictationIfNeeded(
                    result,
                    backend: backend,
                    enabled: enablePostProcessor,
                    postProcessorSnapshot: postProcessorSnapshot,
                    appContext: appContext
                ) ?? removeFillersWithLogging(result)
            }
            TranscriptCleanupDebugLogger.timing("cleanup_total", since: cleanupStart,
                                                detail: "enabled=\(enablePostProcessor) model=\(postProcessorSnapshot.modelId)")
            let final = removeArtifacts(applyCustomWords(result, customWords: customWords), preservingLayout: true)
                .convertingChineseOutput(language: outputLanguage)
            TranscriptCleanupDebugLogger.append(
                status: "dictation_final", cleanupBackend: postProcessorSnapshot.backend,
                cleanupModel: postProcessorSnapshot.modelId, asrBackend: backend.backend,
                appContextText: appContext, rawASRText: rawASRText,
                cleanupOutputText: final.text)
            if !final.text.isEmpty {
                Qwen3PostProcessorLogging.logVerbose("Dictation final transcript: \(final.text)")
            }
            return SpeechTranscriptionResult(
                text: final.text,
                segments: final.segments,
                bodhanMeasurement: bodhanMeasurement, words: final.words
            )
        }
    }

    func transcribeMeeting(
        at url: URL,
        backend: BackendOption,
        cohereLanguage: CohereTranscribeLanguage = CohereTranscribeLanguage.defaultLanguage,
        tinyASRPack: TinyASRPack = TinyASRPackCatalog.defaultPack,
        tinyASRLanguage: String? = nil,
        bodhanLanguage: BodhanLanguage = BodhanLanguage.defaultLanguage,
        bodhanOutputMode: BodhanOutputMode = .mixed,
        whisperLanguage: WhisperKitLanguage = WhisperKitLanguage.defaultLanguage,
        qwen3AsrLanguage: Qwen3AsrLanguage = .defaultLanguage,
        nemotronLanguage: Nemotron35Language? = nil,
        parakeetLanguage: ParakeetLanguage = ParakeetLanguage.defaultLanguage,
        appleSpeechLanguage: String = AppleSpeechLanguageOption.systemIdentifier
    ) async throws -> SpeechTranscriptionResult {
        // Keep repaired Han raw until MeetingSession merges adjacent segments for full-context conversion.
        // Meetings also intentionally skip Qwen/custom-word post-processing.
        return cleanMeetingTranscript(try await route(
            url: url,
            backend: backend,
            cohereLanguage: cohereLanguage,
            tinyASRPack: tinyASRPack,
            tinyASRLanguage: tinyASRLanguage,
            bodhanLanguage: bodhanLanguage,
            bodhanOutputMode: bodhanOutputMode,
            whisperLanguage: whisperLanguage,
            qwen3AsrLanguage: qwen3AsrLanguage,
            parakeetLanguage: parakeetLanguage,
            appleSpeechLanguage: appleSpeechLanguage, nemotronPromptId: nemotronLanguage?.promptId ?? nemotron35Language.promptId,
            wordTiming: backend.backend == "cohere" || backend.backend == "tinyasr",
            convertChineseOutput: false
        ))
    }

    static func usesBodhanAutoLIDPrior(backend: BackendOption, language: BodhanLanguage) -> Bool {
        backend.backend == BackendOption.bodhanFlex.backend
            && language.supported(for: backend.model) == .automatic
    }

    /// Imports and retained recordings share bounded replay; live capture keeps
    /// its own chunking, repair and noise-cancellation path.
    func transcribeRecordedAudio(
        at url: URL,
        backend: BackendOption,
        cohereLanguage: CohereTranscribeLanguage = CohereTranscribeLanguage.defaultLanguage,
        tinyASRPack: TinyASRPack = TinyASRPackCatalog.defaultPack,
        tinyASRLanguage: String? = nil,
        bodhanLanguage: BodhanLanguage = BodhanLanguage.defaultLanguage,
        bodhanOutputMode: BodhanOutputMode = .mixed,
        whisperLanguage: WhisperKitLanguage = WhisperKitLanguage.defaultLanguage,
        qwen3AsrLanguage: Qwen3AsrLanguage = .defaultLanguage,
        nemotronLanguage: Nemotron35Language? = nil,
        parakeetLanguage: ParakeetLanguage = ParakeetLanguage.defaultLanguage,
        appleSpeechLanguage: String = AppleSpeechLanguageOption.systemIdentifier,
        onSkippedWindow: @escaping @Sendable (_ start: Double, _ end: Double) async -> Void = { _, _ in },
        onReplayStats: (@Sendable (RecordedAudioReplayStats) -> Void)? = nil,
        progress: @escaping @Sendable (Double, String) async -> Void = { _, _ in }
    ) async throws -> SpeechTranscriptionResult {
        let language = nemotronLanguage ?? nemotron35Language
        let outputLanguage = Self.chineseOutputLanguage(
            backend: backend,
            whisper: whisperLanguage,
            qwen: qwen3AsrLanguage,
            cohere: cohereLanguage,
            nemotron: language
        )
        let isBodhan = backend.backend == BackendOption.bodhanFlex.backend
        let usesAutoLIDPrior = Self.usesBodhanAutoLIDPrior(backend: backend, language: bodhanLanguage)
        let replayPrior = OSAllocatedUnfairLock<[String: Float]?>(initialState: nil)
        let windowCounts = OSAllocatedUnfairLock(initialState: RecordedAudioReplayStats(processedWindows: 0, skippedWindows: 0))
        let lidScoreCallback: (@Sendable ([String: Float]) -> Void)?
        if usesAutoLIDPrior {
            lidScoreCallback = { (scores: [String: Float]) in
                replayPrior.withLock { (current: inout [String: Float]?) in
                    current = BodhanLanguageRanking.mergePrior(existing: current, newScores: scores)
                }
            }
        } else {
            lidScoreCallback = nil
        }
        let analytics = AnalyticsAttempt(.meeting_transcription, fields: [.source: .postprocess],
            model: .catalog(provider: backend.backend, model: backend.model))
        defer { analytics.finish(Task.isCancelled ? .cancelled : .failed) }
        // Held across all windows, so nothing releases the engine between them.
        beginUse(of: backend.speechEngine)
        defer { endUse(of: backend.speechEngine) }
        let result = try await MeetingRecordingTranscriber().transcribe(
            url: url,
            preserveWordTimes: backend == FluidCatalogModel.lite.option || BackendOption.cohereFamily.contains(backend) || backend == .tinyASR,
            windowSeconds: isBodhan ? MeetingRecordingTranscriber.bodhanWindowSeconds : nil,
            overlapSeconds: isBodhan ? MeetingRecordingTranscriber.bodhanOverlapSeconds : nil,
            quietCuts: isBodhan,
            outputLanguage: outputLanguage,
            infer: { chunk in
                let prior = usesAutoLIDPrior ? replayPrior.withLock { $0 } : nil
                let chunkResult = try await self.transcribeMeetingChunk(
                    at: chunk,
                    backend: backend,
                    cohereLanguage: cohereLanguage,
                    tinyASRPack: tinyASRPack,
                    tinyASRLanguage: tinyASRLanguage,
                    bodhanLanguage: bodhanLanguage,
                    bodhanOutputMode: bodhanOutputMode,
                    bodhanLanguagePrior: prior,
                    onBodhanLIDScores: lidScoreCallback,
                    whisperLanguage: whisperLanguage,
                    qwen3AsrLanguage: qwen3AsrLanguage,
                    nemotronLanguage: language,
                    parakeetLanguage: parakeetLanguage,
                    appleSpeechLanguage: appleSpeechLanguage
                )
                if !chunkResult.hasPartialLoss,
                   !chunkResult.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    windowCounts.withLock { current in
                        current = RecordedAudioReplayStats(
                            processedWindows: current.processedWindows + 1,
                            skippedWindows: current.skippedWindows
                        )
                    }
                }
                return chunkResult
            },
            skipWindow: { error, start, end in
                guard BodhanDecodingPolicy.isTokenLimitError(error) else { return false }
                fputs("[muesli-native] Bodhan repeated itself at \(String(format: "%.1f", start))–\(String(format: "%.1f", end))s; skipping this window\n", stderr)
                windowCounts.withLock { current in
                    current = RecordedAudioReplayStats(
                        processedWindows: current.processedWindows + 1,
                        skippedWindows: current.skippedWindows + 1
                    )
                }
                await onSkippedWindow(start, end)
                return true
            },
            onPartialWindow: { start, end in
                fputs("[muesli-native] Bodhan returned partial transcript at \(String(format: "%.1f", start))–\(String(format: "%.1f", end))s; counting window as affected\n", stderr)
                windowCounts.withLock { current in
                    current = RecordedAudioReplayStats(
                        processedWindows: current.processedWindows + 1,
                        skippedWindows: current.skippedWindows + 1
                    )
                }
                await onSkippedWindow(start, end)
            },
            progress: progress
        )
        let stats = windowCounts.withLock { $0 }
        onReplayStats?(stats)
        if stats.skippedWindows > 0, result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw BodhanDecodingPolicy.tokenLimitError
        }
        analytics.finish(.success)
        return result
    }

    func transcribeMeetingChunk(
        at url: URL,
        backend: BackendOption,
        cohereLanguage: CohereTranscribeLanguage = CohereTranscribeLanguage.defaultLanguage,
        tinyASRPack: TinyASRPack = TinyASRPackCatalog.defaultPack,
        tinyASRLanguage: String? = nil,
        bodhanLanguage: BodhanLanguage = BodhanLanguage.defaultLanguage,
        bodhanOutputMode: BodhanOutputMode = .mixed,
        bodhanLanguagePrior: [String: Float]? = nil,
        onBodhanLIDScores: (@Sendable ([String: Float]) -> Void)? = nil,
        whisperLanguage: WhisperKitLanguage = WhisperKitLanguage.defaultLanguage,
        qwen3AsrLanguage: Qwen3AsrLanguage = .defaultLanguage,
        nemotronLanguage: Nemotron35Language? = nil,
        parakeetLanguage: ParakeetLanguage = ParakeetLanguage.defaultLanguage,
        appleSpeechLanguage: String = AppleSpeechLanguageOption.systemIdentifier
    ) async throws -> SpeechTranscriptionResult {
        // Meeting chunks stay raw for reconciliation and final full-context conversion.
        // They intentionally skip Qwen/custom-word post-processing.
        // Run VAD to skip silent chunks (prevents hallucinations)
        if let vadManager {
            do {
                let vadResults = try await vadManager.process(url)
                let hasSpeech = vadResults.contains { $0.probability > 0.5 }
                if !hasSpeech {
                    fputs("[muesli-native] VAD: chunk is silent, skipping transcription\n", stderr)
                    return SpeechTranscriptionResult(text: "", segments: [])
                }
            } catch {
                fputs("[muesli-native] VAD check failed, transcribing anyway: \(ContentPrivacy.shared.logDescription(error))\n", stderr)
            }
        }
        return cleanMeetingTranscript(try await route(
            url: url,
            backend: backend,
            cohereLanguage: cohereLanguage,
            tinyASRPack: tinyASRPack,
            tinyASRLanguage: tinyASRLanguage,
            bodhanLanguage: bodhanLanguage,
            bodhanOutputMode: bodhanOutputMode,
            bodhanLanguagePrior: bodhanLanguagePrior,
            onBodhanLIDScores: onBodhanLIDScores,
            whisperLanguage: whisperLanguage,
            qwen3AsrLanguage: qwen3AsrLanguage,
            parakeetLanguage: parakeetLanguage,
            appleSpeechLanguage: appleSpeechLanguage, nemotronPromptId: nemotronLanguage?.promptId ?? nemotron35Language.promptId,
            wordTiming: backend.backend == "cohere" || backend.backend == "tinyasr",
            convertChineseOutput: false
        ))
    }

    /// Shared bounded PCM diarization for imported/retained recordings and both
    /// meeting channels. Each invocation has independent speaker identities.
    func diarizeRecordedAudio(
        at url: URL,
        backend: BackendOption? = nil,
        progress: @escaping @Sendable (Double) async -> Void = { _ in }
    ) async throws -> [TimedSpeakerSegment] {
        try Task.checkCancellation()
        if backend == FluidCatalogModel.lite.option {
            return try await FluidCatalogRuntime.diarize(url, progress: progress)
        }
        guard let diarizerManager, diarizerManager.isAvailable else { throw DiarizerError.notInitialized }
        let session = RecordedAudioDiarizationSession(manager: diarizerManager)
        let reader = try DiarizationPCMWindowReader(url: url)
        var segments: [TimedSpeakerSegment] = []
        while let window = try reader.next() {
            segments.append(contentsOf: try session.process(window))
            await progress(window.fraction)
        }
        try Task.checkCancellation()
        return segments
    }

    func diarizeSystemAudio(at url: URL, backend: BackendOption? = nil) async throws -> [TimedSpeakerSegment]? {
        if backend == FluidCatalogModel.lite.option { return try await diarizeRecordedAudio(at: url, backend: backend) }
        guard let diarizerManager, diarizerManager.isAvailable else {
            fputs("[muesli-native] diarization not available, skipping\n", stderr)
            return nil
        }
        fputs("[muesli-native] running speaker diarization on system audio...\n", stderr)
        let result = try await diarizeRecordedAudio(at: url)
        let speakerCount = Set(result.map(\.speakerId)).count
        fputs("[muesli-native] diarization complete: \(result.count) segments, \(speakerCount) speakers\n", stderr)
        return result
    }

    func getVadManager() -> VadManager? {
        vadManager
    }

    func getDiarizerManager() -> DiarizerManager? {
        diarizerManager
    }

    func shutdown() async {
        for engine in Self.releasableEngines {
            _ = try? await withModelReservation(for: engine) { await shutdownEngine(engine) }
        }
        if #available(macOS 15, *) {
            await unloadGemma4LiteRTTranscriber()
        }
        if #available(macOS 15, *), let postProcessor = _qwen3PostProcessor as? Qwen3PostProcessor {
            await postProcessor.shutdown()
        }
    }

    /// Atomically swaps a verified dictation model update into place and unloads the
    /// active runtime under its model-use reservation so no concurrent `prepare` or
    /// transcription can observe a half-swapped directory.
    func commitDictationModelUpdate(
        _ release: DictationModelRelease,
        staging: URL,
        liveDirectory: URL
    ) async throws {
        try await withModelReservation(for: release.runtime.backendReservationKey) {
            try Task.checkCancellation()
            try await Task.detached(priority: .userInitiated) {
                try DictationModelInstallation.commit(release, staging: staging, liveDirectory: liveDirectory)
            }.value
            switch release.runtime {
            case .cohereMetal4:
                if #available(macOS 15, *) {
                    await cohereTranscriber.shutdown()
                }
            case .muesliProMetal4:
                if #available(macOS 15, *) {
                    await MuesliProASR.unload()
                    muesliProASRLoaded = false
                }
            }
        }
    }

    private func removeFillers(_ result: SpeechTranscriptionResult) -> SpeechTranscriptionResult {
        let filtered = FillerWordFilter.apply(result.text)
        return SpeechTranscriptionResult(text: filtered, segments: result.segments)
    }

    private func removeFillersWithLogging(_ result: SpeechTranscriptionResult) -> SpeechTranscriptionResult {
        let start = CFAbsoluteTimeGetCurrent()
        let filtered = removeFillers(result)
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
        if filtered.text != result.text {
            Qwen3PostProcessorLogging.logVerbose("FillerWordFilter applied in \(String(format: "%.1f", elapsedMs))ms -> \(filtered.text)")
        } else {
            Qwen3PostProcessorLogging.logVerbose("FillerWordFilter skipped effective changes (\(String(format: "%.1f", elapsedMs))ms)")
        }
        return filtered
    }

    private func cleanMeetingTranscript(_ result: SpeechTranscriptionResult) -> SpeechTranscriptionResult {
        FillerWordFilter.cleanMeetingWords(removeArtifacts(result))
    }

    private func removeArtifacts(_ result: SpeechTranscriptionResult, preservingLayout: Bool = false) -> SpeechTranscriptionResult {
        let filtered = preservingLayout
            ? TranscriptionEngineArtifactsFilter.applyPreservingLayout(result.text)
            : TranscriptionEngineArtifactsFilter.apply(result.text)
        let segments = filtered.isEmpty ? [] : TranscriptionEngineArtifactsFilter.apply(to: result.segments, preservingLayout: preservingLayout)
        return SpeechTranscriptionResult(text: filtered, segments: segments, hasPartialLoss: result.hasPartialLoss)
    }

    private func postProcessDictationIfNeeded(
        _ result: SpeechTranscriptionResult,
        backend: BackendOption,
        enabled: Bool,
        postProcessorSnapshot: PostProcessorSnapshot,
        appContext: String? = nil
    ) async -> SpeechTranscriptionResult? {
        guard enabled else {
            Qwen3PostProcessorLogging.logVerbose("Qwen3 post-processor disabled for dictation")
            return nil
        }
        guard !result.text.isEmpty else {
            Qwen3PostProcessorLogging.logVerbose("Post-processor skipped: empty transcript")
            return nil
        }
        guard postProcessorSnapshot.backend.isCompatible(with: backend, inputFormat: postProcessorSnapshot.inputFormat) else {
            Qwen3PostProcessorLogging.logVerbose("Cleanup skipped: incompatible transcription and cleanup models")
            return nil
        }
        let analytics = AnalyticsAttempt(.cleanup, model: .catalog(provider: postProcessorSnapshot.backend.backend, model: postProcessorSnapshot.modelId))
        var analyticsSucceeded = false
        defer { analytics.finish(Task.isCancelled ? .cancelled : (analyticsSucceeded ? .success : .failed)) }
        if postProcessorSnapshot.backend.isGemma4LiteRT {
            let cleaned = await postProcessDictationWithGemma4(
                result,
                backend: backend,
                postProcessorSnapshot: postProcessorSnapshot,
                appContext: appContext
            )
            analyticsSucceeded = cleaned != nil
            return cleaned
        }
        if postProcessorSnapshot.backend.llmBackend != nil {
            let cleaned = await postProcessDictationWithHostedBackend(
                result,
                backend: backend,
                postProcessorSnapshot: postProcessorSnapshot,
                appContext: appContext
            )
            analyticsSucceeded = cleaned != nil
            return cleaned
        }
        guard #available(macOS 15, *) else {
            Qwen3PostProcessorLogging.logVerbose("Qwen3 post-processor skipped: requires macOS 15+")
            return nil
        }

        do {
            // The explicit toggle means "always try cleanup" for dictation.
            // Trigger heuristics were removed; the only remaining heuristic here preserves deletion-cue empty output.
            Qwen3PostProcessorLogging.logVerbose("Qwen3 post-processor forced by toggle")
            let start = CFAbsoluteTimeGetCurrent()
            beginUse(of: SpeechModelRoles.localCleanupEngine)
            defer { endUse(of: SpeechModelRoles.localCleanupEngine) }
            let cleanup = try await qwen3PostProcessor.processResult(
                result.text,
                appContext: appContext,
                configuration: Qwen3PostProcessor.Configuration(
                    modelURL: postProcessorSnapshot.modelURL,
                    systemPrompt: postProcessorSnapshot.systemPrompt,
                    inputFormat: postProcessorSnapshot.inputFormat
                )
            )
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
            let processed = cleanup.text
            let trimmed = processed.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty,
               postProcessorSnapshot.inputFormat != .s1Mini,
               !Qwen3DeletionCueDetector.containsDeletionCue(result.text) {
                Qwen3PostProcessorLogging.logVerbose("Qwen3 post-processor returned empty output in \(String(format: "%.1f", elapsedMs))ms; falling back")
                TranscriptCleanupDebugLogger.append(
                    status: "fallback_empty_output",
                    cleanupBackend: postProcessorSnapshot.backend,
                    cleanupModel: postProcessorSnapshot.modelId,
                    asrBackend: backend.backend,
                    appContextText: appContext,
                    rawASRText: result.text,
                    rawCleanupOutputText: cleanup.rawOutput,
                    cleanupOutputText: trimmed,
                    elapsedMs: elapsedMs
                )
                return nil
            }
            Qwen3PostProcessorLogging.logVerbose("Qwen3 post-processor applied to \(backend.label) in \(String(format: "%.1f", elapsedMs))ms (chars=\(trimmed.count))")
            Qwen3PostProcessorLogging.logVerbose("Qwen3 post-processor final output: \(trimmed)")
            logPostProcPair(raw: result.text, processed: trimmed, model: postProcessorSnapshot.modelId, asr: backend.backend)
            TranscriptCleanupDebugLogger.append(
                status: cleanup.didFallback ? "fallback_original_transcript" : "applied",
                cleanupBackend: postProcessorSnapshot.backend,
                cleanupModel: postProcessorSnapshot.modelId,
                asrBackend: backend.backend,
                appContextText: appContext,
                rawASRText: result.text,
                rawCleanupOutputText: cleanup.rawOutput,
                cleanupOutputText: trimmed,
                elapsedMs: elapsedMs
            )
            analyticsSucceeded = true
            return SpeechTranscriptionResult(
                text: trimmed,
                // Original ASR segments describe pre-cleanup text. Keep them only for debug diagnostics.
                segments: Qwen3PostProcessorLogging.isVerboseEnabled && !trimmed.isEmpty ? result.segments : []
            )
        } catch {
            Qwen3PostProcessorLogging.logVerbose("Qwen3 post-processor failed, falling back: \(error)")
            TranscriptCleanupDebugLogger.append(
                status: "fallback_error",
                cleanupBackend: postProcessorSnapshot.backend,
                cleanupModel: postProcessorSnapshot.modelId,
                asrBackend: backend.backend,
                appContextText: appContext,
                rawASRText: result.text,
                errorDescription: String(describing: error)
            )
            return nil
        }
    }

    private func postProcessDictationWithGemma4(
        _ result: SpeechTranscriptionResult,
        backend: BackendOption,
        postProcessorSnapshot: PostProcessorSnapshot,
        appContext: String?
    ) async -> SpeechTranscriptionResult? {
        guard #available(macOS 15, *) else {
            Gemma4LiteRTLogging.log("Gemma cleanup skipped: requires macOS 15+")
            return nil
        }
        do {
            let model = Gemma4LiteRTModel.resolved(postProcessorSnapshot.modelId)
            let cleanup: (text: String, rawOutput: String, processingTime: Double, didFallback: Bool)
            if GemmaNativeAudioPolicy.isEnabled(for: model) {
                cleanup = try await nativeGemma(for: model).cleanTranscript(result.text,
                    systemPrompt: postProcessorSnapshot.systemPrompt, appContext: appContext, model: model, asrBackend: backend)
            } else {
                cleanup = try await gemma4LiteRTTranscriber.cleanTranscript(result.text,
                    systemPrompt: postProcessorSnapshot.systemPrompt, appContext: appContext, model: model, asrBackend: backend)
            }
            let elapsedMs = cleanup.processingTime * 1000
            let trimmed = cleanup.text.trimmingCharacters(in: .whitespacesAndNewlines)
            Qwen3PostProcessorLogging.logVerbose(
                "Gemma 4 post-processor applied to \(backend.label) in \(String(format: "%.1f", elapsedMs))ms " +
                    "(chars=\(trimmed.count))"
            )
            logPostProcPair(
                raw: result.text,
                processed: trimmed,
                model: postProcessorSnapshot.modelId,
                asr: backend.backend
            )
            TranscriptCleanupDebugLogger.append(
                status: cleanup.didFallback ? "fallback_original_transcript" : "applied",
                cleanupBackend: postProcessorSnapshot.backend,
                cleanupModel: postProcessorSnapshot.modelId,
                asrBackend: backend.backend,
                appContextText: appContext,
                rawASRText: result.text,
                rawCleanupOutputText: cleanup.rawOutput,
                cleanupOutputText: trimmed,
                elapsedMs: elapsedMs
            )
            return SpeechTranscriptionResult(
                text: trimmed,
                segments: Qwen3PostProcessorLogging.isVerboseEnabled && !trimmed.isEmpty ? result.segments : []
            )
        } catch {
            Gemma4LiteRTLogging.log("Gemma cleanup failed, falling back: \(error)")
            TranscriptCleanupDebugLogger.append(
                status: "fallback_error",
                cleanupBackend: postProcessorSnapshot.backend,
                cleanupModel: postProcessorSnapshot.modelId,
                asrBackend: backend.backend,
                appContextText: appContext,
                rawASRText: result.text,
                errorDescription: String(describing: error)
            )
            return nil
        }
    }

    private func postProcessDictationWithHostedBackend(
        _ result: SpeechTranscriptionResult,
        backend: BackendOption,
        postProcessorSnapshot: PostProcessorSnapshot,
        appContext: String?
    ) async -> SpeechTranscriptionResult? {
        do {
            let start = CFAbsoluteTimeGetCurrent()
            let cleanup = try await TranscriptCleanupClient.clean(
                text: result.text,
                systemPrompt: postProcessorSnapshot.systemPrompt,
                appContext: appContext,
                backend: postProcessorSnapshot.backend,
                config: postProcessorSnapshot.config
            )
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
            let trimmed = cleanup.cleanedOutput.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty, !Qwen3DeletionCueDetector.containsDeletionCue(result.text) {
                Qwen3PostProcessorLogging.logVerbose("\(postProcessorSnapshot.backend.label) post-processor returned empty output in \(String(format: "%.1f", elapsedMs))ms; falling back")
                TranscriptCleanupDebugLogger.append(
                    status: "fallback_empty_output",
                    cleanupBackend: postProcessorSnapshot.backend,
                    cleanupModel: cleanup.model,
                    asrBackend: backend.backend,
                    appContextText: appContext,
                    rawASRText: result.text,
                    rawCleanupOutputText: cleanup.rawOutput,
                    cleanupOutputText: trimmed,
                    elapsedMs: elapsedMs
                )
                return nil
            }
            Qwen3PostProcessorLogging.logVerbose("\(postProcessorSnapshot.backend.label) post-processor applied to \(backend.label) in \(String(format: "%.1f", elapsedMs))ms (chars=\(trimmed.count))")
            logPostProcPair(raw: result.text, processed: trimmed, model: cleanup.model, asr: backend.backend)
            TranscriptCleanupDebugLogger.append(
                status: "applied",
                cleanupBackend: postProcessorSnapshot.backend,
                cleanupModel: cleanup.model,
                asrBackend: backend.backend,
                appContextText: appContext,
                rawASRText: result.text,
                rawCleanupOutputText: cleanup.rawOutput,
                cleanupOutputText: trimmed,
                elapsedMs: elapsedMs
            )
            return SpeechTranscriptionResult(
                text: trimmed,
                segments: Qwen3PostProcessorLogging.isVerboseEnabled && !trimmed.isEmpty ? result.segments : []
            )
        } catch TranscriptCleanupError.rejectedOutput {
            Qwen3PostProcessorLogging.logVerbose("\(postProcessorSnapshot.backend.label) post-processor output rejected, falling back")
            TranscriptCleanupDebugLogger.append(
                status: "fallback_rejected_output",
                cleanupBackend: postProcessorSnapshot.backend,
                cleanupModel: postProcessorSnapshot.modelId,
                asrBackend: backend.backend,
                appContextText: appContext,
                rawASRText: result.text,
                errorDescription: TranscriptCleanupError.rejectedOutput.localizedDescription
            )
            return nil
        } catch {
            Qwen3PostProcessorLogging.logVerbose("\(postProcessorSnapshot.backend.label) post-processor failed, falling back: \(error)")
            TranscriptCleanupDebugLogger.append(
                status: "fallback_error",
                cleanupBackend: postProcessorSnapshot.backend,
                cleanupModel: postProcessorSnapshot.modelId,
                asrBackend: backend.backend,
                appContextText: appContext,
                rawASRText: result.text,
                errorDescription: String(describing: error)
            )
            return nil
        }
    }

    private func applyCustomWords(_ result: SpeechTranscriptionResult, customWords: [[String: Any]]) -> SpeechTranscriptionResult {
        guard !customWords.isEmpty, !result.text.isEmpty else { return result }
        let entries = customWords.compactMap { dict -> CustomWord? in
            guard let word = dict["word"] as? String else { return nil }
            let threshold = dict["matchingThreshold"] as? Double ?? 0.85
            var entry = CustomWord(word: word, replacement: dict["replacement"] as? String,
                                   matchingThreshold: threshold, aliases: dict["aliases"] as? [String] ?? [],
                                   kind: (dict["kind"] as? String).flatMap(CustomWord.Kind.init(rawValue:)))
            entry.isEnabled = (dict["is_enabled"] as? Bool) ?? (dict["enabled"] as? Bool) ?? true
            return entry
        }
        guard !entries.isEmpty else { return result }
        let correctedText = CustomWordMatcher.apply(text: result.text, customWords: entries)
        return SpeechTranscriptionResult(text: correctedText, segments: result.segments)
    }

    static func chineseOutputLanguage(
        backend: BackendOption, whisper: WhisperKitLanguage, qwen: Qwen3AsrLanguage,
        cohere: CohereTranscribeLanguage, nemotron: Nemotron35Language
    ) -> String? {
        switch backend.backend {
        case "whisper": return backend.supportsWhisperLanguageSelection ? whisper.rawValue : nil
        case "qwen": return qwen.rawValue
        case "cohere": return cohere.rawValue
        case "nemotron35": return nemotron.rawValue
        default: return nil // Apple Speech's native zh-TW output must never be converted.
        }
    }

    private func route(
        url: URL,
        backend: BackendOption,
        canaryPair: String = "en-en",
        cohereLanguage: CohereTranscribeLanguage,
        tinyASRPack: TinyASRPack = TinyASRPackCatalog.defaultPack,
        tinyASRLanguage: String? = nil,
        tinyASRCustomWords: [CustomWord] = [],
        bodhanLanguage: BodhanLanguage,
        bodhanOutputMode: BodhanOutputMode,
        bodhanLanguagePrior: [String: Float]? = nil,
        onBodhanLIDScores: (@Sendable ([String: Float]) -> Void)? = nil,
        whisperLanguage: WhisperKitLanguage,
        qwen3AsrLanguage: Qwen3AsrLanguage,
        parakeetLanguage: ParakeetLanguage,
        appleSpeechLanguage: String,
        nemotronPromptId: Int32? = nil,
        wordTiming: Bool = false,
        convertChineseOutput: Bool = true,
        permitHeld: Bool = false
    ) async throws -> SpeechTranscriptionResult {
        let infer = {
            self.activeBackend = backend.backend
            switch backend.backend {
            case "bodhan", "apple-speech", "nemotron35", "cohere", "gemma4-litert":
                break // These file adapters prepare within their inference owner.
            default:
                try await self.prepareASR(backend: backend, appleSpeechLanguage: appleSpeechLanguage, tinyASRPack: tinyASRPack)
            }
            try Task.checkCancellation()
            #if DEBUG
            if let infer = self.testingASRInference { return try await infer(backend, url) }
            #endif
            return try await self.routePrepared(url: url, backend: backend, canaryPair: canaryPair, cohereLanguage: cohereLanguage,
                tinyASRPack: tinyASRPack, tinyASRLanguage: tinyASRLanguage, tinyASRCustomWords: tinyASRCustomWords,
                bodhanLanguage: bodhanLanguage, bodhanOutputMode: bodhanOutputMode,
                bodhanLanguagePrior: bodhanLanguagePrior, onBodhanLIDScores: onBodhanLIDScores,
                whisperLanguage: whisperLanguage, qwen3AsrLanguage: qwen3AsrLanguage,
                parakeetLanguage: parakeetLanguage, appleSpeechLanguage: appleSpeechLanguage,
                nemotronPromptId: nemotronPromptId, wordTiming: wordTiming, convertChineseOutput: convertChineseOutput)
        }
        if speechModelRoles == nil { await releaseOtherExclusiveASRModels(before: backend) }
        beginUse(of: backend.speechEngine)
        defer { endUse(of: backend.speechEngine) }
        return try await withModelReservation(for: backend.backend, infer)
    }

    private func routePrepared(
        url: URL,
        backend: BackendOption,
        canaryPair: String = "en-en",
        cohereLanguage: CohereTranscribeLanguage,
        tinyASRPack: TinyASRPack = TinyASRPackCatalog.defaultPack,
        tinyASRLanguage: String? = nil,
        tinyASRCustomWords: [CustomWord] = [],
        bodhanLanguage: BodhanLanguage,
        bodhanOutputMode: BodhanOutputMode,
        bodhanLanguagePrior: [String: Float]? = nil,
        onBodhanLIDScores: (@Sendable ([String: Float]) -> Void)? = nil,
        whisperLanguage: WhisperKitLanguage,
        qwen3AsrLanguage: Qwen3AsrLanguage,
        parakeetLanguage: ParakeetLanguage,
        appleSpeechLanguage: String,
        nemotronPromptId: Int32? = nil,
        wordTiming: Bool = false,
        convertChineseOutput: Bool = true
    ) async throws -> SpeechTranscriptionResult {
        if let entry = FluidCatalogModel(rawValue: backend.model) {
            guard #available(macOS 15, *), let runtime = fluidCatalogRuntime, runtime.entry == entry else { throw CocoaError(.featureUnsupported) }
            return try await runtime.decode(url, canaryPair)
        }
        switch backend.backend {
        case "whisper":
            try await whisperTranscriber.loadModel(modelName: backend.model)
            let language = backend.supportsWhisperLanguageSelection
                ? whisperLanguage
                : WhisperKitLanguage.defaultLanguage
            return try await transcribeWithWhisperKit(url: url, language: language, expectedModel: backend.model, wordTiming: wordTiming)
        case "muesli-pro-asr":
            guard let entry = MuesliProASRModel(rawValue: backend.model) else {
                throw CocoaError(.featureUnsupported)
            }
            muesliProASRLoaded = true
            let text = try await MuesliProASR.transcribe(url: url, model: entry, cleanup: false)
            return SpeechTranscriptionResult(text: text, segments: [])
        case "nemotron35":
            return try await transcribeWithNemotron35(url: url, promptId: nemotronPromptId)
        case "parakeet-unified":
            return try await transcribeWithParakeetUnified(url: url)
        case "qwen":
            return try await transcribeWithQwen3(url: url, language: qwen3AsrLanguage)
        case "tinyasr":
            return try await tinyASR.transcribe(
                url: url, pack: tinyASRPack, language: tinyASRLanguage,
                customWords: tinyASRCustomWords, wordTiming: wordTiming
            )
        case "medasr":
            let result = try await medASRTranscriber.transcribe(wavURL: url)
            return SpeechTranscriptionResult(text: result.text, segments: [])
        case "cohere":
            return try await transcribeWithCohere(
                url: url,
                model: CohereTranscribeModel.resolved(backend.model),
                language: cohereLanguage,
                wordTiming: wordTiming,
                convertChineseOutput: convertChineseOutput
            )
        case "bodhan":
            return try await transcribeWithBodhan(
                url: url,
                modelID: backend.model,
                language: bodhanLanguage,
                outputMode: bodhanOutputMode,
                languagePrior: bodhanLanguagePrior,
                onLIDScores: onBodhanLIDScores
            )
        case "sensevoice":
            return try await transcribeWithSenseVoice(url: url)
        case "gemma4-litert":
            return try await transcribeWithGemma4LiteRT(url: url, model: Gemma4LiteRTModel.resolved(backend.model))
        case "apple-speech":
            if #available(macOS 26.0, *) {
                return try await transcribeWithAppleSpeech(
                    url: url,
                    languageIdentifier: appleSpeechLanguage, wordTiming: wordTiming
                )
            }
            throw AppleSpeechAnalyzerError.unavailable
        default:
            return try await transcribeWithFluidAudio(url: url, language: parakeetLanguage, expectedModelID: backend.model, wordTiming: wordTiming)
        }
    }

    // MARK: - FluidAudio (Parakeet on ANE)

    private func transcribeWithFluidAudio(url: URL, language: ParakeetLanguage, expectedModelID: String, wordTiming: Bool = false) async throws -> SpeechTranscriptionResult {
        fputs("[muesli-native] transcribing with FluidAudio: \(url.lastPathComponent)\n", stderr)
        let result = try await fluidTranscriber.transcribe(wavURL: url, language: language.isoCode, expectedModelID: expectedModelID)
        fputs("[muesli-native] FluidAudio result: \(result.text.count) characters (took \(String(format: "%.3f", result.processingTime))s)\n", stderr)
        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let segments = (result.tokenTimings ?? []).map { timing in
            SpeechSegment(start: timing.startTime, end: timing.endTime, text: timing.token)
        }
        let words = wordTiming ? FluidAudioTranscriber.captureWords(result.tokenTimings ?? []) : nil
        let captureSegments = text.isEmpty ? [] : [SpeechSegment(start: words?.first?.start ?? 0,
            end: words?.last?.end ?? result.duration, text: text)]
        return SpeechTranscriptionResult(text: text,
            segments: wordTiming ? captureSegments : (segments.isEmpty ? captureSegments : segments), words: words)
    }

    // MARK: - Parakeet Unified (FastConformer-RNNT offline batch)

    private func transcribeWithParakeetUnified(url: URL) async throws -> SpeechTranscriptionResult {
        fputs("[muesli-native] transcribing with Parakeet Unified: \(url.lastPathComponent)\n", stderr)
        let result = try await parakeetUnifiedTranscriber.transcribe(wavURL: url)
        fputs("[muesli-native] Parakeet Unified result: \(result.text.count) characters (took \(String(format: "%.3f", result.processingTime))s)\n", stderr)
        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return SpeechTranscriptionResult(
            text: text,
            segments: text.isEmpty ? [] : [SpeechSegment(start: 0, end: 0, text: text)]
        )
    }

    // MARK: - WhisperKit (Whisper on ANE/GPU via CoreML)

    private func transcribeWithWhisperKit(
        url: URL,
        language: WhisperKitLanguage,
        expectedModel: String,
        wordTiming: Bool = false
    ) async throws -> SpeechTranscriptionResult {
        fputs("[muesli-native] transcribing with WhisperKit: \(url.lastPathComponent)\n", stderr)
        let result = try await whisperTranscriber.transcribe(wavURL: url, language: language, expectedModel: expectedModel, wordTimestamps: wordTiming)
        fputs("[muesli-native] WhisperKit result: \(result.text.count) characters (took \(String(format: "%.3f", result.processingTime))s)\n", stderr)
        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return SpeechTranscriptionResult(
            text: text,
            segments: wordTiming ? result.segments : (text.isEmpty ? [] : [SpeechSegment(start: 0, end: 0, text: text)]),
            words: result.words
        )
    }

    // MARK: - Qwen3 ASR (Autoregressive CoreML on ANE)

    private func transcribeWithQwen3(url: URL, language: Qwen3AsrLanguage) async throws -> SpeechTranscriptionResult {
        if #available(macOS 15, *) {
            fputs("[muesli-native] transcribing with Qwen3 ASR: \(url.lastPathComponent)\n", stderr)
            let result = try await qwen3Transcriber.transcribe(wavURL: url, language: language.pinnedCode)
            fputs("[muesli-native] Qwen3 ASR result: \(result.text.count) characters (took \(String(format: "%.3f", result.processingTime))s)\n", stderr)
            let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return SpeechTranscriptionResult(
                text: text,
                segments: text.isEmpty ? [] : [SpeechSegment(start: 0, end: 0, text: text)]
            )
        } else {
            throw NSError(domain: "Muesli", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Qwen3 ASR requires macOS 15 or later.",
            ])
        }
    }

    func unloadTinyASR() async {
        _ = try? await withModelReservation(for: "tinyasr") {
            await self.tinyASR.shutdown()
        }
    }

    private static func customWordsFromDictionaries(_ entries: [[String: Any]]) -> [CustomWord] {
        entries.compactMap { dict -> CustomWord? in
            guard let word = dict["word"] as? String else { return nil }
            let enabled = (dict["enabled"] as? Bool) ?? (dict["is_enabled"] as? Bool) ?? true
            let kindRaw = (dict["kind"] as? String) ?? "vocabulary"
            let kind = CustomWord.Kind(rawValue: kindRaw) ?? .vocabulary
            var entry = CustomWord(word: word, replacement: dict["replacement"] as? String, kind: kind)
            entry.isEnabled = enabled
            return entry
        }
    }

    func unloadMedASRTranscriber() async {
        await medASRTranscriber.shutdown()
    }

    // MARK: - SenseVoiceSmall (FunASR via FluidAudio/CoreML)

    private func transcribeWithSenseVoice(url: URL) async throws -> SpeechTranscriptionResult {
        fputs("[muesli-native] transcribing with SenseVoice: \(url.lastPathComponent)\n", stderr)
        let result = try await senseVoiceTranscriber.transcribe(wavURL: url)
        fputs("[muesli-native] SenseVoice result: \(result.text.count) characters (took \(String(format: "%.3f", result.processingTime))s)\n", stderr)
        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return SpeechTranscriptionResult(
            text: text,
            // FluidAudio's SenseVoice API returns plain text only, so timestamped segments are not available here.
            segments: text.isEmpty ? [] : [SpeechSegment(start: 0, end: 0, text: text)]
        )
    }

    // MARK: - Gemma 4 (LiteRT-LM multimodal)

    private func transcribeWithGemma4LiteRT(
        url: URL,
        model: Gemma4LiteRTModel
    ) async throws -> SpeechTranscriptionResult {
        if #available(macOS 15, *) {
            Gemma4LiteRTLogging.log("transcribing \(url.lastPathComponent)")
            let result: (text: String, processingTime: Double)
            if GemmaNativeAudioPolicy.isEnabled(for: model) {
                let native = try await nativeGemma(for: model).transcribe(wavURL: url, model: model)
                result = (native.text, native.processingTime)
            } else {
                result = try await gemma4LiteRTTranscriber.transcribe(wavURL: url, model: model)
            }
            Gemma4LiteRTLogging.log("result chars=\(result.text.count), processingTime=\(String(format: "%.3f", result.processingTime))s")
            let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return SpeechTranscriptionResult(
                text: text,
                segments: text.isEmpty ? [] : [SpeechSegment(start: 0, end: 0, text: text)]
            )
        } else {
            throw NSError(domain: "MuesliTranscriptionRuntime", code: 7, userInfo: [
                NSLocalizedDescriptionKey: "\(model.label) requires macOS 15 or later.",
            ])
        }
    }

    // MARK: - Cohere Transcribe 2 (Swift MLX)

    private func transcribeWithCohere(
        url: URL,
        model: CohereTranscribeModel,
        language: CohereTranscribeLanguage,
        wordTiming: Bool,
        convertChineseOutput: Bool = true
    ) async throws -> SpeechTranscriptionResult {
        if #available(macOS 15, *) {
            let t0 = ProcessInfo.processInfo.systemUptime
            fputs("[muesli-native] transcribing with \(model.option.label): \(url.lastPathComponent)\n", stderr)
            let result = try await cohereTranscriber.transcribe(
                wavURL: url,
                model: model,
                language: language,
                mode: .clean,
                wordTiming: wordTiming,
                convertChineseOutput: convertChineseOutput
            )
            let dt = ProcessInfo.processInfo.systemUptime - t0
            fputs("[muesli-native] \(model.option.label) result: \(result.text.count) characters (took \(String(format: "%.3f", dt))s)\n", stderr)
            return result
        } else {
            throw NSError(domain: "Muesli", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Cohere Transcribe 2 requires macOS 15 or later.",
            ])
        }
    }

    // MARK: - Bodhan Core/Flex (CoreML encoder, CoreML or MLX decoder)

    private func transcribeWithBodhan(
        url: URL,
        modelID: String,
        language: BodhanLanguage,
        outputMode: BodhanOutputMode,
        languagePrior: [String: Float]? = nil,
        onLIDScores: (@Sendable ([String: Float]) -> Void)? = nil
    ) async throws -> SpeechTranscriptionResult {
        if #available(macOS 15, *) {
            BodhanLogging.logVerbose("transcribing with Bodhan (\(language.rawValue)): \(url.lastPathComponent)")
            let result = try await bodhanTranscriber.transcribe(
                wavURL: url,
                modelID: modelID,
                language: language,
                outputMode: outputMode,
                languagePrior: languagePrior,
                onLIDScores: onLIDScores
            )
            BodhanLogging.logVerbose("Bodhan result chars=\(result.text.count), processingTime=\(String(format: "%.3f", result.processingTime))s")
            let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let canMeasureSwitches = outputMode.supportsWordsBeforeCodeSwitch(modelID: modelID)
            let measurement = BodhanWBCSMeasurement(
                languageSamples: result.languageSamples,
                runLengths: canMeasureSwitches ? WordsBeforeCodeSwitch.bodhanMixedRunLengths(in: text) : nil
            )
            return SpeechTranscriptionResult(
                text: text,
                segments: text.isEmpty ? [] : [SpeechSegment(start: 0, end: 0, text: text)],
                bodhanMeasurement: measurement,
                hasPartialLoss: result.hadPartialLoss
            )
        } else {
            throw NSError(domain: "Muesli", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Bodhan requires macOS 15 or later.",
            ])
        }
    }

    // MARK: - Nemotron 3.5 Streaming (RNNT CoreML on ANE)

    private func transcribeWithNemotron35(url: URL, promptId: Int32? = nil) async throws -> SpeechTranscriptionResult {
        if #available(macOS 15, *) {
            fputs("[muesli-native] transcribing with Nemotron 3.5: \(url.lastPathComponent)\n", stderr)
            let transcriber = nemotron35Transcriber
            let result = try await transcriber.transcribe(wavURL: url, promptId: promptId ?? nemotron35Language.promptId)
            fputs("[muesli-native] Nemotron 3.5 result: \(result.text.count) characters (took \(String(format: "%.3f", result.processingTime))s)\n", stderr)
            let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return SpeechTranscriptionResult(
                text: text,
                segments: text.isEmpty ? [] : [SpeechSegment(start: 0, end: 0, text: text)]
            )
        } else {
            throw NSError(domain: "Muesli", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Nemotron 3.5 requires macOS 15 or later.",
            ])
        }
    }

}

extension TranscriptionCoordinator {
    typealias CaptureInference = @Sendable (URL, BackendOption, AppConfig) async throws -> SpeechTranscriptionResult

    func transcribeFeedbackCapture(at url: URL, preferred: BackendOption?, config: AppConfig,
                                  installed: [BackendOption]? = nil,
                                  inference: CaptureInference? = nil) async throws -> FeedbackCaptureTranscript {
        var available = installed ?? BackendOption.all.filter { $0.backend != "apple-speech" && $0.isDownloaded }
        if installed == nil, #available(macOS 26, *),
           await appleSpeechTranscriber.hasInstalledAssets(requestedLocale:
                AppleSpeechLanguageOption.requestedLocale(for: config.resolvedAppleSpeechLanguage)) {
            available.append(.appleSpeechAnalyzer)
        }
        guard let backend = BackendOption.feedbackCaptureBackend(preferred: preferred, installed: available) else {
            return .unavailable("no on-device speech model installed")
        }
        return try await ManagedASRModelDownloader.$localOnly.withValue(true) {
            let measuredBackend = ["fluidaudio", "whisper", "apple-speech"].contains(backend.backend)
            let reader = try RecordingAudioWindowReader(url: url, seconds: 8,
                overlapSeconds: 0, quietCuts: true, minimumSeconds: 0.3)
            defer { reader.close() }
            var transcript = FeedbackCaptureTranscript(source: backend.backend, model: backend.model,
                text: "", words: [], segments: [], estimated: false)
            var captureDetector: CaptureSpeechDetector?
            while let window = try reader.next() {
                var decoded: SpeechTranscriptionResult?
                while decoded == nil {
                    try Task.checkCancellation()
                    if await foregroundActivity() { try await Task.sleep(for: .milliseconds(50)); continue }
                    if backend.backend == "cohere" {
                        let detector: CaptureSpeechDetector
                        if let captureDetector {
                            detector = captureDetector
                        } else {
                            detector = try await captureSpeechDetectorFactory()
                            captureDetector = detector
                        }
                        guard try await detector(window.url) else {
                            decoded = SpeechTranscriptionResult(text: "", segments: [])
                            continue
                        }
                    }
                    let gemmaModel = backend.backend == "gemma4-litert"
                        ? Gemma4LiteRTModel.resolved(backend.model)
                        : nil
                    if let gemmaModel, GemmaNativeAudioPolicy.isEnabled(for: gemmaModel) {
                        let text = try await NativeFileTranscriber.transcribeGemmaWindow(wavURL: window.url) { candidateURL in
                            while true {
                                try Task.checkCancellation()
                                if await self.foregroundActivity() {
                                    try await Task.sleep(for: .milliseconds(50))
                                    continue
                                }
                                let result: SpeechTranscriptionResult? = try await self.inferenceGate.withPermit(background: true) {
                                    if await self.foregroundActivity() { return nil }
                                    return try await FeedbackCaptureTranscriptionJob.withActiveWork {
                                        if let inference { return try await inference(candidateURL, backend, config) }
                                        // Reassert identity after every yield; another flow may have loaded a different model.
                                        try await self.preloadRequired(backend: backend, includeMeetingHelpers: false,
                                            appleSpeechLanguage: config.resolvedAppleSpeechLanguage, permitHeld: true)
                                        try Task.checkCancellation()
                                        if await self.foregroundActivity() { return nil }
                                        guard #available(macOS 15, *) else {
                                            throw NSError(domain: "Muesli", code: 1, userInfo: [
                                                NSLocalizedDescriptionKey: "Gemma audio requires macOS 15 or later.",
                                            ])
                                        }
                                        let result = try await Gemma4LiteRTTranscriber.shared.transcribe(
                                            wavURL: candidateURL, model: gemmaModel)
                                        return SpeechTranscriptionResult(text: result.text, segments: [])
                                    }
                                }
                                if let result { return result.text }
                            }
                        }
                        decoded = SpeechTranscriptionResult(text: text, segments: [])
                    } else {
                        decoded = try await inferenceGate.withPermit(background: true) {
                            if await self.foregroundActivity() { return nil }
                            return try await FeedbackCaptureTranscriptionJob.withActiveWork {
                                if let inference { return try await inference(window.url, backend, config) }
                                // Reassert identity after every yield; another flow may have loaded a different model.
                                let feedbackPack = TinyASRBackend.resolvedInstalledPack(preferred: config.resolvedTinyASRPack)
                                let feedbackLang = feedbackPack.id == config.resolvedTinyASRPack.id ? config.resolvedTinyASRLanguage : nil
                                try await self.preloadRequired(backend: backend, includeMeetingHelpers: false,
                                    appleSpeechLanguage: config.resolvedAppleSpeechLanguage,
                                    tinyASRPack: feedbackPack, permitHeld: true)
                                try Task.checkCancellation()
                                if await self.foregroundActivity() { return nil }
                                return try await self.route(url: window.url, backend: backend, canaryPair: config.canaryPair,
                                    cohereLanguage: config.resolvedCohereLanguage,
                                    tinyASRPack: feedbackPack, tinyASRLanguage: feedbackLang,
                                    bodhanLanguage: config.resolvedBodhanLanguage,
                                    bodhanOutputMode: config.resolvedBodhanOutputMode, whisperLanguage: config.resolvedWhisperLanguage,
                                    qwen3AsrLanguage: config.resolvedQwen3AsrLanguage, parakeetLanguage: config.resolvedParakeetLanguage,
                                    appleSpeechLanguage: config.resolvedAppleSpeechLanguage,
                                    nemotronPromptId: config.resolvedNemotron35Language.promptId, wordTiming: true, permitHeld: true)
                            }
                        }
                    }
                }
                try Task.checkCancellation()
                guard let decoded else { continue }
                let text = decoded.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                let t0 = Int64((window.start * 1000).rounded()), t1 = Int64((window.end * 1000).rounded())
                func spans(_ values: [SpeechSegment]) -> [FeedbackCaptureTranscript.Span] {
                    values.map {
                        let start = min(t1, t0 + Int64((min(window.end - window.start, max(0, $0.start)) * 1000).rounded()))
                        let end = min(t1, max(start, t0 + Int64((min(window.end - window.start, max(0, $0.end)) * 1000).rounded())))
                        return .init(t0: start, t1: end, text: $0.text)
                    }
                }
                let measured = decoded.words?.filter {
                    $0.start.isFinite && $0.end.isFinite && $0.end > $0.start && !$0.text.isEmpty
                } ?? []
                let measuredText = measured.map(\.text).joined().filter { !$0.isWhitespace }
                let hasTiming = measuredBackend && !measured.isEmpty && measured.count == decoded.words?.count
                    && measuredText == text.filter({ !$0.isWhitespace })
                let words = hasTiming ? spans(measured) : FeedbackCaptureTranscript.estimatedWords(text, t0: t0, t1: t1)
                if !hasTiming { transcript.estimated = true }
                transcript.words += words
                let segments = spans(decoded.segments.filter { $0.start.isFinite && $0.end.isFinite && $0.end > $0.start })
                transcript.segments += segments.isEmpty ? [.init(t0: t0, t1: t1, text: text)] : segments
                transcript.text += (transcript.text.isEmpty ? "" : " ") + text
                await Task.yield()
            }
            return transcript.text.isEmpty ? .unavailable("no speech recognized", source: backend.backend, model: backend.model) : transcript
        }
    }
}

extension CustomWord {
    var runtimeDictionary: [String: Any] {
        var entry: [String: Any] = ["word": word, "kind": kind.rawValue, "aliases": aliases, "is_enabled": isEnabled]
        entry["matchingThreshold"] = matchingThreshold
        entry["replacement"] = replacement
        return entry
    }
}
