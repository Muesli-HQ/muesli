import Foundation
import FluidAudio
import MuesliCore

struct BodhanTranscription: Sendable {
    let text: String
    let processingTime: Double
    let languageSamples: [BodhanLanguageSample]
}

/// Session-owned metadata; disjoint preview samples advance one shared audio clock.
final class BodhanPreviewMetadata: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [BodhanLanguageSample] = []
    private var endSeconds = 0.0

    func advanceSilentAudio(samples count: Int) {
        lock.lock(); defer { lock.unlock() }
        endSeconds += Double(count) / 16000
    }

    func append(_ sample: BodhanLanguageSample) {
        lock.lock(); defer { lock.unlock() }
        let end = endSeconds + sample.endSeconds - sample.startSeconds
        samples.append(.init(startSeconds: endSeconds, endSeconds: end,
            languageCode: sample.languageCode, wasAutoDetected: sample.wasAutoDetected))
        endSeconds = end
    }

    func measurement(text: String, modelID: String, outputMode: BodhanOutputMode) -> BodhanWBCSMeasurement {
        lock.lock(); defer { lock.unlock() }
        return .init(languageSamples: samples,
            runLengths: outputMode.supportsWordsBeforeCodeSwitch(modelID: modelID)
                ? WordsBeforeCodeSwitch.bodhanMixedRunLengths(in: text) : nil)
    }
}

/// Batch recognition requires EOS. A short live chunk instead returns its bounded
/// best effort, so a decoder repetition loop cannot terminate the entire session.
enum BodhanDecodingPolicy {
    case batch, preview

    func tokenLimit(outputMode: BodhanOutputMode) -> Int {
        self == .preview ? min(64, outputMode.maximumGeneratedTokens) : outputMode.maximumGeneratedTokens
    }

    static let tokenLimitErrorCode = 6
    static let tokenLimitLanguageKey = "BodhanLanguage"
    static var tokenLimitError: NSError { tokenLimitError(language: nil) }

    /// `language` is the prompt language of the decode that ran out of tokens.
    static func tokenLimitError(language: String?) -> NSError {
        var userInfo: [String: Any] = [NSLocalizedDescriptionKey: "Bodhan reached its token limit. Try a shorter recording."]
        userInfo[tokenLimitLanguageKey] = language
        return NSError(domain: "BodhanASR", code: tokenLimitErrorCode, userInfo: userInfo)
    }

    func validateCompletion(endedWithEOS: Bool, language: String? = nil) throws {
        if self == .batch && !endedWithEOS { throw Self.tokenLimitError(language: language) }
    }

    /// Identifies the batch failure above, so bounded replay can drop one looping window.
    static func isTokenLimitError(_ error: Error) -> Bool {
        let error = error as NSError
        return error.domain == "BodhanASR" && error.code == tokenLimitErrorCode
    }
}

/// A chunk whose decoder looped on the user's settings can decode in another
/// language, or in the other output script.
enum BodhanLoopRecovery {
    struct Attempt: Equatable {
        let language: BodhanLanguage
        let outputMode: BodhanOutputMode
    }

    /// The retries for a chunk that hit the token limit, in order: the fallback
    /// language in the same script, then, when the user allows it, the other
    /// script. Automatic detection also picks the script and mislabels short
    /// code-mixed audio, so the script change needs a named language: the
    /// fallback, or else the fixed Bodhan language.
    static func attempts(after error: Error, language: BodhanLanguage, fallback: BodhanLanguage?,
                         allowScriptChange: Bool, outputMode: BodhanOutputMode, modelID: String) -> [Attempt] {
        guard BodhanDecodingPolicy.isTokenLimitError(error) else { return [] }
        let outputMode = outputMode.supported(for: modelID)
        var attempts: [Attempt] = []
        let retry = retryLanguage(after: error, language: language, fallback: fallback, modelID: modelID)
        if let retry { attempts.append(.init(language: retry, outputMode: outputMode)) }
        let otherMode: BodhanOutputMode = outputMode == .mixed ? .romanized : .mixed
        let configured = language.supported(for: modelID)
        let supportedFallback = fallback.flatMap { BodhanLanguage.choices(for: modelID).contains($0) && $0 != .automatic ? $0 : nil }
        if allowScriptChange, otherMode.supported(for: modelID) == otherMode,
           let named = supportedFallback ?? (configured == .automatic ? nil : configured) {
            attempts.append(.init(language: named, outputMode: otherMode))
        }
        return attempts
    }

    /// The language for the single retry, or nil when there is no fallback or the
    /// retry would repeat the decode that just failed. With automatic detection the
    /// failed language is the one the decoder chose, carried by the error.
    static func retryLanguage(after error: Error, language: BodhanLanguage, fallback: BodhanLanguage?,
                              modelID: String) -> BodhanLanguage? {
        guard BodhanDecodingPolicy.isTokenLimitError(error), let fallback, fallback != .automatic,
              BodhanLanguage.choices(for: modelID).contains(fallback) else { return nil }
        let configured = language.supported(for: modelID)
        let failed = configured == .automatic
            ? (error as NSError).userInfo[BodhanDecodingPolicy.tokenLimitLanguageKey] as? String
            : configured.rawValue
        return failed == fallback.rawValue ? nil : fallback
    }
}

enum BodhanOutputMode: String, CaseIterable, Codable, Sendable {
    case native, mixed, romanized
    var label: String { rawValue.capitalized }
    static func resolved(_ raw: String?) -> Self { raw.flatMap(Self.init(rawValue:)) ?? .mixed }
    func supported(for model: String) -> Self { BodhanModel(rawValue: model)?.isCore == false ? self : .native }
    func supportsWordsBeforeCodeSwitch(modelID: String) -> Bool {
        BodhanModel(rawValue: modelID)?.isCore == false && self == .mixed
    }
    // Romanized Indic text takes more subword tokens; retain the existing budget for other modes.
    var maximumGeneratedTokens: Int { self == .romanized ? 512 : 256 }
}

enum BodhanLanguage: String, CaseIterable, Codable, Sendable {
    case automatic = "auto"
    case english = "en"
    case hindi = "hi"
    case tamil = "ta"
    case telugu = "te"
    case bengali = "bn"
    case marathi = "mr"
    case malayalam = "ml"
    case kannada = "kn"
    case assamese = "as"
    case bodo = "brx"
    case dogri = "doi"
    case gujarati = "gu"
    case kashmiri = "ks"
    case konkani = "kok"
    case maithili = "mai"
    case manipuri = "mni"
    case nepali = "ne"
    case odia = "or"
    case punjabi = "pa"
    case sanskrit = "sa"
    case santali = "sat"
    case sindhi = "sd"
    case urdu = "ur"
    case bhojpuri = "bho"
    case bhili = "bhb"
    case chhattisgarhi = "hne"
    case haryanvi = "bgc"
    static let defaultLanguage: Self = .hindi
    static func choices(for model: String) -> [Self] {
        switch BodhanModel(rawValue: model) {
        case .core, .coreInt8: return allCases.filter { $0 != .chhattisgarhi && $0 != .haryanvi }
        case .flex, .flexInt8: return allCases
        case nil: return []
        }
    }
    var label: String {
        switch self {
        case .automatic: return "Auto-detect"
        case .english: return "English"
        case .hindi: return "Hindi"
        case .tamil: return "Tamil"
        case .telugu: return "Telugu"
        case .bengali: return "Bengali"
        case .marathi: return "Marathi"
        case .malayalam: return "Malayalam"
        case .kannada: return "Kannada"
        case .assamese: return "Assamese"
        case .bodo: return "Bodo"
        case .dogri: return "Dogri"
        case .gujarati: return "Gujarati"
        case .kashmiri: return "Kashmiri"
        case .konkani: return "Konkani"
        case .maithili: return "Maithili"
        case .manipuri: return "Manipuri"
        case .nepali: return "Nepali"
        case .odia: return "Odia"
        case .punjabi: return "Punjabi"
        case .sanskrit: return "Sanskrit"
        case .santali: return "Santali"
        case .sindhi: return "Sindhi"
        case .urdu: return "Urdu"
        case .bhojpuri: return "Bhojpuri"
        case .bhili: return "Bhili"
        case .chhattisgarhi: return "Chhattisgarhi"
        case .haryanvi: return "Haryanvi"
        }
    }

    static func resolved(_ rawValue: String?) -> Self {
        let normalized = rawValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard let normalized, let language = Self(rawValue: normalized) else {
            return defaultLanguage
        }
        return language
    }

    /// Preserve the shared preference while resolving it for each model independently.
    func supported(for model: String) -> Self {
        Self.choices(for: model).contains(self) ? self : .automatic
    }

    static func resolvedCode(_ rawValue: String?) -> String {
        resolved(rawValue).rawValue
    }

    /// The stored fallback preference: a named language, or "none" for no retry.
    static let noFallbackCode = "none"
    static func resolvedFallback(_ rawValue: String?) -> Self? {
        let normalized = rawValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let normalized, let language = Self(rawValue: normalized), language != .automatic else { return nil }
        return language
    }
}

enum BodhanLogging {
    private static let verboseEnv = "MUESLI_DEBUG_BODHAN_LOGS"

    static var isVerboseEnabled: Bool {
        let raw = ProcessInfo.processInfo.environment[verboseEnv]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return raw == "1" || raw == "true" || raw == "yes"
    }

    static func logVerbose(_ message: @autoclosure () -> String) {
        guard isVerboseEnabled else { return }
        fputs("[bodhan] \(message())\n", stderr)
    }
}

enum BodhanTranscriptMerger {
    static func mergeOverlappingTranscripts(_ transcripts: [String]) -> String {
        var mergedWords: [String] = []
        for transcript in transcripts {
            let words = transcript.split(whereSeparator: \.isWhitespace).map(String.init)
            guard !words.isEmpty else { continue }
            guard !mergedWords.isEmpty else {
                mergedWords.append(contentsOf: words)
                continue
            }

            let existing = mergedWords.map(normalizeMergeToken)
            let incoming = words.map(normalizeMergeToken)
            let maxOverlap = min(existing.count, incoming.count, 16)
            var overlap = 0
            if maxOverlap > 0 {
                for count in stride(from: maxOverlap, through: 1, by: -1) {
                    if Array(existing.suffix(count)) == Array(incoming.prefix(count)) {
                        overlap = count
                        break
                    }
                }
            }
            mergedWords.append(contentsOf: words.dropFirst(overlap))
        }
        return mergedWords.joined(separator: " ")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func normalizeMergeToken(_ token: String) -> String {
        let punctuation = CharacterSet.punctuationCharacters.union(.symbols)
        let scalars = token.unicodeScalars.filter { !punctuation.contains($0) }
        return String(String.UnicodeScalarView(scalars)).lowercased()
    }
}

@available(macOS 15, *)
protocol BodhanRuntime: AnyObject {
    func warmup(outputMode: BodhanOutputMode) async throws
    func transcribe(samples: [Float], language: String?, outputMode: BodhanOutputMode) throws -> BodhanCoreML.Result
    func transcribePreview(samples: [Float], language: String?, outputMode: BodhanOutputMode) throws -> BodhanCoreML.Result
}

@available(macOS 15, *)
extension BodhanRuntime {
    func transcribePreview(samples: [Float], language: String?, outputMode: BodhanOutputMode) throws -> BodhanCoreML.Result {
        try transcribe(samples: samples, language: language, outputMode: outputMode)
    }
}

@available(macOS 15, *)
extension BodhanCoreML: BodhanRuntime {
    func warmup(outputMode: BodhanOutputMode) async throws {
        try Task.checkCancellation()
        try warmupEncoderShapes()
        try Task.checkCancellation()
        _ = try transcribe(samples: [Float](repeating: 0, count: 8000), language: "hi", outputMode: outputMode)
    }
}

@available(macOS 15, *)
actor BodhanTranscriber {
    private var runtime: (any BodhanRuntime)?
    private var model: BodhanModel?
    private var loadingModel: BodhanModel?
    private var loadTask: Task<any BodhanRuntime, Error>?
    private var generation = 0
    private var warmupTask: Task<Void, Error>?
    private var hasCompletedWarmup = false

    typealias RuntimeLoader = (BodhanModel, ((Double, String?) -> Void)?, ModelDownloadProgressHandler?) async throws -> any BodhanRuntime
    private let runtimeLoader: RuntimeLoader
    private let cachedRuntimeLoader: RuntimeLoader

    init(cachedRuntimeLoader: @escaping RuntimeLoader = { selected, _, _ in
        try await selected.validateCachedArtifacts()
        try Task.checkCancellation()
        return try BodhanCoreML(root: selected.directory, model: selected)
    }, runtimeLoader: @escaping RuntimeLoader = { selected, progress, progressSnapshot in
        if ManagedASRModelDownloader.localOnly { try await selected.validateCachedArtifacts() }
        else { try await selected.download(progress: progress, progressSnapshot: progressSnapshot) }
        try Task.checkCancellation()
        let loading = ModelDownloadProgress.preparing(modelID: selected.rawValue, message: "Loading " + selected.name + "…")
        progress?(0.9, loading.message)
        progressSnapshot?(loading)
        return try BodhanCoreML(root: selected.directory, model: selected)
    }) {
        self.runtimeLoader = runtimeLoader
        self.cachedRuntimeLoader = cachedRuntimeLoader
    }

    struct LifecycleState: Equatable {
        let loadedModel: BodhanModel?
        let loadingModel: BodhanModel?
        let hasRuntime: Bool
        let hasCompletedWarmup: Bool
    }

    var lifecycleState: LifecycleState {
        LifecycleState(loadedModel: model, loadingModel: loadingModel,
                       hasRuntime: runtime != nil, hasCompletedWarmup: hasCompletedWarmup)
    }

    private func load(modelID: String, progress: ((Double, String?) -> Void)?, progressSnapshot: ModelDownloadProgressHandler?, allowDownload: Bool) async throws {
        guard let selected = BodhanModel(rawValue: modelID) else {
            throw NSError(domain: "BodhanASR", code: 15, userInfo: [NSLocalizedDescriptionKey: "Unknown Bodhan model."])
        }
        if model == selected, runtime != nil { return }
        if loadingModel != selected || loadTask == nil {
            shutdown()
            loadingModel = selected
            let loader = allowDownload ? runtimeLoader : cachedRuntimeLoader
            loadTask = Task {
                try await loader(selected, progress, progressSnapshot)
            }
        }
        let expectedGeneration = generation
        guard let task = loadTask else { throw CancellationError() }
        do {
            let loaded = try await task.value
            try Task.checkCancellation()
            guard expectedGeneration == generation else { throw CancellationError() }
            runtime = loaded
            model = selected
            loadTask = nil
            loadingModel = nil
        } catch {
            if expectedGeneration == generation { loadTask = nil; loadingModel = nil }
            throw error
        }
    }

    func prepare(modelID: String = BodhanModel.flex.rawValue,
                 progress: ((Double, String?) -> Void)? = nil,
                 progressSnapshot: ModelDownloadProgressHandler? = nil,
                 allowDownload: Bool = true) async throws {
        try await load(modelID: modelID, progress: progress, progressSnapshot: progressSnapshot, allowDownload: allowDownload)
        guard let runtime, let model else { throw CancellationError() }
        let expectedGeneration = generation
        let warming = ModelDownloadProgress.preparing(modelID: modelID, message: "Warming up " + model.name + "...")
        if !hasCompletedWarmup {
            progress?(0.95, warming.message)
            progressSnapshot?(warming)
            if warmupTask == nil {
                let mode: BodhanOutputMode = model.isCore ? .native : .mixed
                warmupTask = Task {
                    BodhanLogging.logVerbose("background warmup started")
                    try await runtime.warmup(outputMode: mode)
                    try Task.checkCancellation()
                    BodhanLogging.logVerbose("background warmup complete")
                }
            }
            do {
                if let warmupTask { try await warmupTask.value }
                try Task.checkCancellation()
                guard expectedGeneration == generation else { throw CancellationError() }
                hasCompletedWarmup = true
                warmupTask = nil
            } catch {
                if expectedGeneration == generation { warmupTask = nil }
                throw error
            }
        }
        progress?(1.0, model.name + " ready")
        progressSnapshot?(warming.replacing(phase: .ready, message: model.name + " ready"))
    }

    /// Live inference reuses the prepared runtime or reloads validated cached files; it never downloads.
    func transcribePreview(samples: [Float], modelID: String,
                           language: BodhanLanguage, outputMode: BodhanOutputMode,
                           onLanguageSample: @Sendable (BodhanLanguageSample) -> Void = { _ in }) async throws -> String {
        try Task.checkCancellation()
        try await prepare(modelID: modelID, allowDownload: false)
        try Task.checkCancellation()
        guard model?.rawValue == modelID, let runtime else { throw CancellationError() }
        let language = language.supported(for: modelID)
        let result = try runtime.transcribePreview(samples: samples,
            language: language == .automatic ? nil : language.rawValue,
            outputMode: outputMode.supported(for: modelID))
        try Task.checkCancellation()
        recordBodhanTiming(result, modelID: modelID, audioSeconds: Double(samples.count) / 16000)
        onLanguageSample(.init(startSeconds: 0, endSeconds: Double(samples.count) / 16000,
            languageCode: result.language, wasAutoDetected: language == .automatic))
        return result.text
    }

    func transcribe(wavURL: URL, modelID: String = BodhanModel.flex.rawValue,
                    language: BodhanLanguage = .defaultLanguage, outputMode: BodhanOutputMode = .mixed) async throws -> BodhanTranscription {
        try await prepare(modelID: modelID)
        guard let runtime, let model else { throw CancellationError() }
        let language = language.supported(for: modelID)
        let start = CFAbsoluteTimeGetCurrent()
        let samples = try AudioConverter().resampleAudioFile(wavURL)
        guard !samples.isEmpty else {
            return BodhanTranscription(text: "", processingTime: CFAbsoluteTimeGetCurrent() - start, languageSamples: [])
        }
        var transcripts: [String] = []
        var languageSamples: [BodhanLanguageSample] = []
        var offset = 0
        while offset < samples.count {
            try Task.checkCancellation()
            let end = min(offset + 28 * 16000, samples.count)
            let result = try runtime.transcribe(samples: Array(samples[offset..<end]),
                language: language == .automatic ? nil : language.rawValue, outputMode: outputMode.supported(for: modelID))
            transcripts.append(result.text)
            languageSamples.append(BodhanLanguageSample(
                startSeconds: Double(offset) / 16000,
                endSeconds: Double(end) / 16000,
                languageCode: result.language,
                wasAutoDetected: language == .automatic
            ))
            recordBodhanTiming(result, modelID: modelID, audioSeconds: Double(end - offset) / 16000)
            BodhanLogging.logVerbose("Bodhan language=\(result.language), tokens=\(result.tokens), encoder=\(result.encoderSeconds)s, decode=\(result.decodeSeconds)s")
            if end == samples.count { break }
            offset += 27 * 16000
        }
        return BodhanTranscription(
            text: BodhanTranscriptMerger.mergeOverlappingTranscripts(transcripts),
            processingTime: CFAbsoluteTimeGetCurrent() - start,
            languageSamples: languageSamples
        )
    }

    /// Deleting one precision/family must not unload a different active selection.
    func shutdown(ifLoadedModelID modelID: String) {
        guard model?.rawValue == modelID || loadingModel?.rawValue == modelID else { return }
        shutdown()
    }

    func shutdown() {
        generation += 1
        loadTask?.cancel(); loadTask = nil; loadingModel = nil
        warmupTask?.cancel(); warmupTask = nil
        runtime = nil; model = nil; hasCompletedWarmup = false
    }
    private func recordBodhanTiming(_ result: BodhanCoreML.Result, modelID: String, audioSeconds: Double) {
        // Local performance telemetry only: no audio, transcript, or vocabulary scores.
        let row: [String: Any] = [
            "timestamp": ISO8601DateFormatter().string(from: Date()), "model": modelID,
            "audioSeconds": audioSeconds, "tokens": result.tokens, "language": result.language,
            "endedWithEOS": result.endedWithEOS,
            "decoderRuntime": result.decoderRuntime,
            "encoderAsset": result.encoderAsset, "decoderWeightPrecision": result.decoderWeightPrecision,
            "encoderPolicy": result.encoderPolicy, "decoderAsset": (result.decoderRuntime == "mlx" || result.decoderRuntime == "metal") ? "decoder.safetensors" : (ProcessInfo.processInfo.environment["MUESLI_BODHAN_DECODER_ASSET"] ?? "decoder"),
            "threadQoS": result.threadQoS, "thermalState": result.thermalState,
            "lowPowerMode": result.lowPowerMode, "onMainThread": result.onMainThread,
            "encoderSpecialized": result.encoderSpecialized,
            "encoderShapePolicy": result.encoderShapePolicy,
            "encoderInputFrames": result.encoderInputFrames, "encoderValidFrames": result.encoderValidFrames,
            "transferSeconds": result.transferSeconds,
            "frontendSeconds": result.frontendSeconds,
            "encoderSeconds": result.encoderSeconds, "crossSeconds": result.crossSeconds,
            "decodeSeconds": result.decodeSeconds, "predictionSeconds": result.predictionSeconds,
            "selectionSeconds": result.selectionSeconds
        ]
        let url = AppIdentity.supportDirectoryURL.appendingPathComponent("bodhan-performance.jsonl")
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            var data = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])
            data.append(10)
            let size = ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.intValue ?? 0
            if size == 0 || size > 2 * 1024 * 1024 {
                try data.write(to: url, options: .atomic)
            } else {
                let handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            }
        } catch { BodhanLogging.logVerbose("Could not write Bodhan timing: \(error)") }
    }

}
