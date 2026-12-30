import AVFoundation
import ApplicationServices
import CoreAudio
import SwiftUI
import MuesliCore

struct OnboardingView: View {
    let controller: MuesliController
    let appState: AppState

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var analytics: AnalyticsAttempt?
    @State private var currentStep: Int
    @State private var userName: String
    @State private var selectedUseCase: OnboardingUseCase
    @State private var selectedBackend: BackendOption
    @State private var selectedCohereLanguage: CohereTranscribeLanguage
    @State private var summaryBackend: MeetingSummaryBackendOption = .chatGPT
    @State private var apiKey = ""
    @State private var anthropicWorkspaceID = ""
    @State private var isSigningInChatGPT = false
    @State private var chatGPTSignInDone = false
    @State private var chatGPTSignInError: String?
    @State private var isSigningInOpenRouter = false
    @State private var openRouterSignInDone = false
    @State private var openRouterSignInError: String?
    @State private var isEnteringOpenRouterAPIKey = false
    @State private var claudeCodeAuthStatus: ClaudeCodeAuthenticationStatus?
    @State private var claudeCodeSignInError: String?
    @State private var isWaitingForClaudeCodeSignIn = false

    // Permission states — polled from OS every second
    @State private var micGranted = false
    @State private var accessibilityGranted = false
    @State private var inputMonitoringGranted = false
    @State private var screenRecordingGranted = false
    @State private var systemAudioGranted = false
    @State private var systemAudioPermission = SystemAudioPermissionCheck()
    @State private var permissionPollTimer: Timer?
    @State private var grantingPermissionName: String?
    @State private var nativePermissionPromptName: String?
    @State private var recentlyGrantedPermissionName: String?
    @State private var permissionAdvanceTask: Task<Void, Never>?
    @State private var permissionAdvanceGeneration: UUID?
    @State private var hasCompletedPermissionsStep: Bool
    @State private var selectionBeforeEverything: OnboardingUseCase?

    // Hotkey recorder
    @State private var selectedHotkey: HotkeyConfig
    @State private var selectedActivation: HotkeyMonitor.CombinationActivation
    @State private var keyboardReady = false

    // Model selection
    @State private var showMoreModels = false

    // Dictation test
    @State private var isDictationTesting = false
    @State private var isDictationTestMonitorActive = false
    @State private var dictationTestResult: String?
    @State private var dictationTestDraft = ""
    @State private var dictationTestError: String?
    @State private var micMonitor = OnboardingMicLevelMonitor()
    @State private var audioInputDevices: [AudioInputDeviceInfo] = []

    // External app migration
    @State private var detectedExternalApps: [DetectedExternalApp] = []
    @State private var hasPotentialExternalApps: Bool
    @State private var hasLoadedExternalAppPayloads = false
    @State private var hasScannedExternalApps = false
    @State private var externalAppScanTask: Task<Void, Never>?
    @State private var externalAppImportStates: [ExternalDictationAppKind: ExternalAppImportState] = [:]
    @State private var externalAppImportTasks: [ExternalDictationAppKind: Task<Void, Never>] = [:]
    @State private var externalAppImportAllTask: Task<Void, Never>?
    @State private var expandedExternalApps: Set<ExternalDictationAppKind> = []
    @State private var externalAppImportSelections: [ExternalDictationAppKind: ExternalAppImportSelection] = [:]
    @State private var externalShortcutResolution = ExternalShortcutConflictResolver.Resolution(
        defaultSelections: [:],
        conflictsByApp: [:]
    )
    @State private var isPresentingGranolaImport = false
    @State private var isModelStillDownloading = false
    @State private var modelReadyBackend: BackendOption?
    @State private var modelDownloadBackend: BackendOption?
    @State private var pendingDownloadCancellation: Task<Void, Never>?
    @State private var modelDownloadTask: Task<Void, Never>?
    @State private var modelDownloadGeneration = UUID()
    @State private var modelDownloadProgress: Double?
    @State private var modelDownloadSnapshot: ModelDownloadProgress?
    @State private var isModelPreparingAfterDownload = false
    @State private var modelDownloadStatus: String?
    @State private var modelDownloadError: String?
    @State private var modelReadyIndicatorBackend: BackendOption?
    @State private var modelReadyIndicatorTask: Task<Void, Never>?

    @State private var hasFinishedOnboarding = false

    static let permissionsStep = OnboardingFlow.Step.permissions.rawValue
    static let dictationTestStep = OnboardingFlow.dictationTestStep
    private static let bundledMuesliLogo: NSImage = {
        if let url = Bundle.main.url(forResource: "muesli_app_icon", withExtension: "png"),
           let image = NSImage(contentsOf: url) {
            return image
        }
        return NSApplication.shared.applicationIconImage
    }()

    private var hasDetectedExternalApps: Bool {
        hasLoadedExternalAppPayloads ? !detectedExternalApps.isEmpty : hasPotentialExternalApps
    }

    private var currentPermissionAdvanceAction: OnboardingFlow.PermissionAdvanceAction {
        OnboardingFlow.permissionAdvanceAction(
            for: selectedUseCase,
            currentStepIndex: currentStepIndex,
            orderedStepCount: orderedSteps.count,
            hasCompletedPermissionsStep: hasCompletedPermissionsStep,
            hadPushToTalkPermissionsAtLaunch: controller.hadPushToTalkPermissionsAtLaunch(for: selectedUseCase)
        )
    }

    private var orderedSteps: [Int] {
        OnboardingFlow.orderedSteps(for: selectedUseCase, includeImportApps: hasDetectedExternalApps)
    }

    private var currentStepIndex: Int {
        OnboardingFlow.stepIndex(currentStep, for: selectedUseCase, includeImportApps: hasDetectedExternalApps)
    }

    private var totalSteps: Int {
        orderedSteps.count
    }

    private var onboardingModelDescription: String {
        "Start with a fast local model. Larger models can download while you continue setup."
    }

    init(
        controller: MuesliController,
        appState: AppState,
        initialStep: Int = 0,
        initialUserName: String = "",
        initialBackend: BackendOption = BackendOption.onboardingDefault,
        initialCohereLanguage: CohereTranscribeLanguage = CohereTranscribeLanguage.defaultLanguage,
        initialHotkey: HotkeyConfig = .default,
        initialActivation: HotkeyMonitor.CombinationActivation? = nil,
        initialSystemAudioRequested: Bool = false,
        initialUseCase: OnboardingUseCase = .dictation,
        initialSummaryBackend: MeetingSummaryBackendOption = .chatGPT,
        initialModelDownloadProgress: Double? = nil,
        initialModelDownloadStatus: String? = nil
    ) {
        self.controller = controller
        self.appState = appState
        // Pre-populate permission states so resumed onboarding reflects grants
        // that happened before the deliberate restart.
        let initialMicGranted = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        let initialAccessibilityGranted = AXIsProcessTrusted()
        let initialInputMonitoringGranted = CGPreflightListenEventAccess()
        let initialScreenRecordingGranted = CGPreflightScreenCaptureAccess()
        let initialSystemAudioGranted = initialSystemAudioRequested
        let initialPermissions = OnboardingPermissionSnapshot(
            microphone: initialMicGranted,
            accessibility: initialAccessibilityGranted,
            inputMonitoring: initialInputMonitoringGranted,
            systemAudio: initialSystemAudioGranted,
            screenRecording: initialScreenRecordingGranted
        )
        let permissionGatedInitialStep = OnboardingPermissionGate.resumeStep(
            requestedStep: initialStep,
            permissions: initialPermissions,
            useCase: initialUseCase,
            permissionsStep: Self.permissionsStep,
            dictationTestStep: Self.dictationTestStep,
            useCoreAudioTap: appState.config.useCoreAudioTap
        )
        let sanitizedInitialBackend = BackendOption.resolvedOnboardingBackend(initialBackend)
        let modelGatedInitialStep = OnboardingFlow.modelGatedResumeStep(
            requestedStep: permissionGatedInitialStep,
            initialBackend: initialBackend,
            resolvedBackend: sanitizedInitialBackend
        )
        let effectiveInitialStep = OnboardingFlow.initialNormalizedStep(modelGatedInitialStep, for: initialUseCase)

        _currentStep = State(initialValue: effectiveInitialStep)
        _hasPotentialExternalApps = State(initialValue: effectiveInitialStep == OnboardingFlow.Step.importApps.rawValue)
        _hasCompletedPermissionsStep = State(initialValue: OnboardingFlow.hasCompletedPermissionsStep(
            resumingAt: effectiveInitialStep
        ))
        _userName = State(initialValue: initialUserName)
        _selectedUseCase = State(initialValue: initialUseCase)
        _selectedBackend = State(initialValue: sanitizedInitialBackend)
        _showMoreModels = State(initialValue: BackendOption.onboardingOther.contains(sanitizedInitialBackend))
        _selectedCohereLanguage = State(initialValue: initialCohereLanguage)
        _selectedHotkey = State(initialValue: initialHotkey)
        _selectedActivation = State(initialValue: initialActivation ?? (initialHotkey.isCombination ? appState.config.dictationCombinationActivation : .pushToTalk))
        let claudeCodeInstalled = ClaudeCodeSummarizer.executableURL(
            configuredPath: appState.config.claudeCodeExecutablePath
        ) != nil
        _summaryBackend = State(initialValue:
            initialSummaryBackend == .claudeCode && !claudeCodeInstalled ? .chatGPT : initialSummaryBackend
        )
        _anthropicWorkspaceID = State(initialValue: appState.config.anthropicWorkspaceID)
        _modelDownloadProgress = State(initialValue: sanitizedInitialBackend == initialBackend ? initialModelDownloadProgress : nil)
        _modelDownloadStatus = State(initialValue: sanitizedInitialBackend == initialBackend ? initialModelDownloadStatus : nil)
        _micGranted = State(initialValue: initialMicGranted)
        _accessibilityGranted = State(initialValue: initialAccessibilityGranted)
        _inputMonitoringGranted = State(initialValue: initialInputMonitoringGranted)
        _screenRecordingGranted = State(initialValue: initialScreenRecordingGranted)
        _systemAudioGranted = State(initialValue: initialSystemAudioGranted)
    }

    var body: some View {
        VStack(spacing: 0) {
            if shouldShowModelDownloadIndicator && currentStep != Self.dictationTestStep {
                modelDownloadBanner
                Divider().background(MuesliTheme.surfaceBorder)
            }

            Group {
                switch currentStep {
                case 0: welcomeStep
                case 1: modelStep
                case 2: hotkeyStep
                case 3: permissionsStep
                case 4: dictationTestStep
                case 5: meetingSummaryStep
                case 6: calendarAccessStep
                case 7: importAppsStep
                default: EmptyView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider().background(MuesliTheme.surfaceBorder)

            // Bottom bar
            HStack {
                HStack(spacing: 6) {
                    ForEach(Array(orderedSteps.enumerated()), id: \.offset) { _, step in
                        Circle()
                            .fill(step == currentStep ? MuesliTheme.accent : MuesliTheme.textTertiary)
                            .frame(width: 7, height: 7)
                    }
                }

                Spacer()

                HStack(spacing: MuesliTheme.spacing12) {
                    if canGoBack {
                        skipButton("Back") {
                            goToPreviousStep()
                        }
                        .disabled(isAnyExternalAppImportInProgress)
                    }

                    primaryButton
                }
            }
            .padding(.horizontal, MuesliTheme.spacing32)
            .padding(.vertical, MuesliTheme.spacing16)
        }
        .background(MuesliTheme.backgroundBase)
        .onAppear {
            if analytics == nil { analytics = AnalyticsAttempt(.onboarding) }
            saveProgress(atStep: currentStep)
            scanExternalAppsIfNeeded()
        }
        .onDisappear {
            micMonitor.stop()
            cancelExternalAppMigrationTasks()
            analytics?.finish(controller.appState.config.hasCompletedOnboarding ? .success : .cancelled)
            analytics = nil
        }
        .onChange(of: currentStep) { previous, step in
            let prevIndex = OnboardingFlow.stepIndex(previous, for: selectedUseCase, includeImportApps: hasDetectedExternalApps)
            let nextIndex = OnboardingFlow.stepIndex(step, for: selectedUseCase, includeImportApps: hasDetectedExternalApps)
            if nextIndex > prevIndex {
                let stage: AnalyticsValue
                switch OnboardingFlow.Step(rawValue: previous) {
                case .welcome: stage = .welcome
                case .model: stage = .models
                case .permissions, .calendarAccess: stage = .permission
                case .hotkey, .importApps: stage = .setup
                case .dictationTest: stage = .capture
                case .meetingSummary: stage = .generation
                case nil: stage = .unknown
                }
                ProductAnalytics.event(.onboarding, .step_finished, outcome: .success, fields: [.stage: stage])
            }
            saveProgress(atStep: step)
        }
        .onChange(of: userName) { _, _ in
            saveProgress(atStep: currentStep)
        }
        .onChange(of: selectedUseCase) { previousUseCase, newUseCase in
            if previousUseCase != newUseCase {
                hasCompletedPermissionsStep = false
            }
            if !orderedSteps.contains(currentStep) {
                currentStep = OnboardingFlow.normalizedStep(
                    currentStep,
                    for: selectedUseCase,
                    includeImportApps: hasDetectedExternalApps
                )
            }
            resetModelDownloadForBackendChange()
            saveProgress(atStep: currentStep)
        }
        .onChange(of: selectedBackend) { _, _ in
            resetModelDownloadForBackendChange()
            saveProgress(atStep: currentStep)
        }
        .onChange(of: selectedCohereLanguage) { _, _ in
            saveProgress(atStep: currentStep)
        }
        .onChange(of: modelReadyBackend) { _, _ in
            startDictationTestMonitorIfReady()
        }
        .onChange(of: isModelStillDownloading) { _, _ in
            startDictationTestMonitorIfReady()
        }
        .font(MuesliTheme.body())
        .sheet(isPresented: $isPresentingGranolaImport) {
            GranolaImportView(
                controller: controller,
                onImported: { report in
                    let summary = ExternalAppMigrationLifecycle.granolaOutcomeSummary(importedCount: report.imported)
                    MuesliMotion.perform(.easeInOut(duration: 0.2)) {
                        externalAppImportStates[.granola] = .imported(summary)
                    }
                },
                onRemindLater: {
                    controller.scheduleGranolaImportReminder()
                }
            )
        }
    }

    // MARK: - Primary Button

    @ViewBuilder
    private var primaryButton: some View {
        switch currentStep {
        case 0:
            onboardingButton("Continue", enabled: !userName.trimmingCharacters(in: .whitespaces).isEmpty) {
                goToNextStep()
            }
        case 1:
            onboardingButton(selectedBackend.isDownloaded ? "Continue" : "Download & Continue", enabled: selectedBackend.isCompatible()) {
                startDownload()
            }
        case 2:
            onboardingButton("Continue", enabled: keyboardReady) {
                goToNextStep()
            }
        case 3:
            let action = currentPermissionAdvanceAction
            let title = action == .restartForDictationTest
                ? "Restart & Test"
                : (currentStepIndex == orderedSteps.count - 1 ? "Finish" : "Continue")
            HStack(spacing: MuesliTheme.spacing12) {
                skipButton("Set up later") { finishOnboarding(withKey: false) }
                onboardingButton(title, enabled: requiredPermissionsGranted) {
                    advancePastPermissions()
                }
            }
        case 4:
            let hasNextStep = currentStepIndex < orderedSteps.count - 1
            if dictationTestResult != nil {
                onboardingButton(hasNextStep ? "Continue" : "Finish", enabled: true) {
                    if hasNextStep {
                        goToNextStep()
                    } else {
                        finishOnboarding(withKey: false)
                    }
                }
            } else {
                HStack(spacing: MuesliTheme.spacing12) {
                    skipButton {
                        if hasNextStep {
                            goToNextStep()
                        } else {
                            finishOnboarding(withKey: false)
                        }
                    }
                    onboardingButton(hasNextStep ? "Continue" : "Finish", enabled: false) {
                        if hasNextStep {
                            goToNextStep()
                        } else {
                            finishOnboarding(withKey: false)
                        }
                    }
                }
            }
        case 5:
            let hasResolvedEnvironmentKey: Bool = {
                var previewConfig = appState.config
                previewConfig.openAIAPIKey = ""
                previewConfig.anthropicAPIKey = ""
                previewConfig.geminiAPIKey = ""
                switch summaryBackend {
                case .openAI: return !MeetingSummaryClient.resolvedOpenAIAPIKey(config: previewConfig).isEmpty
                case .anthropic: return !MeetingSummaryClient.resolvedAnthropicAPIKey(config: previewConfig).isEmpty
                case .gemini: return !MeetingSummaryClient.resolvedGeminiAPIKey(config: previewConfig).isEmpty
                default: return false
                }
            }()
            let canContinueSummary = OnboardingFlow.canContinueMeetingSummary(
                backend: summaryBackend,
                apiKey: apiKey,
                isChatGPTAuthenticated: appState.isChatGPTAuthenticated || chatGPTSignInDone,
                isOpenRouterAuthenticated: appState.isOpenRouterAuthenticated || openRouterSignInDone,
                claudeCodeAuthStatus: claudeCodeAuthStatus,
                hasResolvedEnvironmentKey: hasResolvedEnvironmentKey
            )
            HStack(spacing: MuesliTheme.spacing12) {
                skipButton {
                    if summaryBackend == .claudeCode && claudeCodeAuthStatus != .signedIn {
                        summaryBackend = .chatGPT
                    }
                    goToNextStep()
                }
                onboardingButton("Continue", enabled: canContinueSummary) {
                    goToNextStep()
                }
            }
        case 6:
            onboardingButton("Finish", enabled: true) {
                finishOnboarding(withKey: true)
            }
        case 7:
            let hasNextStep = currentStepIndex < orderedSteps.count - 1
            let pendingDirect = ExternalAppMigrationLifecycle.pendingDirectImportApps(
                in: detectedExternalApps,
                states: externalAppImportStates
            )
            HStack(spacing: MuesliTheme.spacing12) {
                if pendingDirect.count >= 2 {
                    skipButton("Import all") {
                        importAllPendingExternalApps()
                    }
                    .disabled(isAnyExternalAppImportInProgress)
                }
                onboardingButton(
                    hasNextStep ? "Continue" : "Finish",
                    enabled: ExternalAppMigrationLifecycle.canNavigate(
                        states: externalAppImportStates,
                        isPresentingGuidedImport: isPresentingGranolaImport
                    )
                ) {
                    if hasNextStep {
                        goToNextStep()
                    } else {
                        finishOnboarding(withKey: false)
                    }
                }
            }
        default:
            EmptyView()
        }
    }

    private func goToNextStep() {
        guard currentStepIndex < orderedSteps.count - 1 else { return }
        MuesliMotion.perform(.easeInOut(duration: 0.2)) {
            currentStep = orderedSteps[currentStepIndex + 1]
        }
    }

    private func goToPreviousStep() {
        guard currentStepIndex > 0 else { return }
        MuesliMotion.perform(.easeInOut(duration: 0.2)) {
            currentStep = orderedSteps[currentStepIndex - 1]
        }
    }

    @ViewBuilder
    private func onboardingButton(_ title: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(MuesliTheme.font(size: 14, weight: .medium))
                .padding(.horizontal, MuesliTheme.spacing20)
                .padding(.vertical, MuesliTheme.spacing8)
        }
        .buttonStyle(.muesli(.primary))
        .disabled(!enabled)
    }

    /// Back, Skip and Not now: neutral actions with their chrome inside the label.
    @ViewBuilder
    private func skipButton(_ title: String = "Skip", action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(MuesliTheme.body())
                .foregroundStyle(MuesliTheme.textSecondary)
                .padding(.horizontal, MuesliTheme.spacing16)
                .padding(.vertical, MuesliTheme.spacing8)
        }
        .buttonStyle(.muesli(.secondary))
    }

    private var shouldShowModelDownloadIndicator: Bool {
        isModelStillDownloading || modelDownloadError != nil || isShowingModelReadyIndicator
    }

    private var isShowingModelReadyIndicator: Bool {
        modelReadyIndicatorBackend == selectedBackend && !isModelStillDownloading && modelDownloadError == nil
    }

    private var isSelectedModelReadyForDictationTest: Bool {
        modelReadyBackend == selectedBackend && !isModelStillDownloading && modelDownloadError == nil
    }

    private var isAnyExternalAppImportInProgress: Bool {
        ExternalAppMigrationLifecycle.isAnyImportInProgress(
            states: externalAppImportStates,
            isPresentingGuidedImport: isPresentingGranolaImport
        )
    }

    private var canGoBack: Bool {
        guard !isAnyExternalAppImportInProgress else { return false }
        return OnboardingFlow.canGoBack(
            from: currentStep,
            useCase: selectedUseCase,
            dictationTestSucceeded: dictationTestResult != nil,
            includeImportApps: hasDetectedExternalApps
        )
    }

    private var modelDownloadBanner: some View {
        let progress = modelDownloadProgress.map { min(max($0, 0), 1) }
        return HStack(spacing: MuesliTheme.spacing8) {
            ZStack {
                if modelDownloadError != nil {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(MuesliTheme.destructiveText)
                } else if isShowingModelReadyIndicator {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(MuesliTheme.successText)
                } else if isModelPreparingAfterDownload {
                    ProgressView()
                        .controlSize(.mini)
                } else if let progress {
                    Circle()
                        .fill(MuesliTheme.surfaceBorder)
                    ModelDownloadProgressShape(progress: progress)
                        .fill(MuesliTheme.accent)
                } else {
                    ProgressView()
                        .controlSize(.mini)
                }
            }
            .frame(width: 16, height: 16)

            Text(modelDownloadBannerText(progress: progress))
                .font(MuesliTheme.metadata())
                .foregroundStyle(
                    modelDownloadError != nil
                        ? MuesliTheme.destructiveText
                        : (isShowingModelReadyIndicator ? MuesliTheme.successText : MuesliTheme.textSecondary)
                )
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, MuesliTheme.spacing32)
        .padding(.vertical, MuesliTheme.spacing8)
        .background(MuesliTheme.backgroundRaised)
        .transition(.opacity)
        .animation(MuesliMotion.animation(.easeInOut(duration: 0.2), reduceMotion: reduceMotion), value: shouldShowModelDownloadIndicator)
    }

    private func modelDownloadBannerText(progress: Double?) -> String {
        if let modelDownloadError {
            return modelDownloadError
        }
        if isShowingModelReadyIndicator {
            return "\(selectedBackend.label) ready"
        }
        if let snapshot = modelDownloadSnapshot {
            return ModelDownloadDisplayFormatting.indicatorMessage(snapshot, modelName: selectedBackend.label)
        }
        if isModelPreparingAfterDownload {
            return modelDownloadStatus ?? "Preparing \(selectedBackend.label)…"
        }
        if let progress {
            return "Downloading \(selectedBackend.label) · \(Int((progress * 100).rounded()))%"
        }
        return modelDownloadStatus ?? "Preparing \(selectedBackend.label)…"
    }

    private var modelDownloadIndicatorTitle: String {
        if let snapshot = modelDownloadSnapshot {
            switch snapshot.phase {
            case .downloading: return "Downloading \(selectedBackend.label)"
            case .preparing: return "Preparing \(selectedBackend.label)"
            case .ready: return "\(selectedBackend.label) ready"
            case .paused: return "Download paused"
            case .failed: return "Download failed"
            }
        }
        if modelDownloadError != nil {
            return "Download failed"
        }
        if isShowingModelReadyIndicator {
            return "\(selectedBackend.label) ready"
        }
        return "Preparing \(selectedBackend.label)"
    }

    private func modelDownloadSnapshotDetail(_ snapshot: ModelDownloadProgress) -> String {
        var details: [String] = []
        if let currentFile = snapshot.currentFile?.split(separator: "/").last.map(String.init), !currentFile.isEmpty {
            details.append(currentFile)
        }
        if snapshot.totalFileCount > 0 {
            let completed = min(max(snapshot.completedFileCount, 0), snapshot.totalFileCount)
            let remaining = snapshot.totalFileCount - completed
            details.append("\(completed) of \(snapshot.totalFileCount) files")
            if remaining > 0 {
                details.append("\(remaining) left")
            }
        }
        if let total = snapshot.totalBytes, total > 0 {
            details.append("\(ModelDownloadDisplayFormatting.bytes(snapshot.completedBytes)) / \(ModelDownloadDisplayFormatting.bytes(total))")
            if snapshot.completedBytes < total {
                details.append("\(ModelDownloadDisplayFormatting.bytes(total - snapshot.completedBytes)) left")
            }
        } else if let currentTotal = snapshot.currentFileTotalBytes, currentTotal > 0 {
            details.append("\(ModelDownloadDisplayFormatting.bytes(snapshot.currentFileCompletedBytes)) / \(ModelDownloadDisplayFormatting.bytes(currentTotal))")
            if snapshot.currentFileCompletedBytes < currentTotal {
                details.append("\(ModelDownloadDisplayFormatting.bytes(currentTotal - snapshot.currentFileCompletedBytes)) left")
            }
        }
        if snapshot.phase == .downloading {
            if snapshot.bytesPerSecond > 0 {
                details.append(ModelDownloadDisplayFormatting.rate(snapshot.bytesPerSecond))
            }
            if let eta = snapshot.estimatedSecondsRemaining,
               let formattedETA = ModelDownloadDisplayFormatting.eta(eta) {
                details.append("\(formattedETA) left")
            }
            if snapshot.retryCount > 0 {
                details.append("retry \(snapshot.retryCount)/3")
            }
        } else if let message = snapshot.message, !message.isEmpty {
            details.append(message)
        }
        return details.isEmpty ? (snapshot.message ?? "Downloading...") : details.joined(separator: " · ")
    }

    private var isSelectedHotkeyToggle: Bool {
        selectedHotkey.isCombination && selectedActivation == .toggle
    }

    private var dictationTestSubtitle: AttributedString {
        let markdown: String
        if isSelectedModelReadyForDictationTest, isSelectedHotkeyToggle {
            markdown = "Press **\(selectedHotkey.label)** to start, then press it again when done.\nYour words should appear below."
        } else if isSelectedModelReadyForDictationTest {
            markdown = selectedUseCase.includesVoiceNotes && !selectedUseCase.includesDictation
                ? "Hold **\(selectedHotkey.label)** to record a voice note, then release.\nYour words should appear below."
                : "Hold **\(selectedHotkey.label)** and say something, then release.\nYour words should appear below."
        } else {
            markdown = dictationTestPreparationSubtitleMarkdown
        }
        return (try? AttributedString(markdown: markdown)) ?? AttributedString(markdown.replacingOccurrences(of: "**", with: ""))
    }

    private var dictationTestPreparationSubtitleMarkdown: String {
        let unlockCopy = selectedUseCase.includesVoiceNotes && !selectedUseCase.includesDictation
            ? "Voice note test"
            : "Dictation"
        if isModelPreparingAfterDownload {
            return "Optimizing **\(selectedBackend.label)** for this Mac.\n\(unlockCopy) will unlock when it is ready."
        }
        return "Preparing **\(selectedBackend.label)** for your first test.\n\(unlockCopy) will unlock when the model is ready."
    }

    private var modelPreparationHints: [String] {
        if selectedBackend.backend == "whisper" {
            return [
                "Compiling CoreML files for the Neural Engine",
                "Preparing the first dictation test",
                "Future launches will skip most of this",
                "We'll bring muesli forward when ready",
            ]
        }
        return [
            "Preparing the first dictation test",
            "Future launches will skip most of this",
            "We'll bring muesli forward when ready",
        ]
    }

    // MARK: - Step 1: Welcome

    private var welcomeStep: some View {
        VStack(spacing: MuesliTheme.spacing16) {
            Spacer()

            Image(nsImage: Self.bundledMuesliLogo)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: 64, height: 64)
                .accessibilityLabel("muesli")

            VStack(spacing: MuesliTheme.spacing8) {
                Text("Welcome to muesli")
                    .font(MuesliTheme.title1())
                    .foregroundStyle(MuesliTheme.textPrimary)

                Text("Dictate, take notes, record meetings, and revisit your screen history.")
                    .font(MuesliTheme.body())
                    .foregroundStyle(MuesliTheme.textSecondary)
            }

            VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
                Text("Your name")
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textTertiary)

                OnboardingTextField(text: $userName, placeholder: "Enter your name", onSubmit: {
                    if !userName.trimmingCharacters(in: .whitespaces).isEmpty {
                        goToNextStep()
                    }
                })
                    .frame(width: 280, height: 32)
            }

            VStack(spacing: MuesliTheme.spacing8) {
                Text("What will you use muesli for?")
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textTertiary)

                HStack(spacing: MuesliTheme.spacing8) {
                    useCaseCard(
                        icon: "waveform",
                        title: "Voice Notes",
                        subtitle: "Record in muesli",
                        selected: selectedUseCase.includesVoiceNotes
                    ) {
                        toggleCapability(.voiceNotes)
                    }

                    useCaseCard(
                        icon: "keyboard.fill",
                        title: "Dictation",
                        subtitle: "Paste into apps",
                        selected: selectedUseCase.includesDictation
                    ) {
                        toggleCapability(.dictation)
                    }

                    useCaseCard(
                        icon: "person.2.fill",
                        title: "Meetings",
                        subtitle: "Notes and summaries",
                        selected: selectedUseCase.includesMeetings
                    ) {
                        toggleCapability(.meetings)
                    }
                }
                HStack(spacing: MuesliTheme.spacing8) {
                    useCaseCard(
                        icon: "clock.arrow.circlepath",
                        title: "Time Turner",
                        subtitle: "Search screen history",
                        selected: selectedUseCase.includesTimeTurner
                    ) {
                        toggleCapability(.timeTurner)
                    }

                    useCaseCard(
                        icon: "rectangle.3.group.fill",
                        title: "Everything",
                        subtitle: "All workflows",
                        selected: selectedUseCase == .everything
                    ) {
                        toggleEverything()
                    }
                }
            }

            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private func useCaseCard(
        icon: String,
        title: String,
        subtitle: String,
        selected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 20, weight: .medium))
                Text(title)
                    .font(MuesliTheme.captionMedium())
                Text(subtitle)
                    .font(MuesliTheme.metadata())
                    .foregroundStyle(selected ? MuesliTheme.onAccent : MuesliTheme.textTertiary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .foregroundStyle(selected ? MuesliTheme.onAccent : MuesliTheme.textSecondary)
            .frame(width: 132, height: 74)
            .background(selected ? MuesliTheme.accent : MuesliTheme.backgroundRaised)
            .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
            .overlay(
                RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall)
                    .strokeBorder(selected ? MuesliTheme.accent : MuesliTheme.surfaceBorder, lineWidth: 1)
            )
            .overlay(alignment: .topLeading) {
                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(MuesliTheme.onAccent)
                        .padding(7)
                        .transition(.scale.combined(with: .opacity))
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .animation(MuesliMotion.animation(.easeInOut(duration: 0.18), reduceMotion: reduceMotion), value: selected)
    }

    // MARK: - Step 2: Model Selection

    private var modelStep: some View {
        VStack(spacing: MuesliTheme.spacing16) {
            VStack(spacing: MuesliTheme.spacing8) {
                Text("Choose your transcription model")
                    .font(MuesliTheme.title1())
                    .foregroundStyle(MuesliTheme.textPrimary)

                Text(onboardingModelDescription)
                    .font(MuesliTheme.body())
                    .foregroundStyle(MuesliTheme.textSecondary)
                    .multilineTextAlignment(.center)
            }
            .padding(.top, MuesliTheme.spacing24)

            ScrollView {
                VStack(spacing: MuesliTheme.spacing8) {
                    let models = BackendOption.compatibleOptions(BackendOption.onboarding)
                    ForEach(models.filter(BackendOption.onboardingRecommended.contains), id: \.model) { option in
                        modelCard(option: option)
                    }

                    let tinyOptions = models.filter(BackendOption.tinyASRFamily.contains)
                    if let first = tinyOptions.first {
                        let current = tinyOptions.contains(selectedBackend) ? selectedBackend : first
                        HStack {
                            modelCard(option: current)
                            Picker("Language", selection: Binding(
                                get: { current.model },
                                set: { id in
                                    if let choice = tinyOptions.first(where: { $0.model == id }) {
                                        selectedBackend = choice
                                    }
                                }
                            )) {
                                ForEach(tinyOptions, id: \.model) { option in
                                    Text(option == TinyASRLanguage.auto.option ? "Auto Detect" : option.inputLanguages.first?.name ?? option.label).tag(option.model)
                                }
                            }
                            .labelsHidden()
                            .accessibilityLabel("TinyASR language")
                            .fixedSize()
                        }
                    }

                    let largerModels = models.filter(BackendOption.onboardingLarger.contains)
                    if !largerModels.isEmpty {
                        Menu {
                            ForEach(largerModels, id: \.model) { option in
                                Button {
                                    selectedBackend = option
                                } label: {
                                    let title = "\(option.label) (\(option.sizeLabel))"
                                    if selectedBackend == option {
                                        Label(title, systemImage: "checkmark")
                                    } else {
                                        Text(title)
                                    }
                                }
                            }
                        } label: {
                            Text(largerModels.contains(selectedBackend) ? selectedBackend.label : "Larger models")
                        }
                        .fixedSize()
                        .accessibilityLabel("Larger models")
                        .accessibilityValue(largerModels.contains(selectedBackend) ? selectedBackend.label : "")
                    }

                    Button {
                        MuesliMotion.perform(.easeInOut(duration: 0.2)) {
                            showMoreModels.toggle()
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text("Other models")
                                .font(MuesliTheme.caption())
                            Image(systemName: showMoreModels ? "chevron.up" : "chevron.down")
                                .font(.system(size: 9, weight: .semibold))
                        }
                        .foregroundStyle(MuesliTheme.textTertiary)
                        .padding(.horizontal, 8)
                        .frame(minHeight: 28)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.muesli(.quiet))
                    .padding(.top, MuesliTheme.spacing4)

                    if showMoreModels {
                        ForEach(models.filter(BackendOption.onboardingOther.contains), id: \.model) { option in
                            modelCard(option: option)
                        }

                        Text("More models are available after onboarding.")
                            .font(MuesliTheme.metadata())
                            .foregroundStyle(MuesliTheme.textTertiary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity)
                            .padding(.top, MuesliTheme.spacing4)
                    }

                    if selectedBackend.backend == BackendOption.cohereTranscribe.backend {
                        cohereLanguageCard
                    }
                }
                .padding(.horizontal, MuesliTheme.spacing32)
            }

        }
        .frame(maxWidth: .infinity)
    }

    private var cohereLanguageCard: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
            Text("Cohere language")
                .font(MuesliTheme.headline())
                .foregroundStyle(MuesliTheme.textPrimary)

            Text("Choose a language or use automatic detection.")
                .font(MuesliTheme.caption())
                .foregroundStyle(MuesliTheme.textSecondary)

            FixedWidthPopUp(
                selection: selectedCohereLanguage.label,
                options: CohereTranscribeLanguage.allCases.map(\.label)
            ) { label in
                guard let language = CohereTranscribeLanguage.allCases.first(where: { $0.label == label }) else { return }
                selectedCohereLanguage = language
            }
            .frame(height: 24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(MuesliTheme.spacing12)
        .background(MuesliTheme.backgroundRaised)
        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium))
        .overlay(
            RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium)
                .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
        )
        .padding(.top, MuesliTheme.spacing8)
    }

    private func modelCard(option: BackendOption) -> some View {
        let isSelected = selectedBackend == option
        let incompatibilityReason = option.incompatibilityReason()
        return Button {
            guard option.isCompatible() else { return }
            selectedBackend = option
        } label: {
            HStack(spacing: MuesliTheme.spacing12) {
                Circle()
                    .fill(isSelected ? MuesliTheme.accent : Color.clear)
                    .frame(width: 16, height: 16)
                    .overlay(
                        Circle()
                            .strokeBorder(isSelected ? MuesliTheme.accent : MuesliTheme.textTertiary, lineWidth: 1.5)
                    )

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(option.label)
                            .font(MuesliTheme.headline())
                            .foregroundStyle(incompatibilityReason == nil ? MuesliTheme.textPrimary : MuesliTheme.textTertiary)
                        if BackendOption.onboardingRecommended.contains(option) {
                            Text("Recommended")
                                .font(MuesliTheme.font(size: 11, weight: .semibold))
                                .foregroundStyle(MuesliTheme.onAccent)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(MuesliTheme.accent)
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                        }
                        Text(option.sizeLabel)
                            .font(MuesliTheme.caption())
                            .foregroundStyle(MuesliTheme.textTertiary)
                    }
                    Text(option.description)
                        .font(MuesliTheme.caption())
                        .foregroundStyle(incompatibilityReason == nil ? MuesliTheme.textSecondary : MuesliTheme.textTertiary)
                    if let incompatibilityReason {
                        Label(incompatibilityReason, systemImage: "exclamationmark.triangle")
                            .font(MuesliTheme.caption())
                            .foregroundStyle(MuesliTheme.textTertiary)
                    }
                }

                Spacer()
            }
            .padding(MuesliTheme.spacing12)
            .background(MuesliTheme.backgroundRaised)
            .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium))
            .overlay(
                RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium)
                    .strokeBorder(isSelected ? MuesliTheme.accent : MuesliTheme.surfaceBorder, lineWidth: isSelected ? 1.5 : 1)
            )
        }
        .buttonStyle(.plain)
        .disabled(incompatibilityReason != nil)
        .help(incompatibilityReason ?? option.label)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    // MARK: - Step 3: Permissions (sequential, one at a time)

    /// The ordered list of permissions to grant during onboarding.
    /// Request the permission union for the capabilities selected during setup.
    private var permissionSteps: [(icon: String, name: String, description: String, granted: Bool, action: () -> Void)] {
        var steps: [(String, String, String, Bool, () -> Void)] = []
        if selectedUseCase.includesPushToTalk || selectedUseCase.includesMeetings {
            steps.append(("mic.fill", "Microphone", "Record audio for voice notes, dictation, and meetings", micGranted, {
                AVCaptureDevice.requestAccess(for: .audio) { _ in }
            }))
        }
        if selectedUseCase.includesDictation || selectedUseCase.includesTimeTurner {
            let detail: String
            if selectedUseCase.includesTimeTurner && selectedUseCase.includesDictation {
                detail = "Paste dictated text into apps and identify the focused window for Time Turner."
            } else if selectedUseCase.includesTimeTurner {
                detail = "Identify the focused window and help detect secure fields for Time Turner."
            } else {
                detail = "Paste transcribed text into other apps."
            }
            steps.append(("hand.raised.fill", "Accessibility", detail, accessibilityGranted, requestAccessibilityPermission))
        }
        if selectedUseCase.includesPushToTalk {
            steps += [
            ("keyboard.fill", "Input Monitoring", "Detect hotkey for push-to-talk recording", inputMonitoringGranted, {
                self.controller.beginSystemPermissionGuide(for: .inputMonitoring)
                if !CGRequestListenEventAccess() {
                    self.openSystemSettings(
                        "Privacy_ListenEvent",
                        yieldBehavior: OnboardingSystemSettingsYieldPolicy.behavior(for: .inputMonitoring)
                    )
                }
            }),
            ]
        }
        if selectedUseCase.includesMeetings && appState.config.useCoreAudioTap {
            steps.append(("speaker.wave.2.fill", "System Audio", "Capture meeting audio from other participants",
                          systemAudioGranted, { refreshSystemAudioPermission(request: true) }))
        }
        let meetingScreenAudio = selectedUseCase.includesMeetings && !appState.config.useCoreAudioTap
        if selectedUseCase.includesTimeTurner || meetingScreenAudio {
            var detail = meetingScreenAudio ? "Capture meeting audio from other participants." : ""
            if selectedUseCase.includesTimeTurner {
                if !detail.isEmpty { detail += " " }
                detail += "Save screen history when you choose Start Time Turner."
            }
            steps.append(("rectangle.dashed.badge.record", meetingScreenAudio ? "Screen & System Audio" : "Screen Recording",
                          detail, screenRecordingGranted, {
                self.controller.beginSystemPermissionGuide(for: .screenRecording)
                CGRequestScreenCaptureAccess()
            }))
        }
        return steps
    }

    /// Index of the current permission being requested.
    private var currentPermissionIndex: Int {
        for (i, step) in permissionSteps.enumerated() {
            if !step.granted { return i }
        }
        return permissionSteps.count
    }

    private var permissionsStep: some View {
        let steps = permissionSteps
        let idx = currentPermissionIndex
        let total = steps.count
        let confirmationIndex = recentlyGrantedPermissionName.flatMap { grantedName in
            steps.firstIndex { $0.name == grantedName }
        }
        let displayIndex = confirmationIndex ?? idx

        return VStack(spacing: MuesliTheme.spacing24) {
            Spacer()

            if displayIndex < total {
                let step = steps[displayIndex]
                let isConfirmingGrant = recentlyGrantedPermissionName == step.name

                VStack(spacing: MuesliTheme.spacing8) {
                    Text("Permission \(displayIndex + 1) of \(total)")
                        .font(MuesliTheme.font(size: 11, weight: .semibold))
                        .foregroundStyle(MuesliTheme.textTertiary)
                        .textCase(.uppercase)

                    Text(step.name)
                        .font(MuesliTheme.title1())
                        .foregroundStyle(MuesliTheme.textPrimary)

                    Text(step.description)
                        .font(MuesliTheme.body())
                        .foregroundStyle(MuesliTheme.textSecondary)
                        .multilineTextAlignment(.center)
                }

                Image(systemName: step.icon)
                    .font(.system(size: 48, weight: .light))
                    .foregroundStyle(isConfirmingGrant ? MuesliTheme.success : MuesliTheme.accent)
                    .frame(height: 64)

                Button {
                    if grantingPermissionName == step.name && !isConfirmingGrant {
                        guard !isWaitingForNativePermissionPrompt(step.name) else { return }
                        openSystemSettingsForPermission(at: displayIndex)
                    } else {
                        grantingPermissionName = step.name
                        recentlyGrantedPermissionName = nil
                        saveProgress(atStep: currentStep)
                        step.action()
                    }
                } label: {
                    HStack(spacing: 6) {
                        if isConfirmingGrant {
                            Image(systemName: "checkmark")
                                .font(.system(size: 12, weight: .bold))
                        }
                        Text(permissionButtonTitle(for: step.name, isConfirmingGrant: isConfirmingGrant))
                            .font(MuesliTheme.font(size: 14, weight: .semibold))
                    }
                    .padding(.horizontal, MuesliTheme.spacing24)
                    .padding(.vertical, MuesliTheme.spacing12)
                }
                .buttonStyle(.muesli(isConfirmingGrant ? .success : .primary))
                .allowsHitTesting(!isConfirmingGrant)
                .disabled(isWaitingForNativePermissionPrompt(step.name))
                .animation(MuesliMotion.animation(.easeInOut(duration: 0.2), reduceMotion: reduceMotion), value: isConfirmingGrant)

                if step.name == "System Audio" {
                    Button(!systemAudioPermission.isChecking ? "Check again" : "Checking…") {
                        refreshSystemAudioPermission(request: true)
                    }
                    .disabled(systemAudioPermission.isChecking)
                }
                Text("You can set up permissions later in Settings. Features that need access stay unavailable until you allow them.")
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, MuesliTheme.spacing32)

                if isWaitingForNativePermissionPrompt(step.name) {
                    Text("Respond to the macOS permission prompt")
                        .font(MuesliTheme.metadata())
                        .foregroundStyle(MuesliTheme.textTertiary)
                } else {
                    Button {
                        openSystemSettingsForPermission(at: displayIndex)
                    } label: {
                        Text("Not seeing a prompt? Open System Settings")
                            .font(MuesliTheme.metadata())
                            .foregroundStyle(MuesliTheme.accentText)
                    }
                    .buttonStyle(.plain)
                }

                if step.name == "Input Monitoring", grantingPermissionName == step.name {
                    Button {
                        openApplicationsFolder()
                    } label: {
                        Text("Need to add muesli manually? Open Applications")
                            .font(MuesliTheme.metadata())
                            .foregroundStyle(MuesliTheme.textTertiary)
                    }
                    .buttonStyle(.plain)
                }

                if selectedUseCase.canSwitchToVoiceNotesOnly && step.name == "Accessibility" {
                    Button {
                        switchToVoiceNotesOnly()
                    } label: {
                        VStack(spacing: 2) {
                            Text("Use Voice Notes instead")
                                .font(MuesliTheme.captionMedium())
                            Text("Keeps the hotkey, skips paste permission")
                                .font(MuesliTheme.metadata())
                                .foregroundStyle(MuesliTheme.textTertiary)
                        }
                        .foregroundStyle(MuesliTheme.textSecondary)
                        // Covers the gap between the lines and the shorter title's margins.
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 2)
                }
            } else {
                // All granted
                let needsRestart = currentPermissionAdvanceAction == .restartForDictationTest
                VStack(spacing: MuesliTheme.spacing8) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 48))
                        .foregroundStyle(MuesliTheme.success)

                    Text("All permissions granted")
                        .font(MuesliTheme.title1())
                        .foregroundStyle(MuesliTheme.textPrimary)

                    if needsRestart {
                        Text("Restart muesli to apply permissions and test your shortcut.")
                            .font(MuesliTheme.body())
                            .foregroundStyle(MuesliTheme.textSecondary)
                            .multilineTextAlignment(.center)
                    }
                }
            }

            Spacer()
        }
        .frame(maxWidth: .infinity)
        .onAppear {
            startPermissionPolling()
            refreshSystemAudioPermission()
            schedulePermissionAdvanceIfReady()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshPermissions()
            refreshSystemAudioPermission()
        }
        .onChange(of: requiredPermissionsGranted) { _, granted in
            if granted {
                schedulePermissionAdvanceIfReady()
            } else {
                cancelScheduledPermissionAdvance()
            }
        }
        .onDisappear {
            cancelScheduledPermissionAdvance()
            stopPermissionPolling()
            systemAudioPermission.cancel()
            controller.dismissSystemPermissionGuide()
        }
    }

    private func permissionButtonTitle(for permissionName: String, isConfirmingGrant: Bool) -> String {
        if isConfirmingGrant { return "Granted" }
        if isWaitingForNativePermissionPrompt(permissionName) { return "Waiting for macOS..." }
        if grantingPermissionName == permissionName { return "Open Settings" }
        return "Grant Permission"
    }

    private func isWaitingForNativePermissionPrompt(_ permissionName: String) -> Bool {
        nativePermissionPromptName == permissionName
    }

    private func requestAccessibilityPermission() {
        nativePermissionPromptName = "Accessibility"
        controller.beginSystemPermissionGuide(for: .accessibility)
        controller.prepareOnboardingForNativePermissionPrompt()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary
            AXIsProcessTrustedWithOptions(opts)
        }

        Task { @MainActor in
            try? await Task.sleep(for: .seconds(6))
            if nativePermissionPromptName == "Accessibility", !accessibilityGranted {
                nativePermissionPromptName = nil
            }
        }
    }

    private func switchToVoiceNotesOnly() {
        grantingPermissionName = nil
        nativePermissionPromptName = nil
        recentlyGrantedPermissionName = nil
        controller.dismissSystemPermissionGuide()
        selectedUseCase = selectedUseCase.replacingDictationWithVoiceNotes
        currentStep = OnboardingFlow.normalizedStep(
            currentStep,
            for: selectedUseCase,
            includeImportApps: hasDetectedExternalApps
        )
        saveProgress(atStep: currentStep)
    }

    private func systemSettingsPane(for permissionIndex: Int) -> String {
        let steps = permissionSteps
        guard permissionIndex < steps.count else { return "Privacy_Microphone" }
        switch steps[permissionIndex].name {
        case "Microphone": return "Privacy_Microphone"
        case "Accessibility": return "Privacy_Accessibility"
        case "Input Monitoring": return "Privacy_ListenEvent"
        case "System Audio", "Screen Recording", "Screen & System Audio": return "Privacy_ScreenCapture"
        default: return "Privacy_Microphone"
        }
    }

    private func permissionRow(icon: String, name: String, description: String, granted: Bool, action: @escaping () -> Void) -> some View {
        HStack(spacing: MuesliTheme.spacing12) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(MuesliTheme.accent)
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 1) {
                Text(name)
                    .font(MuesliTheme.headline())
                    .foregroundStyle(MuesliTheme.textPrimary)
                Text(description)
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textSecondary)
            }

            Spacer()

            if granted {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(MuesliTheme.success)
                    .transition(.scale.combined(with: .opacity))
            } else {
                Button(action: action) {
                    Text("Grant")
                        .font(MuesliTheme.font(size: 12, weight: .medium))
                        .padding(.horizontal, MuesliTheme.spacing12)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.muesli(.tinted))
            }
        }
        .padding(.horizontal, MuesliTheme.spacing16)
        .padding(.vertical, MuesliTheme.spacing12)
        .animation(MuesliMotion.animation(.easeInOut(duration: 0.25), reduceMotion: reduceMotion), value: granted)
    }

    private var requiredPermissionsGranted: Bool {
        guard !systemAudioPermission.isChecking else { return false }
        return OnboardingPermissionGate.hasRequiredPermissions(
            OnboardingPermissionSnapshot(
                microphone: micGranted,
                accessibility: accessibilityGranted,
                inputMonitoring: inputMonitoringGranted,
                systemAudio: systemAudioGranted,
                screenRecording: screenRecordingGranted
            ),
            for: selectedUseCase,
            useCoreAudioTap: appState.config.useCoreAudioTap
        )
    }

    private func startPermissionPolling() {
        refreshPermissions()
        permissionPollTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
            withAnimation { refreshPermissions() }
        }
        RunLoop.main.add(timer, forMode: .common)
        permissionPollTimer = timer
    }

    private func stopPermissionPolling() {
        permissionPollTimer?.invalidate()
        permissionPollTimer = nil
    }

    private func schedulePermissionAdvanceIfReady() {
        let requiresRestart = currentPermissionAdvanceAction == .restartForDictationTest
        guard OnboardingFlow.shouldSchedulePermissionAdvance(
            currentStep: currentStep,
            requiredPermissionsGranted: requiredPermissionsGranted,
            hasCompletedPermissionsStep: hasCompletedPermissionsStep,
            hasScheduledTask: permissionAdvanceTask != nil,
            requiresRestart: requiresRestart
        ) else { return }

        let generation = UUID()
        permissionAdvanceGeneration = generation
        permissionAdvanceTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(900))
            guard permissionAdvanceGeneration == generation, !Task.isCancelled else { return }
            guard currentStep == Self.permissionsStep, requiredPermissionsGranted else {
                permissionAdvanceGeneration = nil
                permissionAdvanceTask = nil
                return
            }

            permissionAdvanceGeneration = nil
            permissionAdvanceTask = nil
            advancePastPermissions()
        }
    }

    private func cancelScheduledPermissionAdvance() {
        permissionAdvanceGeneration = nil
        permissionAdvanceTask?.cancel()
        permissionAdvanceTask = nil
    }

    private func advancePastPermissions() {
        cancelScheduledPermissionAdvance()
        controller.dismissSystemPermissionGuide()
        let action = currentPermissionAdvanceAction
        switch action {
        case .restartForDictationTest:
            saveProgressAndRestart()
        case .finish:
            hasCompletedPermissionsStep = true
            finishOnboarding(withKey: false)
        case .next:
            hasCompletedPermissionsStep = true
            goToNextStep()
        }
    }

    private func toggleCapability(_ capability: OnboardingCapability) {
        applyUseCaseSelection(OnboardingFlow.toggling(
            capability,
            in: OnboardingFlow.UseCaseSelectionState(
                selectedUseCase: selectedUseCase,
                selectionBeforeEverything: selectionBeforeEverything
            )
        ))
    }

    private func toggleEverything() {
        applyUseCaseSelection(OnboardingFlow.togglingEverything(
            in: OnboardingFlow.UseCaseSelectionState(
                selectedUseCase: selectedUseCase,
                selectionBeforeEverything: selectionBeforeEverything
            )
        ))
    }

    private func applyUseCaseSelection(_ state: OnboardingFlow.UseCaseSelectionState) {
        selectedUseCase = state.selectedUseCase
        selectionBeforeEverything = state.selectionBeforeEverything
    }

    private func refreshSystemAudioPermission(request: Bool = false) {
        guard currentStep == Self.permissionsStep, selectedUseCase.includesMeetings,
              appState.config.useCoreAudioTap else { return }
        systemAudioPermission.check(request: request) { granted in
            guard currentStep == Self.permissionsStep, !hasFinishedOnboarding else { return }
            systemAudioGranted = granted
            if granted, grantingPermissionName == "System Audio" { notePermissionGranted("System Audio") }
            else { saveProgress(atStep: currentStep) }
        }
    }

    private func refreshPermissions() {
        micGranted = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        accessibilityGranted = AXIsProcessTrusted()
        inputMonitoringGranted = CGPreflightListenEventAccess()
        screenRecordingGranted = CGPreflightScreenCaptureAccess()

        if let grantingPermissionName, isPermissionGranted(named: grantingPermissionName) {
            notePermissionGranted(grantingPermissionName)
        }
    }

    private func isPermissionGranted(named permissionName: String) -> Bool {
        switch permissionName {
        case "Microphone":
            return micGranted
        case "Accessibility":
            return accessibilityGranted
        case "Input Monitoring":
            return inputMonitoringGranted
        case "System Audio":
            return systemAudioGranted
        case "Screen Recording", "Screen & System Audio":
            return screenRecordingGranted
        default:
            return false
        }
    }

    @MainActor
    private func notePermissionGranted(_ permissionName: String) {
        guard recentlyGrantedPermissionName != permissionName else { return }
        if PermissionDragGuidePermission(permissionName: permissionName) != nil {
            controller.dismissSystemPermissionGuide()
        }
        grantingPermissionName = nil
        nativePermissionPromptName = nil
        recentlyGrantedPermissionName = permissionName
        saveProgress(atStep: currentStep)
        controller.bringOnboardingToFront()

        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(850))
            if recentlyGrantedPermissionName == permissionName {
                MuesliMotion.perform(.easeInOut(duration: 0.2)) {
                    recentlyGrantedPermissionName = nil
                }
            }
        }
    }

    private func saveProgress(atStep step: Int? = nil) {
        guard !hasFinishedOnboarding else { return }
        let progress = OnboardingProgress(
            currentStep: step ?? currentStep,
            userName: userName,
            selectedBackendKey: selectedBackend.backend,
            selectedModelKey: selectedBackend.model,
            selectedCohereLanguageCode: selectedCohereLanguage.rawValue,
            hotkey: selectedHotkey,
            dictationActivation: selectedActivation,
            systemAudioRequested: systemAudioGranted,
            onboardingUseCaseRawValue: selectedUseCase.rawValue,
            modelDownloadProgress: modelDownloadProgress,
            modelDownloadStatus: modelDownloadStatus
        )
        OnboardingProgress.save(progress)
    }

    private func saveProgressAndRestart() {
        saveProgress(atStep: Self.dictationTestStep)
        controller.relaunchApp {
            hasCompletedPermissionsStep = false
            saveProgress(atStep: Self.permissionsStep)
        }
    }

    private func openSystemSettingsForPermission(at permissionIndex: Int) {
        let steps = permissionSteps
        var guidePermission: PermissionDragGuidePermission?
        if permissionIndex < steps.count {
            let permissionName = steps[permissionIndex].name
            grantingPermissionName = permissionName
            nativePermissionPromptName = nil
            recentlyGrantedPermissionName = nil
            saveProgress(atStep: currentStep)
            guidePermission = PermissionDragGuidePermission(permissionName: permissionName)
            if let guidePermission {
                controller.beginSystemPermissionGuide(for: guidePermission)
            }
        }
        openSystemSettings(
            systemSettingsPane(for: permissionIndex),
            yieldBehavior: OnboardingSystemSettingsYieldPolicy.behavior(for: guidePermission)
        )
    }

    private func openSystemSettings(
        _ pane: String,
        yieldBehavior: OnboardingSystemSettingsYieldBehavior
    ) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            if NSWorkspace.shared.open(url) {
                controller.yieldOnboardingFocusToSystemSettings(using: yieldBehavior)
            }
        }
    }

    private func openApplicationsFolder() {
        NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications", isDirectory: true))
    }

    // MARK: - Step 4: Hotkey Configuration

    private var hotkeyStep: some View {
        OnboardingKeyPicker(selection: $selectedHotkey, activation: $selectedActivation, ready: $keyboardReady,
                            controller: controller, soundEnabled: appState.config.soundEnabled)
            .onChange(of: selectedActivation) { _, _ in saveProgress(atStep: currentStep) }
            .onChange(of: selectedHotkey) { _, _ in saveProgress(atStep: currentStep) }
    }

    // MARK: - Step 5: Dictation Test

    private var selectedDictationAudioDeviceID: AudioObjectID? {
        controller.preferredDictationPreviewInputDeviceID()
    }

    private func startPassiveMicPreview() {
        micMonitor.startPassivePreview(deviceID: selectedDictationAudioDeviceID)
    }

    private var dictationTestStep: some View {
        VStack(spacing: MuesliTheme.spacing24) {
            Spacer()

            VStack(spacing: MuesliTheme.spacing8) {
                Text(selectedUseCase.includesVoiceNotes && !selectedUseCase.includesDictation ? "Test Voice Note" : "Test Dictation")
                    .font(MuesliTheme.title1())
                    .foregroundStyle(MuesliTheme.textPrimary)

                Text(dictationTestSubtitle)
                    .font(MuesliTheme.body())
                    .foregroundStyle(MuesliTheme.textSecondary)
                    .multilineTextAlignment(.center)

                if isSelectedModelReadyForDictationTest {
                    Text("Try saying: \"testing this one out\"")
                        .font(MuesliTheme.callout())
                        .foregroundStyle(MuesliTheme.accentText)
                        .padding(.top, 2)
                }
            }

            if !isSelectedModelReadyForDictationTest {
                VStack(spacing: MuesliTheme.spacing8) {
                    if isModelPreparingAfterDownload {
                        IndeterminatePreparationBar()
                            .frame(width: 260, height: 7)
                        Text(modelDownloadStatus ?? "Preparing \(selectedBackend.label)...")
                            .font(MuesliTheme.metadata())
                            .foregroundStyle(MuesliTheme.textTertiary)
                        Text("This usually takes 20-60 seconds the first time.")
                            .font(MuesliTheme.metadata())
                            .foregroundStyle(MuesliTheme.textTertiary)
                        RotatingPreparationHint(messages: modelPreparationHints)
                            .padding(.top, 2)
                    } else if let modelDownloadProgress {
                        ProgressView(value: modelDownloadProgress, total: 1.0)
                            .frame(width: 260)
                        Text(modelDownloadStatus ?? "\(Int((modelDownloadProgress * 100).rounded()))% complete")
                            .font(MuesliTheme.metadata())
                            .foregroundStyle(MuesliTheme.textTertiary)
                    } else {
                        ProgressView()
                            .controlSize(.regular)
                        Text(modelDownloadStatus ?? "Preparing \(selectedBackend.label)...")
                            .font(MuesliTheme.metadata())
                            .foregroundStyle(MuesliTheme.textTertiary)
                    }
                    Text("The dictation test is disabled until download and warmup complete.")
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textTertiary)
                        .multilineTextAlignment(.center)

                    if let modelDownloadError {
                        Text(modelDownloadError)
                            .font(MuesliTheme.captionMedium())
                            .foregroundStyle(MuesliTheme.destructiveText)
                            .lineLimit(2)

                        Button("Retry Download") {
                            self.modelDownloadError = nil
                            self.modelDownloadSnapshot = nil
                            ensureModelDownloadStarted()
                        }
                        .buttonStyle(.plain)
                        .font(MuesliTheme.captionMedium())
                        .foregroundStyle(MuesliTheme.accentText)
                    }
                }
            } else {
                let activeMicName: String = {
                    if let resolvedID = selectedDictationAudioDeviceID,
                       let matched = audioInputDevices.first(where: { $0.deviceID == resolvedID }) {
                        return matched.name
                    }
                    if let uid = appState.config.dictationInputDeviceUID,
                       let matched = audioInputDevices.first(where: { $0.uid == uid }) {
                        return matched.name
                    }
                    return "System Default"
                }()
                VStack(spacing: MuesliTheme.spacing12) {
                    HStack(alignment: .center, spacing: MuesliTheme.spacing12) {
                        OnboardingMicReceptionIndicator(
                            level: micMonitor.level,
                            peakLevel: micMonitor.peakLevel,
                            hasDetectedSignal: micMonitor.hasDetectedSignal,
                            isRecording: isDictationTesting,
                            startupFailed: micMonitor.startupFailed,
                            activeDeviceName: activeMicName
                        )

                        ZStack(alignment: .topLeading) {
                            OnboardingDictationTestEditor(text: $dictationTestDraft)
                                .frame(maxWidth: 372, minHeight: 92, maxHeight: 112)

                            if dictationTestDraft.isEmpty {
                                Text("Your transcription will appear here...")
                                    .font(MuesliTheme.reading())
                                    .foregroundStyle(MuesliTheme.textTertiary)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 10)
                                    .allowsHitTesting(false)
                            }
                        }
                        .frame(maxWidth: 372)
                        .background(MuesliTheme.backgroundRaised)
                        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium))
                        .overlay(
                            RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium)
                                .strokeBorder(dictationTestResult != nil ? MuesliTheme.success.opacity(0.5) : MuesliTheme.surfaceBorder, lineWidth: 1)
                                .allowsHitTesting(false)
                        )
                    }

                    OnboardingMicDeviceSelector(
                        devices: audioInputDevices,
                        selectedDeviceUID: appState.config.dictationInputDeviceUID,
                        onSelectDevice: { uid in
                            Task { @MainActor in
                                audioInputDevices = await controller.refreshDictationInputDevices()
                                guard await controller.applySettingFromUI("dictation_microphone", value: uid ?? "automatic") else {
                                    return
                                }
                                if !isDictationTesting, currentStep == Self.dictationTestStep {
                                    micMonitor.restartPassivePreview(deviceID: selectedDictationAudioDeviceID)
                                }
                            }
                        }
                    )

                    if dictationTestResult == nil {
                        HStack(spacing: MuesliTheme.spacing12) {
                            OnboardingKeycap(shortcut: selectedHotkey, selected: true, pressed: isDictationTesting)
                            Text(isDictationTesting
                                ? (isSelectedHotkeyToggle ? "Listening… press again to finish" : "Listening… release to finish")
                                : (isSelectedHotkeyToggle ? "Press to start" : "Hold to start"))
                                .font(MuesliTheme.body())
                                .foregroundStyle(MuesliTheme.textSecondary)
                        }
                    }

                    if let dictationTestError {
                        Text(dictationTestError)
                            .font(MuesliTheme.captionMedium())
                            .foregroundStyle(MuesliTheme.destructiveText)
                            .lineLimit(2)
                    }

                    if dictationTestResult != nil {
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(MuesliTheme.successText)
                            Text("Dictation is working!")
                                .font(MuesliTheme.body())
                                .foregroundStyle(MuesliTheme.successText)
                        }
                    }
                }
            }

            Spacer()
        }
        .frame(maxWidth: .infinity)
        .onAppear {
            ensureModelDownloadStarted()
            scanExternalAppsIfNeeded()
            audioInputDevices = controller.cachedDictationInputDevices()
            Task { @MainActor in
                audioInputDevices = await controller.refreshDictationInputDevices()
                if isSelectedModelReadyForDictationTest,
                   !isDictationTesting,
                   currentStep == Self.dictationTestStep,
                   micMonitor.activePassiveDeviceID != selectedDictationAudioDeviceID {
                    micMonitor.restartPassivePreview(deviceID: selectedDictationAudioDeviceID)
                }
            }
            if isSelectedModelReadyForDictationTest {
                startPassiveMicPreview()
            }
            controller.dictationTestBackend = selectedBackend
            controller.dictationTestCohereLanguage = selectedCohereLanguage
            controller.dictationTestRecordingStarted = {
                withAnimation { isDictationTesting = true }
                dictationTestError = nil
                micMonitor.switchToActiveDictation { [controller] in
                    controller.currentDictationPower()
                }
            }
            controller.dictationTestRecordingStopped = {
                withAnimation { isDictationTesting = false }
                micMonitor.switchToPassivePreview(deviceID: selectedDictationAudioDeviceID)
            }
            controller.dictationTestCallback = { text in
                if text.isEmpty {
                    dictationTestError = "No speech detected. Try again."
                } else {
                    withAnimation {
                        dictationTestResult = text
                        dictationTestDraft = text
                    }
                }
                isDictationTesting = false
                micMonitor.switchToPassivePreview(deviceID: selectedDictationAudioDeviceID)
            }
            controller.dictationTestFailureCallback = { message in
                dictationTestError = message
                isDictationTesting = false
                micMonitor.switchToPassivePreview(deviceID: selectedDictationAudioDeviceID)
            }
            startDictationTestMonitorIfReady()
        }
        .onChange(of: isSelectedModelReadyForDictationTest) { _, ready in
            if ready, currentStep == Self.dictationTestStep, !isDictationTesting {
                startPassiveMicPreview()
            }
        }
        .onDisappear {
            micMonitor.stop()
            // Cancel any in-flight recording before clearing callbacks to prevent
            // the transcription Task from falling through to the production paste path
            controller.cancelTestDictation()
            controller.clearDictationTestLifecycle()
            // Stop the test monitor while moving through onboarding, but leave the
            // production monitor running when finishing from the dictation test.
            if !hasFinishedOnboarding {
                controller.stopHotkeyMonitor()
            }
            isDictationTestMonitorActive = false
        }
    }

    // MARK: - Step 5b: Import from Existing Apps

    private var importAppsStep: some View {
        VStack(spacing: MuesliTheme.spacing16) {
            VStack(spacing: MuesliTheme.spacing8) {
                Text("Bring your setup over")
                    .font(MuesliTheme.title1())
                    .foregroundStyle(MuesliTheme.textPrimary)

                Text("We found other dictation and meeting apps on this Mac.\nImport your dictionary, shortcuts, and meetings directly.")
                    .font(MuesliTheme.body())
                    .foregroundStyle(MuesliTheme.textSecondary)
                    .multilineTextAlignment(.center)
            }
            .padding(.top, MuesliTheme.spacing24)

            if !hasLoadedExternalAppPayloads && detectedExternalApps.isEmpty {
                Spacer()
                ProgressView("Checking installed apps…")
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textSecondary)
                Spacer()
            } else {
                ScrollView {
                    VStack(spacing: MuesliTheme.spacing12) {
                        ForEach(detectedExternalApps) { app in
                            externalAppImportCard(app)
                        }
                    }
                    .padding(.horizontal, MuesliTheme.spacing32)
                }
            }

            Text("Reads local app data on this Mac only. Your other apps are not modified.")
                .font(MuesliTheme.metadata())
                .foregroundStyle(MuesliTheme.textTertiary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, MuesliTheme.spacing32)
                .padding(.bottom, MuesliTheme.spacing8)
        }
        .frame(maxWidth: .infinity)
        .onAppear {
            refreshExternalAppsKeepingActiveStates()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard currentStep == OnboardingFlow.Step.importApps.rawValue,
                  !isAnyExternalAppImportInProgress else { return }
            refreshExternalAppsKeepingActiveStates()
        }
    }

    private func externalAppImportCard(_ app: DetectedExternalApp) -> some View {
        let state = externalAppImportStates[app.kind] ?? .idle
        let icon = ExternalAppIconCache.icon(for: app)
        let selection = externalAppImportSelections[app.kind] ?? ExternalAppImportSelection()
        let directPayload = app.directPayload
        let totalItems = directPayload.map { selection.totalItemCount(in: $0) } ?? 0
        let selectedItems = directPayload.map { selection.selectedItemCount(in: $0) } ?? 0
        let conflictCount = externalShortcutResolution.reviewableConflictCount(for: app.kind)
        let canExpand = directPayload?.hasImportableData == true && totalItems > 0 && !state.isImported
        let isExpanded = canExpand && expandedExternalApps.contains(app.kind)

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: MuesliTheme.spacing12) {
                Group {
                    if let icon {
                        Image(nsImage: icon)
                            .resizable()
                            .interpolation(.high)
                            .scaledToFit()
                    } else {
                        Image(systemName: app.kind.fallbackSymbolName)
                            .font(.system(size: 24, weight: .medium))
                            .foregroundStyle(MuesliTheme.accentText)
                    }
                }
                .frame(width: 40, height: 40)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(app.kind.displayName)
                            .font(MuesliTheme.headline())
                            .foregroundStyle(MuesliTheme.textPrimary)

                        if canExpand {
                            Button {
                                MuesliMotion.perform(.easeInOut(duration: 0.18)) {
                                    if expandedExternalApps.contains(app.kind) {
                                        expandedExternalApps.remove(app.kind)
                                    } else {
                                        expandedExternalApps.insert(app.kind)
                                    }
                                }
                            } label: {
                                HStack(spacing: 3) {
                                    Text(isExpanded ? "Hide items" : "Review")
                                        .font(MuesliTheme.metadata())
                                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                                        .font(.system(size: 9, weight: .semibold))
                                }
                                .foregroundStyle(MuesliTheme.accentText)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.muesli(.quiet))
                            .disabled(state.isImporting)
                            .accessibilityLabel(isExpanded ? "Hide detected items for \(app.kind.displayName)" : "Review detected items for \(app.kind.displayName)")
                        }
                    }

                    switch state {
                    case .idle:
                        if let directPayload, directPayload.hasImportableData, selectedItems < totalItems {
                            let conflictSuffix = conflictCount > 0 ? " · \(conflictCount) \(conflictCount == 1 ? "conflict" : "conflicts") to review" : ""
                            Text("\(selectedItems) of \(totalItems) selected\(conflictSuffix)")
                                .font(MuesliTheme.caption())
                                .foregroundStyle(MuesliTheme.textSecondary)
                        } else {
                            Text(app.detailText(conflictCount: conflictCount))
                                .font(MuesliTheme.caption())
                                .foregroundStyle(MuesliTheme.textSecondary)
                        }
                    case .importing:
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.mini)
                            Text("Importing from \(app.kind.displayName)…")
                                .font(MuesliTheme.caption())
                                .foregroundStyle(MuesliTheme.textSecondary)
                        }
                    case .imported(let summary):
                        HStack(spacing: 4) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 11, weight: .semibold))
                            Text(summary)
                                .font(MuesliTheme.captionMedium())
                        }
                        .foregroundStyle(MuesliTheme.successText)
                    case .failed(let message):
                        Text(message)
                            .font(MuesliTheme.caption())
                            .foregroundStyle(MuesliTheme.destructiveText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Spacer(minLength: MuesliTheme.spacing8)

                switch state {
                case .importing:
                    ProgressView()
                        .controlSize(.small)
                        .padding(.horizontal, MuesliTheme.spacing12)
                case .imported:
                    Image(systemName: "checkmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(MuesliTheme.successText)
                        .padding(.horizontal, MuesliTheme.spacing8)
                        .accessibilityLabel("Imported")
                case .idle, .failed:
                    if app.hasDirectImportableData {
                        Button {
                            startDirectImport(for: app)
                        } label: {
                            Text(state == .idle ? "Import" : "Retry")
                                .font(MuesliTheme.font(size: 13, weight: .medium))
                                .padding(.horizontal, MuesliTheme.spacing12)
                                .padding(.vertical, 6)
                        }
                        .buttonStyle(.muesli(.primary))
                        .disabled(!ExternalAppMigrationLifecycle.canStartImport(state: state) || selectedItems == 0)
                    } else if app.supportsGuidedMeetingImport {
                        Button {
                            isPresentingGranolaImport = true
                        } label: {
                            Text("Import meetings…")
                                .font(MuesliTheme.font(size: 13, weight: .medium))
                                .padding(.horizontal, MuesliTheme.spacing12)
                                .padding(.vertical, 6)
                        }
                        .buttonStyle(.muesli(.secondary))
                        .disabled(isAnyExternalAppImportInProgress)
                    }
                }
            }
            .padding(MuesliTheme.spacing12)

            if isExpanded, let directPayload {
                Divider().background(MuesliTheme.surfaceBorder)
                externalAppImportDetails(
                    app: app,
                    payload: directPayload,
                    selection: selection,
                    disabled: state.isImporting
                )
            }
        }
        .background(MuesliTheme.backgroundRaised)
        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium))
        .overlay(
            RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium)
                .strokeBorder(borderColor(for: state), lineWidth: 1)
                .allowsHitTesting(false)
        )
    }

    private func externalAppImportDetails(
        app: DetectedExternalApp,
        payload: ExternalAppImportPayload,
        selection: ExternalAppImportSelection,
        disabled: Bool
    ) -> some View {
        let shortcuts = payload.words.filter { $0.kind == .shortcut }
        let vocabulary = payload.words.filter { $0.kind == .vocabulary }
        let totalCount = selection.totalItemCount(in: payload)
        let selectedCount = selection.selectedItemCount(in: payload)

        return VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
            HStack {
                Text("\(selectedCount) of \(totalCount) selected")
                    .font(MuesliTheme.metadata())
                    .foregroundStyle(MuesliTheme.textTertiary)
                Spacer()
                Button(selectedCount == totalCount ? "Deselect all" : "Select all") {
                    var updated = externalAppImportSelections[app.kind] ?? ExternalAppImportSelection()
                    if selectedCount == totalCount {
                        updated.deselectAll(in: payload)
                        externalAppImportSelections[app.kind] = updated
                    } else {
                        updated.selectAll()
                        externalAppImportSelections[app.kind] = updated
                        for word in shortcuts {
                            ExternalShortcutConflictResolver.enforceMutualExclusion(
                                selecting: word,
                                in: app.kind,
                                apps: detectedExternalApps,
                                selections: &externalAppImportSelections
                            )
                        }
                    }
                }
                .buttonStyle(.plain)
                .font(MuesliTheme.metadata())
                .foregroundStyle(MuesliTheme.accentText)
                .disabled(disabled)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
                    if !shortcuts.isEmpty {
                        externalImportSectionHeading("Shortcuts (\(shortcuts.count))")
                        ForEach(shortcuts) { word in
                            let conflict = externalShortcutResolution.conflict(for: word, in: app.kind)
                            externalImportChecklistRow(
                                title: word.word,
                                detail: word.replacement.map { "→ \($0)" },
                                conflict: conflict,
                                selected: selection.isWordSelected(word),
                                disabled: disabled
                            ) {
                                var updated = externalAppImportSelections[app.kind] ?? ExternalAppImportSelection()
                                let willSelect = !updated.isWordSelected(word)
                                updated.setWord(word, selected: willSelect)
                                externalAppImportSelections[app.kind] = updated
                                if willSelect {
                                    ExternalShortcutConflictResolver.enforceMutualExclusion(
                                        selecting: word,
                                        in: app.kind,
                                        apps: detectedExternalApps,
                                        selections: &externalAppImportSelections
                                    )
                                }
                            }
                        }
                    }

                    if !vocabulary.isEmpty {
                        externalImportSectionHeading("Dictionary words (\(vocabulary.count))")
                        ForEach(vocabulary) { word in
                            let aliasDetail = word.aliases.isEmpty ? nil : "Also heard as \(word.aliases.joined(separator: ", "))"
                            externalImportChecklistRow(
                                title: word.targetWord,
                                detail: aliasDetail,
                                conflict: nil,
                                selected: selection.isWordSelected(word),
                                disabled: disabled
                            ) {
                                var updated = externalAppImportSelections[app.kind] ?? ExternalAppImportSelection()
                                updated.toggleWord(word)
                                externalAppImportSelections[app.kind] = updated
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 168)
        }
        .padding(.horizontal, MuesliTheme.spacing12)
        .padding(.vertical, MuesliTheme.spacing8)
    }

    private func externalImportSectionHeading(_ title: String) -> some View {
        Text(title)
            .font(MuesliTheme.font(size: 11, weight: .semibold))
            .foregroundStyle(MuesliTheme.textTertiary)
            .padding(.top, 2)
    }

    private func externalImportChecklistRow(
        title: String,
        detail: String?,
        conflict: ExternalShortcutConflict?,
        selected: Bool,
        disabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: MuesliTheme.spacing8) {
                Image(systemName: selected ? "checkmark.square.fill" : "square")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(selected ? MuesliTheme.accentText : MuesliTheme.textTertiary)
                    .padding(.top, 1)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textPrimary)
                        .lineLimit(1)
                    if let detail, !detail.isEmpty {
                        Text(detail)
                            .font(MuesliTheme.metadata())
                            .foregroundStyle(MuesliTheme.textSecondary)
                            .lineLimit(2)
                    }
                    if let conflict {
                        let isWarning: Bool = {
                            switch conflict {
                            case .existingMuesliShortcut, .otherAppShortcut: return true
                            case .alreadyInMuesli, .duplicateInOtherApp: return false
                            }
                        }()
                        Text(conflict.badgeText)
                            .font(isWarning ? MuesliTheme.caption() : MuesliTheme.metadata())
                            .foregroundStyle(isWarning ? MuesliTheme.warningText : MuesliTheme.textTertiary)
                            .lineLimit(2)
                    }
                }

                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func borderColor(for state: ExternalAppImportState) -> Color {
        switch state {
        case .imported:
            return MuesliTheme.success.opacity(0.45)
        case .failed:
            return MuesliTheme.destructiveText.opacity(0.45)
        case .idle, .importing:
            return MuesliTheme.surfaceBorder
        }
    }

    private func startDirectImport(for app: DetectedExternalApp) {
        let currentState = externalAppImportStates[app.kind] ?? .idle
        guard ExternalAppMigrationLifecycle.canStartImport(state: currentState) else { return }

        externalAppImportTasks[app.kind]?.cancel()
        externalAppImportTasks[app.kind] = Task {
            await performDirectImport(for: app)
        }
    }

    @MainActor
    private func performDirectImport(for app: DetectedExternalApp) async {
        let currentState = externalAppImportStates[app.kind] ?? .idle
        guard ExternalAppMigrationLifecycle.canStartImport(state: currentState) else { return }
        let selection = externalAppImportSelections[app.kind] ?? ExternalAppImportSelection()

        externalAppImportStates[app.kind] = .importing
        defer {
            externalAppImportTasks[app.kind] = nil
        }

        do {
            let freshPayload = try await Task.detached(priority: .userInitiated) {
                try ExternalAppMigrationDiscovery.loadFreshPayload(for: app)
            }.value
            try Task.checkCancellation()
            let filteredPayload = selection.filtering(freshPayload, reviewedWords: app.directPayload?.words)
            guard !hasFinishedOnboarding else { return }
            let outcome = controller.applyExternalAppImport(filteredPayload)
            MuesliMotion.perform(.easeInOut(duration: 0.2)) {
                expandedExternalApps.remove(app.kind)
                externalAppImportStates[app.kind] = .imported(outcome.summaryText)
                recomputeExternalShortcutConflicts(preservingCustomSelections: true)
            }
        } catch is CancellationError {
            if externalAppImportStates[app.kind] == .importing {
                externalAppImportStates[app.kind] = .idle
            }
        } catch {
            guard !hasFinishedOnboarding else { return }
            MuesliMotion.perform(.easeInOut(duration: 0.2)) {
                externalAppImportStates[app.kind] = .failed(error.localizedDescription)
            }
        }
    }

    private func importAllPendingExternalApps() {
        guard !isAnyExternalAppImportInProgress else { return }
        let pending = ExternalAppMigrationLifecycle.pendingDirectImportApps(
            in: detectedExternalApps,
            states: externalAppImportStates
        )
        externalAppImportAllTask?.cancel()
        externalAppImportAllTask = Task { @MainActor in
            defer { externalAppImportAllTask = nil }
            for app in pending {
                guard !Task.isCancelled, !hasFinishedOnboarding else { return }
                let selection = externalAppImportSelections[app.kind] ?? ExternalAppImportSelection()
                if let payload = app.directPayload, selection.selectedItemCount(in: payload) > 0 {
                    await performDirectImport(for: app)
                }
            }
        }
    }

    private func scanExternalAppsIfNeeded() {
        guard !hasScannedExternalApps else { return }
        hasScannedExternalApps = true
        if currentStep == OnboardingFlow.Step.importApps.rawValue {
            refreshExternalAppsKeepingActiveStates()
            return
        }
        externalAppScanTask?.cancel()
        externalAppScanTask = Task {
            let hasApps = await Task.detached(priority: .utility) {
                ExternalAppMigrationDiscovery.hasPotentialImportableApps()
            }.value
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard !hasFinishedOnboarding, !hasLoadedExternalAppPayloads else { return }
                hasPotentialExternalApps = hasApps
            }
        }
    }

    private func refreshExternalAppsKeepingActiveStates() {
        externalAppScanTask?.cancel()
        externalAppScanTask = Task {
            let found = await Task.detached(priority: .utility) {
                ExternalAppMigrationDiscovery.detectInstalledApps()
            }.value
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard !hasFinishedOnboarding else { return }
                detectedExternalApps = found
                hasPotentialExternalApps = !found.isEmpty
                hasLoadedExternalAppPayloads = true
                recomputeExternalShortcutConflicts(preservingCustomSelections: true)
                if found.isEmpty, currentStep == OnboardingFlow.Step.importApps.rawValue {
                    let fallback = OnboardingFlow.normalizedStep(
                        currentStep,
                        for: selectedUseCase,
                        includeImportApps: false
                    )
                    if fallback == Self.dictationTestStep && dictationTestResult != nil {
                        finishOnboarding(withKey: false)
                    } else {
                        currentStep = fallback
                    }
                }
            }
        }
    }

    @MainActor
    private func recomputeExternalShortcutConflicts(preservingCustomSelections: Bool) {
        let resolution = ExternalShortcutConflictResolver.resolve(
            apps: detectedExternalApps,
            existingWords: appState.config.customWords
        )
        externalShortcutResolution = resolution
        for app in detectedExternalApps {
            if !preservingCustomSelections || externalAppImportSelections[app.kind] == nil {
                externalAppImportSelections[app.kind] = resolution.defaultSelections[app.kind] ?? ExternalAppImportSelection()
            }
        }
    }

    private func cancelExternalAppMigrationTasks() {
        externalAppScanTask?.cancel()
        externalAppScanTask = nil
        externalAppImportAllTask?.cancel()
        externalAppImportAllTask = nil
        for (_, task) in externalAppImportTasks {
            task.cancel()
        }
        externalAppImportTasks.removeAll()
    }

    // MARK: - Step 6: Meeting Summaries

    private var meetingSummaryStep: some View {
        VStack(spacing: MuesliTheme.spacing24) {
            Spacer()

            VStack(spacing: MuesliTheme.spacing8) {
                Text("Meeting Summaries")
                    .font(MuesliTheme.title1())
                    .foregroundStyle(MuesliTheme.textPrimary)

                Text(
                    "Connect an LLM provider for AI-powered meeting notes.\n"
                        + "Remote summaries may send transcripts, notes, screen context, and participant names off-device."
                )
                    .font(MuesliTheme.body())
                    .foregroundStyle(MuesliTheme.textSecondary)
                    .multilineTextAlignment(.center)
            }

            HStack(spacing: 2) {
                providerTab("ChatGPT", selected: summaryBackend == .chatGPT) {
                    summaryBackend = .chatGPT
                    apiKey = ""
                }
                providerTab("OpenAI", selected: summaryBackend == .openAI) {
                    summaryBackend = .openAI
                    apiKey = ""
                }
                providerTab("Anthropic", selected: summaryBackend == .anthropic) {
                    summaryBackend = .anthropic
                    apiKey = ""
                }
                providerTab("Gemini", selected: summaryBackend == .gemini) {
                    summaryBackend = .gemini
                    apiKey = ""
                }
                if ClaudeCodeSummarizer.executableURL(configuredPath: appState.config.claudeCodeExecutablePath) != nil {
                    providerTab("Claude Code", selected: summaryBackend == .claudeCode) {
                        summaryBackend = .claudeCode
                        apiKey = ""
                    }
                }
                providerTab("OpenRouter", selected: summaryBackend == .openRouter) {
                    summaryBackend = .openRouter
                    apiKey = ""
                }
                providerTab("Ollama", selected: summaryBackend == .ollama) {
                    summaryBackend = .ollama
                    apiKey = ""
                }
            }
            .padding(2)
            .background(MuesliTheme.backgroundRaised)
            .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
            .overlay(
                RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall)
                    .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
            )
            .fixedSize(horizontal: true, vertical: false)

            if summaryBackend == .chatGPT {
                Text("Use your ChatGPT Plus or Pro subscription.")
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textSecondary)

                if appState.isChatGPTAuthenticated || chatGPTSignInDone {
                    HStack(spacing: 6) {
                        OpenAILogoShape()
                            .fill(MuesliTheme.onSuccess)
                            .frame(width: 14, height: 14)
                        Text("Signed in with ChatGPT")
                            .font(MuesliTheme.font(size: 13, weight: .medium))
                            .foregroundStyle(MuesliTheme.onSuccess)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(MuesliTheme.success)
                    .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
                } else if isSigningInChatGPT {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Signing in...")
                            .font(MuesliTheme.font(size: 12))
                            .foregroundStyle(MuesliTheme.textSecondary)
                    }
                    // Matches the sign-in button's padding so the step does not jump.
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                } else {
                    Button {
                        isSigningInChatGPT = true
                        chatGPTSignInError = nil
                        Task {
                            let error = await controller.signInWithChatGPT()
                            isSigningInChatGPT = false
                            chatGPTSignInDone = ChatGPTAuthManager.shared.isAuthenticated
                            chatGPTSignInError = error
                        }
                    } label: {
                        HStack(spacing: 6) {
                            OpenAILogoShape()
                                .fill(.foreground)
                                .frame(width: 14, height: 14)
                            Text("Sign in with ChatGPT")
                                .font(MuesliTheme.font(size: 13, weight: .medium))
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                    }
                    .buttonStyle(.muesli(.primary))

                    if let chatGPTSignInError {
                        Text(chatGPTSignInError)
                            .font(MuesliTheme.font(size: 11))
                            .foregroundStyle(MuesliTheme.destructiveText)
                            .lineLimit(2)
                    }
                }
            } else if summaryBackend == .claudeCode {
                VStack(spacing: MuesliTheme.spacing12) {
                    Text("Use your existing Claude Code sign-in. Meeting prompts go through your Claude account or configured proxy; the model does not run on-device.")
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textSecondary)
                        .multilineTextAlignment(.center)

                    if let claudeCodeAuthStatus {
                        switch claudeCodeAuthStatus {
                        case .signedIn:
                            Label("Claude Code is signed in and ready", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(MuesliTheme.successText)
                        case .signedOut:
                            if isWaitingForClaudeCodeSignIn {
                                HStack(spacing: 6) {
                                    ProgressView().controlSize(.small)
                                    Text("Finish sign-in in Terminal or your browser")
                                }
                                .foregroundStyle(MuesliTheme.textSecondary)
                            } else {
                                ClaudeCodeSignInButton { beginClaudeCodeSignIn() }
                            }
                            Button("Check again") { Task { await refreshClaudeCodeAuthStatus() } }
                        case .unknown:
                            Text("muesli could not check Claude Code's sign-in status.")
                                .foregroundStyle(MuesliTheme.textSecondary)
                            ClaudeCodeSignInButton { beginClaudeCodeSignIn() }
                            Button("Check again") { Task { await refreshClaudeCodeAuthStatus() } }
                        case .unavailable:
                            EmptyView()
                        }
                    } else {
                        ProgressView("Checking Claude Code sign-in…")
                    }
                    if let claudeCodeSignInError {
                        Text(claudeCodeSignInError)
                            .foregroundStyle(MuesliTheme.destructiveText)
                            .multilineTextAlignment(.center)
                    }
                }
                .font(MuesliTheme.caption())
                .buttonStyle(.plain)
                .task { await refreshClaudeCodeAuthStatus() }
                .task(id: isWaitingForClaudeCodeSignIn) {
                    guard isWaitingForClaudeCodeSignIn else { return }
                    for _ in 0..<90 {
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        guard !Task.isCancelled else { return }
                        await refreshClaudeCodeAuthStatus()
                        if claudeCodeAuthStatus == .signedIn || claudeCodeAuthStatus == .unavailable {
                            isWaitingForClaudeCodeSignIn = false
                            return
                        }
                    }
                    isWaitingForClaudeCodeSignIn = false
                }
            } else if summaryBackend == .ollama {
                Text("Run AI models locally on your device with Ollama.\nNo API key needed — just install Ollama and pull a model.")
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textSecondary)
                    .multilineTextAlignment(.center)

                VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
                    Text("Ollama is served by default at http://localhost:11434")
                        .font(MuesliTheme.font(size: 11))
                        .foregroundStyle(MuesliTheme.textTertiary)

                    HStack(spacing: 4) {
                        Circle()
                            .fill(MuesliTheme.success)
                            .frame(width: 6, height: 6)
                        Text("No authentication required")
                            .font(MuesliTheme.metadata())
                            .foregroundStyle(MuesliTheme.successText)
                    }
                }
            } else if summaryBackend == .openRouter {
                Text("Connect OpenRouter in your browser. muesli receives a dedicated API key after you approve access.")
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textSecondary)
                    .multilineTextAlignment(.center)

                if appState.isOpenRouterAuthenticated || openRouterSignInDone {
                    HStack(spacing: 6) {
                        Image(systemName: "network")
                            .font(.system(size: 13, weight: .semibold))
                        Text("OpenRouter connected")
                            .font(MuesliTheme.font(size: 13, weight: .medium))
                    }
                    .foregroundStyle(MuesliTheme.onSuccess)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(MuesliTheme.success)
                    .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
                } else if isSigningInOpenRouter {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Connecting...")
                            .font(MuesliTheme.font(size: 12))
                            .foregroundStyle(MuesliTheme.textSecondary)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                } else {
                    Button {
                        isSigningInOpenRouter = true
                        openRouterSignInError = nil
                        apiKey = ""
                        isEnteringOpenRouterAPIKey = false
                        Task {
                            let error = await controller.signInWithOpenRouter()
                            isSigningInOpenRouter = false
                            openRouterSignInDone = OpenRouterAuthManager.shared.isAuthenticated
                            openRouterSignInError = error
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "network")
                                .font(.system(size: 13, weight: .semibold))
                            Text("Connect OpenRouter")
                                .font(MuesliTheme.font(size: 13, weight: .medium))
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                    }
                    .buttonStyle(.muesli(.primary))

                    Button(isEnteringOpenRouterAPIKey ? "Cancel manual key" : "Enter API key manually") {
                        isEnteringOpenRouterAPIKey.toggle()
                        apiKey = ""
                        openRouterSignInError = nil
                    }
                    .buttonStyle(.link)
                    .font(MuesliTheme.font(size: 11))

                    if isEnteringOpenRouterAPIKey {
                        PastableSecureField(
                            text: apiKey,
                            placeholder: "sk-or-...",
                            onChange: { apiKey = $0 }
                        )
                        .frame(width: 320, height: 28)
                    }

                    if let openRouterSignInError {
                        Text(openRouterSignInError)
                            .font(MuesliTheme.font(size: 11))
                            .foregroundStyle(MuesliTheme.destructiveText)
                            .lineLimit(2)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
                    if summaryBackend == .anthropic {
                        Text("Use an Anthropic API key for Claude meeting summaries. This is separate from Claude Code sign-in.")
                            .font(MuesliTheme.caption())
                            .foregroundStyle(MuesliTheme.textSecondary)
                    } else if summaryBackend == .gemini {
                        Text("Use a Gemini API key from Google AI Studio for meeting summaries and optional Gemini dictation.")
                            .font(MuesliTheme.caption())
                            .foregroundStyle(MuesliTheme.textSecondary)
                    }
                    Text("API Key")
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textTertiary)

                    PastableSecureField(
                        text: apiKey,
                        placeholder: summaryBackend == .anthropic
                            ? "sk-ant-api..."
                            : (summaryBackend == .gemini ? "AIza... or AQ..." : "sk-..."),
                        onChange: { apiKey = $0 }
                    )
                    .frame(width: 320, height: 28)

                    if summaryBackend == .anthropic {
                        Text("Workspace ID (only for keys not scoped to one workspace)")
                            .font(MuesliTheme.caption())
                            .foregroundStyle(MuesliTheme.textTertiary)
                        PastableTextField(
                            text: anthropicWorkspaceID,
                            placeholder: "Optional workspace ID",
                            onChange: { anthropicWorkspaceID = $0 }
                        )
                        .frame(width: 320, height: 28)
                    }

                    HStack(spacing: 4) {
                        Circle()
                            .fill(apiKey.isEmpty ? MuesliTheme.textTertiary : MuesliTheme.success)
                            .frame(width: 6, height: 6)
                        Text(apiKey.isEmpty ? "No API key" : "Key entered")
                            .font(MuesliTheme.metadata())
                            .foregroundStyle(apiKey.isEmpty ? MuesliTheme.textTertiary : MuesliTheme.successText)
                    }
                }
            }

            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private func providerTab(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(MuesliTheme.font(size: 12, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? MuesliTheme.textPrimary : MuesliTheme.textSecondary)
                .lineLimit(1)
                .padding(.horizontal, 12)
                .padding(.vertical, MuesliTheme.spacing8)
                .background(selected ? MuesliTheme.surfacePrimary : Color.clear)
                .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
        }
        .buttonStyle(.plain)
    }

    @MainActor
    private func refreshClaudeCodeAuthStatus() async {
        let status = await ClaudeCodeSummarizer.authenticationStatus(
            executablePath: appState.config.claudeCodeExecutablePath
        )
        if status == .unavailable {
            summaryBackend = .chatGPT
        } else {
            claudeCodeAuthStatus = status
        }
    }

    @MainActor
    private func beginClaudeCodeSignIn() {
        claudeCodeSignInError = nil
        do {
            try ClaudeCodeSignInLauncher.start(executablePath: appState.config.claudeCodeExecutablePath)
            isWaitingForClaudeCodeSignIn = true
        } catch {
            claudeCodeSignInError = error.localizedDescription
        }
    }

    // MARK: - Actions

    private func startDownload() {
        guard selectedBackend.isCompatible() else { return }
        ensureModelDownloadStarted()
        goToNextStep()
    }

    private func startDictationTestMonitorIfReady() {
        let action = OnboardingFlow.dictationTestMonitorAction(
            currentStep: currentStep,
            dictationTestStep: Self.dictationTestStep,
            modelReady: isSelectedModelReadyForDictationTest,
            monitorActive: isDictationTestMonitorActive,
            dictationTesting: isDictationTesting
        )

        switch action {
        case .none:
            return
        case .stop(let cancelTestDictation):
            if cancelTestDictation {
                controller.cancelTestDictation()
                isDictationTesting = false
            }
            controller.stopHotkeyMonitor()
            isDictationTestMonitorActive = false
            return
        case .start:
            dictationTestError = nil
            controller.dictationTestBackend = selectedBackend
            controller.dictationTestCohereLanguage = selectedCohereLanguage
            controller.startHotkeyMonitor(hotkey: selectedHotkey, activation: selectedActivation)
            isDictationTestMonitorActive = true
        }
    }

    private func ensureModelDownloadStarted() {
        if let reason = selectedBackend.incompatibilityReason() {
            modelDownloadError = reason
            return
        }
        if modelReadyBackend == selectedBackend {
            isModelStillDownloading = false
            modelDownloadProgress = 1.0
            isModelPreparingAfterDownload = false
            modelDownloadStatus = "\(selectedBackend.label) ready"
            modelDownloadError = nil
            publishModelPreparationStatus(
                title: "\(selectedBackend.label) ready",
                detail: "Ready for transcription",
                progress: 1.0,
                isPreparing: false,
                isComplete: true
            )
            return
        }

        if modelDownloadTask != nil {
            guard modelDownloadBackend != selectedBackend else {
                isModelStillDownloading = true
                return
            }
            cancelModelDownload(for: modelDownloadBackend)
            modelDownloadGeneration = UUID()
            modelDownloadTask?.cancel()
            modelDownloadTask = nil
            modelDownloadBackend = nil
        }

        let backend = selectedBackend
        let useCase = selectedUseCase
        let generation = UUID()
        let alreadyDownloaded = backend.isDownloaded
        modelDownloadGeneration = generation
        modelDownloadBackend = backend
        isModelStillDownloading = true
        modelDownloadProgress = alreadyDownloaded ? nil : (modelDownloadProgress ?? 0.02)
        isModelPreparingAfterDownload = alreadyDownloaded
        modelDownloadStatus = alreadyDownloaded
            ? "Warming up \(backend.label)..."
            : (modelDownloadStatus ?? initialDownloadStatus(for: backend))
        modelDownloadError = nil
        modelDownloadSnapshot = nil
        publishModelPreparationStatus(
            title: "Preparing \(backend.label)",
            detail: modelDownloadStatus,
            progress: modelDownloadProgress,
            isPreparing: isModelPreparingAfterDownload,
            isComplete: false
        )

        let pendingCancellation = pendingDownloadCancellation
        modelDownloadTask = Task {
            defer {
                Task { @MainActor in
                    if modelDownloadGeneration == generation, modelDownloadBackend == backend {
                        modelDownloadTask = nil
                        modelDownloadBackend = nil
                    }
                }
            }
            do {
                await pendingCancellation?.value
                try Task.checkCancellation()
                try await controller.downloadModelForOnboarding(backend, onboardingUseCase: useCase) { progress, status in
                    Task { @MainActor in
                        guard modelDownloadGeneration == generation,
                              modelDownloadBackend == backend,
                              selectedBackend == backend else { return }
                        applyModelPreparationProgress(progress, status: status, backend: backend, generation: generation)
                    }
                } progressSnapshot: { snapshot in
                    Task { @MainActor in
                        guard modelDownloadGeneration == generation,
                              modelDownloadBackend == backend,
                              selectedBackend == backend else { return }
                        applyModelDownloadSnapshot(snapshot, backend: backend, generation: generation)
                    }
                }
                await MainActor.run {
                    guard modelDownloadGeneration == generation,
                          modelDownloadBackend == backend,
                          selectedBackend == backend else { return }
                    modelReadyBackend = backend
                    modelDownloadProgress = 1.0
                    modelDownloadSnapshot = nil
                    isModelPreparingAfterDownload = false
                    modelDownloadStatus = "\(backend.label) ready"
                    modelDownloadError = nil
                    withAnimation { isModelStillDownloading = false }
                    publishModelPreparationStatus(
                        title: "\(backend.label) ready",
                        detail: "Ready for transcription",
                        progress: 1.0,
                        isPreparing: false,
                        isComplete: true
                    )
                    showModelReadyIndicator(for: backend)
                    controller.notifyOnboardingModelReady()
                    saveProgress(atStep: currentStep)
                }
            } catch is CancellationError {
                // Backend changes cancel the old task; the new selection owns the download UI.
            } catch {
                await MainActor.run {
                    guard modelDownloadGeneration == generation,
                          modelDownloadBackend == backend,
                          selectedBackend == backend else { return }
                    modelDownloadError = modelPreparationFailureMessage(for: backend)
                    modelDownloadStatus = backend.isDownloaded ? "Model setup paused" : "Download paused"
                    modelDownloadProgress = nil
                    if let snapshot = modelDownloadSnapshot {
                        modelDownloadSnapshot = snapshot.replacing(
                            phase: .failed,
                            message: modelDownloadError
                        )
                    }
                    isModelPreparingAfterDownload = false
                    isModelStillDownloading = false
                    publishModelPreparationStatus(
                        title: backend.isDownloaded ? "Model setup paused" : "Download paused",
                        detail: modelDownloadError,
                        progress: nil,
                        isPreparing: false,
                        isComplete: false
                    )
                }
                fputs("[muesli-native] onboarding model download failed: \(error)\n", stderr)
            }
        }
    }

    private func applyModelDownloadSnapshot(
        _ snapshot: ModelDownloadProgress,
        backend: BackendOption,
        generation: UUID
    ) {
        guard modelDownloadGeneration == generation,
              modelDownloadBackend == backend,
              selectedBackend == backend else { return }
        modelDownloadSnapshot = snapshot
        modelDownloadError = nil

        switch snapshot.phase {
        case .downloading:
            isModelStillDownloading = true
            isModelPreparingAfterDownload = false
            if let fraction = snapshot.fractionCompleted {
                modelDownloadProgress = max(modelDownloadProgress ?? 0.02, fraction)
            }
            modelDownloadStatus = modelDownloadSnapshotDetail(snapshot)
        case .preparing:
            isModelStillDownloading = true
            isModelPreparingAfterDownload = true
            modelDownloadProgress = nil
            modelDownloadStatus = snapshot.message ?? "Preparing \(backend.label)..."
        case .ready:
            modelDownloadStatus = snapshot.message ?? "\(backend.label) ready"
        case .paused:
            isModelStillDownloading = false
            isModelPreparingAfterDownload = false
            modelDownloadStatus = snapshot.message ?? "Download paused"
        case .failed:
            isModelStillDownloading = false
            isModelPreparingAfterDownload = false
            modelDownloadError = snapshot.message
            modelDownloadStatus = snapshot.message ?? "Download failed"
        }

        publishModelPreparationStatus(
            title: modelDownloadIndicatorTitle,
            detail: modelDownloadStatus,
            progress: modelDownloadProgress,
            isPreparing: isModelPreparingAfterDownload,
            isComplete: snapshot.phase == .ready
        )
    }

    private func applyModelPreparationProgress(
        _ progress: Double,
        status: String?,
        backend: BackendOption,
        generation: UUID
    ) {
        guard modelDownloadGeneration == generation,
              modelDownloadBackend == backend,
              selectedBackend == backend else { return }
        let detail = status ?? "Preparing \(backend.label)..."
        let lowercasedDetail = detail.lowercased()
        let isPreparing = lowercasedDetail.contains("compiling")
            || lowercasedDetail.contains("warming")
            || lowercasedDetail.contains("readying")

        modelDownloadError = nil
        isModelStillDownloading = true

        if isPreparing {
            isModelPreparingAfterDownload = true
            modelDownloadStatus = "Optimizing \(backend.label) for this Mac..."
            publishModelPreparationStatus(
                title: "Preparing \(backend.label)",
                detail: modelDownloadStatus,
                progress: nil,
                isPreparing: true,
                isComplete: false
            )
            saveProgress(atStep: currentStep)
            return
        }

        isModelPreparingAfterDownload = false
        let clampedProgress = min(max(progress, 0), 1)
        let currentProgress = modelDownloadProgress ?? 0
        let isZeroReset = clampedProgress <= 0.001 && currentProgress > 0.03

        guard !isZeroReset else { return }
        modelDownloadProgress = max(currentProgress, max(clampedProgress, 0.02))
        modelDownloadStatus = detail
        publishModelPreparationStatus(
            title: "Preparing \(backend.label)",
            detail: detail,
            progress: modelDownloadProgress,
            isPreparing: false,
            isComplete: false
        )
        saveProgress(atStep: currentStep)
    }

    private func resetModelDownloadForBackendChange() {
        cancelModelDownload(for: modelDownloadBackend)
        modelDownloadGeneration = UUID()
        modelDownloadTask?.cancel()
        modelDownloadTask = nil
        modelReadyIndicatorTask?.cancel()
        modelReadyIndicatorTask = nil
        modelReadyBackend = nil
        modelReadyIndicatorBackend = nil
        modelDownloadBackend = nil
        modelDownloadProgress = nil
        modelDownloadSnapshot = nil
        isModelPreparingAfterDownload = false
        modelDownloadStatus = nil
        modelDownloadError = nil
        isModelStillDownloading = false
    }

    private func cancelModelDownload(for backend: BackendOption?) {
        guard let backend else { return }
        // Pro and Lite share an encoder. Finish cancelling the previous transfer
        // before a replacement can start or rejoin a transfer with the same ID.
        let previous = pendingDownloadCancellation
        pendingDownloadCancellation = Task {
            await previous?.value
            await backend.cancelManagedDownloads()
        }
    }

    private func initialDownloadStatus(for backend: BackendOption) -> String {
        let size = backend.sizeLabel
            .replacingOccurrences(of: "~", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !size.isEmpty {
            return "0 MB of \(size)"
        }
        return "Starting \(backend.label) download..."
    }

    private func modelPreparationFailureMessage(for backend: BackendOption) -> String {
        backend.isDownloaded
            ? "Model setup failed. Restart muesli or retry from Models."
            : "Download failed. Check your connection and retry."
    }

    private func publishModelPreparationStatus(
        title: String,
        detail: String?,
        progress: Double?,
        isPreparing: Bool,
        isComplete: Bool
    ) {
        appState.modelPreparationTitle = title
        appState.modelPreparationDetail = detail
        appState.modelPreparationProgress = progress.map { min(max($0, 0), 1) }
        appState.isModelPreparingAfterDownload = isPreparing
        appState.modelPreparationIsComplete = isComplete
        if isComplete {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(5))
                guard appState.modelPreparationTitle == title,
                      appState.modelPreparationIsComplete else { return }
                appState.modelPreparationTitle = nil
                appState.modelPreparationDetail = nil
                appState.modelPreparationProgress = nil
                appState.isModelPreparingAfterDownload = false
                appState.modelPreparationIsComplete = false
            }
        } else if !isPreparing && progress == nil {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(12))
                guard appState.modelPreparationTitle == title,
                      appState.modelPreparationProgress == nil,
                      !appState.isModelPreparingAfterDownload,
                      !appState.modelPreparationIsComplete else { return }
                appState.modelPreparationTitle = nil
                appState.modelPreparationDetail = nil
            }
        }
    }

    private func showModelReadyIndicator(for backend: BackendOption) {
        modelReadyIndicatorTask?.cancel()
        modelReadyIndicatorBackend = backend
        modelReadyIndicatorTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(6))
            guard modelReadyIndicatorBackend == backend else { return }
            MuesliMotion.perform(.easeInOut(duration: 0.2)) {
                modelReadyIndicatorBackend = nil
            }
            modelReadyIndicatorTask = nil
        }
    }

    private var calendarAccessStep: some View {
        VStack(spacing: MuesliTheme.spacing24) {
            Spacer()
            Image(nsImage: CalendarIntegration.calendarIcon)
                .resizable()
                .frame(width: 80, height: 80)
                .accessibilityHidden(true)
            Text("Bring your meetings into muesli")
                .font(MuesliTheme.title1())
                .foregroundStyle(MuesliTheme.textPrimary)
            Text("Allow access to macOS Calendar to see upcoming meetings and get reminders.")
                .font(MuesliTheme.body())
                .foregroundStyle(MuesliTheme.textSecondary)
            CalendarAccessControl {
                await controller.calendarAccessDidChange()
            }
            Button("Set up calendar accounts…", action: CalendarIntegration.openAccounts)
                .buttonStyle(.link)
            Divider().background(MuesliTheme.surfaceBorder)
            Text("Already use Google or Exchange? Add the account in macOS Internet Accounts and turn on Calendars.")
                .font(MuesliTheme.caption())
                .foregroundStyle(MuesliTheme.textSecondary)
            Spacer()
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, MuesliTheme.spacing32)
    }

    private func finishOnboarding(withKey: Bool) {
        if selectedUseCase.includesPushToTalk,
           !controller.validateOnboardingDictationHotkey(selectedHotkey, activation: selectedActivation).didUpdate {
            currentStep = OnboardingFlow.Step.hotkey.rawValue
            return
        }
        hasFinishedOnboarding = true
        OnboardingProgress.clear()
        let shouldContinueModelPreparation = modelDownloadTask != nil && modelReadyBackend != selectedBackend
        if shouldContinueModelPreparation {
            modelDownloadGeneration = UUID()
            modelDownloadTask?.cancel()
            modelDownloadTask = nil
            modelDownloadBackend = nil
            controller.continueModelPreparationAfterOnboarding(
                selectedBackend,
                onboardingUseCase: selectedUseCase,
                initialProgress: modelDownloadProgress,
                initialStatus: modelDownloadStatus,
                isPreparing: isModelPreparingAfterDownload
            )
        } else if isModelStillDownloading || modelReadyBackend == selectedBackend {
            publishModelPreparationStatus(
                title: modelReadyBackend == selectedBackend ? "\(selectedBackend.label) ready" : "Preparing \(selectedBackend.label)",
                detail: modelReadyBackend == selectedBackend ? "Ready for transcription" : modelDownloadStatus,
                progress: modelReadyBackend == selectedBackend ? 1.0 : modelDownloadProgress,
                isPreparing: isModelPreparingAfterDownload,
                isComplete: modelReadyBackend == selectedBackend
            )
        }
        controller.completeOnboarding(
            userName: userName.trimmingCharacters(in: .whitespaces),
            backend: selectedBackend,
            cohereLanguage: selectedCohereLanguage,
            hotkey: selectedHotkey,
            dictationActivation: selectedActivation,
            onboardingUseCase: selectedUseCase,
            summaryBackend: summaryBackend,
            apiKey: withKey ? apiKey : nil,
            anthropicWorkspaceID: summaryBackend == .anthropic ? anthropicWorkspaceID : nil
        )
    }
}

private struct ModelDownloadProgressShape: Shape {
    var progress: Double

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let clampedProgress = min(max(progress, 0), 1)
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = min(rect.width, rect.height) / 2
        var path = Path()

        guard clampedProgress > 0 else { return path }
        path.move(to: center)
        path.addArc(
            center: center,
            radius: radius,
            startAngle: .degrees(-90),
            endAngle: .degrees(-90 + (360 * clampedProgress)),
            clockwise: false
        )
        path.closeSubpath()
        return path
    }
}

private struct IndeterminatePreparationBar: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isAnimating = false

    var body: some View {
        GeometryReader { geometry in
            let trackWidth = geometry.size.width
            let segmentWidth = max(trackWidth * 0.32, 64)
            let travel = max(trackWidth - segmentWidth, 0)

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(MuesliTheme.surfaceBorder)

                // Under Reduce Motion the segment rests in the middle of the track.
                Capsule()
                    .fill(MuesliTheme.textSecondary.opacity(0.9))
                    .frame(width: segmentWidth)
                    .offset(x: reduceMotion ? travel / 2 : (isAnimating ? travel : 0))
            }
        }
        .onAppear(perform: startIfAllowed)
        .onChange(of: reduceMotion) { _, _ in startIfAllowed() }
    }

    private func startIfAllowed() {
        if reduceMotion {
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) { isAnimating = false }
            return
        }
        guard !isAnimating else { return }
        withAnimation(.easeInOut(duration: 1.05).repeatForever(autoreverses: true)) {
            isAnimating = true
        }
    }
}

private struct RotatingPreparationHint: View {
    let messages: [String]
    @State private var index = 0
    private let timer = Timer.publish(every: 6, on: .main, in: .common).autoconnect()

    var body: some View {
        Text(messages.isEmpty ? "" : messages[index % messages.count])
            .font(MuesliTheme.metadata())
            .foregroundStyle(MuesliTheme.textTertiary)
            .multilineTextAlignment(.center)
            .lineLimit(1)
            .id(index)
            .transition(.opacity)
            .onReceive(timer) { _ in
                guard messages.count > 1 else { return }
                MuesliMotion.perform(.easeInOut(duration: 0.2)) {
                    index = (index + 1) % messages.count
                }
            }
            .onChange(of: messages) { _, _ in
                index = 0
            }
    }
}

// MARK: - Text Field

/// NSTextField subclass that handles Cmd+V/C/X/A without needing a standard Edit menu.
class EditableNSTextField: NSTextField {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.contains(.command) {
            switch event.charactersIgnoringModifiers {
            case "v":
                if NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: self) { return true }
            case "c":
                if NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: self) { return true }
            case "x":
                if NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: self) { return true }
            case "a":
                if NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: self) { return true }
            default:
                break
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

struct OnboardingTextField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    var onSubmit: (() -> Void)?

    func makeNSView(context: Context) -> EditableNSTextField {
        let field = EditableNSTextField()
        field.placeholderString = placeholder
        field.font = AppFonts.font(size: 14)
        field.isBordered = true
        field.isBezeled = true
        field.bezelStyle = .roundedBezel
        field.delegate = context.coordinator
        field.stringValue = text
        return field
    }

    func updateNSView(_ nsView: EditableNSTextField, context: Context) {
        if nsView.stringValue != text {
            nsView.stringValue = text
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text, onSubmit: onSubmit)
    }

    class Coordinator: NSObject, NSTextFieldDelegate {
        @Binding var text: String
        let onSubmit: (() -> Void)?

        init(text: Binding<String>, onSubmit: (() -> Void)?) {
            _text = text
            self.onSubmit = onSubmit
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                onSubmit?()
                return true
            }
            return false
        }
    }
}

private final class EditableNSTextView: NSTextView {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command {
            switch event.charactersIgnoringModifiers {
            case "v":
                if NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: self) { return true }
            case "c":
                if NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: self) { return true }
            case "x":
                if NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: self) { return true }
            case "a":
                if NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: self) { return true }
            case "z":
                if NSApp.sendAction(Selector(("undo:")), to: nil, from: self) { return true }
            default:
                break
            }
        } else if flags == [.command, .shift], event.charactersIgnoringModifiers?.lowercased() == "z" {
            if NSApp.sendAction(Selector(("redo:")), to: nil, from: self) { return true }
        }
        return super.performKeyEquivalent(with: event)
    }
}

private struct OnboardingDictationTestEditor: NSViewRepresentable {
    @Binding var text: String

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        let textView = EditableNSTextView()
        textView.delegate = context.coordinator
        textView.drawsBackground = false
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.textContainerInset = NSSize(width: 8, height: 10)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true

        let attrs: [NSAttributedString.Key: Any] = [
            .font: AppFonts.font(size: 15),
            .foregroundColor: NSColor.labelColor,
        ]
        textView.typingAttributes = attrs
        if !text.isEmpty {
            textView.textStorage?.setAttributedString(NSAttributedString(string: text, attributes: attrs))
        }

        scrollView.documentView = textView
        DispatchQueue.main.async {
            textView.window?.makeFirstResponder(textView)
        }
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView else { return }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: AppFonts.font(size: 15),
            .foregroundColor: NSColor.labelColor,
        ]
        textView.typingAttributes = attrs
        if textView.string != text {
            textView.textStorage?.setAttributedString(NSAttributedString(string: text, attributes: attrs))
            let end = (text as NSString).length
            textView.setSelectedRange(NSRange(location: end, length: 0))
            textView.scrollToEndOfDocument(nil)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text)
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        @Binding var text: String

        init(text: Binding<String>) {
            _text = text
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            text = textView.string
        }
    }
}

// MARK: - OpenAI Logo

struct OpenAILogoShape: Shape {
    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 24
        let sy = rect.height / 24
        var p = Path()
        p.move(to: CGPoint(x: 22.2819 * sx, y: 9.8211 * sy))
        p.addCurve(to: CGPoint(x: 21.7662 * sx, y: 4.9103 * sy), control1: CGPoint(x: 22.8248 * sx, y: 8.1862 * sy), control2: CGPoint(x: 22.6369 * sx, y: 6.3967 * sy))
        p.addCurve(to: CGPoint(x: 15.2564 * sx, y: 2.0103 * sy), control1: CGPoint(x: 20.4571 * sx, y: 2.6316 * sy), control2: CGPoint(x: 17.8260 * sx, y: 1.4595 * sy))
        p.addCurve(to: CGPoint(x: 4.9807 * sx, y: 4.1818 * sy), control1: CGPoint(x: 12.1364 * sx, y: -1.4602 * sy), control2: CGPoint(x: 6.4298 * sx, y: -0.2543 * sy))
        p.addCurve(to: CGPoint(x: 0.9830 * sx, y: 7.0818 * sy), control1: CGPoint(x: 3.2928 * sx, y: 4.5279 * sy), control2: CGPoint(x: 1.8360 * sx, y: 5.5847 * sy))
        p.addCurve(to: CGPoint(x: 1.7257 * sx, y: 14.1784 * sy), control1: CGPoint(x: -0.3404 * sx, y: 9.3568 * sy), control2: CGPoint(x: -0.0401 * sx, y: 12.2267 * sy))
        p.addCurve(to: CGPoint(x: 2.2367 * sx, y: 19.0891 * sy), control1: CGPoint(x: 1.1808 * sx, y: 15.8125 * sy), control2: CGPoint(x: 1.3670 * sx, y: 17.6022 * sy))
        p.addCurve(to: CGPoint(x: 8.7513 * sx, y: 21.9892 * sy), control1: CGPoint(x: 3.5475 * sx, y: 21.3686 * sy), control2: CGPoint(x: 6.1803 * sx, y: 22.5406 * sy))
        p.addCurve(to: CGPoint(x: 13.2599 * sx, y: 24.0000 * sy), control1: CGPoint(x: 9.8948 * sx, y: 23.2770 * sy), control2: CGPoint(x: 11.5377 * sx, y: 24.0097 * sy))
        p.addCurve(to: CGPoint(x: 19.0317 * sx, y: 19.7942 * sy), control1: CGPoint(x: 15.8937 * sx, y: 24.0024 * sy), control2: CGPoint(x: 18.2271 * sx, y: 22.3021 * sy))
        p.addCurve(to: CGPoint(x: 23.0294 * sx, y: 16.8941 * sy), control1: CGPoint(x: 20.7194 * sx, y: 19.4475 * sy), control2: CGPoint(x: 22.1760 * sx, y: 18.3908 * sy))
        p.addCurve(to: CGPoint(x: 22.2819 * sx, y: 9.8212 * sy), control1: CGPoint(x: 24.3368 * sx, y: 14.6231 * sy), control2: CGPoint(x: 24.0351 * sx, y: 11.7688 * sy))
        p.closeSubpath()
        p.move(to: CGPoint(x: 13.2599 * sx, y: 22.4292 * sy))
        p.addCurve(to: CGPoint(x: 10.3835 * sx, y: 21.3884 * sy), control1: CGPoint(x: 12.2086 * sx, y: 22.4309 * sy), control2: CGPoint(x: 11.1903 * sx, y: 22.0624 * sy))
        p.addLine(to: CGPoint(x: 10.5254 * sx, y: 21.3080 * sy))
        p.addLine(to: CGPoint(x: 15.3037 * sx, y: 18.5498 * sy))
        p.addCurve(to: CGPoint(x: 15.6964 * sx, y: 17.8685 * sy), control1: CGPoint(x: 15.5456 * sx, y: 18.4079 * sy), control2: CGPoint(x: 15.6949 * sx, y: 18.1490 * sy))
        p.addLine(to: CGPoint(x: 15.6964 * sx, y: 11.1316 * sy))
        p.addLine(to: CGPoint(x: 17.7164 * sx, y: 12.3002 * sy))
        p.addCurve(to: CGPoint(x: 17.7544 * sx, y: 12.3522 * sy), control1: CGPoint(x: 17.7367 * sx, y: 12.3105 * sy), control2: CGPoint(x: 17.7508 * sx, y: 12.3298 * sy))
        p.addLine(to: CGPoint(x: 17.7544 * sx, y: 17.9348 * sy))
        p.addCurve(to: CGPoint(x: 13.2599 * sx, y: 22.4292 * sy), control1: CGPoint(x: 17.7491 * sx, y: 20.4148 * sy), control2: CGPoint(x: 15.7399 * sx, y: 22.4240 * sy))
        p.closeSubpath()
        p.move(to: CGPoint(x: 3.5992 * sx, y: 18.3038 * sy))
        p.addCurve(to: CGPoint(x: 3.0646 * sx, y: 15.2901 * sy), control1: CGPoint(x: 3.0720 * sx, y: 17.3934 * sy), control2: CGPoint(x: 2.8827 * sx, y: 16.3263 * sy))
        p.addLine(to: CGPoint(x: 3.2066 * sx, y: 15.3753 * sy))
        p.addLine(to: CGPoint(x: 7.9896 * sx, y: 18.1335 * sy))
        p.addCurve(to: CGPoint(x: 8.7702 * sx, y: 18.1335 * sy), control1: CGPoint(x: 8.2306 * sx, y: 18.2749 * sy), control2: CGPoint(x: 8.5292 * sx, y: 18.2749 * sy))
        p.addLine(to: CGPoint(x: 14.6130 * sx, y: 14.7650 * sy))
        p.addLine(to: CGPoint(x: 14.6130 * sx, y: 17.0974 * sy))
        p.addCurve(to: CGPoint(x: 14.5798 * sx, y: 17.1589 * sy), control1: CGPoint(x: 14.6119 * sx, y: 17.1219 * sy), control2: CGPoint(x: 14.5997 * sx, y: 17.1445 * sy))
        p.addLine(to: CGPoint(x: 9.7400 * sx, y: 19.9502 * sy))
        p.addCurve(to: CGPoint(x: 3.5992 * sx, y: 18.3038 * sy), control1: CGPoint(x: 7.5893 * sx, y: 21.1891 * sy), control2: CGPoint(x: 4.8416 * sx, y: 20.4525 * sy))
        p.closeSubpath()
        p.move(to: CGPoint(x: 2.3408 * sx, y: 7.8956 * sy))
        p.addCurve(to: CGPoint(x: 4.7063 * sx, y: 5.9228 * sy), control1: CGPoint(x: 2.8717 * sx, y: 6.9794 * sy), control2: CGPoint(x: 3.7096 * sx, y: 6.2805 * sy))
        p.addLine(to: CGPoint(x: 4.7063 * sx, y: 11.6000 * sy))
        p.addCurve(to: CGPoint(x: 5.0942 * sx, y: 12.2765 * sy), control1: CGPoint(x: 4.7026 * sx, y: 11.8793 * sy), control2: CGPoint(x: 4.8513 * sx, y: 12.1386 * sy))
        p.addLine(to: CGPoint(x: 10.9086 * sx, y: 15.6308 * sy))
        p.addLine(to: CGPoint(x: 8.8885 * sx, y: 16.7993 * sy))
        p.addCurve(to: CGPoint(x: 8.8175 * sx, y: 16.7993 * sy), control1: CGPoint(x: 8.8663 * sx, y: 16.8111 * sy), control2: CGPoint(x: 8.8397 * sx, y: 16.8111 * sy))
        p.addLine(to: CGPoint(x: 3.9872 * sx, y: 14.0128 * sy))
        p.addCurve(to: CGPoint(x: 2.3408 * sx, y: 7.8720 * sy), control1: CGPoint(x: 1.8408 * sx, y: 12.7686 * sy), control2: CGPoint(x: 1.1047 * sx, y: 10.0230 * sy))
        p.closeSubpath()
        p.move(to: CGPoint(x: 18.9371 * sx, y: 11.7514 * sy))
        p.addLine(to: CGPoint(x: 13.1038 * sx, y: 8.3640 * sy))
        p.addLine(to: CGPoint(x: 15.1192 * sx, y: 7.2000 * sy))
        p.addCurve(to: CGPoint(x: 15.1902 * sx, y: 7.2000 * sy), control1: CGPoint(x: 15.1414 * sx, y: 7.1882 * sy), control2: CGPoint(x: 15.1680 * sx, y: 7.1882 * sy))
        p.addLine(to: CGPoint(x: 20.0205 * sx, y: 9.9913 * sy))
        p.addCurve(to: CGPoint(x: 19.3440 * sx, y: 18.0955 * sy), control1: CGPoint(x: 23.3136 * sx, y: 11.8915 * sy), control2: CGPoint(x: 22.9065 * sx, y: 16.7676 * sy))
        p.addLine(to: CGPoint(x: 19.3440 * sx, y: 12.4183 * sy))
        p.addCurve(to: CGPoint(x: 18.9370 * sx, y: 11.7513 * sy), control1: CGPoint(x: 19.3355 * sx, y: 12.1397 * sy), control2: CGPoint(x: 19.1808 * sx, y: 11.8863 * sy))
        p.closeSubpath()
        p.move(to: CGPoint(x: 20.9478 * sx, y: 8.7283 * sy))
        p.addLine(to: CGPoint(x: 20.8058 * sx, y: 8.6431 * sy))
        p.addLine(to: CGPoint(x: 16.0323 * sx, y: 5.8613 * sy))
        p.addCurve(to: CGPoint(x: 15.2469 * sx, y: 5.8613 * sy), control1: CGPoint(x: 15.7898 * sx, y: 5.7190 * sy), control2: CGPoint(x: 15.4894 * sx, y: 5.7190 * sy))
        p.addLine(to: CGPoint(x: 9.4090 * sx, y: 9.2297 * sy))
        p.addLine(to: CGPoint(x: 9.4090 * sx, y: 6.8974 * sy))
        p.addCurve(to: CGPoint(x: 9.4374 * sx, y: 6.8359 * sy), control1: CGPoint(x: 9.4065 * sx, y: 6.8732 * sy), control2: CGPoint(x: 9.4174 * sx, y: 6.8496 * sy))
        p.addLine(to: CGPoint(x: 14.2677 * sx, y: 4.0493 * sy))
        p.addCurve(to: CGPoint(x: 20.9479 * sx, y: 8.7093 * sy), control1: CGPoint(x: 17.5693 * sx, y: 2.1473 * sy), control2: CGPoint(x: 21.5928 * sx, y: 4.9539 * sy))
        p.closeSubpath()
        p.move(to: CGPoint(x: 8.3065 * sx, y: 12.8630 * sy))
        p.addLine(to: CGPoint(x: 6.2865 * sx, y: 11.6992 * sy))
        p.addCurve(to: CGPoint(x: 6.2485 * sx, y: 11.6425 * sy), control1: CGPoint(x: 6.2660 * sx, y: 11.6869 * sy), control2: CGPoint(x: 6.2521 * sx, y: 11.6661 * sy))
        p.addLine(to: CGPoint(x: 6.2485 * sx, y: 6.0742 * sy))
        p.addCurve(to: CGPoint(x: 13.6242 * sx, y: 2.6205 * sy), control1: CGPoint(x: 6.2535 * sx, y: 2.2647 * sy), control2: CGPoint(x: 10.6950 * sx, y: 0.1849 * sy))
        p.addLine(to: CGPoint(x: 13.4822 * sx, y: 2.7010 * sy))
        p.addLine(to: CGPoint(x: 8.7040 * sx, y: 5.4590 * sy))
        p.addCurve(to: CGPoint(x: 8.3113 * sx, y: 6.1403 * sy), control1: CGPoint(x: 8.4621 * sx, y: 5.6009 * sy), control2: CGPoint(x: 8.3128 * sx, y: 5.8598 * sy))
        p.closeSubpath()
        // Inner hexagon
        p.move(to: CGPoint(x: 9.4041 * sx, y: 10.4976 * sy))
        p.addLine(to: CGPoint(x: 12.0061 * sx, y: 8.9978 * sy))
        p.addLine(to: CGPoint(x: 14.6130 * sx, y: 10.4976 * sy))
        p.addLine(to: CGPoint(x: 14.6130 * sx, y: 13.4970 * sy))
        p.addLine(to: CGPoint(x: 12.0156 * sx, y: 14.9967 * sy))
        p.addLine(to: CGPoint(x: 9.4089 * sx, y: 13.4970 * sy))
        p.closeSubpath()
        return p
    }
}
