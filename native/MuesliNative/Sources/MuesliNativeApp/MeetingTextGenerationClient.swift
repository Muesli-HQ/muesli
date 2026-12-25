import Foundation
import MuesliCore

struct MeetingTextGenerationRequest {
    let system: String
    let user: String
    let config: AppConfig
    var maxOutputTokens: Int = 1_500
    var sessionID: UUID = UUID()
    var onReasoningSummary: (@Sendable (String) async -> Void)? = nil
    var onAnswerPreview: MeetingChatAnswerStream.Receiver? = nil
    var outputTokenLimit: Int? = nil
    var images: [ChatImageInput] = []
    // Summary images may use vision-capable local/custom endpoints. Chat's
    // attachment capability policy remains unchanged unless explicitly opted in.
    var allowSummaryImageEndpoints = false
}

protocol MeetingTextGenerating: Sendable {
    func generate(_ request: MeetingTextGenerationRequest) async throws -> String
    func generateConversationTitle(_ request: MeetingTextGenerationRequest) async throws -> String?
    func preparedForChat(config: AppConfig) async throws -> any MeetingTextGenerating
    func chatContextTokens(config: AppConfig) -> Int?
    func supportsNativeTools(config: AppConfig) -> Bool
    func generateNative(_ request: MeetingNativeToolRequest) async throws -> MeetingNativeToolResponse
}

extension MeetingTextGenerating {
    func preparedForChat(config: AppConfig) async throws -> any MeetingTextGenerating { self }
    func chatContextTokens(config: AppConfig) -> Int? { nil }
    func supportsNativeTools(config: AppConfig) -> Bool { false }
    func generateNative(_ request: MeetingNativeToolRequest) async throws -> MeetingNativeToolResponse {
        throw MeetingTextGenerationError.invalidEndpoint
    }
    // Test/custom generators can opt out of background metadata generation.
    func generateConversationTitle(_ request: MeetingTextGenerationRequest) async throws -> String? { nil }
}

enum MeetingTextGenerationError: Error, LocalizedError {
    case missingConnection, invalidEndpoint, failed(Int), emptyResponse
    var errorDescription: String? {
        switch self {
        case .missingConnection: "Configure your meeting AI connection and model in Settings."
        case .invalidEndpoint: "Check the meeting AI endpoint in Settings."
        case .failed(let code): "Meeting AI returned HTTP \(code). Retry or check your connection settings."
        case .emptyResponse: "Meeting AI returned an empty or incomplete response. Please retry."
        }
    }
}

struct MeetingTextGenerationClient: MeetingTextGenerating {
    var gemmaCapabilities: GemmaChatCapabilities?
    var localChatCapabilities: LocalChatCapabilities?
    var localChatProbeCache = LocalChatProbeCache.shared
    var gemmaNative: @Sendable (MeetingNativeToolRequest, GemmaChatCapabilities) async throws -> MeetingNativeToolResponse = { request, capabilities in
        guard #available(macOS 15, *) else { throw GemmaMeetingChatError.macOSRequired }
        return try await GemmaNativeAudioTranscriber.shared(for: capabilities.model).generateChat(request, capabilities: capabilities)
    }
    func preparedForChat(config: AppConfig) async throws -> any MeetingTextGenerating {
        var copy = self
        if MeetingSummaryBackendOption.resolved(config.meetingSummaryBackend) == .gemmaMLX {
            if gemmaCapabilities?.model.nativeChatModelID == Self.model(config) { return self }
            let id = Self.model(config)
            copy.gemmaCapabilities = try await Task.detached { try GemmaChatCapabilities.detect(modelID: id) }.value
        } else if LocalChatToolTransport.supportsProvider(config) {
            if localChatCapabilities?.matches(config) == true { return self }
            copy.localChatCapabilities = try await LocalChatToolTransport.detect(config: config,
                credential: credentialResolver(config), load: load, cache: localChatProbeCache)
        } else { return self }
        try Task.checkCancellation()
        return copy
    }
    func chatContextTokens(config: AppConfig) -> Int? {
        if localChatCapabilities?.matches(config) == true { return localChatCapabilities?.contextTokens }
        return MeetingSummaryBackendOption.resolved(config.meetingSummaryBackend) == .gemmaMLX && gemmaCapabilities?.model.nativeChatModelID == Self.model(config) ? gemmaCapabilities?.contextTokens : nil
    }

    var credentialResolver: @Sendable (AppConfig) async throws -> String = { config in
        if MeetingSummaryBackendOption.resolved(config.meetingSummaryBackend) == .customLLM {
            return try await MeetingSummaryClient.resolveCustomLLMAPIKey(config: config)
        }
        return Self.credential(config)
    }
    var load: @Sendable (URLRequest) async throws -> (Data, URLResponse) = { try await URLSession.shared.data(for: $0) }
    var chatGPT: @Sendable (MeetingTextGenerationRequest) async throws -> String = { request in
        try await ChatGPTResponsesClient.respond(systemPrompt: request.system, userPrompt: request.user,
            model: Self.model(request.config), maxOutputTokens: request.allowSummaryImageEndpoints ? request.config.meetingSummaryMaxOutputTokens : request.maxOutputTokens,
            reasoningEffort: request.config.meetingSummaryReasoningEffort, sessionID: request.sessionID, onReasoningSummary: request.onReasoningSummary, images: request.images, logCategory: "meeting-chat")
    }
    var claudeCode: @Sendable (MeetingTextGenerationRequest) async throws -> String = { request in
        try await ClaudeCodeSummarizer.run(instructions: request.system, input: request.user,
            model: request.config.claudeCodeModel, executablePath: request.config.claudeCodeExecutablePath)
    }

    func supportsNativeTools(config: AppConfig) -> Bool {
        let provider = MeetingSummaryBackendOption.resolved(config.meetingSummaryBackend)
        if LocalChatToolTransport.supportsProvider(config) { return localChatCapabilities?.matches(config) == true && localChatCapabilities?.nativeTools == true }
        if provider == .gemmaMLX { return gemmaCapabilities?.model.nativeChatModelID == Self.model(config) && gemmaCapabilities?.nativeTools == true }
        if provider == .chatGPT || provider == .openAI { return true }
        guard provider == .openRouter else { return false }
        let model = Self.model(config).lowercased()
        if model.hasPrefix("openai/gpt-") { return true }
        return ["openai/o1", "openai/o3", "openai/o4"].contains { family in
            model == family || model.hasPrefix(family + "-") || model.hasPrefix(family + ":")
        }
    }

    func generateNative(_ request: MeetingNativeToolRequest) async throws -> MeetingNativeToolResponse {
        try Task.checkCancellation()
        let provider = MeetingSummaryBackendOption.resolved(request.base.config.meetingSummaryBackend)
        if provider == .gemmaMLX {
            guard let capabilities = gemmaCapabilities, supportsNativeTools(config: request.base.config) else { throw GemmaMeetingChatError.unsupportedModel }
            return try await gemmaNative(request, capabilities)
        }
        if LocalChatToolTransport.supportsProvider(request.base.config) {
            guard let capabilities = localChatCapabilities, capabilities.matches(request.base.config), capabilities.nativeTools else { throw MeetingTextGenerationError.invalidEndpoint }
            var body = try LocalChatToolTransport.body(request, capabilities: capabilities)
            var urlRequest = capabilities.template
            urlRequest.httpBody = try ChatFileReader.requestData(body)
            var (data, status) = try await LocalChatToolTransport.checked(urlRequest, load: load)
            if capabilities.wire == .ollama,
               body["think"] != nil,
               ReasoningEffortPolicy.isUnsupportedOllamaThinkError(statusCode: status, data: data) {
                body.removeValue(forKey: "think")
                urlRequest.httpBody = try ChatFileReader.requestData(body)
                (data, status) = try await LocalChatToolTransport.checked(urlRequest, load: load)
            } else if capabilities.provider == MeetingSummaryBackendOption.lmStudio.backend,
                      body["reasoning_effort"] != nil,
                      ReasoningEffortPolicy.isUnsupportedReasoningEffortError(statusCode: status, data: data) {
                body.removeValue(forKey: "reasoning_effort")
                urlRequest.httpBody = try ChatFileReader.requestData(body)
                (data, status) = try await LocalChatToolTransport.checked(urlRequest, load: load)
            }
            guard (200..<300).contains(status) else { throw MeetingTextGenerationError.failed(status) }
            let response = try LocalChatToolTransport.parse(data, wire: capabilities.wire, maximumArgumentBytes: request.maximumArgumentBytes)
            guard request.allowTools || response.calls.isEmpty else { throw MeetingChatHarnessError.toolProtocol }
            return response
        }
        if provider == .chatGPT { return try await ChatGPTResponsesClient.respondNative(request) }
        guard supportsNativeTools(config: request.base.config) else { throw MeetingTextGenerationError.invalidEndpoint }
        let credential = try await credentialResolver(request.base.config)
        try Task.checkCancellation()
        var headerOnly = request.base
        headerOnly.images = []
        var urlRequest = try Self.makeRequest(headerOnly, credential: credential)
        if provider == .openRouter { urlRequest.url = URL(string: "https://openrouter.ai/api/v1/responses")! }
        if request.base.onAnswerPreview != nil {
            urlRequest.httpBody = try ChatFileReader.requestData(MeetingNativeToolTransport.requestBody(request, stream: true))
            return try await ChatGPTResponsesClient.streamNative(request, urlRequest: urlRequest)
        }
        urlRequest.httpBody = try ChatFileReader.requestData(MeetingNativeToolTransport.requestBody(request, stream: false))
        var (data, response) = try await load(urlRequest)
        try Task.checkCancellation()
        if let http = response as? HTTPURLResponse,
           (provider == .ollama && ReasoningEffortPolicy.isUnsupportedOllamaThinkError(statusCode: http.statusCode, data: data))
            || (provider == .lmStudio && ReasoningEffortPolicy.isUnsupportedReasoningEffortError(statusCode: http.statusCode, data: data)),
           let rawBody = urlRequest.httpBody,
           var retryBody = try? JSONSerialization.jsonObject(with: rawBody) as? [String: Any] {
            let key = provider == .ollama ? "think" : "reasoning_effort"
            if retryBody.removeValue(forKey: key) != nil {
                urlRequest.httpBody = try ChatFileReader.requestData(retryBody)
                (data, response) = try await load(urlRequest)
                try Task.checkCancellation()
            }
        }
        guard let http = response as? HTTPURLResponse else { throw MeetingTextGenerationError.emptyResponse }
        guard (200..<300).contains(http.statusCode) else { throw MeetingTextGenerationError.failed(http.statusCode) }
        return try MeetingNativeToolTransport.parseResponse(data, maximumArgumentBytes: request.maximumArgumentBytes)
    }

    func generate(_ request: MeetingTextGenerationRequest) async throws -> String {
        try Task.checkCancellation()
        if MeetingSummaryBackendOption.resolved(request.config.meetingSummaryBackend) == .gemmaMLX {
            let client = try await preparedForChat(config: request.config)
            guard let client = client as? MeetingTextGenerationClient, let capabilities = client.gemmaCapabilities else { throw GemmaMeetingChatError.unsupportedModel }
            guard request.images.isEmpty else { throw ChatFileError.unsupportedProvider }
            let items: [[String: Any]] = [["role": "user", "content": [["type": "input_text", "text": request.user]]]]
            let response = try await client.gemmaNative(.init(base: request, inputItems: JSONSerialization.data(withJSONObject: items), tools: Data("[]".utf8), allowTools: false, requiresMeetingAnswerFormat: false), capabilities)
            guard response.calls.isEmpty else { throw MeetingChatHarnessError.toolProtocol }
            return response.text
        }
        if MeetingSummaryBackendOption.resolved(request.config.meetingSummaryBackend) == .chatGPT {
            return try await chatGPT(request)
        }
        if MeetingSummaryBackendOption.resolved(request.config.meetingSummaryBackend) == .claudeCode {
            guard request.images.isEmpty else { throw ChatFileError.unsupportedProvider }
            return try await claudeCode(request)
        }
        if MeetingSummaryBackendOption.resolved(request.config.meetingSummaryBackend) == .customLLM {
            _ = try CustomLLMRequestHeaders.validated(request.config.customLLMHeaders)
        }
        let credential = try await credentialResolver(request.config)
        var urlRequest = try Self.makeRequest(request, credential: credential)
        let provider = MeetingSummaryBackendOption.resolved(request.config.meetingSummaryBackend)
        let anthropicSummary = request.allowSummaryImageEndpoints && (provider == .anthropic ||
            (provider == .customLLM && request.config.customLLMFormat == CustomLLMFormat.anthropic.rawValue))
        if anthropicSummary {
            let limit = try await MeetingSummaryOutputPolicy.anthropicLimit(
                model: Self.model(request.config), requested: request.config.meetingSummaryMaxOutputTokens,
                messagesURL: urlRequest.url!, apiKey: credential,
                workspaceID: provider == .anthropic ? MeetingSummaryClient.resolvedAnthropicWorkspaceID(config: request.config) : "",
                extraHeaders: provider == .customLLM ? try CustomLLMRequestHeaders.validated(request.config.customLLMHeaders) : [:],
                send: load)
            guard let data = urlRequest.httpBody,
                  var body = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw MeetingTextGenerationError.invalidEndpoint
            }
            body["max_tokens"] = limit
            body["stream"] = MeetingSummaryOutputPolicy.anthropicRequiresStreaming(outputLimit: limit)
            urlRequest.httpBody = try ChatFileReader.requestData(body)
        }
        var (data, response) = try await load(urlRequest)
        try Task.checkCancellation()
        if let http = response as? HTTPURLResponse,
           (provider == .ollama && ReasoningEffortPolicy.isUnsupportedOllamaThinkError(statusCode: http.statusCode, data: data))
            || (provider == .lmStudio && ReasoningEffortPolicy.isUnsupportedReasoningEffortError(statusCode: http.statusCode, data: data)),
           let rawBody = urlRequest.httpBody,
           var retryBody = try? JSONSerialization.jsonObject(with: rawBody) as? [String: Any] {
            let key = provider == .ollama ? "think" : "reasoning_effort"
            if retryBody.removeValue(forKey: key) != nil {
                urlRequest.httpBody = try ChatFileReader.requestData(retryBody)
                (data, response) = try await load(urlRequest)
                try Task.checkCancellation()
            }
        }
        guard let http = response as? HTTPURLResponse else { throw MeetingTextGenerationError.emptyResponse }
        guard (200..<300).contains(http.statusCode) else { throw MeetingTextGenerationError.failed(http.statusCode) }
        if anthropicSummary {
            let text = try MeetingSummaryOutputPolicy.anthropicText(from: data, redactProviderErrors: provider == .customLLM)
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw MeetingTextGenerationError.emptyResponse }
            return text
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw MeetingTextGenerationError.emptyResponse }
        let text: String?
        switch MeetingSummaryBackendOption.resolved(request.config.meetingSummaryBackend) {
        case .openAI: text = MeetingSummaryClient.extractOpenAIText(from: json)
        case .ollama: text = (json["message"] as? [String: Any])?["content"] as? String
        case .anthropic: text = MeetingSummaryClient.extractAnthropicText(from: json)
        case .gemini: text = try GeminiAPIRequest.extractText(from: json)
        case .customLLM where request.config.customLLMFormat == CustomLLMFormat.anthropic.rawValue:
            text = MeetingSummaryClient.extractAnthropicText(from: json)
        default: text = MeetingSummaryClient.extractOpenRouterText(from: json)
        }
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw MeetingTextGenerationError.emptyResponse }
        return text
    }

    func generateConversationTitle(_ request: MeetingTextGenerationRequest) async throws -> String? {
        try await generate(request)
    }

    static func model(_ config: AppConfig) -> String {
        let provider = MeetingSummaryBackendOption.resolved(config.meetingSummaryBackend)
        let configured = config[keyPath: provider.modelKeyPath].trimmingCharacters(in: .whitespacesAndNewlines)
        if !configured.isEmpty { return configured }
        switch provider {
        case .chatGPT, .openAI: return OpenAIAPISettings.defaultTextModel
        case .anthropic: return SummaryModelPreset.anthropicModels.first?.id ?? "claude-sonnet-5-5"
        case .gemini: return GeminiAPISettings.defaultTextModel
        case .claudeCode: return "CLI default"
        case .openRouter: return "openrouter/free"
        case .ollama: return "qwen3.5"
        default: return ""
        }
    }
    private static func credential(_ config: AppConfig) -> String {
        switch MeetingSummaryBackendOption.resolved(config.meetingSummaryBackend) {
        case .openAI: return MeetingSummaryClient.resolvedOpenAIAPIKey(config: config)
        case .anthropic: return MeetingSummaryClient.resolvedAnthropicAPIKey(config: config)
        case .gemini: return MeetingSummaryClient.resolvedGeminiAPIKey(config: config)
        case .openRouter: return OpenRouterCredentialResolver.resolvedAPIKey(legacyAPIKey: config.openRouterAPIKey)
        case .customLLM: return config.customLLMAPIKey
        default: return ""
        }
    }

    static func makeRequest(_ input: MeetingTextGenerationRequest, credential: String) throws -> URLRequest {
        let config = input.config
        let provider = MeetingSummaryBackendOption.resolved(config.meetingSummaryBackend)
        let model = model(config)
        guard !model.isEmpty else { throw MeetingTextGenerationError.missingConnection }
        let supportsChatImageFormat = provider == .openRouter || (input.allowSummaryImageEndpoints &&
            (provider == .lmStudio || (provider == .customLLM && config.customLLMFormat != CustomLLMFormat.anthropic.rawValue)))
        let content: Any = input.images.isEmpty || !supportsChatImageFormat ? input.user : ([["type": "text", "text": input.user]] + input.images.map(\.chatContent))
        let messages: [[String: Any]] = [["role": "system", "content": input.system], ["role": "user", "content": content]]
        var body: [String: Any] = ["model": model, "messages": messages, "max_tokens": input.maxOutputTokens]
        let url: URL
        var anthropic = false
        switch provider {
        case .openAI:
            guard !credential.isEmpty else { throw MeetingTextGenerationError.missingConnection }
            url = URL(string: "https://api.openai.com/v1/responses")!
            let effort = ReasoningEffortPolicy.openAI.apiValue(for: model, preferred: config.meetingSummaryReasoningEffort)
            // Responses counts reasoning and visible text against the same limit.
            // Reserve space for reasoning plus the complete structured answer.
            // https://developers.openai.com/api/docs/guides/reasoning
            let requestedBudget = effort != nil && effort != "none" ? max(input.maxOutputTokens, 32_768) : input.maxOutputTokens
            let budget = min(requestedBudget, max(1, input.outputTokenLimit ?? requestedBudget))
            body = ["model": model, "instructions": input.system, "input": input.user, "store": false, "max_output_tokens": budget]
            if !input.images.isEmpty {
                body["input"] = [["role": "user", "content": [["type": "input_text", "text": input.user]] + input.images.map(\.responsesContent)]]
            }
            if let effort { body["reasoning"] = ["effort": effort] }
        case .openRouter:
            guard !credential.isEmpty else { throw MeetingTextGenerationError.missingConnection }
            url = URL(string: "https://openrouter.ai/api/v1/chat/completions")!
        case .anthropic:
            guard !credential.isEmpty else { throw MeetingTextGenerationError.missingConnection }
            url = URL(string: "https://api.anthropic.com/v1/messages")!
            anthropic = true
            body = ["model": model, "system": input.system, "messages": [["role": "user", "content": input.user]], "max_tokens": input.maxOutputTokens]
        case .gemini:
            guard !credential.isEmpty else { throw MeetingTextGenerationError.missingConnection }
            var parts: [[String: Any]] = [["text": input.user]]
            if !input.images.isEmpty {
                parts.append(contentsOf: input.images.map(\.geminiContent))
            }
            let maxOutput: Int?
            if input.allowSummaryImageEndpoints {
                maxOutput = MeetingSummaryOutputPolicy.normalizedLimit(config.meetingSummaryMaxOutputTokens)
            } else {
                let desired = max(input.maxOutputTokens, GeminiAPISettings.minimumThinkingMaxOutputTokens)
                maxOutput = input.outputTokenLimit.map { min(desired, max(1, $0)) } ?? desired
            }
            let geminiRequest = try GeminiAPIRequest.makeGenerateContent(
                model: model,
                apiKey: credential,
                systemInstruction: input.system,
                contents: [["role": "user", "parts": parts]],
                maxOutputTokens: maxOutput,
                timeout: 120
            )
            guard (geminiRequest.httpBody?.count ?? 0) <= ChatFileReader.maximumRequestBytes else { throw ChatFileError.tooLarge }
            return geminiRequest
        case .ollama:
            guard let base = URL(string: config.ollamaURL.isEmpty ? "http://localhost:11434" : config.ollamaURL), ["http", "https"].contains(base.scheme ?? "") else { throw MeetingTextGenerationError.invalidEndpoint }
            url = base.appendingPathComponent("api/chat")
            body.removeValue(forKey: "max_tokens"); body["stream"] = false
            if let think = ReasoningEffortPolicy.ollama.ollamaThinkValue(
                for: model,
                preferred: config.meetingSummaryReasoningEffort
            ) {
                body["think"] = think
            }
            // Local models may think by default without a request-level flag.
            // Keep a bounded allowance for both thinking and the answer envelope.
            body["options"] = ["num_predict": min(max(input.maxOutputTokens, 8_192), max(1, input.outputTokenLimit ?? Int.max))]
        case .lmStudio:
            guard let resolved = MeetingSummaryClient.resolveLMStudioURL(config: config) else { throw MeetingTextGenerationError.invalidEndpoint }
            url = resolved
            if let effort = ReasoningEffortPolicy.lmStudio.apiValue(
                for: model,
                preferred: config.meetingSummaryReasoningEffort
            ) {
                body["reasoning_effort"] = effort
            }
        case .customLLM:
            let format = CustomLLMFormat(rawValue: config.customLLMFormat) ?? .openAI
            guard let resolved = MeetingSummaryClient.resolveCustomLLMURL(config: config, format: format) else { throw MeetingTextGenerationError.invalidEndpoint }
            url = resolved; anthropic = format == .anthropic
            if anthropic {
                guard !credential.isEmpty else { throw MeetingTextGenerationError.missingConnection }
                body = ["model": model, "system": input.system, "messages": [["role": "user", "content": input.user]], "max_tokens": input.maxOutputTokens]
            } else if url.host == "api.openai.com" {
                body["max_completion_tokens"] = body.removeValue(forKey: "max_tokens")
            }
        default: throw MeetingTextGenerationError.invalidEndpoint
        }
        if !input.images.isEmpty {
            let additional = input.allowSummaryImageEndpoints && [.ollama, .lmStudio, .customLLM].contains(provider)
            guard [.openAI, .openRouter, .anthropic].contains(provider) || additional else { throw ChatFileError.unsupportedProvider }
            if anthropic {
                body["messages"] = [["role": "user", "content": [["type": "text", "text": input.user]] + input.images.map(\.anthropicContent)]]
            } else if provider == .ollama {
                body["messages"] = [["role": "system", "content": input.system],
                                    ["role": "user", "content": input.user, "images": input.images.map { $0.data.base64EncodedString() }]]
            }
        }
        if input.allowSummaryImageEndpoints && !anthropic {
            // Summary output is provider-controlled unless the user sets a cap.
            let limit = MeetingSummaryOutputPolicy.normalizedLimit(config.meetingSummaryMaxOutputTokens)
            for key in ["max_tokens", "max_completion_tokens", "max_output_tokens"] where body[key] != nil {
                body[key] = limit
            }
            if provider == .ollama {
                body["options"] = limit.map { ["num_predict": $0] }
            }
        }
        var request = URLRequest(url: url); request.httpMethod = "POST"; request.timeoutInterval = provider == .ollama || provider == .lmStudio || provider == .customLLM ? 300 : 120
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if anthropic { request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version") }
        if !credential.isEmpty { request.setValue(anthropic ? credential : "Bearer \(credential)", forHTTPHeaderField: anthropic ? "x-api-key" : "Authorization") }
        if provider == .openRouter { request.setValue(AppIdentity.displayName, forHTTPHeaderField: "X-OpenRouter-Title") }
        if provider == .anthropic {
            let anthropicRequest = try AnthropicAPIRequest.make(url: url, apiKey: credential,
                workspaceID: MeetingSummaryClient.resolvedAnthropicWorkspaceID(config: config), body: body, timeout: request.timeoutInterval)
            guard (anthropicRequest.httpBody?.count ?? 0) <= ChatFileReader.maximumRequestBytes else { throw ChatFileError.tooLarge }
            return anthropicRequest
        }
        request.httpBody = try ChatFileReader.requestData(body)
        if provider == .customLLM { try CustomLLMRequestHeaders.apply(config.customLLMHeaders, to: &request) }
        return request
    }
}
