import FluidAudio
import ApplicationServices
import CoreAudio
import Foundation
import MuesliCore
import os

/// A persistent audio write failure the meeting owner should surface once.
struct MeetingRecordingWriteFailure {
    let source: String
    let underlyingError: Error

    var userMessage: String {
        let label: String
        switch source {
        case "mic": label = "Microphone audio"
        case "system": label = "System audio"
        default: label = "Meeting audio"
        }
        return "\(label) could not be written to disk (it may be full). Recording may be incomplete."
    }
}

final class MeetingChunkCollector {
    private struct PendingTask {
        let id: UUID
        let task: Task<[SpeechSegment], Never>
    }

    private struct State {
        // Only in-flight tasks live here. Completed tasks are retired into
        // completedSegments so Task objects and their captured state don't
        // accumulate for the full meeting duration.
        var pendingTasks: [PendingTask] = []
        var completedSegments: [SpeechSegment] = []
        var isClosed = false
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    /// Register a transcription task. Returns the retire ID to pass to retire(id:segments:)
    /// once the task completes.
    func add(_ task: Task<[SpeechSegment], Never>, id: UUID = UUID()) -> (registered: Bool, retireID: UUID) {
        let registered = lock.withLock { state in
            guard !state.isClosed else { return false }
            state.pendingTasks.append(PendingTask(id: id, task: task))
            return true
        }
        return (registered, id)
    }

    /// Move a completed task's result into the collector and drop the Task reference.
    /// Must be called from the watcher Task after awaiting the transcription task's value.
    func retire(id: UUID, segments: [SpeechSegment]) -> Bool {
        lock.withLock { state in
            guard !state.isClosed else { return false }
            state.completedSegments.append(contentsOf: segments)
            state.pendingTasks.removeAll { $0.id == id }
            return true
        }
    }

    func closeAndDrainSortedSegments() async -> [SpeechSegment] {
        let (tasksToAwait, alreadyCompleted) = lock.withLock { state in
            state.isClosed = true
            let tasks = state.pendingTasks.map { $0.task }
            let completed = state.completedSegments
            state.pendingTasks.removeAll()
            state.completedSegments.removeAll()
            return (tasks, completed)
        }

        var segments = alreadyCompleted
        for task in tasksToAwait {
            segments.append(contentsOf: await task.value)
        }

        return segments.sorted { lhs, rhs in
            if lhs.start == rhs.start {
                return lhs.text < rhs.text
            }
            return lhs.start < rhs.start
        }
    }

    func waitUntilRetired() async {
        while true {
            let tasks = lock.withLock { $0.pendingTasks.map(\.task) }
            guard !tasks.isEmpty else { return }
            for task in tasks {
                _ = await task.value
            }
            await Task.yield()
        }
    }

    func cancelAll() {
        let tasksToCancel = lock.withLock { state in
            state.isClosed = true
            let tasks = state.pendingTasks.map { $0.task }
            state.pendingTasks.removeAll()
            state.completedSegments.removeAll()
            return tasks
        }
        tasksToCancel.forEach { $0.cancel() }
    }
}

struct ScreenContextConsentState: Equatable, Sendable {
    var enabled: Bool
    var generation: UInt64

    static func isCapturedConsentValid(
        capturedGeneration: UInt64?,
        currentState: ScreenContextConsentState
    ) -> Bool {
        guard let capturedGeneration else { return false }
        return currentState.enabled && currentState.generation == capturedGeneration
    }
}

struct MeetingSessionResult {
    let title: String
    let originalTitle: String
    let calendarEventID: String?
    let startTime: Date
    let endTime: Date
    let durationSeconds: Double
    let rawTranscript: String
    let formattedNotes: String
    let retainedRecordingURL: URL?
    let retainedRecordingError: Error?
    let systemRecordingURL: URL?
    let templateSnapshot: MeetingTemplateSnapshot
    var visualContext: String? = nil
    var screenContextConsentGeneration: UInt64? = nil
    var usedScreenContextInSummary: Bool = false
    var summaryScreenContextConsentGeneration: UInt64? = nil
    var unattributedRawTranscript: String? = nil
    var systemAudioCaptureStatus: AnalyticsValue? = nil
    var speakerAttributions: [MeetingSpeakerAttribution] = []
    var discoveredParticipants: [SpeakerRosterCandidate] = []
    var summaryFailureMessage: String? = nil
    /// Display name of the ASR model that produced `rawTranscript`.
    var transcriptionModelName: String? = nil
}

extension MeetingSessionResult {
    /// Returns a copy with transcript, notes, and optional timing overrides.
    /// Used by the resume-recording flow to persist the merged transcript while
    /// keeping the original meeting date and accumulating only recorded duration.
    func overriding(
        startTime newStartTime: Date? = nil,
        durationSeconds newDurationSeconds: Double? = nil,
        rawTranscript: String,
        formattedNotes: String,
        visualContext newVisualContext: String? = nil,
        replaceVisualContext: Bool = false,
        screenContextConsentGeneration newScreenContextConsentGeneration: UInt64? = nil,
        replaceScreenContextConsentGeneration: Bool = false,
        usedScreenContextInSummary newUsedScreenContextInSummary: Bool? = nil,
        summaryScreenContextConsentGeneration newSummaryConsentGeneration: UInt64? = nil,
        replaceSummaryConsentGeneration: Bool = false,
        unattributedRawTranscript newUnattributedRawTranscript: String? = nil,
        speakerAttributions newSpeakerAttributions: [MeetingSpeakerAttribution]? = nil,
        discoveredParticipants newDiscoveredParticipants: [SpeakerRosterCandidate]? = nil,
        summaryFailureMessage newSummaryFailureMessage: String? = nil,
        replaceSummaryFailureMessage: Bool = false,
        transcriptionModelName newTranscriptionModelName: String? = nil,
        replaceTranscriptionModelName: Bool = false
    ) -> MeetingSessionResult {
        let resolvedStart = newStartTime ?? startTime
        let resolvedDuration = newDurationSeconds ?? durationSeconds
        let resolvedVisualContext: String? = replaceVisualContext
            ? newVisualContext
            : (newVisualContext ?? visualContext)
        let resolvedConsentGeneration: UInt64? = replaceScreenContextConsentGeneration
            ? newScreenContextConsentGeneration
            : (newScreenContextConsentGeneration ?? screenContextConsentGeneration)
        let resolvedSummaryConsentGeneration: UInt64? = replaceSummaryConsentGeneration
            ? newSummaryConsentGeneration
            : (newSummaryConsentGeneration ?? summaryScreenContextConsentGeneration)
        let resolvedSummaryFailureMessage: String? = replaceSummaryFailureMessage
            ? newSummaryFailureMessage
            : (newSummaryFailureMessage ?? summaryFailureMessage)
        return MeetingSessionResult(
            title: title,
            originalTitle: originalTitle,
            calendarEventID: calendarEventID,
            startTime: resolvedStart,
            endTime: endTime,
            durationSeconds: resolvedDuration,
            rawTranscript: rawTranscript,
            formattedNotes: formattedNotes,
            retainedRecordingURL: retainedRecordingURL,
            retainedRecordingError: retainedRecordingError,
            systemRecordingURL: systemRecordingURL,
            templateSnapshot: templateSnapshot,
            visualContext: resolvedVisualContext,
            screenContextConsentGeneration: resolvedConsentGeneration,
            usedScreenContextInSummary: newUsedScreenContextInSummary ?? usedScreenContextInSummary,
            summaryScreenContextConsentGeneration: resolvedSummaryConsentGeneration,
            unattributedRawTranscript: newUnattributedRawTranscript ?? unattributedRawTranscript,
            systemAudioCaptureStatus: systemAudioCaptureStatus,
            speakerAttributions: newSpeakerAttributions ?? speakerAttributions,
            discoveredParticipants: newDiscoveredParticipants ?? discoveredParticipants,
            summaryFailureMessage: resolvedSummaryFailureMessage,
            transcriptionModelName: replaceTranscriptionModelName
                ? newTranscriptionModelName
                : (newTranscriptionModelName ?? transcriptionModelName)
        )
    }
}

enum MeetingProcessingStage {
    case stoppingCapture
    case transcribingAudio
    case diarizingSpeakers
    case cleaningAudio
    case generatingTitle
    case summarizingNotes

    var allowsDictation: Bool {
        switch self {
        case .stoppingCapture, .transcribingAudio, .diarizingSpeakers, .cleaningAudio:
            false
        case .generatingTitle, .summarizingNotes:
            true
        }
    }
}

private enum MeetingTranscriptRecoveryResult {
    case none
    case append([SpeechSegment])
    case replace([SpeechSegment])
}

final class MeetingSession {
    private static let logger = Logger(subsystem: "com.muesli.native", category: "MeetingSession")
    /// Temp directory of the whole-meeting mic track; swept at launch after a crash.
    /// Scoped to the app identity: dev lanes and production share `$TMPDIR`, and one
    /// app's launch sweep must not delete another app's track mid-meeting.
    static let micDiarizationDirectoryName =
        "muesli-meeting-mic-diarization-\(Bundle.main.bundleIdentifier ?? "unknown")"

    private let title: String
    private let calendarEventID: String?
    private let backendLock = OSAllocatedUnfairLock(initialState: BackendOption.whisper)
    private let runtime: RuntimePaths
    private let config: AppConfig

    var tinyASRPack: TinyASRPack { config.resolvedTinyASRPack }
    private let templateSnapshot: MeetingTemplateSnapshot
    private let transcriptionCoordinator: TranscriptionCoordinator
    private let systemAudioRecorder: SystemAudioCapturing
    private let captureLifecycle: MeetingCaptureLifecycle
    private let discardCleanup = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
    /// One-shot: a repeated start must not reset timing, recorders or AEC of the
    /// running pipeline (mic turns would restart at zero against the diarization track).
    private let startClaimed = OSAllocatedUnfairLock(initialState: false)
    var capturePhase: MeetingCapturePhase { captureLifecycle.phase }
    func beginStoppingCapture() { captureLifecycle.requestStop() }
    private let neuralAec: MeetingNeuralAec
    private let microphoneExclusions = MeetingMicrophoneExclusions()
    private let microphoneClock: () -> Int64

    func beginMicrophoneExclusion(at frame: Int64? = nil) -> UUID {
        microphoneExclusions.begin(at: frame ?? microphoneClock())
    }

    func endMicrophoneExclusion(_ token: UUID, at frame: Int64? = nil) {
        microphoneExclusions.end(token, at: frame ?? microphoneClock())
    }
    private let inputObservationQueue = DispatchQueue(label: "com.muesli.meeting-input-controls")
    private let inputMuted = OSAllocatedUnfairLock<Bool?>(initialState: nil)
    private let inputObserver: CoreAudioMicrophoneActivityObserver

    /// Route-aware mic recorder with real-time 16 kHz mono PCM access.
    private var meetingMicRecorder: MeetingMicRecording
    private var rawMicChunkRecorder: PCMChunkRecorder?
    /// Whole-meeting cleaned mic track for in-room speaker diarization. Fed by
    /// the same funnel as the mic chunks, so its timeline matches mic segments.
    private var micDiarizationRecorder: PCMChunkRecorder?
    /// Why the opt-in mic track was never recorded, for diagnostics.
    private var micDiarizationSetupError: Error?
    let screenRecordingSessionID = UUID()
    private var screenMicSpans = MeetingVideoAudioSpans()
    private var screenAudioSink: (@Sendable ([Int16], Bool, Int64) -> Void)?
    func flushScreenRecordingAudio() {
        chunkRotationQueue.sync { appendFlushedStreamingMicOnQueue() }
    }
    func setScreenAudioSink(_ sink: @escaping @Sendable ([Int16], Bool, Int64) -> Void) {
        chunkRotationQueue.sync { screenAudioSink = sink }
    }

    private var retainedRecordingWriter: MeetingRecordingWriter?
    private var retainedRecordingWriterError: Error?
    private let retainedRecordingDestination: URL?
    private let retainedRecordingRecoveryReference: MeetingRecordingRecoveryReference?
    /// VAD controller for speech-boundary chunk rotation
    private var vadController: StreamingVadController?
    private var systemVadController: StreamingVadController?
    private let micChunkCollector = MeetingChunkCollector()
    private let systemChunkCollector = MeetingChunkCollector()
    private let micChunkHealthTracker = MeetingTranscriptChunkHealthTracker()
    private let systemChunkHealthTracker = MeetingTranscriptChunkHealthTracker()
    private let recordingWriteFailureReported = OSAllocatedUnfairLock(initialState: false)
    private let systemStreamingCoverageIsComplete = OSAllocatedUnfairLock(initialState: true)
    private let micHealthTracker = MeetingMicHealthTracker()
    private let micRecoveryCoordinator = MeetingMicRecoveryCoordinator()
    private let systemAudioWatchdog = MeetingSystemAudioWatchdog()
    private let chunkRotationQueue = DispatchQueue(label: "MuesliNative.MeetingSession.chunkRotation")
    private var chunkTimingTracker = MeetingChunkTimingTracker()
    private var systemChunkTimingTracker = MeetingChunkTimingTracker()
    private var systemChunkRecorder: PCMChunkRecorder?
    var onProgress: ((MeetingProcessingStage) -> Void)?
    var onCaptureQuiesced: (() -> Void)? {
        get { captureLifecycle.onQuiesced }
        set { captureLifecycle.onQuiesced = newValue ?? {} }
    }
    var onCaptureShutdownTimedOut: (() -> Void)?
    var onMicHealthChanged: ((MeetingMicHealthSnapshot) -> Void)?
    var onMicRouteHandoff: ((MeetingMicHandoffOutcome) -> Void)?
    var activeMicrophoneInputDeviceID: AudioObjectID? { meetingMicRecorder.activeInputDeviceID }
    /// Episode-level mic-health events: one degraded/recovered pair per actual
    /// degradation episode, or a single unrecovered event if the meeting ends
    /// while degraded. Feed telemetry here; keep per-snapshot UI updates on
    /// onMicHealthChanged.
    var onMicHealthEpisode: ((MeetingMicHealthEpisodeEvent) -> Void)?
    /// Fired at most once per meeting when confirmed degradation is classified
    /// as user-muted input (no recovery episode is opened in that case).
    var onMicHealthUserMuted: (() -> Void)?
    /// Fires when sustained mic speech occurs with zero non-zero system audio (true),
    /// and clears immediately (false) once non-zero system audio arrives.
    var onSystemAudioSilenceWarningChanged: ((Bool) -> Void)?
    private let systemAudioSilenceMonitor = MeetingSystemAudioSilenceMonitor()

    @discardableResult
    func reconnectSystemAudio() -> Bool {
        systemAudioRecorder.rebuildForHealthRecovery(reason: "user_requested")
    }
    /// Episode-level system-audio (tap) health events: degraded after positive
    /// recorder failure evidence, recovered when capture resumes, unrecovered
    /// if the meeting ends dead.
    var onSystemAudioHealthEpisode: ((MeetingSystemAudioHealthEvent) -> Void)?
    /// Fired once if a meeting audio recorder can no longer write to disk (for example ENOSPC).
    var onRecordingWriteFailure: ((MeetingRecordingWriteFailure) -> Void)?
    var manualNotesProvider: (() async -> String?)?
    var participantNamesProvider: (() async -> [String])?
    var awaitPendingRosterPersistence: (@Sendable () async -> Void)?
    var liveTitleProvider: (() async -> String?)?
    /// Formatted notes of the predecessor meeting when this session records a
    /// follow-up; injected into the summary prompt for action-item carry-forward.
    var previousMeetingNotes: String?
    var onChunkTranscribed: (([SpeechSegment], String) -> Void)?
    /// Display-only streaming partial for a source ("You"/"Others", tail text).
    /// Empty text clears the source's tail. Called on a background thread.
    var onPartialTranscript: ((String, String) -> Void)?
    /// Lock-guarded because sessions are installed by an async model-loading
    /// task, fed on chunkRotationQueue, and committed by chunk-completion tasks.
    /// `isShutDown` closes the async-setup race with meeting teardown.
    private struct PartialSessionsStorage {
        var mic: MeetingStreamingPartialSession?
        var system: MeetingStreamingPartialSession?
        var backend: BackendOption?
        var isShutDown = false
    }
    private let partialSessionsStorage = OSAllocatedUnfairLock(initialState: PartialSessionsStorage())
    private let screenContextCollector: MeetingScreenContextCollector
    private let speakerObservationCollector: MeetingSpeakerObservationCollector
    private let hasScreenCapturePermissionProvider: @Sendable () -> Bool
    private struct SessionScreenContextConsentState: Sendable {
        var localEnabled: Bool
        var localGeneration: UInt64 = 0
        var capturedGeneration: UInt64?
        var invalidated: Bool = false
    }
    private let screenContextConsentLock: OSAllocatedUnfairLock<SessionScreenContextConsentState>
    private let liveScreenContextConsentProvider: (@Sendable () -> ScreenContextConsentState)?
    private let liveScreenContextEnabledProvider: (@Sendable () -> Bool)?
    private struct PauseTransitionState: Sendable {
        var sequence: UInt64 = 0
        var isPaused: Bool = false
    }
    private let pauseTransitionState = OSAllocatedUnfairLock(initialState: PauseTransitionState())
    private struct RecordedAudioTimelineState: Sendable {
        var systemSamples: Int64 = 0
        var micSamples: Int64 = 0
    }
    private let recordedAudioTimeline = OSAllocatedUnfairLock(initialState: RecordedAudioTimelineState())
    private let contactIndex: MeetingContactIndex
    private let meetingID: Int64?
    private let dictationStore: DictationStore?
    private let initialMeetingCandidate: MeetingCandidate?
    private let selfNameHints: [String]
    private let isResumedSession: Bool
    private struct SpeakerRosterSnapshot: Sendable {
        let entries: [ContactRosterEntry]
        let existingAttributions: [MeetingSpeakerAttribution]
    }
    private let rosterSnapshotTask = OSAllocatedUnfairLock<Task<SpeakerRosterSnapshot, Never>?>(initialState: nil)
    private var diagnostics: MeetingSessionDiagnostics?

    /// Current mic power level for waveform visualization.
    func currentPower() -> Float {
        if isPaused {
            return -160
        }
        guard let lastCallback = micHealthTracker.snapshot().lastRawMicCallbackAt,
              Date().timeIntervalSince(lastCallback) < 1 else { return -160 }
        return meetingMicRecorder.currentPower()
    }

    private(set) var startTime: Date?
    var isRecording: Bool { capturePhase.isRecording }
    var isPaused: Bool { capturePhase == .paused }

    init(
        title: String,
        calendarEventID: String?,
        backend: BackendOption,
        runtime: RuntimePaths,
        config: AppConfig,
        templateSnapshot: MeetingTemplateSnapshot,
        transcriptionCoordinator: TranscriptionCoordinator,
        meetingMicRecorder: MeetingMicRecording = RouteAwareMeetingMicRecorder(),
        systemAudioCapture: SystemAudioCapturing? = nil,
        aec: MeetingNeuralAec = MeetingNeuralAec(),
        microphoneClock: @escaping () -> Int64 = { MicrophoneCaptureAudio.frame(atHostTime: mach_absolute_time()) },
        retainedRecordingDestination: URL? = nil,
        retainedRecordingRecoveryReference: MeetingRecordingRecoveryReference? = nil,
        meetingID: Int64? = nil,
        dictationStore: DictationStore? = nil,
        meetingCandidate: MeetingCandidate? = nil,
        selfNameHints: [String] = [],
        isResumedSession: Bool = false,
        contactIndex: MeetingContactIndex = MeetingContactIndex(),
        screenContextCollector: MeetingScreenContextCollector = MeetingScreenContextCollector(),
        speakerObservationCollector: MeetingSpeakerObservationCollector = MeetingSpeakerObservationCollector(),
        hasScreenCapturePermission: @escaping @Sendable () -> Bool = { CGPreflightScreenCaptureAccess() },
        screenContextConsentProvider: (@Sendable () -> ScreenContextConsentState)? = nil,
        isScreenContextEnabled: (@Sendable () -> Bool)? = nil
    ) {
        self.title = title
        self.calendarEventID = calendarEventID
        backendLock.withLock { $0 = backend }
        self.runtime = runtime
        self.config = config
        self.templateSnapshot = templateSnapshot
        self.transcriptionCoordinator = transcriptionCoordinator
        self.meetingMicRecorder = meetingMicRecorder
        self.neuralAec = aec
        self.microphoneClock = microphoneClock
        self.retainedRecordingDestination = retainedRecordingDestination
        self.retainedRecordingRecoveryReference = retainedRecordingRecoveryReference
        self.meetingID = meetingID
        self.dictationStore = dictationStore
        self.initialMeetingCandidate = meetingCandidate
        self.selfNameHints = selfNameHints
        self.isResumedSession = isResumedSession
        self.contactIndex = contactIndex
        self.screenContextCollector = screenContextCollector
        self.speakerObservationCollector = speakerObservationCollector
        self.hasScreenCapturePermissionProvider = hasScreenCapturePermission
        self.liveScreenContextConsentProvider = screenContextConsentProvider
        self.liveScreenContextEnabledProvider = isScreenContextEnabled
        if let screenContextConsentProvider {
            let initial = screenContextConsentProvider()
            self.screenContextConsentLock = OSAllocatedUnfairLock(initialState: SessionScreenContextConsentState(
                localEnabled: initial.enabled,
                localGeneration: initial.generation,
                capturedGeneration: initial.enabled ? initial.generation : nil,
                invalidated: !initial.enabled
            ))
        } else {
            let initialEnabled = config.enableScreenContext && (isScreenContextEnabled?() ?? true)
            self.screenContextConsentLock = OSAllocatedUnfairLock(initialState: SessionScreenContextConsentState(
                localEnabled: initialEnabled,
                localGeneration: 0,
                capturedGeneration: initialEnabled ? 0 : nil,
                invalidated: !initialEnabled
            ))
        }
        if let systemAudioCapture {
            self.systemAudioRecorder = systemAudioCapture
        } else if config.useCoreAudioTap {
            self.systemAudioRecorder = CoreAudioSystemRecorder()
        } else {
            self.systemAudioRecorder = SystemAudioRecorder()
        }
        inputObserver = CoreAudioMicrophoneActivityObserver(queue: inputObservationQueue, observesMute: true)
        captureLifecycle = MeetingCaptureLifecycle(microphone: meetingMicRecorder, systemAudio: systemAudioRecorder,
            microphoneClock: microphoneClock)
        micRecoveryCoordinator.recoveryRequest = { [weak meetingMicRecorder] trigger in
            guard let meetingMicRecorder else { return .unavailable }
            return meetingMicRecorder.requestHealthRecovery(trigger)
        }
        // Recovery handoffs mid-transition reliably fail their first-buffer
        // window; defer them until the daemon settles (same signal the tap
        // watchdog uses — BT transitions move input and output together).
        micRecoveryCoordinator.isRouteSettling = { [weak systemAudioRecorder] in
            systemAudioRecorder?.isRouteSettling ?? false
        }
        micRecoveryCoordinator.onEpisodeEvent = { [weak self] event in
            self?.onMicHealthEpisode?(event)
        }
        micRecoveryCoordinator.isInputMuted = { [weak self] in
            self?.inputMuted.withLock { $0 }
        }
        micRecoveryCoordinator.onUserMuted = { [weak self] in
            self?.onMicHealthUserMuted?()
        }
        micRecoveryCoordinator.contextProvider = { [weak meetingMicRecorder] in
            guard let snapshot = meetingMicRecorder?.diagnosticsSnapshot() else {
                return MeetingMicEpisodeContext()
            }
            return MeetingMicEpisodeContext(
                recorderKind: snapshot.recorderKind.rawValue,
                routeCategory: snapshot.route?.outputRouteKind,
                selectedInputResolved: snapshot.route?.selectedInputDeviceResolved
            )
        }
        meetingMicRecorder.onHandoffOutcome = { [weak self, weak micRecoveryCoordinator, weak systemAudioWatchdog] outcome in
            micRecoveryCoordinator?.noteHandoffOutcome(outcome)
            systemAudioWatchdog?.noteRouteChange()
            if outcome == .promoted {
                self?.micPartialSession()?.resetAfterSourceRestart()
            }
            self?.onMicRouteHandoff?(outcome)
        }
        systemAudioWatchdog.isCaptureActive = { [weak systemAudioRecorder] in
            guard let recorder = systemAudioRecorder else { return false }
            return recorder.isRecording
                && !recorder.isPaused
                && !recorder.isRebuilding
                && !recorder.captureIsDead
        }
        systemAudioWatchdog.isPaused = { [weak systemAudioRecorder] in
            systemAudioRecorder?.isPaused ?? false
        }
        systemAudioWatchdog.isRouteSettling = { [weak systemAudioRecorder] in
            systemAudioRecorder?.isRouteSettling ?? false
        }
        systemAudioWatchdog.lastMicCallbackAt = { [weak self] in
            self?.micHealthTracker.snapshot().lastRawMicCallbackAt
        }
        systemAudioWatchdog.recoveryRequest = { [weak self, weak systemAudioRecorder] reason in
            let started = systemAudioRecorder?.rebuildForHealthRecovery(reason: reason) ?? false
            if started {
                self?.systemPartialSession()?.resetAfterSourceRestart()
            }
            return started
        }
        systemAudioWatchdog.onMicBlindnessDegradation = { [weak self] reason in
            guard let self, let snapshot = self.micHealthTracker.noteRouteCallbackLoss() else { return }
            self.onMicHealthChanged?(snapshot)
            self.micRecoveryCoordinator.noteExternalDegradation(reason: reason)
        }
        systemAudioWatchdog.onEpisodeEvent = { [weak self] event in
            self?.onSystemAudioHealthEpisode?(event)
        }
        systemAudioRecorder.onRouteChange = { [weak systemAudioWatchdog] in
            systemAudioWatchdog?.noteRouteChange()
        }
        systemAudioRecorder.onCaptureFailure = { [weak systemAudioWatchdog] error in
            systemAudioWatchdog?.noteCaptureFailure(reason: "rebuild_exhausted: \(error.localizedDescription)")
        }
    }

    func updateBackend(_ backend: BackendOption) {
        backendLock.withLock { $0 = backend }
    }

    func updateMeetingCandidate(_ candidate: MeetingCandidate?) {
        Task { [speakerObservationCollector] in
            await speakerObservationCollector.updateCandidate(candidate)
        }
    }

    /// Honors live `enableScreenContext` preference changes mid-recording.
    /// When disabled, immediately stops screen/OCR capture, discards all buffered observations,
    /// and permanently invalidates this session's captured screen-context consent generation.
    func handleScreenContextPreferenceChanged(enabled: Bool) {
        screenContextConsentLock.withLock { state in
            if !enabled {
                if state.localEnabled {
                    state.localGeneration &+= 1
                }
                state.localEnabled = false
                state.capturedGeneration = nil
                state.invalidated = true
            } else {
                state.localEnabled = true
            }
        }
        guard !enabled else { return }
        Task { [screenContextCollector, speakerObservationCollector] in
            await screenContextCollector.stopAndDiscard()
            await speakerObservationCollector.stopAndDiscard()
        }
    }

    func currentScreenContextConsentState() -> ScreenContextConsentState {
        if let liveScreenContextConsentProvider {
            return liveScreenContextConsentProvider()
        }
        let local = screenContextConsentLock.withLock { $0 }
        let enabled = local.localEnabled && (liveScreenContextEnabledProvider?() ?? true)
        return ScreenContextConsentState(enabled: enabled, generation: local.localGeneration)
    }

    func isScreenContextCurrentlyEnabled() -> Bool {
        isCapturedScreenContextStillValid()
    }

    func activeCapturedScreenContextGeneration() -> UInt64? {
        let current = currentScreenContextConsentState()
        return screenContextConsentLock.withLock { state in
            guard !state.invalidated,
                  let captured = state.capturedGeneration,
                  current.enabled,
                  current.generation == captured else {
                state.invalidated = true
                state.capturedGeneration = nil
                return nil
            }
            return captured
        }
    }

    func isCapturedScreenContextStillValid() -> Bool {
        activeCapturedScreenContextGeneration() != nil
    }

    private func invalidateCapturedScreenContextConsent() {
        screenContextConsentLock.withLock { state in
            state.invalidated = true
            state.capturedGeneration = nil
        }
    }

    private func claimCapturedScreenContextGenerationForStart() -> UInt64? {
        let current = currentScreenContextConsentState()
        guard current.enabled else {
            invalidateCapturedScreenContextConsent()
            return nil
        }
        return screenContextConsentLock.withLock { state in
            guard !state.invalidated,
                  state.capturedGeneration == nil || state.capturedGeneration == current.generation else {
                state.invalidated = true
                state.capturedGeneration = nil
                return nil
            }
            state.capturedGeneration = current.generation
            return current.generation
        }
    }

    func makeLiveScreenContextValidityCheck(capturedGeneration: UInt64?) -> @Sendable () -> Bool {
        let consentLock = self.screenContextConsentLock
        let consentProvider = self.liveScreenContextConsentProvider
        let legacyEnabledProvider = self.liveScreenContextEnabledProvider
        return {
            guard let capturedGeneration else { return false }
            let current: ScreenContextConsentState
            if let consentProvider {
                current = consentProvider()
            } else {
                let local = consentLock.withLock { $0 }
                let enabled = local.localEnabled && (legacyEnabledProvider?() ?? true)
                current = ScreenContextConsentState(enabled: enabled, generation: local.localGeneration)
            }
            return consentLock.withLock { state in
                guard !state.invalidated,
                      state.capturedGeneration == capturedGeneration,
                      current.enabled,
                      current.generation == capturedGeneration else {
                    state.invalidated = true
                    state.capturedGeneration = nil
                    return false
                }
                return true
            }
        }
    }

    func currentRecordedAudioOffsetSeconds() -> TimeInterval {
        let state = recordedAudioTimeline.withLock { $0 }
        let samples = state.systemSamples > 0 ? state.systemSamples : state.micSamples
        guard samples > 0 else { return .nan }
        return Double(samples) / Double(MeetingChunkTimingTracker.sampleRate)
    }

    func setPreferredMicrophoneInputDeviceID(_ deviceID: AudioObjectID?) {
        inputMuted.withLock { $0 = nil }
        inputObservationQueue.async { [inputObserver] in inputObserver.selectInput(deviceID) }
        meetingMicRecorder.preferredInputDeviceID = deviceID
    }

    func currentBackend() -> BackendOption {
        backendLock.withLock { $0 }
    }

    func start() async throws {
        try Task.checkCancellation()
        guard !captureLifecycle.isEnding else { throw CancellationError() }
        let isFirstStart = startClaimed.withLock { claimed in
            defer { claimed = true }
            return !claimed && capturePhase == .preparing
        }
        guard isFirstStart else { throw CancellationError() }
        let inputDeviceID = meetingMicRecorder.preferredInputDeviceID
        inputObservationQueue.async { [inputObserver, inputMuted, captureLifecycle] in
            guard !captureLifecycle.isEnding else { return }
            inputObserver.onActivityChanged = { snapshot in
                inputMuted.withLock { $0 = snapshot.isMuted }
            }
            inputObserver.selectInput(inputDeviceID)
            inputObserver.start()
        }
        let vadManager = await transcriptionCoordinator.getVadManager()
        let now = Date()
        diagnostics = MeetingSessionDiagnostics(title: title, startedAt: now)

        // AEC must be loaded before audio pipeline starts (streaming mode)
        await neuralAec.preload()

        try Task.checkCancellation()
        guard !captureLifecycle.isEnding else { throw CancellationError() }
        // The controller owns failure disposition; an explicit Stop may already
        // be saving this session when a cancelled startup continuation returns.
        try chunkRotationQueue.sync {
            guard !captureLifecycle.isEnding else { throw CancellationError() }
            startTime = now
            chunkTimingTracker.start()
            systemChunkTimingTracker.start()
            recordedAudioTimeline.withLock { $0 = RecordedAudioTimelineState() }
            try prepareRealtimeAudioPipeline(vadManager: vadManager)
            setupRetainedRecordingWriterIfNeeded()
        }
        try await captureLifecycle.start()
        try Task.checkCancellation()
        guard !captureLifecycle.isEnding else { throw CancellationError() }
        if vadController != nil {
            fputs("[meeting] started with VAD-driven chunk rotation\n", stderr)
        } else {
            fputs("[meeting] VAD not available, using max-duration fallback only\n", stderr)
        }
        let shouldContinueStartup = await startOptionalScreenContextCollectorsIfConsented()
        guard shouldContinueStartup, !captureLifecycle.isEnding else { return }
        startSpeakerRosterPreload()
        setupStreamingPartialsIfAvailable()
    }

    /// Starts optional screen-context and call-screen speaker-OCR collectors when consented.
    /// Returns `true` if `start()` should proceed to roster preload and live streaming captions;
    /// returns `false` ONLY when the meeting session itself is stopping/ending.
    func startOptionalScreenContextCollectorsIfConsented() async -> Bool {
        guard !captureLifecycle.isEnding else { return false }
        if let capturedGeneration = claimCapturedScreenContextGenerationForStart(),
           Self.shouldCaptureCallScreenOCR(
               enableScreenContext: true,
               hasScreenCapturePermission: hasScreenCapturePermissionProvider()
           ) {
            let isStillConsented = makeLiveScreenContextValidityCheck(capturedGeneration: capturedGeneration)
            // OCR screenshots are safe when using CoreAudio tap (no SCStream conflict)
            await screenContextCollector.startPeriodicCapture(
                useOCR: config.useCoreAudioTap,
                shouldCapture: isStillConsented
            )
            if captureLifecycle.isEnding {
                invalidateCapturedScreenContextConsent()
                await screenContextCollector.stopAndDiscard()
                return false
            }
            guard isStillConsented() else {
                invalidateCapturedScreenContextConsent()
                await screenContextCollector.stopAndDiscard()
                return !captureLifecycle.isEnding
            }
            let initialPauseSnapshot = pauseTransitionState.withLock { $0 }
            let timelineLock = self.recordedAudioTimeline
            let audioOffsetProvider: @Sendable () -> TimeInterval = {
                let state = timelineLock.withLock { $0 }
                let samples = state.systemSamples > 0 ? state.systemSamples : state.micSamples
                guard samples > 0 else { return .nan }
                return Double(samples) / Double(MeetingChunkTimingTracker.sampleRate)
            }
            await speakerObservationCollector.start(
                candidate: initialMeetingCandidate,
                useCoreAudioTap: config.useCoreAudioTap,
                initiallyPaused: initialPauseSnapshot.isPaused || isPaused,
                initialTransitionSequence: initialPauseSnapshot.sequence > 0 ? initialPauseSnapshot.sequence : nil,
                audioOffsetProvider: audioOffsetProvider
            )
            if captureLifecycle.isEnding {
                invalidateCapturedScreenContextConsent()
                await screenContextCollector.stopAndDiscard()
                await speakerObservationCollector.stopAndDiscard()
                return false
            }
            guard isStillConsented() else {
                invalidateCapturedScreenContextConsent()
                await screenContextCollector.stopAndDiscard()
                await speakerObservationCollector.stopAndDiscard()
                return !captureLifecycle.isEnding
            }
            // Reconcile if a pause/resume occurred while awaiting collector startup.
            let postStartPauseSnapshot = pauseTransitionState.withLock { $0 }
            if postStartPauseSnapshot.sequence != initialPauseSnapshot.sequence {
                if postStartPauseSnapshot.isPaused {
                    await speakerObservationCollector.pause(sequence: postStartPauseSnapshot.sequence)
                } else {
                    await speakerObservationCollector.resume(sequence: postStartPauseSnapshot.sequence)
                }
            }
        }
        return !captureLifecycle.isEnding
    }

    static func shouldCaptureCallScreenOCR(
        enableScreenContext: Bool,
        hasScreenCapturePermission: Bool
    ) -> Bool {
        enableScreenContext && hasScreenCapturePermission
    }

    private func startSpeakerRosterPreload() {
        let contactIndex = self.contactIndex
        let meetingID = self.meetingID
        let store = self.dictationStore
        let selfNameHints = self.selfNameHints
        // Warms MeetingContactIndex's authorized Apple Contacts cache off-main at call start.
        let task = Task.detached(priority: .utility) { () -> SpeakerRosterSnapshot in
            let entries = await contactIndex.loadRosterSnapshot(
                meetingID: meetingID,
                store: store,
                selfNameHints: selfNameHints,
                forceRefreshContacts: true
            )
            let existingAttributions: [MeetingSpeakerAttribution]
            if let meetingID, let store {
                existingAttributions = (try? store.listMeetingSpeakerAttributions(meetingID: meetingID)) ?? []
            } else {
                existingAttributions = []
            }
            return SpeakerRosterSnapshot(
                entries: entries,
                existingAttributions: existingAttributions
            )
        }
        let previous = rosterSnapshotTask.withLock { current -> Task<SpeakerRosterSnapshot, Never>? in
            let old = current
            current = task
            return old
        }
        previous?.cancel()
    }

    /// Awaits any warm-up preload and pending async calendar attendee persistence,
    /// then reloads SQLite participants/attributions off-main while reusing the
    /// cached Apple Contacts directory inside `contactIndex`.
    private func loadFreshSpeakerRosterSnapshot() async -> SpeakerRosterSnapshot {
        let preloadTask = rosterSnapshotTask.withLock { current -> Task<SpeakerRosterSnapshot, Never>? in
            let taken = current
            current = nil
            return taken
        }
        _ = await preloadTask?.value
        await awaitPendingRosterPersistence?()

        let contactIndex = self.contactIndex
        let meetingID = self.meetingID
        let store = self.dictationStore
        let selfNameHints = self.selfNameHints
        return await Task.detached(priority: .utility) { () -> SpeakerRosterSnapshot in
            let entries = await contactIndex.loadRosterSnapshot(
                meetingID: meetingID,
                store: store,
                selfNameHints: selfNameHints,
                forceRefreshContacts: true
            )
            let existingAttributions: [MeetingSpeakerAttribution]
            if let meetingID, let store {
                existingAttributions = (try? store.listMeetingSpeakerAttributions(meetingID: meetingID)) ?? []
            } else {
                existingAttributions = []
            }
            return SpeakerRosterSnapshot(
                entries: entries,
                existingAttributions: existingAttributions
            )
        }.value
    }

    /// The selected live model consumes the same cleaned mic and raw system
    /// streams as VAD. Final-capable backends reuse the durable chunk pipeline;
    /// recorded-audio transcription recovers missing streaming results.
    private func setupStreamingPartialsIfAvailable() {
        guard config.enableLiveStreamingPartials else { return }
        let backend = config.resolvedMeetingLiveCaptionBackend
        guard backend.isDownloaded else {
            fputs("[meeting-partials] \(backend.label) not downloaded; using committed live captions only\n", stderr)
            return
        }
        let selectedBackend = currentBackend()
        if backend == .selectedModelBuffered,
           (!selectedBackend.supportsBufferedLiveTranscription || !selectedBackend.isDownloaded) {
            fputs("[meeting-partials] Selected meeting model unavailable for buffered captions; using committed live captions only\n", stderr)
            return
        }
        Task { [weak self] in
            guard let self else { return }
            do {
                let engines = try await MeetingLiveCaptionModelStore.makeEngines(
                    backend: backend,
                    nemotronPromptId: self.config.resolvedNemotron35Language.promptId,
                    appleSpeechLanguage: self.config.resolvedAppleSpeechLanguage,
                    bufferedSessionFactory: { [transcriptionCoordinator = self.transcriptionCoordinator,
                        whisperLanguage = self.config.resolvedWhisperLanguage,
                        parakeetLanguage = self.config.resolvedParakeetLanguage,
                        bodhanLanguage = self.config.resolvedBodhanLanguage,
                        bodhanOutputMode = self.config.resolvedBodhanOutputMode,
                        cohereLanguage = self.config.resolvedCohereLanguage,
                        tinyASRPack = self.config.resolvedTinyASRPack,
                        tinyASRLanguage = self.config.resolvedTinyASRLanguage,
                        tinyASRCustomWords = self.config.customWords] onUpdate, onFailure in
                        try transcriptionCoordinator.makeBufferedTranscriptionSession(
                            backend: selectedBackend,
                            whisperLanguage: whisperLanguage,
                            parakeetLanguage: parakeetLanguage,
                            bodhanLanguage: bodhanLanguage, bodhanOutputMode: bodhanOutputMode,
                            cohereLanguage: cohereLanguage,
                            tinyASRPack: tinyASRPack,
                            tinyASRLanguage: tinyASRLanguage,
                            tinyASRCustomWords: tinyASRCustomWords,
                            onUpdate: onUpdate,
                            onFailure: onFailure,
                            onDiagnostic: { event in
                                fputs("[meeting-partials] buffered_\(event)\n", stderr)
                            }
                        )
                    }
                )
                guard self.chunkRotationQueue.sync(execute: { self.isRecording }),
                      self.partialSessionsStorage.withLock({ !$0.isShutDown }) else {
                    await engines.mic.shutdown()
                    await engines.system.shutdown()
                    return
                }

                let previewLanguage = backend == .parakeetRealtimeEOU ? nil : Self.outputLanguage(for: selectedBackend, config: self.config)
                let mic = MeetingStreamingPartialSession(engine: engines.mic, label: "You", startsAtSegmentBoundary: false)
                mic.onPartialUpdate = { [weak self] text in self?.onPartialTranscript?("You", Self.captionPreview(text, language: previewLanguage)) }
                await mic.connect()
                let system = MeetingStreamingPartialSession(engine: engines.system, label: "Others", startsAtSegmentBoundary: false)
                system.onPartialUpdate = { [weak self] text in self?.onPartialTranscript?("Others", Self.captionPreview(text, language: previewLanguage)) }
                await system.connect()

                let stillRecording = self.chunkRotationQueue.sync { self.isRecording }
                guard stillRecording else {
                    mic.stop()
                    system.stop()
                    return
                }
                let installed = self.partialSessionsStorage.withLock { s -> Bool in
                    guard !s.isShutDown else { return false }
                    s.mic = mic
                    s.system = system
                    if backend == .selectedModelBuffered { s.backend = selectedBackend }
                    return true
                }
                guard installed else {
                    mic.stop()
                    system.stop()
                    return
                }
                fputs("[meeting-partials] \(backend.label) active for mic and system audio\n", stderr)
            } catch {
                fputs("[meeting-partials] \(backend.label) setup failed: \(ContentPrivacy.shared.logDescription(error))\n", stderr)
            }
        }
    }

    /// The meeting model live captions started with. They keep it if the meeting switches to another.
    func captionBackend() -> BackendOption? {
        partialSessionsStorage.withLock { $0.backend }
    }

    private func micPartialSession() -> MeetingStreamingPartialSession? {
        partialSessionsStorage.withLock { $0.mic }
    }

    private func systemPartialSession() -> MeetingStreamingPartialSession? {
        partialSessionsStorage.withLock { $0.system }
    }

    private func feedMicPartialSession(_ samples: [Float]) {
        micPartialSession()?.enqueue(samples)
    }

    private func feedSystemPartialSession(_ samples: [Float]) {
        systemPartialSession()?.enqueue(samples)
    }

    private func commitMicPartialSegment(id: UUID) {
        micPartialSession()?.commitSegment(id: id)
    }

    private func commitSystemPartialSegment(id: UUID) {
        systemPartialSession()?.commitSegment(id: id)
    }

    private func segmentsUsingStreamingTranscript(
        _ segments: [SpeechSegment],
        partialSession: MeetingStreamingPartialSession?,
        segmentID: UUID,
        start: TimeInterval,
        end: TimeInterval
    ) async -> [SpeechSegment] {
        // Apple chunks already chose their authoritative result before any batch work.
        guard config.resolvedMeetingLiveCaptionBackend != .appleSpeech,
              config.resolvedMeetingLiveCaptionBackend != .selectedModelBuffered else { return segments }
        let prefersStreamingTranscript = config.enableLiveStreamingPartials
            && config.resolvedMeetingLiveCaptionBackend.producesFinalTranscript
        guard (segments.isEmpty || prefersStreamingTranscript),
              let text = await partialSession?.finalizedSegmentText(id: segmentID) else { return segments }
        return [SpeechSegment(start: start, end: max(end, start + 0.1), text: text)]
    }

    /// The UI receives only the uncommitted tail. Bound conversion even if no
    /// segment has been committed for a long time; the final result retains it all.
    static func captionPreview(_ tail: String, language: String?) -> String {
        guard ChineseTranscriptionOutput.isTraditional(language) else { return tail }
        return ChineseTranscriptionOutput.apply(String(tail.suffix(2_000)), language: language)
    }

    private func finalTranscriptOutputLanguage() -> String? {
        Self.outputLanguage(for: currentBackend(), config: config)
    }

    static func outputLanguage(for meetingBackend: BackendOption, config: AppConfig) -> String? {
        let producer = config.finalMeetingBackend(selected: meetingBackend)
        return TranscriptionCoordinator.chineseOutputLanguage(backend: producer,
            whisper: config.resolvedWhisperLanguage, qwen: config.resolvedQwen3AsrLanguage,
            cohere: config.resolvedCohereLanguage, nemotron: config.resolvedNemotron35Language)
    }

    private func appleStreamingText(session: MeetingStreamingPartialSession?, id: UUID) async -> String? {
        guard config.enableLiveStreamingPartials,
              config.resolvedMeetingLiveCaptionBackend == .appleSpeech else { return nil }
        return await session?.finalizedSegmentText(id: id)
    }

    /// nil requests recovery; a successfully finalized empty string represents silence.
    static func resolveChunkTranscript(
        timing: MeetingChunkTimingSnapshot,
        finalizedText: () async -> String?,
        recordedAudio: () async -> [SpeechSegment]
    ) async -> [SpeechSegment] {
        guard !Task.isCancelled else { return [] }
        if let text = await finalizedText() { return segmentsFromFinalizedText(text, timing: timing) }
        guard !Task.isCancelled else { return [] }
        return await recordedAudio()
    }

    static func liveDisplaySegments(_ segments: [SpeechSegment], language: String?) -> [SpeechSegment] {
        SpeechTranscriptionResult(
            text: "",
            segments: segments
        ).convertingChineseOutput(language: language).segments
    }

    static func segmentsFromFinalizedText(_ text: String, timing: MeetingChunkTimingSnapshot) -> [SpeechSegment] {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        return [SpeechSegment(start: timing.startTimeSeconds,
            end: timing.startTimeSeconds + max(timing.durationSeconds, 0.1), text: text)]
    }

    private func suspendPartialSessions() {
        micPartialSession()?.suspend()
        systemPartialSession()?.suspend()
    }

    private func resumePartialSessions() {
        micPartialSession()?.resume()
        systemPartialSession()?.resume()
    }

    private func stopPartialSessions() {
        let sessions = partialSessionsStorage.withLock { s -> (MeetingStreamingPartialSession?, MeetingStreamingPartialSession?) in
            let taken = (s.mic, s.system)
            s.mic = nil
            s.system = nil
            s.backend = nil
            s.isShutDown = true
            return taken
        }
        sessions.0?.stop()
        sessions.1?.stop()
    }

    func stopStreamingPartials() {
        stopPartialSessions()
    }

    #if DEBUG
    // Exercise the actual session AEC/chunk/pause path without device access,
    // model downloads, or ASR requests. Only capture drivers and chunk ASR are
    // substituted; production pause/resume/discard and queue ordering are used.
    var testingConsumeChunk: ((String, URL, MeetingChunkTimingSnapshot) -> Void)?
    var testingChunkWriteData: ((FileHandle, Data) throws -> Void)?

    func testingStartCapture() async throws {
        do {
            try chunkRotationQueue.sync {
                startTime = Date()
                chunkTimingTracker.start()
                systemChunkTimingTracker.start()
                recordedAudioTimeline.withLock { $0 = RecordedAudioTimelineState() }
                try prepareRealtimeAudioPipeline(vadManager: nil)
                retainedRecordingWriter = try MeetingRecordingWriter()
            }
            try await captureLifecycle.start()
        } catch {
            // Do not leave partial recorders or their temp files behind.
            discard()
            throw error
        }
    }

    func testingRotateMicChunk() { chunkRotationQueue.sync { rotateChunkOnQueue() } }

    func testingPipelineBarrier(_ inspect: () -> Void = {}) { chunkRotationQueue.sync(execute: inspect) }
    func testingEnqueuePipeline(_ operation: @escaping () -> Void) {
        chunkRotationQueue.async(execute: DispatchWorkItem(block: operation))
    }

    func testingInstallMicPartial(_ session: MeetingStreamingPartialSession, backend: BackendOption? = nil) {
        partialSessionsStorage.withLock { $0.mic = session; $0.backend = backend }
    }

    /// The in-progress mic diarization track, while capture is running.
    var testingMicDiarizationFileURL: URL? { chunkRotationQueue.sync { micDiarizationRecorder?.currentFileURL } }

    /// Mic chunk, system chunk, retained recording and mic diarization track.
    func testingFinishCapture() async -> (URL?, URL?, URL?, URL?) {
        let result = await captureLifecycle.stop()
        for url in [result.microphone, result.systemAudio].compactMap({ $0 }) {
            try? FileManager.default.removeItem(at: url)
        }
        return chunkRotationQueue.sync {
            captureLifecycle.finishMicrophoneDelivery()
            appendFlushedStreamingMicOnQueue()
            let urls = (rawMicChunkRecorder?.stop(), systemChunkRecorder?.stop(), retainedRecordingWriter?.stop(),
                        micDiarizationRecorder?.stop())
            rawMicChunkRecorder = nil; systemChunkRecorder = nil; retainedRecordingWriter = nil
            micDiarizationRecorder = nil
            return urls
        }
    }

    func testingWaitForDiscard() async { await discardCleanup.withLock { $0 }?.value }

    func testingAppendRecordedAudioSamples(system: Int = 0, mic: Int = 0) {
        recordedAudioTimeline.withLock {
            $0.systemSamples += Int64(max(0, system))
            $0.micSamples += Int64(max(0, mic))
        }
    }
    #endif

    func pause() {
        let shouldPause = captureLifecycle.setPaused(true) { [weak self] in
            guard let self else { return }
            self.chunkRotationQueue.sync {
                guard self.captureLifecycle.isMicrophoneDeliveryOpen else { return }
                self.appendFlushedStreamingMicOnQueue()
                self.rotateChunkOnQueue(atPauseBoundary: true)
                self.rotateSystemChunkOnQueue(atPauseBoundary: true)
                self.retainedRecordingWriter?.markPauseBoundary()
                self.neuralAec.resetForStreaming()
                self.screenMicSpans = .init()
                self.suspendPartialSessions()
            }
        }
        guard shouldPause else { return }
        systemAudioWatchdog.suspendVerification()
        systemAudioSilenceMonitor.resetPendingSpeechWindow()

        let sequence = pauseTransitionState.withLock { state -> UInt64 in
            state.sequence &+= 1
            state.isPaused = true
            return state.sequence
        }
        Task { await screenContextCollector.setPaused(true) }
        Task { await speakerObservationCollector.pause(sequence: sequence) }
        fputs("[meeting] recording paused\n", stderr)
    }

    func resume() {
        let shouldResume = captureLifecycle.setPaused(false) { [weak self] in
            self?.chunkRotationQueue.sync {
                guard self?.captureLifecycle.isMicrophoneDeliveryOpen == true else { return }
                self?.resumePartialSessions()
            }
        }
        guard shouldResume else { return }

        systemAudioWatchdog.noteRouteChange()
        systemAudioSilenceMonitor.resetPendingSpeechWindow()
        let sequence = pauseTransitionState.withLock { state -> UInt64 in
            state.sequence &+= 1
            state.isPaused = false
            return state.sequence
        }
        Task { await screenContextCollector.setPaused(false) }
        Task { await speakerObservationCollector.resume(sequence: sequence) }
        fputs("[meeting] recording resumed\n", stderr)
    }

    /// Abandon the recording — stop everything, delete temp files, don't transcribe.
    func discard() {
        captureLifecycle.finishMicrophoneDelivery()
        let shutdown = captureLifecycle.requestStop()
        discardCleanup.withLock { cleanup in
            guard cleanup == nil else { return }
            cleanup = Task.detached { [self] in
                discardPipeline()
                let result = await shutdown.value
                for url in [result.microphone, result.systemAudio].compactMap({ $0 }) {
                    try? FileManager.default.removeItem(at: url)
                }
                if result.timedOut { onCaptureShutdownTimedOut?() }
            }
        }
    }

    private func discardPipeline() {
        rosterSnapshotTask.withLock { task in
            task?.cancel()
            task = nil
        }
        Task { await screenContextCollector.stopAndDiscard() }
        Task { await speakerObservationCollector.stopAndDiscard() }
        let (rawRecorder, systemRecorder, micDiarizationRecorder) = chunkRotationQueue.sync {
            () -> (PCMChunkRecorder?, PCMChunkRecorder?, PCMChunkRecorder?) in
            chunkTimingTracker.discard()
            systemChunkTimingTracker.discard()
            recordedAudioTimeline.withLock { $0 = RecordedAudioTimelineState() }
            let rawRecorder = rawMicChunkRecorder
            let systemRecorder = systemChunkRecorder
            let micDiarizationRecorder = self.micDiarizationRecorder
            rawMicChunkRecorder = nil
            systemChunkRecorder = nil
            self.micDiarizationRecorder = nil
            return (rawRecorder, systemRecorder, micDiarizationRecorder)
        }
        // Same contract as stop(): the queue barrier above drains pending
        // sample callbacks; only then is episode state final.
        micRecoveryCoordinator.finishMeeting()
        stopSystemAudioWatchdog()
        stopPartialSessions()
        vadController?.stop()
        vadController = nil
        systemVadController?.stop()
        systemVadController = nil
        retainedRecordingWriter?.cancel()
        retainedRecordingWriter = nil
        retainedRecordingWriterError = nil
        rawRecorder?.cancel()
        systemRecorder?.cancel()
        micDiarizationRecorder?.cancel()
        meetingMicRecorder.onRawPCMSamples = nil
        systemAudioRecorder.onPCMSamples = nil
        systemAudioRecorder.onRouteChange = nil
        micChunkCollector.cancelAll()
        systemChunkCollector.cancelAll()
        fputs("[meeting] recording discarded\n", stderr)
    }

    func stop(template: MeetingTemplateSnapshot? = nil, finalVocabulary: @MainActor () -> [CustomWord],
              onRecordingReady: ((URL?, Error?) async -> Void)? = nil) async throws -> MeetingSessionResult {
        let selected = currentBackend()
        let finalBackend = config.finalMeetingBackend(selected: selected)
        let analytics = AnalyticsAttempt(.meeting_transcription, fields: [.source: .live],
            model: .catalog(provider: finalBackend.backend, model: finalBackend.model))
        defer { analytics.finish(Task.isCancelled ? .cancelled : .failed) }
        let templateSnapshot = template ?? self.templateSnapshot
        onProgress?(.stoppingCapture)
        let shutdown = captureLifecycle.requestStop()
        let endTime = Date()
        stopSystemAudioWatchdog()
        // Stop and drain speaker OCR immediately on meeting stop so post-stop ASR/diarization
        // cannot capture unrelated apps after the user switches away from the call.
        let (capturedSpeakerFrames, speakerCollectorDiagnostics) = await speakerObservationCollector.stopAndDrainWithDiagnostics()
        // The mic driver drains its bounded processing queue before returning.
        // Keep its sink connected until then; finishing the chunk first would
        // lose accepted buffers whenever disk/conversion work was briefly delayed.
        let stoppedCapture = await shutdown.value
        var micSegments: [SpeechSegment] = []
        var systemSegments: [SpeechSegment] = []
        let usesStreamingFinalTranscript = config.enableLiveStreamingPartials
            && config.resolvedMeetingLiveCaptionBackend.producesFinalTranscript

        // Stop VAD controller
        if !usesStreamingFinalTranscript {
            stopPartialSessions()
        }
        vadController?.stop()
        vadController = nil
        systemVadController?.stop()
        systemVadController = nil
        meetingMicRecorder.onRawPCMSamples = nil
        systemAudioRecorder.onPCMSamples = nil
        systemAudioRecorder.onRouteChange = nil
        var micDiarizationURL: URL?
        let (meetingStart, lastChunkTiming, lastRawMicURL, lastSystemChunkTiming, lastSystemChunkURL) = chunkRotationQueue.sync { () -> (Date, MeetingChunkTimingSnapshot?, URL?, MeetingChunkTimingSnapshot?, URL?) in
            captureLifecycle.finishMicrophoneDelivery()

            // Flush partial AEC frame before stopping chunk recorder
            appendFlushedStreamingMicOnQueue()

            let meetingStart = self.startTime ?? Date()
            let lastRawMicURL = rawMicChunkRecorder?.stop()
            let lastSystemChunkURL = systemChunkRecorder?.stop()
            rawMicChunkRecorder = nil
            systemChunkRecorder = nil
            micDiarizationURL = micDiarizationRecorder?.stop()
            micDiarizationRecorder = nil
            let lastChunkTiming = chunkTimingTracker.finish()
            let lastSystemChunkTiming = systemChunkTimingTracker.finish()
            return (meetingStart, lastChunkTiming, lastRawMicURL, lastSystemChunkTiming, lastSystemChunkURL)
        }
        defer {
            if let micDiarizationURL {
                try? FileManager.default.removeItem(at: micDiarizationURL)
            }
        }
        // The chunkRotationQueue barrier above guarantees every sample callback
        // enqueued before teardown has been processed and that later callbacks
        // reject samples in the stopping phase. Only now is the coordinator's episode
        // state final; close any open degradation episode as unrecovered.
        micRecoveryCoordinator.finishMeeting()
        let retainedRecordingResult = retainedRecordingWriter?.stopRecording()
        retainedRecordingWriter = nil
        if let error = retainedRecordingResult?.error {
            retainedRecordingWriterError = error
        }
        let retainedRecordingURL = retainedRecordingResult?.recordingURL
        if stoppedCapture.timedOut {
            fputs("[meeting] capture shutdown deadline exceeded; preserving completed chunks while drivers retire\n", stderr)
            onCaptureShutdownTimedOut?()
        }
        onProgress?(.transcribingAudio)
        let rawStreamingMicURL = stoppedCapture.microphone
        let systemAudioURL = stoppedCapture.systemAudio
        defer {
            if let rawStreamingMicURL {
                try? FileManager.default.removeItem(at: rawStreamingMicURL)
            }
        }

        // Persist retained audio before final ASR or summary work can fail.
        // Retention is best-effort and must not bypass ASR or session teardown.
        await onRecordingReady?(retainedRecordingURL, retainedRecordingWriterError)

        var micTailFinalized = false
        var systemTailFinalized = false
        // Without a live streaming session every chunk went through the selected model.
        let hadStreamingSession = micPartialSession() != nil || systemPartialSession() != nil
        if usesStreamingFinalTranscript {
            async let micRetirement: Void = micChunkCollector.waitUntilRetired()
            async let systemRetirement: Void = systemChunkCollector.waitUntilRetired()
            _ = await (micRetirement, systemRetirement)

            async let micTail = micPartialSession()?.finish()
            async let systemTail = systemPartialSession()?.finish()
            let (finalMicText, finalSystemText) = await (micTail, systemTail)
            micTailFinalized = finalMicText != nil
            systemTailFinalized = finalSystemText != nil
            if !systemTailFinalized { systemStreamingCoverageIsComplete.withLock { $0 = false } }
            if let finalMicText, let timing = lastChunkTiming {
                micSegments.append(contentsOf: Self.segmentsFromFinalizedText(finalMicText, timing: timing))
            }
            if let finalSystemText, let timing = lastSystemChunkTiming {
                systemSegments.append(contentsOf: Self.segmentsFromFinalizedText(finalSystemText, timing: timing))
            }
            stopPartialSessions()
        }

        // Recorded audio fills a tail the selected streaming backend could not finalize.
        if !micTailFinalized {
            let finalMicSegments = await transcribeMicChunk(
                rawURL: lastRawMicURL,
                chunkTiming: lastChunkTiming,
                isFinalChunk: true
            )
            micSegments.append(contentsOf: finalMicSegments)
        } else if let lastRawMicURL {
            try? FileManager.default.removeItem(at: lastRawMicURL)
        }

        if let lastSystemChunkURL {
            let chunkOffset = lastSystemChunkTiming?.startTimeSeconds ?? 0
            let chunkDuration = lastSystemChunkTiming?.durationSeconds ?? 0
            if !systemTailFinalized {
                fputs("[meeting] transcribing final system chunk (offset=\(String(format: "%.0f", chunkOffset))s)\n", stderr)
                do {
                    let result = try await transcriptionCoordinator.transcribeMeetingChunk(
                        at: lastSystemChunkURL,
                        backend: currentBackend(),
                        cohereLanguage: config.resolvedCohereLanguage,
                        tinyASRPack: config.resolvedTinyASRPack,
                        tinyASRLanguage: config.resolvedTinyASRLanguage,
                        bodhanLanguage: config.resolvedBodhanLanguage,
                        bodhanOutputMode: config.resolvedBodhanOutputMode,
                        whisperLanguage: config.resolvedWhisperLanguage,
                        qwen3AsrLanguage: config.resolvedQwen3AsrLanguage,
                        nemotronLanguage: config.resolvedNemotron35Language,
                        parakeetLanguage: config.resolvedParakeetLanguage,
                        appleSpeechLanguage: config.resolvedAppleSpeechLanguage
                    )
                    let normalizedSegments = normalizeSystemTranscription(
                        result: result,
                        startTime: chunkOffset,
                        endTime: chunkOffset + max(chunkDuration, 0.1)
                    )
                    if normalizedSegments.isEmpty {
                        systemChunkHealthTracker.noteEmptyChunk()
                    } else {
                        systemChunkHealthTracker.noteSuccessfulChunk()
                    }
                    systemSegments.append(contentsOf: normalizedSegments)
                } catch {
                    systemChunkHealthTracker.noteFailedChunk()
                    fputs("[meeting] final system chunk transcription failed: \(ContentPrivacy.shared.logDescription(error))\n", stderr)
                }
            }
            try? FileManager.default.removeItem(at: lastSystemChunkURL)
        }

        var diarizationSegments: [TimedSpeakerSegment]?
        if let systemAudioURL {
            // Run speaker diarization on system audio (batch post-processing)
            if let diarizationResult = try? await transcriptionCoordinator.diarizeSystemAudio(at: systemAudioURL, backend: currentBackend()) {
                diarizationSegments = diarizationResult
            }
        }

        var micDiarizationSegments: [TimedSpeakerSegment]?
        var micDiarizationError = micDiarizationSetupError
        if let micDiarizationURL {
            // In-person meetings: split the room mic into local speakers. Best-effort;
            // on failure the mic channel keeps its single "You" label.
            onProgress?(.diarizingSpeakers)
            do {
                let segments = try await transcriptionCoordinator.diarizeRecordedAudio(at: micDiarizationURL, backend: currentBackend())
                let speakerCount = Set(segments.map(\.speakerId)).count
                fputs("[meeting] mic diarization complete: \(segments.count) segments, \(speakerCount) speakers\n", stderr)
                micDiarizationSegments = segments
            } catch {
                micDiarizationError = error
                fputs("[meeting] mic diarization failed, keeping single mic speaker: \(ContentPrivacy.shared.logDescription(error))\n", stderr)
            }
        }

        micSegments.append(contentsOf: await micChunkCollector.closeAndDrainSortedSegments())
        micSegments.sort { lhs, rhs in
            if lhs.start == rhs.start {
                return lhs.text < rhs.text
            }
            return lhs.start < rhs.start
        }

        systemSegments.append(contentsOf: await systemChunkCollector.closeAndDrainSortedSegments())
        systemSegments.sort { lhs, rhs in
            if lhs.start == rhs.start {
                return lhs.text < rhs.text
            }
            return lhs.start < rhs.start
        }

        if let systemAudioURL,
           Self.shouldAttemptSystemRecovery(
               usesStreamingFinalTranscript: usesStreamingFinalTranscript,
               hasSystemSegments: !systemSegments.isEmpty,
               hasCompleteStreamingCoverage: config.resolvedMeetingLiveCaptionBackend == .appleSpeech
                   && systemStreamingCoverageIsComplete.withLock { $0 }
           ) {
            let systemRecovery = await repairSystemSegmentsIfNeeded(
                existingSystemSegments: systemSegments,
                systemAudioURL: systemAudioURL,
                meetingStart: meetingStart,
                endTime: endTime
            )
            switch systemRecovery {
            case .none:
                break
            case .append(let repairedSystemSegments):
                systemSegments.append(contentsOf: repairedSystemSegments)
                systemSegments.sort { lhs, rhs in
                    if lhs.start == rhs.start {
                        return lhs.text < rhs.text
                    }
                    return lhs.start < rhs.start
                }
            case .replace(let fallbackSystemSegments):
                systemSegments = fallbackSystemSegments.sorted { lhs, rhs in
                    if lhs.start == rhs.start {
                        return lhs.text < rhs.text
                    }
                    return lhs.start < rhs.start
                }
            }
        }

        fputs("[meeting] \(micSegments.count) mic chunks transcribed during meeting\n", stderr)
        fputs("[meeting] \(systemSegments.count) system chunks transcribed during meeting\n", stderr)

        let reconciledTranscriptInputs = TranscriptReconciler.reconcile(
            micTurns: micSegments,
            systemSegments: systemSegments,
            diarizationSegments: diarizationSegments,
            micDiarizationSegments: micDiarizationSegments
        )
        let protectedTranscriptInputs = reconciledTranscriptInputs

        let rosterSnapshot = await loadFreshSpeakerRosterSnapshot()
        let callScreenOCR = isCapturedScreenContextStillValid()
            ? MeetingSpeakerAttributionPipeline.formatCallScreenOCR(
                from: capturedSpeakerFrames,
                meetingStart: meetingStart
            )
            : ""

        let mixedModels = usesStreamingFinalTranscript && (!micTailFinalized || (lastSystemChunkURL != nil && !systemTailFinalized))
        let analyticsModel = mixedModels ? AnalyticsModel.catalog(provider: "mixed", model: "mixed")
            : .catalog(provider: finalBackend.backend, model: finalBackend.model)
        let transcriptHadFailures = micChunkHealthTracker.snapshot().failedChunkCount > 0
            || systemChunkHealthTracker.snapshot().failedChunkCount > 0
        let outputLanguage = finalTranscriptOutputLanguage()
        let mergedTranscript = ChineseTranscriptionOutput.apply(
            TranscriptFormatter.merge(
                micSegments: protectedTranscriptInputs.micSegments,
                systemSegments: protectedTranscriptInputs.systemSegments,
                diarizationSegments: protectedTranscriptInputs.diarizationSegments,
                micDiarizationSegments: protectedTranscriptInputs.micDiarizationSegments,
                meetingStart: meetingStart,
                outputLanguage: outputLanguage
            ),
            language: outputLanguage
        )

        var rawTranscript = TranscriptFormatter.applyingVocabulary(to: mergedTranscript, words: await finalVocabulary())

        let titleManualNotes = await manualNotesProvider?()
        let generatedTitle: String
        onProgress?(.generatingTitle)
        if let liveTitle = await userEditedLiveTitle() {
            generatedTitle = liveTitle
        } else if let calendarTitle = Self.calendarTitleCandidate(
            originalTitle: title,
            calendarEventID: calendarEventID
        ) {
            generatedTitle = calendarTitle
        } else if let autoTitle = await MeetingSummaryClient.generateTitle(
            transcript: rawTranscript,
            manualNotes: titleManualNotes,
            config: config
        ),
           !autoTitle.isEmpty {
            generatedTitle = autoTitle
        } else {
            generatedTitle = title
        }

        let rawVisualContext = await screenContextCollector.stopAndDrain()
        let capturedConsentGeneration = activeCapturedScreenContextGeneration()
        let isScreenContextStillValid = makeLiveScreenContextValidityCheck(capturedGeneration: capturedConsentGeneration)
        let screenContextEnabledBeforeSummary = isScreenContextStillValid()
        let visualContext = screenContextEnabledBeforeSummary ? rawVisualContext : ""
        let promptCallScreenOCR = screenContextEnabledBeforeSummary ? callScreenOCR : ""
        Self.logger.info("visual context drained chars=\(visualContext.count) includedInPrompt=\(!visualContext.isEmpty) useOCR=\(self.config.useCoreAudioTap)")
        fputs("[meeting] visual context drained chars=\(visualContext.count) includedInPrompt=\(!visualContext.isEmpty) useOCR=\(config.useCoreAudioTap)\n", stderr)
        onProgress?(.summarizingNotes)
        let participantNames = await participantNamesProvider?() ?? []
        // Read notes last: edits made during title generation or screen-context drain
        // must participate in this request, not the earlier title snapshot.
        let manualNotes = await manualNotesProvider?()
        let preAttributionTranscript = rawTranscript
        let formattedNotes: String
        var summaryFailureMessage: String? = nil
        var speakerAttributionResult = MeetingSpeakerAttributionResult.empty
        var summaryUsedScreenContext = false
        var summaryConsentGeneration: UInt64? = nil
        do {
            analytics.finish(transcriptHadFailures ? .partial : .success, model: analyticsModel)
            let allowContextForDispatch = isScreenContextStillValid()
            let dispatchedVisualContext = (allowContextForDispatch && !visualContext.isEmpty) ? visualContext : nil
            let dispatchedCallScreenOCR = (allowContextForDispatch && !promptCallScreenOCR.isEmpty) ? promptCallScreenOCR : nil
            let didDispatchScreenContext = dispatchedVisualContext != nil || dispatchedCallScreenOCR != nil
            let summaryOutput = try await MeetingSummaryClient.summarizeWithSpeakerAttribution(
                transcript: rawTranscript,
                meetingTitle: generatedTitle,
                config: config,
                template: templateSnapshot,
                existingNotes: nil,
                manualNotesToRetain: manualNotes,
                participantNames: participantNames,
                visualContext: dispatchedVisualContext,
                callScreenOCR: dispatchedCallScreenOCR,
                previousMeetingNotes: previousMeetingNotes,
                isScreenContextAllowed: isScreenContextStillValid
            )
            if didDispatchScreenContext && !isScreenContextStillValid() {
                // Consent was revoked while the screen-context summary request was in flight.
                // Discard screen-context-derived notes & speaker labels and fall back to transcript-only notes.
                let fallbackNotes = try await MeetingSummaryClient.summarize(
                    transcript: preAttributionTranscript,
                    meetingTitle: generatedTitle,
                    config: config,
                    template: templateSnapshot,
                    existingNotes: nil,
                    manualNotesToRetain: manualNotes,
                    participantNames: participantNames,
                    visualContext: nil,
                    callScreenOCR: nil,
                    previousMeetingNotes: previousMeetingNotes,
                    isScreenContextAllowed: { false }
                )
                formattedNotes = fallbackNotes
                summaryUsedScreenContext = false
                summaryConsentGeneration = nil
            } else {
                formattedNotes = summaryOutput.formattedNotes
                summaryUsedScreenContext = didDispatchScreenContext
                summaryConsentGeneration = didDispatchScreenContext ? capturedConsentGeneration : nil

                let isResumedSegment = isResumedSession || !rosterSnapshot.existingAttributions.isEmpty
                let applied = MeetingSpeakerAttributionPipeline.applySegmentLLMAttribution(
                    payload: summaryOutput.speakerAttribution,
                    rawTranscript: rawTranscript,
                    rosterEntries: rosterSnapshot.entries,
                    existingAttributions: rosterSnapshot.existingAttributions,
                    isResumedSegment: isResumedSegment,
                    segmentStart: meetingStart
                )
                rawTranscript = applied.updatedTranscript
                speakerAttributionResult = MeetingSpeakerAttributionResult(
                    speakerLabelOverrides: applied.appliedOverrides,
                    attributions: applied.attributions,
                    discoveredParticipants: applied.discoveredParticipants
                )
            }
        } catch {
            fputs("[meeting] summary generation failed: \(MeetingSummaryLog.category(for: error))\n", stderr)
            summaryFailureMessage = MeetingSummaryClient.notificationFailureMessage(for: error)
            formattedNotes = MeetingSummaryClient.summaryFailureNotes(
                transcript: rawTranscript,
                meetingTitle: generatedTitle,
                error: error
            )
        }

        let persistedConsentStillValid = isScreenContextStillValid()
        let persistedVisualContext = persistedConsentStillValid
            ? MeetingSpeakerAttributionPipeline.combinedVisualContext(
                screenContext: visualContext.isEmpty ? nil : visualContext,
                callScreenOCR: promptCallScreenOCR.isEmpty ? nil : promptCallScreenOCR
            )
            : nil
        let resultConsentGeneration = (persistedConsentStillValid && persistedVisualContext != nil)
            ? capturedConsentGeneration
            : nil

        let speakerLogger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.muesli.app", category: "SpeakerIdentification")
        let platformLabel = speakerCollectorDiagnostics.lastResolvedPlatform?.rawValue ?? "none"
        let bundleLabel = speakerCollectorDiagnostics.lastTargetBundleID ?? "none"
        speakerLogger.notice(
            "speaker_attribution_summary mode=llm_summarizer polls=\(speakerCollectorDiagnostics.pollsAttempted, privacy: .public) no_target=\(speakerCollectorDiagnostics.noTargetWindowCount, privacy: .public) frames=\(capturedSpeakerFrames.count, privacy: .public) ocr_chars=\(callScreenOCR.count, privacy: .public) platform=\(platformLabel, privacy: .public) target_bundle=\(bundleLabel, privacy: .public) diarized_segments=\(protectedTranscriptInputs.diarizationSegments?.count ?? 0, privacy: .public) roster_entries=\(rosterSnapshot.entries.count, privacy: .public) resolved=\(speakerAttributionResult.attributions.count, privacy: .public) discovered=\(speakerAttributionResult.discoveredParticipants.count, privacy: .public)"
        )
        if !speakerAttributionResult.attributions.isEmpty || !speakerAttributionResult.discoveredParticipants.isEmpty {
            fputs(
                "[meeting] LLM speaker attribution resolved \(speakerAttributionResult.attributions.count) speaker(s), discovered \(speakerAttributionResult.discoveredParticipants.count) participant(s) from \(capturedSpeakerFrames.count) frame(s)\n",
                stderr
            )
        }

        let systemCaptureSnapshot = (systemAudioRecorder as? SystemAudioDiagnosticsProviding)?.diagnosticsSnapshot
        diagnostics?.writeFinalReport(
            title: generatedTitle,
            startedAt: meetingStart,
            endedAt: endTime,
            rawTranscript: rawTranscript,
            rawMicURL: microphoneExclusions.hasExclusions ? nil : rawStreamingMicURL,
            systemAudioURL: systemAudioURL,
            systemCapture: systemCaptureSnapshot,
            micRecorder: meetingMicRecorder.diagnosticsSnapshot(),
            micHealth: micHealthTracker.snapshot(),
            aec: neuralAec.diagnosticsSnapshot,
            micChunks: micChunkHealthTracker.snapshot(),
            systemChunks: systemChunkHealthTracker.snapshot(),
            diarizationSegments: protectedTranscriptInputs.diarizationSegments,
            micDiarization: config.diarizeMicrophoneAudio
                ? MeetingSessionDiagnostics.MicDiarizationStats(
                    rawSegments: micDiarizationSegments,
                    error: micDiarizationError
                )
                : nil,
            protectedSystemSegmentCount: protectedTranscriptInputs.systemSegments.count
        )

        analytics.finish(transcriptHadFailures ? .partial : .success, model: analyticsModel)
        return MeetingSessionResult(
            title: generatedTitle,
            originalTitle: title,
            calendarEventID: calendarEventID,
            startTime: meetingStart,
            endTime: endTime,
            durationSeconds: max(endTime.timeIntervalSince(meetingStart), 0),
            rawTranscript: rawTranscript,
            formattedNotes: formattedNotes,
            retainedRecordingURL: retainedRecordingURL,
            retainedRecordingError: retainedRecordingWriterError,
            systemRecordingURL: systemAudioURL,
            templateSnapshot: templateSnapshot,
            visualContext: persistedVisualContext,
            screenContextConsentGeneration: resultConsentGeneration,
            usedScreenContextInSummary: summaryUsedScreenContext,
            summaryScreenContextConsentGeneration: summaryConsentGeneration,
            unattributedRawTranscript: preAttributionTranscript,
            systemAudioCaptureStatus: systemCaptureSnapshot?.analyticsStatus,
            speakerAttributions: speakerAttributionResult.attributions,
            discoveredParticipants: speakerAttributionResult.discoveredParticipants,
            summaryFailureMessage: summaryFailureMessage,
            transcriptionModelName: Self.transcriptionModelName(
                finalBackend: finalBackend,
                selected: selected,
                usedStreamingSession: usesStreamingFinalTranscript && hadStreamingSession,
                mixedModels: mixedModels
            )
        )
    }

    /// Names the model(s) behind the saved transcript. A streaming final
    /// transcript falls back to the selected model for any tail it could not
    /// finalize, and entirely when its session never started.
    static func transcriptionModelName(
        finalBackend: BackendOption,
        selected: BackendOption,
        usedStreamingSession: Bool,
        mixedModels: Bool
    ) -> String {
        guard usedStreamingSession, finalBackend.label != selected.label else { return selected.label }
        return mixedModels
            ? finalBackend.label + MeetingResumePolicy.modelNameSeparator + selected.label
            : finalBackend.label
    }

    static func calendarTitleCandidate(originalTitle: String, calendarEventID: String?) -> String? {
        guard calendarEventID != nil else { return nil }
        guard !originalTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return originalTitle
    }

    static func shouldAttemptSystemRecovery(
        usesStreamingFinalTranscript: Bool,
        hasSystemSegments: Bool,
        hasCompleteStreamingCoverage: Bool = false
    ) -> Bool {
        !usesStreamingFinalTranscript || (!hasSystemSegments && !hasCompleteStreamingCoverage)
    }

    private func userEditedLiveTitle() async -> String? {
        guard let candidate = await liveTitleProvider?() else { return nil }
        let trimmedCandidate = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedOriginal = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCandidate.isEmpty else { return nil }
        guard trimmedCandidate != trimmedOriginal else { return nil }
        return trimmedCandidate
    }

    private func appendFlushedStreamingMicOnQueue() {
        let flushed = neuralAec.flushStreamingMic()
        appendCleanedMicSamplesOnQueue(flushed)
    }

    /// Called by VAD on speech boundaries or max-duration fallback.
    /// Rotates the streaming mic file and sends the completed chunk for transcription.
    private func rotateChunk() {
        chunkRotationQueue.async { [weak self] in
            self?.rotateChunkOnQueue()
        }
    }

    private func rotateChunkOnQueue(atPauseBoundary: Bool = false) {
        guard atPauseBoundary || captureLifecycle.acceptsLiveSamples else { return }
        // A live file boundary leaves pending AEC frames for the next chunk.
        // Pause and stop explicitly drain the stream before closing it.
        guard let micChunkRecorder = rawMicChunkRecorder else { return }
        let rotation = micChunkRecorder.rotateFileReportingSwap()
        guard rotation.installedNewFile,
              let chunkTiming = chunkTimingTracker.rotate() else {
            return
        }
        let rawChunkURL = rotation.url

        #if DEBUG
        if let testingConsumeChunk {
            if let rawChunkURL {
                testingConsumeChunk("mic", rawChunkURL, chunkTiming)
                try? FileManager.default.removeItem(at: rawChunkURL)
            }
            return
        }
        #endif

        // Transcribe the completed chunk async
        let chunkOffset = chunkTiming.startTimeSeconds

        fputs("[meeting] rotating raw mic chunk at offset=\(String(format: "%.0f", chunkOffset))s\n", stderr)
        let segmentID = UUID()
        let partialSession = micPartialSession()
        partialSession?.markSegmentBoundary(id: segmentID)
        let task = Task { [weak self] () -> [SpeechSegment] in
            defer {
                if let rawChunkURL { try? FileManager.default.removeItem(at: rawChunkURL) }
            }
            guard let self else { return [] }
            return await Self.resolveChunkTranscript(timing: chunkTiming, finalizedText: {
                await self.appleStreamingText(session: partialSession, id: segmentID)
            }, recordedAudio: {
                await self.transcribeMicChunk(rawURL: rawChunkURL, chunkTiming: chunkTiming, isFinalChunk: false)
            })
        }
        let (registered, retireID) = micChunkCollector.add(task, id: segmentID)
        if registered {
            // Bind this frozen prefix to the collector ID because chunk tasks
            // may finish out of submission order.
            Task { [weak self] in
                let segments = await task.value
                guard let self else { return }
                let resolvedSegments = await self.segmentsUsingStreamingTranscript(
                    segments,
                    partialSession: self.micPartialSession(),
                    segmentID: retireID,
                    start: chunkOffset,
                    end: chunkOffset + max(chunkTiming.durationSeconds, 0.1)
                )
                guard self.micChunkCollector.retire(id: retireID, segments: resolvedSegments) else { return }
                self.commitMicPartialSegment(id: retireID)
                guard !resolvedSegments.isEmpty else { return }
                let displaySegments = Self.liveDisplaySegments(
                    resolvedSegments,
                    language: self.finalTranscriptOutputLanguage()
                )
                self.onChunkTranscribed?(displaySegments, "You")
            }
        } else {
            task.cancel()
            cleanupTemporaryChunkURLs(rawChunkURL)
        }
    }

    private func rotateSystemChunk() {
        chunkRotationQueue.async { [weak self] in
            self?.rotateSystemChunkOnQueue()
        }
    }

    private func rotateSystemChunkOnQueue(atPauseBoundary: Bool = false) {
        guard atPauseBoundary || captureLifecycle.acceptsLiveSamples else { return }
        guard let systemChunkRecorder else { return }
        let rotation = systemChunkRecorder.rotateFileReportingSwap()
        guard rotation.installedNewFile,
              let chunkTiming = systemChunkTimingTracker.rotate() else {
            return
        }
        let chunkURL = rotation.url

        #if DEBUG
        if let testingConsumeChunk {
            if let chunkURL {
                testingConsumeChunk("system", chunkURL, chunkTiming)
                try? FileManager.default.removeItem(at: chunkURL)
            }
            return
        }
        #endif

        let chunkOffset = chunkTiming.startTimeSeconds
        let chunkDuration = chunkTiming.durationSeconds
        fputs("[meeting] rotating system chunk at offset=\(String(format: "%.0f", chunkOffset))s\n", stderr)
        let segmentID = UUID()
        let partialSession = systemPartialSession()
        partialSession?.markSegmentBoundary(id: segmentID)
        let task = Task { [weak self] () -> [SpeechSegment] in
            defer {
                if let chunkURL { try? FileManager.default.removeItem(at: chunkURL) }
            }
            guard let self else { return [] }
            return await Self.resolveChunkTranscript(timing: chunkTiming, finalizedText: {
                await self.appleStreamingText(session: partialSession, id: segmentID)
            }, recordedAudio: {
                self.systemStreamingCoverageIsComplete.withLock { $0 = false }
                guard let chunkURL else { return [] }
                do {
                    let backend = self.currentBackend()
                    let result = try await self.transcriptionCoordinator.transcribeMeetingChunk(
                        at: chunkURL,
                        backend: backend,
                        cohereLanguage: config.resolvedCohereLanguage,
                        tinyASRPack: config.resolvedTinyASRPack,
                        tinyASRLanguage: config.resolvedTinyASRLanguage,
                        bodhanLanguage: config.resolvedBodhanLanguage,
                        bodhanOutputMode: config.resolvedBodhanOutputMode,
                        whisperLanguage: config.resolvedWhisperLanguage,
                        qwen3AsrLanguage: config.resolvedQwen3AsrLanguage,
                        nemotronLanguage: config.resolvedNemotron35Language,
                        parakeetLanguage: config.resolvedParakeetLanguage,
                        appleSpeechLanguage: config.resolvedAppleSpeechLanguage
                    )
                    if !result.text.isEmpty {
                        fputs("[meeting] system chunk transcribed: \"\(result.text.count) characters...\"\n", stderr)
                        let normalizedSegments = self.normalizeSystemTranscription(
                            result: result,
                            startTime: chunkOffset,
                            endTime: chunkOffset + max(chunkDuration, 0.1)
                        )
                        if normalizedSegments.isEmpty {
                            self.systemChunkHealthTracker.noteEmptyChunk()
                        } else {
                            self.systemChunkHealthTracker.noteSuccessfulChunk()
                        }
                        return normalizedSegments
                    }
                    self.systemChunkHealthTracker.noteEmptyChunk()
                } catch {
                    self.systemChunkHealthTracker.noteFailedChunk()
                    fputs("[meeting] system chunk transcription failed: \(ContentPrivacy.shared.logDescription(error))\n", stderr)
                }
                return []
            })
        }
        let (registered, retireID) = systemChunkCollector.add(task, id: segmentID)
        if registered {
            Task { [weak self] in
                let segments = await task.value
                guard let self else { return }
                let resolvedSegments = await self.segmentsUsingStreamingTranscript(
                    segments,
                    partialSession: self.systemPartialSession(),
                    segmentID: retireID,
                    start: chunkOffset,
                    end: chunkOffset + max(chunkDuration, 0.1)
                )
                guard self.systemChunkCollector.retire(id: retireID, segments: resolvedSegments) else { return }
                self.commitSystemPartialSegment(id: retireID)
                guard !resolvedSegments.isEmpty else { return }
                let displaySegments = Self.liveDisplaySegments(
                    resolvedSegments,
                    language: self.finalTranscriptOutputLanguage()
                )
                self.onChunkTranscribed?(displaySegments, "Others")
            }
        } else {
            task.cancel()
        }
    }

    private func setupRetainedRecordingWriterIfNeeded() {
        retainedRecordingWriter = nil
        retainedRecordingWriterError = nil

        guard config.meetingRecordingSavePolicy != .never else { return }

        do {
            retainedRecordingWriter = try MeetingRecordingWriter(
                destination: retainedRecordingDestination,
                recoveryReference: retainedRecordingRecoveryReference
            )
        } catch {
            retainedRecordingWriterError = error
            fputs("[meeting] failed to prepare retained recording writer: \(ContentPrivacy.shared.logDescription(error))\n", stderr)
        }
    }

    private func setupMicDiarizationRecorderIfNeeded() {
        micDiarizationSetupError = nil
        // A repeated start while capture is active must keep the live track;
        // stop and discard clear the recorder, so a new meeting starts with nil.
        guard micDiarizationRecorder == nil, config.diarizeMicrophoneAudio else { return }
        do {
            micDiarizationRecorder = try PCMChunkRecorder(directoryName: Self.micDiarizationDirectoryName)
        } catch {
            micDiarizationSetupError = error
            fputs("[meeting] failed to prepare mic diarization recorder: \(ContentPrivacy.shared.logDescription(error))\n", stderr)
        }
    }

    private func stopSystemAudioWatchdog() {
        inputObservationQueue.async { [inputObserver] in inputObserver.stop() }
        systemAudioWatchdog.finishMeeting()
    }

    private func prepareRealtimeAudioPipeline(vadManager: VadManager?) throws {
        rawMicChunkRecorder = try makeChunkRecorder(directoryName: "muesli-meeting-mic-chunks")
        systemChunkRecorder = try makeChunkRecorder(directoryName: "muesli-meeting-system-chunks")
        setupMicDiarizationRecorderIfNeeded()
        configureRealtimeAudioCallbacks(vadManager: vadManager)
    }

    private func makeChunkRecorder(directoryName: String) throws -> PCMChunkRecorder {
        #if DEBUG
        if let testingChunkWriteData {
            return try PCMChunkRecorder(directoryName: directoryName, writeData: testingChunkWriteData)
        }
        #endif
        return try PCMChunkRecorder(directoryName: directoryName)
    }

    private func reportRecordingWriteFailure(_ error: Error, source: String) {
        let shouldReport = recordingWriteFailureReported.withLock { reported in
            guard !reported else { return false }
            reported = true
            return true
        }
        guard shouldReport else { return }
        fputs("[meeting] recording write failed (\(source)): \(error)\n", stderr)
        onRecordingWriteFailure?(MeetingRecordingWriteFailure(source: source, underlyingError: error))
    }

    private func configureRealtimeAudioCallbacks(vadManager: VadManager?) {
        if let vadManager {
            let controller = StreamingVadController(vadManager: vadManager)
            controller.onChunkBoundary = { [weak self] in
                // Streaming VAD callbacks can arrive off-main; serialize chunk rotation explicitly.
                self?.chunkRotationQueue.async { [weak self] in
                    self?.rotateChunkOnQueue()
                }
            }
            controller.start()
            vadController = controller

            let systemController = StreamingVadController(vadManager: vadManager)
            systemController.onChunkBoundary = { [weak self] in
                // Streaming VAD callbacks can arrive off-main; serialize chunk rotation explicitly.
                self?.chunkRotationQueue.async { [weak self] in
                    self?.rotateSystemChunkOnQueue()
                }
            }
            systemController.start()
            systemVadController = systemController
        } else {
            vadController = nil
            systemVadController = nil
        }
        neuralAec.resetForStreaming()
        screenMicSpans = .init()
        meetingMicRecorder.onRawPCMSamples = { [weak self] samples in
            self?.enqueueRealtimeMicSamples(samples)
        }
        systemAudioRecorder.onPCMSamples = { [weak self] samples in
            self?.enqueueRealtimeSystemSamples(samples)
        }
        systemAudioRecorder.onWriteFailure = { [weak self] error in
            self?.reportRecordingWriteFailure(error, source: "system")
        }
    }

    private func enqueueRealtimeMicSamples(_ audio: MicrophoneCaptureAudio) {
        let rawSamples = audio.samples
        guard !rawSamples.isEmpty else { return }

        captureLifecycle.enqueueMicrophoneSamples(audio, on: chunkRotationQueue) { [weak self] in
            guard let self else { return }

            if self.capturePhase.acceptsSamples {
                let healthSnapshot = self.micHealthTracker.noteRawMicSamples(rawSamples)
                self.onMicHealthChanged?(healthSnapshot)
                self.micRecoveryCoordinator.process(healthSnapshot)
                if rawSamples.contains(where: { abs(Int($0)) > 500 }),
                   self.systemAudioSilenceMonitor.noteMicSpeech() {
                    self.onSystemAudioSilenceWarningChanged?(true)
                }
            }

            let floatSamples = self.microphoneExclusions.redact(audio).samples.map { Float($0) / 32767.0 }

            // AEC: clean mic using position-aligned system reference
            self.screenMicSpans.append(start: audio.startFrame, count: rawSamples.count)
            let cleanedFloat = self.neuralAec.processStreamingMic(floatSamples)
            self.appendCleanedMicSamplesOnQueue(cleanedFloat)
        }
    }

    private func enqueueRealtimeSystemSamples(_ samples: [Int16]) {
        guard !samples.isEmpty else { return }

        if !isPaused, samples.contains(where: { abs(Int($0)) > 500 }) {
            speakerObservationCollector.noteRemoteSpeechActivity()
        }

        let screenStart = MicrophoneCaptureAudio.frame(atHostTime: mach_absolute_time()) - Int64(samples.count)
        captureLifecycle.enqueueSystemSamples(on: chunkRotationQueue) { [weak self] in
            guard let self else { return }

            let healthSnapshot = self.micHealthTracker.noteSystemSamples(samples)
            self.onMicHealthChanged?(healthSnapshot)
            self.micRecoveryCoordinator.process(healthSnapshot)
            if samples.contains(where: { $0 != 0 }),
               self.systemAudioSilenceMonitor.noteNonZeroSystemAudio() {
                self.onSystemAudioSilenceWarningChanged?(false)
            }
            self.screenAudioSink?(samples, false, screenStart)
            self.retainedRecordingWriter?.appendSystem(samples)
            if let error = self.systemChunkRecorder?.append(samples) {
                self.reportRecordingWriteFailure(error, source: "system")
            }
            self.systemChunkTimingTracker.append(sampleCount: samples.count)
            self.recordedAudioTimeline.withLock { $0.systemSamples += Int64(samples.count) }

            let floatSamples = samples.map { Float($0) / 32767.0 }
            self.feedSystemPartialSession(floatSamples)
            self.neuralAec.feedSystemSamples(floatSamples)
            let cleanedFloat = self.neuralAec.processStreamingMic([])
            self.appendCleanedMicSamplesOnQueue(cleanedFloat)

            if let systemVadController = self.systemVadController {
                systemVadController.processAudio(floatSamples)
            }
        }
    }

    private func appendCleanedMicSamplesOnQueue(_ cleanedFloat: [Float]) {
        guard !cleanedFloat.isEmpty else { return }
        // Single funnel for all AEC'd mic audio — the streaming partial tail
        // must consume exactly the stream the mic chunks record.
        let cleanedInt16 = cleanedFloat.map { sample -> Int16 in
            Int16(max(-1.0, min(1.0, sample)) * 32767)
        }
        // Retain the same mic stream as transcription, including delayed AEC
        // output and pause/stop flushes. Mixing raw mic here would duplicate
        // speaker playback already present in the system track.
        for block in screenMicSpans.consume(cleanedInt16) {
            let samples = microphoneExclusions.redact(.init(samples: block.samples,
                startFrame: block.start, admitted: true)).samples
            let sanitizedFloat = samples.map { Float($0) / 32767.0 }
            feedMicPartialSession(sanitizedFloat)
            vadController?.processAudio(sanitizedFloat)
            screenAudioSink?(samples, true, block.start)
            retainedRecordingWriter?.appendMic(samples)
            if let error = rawMicChunkRecorder?.append(samples) {
                reportRecordingWriteFailure(error, source: "mic")
            }
            if let error = micDiarizationRecorder?.append(samples) {
                reportRecordingWriteFailure(error, source: "mic diarization")
            }
            chunkTimingTracker.append(sampleCount: samples.count)
            recordedAudioTimeline.withLock { $0.micSamples += Int64(samples.count) }
            diagnostics?.appendCleanedMicSamples(samples)
        }
    }

    private func transcribeMicChunk(
        rawURL: URL?,
        chunkTiming: MeetingChunkTimingSnapshot?,
        isFinalChunk: Bool
    ) async -> [SpeechSegment] {
        defer {
            cleanupTemporaryChunkURLs(rawURL)
        }

        guard let chunkTiming, let rawURL else { return [] }

        let chunkOffset = chunkTiming.startTimeSeconds
        let chunkDuration = chunkTiming.durationSeconds
        let logPrefix = isFinalChunk ? "[meeting] transcribing final mic chunk" : "[meeting] transcribing mic chunk"

        return await transcribeMicChunk(
            at: rawURL,
            chunkOffset: chunkOffset,
            chunkDuration: chunkDuration,
            logPrefix: logPrefix
        ) ?? []
    }

    private func transcribeMicChunk(
        at url: URL,
        chunkOffset: TimeInterval,
        chunkDuration: TimeInterval,
        logPrefix: String
    ) async -> [SpeechSegment]? {
        fputs("\(logPrefix) (offset=\(String(format: "%.0f", chunkOffset))s, source=raw)\n", stderr)
        do {
            let result = try await transcriptionCoordinator.transcribeMeetingChunk(
                at: url,
                backend: currentBackend(),
                cohereLanguage: config.resolvedCohereLanguage,
                tinyASRPack: config.resolvedTinyASRPack,
                tinyASRLanguage: config.resolvedTinyASRLanguage,
                bodhanLanguage: config.resolvedBodhanLanguage,
                bodhanOutputMode: config.resolvedBodhanOutputMode,
                whisperLanguage: config.resolvedWhisperLanguage,
                qwen3AsrLanguage: config.resolvedQwen3AsrLanguage,
                nemotronLanguage: config.resolvedNemotron35Language,
                parakeetLanguage: config.resolvedParakeetLanguage,
                appleSpeechLanguage: config.resolvedAppleSpeechLanguage
            )
            if !result.text.isEmpty {
                fputs("[meeting] mic chunk transcribed (raw): \"\(result.text.count) characters...\"\n", stderr)
                let normalizedSegments = MicTurnNormalizer.normalize(
                    result: result,
                    startTime: chunkOffset,
                    endTime: chunkOffset + max(chunkDuration, 0.1)
                )
                if normalizedSegments.isEmpty {
                    micChunkHealthTracker.noteEmptyChunk()
                } else {
                    micChunkHealthTracker.noteSuccessfulChunk()
                }
                return normalizedSegments
            }
            micChunkHealthTracker.noteEmptyChunk()
            return []
        } catch {
            micChunkHealthTracker.noteFailedChunk()
            fputs("[meeting] mic chunk transcription failed (raw): \(ContentPrivacy.shared.logDescription(error))\n", stderr)
            return nil
        }
    }

    private func cleanupTemporaryChunkURLs(_ urls: URL?...) {
        urls.compactMap { $0 }.forEach { url in
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func normalizeSystemTranscription(
        result: SpeechTranscriptionResult,
        startTime: TimeInterval,
        endTime: TimeInterval
    ) -> [SpeechSegment] {
        SystemTurnNormalizer.normalize(
            result: result,
            startTime: startTime,
            endTime: endTime
        )
    }

    private func durationSeconds(from start: Date, to end: Date) -> Double {
        max(end.timeIntervalSince(start), 0)
    }

    private func repairSystemSegmentsIfNeeded(
        existingSystemSegments: [SpeechSegment],
        systemAudioURL: URL,
        meetingStart: Date,
        endTime: Date
    ) async -> MeetingTranscriptRecoveryResult {
        let totalDuration = durationSeconds(from: meetingStart, to: endTime)

        guard let vadManager = await transcriptionCoordinator.getVadManager() else {
            if existingSystemSegments.isEmpty {
                return .replace(await fallbackToFullSessionSystemTranscription(
                    systemAudioURL: systemAudioURL,
                    meetingDuration: totalDuration
                ))
            }
            return .none
        }

        do {
            let samples = try AudioConverter().resampleAudioFile(systemAudioURL)
            let speechSegments = try await vadManager.segmentSpeech(
                samples,
                config: VadSegmentationConfig(maxSpeechDuration: 10.0, speechPadding: 0.15)
            )
            let health = MeetingTranscriptHealthMonitor.evaluate(
                existingSegments: existingSystemSegments,
                offlineSpeechSegments: speechSegments,
                chunkHealth: systemChunkHealthTracker.snapshot()
            )
            fputs("[meeting] system \(health.summaryLine.dropFirst("[meeting] ".count))\n", stderr)

            switch health.action {
            case .accept:
                return .none
            case .fullFallback(let reason):
                fputs("[meeting] transcript health triggered full system fallback: \(reason)\n", stderr)
                return .replace(await fallbackToFullSessionSystemTranscription(
                    systemAudioURL: systemAudioURL,
                    meetingDuration: totalDuration
                ))
            case .selectiveRepair(let repairSegments):
                guard !repairSegments.isEmpty else { return .none }

                fputs("[meeting] repairing \(repairSegments.count) uncovered system speech regions\n", stderr)

                var repairedSegments: [SpeechSegment] = []
                for speechSegment in repairSegments {
                    let startSample = max(0, speechSegment.startSample(sampleRate: VadManager.sampleRate))
                    let endSample = min(samples.count, speechSegment.endSample(sampleRate: VadManager.sampleRate))
                    guard endSample > startSample else { continue }

                    let segmentURL = try WavWriter.writeTemporaryWAV(
                        samples: Array(samples[startSample..<endSample]),
                        directoryName: "muesli-meeting-mic-repair"
                    )
                    defer { try? FileManager.default.removeItem(at: segmentURL) }

                    do {
                        let result = try await transcriptionCoordinator.transcribeMeeting(
                            at: segmentURL,
                            backend: currentBackend(),
                            cohereLanguage: config.resolvedCohereLanguage,
                            tinyASRPack: config.resolvedTinyASRPack,
                            tinyASRLanguage: config.resolvedTinyASRLanguage,
                            bodhanLanguage: config.resolvedBodhanLanguage,
                            bodhanOutputMode: config.resolvedBodhanOutputMode,
                            whisperLanguage: config.resolvedWhisperLanguage,
                            qwen3AsrLanguage: config.resolvedQwen3AsrLanguage,
                            nemotronLanguage: config.resolvedNemotron35Language,
                            parakeetLanguage: config.resolvedParakeetLanguage,
                            appleSpeechLanguage: config.resolvedAppleSpeechLanguage
                        )
                        repairedSegments.append(contentsOf: normalizeSystemTranscription(
                            result: result,
                            startTime: speechSegment.startTime,
                            endTime: speechSegment.endTime
                        ))
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch let error where BodhanDecodingPolicy.isTokenLimitError(error) {
                        try Task.checkCancellation()
                        fputs("[meeting] system repair skipped looping Bodhan slice (\(String(format: "%.1f", speechSegment.startTime))–\(String(format: "%.1f", speechSegment.endTime))s)\n", stderr)
                        continue
                    } catch {
                        try Task.checkCancellation()
                        throw error
                    }
                }
                return repairedSegments.isEmpty ? .none : .append(repairedSegments)
            }
        } catch {
            fputs("[meeting] system repair pass failed: \(ContentPrivacy.shared.logDescription(error))\n", stderr)
            if existingSystemSegments.isEmpty {
                return .replace(await fallbackToFullSessionSystemTranscription(
                    systemAudioURL: systemAudioURL,
                    meetingDuration: totalDuration
                ))
            }
            return .none
        }
    }

    private func fallbackToFullSessionSystemTranscription(
        systemAudioURL: URL,
        meetingDuration: Double
    ) async -> [SpeechSegment] {
        fputs("[meeting] no system chunks survived, falling back to full-session system transcription\n", stderr)
        do {
            let result = try await transcriptionCoordinator.transcribeMeeting(
                at: systemAudioURL,
                backend: currentBackend(),
                cohereLanguage: config.resolvedCohereLanguage,
                tinyASRPack: config.resolvedTinyASRPack,
                tinyASRLanguage: config.resolvedTinyASRLanguage,
                bodhanLanguage: config.resolvedBodhanLanguage,
                bodhanOutputMode: config.resolvedBodhanOutputMode,
                whisperLanguage: config.resolvedWhisperLanguage,
                qwen3AsrLanguage: config.resolvedQwen3AsrLanguage,
                nemotronLanguage: config.resolvedNemotron35Language,
                parakeetLanguage: config.resolvedParakeetLanguage,
                appleSpeechLanguage: config.resolvedAppleSpeechLanguage
            )
            return normalizeSystemTranscription(
                result: result,
                startTime: 0,
                endTime: meetingDuration
            )
        } catch {
            fputs("[meeting] full-session system fallback transcription failed: \(ContentPrivacy.shared.logDescription(error))\n", stderr)
            return []
        }
    }
}
