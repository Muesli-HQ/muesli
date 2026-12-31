import MLXGuidedGeneration
import Foundation
import MuesliCore
import MLX
import MLXNN
import MLXVLM
import MLXLLM
import MLXLMCommon
import FluidAudio
import GemmaAudioEvaluation

enum GemmaNativeAudioError: Error, LocalizedError {
    case invalidResponse
    case modelMissing(path: String)
    var errorDescription: String? {
        switch self {
        case .invalidResponse: return "Gemma could not produce a complete transcription. Please try again."
        case .modelMissing(let path): return "The verified native Gemma model files are missing at \(path)."
        }
    }
}

/// Native MLX routing. Saved model selections and prompts remain unchanged.
enum GemmaNativeAudioPolicy {
    static func isEnabled(for model: Gemma4LiteRTModel, bundle: Bundle = .main) -> Bool {
        true
    }

    static func isDigitalSilence(_ samples: [Float]) throws -> Bool {
        guard samples.allSatisfy(\.isFinite) else { throw GemmaAudioError.invalid("Nonfinite audio samples") }
        // Only digital silence / sub-quantization noise; do not use an amplitude
        // threshold as a substitute for speech detection on quiet microphones.
        return samples.allSatisfy { abs($0) <= 0.0000001 }
    }

    // Reject a structured response as a whole: deleting delimiters alone could
    // publish reasoning or tool arguments as speech.
    static func speechTokens(_ tokens: [Int]) throws -> [Int] {
        if tokens.contains(where: { (46...51).contains($0) || [98, 100, 101, 105, 106].contains($0) }) {
            throw GemmaNativeAudioError.invalidResponse
        }
        let nonSpeech: Set<Int> = [0, 1, 2, 3, 4, 52, 255999, 256000, 258880, 258881, 258882, 258883, 258884]
        return tokens.filter { !nonSpeech.contains($0) }
    }

    @available(macOS 15, *)
    static func validatedOutput(_ raw: String, completed: Bool) throws -> String {
        guard completed else {
            throw GemmaNativeAudioError.invalidResponse
        }
        let text = Gemma4LiteRTTranscriber.cleanTranscript(raw)
        guard !Gemma4LiteRTTranscriber.looksLikePromptLeak(text),
              !Gemma4LiteRTTranscriber.looksLikeAssistantResponse(text) else { throw GemmaNativeAudioError.invalidResponse }
        return text
    }
}

@available(macOS 15, *)
actor GemmaNativeAudioTranscriber {
    private static let e2bEngine = GemmaNativeAudioTranscriber()
    private static let e4bEngine = GemmaNativeAudioTranscriber()
    private static let cleanupEngine = GemmaNativeAudioTranscriber()
    static func shared(for model: Gemma4LiteRTModel) -> GemmaNativeAudioTranscriber {
        switch model { case .e2b: e2bEngine; case .e4b: e4bEngine; case .medGemma2, .muesliCleanupV2: cleanupEngine }
    }

    static func shutdownAll() async {
        for engine in [e2bEngine, e4bEngine, cleanupEngine] { await engine.shutdown() }
    }

    struct Result: Sendable, Codable {
        let text: String
        let processingTime: Double
        let frontendSeconds: Double
        let encoderSeconds: Double
        let prefillSeconds: Double
        let decodeSeconds: Double
        let vadSeconds: Double
        let skippedSilence: Bool
        var mtpBlock: Int = 1
        var proposedDraftTokens: Int? = nil
        var acceptedDraftTokens: Int? = nil
        var passthroughReason: String? = nil
    }
    private struct Loaded {
        let model: Gemma4LiteRTModel
        let context: ModelContext
        let encoder: GemmaAudioEncoder?
        let frontend: GemmaAudioFeatures
        let audioTokenID: Int?
    }
    private var loaded: Loaded?
    private var chatGrammarTokenizer: (model: Gemma4LiteRTModel, tokenizer: GrammarTokenizer, size: Int)?
    private var warmedAudio = false
    private var warmedText = false
    private var vad: VadManager?
    private var drafter: (model: Gemma4LiteRTModel, value: any MTPDrafterModel)?
    private let medGemmaLicense: HealthAIModelLicense
    // An environment override keeps paired developer benchmarks independent of saved settings.
    private let mtpBlock: Int
    private let drafterDirectory: (@Sendable (Gemma4LiteRTModel) -> URL)?
    init(mtpBlock: Int? = nil, medGemmaLicense: HealthAIModelLicense = .medGemma,
         drafterDirectory: (@Sendable (Gemma4LiteRTModel) -> URL)? = nil) {
        self.medGemmaLicense = medGemmaLicense
        self.mtpBlock = mtpBlock ?? GemmaMTPPolicy.blockSize()
        self.drafterDirectory = drafterDirectory
    }
    private func loadDrafter(model: Gemma4LiteRTModel, artifact: ManagedCleanupModel) async throws {
        if drafter?.model == model { return }
        drafter = nil
        let directory = drafterDirectory?(model) ?? GemmaNativeAudioModels.artifactDirectory(artifact)
        try artifact.validate(modelURL: directory.appendingPathComponent(artifact.modelFilename))
        let config = try JSONDecoder().decode(Gemma4AssistantConfiguration.self, from: Data(contentsOf: directory.appendingPathComponent("config.json")))
        let draft = Gemma4AssistantDraftModel(config)
        try await loadWeights(modelDirectory: directory, model: draft)
        try Task.checkCancellation()
        drafter = (model, draft)
    }
    private func effectiveBlock(model: Gemma4LiteRTModel, requested: Int) async throws -> Int {
        guard let artifact = GemmaNativeAudioModels.drafter(for: model) else { return 1 }
        let block = try await GemmaMTPPolicy.optionalDrafterBlock(requested: requested) {
            do { try await self.loadDrafter(model: model, artifact: artifact) }
            catch {
                log("drafter_load_failed model=\(model.label) error=\(error.localizedDescription)")
                throw error
            }
        }
        if requested > 1 && block == 1 {
            log("mtp_unavailable model=\(model.label) block=1 fallback=drafter_unavailable")
        }
        return block
    }
    // Serialize across suspension points: model switches, shutdown and generation
    // must not share mutable MLX state while generation is consuming its cache.
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    // MLX caches freed Metal buffers process-wide, up to most of RAM by default.
    // Each request has a different shape, so they are rarely reused; return them
    // when an operation ends. Engines that never began loading a model skip this.
    private var usedMLX = false
    private var lastUsed = ContinuousClock.now
    /// How long the loaded model has gone unused, zero while it is in use; nil if nothing is loaded.
    var idleTime: Duration? { loaded == nil ? nil : busy ? .zero : ContinuousClock.now - lastUsed }
    private func acquire() async {
        if busy { await withCheckedContinuation { waiters.append($0) } }
        else { busy = true }
    }
    private func release() {
        if usedMLX { Memory.clearCache(); usedMLX = loaded != nil }
        lastUsed = .now
        if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
    }
    func markUsedMLXForTesting() { usedMLX = true }
    func shutdown() async {
        await acquire(); defer { release() }
        loaded = nil
        chatGrammarTokenizer = nil
        warmedAudio = false; warmedText = false
        drafter = nil
        vad = nil
    }
    /// False if the engine is in use or was used since the caller measured `idle`, which leaves its model loaded.
    func shutdownIfIdle(for idle: Duration) async -> Bool {
        guard !busy, ContinuousClock.now - lastUsed >= idle else { return false }
        await shutdown()
        return true
    }
    func prepare(model: Gemma4LiteRTModel) async throws {
        await acquire(); defer { release() }
        try Task.checkCancellation()
        try await prepareLocked(model: model)
    }
    /// Bounded kernel warm-up; synthetic input is never logged as user audio or pasted.
    func prepareForInteraction(model: Gemma4LiteRTModel, audio: Bool, text: Bool) async throws {
        await acquire(); defer { release() }
        try Task.checkCancellation()
        try await prepareLocked(model: model)
        let state = loaded!
        let start = Date()
        var didWork = false
        if audio && !warmedAudio {
            guard let encoder = state.encoder, let tokenID = state.audioTokenID else { throw GemmaNativeAudioError.invalidResponse }
            let features = try state.frontend.extract(samples: [Float](repeating: 0, count: 16000), sampleRate: 16000)
            let trace = try encoder.encode(features, retainTrace: false)
            let encoded = trace["encoder"]!, mask = trace["encoder_mask"]!
            eval(encoded, mask)
            let count = mask.asType(.int32).sum().item(Int.self)
            let prompt = Self.framed(system: nil, user: Gemma4LiteRTModelStore.resolvedPrompt() + "<|audio>" + String(repeating: "<|audio|>", count: count) + "<audio|>")
            let ids = state.context.tokenizer.encode(text: prompt, addSpecialTokens: false)
            guard ids.filter({ $0 == tokenID }).count == count else { throw GemmaNativeAudioError.invalidResponse }
            _ = try await generateRaw(input: LMInput(text: .init(tokens: MLXArray(ids).reshaped(1, -1)), audio: .init(features: encoded, mask: mask.reshaped(1, -1))), model: model, context: state.context, block: mtpBlock, maxTokens: 4)
            warmedAudio = true; didWork = true
        }
        if text && !warmedText {
            let prompt = model == .muesliCleanupV2
                ? CleanupMLXEvaluation.Model.gemma.prompt("The model is ready.", context: nil)
                : Self.framed(system: QuilTransformationPrompt.system, user: QuilTransformationPrompt.userPrompt(selectedText: "The model is ready.", instruction: "Convert to uppercase."))
            let ids = state.context.tokenizer.encode(text: prompt, addSpecialTokens: false)
            _ = try await generateRaw(input: LMInput(tokens: MLXArray(ids)), model: model, context: state.context, block: mtpBlock, maxTokens: 4)
            warmedText = true; didWork = true
        }
        try Task.checkCancellation()
        if didWork { log("interaction_ready model=\(model.label) audio=\(warmedAudio) text=\(warmedText) warmup_seconds=\(Date().timeIntervalSince(start))") }
    }

    private func prepareLocked(model: Gemma4LiteRTModel) async throws {
        try GemmaNativeAudioModels.requireAccess(to: model, medGemmaLicense: medGemmaLicense)
        if loaded?.model == model { return }
        // Release the old model before materializing the other multi-GB checkpoint.
        loaded = nil
        chatGrammarTokenizer = nil
        warmedAudio = false; warmedText = false
        drafter = nil
        let start = Date()
        let descriptor = GemmaNativeAudioModels.descriptor(for: model)
        let directory = GemmaNativeAudioModels.directory(for: model)
        guard descriptor.isPresent(at: directory) else { throw GemmaNativeAudioError.modelMissing(path: directory.path) }
        try descriptor.validate(modelURL: directory.appendingPathComponent(descriptor.modelFilename))
        try Task.checkCancellation()
        if !model.isCleanupOnly, vad == nil { vad = try await GemmaNativeAudioModels.loadVAD() }
        let data = try Data(contentsOf: directory.appendingPathComponent("config.json"))
        var object = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        let audioConfig: GemmaAudioEncoder.Configuration? = try model.isCleanupOnly ? nil : JSONDecoder().decode(GemmaAudioEncoder.Configuration.self,
            from: JSONSerialization.data(withJSONObject: object["audio_config"]!))
        object.removeValue(forKey: "vision_config")
        if model.isCleanupOnly { object.removeValue(forKey: "audio_config") }
        let config = try JSONDecoder().decode(Gemma4UnifiedConfiguration.self,
            from: JSONSerialization.data(withJSONObject: object))
        usedMLX = true
        let backbone = Gemma4Unified(config)
        let baseConfig = try JSONDecoder().decode(BaseConfiguration.self, from: data)
        var weights = try MLX.loadArrays(url: directory.appendingPathComponent("model.safetensors"))
        let encoder = try audioConfig.map { audioConfig in
            let tower = weights.filter { $0.key.hasPrefix("audio_tower.") }
            let encoder = try GemmaAudioEncoder(config: audioConfig, weights: tower)
            eval(Array(tower.values))
            return encoder
        }
        weights = backbone.sanitize(weights: weights.filter { !$0.key.hasPrefix("audio_tower.") && !$0.key.hasPrefix("vision_tower.") })
        quantize(model: backbone) { path, _ in
            weights[path + ".scales"] == nil ? nil : baseConfig.perLayerQuantization?.quantization(layer: path)?.asTuple
        }
        try backbone.update(parameters: ModuleParameters.unflattened(weights), verify: [.all])
        try backbone.prepare()
        eval(backbone)
        weights.removeAll()
        let tokenizer = try await CleanupHFTokenizerLoader().load(from: directory)
        try Task.checkCancellation()
        var modelConfig = ModelConfiguration(directory: directory)
        modelConfig.extraEOSTokens.formUnion(["<turn|>", "<eos>"])
        let context = ModelContext(configuration: modelConfig, model: backbone, processor: StandInUserInputProcessor(), tokenizer: tokenizer)
        loaded = Loaded(model: model, context: context, encoder: encoder, frontend: try GemmaAudioFeatures(), audioTokenID: config.audioTokenId)
        let block = try await effectiveBlock(model: model, requested: mtpBlock)
        log("engine_ready model=\(model.label) runtime=mlx-swift-lm mtp=\(block > 1) block=\(block) load_seconds=\(Date().timeIntervalSince(start))")
    }
    /// Reuses the resident target and its serialization gate. The SDK owns native
    /// Gemma4 tool parsing; rejected/partial output never reaches tool execution.
    func generateChat(_ request: MeetingNativeToolRequest, capabilities: GemmaChatCapabilities) async throws -> MeetingNativeToolResponse {
        await acquire(); defer { release() }
        try Task.checkCancellation()
        try await prepareLocked(model: capabilities.model)
        let context = loaded!.context
        let prompt = try GemmaChatCodec.prompt(request)
        let ids = context.tokenizer.encode(text: prompt, addSpecialTokens: false)
        guard ids.count + request.base.maxOutputTokens <= capabilities.contextTokens else { throw MeetingChatError.promptTooLarge }
        let tools = request.allowTools ? try GemmaChatCodec.schemas(request.tools, forPrompt: false) : []
        // JSON decoding below produces only Foundation scalar/array/map values.
        func sendable(_ value: Any) throws -> any Sendable {
            if let value = value as? String { return value }
            if value is NSNull { return NSNull() }
            if let value = value as? NSNumber { return value }
            if let value = value as? [Any] { return try value.map(sendable) }
            if let value = value as? [String: Any] { return try value.mapValues(sendable) }
            throw MeetingChatHarnessError.toolProtocol
        }
        let specs = try tools.map { try $0.mapValues(sendable) }
        let parameters = GenerateParameters(maxTokens: request.base.maxOutputTokens, temperature: 0, topK: 1,
            prefill: .init(stepSize: MLXAttentionPrefill.splitHeadTokenLimit, chunking: .remainder),
            toolCallPolicy: .init(recovery: .disabled, validation: .strict))
        var modelConfiguration = context.configuration
        modelConfiguration.toolCallFormat = .gemma4
        modelConfiguration.extraEOSTokens.formUnion(["<|tool_response>", "<turn|>", "<eos>"])
        var processor: GemmaToolGrammarProcessor?
        if request.requiresMeetingAnswerFormat {
            if chatGrammarTokenizer?.model != capabilities.model {
                let data = try Data(contentsOf: GemmaNativeAudioModels.directory(for: capabilities.model).appendingPathComponent("config.json"))
                let config = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                guard let textConfig = config?["text_config"] as? [String: Any], let size = textConfig["vocab_size"] as? Int,
                      size > 0, size <= 500_000 else { throw GemmaMeetingChatError.unsupportedModel }
                let vocabulary = (0..<size).map { context.tokenizer.convertIdToToken($0) ?? "" }
                let tokenizer = try GrammarTokenizer(vocab: vocabulary, vocabType: .byteFallback,
                    eosTokenId: Int32(context.tokenizer.eosTokenId ?? 1))
                chatGrammarTokenizer = (capabilities.model, tokenizer, size)
            }
            let grammar = try GemmaChatCodec.grammar(request)
            let constraint = try GrammarConstraint(tokenizer: chatGrammarTokenizer!.tokenizer, grammar: grammar,
                fastForward: true, hostTokenizer: context.tokenizer)
            processor = GemmaToolGrammarProcessor(constraint: constraint, vocabSize: chatGrammarTokenizer!.size,
                eos: context.tokenizer.eosTokenId ?? 1)
        }
        let components = processor.map { value in GenerationComponents(logitProcessorFactory: { value }) } ?? .init()
        let iterator = try TokenIterator(input: LMInput(tokens: MLXArray(ids)), model: context.model,
            parameters: parameters, components: components)
        let (stream, producer) = MLXLMCommon.generateTask(promptTokenCount: ids.count,
            modelConfiguration: modelConfiguration, tokenizer: context.tokenizer, iterator: iterator,
            tools: specs, toolCallPolicy: parameters.toolCallPolicy)
        var text = ""; var calls: [ToolCall] = []; var completion: GenerateCompletionInfo?
        var preview = MeetingChatAnswerStream()
        var rejected = false; var timedOut = false
        let deadline = Date().addingTimeInterval(180)
        await withTaskCancellationHandler {
            for await event in stream {
                if Task.isCancelled { producer.cancel() }
                if Date() >= deadline { timedOut = true; producer.cancel() }
                switch event {
                case .chunk(let chunk):
                    if text.utf8.count + chunk.utf8.count <= 64_000 {
                        text += chunk
                        await preview.append(chunk, to: request.base.onAnswerPreview)
                    }
                    else { rejected = true; producer.cancel() }
                case .toolCall(let call):
                    if calls.count < MeetingChatNativeHarness.maximumToolCalls { calls.append(call) }
                    else { rejected = true; producer.cancel() }
                case .reasoning, .steering: break
                case .rejectedToolCall: rejected = true; producer.cancel()
                case .info(let info): completion = info
                }
            }
            await producer.value // Drain before releasing mutable model state.
        } onCancel: { producer.cancel() }
        try Task.checkCancellation()
        if timedOut { throw GemmaMeetingChatError.timedOut }
        guard !rejected, processor?.failure == nil, processor?.terminated ?? true, completion?.stopReason == .stop else { throw GemmaNativeAudioError.invalidResponse }
        let result = try GemmaChatCodec.response(text: text, calls: calls, allowTools: request.allowTools)
        if result.calls.isEmpty { await preview.flush(to: request.base.onAnswerPreview) }
        return result
    }

    func transcribe(wavURL: URL, model: Gemma4LiteRTModel, mtpBlockOverride: Int? = nil, systemPrompt: String? = nil, userPrompt: String? = nil, maxOutputTokens: Int = Int(Gemma4LiteRTTranscriber.maxOutputTokens), toolsJSON: String? = nil) async throws -> Result {
        guard !model.isCleanupOnly else { throw GemmaNativeAudioError.invalidResponse }
        await acquire(); defer { release() }
        try Task.checkCancellation()
        let start = Date()
        let wav = try WavReader.readFloatMonoWAV(from: wavURL)
        guard wav.sampleRate == 16000, wav.samples.count <= 480000 else {
            throw GemmaAudioError.invalid("Native Gemma expects 16 kHz mono audio up to 30 seconds")
        }
        func empty(_ vadSeconds: Double) -> Result {
            Result(text: "", processingTime: Date().timeIntervalSince(start), frontendSeconds: 0, encoderSeconds: 0,
                   prefillSeconds: 0, decodeSeconds: 0, vadSeconds: vadSeconds, skippedSilence: true)
        }
        if try GemmaNativeAudioPolicy.isDigitalSilence(wav.samples) {
            log("silence_skipped model=\(model.label) reason=digital_silence")
            return empty(0)
        }
        // Run the already-used Silero detector even when meeting helpers have not
        // been loaded. A failed detector is an error, never permission to hallucinate.
        if vad == nil { vad = try await GemmaNativeAudioModels.loadVAD() }
        let vadStart = Date()
        let speech = try await vad!.process(wav.samples)
        let vadSeconds = Date().timeIntervalSince(vadStart)
        try Task.checkCancellation()
        guard speech.contains(where: { $0.probability > 0.5 }) else {
            log("silence_skipped model=\(model.label) reason=vad vad_seconds=\(vadSeconds)")
            return empty(vadSeconds)
        }
        try await prepareLocked(model: model)
        let state = loaded!
        guard let encoder = state.encoder, let audioTokenID = state.audioTokenID else { throw GemmaNativeAudioError.invalidResponse }
        let frontendStart = Date()
        let features = try state.frontend.extract(samples: wav.samples, sampleRate: wav.sampleRate)
        eval(features.features)
        let frontendSeconds = Date().timeIntervalSince(frontendStart)
        let encoderStart = Date()
        let trace = try encoder.encode(features, retainTrace: false)
        let encoded = trace["encoder"]!, mask = trace["encoder_mask"]!
        eval(encoded, mask)
        let encoderSeconds = Date().timeIntervalSince(encoderStart)
        try Task.checkCancellation()
        let count = mask.asType(.int32).sum().item(Int.self)
        let audioUser = (userPrompt ?? Gemma4LiteRTModelStore.resolvedPrompt())
            + "<|audio>" + String(repeating: "<|audio|>", count: count) + "<audio|>"
        let prompt = try toolsJSON.map { try GemmaToolCalling.prompt(system: systemPrompt ?? "", user: audioUser, toolsJSON: $0) }
            ?? Self.framed(system: systemPrompt, user: audioUser)
        let ids = state.context.tokenizer.encode(text: prompt, addSpecialTokens: false)
        guard ids.filter({ $0 == audioTokenID }).count == count else { throw GemmaNativeAudioError.invalidResponse }
        let input = LMInput(text: .init(tokens: MLXArray(ids).reshaped(1, -1)), audio: .init(features: encoded, mask: mask.reshaped(1, -1)))
        if let toolsJSON {
            try Gemma4LiteRTTranscriber.validatePlannerTokenBudget(ids.count)
            let generationStart = Date()
            let response = try await generateConstrainedTool(input: input, model: model, toolsJSON: toolsJSON, maxTokens: maxOutputTokens)
            return Result(text: response, processingTime: Date().timeIntervalSince(start),
                frontendSeconds: frontendSeconds, encoderSeconds: encoderSeconds, prefillSeconds: 0,
                decodeSeconds: Date().timeIntervalSince(generationStart), vadSeconds: vadSeconds, skippedSilence: false)
        }
        let block = try await effectiveBlock(model: model, requested: mtpBlockOverride ?? mtpBlock)
        let (raw, info, tokenCount) = try await generateRaw(input: input, model: model, context: state.context, block: block, maxTokens: maxOutputTokens, speechOnly: systemPrompt == nil)
        let text: String
        do {
            if systemPrompt != nil {
                try Self.validateCompletion(raw, completed: info.stopReason == .stop)
                text = try QuilTransformationOutput.validated(raw)
            } else { text = try GemmaNativeAudioPolicy.validatedOutput(raw, completed: info.stopReason == .stop) }
        }
        catch {
            log("output_rejected model=\(model.label) stop=\(info.stopReason) tokens=\(tokenCount)")
            throw error
        }
        var result = Result(text: text, processingTime: Date().timeIntervalSince(start), frontendSeconds: frontendSeconds,
                            encoderSeconds: encoderSeconds, prefillSeconds: info.promptTime, decodeSeconds: info.generateTime,
                            vadSeconds: vadSeconds, skippedSilence: false)
        result.mtpBlock = block
        result.proposedDraftTokens = info.proposedDraftTokens
        result.acceptedDraftTokens = info.acceptedDraftTokens
        result.passthroughReason = info.passthroughReason
        log("transcription_completed model=\(model.label) total_seconds=\(result.processingTime) vad_seconds=\(vadSeconds) frontend_seconds=\(frontendSeconds) encoder_seconds=\(encoderSeconds) prefill_seconds=\(info.promptTime) decode_seconds=\(info.generateTime) tokens=\(tokenCount) mtp=\(block > 1) block=\(block) proposed=\(info.proposedDraftTokens ?? 0) accepted=\(info.acceptedDraftTokens ?? 0) fallback=\(info.passthroughReason ?? "none")")
        return result
    }
    static func framed(system: String?, user: String) -> String {
        "<bos>" + (system.map { "<|turn>system\n" + $0 + "<turn|>\n" } ?? "")
            + "<|turn>user\n" + user + "<turn|>\n<|turn>model\n"
    }
    static func validateCompletion(_ raw: String, completed: Bool) throws {
        guard completed, !raw.contains("<|"), !raw.contains("<turn|>"), !raw.contains("<channel|>"), !raw.contains("<eos>") else {
            throw GemmaNativeAudioError.invalidResponse
        }
    }
    private func generateRaw(input: LMInput, cache: [KVCache]? = nil, model: Gemma4LiteRTModel, context: ModelContext,
                             block: Int, maxTokens: Int, speechOnly: Bool = false) async throws -> (String, GenerateCompletionInfo, Int) {
        let parameters = GenerateParameters(maxTokens: maxTokens, temperature: 0, topK: 1, prefill: .init(stepSize: MLXAttentionPrefill.splitHeadTokenLimit, chunking: .remainder))
        let stream: AsyncStream<TokenGeneration>
        let generationTask: Task<Void, Never>?
        let block = try await effectiveBlock(model: model, requested: block)
        if block > 1 {
            stream = try generateTokens(input: input, cache: cache, parameters: parameters, context: context, mtpDrafter: drafter!.value, blockSize: block)
            generationTask = nil
        } else {
            (stream, generationTask) = try generateTokensTask(input: input, cache: cache, parameters: parameters, context: context)
        }
        // A separate consumer is intentionally not canceled with its caller: the
        // pinned MTP API has no producer handle, so its bounded stream must finish
        // before shutdown/model switching can release the target and drafter.
        let consumer = Task {
            var tokens: [Int] = []
            var completion: GenerateCompletionInfo?
            for await event in stream {
                switch event {
                case .token(let token): tokens.append(token)
                case .info(let info): completion = info
                }
            }
            await generationTask?.value
            return (tokens, completion)
        }
        let (tokens, completion) = await withTaskCancellationHandler {
            await consumer.value
        } onCancel: { generationTask?.cancel() }
        try Task.checkCancellation()
        guard let info = completion else { throw GemmaNativeAudioError.invalidResponse }
        let decodedIDs = speechOnly ? try GemmaNativeAudioPolicy.speechTokens(tokens) : tokens
        let raw = context.tokenizer.decode(tokenIds: decodedIDs, skipSpecialTokens: false)
        return (raw, info, tokens.count)

    }

    struct TextResult: Sendable, Codable {
        let raw: String
        let seconds: Double
        let completed: Bool
        let proposed: Int?
        let accepted: Int?
        let fallback: String?
    }
    func generatePrompt(_ prompt: String, model: Gemma4LiteRTModel, maxTokens: Int, mtpBlockOverride: Int? = nil) async throws -> TextResult {
        await acquire(); defer { release() }
        try Task.checkCancellation()
        try await prepareLocked(model: model)
        let context = loaded!.context
        let start = Date()
        let ids = context.tokenizer.encode(text: prompt, addSpecialTokens: false)
        let parameters = GenerateParameters(maxTokens: maxTokens, temperature: 0, topK: 1)
        let cache = try context.model.newCache(parameters: parameters)
        // Preserve the evaluated text path's reference-style prefill and final-token reservation.
        var pos = 0
        while pos < ids.count - 1 {
            try Task.checkCancellation()
            let end = min(pos + MLXAttentionPrefill.splitHeadTokenLimit, ids.count - 1)
            _ = context.model(MLXArray(Array(ids[pos..<end])).reshaped(1, -1), cache: cache)
            eval(cache); pos = end
        }
        let prefillSeconds = Date().timeIntervalSince(start)
        let block = try await effectiveBlock(model: model, requested: mtpBlockOverride ?? mtpBlock)
        let (raw, info, count) = try await generateRaw(input: LMInput(tokens: MLXArray(Array(ids[pos...]))), cache: cache,
            model: model, context: context, block: block, maxTokens: maxTokens)
        let seconds = Date().timeIntervalSince(start)
        log("text_completed model=\(model.label) total_seconds=\(seconds) prefill_seconds=\(prefillSeconds + info.promptTime) decode_seconds=\(info.generateTime) tokens=\(count) mtp=\(block > 1) proposed=\(info.proposedDraftTokens ?? 0) accepted=\(info.acceptedDraftTokens ?? 0) fallback=\(info.passthroughReason ?? "none")")
        return TextResult(raw: raw, seconds: seconds, completed: info.stopReason == .stop,
            proposed: info.proposedDraftTokens, accepted: info.acceptedDraftTokens, fallback: info.passthroughReason)
    }
    func generateToolResponse(systemPrompt: String, userPrompt: String, model: Gemma4LiteRTModel, toolsJSON: String, maxOutputTokens: Int = 768) async throws -> String {
        guard !model.isCleanupOnly else { throw GemmaToolCalling.invalid() }
        await acquire(); defer { release() }
        try Task.checkCancellation()
        try await prepareLocked(model: model)
        let context = loaded!.context
        let prompt = try GemmaToolCalling.prompt(system: systemPrompt, user: userPrompt, toolsJSON: toolsJSON)
        let ids = context.tokenizer.encode(text: prompt, addSpecialTokens: false)
        try Gemma4LiteRTTranscriber.validatePlannerTokenBudget(ids.count)
        return try await generateConstrainedTool(input: LMInput(tokens: MLXArray(ids)), model: model, toolsJSON: toolsJSON, maxTokens: maxOutputTokens)
    }

    private func generateConstrainedTool(input: LMInput, model: Gemma4LiteRTModel, toolsJSON: String, maxTokens: Int) async throws -> String {
        let context = loaded!.context
        // Gemma has unused token IDs: do not stop at the first vocabulary gap.
        let configData = try Data(contentsOf: GemmaNativeAudioModels.directory(for: model).appendingPathComponent("config.json"))
        let config = try JSONSerialization.jsonObject(with: configData) as? [String: Any]
        guard let textConfig = config?["text_config"] as? [String: Any], let size = textConfig["vocab_size"] as? Int,
              size > 0, size <= 500_000 else { throw GemmaToolCalling.invalid() }
        let vocabulary = (0..<size).map { context.tokenizer.convertIdToToken($0) ?? "" }
        let tokenizer = try GrammarTokenizer(vocab: vocabulary, vocabType: .byteFallback,
            eosTokenId: Int32(context.tokenizer.eosTokenId ?? 1))
        let grammar = try GemmaToolGrammar.make(toolsJSON: toolsJSON)
        // Hybrid mode replays forced spans through target verification; never splice
        // tokens into matcher state without the corresponding target-cache inputs.
        let block = try await effectiveBlock(model: model, requested: mtpBlock)
        let toolMTP = block > 1
        let constraint = try GrammarConstraint(tokenizer: tokenizer, grammar: grammar,
            fastForward: true, hostTokenizer: context.tokenizer)
        var raw = ""
        let start = Date()
        if toolMTP {
            let processor = GemmaToolGrammarProcessor(constraint: constraint,
                vocabSize: size, eos: context.tokenizer.eosTokenId ?? 1)
            let hybridDrafter = GemmaGrammarDrafter(base: drafter!.value, processor: processor)
            var iterator = try MTPSpeculativeTokenIterator(
                input: input, mainModel: context.model,
                drafter: hybridDrafter, parameters: GenerateParameters(maxTokens: maxTokens, temperature: 0, topK: 1),
                blockSize: block, components: GenerationComponents(logitProcessorFactory: { processor }))
            var output = [Int]()
            var ended = false
            while let token = iterator.next() {
                try Task.checkCancellation()
                if let failure = processor.failure { throw failure }
                if token == processor.eos { ended = true; break }
                output.append(token)
            }
            guard ended, processor.terminated else { throw GemmaToolCalling.invalid() }
            raw = context.tokenizer.decode(tokenIds: output, skipSpecialTokens: false)
            log("tool_mtp hybrid=true forced=\(processor.forcedCount) skipped_drafter_blocks=\(hybridDrafter.skippedBlocks) proposed=\(iterator.proposedCount) accepted=\(iterator.acceptedCount) prefill_seconds=\(iterator.promptPrefillTime) passthrough=\(iterator.passthroughReason ?? "none")")
        } else {
            try GuidedGenerationLoop.run(input: input, context: context,
                constraint: constraint, maxTokens: maxTokens, vocabSize: tokenizer.vocabSize) { delta in
                if Task.isCancelled { return false }
                raw += delta
                return true
            }
        }
        try Task.checkCancellation()
        if ContentPrivacy.shared.mayLogContent && ProcessInfo.processInfo.environment["MUESLI_GEMMA_TOOL_TEST"] == "1" { print("MLX_TOOL_RAW model=\(model.label) output=\(raw)") }
        let response = try GemmaToolCalling.response(raw)
        log("tool_completed model=\(model.label) runtime=mlx-swift-lm constrained=true mtp=\(toolMTP) total_seconds=\(Date().timeIntervalSince(start))")
        return response
    }

    func generateText(systemPrompt: String, userPrompt: String, model: Gemma4LiteRTModel, maxOutputTokens: Int32) async throws -> String {
        guard !model.isCleanupOnly else { throw GemmaNativeAudioError.invalidResponse }
        let result = try await generatePrompt(Self.framed(system: systemPrompt, user: userPrompt), model: model, maxTokens: Int(maxOutputTokens))
        try Self.validateCompletion(result.raw, completed: result.completed)
        return result.raw
    }
    func generateFromAudio(wavURL: URL, systemPrompt: String, userPrompt: String, model: Gemma4LiteRTModel, maxOutputTokens: Int32) async throws -> String {
        guard !model.isCleanupOnly else { throw GemmaNativeAudioError.invalidResponse }
        let result = try await transcribe(wavURL: wavURL, model: model, systemPrompt: systemPrompt, userPrompt: userPrompt, maxOutputTokens: Int(maxOutputTokens))
        guard !result.skippedSilence else { throw QuilTransformationError.emptyInstruction }
        return result.text
    }
    func cleanTranscript(_ text: String, systemPrompt: String, appContext: String?, model: Gemma4LiteRTModel, asrBackend: BackendOption? = nil, maxOutputTokens: Int32 = Gemma4LiteRTTranscriber.maxCleanupOutputTokens) async throws -> (text: String, rawOutput: String, processingTime: Double, didFallback: Bool) {
        let request = Gemma4LiteRTTranscriber.cleanupRequest(text, systemPrompt: systemPrompt, appContext: appContext, model: model)
        TranscriptCleanupDebugLogger.prompt(request)
        let effectiveSystem = TranscriptCleanupClient.systemPromptWithAppContextGuidance(systemPrompt, appContext: appContext)
        let result = try await generatePrompt(Self.framed(system: model == .muesliCleanupV2 ? nil : effectiveSystem, user: request), model: model, maxTokens: max(1, Int(maxOutputTokens)))
        if model == .muesliCleanupV2 {
            let guarded = MuesliCleanupV2Prompt.guardResult(result.raw, input: text, generationCompleted: result.completed)
            return (guarded.text, result.raw, result.seconds, guarded.didFallback)
        }
        let preserveLength = model == .medGemma2
            || TranscriptCleanupPrompts.isBuiltInDefaultPrompt(systemPrompt)
        let cleaned = try Self.validatedCleanupOutput(
            result.raw,
            completed: result.completed,
            input: text,
            model: model,
            asrBackend: asrBackend,
            preserveLength: preserveLength
        )
        return (cleaned, result.raw, result.seconds, false)
    }

    static func validatedCleanupOutput(_ raw: String, completed: Bool, input: String, model: Gemma4LiteRTModel, asrBackend: BackendOption? = nil, preserveLength: Bool = true) throws -> String {
        try validateCompletion(raw, completed: completed)
        if model == .medGemma2, raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           Qwen3DeletionCueDetector.isFullRetraction(input) {
            return ""
        }
        let headings: Qwen3PostProcessorOutputCleaner.HeadingPolicy
        if model == .medGemma2 {
            headings = asrBackend?.backend == BackendOption.medASR.backend ? .preserveAll : .preserveDictated(input)
        } else {
            headings = .remove
        }
        let cleaned = TranscriptCleanupClient.cleanOutput(raw, headings: headings)
        guard !Qwen3PostProcessorOutputCleaner.shouldFallbackToInput(
            cleaned: cleaned,
            input: input,
            preserveLength: preserveLength
        ) else {
            throw GemmaNativeAudioError.invalidResponse
        }
        return cleaned
    }

    private func log(_ message: String) {
        fputs("[gemma-native-audio] \(message)\n", stderr)
        Gemma4LiteRTLogging.profile("native_audio \(message)")
    }
}

/// Used only by the synchronous MTP iterator under the engine's operation gate.
/// The verifier masks each target row, then commits only the accepted/correction
/// token. Draft candidates never advance this matcher; rejected suffixes cannot
/// affect subsequent constraints. Errors abort the entire response before parsing.
@available(macOS 15.0, *)
final class GemmaToolGrammarProcessor: LogitProcessor, @unchecked Sendable {
    let constraint: GrammarConstraint
    let vocabSize: Int
    let eos: Int
    private(set) var failure: Error?
    private(set) var terminated = false
    private(set) var forcedTokens: [Int32] = []
    private(set) var forcedCount = 0
    private var pendingTermination = false
    init(constraint: GrammarConstraint, vocabSize: Int, eos: Int) {
        self.constraint = constraint; self.vocabSize = vocabSize; self.eos = eos
    }
    func prompt(_ prompt: MLXArray) {}
    func process(logits: MLXArray) -> MLXArray {
        var values = [Float](repeating: -.infinity, count: logits.dim(-1))
        do {
            if failure == nil && !terminated {
                if let forced = forcedTokens.first {
                    guard values.indices.contains(Int(forced)) else { throw GemmaToolCalling.invalid() }
                    values[Int(forced)] = 0
                    return logits + MLXArray(values)
                }
                let mask = try constraint.computeMask()
                for i in 0..<min(vocabSize, values.count) {
                    if !mask.needsApply || (UInt32(bitPattern: mask.mask[i / 32]) & (UInt32(1) << (i % 32))) != 0 {
                        values[i] = 0
                    }
                }
            } else if values.indices.contains(eos) { values[eos] = 0 }
        } catch { failure = error; if values.indices.contains(eos) { values[eos] = 0 } }
        return logits + MLXArray(values)
    }
    func didSample(token: MLXArray) {
        guard failure == nil, !terminated else { return }
        do {
            let sampled = Int32(token.item(Int.self))
            if let forced = forcedTokens.first {
                guard sampled == forced else { throw GemmaToolCalling.invalid() }
                forcedTokens.removeFirst()
                forcedCount += 1
                terminated = forcedTokens.isEmpty && pendingTermination
            } else {
                let result = try constraint.commitToken(sampled)
                // XGrammar has already accepted these tokens. Replay them through
                // the verifier/cache exactly once before consulting its next mask.
                forcedTokens = result.tokens
                pendingTermination = result.isTerminated
                terminated = forcedTokens.isEmpty && pendingTermination
            }
        } catch { failure = error }
    }
    func copy() -> Self {
        // This MTP implementation does not copy its verifier processor. Keep
        // independent matcher state if another caller ever requests a copy.
        do {
            let result = Self(constraint: try constraint.clone(), vocabSize: vocabSize, eos: eos)
            result.failure = failure; result.terminated = terminated
            result.forcedTokens = forcedTokens; result.forcedCount = forcedCount
            result.pendingTermination = pendingTermination
            return result
        } catch {
            let result = Self(constraint: constraint, vocabSize: vocabSize, eos: eos)
            result.failure = error
            return result
        }
    }
}

/// Per-generation adapter. Forced prefixes are verified by the normal MTP
/// iterator, so its existing staged KV commit/rollback remains authoritative.
@available(macOS 15.0, *)
final class GemmaGrammarDrafter: Module, MTPDrafterModel {
    let base: any MTPDrafterModel
    let processor: GemmaToolGrammarProcessor
    private(set) var skippedBlocks = 0
    var maximumBlockSize: Int? { base.maximumBlockSize }
    func validateCompatibility(with target: any LanguageModel) throws {
        try base.validateCompatibility(with: target)
    }

    init(base: any MTPDrafterModel, processor: GemmaToolGrammarProcessor) {
        self.base = base; self.processor = processor
    }
    func draftBlock(target: any LanguageModel, lastToken: MLXArray, lastHidden: MLXArray,
                    sharedKV: [String: (MLXArray, MLXArray)], positionDeltas: MLXArray?,
                    queryOffset: Int, blockSize: Int, sampler: any LogitSampler) -> MLXArray {
        let count = blockSize - 1
        let forced = Array(processor.forcedTokens.prefix(count))
        if forced.count == count {
            skippedBlocks += 1
            return MLXArray(forced).reshaped(1, count)
        }
        let draft = base.draftBlock(target: target, lastToken: lastToken, lastHidden: lastHidden,
            sharedKV: sharedKV, positionDeltas: positionDeltas, queryOffset: queryOffset,
            blockSize: blockSize, sampler: sampler)
        guard !forced.isEmpty else { return draft }
        // Remaining predictions may be less accurate after replacing a prefix;
        // they are only proposals, never accepted without target verification.
        return concatenated([MLXArray(forced).reshaped(1, forced.count), draft[0..., forced.count...]], axis: 1)
    }
}
