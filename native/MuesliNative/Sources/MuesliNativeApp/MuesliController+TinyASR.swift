import Foundation

@MainActor
extension MuesliController {
    func selectTinyASRPack(_ pack: TinyASRPack) {
        updateConfig {
            if $0.tinyASRPack != pack.id {
                $0.tinyASRPack = pack.id
            }
            if $0.tinyASRLanguage != TinyASRPackCatalog.autoLanguageCode,
               !pack.languageCodes.contains($0.tinyASRLanguage) {
                $0.tinyASRLanguage = TinyASRPackCatalog.autoLanguageCode
            }
        }
        refreshSettingsModelAvailability(force: true)
    }

    /// Validates the target model setting before committing `tinyasr_pack`, so a rejected
    /// meeting activation never silently mutates the active dictation pack.
    func activateTinyASR(pack: TinyASRPack, forMeetings: Bool) async {
        let modelValue = BackendOption.tinyASR.backend + ":" + BackendOption.tinyASR.model
        let targetSettingID = forMeetings
            ? "meeting_model"
            : (selectedDictationProvider == .local ? "dictation_model" : "dictation_fallback_model")

        if let targetDefinition = settingsDefinitions(availability: appState.settingsModelAvailability).first(where: { $0.id == targetSettingID }),
           targetDefinition.snapshot(config: config, source: .manualUI).unavailable[modelValue] != nil {
            _ = await applySettingFromUI(targetSettingID, value: modelValue)
            return
        }

        guard await applySettingFromUI("tinyasr_pack", value: pack.id) else {
            return
        }
        _ = await applySettingFromUI(targetSettingID, value: modelValue)
    }
}
