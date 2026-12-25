import AVFoundation
import AppKit
import Foundation
import MuesliCore
import SQLite3
import Testing
@testable import MuesliNativeApp

@Suite("OnboardingFlow")
struct OnboardingFlowTests {
    @Test("Time Turner alone goes from Welcome to permissions, then screen history")
    func timeTurnerSteps() {
        #expect(OnboardingFlow.orderedSteps(for: .timeTurner) == [0, 3])
        #expect(OnboardingFlow.completionTab(for: .timeTurner) == .timeTurner)
    }

    @Test("Every nonempty workflow selection survives serialization")
    func capabilityRoundTrip() throws {
        let choices = OnboardingCapability.allCases
        for mask in 1..<(1 << choices.count) {
            let capabilities = Set(choices.indices.filter { mask & (1 << $0) != 0 }.map { choices[$0] })
            let choice = OnboardingUseCase.from(capabilities: capabilities)
            #expect(choice.capabilities == capabilities)
            #expect(OnboardingUseCase.resolved(choice.rawValue) == choice)
            let data = try JSONEncoder().encode(choice)
            #expect(try JSONDecoder().decode(OnboardingUseCase.self, from: data) == choice)
        }
    }

    @Test("Keycaps follow the physical side and commit once on release")
    func keycapPressAndRelease() {
        var gesture = ModifierKeyGesture()
        for (code, flag): (UInt16, NSEvent.ModifierFlags) in [
            (54, .command), (55, .command), (58, .option), (61, .option), (59, .control),
            (62, .control), (56, .shift), (60, .shift), (63, .function)
        ] {
            #expect(gesture.receive(.flagsChanged, keyCode: code, flags: flag) == nil)
            #expect(gesture.held == code)
            #expect(gesture.receive(.flagsChanged, keyCode: code, flags: []) == code)
            #expect(gesture.held == nil)
            #expect(gesture.receive(.flagsChanged, keyCode: code, flags: []) == nil)
        }
    }

    @Test("Typing, modifier chords and modified clicks never change the shortcut")
    func keycapIgnoresInterruptedPress() {
        for interruption: NSEvent.EventType in [.keyDown, .flagsChanged, .leftMouseDown] {
            var gesture = ModifierKeyGesture()
            _ = gesture.receive(.flagsChanged, keyCode: 55, flags: .command)
            _ = gesture.receive(interruption, keyCode: 56, flags: [.command, .shift])
            #expect(gesture.held == nil)
            #expect(gesture.receive(.flagsChanged, keyCode: 56, flags: .command) == nil)
            #expect(gesture.receive(.flagsChanged, keyCode: 55, flags: []) == nil)
        }
    }

    @Test("Restored supported models outside onboarding must be reconfirmed", arguments: [2, 3, 4, 5, 6])
    func replacedModelReturnsToSelection(_ requestedStep: Int) {
        let version = OperatingSystemVersion(majorVersion: 15, minorVersion: 0, patchVersion: 0)
        let initial = BackendOption.gemma4E2BLiteRT
        #expect(initial.isCompatible(currentOSVersion: version))
        let resolved = BackendOption.resolvedOnboardingBackend(initial, currentOSVersion: version)
        #expect(resolved != initial)
        #expect(OnboardingFlow.modelGatedResumeStep(
            requestedStep: requestedStep, initialBackend: initial,
            resolvedBackend: resolved, currentOSVersion: version
        ) == 1)
    }

    @Test("Unchanged supported onboarding models preserve the permission-gated step", arguments: [0, 1, 2, 3, 4, 5, 6])
    func unchangedModelPreservesResumeStep(_ requestedStep: Int) {
        let version = OperatingSystemVersion(majorVersion: 14, minorVersion: 8, patchVersion: 0)
        let initial = BackendOption.parakeetUnified
        #expect(OnboardingFlow.modelGatedResumeStep(
            requestedStep: requestedStep, initialBackend: initial,
            resolvedBackend: BackendOption.resolvedOnboardingBackend(initial, currentOSVersion: version),
            currentOSVersion: version
        ) == requestedStep)
    }

    @Test("OS-incompatible restored models return to selection without skipping welcome", arguments: [0, 1, 3, 4])
    func incompatibleModelRespectsEarlierSteps(_ requestedStep: Int) {
        let version = OperatingSystemVersion(majorVersion: 14, minorVersion: 8, patchVersion: 0)
        let initial = BackendOption.nemotron35Multilingual
        #expect(OnboardingFlow.modelGatedResumeStep(
            requestedStep: requestedStep, initialBackend: initial,
            resolvedBackend: BackendOption.resolvedOnboardingBackend(initial, currentOSVersion: version),
            currentOSVersion: version
        ) == min(requestedStep, 1))
    }

    @Test("Everything restores the prior capability union when toggled off")
    func everythingRestoresPriorSelection() {
        let prior = OnboardingFlow.UseCaseSelectionState(
            selectedUseCase: .voiceNotesAndMeetings,
            selectionBeforeEverything: nil
        )
        let everything = OnboardingFlow.togglingEverything(in: prior)

        #expect(everything.selectedUseCase == .everything)
        #expect(everything.selectionBeforeEverything == .voiceNotesAndMeetings)
        #expect(OnboardingFlow.togglingEverything(in: everything) == prior)
    }

    @Test("Everything remains selected after resume without an in-memory prior selection")
    func resumedEverythingDoesNotDiscardCapabilities() {
        let resumed = OnboardingFlow.UseCaseSelectionState(
            selectedUseCase: .everything,
            selectionBeforeEverything: nil
        )

        #expect(OnboardingFlow.togglingEverything(in: resumed) == resumed)
    }

    @Test("Individual capability changes clear the Everything restoration state")
    func capabilityToggleClearsEverythingHistory() {
        let everything = OnboardingFlow.UseCaseSelectionState(
            selectedUseCase: .everything,
            selectionBeforeEverything: .voiceNotesAndMeetings
        )
        let updated = OnboardingFlow.toggling(.voiceNotes, in: everything)

        #expect(updated.selectedUseCase.capabilities == [.dictation, .meetings, .timeTurner])
        #expect(updated.selectionBeforeEverything == nil)
    }

    @Test("voice notes orders push-to-talk steps without paste permission")
    func voiceNotesOrderedSteps() {
        #expect(OnboardingFlow.orderedSteps(for: .voiceNotes) == [0, 1, 2, 3, 4])
    }

    @Test("dictation orders dictation-only steps")
    func dictationOrderedSteps() {
        #expect(OnboardingFlow.orderedSteps(for: .dictation) == [0, 1, 2, 3, 4])
    }

    @Test("meetings orders meetings-only steps")
    func meetingsOrderedSteps() {
        #expect(OnboardingFlow.orderedSteps(for: .meetings) == [0, 1, 3, 5, 6])
    }

    @Test("dictation and meetings orders combined steps")
    func dictationAndMeetingsOrderedSteps() {
        #expect(OnboardingFlow.orderedSteps(for: .dictationAndMeetings) == [0, 1, 2, 3, 4, 5, 6])
    }

    @Test("multi-select unions include every required workflow step")
    func multiSelectUnionOrderedSteps() {
        #expect(OnboardingFlow.orderedSteps(for: .voiceNotesAndMeetings) == [0, 1, 2, 3, 4, 5, 6])
        #expect(OnboardingFlow.orderedSteps(for: .voiceNotesAndDictation) == [0, 1, 2, 3, 4])
        #expect(OnboardingFlow.orderedSteps(for: .everything) == [0, 1, 2, 3, 4, 5, 6])
    }

    @Test("restored calendar step uses macOS calendar access")
    func restoredRemovedCalendarStep() {
        for useCase: OnboardingUseCase in [.meetings, .dictationAndMeetings, .voiceNotesAndMeetings, .everything] {
            #expect(OnboardingFlow.normalizedStep(6, for: useCase) == OnboardingFlow.Step.calendarAccess.rawValue)
            #expect(OnboardingFlow.orderedSteps(for: useCase).last == OnboardingFlow.Step.calendarAccess.rawValue)
        }
    }

    @Test("normalized step advances over skipped steps")
    func normalizedStepAdvancesOverSkippedSteps() {
        #expect(OnboardingFlow.normalizedStep(2, for: .meetings) == 3)
        #expect(OnboardingFlow.normalizedStep(4, for: .meetings) == 5)
    }

    @Test("normalized step keeps valid steps and clamps after final step")
    func normalizedStepKeepsValidAndClampsAfterFinalStep() {
        #expect(OnboardingFlow.normalizedStep(3, for: .meetings) == 3)
        #expect(OnboardingFlow.normalizedStep(99, for: .dictation) == 4)
        #expect(OnboardingFlow.normalizedStep(4, for: .voiceNotes) == 4)
    }

    @Test("can go back is disabled after successful dictation test")
    func canGoBackAfterSuccessfulDictationTest() {
        #expect(!OnboardingFlow.canGoBack(
            from: OnboardingFlow.Step.dictationTest.rawValue,
            useCase: .dictation,
            dictationTestSucceeded: true
        ))
        #expect(OnboardingFlow.canGoBack(
            from: OnboardingFlow.Step.dictationTest.rawValue,
            useCase: .dictation,
            dictationTestSucceeded: false
        ))
    }

    @Test("can go back is disabled at first step")
    func canGoBackAtFirstStep() {
        #expect(!OnboardingFlow.canGoBack(
            from: OnboardingFlow.Step.welcome.rawValue,
            useCase: .dictationAndMeetings,
            dictationTestSucceeded: false
        ))
    }

    @Test("completion always opens Timeline, including deferred permission setup")
    func completionTab() {
        for useCase: OnboardingUseCase in [.meetings, .voiceNotes, .dictation, .dictationAndMeetings, .voiceNotesAndMeetings, .everything] {
            #expect(OnboardingFlow.completionTab(for: useCase) == .timeline)
        }
    }

    @Test("permission advancement has one capability-derived destination")
    func permissionAdvanceAction() {
        #expect(OnboardingFlow.permissionAdvanceAction(
            for: .dictation,
            currentStepIndex: 3,
            orderedStepCount: 5
        ) == .restartForDictationTest)
        #expect(OnboardingFlow.permissionAdvanceAction(
            for: .meetings,
            currentStepIndex: 2,
            orderedStepCount: 3
        ) == .finish)
        #expect(OnboardingFlow.permissionAdvanceAction(
            for: .meetings,
            currentStepIndex: 2,
            orderedStepCount: 5
        ) == .next)
        #expect(OnboardingFlow.permissionAdvanceAction(
            for: .dictation,
            currentStepIndex: 3,
            orderedStepCount: 5,
            hasCompletedPermissionsStep: true
        ) == .next)
    }

    @Test("completed permission steps do not auto-advance again on re-entry")
    func completedPermissionStepDoesNotAutoAdvanceAgain() {
        let resumedAfterPermissions = OnboardingFlow.hasCompletedPermissionsStep(
            resumingAt: OnboardingFlow.Step.dictationTest.rawValue
        )
        let resumedAtPermissions = OnboardingFlow.hasCompletedPermissionsStep(
            resumingAt: OnboardingFlow.Step.permissions.rawValue
        )
        let schedulesAfterCompletion = OnboardingFlow.shouldSchedulePermissionAdvance(
            currentStep: OnboardingFlow.Step.permissions.rawValue,
            requiredPermissionsGranted: true,
            hasCompletedPermissionsStep: true,
            hasScheduledTask: false
        )
        let schedulesInitialCompletion = OnboardingFlow.shouldSchedulePermissionAdvance(
            currentStep: OnboardingFlow.Step.permissions.rawValue,
            requiredPermissionsGranted: true,
            hasCompletedPermissionsStep: false,
            hasScheduledTask: false
        )

        #expect(resumedAfterPermissions)
        #expect(!resumedAtPermissions)
        #expect(!schedulesAfterCompletion)
        #expect(schedulesInitialCompletion)
        #expect(!OnboardingFlow.shouldSchedulePermissionAdvance(
            currentStep: OnboardingFlow.Step.permissions.rawValue,
            requiredPermissionsGranted: true,
            hasCompletedPermissionsStep: false,
            hasScheduledTask: false,
            requiresRestart: true
        ))
    }

    @Test("meeting summary continue requires configured credentials for selected provider")
    func meetingSummaryContinueRequiresCredentials() {
        #expect(!OnboardingFlow.canContinueMeetingSummary(
            backend: .chatGPT, apiKey: "", isChatGPTAuthenticated: false,
            isOpenRouterAuthenticated: false, claudeCodeAuthStatus: nil
        ))
        #expect(OnboardingFlow.canContinueMeetingSummary(
            backend: .chatGPT, apiKey: "", isChatGPTAuthenticated: true,
            isOpenRouterAuthenticated: false, claudeCodeAuthStatus: nil
        ))
        #expect(!OnboardingFlow.canContinueMeetingSummary(
            backend: .openAI, apiKey: "   ", isChatGPTAuthenticated: false,
            isOpenRouterAuthenticated: false, claudeCodeAuthStatus: nil
        ))
        #expect(OnboardingFlow.canContinueMeetingSummary(
            backend: .openAI, apiKey: "sk-test", isChatGPTAuthenticated: false,
            isOpenRouterAuthenticated: false, claudeCodeAuthStatus: nil
        ))
        #expect(!OnboardingFlow.canContinueMeetingSummary(
            backend: .anthropic, apiKey: "", isChatGPTAuthenticated: false,
            isOpenRouterAuthenticated: false, claudeCodeAuthStatus: nil
        ))
        #expect(OnboardingFlow.canContinueMeetingSummary(
            backend: .anthropic, apiKey: "sk-ant-test", isChatGPTAuthenticated: false,
            isOpenRouterAuthenticated: false, claudeCodeAuthStatus: nil
        ))
        #expect(!OnboardingFlow.canContinueMeetingSummary(
            backend: .openRouter, apiKey: "", isChatGPTAuthenticated: false,
            isOpenRouterAuthenticated: false, claudeCodeAuthStatus: nil
        ))
        #expect(OnboardingFlow.canContinueMeetingSummary(
            backend: .openRouter, apiKey: "", isChatGPTAuthenticated: false,
            isOpenRouterAuthenticated: true, claudeCodeAuthStatus: nil
        ))
        #expect(OnboardingFlow.canContinueMeetingSummary(
            backend: .openRouter, apiKey: "sk-or-test", isChatGPTAuthenticated: false,
            isOpenRouterAuthenticated: false, claudeCodeAuthStatus: nil
        ))
        #expect(!OnboardingFlow.canContinueMeetingSummary(
            backend: .claudeCode, apiKey: "", isChatGPTAuthenticated: false,
            isOpenRouterAuthenticated: false, claudeCodeAuthStatus: .signedOut
        ))
        #expect(OnboardingFlow.canContinueMeetingSummary(
            backend: .claudeCode, apiKey: "", isChatGPTAuthenticated: false,
            isOpenRouterAuthenticated: false, claudeCodeAuthStatus: .signedIn
        ))
        #expect(OnboardingFlow.canContinueMeetingSummary(
            backend: .ollama, apiKey: "", isChatGPTAuthenticated: false,
            isOpenRouterAuthenticated: false, claudeCodeAuthStatus: nil
        ))
    }

    @Test("automatic dictation reclassification applies to all voice-note-only onboarding workflows")
    func voiceNoteReclassificationPolicy() {
        let granted = OnboardingPermissionSnapshot(
            microphone: true,
            accessibility: true,
            inputMonitoring: true,
            systemAudio: false,
            screenRecording: false
        )

        let voiceNotesAndTimeTurner = OnboardingUseCase.from(capabilities: [.voiceNotes, .timeTurner])
        let voiceNotesMeetingsTimeTurner = OnboardingUseCase.from(capabilities: [.voiceNotes, .meetings, .timeTurner])
        let upgradeCases: [(OnboardingUseCase, OnboardingUseCase)] = [
            (.voiceNotes, .voiceNotesAndDictation),
            (.voiceNotesAndMeetings, OnboardingUseCase.from(capabilities: [.voiceNotes, .dictation, .meetings])),
            (voiceNotesAndTimeTurner, OnboardingUseCase.from(capabilities: [.voiceNotes, .dictation, .timeTurner])),
            (voiceNotesMeetingsTimeTurner, OnboardingUseCase.from(capabilities: [.voiceNotes, .dictation, .meetings, .timeTurner])),
        ]
        for (source, expected) in upgradeCases {
            #expect(OnboardingFlow.shouldReclassifyVoiceNotesAsDictation(
                previousUseCase: source,
                permissions: granted
            ))
            let upgraded = OnboardingFlow.reclassifiedDictationUseCase(from: source)
            #expect(upgraded == expected)
            #expect(expected.includesVoiceNotes)
            #expect(expected.includesDictation)
            #expect(!OnboardingFlow.shouldReclassifyVoiceNotesAsDictation(
                previousUseCase: expected,
                permissions: granted
            ))
        }

        let unchangedCases: [OnboardingUseCase] = [
            .dictation,
            .dictationAndMeetings,
            .meetings,
            .voiceNotesAndDictation,
            .everything,
        ]
        for useCase in unchangedCases {
            #expect(!OnboardingFlow.shouldReclassifyVoiceNotesAsDictation(
                previousUseCase: useCase,
                permissions: granted
            ))
        }

        for missing in [
            OnboardingPermissionSnapshot(microphone: false, accessibility: true, inputMonitoring: true, systemAudio: false, screenRecording: false),
            OnboardingPermissionSnapshot(microphone: true, accessibility: false, inputMonitoring: true, systemAudio: false, screenRecording: false),
            OnboardingPermissionSnapshot(microphone: true, accessibility: true, inputMonitoring: false, systemAudio: false, screenRecording: false),
        ] {
            #expect(!OnboardingFlow.shouldReclassifyVoiceNotesAsDictation(
                previousUseCase: .voiceNotes,
                permissions: missing
            ))
            #expect(!OnboardingFlow.shouldReclassifyVoiceNotesAsDictation(
                previousUseCase: .voiceNotesAndMeetings,
                permissions: missing
            ))
        }
    }

    @Test("reclassifyVoiceNotesAsDictationIfReady upgrades voice_notes_and_meetings and ignores incomplete onboarding")
    @MainActor
    func reclassifyVoiceNotesAndMeetingsPersistsDictationAndMeetings() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("onboarding-reclassify-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = DictationStore(databaseURL: directory.appendingPathComponent("muesli.db"))
        try store.migrateIfNeeded()
        let configStore = makeTestConfigStore(supportDirectory: directory)

        var completedConfig = AppConfig()
        completedConfig.hasCompletedOnboarding = true
        completedConfig.onboardingUseCase = OnboardingUseCase.voiceNotesAndMeetings.rawValue
        configStore.save(completedConfig)

        let controller = MuesliController(
            runtime: RuntimePaths(repoRoot: directory, menuIcon: nil, appIcon: nil, bundlePath: nil),
            dictationStore: store,
            configStore: configStore,
            hotkeyMonitor: HotkeyMonitor(registerEvents: { {} })
        )
        defer { controller.stopHotkeyMonitor() }

        controller.reclassifyVoiceNotesAsDictationIfReady(
            microphoneGranted: true,
            accessibilityGranted: false,
            inputMonitoringGranted: true
        )
        #expect(controller.config.resolvedOnboardingUseCase == .voiceNotesAndMeetings)
        #expect(configStore.load().resolvedOnboardingUseCase == .voiceNotesAndMeetings)

        let expectedUpgraded = OnboardingUseCase.from(capabilities: [.voiceNotes, .dictation, .meetings])
        controller.reclassifyVoiceNotesAsDictationIfReady(
            microphoneGranted: true,
            accessibilityGranted: true,
            inputMonitoringGranted: true
        )
        #expect(expectedUpgraded.includesVoiceNotes && expectedUpgraded.includesDictation && expectedUpgraded.includesMeetings)
        #expect(controller.config.resolvedOnboardingUseCase == expectedUpgraded)
        #expect(configStore.load().resolvedOnboardingUseCase == expectedUpgraded)

        let incompleteDirectory = directory.appendingPathComponent("incomplete")
        try FileManager.default.createDirectory(at: incompleteDirectory, withIntermediateDirectories: true)
        let incompleteStore = DictationStore(databaseURL: incompleteDirectory.appendingPathComponent("muesli.db"))
        try incompleteStore.migrateIfNeeded()
        let incompleteConfigStore = makeTestConfigStore(supportDirectory: incompleteDirectory)

        var incompleteConfig = AppConfig()
        incompleteConfig.hasCompletedOnboarding = false
        incompleteConfig.onboardingUseCase = OnboardingUseCase.voiceNotesAndMeetings.rawValue
        incompleteConfigStore.save(incompleteConfig)

        let incompleteController = MuesliController(
            runtime: RuntimePaths(repoRoot: incompleteDirectory, menuIcon: nil, appIcon: nil, bundlePath: nil),
            dictationStore: incompleteStore,
            configStore: incompleteConfigStore,
            hotkeyMonitor: HotkeyMonitor(registerEvents: { {} })
        )
        defer { incompleteController.stopHotkeyMonitor() }
        incompleteController.reclassifyVoiceNotesAsDictationIfReady(
            microphoneGranted: true,
            accessibilityGranted: true,
            inputMonitoringGranted: true
        )
        #expect(incompleteController.config.resolvedOnboardingUseCase == .voiceNotesAndMeetings)
        #expect(incompleteConfigStore.load().resolvedOnboardingUseCase == .voiceNotesAndMeetings)
    }

    @Test("dictation monitor stops and cancels active testing when readiness is lost")
    func dictationMonitorStopsWhenReadinessIsLost() {
        #expect(OnboardingFlow.dictationTestMonitorAction(
            currentStep: OnboardingFlow.dictationTestStep,
            dictationTestStep: OnboardingFlow.dictationTestStep,
            modelReady: false,
            monitorActive: true,
            dictationTesting: true
        ) == .stop(cancelTestDictation: true))
    }

    @Test("dictation monitor does not start twice for repeated ready updates")
    func dictationMonitorDoesNotDuplicateStarts() {
        #expect(OnboardingFlow.dictationTestMonitorAction(
            currentStep: OnboardingFlow.dictationTestStep,
            dictationTestStep: OnboardingFlow.dictationTestStep,
            modelReady: true,
            monitorActive: false,
            dictationTesting: false
        ) == .start)
        #expect(OnboardingFlow.dictationTestMonitorAction(
            currentStep: OnboardingFlow.dictationTestStep,
            dictationTestStep: OnboardingFlow.dictationTestStep,
            modelReady: true,
            monitorActive: true,
            dictationTesting: false
        ) == .none)
    }

    @Test("dictation monitor does not start on a later meeting step")
    func dictationMonitorDoesNotStartAfterSkippedStep() {
        #expect(OnboardingFlow.dictationTestMonitorAction(
            currentStep: OnboardingFlow.Step.meetingSummary.rawValue,
            dictationTestStep: OnboardingFlow.dictationTestStep,
            modelReady: true,
            monitorActive: false,
            dictationTesting: false
        ) == .none)
        #expect(OnboardingFlow.dictationTestMonitorAction(
            currentStep: OnboardingFlow.Step.meetingSummary.rawValue,
            dictationTestStep: OnboardingFlow.dictationTestStep,
            modelReady: true,
            monitorActive: true,
            dictationTesting: true
        ) == .stop(cancelTestDictation: true))
    }

    @Test("extreme ETA values are omitted instead of overflowing")
    func extremeETAReturnsUnknown() {
        #expect(ModelDownloadDisplayFormatting.eta(Double.greatestFiniteMagnitude) == nil)
        #expect(ModelDownloadDisplayFormatting.eta(.infinity) == nil)
        #expect(ModelDownloadDisplayFormatting.eta(3_600) == "1h 00m")
    }
    @Test("Indicator reports whole-download percentage and transfer ETA only")
    func indicatorDownloadProgress() {
        let progress = ModelDownloadProgress(modelID: "test", phase: .downloading,
            currentFile: "weights", completedBytes: 42, totalBytes: 100,
            currentFileCompletedBytes: 42, currentFileTotalBytes: 50,
            bytesPerSecond: 2, estimatedSecondsRemaining: 29, retryCount: 0,
            completedFileCount: 0, totalFileCount: 2, message: nil)
        #expect(ModelDownloadDisplayFormatting.indicatorMessage(progress, modelName: "Bodhan Core Lite")
            == "Downloading Bodhan Core Lite · 42% · ~29s left")
        let preparing = progress.replacing(phase: .preparing, message: "Warming up Bodhan Core Lite…")
        #expect(ModelDownloadDisplayFormatting.indicatorMessage(preparing, modelName: "Bodhan Core Lite")
            == "Warming up Bodhan Core Lite…")
        let unknown = ModelDownloadProgress(modelID: "test", phase: .downloading,
            currentFile: "weights", completedBytes: 42, totalBytes: nil,
            currentFileCompletedBytes: 42, currentFileTotalBytes: 50,
            bytesPerSecond: 2, estimatedSecondsRemaining: 4, retryCount: 0,
            completedFileCount: 0, totalFileCount: 2, message: nil)
        #expect(ModelDownloadDisplayFormatting.indicatorMessage(unknown, modelName: "Model") == "Downloading Model")
    }

    @Test("import apps step appears right after dictation test when external apps are detected")
    func importAppsStepPlacement() {
        #expect(OnboardingFlow.orderedSteps(for: .dictation, includeImportApps: true) == [0, 1, 2, 3, 4, 7])
        #expect(OnboardingFlow.orderedSteps(for: .dictationAndMeetings, includeImportApps: true) == [0, 1, 2, 3, 4, 7, 5, 6])
        #expect(OnboardingFlow.orderedSteps(for: .meetings, includeImportApps: true) == [0, 1, 3, 7, 5, 6])
        #expect(OnboardingFlow.normalizedStep(OnboardingFlow.Step.importApps.rawValue, for: .dictationAndMeetings, includeImportApps: false) == OnboardingFlow.Step.meetingSummary.rawValue)
        #expect(OnboardingFlow.normalizedStep(OnboardingFlow.Step.importApps.rawValue, for: .dictation, includeImportApps: false) == OnboardingFlow.Step.dictationTest.rawValue)
    }

    @Test("detects Wispr Flow, Willow Voice, and Granola from synthetic local fixtures")
    func externalAppMigrationDetectionAndParsing() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("muesli-migration-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let appsDir = tempRoot.appendingPathComponent("Applications", isDirectory: true)
        let supportDir = tempRoot.appendingPathComponent("Support", isDirectory: true)
        try fm.createDirectory(at: appsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: supportDir, withIntermediateDirectories: true)

        // Synthetic Wispr Flow fixture
        let wisprSupport = supportDir.appendingPathComponent("Wispr Flow", isDirectory: true)
        try fm.createDirectory(at: wisprSupport, withIntermediateDirectories: true)
        let sqliteURL = wisprSupport.appendingPathComponent("flow.sqlite")
        var db: OpaquePointer?
        #expect(sqlite3_open(sqliteURL.path, &db) == SQLITE_OK)
        defer { if let db { sqlite3_close(db) } }
        let createSQL = """
        CREATE TABLE Dictionary (
            id TEXT PRIMARY KEY,
            phrase TEXT NOT NULL,
            replacement TEXT,
            frequencyUsed INTEGER NOT NULL DEFAULT 0,
            isDeleted INTEGER NOT NULL DEFAULT 0,
            isSnippet INTEGER NOT NULL DEFAULT 0
        );
        INSERT INTO Dictionary (id, phrase, replacement, frequencyUsed, isDeleted, isSnippet) VALUES
            ('1', 'Muesli', NULL, 1, 0, 0),
            ('2', 'musli', 'Muesli', 1, 0, 0),
            ('3', 'my email', 'hello@example.com', 5, 0, 1),
            ('3b', 'My Email', 'stale@example.com', 1, 0, 1),
            ('4', 'DeletedWord', NULL, 1, 1, 0),
            ('5', 'wispr referral', 'Try Flow free: https://wisprflow.ai/r/SAMPLE123', 1, 0, 1);
        """
        #expect(sqlite3_exec(db, createSQL, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)
        db = nil

        // Synthetic Willow Voice fixture (preferences only, no local dictionary -> omitted)
        let willowPrefsDir = supportDir
            .appendingPathComponent("com.seewillow.WillowMac/Preferences", isDirectory: true)
        try fm.createDirectory(at: willowPrefsDir, withIntermediateDirectories: true)
        let willowPrefs: [String: Any] = ["audioRecordingSounds": true]
        try JSONSerialization.data(withJSONObject: willowPrefs)
            .write(to: willowPrefsDir.appendingPathComponent("preferences.json"))

        // Synthetic Granola app fixture
        try fm.createDirectory(at: appsDir.appendingPathComponent("Granola.app", isDirectory: true), withIntermediateDirectories: true)

        let detected = ExternalAppMigrationDiscovery.detectInstalledApps(
            applicationDirectories: [appsDir],
            applicationSupportDirectory: supportDir,
            bundleURLResolver: { _ in nil }
        )

        #expect(detected.map(\.kind) == [.wisprFlow, .granola])

        let wispr = try #require(detected.first { $0.kind == .wisprFlow })
        let wisprPayload = try #require(wispr.directPayload)
        #expect(wisprPayload.vocabularyCount == 1)
        #expect(wisprPayload.correctionCount == 1)
        #expect(wisprPayload.shortcutCount == 1)
        #expect(wisprPayload.words.count == 2) // Muesli (with alias "musli") + deduplicated "my email" shortcut
        let vocabWord = try #require(wisprPayload.words.first { $0.kind == .vocabulary })
        #expect(vocabWord.word == "Muesli")
        #expect(vocabWord.aliases == ["musli"])
        #expect(vocabWord.importSource == "Wispr Flow")
        let shortcut = try #require(wisprPayload.words.first { $0.kind == .shortcut })
        #expect(shortcut.word == "my email")
        #expect(shortcut.replacement == "hello@example.com")
        #expect(shortcut.importSource == "Wispr Flow")
        #expect(ExternalAppMigrationDiscovery.isWisprReferralShortcut(
            phrase: "share flow",
            replacement: "https://wisprflow.ai/r/ABC123"
        ))
        #expect(!ExternalAppMigrationDiscovery.isWisprReferralShortcut(
            phrase: "my email",
            replacement: "hello@example.com"
        ))

        let encodedWords = try CustomWordDictionaryCodec.encode(wisprPayload.words)
        let decodedWords = try CustomWordDictionaryCodec.decode(encodedWords)
        #expect(decodedWords.allSatisfy { $0.importSource == "Wispr Flow" })

        let granola = try #require(detected.first { $0.kind == .granola })
        #expect(granola.supportsGuidedMeetingImport)
        #expect(!granola.hasDirectImportableData)
    }

    @Test("mic reception RMS calculation distinguishes silence from voice signal")
    func micReceptionRMSDecibels() throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let silentBuffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 256))
        silentBuffer.frameLength = 256
        #expect(OnboardingMicLevelMonitor.rmsDecibels(from: silentBuffer) == -160)

        let loudBuffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 256))
        loudBuffer.frameLength = 256
        let samples = try #require(loudBuffer.floatChannelData?[0])
        for i in 0..<256 { samples[i] = 0.25 }
        let db = OnboardingMicLevelMonitor.rmsDecibels(from: loudBuffer)
        #expect(db > -15 && db < -10)
    }

    @Test("external app import lifecycle guards re-entry, navigation, and retry")
    func externalAppImportLifecycleGuards() {
        #expect(ExternalAppMigrationLifecycle.canStartImport(state: .idle))
        #expect(ExternalAppMigrationLifecycle.canStartImport(state: .failed("error")))
        #expect(!ExternalAppMigrationLifecycle.canStartImport(state: .importing))
        #expect(!ExternalAppMigrationLifecycle.canStartImport(state: .imported("done")))

        let idleStates: [ExternalDictationAppKind: ExternalAppImportState] = [
            .wisprFlow: .idle,
            .willowVoice: .imported("Imported 2 preferences"),
        ]
        #expect(ExternalAppMigrationLifecycle.canNavigate(states: idleStates, isPresentingGuidedImport: false))
        #expect(!ExternalAppMigrationLifecycle.canNavigate(states: idleStates, isPresentingGuidedImport: true))

        var busyStates = idleStates
        busyStates[.wisprFlow] = .importing
        #expect(!ExternalAppMigrationLifecycle.canNavigate(states: busyStates, isPresentingGuidedImport: false))
        #expect(ExternalAppMigrationLifecycle.isAnyImportInProgress(states: busyStates, isPresentingGuidedImport: false))

        let wispr = DetectedExternalApp(
            kind: .wisprFlow,
            appURL: nil,
            supportDirectoryURL: nil,
            directPayload: ExternalAppImportPayload(
                words: [CustomWord(word: "Muesli", kind: .vocabulary)],
                vocabularyCount: 1,
                correctionCount: 0,
                shortcutCount: 0
            ),
            supportsGuidedMeetingImport: false
        )
        let willow = DetectedExternalApp(
            kind: .willowVoice,
            appURL: nil,
            supportDirectoryURL: nil,
            directPayload: ExternalAppImportPayload(
                words: [CustomWord(word: "WillowWord", kind: .vocabulary)],
                vocabularyCount: 1,
                correctionCount: 0,
                shortcutCount: 0
            ),
            supportsGuidedMeetingImport: false
        )
        let granola = DetectedExternalApp(
            kind: .granola,
            appURL: nil,
            supportDirectoryURL: nil,
            directPayload: nil,
            supportsGuidedMeetingImport: true
        )

        #expect(ExternalAppMigrationLifecycle.pendingDirectImportApps(in: [wispr, willow, granola], states: idleStates).map(\.kind) == [.wisprFlow])
        #expect(ExternalAppMigrationLifecycle.granolaOutcomeSummary(importedCount: 3) == "Imported 3 meetings")
        #expect(ExternalAppMigrationLifecycle.granolaOutcomeSummary(importedCount: 1) == "Imported 1 meeting")
        #expect(ExternalAppMigrationLifecycle.granolaOutcomeSummary(importedCount: 0) == "Meetings already in muesli")

        #expect(throws: ExternalAppMigrationError.localDataUnavailable("Wispr Flow")) {
            _ = try ExternalAppMigrationDiscovery.loadFreshPayload(for: wispr)
        }
    }

    @Test("Granola import reminder schedules exactly 24 hours later and only delivers when Granola is detected")
    func granolaImportReminderPolicyAndPersistence() throws {
        let now = Date(timeIntervalSince1970: 1_765_800_000)
        let schedule = GranolaImportReminder.makeSchedule(now: now)
        #expect(schedule.dueAt.timeIntervalSince(schedule.scheduledAt) == 24 * 60 * 60)

        let tempFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("granola-reminder-test-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempFile) }

        GranolaImportReminder.save(schedule, to: tempFile)
        #expect(GranolaImportReminder.load(from: tempFile) == schedule)
        GranolaImportReminder.clear(at: tempFile)
        #expect(GranolaImportReminder.load(from: tempFile) == nil)

        // Never remind if Granola is not detected
        #expect(GranolaImportReminder.decision(
            for: schedule,
            now: now.addingTimeInterval(24 * 60 * 60),
            granolaDetected: false,
            onboardingCompleted: true,
            canPresentNow: true
        ) == .clearUnavailable)

        // Wait before the 24-hour mark
        #expect(GranolaImportReminder.decision(
            for: schedule,
            now: now.addingTimeInterval(23 * 60 * 60),
            granolaDetected: true,
            onboardingCompleted: true,
            canPresentNow: true
        ) == .wait(3600))

        // Wait while onboarding is still open
        #expect(GranolaImportReminder.decision(
            for: schedule,
            now: now.addingTimeInterval(24 * 60 * 60),
            granolaDetected: true,
            onboardingCompleted: false,
            canPresentNow: true
        ) == .wait(60))

        // Defer briefly if user is actively recording or another prompt is visible
        #expect(GranolaImportReminder.decision(
            for: schedule,
            now: now.addingTimeInterval(24 * 60 * 60),
            granolaDetected: true,
            onboardingCompleted: true,
            canPresentNow: false
        ) == .wait(30))

        // Deliver exactly at/after 24 hours when Granola is detected and app is idle
        #expect(GranolaImportReminder.decision(
            for: schedule,
            now: now.addingTimeInterval(24 * 60 * 60),
            granolaDetected: true,
            onboardingCompleted: true,
            canPresentNow: true
        ) == .deliver)
    }

    @Test("onboarding dictation shortcut never conflicts with secondary feature shortcuts and takes precedence")
    func onboardingDictationShortcutTakesPrecedence() {
        let fnKey = HotkeyConfig(keyCode: 63, label: "Fn")
        #expect(ShortcutHotkeyPolicy.validateOnboardingDictationHotkey(fnKey, activation: .pushToTalk).didUpdate)

        let chord = HotkeyConfig.combination(modifiers: [.control, .option], keyCode: 49)
        #expect(ShortcutHotkeyPolicy.validateOnboardingDictationHotkey(chord, activation: .toggle).didUpdate)
        #expect(!ShortcutHotkeyPolicy.validateOnboardingDictationHotkey(fnKey, activation: .toggle).didUpdate)

        let pasteKey = HotkeyConfig.combination(modifiers: [.control, .option], keyCode: 9)
        #expect(ShortcutHotkeyPolicy.validateOnboardingDictationHotkey(
            pasteKey,
            activation: .toggle,
            pasteHotkey: pasteKey
        ) == .conflict(message: ShortcutHotkeyPolicy.pasteConflictMessage))

        var config = AppConfig()
        config.enableQuilMode = true
        config.quilHotkey = fnKey
        config.enableComputerUseHotkey = true
        config.computerUseHotkey = fnKey
        config.enableMeetingRecordingHotkey = true
        config.meetingRecordingHotkey = fnKey
        config.enableFeedbackCapture = true
        config.feedbackCaptureHotkey = chord

        ShortcutHotkeyPolicy.applyOnboardingDictationPrecedence(hotkey: fnKey, to: &config)
        #expect(!config.enableQuilMode)
        #expect(!config.enableComputerUseHotkey)
        #expect(!config.enableMeetingRecordingHotkey)
        #expect(config.enableFeedbackCapture) // non-overlapping Vidshot stays enabled

        ShortcutHotkeyPolicy.applyOnboardingDictationPrecedence(hotkey: chord, to: &config)
        #expect(!config.enableFeedbackCapture)
    }

    @Test("mic speech level stays strictly zero for room ambient noise and rises smoothly on speech")
    func micSpeechLevelGatesAmbientNoise() {
        #expect(OnboardingMicLevelMonitor.speechLevel(decibels: -60, ambientNoiseFloorDB: -52) == 0)
        #expect(OnboardingMicLevelMonitor.speechLevel(decibels: -52, ambientNoiseFloorDB: -52) == 0)
        #expect(OnboardingMicLevelMonitor.speechLevel(decibels: -46, ambientNoiseFloorDB: -52) == 0)
        #expect(OnboardingMicLevelMonitor.speechLevel(decibels: -45, ambientNoiseFloorDB: -52) == 0)

        let softVoice = OnboardingMicLevelMonitor.speechLevel(decibels: -36, ambientNoiseFloorDB: -52)
        let normalVoice = OnboardingMicLevelMonitor.speechLevel(decibels: -26, ambientNoiseFloorDB: -52)
        let loudVoice = OnboardingMicLevelMonitor.speechLevel(decibels: -14, ambientNoiseFloorDB: -52)
        #expect(softVoice > 0.15 && softVoice < normalVoice)
        #expect(normalVoice > 0.45 && normalVoice < loudVoice)
        #expect(loudVoice == 1.0)
    }

    @Test("per-item external app import selection and duplicate shortcut conflict resolution")
    func externalAppImportSelectionAndShortcutConflictResolution() {
        let word1 = CustomWord(word: "Muesli", kind: .vocabulary, importSource: "Wispr Flow")
        let wisprEmail = CustomWord(word: "my email", replacement: "work@example.com", kind: .shortcut, importSource: "Wispr Flow")
        let wisprCal = CustomWord(word: "book time", replacement: "https://cal.example/new", kind: .shortcut, importSource: "Wispr Flow")
        let wisprIdentical = CustomWord(word: "my site", replacement: "https://muesli.works", kind: .shortcut, importSource: "Wispr Flow")

        let willowEmail = CustomWord(word: "My Email", replacement: "personal@example.com", kind: .shortcut, importSource: "Willow Voice")

        let newerDate = Date(timeIntervalSince1970: 1_765_900_000)
        let olderDate = Date(timeIntervalSince1970: 1_765_800_000)

        let wispr = DetectedExternalApp(
            kind: .wisprFlow,
            appURL: nil,
            supportDirectoryURL: nil,
            directPayload: ExternalAppImportPayload(
                words: [word1, wisprEmail, wisprCal, wisprIdentical],
                vocabularyCount: 1,
                correctionCount: 0,
                shortcutCount: 3
            ),
            supportsGuidedMeetingImport: false,
            lastModifiedAt: newerDate
        )
        let willow = DetectedExternalApp(
            kind: .willowVoice,
            appURL: nil,
            supportDirectoryURL: nil,
            directPayload: ExternalAppImportPayload(
                words: [willowEmail],
                vocabularyCount: 0,
                correctionCount: 0,
                shortcutCount: 1
            ),
            supportsGuidedMeetingImport: false,
            lastModifiedAt: olderDate
        )

        let existingMuesliWords = [
            CustomWord(word: "book time", replacement: "https://cal.example/existing", kind: .shortcut),
            CustomWord(word: "my site", replacement: "https://muesli.works", kind: .shortcut),
        ]

        let resolution = ExternalShortcutConflictResolver.resolve(
            apps: [willow, wispr],
            existingWords: existingMuesliWords
        )

        // Existing muesli shortcuts (exact or conflicting) default to unchecked so muesli is never silently overwritten.
        #expect(resolution.conflict(for: wisprCal, in: .wisprFlow) == .existingMuesliShortcut(currentReplacement: "https://cal.example/existing"))
        #expect(resolution.conflict(for: wisprIdentical, in: .wisprFlow) == .alreadyInMuesli)
        #expect(resolution.conflict(for: wisprEmail, in: .wisprFlow) == nil)
        #expect(resolution.conflict(for: willowEmail, in: .willowVoice) == .otherAppShortcut(
            appKind: .wisprFlow,
            appName: "Wispr Flow",
            otherReplacement: "work@example.com"
        ))
        #expect(resolution.reviewableConflictCount(for: .wisprFlow) == 1)
        #expect(resolution.reviewableConflictCount(for: .willowVoice) == 1)

        var selections = resolution.defaultSelections
        let wisprSel = selections[.wisprFlow] ?? ExternalAppImportSelection()
        let willowSel = selections[.willowVoice] ?? ExternalAppImportSelection()
        #expect(wisprSel.isWordSelected(word1))
        #expect(wisprSel.isWordSelected(wisprEmail))
        #expect(!wisprSel.isWordSelected(wisprCal))
        #expect(!wisprSel.isWordSelected(wisprIdentical))
        #expect(!willowSel.isWordSelected(willowEmail))

        // Selecting Willow's conflicting shortcut automatically unchecks Wispr's same-phrase shortcut.
        var updatedWillow = willowSel
        updatedWillow.setWord(willowEmail, selected: true)
        selections[.willowVoice] = updatedWillow
        ExternalShortcutConflictResolver.enforceMutualExclusion(
            selecting: willowEmail,
            in: .willowVoice,
            apps: [wispr, willow],
            selections: &selections
        )
        #expect(selections[.willowVoice]?.isWordSelected(willowEmail) == true)
        #expect(selections[.wisprFlow]?.isWordSelected(wisprEmail) == false)

        // Fresh payload filtering matches by normalized phrase/replacement even with new UUIDs.
        let reloadedWispr = ExternalAppImportPayload(
            words: [
                CustomWord(word: "Muesli", kind: .vocabulary, importSource: "Wispr Flow"),
                CustomWord(word: "my email", replacement: "work@example.com", kind: .shortcut, importSource: "Wispr Flow"),
            ],
            vocabularyCount: 1,
            correctionCount: 0,
            shortcutCount: 1
        )
        let filtered = (selections[.wisprFlow] ?? ExternalAppImportSelection()).filtering(reloadedWispr)
        #expect(filtered.words.map(\.word) == ["Muesli"])
    }

    @Test("Already-authorized push-to-talk launches skip redundant permission restart")
    func permissionAdvanceSkipsRestartWhenAlreadyAuthorizedAtLaunch() {
        #expect(
            OnboardingFlow.permissionAdvanceAction(
                for: .dictation,
                currentStepIndex: 3,
                orderedStepCount: 5,
                hasCompletedPermissionsStep: false,
                hadPushToTalkPermissionsAtLaunch: false
            ) == .restartForDictationTest
        )
        #expect(
            OnboardingFlow.permissionAdvanceAction(
                for: .dictation,
                currentStepIndex: 3,
                orderedStepCount: 5,
                hasCompletedPermissionsStep: false,
                hadPushToTalkPermissionsAtLaunch: true
            ) == .next
        )
        #expect(
            OnboardingFlow.permissionAdvanceAction(
                for: .voiceNotes,
                currentStepIndex: 3,
                orderedStepCount: 5,
                hasCompletedPermissionsStep: false,
                hadPushToTalkPermissionsAtLaunch: true
            ) == .next
        )
    }

    @Test("Saved import step is preserved across onboarding reopen until detection runs")
    func initialNormalizedStepPreservesSavedImportStep() {
        #expect(
            OnboardingFlow.initialNormalizedStep(
                OnboardingFlow.Step.importApps.rawValue,
                for: .dictation
            ) == OnboardingFlow.Step.importApps.rawValue
        )
        #expect(
            OnboardingFlow.initialNormalizedStep(
                OnboardingFlow.Step.importApps.rawValue,
                for: .everything
            ) == OnboardingFlow.Step.importApps.rawValue
        )
        #expect(
            OnboardingFlow.initialNormalizedStep(
                OnboardingFlow.Step.dictationTest.rawValue,
                for: .dictation
            ) == OnboardingFlow.Step.dictationTest.rawValue
        )
    }

    @Test("Wispr snippet import preserves literal indentation, trailing newlines, and whitespace-only expansions")
    func wisprSnippetImportPreservesLiteralWhitespace() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wispr-whitespace-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sqliteURL = tempDir.appendingPathComponent("flow.sqlite")
        var db: OpaquePointer?
        #expect(sqlite3_open(sqliteURL.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
        CREATE TABLE Dictionary (
            phrase TEXT,
            replacement TEXT,
            isSnippet INTEGER,
            isDeleted INTEGER,
            frequencyUsed INTEGER
        );
        INSERT INTO Dictionary VALUES ('sig block', '  Best,\n  Pranav\n', 1, 0, 5);
        INSERT INTO Dictionary VALUES ('four spaces', '    ', 1, 0, 3);
        INSERT INTO Dictionary VALUES ('empty snippet', '', 1, 0, 1);
        INSERT INTO Dictionary VALUES ('wispr docs', 'https://docs.wisprflow.ai/shortcuts', 1, 0, 2);
        INSERT INTO Dictionary VALUES ('wispr referral', 'https://wisprflow.ai/r/CODE123', 1, 0, 9);
        """
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)

        let parsed = ExternalAppMigrationDiscovery.readWisprFlowDictionary(at: sqliteURL)
        #expect(parsed.shortcutCount == 3)
        #expect(parsed.vocabularyCount == 0)
        #expect(parsed.correctionCount == 0)

        let byWord = Dictionary(uniqueKeysWithValues: parsed.words.map { ($0.word, $0) })
        #expect(byWord["sig block"]?.replacement == "  Best,\n  Pranav\n")
        #expect(byWord["sig block"]?.kind == .shortcut)
        #expect(byWord["four spaces"]?.replacement == "    ")
        #expect(byWord["four spaces"]?.kind == .shortcut)
        #expect(byWord["empty snippet"] == nil)
        #expect(byWord["wispr docs"]?.replacement == "https://docs.wisprflow.ai/shortcuts")
        #expect(byWord["wispr referral"] == nil)
    }

    @Test("Wispr referral filter targets referral links while preserving ordinary Wispr URLs")
    func wisprReferralFilterIsTargeted() {
        #expect(ExternalAppMigrationDiscovery.isWisprReferralShortcut(
            phrase: "my referral",
            replacement: "https://wisprflow.ai/r/PRANAV123"
        ))
        #expect(ExternalAppMigrationDiscovery.isWisprReferralShortcut(
            phrase: "share app",
            replacement: "https://ref.wisprflow.ai/abc"
        ))
        #expect(ExternalAppMigrationDiscovery.isWisprReferralShortcut(
            phrase: "wispr invite",
            replacement: "Try Wispr Flow for a free month: https://wisprflow.ai/download"
        ))
        #expect(!ExternalAppMigrationDiscovery.isWisprReferralShortcut(
            phrase: "wispr docs",
            replacement: "https://docs.wisprflow.ai/getting-started"
        ))
        #expect(!ExternalAppMigrationDiscovery.isWisprReferralShortcut(
            phrase: "support email",
            replacement: "support@wisprflow.ai"
        ))
        #expect(!ExternalAppMigrationDiscovery.isWisprReferralShortcut(
            phrase: "wispr home",
            replacement: "https://wisprflow.ai"
        ))
        #expect(!ExternalAppMigrationDiscovery.isWisprReferralShortcut(
            phrase: "wispr invite instructions",
            replacement: "https://docs.wisprflow.ai/invites"
        ))
        #expect(ExternalAppMigrationDiscovery.isWisprReferralShortcut(
            phrase: "share link",
            replacement: "https://wisprflow.ai/invite/PRANAV"
        ))
    }

    @Test("Lightweight app presence check detects Wispr and Granola without opening SQLite")
    func lightweightPresenceCheckDoesNotRequireReadableSQLite() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("external-presence-\(UUID().uuidString)", isDirectory: true)
        let appDir = tempDir.appendingPathComponent("Apps", isDirectory: true)
        let supportDir = tempDir.appendingPathComponent("Support", isDirectory: true)
        try FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        #expect(!ExternalAppMigrationDiscovery.hasPotentialImportableApps(
            applicationDirectories: [appDir],
            applicationSupportDirectory: supportDir,
            bundleURLResolver: { _ in nil }
        ))

        let wisprSupport = supportDir.appendingPathComponent("Wispr Flow", isDirectory: true)
        try FileManager.default.createDirectory(at: wisprSupport, withIntermediateDirectories: true)
        // Non-SQLite placeholder bytes prove presence check only inspects filesystem metadata.
        try Data("placeholder".utf8).write(to: wisprSupport.appendingPathComponent("flow.sqlite"))

        #expect(ExternalAppMigrationDiscovery.hasPotentialImportableApps(
            applicationDirectories: [appDir],
            applicationSupportDirectory: supportDir,
            bundleURLResolver: { _ in nil }
        ))
    }

    @Test("Reviewed selection filtering ignores modified shortcuts on fresh re-read")
    func reviewedSelectionFilteringBlocksUnreviewedChanges() {
        let reviewedWord = CustomWord(word: "Muesli", kind: .vocabulary, importSource: "Wispr Flow")
        let reviewedShortcut = CustomWord(word: "my email", replacement: "old@example.com", kind: .shortcut, importSource: "Wispr Flow")
        var selection = ExternalAppImportSelection()
        selection.setWord(reviewedShortcut, selected: false)

        let freshPayload = ExternalAppImportPayload(
            words: [
                CustomWord(word: "Muesli", kind: .vocabulary, importSource: "Wispr Flow"),
                CustomWord(word: "my email", replacement: "edited@example.com", kind: .shortcut, importSource: "Wispr Flow"),
                CustomWord(word: "brand new", replacement: "https://example.com", kind: .shortcut, importSource: "Wispr Flow"),
            ],
            vocabularyCount: 1,
            correctionCount: 0,
            shortcutCount: 2
        )

        let filtered = selection.filtering(freshPayload, reviewedWords: [reviewedWord, reviewedShortcut])
        #expect(filtered.words.map(\.word) == ["Muesli"])
    }

    @Test("Onboarding mic monitor isolates stale startup failures and preserves active dictation meter")
    @MainActor
    func onboardingMicMonitorIsolatesStaleFailuresAndActiveDictation() {
        let monitor = OnboardingMicLevelMonitor()
        let firstToken = monitor.beginPassiveSessionForTesting(deviceID: 101)
        let secondToken = monitor.beginPassiveSessionForTesting(deviceID: 202)

        // A delayed failure from the superseded session must not disrupt the current session.
        monitor.handlePassiveStartFailure(token: firstToken)
        #expect(monitor.isMonitoring == true)
        #expect(monitor.startupFailed == false)
        #expect(monitor.activePassiveDeviceID == 202)

        // A failure on the active passive session clears monitoring and records startupFailed.
        monitor.handlePassiveStartFailure(token: secondToken)
        #expect(monitor.isMonitoring == false)
        #expect(monitor.startupFailed == true)
        #expect(monitor.activePassiveDeviceID == nil)

        // Active dictation meter clears startupFailed and is not interrupted by passive restart.
        monitor.switchToActiveDictation { -18 }
        #expect(monitor.isMonitoring == true)
        #expect(monitor.startupFailed == false)
        monitor.restartPassivePreview(deviceID: 303)
        #expect(monitor.isMonitoring == true)
        monitor.stop()
    }

    @Test("AppConfig meeting_monitoring_activated defaults to active for legacy configs and round-trips false")
    func appConfigMeetingMonitoringActivatedBackwardCompatibleDecoding() throws {
        let legacyJSON = Data("{}".utf8)
        let legacy = try JSONDecoder().decode(AppConfig.self, from: legacyJSON)
        #expect(legacy.meetingMonitoringActivated == nil)
        #expect(legacy.isMeetingMonitoringActivated == true)

        var deferred = AppConfig()
        deferred.meetingMonitoringActivated = false
        let encoded = try JSONEncoder().encode(deferred)
        let decoded = try JSONDecoder().decode(AppConfig.self, from: encoded)
        #expect(decoded.meetingMonitoringActivated == false)
        #expect(decoded.isMeetingMonitoringActivated == false)
    }

}
