import Foundation
import Observation
import MuesliCore

enum DashboardTab: String, CaseIterable {
    case timeline
    case timeTurner
    case dictations
    case vidshots
    case insights
    case meetings
    case meetingChat
    case dictionary
    case models
    case shortcuts
    case settings
    case about
}

enum ModelFileOperation: Equatable, Sendable {
    case deleting, updating
}

enum InsightsSection: String, CaseIterable, Sendable {
    case streak
    case words
    case pace
    case meetings
}

enum SettingsPane: String, CaseIterable, Identifiable {
    case general
    case dictation
    case meetings
    case appearance
    case experimental

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return "General"
        case .dictation: return "Dictations"
        case .meetings: return "Meetings"
        case .appearance: return "Appearance"
        case .experimental: return "Experimental"
        }
    }
}

enum ModelsCategory: String, CaseIterable, Identifiable {
    case dictation
    case streaming
    case postProcessing
    case quill
    case autoType = "cotypist"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .dictation: return "Dictation"
        case .streaming: return "Meetings"
        case .postProcessing: return "Cleanup"
        case .quill: return "Quill"
        case .autoType: return "AutoType"
        }
    }
}

extension ModelsCategory {
    /// Categories shown in Models: AutoType only in builds that bundle it.
    @MainActor static var visible: [ModelsCategory] {
        allCases.filter { $0 != .autoType || AutoTypeSetup.isAvailable }
    }
}

enum MeetingsNavigationState: Equatable {
    case browser
    case document(Int64)
}

enum MeetingDetailReturnDestination: Equatable {
    case meetings
    case timeline
}

enum HistoryDateFilter: String, CaseIterable, Hashable {
    case all
    case last2Days
    case lastWeek
    case last2Weeks
    case lastMonth
    case last3Months

    var label: String {
        switch self {
        case .all: return "All time"
        case .last2Days: return "Last 2 days"
        case .lastWeek: return "Last week"
        case .last2Weeks: return "Last 2 weeks"
        case .lastMonth: return "Last month"
        case .last3Months: return "Last 3 months"
        }
    }

    func fromDate(relativeTo now: Date = Date(), calendar: Calendar = .current) -> Date? {
        switch self {
        case .all:
            return nil
        case .last2Days:
            return calendar.date(byAdding: .day, value: -2, to: now)
        case .lastWeek:
            return calendar.date(byAdding: .day, value: -7, to: now)
        case .last2Weeks:
            return calendar.date(byAdding: .day, value: -14, to: now)
        case .lastMonth:
            return calendar.date(byAdding: .month, value: -1, to: now)
        case .last3Months:
            return calendar.date(byAdding: .month, value: -3, to: now)
        }
    }
}

enum SparkleUpdateStatus: Equatable {
    case idle
    case checking
    case busy(message: String)
    case available(version: String)
    case downloaded(version: String)
    case installing(version: String)
    case upToDate
    case disabled(message: String)
    case failed(message: String)
}

enum ICloudBridgeState: Equatable {
    case notConfigured
    case checkingICloud
    case syncing
    case active
    case needsICloud
    case needsReconnection
    case needsAccountReplacement
    case error
}

enum ICloudBridgeCompanionDiscoveryState: Equatable {
    case idle
    case waiting
    case timedOut
}

struct ActiveMeetingAudioWarning: Equatable {
    let meetingID: Int64
    let message: String
}

/// Owns the warning shown while a meeting captures audio.
struct ActiveMeetingAudioWarningState: Equatable {
    private(set) var savedWriteFailure: ActiveMeetingAudioWarning?
    private(set) var displayed: ActiveMeetingAudioWarning?

    /// A saved write failure outranks microphone health: a disk failure means
    /// later audio is not being saved, even while the mic recovers.
    mutating func noteWriteFailure(_ warning: ActiveMeetingAudioWarning) {
        savedWriteFailure = warning
        displayed = warning
    }

    mutating func noteHealth(meetingID: Int64, health: MeetingMicHealthSnapshot) {
        if savedWriteFailure?.meetingID != meetingID { savedWriteFailure = nil }
        displayed = savedWriteFailure ?? health.warningMessage.map {
            ActiveMeetingAudioWarning(meetingID: meetingID, message: $0)
        }
    }

    /// A fresh capture may reuse the meeting row (resume). A warning saved for
    /// the previous capture must not return after its successor recovers.
    mutating func beginCapture(meetingID: Int64) {
        savedWriteFailure = nil
        displayed = nil
    }

    mutating func endCapture(meetingID: Int64) {
        if savedWriteFailure?.meetingID == meetingID { savedWriteFailure = nil }
        if displayed?.meetingID == meetingID { displayed = nil }
    }

    mutating func reset() {
        savedWriteFailure = nil
        displayed = nil
    }
}

enum OpenRouterModelCatalogLoadState: Equatable {
    case idle
    case loading
    case loaded
    case failed(String)
}

@MainActor
@Observable
final class AppState {
    var privateMode = ContentPrivacy.shared.isEnabled
    var anonymousAnalyticsDisabled = UserDefaults.standard.bool(forKey: TelemetryPrivacyGate.disabledKey)
    // Dashboard data
    // Also changes when a mutation affects a row outside the first visible page.
    var timelineHistoryRevision: UInt64 = 0
    var timelineRows: [TimelineEntry] = [] {
        didSet { timelineHistoryRevision &+= 1 }
    }
    var dictationRows: [DictationRecord] = []
    var retranscribingHistoryID: Int64?
    var failedDictations: [FailedDictation] = []
    var recoveringDictationID: UUID?
    var meetingRows: [MeetingRecord] = []
    var totalMeetingCount: Int = 0
    var meetingCountsByFolder: [Int64: Int] = [:]
    var directMeetingCountsByFolder: [Int64: Int] = [:]
    var selectedMeetingID: Int64?
    var selectedMeetingRecord: MeetingRecord?
    var folders: [MeetingFolder] = []
    var selectedFolderID: Int64?  // nil = "All Meetings"
    var meetingsNavigationState: MeetingsNavigationState = .browser
    var meetingDetailReturnDestination: MeetingDetailReturnDestination = .meetings
    var meetingNotesFocusRequest = 0
    var isMeetingTemplatesManagerPresented: Bool = false
    var dictationStats: DictationStats = DictationStats(
        totalWords: 0, totalSessions: 0, averageWordsPerSession: 0,
        averageWPM: 0, currentStreakDays: 0, longestStreakDays: 0
    )
    var filteredDictationStats: DictationStats = DictationStats(
        totalWords: 0, totalSessions: 0, averageWordsPerSession: 0,
        averageWPM: 0, currentStreakDays: 0, longestStreakDays: 0
    )
    var meetingStats: MeetingStats = MeetingStats(totalWords: 0, totalMeetings: 0, averageWPM: 0)

    // Config-driven state
    var selectedBackend: BackendOption = .whisper
    var dictationProvider: DictationProvider = .local
    var selectedMeetingTranscriptionBackend: BackendOption = .whisper
    var selectedMeetingSummaryBackend: MeetingSummaryBackendOption = .chatGPT
    var selectedPostProcessorBackend: TranscriptCleanupBackendOption = .local
    var activePostProcessor: PostProcessorOption = PostProcessorOption.defaultOption
    let modelLibrary = ModelLibraryState()
    var settingsModelAvailability = SettingsModelAvailability()
    // Successful scans also reconcile newly mounted Models views when facts are unchanged.
    var settingsModelAvailabilityRevision = 0
    var config: AppConfig = AppConfig()
    var launchAtLoginRegistrationState: LaunchAtLoginRegistrationState = .disabled
    var interactionPermissionSnapshot: InteractionPermissionSnapshot?

    // Live status
    var isMeetingRecording: Bool = false
    var isMeetingRecordingPaused: Bool = false
    var isMeetingStarting: Bool = false
    var meetingStartStatus: String?
    var liveMeetingTranscript: String = ""
    var meetingRetranscriptions: [Int64: MeetingRetranscriptionProgress] = [:]
    var modelFileMutationCount = 0
    /// Model IDs with a delete or update in flight. Their cards stay inert until it settles;
    /// this outlives the Models view so returning to it cannot start a conflicting action.
    var pendingModelFileOperations: [String: ModelFileOperation] = [:]
    /// The last visible failure per model ID, cleared when a new operation starts.
    var modelFileOperationErrors: [String: String] = [:]
    var activeAudioImportCount = 0
    var liveMeetingTranscriptOwnerID: Int64? = nil
    /// Provisional streaming tails for the live transcript view, one per
    /// source; owner-gated by `liveMeetingTranscriptOwnerID` like the transcript.
    var liveMeetingPartialYou: String = ""
    var liveMeetingPartialOthers: String = ""
    var activeMeetingAudioWarning: ActiveMeetingAudioWarning?
    var dictationState: DictationState = .idle
    var isVoiceNoteRecording: Bool = false
    var isChatGPTAuthenticated: Bool = false
    var isOpenRouterAuthenticated: Bool = false
    var isOpenRouterEnvironmentManaged: Bool = false
    var hasStoredOpenRouterCredential: Bool = false
    var openRouterSummaryModels: [SummaryModelPreset] = []
    var openRouterSummaryCatalogState: OpenRouterModelCatalogLoadState = .idle
    var openRouterTranscriptionModels: [SummaryModelPreset] = []
    var openRouterTranscriptionCatalogState: OpenRouterModelCatalogLoadState = .idle
    var upcomingCalendarEvents: [UnifiedCalendarEvent] = []
    var hiddenCalendarEventIDs: Set<String> = []
    /// The existing monitor publishes the time with each accepted EventKit snapshot,
    /// including ticks where the event array compares equal.
    var calendarSnapshotTime = Date()
    var visibleUpcomingCalendarEvents: [UnifiedCalendarEvent] {
        let window = config.upcomingMeetingsWindow
        let now = calendarSnapshotTime
        guard let end = UpcomingMeetingsWindow.endDate(from: now, dayCount: window.dayCount, hourCount: window.hourCount) else { return [] }
        return UnifiedCalendarEvent.filter(upcomingCalendarEvents, disabledCalendarIDs: Set(config.disabledCalendarIDs)).filter {
            !$0.isAllDay && $0.endDate > now && $0.startDate < end && !hiddenCalendarEventIDs.contains($0.id)
                && (!config.calendarMeetingLinksOnly || $0.meetingURL != nil)
        }
    }
    var dictionaryFileOperation: DictionaryFileOperation?
    var dictionaryFileMessage: String?
    var settingsAppleSpeechLanguages: [AppleSpeechLanguageOption] = [.system]
    var availableEventKitCalendars: [AvailableCalendar] = []
    var sparkleUpdateStatus: SparkleUpdateStatus = .idle
    var sparkleLastCheckedAt: Date?
    var iCloudSyncStatus: String?
    var isICloudSyncInProgress: Bool = false
    var isICloudBridgeActivationPending: Bool = false
    var iCloudBridgeCompanionDiscoveryState: ICloudBridgeCompanionDiscoveryState = .idle
    var iCloudBridgeState: ICloudBridgeState = .notConfigured
    var iCloudBridgeMessage: String?
    var iCloudBridgeRemoteDeviceName: String?
    var iCloudBridgeRemoteDevicePlatform: String?
    var iCloudBridgeCompanionDeviceName: String? {
        guard isICloudBridgeCompanionPlatform else { return nil }
        return iCloudBridgeRemoteDeviceName
    }
    var isICloudBridgeCompanionPlatform: Bool {
        guard let platform = iCloudBridgeRemoteDevicePlatform else { return false }
        switch platform.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "ios", "ipados":
            return true
        default:
            return false
        }
    }
    /// Synced history also covers upgrades from versions without a device record.
    var hasMobileOriginHistory = false
    var showsDeviceOriginFilter: Bool {
        iCloudBridgeCompanionDeviceName != nil || hasMobileOriginHistory
    }
    func clearUnavailableDeviceOriginFilters() {
        guard !showsDeviceOriginFilter else { return }
        if timelineOriginFilter != .all { timelineOriginFilter = .all }
        if dictationOriginFilter != .all { dictationOriginFilter = .all }
        if meetingOriginFilter != .all { meetingOriginFilter = .all }
    }
    var iCloudLastSyncSummary: String?
    var iCloudLastSyncedAt: Date?
    var contributionMilestonePrompt: ContributionMilestonePrompt?
    var pendingDiagnosticIncident: DiagnosticIncident?
    var modelPreparationTitle: String?
    var modelPreparationDetail: String?
    var modelPreparationProgress: Double?
    var isModelPreparingAfterDownload: Bool = false
    var modelPreparationIsComplete: Bool = false

    // Dictation pagination & filtering
    var dictationPageSize: Int = 50
    var dictationFromDate: String? = nil
    var dictationToDate: String? = nil
    var dictationOriginFilter: RecordOriginFilter = .all
    var dictationApplicationFilter: DictationTargetApplication?
    var dictationTargetApplications: [DictationTargetApplication] = []
    /// Dictation apps plus apps with AutoType sessions.
    var timelineTargetApplications: [DictationTargetApplication] = []
    var hasMoreDictations: Bool = true
    var meetingOriginFilter: RecordOriginFilter = .all

    // Timeline pagination, filtering, and session navigation state
    var timelinePageSize: Int = 50
    var timelineFromDate: String? = nil
    var timelineToDate: String? = nil
    var timelineOriginFilter: RecordOriginFilter = .all
    var timelineApplicationFilter: DictationTargetApplication?
    var timelineDateFilter: HistoryDateFilter = .all
    var hasMoreTimelineEntries: Bool = true
    var timelineScrollAnchor: String?

    // Search
    var globalSearchPresented = false
    var searchQuery: String = ""
    var searchResultDictations: [DictationRecord] = []
    var searchResultMeetings: [MeetingRecord] = []
    var focusSearchField: Bool = false
    var isSearchActive: Bool { !searchQuery.isEmpty }

    // Navigation
    var timeTurnerDay = Date() {
        didSet {
            if timeTurnerDay != oldValue { timeTurnerSelectedRecap = nil }
        }
    }
    var timeTurnerSelectedRecap: TimeTurnerRecapSelection?
    enum TimeTurnerSection { case history, recap, todos }
    var timeTurnerSection: TimeTurnerSection = .history
    var timeTurnerShowsRecap: Bool {
        get { timeTurnerSection == .recap }
        set { timeTurnerSection = newValue ? .recap : .history }
    }
    var timeTurnerFocusedTodo: String?
    func openTimeTurnerTodo(_ id: String? = nil) {
        timeTurnerFocusedTodo = id
        timeTurnerSection = .todos
        selectedTab = .timeTurner
        timeTurnerNavigationID = UUID()
    }
    var timeTurnerSelectedCapture: VisualMemoryItem?
    // Explicit source navigation must reset the explorer's local scrub position,
    // even when it is already mounted or the same result is opened again.
    var timeTurnerNavigationID = UUID()

    func openTimeTurnerCapture(_ capture: VisualMemoryItem) {
        timeTurnerDay = capture.capturedAt
        timeTurnerSelectedCapture = capture
        timeTurnerSelectedRecap = nil
        timeTurnerShowsRecap = false
        timeTurnerNavigationID = UUID()
        selectedTab = .timeTurner
    }

    func openTimeTurnerRecap(_ recap: SavedTimeTurnerRecap, calendar: Calendar = .current) {
        openTimeTurnerRecap(selection: TimeTurnerRecapSelection(recap), calendar: calendar)
    }

    func openTimeTurnerRecap(selection: TimeTurnerRecapSelection, calendar: Calendar = .current) {
        timeTurnerDay = selection.browsingDay(in: calendar)
        timeTurnerSelectedRecap = selection
        timeTurnerShowsRecap = true
        timeTurnerNavigationID = UUID()
        selectedTab = .timeTurner
    }

    var selectedTab: DashboardTab = .timeline
    var selectedVidshotID: String?
    var vidshotDetailReturnsToTimeline = false
    var meetingSourceReturnsToTimeTurner = false
    var meetingChatDocumentTarget: MeetingChatDocumentTarget?
    var insightsReturnTab: DashboardTab = .timeline
    var insightsBackLabel: String {
        insightsReturnTab == .dictations ? "Back to Dictations" : "Back to Timeline"
    }
    var insightsInitialSection: InsightsSection = .words
    var shortcutResetRevision = 0
    var requestedShortcutAssignment: ShortcutAssignment?
    var selectedSettingsPane: SettingsPane = .general
    var requestsMCPSettings = false
    var requestsPermissionsSettings = false
    var requestsTimeTurnerSetup = false
    var requestsTimeTurnerPermissionSetup = false
    var selectedModelsCategory: ModelsCategory = .dictation
    var credentialStorageError: String?
    var pendingFeatureTourInvitation: FeatureTour?
    var activeFeatureTour: FeatureTour?
    var featureTourStepIndex: Int = 0

    // Computed
    var selectedMeeting: MeetingRecord? {
        guard let id = selectedMeetingID else { return nil }
        if let row = meetingRows.first(where: { $0.id == id }) {
            return row
        }
        guard selectedMeetingRecord?.id == id else { return nil }
        return selectedMeetingRecord
    }
}
