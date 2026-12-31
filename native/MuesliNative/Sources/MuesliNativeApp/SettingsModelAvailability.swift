import Foundation
import MuesliCore

/// Disk-backed facts for presentation. Mutation paths still validate the live files.
struct SettingsModelAvailability: Equatable, Sendable {
    var backendIDs: Set<String> = []
    var downloadedTinyASRPackIDs: Set<String> = []
    var postProcessorIDs: Set<String> = []
    /// Installed build of each Muesli-published cleanup model, keyed by option id.
    var postProcessorReleases: [String: CleanupModelRelease] = [:]
    /// Installed build of each Muesli-published dictation model, keyed by BackendOption.model.
    var dictationReleases: [String: DictationModelRelease] = [:]
    var liveCaptionIDs: Set<String> = []
    var gemmaIDs: Set<String> = []
    var claudeCodeAvailable = false
    var autoTypeAvailable = false
    var autoTypeModelIDs: Set<String> = []
    var localPlannerIDs: Set<String> = []

    func contains(_ option: BackendOption) -> Bool {
        if option == .tinyASR && !downloadedTinyASRPackIDs.isEmpty {
            return true
        }
        return backendIDs.contains(option.backend + ":" + option.model)
    }

    static func scan(claudeCodePath: String) -> Self {
        let releases = PostProcessorOption.all.reduce(into: [String: CleanupModelRelease]()) { result, option in
            result[option.id] = option.installedRelease
        }
        let dictationReleases = DictationModelSlot.supported.reduce(into: [String: DictationModelRelease]()) { result, slot in
            result[slot.id] = DictationModelInstallation.installedRelease(
                for: slot,
                in: slot.liveDirectory(),
                includeLegacyMLX: true
            )
        }
        let tinyASRPackIDs = TinyASRBackend.installedPackIDs()
        return Self(
            backendIDs: Set(BackendOption.all.filter(\.isDownloaded).map { $0.backend + ":" + $0.model }),
            downloadedTinyASRPackIDs: tinyASRPackIDs,
            postProcessorIDs: Set(PostProcessorOption.downloaded.map(\.id)),
            postProcessorReleases: releases,
            dictationReleases: dictationReleases,
            liveCaptionIDs: Set(MeetingLiveCaptionBackend.allCases.filter(\.isDownloaded).map(\.rawValue)),
            gemmaIDs: Set(Gemma4LiteRTModel.allCases.filter { Gemma4LiteRTModelStore.isAvailableLocally(model: $0) }.map(\.rawValue)),
            claudeCodeAvailable: ClaudeCodeSummarizer.executableURL(configuredPath: claudeCodePath) != nil,
            autoTypeAvailable: FileManager.default.fileExists(atPath: AutoTypeSetup.embeddedInputMethodURL.path),
            autoTypeModelIDs: Set(AutoTypeModel.allCases.filter(\.isDownloaded).map(\.rawValue)),
            localPlannerIDs: Set(ComputerUseLocalPlanner.models.filter(\.available).map(\.id))
        )
    }
}

/// Owned by the Settings surface, so closure-backed definitions cannot retain the
/// controller through a controller-owned cache. Live readback stays in each definition.
@MainActor
final class SettingsPresentationCatalog {
    private var config: AppConfig?
    private var availability: SettingsModelAvailability?
    private var quietAppIDs: [String] = []
    private var calendarKey: [[String]] = []
    private var modelChoices: [[String]] = []
    private var speechLanguages: [AppleSpeechLanguageOption] = []
    private var inputDevices: [[String]] = []
    private var summaryBackend: MeetingSummaryBackendOption?
    private var definitions: [MuesliSetting] = []
    private(set) var rebuildCount = 0

    func definitions(
        for controller: MuesliController,
        inputDevices explicitInputDevices: [AudioInputDeviceInfo]? = nil
    ) -> [MuesliSetting] {
        let state = controller.appState
        let currentQuietAppIDs = AutoTypeQuietApps.chosen + AutoTypeQuietApps.running(excluding: []).map(\.bundleID)
        let calendars = state.availableEventKitCalendars.map { [$0.id, $0.sourceTitle, $0.title] }
        let choices = [state.openRouterSummaryModels, state.openRouterTranscriptionModels]
            .map { $0.flatMap { [$0.id, $0.label] } }
        let currentInputDevices = explicitInputDevices?.map { [$0.uid, $0.name] } ?? []
        if config != state.config || availability != state.settingsModelAvailability
            || calendarKey != calendars || quietAppIDs != currentQuietAppIDs
            || summaryBackend != state.selectedMeetingSummaryBackend
            || modelChoices != choices || speechLanguages != state.settingsAppleSpeechLanguages
            || inputDevices != currentInputDevices {
            modelChoices = choices
            speechLanguages = state.settingsAppleSpeechLanguages
            inputDevices = currentInputDevices
            config = state.config
            availability = state.settingsModelAvailability
            calendarKey = calendars
            quietAppIDs = currentQuietAppIDs
            summaryBackend = state.selectedMeetingSummaryBackend
            definitions = controller.settingsDefinitions(availability: state.settingsModelAvailability)
            rebuildCount += 1
        }
        return definitions
    }
}
