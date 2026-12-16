import Foundation

@MainActor
struct MuesliSetting {
    enum Presentation: Equatable { case automatic, discreteSlider }
    struct Choice: Codable, Equatable {
        let id: String
        let label: String
    }
    struct Snapshot: Codable {
        let id: String
        let label: String
        let current: String
        let choices: [Choice]
        let unavailable: [String: String]
        var shortcutCombination: ShortcutAssignment.CombinationRules? = nil
        var followUpSelections: [String: String]? = nil
        var activation: String? = nil
    }
    struct Discovery: Codable, Hashable { let id: String; let label: String }
    var discovery: Discovery { publicDiscovery ?? Discovery(id: id, label: label) }
    var publicDiscovery: Discovery? = nil
    let id: String
    let label: String
    let choices: [Choice]
    let read: (AppConfig) -> String
    let unavailable: (String) -> String?
    let apply: (String) async throws -> Void
    /// Manifest-backed settings verify their own durable value outside the UI actor.
    var readPersisted: (() async throws -> String)? = nil
    var presentation: Presentation = .automatic
    var shortcutAssignment: ShortcutAssignment? = nil
    // Source choices that require an explicit model choice in a voice command.
    var followUpSelections: [String: String] = [:]
    // Declared with the UI definition; never expose these choices to voice tools.
    var voiceRestriction: String? = nil
    var requestPermission: (() -> Void)? = nil
    var voiceUnavailable: (String) -> String? = { _ in nil }
    var activation: MuesliSettingActivation? = nil
    /// Local policy, never a model-supplied approval flag.
    var deletionConfirmation: (AppConfig, String) -> String? = { _, _ in nil }
    /// A manual UI may prepare a missing shortcut instead of applying an unavailable choice.
    /// The executor still rejects that choice until the prerequisite is supplied.
    var shortcutCapturePreparation: (String) -> ShortcutAssignment? = { _ in nil }

    func choice(for value: String) -> Choice? {
        if let choice = choices.first(where: { $0.id == value }) { return choice }
        guard let hotkey = shortcutAssignment?.hotkey(for: value) else { return nil }
        return Choice(id: value, label: hotkey.label)
    }

    func availability(_ value: String, source: MuesliSettings.ApplySource = .voice) -> String? {
        if let reason = unavailable(value) ?? (source != .manualUI ? voiceUnavailable(value) : nil) {
            return reason
        }
        if source == .cli, let activation, activation.unavailable(value) != nil {
            return "Activate a compatible " + activation.label + " transcription model before changing " + label + "."
        }
        return source == .voice ? activation?.unavailable(value) : nil
    }

    func snapshot(config: AppConfig, source: MuesliSettings.ApplySource = .voice) -> Snapshot {
        Snapshot(id: id, label: label, current: read(config), choices: choices,
                 unavailable: Dictionary(uniqueKeysWithValues: choices.compactMap { choice in
                     availability(choice.id, source: source).map { (choice.id, $0) }
                 }), shortcutCombination: shortcutAssignment?.combinationRules, followUpSelections: followUpSelections.isEmpty ? nil : followUpSelections,
                 activation: activation.map { "If inactive or incompatible, selecting a choice asks where to activate \($0.label), or whether to save the preference for later. Do not reject it solely for missing activation." })
    }
}


@MainActor
enum MuesliSettings {
    enum ApplySource { case voice, manualUI, confirmedPreference, cli }
    struct Selection: Codable {
        let setting: String
        let value: String
    }
    enum Failure: LocalizedError {
        case rejected(String)
        case confirmationRequired(String)
        var errorDescription: String? {
            switch self { case .rejected(let message), .confirmationRequired(let message): return message }
        }
    }
    static func apply(
        _ selection: Selection,
        settings: [MuesliSetting],
        snapshots: [MuesliSetting.Snapshot],
        source: ApplySource = .voice,
        config: () -> AppConfig,
        persistedConfig: () async throws -> AppConfig,
        confirmDeletion: ((String) async throws -> Bool)? = nil
    ) async throws -> String {
        try Task.checkCancellation()
        guard let setting = settings.first(where: { $0.id == selection.setting }) else {
            throw Failure.rejected("That setting or option is unavailable. Nothing was changed.")
        }
        if source != .manualUI, let reason = setting.voiceRestriction { throw Failure.rejected(reason) }
        guard let choice = setting.choice(for: selection.value),
              let snapshot = snapshots.first(where: { $0.id == setting.id }) else {
            throw Failure.rejected("That setting or option is unavailable. Nothing was changed.")
        }
        guard setting.read(config()) == snapshot.current else {
            throw Failure.rejected("\(setting.label) changed while processing your command. Please try again.")
        }
        if let reason = setting.availability(choice.id, source: source) { throw Failure.rejected(reason) }
        if let warning = setting.deletionConfirmation(config(), choice.id) {
            guard let confirmDeletion else { throw Failure.confirmationRequired(warning) }
            guard try await confirmDeletion(warning) else { throw CancellationError() }
            try Task.checkCancellation()
            // Approval belongs to this exact old/new value pair, not a later edit.
            guard setting.read(config()) == snapshot.current else {
                throw Failure.rejected("\(setting.label) changed while you were confirming. Please try again.")
            }
            if let reason = setting.availability(choice.id, source: source) { throw Failure.rejected(reason) }
        }
        func savedValue() async throws -> String {
            if let readPersisted = setting.readPersisted { return try await readPersisted() }
            return setting.read(try await persistedConfig())
        }
        // Once the setter commits, finish readback even if Stop arrives.
        do {
            try await setting.apply(choice.id)
        } catch is CancellationError {
            // Async post-save work can observe Stop after the setting is durable.
            // Report the verified change instead of falsely claiming it was cancelled.
            guard setting.read(config()) == choice.id,
                  (try? await savedValue()) == choice.id else {
                throw CancellationError()
            }
        }
        guard setting.read(config()) == choice.id else {
            throw Failure.rejected("Could not change \(setting.label). Check its requirements in Settings.")
        }
        // ConfigStore.save historically logs write errors. Read the file back so
        // a disk failure or a setter refusing a change cannot produce green Done.
        do {
            guard try await savedValue() == choice.id, setting.read(config()) == choice.id else {
                throw Failure.rejected("Save verification failed.")
            }
        } catch {
            throw Failure.rejected("\(setting.label) changed in this session, but its saved value could not be verified. Check Settings before restarting.")
        }
        return "\(setting.label): \(choice.label)"
    }

}
