import BodhanMetal
import Foundation
import FluidAudio
import MuesliCore
import os

struct BodhanTranscription: Sendable {
    let text: String
    let processingTime: Double
    let languageSamples: [BodhanLanguageSample]
    let hadPartialLoss: Bool
    let skippedChunkCount: Int

    init(
        text: String,
        processingTime: Double,
        languageSamples: [BodhanLanguageSample],
        hadPartialLoss: Bool = false,
        skippedChunkCount: Int = 0
    ) {
        self.text = text
        self.processingTime = processingTime
        self.languageSamples = languageSamples
        self.hadPartialLoss = hadPartialLoss
        self.skippedChunkCount = skippedChunkCount
    }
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

    static let tokenLimitErrorCode = 6
    static var tokenLimitError: NSError {
        NSError(domain: "BodhanASR", code: tokenLimitErrorCode,
                userInfo: [NSLocalizedDescriptionKey: "Bodhan reached its token limit. Try a shorter recording."])
    }

    static func isTokenLimitError(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == "BodhanASR" && nsError.code == tokenLimitErrorCode
    }

    func tokenLimit(outputMode: BodhanOutputMode) -> Int {
        self == .preview ? min(64, outputMode.maximumGeneratedTokens) : outputMode.maximumGeneratedTokens
    }

    func tokenLimit(outputMode: BodhanOutputMode, audioSeconds: Double) -> Int {
        guard self == .batch else { return tokenLimit(outputMode: outputMode) }
        guard audioSeconds.isFinite, audioSeconds > 0 else { return outputMode.maximumGeneratedTokens }
        let cap = outputMode == .romanized
            ? max(96, Int(ceil(audioSeconds * 24.0)) + 48)
            : max(64, Int(ceil(audioSeconds * 16.0)) + 32)
        return min(outputMode.maximumGeneratedTokens, cap)
    }

    func validateCompletion(endedWithEOS: Bool) throws {
        if self == .batch && !endedWithEOS {
            throw Self.tokenLimitError
        }
    }
}

enum BodhanRecoveryStage: String, Codable, Sendable {
    case none
    case lidRunnerUp = "lid_runner_up"
    case repetitionGuard = "rep_guard"
    case prefixSalvage = "prefix_salvage"
    case failed
}

enum BodhanLanguageRanking {
    static let weakSinkLanguages: Set<String> = ["bgc", "bhb"]
    static let weakConfusableLanguages: Set<String> = ["bgc", "bhb", "hne", "bho"]

    /// Converts raw language-ID logits into a softly weighted, clamped log-prior so
    /// cross-window history stabilizes ambiguous clips without overriding genuine
    /// high-confidence language switches.
    static func normalizedLogPrior(from scores: [String: Float], weight: Float = 0.35) -> [String: Float] {
        guard !scores.isEmpty, let maxScore = scores.values.max(), maxScore.isFinite else { return [:] }
        var expSum: Double = 0
        for value in scores.values where value.isFinite {
            expSum += exp(Double(value - maxScore))
        }
        guard expSum > 0, expSum.isFinite else { return [:] }
        let logZ = Double(maxScore) + log(expSum)
        var prior: [String: Float] = [:]
        prior.reserveCapacity(scores.count)
        for (code, value) in scores {
            guard value.isFinite else { continue }
            let weighted = Float(Double(value) - logZ) * weight
            prior[code] = min(0.0, max(-3.0, weighted))
        }
        return prior
    }

    static func mergePrior(
        existing: [String: Float]?,
        newScores: [String: Float],
        alpha: Float = 0.4,
        weight: Float = 0.35
    ) -> [String: Float] {
        let fresh = normalizedLogPrior(from: newScores, weight: weight)
        guard let existing, !existing.isEmpty else { return fresh }
        guard !fresh.isEmpty else { return existing }
        let clampedAlpha = min(1.0, max(0.0, alpha))
        var merged: [String: Float] = [:]
        let keys = Set(existing.keys).union(fresh.keys)
        merged.reserveCapacity(keys.count)
        for key in keys {
            let oldValue = existing[key] ?? fresh[key] ?? 0
            let newValue = fresh[key] ?? oldValue
            let blended = (1.0 - clampedAlpha) * oldValue + clampedAlpha * newValue
            merged[key] = min(0.0, max(-3.0, blended))
        }
        return merged
    }

    static func rankedCandidates(scores: [String: Float], prior: [String: Float]? = nil) -> [String] {
        scores.keys.sorted { lhs, rhs in
            let leftScore = (scores[lhs] ?? -.infinity) + (prior?[lhs] ?? 0)
            let rightScore = (scores[rhs] ?? -.infinity) + (prior?[rhs] ?? 0)
            if leftScore != rightScore { return leftScore > rightScore }
            return lhs < rhs
        }
    }

    /// Selects up to `maxRetries` runner-up languages after `failed` looped.
    /// Non-weak candidates from the top 6 are ordered ahead of known sink dialects
    /// so retries escape confusable-dialect loops first.
    static func recoveryLanguages(afterFailed failed: String, ranked: [String], maxRetries: Int = 2) -> [String] {
        guard maxRetries > 0 else { return [] }
        let top = ranked.prefix(6).filter { $0 != failed }
        let strong = top.filter { !weakConfusableLanguages.contains($0) }
        let weak = top.filter { weakConfusableLanguages.contains($0) }
        return Array((strong + weak).prefix(maxRetries))
    }
}

enum BodhanLoopRecoveryRunner {
    struct AttemptOutcome {
        let tokens: [Int]
        let endedWithEOS: Bool
        let loopDetection: BodhanTokenLoopDetector.Detection?
    }

    struct ResolvedDecode {
        let tokens: [Int]
        let language: String
        let endedWithEOS: Bool
        let loopDetected: Bool
        let recoveryStage: BodhanRecoveryStage
        let tokensBeforeAbort: Int
    }

    static func run(
        policy: BodhanDecodingPolicy,
        explicitLanguage: String?,
        rankedLIDCandidates: [String],
        decodeGreedy: (String) throws -> AttemptOutcome,
        decodeGuarded: (String) throws -> AttemptOutcome,
        hasNonEmptyText: ([Int]) -> Bool
    ) throws -> ResolvedDecode {
        guard let primary = explicitLanguage ?? rankedLIDCandidates.first else {
            throw NSError(domain: "BodhanASR", code: 7, userInfo: [NSLocalizedDescriptionKey: "Missing language prompt."])
        }

        let pass1 = try decodeGreedy(primary)
        if policy == .preview {
            return ResolvedDecode(
                tokens: pass1.tokens,
                language: primary,
                endedWithEOS: pass1.endedWithEOS,
                loopDetected: pass1.loopDetection != nil,
                recoveryStage: .none,
                tokensBeforeAbort: 0
            )
        }
        if pass1.endedWithEOS && pass1.loopDetection == nil {
            return ResolvedDecode(
                tokens: pass1.tokens,
                language: primary,
                endedWithEOS: true,
                loopDetected: false,
                recoveryStage: .none,
                tokensBeforeAbort: 0
            )
        }

        let tokensBeforeAbort = pass1.tokens.count
        var anyLoopDetected = (pass1.loopDetection != nil)

        // Step A: Auto-LID runner-up retry (reusing cross-KV).
        if explicitLanguage == nil {
            for candidate in BodhanLanguageRanking.recoveryLanguages(afterFailed: primary, ranked: rankedLIDCandidates, maxRetries: 2) {
                if Task<Never, Never>.isCancelled { throw CancellationError() }
                let retry = try decodeGreedy(candidate)
                if retry.loopDetection != nil { anyLoopDetected = true }
                if retry.endedWithEOS && retry.loopDetection == nil && hasNonEmptyText(retry.tokens) {
                    return ResolvedDecode(
                        tokens: retry.tokens,
                        language: candidate,
                        endedWithEOS: true,
                        loopDetected: anyLoopDetected,
                        recoveryStage: .lidRunnerUp,
                        tokensBeforeAbort: tokensBeforeAbort
                    )
                }
            }
        }

        // Step B: Repetition-guarded decode in the same output script (reusing cross-KV).
        if Task<Never, Never>.isCancelled { throw CancellationError() }
        let guardedLanguage: String
        if explicitLanguage == nil,
           BodhanLanguageRanking.weakSinkLanguages.contains(primary),
           let nonSink = rankedLIDCandidates.first(where: { !BodhanLanguageRanking.weakSinkLanguages.contains($0) }) {
            guardedLanguage = nonSink
        } else {
            guardedLanguage = primary
        }
        let guarded = try decodeGuarded(guardedLanguage)
        if guarded.loopDetection != nil { anyLoopDetected = true }
        if guarded.endedWithEOS && guarded.loopDetection == nil && hasNonEmptyText(guarded.tokens) {
            return ResolvedDecode(
                tokens: guarded.tokens,
                language: guardedLanguage,
                endedWithEOS: true,
                loopDetected: anyLoopDetected,
                recoveryStage: .repetitionGuard,
                tokensBeforeAbort: tokensBeforeAbort
            )
        }

        // Step C: Clean prefix salvage for tail loops.
        if let detection = pass1.loopDetection,
           let prefix = BodhanTokenLoopDetector.salvageablePrefix(from: pass1.tokens, detection: detection),
           hasNonEmptyText(prefix) {
            return ResolvedDecode(
                tokens: prefix,
                language: primary,
                endedWithEOS: false,
                loopDetected: true,
                recoveryStage: .prefixSalvage,
                tokensBeforeAbort: tokensBeforeAbort
            )
        }
        if let detection = guarded.loopDetection,
           let prefix = BodhanTokenLoopDetector.salvageablePrefix(from: guarded.tokens, detection: detection),
           hasNonEmptyText(prefix) {
            return ResolvedDecode(
                tokens: prefix,
                language: guardedLanguage,
                endedWithEOS: false,
                loopDetected: true,
                recoveryStage: .prefixSalvage,
                tokensBeforeAbort: tokensBeforeAbort
            )
        }

        throw BodhanDecodingPolicy.tokenLimitError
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
            let overlap = overlapLength(existingWords: mergedWords, incomingWords: words)
            mergedWords.append(contentsOf: words.dropFirst(overlap))
        }
        return formatMerged(mergedWords)
    }

    /// Merges timed transcript pieces, deduplicating shared boundary words only
    /// when adjacent non-empty pieces actually overlap in audio time. Skipped
    /// chunks, dropped bisected halves, and silent pieces break the overlap boundary.
    static func mergeTimedTranscripts(
        _ pieces: [(text: String, startSeconds: Double, endSeconds: Double)]
    ) -> String {
        var mergedWords: [String] = []
        var previousEnd: Double?
        for piece in pieces {
            let words = piece.text.split(whereSeparator: \.isWhitespace).map(String.init)
            guard !words.isEmpty else {
                previousEnd = nil
                continue
            }
            guard !mergedWords.isEmpty else {
                mergedWords.append(contentsOf: words)
                previousEnd = piece.endSeconds
                continue
            }
            let overlap: Int
            if let prevEnd = previousEnd, piece.startSeconds < prevEnd {
                overlap = overlapLength(existingWords: mergedWords, incomingWords: words)
            } else {
                overlap = 0
            }
            mergedWords.append(contentsOf: words.dropFirst(overlap))
            previousEnd = piece.endSeconds
        }
        return formatMerged(mergedWords)
    }

    private static func overlapLength(existingWords: [String], incomingWords: [String]) -> Int {
        let existing = existingWords.map(normalizeMergeToken)
        let incoming = incomingWords.map(normalizeMergeToken)
        let maxOverlap = min(existing.count, incoming.count, 16)
        guard maxOverlap > 0 else { return 0 }
        for count in stride(from: maxOverlap, through: 1, by: -1) {
            if Array(existing.suffix(count)) == Array(incoming.prefix(count)) {
                return count
            }
        }
        return 0
    }

    private static func formatMerged(_ words: [String]) -> String {
        words.joined(separator: " ")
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
    func transcribe(samples: [Float], language: String?, outputMode: BodhanOutputMode, languagePrior: [String: Float]?) throws -> BodhanCoreML.Result
    func transcribePreview(samples: [Float], language: String?, outputMode: BodhanOutputMode) throws -> BodhanCoreML.Result
}

@available(macOS 15, *)
extension BodhanRuntime {
    func transcribe(samples: [Float], language: String?, outputMode: BodhanOutputMode, languagePrior: [String: Float]?) throws -> BodhanCoreML.Result {
        try transcribe(samples: samples, language: language, outputMode: outputMode)
    }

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
                    language: BodhanLanguage = .defaultLanguage, outputMode: BodhanOutputMode = .mixed,
                    languagePrior: [String: Float]? = nil,
                    onLIDScores: (@Sendable ([String: Float]) -> Void)? = nil) async throws -> BodhanTranscription {
        try await prepare(modelID: modelID)
        guard let runtime, let model else { throw CancellationError() }
        let language = language.supported(for: modelID)
        let effectiveMode = outputMode.supported(for: modelID)
        let start = CFAbsoluteTimeGetCurrent()
        let samples = try AudioConverter().resampleAudioFile(wavURL)
        guard !samples.isEmpty else {
            return BodhanTranscription(text: "", processingTime: CFAbsoluteTimeGetCurrent() - start, languageSamples: [])
        }

        var rollingPrior = languagePrior
        let isMultiChunk = samples.count > 28 * 16000
        var timedPieces: [(text: String, startSeconds: Double, endSeconds: Double)] = []
        var languageSamples: [BodhanLanguageSample] = []
        var skippedChunks = 0
        var hadPartialLoss = false

        func decodeChunk(
            slice: ArraySlice<Float>,
            startSample: Int,
            allowBisect: Bool
        ) throws -> [(text: String, sample: BodhanLanguageSample)] {
            try Task.checkCancellation()
            let endSample = startSample + slice.count
            do {
                let result = try runtime.transcribe(
                    samples: Array(slice),
                    language: language == .automatic ? nil : language.rawValue,
                    outputMode: effectiveMode,
                    languagePrior: language == .automatic ? rollingPrior : nil
                )
                recordBodhanTiming(result, modelID: modelID, audioSeconds: Double(slice.count) / 16000)
                if language == .automatic, let scores = result.lidScores {
                    rollingPrior = BodhanLanguageRanking.mergePrior(existing: rollingPrior, newScores: scores)
                    onLIDScores?(scores)
                }
                if !result.endedWithEOS || result.recoveryStage == BodhanRecoveryStage.prefixSalvage.rawValue {
                    hadPartialLoss = true
                }
                BodhanLogging.logVerbose("Bodhan language=\(result.language), tokens=\(result.tokens), stage=\(result.recoveryStage), encoder=\(result.encoderSeconds)s, decode=\(result.decodeSeconds)s")
                let sample = BodhanLanguageSample(
                    startSeconds: Double(startSample) / 16000,
                    endSeconds: Double(endSample) / 16000,
                    languageCode: result.language,
                    wasAutoDetected: language == .automatic
                )
                return [(result.text, sample)]
            } catch let error where BodhanDecodingPolicy.isTokenLimitError(error) {
                guard allowBisect, slice.count > 10 * 16000 else { throw error }
                let mid = slice.count / 2
                let halfOverlap = 8000 // 0.5s each side -> 1.0s total overlap
                let firstEnd = min(slice.count, mid + halfOverlap)
                let secondStart = max(0, mid - halfOverlap)
                let firstSlice = slice[slice.startIndex..<(slice.startIndex + firstEnd)]
                let secondSlice = slice[(slice.startIndex + secondStart)..<slice.endIndex]
                var recovered: [(text: String, sample: BodhanLanguageSample)] = []
                var droppedHalf = false
                do {
                    recovered.append(contentsOf: try decodeChunk(slice: firstSlice, startSample: startSample, allowBisect: false))
                } catch let halfError where BodhanDecodingPolicy.isTokenLimitError(halfError) {
                    droppedHalf = true
                    hadPartialLoss = true
                    fputs("[muesli-native] Bodhan bisected first half hit token limit at \(String(format: "%.1f", Double(startSample) / 16000))s; dropping half\n", stderr)
                }
                do {
                    recovered.append(contentsOf: try decodeChunk(slice: secondSlice, startSample: startSample + secondStart, allowBisect: false))
                } catch let halfError where BodhanDecodingPolicy.isTokenLimitError(halfError) {
                    droppedHalf = true
                    hadPartialLoss = true
                    fputs("[muesli-native] Bodhan bisected second half hit token limit at \(String(format: "%.1f", Double(startSample + secondStart) / 16000))s; dropping half\n", stderr)
                }
                let hasNonEmptyRecovered = recovered.contains {
                    !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                }
                if recovered.isEmpty || (droppedHalf && !hasNonEmptyRecovered) {
                    throw BodhanDecodingPolicy.tokenLimitError
                }
                return recovered
            }
        }

        var offset = 0
        while offset < samples.count {
            try Task.checkCancellation()
            let end = min(offset + 28 * 16000, samples.count)
            do {
                let pieces = try decodeChunk(slice: samples[offset..<end], startSample: offset, allowBisect: true)
                for piece in pieces {
                    timedPieces.append((piece.text, piece.sample.startSeconds, piece.sample.endSeconds))
                    languageSamples.append(piece.sample)
                }
            } catch let error where isMultiChunk && BodhanDecodingPolicy.isTokenLimitError(error) {
                skippedChunks += 1
                hadPartialLoss = true
                fputs("[muesli-native] Bodhan skipped looping chunk at \(String(format: "%.1f", Double(offset) / 16000))–\(String(format: "%.1f", Double(end) / 16000))s\n", stderr)
            }
            if end == samples.count { break }
            offset += 27 * 16000
        }
        let merged = BodhanTranscriptMerger.mergeTimedTranscripts(timedPieces)
        if skippedChunks > 0, merged.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw BodhanDecodingPolicy.tokenLimitError
        }
        return BodhanTranscription(
            text: merged,
            processingTime: CFAbsoluteTimeGetCurrent() - start,
            languageSamples: languageSamples,
            hadPartialLoss: hadPartialLoss,
            skippedChunkCount: skippedChunks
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
            "loopDetected": result.loopDetected,
            "recoveryStage": result.recoveryStage,
            "tokensBeforeAbort": result.tokensBeforeAbort,
            "lidTop2": result.lidTopCandidates,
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
