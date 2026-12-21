import EventKit
import Foundation
import MuesliCore

/// Carries the off-main file discovery through the existing synchronous setters.
@MainActor
final class SettingsMutationContext {
    @TaskLocal static var current: SettingsMutationContext?
    static var active: SettingsMutationContext? {
        guard let current, current.isActive else { return nil }
        return current
    }

    var modelAvailability: SettingsModelAvailability?
    var isActive = true
}

@MainActor
extension MuesliController {
    func startSettingsService() {
        guard settingsSocketServer == nil else { return }
        settingsSocketServer = startBundledCLIService(socketName: SettingsServiceRequest.socketName) { [weak self] object in
            do {
                let data = try JSONSerialization.data(withJSONObject: object)
                let request = try JSONDecoder().decode(SettingsServiceRequest.self, from: data)
                guard let self else { throw CancellationError() }
                let result = try await self.handleSettingsRequest(request)
                return ["result": try JSONSerialization.jsonObject(with: result)]
            } catch {
                return ["error": error.localizedDescription]
            }
        }
    }

    func handleSettingsRequest(_ request: SettingsServiceRequest, fromMeetingChat: Bool = false) async throws -> Data {
        guard request.version == 1, !isShuttingDown else {
            throw MuesliSettings.Failure.rejected("Settings service unavailable. Check the app and CLI versions.")
        }
        try Task.checkCancellation()
        if fromMeetingChat {
            guard [.list, .get, .set].contains(request.action), !request.confirmDeletion else {
                throw MuesliSettings.Failure.rejected("This operation requires the CLI or native Settings.")
            }
        }
        let protected = request.id.flatMap(NativeProviderSetting.init(rawValue:))
        if let protected, request.action != .get && request.action != .open && request.action != .list {
            throw MuesliSettings.Failure.rejected(fromMeetingChat ? "Edit provider credentials and connections in native Settings." : protected.editInstruction)
        }
        switch request.action {
        case .set, .add, .remove, .reset:
            return try await withSettingsMutation {
                try await self.performSettingsRequest(request, fromMeetingChat: fromMeetingChat, protected: protected)
            }
        default:
            return try await performSettingsRequest(request, fromMeetingChat: fromMeetingChat, protected: protected)
        }
    }

    private func performSettingsRequest(_ request: SettingsServiceRequest, fromMeetingChat: Bool,
                                        protected: NativeProviderSetting?) async throws -> Data {
        let encoder = JSONEncoder()
        if request.action == .open {
            let target = cliInteractiveSettings.first { $0.id == request.id }
            let tab: DashboardTab
            switch request.id {
            case "shortcuts":
                tab = .shortcuts
            case "recap_schedule":
                tab = .timeTurner
                appState.timeTurnerSection = .recap
            case "meeting_templates":
                tab = .meetings
            default:
                tab = .settings
                if let id = request.id {
                    guard let pane = target?.pane ?? SettingsPane(rawValue: id == "dictations" ? "dictation" : id) else {
                        throw MuesliSettings.Failure.rejected("Expected a Settings pane, shortcuts, or an interactive setting ID. See settings open --help.")
                    }
                    appState.selectedSettingsPane = pane
                    if id == "permissions" { appState.requestsPermissionsSettings = true }
                    if id == "mcp_connections" { appState.requestsMCPSettings = true }
                }
            }
            openHistoryWindow(tab: tab)
            guard config.hasCompletedOnboarding, appState.selectedTab == tab else {
                throw MuesliSettings.Failure.rejected("Complete onboarding in the app first.")
            }
            if request.id == "meeting_templates" { showMeetingTemplatesManager() }
            var opened = ["pane": tab == .settings ? appState.selectedSettingsPane.rawValue : tab.rawValue]
            opened["location"] = request.id == "recap_schedule" ? "Recap → Daily recap settings" : target?.location
            return try encoder.encode(opened)
        }
        if request.action == .reset {
            if request.id == "marauders_map", config.maraudersMapUnlocked {
                SoundController.stopMaraudersMapClip()
                resetMaraudersMap()
                let saved = try await savedCLIConfig()
                guard !saved.maraudersMapUnlocked, saved.maraudersMapCustomAudioPath == nil,
                      saved.maraudersMapAudioClip == AppConfig().maraudersMapAudioClip else {
                    throw MuesliSettings.Failure.rejected("Could not verify the saved meeting countdown defaults.")
                }
                return try encoder.encode(["reset": "marauders_map"])
            }
            guard request.id == "shortcuts" else {
                throw MuesliSettings.Failure.rejected("Unknown reset target. Use shortcuts or an available reset ID from settings list.")
            }
            guard canBeginShortcutCapture else {
                throw MuesliSettings.Failure.rejected("Finish the active recording, command, or shortcut capture before resetting shortcuts.")
            }
            resetShortcutDefaults()
            guard try await savedCLIConfig().hasDefaultShortcuts, config.hasDefaultShortcuts else {
                throw MuesliSettings.Failure.rejected("Could not verify the saved shortcut defaults.")
            }
            return try encoder.encode(["reset": "shortcuts"])
        }
        if hasStarted {
            let id = request.id ?? ""
            if request.action == .list || id == "meeting_microphone" || id == "dictation_microphone" {
                _ = await refreshDictationInputDevices()
            }
            if (request.action == .list || id.hasPrefix("calendar_")),
               EKEventStore.authorizationStatus(for: .event) == .fullAccess {
                await refreshAvailableEventKitCalendars()
            }
        }
        if request.action == .get || request.action == .set {
            await prepareOpenRouterSettingsChoices(for: request.id)
        }
        guard !isShuttingDown else { throw CancellationError() }
        try Task.checkCancellation()
        let fields = cliSettingsFields() + cliInteractiveSettings.compactMap(\.field)
        func editInstruction(for setting: MuesliSetting) -> String? {
            if let protected = NativeProviderSetting(rawValue: setting.id) { return protected.editInstruction }
            return setting.voiceRestriction.map { $0 + " Run muesli-cli settings open " + setting.id + "." }
        }

        func inputType(for setting: MuesliSetting) -> String {
            if editInstruction(for: setting) != nil { return "interactive" }
            if setting.id == "dictation_audio_threshold_minutes" { return "integer >= 1 (minutes)" }
            return setting.shortcutAssignment == nil ? "choice" : "shortcut"
        }

        // Chat sees public choices and explicitly supported typed inputs. Keep private
        // collection names, prompt contents, local paths and connection details off the wire.
        func catalog(_ availability: SettingsModelAvailability) -> [MuesliSetting] {
            settingsDefinitions(availability: availability, manualRecordingMinutes:
                request.id == "dictation_audio_threshold_minutes" ? request.value.flatMap(Int.init) : nil
            ).filter { !fromMeetingChat || $0.publicDiscovery == nil }
        }
        let chatRestricted = ["private_mode", "meeting_hook", "auto_export_meetings"]
        func chatCanUse(_ setting: MuesliSetting) -> Bool {
            setting.voiceRestriction == nil && !chatRestricted.contains(setting.id)
                && NativeProviderSetting(rawValue: setting.id) == nil
        }
        if request.action == .list {
            let finite = catalog(appState.settingsModelAvailability).map { setting in
                if fromMeetingChat, !chatCanUse(setting) {
                    return CLISettingInfo(id: setting.id, label: setting.label, input: "interactive", manual: "Use native Settings.")
                }
                return CLISettingInfo(id: setting.id, label: setting.label, input: inputType(for: setting),
                               manual: editInstruction(for: setting))
            }
            let all = fromMeetingChat
                ? finite + fields.filter { $0.availableInChat || NativeProviderSetting(rawValue: $0.info.id) != nil }.map(\.info)
                : finite + fields.map(\.info) + cliSettingCollections
            let query = request.filter?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let matches = all.filter { query.isEmpty || $0.id.localizedCaseInsensitiveContains(query)
                || $0.label.localizedCaseInsensitiveContains(query) }
            let sorted = matches.sorted { $0.id < $1.id }
            if fromMeetingChat {
                struct Matches: Encodable { let settings: [CLISettingInfo]; let total: Int }
                return try encoder.encode(Matches(settings: Array(sorted.prefix(20)), total: sorted.count))
            }
            return try encoder.encode(sorted)
        }
        guard let id = request.id else { throw MuesliSettings.Failure.rejected("Specify a setting ID.") }
        if fromMeetingChat, let protected, request.action == .get {
            switch protected {
            case .openAIKey, .openRouterKey, .anthropicKey, .geminiKey, .customKey:
                break // The service only reports configured/unset for these credential fields.
            default: throw MuesliSettings.Failure.rejected("Inspect this connection in native Settings.")
            }
        }
        if !fromMeetingChat, cliSettingCollections.contains(where: { $0.id == id }) {
            return try await handleSettingsCollection(request, id: id)
        }
        guard request.action == .get || request.action == .set else {
            throw MuesliSettings.Failure.rejected("Use settings add or remove with a collection ID.")
        }
        if let field = fields.first(where: { $0.info.id == id }) {
            if fromMeetingChat, !field.availableInChat, protected == nil {
                throw MuesliSettings.Failure.rejected("Inspect or change this setting in native Settings.")
            }
            if request.action == .set {
                guard let value = request.value, value.utf8.count <= SettingsServiceRequest.maxInputBytes else {
                    throw MuesliSettings.Failure.rejected("Supply a value of at most 64 KiB.")
                }
                if let manual = field.info.manual { throw MuesliSettings.Failure.rejected(manual) }
                try await field.write(value)
            }
            return try encoder.encode(field.description())
        }
        var availability = appState.settingsModelAvailability
        if request.action == .set {
            let scan = settingsAvailabilityScan
            var path: String
            repeat {
                path = config.claudeCodeExecutablePath
                availability = await Task.detached(priority: .userInitiated) { [path] in scan(path) }.value
                try Task.checkCancellation()
                guard !isShuttingDown else { throw CancellationError() }
            } while path != config.claudeCodeExecutablePath
        }
        guard let setting = catalog(availability).first(where: { $0.id == id }) else {
            throw MuesliSettings.Failure.rejected("Unknown setting. Run settings list in this app lane.")
        }
        if fromMeetingChat, !chatCanUse(setting) {
            throw MuesliSettings.Failure.rejected("Inspect or change this setting in native Settings.")
        }
        let snapshot = setting.snapshot(config: config, source: .cli)
        if request.action == .set {
            guard let value = request.value else { throw MuesliSettings.Failure.rejected("Supply an option ID.") }
            SettingsMutationContext.active?.modelAvailability = availability
            do {
                _ = try await MuesliSettings.apply(.init(setting: id, value: value), settings: [setting],
                    snapshots: [snapshot], source: .cli, config: { self.config }, persistedConfig: { try await self.savedCLIConfig() },
                    confirmDeletion: request.confirmDeletion ? { _ in true } : nil)
            } catch MuesliSettings.Failure.confirmationRequired(let warning) {
                if fromMeetingChat { throw MuesliSettings.Failure.rejected(warning + " Confirm this change in native Settings.") }
                throw MuesliSettings.Failure.rejected(warning + " Repeat with --confirm-deletion to allow this change.")
            }
        }
        struct Detail: Encodable {
            let id: String
            let label: String
            let current: String
            let input: String
            let choices: [MuesliSetting.Choice]
            let unavailable: [String: String]
            let shortcutCombination: ShortcutAssignment.CombinationRules?
            let manual: String?
        }
        let updated = request.action == .set ? setting.snapshot(config: config, source: .cli) : snapshot
        if fromMeetingChat, request.action == .set {
            return try encoder.encode(["id": id, "current": updated.current])
        }
        return try encoder.encode(Detail(id: id, label: setting.label, current: updated.current, input: inputType(for: setting), choices: updated.choices,
                                         unavailable: updated.unavailable, shortcutCombination: updated.shortcutCombination,
                                         manual: editInstruction(for: setting)))
    }
}

struct CLISettingInfo: Encodable {
    let id: String
    let label: String
    let input: String
    var manual: String?
}

@MainActor
struct CLISettingsField {
    let info: CLISettingInfo
    let current: () -> String
    let write: (String) async throws -> Void
    var availableInChat = false

    func description() -> [String: String] {
        var detail = ["id": info.id, "label": info.label, "input": info.input, "current": current()]
        detail["manual"] = info.manual
        return detail
    }
}
