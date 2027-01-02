import FluidAudio
import AppKit
import MuesliCore

/// Canonical definitions for app controls and voice tools. Add a setting here
/// once; MuesliSettingControl renders it and CUA discovers it automatically.
@MainActor
extension MuesliController {
    /// This permission belongs to the connection manifest shared with the CLI.
    /// Construct definitions only for the tools displayed in the manual inspector.
    static func mcpGrantDefinition(store: MCPConnectionStore, item: MCPConnection, tool: MCPToolInfo,
                                   current: @escaping () -> MCPConnection?,
                                   didSave: @escaping (MCPConnection) -> Void,
                                   refresh: @escaping () -> Void) -> MuesliSetting {
        func value(in connection: MCPConnection?) -> String {
            connection?.tools.contains(where: { $0.name == tool.name }) == true ? "on" : "off"
        }
        return MuesliSetting(publicDiscovery: .init(id: "mcp_tool_grants", label: "MCP tool permissions"),
            id: "mcp_grant:\(item.id):\(tool.name)", label: tool.name,
            choices: [.init(id: "on", label: "On"), .init(id: "off", label: "Off")],
            read: { _ in value(in: current()) }, unavailable: { _ in nil },
            apply: { choice in
                do {
                    let saved = try await store.perform { store in
                        let tools = item.tools.filter { $0.name != tool.name } + (choice == "on" ? [tool] : [])
                        return try store.setTools(tools, for: item)
                    }
                    didSave(saved)
                } catch {
                    refresh()
                    throw error
                }
            }, readPersisted: {
                defer { refresh() }
                let saved = try await store.perform { try $0.connection(item.id) }
                return value(in: saved)
            }, voiceRestriction: "Change MCP tool permissions manually in Settings.")
    }

    func setPrivateMode(_ enabled: Bool) {
        guard ContentPrivacy.shared.isEnabled != enabled else { return }
        ContentPrivacy.shared.setEnabled(enabled)
        TimeTurnerRecapModel.cancelBackgroundRuns(databaseURL: timeTurnerRecapDatabaseURL)
        UserDefaults.standard.set(enabled, forKey: ContentPrivacy.preferenceKey)
        resetChatForPrivacyTransition()
        appState.privateMode = enabled
        configureRecapClock()
        visualMemory.configureAmbient(config, audioFallbackActive: isMeetingRecording() && !config.useCoreAudioTap)
        AutoTypeService.shared.privacyChanged()
    }

    func privateModeDefinition() -> MuesliSetting {
        MuesliSetting(id: "private_mode", label: "Privacy mode",
            choices: [.init(id: "on", label: "On"), .init(id: "off", label: "Off")],
            read: { _ in self.appState.privateMode ? "on" : "off" },
            unavailable: { _ in nil },
            apply: { self.setPrivateMode($0 == "on") },
            readPersisted: { UserDefaults.standard.bool(forKey: ContentPrivacy.preferenceKey) ? "on" : "off" })
    }

    func setAutomaticallyDownloadsUpdates(_ enabled: Bool) {
        if let updater {
            updater.automaticallyDownloadsUpdates = enabled
            appState.automaticallyDownloadsUpdates = updater.automaticallyDownloadsUpdates
        } else {
            UserDefaults.standard.set(enabled, forKey: SparkleUpdatePreferences.automaticDownloadsKey)
            appState.automaticallyDownloadsUpdates = SparkleUpdatePreferences.automaticallyDownloadsUpdates()
        }
    }

    func automaticUpdateDownloadsDefinition() -> MuesliSetting {
        MuesliSetting(
            id: "automatically_download_updates",
            label: "Automatically download updates",
            choices: [.init(id: "on", label: "On"), .init(id: "off", label: "Off")],
            read: { _ in
                _ = self.appState.automaticallyDownloadsUpdates
                if let updater = self.updater {
                    return updater.automaticallyDownloadsUpdates ? "on" : "off"
                }
                return SparkleUpdatePreferences.automaticallyDownloadsUpdates() ? "on" : "off"
            },
            unavailable: { _ in
                if SparkleUpdatePreferences.isAutomaticDownloadsManaged() {
                    return "Managed by your organization's configuration profile."
                }
                if let updater = self.updater, !updater.allowsAutomaticUpdates {
                    return "Automatic update downloads are disabled for this build."
                }
                return nil
            },
            apply: { self.setAutomaticallyDownloadsUpdates($0 == "on") },
            readPersisted: {
                if let updater = self.updater {
                    return updater.automaticallyDownloadsUpdates ? "on" : "off"
                }
                return SparkleUpdatePreferences.automaticallyDownloadsUpdates() ? "on" : "off"
            }
        )
    }

    func setAnonymousAnalyticsDisabled(_ disabled: Bool) {
        MuesliTelemetry.setDisabled(disabled)
        appState.anonymousAnalyticsDisabled = UserDefaults.standard.bool(forKey: TelemetryPrivacyGate.disabledKey)
    }

    /// About and voice share one definition without constructing the model catalog.
    func anonymousAnalyticsDefinition() -> MuesliSetting {
        MuesliSetting(
            id: "disable_anonymous_analytics", label: "Disable anonymous analytics",
            choices: [.init(id: "on", label: "On"), .init(id: "off", label: "Off")],
            read: { _ in
                _ = self.appState.anonymousAnalyticsDisabled // Observe local preference changes.
                return UserDefaults.standard.bool(forKey: TelemetryPrivacyGate.disabledKey) ? "on" : "off"
            },
            unavailable: { _ in nil },
            apply: { self.setAnonymousAnalyticsDisabled($0 == "on") })
    }

    /// Static appearance choices shared by the sidebar and full settings catalog.
    /// Does not enumerate models, calendars, or their availability on disk.
    func appearanceDefinition() -> MuesliSetting {
        MuesliSetting(
            id: "appearance", label: "Appearance",
            choices: AppAppearanceMode.allCases.map { .init(id: $0.rawValue, label: $0.label) },
            read: { $0.appearanceMode.rawValue },
            unavailable: { _ in nil },
            apply: { value in
                guard let mode = AppAppearanceMode(rawValue: value) else { return }
                self.updateConfig { $0.appearanceMode = mode }
            }, voiceUnavailable: { value in
                value == AppAppearanceMode.ultraDark.rawValue
                    ? "Choose Ultra Dark in Settings → Appearance." : nil
            })
    }

    /// The menu and voice executor share the same persisted mode and controller
    /// validation. Only the manual menu may prepare a missing chord by capture.
    private func recordingModeDefinition(capturedShortcut: HotkeyConfig?) -> MuesliSetting {
        typealias Mode = HotkeyMonitor.CombinationActivation
        let modes: [Mode] = [.pushToTalk, .toggle]
        var definition = MuesliSetting(
            id: "dictation_activation", label: "Dictation recording mode",
            choices: modes.map { mode in
                MuesliSetting.Choice(id: mode.rawValue,
                    label: mode == .toggle ? "Press to toggle" : "Hold to talk")
            },
            read: { config in config.dictationCombinationActivation.rawValue },
            unavailable: { selection in
                if let busy = self.dictationActivationUnavailableReason { return busy }
                switch Mode(rawValue: selection) {
                case .toggle:
                    let candidate = capturedShortcut ?? self.config.dictationHotkey
                    return candidate.isCombination ? nil : "Choose a combination or F13–F20 before enabling Press to toggle."
                case .pushToTalk: return self.config.dictationHotkey.isStandaloneDictationKey ? ShortcutHotkeyPolicy.standaloneKeyModeMessage : nil
                case nil: return "Unknown dictation recording mode."
                }
            },
            apply: { selection in
                guard let mode = Mode(rawValue: selection) else {
                    throw MuesliSettings.Failure.rejected("Unknown dictation recording mode.")
                }
                try self.updateDictationCombinationActivation(mode, shortcut: capturedShortcut)
            })
        definition.shortcutCapturePreparation = { selection in
            if Mode(rawValue: selection) == .toggle && self.dictationActivationUnavailableReason == nil {
                return self.config.dictationHotkey.isCombination ? nil : .dictation
            }
            return nil
        }
        return definition
    }

    /// Voice applies to selected transcription models; manual model cards can
    /// also configure a shared preference before switching to another model.
    private func voiceTranscriptionModels() -> [(backend: String, model: String)] {
        var models = selectedDictationProvider == .local ? [(config.sttBackend, config.sttModel)] : []
        // The saved meeting model is only a recovery fallback when live speech
        // produces the final transcript; it must not restrict active dictation.
        if !(config.enableLiveStreamingPartials && config.resolvedMeetingLiveCaptionBackend.producesFinalTranscript) {
            models.append((config.meetingTranscriptionBackend, config.meetingTranscriptionModel))
        }
        return models
    }

    private func voiceBodhanModels() -> [BodhanModel] {
        voiceTranscriptionModels().compactMap { backend, model in
            backend == "bodhan" ? BodhanModel(rawValue: model) : nil
        }
    }

    /// Shared cleanup-model definitions without constructing unrelated dynamic settings.
    func cleanupModelDefinitions(availability: SettingsModelAvailability? = nil) -> [MuesliSetting] {
        typealias Choice = MuesliSetting.Choice
        var settings: [MuesliSetting] = []
        func add(_ id: String, _ label: String, _ choices: [Choice],
                 read: @escaping (AppConfig) -> String,
                 presentation: MuesliSetting.Presentation = .automatic,
                 followUpSelections: [String: String] = [:],
                 discovery: MuesliSetting.Discovery? = nil,
                 voiceRestriction: String? = nil,
                 requestPermission: (() -> Void)? = nil,
                 voiceUnavailable: @escaping (String) -> String? = { _ in nil },
                 activation: MuesliSettingActivation? = nil,
                 unavailable: @escaping (String) -> String? = { _ in nil },
                 apply: @escaping (String) async throws -> Void) {
            settings.append(.init(publicDiscovery: discovery, id: id, label: label, choices: choices, read: read,
                                  unavailable: unavailable, apply: apply, presentation: presentation, followUpSelections: followUpSelections, voiceRestriction: voiceRestriction, requestPermission: requestPermission, voiceUnavailable: voiceUnavailable, activation: activation))
        }
        func presets(_ id: String, _ label: String, _ options: [SummaryModelPreset], _ key: WritableKeyPath<AppConfig, String>,
                     apply: ((String) -> Void)? = nil) {
            add(id, label, options.map { Choice(id: $0.id, label: $0.label) },
                read: { $0[keyPath: key].isEmpty ? options.first?.id ?? "" : $0[keyPath: key] }) { value in
                let stored = value == options.first?.id ? "" : value
                if let apply { apply(stored) }
                else { self.updateConfig { $0[keyPath: key] = stored } }
            }
        }

        presets("cleanup_chatgpt_model", "ChatGPT cleanup model", SummaryModelPreset.chatGPTTranscriptCleanupModels, \.postProcessorChatGPTModel) {
            self.updatePostProcessorModel($0, for: .hosted(.chatGPT))
        }
        presets("cleanup_openai_model", "OpenAI cleanup model", SummaryModelPreset.openAIModels, \.postProcessorOpenAIModel) {
            self.updatePostProcessorModel($0, for: .hosted(.openAI))
        }
        presets("cleanup_anthropic_model", "Anthropic cleanup model", SummaryModelPreset.anthropicModels, \.postProcessorAnthropicModel) {
            self.updatePostProcessorModel($0, for: .hosted(.anthropic))
        }
        presets("cleanup_gemini_model", "Gemini cleanup model", SummaryModelPreset.geminiModels, \.postProcessorGeminiModel) {
            self.updatePostProcessorModel($0, for: .hosted(.gemini))
        }
        presets("cleanup_openrouter_model", "OpenRouter cleanup model", SummaryModelPreset.openRouterModels, \.postProcessorOpenRouterModel) {
            self.updatePostProcessorModel($0, for: .hosted(.openRouter))
        }

        let allLocalCleanup = PostProcessorOption.all.map(OnDeviceCleanupModel.gguf)
            + Gemma4LiteRTModel.allCases.map(OnDeviceCleanupModel.gemma4)
        add("cleanup_on_device_model", "On-device cleanup model", allLocalCleanup.map { .init(id: $0.quilModelID, label: $0.label) },
            read: { $0.postProcessorBackend == TranscriptCleanupBackendOption.gemma4LiteRT.backend ? $0.postProcessorGemmaModel : $0.activePostProcessorId },
            unavailable: { value in
                guard let model = allLocalCleanup.first(where: { $0.quilModelID == value }) else { return "Unknown model." }
                switch model {
                case .gguf(let option): return (availability.map { $0.postProcessorIDs.contains(option.id) } ?? option.isDownloaded) && option.isCompatible(with: self.selectedBackend) ? nil : "Download a compatible cleanup model first."
                case .gemma4(let model):
                    if let prerequisite = self.modelSetupPrerequisite(for: .gemma4LiteRT(model)) { return prerequisite.message }
                    return (availability.map { $0.gemmaIDs.contains(model.rawValue) } ?? Gemma4LiteRTModelStore.isAvailableLocally(model: model)) && TranscriptCleanupBackendOption.gemma4LiteRT.isCompatible(with: self.selectedBackend) ? nil : "Download a compatible Gemma cleanup model first."
                }
            }) { value in
            guard let model = allLocalCleanup.first(where: { $0.quilModelID == value }) else { return }
            switch model {
            case .gguf(let option): self.selectPostProcessor(option)
            case .gemma4(let model): self.selectGemma4PostProcessor(model)
            }
        }
        return settings
    }

    func settingsDefinitions(dictationToggleShortcut: HotkeyConfig? = nil, availability: SettingsModelAvailability? = nil,
                             manualRecordingMinutes: Int? = nil,
                             selectedDisplays: [String: String]? = nil) -> [MuesliSetting] {
        typealias Choice = MuesliSetting.Choice
        var settings: [MuesliSetting] = []
        func add(_ id: String, _ label: String, _ choices: [Choice],
                 read: @escaping (AppConfig) -> String,
                 presentation: MuesliSetting.Presentation = .automatic,
                 followUpSelections: [String: String] = [:],
                 discovery: MuesliSetting.Discovery? = nil,
                 voiceRestriction: String? = nil,
                 requestPermission: (() -> Void)? = nil,
                 voiceUnavailable: @escaping (String) -> String? = { _ in nil },
                 activation: MuesliSettingActivation? = nil,
                 unavailable: @escaping (String) -> String? = { _ in nil },
                 apply: @escaping (String) async throws -> Void) {
            settings.append(.init(publicDiscovery: discovery, id: id, label: label, choices: choices, read: read,
                                  unavailable: unavailable, apply: apply, presentation: presentation, followUpSelections: followUpSelections, voiceRestriction: voiceRestriction, requestPermission: requestPermission, voiceUnavailable: voiceUnavailable, activation: activation))
        }
        func toggle(_ id: String, _ label: String, _ key: WritableKeyPath<AppConfig, Bool>,
                    requestPermission: (() -> Void)? = nil,
                    unavailable: @escaping (Bool) -> String? = { _ in nil },
                    apply: ((Bool) throws -> Void)? = nil) {
            add(id, label, [.init(id: "on", label: "On"), .init(id: "off", label: "Off")],
                read: { $0[keyPath: key] ? "on" : "off" }, requestPermission: requestPermission,
                unavailable: { unavailable($0 == "on") }) { value in
                if let apply { try apply(value == "on") }
                else { self.updateConfig { $0[keyPath: key] = value == "on" } }
            }
        }
        func menu<T: RawRepresentable>(_ id: String, _ label: String, _ options: [T],
                                      _ key: WritableKeyPath<AppConfig, T>, title: (T) -> String,
                                      unavailable: @escaping (String) -> String? = { _ in nil }) where T.RawValue == String {
            add(id, label, options.map { Choice(id: $0.rawValue, label: title($0)) },
                read: { $0[keyPath: key].rawValue }, unavailable: unavailable) { value in
                guard let option = options.first(where: { $0.rawValue == value }) else { return }
                self.updateConfig { $0[keyPath: key] = option }
            }
        }
        func textMenu(_ id: String, _ label: String, _ choices: [Choice], _ key: WritableKeyPath<AppConfig, String>,
                      deletionWarning: String? = nil) {
            add(id, label, choices, read: { $0[keyPath: key] }) { value in
                self.updateConfig { $0[keyPath: key] = value }
            }
            if let deletionWarning {
                settings[settings.count - 1].deletionConfirmation = { config, value in
                    let current = config[keyPath: key]
                    guard current != value, value != "forever", let next = Int(value),
                          current == "forever" || Int(current) == nil || next < (Int(current) ?? 0) else { return nil }
                    let choice = choices.first { $0.id == value }?.label ?? value
                    return "Set “\(label)” to \(choice)? \(deletionWarning) This cannot be undone."
                }
            }
        }
        func presets(_ id: String, _ label: String, _ options: [SummaryModelPreset], _ key: WritableKeyPath<AppConfig, String>,
                     apply: ((String) -> Void)? = nil) {
            add(id, label, options.map { Choice(id: $0.id, label: $0.label) },
                read: { $0[keyPath: key].isEmpty ? options.first?.id ?? "" : $0[keyPath: key] }) { value in
                let stored = value == options.first?.id ? "" : value
                if let apply { apply(stored) }
                else { self.updateConfig { $0[keyPath: key] = stored } }
            }
        }

        // Per-profile cleanup/formatting controls are voice eligible; prompt preset selection is manual-only.
        // Profile identities and triggers stay behind one static discovery group.
        for mode in config.dictationModes {
            let modeID = mode.id
            let displayName = mode.displayName
            let discovery = MuesliSetting.Discovery(id: "dictation_modes", label: "Dictation profiles")
            let unavailable: (String) -> String? = { _ in
                self.config.dictationModes.contains { $0.id == modeID } ? nil : "This dictation profile was removed."
            }
            add("dictation_mode_cleanup_" + modeID, "AI cleanup in " + displayName,
                [.init(id: "on", label: "On"), .init(id: "off", label: "Off")],
                read: { cfg in
                    guard let current = cfg.dictationModes.first(where: { $0.id == modeID }) else { return "off" }
                    let globalOn = (self.selectedDictationProvider == .local && self.selectedBackend.isMuesliProASR)
                        || cfg.enablePostProcessor
                    return current.cleanup.effectiveEnabled(globalEnabled: globalOn) ? "on" : "off"
                },
                discovery: discovery, unavailable: { value in
                    if let reason = unavailable(value) { return reason }
                    guard value == "on" else { return nil }
                    switch self.dictationModeCleanupAvailability(availability: availability) {
                    case .ready, .builtInASR:
                        return nil
                    case .needsLocalModelDownload:
                        return "Download a compatible cleanup model in Models first."
                    case .needsHostedSetup(let provider):
                        return "Finish setting up \(provider) in Dictation Cleanup first."
                    }
                }) { value in
                    try self.setDictationModeCleanup(modeID: modeID, enabled: value == "on")
                }
            let promptChoices = [Choice(id: "inherit", label: "Default preset")]
                + TranscriptCleanupPrompts.presets(custom: config.customTranscriptCleanupPrompts).map { Choice(id: $0.id, label: $0.name) }
            add("dictation_mode_prompt_" + modeID, "Cleanup preset in " + displayName,
                promptChoices,
                read: { $0.dictationModes.first { $0.id == modeID }?.cleanupPromptPresetID ?? "inherit" },
                discovery: discovery,
                voiceRestriction: "Prompt settings can only be changed manually in Settings.",
                unavailable: { value in
                    if let reason = unavailable(value) { return reason }
                    guard value != "inherit" else { return nil }
                    return self.dictationModeCleanupAvailability(availability: availability) == .ready
                        ? nil : "Set up a cleanup model first."
                }) { value in
                    self.updateDictationMode(id: modeID) { $0.cleanupPromptPresetID = (value == "inherit" ? nil : value) }
                }
            let templates = DictationFormattingTemplate.builtIns + config.dictationFormattingTemplates
            add("dictation_mode_format_preset_" + modeID, "Formatting in " + displayName,
                templates.map { .init(id: $0.id, label: $0.name) },
                read: { config in
                    guard let current = config.dictationModes.first(where: { $0.id == modeID }) else { return "unchanged" }
                    let proxyRule = DictationAppFormattingRule(
                        bundleID: current.id,
                        appName: current.displayName,
                        formatting: current.formatting,
                        templateID: current.formattingTemplateID
                    )
                    return DictationFormattingTemplate.selected(for: proxyRule, saved: config.dictationFormattingTemplates)?.id ?? "Custom"
                },
                discovery: discovery, unavailable: { value in
                    if let reason = unavailable(value) { return reason }
                    return (DictationFormattingTemplate.builtIns + self.config.dictationFormattingTemplates)
                        .contains(where: { $0.id == value }) ? nil : "This template was removed."
                }) { value in
                    self.applyFormattingTemplateToDictationMode(modeID: modeID, templateID: value)
                }
            add("dictation_mode_format_case_" + modeID, "Capitalization in " + displayName,
                DictationAppFormatting.LetterCase.allCases.map { Choice(id: $0.rawValue, label: $0.label) },
                read: { $0.dictationModes.first { $0.id == modeID }?.formatting.letterCase.rawValue ?? "unchanged" },
                discovery: discovery, unavailable: unavailable) { value in
                    guard let option = DictationAppFormatting.LetterCase(rawValue: value) else { return }
                    self.updateDictationMode(id: modeID) {
                        $0.formatting.letterCase = option
                        $0.formattingTemplateID = nil
                    }
                }
            add("dictation_mode_format_period_" + modeID, "Final period in " + displayName,
                DictationAppFormatting.FinalPeriod.allCases.map { Choice(id: $0.rawValue, label: $0.label) },
                read: { $0.dictationModes.first { $0.id == modeID }?.formatting.finalPeriod.rawValue ?? "keep" },
                discovery: discovery, unavailable: unavailable) { value in
                    guard let option = DictationAppFormatting.FinalPeriod(rawValue: value) else { return }
                    self.updateDictationMode(id: modeID) {
                        $0.formatting.finalPeriod = option
                        $0.formattingTemplateID = nil
                    }
                }
        }

        // Per-app formatting is mechanical, so these controls are voice eligible.
        // App identities remain behind one static discovery group.
        for rule in Self.cliFormattingRules(from: config) {
            let bundleID = rule.bundleID
            let discovery = MuesliSetting.Discovery(id: "dictation_app_formatting", label: "Dictation formatting by app")
            let unavailable: (String) -> String? = { _ in
                Self.cliFormattingRules(from: self.config).contains { $0.bundleID == bundleID }
                    ? nil : "This app rule was removed."
            }
            let templates = DictationFormattingTemplate.builtIns + config.dictationFormattingTemplates
            add("dictation_format_preset_" + bundleID, "Template for " + rule.appName,
                templates.map { .init(id: $0.id, label: $0.name) },
                read: { cfg in
                    guard let rule = Self.cliFormattingRules(from: cfg).first(where: { $0.bundleID == bundleID }) else { return "unchanged" }
                    // A customized combination is a read-only menu placeholder, not another template.
                    return DictationFormattingTemplate.selected(for: rule, saved: cfg.dictationFormattingTemplates)?.id ?? "Custom"
                },
                discovery: discovery, unavailable: { value in
                    if let reason = unavailable(value) { return reason }
                    return (DictationFormattingTemplate.builtIns + self.config.dictationFormattingTemplates)
                        .contains(where: { $0.id == value }) ? nil : "This template was removed."
                }) { value in
                    self.applyDictationFormattingTemplate(bundleID: bundleID, templateID: value)
                }
            add("dictation_format_case_" + bundleID, "Capitalization in " + rule.appName,
                DictationAppFormatting.LetterCase.allCases.map { Choice(id: $0.rawValue, label: $0.label) },
                read: { Self.cliFormattingRules(from: $0).first { $0.bundleID == bundleID }?.formatting.letterCase.rawValue ?? "unchanged" },
                discovery: discovery, unavailable: unavailable) { value in
                    guard let option = DictationAppFormatting.LetterCase(rawValue: value) else { return }
                    self.updateDictationFormatting(bundleID: bundleID) { $0.letterCase = option }
                }
            add("dictation_format_period_" + bundleID, "Final period in " + rule.appName,
                DictationAppFormatting.FinalPeriod.allCases.map { Choice(id: $0.rawValue, label: $0.label) },
                read: { Self.cliFormattingRules(from: $0).first { $0.bundleID == bundleID }?.formatting.finalPeriod.rawValue ?? "keep" },
                discovery: discovery, unavailable: unavailable) { value in
                    guard let option = DictationAppFormatting.FinalPeriod(rawValue: value) else { return }
                    self.updateDictationFormatting(bundleID: bundleID) { $0.finalPeriod = option }
                }
        }

        add("time_turner_enabled", "Time Turner", [.init(id: "on", label: "On"), .init(id: "off", label: "Off")],
            read: { $0.timeTurnerEnabled ? "on" : "off" },
            voiceRestriction: "Enable continuous screen history manually in Timeline.") { value in
                if value == "on" {
                    guard self.timeTurnerPermissionsAreGranted() else {
                        throw MuesliSettings.Failure.rejected("Complete Time Turner setup: Screen Recording and Accessibility are required.")
                    }
                    try self.persistTimeTurnerCaptureSettings { $0.timeTurnerEnabled = true }
                } else {
                    // Stop a live capture immediately, even when persistence fails.
                    self.updateConfig { $0.timeTurnerEnabled = false }
                }
            }
        toggle("time_turner_pause_on_inactivity", "Pause when inactive", \.timeTurnerPauseOnInactivity)
        let recapConfig = config.timeTurnerGenerationConfig
        let recapProvider = MeetingSummaryBackendOption.resolved(recapConfig.meetingSummaryBackend)
        let recapProviders = MeetingSummaryBackendOption.selectable(config: config, selected: recapProvider,
            claudeCodeAvailable: (availability ?? appState.settingsModelAvailability).claudeCodeAvailable)
        add("recap_provider", "Time Turner backend",
            [Choice(id: "inherit", label: "Use meeting settings")] + recapProviders.map { Choice(id: $0.backend, label: $0.label) },
            read: { $0.recapModelSelection?.backend ?? "inherit" }, unavailable: { value in
                if value == MeetingSummaryBackendOption.gemmaMLX.backend {
                    if #available(macOS 15, *) { return nil }
                    return "On-device Gemma requires macOS 15 or later."
                }
                return nil
            }) { value in
                self.updateConfig { config in
                    config.recapModelSelection = value == "inherit" ? nil : FeatureTextModelSelection(
                        backend: value, model: config[keyPath: MeetingSummaryBackendOption.resolved(value).modelKeyPath])
                }
            }
        add("recap_model", "Time Turner model",
            recapProvider.summaryModels(config: recapConfig, openRouterModels: appState.openRouterSummaryModels).map { Choice(id: $0.id, label: $0.label) },
            read: { MeetingTextGenerationClient.model($0.timeTurnerGenerationConfig) }, unavailable: { value in
                guard self.config.recapModelSelection != nil else { return "Choose a Time Turner backend first." }
                if self.config.recapModelSelection?.backend == MeetingSummaryBackendOption.gemmaMLX.backend {
                    let ids = (availability ?? self.appState.settingsModelAvailability).gemmaIDs
                    return Gemma4LiteRTModel.generalPurpose.first { $0.nativeChatModelID == value }.map { ids.contains($0.repoID) } == true
                        ? nil : "Download this Gemma model from Models first."
                }
                return nil
            }) { value in self.updateConfig { $0.recapModelSelection?.model = value } }
        add("recap_schedule", "Automatic recap", [.init(id: "off", label: "Off"),
            .init(id: "previous", label: "Previous day"), .init(id: "today", label: "Current day")],
            read: { $0.recapSchedule }, voiceRestriction: "Configure scheduled generation manually in Time Turner.") { value in
                self.updateConfig {
                    if $0.recapSchedule == "off" { $0.recapScheduleHour = value == "today" ? "18" : "8" }
                    $0.recapSchedule = value
                }
            }
        textMenu("recap_schedule_hour", "Generate at", (0..<24).map {
            Choice(id: String($0), label: String(format: "%02d:00", $0))
        }, \.recapScheduleHour)
        for source in TimeTurnerRecapInput.allCases {
            toggle(source.settingID, "Daily recap: " + source.label, source.configKey)
        }

        add("time_turner_capture_scope", "Capture", TimeTurnerCaptureScope.allCases.map { Choice(id: $0.rawValue, label: $0.label) },
            read: { $0.timeTurnerCaptureScope }, unavailable: { value in
                value == "selected_displays" && (selectedDisplays ?? self.config.timeTurnerSelectedDisplays).isEmpty
                    ? "Choose displays in Time Turner settings first." : nil
            }) { value in
                try self.persistTimeTurnerCaptureSettings {
                    $0.timeTurnerCaptureScope = value
                    if let selectedDisplays { $0.timeTurnerSelectedDisplays = selectedDisplays }
                }
            }
        textMenu("time_turner_interval", "Check screen every", ["2", "5", "10", "30", "60"].map {
            Choice(id: $0, label: "\($0) seconds")
        }, \.timeTurnerInterval)
        textMenu("time_turner_budget", "Screen history storage", ["2", "5", "10", "20"].map {
            Choice(id: $0, label: "\($0) GB")
        }, \.timeTurnerBudget, deletionWarning: "A smaller budget may delete older screenshots. Searchable history is kept separately.")

        textMenu("time_turner_screenshot_retention", "Keep screenshots for", ["1", "7", "14", "30", "90", "forever"].map {
            Choice(id: $0, label: $0 == "forever" ? "Until storage budget fills" : ($0 == "1" ? "1 day" : "\($0) days"))
        }, \.timeTurnerScreenshotRetention, deletionWarning: "Screenshots older than this limit will be deleted. Searchable history is kept separately.")
        textMenu("time_turner_history_retention", "Keep searchable history for", ["7", "30", "90", "365", "forever"].map {
            Choice(id: $0, label: $0 == "forever" ? "Until I delete it" : "\($0) days")
        }, \.timeTurnerHistoryRetention, deletionWarning: "Older OCR and app history, associated screenshots and recaps will be deleted.")

        settings.append(anonymousAnalyticsDefinition())
        settings.append(privateModeDefinition())

        toggle("launch_at_login", "Launch at login", \.launchAtLogin, apply: setLaunchAtLogin)
        toggle("open_dashboard", "Open dashboard on launch", \.openDashboardOnLaunch)
        settings.append(automaticUpdateDownloadsDefinition())
        settings.append(appearanceDefinition())
        toggle("sound", "Sound effects", \.soundEnabled)
        menu("dictation_start_sound", "Dictation start sound", DictationSound.allCases, \.dictationStartSound, title: \.title)
        menu("dictation_stop_sound", "Dictation stop sound", DictationSound.allCases, \.dictationStopSound, title: \.title)
        toggle("quill_sound", "Quill sounds", \.quilSoundEnabled)
        add("pause_media", "Pause media during dictation", [.init(id: "on", label: "On"), .init(id: "off", label: "Off")],
            read: { $0.pauseMediaDuringDictation ? "on" : "off" },
            requestPermission: self.showPermissionsSettings,
            voiceUnavailable: { self.pauseMediaVoicePrerequisite(value: $0) }) { value in
            self.updateConfig { $0.pauseMediaDuringDictation = value == "on" }
        }
        toggle("mute_audio", "Mute system audio during dictation", \.muteSystemAudioDuringDictation)
        toggle("show_hotkey_menu", "Show shortcut in menu bar", \.showHotkeyInMenuBar)
        toggle("show_next_meeting", "Show next meeting in menu bar", \.showNextMeetingInMenuBar)
        toggle("fetch_invite_document_titles", "Fetch titles from document providers", \.fetchInviteDocumentTitles)
        toggle("show_invite_documents", "Links from the invite", \.showInviteDocuments)
        add("calendar_menu_label", "Meeting label", CalendarMenuLabelStyle.allCases.map {
            Choice(id: $0.rawValue, label: $0.title)
        }, read: { $0.calendarMenuLabelStyle.rawValue }) { value in
            guard let style = CalendarMenuLabelStyle(rawValue: value) else { return }
            self.updateConfig { $0.calendarMenuLabelStyle = style }
        }
        toggle("show_floating_indicator", "Always show floating indicator", \.showFloatingIndicator) { enabled in
            self.updateConfig { $0.showFloatingIndicator = enabled }
            self.refreshIndicatorVisibility()
        }
        toggle("show_hotkey_hover", "Show shortcut on floating indicator hover", \.showHotkeyOnFloatingIndicator)
        add("indicator_style", "Recording indicator style", RecordingIndicatorStyle.allCases.map {
            Choice(id: $0.rawValue, label: $0 == .classic ? "Classic floating pill" : $0.title)
        }, read: { $0.recordingIndicatorStyle.rawValue }, unavailable: { _ in
            self.feedbackCaptureOwnsMicrophone ? "Finish the capture before changing the recording indicator." : nil
        }) { value in
            guard let style = RecordingIndicatorStyle(rawValue: value) else { return }
            self.updateConfig { $0.selectRecordingIndicatorStyle(style) }
            self.refreshIndicatorVisibility()
        }
        add("indicator_position", "Floating indicator position",
            IndicatorAnchor.allCases.filter { $0 != .custom && $0 != .notch }.map { Choice(id: $0.rawValue, label: $0.label) },
            read: { $0.indicatorAnchor.rawValue }, unavailable: { _ in
                self.config.recordingIndicatorStyle == .notch ? "Switch to a floating indicator before changing its position." : nil
            }) { value in
            guard let anchor = IndicatorAnchor(rawValue: value) else { return }
            self.updateConfig { $0.indicatorAnchor = anchor }
            self.refreshIndicatorVisibility()
        }
        textMenu("menu_icon", "Menu bar icon", MenuBarIconRenderer.options.map { .init(id: $0.id, label: $0.label) }, \.menuBarIcon)
        textMenu("accent_color", "Accent color", MuesliSettings.accentPresets.map { .init(id: $0.hex, label: $0.name) }, \.recordingColorHex)

        toggle("cua_planner", "Computer use model planner", \.enableComputerUsePlanner)
        func checkShortcut(_ result: ShortcutHotkeyUpdateResult) throws {
            if !result.didUpdate {
                throw MuesliSettings.Failure.rejected(result.message ?? "This shortcut could not be changed.")
            }
        }
        func shortcutPermission(_ enabled: Bool) -> String? {
            self.settingsShortcutPermission(enabled: enabled, pushToTalk: false)
        }
        var pasteChoices = [Choice(id: "automatic", label: PasteShortcut.automatic.displayLabel)]
        if case .custom = config.pasteShortcut {
            pasteChoices.append(Choice(id: "custom", label: config.pasteShortcut.displayLabel))
        }
        add("paste_shortcut", "Paste shortcut", pasteChoices, read: {
            if case .custom = $0.pasteShortcut { return "custom" }
            return "automatic"
        }) { value in
            // Custom recording is a freeform interaction; this menu only selects
            // Automatic or revalidates the currently saved custom chord.
            try checkShortcut(self.updatePasteShortcut(value == "automatic" ? .automatic : self.config.pasteShortcut))
        }
        for target in ShortcutAssignment.allCases {
            settings.append(MuesliSetting(id: target.settingID, label: target.label,
                choices: target.assignableSingleKeys.map {
                    Choice(id: ShortcutAssignment.value(for: $0), label: $0.label)
                }, read: { ShortcutAssignment.value(for: $0[keyPath: target.keyPath]) },
                unavailable: { _ in nil }, apply: { value in
                    guard let hotkey = target.hotkey(for: value) else {
                        throw MuesliSettings.Failure.rejected("This shortcut is unsupported.")
                    }
                    let result = target.update(hotkey, controller: self)
                    guard result.didUpdate else {
                        throw MuesliSettings.Failure.rejected(result.message ?? "This shortcut could not be changed.")
                    }
                }, shortcutAssignment: target))
        }
        settings.append(recordingModeDefinition(capturedShortcut: dictationToggleShortcut))
        func shortcutToggle(_ shortcut: OptionalShortcut, label: String, needsPermissions: Bool = true,
                            apply: @escaping (Bool) -> ShortcutHotkeyUpdateResult) {
            let requestAccess: (() -> Void)? = needsPermissions ? { self.requestSettingsPermissions() } : nil
            func unavailable(_ enabled: Bool) -> String? {
                if enabled && self.config[keyPath: shortcut.target.keyPath] == .unassigned { return shortcut.assignmentPrompt }
                return needsPermissions ? shortcutPermission(enabled) : nil
            }
            toggle(shortcut.toggleID, label, shortcut.enabled, requestPermission: requestAccess,
                   unavailable: unavailable, apply: { try checkShortcut(apply($0)) })
            settings[settings.count - 1].shortcutCapturePreparation = { value in
                value == "on" && self.config[keyPath: shortcut.target.keyPath] == .unassigned ? shortcut.target : nil
            }
        }
        shortcutToggle(.computerUse, label: "Computer use shortcut enabled", apply: self.updateComputerUseHotkeyEnabled)
        shortcutToggle(.meeting, label: "Meeting recording shortcut enabled", apply: self.updateMeetingRecordingHotkeyEnabled)
        toggle("push_to_talk", "Push to talk dictation", \.enablePushToTalk, requestPermission: self.requestPushToTalkSettingsPermissions, unavailable: { self.settingsShortcutPermission(enabled: $0, pushToTalk: true) }) { enabled in
            switch self.updatePushToTalkEnabled(enabled, requestPermissions: enabled) {
            case .shortcutConflict(let message): throw MuesliSettings.Failure.rejected(message)
            case .needsPermissions:
                throw MuesliSettings.Failure.rejected("Push to talk needs permission. Complete setup in Settings before using the shortcut.")
            case .enabled, .alreadyEnabled, .disabled: break
            }
        }
        toggle("double_tap_dictation", "Double tap dictation", \.enableDoubleTapDictation)
        toggle("buffered_live_dictation", "Watch text appear during hands-free mode", \.enableBufferedLiveDictation,
            unavailable: { enabled in
                guard enabled else { return nil }
                guard self.selectedDictationProvider == .local,
                      self.selectedBackend.supportsBufferedLiveTranscription else {
                    return "Select a supported local dictation model first."
                }
                return (availability?.contains(self.selectedBackend) ?? self.selectedBackend.isDownloaded) ? nil : "Download the selected dictation model first."
            })
        let localPlanners = ComputerUseLocalPlanner.models.filter { model in availability.map { $0.localPlannerIDs.contains(model.id) } ?? model.available }
        // Backend is derived from the selected model, so existing configurations
        // and direct voice model selections remain consistent without migration.
        add("cua_backend", "Computer use planner backend",
            [Choice(id: "chatgpt", label: "ChatGPT"), Choice(id: "local", label: "On-device")],
            read: { ComputerUseLocalPlanner.isLocal(ComputerUsePlannerClient.plannerModel(for: $0)) ? "local" : "chatgpt" },
            unavailable: { value in
                value == "local" && !(availability.map { !$0.localPlannerIDs.isEmpty } ?? ComputerUseLocalPlanner.models.contains(where: \.available))
                    ? "Download Gemma in Models to use an on-device planner." : nil
            }) { value in
                let current = ComputerUsePlannerClient.plannerModel(for: self.config)
                guard (value == "local") != ComputerUseLocalPlanner.isLocal(current) else { return }
                if value == "local" {
                    guard let model = ComputerUseLocalPlanner.models.first(where: \.available) else {
                        throw MuesliSettings.Failure.rejected("Download Gemma in Models to use an on-device planner.")
                    }
                    self.updateConfig { $0.computerUsePlannerModel = model.id }
                } else {
                    self.updateConfig { $0.computerUsePlannerModel = "" }
                }
            }
        add("cua_model", "Computer use planner model",
            SummaryModelPreset.computerUsePlannerModels.map { Choice(id: $0.id, label: $0.label) }
                + localPlanners.map { Choice(id: $0.id, label: $0.label) },
            read: { ComputerUsePlannerClient.plannerModel(for: $0) }, unavailable: { value in
                if ComputerUseLocalPlanner.isLocal(value),
                   !(availability.map { $0.localPlannerIDs.contains(value) } ?? ComputerUseLocalPlanner.models.contains(where: { $0.id == value && $0.available })) {
                    return "Download this on-device planner in Models first."
                }
                return nil
            }) { value in
                self.updateConfig { $0.computerUsePlannerModel = value == ComputerUsePlannerClient.defaultModel ? "" : value }
            }
        toggle("retain_long_dictation_audio", "Keep long dictation recordings", \.retainLongDictationAudio)
        let recordingMinutes = Set([1, 2, 3, 4, 5, 10, 15, 30, 60, config.dictationAudioThresholdMinutes]
            + [manualRecordingMinutes].compactMap { $0 }.filter { $0 >= 1 }).sorted()
        add("dictation_audio_threshold_minutes", "Keep dictation audio longer than",
            recordingMinutes.map { Choice(id: String($0), label: $0 == 1 ? "1 minute" : "\($0) minutes") },
            read: { String($0.dictationAudioThresholdMinutes) }) { value in
                guard let minutes = Int(value), minutes >= 1 else { return }
                self.updateConfig { $0.dictationAudioThresholdMinutes = minutes }
            }
        toggle("dictionary_suggestions", "Dictionary correction suggestions", \.enableDictionaryCorrectionPrompts,
               requestPermission: self.showPermissionsSettings,
               unavailable: { $0 && !AXIsProcessTrusted() ? "Grant Accessibility in System Settings to enable dictionary suggestions." : nil }) {
            _ = self.setDictionaryCorrectionPromptsFromToggle($0)
        }
        toggle("app_context", "App context", \.enableScreenContext,
               requestPermission: self.showPermissionsSettings,
               unavailable: { $0 && !AXIsProcessTrusted() ? "Grant Accessibility in System Settings to enable app context." : nil }) { enabled in
            if enabled { _ = self.requestScreenContextEnable() }
            else { self.updateConfig { $0.enableScreenContext = false; $0.enableDictationOCRContext = false } }
        }
        toggle("ocr_context", "Screen OCR context for dictation", \.enableDictationOCRContext,
               requestPermission: self.showPermissionsSettings,
               unavailable: { enabled in
            guard enabled else { return nil }
            if !self.config.enableScreenContext { return "Enable app context first." }
            return CGPreflightScreenCaptureAccess() ? nil : "Grant Screen Recording in System Settings to enable screen OCR context."
        })
        // AutoType (experimental): its Settings section and input method exist only in builds that bundle it.
        // Builds without it refuse every AutoType change, so nothing (a model download included) runs there.
        let autoTypeMissing: String? = (availability?.autoTypeAvailable ?? AutoTypeSetup.isAvailable) ? nil : "AutoType isn't included in this build."
        // On only once the AutoType input source is selected. Turning it on before any model is
        // downloaded takes the user to Models › AutoType (matching Cleanup and Quill); turning it
        // on before the user has added the input source opens Keyboard settings with a guide.
        add("cotypist_enabled", "AutoType typeahead suggestions", [.init(id: "on", label: "On"), .init(id: "off", label: "Off")],
            read: { _ in AutoTypeSetup.shared.state == .on ? "on" : "off" },
            voiceUnavailable: { $0 == "on" && self.eligibleAutoTypeModels(availability: availability).isEmpty ? "Download an AutoType model from Models first." : nil },
            unavailable: { $0 == "on" ? autoTypeMissing : nil }) { value in
            if value == "on" {
                let selected = self.config.autoTypeModel
                if !self.isAutoTypeModelAvailable(selected) {
                    if let fallback = self.eligibleAutoTypeModels().first {
                        self.updateConfig { $0.autoTypeModel = fallback }
                    } else {
                        self.showModels(category: .autoType)
                        throw CancellationError()
                    }
                }
            }
            AutoTypeSetup.shared.setOn(value == "on")
            if value == "on", AutoTypeSetup.shared.state == .addingInputSource {
                throw MuesliSettings.Failure.rejected(
                    "Add \(AutoTypeSetup.displayName) in Keyboard settings to finish turning AutoType on. It turns on as soon as it's added.")
            }
        }
        for app in AutoTypeQuietApps.candidates(quiet: config.autoTypeDisabledApps) {
            add(AutoTypeQuietApps.settingID(app.bundleID), "AutoType quiet in \(app.name)",
                [.init(id: "on", label: "On"), .init(id: "off", label: "Off")],
                read: { $0.autoTypeDisabledApps.contains(app.bundleID) ? "on" : "off" },
                // App names and bundle IDs are private: voice sees one group until it inspects it.
                discovery: .init(id: "cotypist_quiet_apps", label: "Keep AutoType quiet in an app"),
                unavailable: { _ in autoTypeMissing }) { value in
                self.updateConfig { config in
                    config.autoTypeDisabledApps.removeAll { $0 == app.bundleID }
                    if value == "on" { config.autoTypeDisabledApps.append(app.bundleID) }
                }
            }
        }
        add("cotypist_model", "AutoType model", AutoTypeModel.allCases.map { Choice(id: $0.rawValue, label: $0.label) },
            read: { $0.autoTypeModel.rawValue },
            unavailable: { value in
                if let autoTypeMissing { return autoTypeMissing }
                guard let model = AutoTypeModel(rawValue: value) else { return "Unknown AutoType model." }
                return self.isAutoTypeModelAvailable(model, availability: availability) ? nil : "Download \(model.label) from Models first."
            }) { value in
            guard let model = AutoTypeModel(rawValue: value) else { return }
            self.updateConfig { $0.autoTypeModel = model }
            AutoTypeService.shared.modelChanged()
        }
        menu("cotypist_length", "AutoType suggestion length", AutoTypeSuggestionLength.allCases,
             \.autoTypeSuggestionLength, title: \.label, unavailable: { _ in autoTypeMissing })
        add("cotypist_frequency", "AutoType suggestion frequency",
            AutoTypeFrequency.allCases.map { Choice(id: $0.rawValue, label: $0.label) },
            read: { $0.autoTypeFrequency.rawValue }, presentation: .discreteSlider,
            unavailable: { _ in autoTypeMissing }) { value in
            guard let frequency = AutoTypeFrequency(rawValue: value) else { return }
            self.updateConfig { $0.autoTypeFrequency = frequency }
        }
        toggle("cotypist_complete_words", "AutoType finishes half-typed words", \.autoTypeCompleteWords,
               unavailable: { _ in autoTypeMissing })
        menu("cotypist_word_pause", "AutoType pause before completing a word", AutoTypeWordPause.allCases,
             \.autoTypeWordPause, title: \.label, unavailable: { _ in autoTypeMissing })
        toggle("cotypist_screen_context", "AutoType uses on-screen text", \.autoTypeUseScreenContext,
               requestPermission: self.showPermissionsSettings,
               unavailable: { autoTypeMissing ?? ($0 && !CGPreflightScreenCaptureAccess() ? "Grant Screen Recording in System Settings so AutoType can read on-screen text." : nil) })

        add("dictation_provider", "Dictation provider", DictationProvider.allCases.map { .init(id: $0.rawValue, label: $0.label) },
            read: { $0.dictationProvider }) { value in
            if let provider = DictationProvider(rawValue: value) { self.selectDictationProvider(provider) }
        }
        let compatibleBackends = BackendOption.discoverableOptions
        let backends = compatibleBackends.filter(\.supportsDictation)
        func backendID(_ option: BackendOption) -> String { option.backend + ":" + option.model }
        add("dictation_model", "Dictation model", backends.map { .init(id: backendID($0), label: $0.label) },
            read: { ($0.dictationProvider == DictationProvider.local.rawValue ? "" : "fallback:") + $0.sttBackend + ":" + $0.sttModel }, unavailable: { value in
                guard let option = backends.first(where: { backendID($0) == value }) else {
                    return "Unknown dictation model."
                }
                if let prerequisite = self.modelSetupPrerequisite(for: option) { return prerequisite.message }
                guard (availability?.contains(option) ?? option.isDownloaded) else { return "Download this dictation model from Models first." }
                if !TranscriptCleanupBackendOption.resolved(self.config.postProcessorBackend).isCompatible(with: option) {
                    return "This model conflicts with the selected cleanup backend. Change cleanup first."
                }
                return nil
            }) { value in
            if let option = backends.first(where: { backendID($0) == value }) { self.selectPrimaryDictationModelForComputerUse(option) }
        }
        presets("openai_dictation_model", "OpenAI dictation model", OpenAITranscriptionClient.modelPresets.map { SummaryModelPreset(id: $0, label: $0) }, \.openaiDictationModel,
                apply: selectOpenAIDictationModel)
        presets("gemini_dictation_model", "Gemini dictation model", GeminiTranscriptionClient.modelPresets.map { SummaryModelPreset(id: $0, label: $0) }, \.geminiDictationModel,
                apply: selectGeminiDictationModel)
        var pairs = [Choice(id: "en-en", label: "English transcription")]
        for language in CanaryLanguage.allCases where language != .english {
            let code = language.rawValue
            let name = Locale.current.localizedString(forLanguageCode: code) ?? code
            pairs.append(.init(id: code + "-" + code, label: name + " transcription"))
            pairs.append(.init(id: "en-" + code, label: "English → " + name))
            pairs.append(.init(id: code + "-en", label: name + " → English"))
        }
        let canary = FluidCatalogModel.canary.option
        add("canary_language_pair", "Canary transcription and translation", pairs, read: { $0.canaryPair },
            activation: .init(label: canary.label, targets: [.init(id: "dictation_model", label: "Dictation")],
                              compatibleChoices: { _ in [backendID(canary)] },
                              unavailable: { _ in
                                  self.selectedDictationProvider == .local && self.selectedBackend == canary
                                      ? nil : "Activate Canary for dictation or save this language choice for later."
                              })) { value in
            self.updateConfig { $0.canaryPair = value }
        }
        textMenu("parakeet_language", "Parakeet language", ParakeetLanguage.allCases.map { .init(id: $0.rawValue, label: $0.label) }, \.parakeetLanguage)
        textMenu("qwen_language", "Qwen language", Qwen3AsrLanguage.allCases.map { .init(id: $0.rawValue, label: $0.label) }, \.qwen3AsrLanguage)
        add("apple_speech_language", "Apple Speech language", appState.settingsAppleSpeechLanguages.map { .init(id: $0.id, label: $0.label) },
            read: { $0.resolvedAppleSpeechLanguage }) { self.selectAppleSpeechLanguage($0) }
        textMenu("cohere_language", "Cohere language", CohereTranscribeLanguage.allCases.map { .init(id: $0.rawValue, label: $0.label) }, \.cohereLanguage)
        let tinyASRTargets = [MuesliSettingActivation.Target(id: "dictation_model", label: "Dictation"),
                              .init(id: "meeting_model", label: "Meetings")]
        let tinyASRChoiceID = backendID(.tinyASR)
        let tinyASRActivation = MuesliSettingActivation(
            label: "TinyASR",
            targets: tinyASRTargets,
            compatibleChoices: { _ in [tinyASRChoiceID] },
            unavailable: { _ in
                let models = self.voiceTranscriptionModels().filter { $0.backend == "tinyasr" }
                return !models.isEmpty
                    ? nil
                    : "TinyASR is not active. Choose where to activate it, or save the preference for later."
            }
        )
        add("tinyasr_pack", "TinyASR language pack",
            TinyASRPackCatalog.allPacks.map { .init(id: $0.id, label: $0.title) },
            read: { $0.resolvedTinyASRPack.id },
            activation: tinyASRActivation) { value in
            if let pack = TinyASRPackCatalog.pack(id: value) {
                self.selectTinyASRPack(pack)
            }
        }
        add("tinyasr_language", "TinyASR language",
            {
                var seen = Set<String>()
                var choices = [Choice(id: TinyASRPackCatalog.autoLanguageCode, label: "Auto Detect")]
                for pack in TinyASRPackCatalog.allPacks {
                    for code in pack.languageCodes where seen.insert(code).inserted {
                        choices.append(.init(id: code, label: TinyASRLanguageCodeDisplay.label(for: code)))
                    }
                }
                return choices
            }(),
            read: { $0.tinyASRLanguage },
            activation: tinyASRActivation,
            unavailable: { value in
                guard value != TinyASRPackCatalog.autoLanguageCode else { return nil }
                let pack = self.config.resolvedTinyASRPack
                return pack.languageCodes.contains(value)
                    ? nil
                    : "This language is not in the selected TinyASR pack (\(pack.title)). Choose a compatible TinyASR pack first."
            }) { value in
            self.updateConfig { cfg in
                let pack = cfg.resolvedTinyASRPack
                if value == TinyASRPackCatalog.autoLanguageCode || pack.languageCodes.contains(value) {
                    cfg.tinyASRLanguage = value
                }
            }
        }
        add("whisper_language", "Whisper language", WhisperKitLanguage.allCases.map { .init(id: $0.rawValue, label: $0.label) },
            read: { $0.whisperLanguage }, voiceUnavailable: { value in
                guard value == WhisperKitLanguage.cantonese.rawValue else { return nil }
                return self.voiceTranscriptionModels().contains {
                    $0.backend == "whisper" && !WhisperKitLanguage.cantonese.isSupported(by: $0.model)
                }
                    ? "Cantonese requires Whisper Large Turbo. Change the Whisper model in Models first." : nil
            }) { value in
                self.updateConfig { $0.whisperLanguage = value }
            }
        let bodhanTargets = [MuesliSettingActivation.Target(id: "dictation_model", label: "Dictation"),
                             .init(id: "meeting_model", label: "Meetings")]
        func bodhanActivation(supports: @escaping (BodhanModel, String) -> Bool) -> MuesliSettingActivation {
            .init(label: "Bodhan", targets: bodhanTargets, compatibleChoices: { value in
                Set(BodhanModel.allCases.filter { supports($0, value) }.map { "bodhan:" + $0.rawValue })
            }, unavailable: { value in
                let models = self.voiceBodhanModels()
                return !models.isEmpty && models.allSatisfy { supports($0, value) }
                    ? nil : "A compatible Bodhan model is not active everywhere this preference applies. Choose where to activate it, or save the preference for later."
            })
        }
        add("bodhan_language", "Bodhan language", BodhanLanguage.allCases.map { .init(id: $0.rawValue, label: $0.label) },
            read: { $0.bodhanLanguage }, activation: bodhanActivation { model, value in
                BodhanLanguage.choices(for: model.rawValue).contains { $0.rawValue == value }
            }) { value in
                if let language = BodhanLanguage(rawValue: value) { self.selectBodhanLanguage(language) }
            }
        add("bodhan_output", "Bodhan Flex output script", BodhanOutputMode.allCases.map { .init(id: $0.rawValue, label: $0.label) },
            read: { $0.resolvedBodhanOutputMode.rawValue }, activation: bodhanActivation { model, value in
                !model.isCore || value == BodhanOutputMode.native.rawValue
            }) { value in
                if let mode = BodhanOutputMode(rawValue: value) { self.selectBodhanOutputMode(mode) }
            }
        add("nemotron_language", "Nemotron language", Nemotron35Language.allCases.map { .init(id: $0.rawValue, label: $0.label) },
            read: { $0.nemotron35Language }) { value in
            if let language = Nemotron35Language(rawValue: value) { await self.setNemotron35Language(language) }
        }
        for (id, label, key, setter) in [
            ("dictation_microphone", "Dictation microphone", \AppConfig.dictationInputDeviceUID, selectDictationInputDeviceUID),
            ("meeting_microphone", "Meeting microphone", \AppConfig.meetingInputDeviceUID, selectMeetingInputDeviceUID)
        ] {
            let devices = cachedDictationInputDevices()
            let choices = [Choice(id: "automatic", label: "Automatic")] + devices.map { .init(id: $0.uid, label: $0.name) }
            add(id, label, choices,
                read: { cfg in
                    guard let uid = cfg[keyPath: key], !uid.isEmpty,
                          self.cachedDictationInputDevices().contains(where: { $0.uid == uid }) else {
                        return "automatic"
                    }
                    return uid
                }, unavailable: { value in
                    value == "automatic" || self.cachedDictationInputDevices().contains(where: { $0.uid == value }) ? nil : "This microphone is no longer available."
                }) { setter($0 == "automatic" ? nil : $0) }
        }

        toggle("transcript_cleanup", "AI transcript cleanup", \.enablePostProcessor, apply: setPostProcessorEnabled)
        shortcutToggle(.vidshot, label: "Vidshot", needsPermissions: false, apply: self.updateFeedbackCaptureEnabled)
        add("feedback_capture_draw_modifier", "Draw modifier", FeedbackCaptureDrawModifier.allCases.map { .init(id: $0.rawValue, label: $0.label) },
            read: { $0.feedbackCaptureDrawModifier.rawValue }) { value in
                if let modifier = FeedbackCaptureDrawModifier(rawValue: value) { self.setFeedbackCaptureDrawModifier(modifier) }
            }
        shortcutToggle(.quil, label: "Quill rewrite selected text", apply: self.updateQuilModeEnabled)
        add("cleanup_source", "Cleanup source", TranscriptCleanupBackendOption.all.filter { !$0.isGemma4LiteRT }.map { .init(id: $0.backend, label: $0.label) },
            read: { TranscriptCleanupBackendOption.resolved($0.postProcessorBackend).isOnDevice ? TranscriptCleanupBackendOption.local.backend : $0.postProcessorBackend }) { value in
                self.selectPostProcessorBackend(.resolved(value))
            }
        add("cleanup_preset", "Cleanup prompt preset", TranscriptCleanupPrompts.presets(custom: config.customTranscriptCleanupPrompts).map { .init(id: $0.id, label: $0.name) },
            read: { $0.activeTranscriptCleanupPromptId },
            voiceRestriction: "Prompt settings can only be changed manually in Settings.") { self.selectTranscriptCleanupPrompt(id: $0) }
        settings.append(contentsOf: cleanupModelDefinitions(availability: availability))

        toggle("use_vocabulary_in_meeting_notes", "Use vocabulary in meeting transcripts and notes", \.useVocabularyInMeetingTranscripts)
        toggle("meeting_hover_transcript", "Show meeting transcript on hover", \.showMeetingTranscriptOnIndicatorHover)
        menu("live_transcript_order", "Live transcript order", LiveTranscriptOrder.allCases, \.liveTranscriptOrder, title: { $0 == .newestFirst ? "Newest first" : "Oldest first" })
        toggle("auto_record_meetings", "Auto-record calendar meetings", \.autoRecordMeetings, apply: { enabled in
            self.updateConfig {
                $0.autoRecordMeetings = enabled
                if enabled { $0.meetingMonitoringActivated = true }
            }
        })
        toggle("auto_export_meetings", "Auto-export meetings", \.autoExportMarkdownEnabled)
        toggle("meeting_reminders", "Scheduled meeting notifications", \.showScheduledMeetingNotifications, apply: { enabled in
            self.updateConfig {
                $0.showScheduledMeetingNotifications = enabled
                if enabled { $0.meetingMonitoringActivated = true }
            }
        })
        toggle("calendar_meeting_links_only", "Only show events with a meeting link", \.calendarMeetingLinksOnly,
               apply: updateCalendarMeetingLinkFilter)
        toggle("meeting_detection", "Detected meeting notifications", \.showMeetingDetectionNotification, apply: { enabled in
            self.updateConfig {
                $0.showMeetingDetectionNotification = enabled
                if enabled { $0.meetingMonitoringActivated = true }
            }
        })
        toggle("meeting_auto_stop", "Stop recording when a meeting ends", \.meetingAutoStopEnabled,
               apply: setMeetingAutoStopEnabled)
        toggle("meeting_hook", "Post-meeting hook", \.meetingHookEnabled)
        toggle("diarize_microphone", "Identify in-room speakers", \.diarizeMicrophoneAudio)
        menu("recording_policy", "Save meeting recordings", MeetingRecordingSavePolicy.allCases, \.meetingRecordingSavePolicy, title: { $0 == .prompt ? "Ask every time" : $0.rawValue.capitalized })
        menu("meeting_reminder_time", "Meeting reminder timing", ScheduledMeetingNotificationLeadTime.allCases, \.scheduledMeetingNotificationLeadTime,
             title: { $0 == .atStart ? "At start" : "\(Int($0.seconds / 60)) minutes before" })
        menu("meeting_join_action", "Default meeting join action", MeetingJoinDefaultAction.allCases, \.meetingJoinDefaultAction, title: { $0.buttonLabel })
        textMenu("recording_format", "Meeting recording format", MeetingRecordingFileFormat.allCases.map { .init(id: $0.rawValue, label: $0.displayName) }, \.meetingRecordingFileFormat)
        textMenu("export_content", "Meeting export content", MeetingExportContent.allCases.map { .init(id: $0.rawValue, label: $0.displayName) }, \.autoExportMarkdownContent)
        textMenu("export_format", "Meeting export format", MeetingAutoExportFileFormat.allCases.map { .init(id: $0.rawValue, label: $0.displayName) }, \.autoExportFileFormat)
        add("upcoming_meetings", "Upcoming meetings window", UpcomingMeetingsWindow.allCases.map { .init(id: $0.settingID, label: $0.label) },
            read: { $0.upcomingMeetingsWindow.settingID }) { value in
            if let window = UpcomingMeetingsWindow.fromSettingID(value) { self.updateUpcomingMeetingsWindow(window) }
        }
        add("dictation_fallback_model", "Hosted dictation fallback model", backends.filter(\.supportsHostedDictationFallback).map { .init(id: backendID($0), label: $0.label) },
            read: { $0.sttBackend + ":" + $0.sttModel }, unavailable: { value in
                guard let option = backends.first(where: { backendID($0) == value }) else { return "Unknown dictation model." }
                if let prerequisite = self.modelSetupPrerequisite(for: option) { return prerequisite.message }
                return (availability?.contains(option) ?? option.isDownloaded) ? nil : "Download this model first."
            }) { value in
            if let option = backends.first(where: { backendID($0) == value }) { self.selectBackend(option) }
        }
        let meetingModels = compatibleBackends.filter(\.supportsMeetingTranscription)
        add("meeting_model", "Final meeting transcript model", meetingModels.map { .init(id: backendID($0), label: $0.label) },
            read: { $0.meetingTranscriptionBackend + ":" + $0.meetingTranscriptionModel }, unavailable: { value in
                if self.config.enableLiveStreamingPartials && self.config.resolvedMeetingLiveCaptionBackend.producesFinalTranscript {
                    return "The live transcript model also produces the final transcript. Change the live transcript model instead."
                }
                guard let option = meetingModels.first(where: { backendID($0) == value }) else { return "Unknown meeting model." }
                if let reason = option.incompatibilityReason() { return reason }
                return (availability?.contains(option) ?? option.isDownloaded) ? nil : "Download this meeting model from Models first."
            }) { value in
            if let option = meetingModels.first(where: { backendID($0) == value }) { self.selectMeetingTranscriptionBackend(option) }
        }
        add("live_transcript", "Meeting live transcript model", [Choice(id: "off", label: "Off")] + MeetingLiveCaptionBackend.allCases.map { .init(id: $0.rawValue, label: $0.settingsLabel) },
            read: { $0.enableLiveStreamingPartials ? $0.resolvedMeetingLiveCaptionBackend.rawValue : "off" }, unavailable: { value in
                if value == MeetingLiveCaptionBackend.selectedModelBuffered.rawValue {
                    let selected = self.appState.selectedMeetingTranscriptionBackend
                    return selected.supportsBufferedLiveTranscription && (availability?.contains(selected) ?? selected.isDownloaded)
                        ? nil : "Select a downloaded final meeting model that supports live captions first."
                }
                return value == "off" || (availability.map { $0.liveCaptionIDs.contains(value) } ?? (MeetingLiveCaptionBackend(rawValue: value)?.isDownloaded == true)) ? nil : "Download this live transcript model from Models first."
            }) { value in
            self.updateConfig {
                $0.enableLiveStreamingPartials = value != "off"
                if value != "off" { $0.meetingLiveCaptionBackend = value }
            }
        }
        add("summary_source", "Meeting summary backend", MeetingSummaryBackendOption.selectable(config: config, selected: appState.selectedMeetingSummaryBackend, claudeCodeAvailable: availability?.claudeCodeAvailable).map { .init(id: $0.backend, label: $0.label) },
            read: { $0.meetingSummaryBackend }, voiceUnavailable: { value in
                guard value == MeetingSummaryBackendOption.gemmaMLX.backend else { return nil }
                let ids = availability?.gemmaIDs ?? self.appState.settingsModelAvailability.gemmaIDs
                let model = Gemma4LiteRTModel.generalPurpose.first { $0.nativeChatModelID == self.config.gemmaChatModel }
                return model.map { ids.contains($0.repoID) } == true ? nil : "Select a downloaded Gemma chat model in Settings first."
            }, unavailable: { value in
                guard value == MeetingSummaryBackendOption.gemmaMLX.backend else { return nil }
                if #available(macOS 15, *) { return nil }
                return "On-device Gemma chat requires macOS 15 or later."
            }) { value in
            if let option = MeetingSummaryBackendOption.all.first(where: { $0.backend == value }) { self.selectMeetingSummaryBackend(option) }
        }
        let configuredFallbackSummary = MeetingSummaryBackendOption.resolvedFallback(
            config.meetingSummaryFallbackBackend,
            excluding: appState.selectedMeetingSummaryBackend
        )
        let fallbackSummaryChoices = [Choice(id: "", label: "None")]
            + MeetingSummaryBackendOption.selectable(
                config: config,
                selected: configuredFallbackSummary ?? appState.selectedMeetingSummaryBackend,
                claudeCodeAvailable: availability?.claudeCodeAvailable
            ).map { Choice(id: $0.backend, label: $0.label) }
        add("summary_fallback_backend", "Fallback meeting summary backend", fallbackSummaryChoices,
            read: {
                let primary = MeetingSummaryBackendOption.resolved($0.meetingSummaryBackend)
                return MeetingSummaryBackendOption.resolvedFallback($0.meetingSummaryFallbackBackend, excluding: primary)?.backend ?? ""
            },
            unavailable: { value in
                guard !value.isEmpty else { return nil }
                if value == self.config.meetingSummaryBackend {
                    return "Already selected as the primary meeting summary backend."
                }
                if value == MeetingSummaryBackendOption.gemmaMLX.backend {
                    if #available(macOS 15, *) { return nil }
                    return "On-device Gemma chat requires macOS 15 or later."
                }
                return nil
            }) { value in
            self.updateConfig {
                $0.meetingSummaryFallbackBackend = value == $0.meetingSummaryBackend ? "" : value
            }
        }
        add("summary_gemma_model", "On-device Gemma chat and summary model",
            Gemma4LiteRTModel.generalPurpose.map { Choice(id: $0.nativeChatModelID, label: $0.label) },
            read: { $0.gemmaChatModel }, unavailable: { value in
                let ids = availability?.gemmaIDs ?? self.appState.settingsModelAvailability.gemmaIDs
                let model = Gemma4LiteRTModel.generalPurpose.first { $0.nativeChatModelID == value }
                return model.map { ids.contains($0.repoID) } == true ? nil : "Download this Gemma model from Models first."
            }) { value in self.updateConfig { $0.gemmaChatModel = value } }
        presets("summary_chatgpt_model", "ChatGPT meeting summary model", SummaryModelPreset.chatGPTModels, \.chatGPTModel)
        presets("summary_openai_model", "OpenAI meeting summary model", SummaryModelPreset.openAIModels, \.openAIModel)
        presets("summary_anthropic_model", "Anthropic meeting summary model", SummaryModelPreset.anthropicModels, \.anthropicModel)
        presets("summary_gemini_model", "Gemini meeting summary model", SummaryModelPreset.geminiModels, \.geminiModel)
        let configuredClaudeModel = config.claudeCodeModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let claudeModels = SummaryModelPreset.claudeCodeModels
        let claudeChoices = [Choice(id: "", label: "Follow Claude Code settings")]
            + claudeModels.map { Choice(id: $0.id, label: $0.label) }
            + (configuredClaudeModel.isEmpty || claudeModels.contains(where: { $0.id == configuredClaudeModel })
                ? [] : [Choice(id: configuredClaudeModel, label: "Custom: \(configuredClaudeModel)")])
        add("summary_claude_code_model", "Claude Code meeting summary model", claudeChoices,
            read: { $0.claudeCodeModel.trimmingCharacters(in: .whitespacesAndNewlines) }) { value in
            self.updateConfig { $0.claudeCodeModel = value }
        }
        textMenu("summary_openrouter_model", "OpenRouter meeting summary model", appState.openRouterSummaryModels.map { .init(id: $0.id, label: $0.label) }, \.openRouterModel)
        add("openrouter_dictation_model", "OpenRouter dictation model", appState.openRouterTranscriptionModels.map { .init(id: $0.id, label: $0.label) },
            read: { $0.openRouterDictationModel }) { self.selectOpenRouterDictationModel($0) }
        textMenu("custom_llm_format", "Custom LLM API format", CustomLLMFormat.allCases.map { .init(id: $0.rawValue, label: $0.label) }, \.customLLMFormat)

        let templates = [Choice(id: MeetingTemplates.autoID, label: MeetingTemplates.auto.title)]
            + builtInMeetingTemplates().map { Choice(id: $0.id, label: $0.title) }
            + customMeetingTemplates().map { Choice(id: $0.id, label: $0.name) }
        add("meeting_template", "Default meeting template", templates, read: { $0.defaultMeetingTemplateID }) {
            self.updateDefaultMeetingTemplate(id: $0)
        }
        let allLocalCleanup = PostProcessorOption.all.map(OnDeviceCleanupModel.gguf)
            + Gemma4LiteRTModel.allCases.map(OnDeviceCleanupModel.gemma4)
        let localQuill = allLocalCleanup.filter {
            switch $0 {
            case .gguf: return false
            case .gemma4(let model): return !model.isCleanupOnly && (availability.map { $0.gemmaIDs.contains(model.rawValue) } ?? Gemma4LiteRTModelStore.isAvailableLocally(model: model))
            }
        }
        add("quill_source", "Quill writing model source", QuilModelSourceOption.all.map { .init(id: $0.id, label: $0.label) },
            read: { QuilModelSourceOption.resolved(for: .resolved($0.quilBackend)).id },
            followUpSelections: [QuilModelSourceOption.localModels.id: "quill_local_model"], unavailable: { value in
                value == QuilModelSourceOption.localModels.id && localQuill.isEmpty ? "Download a Quill model from Models first." : nil
            }) { value in
            guard let source = QuilModelSourceOption.all.first(where: { $0.id == value }) else { return }
            self.updateConfig { config in
                if let backend = source.hostedBackend {
                    config.quilBackend = backend.backend
                    config.quilModel = TranscriptCleanupClient.defaultModel(for: backend)
                } else {
                    // Read the current selection from the inout `config`, not the controller's
                    // stored property: updateConfig holds exclusive access to it while this
                    // closure runs, so touching it here traps with an exclusivity violation.
                    let currentModel = config.quilModel
                    let currentBackend = config.quilBackend
                    if let model = localQuill.first(where: { $0.quilModelID == currentModel && $0.quilBackend.backend == currentBackend }) ?? localQuill.first {
                        config.quilBackend = model.quilBackend.backend
                        config.quilModel = model.quilModelID
                    }
                }
            }
            if self.config.enableQuilMode { _ = self.ensureQuilModelIsAvailable() }
        }
        add("quill_local_model", "Local Quill writing model", localQuill.map { .init(id: $0.quilModelID, label: $0.quilLabel) },
            read: { $0.quilModel }) { value in
            guard let model = localQuill.first(where: { $0.quilModelID == value }) else { return }
            self.updateConfig { $0.quilBackend = model.quilBackend.backend; $0.quilModel = model.quilModelID }
            if self.config.enableQuilMode { _ = self.ensureQuilModelIsAvailable() }
        }
        func thinking(
            _ id: String, _ label: String,
            policy: @escaping (AppConfig) -> ReasoningEffortPolicy?,
            model: @escaping (AppConfig) -> String,
            key: WritableKeyPath<AppConfig, ReasoningEffort?>,
            defaultEffortOverride: @escaping (AppConfig) -> ReasoningEffort? = { _ in nil }
        ) {
            func choices(_ config: AppConfig) -> [ReasoningEffort] {
                policy(config)?.selectableEfforts(for: model(config)) ?? []
            }
            let efforts = choices(config)
            guard !efforts.isEmpty else { return }
            add(id, label, efforts.map { .init(id: $0.rawValue, label: $0.label) },
                read: {
                    policy($0)?.resolvedEffort(
                        for: model($0),
                        preferred: $0[keyPath: key],
                        defaultEffortOverride: defaultEffortOverride($0)
                    )?.rawValue ?? ""
                },
                presentation: .discreteSlider,
                unavailable: { value in
                    choices(self.config).contains(where: { $0.rawValue == value }) ? nil : "This thinking level is unavailable for the selected model."
                }) { value in self.updateConfig { $0[keyPath: key] = ReasoningEffort(rawValue: value) } }
        }
        func settingsPolicy(_ backend: String) -> ReasoningEffortPolicy? {
            switch backend {
            case LLMBackendOption.openAI.backend: return .openAI
            case LLMBackendOption.chatGPT.backend: return .chatGPT
            case LLMBackendOption.ollama.backend: return .ollama
            case LLMBackendOption.lmStudio.backend: return .lmStudio
            default: return nil
            }
        }
        thinking("cua_thinking", "Computer use thinking", policy: { _ in .chatGPT },
            model: ComputerUsePlannerClient.plannerModel(for:), key: \.computerUseReasoningEffort)
        thinking("cleanup_thinking", "Transcript cleanup thinking", policy: { settingsPolicy($0.postProcessorBackend) },
            model: { TranscriptCleanupClient.configuredModel(for: .resolved($0.postProcessorBackend), config: $0) },
            key: \.transcriptCleanupReasoningEffort,
            defaultEffortOverride: {
                [LLMBackendOption.ollama.backend, LLMBackendOption.lmStudio.backend].contains($0.postProcessorBackend) ? .off : nil
            })
        thinking("summary_thinking", "Meeting summary thinking", policy: { settingsPolicy($0.meetingSummaryBackend) },
            model: MeetingTextGenerationClient.model, key: \.meetingSummaryReasoningEffort)
        let summaryLimits = Set(MeetingSummaryOutputPolicy.presets + [config.meetingSummaryMaxOutputTokens].compactMap { $0 }).sorted()
        add("summary_output_limit", "Meeting summary output token limit",
            [Choice(id: "0", label: "No added limit (default)")] + summaryLimits.map {
                Choice(id: String($0), label: "\($0.formatted()) tokens")
            }, read: { String($0.meetingSummaryMaxOutputTokens ?? 0) }, unavailable: { value in
                guard value != "0" else { return nil }
                return [MeetingSummaryBackendOption.chatGPT, .claudeCode].contains(.resolved(self.config.meetingSummaryBackend))
                    ? "ChatGPT and Claude Code manage their own output limits. Select an API backend to set a limit."
                    : nil
            }) { value in
                self.updateConfig { $0.meetingSummaryMaxOutputTokens = MeetingSummaryOutputPolicy.normalizedLimit(Int(value)) }
            }
        for calendar in appState.availableEventKitCalendars {
            add("calendar_" + calendar.id, "Include calendar: " + calendar.sourceTitle + " / " + calendar.title,
                [.init(id: "on", label: "Included"), .init(id: "off", label: "Hidden")],
                read: { $0.disabledCalendarIDs.contains(calendar.id) ? "off" : "on" },
                discovery: .init(id: "calendars", label: "Include or hide calendars")) { value in
                self.updateConfig {
                    var disabled = Set($0.disabledCalendarIDs)
                    if value == "off" { disabled.insert(calendar.id) } else { disabled.remove(calendar.id) }
                    $0.disabledCalendarIDs = disabled.sorted()
                }
                await self.refreshUpcomingCalendarEvents()
            }
        }
        for app in MuesliSettings.meetingDetectionAppOptions {
            add("mute_meeting_detection_" + app.bundleID, "Mute meeting detection for " + app.name,
                [.init(id: "on", label: "Muted"), .init(id: "off", label: "Not muted")],
                read: { $0.mutedMeetingDetectionAppBundleIDs.contains(app.bundleID) ? "on" : "off" }) { value in
                self.updateConfig {
                    var muted = Set($0.mutedMeetingDetectionAppBundleIDs)
                    if value == "on" { muted.insert(app.bundleID) } else { muted.remove(app.bundleID) }
                    $0.mutedMeetingDetectionAppBundleIDs = muted.sorted()
                }
            }
        }
        if config.maraudersMapUnlocked {
            add("marauders_audio", "Meeting countdown audio", SoundController.maraudersMapPresets.map { .init(id: $0.id, label: $0.label) },
                read: { $0.maraudersMapAudioClip }) { value in
                SoundController.stopMaraudersMapClip()
                self.updateConfig { $0.maraudersMapAudioClip = value; $0.maraudersMapCustomAudioPath = nil }
                self.updateMaraudersMapAudioClip()
            }
        }
        return settings
    }
}
