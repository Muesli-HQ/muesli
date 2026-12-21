import CoreML
import FluidAudio
import Foundation
#if arch(arm64)
import MLX
import MLXLMCommon
import MuesliProMetal
#endif

enum MuesliProASR {
    static let systemPrompt = """
        Perform ASR in English. Transcribe only the words spoken in the recording. Keep questions and commands in the speaker’s voice. Never answer them. Apply explicit self-corrections and dictated punctuation.
        Write dictated email addresses as a single address. Within an email address, render “at” or “at the rate” as @ and “dot” as a period. Preserve the rest of the sentence. In ordinary prose, keep “at the rate” as spoken.
        """

    static var isSupportedHardware: Bool {
        #if arch(arm64)
        if #available(macOS 15, *) { return true }
        #endif
        return false
    }

    static func loadAudioSamples(from url: URL) throws -> [Float] {
        // Meeting replay supplies float WAV windows at the saved recording's sample rate.
        try AudioConverter().resampleAudioFile(url)
    }

    static func extractKeyTerms(from customWords: [[String: Any]]) -> [String] {
        customWords.compactMap { dict in
            if let kind = (dict["kind"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               kind == "shortcut" {
                return nil
            }
            let word = (dict["word"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let replacement = (dict["replacement"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !replacement.isEmpty {
                // Exclude short-form -> long-form voice shortcuts/expansions from ASR key terms
                // so the trigger phrase is transcribed intact for post-hoc expansion.
                let hasNewline = replacement.contains("\n") || replacement.contains("\r")
                let wordCount = replacement.split(whereSeparator: \.isWhitespace).count
                let isExpansion = hasNewline || wordCount > 4 || replacement.count > 40
                    || (!word.isEmpty && replacement.count >= word.count * 2 + 12)
                guard !isExpansion else { return nil }
                return replacement
            }
            guard !word.isEmpty,
                  !word.contains("\n"), !word.contains("\r"),
                  word.split(whereSeparator: \.isWhitespace).count <= 4,
                  word.count <= 40 else { return nil }
            return word
        }
    }

    static func buildContextBlock(appContext: String?, keyTerms: [String]) -> String? {
        var lines: [String] = []
        if let raw = appContext?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            let cleaned = raw
                .replacingOccurrences(of: "<APP-CONTEXT>", with: "")
                .replacingOccurrences(of: "</APP-CONTEXT>", with: "")
                .replacingOccurrences(of: "<|", with: "")
                .replacingOccurrences(of: "|>", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty {
                lines.append(cleaned)
            }
        }
        var seen = Set<String>()
        var terms: [String] = []
        var totalChars = 0
        for rawTerm in keyTerms {
            let t = rawTerm
                .replacingOccurrences(of: "<|", with: "")
                .replacingOccurrences(of: "|>", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { continue }
            let key = t.lowercased()
            guard seen.insert(key).inserted else { continue }
            if terms.count >= 60 || totalChars + t.count > 600 { break }
            terms.append(t)
            totalChars += t.count + 2
        }
        if !terms.isEmpty {
            lines.append("Key terms: " + terms.joined(separator: ", "))
        }
        guard !lines.isEmpty else { return nil }
        return "<APP-CONTEXT>\n" + lines.joined(separator: "\n") + "\n</APP-CONTEXT>"
    }

    static func prepare(model: MuesliProASRModel, warmup: Bool = false) async throws {
        #if arch(arm64)
        if #available(macOS 15, *) {
            try await MuesliProASRRuntime.shared.prepare(model: model, warmup: warmup)
            return
        }
        #endif
        throw CocoaError(.featureUnsupported)
    }

    static func unload() async {
        #if arch(arm64)
        if #available(macOS 15, *) {
            await MuesliProASRRuntime.shared.unload()
        }
        #endif
    }

    static func transcribe(
        url: URL,
        model: MuesliProASRModel,
        cleanup: Bool,
        appContext: String? = nil,
        keyTerms: [String] = []
    ) async throws -> String {
        #if arch(arm64)
        if #available(macOS 15, *) {
            let contextBlock = cleanup ? buildContextBlock(appContext: appContext, keyTerms: keyTerms) : nil
            return try await MuesliProASRRuntime.shared.transcribe(
                url, model: model, cleanup: cleanup, contextBlock: contextBlock
            )
        }
        #endif
        throw CocoaError(.featureUnsupported)
    }
}

#if arch(arm64)
@available(macOS 15, *)
final class MuesliProASRDecoder {
    private static let suppressedTokens: [Int32] = [125031, 125032, 125012, 125015]
    private static let mlxCacheLimitBytes = 64 * 1024 * 1024

    private struct LayerSnapshot {
        let cacheType: any KVCache.Type
        let state: [MLXArray]
        let metaState: [String]
        let offset: Int
    }

    private let network: MuesliProASRNetwork
    private let tokenizer: MuesliProASRTokenizer
    private let embedDType: DType
    private let suffixPrefixEmbeds: MLXArray
    private let lastSuffixToken: Int32
    private let suppressIds: MLXArray
    private let negInf: MLXArray
    private var prefixCacheByInstructions: [String: [LayerSnapshot]] = [:]

    init(directory: URL) throws {
        Memory.cacheLimit = Self.mlxCacheLimitBytes
        let data = try Data(contentsOf: directory.appendingPathComponent("config.json"))
        let config = try JSONDecoder().decode(MuesliProASRConfiguration.self, from: data)
        guard config.hiddenSize == MuesliProASRConfig.hiddenSize, config.tieWordEmbeddings else {
            throw MuesliProASRError.invalidModel("Expected a tied 2048-wide Muesli Pro ASR checkpoint.")
        }
        network = MuesliProASRNetwork(config)
        let base = try JSONDecoder().decode(BaseConfiguration.self, from: data)
        try loadWeights(modelDirectory: directory, model: network, perLayerQuantization: base.perLayerQuantization)
        tokenizer = try MuesliProASRTokenizer(url: directory.appendingPathComponent("tokenizer.json"))

        let suffix = tokenizer.encode("<|im_end|>\n<|im_start|>assistant\n")
        guard let last = suffix.last else {
            throw MuesliProASRError.invalidModel("Failed to tokenize assistant prompt suffix.")
        }
        let table = network.model.embedTokens
        let suffixEmbeds = table(MLXArray(suffix.dropLast().map { $0 }))
        eval(suffixEmbeds)
        self.embedDType = suffixEmbeds.dtype
        self.suffixPrefixEmbeds = suffixEmbeds
        self.lastSuffixToken = last
        self.suppressIds = MLXArray(Self.suppressedTokens)
        self.negInf = MLXArray(Array(repeating: -Float.infinity, count: Self.suppressedTokens.count))
            .asType(suffixEmbeds.dtype)
    }

    private func restoredPrefixCache(for instructions: String) throws -> [KVCache] {
        let snapshots: [LayerSnapshot]
        if let existing = prefixCacheByInstructions[instructions] {
            snapshots = existing
        } else {
            let systemPrefix = "<|startoftext|><|im_start|>system\n" + instructions + "<|im_end|>\n<|im_start|>user\n"
            let prefixIds = tokenizer.encode(systemPrefix)
            let fresh = try network.newCache(parameters: nil)
            let prefixEmbeds = network.model.embedTokens(MLXArray(prefixIds))
            _ = network.model(embeddings: prefixEmbeds.expandedDimensions(axis: 0), cache: fresh)
            eval(fresh)
            let captured = fresh.map { layer in
                LayerSnapshot(
                    cacheType: type(of: layer),
                    state: layer.state,
                    metaState: layer.metaState,
                    offset: layer.offset
                )
            }
            if prefixCacheByInstructions.count >= 4 {
                prefixCacheByInstructions.removeAll(keepingCapacity: true)
            }
            prefixCacheByInstructions[instructions] = captured
            snapshots = captured
        }
        return try snapshots.map { snap in
            let restored = try snap.cacheType.restore(state: snap.state, metaState: snap.metaState)
            if let mamba = restored as? MambaCache, restored.offset == 0, snap.offset > 0 {
                mamba.advance(snap.offset)
            }
            return restored
        }
    }

    private func nextTokenArray(for inputToken: MLXArray, cache: [KVCache]) -> MLXArray {
        let stepLogits = network(inputToken.reshaped(1, 1), cache: cache)
            .squeezed(axes: [0, 1])
        stepLogits[suppressIds] = negInf
        return argMax(stepLogits, axis: -1)
    }

    func warmup(encoderRows: [Float16], instructions: String) throws {
        let cache = try restoredPrefixCache(for: instructions)
        let audio = MLXArray(encoderRows).reshaped(-1, MuesliProASRConfig.hiddenSize).asType(embedDType)
        let prefill = concatenated([audio, suffixPrefixEmbeds])
        _ = network.model(embeddings: prefill.expandedDimensions(axis: 0), cache: cache)
        _ = nextTokenArray(for: MLXArray([lastSuffixToken]), cache: cache).item(Int32.self)
    }

    func decode(_ rows: [Float16], instructions: String, contextBlock: String? = nil) throws -> String {
        let cache = try restoredPrefixCache(for: instructions)
        let audio = MLXArray(rows).reshaped(-1, MuesliProASRConfig.hiddenSize).asType(embedDType)
        let prefill: MLXArray
        if let ctx = contextBlock?.trimmingCharacters(in: .whitespacesAndNewlines), !ctx.isEmpty {
            let ctxIds = tokenizer.encode(ctx + "\n\n")
            let ctxEmbeds = network.model.embedTokens(MLXArray(ctxIds))
            prefill = concatenated([ctxEmbeds, audio, suffixPrefixEmbeds])
        } else {
            prefill = concatenated([audio, suffixPrefixEmbeds])
        }
        _ = network.model(embeddings: prefill.expandedDimensions(axis: 0), cache: cache)

        let audioTokens = rows.count / MuesliProASRConfig.hiddenSize
        let outputLimit = min(MuesliProASRConfig.maxTranscriptTokens, audioTokens * 2 + 32)
        guard outputLimit > 0 else { return "" }

        var output: [Int32] = []
        output.reserveCapacity(min(outputLimit, 256))

        // Pipeline step t+1 on the GPU via `asyncEval` while the CPU reads token t.
        var currentToken = nextTokenArray(for: MLXArray([lastSuffixToken]), cache: cache)
        asyncEval(currentToken)

        while output.count < outputLimit {
            try Task.checkCancellation()
            let nextToken = output.count + 1 < outputLimit
                ? nextTokenArray(for: currentToken, cache: cache)
                : nil
            if let nextToken {
                asyncEval(nextToken)
            }
            let id = currentToken.item(Int32.self)
            if MuesliProASRConfig.Token.eos.contains(id) {
                return tokenizer.decode(output, skipSpecial: false).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            output.append(id)
            guard let nextToken else { break }
            currentToken = nextToken
        }
        throw MuesliProASRError.processingFailed("The dictation exceeded the output limit.")
    }
}

@available(macOS 26, *)
private final class MuesliProMetalDecoder {
    private let engine: MuesliProMetalEngine
    private let tokenizer: MuesliProASRTokenizer
    private let suffixPrefixIds: [Int32]
    private let lastSuffixToken: Int32
    private var prefixIdsByInstructions: [String: [Int32]] = [:]

    init(directory: URL) throws {
        self.engine = try MuesliProMetalEngine(folder: directory)
        self.tokenizer = try MuesliProASRTokenizer(url: directory.appendingPathComponent("tokenizer.json"))
        let suffix = tokenizer.encode("<|im_end|>\n<|im_start|>assistant\n")
        guard let last = suffix.last else {
            throw MuesliProASRError.invalidModel("Failed to tokenize assistant prompt suffix.")
        }
        self.suffixPrefixIds = Array(suffix.dropLast())
        self.lastSuffixToken = last
    }

    private func systemPrefixIds(for instructions: String) -> [Int32] {
        if let cached = prefixIdsByInstructions[instructions] { return cached }
        let systemPrefix = "<|startoftext|><|im_start|>system\n" + instructions + "<|im_end|>\n<|im_start|>user\n"
        let ids = tokenizer.encode(systemPrefix)
        if prefixIdsByInstructions.count >= 4 {
            prefixIdsByInstructions.removeAll(keepingCapacity: true)
        }
        prefixIdsByInstructions[instructions] = ids
        return ids
    }

    func warmup(encoderRows: [Float16], instructions: String) throws {
        try engine.warmup(
            audioRows: encoderRows,
            systemPrefixIds: systemPrefixIds(for: instructions),
            suffixPrefixIds: suffixPrefixIds,
            lastSuffixToken: lastSuffixToken,
            eosTokens: (MuesliProASRConfig.Token.imEnd, MuesliProASRConfig.Token.textEnd)
        )
    }

    func decode(_ rows: [Float16], instructions: String, contextBlock: String? = nil) throws -> String {
        let audioTokens = rows.count / MuesliProASRConfig.hiddenSize
        let outputLimit = min(MuesliProASRConfig.maxTranscriptTokens, audioTokens * 2 + 32)
        guard outputLimit > 0 else { return "" }

        let prefixIds = systemPrefixIds(for: instructions)
        let maxContextTokens = max(
            0,
            MuesliProMetalEngine.maxSupportedSequenceLength
                - prefixIds.count
                - audioTokens
                - suffixPrefixIds.count
                - outputLimit
                - 1
        )
        let contextIds: [Int32]
        if let ctx = contextBlock?.trimmingCharacters(in: .whitespacesAndNewlines), !ctx.isEmpty, maxContextTokens > 0 {
            let encoded = tokenizer.encode(ctx + "\n\n")
            if encoded.count <= maxContextTokens {
                contextIds = encoded
            } else {
                let closingTag = tokenizer.encode("\n</APP-CONTEXT>\n\n")
                if maxContextTokens > closingTag.count {
                    contextIds = Array(encoded.prefix(maxContextTokens - closingTag.count)) + closingTag
                } else {
                    contextIds = Array(encoded.prefix(maxContextTokens))
                }
            }
        } else {
            contextIds = []
        }

        do {
            let output = try engine.decode(
                audioRows: rows,
                systemPrefixIds: prefixIds,
                contextIds: contextIds,
                suffixPrefixIds: suffixPrefixIds,
                lastSuffixToken: lastSuffixToken,
                eosTokens: (MuesliProASRConfig.Token.imEnd, MuesliProASRConfig.Token.textEnd),
                maxOutputTokens: outputLimit
            )
            return tokenizer.decode(output, skipSpecial: false).trimmingCharacters(in: .whitespacesAndNewlines)
        } catch MuesliProMetalError.outputLimitExceeded {
            throw MuesliProASRError.processingFailed("The dictation exceeded the output limit.")
        }
    }
}

@available(macOS 15, *)
actor MuesliProASRRuntime {
    static let shared = MuesliProASRRuntime()

    private enum LoadedDecoder {
        case metal(AnyObject) // MuesliProMetalDecoder (macOS 26+)
        case mlx(MuesliProASRDecoder)

        var isMLX: Bool {
            if case .mlx = self { return true }
            return false
        }

        func warmup(encoderRows: [Float16], instructions: String) throws {
            switch self {
            case .metal(let obj):
                if #available(macOS 26, *), let decoder = obj as? MuesliProMetalDecoder {
                    try decoder.warmup(encoderRows: encoderRows, instructions: instructions)
                }
            case .mlx(let decoder):
                try decoder.warmup(encoderRows: encoderRows, instructions: instructions)
            }
        }

        func decode(_ rows: [Float16], instructions: String, contextBlock: String? = nil) throws -> String {
            switch self {
            case .metal(let obj):
                if #available(macOS 26, *), let decoder = obj as? MuesliProMetalDecoder {
                    return try decoder.decode(rows, instructions: instructions, contextBlock: contextBlock)
                }
                throw MuesliProASRError.processingFailed("Metal 4 decoder unavailable on this macOS version.")
            case .mlx(let decoder):
                return try decoder.decode(rows, instructions: instructions, contextBlock: contextBlock)
            }
        }
    }

    private struct Loaded {
        let model: MuesliProASRModel
        let encoder: MuesliProASREncoder
        let decoder: LoadedDecoder
        var warmedUp = false
    }

    private let logMel = MuesliProASRLogMel()
    private var loaded: Loaded?
    private var processing = false

    private func loadEncoder() throws -> MuesliProASREncoder {
        try autoreleasepool {
            guard let root = MuesliProASRModel.resolvedEncoderDirectory() else {
                throw MuesliProASRError.modelNotFound("AudioEncoder-fp16.mlmodelc")
            }
            let encoderURL = root.appendingPathComponent("coreml/AudioEncoder-fp16.mlmodelc")
            var encoders: [Int: MLModel] = [:]
            for n in MuesliProASRConfig.offlineEncoderTokens {
                let options = MLModelConfiguration()
                options.computeUnits = .cpuAndGPU
                options.functionName = "n\(n)"
                encoders[n] = try MLModel(contentsOf: encoderURL, configuration: options)
            }
            return try MuesliProASREncoder(models: encoders)
        }
    }

    private func loadDecoder(for model: MuesliProASRModel) throws -> LoadedDecoder {
        guard let decoderDir = model.resolvedDecoderDirectory() else {
            throw MuesliProASRError.modelNotFound(model.decoderPlan().modelID)
        }
        if #available(macOS 26, *),
           MuesliProASRModel.prefersMetal4Runtime,
           MuesliProASRModel.isMetalBundle(at: decoderDir) {
            do {
                let metalDecoder = try MuesliProMetalDecoder(directory: decoderDir)
                let supersededMLX = model.mlxDecoderPlan()
                if supersededMLX.isAvailableLocally() {
                    try? supersededMLX.delete()
                }
                return .metal(metalDecoder)
            } catch {
                let fallbackMLX = model.mlxDecoderPlan()
                if fallbackMLX.isAvailableLocally() {
                    return .mlx(try MuesliProASRDecoder(directory: fallbackMLX.cacheDirectory))
                }
                throw error
            }
        }
        return .mlx(try MuesliProASRDecoder(directory: decoderDir))
    }

    private func ensureLoaded(model: MuesliProASRModel) throws -> Loaded {
        if let loaded, loaded.model == model { return loaded }
        let existingEncoder = loaded?.encoder
        let previousWasMLX = loaded?.decoder.isMLX ?? false
        loaded = nil
        if previousWasMLX {
            Stream.gpu.synchronize()
            Memory.clearCache()
        }
        let decoder = try loadDecoder(for: model)
        let encoder = try existingEncoder ?? loadEncoder()
        let fresh = Loaded(model: model, encoder: encoder, decoder: decoder)
        loaded = fresh
        return fresh
    }

    func prepare(model: MuesliProASRModel, warmup: Bool = false) throws {
        let runtime = try ensureLoaded(model: model)
        guard warmup, !runtime.warmedUp else { return }
        try autoreleasepool {
            let silence = [Float](repeating: 0, count: MuesliProASRConfig.inputSampleRate / 2)
            let rows = try runtime.encoder.encode(logMel(silence[...]))
            try runtime.decoder.warmup(encoderRows: rows, instructions: MuesliProASR.systemPrompt)
        }
        loaded?.warmedUp = true
    }

    func unload() {
        autoreleasepool {
            let wasMLX = loaded?.decoder.isMLX ?? false
            if wasMLX {
                Stream.gpu.synchronize()
            }
            loaded = nil
            if wasMLX {
                Memory.clearCache()
            }
        }
    }

    func transcribe(
        _ url: URL,
        model: MuesliProASRModel,
        cleanup: Bool,
        contextBlock: String?
    ) async throws -> String {
        guard !processing else {
            throw MuesliProASRError.processingFailed("A dictation is already processing.")
        }
        processing = true
        defer { processing = false }
        let samples = try MuesliProASR.loadAudioSamples(from: url)
        guard !samples.isEmpty else {
            throw MuesliProASRError.processingFailed("The recording contains no audio samples.")
        }
        let runtime = try ensureLoaded(model: model)
        let instructions = cleanup ? MuesliProASR.systemPrompt : "Transcribe only the spoken words."
        let segments = MuesliProASRConfig.splitLongAudio(samples, sampleRate: MuesliProASRConfig.inputSampleRate)
        var parts: [String] = []
        for segment in segments {
            try Task.checkCancellation()
            guard !segment.isEmpty else { continue }
            let embeddings = try autoreleasepool {
                try runtime.encoder.encode(logMel(segment))
            }
            let piece = try runtime.decoder.decode(embeddings, instructions: instructions, contextBlock: contextBlock)
            if ["<tool_call>", "<function=", "<think>", "</think>"].contains(where: piece.contains) {
                throw MuesliProASRError.processingFailed("The model returned commentary instead of dictation.")
            }
            if !piece.isEmpty {
                parts.append(piece)
            }
        }
        return parts.joined(separator: " ")
    }
}
#endif
