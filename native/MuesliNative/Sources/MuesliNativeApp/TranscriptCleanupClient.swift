import Foundation
import MuesliCore

enum TranscriptCleanupError: LocalizedError {
    case missingConfiguration(String)
    case rejectedOutput
    case emptyResponse(String)
    case backendFailed(String)

    var errorDescription: String? {
        switch self {
        case let .missingConfiguration(message):
            return message
        case .rejectedOutput:
            return "Transcript cleanup output was rejected by safety checks."
        case let .emptyResponse(backend):
            return "\(backend) returned an empty transcript cleanup response."
        case let .backendFailed(message):
            return message
        }
    }
}

struct TranscriptCleanupResult {
    let rawOutput: String
    let cleanedOutput: String
    let model: String
}

enum TranscriptCleanupClient {
    private static let openAIResponsesURL = URL(string: "https://api.openai.com/v1/responses")!
    private static let anthropicURL = URL(string: "https://api.anthropic.com/v1/messages")!
    private static let openRouterURL = URL(string: "https://openrouter.ai/api/v1/chat/completions")!
    private static let defaultOllamaBaseURL = URL(string: "http://localhost:11434")!
    private static let requestTimeout: TimeInterval = 120
    private static let defaultMaxOutputTokens = 1000
    private static let hostedAppContextCharacterLimit = 5_000

    static func defaultModel(for backend: TranscriptCleanupBackendOption) -> String {
        if backend == .gemma4LiteRT {
            return Gemma4LiteRTModel.e2b.repoID
        }
        switch backend.llmBackend {
        case .some(.chatGPT):
            return SummaryModelPreset.chatGPTTranscriptCleanupModels.first?.id ?? "gpt-6-luna"
        case .some(.openAI):
            return OpenAIAPISettings.defaultTextModel
        case .some(.anthropic):
            return SummaryModelPreset.anthropicModels.first?.id ?? "claude-sonnet-5-5"
        case .some(.gemini):
            return GeminiAPISettings.defaultTextModel
        case .some(.openRouter):
            return SummaryModelPreset.openRouterModels.first?.id ?? "openrouter/free"
        case .some(.ollama):
            return "qwen3.5"
        case .some(.lmStudio), .some(.customLLM):
            return ""
        case nil:
            return PostProcessorOption.defaultOption.id
        default:
            return ""
        }
    }

    static func configuredModel(for backend: TranscriptCleanupBackendOption, config: AppConfig) -> String {
        if backend == .gemma4LiteRT {
            return Gemma4LiteRTModel.resolved(config.postProcessorGemmaModel).repoID
        }
        let raw: String
        switch backend.llmBackend {
        case .some(.chatGPT):
            raw = config.postProcessorChatGPTModel
        case .some(.openAI):
            raw = config.postProcessorOpenAIModel
        case .some(.anthropic):
            raw = config.postProcessorAnthropicModel
        case .some(.gemini):
            raw = config.postProcessorGeminiModel
        case .some(.openRouter):
            raw = config.postProcessorOpenRouterModel
        case .some(.ollama):
            raw = config.postProcessorOllamaModel
        case .some(.lmStudio):
            raw = config.postProcessorLMStudioModel
        case .some(.customLLM):
            raw = config.postProcessorCustomLLMModel
        case nil:
            raw = config.activePostProcessorId
        default:
            raw = ""
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? defaultModel(for: backend) : trimmed
    }

    static func hasRequiredSettings(
        for backend: TranscriptCleanupBackendOption,
        config: AppConfig,
        isChatGPTAuthenticated: Bool,
        modelOverride: String? = nil,
        isOpenRouterAuthenticated: Bool? = nil
    ) -> Bool {
        if backend == .gemma4LiteRT {
            let model = Gemma4LiteRTModel.resolved(config.postProcessorGemmaModel)
            return Gemma4LiteRTModelStore.isAvailableLocally(model: model)
        }
        switch backend.llmBackend {
        case .some(.chatGPT):
            return isChatGPTAuthenticated
        case .some(.openAI):
            return !MeetingSummaryClient.resolvedOpenAIAPIKey(config: config).isEmpty
        case .some(.anthropic):
            return !MeetingSummaryClient.resolvedAnthropicAPIKey(config: config).isEmpty
        case .some(.gemini):
            return !MeetingSummaryClient.resolvedGeminiAPIKey(config: config).isEmpty
        case .some(.openRouter):
            if let isOpenRouterAuthenticated {
                return isOpenRouterAuthenticated
                    || !config.openRouterAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            return !resolvedOpenRouterAPIKey(config: config).isEmpty
        case .some(.ollama):
            return resolveConfiguredOllamaURL(config: config) != nil
        case .some(.lmStudio):
            let model = modelOverride ?? configuredModel(for: backend, config: config)
            return !model.isEmpty
                && MeetingSummaryClient.resolveLMStudioURL(config: cleanupConfig(config, model: model)) != nil
        case .some(.customLLM):
            let model = modelOverride ?? configuredModel(for: backend, config: config)
            let format = CustomLLMFormat(rawValue: config.customLLMFormat) ?? .openAI
            let key = config.customLLMAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
            let keyCommand = config.customLLMAPIKeyCommand.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasAPIKey = !key.isEmpty || !keyCommand.isEmpty
            let headersAreValid = (try? CustomLLMRequestHeaders.validated(config.customLLMHeaders)) != nil
            return headersAreValid
                && !model.isEmpty
                && resolveConfiguredCustomLLMURL(config: config, format: format) != nil
                && (!MeetingSummaryClient.customLLMRequiresAPIKey(config: config) || hasAPIKey)
        case nil:
            return true
        default:
            return false
        }
    }

    static func clean(
        text: String,
        systemPrompt: String,
        appContext: String?,
        backend: TranscriptCleanupBackendOption,
        config: AppConfig,
        send: @Sendable (URLRequest) async throws -> (Data, URLResponse) = { try await URLSession.shared.data(for: $0) }
    ) async throws -> TranscriptCleanupResult {
        let model = configuredModel(for: backend, config: config)
        let userPrompt = Qwen3PostProcessorConfig.formatInput(
            text,
            appContext: appContext,
            maxAppContextCharacters: hostedAppContextCharacterLimit
        )
        let effectiveSystemPrompt = systemPromptWithAppContextGuidance(systemPrompt, appContext: appContext)
        let raw = try await generate(
            systemPrompt: effectiveSystemPrompt,
            userPrompt: userPrompt,
            backend: backend,
            model: model,
            config: config,
            maxOutputTokens: backend.llmBackend == .anthropic ? AnthropicModelPolicy.cleanupMaxOutputTokens : nil,
            reasoningEffort: config.transcriptCleanupReasoningEffort,
            defaultLocalEffort: .off,
            logCategory: "postproc",
            send: send
        )

        let cleaned = cleanOutput(raw)
        let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty, Qwen3DeletionCueDetector.containsDeletionCue(text) {
            return TranscriptCleanupResult(rawOutput: raw, cleanedOutput: trimmed, model: model)
        }
        if Qwen3PostProcessorOutputCleaner.shouldFallbackToInput(
            cleaned: trimmed,
            input: text,
            preserveLength: TranscriptCleanupPrompts.isBuiltInDefaultPrompt(systemPrompt)
        ) {
            throw TranscriptCleanupError.rejectedOutput
        }
        return TranscriptCleanupResult(rawOutput: raw, cleanedOutput: trimmed, model: model)
    }

    static func generate(
        systemPrompt: String,
        userPrompt: String,
        backend: TranscriptCleanupBackendOption,
        model: String,
        config: AppConfig,
        maxOutputTokens: Int? = nil,
        reasoningEffort: ReasoningEffort? = nil,
        defaultLocalEffort: ReasoningEffort? = nil,
        logCategory: String = "generation",
        send: @Sendable (URLRequest) async throws -> (Data, URLResponse) = { try await URLSession.shared.data(for: $0) }
    ) async throws -> String {
        guard let llmBackend = backend.llmBackend else {
            throw TranscriptCleanupError.missingConfiguration("Local generation is handled on device.")
        }
        switch llmBackend {
        case .chatGPT:
            return try await ChatGPTResponsesClient.respond(
                systemPrompt: systemPrompt,
                userPrompt: userPrompt,
                model: model,
                maxOutputTokens: maxOutputTokens,
                reasoningEffort: reasoningEffort,
                logCategory: logCategory
            )
        case .openAI:
            return try await cleanWithOpenAI(
                systemPrompt: systemPrompt,
                userPrompt: userPrompt,
                model: model,
                config: config,
                maxOutputTokens: maxOutputTokens ?? defaultMaxOutputTokens,
                reasoningEffort: reasoningEffort
            )
        case .anthropic:
            let apiKey = MeetingSummaryClient.resolvedAnthropicAPIKey(config: config)
            guard !apiKey.isEmpty else {
                throw TranscriptCleanupError.missingConfiguration("Anthropic transcript cleanup requires an API key.")
            }
            return try await cleanWithAnthropic(
                requestURL: anthropicURL,
                apiKey: apiKey,
                systemPrompt: systemPrompt,
                userPrompt: userPrompt,
                model: model,
                maxOutputTokens: maxOutputTokens ?? defaultMaxOutputTokens,
                backend: "Anthropic",
                workspaceID: MeetingSummaryClient.resolvedAnthropicWorkspaceID(config: config)
            )
        case .gemini:
            let apiKey = MeetingSummaryClient.resolvedGeminiAPIKey(config: config)
            guard !apiKey.isEmpty else {
                throw TranscriptCleanupError.missingConfiguration("Gemini transcript cleanup requires an API key.")
            }
            return try await cleanWithGemini(
                apiKey: apiKey,
                systemPrompt: systemPrompt,
                userPrompt: userPrompt,
                model: GeminiAPISettings.normalizedModel(model),
                maxOutputTokens: maxOutputTokens
            )
        case .openRouter:
            let apiKey = resolvedOpenRouterAPIKey(config: config)
            return try await cleanWithChatCompletions(
                backend: "OpenRouter",
                requestURL: openRouterURL,
                apiKey: apiKey,
                systemPrompt: systemPrompt,
                userPrompt: userPrompt,
                model: model,
                maxOutputTokens: maxOutputTokens ?? defaultMaxOutputTokens,
                send: send
            )
        case .ollama:
            return try await cleanWithOllama(
                systemPrompt: systemPrompt,
                userPrompt: userPrompt,
                model: model,
                config: config,
                maxOutputTokens: maxOutputTokens ?? defaultMaxOutputTokens,
                reasoningEffort: reasoningEffort,
                defaultLocalEffort: defaultLocalEffort,
                send: send
            )
        case .lmStudio:
            guard let requestURL = MeetingSummaryClient.resolveLMStudioURL(config: cleanupConfig(config, model: model)) else {
                throw TranscriptCleanupError.missingConfiguration("Invalid LM Studio URL: \(config.lmStudioURL)")
            }
            let effort = ReasoningEffortPolicy.lmStudio.apiValue(
                for: model,
                preferred: reasoningEffort,
                defaultEffortOverride: defaultLocalEffort
            )
            return try await cleanWithChatCompletions(
                backend: "LM Studio",
                requestURL: requestURL,
                apiKey: "",
                systemPrompt: systemPrompt,
                userPrompt: userPrompt,
                model: model,
                maxOutputTokens: maxOutputTokens ?? defaultMaxOutputTokens,
                reasoningEffort: effort,
                send: send
            )
        case .customLLM:
            let format = CustomLLMFormat(rawValue: config.customLLMFormat) ?? .openAI
            guard let requestURL = resolveConfiguredCustomLLMURL(config: config, format: format) else {
                throw TranscriptCleanupError.missingConfiguration("Invalid custom URL: \(config.customLLMURL)")
            }
            let configuredModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !configuredModel.isEmpty else {
                throw TranscriptCleanupError.missingConfiguration("No model selected. Enter a model in Settings.")
            }
            if MeetingSummaryClient.customLLMRequiresAPIKey(config: config),
               config.customLLMAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               config.customLLMAPIKeyCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw TranscriptCleanupError.missingConfiguration(
                    "Enter an API key or API key command for the selected Custom LLM format."
                )
            }
            let extraHeaders: [String: String]
            do {
                extraHeaders = try CustomLLMRequestHeaders.validated(config.customLLMHeaders)
            } catch {
                throw TranscriptCleanupError.missingConfiguration(error.localizedDescription)
            }
            let apiKey = try await MeetingSummaryClient.resolveCustomLLMAPIKey(config: config)
            if MeetingSummaryClient.customLLMRequiresAPIKey(config: config) && apiKey.isEmpty {
                throw TranscriptCleanupError.missingConfiguration(
                    "Enter an API key or API key command for the selected Custom LLM format."
                )
            }
            switch format {
            case .openAI:
                return try await cleanWithChatCompletions(
                    backend: "Custom LLM",
                    requestURL: requestURL,
                    apiKey: apiKey,
                    systemPrompt: systemPrompt,
                    userPrompt: userPrompt,
                    model: configuredModel,
                    maxOutputTokens: maxOutputTokens ?? defaultMaxOutputTokens,
                    extraHeaders: extraHeaders,
                    send: send
                )
            case .anthropic:
                return try await cleanWithAnthropic(
                    requestURL: requestURL,
                    apiKey: apiKey,
                    systemPrompt: systemPrompt,
                    userPrompt: userPrompt,
                    model: configuredModel,
                    maxOutputTokens: maxOutputTokens ?? defaultMaxOutputTokens,
                    extraHeaders: extraHeaders
                )
            }
        default:
            throw TranscriptCleanupError.missingConfiguration("Unsupported transcript cleanup backend: \(backend.label)")
        }
    }

    static func cleanOutput(_ text: String, headings: Qwen3PostProcessorOutputCleaner.HeadingPolicy = .remove) -> String {
        guard !text.isEmpty else { return text }
        var result = Qwen3PostProcessorOutputCleaner.clean(text, headings: headings)
        result = result.replacingOccurrences(of: #"\r\n?"#, with: "\n", options: .regularExpression)
        result = result.replacingOccurrences(of: #"[ \t]+([,;:!?]|\.(?![./\w]))"#, with: "$1", options: .regularExpression)
        result = result.replacingOccurrences(of: #"(?<=\S)[ \t]{2,}"#, with: " ", options: .regularExpression)
        result = result.replacingOccurrences(of: #"(?m)[ \t]+$"#, with: "", options: .regularExpression)
        result = result.replacingOccurrences(of: #"[ \t]*\n"#, with: "\n", options: .regularExpression)
        result = result.replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func systemPromptWithAppContextGuidance(_ systemPrompt: String, appContext: String?) -> String {
        guard let appContext, !appContext.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return systemPrompt
        }
        guard !systemPrompt.contains("<APP-CONTEXT>") else { return systemPrompt }
        return systemPrompt + "\n\n" + appContextGuidance
    }

    private static let appContextGuidance = "The user input may include an <APP-CONTEXT> section with focused app, document, URL, selected text, or OCR screen text. Use it only to resolve obvious transcription errors, names, acronyms, and formatting intent. Never copy app context into the output unless the user dictated it."

    static func resolvedOpenRouterAPIKey(
        config: AppConfig,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        credentialStore: OpenRouterCredentialStore = OpenRouterCredentialStore()
    ) -> String {
        OpenRouterCredentialResolver.resolvedAPIKey(
            legacyAPIKey: config.openRouterAPIKey,
            environment: environment,
            credentialStore: credentialStore
        )
    }

    private static func cleanupConfig(_ config: AppConfig, model: String) -> AppConfig {
        var copy = config
        copy.lmStudioModel = model
        return copy
    }

    private static func resolveConfiguredCustomLLMURL(config: AppConfig, format: CustomLLMFormat) -> URL? {
        guard !config.customLLMURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return MeetingSummaryClient.resolveCustomLLMURL(config: config, format: format)
    }

    private static func cleanWithOpenAI(
        systemPrompt: String,
        userPrompt: String,
        model: String,
        config: AppConfig,
        maxOutputTokens: Int = defaultMaxOutputTokens,
        reasoningEffort: ReasoningEffort? = nil
    ) async throws -> String {
        let apiKey = MeetingSummaryClient.resolvedOpenAIAPIKey(config: config)
        guard !apiKey.isEmpty else {
            throw TranscriptCleanupError.missingConfiguration("OpenAI API key is not configured.")
        }
        let body = openAIRequestBody(
            systemPrompt: systemPrompt,
            userPrompt: userPrompt,
            model: model,
            maxOutputTokens: maxOutputTokens,
            reasoningEffort: reasoningEffort
        )
        var request = URLRequest(url: openAIResponsesURL)
        request.timeoutInterval = requestTimeout
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: request)
        try validateHTTPResponse(response, data: data, backend: "OpenAI")
        guard
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let text = extractResponsesText(from: json),
            !text.isEmpty
        else {
            throw TranscriptCleanupError.emptyResponse("OpenAI")
        }
        return text
    }

    static func openAIRequestBody(
        systemPrompt: String,
        userPrompt: String,
        model: String,
        maxOutputTokens: Int = defaultMaxOutputTokens,
        reasoningEffort: ReasoningEffort? = nil
    ) -> [String: Any] {
        var body: [String: Any] = [
            "model": model,
            "instructions": systemPrompt,
            "input": userPrompt,
            "max_output_tokens": maxOutputTokens,
        ]
        if let effort = ReasoningEffortPolicy.openAI.apiValue(for: model, preferred: reasoningEffort) {
            body["reasoning"] = ["effort": effort]
        }
        return body
    }

    static func ollamaRequestBody(
        systemPrompt: String,
        userPrompt: String,
        model: String,
        maxOutputTokens: Int = defaultMaxOutputTokens,
        reasoningEffort: ReasoningEffort? = nil,
        defaultLocalEffort: ReasoningEffort? = .off,
        includeThinking: Bool = true
    ) -> [String: Any] {
        var body: [String: Any] = [
            "model": model,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": userPrompt],
            ],
            "stream": false,
            "options": ["num_predict": maxOutputTokens],
        ]
        if includeThinking,
           let think = ReasoningEffortPolicy.ollama.ollamaThinkValue(
               for: model,
               preferred: reasoningEffort,
               defaultEffortOverride: defaultLocalEffort
           ) {
            body["think"] = think
        }
        return body
    }

    private static func cleanWithOllama(
        systemPrompt: String,
        userPrompt: String,
        model: String,
        config: AppConfig,
        maxOutputTokens: Int = defaultMaxOutputTokens,
        reasoningEffort: ReasoningEffort? = nil,
        defaultLocalEffort: ReasoningEffort? = nil,
        send: @Sendable (URLRequest) async throws -> (Data, URLResponse) = { try await URLSession.shared.data(for: $0) }
    ) async throws -> String {
        let baseURL = resolveConfiguredOllamaURL(config: config)
        guard let baseURL else {
            throw TranscriptCleanupError.missingConfiguration("Invalid Ollama URL: \(config.ollamaURL)")
        }
        let chatURL = baseURL.appendingPathComponent("api/chat")
        func makeRequest(includeThinking: Bool) throws -> URLRequest {
            let body = ollamaRequestBody(
                systemPrompt: systemPrompt,
                userPrompt: userPrompt,
                model: model,
                maxOutputTokens: maxOutputTokens,
                reasoningEffort: reasoningEffort,
                defaultLocalEffort: defaultLocalEffort,
                includeThinking: includeThinking
            )
            var request = URLRequest(url: chatURL)
            request.timeoutInterval = requestTimeout
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            return request
        }

        var (data, response) = try await send(try makeRequest(includeThinking: true))
        if let http = response as? HTTPURLResponse,
           ReasoningEffortPolicy.isUnsupportedOllamaThinkError(statusCode: http.statusCode, data: data) {
            try Task.checkCancellation()
            (data, response) = try await send(try makeRequest(includeThinking: false))
        }
        try validateHTTPResponse(response, data: data, backend: "Ollama")
        guard
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let message = json["message"] as? [String: Any],
            let text = message["content"] as? String,
            !text.isEmpty
        else {
            throw TranscriptCleanupError.emptyResponse("Ollama")
        }
        return text
    }

    private static func resolveConfiguredOllamaURL(config: AppConfig) -> URL? {
        let rawURL = config.ollamaURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawURL.isEmpty else { return defaultOllamaBaseURL }
        guard
            let url = URL(string: rawURL),
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
            let scheme = components.scheme?.lowercased(),
            scheme == "http" || scheme == "https",
            let host = components.host,
            !host.isEmpty
        else {
            return nil
        }
        return url
    }

    private static func cleanWithGemini(
        apiKey: String,
        systemPrompt: String,
        userPrompt: String,
        model: String,
        maxOutputTokens: Int? = nil
    ) async throws -> String {
        let request = try GeminiAPIRequest.makeGenerateContent(
            model: model,
            apiKey: apiKey,
            systemInstruction: systemPrompt,
            contents: [["role": "user", "parts": [["text": userPrompt]]]],
            maxOutputTokens: maxOutputTokens,
            timeout: requestTimeout
        )
        let (data, response) = try await URLSession.shared.data(for: request)
        try validateHTTPResponse(response, data: data, backend: "Gemini")
        do {
            guard let text = try GeminiAPIRequest.extractText(from: data), !text.isEmpty else {
                throw TranscriptCleanupError.emptyResponse("Gemini")
            }
            return text
        } catch let error as TranscriptCleanupError {
            throw error
        } catch {
            throw TranscriptCleanupError.backendFailed(error.localizedDescription)
        }
    }

    static func chatCompletionsRequestBody(
        requestURL: URL,
        systemPrompt: String,
        userPrompt: String,
        model: String,
        maxOutputTokens: Int = defaultMaxOutputTokens,
        reasoningEffort: String? = nil
    ) -> [String: Any] {
        var body: [String: Any] = [
            "model": model,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": userPrompt],
            ],
        ]
        let tokenKey = requestURL.host?.contains("openai.com") == true ? "max_completion_tokens" : "max_tokens"
        body[tokenKey] = maxOutputTokens
        if let reasoningEffort, !reasoningEffort.isEmpty {
            body["reasoning_effort"] = reasoningEffort
        }
        return body
    }

    private static func cleanWithChatCompletions(
        backend: String,
        requestURL: URL,
        apiKey: String,
        systemPrompt: String,
        userPrompt: String,
        model: String,
        maxOutputTokens: Int = defaultMaxOutputTokens,
        reasoningEffort: String? = nil,
        extraHeaders: [String: String] = [:],
        send: @Sendable (URLRequest) async throws -> (Data, URLResponse) = { try await URLSession.shared.data(for: $0) }
    ) async throws -> String {
        func makeRequest(reasoningEffort: String?) throws -> URLRequest {
            let body = chatCompletionsRequestBody(
                requestURL: requestURL,
                systemPrompt: systemPrompt,
                userPrompt: userPrompt,
                model: model,
                maxOutputTokens: maxOutputTokens,
                reasoningEffort: reasoningEffort
            )
            var request = URLRequest(url: requestURL)
            request.timeoutInterval = requestTimeout
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedKey.isEmpty {
                request.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
            }
            for (name, value) in extraHeaders {
                request.setValue(value, forHTTPHeaderField: name)
            }
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            return request
        }

        var (data, response) = try await send(try makeRequest(reasoningEffort: reasoningEffort))
        if reasoningEffort != nil,
           let http = response as? HTTPURLResponse,
           ReasoningEffortPolicy.isUnsupportedReasoningEffortError(statusCode: http.statusCode, data: data) {
            try Task.checkCancellation()
            (data, response) = try await send(try makeRequest(reasoningEffort: nil))
        }
        try validateHTTPResponse(response, data: data, backend: backend)
        guard
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let text = extractChatCompletionsText(from: json),
            !text.isEmpty
        else {
            throw TranscriptCleanupError.emptyResponse(backend)
        }
        return text
    }

    private static func cleanWithAnthropic(
        requestURL: URL,
        apiKey: String,
        systemPrompt: String,
        userPrompt: String,
        model: String,
        maxOutputTokens: Int = defaultMaxOutputTokens,
        backend: String = "Custom LLM",
        workspaceID: String = "",
        extraHeaders: [String: String] = [:]
    ) async throws -> String {
        var body: [String: Any] = [
            "model": model,
            "max_tokens": maxOutputTokens,
            "system": systemPrompt,
            "messages": [["role": "user", "content": userPrompt]],
        ]
        if backend == "Anthropic", let effort = AnthropicModelPolicy.briefTaskEffort(for: model) {
            body["output_config"] = ["effort": effort]
        }
        var request = try AnthropicAPIRequest.make(
            url: requestURL,
            apiKey: apiKey,
            workspaceID: workspaceID,
            body: body,
            timeout: requestTimeout
        )
        for (name, value) in extraHeaders {
            request.setValue(value, forHTTPHeaderField: name)
        }

        let (data, response) = try await URLSession.shared.data(for: request)
        try validateHTTPResponse(response, data: data, backend: backend)
        guard
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let text = extractAnthropicText(from: json),
            !text.isEmpty
        else {
            throw TranscriptCleanupError.emptyResponse(backend)
        }
        return text
    }

    private static func validateHTTPResponse(_ response: URLResponse, data: Data, backend: String) throws {
        guard let http = response as? HTTPURLResponse else { return }
        guard (200..<300).contains(http.statusCode) else {
            if backend == "Custom LLM" {
                throw TranscriptCleanupError.backendFailed(
                    "Custom LLM cleanup failed with HTTP \(http.statusCode)."
                )
            }
            let message = extractErrorMessage(from: data)
                ?? String(data: data, encoding: .utf8)
                ?? "HTTP \(http.statusCode)"
            throw TranscriptCleanupError.backendFailed("\(backend) cleanup failed. \(message)")
        }
    }

    private static func extractResponsesText(from payload: [String: Any]) -> String? {
        if let outputText = payload["output_text"] as? String, !outputText.isEmpty {
            return outputText.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let output = payload["output"] as? [[String: Any]] {
            let parts = output.flatMap { item -> [String] in
                guard let content = item["content"] as? [[String: Any]] else { return [] }
                return content.compactMap { $0["text"] as? String }
            }
            let joined = parts.joined()
            return joined.isEmpty ? nil : joined.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }

    private static func extractChatCompletionsText(from payload: [String: Any]) -> String? {
        guard let choices = payload["choices"] as? [[String: Any]] else { return nil }
        for choice in choices {
            if let message = choice["message"] as? [String: Any],
               let content = message["content"] as? String,
               !content.isEmpty {
                return content.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let text = choice["text"] as? String, !text.isEmpty {
                return text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return nil
    }

    private static func extractAnthropicText(from payload: [String: Any]) -> String? {
        guard let content = payload["content"] as? [[String: Any]] else { return nil }
        let parts = content.compactMap { item -> String? in
            guard (item["type"] as? String) == nil || (item["type"] as? String) == "text" else { return nil }
            return item["text"] as? String
        }
        let joined = parts.joined()
        return joined.isEmpty ? nil : joined.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func extractErrorMessage(from data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        if let error = json["error"] as? String, !error.isEmpty {
            return error
        }
        if let error = json["error"] as? [String: Any] {
            if let message = error["message"] as? String, !message.isEmpty { return message }
            if let code = error["code"] as? String, !code.isEmpty { return code }
            return String(describing: error)
        }
        if let message = json["message"] as? String, !message.isEmpty { return message }
        if let detail = json["detail"] as? String, !detail.isEmpty { return detail }
        return nil
    }
}
