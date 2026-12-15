import Foundation
import MLXLMCommon
import Qwen35Metal

/// Pure-Swift Metal cleanup engine for Qwen3.5 0.8B and 2B models.
/// Reads existing MLX `model.safetensors` directly from disk; matches `CleanupMLXEvaluation.Result`.
actor CleanupMetalEvaluation {
    private let engine: Qwen35MetalEngine
    private let tokenizer: any MLXLMCommon.Tokenizer
    private let model: CleanupMLXEvaluation.Model
    private let stopTokenIDs: [Int]
    private let staticPrefixLength: Int

    init(directory: URL, descriptor: ManagedCleanupModel, model: CleanupMLXEvaluation.Model) async throws {
        try descriptor.validate(modelURL: directory.appendingPathComponent(descriptor.modelFilename))
        self.model = model
        self.tokenizer = try await CleanupHFTokenizerLoader().load(from: directory)
        try Task.checkCancellation()
        self.engine = try Qwen35MetalEngine(directory: directory)
        var stops: [Int] = []
        if let stopID = tokenizer.convertTokenToId(model.stop) {
            stops.append(stopID)
        }
        if !stops.contains(engine.eosTokenID) {
            stops.append(engine.eosTokenID)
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

    var weightBufferBytes: Int { engine.weightBufferBytes }
    var isZeroCopyMmap: Bool { engine.isZeroCopyMmap }

    func process(_ text: String, context: String?, maxTokens: Int = 1024) async throws -> CleanupMLXEvaluation.Result {
        let start = Date()
        let thermalBefore = ProcessInfo.processInfo.thermalState.rawValue
        let prompt = model.prompt(text, context: context)
        let ids = tokenizer.encode(text: prompt, addSpecialTokens: false)
        let tokenizeSeconds = Date().timeIntervalSince(start)
        try Task.checkCancellation()

        let gen = try engine.generate(
            promptTokens: ids,
            stopTokenIDs: stopTokenIDs,
            maxTokens: maxTokens,
            cachePrefixLength: staticPrefixLength
        )
        try Task.checkCancellation()

        let raw = tokenizer.decode(tokenIds: gen.tokens, skipSpecialTokens: false)
        let guarded = MuesliCleanupV2Prompt.guardResult(raw, input: text, generationCompleted: gen.stopReason == .stop)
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
            stopReason: gen.stopReason.rawValue,
            startedAt: start,
            thermalStateBefore: thermalBefore,
            thermalStateAfter: ProcessInfo.processInfo.thermalState.rawValue,
            prefillStepSize: Qwen35MetalEngine.prefillChunkSize
        )
    }
}
