import Foundation
import MuesliCore
import os
import Testing
@testable import MuesliNativeApp

@Suite("Gemini API provider")
struct GeminiProviderTests {
    @Test("API key resolution prefers nonblank GEMINI_API_KEY override over saved key")
    func apiKeyResolution() {
        #expect(
            GeminiAPISettings.resolvedAPIKey(environmentValue: "  AIzaEnvKey  ", savedValue: "AIzaSavedKey")
                == "AIzaEnvKey"
        )
        #expect(
            GeminiAPISettings.resolvedAPIKey(environmentValue: "   ", savedValue: "  AIzaSavedKey  ")
                == "AIzaSavedKey"
        )
        #expect(
            GeminiAPISettings.resolvedAPIKey(environmentValue: nil, savedValue: "AIzaSavedKey")
                == "AIzaSavedKey"
        )
    }

    @Test("model normalization trims whitespace, strips models/ prefix, and applies defaults")
    func modelNormalization() {
        #expect(GeminiAPISettings.defaultTextModel == "gemini-helium")
        #expect(GeminiAPISettings.defaultTranscriptionModel == "gemini-transcribe-1")
        #expect(GeminiAPISettings.normalizedModel("  models/gemini-helium  ") == "gemini-helium")
        #expect(GeminiAPISettings.normalizedModel("") == "gemini-helium")
        #expect(
            GeminiAPISettings.normalizedModel("  ", default: GeminiAPISettings.defaultTranscriptionModel)
                == "gemini-transcribe-1"
        )
        #expect(GeminiAPISettings.isDedicatedTranscriptionModel("gemini-transcribe-1"))
        #expect(GeminiAPISettings.isDedicatedTranscriptionModel("models/gemini-3.5-transcribe"))
        #expect(!GeminiAPISettings.isDedicatedTranscriptionModel("gemini-helium"))
        #expect(
            GeminiAPISettings.transcriptionEndpointURL(model: "gemini-transcribe-1")?.absoluteString
                == "https://generativelanguage.googleapis.com/v1beta/interactions"
        )
        #expect(
            GeminiAPISettings.transcriptionEndpointURL(model: "gemini-helium")?.absoluteString
                == "https://generativelanguage.googleapis.com/v1beta/models/gemini-helium:generateContent"
        )
    }

    @Test("generateContent request uses x-goog-api-key header, never URL query params, and omits maxOutputTokens when unset")
    func generateContentRequestShape() throws {
        let request = try GeminiAPIRequest.makeGenerateContent(
            model: "models/gemini-helium",
            apiKey: "  AQTestKey123  ",
            systemInstruction: "Summarize concisely.",
            contents: [["role": "user", "parts": [["text": "Hello team"]]]],
            maxOutputTokens: nil,
            timeout: 90
        )

        #expect(request.url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/models/gemini-helium:generateContent")
        #expect(request.url?.query == nil)
        #expect(request.httpMethod == "POST")
        #expect(request.timeoutInterval == 90)
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(request.value(forHTTPHeaderField: "x-goog-api-key") == "AQTestKey123")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)

        let body = try #require(
            request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        )
        let system = try #require(body["systemInstruction"] as? [String: Any])
        let systemParts = try #require(system["parts"] as? [[String: Any]])
        #expect(systemParts.first?["text"] as? String == "Summarize concisely.")
        #expect(body["generationConfig"] == nil)

        let capped = try GeminiAPIRequest.makeGenerateContent(
            model: "gemini-4-neon",
            apiKey: "AIzaTestKey123",
            contents: [["role": "user", "parts": [["text": "Hi"]]]],
            maxOutputTokens: 4096
        )
        let cappedBody = try #require(
            capped.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        )
        let generationConfig = try #require(cappedBody["generationConfig"] as? [String: Any])
        #expect(generationConfig["maxOutputTokens"] as? Int == 4096)
    }

    @Test("response extraction filters out thought parts and surfaces MAX_TOKENS and safety blocks")
    func responseExtraction() throws {
        let thinkingPayload = Data("""
        {
          "candidates": [
            {
              "finishReason": "STOP",
              "content": {
                "parts": [
                  { "text": "Internal reasoning...", "thought": true },
                  { "text": "## Key Takeaways\\n- Shipped Gemini support" }
                ]
              }
            }
          ]
        }
        """.utf8)
        let extracted = try GeminiAPIRequest.extractText(from: thinkingPayload)
        #expect(extracted == "## Key Takeaways\n- Shipped Gemini support")

        let truncatedPayload = Data("""
        {
          "candidates": [
            {
              "finishReason": "MAX_TOKENS",
              "content": { "parts": [{ "text": "Partial..." }] }
            }
          ]
        }
        """.utf8)
        #expect(throws: MeetingSummaryOutputPolicy.OutputError.self) {
            _ = try GeminiAPIRequest.extractText(from: truncatedPayload)
        }

        let continuationPayload = Data("""
        {
          "candidates": [
            {
              "finishReason": "CONTINUATION",
              "content": { "parts": [{ "text": "Partial long decode..." }] }
            }
          ]
        }
        """.utf8)
        do {
            _ = try GeminiAPIRequest.extractText(from: continuationPayload)
            Issue.record("Expected outputLimitReached for CONTINUATION finishReason")
        } catch MeetingSummaryOutputPolicy.OutputError.outputLimitReached {
            // Expected output-limit failure.
        } catch {
            Issue.record("Expected outputLimitReached, got \(error)")
        }

        let blockedPayload = Data("""
        {
          "promptFeedback": { "blockReason": "SAFETY" }
        }
        """.utf8)
        #expect(throws: MeetingSummaryOutputPolicy.OutputError.self) {
            _ = try GeminiAPIRequest.extractText(from: blockedPayload)
        }

        for reason in GeminiAPIRequest.blockedFinishReasons {
            let blockedCandidateWithText = Data("""
            {
              "candidates": [
                {
                  "finishReason": "\(reason)",
                  "content": {
                    "parts": [
                      { "text": "Partial blocked output that must not be returned" }
                    ]
                  }
                }
              ]
            }
            """.utf8)
            do {
                _ = try GeminiAPIRequest.extractText(from: blockedCandidateWithText)
                Issue.record("Expected blocked finishReason \(reason) to throw even when parts contain text")
            } catch MeetingSummaryOutputPolicy.OutputError.provider(let type, _) {
                #expect(type == reason)
            } catch {
                Issue.record("Expected OutputError.provider for \(reason), got \(error)")
            }
        }

        let audioTranscriptionPayload = Data("""
        {
          "candidates": [
            {
              "finishReason": "STOP",
              "content": {
                "parts": [
                  { "audioTranscription": { "text": "Hello team" } },
                  { "audioTranscription": { "text": "let's ship it." } }
                ]
              }
            }
          ]
        }
        """.utf8)
        #expect(try GeminiAPIRequest.extractText(from: audioTranscriptionPayload) == "Hello team let's ship it.")

        let interactionPayload = Data("""
        {
          "id": "interactions/abc123",
          "status": "completed",
          "steps": [
            { "id": "step_000", "type": "thought", "content": [{ "type": "text", "text": "hidden" }] },
            { "id": "step_001", "type": "model_output", "content": [{ "type": "text", "text": "Transcribed via Interactions." }] }
          ]
        }
        """.utf8)
        #expect(try GeminiAPIRequest.extractText(from: interactionPayload) == "Transcribed via Interactions.")

        let failedInteractionPayload = Data("""
        {
          "id": "interactions/fail123",
          "status": "failed",
          "error": { "message": "Unsupported audio format." }
        }
        """.utf8)
        #expect(throws: MeetingSummaryOutputPolicy.OutputError.self) {
            _ = try GeminiAPIRequest.extractText(from: failedInteractionPayload)
        }

        let incompleteTokenLimitPayload = Data("""
        {
          "id": "interactions/inc123",
          "status": "incomplete",
          "incomplete_details": { "reason": "max_tokens" },
          "steps": [
            { "id": "step_001", "type": "model_output", "content": [{ "type": "text", "text": "Partial" }] }
          ]
        }
        """.utf8)
        do {
            _ = try GeminiAPIRequest.extractText(from: incompleteTokenLimitPayload)
            Issue.record("Expected outputLimitReached for incomplete max_tokens interaction")
        } catch MeetingSummaryOutputPolicy.OutputError.outputLimitReached {
            // Expected output-limit failure.
        } catch {
            Issue.record("Expected outputLimitReached, got \(error)")
        }

        let incompleteOtherPayload = Data("""
        {
          "id": "interactions/inc456",
          "status": "incomplete",
          "incomplete_details": { "reason": "content_filter" },
          "steps": [
            { "id": "step_001", "type": "model_output", "content": [{ "type": "text", "text": "Partial" }] }
          ]
        }
        """.utf8)
        #expect(throws: MeetingSummaryOutputPolicy.OutputError.self) {
            _ = try GeminiAPIRequest.extractText(from: incompleteOtherPayload)
        }
    }

    @Test("dedicated transcription model uses v1beta Interactions API with inline WAV and Files API URIs")
    func dedicatedTranscriptionRequestShape() throws {
        let wav = Data([0x52, 0x49, 0x46, 0x46, 0x01, 0x02])
        let request = try GeminiTranscriptionClient.inlineRequest(
            audioData: wav,
            apiKey: "AQDictationKey",
            model: "gemini-transcribe-1"
        )

        #expect(request.url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/interactions")
        #expect(request.value(forHTTPHeaderField: "x-goog-api-key") == "AQDictationKey")
        #expect(request.value(forHTTPHeaderField: "Api-Revision") == "2026-05-20")
        let body = try #require(
            request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        )
        #expect(body["model"] as? String == "gemini-transcribe-1")
        #expect(body["store"] as? Bool == false)
        #expect(body["stream"] as? Bool == false)
        let genConfig = try #require(body["generation_config"] as? [String: Any])
        let txConfig = try #require(genConfig["transcription_config"] as? [String: Any])
        let mode = try #require(txConfig["mode"] as? [String: Any])
        #expect(mode["type"] as? String == "verbatim")
        let input = try #require(body["input"] as? [[String: Any]])
        #expect(input.count == 1)
        #expect(input[0]["type"] as? String == "audio")
        #expect(input[0]["mime_type"] as? String == "audio/wav")
        #expect(input[0]["data"] as? String == wav.base64EncodedString())

        let fileRequest = try GeminiTranscriptionClient.fileDataRequest(
            fileURI: "https://generativelanguage.googleapis.com/v1beta/files/audio123",
            apiKey: "AQDictationKey",
            model: "gemini-3.5-transcribe"
        )
        #expect(fileRequest.url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/interactions")
        let fileBody = try #require(
            fileRequest.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        )
        let fileInput = try #require(fileBody["input"] as? [[String: Any]])
        #expect(fileInput.first?["uri"] as? String == "https://generativelanguage.googleapis.com/v1beta/files/audio123")
        #expect(fileInput.first?["mime_type"] as? String == "audio/wav")
    }

    @Test("general multimodal model uses generateContent with verbatim prompt alongside inline WAV audio")
    func multimodalTranscriptionRequestShape() throws {
        let wav = Data([0x52, 0x49, 0x46, 0x46])
        let request = try GeminiTranscriptionClient.inlineRequest(
            audioData: wav,
            apiKey: "AIzaDictationKey",
            model: "gemini-helium"
        )

        #expect(request.url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/models/gemini-helium:generateContent")
        let body = try #require(
            request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        )
        let contents = try #require(body["contents"] as? [[String: Any]])
        let parts = try #require(contents.first?["parts"] as? [[String: Any]])
        #expect(parts.count == 2)
        #expect(parts[0]["text"] as? String == GeminiTranscriptionClient.verbatimTranscriptionPrompt)
        let inlineData = try #require(parts[1]["inlineData"] as? [String: Any])
        #expect(inlineData["mimeType"] as? String == "audio/wav")
    }

    @Test("Gemini dictation client and hosted session transcribe WAV via Interactions API")
    func dictationClientAndSessionSuccess() async throws {
        let wavURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("gemini-dictation-\(UUID().uuidString).wav")
        try Data([0x52, 0x49, 0x46, 0x46]).write(to: wavURL)
        defer { try? FileManager.default.removeItem(at: wavURL) }

        let client = GeminiTranscriptionClient { request in
            #expect(request.url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/interactions")
            #expect(request.value(forHTTPHeaderField: "x-goog-api-key") == "AQSessionKey")
            #expect(request.value(forHTTPHeaderField: "Api-Revision") == "2026-05-20")
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )!
            let payload = """
            {
              "id": "interactions/tx-1",
              "status": "completed",
              "steps": [{
                "id": "step_001",
                "type": "model_output",
                "content": [{
                  "type": "text",
                  "text": "  Ship Gemini dictation support.  "
                }]
              }]
            }
            """
            return (Data(payload.utf8), response)
        }

        let session = GeminiHostedDictationSession(
            configuration: GeminiDictationConfiguration(apiKey: "AQSessionKey", model: "gemini-transcribe-1"),
            client: client
        )
        let result = try await session.finish(recordedWAVURL: wavURL)
        #expect(result.text == "Ship Gemini dictation support.")
        #expect(result.backend == "gemini-stt")
        #expect(result.model == "gemini-transcribe-1")
        #expect(result.endpoint == "https://generativelanguage.googleapis.com/v1beta/interactions")
    }

    @Test("Gemini connection test calls models list endpoint with x-goog-api-key header")
    func connectionTest() async throws {
        try await GeminiTranscriptionClient.testConnection(
            configuration: .init(apiKey: "  AIzaPingKey  ", model: "gemini-transcribe-1")
        ) { request in
            #expect(request.httpMethod == "GET")
            #expect(request.url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/models?pageSize=1")
            #expect(request.value(forHTTPHeaderField: "x-goog-api-key") == "AIzaPingKey")
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data("{\"models\":[]}".utf8), response)
        }

        do {
            try await GeminiTranscriptionClient.testConnection(
                configuration: .init(apiKey: "AIzaBadKey", model: "gemini-transcribe-1")
            ) { request in
                let response = HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!
                return (Data("{\"error\":{\"message\":\"API key not valid.\"}}".utf8), response)
            }
            Issue.record("Expected server error for invalid Gemini key")
        } catch let error as GeminiTranscriptionError {
            #expect(error.localizedDescription.contains("API key not valid."))
        }
    }

    @Test("MeetingSummaryClient.summarizeWithGemini sends Gemini payload and returns visible summary text")
    func meetingSummaryWithGemini() async throws {
        var config = AppConfig()
        config.meetingSummaryBackend = MeetingSummaryBackendOption.gemini.backend
        config.geminiAPIKey = "AIzaSummaryKey"
        config.geminiModel = "gemini-4-neon"
        let template = MeetingTemplateSnapshot(
            id: MeetingTemplates.autoID,
            name: "Auto",
            kind: .auto,
            prompt: "Summarize decisions and action items."
        )

        let notes = try await MeetingSummaryClient.summarizeWithGemini(
            apiKey: "AIzaSummaryKey",
            model: "gemini-4-neon",
            transcript: "Alice: Let's ship Gemini support in 0.8.8.",
            meetingTitle: "Release Sync",
            existingNotes: nil,
            manualNotes: nil,
            participantNames: ["Alice"],
            config: config,
            template: template,
            visualContext: nil,
            previousMeetingNotes: nil,
            timeout: 60,
            send: { request in
            #expect(request.url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/models/gemini-4-neon:generateContent")
            #expect(request.value(forHTTPHeaderField: "x-goog-api-key") == "AIzaSummaryKey")
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            let payload = """
            {
              "candidates": [{
                "finishReason": "STOP",
                "content": {
                  "parts": [
                    { "text": "hidden thought", "thought": true },
                    { "text": "## Decisions\\n- Ship Gemini support in 0.8.8." }
                  ]
                }
              }]
            }
            """
            return (Data(payload.utf8), response)
            }
        )

        #expect(notes == "## Decisions\n- Ship Gemini support in 0.8.8.")
    }

    @Test("MeetingTextGenerationClient builds multimodal Gemini requests with inlineData images and safe thinking token floor")
    func meetingTextGenerationGeminiMultimodal() throws {
        var config = AppConfig()
        config.meetingSummaryBackend = MeetingSummaryBackendOption.gemini.backend
        config.geminiAPIKey = "AIzaChatKey"
        config.geminiModel = "gemini-helium"

        let image = ChatImageInput(name: "slide.jpg", data: Data([0xFF, 0xD8, 0xFF]), mediaType: "image/jpeg")
        let request = try MeetingTextGenerationClient.makeRequest(
            MeetingTextGenerationRequest(
                system: "Answer from meeting notes.",
                user: "What is on this slide?",
                config: config,
                maxOutputTokens: 1500,
                images: [image]
            ),
            credential: "AIzaChatKey"
        )

        #expect(request.url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/models/gemini-helium:generateContent")
        #expect(request.value(forHTTPHeaderField: "x-goog-api-key") == "AIzaChatKey")
        let body = try #require(
            request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        )
        let generationConfig = try #require(body["generationConfig"] as? [String: Any])
        #expect(generationConfig["maxOutputTokens"] as? Int == GeminiAPISettings.minimumThinkingMaxOutputTokens)

        let cappedRequest = try MeetingTextGenerationClient.makeRequest(
            MeetingTextGenerationRequest(
                system: "Answer from meeting notes.",
                user: "Keep it brief.",
                config: config,
                maxOutputTokens: 1500,
                outputTokenLimit: 4_096
            ),
            credential: "AIzaChatKey"
        )
        let cappedBody = try #require(
            cappedRequest.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        )
        let cappedGenConfig = try #require(cappedBody["generationConfig"] as? [String: Any])
        #expect(cappedGenConfig["maxOutputTokens"] as? Int == 4_096)

        let chatBudget = MeetingChatContextBudget(config: config)
        #expect(chatBudget.maximumOutputTokens == 32_768)
        let contents = try #require(body["contents"] as? [[String: Any]])
        let parts = try #require(contents.first?["parts"] as? [[String: Any]])
        #expect(parts.count == 2)
        #expect(parts[0]["text"] as? String == "What is on this slide?")
        let inlineData = try #require(parts[1]["inlineData"] as? [String: Any])
        #expect(inlineData["mimeType"] as? String == "image/jpeg")
        #expect(inlineData["data"] as? String == image.data.base64EncodedString())
    }

    @Test("ConfigCredentials decodes legacy Keychain items without gemini field and ConfigStore sanitizes gemini_api_key")
    func keychainBackwardCompatibilityAndSanitization() throws {
        let legacyJSON = Data("""
        {
          "openAI": "sk-legacy",
          "anthropic": "sk-ant-legacy",
          "custom": "",
          "customCommand": "",
          "customHeaders": []
        }
        """.utf8)
        let decoded = try JSONDecoder().decode(ConfigCredentials.self, from: legacyJSON)
        #expect(decoded.openAI == "sk-legacy")
        #expect(decoded.anthropic == "sk-ant-legacy")
        #expect(decoded.gemini == "")

        let malformedGeminiJSON = Data("""
        {
          "openAI": "sk-kept",
          "anthropic": "sk-ant-kept",
          "gemini": 42
        }
        """.utf8)
        let decodedMalformed = try JSONDecoder().decode(ConfigCredentials.self, from: malformedGeminiJSON)
        #expect(decodedMalformed.openAI == "sk-kept")
        #expect(decodedMalformed.anthropic == "sk-ant-kept")
        #expect(decodedMalformed.gemini == "")

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gemini-config-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let vault = TestCredentialVault()
        let store = ConfigStore(supportDirectory: dir, vault: vault)
        var config = store.load()
        config.geminiAPIKey = "AIzaSecretKey"
        config.geminiModel = "gemini-4-neon"
        config.geminiDictationModel = "gemini-transcribe-1"
        #expect(store.save(config))

        let rawConfigText = try String(contentsOf: dir.appendingPathComponent("config.json"), encoding: .utf8)
        #expect(!rawConfigText.contains("AIzaSecretKey"))
        #expect(rawConfigText.contains("gemini-4-neon"))

        let reloaded = store.load()
        #expect(reloaded.geminiAPIKey == "AIzaSecretKey")
        #expect(reloaded.geminiModel == "gemini-4-neon")
        #expect(reloaded.geminiDictationModel == "gemini-transcribe-1")
    }

    @Test("HostedDictationActivationPolicy and visibility handle Gemini credentials")
    func dictationActivationAndVisibility() {
        let missingKey = HostedDictationActivationPolicy.blockingMessage(
            provider: .gemini,
            openAIAPIKey: "",
            geminiAPIKey: "",
            geminiModel: "gemini-transcribe-1",
            openRouterAPIKey: "",
            openRouterModel: ""
        )
        #expect(missingKey?.contains("Gemini API key") == true)

        let ready = HostedDictationActivationPolicy.blockingMessage(
            provider: .gemini,
            openAIAPIKey: "",
            geminiAPIKey: "AIzaReady",
            geminiModel: "gemini-transcribe-1",
            openRouterAPIKey: "",
            openRouterModel: ""
        )
        #expect(ready == nil)

        let visibility = HostedDictationModelVisibility.resolve(
            openAIAPIKey: "",
            geminiAPIKey: "AIzaReady",
            openRouterAPIKey: ""
        )
        #expect(visibility.shows(.gemini))
        #expect(!visibility.shows(.openAI))
    }

    @Test("Meeting summary fallback backend resolves safely and runs when primary fails")
    func meetingSummaryFallbackRouting() async throws {
        #expect(MeetingSummaryBackendOption.resolvedFallback("", excluding: .customLLM) == nil)
        #expect(MeetingSummaryBackendOption.resolvedFallback("custom_llm", excluding: .customLLM) == nil)
        #expect(MeetingSummaryBackendOption.resolvedFallback("gemini", excluding: .customLLM) == .gemini)

        var config = AppConfig()
        config.meetingSummaryBackend = MeetingSummaryBackendOption.customLLM.backend
        config.meetingSummaryFallbackBackend = MeetingSummaryBackendOption.gemini.backend

        var attemptedBackends: [String] = []
        let notes = try await MeetingSummaryClient.runWithFallback(config: config, log: { _ in }) { activeConfig in
            attemptedBackends.append(activeConfig.meetingSummaryBackend)
            if activeConfig.meetingSummaryBackend == MeetingSummaryBackendOption.customLLM.backend {
                throw MeetingSummaryError.notConfigured(backend: "Custom LLM")
            }
            #expect(activeConfig.meetingSummaryFallbackBackend.isEmpty)
            return "## Summary\n- Recovered with Gemini"
        }
        #expect(attemptedBackends == ["custom_llm", "gemini"])
        #expect(notes == "## Summary\n- Recovered with Gemini")

        // Cancellation (including wrapped URLError.cancelled) must never invoke fallback.
        var cancellationAttempts = 0
        await #expect(throws: CancellationError.self) {
            _ = try await MeetingSummaryClient.runWithFallback(config: config, log: { _ in }) { _ in
                cancellationAttempts += 1
                throw CancellationError()
            }
        }
        #expect(cancellationAttempts == 1)

        var wrappedCancellationAttempts = 0
        await #expect(throws: MeetingSummaryError.self) {
            _ = try await MeetingSummaryClient.runWithFallback(config: config, log: { _ in }) { _ in
                wrappedCancellationAttempts += 1
                throw MeetingSummaryError.requestFailed(backend: "Gemini", underlying: URLError(.cancelled))
            }
        }
        #expect(wrappedCancellationAttempts == 1)
        #expect(MeetingSummaryClient.isCancellationError(MeetingSummaryError.requestFailed(backend: "Gemini", underlying: URLError(.cancelled))))

        // Title generation also falls back when primary backend returns nil.
        var titleAttempts: [String] = []
        let generatedTitle = await MeetingSummaryClient.generateTitleWithFallback(config: config, log: { _ in }) { activeConfig in
            titleAttempts.append(activeConfig.meetingSummaryBackend)
            if activeConfig.meetingSummaryBackend == MeetingSummaryBackendOption.customLLM.backend {
                return nil
            }
            #expect(activeConfig.meetingSummaryFallbackBackend.isEmpty)
            return "  Q4 Launch Plan  "
        }
        #expect(titleAttempts == ["custom_llm", "gemini"])
        #expect(generatedTitle == "Q4 Launch Plan")

        // Failure notes detection matches generated failure notes and ignores normal notes.
        let failureNotes = MeetingSummaryClient.summaryFailureNotes(
            transcript: "Alice: hi",
            meetingTitle: "Sync",
            error: MeetingSummaryError.notConfigured(backend: "Custom LLM")
        )
        #expect(MeetingSummaryClient.isSummaryFailureNotes(failureNotes))
        #expect(!MeetingSummaryClient.isSummaryFailureNotes("## Key Takeaways\n- Shipped"))
    }

    @Test("Cancelled large-audio upload schedules Gemini Files API DELETE cleanup")
    func cancelledLargeAudioUploadDeletesFile() async throws {
        let deletedURLs = OSAllocatedUnfairLock(initialState: [String]())
        let deleteScheduled = AsyncStream<String>.makeStream()
        let taskReady = AsyncStream<Void>.makeStream()
        let taskHolder = OSAllocatedUnfairLock<Task<GeminiTranscriptionResult, Error>?>(initialState: nil)

        let client = GeminiTranscriptionClient { request in
            if request.httpMethod == "DELETE" {
                let url = request.url?.absoluteString ?? ""
                deletedURLs.withLock { $0.append(url) }
                deleteScheduled.continuation.yield(url)
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(), response)
            }
            var readyIterator = taskReady.stream.makeAsyncIterator()
            _ = await readyIterator.next()
            // Cancel the outer transcription task right as the upload returns.
            taskHolder.withLock { $0 }?.cancel()
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            let payload = """
            { "file": { "name": "files/large-upload-42", "uri": "https://generativelanguage.googleapis.com/v1beta/files/large-upload-42" } }
            """
            return (Data(payload.utf8), response)
        }

        let largeAudio = Data(count: GeminiTranscriptionClient.inlineAudioLimitBytes + 64)
        let task = Task {
            try await client.transcribe(
                audioData: largeAudio,
                configuration: .init(apiKey: "AQTestKey", model: "gemini-transcribe-1")
            )
        }
        taskHolder.withLock { $0 = task }
        taskReady.continuation.yield(())
        taskReady.continuation.finish()

        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }

        var iterator = deleteScheduled.stream.makeAsyncIterator()
        let deletedURL = await iterator.next()
        #expect(deletedURL == "https://generativelanguage.googleapis.com/v1beta/files/large-upload-42")
        #expect(deletedURLs.withLock { $0 } == ["https://generativelanguage.googleapis.com/v1beta/files/large-upload-42"])
    }

    @Test("MuesliController persists Gemini cleanup model selection and Onboarding accepts resolved env keys")
    @MainActor
    func controllerGeminiCleanupModelAndOnboardingEnvKey() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gemini-controller-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = ConfigStore(supportDirectory: dir, vault: TestCredentialVault())
        let controller = MuesliController(
            runtime: RuntimePaths(repoRoot: dir, menuIcon: nil, appIcon: nil, bundlePath: nil),
            dictationStore: DictationStore(databaseURL: dir.appendingPathComponent("test.db")),
            configStore: store
        )
        controller.updatePostProcessorModel("gemini-4-neon", for: .hosted(.gemini))
        #expect(controller.config.postProcessorGeminiModel == "gemini-4-neon")
        #expect(store.load().postProcessorGeminiModel == "gemini-4-neon")

        #expect(!OnboardingFlow.canContinueMeetingSummary(
            backend: .gemini,
            apiKey: "",
            isChatGPTAuthenticated: false,
            isOpenRouterAuthenticated: false,
            claudeCodeAuthStatus: nil,
            hasResolvedEnvironmentKey: false
        ))
        #expect(OnboardingFlow.canContinueMeetingSummary(
            backend: .gemini,
            apiKey: "",
            isChatGPTAuthenticated: false,
            isOpenRouterAuthenticated: false,
            claudeCodeAuthStatus: nil,
            hasResolvedEnvironmentKey: true
        ))
    }

    @Test("OpenAI file transcription chunks audio cleanly and cancels on failure")
    func openAIFileTranscriptionChunkingAndCancellation() async throws {
        let samples: [Float] = (0..<100).map { Float($0) / 100.0 }
        var referenceEncoder = OpenAIRealtimePCMEncoder()
        let expectedPCM = referenceEncoder.encode(samples)

        let appended = OSAllocatedUnfairLock(initialState: Data())
        let started = OSAllocatedUnfairLock(initialState: false)
        let cancelled = OSAllocatedUnfairLock(initialState: false)

        let text = try await OpenAITranscriptionClient.transcribeSamples(
            samples,
            chunkSize: 30,
            start: { started.withLock { $0 = true } },
            append: { chunk in appended.withLock { $0.append(chunk) } },
            finish: { "  Hello hosted CLI  " },
            cancel: { cancelled.withLock { $0 = true } }
        )

        #expect(started.withLock { $0 })
        #expect(!cancelled.withLock { $0 })
        #expect(appended.withLock { $0 } == expectedPCM)
        #expect(text == "Hello hosted CLI")

        let errorCancelled = OSAllocatedUnfairLock(initialState: false)
        await #expect(throws: OpenAITranscriptionError.self) {
            _ = try await OpenAITranscriptionClient.transcribeSamples(
                samples,
                chunkSize: 30,
                start: {},
                append: { _ in throw OpenAITranscriptionError.server(message: "bad chunk") },
                finish: { "unused" },
                cancel: { errorCancelled.withLock { $0 = true } }
            )
        }
        #expect(errorCancelled.withLock { $0 })

        await #expect(throws: OpenAITranscriptionError.self) {
            _ = try await OpenAITranscriptionClient.transcribeSamples(
                [],
                start: {},
                append: { _ in },
                finish: { "unused" },
                cancel: {}
            )
        }
    }

    @Test("HostedFileTranscriber validates missing keys and models before network access")
    func hostedFileTranscriberValidation() async throws {
        let unusedURL = URL(fileURLWithPath: "/tmp/nonexistent-hosted-audio.wav")
        for provider in [HostedFileTranscriptionProvider.gemini, .openAI, .openRouter] {
            do {
                _ = try await HostedFileTranscriber.transcribe(
                    wavURL: unusedURL,
                    provider: provider,
                    apiKey: "   ",
                    model: "gemini-transcribe-1"
                )
                Issue.record("Expected missingAPIKey for \(provider)")
            } catch let error as HostedFileTranscriptionError {
                #expect(error == .missingAPIKey(provider))
            }
        }

        do {
            _ = try await HostedFileTranscriber.transcribe(
                wavURL: unusedURL,
                provider: .openRouter,
                apiKey: "sk-or-test",
                model: "   "
            )
            Issue.record("Expected missingModel for OpenRouter")
        } catch let error as HostedFileTranscriptionError {
            #expect(error == .missingModel(.openRouter))
        }
    }
}
