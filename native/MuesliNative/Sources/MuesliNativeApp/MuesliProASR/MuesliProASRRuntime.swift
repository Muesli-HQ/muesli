import CoreML
import FluidAudio
import Foundation
#if arch(arm64)
import MLX
import MLXLMCommon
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

    static func prepare(model: MuesliProASRModel) async throws {
        #if arch(arm64)
        if #available(macOS 15, *) {
            try await MuesliProASRRuntime.shared.prepare(model: model)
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
    private let network: MuesliProASRNetwork
    private let tokenizer: MuesliProASRTokenizer

    init(directory: URL) throws {
        Memory.cacheLimit = 512 * 1024 * 1024
        let data = try Data(contentsOf: directory.appendingPathComponent("config.json"))
        let config = try JSONDecoder().decode(MuesliProASRConfiguration.self, from: data)
        guard config.hiddenSize == MuesliProASRConfig.hiddenSize, config.tieWordEmbeddings else {
            throw MuesliProASRError.invalidModel("Expected a tied 2048-wide Muesli Pro ASR checkpoint.")
        }
        network = MuesliProASRNetwork(config)
        let base = try JSONDecoder().decode(BaseConfiguration.self, from: data)
        try loadWeights(modelDirectory: directory, model: network, perLayerQuantization: base.perLayerQuantization)
        tokenizer = try MuesliProASRTokenizer(url: directory.appendingPathComponent("tokenizer.json"))
    }

    func decode(_ rows: [Float16], instructions: String, contextBlock: String? = nil) throws -> String {
        defer { Memory.clearCache() }
        var prefixText = "<|startoftext|><|im_start|>system\n" + instructions + "<|im_end|>\n<|im_start|>user\n"
        if let ctx = contextBlock?.trimmingCharacters(in: .whitespacesAndNewlines), !ctx.isEmpty {
            prefixText += ctx + "\n\n"
        }
        let prefix = tokenizer.encode(prefixText)
        let suffix = tokenizer.encode("<|im_end|>\n<|im_start|>assistant\n")
        let table = network.model.embedTokens
        let before = table(MLXArray(prefix))
        let audio = MLXArray(rows).reshaped(-1, MuesliProASRConfig.hiddenSize).asType(before.dtype)
        let cache = try network.newCache(parameters: nil)
        let prefill = concatenated([before, audio, table(MLXArray(suffix.dropLast().map { $0 }))])
        _ = network.model(embeddings: prefill.expandedDimensions(axis: 0), cache: cache)
        eval(cache)
        var token = suffix[suffix.count - 1]
        var output: [Int32] = []
        let audioTokens = rows.count / MuesliProASRConfig.hiddenSize
        let outputLimit = min(MuesliProASRConfig.maxTranscriptTokens, audioTokens * 2 + 32)
        let suppressIds = MLXArray(Self.suppressedTokens)
        let negInf = MLXArray(Array(repeating: Float(-1e9), count: Self.suppressedTokens.count))
        while output.count < outputLimit {
            try Task.checkCancellation()
            let stepLogits = network(MLXArray([token]).reshaped(1, 1), cache: cache)
                .squeezed(axes: [0, 1])
                .asType(.float32)
            stepLogits[suppressIds] = negInf
            token = argMax(stepLogits, axis: -1).item(Int32.self)
            if MuesliProASRConfig.Token.eos.contains(token) {
                return tokenizer.decode(output, skipSpecial: false).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            output.append(token)
        }
        throw MuesliProASRError.processingFailed("The dictation exceeded the output limit.")
    }
}

@available(macOS 15, *)
actor MuesliProASRRuntime {
    static let shared = MuesliProASRRuntime()

    private struct Loaded {
        let model: MuesliProASRModel
        let encoder: MuesliProASREncoder
        let decoder: MuesliProASRDecoder
    }

    private var loaded: Loaded?
    private var processing = false

    private func loadEncoder() throws -> MuesliProASREncoder {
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

    private func ensureLoaded(model: MuesliProASRModel) throws -> Loaded {
        if let loaded, loaded.model == model { return loaded }
        let existingEncoder = loaded?.encoder
        loaded = nil
        let decoderDir = model.decoderPlan().cacheDirectory
        let decoder = try MuesliProASRDecoder(directory: decoderDir)
        let encoder = try existingEncoder ?? loadEncoder()
        let fresh = Loaded(model: model, encoder: encoder, decoder: decoder)
        loaded = fresh
        return fresh
    }

    func prepare(model: MuesliProASRModel) throws {
        _ = try ensureLoaded(model: model)
    }

    func unload() {
        loaded = nil
        Memory.clearCache()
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
        let logMel = MuesliProASRLogMel()
        let instructions = cleanup ? MuesliProASR.systemPrompt : "Transcribe only the spoken words."
        let segments = MuesliProASRConfig.splitLongAudio(samples, sampleRate: MuesliProASRConfig.inputSampleRate)
        var parts: [String] = []
        for segment in segments {
            try Task.checkCancellation()
            guard !segment.isEmpty else { continue }
            let embeddings = try runtime.encoder.encode(logMel(segment))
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
