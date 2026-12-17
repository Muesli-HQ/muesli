import Foundation
import LFM3Metal
import MLXLMCommon
import PromptLookupDecoding
import Qwen35Metal

/// Pure-Swift Metal cleanup engine for Qwen3.5 (0.8B / 2B) and LFM3 (1.7B) models.
/// Reads existing MLX `model.safetensors` directly from disk; matches `CleanupMLXEvaluation.Result`.
actor CleanupMetalEvaluation {
    private enum Backend {
        case qwen35(Qwen35MetalEngine)
        case lfm3(LFM3MetalEngine)

        var eosTokenID: Int {
            switch self {
            case .qwen35(let e): return e.eosTokenID
            case .lfm3(let e): return e.eosTokenID
            }
        }

        var weightBufferBytes: Int {
            switch self {
            case .qwen35(let e): return e.weightBufferBytes
            case .lfm3(let e): return e.weightBufferBytes
            }
        }

        var isZeroCopyMmap: Bool {
            switch self {
            case .qwen35(let e): return e.isZeroCopyMmap
            case .lfm3(let e): return e.isZeroCopyMmap
            }
        }

        var prefillStepSize: Int {
            switch self {
            case .qwen35: return Qwen35MetalEngine.prefillChunkSize
            case .lfm3: return LFM3MetalEngine.prefillChunkSize
            }
        }

        func generate(
            promptTokens: [Int],
            stopTokenIDs: [Int],
            maxTokens: Int,
            cachePrefixLength: Int,
            draftSourceTokens: [Int],
            pldConfig: PromptLookupConfig
        ) throws -> (tokens: [Int], completedByStop: Bool, stopReason: String, prefillSeconds: Double, decodeSeconds: Double) {
            switch self {
            case .qwen35(let e):
                let gen = try e.generate(
                    promptTokens: promptTokens,
                    stopTokenIDs: stopTokenIDs,
                    maxTokens: maxTokens,
                    cachePrefixLength: cachePrefixLength,
                    draftSourceTokens: draftSourceTokens,
                    pldConfig: pldConfig
                )
                return (gen.tokens, gen.stopReason == .stop, gen.stopReason.rawValue, gen.prefillSeconds, gen.decodeSeconds)
            case .lfm3(let e):
                let gen = try e.generate(
                    promptTokens: promptTokens,
                    stopTokenIDs: stopTokenIDs,
                    maxTokens: maxTokens,
                    cachePrefixLength: cachePrefixLength,
                    draftSourceTokens: draftSourceTokens,
                    pldConfig: pldConfig
                )
                return (gen.tokens, gen.stopReason == .stop, gen.stopReason.rawValue, gen.prefillSeconds, gen.decodeSeconds)
            }
        }
    }

    private let backend: Backend
    private let tokenizer: any MLXLMCommon.Tokenizer
    private let model: CleanupMLXEvaluation.Model
    private let stopTokenIDs: [Int]
    private let staticPrefixLength: Int

    static func supports(_ model: CleanupMLXEvaluation.Model) -> Bool {
        switch model {
        case .qwen08, .qwen, .lfm3: return true
        default: return false
        }
    }

    static func capacityErrorDetails(_ error: Error) -> (promptTokens: Int, maxTokens: Int, capacity: Int)? {
        if case Qwen35MetalError.exceedsCapacity(let p, let m, let c) = error {
            return (p, m, c)
        }
        if case LFM3MetalError.exceedsCapacity(let p, let m, let c) = error {
            return (p, m, c)
        }
        return nil
    }

    static func isRuntimeError(_ error: Error) -> Bool {
        error is Qwen35MetalError || error is LFM3MetalError
    }

    init(directory: URL, descriptor: ManagedCleanupModel, model: CleanupMLXEvaluation.Model) async throws {
        try descriptor.validate(modelURL: directory.appendingPathComponent(descriptor.modelFilename))
        self.model = model
        self.tokenizer = try await CleanupHFTokenizerLoader().load(from: directory)
        try Task.checkCancellation()
        switch model {
        case .qwen08, .qwen:
            self.backend = .qwen35(try Qwen35MetalEngine(directory: directory))
        case .lfm3:
            self.backend = .lfm3(try LFM3MetalEngine(directory: directory))
        default:
            throw NSError(domain: "CleanupMetalEvaluation", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Unsupported Metal cleanup model \(model.rawValue)",
            ])
        }
        var stops: [Int] = []
        if let stopID = tokenizer.convertTokenToId(model.stop) {
            stops.append(stopID)
        }
        if !stops.contains(backend.eosTokenID) {
            stops.append(backend.eosTokenID)
        }
        self.stopTokenIDs = stops
        // Compute exact common system-prompt prefix length across different user inputs / app contexts.
        let pA = tokenizer.encode(text: model.prompt("A", context: nil), addSpecialTokens: false)
        let pB = tokenizer.encode(text: model.prompt("B", context: "Slack"), addSpecialTokens: false)
        var common = 0
        while common < pA.count && common < pB.count && pA[common] == pB[common] {
            common += 1
        }
        self.staticPrefixLength = common
    }

    var weightBufferBytes: Int { backend.weightBufferBytes }
    var isZeroCopyMmap: Bool { backend.isZeroCopyMmap }

    static func resolvedPLDConfig(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> PromptLookupConfig {
        var config = PromptLookupConfig.default
        if let raw = environment["MUESLI_CLEANUP_PLD"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           ["0", "false", "no", "off"].contains(raw) {
            config.maxDraftTokens = 0
            return config
        }
        if let rawK = environment["MUESLI_CLEANUP_PLD_K"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           let k = Int(rawK) {
            config.maxDraftTokens = max(0, min(15, k))
        }
        return config
    }

    func process(_ text: String, context: String?, maxTokens: Int = 1024) async throws -> CleanupMLXEvaluation.Result {
        let start = Date()
        let thermalBefore = ProcessInfo.processInfo.thermalState.rawValue
        let prompt = model.prompt(text, context: context)
        let ids = tokenizer.encode(text: prompt, addSpecialTokens: false)
        let pldConfig = Self.resolvedPLDConfig()
        let draftSourceTokens = pldConfig.maxDraftTokens > 0
            ? tokenizer.encode(text: text, addSpecialTokens: false)
            : []
        let tokenizeSeconds = Date().timeIntervalSince(start)
        try Task.checkCancellation()

        let gen = try backend.generate(
            promptTokens: ids,
            stopTokenIDs: stopTokenIDs,
            maxTokens: maxTokens,
            cachePrefixLength: staticPrefixLength,
            draftSourceTokens: draftSourceTokens,
            pldConfig: pldConfig
        )
        try Task.checkCancellation()

        let raw = tokenizer.decode(tokenIds: gen.tokens, skipSpecialTokens: false)
        let guarded = MuesliCleanupV2Prompt.guardResult(raw, input: text, generationCompleted: gen.completedByStop)
        return CleanupMLXEvaluation.Result(
            raw: raw,
            output: guarded.text,
            didFallback: guarded.didFallback,
            seconds: Date().timeIntervalSince(start),
            tokenizeSeconds: tokenizeSeconds,
            prefillSeconds: gen.prefillSeconds,
            decodeSeconds: gen.decodeSeconds,
            inputTokens: ids.count,
            outputTokens: gen.tokens.count,
            stopReason: gen.stopReason,
            startedAt: start,
            thermalStateBefore: thermalBefore,
            thermalStateAfter: ProcessInfo.processInfo.thermalState.rawValue,
            prefillStepSize: backend.prefillStepSize
        )
    }
}
