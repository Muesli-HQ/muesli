import AppKit
import MuesliCore

@MainActor
extension MuesliController {
    var cliSettingCollections: [CLISettingInfo] {
        var collections = [
            CLISettingInfo(id: "formatting_apps", label: "Dictation app formatting rules", input: "collection"),
            CLISettingInfo(id: "formatting_templates", label: "Dictation formatting templates", input: "collection")
        ]
        if appState.settingsModelAvailability.autoTypeAvailable {
            collections.append(.init(id: "quiet_apps", label: "Apps where AutoType stays quiet", input: "collection"))
        }
        return collections
    }

    func handleSettingsCollection(_ request: SettingsServiceRequest, id: String) async throws -> Data {
        typealias Failure = MuesliSettings.Failure
        let encoder = JSONEncoder()
        func contents(_ config: AppConfig) throws -> Data {
            switch id {
            case "formatting_apps": return try encoder.encode(config.dictationAppFormattingRules)
            case "formatting_templates": return try encoder.encode(DictationFormattingTemplate.builtIns + config.dictationFormattingTemplates)
            case "quiet_apps": return try encoder.encode(config.autoTypeDisabledApps.sorted())
            default: throw Failure.rejected("Unknown Settings collection.")
            }
        }
        encoder.outputFormatting = [.sortedKeys]
        if request.action == .get { return try contents(config) }
        let adding = request.action == .add
        guard adding || request.action == .remove, let item = request.value, !item.isEmpty,
              request.sourceApp == nil || (adding && id == "formatting_templates") else {
            throw Failure.rejected("Use settings add or remove with one item. Use --from-app when saving a template.")
        }
        func installedApp() throws -> URL {
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: item),
                  Bundle(url: url)?.bundleIdentifier == item else {
                throw Failure.rejected("Supply an installed application’s bundle ID.")
            }
            return url
        }
        switch id {
        case "formatting_apps":
            if adding {
                let url = try installedApp()
                addDictationFormattingApp(bundleID: item, name: url.deletingPathExtension().lastPathComponent)
            } else {
                removeDictationFormattingApp(bundleID: item)
            }
        case "formatting_templates":
            if adding {
                guard let source = request.sourceApp,
                      let rule = config.dictationAppFormattingRules.first(where: { $0.bundleID == source }) else {
                    throw Failure.rejected("Use --from-app with an existing app formatting rule.")
                }
                try saveDictationFormattingTemplate(name: item, from: rule)
            } else {
                guard config.dictationFormattingTemplates.contains(where: { $0.id == item }) else {
                    throw Failure.rejected("Specify a saved template ID from settings get formatting_templates.")
                }
                removeDictationFormattingTemplate(id: item)
            }
        case "quiet_apps":
            if adding { _ = try installedApp() }
            if config.autoTypeDisabledApps.contains(item) != adding {
                let append = adding && !AutoTypeQuietApps.chosen.contains(item)
                if append { AutoTypeQuietApps.chosen.append(item) }
                defer { if append { AutoTypeQuietApps.chosen.removeAll { $0 == item } } }
                _ = try await handleSettingsRequest(.init(.set, id: AutoTypeQuietApps.settingID(item), value: adding ? "on" : "off"))
            }
        default: throw Failure.rejected("Unknown Settings collection.")
        }
        let result = try contents(config)
        guard try contents(savedCLIConfig()) == result else { throw Failure.rejected("Could not verify the saved collection.") }
        return result
    }
}
