import Accelerate
import AVFoundation
import Foundation
import MuesliCore
#if arch(arm64)
import CohereMetal
import MLX
import MLXNN
#endif

// MARK: - Testable Utilities

enum CohereTranscribeUtils {
    /// Split audio longer than `maxChunkSamples` into non-overlapping chunks,
    /// cutting at the lowest-energy 100 ms valley inside the trailing `searchSamples`
    /// window of each chunk (matching Cohere's upstream `split_audio_chunks_energy`).
    static func pauseAlignedChunkRanges(
        samples: [Float],
        maxChunkSamples: Int = CohereTranscribeConfig.maxAudioSamples,
        searchSamples: Int = 10 * CohereTranscribeConfig.sampleRate,
        energyWindowSamples: Int = CohereTranscribeConfig.sampleRate / 10
    ) -> [Range<Int>] {
        let total = samples.count
        guard total > 0, maxChunkSamples > 0 else { return [] }
        guard total > maxChunkSamples else { return [0..<total] }

        let window = max(1, min(energyWindowSamples, maxChunkSamples / 2))
        let step = max(1, window / 2)
        let clampedSearch = min(max(window, searchSamples), maxChunkSamples / 2)

        var ranges: [Range<Int>] = []
        var start = 0
        while start < total {
            let maxEnd = min(start + maxChunkSamples, total)
            if maxEnd == total {
                ranges.append(start..<total)
                break
            }
            let searchStart = max(start + window, maxEnd - clampedSearch)
            var bestCut = maxEnd
            var bestEnergy = Float.greatestFiniteMagnitude
            samples.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                var pos = searchStart
                while pos + window <= maxEnd {
                    var sumSq: Float = 0
                    vDSP_svesq(base.advanced(by: pos), 1, &sumSq, vDSP_Length(window))
                    if sumSq < bestEnergy {
                        bestEnergy = sumSq
                        bestCut = pos + window / 2
                    }
                    pos += step
                }
            }
            ranges.append(start..<bestCut)
            start = bestCut
        }
        return ranges
    }

    private static func isUnspacedCJKScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3000...0x303F, // CJK Symbols and Punctuation
             0x3040...0x309F, // Hiragana
             0x30A0...0x30FF, // Katakana
             0x3400...0x4DBF, // CJK Unified Ideographs Extension A
             0x4E00...0x9FFF, // CJK Unified Ideographs
             0xF900...0xFAFF, // CJK Compatibility Ideographs
             0xFF00...0xFFEF: // Halfwidth and Fullwidth Forms
            return true
        default:
            return false
        }
    }

    /// Join transcripts from non-overlapping pause-aligned chunks, omitting the
    /// space when either side of the boundary is a CJK/kana character and keeping
    /// a single space between spaced-script words or adjacent digit runs.
    static func joinChunkTranscripts(_ transcripts: [String]) -> String {
        let nonEmpty = transcripts
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard let first = nonEmpty.first else { return "" }
        guard nonEmpty.count > 1 else { return first }

        var result = first
        for next in nonEmpty.dropFirst() {
            let omitSpace = (result.unicodeScalars.last.map(isUnspacedCJKScalar) ?? false)
                || (next.unicodeScalars.first.map(isUnspacedCJKScalar) ?? false)
            if !omitSpace {
                result.append(" ")
            }
            result.append(next)
        }
        return result
    }

    static func cleanTranscript(_ text: String) -> String {
        trimRepeatedSuffix(text).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func normalizedAlignmentToken(_ token: String) -> String {
        String(token.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    /// Maps Cohere's raw CTC word timestamps onto the autoregressive decoder's
    /// punctuated text so `BufferedTranscriptionSession` can use its 15-second
    /// sliding window without losing capitalization or punctuation.
    static func alignPreviewWindow(
        text: String,
        ctcWords: [SpeechSegment],
        sampleCount: Int
    ) throws -> BufferedTranscriptionWindow {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return BufferedTranscriptionWindow(text: "", words: [])
        }
        guard !ctcWords.isEmpty else {
            throw BufferedTranscriptionPreviewDeferral.missingWordTimings
        }
        let duration = Double(max(0, sampleCount)) / Double(CohereTranscribeConfig.sampleRate)
        let tokens = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        let n = tokens.count
        let m = ctcWords.count
        let decNorm = tokens.map(normalizedAlignmentToken)
        let ctcNorm = ctcWords.map { normalizedAlignmentToken($0.text) }

        // Unspaced scripts (e.g. continuous CJK) collapse into one whitespace token
        // while CTC emits multiple timed pieces; defer to untimed continuity mode.
        if n == 1 && m >= 2 && !tokens[0].contains("-") && !tokens[0].contains("'") {
            throw BufferedTranscriptionPreviewDeferral.textAlignmentMismatch
        }

        // Exact 1:1 and exact 1:k (k = 2..3) compound concatenation DP.
        // Every matched compound token spans the full CTC run (first.start ... last.end).
        let maxCompoundSpan = 3
        var dp = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)
        var choice = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                var best = dp[i + 1][j]
                var bestK = 0 // 0 = skip decoder token, -1 = skip CTC token, k > 0 = match k CTC tokens
                if dp[i][j + 1] > best {
                    best = dp[i][j + 1]
                    bestK = -1
                }
                if !decNorm[i].isEmpty {
                    var combined = ""
                    let limit = min(maxCompoundSpan, m - j)
                    for k in 1...limit {
                        combined += ctcNorm[j + k - 1]
                        if combined == decNorm[i] {
                            let score = k + dp[i + 1][j + k]
                            if score > best {
                                best = score
                                bestK = k
                            }
                            break
                        }
                        if combined.count >= decNorm[i].count { break }
                    }
                }
                dp[i][j] = best
                choice[i][j] = bestK
            }
        }

        var matched = Array<Range<Int>?>(repeating: nil, count: n)
        var i = 0
        var j = 0
        while i < n && j < m {
            let k = choice[i][j]
            if k > 0 {
                matched[i] = j..<(j + k)
                i += 1
                j += k
            } else if k == 0 {
                i += 1
            } else {
                j += 1
            }
        }

        var rawSpans = Array<(Double, Double)>(repeating: (0, 0), count: n)
        var idx = 0
        while idx < n {
            if let range = matched[idx] {
                rawSpans[idx] = (ctcWords[range.lowerBound].start, ctcWords[range.upperBound - 1].end)
                idx += 1
            } else {
                let runStart = idx
                while idx < n && matched[idx] == nil { idx += 1 }
                let runEnd = idx
                let prevAnchor: Double = runStart > 0
                    ? rawSpans[runStart - 1].1
                    : (ctcWords.first?.start ?? 0)
                let nextAnchor: Double = (runEnd < n ? matched[runEnd] : nil)
                    .map { ctcWords[$0.lowerBound].start }
                    ?? (ctcWords.last?.end ?? duration)
                let lo = min(prevAnchor, nextAnchor)
                let hi = max(prevAnchor, nextAnchor)
                let count = Double(runEnd - runStart)
                for k in runStart..<runEnd {
                    let frac0 = Double(k - runStart) / count
                    let frac1 = Double(k - runStart + 1) / count
                    rawSpans[k] = (lo + (hi - lo) * frac0, lo + (hi - lo) * frac1)
                }
            }
        }

        var previousStart = 0.0
        var previewWords: [BufferedTranscriptionWord] = []
        previewWords.reserveCapacity(n)
        for k in 0..<n {
            let clampedStart = min(max(rawSpans[k].0, previousStart), duration)
            let clampedEnd = min(max(rawSpans[k].1, clampedStart), duration)
            previousStart = clampedStart
            previewWords.append(BufferedTranscriptionWord(
                text: tokens[k],
                start: clampedStart,
                end: clampedEnd
            ))
        }

        do {
            return try BufferedTranscriptionWindow.aligned(text: trimmed, words: previewWords)
        } catch {
            throw BufferedTranscriptionPreviewDeferral.textAlignmentMismatch
        }
    }

    static func trimRepeatedSuffix(_ text: String) -> String {
        let sentences = text.components(separatedBy: ". ")
        guard sentences.count >= 4 else { return text }

        for i in 1..<sentences.count {
            let current = sentences[i].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !current.isEmpty else { continue }
            for j in 0..<i {
                let earlier = sentences[j].trimmingCharacters(in: .whitespacesAndNewlines)
                if current == earlier && i - j <= 3 {
                    let kept = sentences[0..<i].joined(separator: ". ")
                    if !kept.hasSuffix(".") && !kept.hasSuffix("!") && !kept.hasSuffix("?") {
                        return kept + "."
                    }
                    return kept
                }
            }
        }
        return text
    }

    /// Decode SentencePiece `<0xXX>` byte-fallback runs into UTF-8 text.
    static func decodeByteFallback(_ text: String) -> String {
        guard text.contains("<0x") else { return text }
        var output = ""
        output.reserveCapacity(text.count)
        let chars = Array(text)
        var i = 0
        var pendingBytes: [UInt8] = []

        func flushBytes() {
            if !pendingBytes.isEmpty {
                output += String(decoding: pendingBytes, as: UTF8.self)
                pendingBytes.removeAll(keepingCapacity: true)
            }
        }

        while i < chars.count {
            if i + 5 < chars.count,
               chars[i] == "<", chars[i + 1] == "0", chars[i + 2] == "x", chars[i + 5] == ">",
               let byte = UInt8(String(chars[(i + 3)...(i + 4)]), radix: 16) {
                pendingBytes.append(byte)
                i += 6
            } else {
                flushBytes()
                output.append(chars[i])
                i += 1
            }
        }
        flushBytes()
        return output
    }
}

// MARK: - Model & Language Configuration

enum CohereTranscribeMode: String, Sendable {
    case clean
    case verbatim

    var tokenId: Int32 {
        switch self {
        case .clean: return 222
        case .verbatim: return 221
        }
    }
}

enum CohereTranscribeModel: String, CaseIterable, Sendable {
    case standard = "Muesli-HQ/cohere-transcribe-2.0-mlx-8bit"
    case nano = "Muesli-HQ/cohere-transcribe-2.0-nano-mlx-8bit"

    static let backendID = "cohere"
    static let legacyV1ModelID = "Muesli-HQ/cohere-transcribe-coreml-mixed-precision"

    static var isSupportedHardware: Bool {
        #if arch(arm64)
        if #available(macOS 15, *) { return true }
        #endif
        return false
    }

    static var supportsMetal4Runtime: Bool {
        #if arch(arm64)
        if #available(macOS 26, *) { return true }
        #endif
        return false
    }

    static var prefersMetal4Runtime: Bool {
        supportsMetal4Runtime
            && ProcessInfo.processInfo.environment["MUESLI_COHERE_RUNTIME"]?.lowercased() != "mlx"
    }

    var option: BackendOption {
        switch self {
        case .standard:
            return BackendOption(
                backend: Self.backendID,
                model: rawValue,
                label: "Cohere Transcribe 2",
                sizeLabel: "~2.2 GB",
                description: "High-accuracy multilingual speech recognition across 14 languages with automatic language detection, disfluency cleanup, and word timestamps.",
                recommended: true
            )
        case .nano:
            return BackendOption(
                backend: Self.backendID,
                model: rawValue,
                label: "Cohere Transcribe 2 Nano",
                sizeLabel: "~480 MB",
                description: "Fast, lightweight 450M multilingual model across 14 languages with automatic language detection and word timestamps for dictation and meetings.",
                recommended: false
            )
        }
    }

    var tierLabel: String {
        switch self {
        case .standard: return "Standard (2B)"
        case .nano: return "Nano (450M)"
        }
    }

    var cacheFolderName: String {
        switch self {
        case .standard: return "cohere-transcribe-2.0-mlx-8bit"
        case .nano: return "cohere-transcribe-2.0-nano-mlx-8bit"
        }
    }

    var revision: String {
        switch self {
        case .standard: return "e5b639f03a38bd7c001d0c586724822cbd8740b9"
        case .nano: return "9bd937936d9fedc146260b06459d912168f26ed0"
        }
    }

    var dictationSlot: DictationModelSlot {
        DictationModelSlot.slot(id: rawValue)!
    }

    var metalRepository: String {
        dictationSlot.bundled.repo
    }

    var metalCacheFolderName: String {
        switch self {
        case .standard: return "cohere-transcribe-2.0-metal-q8q4"
        case .nano: return "cohere-transcribe-2.0-nano-metal-q8q4"
        }
    }

    var metalRevision: String {
        dictationSlot.bundled.revision
    }

    static func resolved(_ rawValue: String?) -> CohereTranscribeModel {
        guard let raw = rawValue?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return .standard
        }
        let normalized = raw.hasPrefix("phequals/") ? "Muesli-HQ/" + raw.dropFirst(9) : raw
        if let match = CohereTranscribeModel(rawValue: normalized) {
            return match
        }
        return .standard
    }

    func mlxPlan(modelsRoot: URL = ManagedASRModelPlans.fluidAudioModelsRoot()) -> ManagedASRModelPlan {
        let files = [
            "config.json",
            "model.safetensors",
            "tokenizer.json",
            "alignment_tokenizer.json",
            "cohere_mel_filterbank.bin",
            "cohere_mel_window.bin",
            "LICENSE",
        ]
        return ManagedASRModelPlan(
            modelID: cacheFolderName,
            repository: rawValue,
            revision: revision,
            cacheDirectory: modelsRoot.appendingPathComponent(cacheFolderName),
            selections: [.init(includedPaths: Set(files))],
            requiredArtifactAlternatives: files.map { [$0] }
        )
    }

    func metalPlan(modelsRoot: URL = ManagedASRModelPlans.fluidAudioModelsRoot()) -> ManagedASRModelPlan {
        let files = dictationSlot.bundled.files.map(\.path)
        return ManagedASRModelPlan(
            modelID: metalCacheFolderName,
            repository: metalRepository,
            revision: metalRevision,
            cacheDirectory: modelsRoot.appendingPathComponent(metalCacheFolderName),
            selections: [.init(includedPaths: Set(files))],
            requiredArtifactAlternatives: files.map { [$0] }
        )
    }

    func isMetalAvailableLocally(
        modelsRoot: URL = ManagedASRModelPlans.fluidAudioModelsRoot(),
        fileManager: FileManager = .default
    ) -> Bool {
        let metalDir = metalPlan(modelsRoot: modelsRoot).cacheDirectory
        return metalPlan(modelsRoot: modelsRoot).isAvailableLocally(fileManager: fileManager)
            || DictationModelInstallation.installedRelease(
                for: dictationSlot,
                in: metalDir,
                includeLegacyMLX: false,
                fileManager: fileManager
            ) != nil
    }

    func plan(modelsRoot: URL = ManagedASRModelPlans.fluidAudioModelsRoot()) -> ManagedASRModelPlan {
        Self.prefersMetal4Runtime ? metalPlan(modelsRoot: modelsRoot) : mlxPlan(modelsRoot: modelsRoot)
    }
}

enum CohereTranscribeLanguage: String, CaseIterable, Codable, Sendable {
    case auto = "auto"
    case english = "en"
    case french = "fr"
    case german = "de"
    case spanish = "es"
    case italian = "it"
    case portuguese = "pt"
    case dutch = "nl"
    case polish = "pl"
    case greek = "el"
    case arabic = "ar"
    case japanese = "ja"
    case chinese = "zh"
    case chineseTraditional = "zh-TW"
    case vietnamese = "vi"
    case korean = "ko"

    static let defaultLanguage: Self = .auto

    var label: String {
        switch self {
        case .auto: return "Auto-detect"
        case .english: return "English"
        case .french: return "French"
        case .german: return "German"
        case .spanish: return "Spanish"
        case .italian: return "Italian"
        case .portuguese: return "Portuguese"
        case .dutch: return "Dutch"
        case .polish: return "Polish"
        case .greek: return "Greek"
        case .arabic: return "Arabic"
        case .japanese: return "Japanese"
        case .chinese: return "Chinese"
        case .chineseTraditional: return "Chinese (Traditional)"
        case .vietnamese: return "Vietnamese"
        case .korean: return "Korean"
        }
    }

    var promptTokenId: Int32 {
        switch self {
        case .auto: return 21
        case .english: return 62
        case .french: return 69
        case .german: return 76
        case .spanish: return 169
        case .italian: return 97
        case .portuguese: return 149
        case .dutch: return 60
        case .polish: return 148
        case .greek: return 77
        case .arabic: return 28
        case .japanese: return 98
        case .chinese, .chineseTraditional: return 50
        case .vietnamese: return 194
        case .korean: return 110
        }
    }

    func promptIds(mode: CohereTranscribeMode = .clean) -> [Int32] {
        [
            CohereTranscribeConfig.promptPrefixTokenId,
            CohereTranscribeConfig.startOfContextTokenId,
            CohereTranscribeConfig.startOfTranscriptTokenId,
            CohereTranscribeConfig.punctuationTokenId,
            mode.tokenId,
            promptTokenId,
        ]
    }

    var promptIds: [Int32] {
        promptIds(mode: .clean)
    }

    static func resolved(_ rawValue: String?) -> Self {
        if ChineseTranscriptionOutput.isTraditional(rawValue) { return .chineseTraditional }
        let normalized = rawValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard let normalized, let language = Self(rawValue: normalized) else {
            return defaultLanguage
        }
        return language
    }

    var metalLanguageCode: String {
        switch self {
        case .chineseTraditional: return "zh"
        default: return rawValue
        }
    }

    static func resolvedCode(_ rawValue: String?) -> String {
        resolved(rawValue).rawValue
    }
}

private enum CohereTranscribeConfig {
    static let envOverride = "MUESLI_COHERE_MODEL_DIR"
    static let melFilterFile = "cohere_mel_filterbank.bin"
    static let melWindowFile = "cohere_mel_window.bin"
    static let tokenizerFile = "tokenizer.json"
    static let alignmentTokenizerFile = "alignment_tokenizer.json"

    static let promptPrefixTokenId: Int32 = 13764
    static let startOfContextTokenId: Int32 = 7
    static let startOfTranscriptTokenId: Int32 = 4
    static let punctuationTokenId: Int32 = 5
    static let maxSeqLen = 512

    static let sampleRate = 16_000
    static let nFFT = 512
    static let hopLength = 160
    static let nMels = 128
    static let winLength = 400
    static let maxAudioSamples = 35 * 16_000
    static let encoderFrameSeconds = 0.08 // 8x subsampling * 10ms hop
}

// MARK: - Model Store

enum CohereTranscribeModelStore {
    static func plan(
        for model: CohereTranscribeModel = .standard,
        modelsRoot: URL = ManagedASRModelPlans.fluidAudioModelsRoot()
    ) -> ManagedASRModelPlan {
        model.plan(modelsRoot: modelsRoot)
    }

    static func cacheDirectory(
        for model: CohereTranscribeModel = .standard,
        modelsRoot: URL = ManagedASRModelPlans.fluidAudioModelsRoot()
    ) -> URL {
        if let override = ProcessInfo.processInfo.environment[CohereTranscribeConfig.envOverride], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return plan(for: model, modelsRoot: modelsRoot).cacheDirectory
    }

    static func legacyV1CacheDirectory() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/muesli/models", isDirectory: true)
            .appendingPathComponent("cohere-transcribe-coreml-mixed-precision", isDirectory: true)
    }

    static func isMetalBundle(at directory: URL, fileManager: FileManager = .default) -> Bool {
        fileManager.fileExists(atPath: directory.appendingPathComponent("weights.bin").path)
            && fileManager.fileExists(atPath: directory.appendingPathComponent("index.json").path)
            && fileManager.fileExists(atPath: directory.appendingPathComponent("vocab.json").path)
            && fileManager.fileExists(atPath: directory.appendingPathComponent("alignment.json").path)
    }

    static func isMLXBundle(at directory: URL, fileManager: FileManager = .default) -> Bool {
        fileManager.fileExists(atPath: directory.appendingPathComponent("model.safetensors").path)
            && fileManager.fileExists(atPath: directory.appendingPathComponent("config.json").path)
    }

    static func isAvailableLocally(
        model: CohereTranscribeModel = .standard,
        modelsRoot: URL = ManagedASRModelPlans.fluidAudioModelsRoot(),
        fileManager: FileManager = .default
    ) -> Bool {
        if let override = ProcessInfo.processInfo.environment[CohereTranscribeConfig.envOverride], !override.isEmpty {
            let dir = URL(fileURLWithPath: override, isDirectory: true)
            return isMetalBundle(at: dir, fileManager: fileManager)
                || isMLXBundle(at: dir, fileManager: fileManager)
        }
        if CohereTranscribeModel.prefersMetal4Runtime {
            if model.isMetalAvailableLocally(modelsRoot: modelsRoot, fileManager: fileManager) {
                return true
            }
            return model.mlxPlan(modelsRoot: modelsRoot).isAvailableLocally(fileManager: fileManager)
        }
        return model.mlxPlan(modelsRoot: modelsRoot).isAvailableLocally(fileManager: fileManager)
    }

    private static let metalCommitLock = NSLock()

    static func prepareFreshMetalStagingIfNeeded(
        for model: CohereTranscribeModel,
        release: DictationModelRelease,
        slot: DictationModelSlot,
        modelsRoot: URL,
        fileManager: FileManager = .default
    ) throws -> URL? {
        metalCommitLock.lock()
        defer { metalCommitLock.unlock() }
        if model.isMetalAvailableLocally(modelsRoot: modelsRoot, fileManager: fileManager)
            || model.mlxPlan(modelsRoot: modelsRoot).isAvailableLocally(fileManager: fileManager) {
            return nil
        }
        return try DictationModelInstallation.prepareStaging(
            for: release,
            liveDirectory: slot.liveDirectory(modelsRoot: modelsRoot),
            installed: nil,
            fileManager: fileManager
        )
    }

    static func commitMetalReleaseIfNeeded(
        _ release: DictationModelRelease,
        slot: DictationModelSlot,
        staging: URL,
        liveDirectory: URL,
        fileManager: FileManager = .default
    ) throws {
        metalCommitLock.lock()
        defer { metalCommitLock.unlock() }
        if DictationModelInstallation.installedRelease(
            for: slot,
            in: liveDirectory,
            includeLegacyMLX: false,
            fileManager: fileManager
        ) != nil {
            try? fileManager.removeItem(at: staging)
            return
        }
        try DictationModelInstallation.commit(
            release,
            staging: staging,
            liveDirectory: liveDirectory,
            fileManager: fileManager
        )
    }

    static func resolvedDirectory(
        for model: CohereTranscribeModel = .standard,
        modelsRoot: URL = ManagedASRModelPlans.fluidAudioModelsRoot(),
        allowDownload: Bool = true,
        progress: ((Double, String?) -> Void)? = nil,
        progressSnapshot: ModelDownloadProgressHandler? = nil,
        coordinator: ModelDownloadCoordinator = .shared,
        fileManager: FileManager = .default
    ) async throws -> URL {
        if let override = ProcessInfo.processInfo.environment[CohereTranscribeConfig.envOverride], !override.isEmpty {
            let dir = URL(fileURLWithPath: override, isDirectory: true)
            if !allowDownload, !isAvailableLocally(model: model, modelsRoot: modelsRoot, fileManager: fileManager) {
                throw NSError(domain: "CohereTranscribe", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "\(model.option.label) is not downloaded.",
                ])
            }
            return dir
        }
        if CohereTranscribeModel.prefersMetal4Runtime {
            let metalPlan = model.metalPlan(modelsRoot: modelsRoot)
            if model.isMetalAvailableLocally(modelsRoot: modelsRoot, fileManager: fileManager) {
                return metalPlan.cacheDirectory
            }
            // Keep an already-installed legacy MLX bundle working without triggering a surprise
            // multi-GB Metal download on launch; the Models page offers an opt-in Metal 4 update.
            let fallbackMLXPlan = model.mlxPlan(modelsRoot: modelsRoot)
            if fallbackMLXPlan.isAvailableLocally(fileManager: fileManager) {
                return fallbackMLXPlan.cacheDirectory
            }
            if !allowDownload || ManagedASRModelDownloader.localOnly {
                throw NSError(domain: "CohereTranscribe", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "\(model.option.label) is not downloaded.",
                ])
            }
            let slot = model.dictationSlot
            let release = slot.bundled
            let live = slot.liveDirectory(modelsRoot: modelsRoot)
            guard let staging = try prepareFreshMetalStagingIfNeeded(
                for: model,
                release: release,
                slot: slot,
                modelsRoot: modelsRoot,
                fileManager: fileManager
            ) else {
                if model.isMetalAvailableLocally(modelsRoot: modelsRoot, fileManager: fileManager) {
                    return live
                }
                return fallbackMLXPlan.cacheDirectory
            }
            try await coordinator.download(
                release.manifest(id: slot.cacheFolderName),
                to: staging
            ) { snapshot in
                progressSnapshot?(snapshot)
                if let fraction = snapshot.fractionCompleted {
                    progress?(fraction, snapshot.message)
                }
            }
            try Task.checkCancellation()
            try commitMetalReleaseIfNeeded(
                release,
                slot: slot,
                staging: staging,
                liveDirectory: live,
                fileManager: fileManager
            )
            return live
        }
        let mlxPlan = model.mlxPlan(modelsRoot: modelsRoot)
        if mlxPlan.isAvailableLocally(fileManager: fileManager) {
            return mlxPlan.cacheDirectory
        }
        if !allowDownload {
            throw NSError(domain: "CohereTranscribe", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "\(model.option.label) is not downloaded.",
            ])
        }
        return try await ManagedASRModelDownloader.downloadIfNeeded(
            mlxPlan,
            progress: progress,
            progressSnapshot: progressSnapshot,
            coordinator: coordinator
        )
    }

    static func deleteArtifacts(
        for model: CohereTranscribeModel = .standard,
        modelsRoot: URL = ManagedASRModelPlans.fluidAudioModelsRoot(),
        fileManager: FileManager = .default
    ) throws {
        let metalDir = model.metalPlan(modelsRoot: modelsRoot).cacheDirectory
        try model.metalPlan(modelsRoot: modelsRoot).delete(fileManager: fileManager)
        for auxiliary in DictationModelInstallation.auxiliaryDirectories(of: metalDir, fileManager: fileManager) {
            try? fileManager.removeItem(at: auxiliary)
        }
        try model.mlxPlan(modelsRoot: modelsRoot).delete(fileManager: fileManager)
        if model == .standard {
            let legacy = legacyV1CacheDirectory()
            if fileManager.fileExists(atPath: legacy.path) {
                try? fileManager.removeItem(at: legacy)
            }
        }
    }
}

// MARK: - Mel Spectrogram

/// Exact NeMo-style log-mel extractor returning row-major `[nFrames, 128]` float32.
private final class CohereMelSpectrogram {
    private let filterBank: [Float] // [128, 257]
    private let window: [Float]     // [400]
    private let nMels = CohereTranscribeConfig.nMels
    private let nFFT = CohereTranscribeConfig.nFFT
    private let nBins = CohereTranscribeConfig.nFFT / 2 + 1
    private let hop = CohereTranscribeConfig.hopLength
    private let winLength = CohereTranscribeConfig.winLength
    private let fftSetup: FFTSetup
    private let fftLog2n: vDSP_Length = 9
    private static let preemph: Float = 0.97
    private static let logZeroGuard: Float = 5.960464477539063e-08 // 2^-24
    private static let ditherConstant: Float = 1e-05

    init(directory: URL) throws {
        let fbURL = directory.appendingPathComponent(CohereTranscribeConfig.melFilterFile)
        let fbData = try Data(contentsOf: fbURL)
        let fbCount = nMels * nBins
        let expectedFBBytes = fbCount * MemoryLayout<Float>.stride
        guard fbData.count >= expectedFBBytes else {
            throw NSError(domain: "CohereTranscribe", code: 21, userInfo: [
                NSLocalizedDescriptionKey: "Mel filterbank file too small: \(fbData.count) < \(expectedFBBytes)",
            ])
        }
        self.filterBank = fbData.withUnsafeBytes { raw in
            Array(raw.bindMemory(to: Float.self).prefix(fbCount))
        }

        let winURL = directory.appendingPathComponent(CohereTranscribeConfig.melWindowFile)
        let winData = try Data(contentsOf: winURL)
        let winCount = winLength
        let expectedWinBytes = winCount * MemoryLayout<Float>.stride
        guard winData.count >= expectedWinBytes else {
            throw NSError(domain: "CohereTranscribe", code: 22, userInfo: [
                NSLocalizedDescriptionKey: "Mel window file too small: \(winData.count) < \(expectedWinBytes)",
            ])
        }
        self.window = winData.withUnsafeBytes { raw in
            Array(raw.bindMemory(to: Float.self).prefix(winCount))
        }

        guard let setup = vDSP_create_fftsetup(fftLog2n, FFTRadix(kFFTRadix2)) else {
            throw NSError(domain: "CohereTranscribe", code: 23, userInfo: [
                NSLocalizedDescriptionKey: "Failed to create FFT setup for nFFT=\(nFFT)",
            ])
        }
        self.fftSetup = setup
    }

    deinit {
        vDSP_destroy_fftsetup(fftSetup)
    }

    func compute(audio: [Float]) -> (data: [Float], frames: Int) {
        let count = audio.count
        guard count > 0 else { return ([], 0) }
        var preemph = [Float](repeating: 0, count: count)
        preemph[0] = audio[0]
        if count > 1 {
            var negCoeff = -Self.preemph
            audio.withUnsafeBufferPointer { audioBuf in
                preemph.withUnsafeMutableBufferPointer { outBuf in
                    vDSP_vsmul(audioBuf.baseAddress!, 1, &negCoeff, outBuf.baseAddress! + 1, 1, vDSP_Length(count - 1))
                    vDSP_vadd(outBuf.baseAddress! + 1, 1, audioBuf.baseAddress! + 1, 1, outBuf.baseAddress! + 1, 1, vDSP_Length(count - 1))
                }
            }
        }

        let pad = nFFT / 2
        var padded = [Float](repeating: 0, count: pad + count + pad)
        _ = preemph.withUnsafeBufferPointer { src in
            padded.withUnsafeMutableBufferPointer { dst in
                memcpy(dst.baseAddress! + pad, src.baseAddress!, count * MemoryLayout<Float>.stride)
            }
        }

        let nRealFrames = min(1 + (padded.count - nFFT) / hop, 3500)
        var frame = [Float](repeating: 0, count: nFFT)
        let halfN = nFFT / 2
        var realPart = [Float](repeating: 0, count: halfN)
        var imagPart = [Float](repeating: 0, count: halfN)
        var powerSpec = [Float](repeating: 0, count: nRealFrames * nBins)
        var reSq = [Float](repeating: 0, count: halfN - 1)
        var imSq = [Float](repeating: 0, count: halfN - 1)

        padded.withUnsafeBufferPointer { paddedBuf in
            for f in 0..<nRealFrames {
                let start = f * hop
                frame.withUnsafeMutableBufferPointer { frameBuf in
                    vDSP_vmul(paddedBuf.baseAddress! + start, 1, window, 1, frameBuf.baseAddress!, 1, vDSP_Length(winLength))
                    vDSP_vclr(frameBuf.baseAddress! + winLength, 1, vDSP_Length(nFFT - winLength))
                }
                realPart.withUnsafeMutableBufferPointer { rBuf in
                    imagPart.withUnsafeMutableBufferPointer { iBuf in
                        var splitComplex = DSPSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                        frame.withUnsafeBufferPointer { frameBuf in
                            frameBuf.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: halfN) { complexPtr in
                                vDSP_ctoz(complexPtr, 2, &splitComplex, 1, vDSP_Length(halfN))
                            }
                        }
                        vDSP_fft_zrip(fftSetup, &splitComplex, 1, fftLog2n, FFTDirection(kFFTDirection_Forward))
                        // vDSP_fft_zrip scales output by 2.0, so power is 4x; divide by 4 to match torch.stft power.
                        var inv4: Float = 0.25
                        let psRow = f * nBins
                        powerSpec.withUnsafeMutableBufferPointer { psBuf in
                            let dst = psBuf.baseAddress! + psRow
                            dst[0] = rBuf[0] * rBuf[0] * 0.25
                            dst[halfN] = iBuf[0] * iBuf[0] * 0.25
                            vDSP_vsq(rBuf.baseAddress! + 1, 1, &reSq, 1, vDSP_Length(halfN - 1))
                            vDSP_vsq(iBuf.baseAddress! + 1, 1, &imSq, 1, vDSP_Length(halfN - 1))
                            vDSP_vadd(reSq, 1, imSq, 1, dst + 1, 1, vDSP_Length(halfN - 1))
                            vDSP_vsmul(dst + 1, 1, &inv4, dst + 1, 1, vDSP_Length(halfN - 1))
                        }
                    }
                }
            }
        }

        var powerSpecT = [Float](repeating: 0, count: nBins * nRealFrames)
        vDSP_mtrans(powerSpec, 1, &powerSpecT, 1, vDSP_Length(nBins), vDSP_Length(nRealFrames))

        var melRaw = [Float](repeating: 0, count: nMels * nRealFrames)
        vDSP_mmul(filterBank, 1, powerSpecT, 1, &melRaw, 1,
                  vDSP_Length(nMels), vDSP_Length(nRealFrames), vDSP_Length(nBins))

        var guardVal = Self.logZeroGuard
        var logMel = [Float](repeating: 0, count: nMels * nRealFrames)
        vDSP_vsadd(melRaw, 1, &guardVal, &logMel, 1, vDSP_Length(nMels * nRealFrames))
        var vecLen = Int32(nMels * nRealFrames)
        vvlogf(&logMel, logMel, &vecLen)

        var normMel = [Float](repeating: 0, count: nMels * nRealFrames)
        let nrf = vDSP_Length(nRealFrames)
        let invNm1 = 1.0 / Float(max(nRealFrames - 1, 1))
        var centered = [Float](repeating: 0, count: nRealFrames)
        for m in 0..<nMels {
            let offset = m * nRealFrames
            var mean: Float = 0
            logMel.withUnsafeBufferPointer { vDSP_meanv($0.baseAddress! + offset, 1, &mean, nrf) }
            var negMean = -mean
            logMel.withUnsafeBufferPointer { vDSP_vsadd($0.baseAddress! + offset, 1, &negMean, &centered, 1, nrf) }
            var sumSq: Float = 0
            vDSP_dotpr(centered, 1, centered, 1, &sumSq, nrf)
            var invStd = 1.0 / (sqrtf(sumSq * invNm1) + Self.ditherConstant)
            normMel.withUnsafeMutableBufferPointer { buf in
                vDSP_vsmul(centered, 1, &invStd, buf.baseAddress! + offset, 1, nrf)
            }
        }

        var out = [Float](repeating: 0, count: nRealFrames * nMels)
        vDSP_mtrans(normMel, 1, &out, 1, vDSP_Length(nRealFrames), vDSP_Length(nMels))
        return (out, nRealFrames)
    }
}

// MARK: - Tokenizer

final class CohereV2Tokenizer {
    private let idToToken: [String]
    private let specialIDs: Set<Int>

    init(url: URL) throws {
        let data = try Data(contentsOf: url)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let model = root["model"] as? [String: Any],
              let vocab = model["vocab"] as? [String: Int] else {
            throw NSError(domain: "CohereTranscribe", code: 20, userInfo: [
                NSLocalizedDescriptionKey: "Failed to parse Cohere 2.0 tokenizer.json",
            ])
        }
        var maxID = vocab.values.max() ?? 0
        var specials = Set<Int>()
        let added = root["added_tokens"] as? [[String: Any]] ?? []
        for item in added {
            if let id = item["id"] as? Int {
                maxID = max(maxID, id)
                if (item["special"] as? Bool) == true {
                    specials.insert(id)
                }
            }
        }
        var table = [String](repeating: "", count: maxID + 1)
        for (tok, id) in vocab where id >= 0 && id < table.count {
            table[id] = tok
        }
        for item in added {
            if let id = item["id"] as? Int, let content = item["content"] as? String, id >= 0 && id < table.count {
                table[id] = content
            }
        }
        self.idToToken = table
        self.specialIDs = specials
    }

    func piece(for id: Int) -> String? {
        guard id >= 0 && id < idToToken.count, !specialIDs.contains(id) else { return nil }
        return idToToken[id]
    }

    func decode(_ ids: [Int32]) -> String {
        var raw = ""
        raw.reserveCapacity(ids.count * 4)
        for id in ids {
            if let p = piece(for: Int(id)) {
                raw += p
            }
        }
        return CohereTranscribeUtils.decodeByteFallback(raw)
            .replacingOccurrences(of: "\u{2581}", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Audio Loading (16 kHz Mono Float32)

private func loadCohereMono16kAudio(from url: URL) throws -> [Float] {
    if let wav = try? WavReader.readFloatMonoWAV(from: url), wav.sampleRate == CohereTranscribeConfig.sampleRate {
        return wav.samples
    }
    let file = try AVAudioFile(forReading: url)
    let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: Double(CohereTranscribeConfig.sampleRate),
        channels: 1,
        interleaved: false
    )!
    let srcFormat = file.processingFormat
    let srcFrames = AVAudioFrameCount(file.length)
    guard srcFrames > 0 else { return [] }
    guard let srcBuffer = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: srcFrames) else { return [] }
    try file.read(into: srcBuffer)
    if srcFormat.sampleRate == targetFormat.sampleRate && srcFormat.channelCount == 1 && srcFormat.commonFormat == .pcmFormatFloat32,
       let ch = srcBuffer.floatChannelData?[0] {
        return Array(UnsafeBufferPointer(start: ch, count: Int(srcBuffer.frameLength)))
    }
    guard let converter = AVAudioConverter(from: srcFormat, to: targetFormat) else { return [] }
    let ratio = targetFormat.sampleRate / srcFormat.sampleRate
    let outCapacity = AVAudioFrameCount(ceil(Double(srcBuffer.frameLength) * ratio)) + 64
    guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else { return [] }
    var error: NSError?
    var provided = false
    converter.convert(to: outBuffer, error: &error) { _, outStatus in
        if provided {
            outStatus.pointee = .endOfStream
            return nil
        }
        provided = true
        outStatus.pointee = .haveData
        return srcBuffer
    }
    if let error { throw error }
    guard let ch = outBuffer.floatChannelData?[0] else { return [] }
    return Array(UnsafeBufferPointer(start: ch, count: Int(outBuffer.frameLength)))
}

// MARK: - MLX Metadata & Engine

#if arch(arm64)
private struct CohereV2Meta: Decodable {
    struct Encoder: Decodable {
        let hidden_size: Int
        let num_hidden_layers: Int
        let num_attention_heads: Int
        let intermediate_size: Int
        let rms_norm_eps: Float
        let rope_theta: Float
        let conv_kernel_size: Int
        let subsampling_factor: Int
        let subsampling_conv_channels: Int
        let num_mel_bins: Int
    }
    struct Decoder: Decodable {
        let vocab_size: Int
        let hidden_size: Int
        let num_hidden_layers: Int
        let num_attention_heads: Int
        let num_key_value_heads: Int
        let head_dim: Int
        let intermediate_size: Int
        let rms_norm_eps: Float
        let rope_theta: Float
        let eos_token_id: Int
        let bos_token_id: Int
        let pad_token_id: Int
        let decoder_start_token_id: Int
    }
    struct Alignment: Decodable {
        let word_timestamp_layer: Int
        let vocab_size: Int
        let word_boundary_layer: Int
        let hidden_size: Int
        let kernel_size: Int
        let word_boundary_dilations: [Int]
    }
    struct Quant: Decodable {
        let bits: Int
        let group_size: Int
        let mode: String
    }
    let encoder: Encoder
    let decoder: Decoder
    let alignment: Alignment?
    let quantization: Quant?
}

@available(macOS 15, *)
private final class CohereV2MLXEngine {
    let model: CohereTranscribeModel
    private let meta: CohereV2Meta
    private let w: [String: MLXArray]
    private let qBits: Int
    private let qGroup: Int
    private let mel: CohereMelSpectrogram
    private let tokenizer: CohereV2Tokenizer
    private let alignmentTokenizer: CohereV2Tokenizer?
    private typealias KV = (MLXArray, MLXArray)

    init(model: CohereTranscribeModel, directory: URL) throws {
        Memory.cacheLimit = 512 * 1024 * 1024
        self.model = model
        let cfgData = try Data(contentsOf: directory.appendingPathComponent("config.json"))
        self.meta = try JSONDecoder().decode(CohereV2Meta.self, from: cfgData)
        self.qBits = meta.quantization?.bits ?? 0
        self.qGroup = meta.quantization?.group_size ?? 64
        self.mel = try CohereMelSpectrogram(directory: directory)
        self.tokenizer = try CohereV2Tokenizer(url: directory.appendingPathComponent(CohereTranscribeConfig.tokenizerFile))
        let alignTokURL = directory.appendingPathComponent(CohereTranscribeConfig.alignmentTokenizerFile)
        self.alignmentTokenizer = FileManager.default.fileExists(atPath: alignTokURL.path)
            ? try? CohereV2Tokenizer(url: alignTokURL)
            : nil
        self.w = try loadArrays(url: directory.appendingPathComponent("model.safetensors"))
        eval(Array(w.values))
    }

    deinit {
        Memory.clearCache()
    }

    @inline(__always)
    private func linear(_ x: MLXArray, _ prefix: String, hasBias: Bool = false) -> MLXArray {
        let y: MLXArray
        if qBits > 0, let scales = w[prefix + ".scales"], let biases = w[prefix + ".biases"] {
            y = quantizedMM(x, w[prefix + ".weight"]!, scales: scales, biases: biases,
                            transpose: true, groupSize: qGroup, bits: qBits, mode: .affine)
        } else {
            y = matmul(x, w[prefix + ".weight"]!.T)
        }
        return hasBias ? (y + w[prefix + ".bias"]!) : y
    }

    @inline(__always)
    private func rmsNorm(_ x: MLXArray, _ prefix: String, eps: Float) -> MLXArray {
        MLXFast.rmsNorm(x, weight: w[prefix + ".weight"]!, eps: eps)
    }

    private func encode(_ melData: [Float], frames: Int, captureCTC: Bool) throws -> (projected: MLXArray, ctcFrames: [Int32]?) {
        let ec = meta.encoder
        let eps = ec.rms_norm_eps
        let heads = ec.num_attention_heads
        let headDim = ec.hidden_size / heads
        let scale = Float(1.0 / sqrt(Double(headDim)))
        let tsLayer = captureCTC ? meta.alignment?.word_timestamp_layer : nil

        var x = MLXArray(melData, [1, frames, ec.num_mel_bins, 1]).asType(.float16)
        x = silu(conv2d(x, w["enc.sub.conv.0.weight"]!, stride: [2, 2], padding: [1, 1]) + w["enc.sub.conv.0.bias"]!)
        x = conv2d(x, w["enc.sub.conv.2.weight"]!, stride: [2, 2], padding: [1, 1], groups: ec.subsampling_conv_channels) + w["enc.sub.conv.2.bias"]!
        x = silu(conv2d(x, w["enc.sub.conv.3.weight"]!, stride: [1, 1], padding: [0, 0]) + w["enc.sub.conv.3.bias"]!)
        x = conv2d(x, w["enc.sub.conv.5.weight"]!, stride: [2, 2], padding: [1, 1], groups: ec.subsampling_conv_channels) + w["enc.sub.conv.5.bias"]!
        x = silu(conv2d(x, w["enc.sub.conv.6.weight"]!, stride: [1, 1], padding: [0, 0]) + w["enc.sub.conv.6.bias"]!)

        let tOut = x.dim(1)
        x = x.transposed(0, 1, 3, 2).reshaped(1, tOut, -1)
        x = linear(x, "enc.sub.out", hasBias: true)

        var ctcFrames: [Int32]?
        for i in 0..<ec.num_hidden_layers {
            try Task.checkCancellation()
            let p = "enc.layers.\(i)"

            let n1 = rmsNorm(x, p + ".norm_ff1", eps: eps)
            let ff1 = linear(silu(linear(n1, p + ".ff1.gate_proj", hasBias: true)) * linear(n1, p + ".ff1.up_proj", hasBias: true),
                             p + ".ff1.down_proj", hasBias: true)
            x = x + Float(0.5) * ff1

            let na = rmsNorm(x, p + ".norm_attn", eps: eps)
            var q = rmsNorm(linear(na, p + ".attn.q_proj").reshaped(1, tOut, heads, headDim), p + ".attn.q_norm", eps: eps).transposed(0, 2, 1, 3)
            var k = rmsNorm(linear(na, p + ".attn.k_proj").reshaped(1, tOut, heads, headDim), p + ".attn.k_norm", eps: eps).transposed(0, 2, 1, 3)
            let v = linear(na, p + ".attn.v_proj").reshaped(1, tOut, heads, headDim).transposed(0, 2, 1, 3)
            q = MLXFast.RoPE(q, dimensions: headDim, traditional: false, base: ec.rope_theta, scale: 1.0, offset: 0)
            k = MLXFast.RoPE(k, dimensions: headDim, traditional: false, base: ec.rope_theta, scale: 1.0, offset: 0)
            let a = MLXFast.scaledDotProductAttention(queries: q, keys: k, values: v, scale: scale, mask: .none)
                .transposed(0, 2, 1, 3).reshaped(1, tOut, ec.hidden_size)
            x = x + linear(a, p + ".attn.o_proj", hasBias: true)

            let nc = rmsNorm(x, p + ".norm_conv", eps: eps)
            let pw1 = linear(nc, p + ".conv.pw1", hasBias: true)
            let halves = pw1.split(parts: 2, axis: -1)
            var h = halves[0] * sigmoid(halves[1])
            let pad = (ec.conv_kernel_size - 1) / 2
            h = conv1d(h, w[p + ".conv.dw.weight"]!, stride: 1, padding: pad, groups: ec.hidden_size) + w[p + ".conv.dw.bias"]!
            h = silu(h)
            x = x + linear(h, p + ".conv.pw2", hasBias: true)

            let n2 = rmsNorm(x, p + ".norm_ff2", eps: eps)
            let ff2 = linear(silu(linear(n2, p + ".ff2.gate_proj", hasBias: true)) * linear(n2, p + ".ff2.up_proj", hasBias: true),
                             p + ".ff2.down_proj", hasBias: true)
            x = x + Float(0.5) * ff2

            if let tsLayer, i == tsLayer, w["align.ctc.weight"] != nil {
                let logits = linear(x, "align.ctc", hasBias: true).squeezed(axis: 0)
                let ids = argMax(logits, axis: -1).asType(.int32)
                eval(ids)
                ctcFrames = ids.asArray(Int32.self)
            }
            if (i + 1) % 8 == 0 { eval(x) }
        }

        x = rmsNorm(x, "enc.final_norm", eps: eps)
        let projected = linear(x, "enc.bridge")
        eval(projected)
        return (projected, ctcFrames)
    }

    private func decodeWordTimings(from ctcFrames: [Int32], chunkOffsetSeconds: Double) -> [SpeechSegment] {
        guard let alignCfg = meta.alignment, let alignTok = alignmentTokenizer else { return [] }
        let blankId = Int32(alignCfg.vocab_size - 1)
        let frameSec = CohereTranscribeConfig.encoderFrameSeconds

        var words: [SpeechSegment] = []
        var curText = ""
        var curStartFrame = -1
        var curEndFrame = -1
        var prevId: Int32 = -1

        func flushWord() {
            let decoded = CohereTranscribeUtils.decodeByteFallback(curText)
                .replacingOccurrences(of: "\u{2581}", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !decoded.isEmpty && curStartFrame >= 0 {
                let start = chunkOffsetSeconds + Double(curStartFrame) * frameSec
                let end = chunkOffsetSeconds + Double(curEndFrame + 1) * frameSec
                words.append(SpeechSegment(start: start, end: max(end, start + frameSec), text: decoded))
            }
            curText = ""
            curStartFrame = -1
            curEndFrame = -1
        }

        for (frameIdx, id) in ctcFrames.enumerated() {
            if id == blankId {
                prevId = id
                continue
            }
            if id == prevId {
                if curStartFrame >= 0 { curEndFrame = frameIdx }
                continue
            }
            prevId = id
            guard let piece = alignTok.piece(for: Int(id)), !piece.isEmpty else { continue }
            if piece.hasPrefix("\u{2581}") {
                flushWord()
                curText = piece
                curStartFrame = frameIdx
                curEndFrame = frameIdx
            } else {
                if curStartFrame < 0 { curStartFrame = frameIdx }
                curText += piece
                curEndFrame = frameIdx
            }
        }
        flushWord()
        return words
    }

    private func precomputeCrossKV(_ encOut: MLXArray) -> [KV] {
        let dc = meta.decoder
        let heads = dc.num_attention_heads
        let headDim = dc.head_dim
        let eps = dc.rms_norm_eps
        let srcLen = encOut.dim(1)
        var cross: [KV] = []
        cross.reserveCapacity(dc.num_hidden_layers)
        for i in 0..<dc.num_hidden_layers {
            let p = "dec.layers.\(i).cross_attn"
            let k = rmsNorm(linear(encOut, p + ".k_proj").reshaped(1, srcLen, heads, headDim), p + ".k_norm", eps: eps).transposed(0, 2, 1, 3)
            let v = linear(encOut, p + ".v_proj").reshaped(1, srcLen, heads, headDim).transposed(0, 2, 1, 3)
            cross.append((k, v))
        }
        eval(cross.flatMap { [$0.0, $0.1] })
        return cross
    }

    private func decodeStep(_ ids: [Int32], offset: Int, cross: [KV], cache: [KV]?) -> (MLXArray, [KV]) {
        let dc = meta.decoder
        let heads = dc.num_attention_heads
        let kvHeads = dc.num_key_value_heads
        let headDim = dc.head_dim
        let eps = dc.rms_norm_eps
        let scale = Float(1.0 / sqrt(Double(headDim)))
        let seqLen = ids.count

        let embed = w["dec.embed_tokens.weight"]!
        var x = embed[MLXArray(ids, [1, seqLen])]
        var nextCache: [KV] = []
        nextCache.reserveCapacity(dc.num_hidden_layers)

        for i in 0..<dc.num_hidden_layers {
            let p = "dec.layers.\(i)"

            let ns = rmsNorm(x, p + ".self_norm", eps: eps)
            var q = rmsNorm(linear(ns, p + ".self_attn.q_proj").reshaped(1, seqLen, heads, headDim), p + ".self_attn.q_norm", eps: eps).transposed(0, 2, 1, 3)
            var k = rmsNorm(linear(ns, p + ".self_attn.k_proj").reshaped(1, seqLen, kvHeads, headDim), p + ".self_attn.k_norm", eps: eps).transposed(0, 2, 1, 3)
            var v = linear(ns, p + ".self_attn.v_proj").reshaped(1, seqLen, kvHeads, headDim).transposed(0, 2, 1, 3)
            q = MLXFast.RoPE(q, dimensions: headDim, traditional: false, base: dc.rope_theta, scale: 1.0, offset: offset)
            k = MLXFast.RoPE(k, dimensions: headDim, traditional: false, base: dc.rope_theta, scale: 1.0, offset: offset)
            if let cache {
                k = concatenated([cache[i].0, k], axis: 2)
                v = concatenated([cache[i].1, v], axis: 2)
            }
            nextCache.append((k, v))
            let sa = MLXFast.scaledDotProductAttention(queries: q, keys: k, values: v, scale: scale,
                                                       mask: seqLen > 1 ? .causal : .none)
                .transposed(0, 2, 1, 3).reshaped(1, seqLen, dc.hidden_size)
            x = x + linear(sa, p + ".self_attn.o_proj")

            let nc = rmsNorm(x, p + ".cross_norm", eps: eps)
            let cq = rmsNorm(linear(nc, p + ".cross_attn.q_proj").reshaped(1, seqLen, heads, headDim), p + ".cross_attn.q_norm", eps: eps).transposed(0, 2, 1, 3)
            let ca = MLXFast.scaledDotProductAttention(queries: cq, keys: cross[i].0, values: cross[i].1, scale: scale, mask: .none)
                .transposed(0, 2, 1, 3).reshaped(1, seqLen, dc.hidden_size)
            x = x + linear(ca, p + ".cross_attn.o_proj")

            let nf = rmsNorm(x, p + ".ffn_norm", eps: eps)
            let ff = linear(silu(linear(nf, p + ".ffn.gate_proj")) * linear(nf, p + ".ffn.up_proj"), p + ".ffn.down_proj")
            x = x + ff
        }

        let lastHidden = rmsNorm(x[0..., (seqLen - 1)..<seqLen, 0...], "dec.final_norm", eps: eps)
        let logits = matmul(lastHidden, embed.T).squeezed(axes: [0, 1])
        return (logits, nextCache)
    }

    func warmup() throws {
        defer { Memory.clearCache() }
        let silence = [Float](repeating: 0, count: CohereTranscribeConfig.sampleRate / 2)
        let (melData, frames) = mel.compute(audio: silence)
        guard frames > 0 else { return }
        let (encOut, _) = try encode(melData, frames: frames, captureCTC: false)
        let cross = precomputeCrossKV(encOut)
        let prompt = CohereTranscribeLanguage.defaultLanguage.promptIds(mode: .clean)
        let (logits, _) = decodeStep(prompt, offset: 0, cross: cross, cache: nil)
        _ = argMax(logits, axis: -1).item(Int32.self)
    }

    private static func isSilentChunk(_ slice: ArraySlice<Float>, thresholdRMS: Float = 1e-4) -> Bool {
        guard !slice.isEmpty else { return true }
        var sumSq: Float = 0
        slice.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            vDSP_svesq(base, 1, &sumSq, vDSP_Length(buf.count))
        }
        let rms = sqrt(sumSq / Float(slice.count))
        return !rms.isFinite || rms < thresholdRMS
    }

    func transcribe(
        samples: [Float],
        language: CohereTranscribeLanguage,
        mode: CohereTranscribeMode,
        wordTiming: Bool,
        convertChineseOutput: Bool = true
    ) throws -> SpeechTranscriptionResult {
        defer { Memory.clearCache() }
        guard !samples.isEmpty else {
            return SpeechTranscriptionResult(text: "", segments: [])
        }

        let maxSamples = CohereTranscribeConfig.maxAudioSamples
        let chunkRanges = CohereTranscribeUtils.pauseAlignedChunkRanges(
            samples: samples,
            maxChunkSamples: maxSamples
        )
        let chunks: [(slice: ArraySlice<Float>, startSample: Int)] = chunkRanges.map { range in
            (samples[range], range.lowerBound)
        }

        let prompt = language.promptIds(mode: mode)
        let eos = Int32(meta.decoder.eos_token_id)

        var chunkTexts: [String] = []
        var allWords: [SpeechSegment] = []

        for chunk in chunks {
            try Task.checkCancellation()
            if Self.isSilentChunk(chunk.slice) { continue }
            let (melData, frames) = mel.compute(audio: Array(chunk.slice))
            guard frames > 0 else { continue }
            let (encOut, ctcFrames) = try encode(melData, frames: frames, captureCTC: wordTiming)
            let cross = precomputeCrossKV(encOut)

            var (logits, cache) = decodeStep(prompt, offset: 0, cross: cross, cache: nil)
            var nextTok = argMax(logits, axis: -1).item(Int32.self)
            var offset = prompt.count
            var generated: [Int32] = []
            while nextTok != eos && generated.count < CohereTranscribeConfig.maxSeqLen {
                try Task.checkCancellation()
                generated.append(nextTok)
                let step = decodeStep([nextTok], offset: offset, cross: cross, cache: cache)
                logits = step.0
                cache = step.1
                offset += 1
                nextTok = argMax(logits, axis: -1).item(Int32.self)
            }

            let text = CohereTranscribeUtils.cleanTranscript(tokenizer.decode(generated))
            if !text.isEmpty { chunkTexts.append(text) }

            if wordTiming, let ctcFrames {
                let chunkStartSec = Double(chunk.startSample) / Double(CohereTranscribeConfig.sampleRate)
                let chunkWords = decodeWordTimings(from: ctcFrames, chunkOffsetSeconds: chunkStartSec)
                allWords.append(contentsOf: chunkWords)
            }
        }

        let merged = CohereTranscribeUtils.joinChunkTranscripts(chunkTexts)
        let duration = Double(samples.count) / Double(CohereTranscribeConfig.sampleRate)
        let segments = merged.isEmpty ? [] : [SpeechSegment(start: 0, end: duration, text: merged)]
        let result = SpeechTranscriptionResult(
            text: merged,
            segments: segments,
            words: wordTiming && !allWords.isEmpty ? allWords : nil
        )
        return convertChineseOutput
            ? result.convertingChineseOutput(language: language.rawValue)
            : result
    }
}
private final class CohereV2MetalEngine {
    let model: CohereTranscribeModel
    private let engine: CohereMetal.Engine

    init(model: CohereTranscribeModel, directory: URL) throws {
        self.model = model
        self.engine = try CohereMetal.Engine(folder: directory)
        if let df = engine.dflash {
            fputs("[muesli-native] Cohere Metal 4 loaded \(model.metalCacheFolderName) with DFlash 2 (S=\(df.proposals))\n", stderr)
        }
    }

    func warmup() throws {
        try engine.keepWarm()
        // Pre-compile Alignment.metal and load alignment.json during background warmup
        // so the first live dictation or timestamped transcription has zero lazy-init stall.
        _ = try? engine.align([Float](repeating: 0.01, count: 1600), text: "a", language: "en")
    }

    func keepWarm() throws {
        try engine.keepWarm()
    }

    func transcribe(
        samples: [Float],
        language: CohereTranscribeLanguage,
        mode: CohereTranscribeMode,
        wordTiming: Bool,
        convertChineseOutput: Bool = true
    ) throws -> SpeechTranscriptionResult {
        guard !samples.isEmpty else {
            return SpeechTranscriptionResult(text: "", segments: [])
        }
        let metalMode: CohereMetal.Engine.Mode = mode == .verbatim ? .verbatim : .clean
        let langCode = language.metalLanguageCode
        let duration = Double(samples.count) / Double(CohereTranscribeConfig.sampleRate)

        let rawText: String
        let words: [SpeechSegment]?
        if wordTiming {
            let timed = try engine.transcribe(samples, mode: metalMode, language: langCode, timestamps: true)
            rawText = CohereTranscribeUtils.cleanTranscript(timed.text)
            let mapped = timed.words.map { SpeechSegment(start: $0.start, end: $0.end, text: $0.text) }
            words = mapped.isEmpty ? nil : mapped
        } else {
            let (text, _) = try engine.transcribe(samples, mode: metalMode, language: langCode)
            rawText = CohereTranscribeUtils.cleanTranscript(text)
            words = nil
        }

        let segments = rawText.isEmpty ? [] : [SpeechSegment(start: 0, end: duration, text: rawText)]
        let result = SpeechTranscriptionResult(text: rawText, segments: segments, words: words)
        return convertChineseOutput
            ? result.convertingChineseOutput(language: language.rawValue)
            : result
    }
}
#endif

// MARK: - Transcriber Actor

@available(macOS 15, *)
actor CohereTranscribeTranscriber {
    enum TranscriberError: LocalizedError {
        case modelsNotLoaded
        case unsupportedHardware

        var errorDescription: String? {
            switch self {
            case .modelsNotLoaded:
                return "Cohere Transcribe 2 models are not loaded."
            case .unsupportedHardware:
                return "Cohere Transcribe 2 requires Apple Silicon on macOS 15 or later."
            }
        }
    }

    #if arch(arm64)
    private enum LoadedEngine {
        case metal(CohereV2MetalEngine)
        case mlx(CohereV2MLXEngine)

        var model: CohereTranscribeModel {
            switch self {
            case .metal(let e): return e.model
            case .mlx(let e): return e.model
            }
        }

        func warmup() throws {
            switch self {
            case .metal(let e): try e.warmup()
            case .mlx(let e): try e.warmup()
            }
        }

        /// Returns whether the engine supports this; MLX does not.
        func keepWarm() throws -> Bool {
            switch self {
            case .metal(let e):
                try e.keepWarm()
                return true
            case .mlx:
                return false
            }
        }

        func transcribe(
            samples: [Float],
            language: CohereTranscribeLanguage,
            mode: CohereTranscribeMode,
            wordTiming: Bool,
            convertChineseOutput: Bool = true
        ) throws -> SpeechTranscriptionResult {
            switch self {
            case .metal(let e):
                return try e.transcribe(
                    samples: samples,
                    language: language,
                    mode: mode,
                    wordTiming: wordTiming,
                    convertChineseOutput: convertChineseOutput
                )
            case .mlx(let e):
                return try e.transcribe(
                    samples: samples,
                    language: language,
                    mode: mode,
                    wordTiming: wordTiming,
                    convertChineseOutput: convertChineseOutput
                )
            }
        }
    }

    private var engine: LoadedEngine?
    #endif

    func prepare(
        model: CohereTranscribeModel = .standard,
        allowDownload: Bool = true,
        progress: ((Double, String?) -> Void)? = nil,
        progressSnapshot: ModelDownloadProgressHandler? = nil,
        warmup: Bool = false
    ) async throws {
        #if arch(arm64)
        if let engine, engine.model == model {
            if warmup {
                _ = try? engine.keepWarm()
            }
            return
        }
        engine = nil
        Memory.clearCache()
        let directory = try await CohereTranscribeModelStore.resolvedDirectory(
            for: model,
            allowDownload: allowDownload,
            progress: progress,
            progressSnapshot: progressSnapshot
        )
        try Task.checkCancellation()
        let fresh: LoadedEngine
        if CohereTranscribeModel.supportsMetal4Runtime && CohereTranscribeModelStore.isMetalBundle(at: directory) {
            do {
                fresh = .metal(try CohereV2MetalEngine(model: model, directory: directory))
                let supersededMLX = model.mlxPlan()
                if supersededMLX.isAvailableLocally() {
                    try? supersededMLX.delete()
                }
            } catch {
                let fallbackMLX = model.mlxPlan()
                if fallbackMLX.isAvailableLocally() {
                    fresh = .mlx(try CohereV2MLXEngine(model: model, directory: fallbackMLX.cacheDirectory))
                } else {
                    throw error
                }
            }
        } else {
            fresh = .mlx(try CohereV2MLXEngine(model: model, directory: directory))
        }
        if warmup {
            try Task.checkCancellation()
            try fresh.warmup()
        }
        engine = fresh
        #else
        throw TranscriberError.unsupportedHardware
        #endif
    }

    /// Live previews reuse the loaded engine or reload validated local files; they never download.
    func transcribePreview(
        samples: [Float],
        model: CohereTranscribeModel = .standard,
        language: CohereTranscribeLanguage = .defaultLanguage,
        requiresWordTimings: Bool = true,
        convertChineseOutput: Bool = false
    ) async throws -> BufferedTranscriptionWindow {
        #if arch(arm64)
        try Task.checkCancellation()
        if engine == nil || engine?.model != model {
            try await prepare(model: model, allowDownload: false)
        }
        try Task.checkCancellation()
        guard let engine else { throw TranscriberError.modelsNotLoaded }
        let result = try engine.transcribe(
            samples: samples,
            language: language,
            mode: .clean,
            wordTiming: requiresWordTimings,
            convertChineseOutput: convertChineseOutput
        )
        try Task.checkCancellation()
        guard requiresWordTimings else {
            return BufferedTranscriptionWindow(text: result.text, words: [])
        }
        return try CohereTranscribeUtils.alignPreviewWindow(
            text: result.text,
            ctcWords: result.words ?? [],
            sampleCount: samples.count
        )
        #else
        throw TranscriberError.unsupportedHardware
        #endif
    }

    func transcribe(
        wavURL: URL,
        model: CohereTranscribeModel = .standard,
        language: CohereTranscribeLanguage = .defaultLanguage,
        mode: CohereTranscribeMode = .clean,
        wordTiming: Bool = false,
        convertChineseOutput: Bool = true
    ) async throws -> SpeechTranscriptionResult {
        #if arch(arm64)
        if engine == nil || engine?.model != model {
            try await prepare(model: model)
        }
        guard let engine else { throw TranscriberError.modelsNotLoaded }
        let samples = try loadCohereMono16kAudio(from: wavURL)
        return try engine.transcribe(
            samples: samples,
            language: language,
            mode: mode,
            wordTiming: wordTiming,
            convertChineseOutput: convertChineseOutput
        )
        #else
        throw TranscriberError.unsupportedHardware
        #endif
    }

    /// Brings the GPU back up to speed before a transcription that is about to start.
    /// Never loads a model. Returns whether the warm-up ran: false if the model is not loaded,
    /// its engine does not support this, or the pass failed.
    @discardableResult
    func keepWarmIfLoaded(model: CohereTranscribeModel) -> Bool {
        #if arch(arm64)
        guard let engine, engine.model == model else { return false }
        return (try? engine.keepWarm()) ?? false
        #else
        return false
        #endif
    }

    func shutdown() {
        #if arch(arm64)
        engine = nil
        Memory.clearCache()
        #endif
    }
}
