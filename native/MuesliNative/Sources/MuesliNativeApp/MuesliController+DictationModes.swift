import AppKit
import Foundation

@MainActor
extension MuesliController {
    /// Merges legacy app formatting rules with app triggers defined in `dictationModes`
    /// for CLI and Finite Settings parity, deduplicating by `bundleID` with legacy rules winning.
    static func cliFormattingRules(from config: AppConfig) -> [DictationAppFormattingRule] {
        var rules = config.dictationAppFormattingRules
        var seen = Set(rules.map(\.bundleID))
        for mode in config.dictationModes {
            for app in mode.apps where seen.insert(app.bundleID).inserted {
                rules.append(DictationAppFormattingRule(
                    bundleID: app.bundleID,
                    appName: app.appName,
                    formatting: mode.formatting,
                    templateID: mode.formattingTemplateID
                ))
            }
        }
        return rules
    }

    /// One-time upgrade from legacy App Formatting rules into per-app Dictation Profiles.
    func migrateLegacyFormattingRulesToModesIfNeeded() {
        guard !config.dictationAppFormattingRules.isEmpty else { return }
        let existingBundleIDs = Set(config.dictationModes.flatMap { $0.apps.map(\.bundleID) })
        let migrated = DictationModeResolver.migrateLegacyRules(
            config.dictationAppFormattingRules,
            templates: config.dictationFormattingTemplates
        ).filter { mode in
            guard let bundleID = mode.singleApp?.bundleID else { return false }
            return !existingBundleIDs.contains(bundleID)
        }
        updateConfig {
            if !migrated.isEmpty {
                $0.dictationModes.append(contentsOf: migrated)
            }
            $0.dictationAppFormattingRules = []
        }
    }

    @discardableResult
    func addOrRevealDictationAppProfile(
        bundleID: String,
        appName: String,
        suggestLowercaseChat: Bool = false
    ) -> DictationMode {
        let trimmedID = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        if let existing = config.dictationModes.first(where: { $0.singleApp?.bundleID == trimmedID }) {
            if !config.dictationFormattingSetupDismissed {
                updateConfig { $0.dictationFormattingSetupDismissed = true }
            }
            return existing
        }
        let profile = DictationMode(
            name: appName,
            isEnabled: true,
            apps: [DictationModeAppTrigger(bundleID: trimmedID, appName: appName)],
            websites: [],
            cleanup: .inherit,
            cleanupPromptPresetID: nil,
            formatting: suggestLowercaseChat ? .lowercaseChat : .unchanged,
            formattingTemplateID: suggestLowercaseChat ? "lowercase_chat" : nil
        )
        updateConfig {
            $0.dictationModes.append(profile)
            $0.dictationFormattingSetupDismissed = true
        }
        return profile
    }

    @discardableResult
    func addOrRevealDictationWebsiteProfile(rawPattern: String) -> (mode: DictationMode?, error: String?) {
        guard let normalized = DictationModeWebsiteMatcher.normalizePattern(rawPattern) else {
            return (nil, "Enter a domain or http/https URL without wildcards.")
        }
        if let existing = config.dictationModes.first(where: { $0.singleWebsite?.pattern == normalized }) {
            if !config.dictationFormattingSetupDismissed {
                updateConfig { $0.dictationFormattingSetupDismissed = true }
            }
            return (existing, nil)
        }
        let profile = DictationMode(
            name: normalized,
            isEnabled: true,
            apps: [],
            websites: [DictationModeWebsiteTrigger(pattern: normalized)],
            cleanup: .inherit,
            cleanupPromptPresetID: nil,
            formatting: .unchanged,
            formattingTemplateID: nil
        )
        updateConfig {
            $0.dictationModes.append(profile)
            $0.dictationFormattingSetupDismissed = true
        }
        return (profile, nil)
    }

    func updateDictationMode(id: String, _ mutate: (inout DictationMode) -> Void) {
        updateConfig { config in
            guard let index = config.dictationModes.firstIndex(where: { $0.id == id }) else { return }
            mutate(&config.dictationModes[index])
        }
    }

    func removeDictationMode(id: String) {
        updateConfig { $0.dictationModes.removeAll { $0.id == id } }
    }

    func removeAppFromDictationMode(modeID: String, bundleID: String) {
        updateConfig { config in
            guard let index = config.dictationModes.firstIndex(where: { $0.id == modeID }) else { return }
            config.dictationModes[index].apps.removeAll { $0.bundleID == bundleID }
            if config.dictationModes[index].apps.isEmpty && config.dictationModes[index].websites.isEmpty {
                config.dictationModes.remove(at: index)
            }
        }
    }

    func removeWebsiteFromDictationMode(modeID: String, pattern: String) {
        updateConfig { config in
            guard let index = config.dictationModes.firstIndex(where: { $0.id == modeID }) else { return }
            config.dictationModes[index].websites.removeAll { $0.pattern == pattern }
            if config.dictationModes[index].apps.isEmpty && config.dictationModes[index].websites.isEmpty {
                config.dictationModes.remove(at: index)
            }
        }
    }

    func applyFormattingTemplateToDictationMode(modeID: String, templateID: String) {
        guard let template = (DictationFormattingTemplate.builtIns + config.dictationFormattingTemplates)
            .first(where: { $0.id == templateID }) else { return }
        updateDictationMode(id: modeID) { mode in
            mode.formatting = template.formatting
            mode.formattingTemplateID = template.formatting == .unchanged ? nil : template.id
        }
    }

    func saveDictationFormattingTemplate(name: String, from mode: DictationMode) async throws {
        try await withSettingsMutation {
            let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedName.isEmpty else {
                throw MuesliSettings.Failure.rejected("Give this template a name.")
            }
            let templates = DictationFormattingTemplate.builtIns + config.dictationFormattingTemplates
            guard !templates.contains(where: { $0.name.caseInsensitiveCompare(trimmedName) == .orderedSame }) else {
                throw MuesliSettings.Failure.rejected("A template with that name already exists.")
            }
            guard mode.formatting != .unchanged,
                  let source = config.dictationModes.first(where: { $0.id == mode.id }),
                  source.formatting == mode.formatting else {
                throw MuesliSettings.Failure.rejected("This profile's formatting changed. Close this window and try again.")
            }
            let template = DictationFormattingTemplate(
                id: "saved_" + UUID().uuidString,
                name: trimmedName,
                formatting: mode.formatting
            )
            updateConfig {
                $0.dictationFormattingTemplates.append(template)
                if let index = $0.dictationModes.firstIndex(where: { $0.id == mode.id }) {
                    $0.dictationModes[index].formattingTemplateID = template.id
                }
            }
            do {
                let saved = try await savedCLIConfig()
                guard saved.dictationFormattingTemplates.contains(template),
                      config.dictationFormattingTemplates.contains(template) else {
                    throw MuesliSettings.Failure.rejected("The template could not be saved. Check your settings before restarting.")
                }
            } catch {
                updateConfig { config in
                    config.dictationFormattingTemplates.removeAll { $0.id == template.id }
                    let remaining = DictationFormattingTemplate.builtIns + config.dictationFormattingTemplates
                    let previousID = remaining.first { $0.id == source.formattingTemplateID }?.id
                    for index in config.dictationModes.indices where config.dictationModes[index].formattingTemplateID == template.id {
                        config.dictationModes[index].formattingTemplateID = config.dictationModes[index].id == source.id ? previousID : nil
                    }
                }
                throw error
            }
            ProductAnalytics.event(.workflow, .completed, outcome: .success, fields: [.feature: .formatting])
        }
    }

    func dictationModeCleanupAvailability(
        availability: SettingsModelAvailability? = nil
    ) -> DictationModeCleanupAvailability {
        if let availability {
            return DictationModeCleanupAvailability.resolve(
                dictationProvider: appState.dictationProvider,
                transcriptionBackend: appState.selectedBackend,
                cleanupBackend: appState.selectedPostProcessorBackend,
                config: appState.config,
                availability: availability,
                isChatGPTAuthenticated: appState.isChatGPTAuthenticated,
                isOpenRouterAuthenticated: appState.isOpenRouterAuthenticated
            )
        }
        if selectedDictationProvider == .local && selectedBackend.isMuesliProASR {
            return .builtInASR
        }
        if selectedPostProcessorBackend.isOnDevice {
            return resolveOnDeviceCleanupTargetForEnablement() != nil ? .ready : .needsLocalModelDownload
        }
        let ready = TranscriptCleanupClient.hasRequiredSettings(
            for: selectedPostProcessorBackend,
            config: config,
            isChatGPTAuthenticated: chatGPTAuth.isAuthenticated
        )
        return ready ? .ready : .needsHostedSetup(providerLabel: selectedPostProcessorBackend.label)
    }

    func setDictationModeCleanup(modeID: String, enabled: Bool) throws {
        guard config.dictationModes.contains(where: { $0.id == modeID }) else {
            throw MuesliSettings.Failure.rejected("This dictation profile was removed.")
        }
        let isBuiltInASR = selectedDictationProvider == .local && selectedBackend.isMuesliProASR
        let globalOn = isBuiltInASR || config.enablePostProcessor
        if enabled {
            if isBuiltInASR {
                // Built-in cleanup is always available for Muesli Pro ASR.
            } else if selectedPostProcessorBackend.isOnDevice {
                guard let resolved = resolveOnDeviceCleanupTargetForEnablement() else {
                    throw MuesliSettings.Failure.rejected("Download a compatible cleanup model in Models first.")
                }
                applyResolvedOnDeviceCleanupTarget(resolved)
            } else {
                guard TranscriptCleanupClient.hasRequiredSettings(
                    for: selectedPostProcessorBackend,
                    config: config,
                    isChatGPTAuthenticated: chatGPTAuth.isAuthenticated
                ) else {
                    throw MuesliSettings.Failure.rejected("Finish setting up \(selectedPostProcessorBackend.label) in Dictation Cleanup first.")
                }
            }
            updateDictationMode(id: modeID) { $0.cleanup = globalOn ? .inherit : .enabled }
        } else {
            updateDictationMode(id: modeID) { $0.cleanup = globalOn ? .disabled : .inherit }
        }
    }
}
