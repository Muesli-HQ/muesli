import Foundation
import MuesliCore

enum OnboardingFlow {
    struct UseCaseSelectionState: Equatable {
        let selectedUseCase: OnboardingUseCase
        let selectionBeforeEverything: OnboardingUseCase?
    }

    enum PermissionAdvanceAction: Equatable {
        case restartForDictationTest
        case finish
        case next
    }

    enum DictationTestMonitorAction: Equatable {
        case start
        case stop(cancelTestDictation: Bool)
        case none
    }

    enum Step: Int {
        case welcome = 0
        case model = 1
        case hotkey = 2
        case permissions = 3
        case dictationTest = 4
        case meetingSummary = 5
        case calendarAccess = 6
        case importApps = 7
    }

    static let dictationTestStep = Step.dictationTest.rawValue

    /// Reconfirm a restored model whenever sanitization replaces it, without skipping
    /// earlier setup steps or discarding the permission gate for unchanged selections.
    static func modelGatedResumeStep(
        requestedStep: Int,
        initialBackend: BackendOption,
        resolvedBackend: BackendOption,
        currentOSVersion: OperatingSystemVersion = BackendOption.currentOSVersion
    ) -> Int {
        let mustChooseModel = resolvedBackend != initialBackend
            || !initialBackend.isCompatible(currentOSVersion: currentOSVersion)
        return mustChooseModel && requestedStep > Step.model.rawValue
            ? Step.model.rawValue : requestedStep
    }

    static func hasCompletedPermissionsStep(resumingAt step: Int) -> Bool {
        step > Step.permissions.rawValue
    }

    static func shouldSchedulePermissionAdvance(
        currentStep: Int,
        requiredPermissionsGranted: Bool,
        hasCompletedPermissionsStep: Bool,
        hasScheduledTask: Bool,
        requiresRestart: Bool = false
    ) -> Bool {
        currentStep == Step.permissions.rawValue
            && requiredPermissionsGranted
            && !hasCompletedPermissionsStep
            && !hasScheduledTask
            && !requiresRestart
    }

    static func canContinueMeetingSummary(
        backend: MeetingSummaryBackendOption,
        apiKey: String,
        isChatGPTAuthenticated: Bool,
        isOpenRouterAuthenticated: Bool,
        claudeCodeAuthStatus: ClaudeCodeAuthenticationStatus?,
        hasResolvedEnvironmentKey: Bool = false
    ) -> Bool {
        let hasKey = !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        switch backend {
        case .chatGPT:
            return isChatGPTAuthenticated
        case .openAI, .anthropic, .gemini:
            return hasKey || hasResolvedEnvironmentKey
        case .openRouter:
            return isOpenRouterAuthenticated || hasKey
        case .claudeCode:
            return claudeCodeAuthStatus == .signedIn
        case .ollama:
            return true
        default:
            return true
        }
    }

    static func toggling(
        _ capability: OnboardingCapability,
        in state: UseCaseSelectionState
    ) -> UseCaseSelectionState {
        UseCaseSelectionState(
            selectedUseCase: state.selectedUseCase.toggling(capability),
            selectionBeforeEverything: nil
        )
    }

    static func togglingEverything(in state: UseCaseSelectionState) -> UseCaseSelectionState {
        if state.selectedUseCase == .everything {
            guard let previousSelection = state.selectionBeforeEverything else { return state }
            return UseCaseSelectionState(
                selectedUseCase: previousSelection,
                selectionBeforeEverything: nil
            )
        }
        return UseCaseSelectionState(
            selectedUseCase: .everything,
            selectionBeforeEverything: state.selectedUseCase
        )
    }

    static func permissionAdvanceAction(
        for useCase: OnboardingUseCase,
        currentStepIndex: Int,
        orderedStepCount: Int,
        hasCompletedPermissionsStep: Bool = false,
        hadPushToTalkPermissionsAtLaunch: Bool = false
    ) -> PermissionAdvanceAction {
        if hasCompletedPermissionsStep {
            return currentStepIndex == orderedStepCount - 1 ? .finish : .next
        }
        if useCase.includesPushToTalk && !hadPushToTalkPermissionsAtLaunch {
            return .restartForDictationTest
        }
        if currentStepIndex == orderedStepCount - 1 { return .finish }
        return .next
    }

    static func shouldReclassifyVoiceNotesAsDictation(
        previousUseCase: OnboardingUseCase,
        permissions: OnboardingPermissionSnapshot
    ) -> Bool {
        previousUseCase.includesVoiceNotes
            && !previousUseCase.includesDictation
            && OnboardingPermissionGate.hasRequiredDictationPermissions(permissions)
    }

    static func reclassifiedDictationUseCase(
        from previousUseCase: OnboardingUseCase
    ) -> OnboardingUseCase {
        OnboardingUseCase.from(
            capabilities: previousUseCase.capabilities.union([.dictation])
        )
    }

    static func shouldStartDictationTestMonitor(
        currentStep: Int,
        dictationTestStep: Int,
        modelReady: Bool
    ) -> Bool {
        modelReady && currentStep >= dictationTestStep
    }

    static func dictationTestMonitorAction(
        currentStep: Int,
        dictationTestStep: Int,
        modelReady: Bool,
        monitorActive: Bool,
        dictationTesting: Bool
    ) -> DictationTestMonitorAction {
        guard currentStep >= dictationTestStep else { return .none }
        guard currentStep == dictationTestStep else {
            return monitorActive ? .stop(cancelTestDictation: dictationTesting) : .none
        }
        guard modelReady else {
            return .stop(cancelTestDictation: dictationTesting)
        }
        return monitorActive ? .none : .start
    }

    static func orderedSteps(
        for useCase: OnboardingUseCase,
        includeImportApps: Bool = false
    ) -> [Int] {
        var steps = [Step.welcome.rawValue]
        if useCase.includesPushToTalk || useCase.includesMeetings { steps.append(Step.model.rawValue) }
        if useCase.includesPushToTalk {
            steps += [Step.hotkey.rawValue, Step.permissions.rawValue, Step.dictationTest.rawValue]
        } else {
            steps += [Step.permissions.rawValue]
        }
        if includeImportApps {
            steps.append(Step.importApps.rawValue)
        }
        if useCase.includesMeetings {
            steps += [Step.meetingSummary.rawValue, Step.calendarAccess.rawValue]
        }
        return steps
    }

    /// Preserves a saved import-apps step during initialization until async
    /// external-app detection finishes instead of normalizing it away upfront.
    static func initialNormalizedStep(
        _ step: Int,
        for useCase: OnboardingUseCase
    ) -> Int {
        normalizedStep(
            step,
            for: useCase,
            includeImportApps: step == Step.importApps.rawValue
        )
    }

    static func normalizedStep(
        _ step: Int,
        for useCase: OnboardingUseCase,
        includeImportApps: Bool = false
    ) -> Int {
        let steps = orderedSteps(for: useCase, includeImportApps: includeImportApps)
        if steps.contains(step) { return step }
        if step == Step.importApps.rawValue {
            if steps.contains(Step.meetingSummary.rawValue) {
                return Step.meetingSummary.rawValue
            }
            return steps.last ?? Step.welcome.rawValue
        }
        return steps.first { $0 > step } ?? steps.last ?? Step.welcome.rawValue
    }

    static func stepIndex(
        _ step: Int,
        for useCase: OnboardingUseCase,
        includeImportApps: Bool = false
    ) -> Int {
        orderedSteps(for: useCase, includeImportApps: includeImportApps).firstIndex(of: step) ?? 0
    }

    static func canGoBack(
        from step: Int,
        useCase: OnboardingUseCase,
        dictationTestSucceeded: Bool,
        includeImportApps: Bool = false
    ) -> Bool {
        guard stepIndex(step, for: useCase, includeImportApps: includeImportApps) > 0 else { return false }
        return !(step == Step.dictationTest.rawValue && dictationTestSucceeded)
    }

    static func completionTab(for useCase: OnboardingUseCase) -> DashboardTab {
        useCase == .timeTurner ? .timeTurner : .timeline
    }
}
