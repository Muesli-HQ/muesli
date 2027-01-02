import AppKit
import UniformTypeIdentifiers

@MainActor
extension MuesliController {
    func updateDictationFormatting(bundleID: String, _ mutate: (inout DictationAppFormatting) -> Void) {
        updateConfig { config in
            if let index = config.dictationAppFormattingRules.firstIndex(where: { $0.bundleID == bundleID }) {
                mutate(&config.dictationAppFormattingRules[index].formatting)
                config.dictationAppFormattingRules[index].templateID = nil
                if config.dictationAppFormattingRules[index].formatting == .unchanged {
                    config.dictationAppFormattingRules.remove(at: index)
                }
                return
            }
            let modeIndex = config.dictationModes.firstIndex(where: { $0.singleApp?.bundleID == bundleID })
                ?? config.dictationModes.firstIndex(where: { $0.apps.contains(where: { $0.bundleID == bundleID }) })
            guard let modeIndex else { return }
            mutate(&config.dictationModes[modeIndex].formatting)
            config.dictationModes[modeIndex].formattingTemplateID = nil
        }
    }

    func applyDictationFormattingTemplate(bundleID: String, templateID: String) {
        guard let template = (DictationFormattingTemplate.builtIns + config.dictationFormattingTemplates)
            .first(where: { $0.id == templateID }) else { return }
        updateConfig { config in
            if let index = config.dictationAppFormattingRules.firstIndex(where: { $0.bundleID == bundleID }) {
                if template.formatting == .unchanged {
                    config.dictationAppFormattingRules.remove(at: index)
                } else {
                    config.dictationAppFormattingRules[index].formatting = template.formatting
                    config.dictationAppFormattingRules[index].templateID = template.id
                }
                return
            }
            let modeIndex = config.dictationModes.firstIndex(where: { $0.singleApp?.bundleID == bundleID })
                ?? config.dictationModes.firstIndex(where: { $0.apps.contains(where: { $0.bundleID == bundleID }) })
            guard let modeIndex else { return }
            config.dictationModes[modeIndex].formatting = template.formatting
            config.dictationModes[modeIndex].formattingTemplateID = template.formatting == .unchanged ? nil : template.id
        }
    }

    func saveDictationFormattingTemplate(name: String, from rule: DictationAppFormattingRule) async throws {
        try await withSettingsMutation {
            let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { throw MuesliSettings.Failure.rejected("Give this template a name.") }
            let templates = DictationFormattingTemplate.builtIns + config.dictationFormattingTemplates
            guard !templates.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
                throw MuesliSettings.Failure.rejected("A template with that name already exists.")
            }
            guard rule.formatting != .unchanged,
                  let source = config.dictationAppFormattingRules.first(where: { $0.bundleID == rule.bundleID }),
                  source.formatting == rule.formatting else {
                throw MuesliSettings.Failure.rejected("This app's formatting changed. Close this window and try again.")
            }
            let template = DictationFormattingTemplate(id: "saved_" + UUID().uuidString, name: name, formatting: rule.formatting)
            updateConfig {
                $0.dictationFormattingTemplates.append(template)
                if let index = $0.dictationAppFormattingRules.firstIndex(where: { $0.bundleID == rule.bundleID }) {
                    $0.dictationAppFormattingRules[index].templateID = template.id
                }
            }
            do {
                let saved = try await savedCLIConfig()
                guard saved.dictationFormattingTemplates.contains(template), config.dictationFormattingTemplates.contains(template) else {
                    throw MuesliSettings.Failure.rejected("The template could not be saved. Check your settings before restarting.")
                }
            } catch {
                // A later edit may already have removed this template or selected another one.
                updateConfig { config in
                    config.dictationFormattingTemplates.removeAll { $0.id == template.id }
                    let remaining = DictationFormattingTemplate.builtIns + config.dictationFormattingTemplates
                    let previousID = remaining.first { $0.id == source.templateID }?.id
                    for index in config.dictationAppFormattingRules.indices {
                        let rule = config.dictationAppFormattingRules[index]
                        guard rule.templateID == template.id else { continue }
                        config.dictationAppFormattingRules[index].templateID = rule.bundleID == source.bundleID ? previousID : nil
                    }
                }
                throw error
            }
            ProductAnalytics.event(.workflow, .completed, outcome: .success, fields: [.feature: .formatting])
        }
    }

    func removeDictationFormattingTemplate(id: String) {
        updateConfig {
            $0.dictationFormattingTemplates.removeAll { $0.id == id }
            for index in $0.dictationAppFormattingRules.indices where $0.dictationAppFormattingRules[index].templateID == id {
                $0.dictationAppFormattingRules[index].templateID = nil
            }
            for index in $0.dictationModes.indices where $0.dictationModes[index].formattingTemplateID == id {
                $0.dictationModes[index].formattingTemplateID = nil
            }
        }
    }

    func addDictationFormattingApp(bundleID: String, name: String) {
        guard !bundleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !config.dictationAppFormattingRules.contains(where: { $0.bundleID == bundleID }) else { return }
        updateConfig {
            $0.dictationAppFormattingRules.append(.init(bundleID: bundleID, appName: name))
            $0.dictationFormattingSetupDismissed = true
        }
    }

    func removeDictationFormattingApp(bundleID: String) {
        updateConfig { config in
            config.dictationAppFormattingRules.removeAll { $0.bundleID == bundleID }
            for index in config.dictationModes.indices.reversed() {
                config.dictationModes[index].apps.removeAll { $0.bundleID == bundleID }
                if config.dictationModes[index].apps.isEmpty && config.dictationModes[index].websites.isEmpty {
                    config.dictationModes.remove(at: index)
                }
            }
        }
    }

    func chooseDictationFormattingApp(onChoose: @escaping (String, String) -> Void) {
        DictationAppPickerPresenter.shared.present(onChoose: onChoose)
    }

    func dismissDictationFormattingSetup() {
        updateConfig { $0.dictationFormattingSetupDismissed = true }
    }

    func openDictationFormattingSettings() {
        NewFeatureDiscovery.shared.markUsed(.appFormatting)
        dismissDictationFormattingSetup()
        appState.selectedSettingsPane = .dictation
        openSettingsTab()
    }
}

@MainActor
protocol DictationAppPickerWindow: AnyObject {
    var hasAttachedSheet: Bool { get }
    func focusPickerWindow()
}

@MainActor
protocol DictationAppPickerPanel: AnyObject {
    var selectedURL: URL? { get }
    var parentPickerWindow: (any DictationAppPickerWindow)? { get }
    func focusPickerPanel()
    func presentAsSheet(
        on window: any DictationAppPickerWindow,
        completion: @escaping (NSApplication.ModalResponse) -> Void
    )
    func presentStandalone(completion: @escaping (NSApplication.ModalResponse) -> Void)
}

extension NSWindow: DictationAppPickerWindow {
    var hasAttachedSheet: Bool { attachedSheet != nil }
    func focusPickerWindow() { makeKeyAndOrderFront(nil) }
}

extension NSOpenPanel: DictationAppPickerPanel {
    var selectedURL: URL? { url }
    var parentPickerWindow: (any DictationAppPickerWindow)? { sheetParent }
    func focusPickerPanel() { makeKeyAndOrderFront(nil) }
    func presentAsSheet(
        on window: any DictationAppPickerWindow,
        completion: @escaping (NSApplication.ModalResponse) -> Void
    ) {
        guard let nsWindow = window as? NSWindow else {
            presentStandalone(completion: completion)
            return
        }
        nsWindow.makeKeyAndOrderFront(nil)
        beginSheetModal(for: nsWindow, completionHandler: completion)
    }
    func presentStandalone(completion: @escaping (NSApplication.ModalResponse) -> Void) {
        begin(completionHandler: completion)
        makeKeyAndOrderFront(nil)
    }
}

/// Presents a single app-picker panel for Dictation Profiles / App Formatting,
/// attaching it as a sheet to the active window when available and refocusing
/// the open panel instead of spawning duplicates on repeated clicks.
@MainActor
final class DictationAppPickerPresenter {
    static let shared = DictationAppPickerPresenter()

    private let makePanel: () -> any DictationAppPickerPanel
    private let activateApp: () -> Void
    private let resolveHostWindow: () -> (any DictationAppPickerWindow)?
    private let extractApp: (URL) -> (bundleID: String, name: String)?

    private var activePanel: (any DictationAppPickerPanel)?
    private var pendingOnChoose: ((String, String) -> Void)?

    init(
        makePanel: @escaping () -> any DictationAppPickerPanel = {
            let panel = NSOpenPanel()
            panel.title = "Choose an app"
            panel.prompt = "Add App"
            panel.directoryURL = URL(fileURLWithPath: "/Applications")
            panel.allowedContentTypes = [.applicationBundle]
            panel.allowsMultipleSelection = false
            panel.canChooseDirectories = false
            return panel
        },
        activateApp: @escaping () -> Void = { NSApp.activate() },
        resolveHostWindow: @escaping () -> (any DictationAppPickerWindow)? = {
            NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first { $0.isVisible && !($0 is NSPanel) }
        },
        extractApp: @escaping (URL) -> (bundleID: String, name: String)? = { url in
            guard let bundleID = Bundle(url: url)?.bundleIdentifier else { return nil }
            let name = (FileManager.default.displayName(atPath: url.path) as NSString).deletingPathExtension
            return (bundleID, name)
        }
    ) {
        self.makePanel = makePanel
        self.activateApp = activateApp
        self.resolveHostWindow = resolveHostWindow
        self.extractApp = extractApp
    }

    func present(onChoose: @escaping (String, String) -> Void) {
        activateApp()
        if let existing = activePanel {
            pendingOnChoose = onChoose
            existing.parentPickerWindow?.focusPickerWindow()
            existing.focusPickerPanel()
            return
        }
        let panel = makePanel()
        activePanel = panel
        pendingOnChoose = onChoose
        let completion: (NSApplication.ModalResponse) -> Void = { [weak self, weak panel] response in
            MainActor.assumeIsolated {
                guard let self else { return }
                let callback = self.pendingOnChoose
                self.activePanel = nil
                self.pendingOnChoose = nil
                guard response == .OK,
                      let panel,
                      let url = panel.selectedURL,
                      let app = self.extractApp(url) else { return }
                callback?(app.bundleID, app.name)
            }
        }
        if let host = resolveHostWindow(), !host.hasAttachedSheet {
            panel.presentAsSheet(on: host, completion: completion)
        } else {
            panel.presentStandalone(completion: completion)
        }
    }
}
