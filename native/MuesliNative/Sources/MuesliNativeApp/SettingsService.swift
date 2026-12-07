import EventKit
import Foundation
import MuesliCore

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

    func handleSettingsRequest(_ request: SettingsServiceRequest) async throws -> Data {
        guard request.version == 1, !isShuttingDown else {
            throw MuesliSettings.Failure.rejected("Settings service unavailable. Check the app and CLI versions.")
        }
        let protected = request.id.flatMap(NativeProviderSetting.init(rawValue:))
        if let protected, request.action != .get && request.action != .open && request.action != .list {
            throw MuesliSettings.Failure.rejected(protected.editInstruction)
        }
        let encoder = JSONEncoder()
        if request.action == .open {
            let target = cliInteractiveSettings.first { $0.id == request.id }
            if let id = request.id {
                guard let pane = target?.pane ?? SettingsPane(rawValue: id == "dictations" ? "dictation" : id) else {
                    throw MuesliSettings.Failure.rejected("Expected a Settings pane or an interactive setting ID.")
                }
                appState.selectedSettingsPane = pane
                if id == "permissions" { appState.requestsPermissionsSettings = true }
                if id == "mcp_connections" { appState.requestsMCPSettings = true }
            }
            openSettingsTab()
            guard config.hasCompletedOnboarding, appState.selectedTab == .settings else {
                throw MuesliSettings.Failure.rejected("Complete onboarding in the app to open Settings.")
            }
            var opened = ["pane": appState.selectedSettingsPane.rawValue]
            opened["location"] = target?.location
            return try encoder.encode(opened)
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
            guard !isShuttingDown else { throw CancellationError() }
        }
        let definitions = settingsDefinitions(availability: request.action == .set ? nil : appState.settingsModelAvailability,
            manualRecordingMinutes: request.id == "dictation_audio_threshold_minutes" ? request.value.flatMap(Int.init) : nil)
        let fields = cliSettingsFields() + cliInteractiveSettings.compactMap(\.field)
        if request.action == .list {
            let finite = definitions.map { setting in
                let manual = NativeProviderSetting(rawValue: setting.id)?.editInstruction ?? setting.voiceRestriction
                let input = setting.shortcutAssignment == nil ? "choice" : "shortcut"
                return CLISettingInfo(id: setting.id, label: setting.label, input: manual == nil ? input : "interactive",
                                      manual: manual)
            }
            return try encoder.encode((finite + fields.map(\.info) + cliSettingCollections).sorted { $0.id < $1.id })
        }
        guard let id = request.id else { throw MuesliSettings.Failure.rejected("Specify a setting ID.") }
        if cliSettingCollections.contains(where: { $0.id == id }) {
            return try await handleSettingsCollection(request, id: id)
        }
        guard request.action == .get || request.action == .set else {
            throw MuesliSettings.Failure.rejected("Use settings add or remove with a collection ID.")
        }
        if let field = fields.first(where: { $0.info.id == id }) {
            if request.action == .set {
                guard let value = request.value, value.utf8.count <= SettingsServiceRequest.maxInputBytes else {
                    throw MuesliSettings.Failure.rejected("Supply a value of at most 64 KiB.")
                }
                if let manual = field.info.manual { throw MuesliSettings.Failure.rejected(manual) }
                try field.write(value)
            }
            return try encoder.encode(field.description())
        }
        guard let setting = definitions.first(where: { $0.id == id }) else {
            throw MuesliSettings.Failure.rejected("Unknown setting. Run settings list in this app lane.")
        }
        let snapshot = setting.snapshot(config: config, source: .cli)
        if request.action == .set {
            guard let value = request.value else { throw MuesliSettings.Failure.rejected("Supply an option ID.") }
            do {
                _ = try await MuesliSettings.apply(.init(setting: id, value: value), settings: [setting],
                    snapshots: [snapshot], source: .cli, config: { self.config }, persistedConfig: { try self.savedCLIConfig() },
                    confirmDeletion: request.confirmDeletion ? { _ in true } : nil)
            } catch MuesliSettings.Failure.confirmationRequired(let warning) {
                throw MuesliSettings.Failure.rejected(warning + " Repeat with --confirm-deletion to allow this change.")
            }
        }
        struct Detail: Encodable {
            let id: String
            let label: String
            let current: String
            let choices: [MuesliSetting.Choice]
            let unavailable: [String: String]
            let shortcutCombination: ShortcutAssignment.CombinationRules?
            let manual: String?
        }
        let updated = request.action == .set ? setting.snapshot(config: config, source: .cli) : snapshot
        return try encoder.encode(Detail(id: id, label: setting.label, current: updated.current, choices: updated.choices,
                                         unavailable: updated.unavailable, shortcutCombination: updated.shortcutCombination,
                                         manual: protected?.editInstruction ?? setting.voiceRestriction))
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
    let write: (String) throws -> Void

    func description() -> [String: String] {
        var detail = ["id": info.id, "label": info.label, "input": info.input, "current": current()]
        detail["manual"] = info.manual
        return detail
    }
}
