import AVFoundation
import CoreML
import FluidAudio
import Foundation
import MuesliCore

/// Native Swift transcription backend for Parakeet Unified 0.6B
/// (FastConformer-RNNT) using FluidAudio's offline batch `UnifiedAsrManager`.
/// English-focused, lower-WER successor to Parakeet TDT v3.
actor ParakeetUnifiedTranscriber {
    typealias ModelLoader = @Sendable (
        ManagedASRModelPlan, Bool, ((Double, String?) -> Void)?, ModelDownloadProgressHandler?
    ) async throws -> UnifiedAsrManager
    typealias WarmupRunner = @Sendable (UnifiedAsrManager) async throws -> Void

    private let modelLoader: ModelLoader
    private let warmupRunner: WarmupRunner
    private var asrManager: UnifiedAsrManager?
    private var loadedPlan: ManagedASRModelPlan?
    private var loadGeneration: UInt64 = 0
    private(set) var hasCompletedWarmup = false
    // Actors can reenter at model awaits. Keep previews, final transcription,
    // loading and unloading on one permit, as in FluidAudioTranscriber.
    private var decodeBusy = false
    private var decodeWaiters: [CheckedContinuation<Void, Never>] = []

    init(
        cpuOnly: Bool = false,
        modelLoader: ModelLoader? = nil,
        warmupRunner: WarmupRunner? = nil
    ) {
        self.modelLoader = modelLoader ?? { plan, localOnly, progress, progressSnapshot in
        return try await ManagedASRModelDownloader.loadValidated(
            plan,
            allowDownload: !localOnly,
            progress: progress,
            progressSnapshot: progressSnapshot
        ) { modelDirectory in
            let preparing = ModelDownloadProgress.preparing(
                modelID: plan.modelID,
                message: "Loading Parakeet Unified into Core ML..."
            )
            progress?(0.95, preparing.message)
            progressSnapshot?(preparing)
            let configuration = MLModelConfiguration()
            configuration.computeUnits = .cpuOnly
            let manager = UnifiedAsrManager(configuration: cpuOnly ? configuration : nil)
            try await manager.loadModels(from: modelDirectory)
            return manager
        }
        }
        self.warmupRunner = warmupRunner ?? { manager in
            try Task.checkCancellation()
            _ = try await manager.transcribe([Float](repeating: 0, count: 16_000))
        }
    }

    enum TranscriberError: Error, LocalizedError {
        case notLoaded

        var errorDescription: String? {
            switch self {
            case .notLoaded:
                return "Parakeet Unified models not loaded. Call loadModels() first."
            }
        }
    }

    /// Initializes the ASR manager; localOnly disables downloads and cache repair.
    func loadModels(
        localOnly: Bool = false,
        warmup: Bool = false,
        progress: ((Double, String?) -> Void)? = nil,
        progressSnapshot: ModelDownloadProgressHandler? = nil
    ) async throws {
        await acquireDecode()
        defer { releaseDecode() }
        try Task.checkCancellation()
        let loadedFreshly = asrManager == nil
        if !loadedFreshly && (!warmup || hasCompletedWarmup) { return }
        let generation = loadGeneration
        let plan = ManagedASRModelPlans.parakeetUnified()

        if loadedFreshly {
            fputs("[parakeet-unified] loading models local_only=\(localOnly)...\n", stderr)
            let manager = try await modelLoader(plan, localOnly, progress, progressSnapshot)
            try Task.checkCancellation()
            // A shutdown() during the load must invalidate the result: discard the
            // freshly loaded manager instead of resurrecting a stale one.
            guard generation == loadGeneration else {
                throw CancellationError()
            }
            self.asrManager = manager
            self.loadedPlan = plan
            self.hasCompletedWarmup = false
        }
        if warmup && !hasCompletedWarmup, let manager = asrManager {
            let warming = ModelDownloadProgress.preparing(
                modelID: plan.modelID,
                message: "Warming up Parakeet Unified..."
            )
            progress?(0.98, warming.message)
            progressSnapshot?(warming)
            fputs("[parakeet-unified] warmup: running silent audio for CoreML compilation...\n", stderr)
            do {
                try await warmupRunner(manager)
                try Task.checkCancellation()
                guard generation == loadGeneration else {
                    throw CancellationError()
                }
                hasCompletedWarmup = true
                fputs("[parakeet-unified] warmup complete\n", stderr)
            } catch {
                if loadedFreshly && generation == loadGeneration {
                    self.asrManager = nil
                    self.loadedPlan = nil
                    self.hasCompletedWarmup = false
                }
                throw error
            }
        }
        if loadedFreshly || warmup {
            let ready = ModelDownloadProgress.preparing(
                modelID: plan.modelID,
                message: "Model ready"
            ).replacing(phase: .ready, message: "Model ready")
            progress?(1, nil)
            progressSnapshot?(ready)
            fputs("[parakeet-unified] models ready\n", stderr)
        }
    }

    /// Transcribe a WAV file URL (16 kHz mono).
    func transcribe(wavURL: URL) async throws -> (text: String, processingTime: Double) {
        await acquireDecode()
        defer { releaseDecode() }
        try Task.checkCancellation()
        guard let asrManager else { throw TranscriberError.notLoaded }
        let converter = AudioConverter()
        let samples = try converter.resampleAudioFile(wavURL)
        let start = CFAbsoluteTimeGetCurrent()
        let result = try await Self.speechResult(asrManager, samples: samples)
        let processingTime = CFAbsoluteTimeGetCurrent() - start
        return (result.text, processingTime)
    }

    func transcribePreview(samples: [Float], requiresWordTimings: Bool = true) async throws -> BufferedTranscriptionWindow {
        await acquireDecode()
        defer { releaseDecode() }
        try Task.checkCancellation()
        guard let asrManager else { throw TranscriberError.notLoaded }
        let result = try await Self.speechResult(asrManager, samples: samples)
        try Task.checkCancellation()
        guard requiresWordTimings else { return .init(text: result.text, words: []) }
        let words = FluidAudioBufferedWordTimings.build(from: result.tokenTimings)
        return try Self.previewWindow(text: result.text, words: words)
    }

    static func filterSpeechResult(_ result: UnifiedAsrManager.TranscriptionWithTimings)
        -> UnifiedAsrManager.TranscriptionWithTimings {
        let speech = result.tokenTimings.filter { $0.tokenId != 0 }
        guard speech.count != result.tokenTimings.count else { return result }
        return .init(text: speech.map(\.token).joined().trimmingCharacters(in: .whitespaces), tokenTimings: speech)
    }

    static func speechResult(_ manager: UnifiedAsrManager, samples: [Float]) async throws
        -> UnifiedAsrManager.TranscriptionWithTimings {
        filterSpeechResult(try await manager.transcribeWithTimings(samples))
    }

    static func previewWindow(text: String, words: [BufferedTranscriptionWord]) throws -> BufferedTranscriptionWindow {
        do {
            return try BufferedTranscriptionWindow.aligned(text: text, words: words)
        } catch BufferedTranscriptionSession.Failure.invalidTimings {
            throw BufferedTranscriptionPreviewDeferral.textAlignmentMismatch
        }
    }

    func shutdown() async {
        // Invalidate any in-flight load before waiting for its permit.
        loadGeneration &+= 1
        await acquireDecode()
        defer { releaseDecode() }
        asrManager = nil
        loadedPlan = nil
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
}
