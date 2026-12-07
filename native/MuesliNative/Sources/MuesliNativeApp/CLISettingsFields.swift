import AppKit
import MuesliCore

/// Typed inputs for native Settings controls that do not take a catalog option ID.
@MainActor
extension MuesliController {
    func cliSettingsFields() -> [CLISettingsField] {
        typealias Failure = MuesliSettings.Failure
        var fields: [CLISettingsField] = []

        func field(_ id: String, _ label: String, input: String = "text", secret: Bool = false,
                   read: @escaping (AppConfig) -> String,
                   display: @escaping (String) -> String = { $0 },
                   normalize: @escaping (String) throws -> String = { $0 },
                   apply: @escaping (String) throws -> Void) {
            let info = CLISettingInfo(id: id, label: label, input: input)
            fields.append(.init(info: info, secret: secret, current: {
                let value = read(self.config)
                return secret ? (value.isEmpty ? "unset" : "configured") : display(value)
            }, write: { raw in
                let value = try normalize(raw)
                try apply(value)
                let saved = try self.savedCLIConfig(includingCredentials: secret)
                guard read(self.config) == value, read(saved) == value else {
                    throw Failure.rejected("Could not verify the saved value for " + label + ".")
                }
            }))
        }

        func text(_ id: String, _ label: String, _ key: WritableKeyPath<AppConfig, String>,
                  input: String = "text", secret: Bool = false,
                  display: @escaping (String) -> String = { $0 },
                  normalize: @escaping (String) throws -> String = { $0 },
                  apply: ((String) -> Void)? = nil) {
            field(id, label, input: input, secret: secret, read: { $0[keyPath: key] }, display: display, normalize: normalize) { value in
                if let apply { apply(value) } else { self.updateConfig { $0[keyPath: key] = value } }
            }
        }

        func integer(_ id: String, _ label: String, _ key: WritableKeyPath<AppConfig, Int>, _ range: ClosedRange<Int>) {
            field(id, label, input: "integer \(range.lowerBound)...\(range.upperBound)", read: { String($0[keyPath: key]) },
                  normalize: { raw in
                      guard let n = Int(raw), range.contains(n) else { throw Failure.rejected("Expected an integer in \(range).") }
                      return String(n)
                  }) { value in
                guard let number = Int(value) else { throw Failure.rejected("Expected an integer.") }
                self.updateConfig { $0[keyPath: key] = number }
            }
        }

        integer("computer_use_timeout", "Computer use execution timeout in seconds", \.computerUseTimeoutSeconds, 1...600)
        integer("meeting_hook_timeout", "Meeting hook timeout in seconds", \.meetingHookTimeoutSeconds, 1...600)
        integer("summary_retries", "Meeting summary retries", \.meetingSummaryRetryCount, 0...MeetingSummaryRetryPolicy.maximumRetryCount)

        text("openai_api_key", "OpenAI API key", \.openAIAPIKey, input: "secret", secret: true,
             normalize: { $0.trimmingCharacters(in: .whitespacesAndNewlines) }, apply: setOpenAIDictationAPIKey)
        text("anthropic_api_key", "Anthropic API key", \.anthropicAPIKey, input: "secret", secret: true)
        text("custom_llm_api_key", "Custom LLM API key", \.customLLMAPIKey, input: "secret", secret: true)
        text("anthropic_workspace_id", "Anthropic workspace ID", \.anthropicWorkspaceID)
        fields.append(.init(info: .init(id: "openrouter_api_key", label: "OpenRouter API key", input: "secret"), secret: true,
            current: { self.appState.hasStoredOpenRouterCredential ? "configured" : "unset" }, write: { value in
                let error = value.isEmpty ? self.signOutOpenRouter()
                    : self.storeManualOpenRouterAPIKey(value, selectMeetingSummaryBackend: false)
                guard error == nil else { throw Failure.rejected("OpenRouter credential could not be saved.") }
            }))
        func headers(_ input: String) throws -> [CustomLLMRequestHeader] {
            do {
                let values = try JSONDecoder().decode([CustomLLMRequestHeader].self, from: Data(input.utf8))
                _ = try CustomLLMRequestHeaders.validated(values)
                return values
            } catch { throw Failure.rejected("Supply a valid JSON array of HTTP header name/value pairs.") }
        }
        func encodedHeaders(_ headers: [CustomLLMRequestHeader]) -> String {
            guard !headers.isEmpty else { return "" }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return (try? String(decoding: encoder.encode(headers), as: UTF8.self)) ?? ""
        }
        field("custom_llm_headers", "Custom LLM request headers", input: "secret JSON array", secret: true,
              read: { encodedHeaders($0.customLLMHeaders) }, normalize: { try encodedHeaders(headers($0)) }) { value in
            let values = value.isEmpty ? [] : try headers(value)
            self.updateConfig { $0.customLLMHeaders = values }
        }

        func endpoint(_ raw: String) throws -> String {
            guard !raw.isEmpty else { return "" }
            guard let url = URLComponents(string: raw), ["https", "http"].contains(url.scheme?.lowercased()),
                  url.host?.isEmpty == false, url.user == nil, url.password == nil else {
                throw Failure.rejected("Specify an HTTP or HTTPS endpoint. Use credential settings for authentication.")
            }
            return raw
        }
        func displayEndpoint(_ raw: String) -> String {
            guard !raw.isEmpty else { return "" }
            guard var url = URLComponents(string: raw), url.host != nil else { return "configured" }
            url.user = nil
            url.password = nil
            url.query = nil
            url.fragment = nil
            return url.string ?? "configured"
        }
        text("ollama_url", "Ollama URL", \.ollamaURL, display: displayEndpoint, normalize: endpoint)
        text("lm_studio_url", "LM Studio URL", \.lmStudioURL, display: displayEndpoint, normalize: endpoint)
        text("custom_llm_url", "Custom LLM endpoint", \.customLLMURL, display: displayEndpoint, normalize: endpoint)
        text("quil_model_id", "Quill custom writing model", \.quilModel, normalize: { model in
            guard !TranscriptCleanupBackendOption.resolved(self.config.quilBackend).isOnDevice else {
                throw Failure.rejected("Select a hosted writing backend first, or choose a downloaded model with quill_local_model.")
            }
            return model
        })
        text("anthropic_model_id", "Anthropic custom summary model", \.anthropicModel)
        text("claude_code_model_id", "Claude Code custom summary model", \.claudeCodeModel)
        text("ollama_model_id", "Ollama summary model", \.ollamaModel)
        text("lm_studio_model_id", "LM Studio summary model", \.lmStudioModel)
        text("custom_llm_model_id", "Custom LLM summary model", \.customLLMModel)
        text("openrouter_model_id", "OpenRouter custom summary model", \.openRouterModel)
        text("openrouter_dictation_model_id", "OpenRouter custom dictation model", \.openRouterDictationModel,
             normalize: OpenRouterTranscriptionClient.normalizedModel, apply: selectOpenRouterDictationModel)
        func cleanup(_ id: String, _ name: String, _ key: WritableKeyPath<AppConfig, String>, _ backend: TranscriptCleanupBackendOption) {
            text(id, name + " custom cleanup model", key, apply: { self.updatePostProcessorModel($0, for: backend) })
        }
        cleanup("cleanup_anthropic_model_id", "Anthropic", \.postProcessorAnthropicModel, .hosted(.anthropic))
        cleanup("cleanup_openrouter_model_id", "OpenRouter", \.postProcessorOpenRouterModel, .hosted(.openRouter))
        cleanup("cleanup_ollama_model_id", "Ollama", \.postProcessorOllamaModel, .hosted(.ollama))
        cleanup("cleanup_lm_studio_model_id", "LM Studio", \.postProcessorLMStudioModel, .hosted(.lmStudio))
        cleanup("cleanup_custom_llm_model_id", "Custom LLM", \.postProcessorCustomLLMModel, .hosted(.customLLM))
        text("auto_export_folder", "Markdown export folder", \.autoExportMarkdownFolderPath, input: "directory", normalize: { path in
            guard !path.isEmpty else { return "" }
            var directory: ObjCBool = false
            guard path.hasPrefix("/"), FileManager.default.fileExists(atPath: path, isDirectory: &directory), directory.boolValue else {
                throw Failure.rejected("Supply an existing absolute directory, or an empty value to clear it.")
            }
            return URL(fileURLWithPath: path).standardizedFileURL.path
        })
        func json<T: Encodable>(_ value: T) throws -> String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return String(decoding: try encoder.encode(value), as: UTF8.self)
        }

        func strings(_ raw: String) throws -> [String] {
            guard let items = try? JSONDecoder().decode([String].self, from: Data(raw.utf8)) else {
                throw Failure.rejected("Expected a JSON array of strings.")
            }
            return Array(Set(items)).sorted()
        }

        field("time_turner_excluded_domains", "Excluded websites", input: "JSON array of domains",
              read: { (try? json($0.timeTurnerExcludedDomains.sorted())) ?? "[]" }, normalize: { raw in
                  let domains = try strings(raw).map { value in
                      guard let domain = TimeTurnerWebsitePrivacy.domain(value) else { throw Failure.rejected("Invalid website domain.") }
                      return domain
                  }
                  return try json(Array(Set(domains)).sorted())
              }) { value in
            let domains = try strings(value)
            try self.persistTimeTurnerCaptureSettings { $0.timeTurnerExcludedDomains = domains }
        }
        field("time_turner_excluded_apps", "Excluded applications", input: "JSON array of bundle IDs",
              read: { (try? json($0.timeTurnerExcludedApps.split(separator: ",").map(String.init).sorted())) ?? "[]" },
              normalize: { raw in
                  let apps = try strings(raw)
                  guard apps.allSatisfy({ !$0.isEmpty && $0.range(of: #"^[A-Za-z0-9.-]+$"#, options: .regularExpression) != nil }) else {
                      throw Failure.rejected("Expected application bundle IDs.")
                  }
                  return try json(apps)
              }) { value in
            let apps = try strings(value)
            try self.persistTimeTurnerCaptureSettings { $0.timeTurnerExcludedApps = apps.joined(separator: ",") }
        }
        fields.append(.init(info: .init(id: "connected_displays", label: "Connected display IDs and names", input: "read-only"),
            current: { (try? json(TimeTurnerDisplayIdentity.connected)) ?? "[]" },
            write: { _ in throw Failure.rejected("Use time_turner_selected_displays to choose displays.") }))
        field("time_turner_selected_displays", "Selected displays for screen history", input: "JSON array of connected display IDs",
              read: { (try? json($0.timeTurnerSelectedDisplays.keys.sorted())) ?? "[]" },
              normalize: { try json(strings($0)) }) { value in
            let ids = try strings(value)
            let displays = TimeTurnerDisplayIdentity.connected.filter { ids.contains($0.uuid) }
            guard !ids.isEmpty, displays.count == ids.count else { throw Failure.rejected("Choose one or more IDs from connected_displays.") }
            let selection = Dictionary(uniqueKeysWithValues: displays.map { ($0.uuid, $0.name) })
            try self.persistTimeTurnerCaptureSettings {
                $0.timeTurnerSelectedDisplays = selection
                $0.timeTurnerCaptureScope = TimeTurnerCaptureScope.selected.rawValue
            }
        }

        field("paste_key_chord", "Custom paste shortcut", input: "JSON object with key_code and modifiers",
              read: {
                  if case .custom(let chord) = $0.pasteShortcut { return (try? json(chord)) ?? "" }
                  return "automatic"
              }, normalize: { raw in
                  guard let chord = try? JSONDecoder().decode(PasteKeyChord.self, from: Data(raw.utf8)) else {
                      throw Failure.rejected("Supply a physical key_code and supported modifier flags.")
                  }
                  return try json(chord)
              }) { value in
            let chord = try JSONDecoder().decode(PasteKeyChord.self, from: Data(value.utf8))
            let result = self.updatePasteShortcut(.custom(chord))
            guard result.didUpdate else { throw Failure.rejected(result.message ?? "This paste shortcut is unavailable.") }
        }

        if config.maraudersMapUnlocked {
            fields.append(.init(info: .init(id: "marauders_custom_audio", label: "Custom meeting countdown audio", input: "audio file"),
                current: { self.config.maraudersMapCustomAudioPath ?? "" }, write: { path in
                    guard path.hasPrefix("/") else { throw Failure.rejected("Supply an absolute audio file path.") }
                    let savedPath = try self.importMaraudersAudioClip(URL(fileURLWithPath: path))
                    let saved = try self.savedCLIConfig()
                    guard saved.maraudersMapAudioClip == SoundController.customClipID, saved.maraudersMapCustomAudioPath == savedPath else {
                        throw Failure.rejected("Could not verify the saved audio clip.")
                    }
                }))
        }
        return fields
    }
}
