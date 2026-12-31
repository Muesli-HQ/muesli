import FluidAudio
import Foundation
import MuesliCore

/// Native Swift transcription backend for FunASR's SenseVoiceSmall via FluidAudio.
actor SenseVoiceTranscriber {
    typealias ModelLoader = @Sendable (
        Bool, ((Double, String?) -> Void)?, ModelDownloadProgressHandler?
    ) async throws -> SenseVoiceManager

    private let modelLoader: ModelLoader
    private var manager: SenseVoiceManager?
    private var hasCompletedWarmup = false
    private var loadGeneration: UInt64 = 0
    private var decodeBusy = false
    private var decodeWaiters: [CheckedContinuation<Void, Never>] = []
    private static let precision: SenseVoiceEncoderPrecision = .int8

    init(modelLoader: ModelLoader? = nil) {
        self.modelLoader = modelLoader ?? { allowDownload, progress, progressSnapshot in
            let plan = ManagedASRModelPlans.senseVoice()
            return try await ManagedASRModelDownloader.loadValidated(
                plan,
                allowDownload: allowDownload,
                progress: progress,
                progressSnapshot: progressSnapshot
            ) { modelDirectory in
                let preparing = ModelDownloadProgress.preparing(
                    modelID: plan.modelID,
                    message: "Loading SenseVoice into Core ML..."
                )
                progressSnapshot?(preparing)
                progress?(0.95, "Loading SenseVoice...")
                let models = try SenseVoiceModels.load(from: modelDirectory, precision: Self.precision)
                var vocabulary = models.vocabulary
                for (id, piece) in models.vocabulary {
                    vocabulary[id] = Self.decoderPiece(id: id, piece: piece)
                }
                return SenseVoiceManager(models: SenseVoiceModels(preprocessor: models.preprocessor,
                    encoder: models.encoder, vocabulary: vocabulary))
            }
        }
    }

    enum TranscriberError: Error, LocalizedError {
        case notLoaded

        var errorDescription: String? {
            switch self {
            case .notLoaded:
                return "SenseVoice models not loaded. Call loadModels() first."
            }
        }
    }

    /// Downloads models if needed and initializes the SenseVoice manager.
    func loadModels(
        allowDownload: Bool = true,
        progress: ((Double, String?) -> Void)? = nil,
        progressSnapshot: ModelDownloadProgressHandler? = nil
    ) async throws {
        await acquireDecode()
        defer { releaseDecode() }
        try await loadModelsLocked(
            allowDownload: allowDownload,
            progress: progress,
            progressSnapshot: progressSnapshot
        )
    }

    private func loadModelsLocked(
        allowDownload: Bool,
        progress: ((Double, String?) -> Void)?,
        progressSnapshot: ModelDownloadProgressHandler?
    ) async throws {
        try Task.checkCancellation()
        if manager != nil { return }
        let generation = loadGeneration
        fputs("[sensevoice] downloading/loading models allow_download=\(allowDownload)...\n", stderr)
        let plan = ManagedASRModelPlans.senseVoice()
        let loadedManager = try await modelLoader(allowDownload, progress, progressSnapshot)
        try Task.checkCancellation()
        guard generation == loadGeneration else { throw CancellationError() }
        let preparing = ModelDownloadProgress.preparing(
            modelID: plan.modelID,
            message: "Loading SenseVoice into Core ML..."
        )
        self.manager = loadedManager
        await warmupIfNeeded(progress: progress, progressSnapshot: progressSnapshot)
        try Task.checkCancellation()
        guard generation == loadGeneration else { throw CancellationError() }
        progress?(1.0, nil)
        progressSnapshot?(preparing.replacing(phase: .ready, message: "Model ready"))
        fputs("[sensevoice] models ready\n", stderr)
    }

    func transcribe(wavURL: URL) async throws -> (text: String, processingTime: Double) {
        await acquireDecode()
        defer { releaseDecode() }
        try Task.checkCancellation()
        guard let manager else { throw TranscriberError.notLoaded }
        let start = CFAbsoluteTimeGetCurrent()
        let text = try await manager.transcribe(audioURL: wavURL)
        try Task.checkCancellation()
        let processingTime = CFAbsoluteTimeGetCurrent() - start
        return (Self.restoreLiteralText(text), processingTime)
    }

    /// Matches SenseVoicePreprocessor.mlmodelc's RangeDims lower bound ([3200, 480000] = 200 ms at 16 kHz).
    static let minimumPreviewSamples = 3_200

    static func previewInputSamples(for samples: [Float]) -> [Float] {
        guard !samples.isEmpty, samples.count < minimumPreviewSamples else { return samples }
        return samples + [Float](repeating: 0, count: minimumPreviewSamples - samples.count)
    }

    func transcribePreview(samples: [Float]) async throws -> String {
        await acquireDecode()
        defer { releaseDecode() }
        try Task.checkCancellation()
        try await loadModelsLocked(allowDownload: false, progress: nil, progressSnapshot: nil)
        try Task.checkCancellation()
        guard let manager else { throw TranscriberError.notLoaded }
        guard !samples.isEmpty else { return "" }
        let text = try await manager.transcribe(audio: Self.previewInputSamples(for: samples))
        try Task.checkCancellation()
        return Self.restoreLiteralText(text)
    }

    // FluidAudio removes pipe tags after joining pieces. Protect ordinary pieces
    // during that pass so a literal tag can span any number of speech tokens.
    static func decoderPiece(id: Int, piece: String) -> String {
        if (0...2).contains(id) || (24884...25054).contains(id) { return "" }
        return piece.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
    }

    static func restoreLiteralText(_ text: String) -> String {
        text.replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&amp;", with: "&")
    }

    func shutdown() async {
        loadGeneration &+= 1
        await acquireDecode()
        defer { releaseDecode() }
        manager = nil
        hasCompletedWarmup = false
    }

    private func acquireDecode() async {
        if !decodeBusy { decodeBusy = true; return }
        await withCheckedContinuation { decodeWaiters.append($0) }
    }

    private func releaseDecode() {
        if decodeWaiters.isEmpty { decodeBusy = false }
        else { decodeWaiters.removeFirst().resume() }
    }

    static let cacheRelativePath = "Library/Application Support/FluidAudio/Models/sensevoice-small-coreml"
    static let downloadedModelSizeLabel = "~240 MB"

    static func cacheDirectory(fileManager: FileManager = .default) -> URL {
        ManagedASRModelPlans.senseVoice(
            modelsRoot: ManagedASRModelPlans.fluidAudioModelsRoot(fileManager: fileManager)
        ).cacheDirectory
    }

    static func isModelDownloaded(fileManager: FileManager = .default) -> Bool {
        ManagedASRModelPlans.senseVoice(
            modelsRoot: ManagedASRModelPlans.fluidAudioModelsRoot(fileManager: fileManager)
        ).isAvailableLocally(fileManager: fileManager)
    }

    static func deleteModelFiles(fileManager: FileManager = .default) {
        try? ManagedASRModelPlans.senseVoice(
            modelsRoot: ManagedASRModelPlans.fluidAudioModelsRoot(fileManager: fileManager)
        ).delete(fileManager: fileManager)
    }

    private func warmupIfNeeded(
        progress: ((Double, String?) -> Void)?,
        progressSnapshot: ModelDownloadProgressHandler?
    ) async {
        guard !hasCompletedWarmup, let manager else { return }

        let warming = ModelDownloadProgress.preparing(
            modelID: ManagedASRModelPlans.senseVoice().modelID,
            message: "Warming up SenseVoice..."
        )
        progress?(0.98, warming.message)
        progressSnapshot?(warming)
        fputs("[sensevoice] warmup: running silent audio for CoreML compilation...\n", stderr)
        do {
            let silence = [Float](repeating: 0, count: 16_000)
            _ = try await manager.transcribe(audio: silence)
            hasCompletedWarmup = true
            fputs("[sensevoice] warmup complete\n", stderr)
        } catch {
            fputs("[sensevoice] warmup failed: \(error)\n", stderr)
        }
    }
}
