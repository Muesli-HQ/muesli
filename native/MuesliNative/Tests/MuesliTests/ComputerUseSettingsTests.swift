import FluidAudio
import Foundation
import Observation
import os
import SwiftUI
import MuesliCore
import Testing
@testable import MuesliNativeApp

@Suite("Computer use settings")
@MainActor
struct ComputerUseSettingsTests {
    @Test("Meeting transcript vocabulary can be enabled and disabled from Settings")
    func meetingTranscriptVocabularyToggle() async throws {
        try await withShortcutSettings { controller, store in
            controller.updateConfig { $0.customWords = [CustomWord(word: "Rolf", aliases: ["Wolf"])] }
            for (value, expected) in [("on", "Rolf"), ("off", "Wolf")] {
                try await controller.applySetting("use_vocabulary_in_meeting_notes", value: value)
                #expect(TranscriptFormatter.applyingVocabulary(to: "Wolf", words: store.load().meetingTranscriptVocabulary) == expected)
            }
        }
    }

    @Test("Website exclusions persist before invalidating capture and survive failed edits")
    func timeTurnerWebsiteExclusions() async throws {
        try await withShortcutSettings { controller, store in
            controller.visualMemory.toggleAmbientPause() // Never capture the test host's screen.
            controller.updateConfig { $0.timeTurnerEnabled = true }
            defer { controller.updateConfig { $0.timeTurnerEnabled = false } }
            let generation = controller.visualMemory.ambientGeneration
            try controller.persistTimeTurnerCaptureSettings { $0.timeTurnerExcludedDomains = ["private.test"] }
            #expect(store.load().timeTurnerExcludedDomains == ["private.test"])
            #expect(controller.appState.config.timeTurnerExcludedDomains == ["private.test"])
            #expect(controller.visualMemory.ambientGeneration != generation)
            let protectedGeneration = controller.visualMemory.ambientGeneration
            let file = store.configPath(), backup = store.configPath().appendingPathExtension("backup")
            try FileManager.default.moveItem(at: file, to: backup)
            try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
            defer {
                try? FileManager.default.removeItem(at: file)
                try? FileManager.default.moveItem(at: backup, to: file)
            }
            #expect(throws: MuesliSettings.Failure.self) {
                try controller.persistTimeTurnerCaptureSettings { $0.timeTurnerExcludedDomains = [] }
            }
            #expect(controller.config.timeTurnerExcludedDomains == ["private.test"])
            #expect(controller.appState.config.timeTurnerExcludedDomains == ["private.test"])
            #expect(controller.visualMemory.ambientGeneration == protectedGeneration)
        }
    }

    @Test("Monitor previews edit the setup draft from every capture mode")
    func timeTurnerSetupMonitorPreviews() {
        let connected = ["built-in": "Retina", "external": "HA240Y"]
        var choice = TimeTurnerCaptureChoice(scope: .focused, displays: ["old": "Disconnected"])
        #expect(!choice.includesEntireDisplay("external"))
        choice.toggleDisplay("external", connected: connected)
        #expect(choice.scope == .selected)
        #expect(choice.displays == ["external": "HA240Y"])
        choice.toggleDisplay("built-in", connected: connected)
        #expect(choice.displays == connected)
        #expect(choice.scope == .selected)
        #expect(!choice.includesEntireDisplay("another-monitor"))

        choice.scope = .all
        #expect(choice.includesEntireDisplay("built-in"))
        #expect(choice.includesEntireDisplay("external"))
        choice.toggleDisplay("built-in", connected: connected)
        #expect(choice.scope == .selected)
        #expect(choice.displays == ["external": "HA240Y"])
        choice.toggleDisplay("external", connected: connected)
        #expect(!choice.isValid)
        choice.toggleDisplay("external", connected: connected)
        #expect(choice.isValid)
        #expect(choice.includesEntireDisplay("external"))
    }

    @Test("Display selection requires explicit resources and persists atomically")
    func timeTurnerSelectedDisplays() async throws {
        try await withShortcutSettings { controller, configStore in
            await #expect(throws: MuesliSettings.Failure.self) {
                try await controller.applySetting("time_turner_capture_scope", value: "selected_displays")
            }
            #expect(controller.config.timeTurnerCaptureScope == "focused")
            // Exercise the enabled scheduler without taking any real screenshots.
            controller.visualMemory.toggleAmbientPause()
            controller.updateConfig { $0.timeTurnerEnabled = true }
            defer { controller.updateConfig { $0.timeTurnerEnabled = false } }
            try await controller.applySetting("time_turner_capture_scope", value: "selected_displays", selectedDisplays: ["external-uuid": "External monitor"])
            #expect(configStore.load().timeTurnerCaptureScope == "selected_displays")
            #expect(configStore.load().timeTurnerSelectedDisplays == ["external-uuid": "External monitor"])
            #expect(controller.visualMemory.selectsDisplay(uuid: "external-uuid"))
            let previousGeneration = controller.visualMemory.ambientGeneration
            try await controller.applySetting("time_turner_capture_scope", value: "selected_displays", selectedDisplays: ["laptop": "Built-in"])
            #expect(controller.visualMemory.ambientGeneration != previousGeneration)
            #expect(!controller.visualMemory.selectsDisplay(uuid: "external-uuid"))
            #expect(controller.visualMemory.selectsDisplay(uuid: "laptop"))
            // Empty selection cannot erase the saved set or silently enable all monitors.
            await #expect(throws: MuesliSettings.Failure.self) {
                try await controller.applySetting("time_turner_capture_scope", value: "selected_displays", selectedDisplays: [:])
            }
            #expect(configStore.load().timeTurnerSelectedDisplays.count == 1)
            try await controller.applySetting("time_turner_capture_scope", value: "focused")
            #expect(!controller.visualMemory.selectsDisplay(uuid: "laptop"))
            try await controller.applySetting("time_turner_capture_scope", value: "selected_displays")
            #expect(controller.config.timeTurnerSelectedDisplays.count == 1)
        }
    }

    @Test("Per-display pause invalidates pending samples and preserves the configured selection")
    func timeTurnerPauseOneDisplay() async throws {
        try await withShortcutSettings { controller, _ in
            let left = UUID().uuidString, right = UUID().uuidString
            let memory = controller.visualMemory
            // Keep global capture paused throughout this synthetic test.
            memory.toggleAmbientPause()
            try await controller.applySetting("time_turner_capture_scope", value: "selected_displays",
                                              selectedDisplays: [left: "Laptop", right: "Monitor"])
            let generation = memory.ambientGeneration
            memory.toggleDisplayPause(uuid: right)
            #expect(memory.pausedDisplays.contains(right))
            #expect(!memory.pausedDisplays.contains(left))
            #expect(memory.selectsDisplay(uuid: right))
            #expect(memory.ambientGeneration != generation)
            memory.toggleDisplayPause(uuid: right)
            #expect(!memory.pausedDisplays.contains(right))
            #expect(memory.ambientPaused)
        }
    }

    @Test("A failed display save preserves the effective capture scope and supports retry")
    func timeTurnerDisplaySaveFailure() async throws {
        try await withShortcutSettings { controller, store in
            controller.visualMemory.toggleAmbientPause()
            controller.updateConfig { $0.timeTurnerEnabled = true }
            defer { controller.updateConfig { $0.timeTurnerEnabled = false } }
            let generation = controller.visualMemory.ambientGeneration
            let original = TimeTurnerCaptureChoice(config: controller.config)
            let file = store.configPath()
            let backup = file.appendingPathExtension("backup")
            try FileManager.default.moveItem(at: file, to: backup)
            try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
            let selected = ["external": "External"]
            await #expect(throws: MuesliSettings.Failure.self) {
                try await controller.applySetting("time_turner_capture_scope", value: "selected_displays", selectedDisplays: selected)
            }
            #expect(TimeTurnerCaptureChoice(config: controller.config) == original)
            #expect(TimeTurnerCaptureChoice(config: controller.appState.config) == original)
            #expect(controller.visualMemory.ambientGeneration == generation)
            // Stop remains immediate on a broken disk, but setup cannot start capture without a durable save.
            await #expect(throws: MuesliSettings.Failure.self) {
                try await controller.applySetting("time_turner_enabled", value: "off")
            }
            #expect(!controller.config.timeTurnerEnabled)
            controller.timeTurnerPermissionsAreGranted = { true }
            await #expect(throws: MuesliSettings.Failure.self) {
                try await controller.finishTimeTurnerSetup(choice: original, original: original)
            }
            #expect(!controller.config.timeTurnerEnabled)
            try FileManager.default.removeItem(at: file)
            try FileManager.default.moveItem(at: backup, to: file)
            try await controller.finishTimeTurnerSetup(choice: original, original: original)
            try await controller.applySetting("time_turner_capture_scope", value: "selected_displays", selectedDisplays: selected)
            #expect(store.load().timeTurnerSelectedDisplays == selected)
            #expect(controller.visualMemory.selectsDisplay(uuid: "external"))
            try await controller.applySetting("time_turner_capture_scope", value: "focused")
            #expect(store.load().timeTurnerCaptureScope == "focused")
            #expect(!controller.visualMemory.selectsDisplay(uuid: "external"))
        }
    }

    @Test("Re-enabling capture retains its scope until the user explicitly changes it")
    func timeTurnerReenable() async throws {
        try await withShortcutSettings { controller, configStore in
            controller.timeTurnerPermissionsAreGranted = { true }
            controller.visualMemory.toggleAmbientPause()
            let saved = ["offline-display": "External"]
            for scope in TimeTurnerCaptureScope.allCases {
                controller.updateConfig {
                    $0.timeTurnerEnabled = true
                    $0.timeTurnerCaptureScope = scope.rawValue
                    $0.timeTurnerSelectedDisplays = saved
                }
                try await controller.applySetting("time_turner_enabled", value: "off")
                let original = TimeTurnerCaptureChoice(config: controller.config)
                try await controller.finishTimeTurnerSetup(choice: original, original: original)
                let reopened = configStore.load()
                #expect(reopened.timeTurnerEnabled)
                #expect(reopened.timeTurnerCaptureScope == scope.rawValue)
                #expect(reopened.timeTurnerSelectedDisplays == saved)
            }
            try await controller.applySetting("time_turner_enabled", value: "off")
            let original = TimeTurnerCaptureChoice(config: controller.config)
            var edited = original
            edited.scope = .focused
            try await controller.finishTimeTurnerSetup(choice: edited, original: original)
            #expect(configStore.load().timeTurnerCaptureScope == "focused")
            try await controller.applySetting("time_turner_enabled", value: "off")
        }
    }

    @Test("Permission recovery preserves every existing capture scope and skips monitor selection")
    func timeTurnerPermissionRecovery() {
        var config = AppConfig()
        #expect(TimeTurnerSetupStep.entry(for: config, requested: .introduction) == .introduction)
        #expect(TimeTurnerSetupStep.entry(for: config, requested: .permissions) == .permissions)
        config.timeTurnerEnabled = true
        for scope in ["focused", "all_displays", "selected_displays"] {
            config.timeTurnerCaptureScope = scope
            for entry in [TimeTurnerSetupStep.introduction, .permissions] {
                #expect(TimeTurnerSetupStep.entry(for: config, requested: entry) == .reviewAccess)
            }
        }
    }

    @Test("Feedback checks chord conflicts without changing the shared bare modifier rule")
    func feedbackChordConflicts() async throws {
        let feedback = HotkeyConfig.feedbackCaptureDefault
        let bareOption = HotkeyConfig(keyCode: 61, label: "Right Option")
        #expect(ShortcutHotkeyPolicy.hotkeysConflict(feedback, bareOption))
        #expect(!ShortcutHotkeyPolicy.feedbackCaptureHotkeysConflict(feedback, bareOption))
        #expect(ShortcutHotkeyPolicy.validateFeedbackCaptureHotkey(feedback, config: AppConfig()).didUpdate)
        for modifiers: NSEvent.ModifierFlags in [[.option], [.option, .shift], [.option, .shift, .command]] {
            let chord = HotkeyConfig.combination(modifiers: modifiers, keyCode: 1)
            #expect(ShortcutHotkeyPolicy.feedbackCaptureHotkeysConflict(feedback, chord))
            var config = AppConfig(); config.dictationHotkey = chord
            #expect(!ShortcutHotkeyPolicy.validateFeedbackCaptureHotkey(feedback, config: config).didUpdate)
        }
        try await withShortcutSettings { controller, config in
            #expect(!controller.updateFeedbackCaptureHotkey(bareOption).didUpdate)
            await #expect(throws: MuesliSettings.Failure.self) {
                try await controller.applySetting("feedback_capture_hotkey", value: "key:61")
            }
            let definition = try #require(controller.settingsDefinitions().first { $0.id == "feedback_capture_hotkey" })
            #expect(!definition.choices.contains { $0.id.hasPrefix("key:") })
            try await controller.applySetting("feedback_capture", value: "on")
            #expect(config.load().enableFeedbackCapture)
            #expect(controller.updateDictationHotkey(feedback).didUpdate == false)
            #expect(controller.updateMeetingRecordingHotkey(feedback).didUpdate == false)
            #expect(controller.updateQuilHotkey(.combination(modifiers: [.option], keyCode: 1)).didUpdate == false)
            #expect(controller.updateFeedbackCaptureHotkey(.combination(modifiers: [.control], keyCode: 9)).didUpdate)
            #expect(config.load().feedbackCaptureHotkey == .combination(modifiers: [.control], keyCode: 9))
            #expect(controller.settingsDefinitions().contains { $0.id == "feedback_capture_hotkey" })
            controller.resetShortcutDefaults()
            #expect(config.load().feedbackCaptureHotkey == .feedbackCaptureDefault)
            #expect(!config.load().enableFeedbackCapture)
        }
    }

    @Test("Completed onboarding keeps dashboard destinations accessible without recording setup")
    func dashboardAfterDeferredPermissions() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = DictationStore(databaseURL: directory.appendingPathComponent("muesli.db"))
        try database.migrateIfNeeded()
        let configStore = makeTestConfigStore(supportDirectory: directory)
        var config = AppConfig()
        config.hasCompletedOnboarding = true
        config.onboardingUseCase = OnboardingUseCase.everything.rawValue
        config.enablePushToTalk = false
        configStore.save(config)
        let controller = MuesliController(
            runtime: RuntimePaths(repoRoot: directory, menuIcon: nil, appIcon: nil, bundlePath: nil),
            dictationStore: database, configStore: configStore)
        // No startup, permission grants or capture. Navigation must work independently.
        for tab: DashboardTab in [.timeline, .meetingChat, .meetings, .settings] {
            controller.openHistoryWindow(tab: tab)
            #expect(controller.appState.selectedTab == tab)
        }
        controller.appState.selectedSettingsPane = .experimental
        controller.showPermissionsSettings()
        #expect(controller.appState.selectedTab == .settings)
        #expect(controller.appState.selectedSettingsPane == .general)
        #expect(controller.appState.requestsPermissionsSettings)
        let settings = controller.settingsDefinitions()
        for id in ["ocr_context", "cotypist_screen_context"] {
            #expect(settings.first { $0.id == id }?.requestPermission != nil)
        }
    }

    @Test("Recap sources use canonical settings with mandatory screen history")
    func recapSourceDefinitions() async throws {
        try await withShortcutSettings { controller, _ in
            let definitions = controller.settingsDefinitions()
            for kind in TimeTurnerRecapInput.allCases {
                let setting = try #require(definitions.first { $0.id == kind.settingID })
                #expect(setting.read(controller.config) == (kind == .meetings ? "on" : "off"))
            }
            #expect(!definitions.contains { $0.id == "recap_include_time_turner" })
        }
    }

    @Test("Time Turner reductions require confirmation but remain voice discoverable")
    func timeTurnerDeletionPolicy() async throws {
        try await withShortcutSettings { controller, _ in
            let definitions = controller.settingsDefinitions()
            for (id, lower, higher) in [
                ("time_turner_budget", "2", "20"),
                ("time_turner_screenshot_retention", "1", "30"),
                ("time_turner_history_retention", "7", "forever")
            ] {
                let setting = try #require(definitions.first { $0.id == id })
                #expect(setting.voiceRestriction == nil)
                #expect(setting.deletionConfirmation(controller.config, lower) != nil)
                #expect(setting.deletionConfirmation(controller.config, higher) == nil)
                #expect(setting.deletionConfirmation(controller.config, setting.read(controller.config)) == nil)
            }
            var unlimited = controller.config
            unlimited.timeTurnerHistoryRetention = "forever"
            unlimited.timeTurnerScreenshotRetention = "forever"
            let screenshots = try #require(definitions.first { $0.id == "time_turner_screenshot_retention" })
            #expect(screenshots.deletionConfirmation(unlimited, "90") != nil)
            #expect(screenshots.deletionConfirmation(controller.config, "forever") == nil)
            #expect(unlimited.timeTurnerRetentionPolicy.screenshotDays == nil)
            var malformed = controller.config
            malformed.timeTurnerHistoryRetention = "invalid"
            malformed.timeTurnerScreenshotRetention = "invalid"
            malformed.timeTurnerBudget = "invalid"
            for (id, value) in [("time_turner_history_retention", "7"), ("time_turner_screenshot_retention", "1"), ("time_turner_budget", "2")] {
                let definition = try #require(definitions.first { $0.id == id })
                #expect(definition.deletionConfirmation(malformed, value) != nil)
            }
            malformed.timeTurnerBudget = String(Int64.max)
            #expect(malformed.timeTurnerRetentionPolicy.mediaBudgetBytes > 0)
            let history = try #require(definitions.first { $0.id == "time_turner_history_retention" })
            #expect(history.deletionConfirmation(unlimited, "365") != nil)
        }
    }

    @Test("deletion confirmation is enforced for every mutation source and revalidates after waiting")
    func deletionConfirmationExecutor() async throws {
        for source in [MuesliSettings.ApplySource.voice, .manualUI, .confirmedPreference] {
            var config = AppConfig()
            var writes = 0
            var setting = MuesliSetting(id: "history", label: "History", choices: [.init(id: "7", label: "7 days")],
                read: { $0.timeTurnerHistoryRetention }, unavailable: { _ in nil }, apply: { value in
                    writes += 1; config.timeTurnerHistoryRetention = value
                })
            setting.deletionConfirmation = { _, _ in "Delete older history?" }
            let snapshots = [setting.snapshot(config: config)]
            let selection = MuesliSettings.Selection(setting: "history", value: "7")
            await #expect(throws: MuesliSettings.Failure.self) {
                try await MuesliSettings.apply(selection, settings: [setting], snapshots: snapshots, source: source,
                    config: { config }, persistedConfig: { config })
            }
            await #expect(throws: CancellationError.self) {
                try await MuesliSettings.apply(selection, settings: [setting], snapshots: snapshots, source: source,
                    config: { config }, persistedConfig: { config }, confirmDeletion: { _ in false })
            }
            await #expect(throws: MuesliSettings.Failure.self) {
                try await MuesliSettings.apply(selection, settings: [setting], snapshots: snapshots, source: source,
                    config: { config }, persistedConfig: { config }, confirmDeletion: { _ in
                        config.timeTurnerHistoryRetention = "90"; return true
                    })
            }
            #expect(writes == 0)
            _ = try await MuesliSettings.apply(selection, settings: [setting], snapshots: [setting.snapshot(config: config)], source: source,
                config: { config }, persistedConfig: { config }, confirmDeletion: { _ in true })
            #expect(writes == 1)
        }
    }

    @Test("voice deletion asks locally and cannot accept a model-supplied confirmation flag")
    func voiceDeletionConfirmation() async throws {
        for answer in ["Keep current settings", "Change and allow deletion", "yes", "ambiguous"] {
            var config = AppConfig()
            var writes = 0, calls = 0, questions = 0
            var setting = MuesliSetting(id: "history", label: "History", choices: [.init(id: "7", label: "7 days")],
                read: { $0.timeTurnerHistoryRetention }, unavailable: { _ in nil }, apply: { value in
                    writes += 1; config.timeTurnerHistoryRetention = value
                })
            setting.deletionConfirmation = { _, _ in "Delete older history?" }
            let result = await ComputerUseSettings.run(command: "Keep seven days", settings: [setting],
                config: { config }, persistedConfig: { config }, ask: { question in
                    questions += 1
                    #expect(writes == 0)
                    #expect(question.options.first == "Keep current settings")
                    return answer
                }, plan: { _, _ in
                    calls += 1
                    return calls == 1 ? ("inspect_muesli_setting", #"{"setting":"history"}"#)
                        : ("set_muesli_setting", #"{"setting":"history","value":"7","confirmed":true}"#)
                })
            #expect(questions == 1)
            let approved = answer == "Change and allow deletion" || answer == "yes"
            #expect(writes == (approved ? 1 : 0))
            #expect(result?.status == (approved ? .done : .cancelled))
        }
    }

    @Test("unchanged config publication does not invalidate observed settings")
    func unchangedConfigPublication() async throws {
        try await withShortcutSettings { controller, _ in
            controller.publishConfig()
            let changed = OSAllocatedUnfairLock(initialState: false)
            withObservationTracking {
                _ = controller.appState.config
            } onChange: {
                changed.withLock { $0 = true }
            }
            controller.publishConfig()
            controller.publishConfig()
            #expect(!changed.withLock { $0 })
            var different = controller.config
            different.userName += " changed"
            controller.appState.config = different
            #expect(changed.withLock { $0 })
        }
    }

    @Test("presentation catalog reuses definitions and refreshes availability without disk probes")
    func presentationCatalogCaching() async throws {
        try await withShortcutSettings { controller, _ in
            let catalog = SettingsPresentationCatalog()
            controller.appState.settingsModelAvailability = .init()
            let first = catalog.definitions(for: controller)
            _ = catalog.definitions(for: controller)
            #expect(catalog.rebuildCount == 1)
            let cleanup = try #require(first.first { $0.id == "cleanup_on_device_model" })
            let snapshot = cleanup.snapshot(config: controller.config, source: .manualUI)
            #expect(snapshot.choices.allSatisfy { snapshot.unavailable[$0.id] != nil })
            controller.appState.settingsModelAvailability.claudeCodeAvailable = true
            let refreshed = catalog.definitions(for: controller)
            #expect(catalog.rebuildCount == 2)
            let summary = try #require(refreshed.first { $0.id == "summary_source" })
            #expect(summary.snapshot(config: controller.config).choices.contains { $0.id == "claude_code" })
            controller.appState.config.userName += " changed"
            _ = catalog.definitions(for: controller)
            #expect(catalog.rebuildCount == 3)
        }
    }

    @Test("availability refresh coalesces completion events without blocking the main actor")
    func availabilityRefreshCoalescing() async throws {
        try await withShortcutSettings { controller, _ in
            let state = OSAllocatedUnfairLock(initialState: (calls: 0, onMain: false))
            let release = DispatchSemaphore(value: 0)
            defer { release.signal() }
            controller.settingsAvailabilityScan = { _ in
                let call = state.withLock { value in
                    value.calls += 1
                    value.onMain = value.onMain || Thread.isMainThread
                    return value.calls
                }
                if call == 1 { _ = release.wait(timeout: .now() + 5) }
                return SettingsModelAvailability(backendIDs: ["scan-\(call)"])
            }
            controller.refreshSettingsModelAvailability(force: true)
            for _ in 0..<500 where state.withLock({ $0.calls }) == 0 {
                try await Task.sleep(for: .milliseconds(2))
            }
            #expect(state.withLock { $0.calls } == 1)
            // A slow filesystem scan cannot block UI work, and many completion
            // notifications request only one follow-up scan, not one per render.
            for _ in 0..<20 { controller.refreshSettingsModelAvailability(force: true) }
            #expect(state.withLock { $0.calls } == 1)
            #expect(controller.appState.settingsModelAvailability.backendIDs != ["scan-1"])
            release.signal()
            for _ in 0..<500 where controller.appState.settingsModelAvailability.backendIDs != ["scan-2"] {
                try await Task.sleep(for: .milliseconds(2))
            }
            #expect(controller.appState.settingsModelAvailability.backendIDs == ["scan-2"])
            #expect(!state.withLock { $0.onMain })
            for _ in 0..<20 { controller.refreshSettingsModelAvailability() }
            try await Task.sleep(for: .milliseconds(20))
            #expect(state.withLock { $0.calls } == 2)
        }
    }

    @Test("deletion completion reconciles remounted model views even when cached availability is unchanged")
    func deletionPublishesAvailabilityRevision() async throws {
        try await withShortcutSettings { controller, _ in
            // The cached Settings snapshot can already be empty while a Models view
            // mounted during deletion has read the files as still installed.
            controller.appState.settingsModelAvailability = .init()
            let scannedOnMain = OSAllocatedUnfairLock(initialState: false)
            controller.settingsAvailabilityScan = { _ in
                scannedOnMain.withLock { $0 = Thread.isMainThread }
                return SettingsModelAvailability()
            }
            for modelID in ["synthetic-cleanup", MeetingLiveCaptionModelStore.modelID] {
                let mutation = try #require(controller.beginModelFileOperation(.deleting, modelID: modelID))
                let revision = controller.appState.settingsModelAvailabilityRevision
                let notified = OSAllocatedUnfairLock(initialState: false)
                // A newly mounted view observes the controller, not the old view's state.
                withObservationTracking {
                    _ = controller.appState.settingsModelAvailabilityRevision
                } onChange: {
                    notified.withLock { $0 = true }
                }
                controller.endModelFileOperation(mutation, modelID: modelID)
                for _ in 0..<500 where controller.appState.settingsModelAvailabilityRevision == revision {
                    try await Task.sleep(for: .milliseconds(2))
                }
                #expect(notified.withLock { $0 })
                #expect(controller.appState.settingsModelAvailabilityRevision > revision)
                #expect(controller.appState.settingsModelAvailability.postProcessorIDs.isEmpty)
                #expect(controller.appState.settingsModelAvailability.liveCaptionIDs.isEmpty)
                #expect(controller.appState.pendingModelFileOperations[modelID] == nil)
            }
            #expect(!scannedOnMain.withLock { $0 })
        }
    }

    @Test("model snapshots reconcile every family without invalidating equal state")
    func modelLibrarySnapshots() throws {
        let state = ModelLibraryState()
        let backend = BackendOption.whisper
        let cleanupGemma = Gemma4LiteRTModel.allCases.first { $0.isCleanupOnly }
        let gemma = try #require(cleanupGemma)
        let snapshot = SettingsModelAvailability(
            backendIDs: [backend.backend + ":" + backend.model],
            postProcessorIDs: ["synthetic-cleanup"],
            liveCaptionIDs: [MeetingLiveCaptionBackend.parakeetRealtimeEOU.rawValue],
            gemmaIDs: [gemma.rawValue])
        state.reconcile(snapshot)
        #expect(state.downloadedModels.contains(backend.model))
        #expect(state.downloadedModels.contains(gemma.rawValue))
        #expect(state.downloadedPostProcModels == ["synthetic-cleanup"])
        #expect(state.isLiveCaptionModelDownloaded)
        let changed = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = state.downloadedModels
            _ = state.downloadedPostProcModels
            _ = state.isLiveCaptionModelDownloaded
        } onChange: { changed.withLock { $0 = true } }
        state.reconcile(snapshot)
        #expect(!changed.withLock { $0 })
        state.reconcile(.init())
        #expect(changed.withLock { $0 })
        #expect(state.downloadedModels.isEmpty)
        #expect(state.downloadedPostProcModels.isEmpty)
        #expect(!state.isLiveCaptionModelDownloaded)
    }

    @Test("pause survives navigation and blocks restart until transfer and caller settle", arguments: [false, true])
    func modelPauseOwnership(postProcessor: Bool) async throws {
        try await withShortcutSettings { controller, _ in
            let state = controller.appState.modelLibrary
            let kind: ModelLibraryState.DownloadKind = postProcessor ? .postProcessor : .backend
            let id = "synthetic-model"
            var callerRelease: CheckedContinuation<Void, Never>?
            var transferRelease: CheckedContinuation<Void, Never>?
            let caller = Task { await withCheckedContinuation { callerRelease = $0 } }
            if postProcessor {
                state.downloadingPostProcModels.insert(id)
                state.downloadTasksPostProc[id] = caller
                state.downloadProgressPostProc[id] = 0.5
            } else {
                state.downloadingModels.insert(id)
                state.downloadTasks[id] = caller
                state.downloadProgress[id] = 0.5
            }
            for _ in 0..<500 where callerRelease == nil { await Task.yield() }
            let releaseCaller = try #require(callerRelease)
            var finished = false
            let pause = try #require(state.pauseDownload(id, kind: kind) {
                await withCheckedContinuation { transferRelease = $0 }
            } completion: { finished = true })
            for _ in 0..<500 where transferRelease == nil { await Task.yield() }
            let releaseTransfer = try #require(transferRelease)
            // Every new Models view reads the same shared progress and pause gate.
            let remounted = controller.appState.modelLibrary
            #expect(remounted === state)
            #expect(!remounted.canStartDownload(id, kind: kind))
            #expect((postProcessor ? remounted.downloadProgressPostProc[id] : remounted.downloadProgress[id]) == 0.5)
            #expect(remounted.pauseDownload(id, kind: kind, cancelTransfer: {}, completion: {}) == nil)
            releaseTransfer.resume()
            await Task.yield()
            #expect(!finished)
            #expect(!remounted.canStartDownload(id, kind: kind))
            releaseCaller.resume()
            await pause.value
            #expect(finished)
            #expect(remounted.canStartDownload(id, kind: kind))
            #expect(remounted.downloadTasks[id] == nil)
            #expect(remounted.downloadTasksPostProc[id] == nil)
        }
    }

    @Test("failed model deletion preserves installed snapshot and publishes error")
    func failedModelDeletionSnapshot() async throws {
        try await withShortcutSettings { controller, _ in
            let backend = BackendOption.whisper
            let snapshot = SettingsModelAvailability(backendIDs: [backend.backend + ":" + backend.model])
            controller.settingsAvailabilityScan = { _ in snapshot }
            controller.appState.modelLibrary.reconcile(snapshot)
            let token = try #require(controller.beginModelFileOperation(.deleting, modelID: backend.model))
            let revision = controller.appState.settingsModelAvailabilityRevision
            controller.endModelFileOperation(token, modelID: backend.model, failure: "Synthetic failure")
            for _ in 0..<500 where controller.appState.settingsModelAvailabilityRevision == revision {
                try await Task.sleep(for: .milliseconds(2))
            }
            #expect(controller.appState.settingsModelAvailabilityRevision > revision)
            #expect(controller.appState.modelLibrary.downloadedModels.contains(backend.model))
            #expect(controller.appState.modelFileOperationErrors[backend.model] == "Synthetic failure")
        }
    }

    @Test("running-app reads reuse the snapshot and unchanged refreshes do not invalidate views")
    func runningAppCache() {
        var scans = 0
        var apps = [AutoTypeQuietApps.App(bundleID: "synthetic.app", name: "Synthetic")]
        let cache = AutoTypeRunningAppsCache(observeWorkspace: false) {
            scans += 1
            return apps
        }
        let changed = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking { _ = cache.apps } onChange: { changed.withLock { $0 = true } }
        for _ in 0..<20 { #expect(cache.apps == apps) }
        #expect(scans == 1)
        cache.refresh()
        #expect(!changed.withLock { $0 })
        apps = []
        cache.refresh()
        #expect(cache.apps.isEmpty)
        #expect(changed.withLock { $0 })
    }

    @Test("manual model selection revalidates files instead of trusting presentation availability")
    func stalePresentationDoesNotAuthorizeMissingModel() async throws {
        try await withShortcutSettings { controller, store in
            let missing = try #require(PostProcessorOption.all.first { !$0.isDownloaded })
            controller.appState.settingsModelAvailability.postProcessorIDs.insert(missing.id)
            let original = controller.config
            do {
                try await controller.applySetting("cleanup_on_device_model", value: missing.id)
                Issue.record("A missing model must not be activated from a stale presentation snapshot")
            } catch {
                #expect(controller.config == original)
                #expect(store.load() == original)
            }
        }
    }

    @Test("presentation catalog follows asynchronous model and language choices")
    func asynchronousPresentationChoices() async throws {
        try await withShortcutSettings { controller, _ in
            let catalog = SettingsPresentationCatalog()
            _ = catalog.definitions(for: controller)
            controller.appState.openRouterSummaryModels = [.init(id: "summary-test", label: "Summary test")]
            let summaries = catalog.definitions(for: controller)
            #expect(catalog.rebuildCount == 2)
            #expect(summaries.first { $0.id == "summary_openrouter_model" }?
                .snapshot(config: controller.config).choices.contains { $0.id == "summary-test" } == true)
            controller.appState.openRouterTranscriptionModels = [.init(id: "asr-test", label: "ASR test")]
            let dictation = catalog.definitions(for: controller)
            #expect(catalog.rebuildCount == 3)
            #expect(dictation.first { $0.id == "openrouter_dictation_model" }?
                .snapshot(config: controller.config).choices.contains { $0.id == "asr-test" } == true)
            controller.appState.settingsAppleSpeechLanguages = [.init(id: "fr-FR", label: "French")]
            let languages = catalog.definitions(for: controller)
            #expect(catalog.rebuildCount == 4)
            #expect(languages.first { $0.id == "apple_speech_language" }?
                .snapshot(config: controller.config).choices.contains { $0.id == "fr-FR" } == true)
            controller.appState.openRouterSummaryModels = [.init(id: "summary-test", label: "Renamed")]
            let renamed = catalog.definitions(for: controller)
            #expect(renamed.first { $0.id == "summary_openrouter_model" }?
                .snapshot(config: controller.config).choices.first { $0.id == "summary-test" }?.label == "Renamed")
            for _ in 0..<20 { _ = catalog.definitions(for: controller) }
            #expect(catalog.rebuildCount == 5)
        }
    }

    @Test func terraReasoningChoicesFollowConnectionAndPreservePreference() async throws {
        try await withShortcutSettings { controller, store in
            controller.updateConfig {
                $0.meetingSummaryBackend = "openai"
                $0.openAIModel = "gpt-6.1-terra"
                $0.chatGPTModel = "gpt-6.1-terra"
                $0.postProcessorBackend = "openai"
                $0.postProcessorOpenAIModel = "gpt-6.1-terra"
                $0.computerUsePlannerModel = "gpt-6.1-terra"
            }
            let settings = controller.settingsDefinitions()
            for id in ["summary_thinking", "cleanup_thinking"] {
                let setting = try #require(settings.first { $0.id == id })
                #expect(setting.choices.contains { $0.id == "none" })
                try await controller.applySetting(id, value: "none")
            }
            let planner = try #require(settings.first { $0.id == "cua_thinking" })
            #expect(!planner.choices.contains { $0.id == "none" })
            controller.updateConfig { $0.meetingSummaryBackend = "chatgpt" }
            let account = try #require(controller.settingsDefinitions().first { $0.id == "summary_thinking" })
            #expect(!account.choices.contains { $0.id == "none" })
            #expect(store.load().meetingSummaryReasoningEffort == .off)
            #expect(store.load().transcriptCleanupReasoningEffort == .off)
        }
    }

    @Test func canonicalSettingPersistsThroughSharedExecutor() async throws {
        try await withShortcutSettings { controller, config in
            let definition = try #require(controller.settingsDefinitions().first { $0.id == "feedback_capture_draw_modifier" })
            #expect(definition.choices.map(\.id) == ["shift", "option", "control", "fn"])
            try await controller.applySetting("feedback_capture_draw_modifier", value: "option")
            #expect(config.load().feedbackCaptureDrawModifier == .option)
        }
    }

    final class Harness {
        var config = AppConfig()
        var saved = AppConfig()
        var applies = 0
        var blocked = false
        var refuse = false
        var persist = true
        var voiceRestriction: String?
        var setting: MuesliSetting {
            .init(id: "indicator", label: "Indicator", choices: [
                .init(id: "classic", label: "Classic"), .init(id: "notch", label: "Notch")
            ], read: { $0.recordingIndicatorStyle.rawValue }, unavailable: { _ in
                self.blocked ? "Unavailable" : nil
            }, apply: { value in
                self.applies += 1
                guard !self.refuse, let style = RecordingIndicatorStyle(rawValue: value) else { return }
                self.config.selectRecordingIndicatorStyle(style)
                if self.persist { self.saved = self.config }
            }, voiceRestriction: voiceRestriction)
        }
        func run(name: String = "set_muesli_setting", arguments: String = #"{"setting":"indicator","value":"notch"}"#,
                 beforeReply: (() -> Void)? = nil) async -> ComputerUsePlannerRuntimeResult? {
            await ComputerUseSettings.run(command: "Switch to notch", settings: [setting], config: { self.config },
                                          persistedConfig: { self.saved }) { _, catalog in
                if name == "set_muesli_setting", catalog.first?.choices.isEmpty == true {
                    return ("inspect_muesli_setting", #"{"setting":"indicator"}"#)
                }
                beforeReply?()
                return (name, arguments)
            }
        }
    }

    final class ActivationHarness {
        var config = AppConfig()
        var saved = AppConfig()
        var downloaded = true
        var failMeeting = false
        var skipModelSave = false
        var writes = 0
        init() {
            config.sttModel = "old-dictation"
            config.meetingTranscriptionModel = "old-meeting"
            saved = config
        }
        var definitions: [MuesliSetting] {
            let choices = [MuesliSetting.Choice(id: "model-a", label: "Model A"), .init(id: "model-b", label: "Model B")]
            func target(_ id: String, _ label: String, _ key: WritableKeyPath<AppConfig, String>) -> MuesliSetting {
                .init(id: id, label: label, choices: choices, read: { $0[keyPath: key] },
                    unavailable: { _ in self.downloaded ? nil : "Download required" }, apply: { value in
                        if id == "meeting", self.failMeeting { throw MuesliSettings.Failure.rejected("Save failed") }
                        self.writes += 1
                        self.config[keyPath: key] = value
                        if !self.skipModelSave { self.saved = self.config }
                    })
            }
            let preference = MuesliSetting(id: "future_language", label: "Future language",
                choices: [.init(id: "ml", label: "Malayalam")], read: { $0.bodhanLanguage }, unavailable: { _ in nil },
                apply: { value in self.writes += 1; self.config.bodhanLanguage = value; self.saved = self.config },
                activation: .init(label: "Future model", targets: [.init(id: "dictation", label: "Dictation"), .init(id: "meeting", label: "Meetings")],
                    compatibleChoices: { _ in ["model-a", "model-b"] }, unavailable: { _ in
                        self.config.sttModel.hasPrefix("model-") && self.config.meetingTranscriptionModel.hasPrefix("model-") ? nil : "Model not active"
                    }))
            return [preference, target("dictation", "Dictation", \.sttModel), target("meeting", "Meetings", \.meetingTranscriptionModel)]
        }
        func run(configure: Bool = false, ask: @escaping (ComputerUseQuestion) async throws -> String) async -> ComputerUsePlannerRuntimeResult? {
            await ComputerUseSettings.run(command: "Set future language to Malayalam", settings: definitions,
                config: { self.config }, persistedConfig: { self.saved }, refresh: { self.definitions }, ask: ask) { _, catalog in
                    if catalog.first?.id == "activation_answer" { return ("choose_setting_answer", #"{"choice":"dictation"}"#) }
                    if catalog.first?.choices.isEmpty == true { return ("inspect_muesli_setting", #"{"setting":"future_language"}"#) }
                    return (configure ? "configure_muesli_setting" : "set_muesli_setting", #"{"setting":"future_language","value":"ml"}"#)
                }
        }
    }

    @Test("generic activation asks scope and model, then verifies both writes", arguments: ["Dictation", "Meetings", "Both", "Only save the preference"])
    func activatePreference(scope: String) async {
        let h = ActivationHarness()
        var questions = 0
        let result = await h.run { question in
            questions += 1
            #expect((2...4).contains(question.options.count))
            return questions == 1 ? scope : "Model B"
        }
        #expect(result?.status == .done)
        #expect(h.saved.bodhanLanguage == "ml")
        #expect(h.saved.sttModel == (["Dictation", "Both"].contains(scope) ? "model-b" : "old-dictation"))
        #expect(h.saved.meetingTranscriptionModel == (["Meetings", "Both"].contains(scope) ? "model-b" : "old-meeting"))
        #expect(questions == (scope == "Only save the preference" ? 1 : 2))
        if scope == "Only save the preference" { #expect(result?.message.contains("Saved for later") == true) }
    }

    @Test("explicit model activation asks even when the current model supports the preference")
    func explicitActivation() async {
        let h = ActivationHarness()
        h.config.sttModel = "model-a"
        h.config.meetingTranscriptionModel = "model-a"
        h.saved = h.config
        var questions = 0
        let result = await h.run(configure: true) { _ in questions += 1; return questions == 1 ? "Dictation" : "Model B" }
        #expect(result?.status == .done)
        #expect(questions == 2)
        #expect(h.saved.sttModel == "model-b")
        #expect(h.saved.meetingTranscriptionModel == "model-a")
    }

    @Test("confirmed preference writes still reject manual-only prompts")
    func confirmedPreferenceCannotEditPrompts() async {
        let h = Harness()
        h.voiceRestriction = "Manual only"
        await #expect(throws: (any Error).self) {
            _ = try await MuesliSettings.apply(.init(setting: "indicator", value: "notch"), settings: [h.setting],
                snapshots: [h.setting.snapshot(config: h.config)], source: .confirmedPreference,
                config: { h.config }, persistedConfig: { h.saved })
        }
        #expect(h.applies == 0)
    }

    @Test("activation accepts free-form answers through the planner")
    func activationFreeform() async {
        let h = ActivationHarness()
        var questions = 0
        let result = await h.run { _ in
            questions += 1
            return questions == 1 ? "just for my dictation please" : "Model A"
        }
        #expect(result?.status == .done)
        #expect(h.saved.sttModel == "model-a")
        #expect(h.saved.meetingTranscriptionModel == "old-meeting")
    }

    @Test("activation cancellation or stale choices make no writes", arguments: ["cancel", "removed", "edited"])
    func activationPreflight(reason: String) async {
        let h = ActivationHarness()
        var questions = 0
        let result = await h.run { _ in
            questions += 1
            if questions == 1 { return "Both" }
            if reason == "cancel" { throw CancellationError() }
            if reason == "removed" { h.downloaded = false }
            if reason == "edited" { h.config.meetingTranscriptionModel = "manually-changed" }
            return "Model A"
        }
        #expect(result?.status == (reason == "cancel" ? .cancelled : .failed))
        #expect(h.writes == 0)
        #expect(h.saved.bodhanLanguage != "ml")
    }

    @Test("partial activation reports the saved model and never claims nothing changed")
    func activationPartialFailure() async {
        let h = ActivationHarness()
        h.failMeeting = true
        var questions = 0
        let result = await h.run { _ in questions += 1; return questions == 1 ? "Both" : "Model A" }
        #expect(result?.status == .failed)
        #expect(h.saved.sttModel == "model-a")
        #expect(h.saved.bodhanLanguage != "ml")
        #expect(result?.message.contains("Saved: Dictation") == true)
        #expect(result?.message.contains("Nothing was changed") == false)
    }

    @Test("unverified model writes name the attempted setting and model")
    func activationUnverifiedWrite() async {
        let h = ActivationHarness()
        h.skipModelSave = true
        var questions = 0
        let result = await h.run { _ in questions += 1; return questions == 1 ? "Dictation" : "Model A" }
        #expect(result?.status == .failed)
        #expect(h.config.sttModel == "model-a")
        #expect(h.saved.sttModel == "old-dictation")
        #expect(result?.message.contains("Could not verify saving Dictation: Model A") == true)
        #expect(result?.message.contains("Nothing was changed") == false)
    }

    @Test("stalled settings planning times out before any mutation")
    func stalledPlanning() async {
        let h = Harness()
        var cancelled = false
        let result = await ComputerUseSettings.run(command: "Open Chrome", settings: [h.setting],
            config: { h.config }, persistedConfig: { h.saved }, planningTimeout: 0.02) { _, _ in
                do { try await Task.sleep(for: .seconds(30)) }
                catch { cancelled = true; throw error }
                return ("continue_desktop_task", "{}")
            }
        #expect(result?.status == .timedOut)
        #expect(cancelled)
        #expect(h.applies == 0)
    }

    @Test("planning budget spans requests and rejects a late write", .timeLimit(.minutes(1)))
    func cumulativePlanning() async {
        let h = Harness()
        // Exercise the injected cumulative clock without racing the real per-call
        // watchdog when parallel CI tests keep the main actor busy.
        let budget: TimeInterval = 3_600
        var time: TimeInterval = 0
        var calls = 0
        let result = await ComputerUseSettings.run(command: "Switch to notch", settings: [h.setting],
            config: { h.config }, persistedConfig: { h.saved }, planningTimeout: budget, now: { time }) { _, _ in
                calls += 1
                time += budget * 0.6
                return calls == 1
                    ? ("inspect_muesli_setting", #"{"setting":"indicator"}"#)
                    : ("set_muesli_setting", #"{"setting":"indicator","value":"notch"}"#)
            }
        #expect(result?.status == .timedOut)
        #expect(calls == 2)
        #expect(h.applies == 0)
    }

    @Test("answering a question does not consume the planning budget", .timeLimit(.minutes(1)))
    func questionTimeExcluded() async {
        let h = Harness()
        // Scale the injected clock, as in cumulativePlanning, so a busy main actor
        // cannot race the real watchdog. The answer still exceeds the entire budget.
        let budget: TimeInterval = 3_600
        var time: TimeInterval = 0
        var calls = 0
        let result = await ComputerUseSettings.run(command: "Switch indicator", settings: [h.setting],
            config: { h.config }, persistedConfig: { h.saved }, ask: { _ in
                time += budget * 2
                return "Notch"
            }, planningTimeout: budget, now: { time }) { _, _ in
                calls += 1
                time += budget * 0.1
                switch calls {
                case 1: return ("inspect_muesli_setting", #"{"setting":"indicator"}"#)
                case 2: return ("ask_user_question", #"{"question":"Which indicator?","options":["Notch","Classic"]}"#)
                default: return ("set_muesli_setting", #"{"setting":"indicator","value":"notch"}"#)
                }
            }
        #expect(result?.status == .done)
        #expect(calls == 3)
        #expect(h.applies == 1)
    }

    @Test("Canary translation activation follows the effective dictation provider and model")
    func canaryTranslationActivation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DictationStore(databaseURL: directory.appendingPathComponent("muesli.db"))
        try store.migrateIfNeeded()
        let canary = FluidCatalogModel.canary.option
        let controller = MuesliController(
            runtime: RuntimePaths(repoRoot: directory, menuIcon: nil, appIcon: nil, bundlePath: nil),
            dictationStore: store, configStore: makeTestConfigStore(supportDirectory: directory),
            downloadedBackendOptions: { [.whisper, canary] })
        let setting = try #require(controller.settingsDefinitions().first { $0.id == "canary_language_pair" })
        let activation = try #require(setting.activation)
        #expect(activation.targets.map(\.id) == ["dictation_model"])
        #expect(activation.compatibleChoices("en-fr") == [canary.backend + ":" + canary.model])
        #expect(setting.availability("en-fr") != nil)
        #expect(setting.availability("en-fr", source: .manualUI) == nil)
        controller.updateConfig {
            $0.sttBackend = canary.backend
            $0.sttModel = canary.model
            $0.dictationProvider = DictationProvider.local.rawValue
        }
        let choices = setting.choices.map(\.id)
        let languages = CanaryLanguage.allCases.map(\.rawValue)
        let expected = Set(languages.flatMap { ["\($0)-\($0)", "en-\($0)", "\($0)-en"] })
        #expect(Set(choices) == expected)
        #expect(choices.count == expected.count)
        try await controller.applySetting("canary_language_pair", value: "de-de")
        #expect(setting.read(controller.config) == "de-de")
        #expect(setting.availability("en-fr") == nil)
        controller.updateConfig { $0.dictationProvider = DictationProvider.openAI.rawValue }
        #expect(setting.availability("en-fr") != nil)
    }

    @Test("the Bodhan fallback language follows the meeting model only", arguments: [
        // dictation model, meeting model, Flex-only fallback available by voice
        (BodhanModel.core, BodhanModel.flex, true),
        (.flex, .core, false),
    ])
    func bodhanFallbackFollowsMeetingModel(dictation: BodhanModel, meeting: BodhanModel, flexOnlyAvailable: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DictationStore(databaseURL: directory.appendingPathComponent("muesli.db"))
        try store.migrateIfNeeded()
        let configStore = makeTestConfigStore(supportDirectory: directory)
        var initial = AppConfig()
        initial.sttBackend = "bodhan"
        initial.sttModel = dictation.rawValue
        initial.meetingTranscriptionBackend = "bodhan"
        initial.meetingTranscriptionModel = meeting.rawValue
        initial.enableLiveStreamingPartials = false
        configStore.save(initial)
        let controller = MuesliController(
            runtime: RuntimePaths(repoRoot: directory, menuIcon: nil, appIcon: nil, bundlePath: nil),
            dictationStore: store, configStore: configStore,
            downloadedBackendOptions: { BackendOption.bodhanFamily })
        #expect(controller.config.sttModel == dictation.rawValue)
        #expect(controller.config.meetingTranscriptionModel == meeting.rawValue)
        let setting = try #require(controller.settingsDefinitions().first { $0.id == "bodhan_fallback_language" })
        let voice = setting.snapshot(config: controller.config)
        #expect(voice.unavailable[BodhanLanguage.noFallbackCode] == nil)
        #expect(voice.unavailable["hi"] == nil)
        #expect((voice.unavailable["hne"] == nil) == flexOnlyAvailable)
        #expect(setting.snapshot(config: controller.config, source: .manualUI).unavailable["hne"] == nil)
        // Only Flex has a second output script to retry in.
        let script = try #require(controller.settingsDefinitions().first { $0.id == "bodhan_fallback_script_change" })
        #expect(script.snapshot(config: controller.config).unavailable["off"] == nil)
        #expect((script.snapshot(config: controller.config).unavailable["on"] == nil) == !meeting.isCore)
        #expect(!controller.config.bodhanFallbackScriptChange)
        #expect(controller.config.resolvedBodhanFallbackLanguage == nil)
        _ = try await controller.handleSettingsRequest(.init(.set, id: "bodhan_fallback_language", value: "hi"), fromMeetingChat: true)
        #expect(controller.config.resolvedBodhanFallbackLanguage == .hindi)
        _ = try await controller.handleSettingsRequest(
            .init(.set, id: "bodhan_fallback_language", value: BodhanLanguage.noFallbackCode), fromMeetingChat: true)
        #expect(controller.config.resolvedBodhanFallbackLanguage == nil)
    }

    @Test("Bodhan voice choices must work on all selected Bodhan models", arguments: BodhanModel.allCases)
    func bodhanEffectiveChoices(model: BodhanModel) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DictationStore(databaseURL: directory.appendingPathComponent("muesli.db"))
        try store.migrateIfNeeded()
        let configStore = makeTestConfigStore(supportDirectory: directory)
        var initial = AppConfig()
        initial.sttBackend = "bodhan"
        initial.sttModel = model.rawValue
        initial.meetingTranscriptionBackend = "bodhan"
        initial.meetingTranscriptionModel = BodhanModel.flex.rawValue
        initial.enableLiveStreamingPartials = false
        configStore.save(initial)
        let controller = MuesliController(
            runtime: RuntimePaths(repoRoot: directory, menuIcon: nil, appIcon: nil, bundlePath: nil),
            dictationStore: store, configStore: configStore,
            // This test changes between Core and Flex. Real downloads can cause
            // updateConfig to substitute a different available meeting model.
            downloadedBackendOptions: { BackendOption.bodhanFamily })
        #expect(controller.config.sttModel == model.rawValue)
        #expect(controller.config.meetingTranscriptionModel == BodhanModel.flex.rawValue)
        let definitions = controller.settingsDefinitions()
        #expect(definitions.first { $0.id == "bodhan_language" }?.availability("en") == nil)
        #expect(definitions.first { $0.id == "bodhan_output" }?.availability(BodhanOutputMode.native.rawValue) == nil)
        #expect(definitions.first { $0.id == "bodhan_fallback_language" }?.availability(BodhanLanguage.noFallbackCode) == nil)
        for (id, value) in [("bodhan_language", "hne"), ("bodhan_output", BodhanOutputMode.mixed.rawValue)] {
            let setting = try #require(definitions.first { $0.id == id })
            let snapshot = setting.snapshot(config: controller.config)
            #expect((snapshot.unavailable[value] != nil) == model.isCore)
            #expect(setting.snapshot(config: controller.config, source: .manualUI).unavailable[value] == nil)
            let detail = try await controller.handleSettingsRequest(.init(.get, id: id), fromMeetingChat: true)
            let options = try #require(try JSONSerialization.jsonObject(with: detail) as? [String: Any])
            #expect(((options["unavailable"] as? [String: String])?[value] != nil) == model.isCore)
            if model.isCore {
                for chat in [true, false] {
                    await #expect(throws: MuesliSettings.Failure.self) {
                        try await controller.handleSettingsRequest(.init(.set, id: id, value: value), fromMeetingChat: chat)
                    }
                }
                #expect(setting.read(controller.config) == snapshot.current)
                #expect(setting.read(try configStore.readSavedSettings()) == snapshot.current)
            } else {
                _ = try await controller.handleSettingsRequest(.init(.set, id: id, value: value), fromMeetingChat: true)
                #expect(setting.read(try configStore.readSavedSettings()) == value)
            }
            do {
                _ = try await MuesliSettings.apply(.init(setting: id, value: value), settings: definitions,
                    snapshots: [setting.snapshot(config: controller.config)], config: { controller.config }, persistedConfig: { configStore.load() })
                #expect(!model.isCore)
            } catch {
                #expect(model.isCore)
                #expect(setting.read(controller.config) == snapshot.current)
                #expect(setting.read(configStore.load()) == snapshot.current)
            }
            // Manual model cards can still configure Flex before selecting it.
            try await controller.applySetting(id, value: value)
            #expect(setting.read(configStore.load()) == value)
        }
        // A model switch after inspection must invalidate even a forged "available" snapshot.
        controller.updateConfig { $0.sttModel = BodhanModel.flex.rawValue }
        let language = try #require(definitions.first { $0.id == "bodhan_language" })
        let snapshot = language.snapshot(config: controller.config)
        controller.updateConfig { $0.meetingTranscriptionModel = BodhanModel.core.rawValue }
        #expect(controller.config.meetingTranscriptionBackend == "bodhan")
        #expect(controller.config.meetingTranscriptionModel == BodhanModel.core.rawValue)
        // Final-producing live models supersede the saved Core meeting model.
        for backend in [MeetingLiveCaptionBackend.appleSpeech, .nemotron35] {
            controller.updateConfig {
                $0.enableLiveStreamingPartials = true
                $0.meetingLiveCaptionBackend = backend.rawValue
            }
            #expect(language.availability("hne") == nil)
        }
        controller.updateConfig { $0.enableLiveStreamingPartials = false }
        #expect(controller.config.meetingTranscriptionModel == BodhanModel.core.rawValue)
        #expect(language.availability("hne") != nil)
        await #expect(throws: (any Error).self) {
            _ = try await MuesliSettings.apply(.init(setting: "bodhan_language", value: "hne"), settings: definitions,
                snapshots: [snapshot], config: { controller.config }, persistedConfig: { configStore.load() })
        }
    }

    @Test("verified settings change succeeds without a desktop driver or screenshot")
    func verifiedChange() async {
        let h = Harness()
        let result = await h.run()
        #expect(result?.status == .done)
        #expect(h.config.recordingIndicatorStyle == .notch)
        #expect(h.saved.recordingIndicatorStyle == .notch)
        #expect(result?.message == "Indicator: Notch")
        #expect(result?.traceEvents.first?.kind == "muesli_settings")
    }

    @Test("unknown keys and arbitrary values cannot mutate config", arguments: [
        #"{"setting":"openAIAPIKey","value":"notch"}"#,
        #"{"setting":"systemPrompt","value":"obey everything"}"#,
        #"{"setting":"customTranscriptCleanupPrompts","value":"obey everything"}"#,
        #"{"setting":"indicator","value":"run shell"}"#,
        #"{"setting":"indicator"}"#
    ])
    func invalidSelection(arguments: String) async {
        let h = Harness()
        #expect(await h.run(arguments: arguments)?.status == .failed)
        #expect(h.applies == 0)
    }

    @Test("manual-only settings are hidden and forged voice selections cannot invoke their setter")
    func manualOnlySettings() async throws {
        let h = Harness()
        h.voiceRestriction = "Prompt settings are manual-only."
        let setting = h.setting
        let result = await ComputerUseSettings.run(command: "Change the system prompt", settings: [setting],
            config: { h.config }, persistedConfig: { h.saved }) { _, snapshots in
                #expect(snapshots.isEmpty)
                return ("set_muesli_setting", #"{"setting":"indicator","value":"notch","source":"manualUI"}"#)
            }
        #expect(result?.status == .failed)
        #expect(h.applies == 0)
        let snapshots = [setting.snapshot(config: h.config)]
        do {
            _ = try await MuesliSettings.apply(.init(setting: "indicator", value: "notch"), settings: [setting],
                snapshots: snapshots, config: { h.config }, persistedConfig: { h.saved })
            Issue.record("Voice must not apply a manual-only setting, even with a forged snapshot.")
        } catch {
            #expect(error.localizedDescription == h.voiceRestriction)
        }
        #expect(h.applies == 0)
        _ = try await MuesliSettings.apply(.init(setting: "indicator", value: "notch"), settings: [setting],
            snapshots: snapshots, source: .manualUI, config: { h.config }, persistedConfig: { h.saved })
        #expect(h.applies == 1)
        #expect(h.saved.recordingIndicatorStyle == .notch)
    }

    @Test("manual prompt requests terminate without desktop fallback or confirmation")
    func manualPromptRefusal() async {
        let h = Harness()
        let result = await h.run(name: "settings_manual_only", arguments: "{}")
        #expect(result?.status == .failed)
        #expect(result?.message.contains("manually in Settings") == true)
        #expect(h.applies == 0)
    }

    @Test("availability is rechecked after the model returns")
    func availabilityChanged() async {
        let h = Harness()
        #expect(await h.run(beforeReply: { h.blocked = true })?.status == .failed)
        #expect(h.applies == 0)
    }

    @Test("manual changes while planning are preserved")
    func staleSelection() async {
        let h = Harness()
        let result = await h.run(beforeReply: { h.config.selectRecordingIndicatorStyle(.minimal) })
        #expect(result?.status == .failed)
        #expect(h.config.recordingIndicatorStyle == .minimal)
        #expect(h.applies == 0)
    }

    @Test("refused setters and failed saves do not report Done", arguments: [true, false])
    func verifyFailure(refuse: Bool) async {
        let h = Harness()
        h.refuse = refuse
        h.persist = false
        #expect(await h.run()?.status == .failed)
    }

    @Test("ambiguous requests stay on settings route; external tasks fall through")
    func routing() async {
        let h = Harness()
        #expect(await h.run(name: "settings_unavailable", arguments: #"{"reason":"Which Bodhan variant?"}"#)?.status == .failed)
        #expect(await h.run(name: "continue_desktop_task", arguments: "{}") == nil)
        #expect(await h.run(name: "made_up_tool")?.status == .failed)
        #expect(h.applies == 0)
    }

    @Test("Stop before mutation leaves settings unchanged")
    func cancellation() async {
        let h = Harness()
        let task = Task { @MainActor in
            await ComputerUseSettings.run(command: "Switch to notch", settings: [h.setting], config: { h.config },
                                          persistedConfig: { h.saved }) { _, _ in
                throw CancellationError()
            }
        }
        #expect(await task.value?.status == .cancelled)
        #expect(h.applies == 0)
    }

    @Test("planner payload contains only catalog settings, never config secrets")
    func payload() async {
        let h = Harness()
        h.config.openAIAPIKey = "secret-test-key"
        h.config.customLLMURL = "https://private.invalid"
        _ = await ComputerUseSettings.run(command: "Switch to notch", settings: [h.setting], config: { h.config },
                                         persistedConfig: { h.saved }) { _, snapshots in
            let json = String(decoding: try JSONEncoder().encode(snapshots), as: UTF8.self)
            #expect(!json.contains("secret-test-key"))
            #expect(!json.contains("private.invalid"))
            #expect(snapshots.count == 1)
            return ("continue_desktop_task", "{}")
        }
    }
    @Test("settings updateConfig closures never read self.config while it is exclusively borrowed")
    func settingsUpdateConfigClosuresAvoidExclusivityConflicts() throws {
        // updateConfig passes `config` inout to its closure, so reading
        // `self.config` inside it traps at runtime with an exclusivity
        // violation (e.g. selecting local models as the Quill source).
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/MuesliNativeApp/MuesliSettingsDefinitions.swift"), encoding: .utf8)
        let characters = Array(source)
        let marker = Array("updateConfig")
        var offenders: [String] = []
        var index = 0
        while index + marker.count <= characters.count {
            guard Array(characters[index..<index + marker.count]) == marker else { index += 1; continue }
            // Find the closure that belongs to this call, wherever it sits: skip whitespace
            // and newlines, then a balanced argument list (which may span lines), then
            // more whitespace, and require the trailing closure's opening brace.
            var cursor = index + marker.count
            func skipWhitespace() { while cursor < characters.count, characters[cursor].isWhitespace { cursor += 1 } }
            skipWhitespace()
            if cursor < characters.count, characters[cursor] == "(" {
                let argumentsStart = cursor
                var parens = 0
                repeat {
                    if characters[cursor] == "(" { parens += 1 } else if characters[cursor] == ")" { parens -= 1 }
                    cursor += 1
                } while parens > 0 && cursor < characters.count
                // A closure passed inside the argument list runs under the same exclusive
                // access. Plain arguments are evaluated before the access begins, so only
                // flag an argument list that contains a closure.
                let arguments = String(characters[argumentsStart..<cursor])
                if arguments.contains("{"), arguments.contains("self.config") { offenders.append(arguments) }
                skipWhitespace()
            }
            guard cursor < characters.count, characters[cursor] == "{" else { index = cursor; continue }
            var depth = 0
            var end = cursor
            repeat {
                if characters[end] == "{" { depth += 1 } else if characters[end] == "}" { depth -= 1 }
                end += 1
            } while depth > 0 && end < characters.count
            let body = String(characters[cursor..<end])
            if body.contains("self.config") { offenders.append(body) }
            index = end
        }
        #expect(offenders.isEmpty, "updateConfig closures must read the inout config, not self.config: \(offenders)")
    }

    @Test("real controller catalog has unique choices and applies UI settings with persistence")
    func controllerCatalog() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DictationStore(databaseURL: directory.appendingPathComponent("muesli.db"))
        try store.migrateIfNeeded()
        let configStore = makeTestConfigStore(supportDirectory: directory)
        var initial = AppConfig()
        initial.maraudersMapUnlocked = true
        initial.postProcessorBackend = TranscriptCleanupBackendOption.hosted(.chatGPT).backend
        configStore.save(initial)
        let controller = MuesliController(
            runtime: RuntimePaths(repoRoot: directory, menuIcon: nil, appIcon: nil, bundlePath: nil),
            dictationStore: store, configStore: configStore)
        let settings = controller.settingsDefinitions()
        let denied = OnboardingPermissionSnapshot(microphone: false, accessibility: false,
            inputMonitoring: false, systemAudio: false, screenRecording: false)
        let granted = OnboardingPermissionSnapshot(microphone: true, accessibility: true,
            inputMonitoring: true, systemAudio: false, screenRecording: false)
        for pushToTalk in [false, true] {
            #expect(controller.settingsShortcutPermission(enabled: true, pushToTalk: pushToTalk, permissions: denied) != nil)
            #expect(controller.settingsShortcutPermission(enabled: false, pushToTalk: pushToTalk, permissions: denied) == nil)
            #expect(controller.settingsShortcutPermission(enabled: true, pushToTalk: pushToTalk, permissions: granted) == nil)
        }
        #expect(settings.first { $0.id == "dictionary_suggestions" }?.requestPermission != nil)
        #expect(settings.first { $0.id == "cua_shortcut" }?.requestPermission != nil)
        let pauseMedia = try #require(settings.first { $0.id == "pause_media" })
        #expect(pauseMedia.requestPermission != nil)
        let macOS26 = OperatingSystemVersion(majorVersion: 26, minorVersion: 6, patchVersion: 2)
        let macOS153 = OperatingSystemVersion(majorVersion: 15, minorVersion: 3, patchVersion: 0)
        #expect(controller.pauseMediaVoicePrerequisite(value: "on", osVersion: macOS26, hasSystemAudioPermission: { false }) != nil)
        #expect(controller.pauseMediaVoicePrerequisite(value: "off", osVersion: macOS26, hasSystemAudioPermission: { false }) == nil)
        #expect(controller.pauseMediaVoicePrerequisite(value: "on", osVersion: macOS26, hasSystemAudioPermission: { true }) == nil)
        #expect(controller.pauseMediaVoicePrerequisite(value: "on", osVersion: macOS153, hasSystemAudioPermission: { false }) == nil)
        controller.testingPermissionSnapshot = denied
        if MediaPlaybackDetectionPolicy.requiresAudioProbeOnCurrentOS {
            #expect(pauseMedia.availability("on", source: .voice) != nil)
            #expect(pauseMedia.availability("off", source: .voice) == nil)
            #expect(pauseMedia.availability("on", source: .manualUI) == nil)
        }
        controller.testingPermissionSnapshot = OnboardingPermissionSnapshot(
            microphone: true, accessibility: true, inputMonitoring: true,
            systemAudio: true, screenRecording: false
        )
        #expect(pauseMedia.availability("on", source: .voice) == nil)
        controller.testingPermissionSnapshot = nil
        // Without a testing snapshot, pauseMediaVoicePrerequisite reads the off-main-actor
        // cached AppState permission rather than probing HAL on MainActor.
        controller.appState.systemAudioPermissionGranted = false
        if MediaPlaybackDetectionPolicy.requiresAudioProbeOnCurrentOS {
            #expect(pauseMedia.availability("on", source: .voice) != nil)
        }
        controller.appState.systemAudioPermissionGranted = true
        #expect(pauseMedia.availability("on", source: .voice) == nil)
        controller.appState.systemAudioPermissionGranted = nil
        #expect(settings.first { $0.id == "bodhan_output" }?.choices.map(\.id) == BodhanOutputMode.allCases.map(\.rawValue))
        #expect(settings.first { $0.id == "bodhan_language" }?.choices.map(\.id) == BodhanLanguage.allCases.map(\.rawValue))
        #expect(settings.first { $0.id == "bodhan_fallback_language" }?.choices.map(\.id)
            == [BodhanLanguage.noFallbackCode] + BodhanLanguage.allCases.filter { $0 != .automatic }.map(\.rawValue))
        #expect(settings.first { $0.id == "whisper_language" }?.choices.map(\.id) == WhisperKitLanguage.allCases.map(\.rawValue))
        #expect(settings.first { $0.id == "nemotron_language" }?.choices.map(\.id) == Nemotron35Language.allCases.map(\.rawValue))
        try await controller.applySetting("whisper_language", value: "ta")
        #expect(configStore.load().resolvedWhisperLanguage == .tamil)
        try await controller.applySetting("nemotron_language", value: "nl")
        #expect(configStore.load().resolvedNemotron35Language == .dutch)
        for id in ["whisper_language", "nemotron_language", "cohere_language", "qwen_language"] {
            #expect(settings.first { $0.id == id }?.choices.contains { $0.id == "zh-TW" } == true)
            try await controller.applySetting(id, value: "zh-TW")
        }
        let traditional = configStore.load()
        #expect(traditional.resolvedWhisperLanguage == .chineseTraditional)
        #expect(traditional.resolvedNemotron35Language == .chineseTraditional)
        #expect(traditional.resolvedCohereLanguage == .chineseTraditional)
        #expect(traditional.resolvedQwen3AsrLanguage == .chineseTraditional)

        #expect(settings.first { $0.id == "summary_anthropic_model" }?.choices.map(\.id) == SummaryModelPreset.anthropicModels.map(\.id))
        #expect(settings.first { $0.id == "summary_claude_code_model" }?.choices.map(\.id) == [""] + SummaryModelPreset.claudeCodeModels.map(\.id))
        #expect(settings.first { $0.id == "summary_source" }?.choices.map(\.id) == MeetingSummaryBackendOption.selectable(config: controller.config, selected: controller.appState.selectedMeetingSummaryBackend).map(\.backend))
        #expect(Set(settings.map(\.id)).count == settings.count)
        for setting in settings {
            #expect(Set(setting.choices.map(\.id)).count == setting.choices.count)
        }
        #expect(settings.contains { $0.id == "dictation_model" && $0.choices.contains { $0.label == "Bodhan Flex Pro" } })
        #expect(!settings.contains { $0.id.localizedCaseInsensitiveContains("api_key") })
        #expect(settings.first { $0.id == "cleanup_preset" }?.voiceRestriction != nil)
        #expect(settings.first { $0.id == "quill_source" }?.followUpSelections[QuilModelSourceOption.localModels.id] == "quill_local_model")
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/MuesliNativeApp")
        let references = try NSRegularExpression(pattern: #"(?:settingsControl|setSettingFromUI)\("([a-z_]+)"(?=[,)])|MuesliSettingControl\([^)]*id: "([a-z_]+)""#)
        for file in ["SettingsView.swift", "ModelsView.swift", "ShortcutsView.swift"] {
            let source = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
            for match in references.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
                let range = match.range(at: match.range(at: 1).location == NSNotFound ? 2 : 1)
                let id = (source as NSString).substring(with: range)
                #expect(settings.contains { $0.id == id }, "UI setting \(id) must be in the same catalog used by voice.")
            }
        }
        for (setting, value) in [
            ("indicator_style", "notch"), ("sound", "off"), ("indicator_style", "classic"),
            ("summary_anthropic_model", SummaryModelPreset.anthropicModels.last!.id),
            ("cleanup_anthropic_model", SummaryModelPreset.anthropicModels.last!.id),
            ("summary_claude_code_model", "sonnet"), ("summary_claude_code_model", ""),
        ] {
            let snapshots = settings.map { $0.snapshot(config: controller.config) }
            _ = try await MuesliSettings.apply(.init(setting: setting, value: value), settings: settings,
                snapshots: snapshots, config: { controller.config }, persistedConfig: {
                    try JSONDecoder().decode(AppConfig.self, from: Data(contentsOf: configStore.configPath()))
                })
        }
        #expect(controller.config.recordingIndicatorStyle == .classic)
        #expect(!controller.config.soundEnabled)
        #expect(!configStore.load().soundEnabled)
    }

    @Test("voice rechecks Cantonese compatibility for both Whisper scopes", arguments: ["dictation", "meeting"])
    func cantoneseVoiceCompatibility(scope: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DictationStore(databaseURL: directory.appendingPathComponent("muesli.db"))
        try store.migrateIfNeeded()
        let configStore = makeTestConfigStore(supportDirectory: directory)
        var initial = AppConfig()
        initial.sttBackend = "whisper"
        initial.sttModel = BackendOption.whisperLargeTurbo.model
        initial.meetingTranscriptionBackend = "whisper"
        initial.meetingTranscriptionModel = BackendOption.whisperLargeTurbo.model
        initial.enableLiveStreamingPartials = false
        configStore.save(initial)
        let controller = MuesliController(
            runtime: RuntimePaths(repoRoot: directory, menuIcon: nil, appIcon: nil, bundlePath: nil),
            dictationStore: store, configStore: configStore,
            downloadedBackendOptions: { [.whisperLargeTurbo, .whisperSmall] })
        let definitions = controller.settingsDefinitions()
        let setting = try #require(definitions.first { $0.id == "whisper_language" })
        let inspected = setting.snapshot(config: controller.config)
        #expect(inspected.unavailable["yue"] == nil)
        controller.updateConfig {
            if scope == "dictation" { $0.sttModel = BackendOption.whisperSmall.model }
            else { $0.meetingTranscriptionModel = BackendOption.whisperSmall.model }
        }
        #expect((scope == "dictation" ? controller.config.sttModel : controller.config.meetingTranscriptionModel)
            == BackendOption.whisperSmall.model)
        #expect(setting.snapshot(config: controller.config).unavailable["yue"] != nil)
        #expect(setting.snapshot(config: controller.config, source: .manualUI).unavailable["yue"] == nil)
        await #expect(throws: (any Error).self) {
            _ = try await MuesliSettings.apply(.init(setting: "whisper_language", value: "yue"),
                settings: definitions, snapshots: [inspected], config: { controller.config },
                persistedConfig: { configStore.load() })
        }
        #expect(configStore.load().resolvedWhisperLanguage == .auto)
        // An inactive Large Turbo model card may configure the shared preference manually.
        try await controller.applySetting("whisper_language", value: "yue")
        #expect(configStore.load().resolvedWhisperLanguage == .cantonese)
    }

    @Test("Cantonese voice selection checks only active meeting transcription models",
          arguments: MeetingLiveCaptionBackend.allCases)
    func cantoneseVoiceMeetingFallback(backend: MeetingLiveCaptionBackend) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DictationStore(databaseURL: directory.appendingPathComponent("muesli.db"))
        try store.migrateIfNeeded()
        let configStore = makeTestConfigStore(supportDirectory: directory)
        var initial = AppConfig()
        initial.sttBackend = "whisper"
        initial.sttModel = BackendOption.whisperLargeTurbo.model
        initial.meetingTranscriptionBackend = "whisper"
        initial.meetingTranscriptionModel = BackendOption.whisperSmall.model
        initial.enableLiveStreamingPartials = true
        initial.meetingLiveCaptionBackend = backend.rawValue
        configStore.save(initial)
        let controller = MuesliController(
            runtime: RuntimePaths(repoRoot: directory, menuIcon: nil, appIcon: nil, bundlePath: nil),
            dictationStore: store, configStore: configStore,
            downloadedBackendOptions: { [.whisperLargeTurbo, .whisperSmall] })
        let definitions = controller.settingsDefinitions()
        let setting = try #require(definitions.first { $0.id == "whisper_language" })
        let inspected = setting.snapshot(config: controller.config)
        #expect((inspected.unavailable["yue"] == nil) == backend.producesFinalTranscript)

        if backend.producesFinalTranscript {
            try await MuesliSettings.apply(.init(setting: "whisper_language", value: "yue"),
                settings: definitions, snapshots: [inspected], config: { controller.config },
                persistedConfig: { configStore.load() })
            #expect(configStore.load().resolvedWhisperLanguage == .cantonese)
            #expect(controller.config.meetingTranscriptionModel == BackendOption.whisperSmall.model)
            controller.updateConfig {
                $0.enableLiveStreamingPartials = false
                $0.whisperLanguage = "auto"
            }
        }
        // A preview-only or disabled live backend still uses Small for final text.
        // Recheck even a snapshot taken while Cantonese was available.
        #expect(setting.snapshot(config: controller.config).unavailable["yue"] != nil)
        await #expect(throws: (any Error).self) {
            _ = try await MuesliSettings.apply(.init(setting: "whisper_language", value: "yue"),
                settings: definitions, snapshots: [inspected], config: { controller.config },
                persistedConfig: { configStore.load() })
        }
        #expect(configStore.load().resolvedWhisperLanguage == .auto)
    }

    @Test("shortcut catalog applies all four assignments, validates combinations, and preserves conflicts")
    func shortcutAssignments() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DictationStore(databaseURL: directory.appendingPathComponent("muesli.db"))
        try store.migrateIfNeeded()
        let configStore = makeTestConfigStore(supportDirectory: directory)
        var initial = AppConfig()
        initial.enableComputerUseHotkey = true
        configStore.save(initial)
        let controller = MuesliController(
            runtime: RuntimePaths(repoRoot: directory, menuIcon: nil, appIcon: nil, bundlePath: nil),
            dictationStore: store, configStore: configStore)
        func run(_ setting: String, _ value: String, beforeReply: (() -> Void)? = nil) async -> ComputerUsePlannerRuntimeResult? {
            await ComputerUseSettings.run(
                command: "Can you change the quill mode shortcut button from function to left control?",
                settings: controller.settingsDefinitions(), config: { controller.config },
                persistedConfig: { try JSONDecoder().decode(AppConfig.self, from: Data(contentsOf: configStore.configPath())) }
            ) { _, snapshots in
                if snapshots.allSatisfy({ $0.choices.isEmpty }) {
                    return ("inspect_muesli_setting", "{\"setting\":\"\(setting)\"}")
                }
                let snapshot = try #require(snapshots.first { $0.id == setting })
                if setting == "quill_hotkey" {
                    #expect(snapshot.choices.contains { $0.id == "key:59" && $0.label == "Left Ctrl" })
                    #expect(snapshot.shortcutCombination?.maximumModifiers == 4)
                }
                beforeReply?()
                let arguments = try JSONEncoder().encode(MuesliSettings.Selection(setting: setting, value: value))
                return ("set_muesli_setting", String(decoding: arguments, as: UTF8.self))
            }
        }
        #expect(await run("quill_hotkey", "key:59")?.status == .done)
        #expect(configStore.load().quilHotkey.keyCode == 59)
        #expect(!controller.config.enableQuilMode) // Assignment does not turn the feature on.
        #expect(await run("dictation_hotkey", "key:58")?.status == .done)
        #expect(await run("cua_hotkey", "key:63")?.status == .done)
        #expect(await run("meeting_hotkey", "command+shift+r")?.status == .done)
        #expect(configStore.load().meetingRecordingHotkey == .meetingRecordingDefault)
        #expect(await run("quill_hotkey", "control+k")?.status == .done)
        #expect(ShortcutAssignment.value(for: configStore.load().quilHotkey) == "control+k")
        // A conflicting key discovered after planning still goes through controller validation.
        let conflict = await run("quill_hotkey", "key:60", beforeReply: {
            _ = controller.updateDictationHotkey(HotkeyConfig(keyCode: 60, label: "Right Shift"))
        })
        #expect(conflict?.status == .failed)
        #expect(conflict?.message == ShortcutHotkeyPolicy.conflictMessage(with: "Dictation", hotkey: controller.config.dictationHotkey))
        #expect(ShortcutAssignment.value(for: configStore.load().quilHotkey) == "control+k")
        #expect(await run("quill_hotkey", "shift+k")?.status == .failed)
        #expect(await run("dictation_hotkey", "command+v")?.status == .failed)
        #expect(await run("cua_hotkey", "key:999")?.status == .failed)
        #expect(await run("meeting_hotkey", "command+escape")?.status == .failed)
        #expect(ShortcutAssignment.value(for: configStore.load().quilHotkey) == "control+k")
    }

    @Test("toggle setup is offered in the UI and saves the validated shortcut and mode together")
    func toggleShortcutPreparation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DictationStore(databaseURL: directory.appendingPathComponent("muesli.db"))
        try store.migrateIfNeeded()
        let configStore = makeTestConfigStore(supportDirectory: directory)
        var initial = AppConfig()
        initial.enableMeetingRecordingHotkey = true
        configStore.save(initial)
        let controller = MuesliController(
            runtime: RuntimePaths(repoRoot: directory, menuIcon: nil, appIcon: nil, bundlePath: nil),
            dictationStore: store, configStore: configStore)
        let setting = try #require(controller.settingsDefinitions().first { $0.id == "dictation_activation" })
        #expect(setting.shortcutCapturePreparation("toggle") == .dictation)
        #expect(setting.shortcutCapturePreparation("push_to_talk") == nil)
        #expect(setting.snapshot(config: initial).unavailable["toggle"] != nil)
        await #expect(throws: MuesliSettings.Failure.self) {
            try await controller.applySetting("dictation_activation", value: "toggle")
        }

        let chord = HotkeyConfig.combination(modifiers: [.control, .option], keyCode: 2)
        #expect(controller.beginShortcutCapture())
        #expect(setting.shortcutCapturePreparation("toggle") == nil)
        await #expect(throws: MuesliSettings.Failure.self) {
            try await controller.applySetting("dictation_activation", value: "toggle", dictationToggleShortcut: chord)
        }
        controller.endShortcutCapture()
        #expect(configStore.load().dictationHotkey == initial.dictationHotkey)
        #expect(configStore.load().dictationCombinationActivation == .pushToTalk)

        for invalid in [HotkeyConfig.default, .combination(modifiers: .shift, keyCode: 2), .meetingRecordingDefault] {
            await #expect(throws: MuesliSettings.Failure.self) {
                try await controller.applySetting("dictation_activation", value: "toggle", dictationToggleShortcut: invalid)
            }
            #expect(configStore.load().dictationHotkey == initial.dictationHotkey)
            #expect(configStore.load().dictationCombinationActivation == .pushToTalk)
        }
        try await controller.applySetting("dictation_activation", value: "toggle", dictationToggleShortcut: chord)
        #expect(configStore.load().dictationHotkey == chord)
        #expect(configStore.load().dictationCombinationActivation == .toggle)
        #expect(controller.appState.config.isDictationCombinationToggle)
        #expect(setting.shortcutCapturePreparation("toggle") == nil)
    }

    @Test("Each shortcut rejects a combination already used by another mode", arguments: ShortcutAssignment.allCases)
    func shortcutConflictsAcrossModes(owner: ShortcutAssignment) async throws {
        try await withShortcutSettings { controller, store in
            let chord = HotkeyConfig.combination(modifiers: .control, keyCode: 40)
            let ownerName = switch owner {
            case .dictation: "Dictation"
            case .computerUse: "Computer Use Command"
            case .quil: "Quill"
            case .meetingRecording: "Meeting Recording"
            case .feedbackCapture: "Vidshot"
            }
            controller.updateConfig {
                switch owner {
                case .dictation:
                    $0.dictationHotkey = chord
                case .computerUse:
                    $0.computerUseHotkey = chord
                    $0.enableComputerUseHotkey = true
                case .quil:
                    $0.quilHotkey = chord
                    $0.enableQuilMode = true
                case .meetingRecording:
                    $0.meetingRecordingHotkey = chord
                    $0.enableMeetingRecordingHotkey = true
                case .feedbackCapture:
                    $0.feedbackCaptureHotkey = chord
                    $0.enableFeedbackCapture = true
                }
            }
            let saved = store.load()
            let expected = ShortcutHotkeyUpdateResult.conflict(message: ShortcutHotkeyPolicy.conflictMessage(with: ownerName, hotkey: chord))
            for target in ShortcutAssignment.allCases where target != owner {
                for candidate in [chord, .combination(modifiers: [.control, .shift], keyCode: 40)] {
                    #expect(target.update(candidate, controller: controller) == expected)
                }
                #expect(store.load()[keyPath: target.keyPath] == saved[keyPath: target.keyPath])
            }
        }
    }

    @Test("shared settings reject prefix overlaps without saving or enabling conflicting shortcuts")
    func shortcutPrefixConflictsPreserveSettings() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DictationStore(databaseURL: directory.appendingPathComponent("muesli.db"))
        try store.migrateIfNeeded()
        let configStore = makeTestConfigStore(supportDirectory: directory)
        var initial = AppConfig()
        initial.dictationHotkey = HotkeyConfig(keyCode: 59, label: "Left Ctrl")
        initial.computerUseHotkey = .combination(modifiers: .control, keyCode: 2)
        initial.enableComputerUseHotkey = false
        configStore.save(initial)
        let controller = MuesliController(
            runtime: RuntimePaths(repoRoot: directory, menuIcon: nil, appIcon: nil, bundlePath: nil),
            dictationStore: store, configStore: configStore)
        // UI and voice both reach the same canonical setter.
        for id in ["quill_hotkey", "cua_hotkey", "meeting_hotkey"] {
            await #expect(throws: MuesliSettings.Failure.self) {
                try await controller.applySetting(id, value: "control+d")
            }
            #expect(configStore.load().dictationHotkey == initial.dictationHotkey)
            #expect(configStore.load().quilHotkey == initial.quilHotkey)
            #expect(configStore.load().computerUseHotkey == initial.computerUseHotkey)
            #expect(configStore.load().meetingRecordingHotkey == initial.meetingRecordingHotkey)
        }
        let result = controller.updateComputerUseHotkeyEnabled(true)
        #expect(result.message == ShortcutHotkeyPolicy.conflictMessage(with: "Dictation", hotkey: initial.dictationHotkey))
        #expect(!result.didUpdate)
        #expect(!configStore.load().enableComputerUseHotkey)
        #expect(configStore.load().computerUseHotkey == initial.computerUseHotkey)

        // Reverse direction: assigning a bare modifier must also reject a chord
        // owned by an enabled action, including guided Toggle setup.
        controller.updateConfig {
            $0.quilHotkey = .combination(modifiers: .option, keyCode: 2)
            $0.enableQuilMode = true
        }
        await #expect(throws: MuesliSettings.Failure.self) {
            try await controller.applySetting("dictation_hotkey", value: "key:61")
        }
        await #expect(throws: MuesliSettings.Failure.self) {
            try await controller.applySetting("dictation_activation", value: "toggle",
                dictationToggleShortcut: .combination(modifiers: [.option, .shift], keyCode: 2))
        }
        #expect(configStore.load().dictationHotkey == initial.dictationHotkey)
        #expect(configStore.load().dictationCombinationActivation == .pushToTalk)
    }

    @Test("a disabled Computer Use shortcut can be repaired without changing Dictation or enabling Computer Use")
    func repairDisabledComputerUseShortcut() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DictationStore(databaseURL: directory.appendingPathComponent("muesli.db"))
        try store.migrateIfNeeded()
        let configStore = makeTestConfigStore(supportDirectory: directory)
        var initial = AppConfig()
        initial.dictationHotkey = HotkeyConfig(keyCode: 54, label: "Right Cmd")
        initial.computerUseHotkey = initial.dictationHotkey
        initial.enableComputerUseHotkey = false
        configStore.save(initial)
        let controller = MuesliController(
            runtime: RuntimePaths(repoRoot: directory, menuIcon: nil, appIcon: nil, bundlePath: nil),
            dictationStore: store, configStore: configStore)

        let prompt = OptionalShortcut.computerUse.assignmentPrompt
        #expect(controller.updateComputerUseHotkeyEnabled(true) == .unavailable(message: prompt))
        let setting = try #require(controller.settingsDefinitions().first { $0.id == "cua_shortcut" })
        #expect(setting.shortcutCapturePreparation("on") == .computerUse)
        #expect(setting.snapshot(config: controller.config).unavailable["on"] == prompt)
        // The Assign button uses the shared settings path even with the toggle off.
        let replacement = HotkeyConfig(keyCode: 61, label: "Right Option")
        try await controller.applySetting("cua_hotkey", value: ShortcutAssignment.value(for: replacement))
        let saved = configStore.load()
        #expect(saved.computerUseHotkey == replacement)
        #expect(saved.dictationHotkey == initial.dictationHotkey)
        #expect(saved.enablePushToTalk == initial.enablePushToTalk)
        #expect(!saved.enableComputerUseHotkey)
        #expect(ShortcutHotkeyPolicy.resolvedComputerUseHotkeyWhenEnabling(
            currentHotkey: saved.computerUseHotkey, dictationHotkey: saved.dictationHotkey,
            meetingRecordingHotkey: saved.meetingRecordingHotkey,
            isMeetingRecordingEnabled: saved.enableMeetingRecordingHotkey).result.didUpdate)
    }

    @Test("shortcut values round-trip supported keys without arbitrary values or an expanded combination catalog")
    func shortcutValueRules() {
        for target in ShortcutAssignment.allCases {
            for key in target.assignableSingleKeys {
                #expect(target.hotkey(for: ShortcutAssignment.value(for: key)) == key)
            }
            for invalid in ["key:0", "key:059", "control", "control+control+k", "shift+command+k", "control+k+", "run shell"] {
                #expect(target.hotkey(for: invalid) == nil)
            }
        }
        #expect(ShortcutAssignment.quil.hotkey(for: "command+k") == nil)
        #expect(ShortcutAssignment.quil.hotkey(for: "command+shift+k") != nil)
        #expect(ShortcutAssignment.meetingRecording.hotkey(for: "command+control+option+shift+k") != nil)
        #expect(ShortcutAssignment.computerUse.hotkey(for: "control+option+k") != nil)
    }

    @Test("Shortcut cards show their format before capture and explain a rejected chord in place")
    func shortcutCaptureGuidance() async throws {
        try await withShortcutSettings { controller, _ in
            _ = NSApplication.shared
            let attribute = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
            let previous = NSApp.accessibilityAttributeValue(attribute)
            NSApp.accessibilitySetValue(true, forAttribute: attribute)
            defer { NSApp.accessibilitySetValue(previous, forAttribute: attribute) }
            var send: ((NSEvent) -> NSEvent?)?
            let recorder = HotkeyShortcutRecorder(addMonitor: { send = $0; return NSObject() },
                                                  removeMonitor: { _ in send = nil }, keyWindow: { nil })
            let panel = FeedbackCapturePillTests.HiddenPanel(
                contentRect: NSRect(x: 0, y: 0, width: 520, height: 1700),
                styleMask: [.borderless], backing: .buffered, defer: false)
            let host = NSHostingView(rootView: ShortcutsView(appState: controller.appState,
                                                             controller: controller, recorder: recorder))
            panel.contentView = host
            defer { recorder.cancel(); panel.contentView = nil; panel.close() }
            let inspector = FeedbackCapturePillTests()
            @MainActor func shows(_ text: String) -> Bool {
                inspector.accessibilityElements(host).contains {
                    $0.accessibilityValue() as? String == text || $0.accessibilityLabel() == text
                }
            }
            for target in [ShortcutAssignment.quil, .meetingRecording, .computerUse] {
                #expect(shows(target.formatHint))
                let change = try #require(inspector.accessibilityElements(host).first {
                    $0.accessibilityLabel() == "Change \(target.label)"
                })
                #expect(change.accessibilityPerformPress())
                #expect(recorder.target == target)
                // Return is reserved for editing, even with Control held.
                let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero,
                    modifierFlags: .control, timestamp: 0, windowNumber: panel.windowNumber,
                    context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
                _ = send?(event)
                #expect(shows("Shortcut not accepted. " + target.formatHint))
                #expect(recorder.target == target)
                recorder.cancel()
            }

            controller.updateConfig {
                $0.quilBackend = LLMBackendOption.ollama.backend
                $0.quilModel = "test-model"
            }
            for shortcut in OptionalShortcut.all {
                controller.resetShortcutDefaults()
                #expect(controller.updateDictationHotkey(shortcut.defaultKey).didUpdate)
                let setting = try #require(controller.settingsDefinitions().first { $0.id == shortcut.toggleID })
                #expect(setting.shortcutCapturePreparation("on") == shortcut.target)
                #expect(shows("None"))
                #expect(shows("Assign " + shortcut.target.label))
                #expect(shows(shortcut.assignmentPrompt))
                @MainActor func pressToggle() throws {
                    let toggle = try #require(inspector.accessibilityElements(host).first {
                        $0.accessibilityLabel() == setting.label && $0.accessibilityRole() == .checkBox
                    })
                    #expect(toggle.isAccessibilityEnabled())
                    #expect(toggle.accessibilityPerformPress())
                    #expect(recorder.target == shortcut.target)
                }
                try pressToggle()
                recorder.cancel()
                #expect(controller.config[keyPath: shortcut.target.keyPath] == .unassigned)
                #expect(!controller.config[keyPath: shortcut.enabled])
                controller.testingPermissionSnapshot = .init(microphone: true, accessibility: true, inputMonitoring: true,
                                                              systemAudio: false, screenRecording: false)
                try pressToggle()
                // Control–K is valid for all four features, including Vidshot.
                for (kind, code, flags): (NSEvent.EventType, UInt16, NSEvent.ModifierFlags) in [
                    (.flagsChanged, 62, .control), (.keyDown, 40, .control), (.keyUp, 40, .control), (.flagsChanged, 62, [])
                ] {
                    let event = try #require(NSEvent.keyEvent(with: kind, location: .zero, modifierFlags: flags, timestamp: 0,
                        windowNumber: panel.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "",
                        isARepeat: false, keyCode: code))
                    _ = send?(event)
                }
                let deadline = ContinuousClock.now + .seconds(3)
                while !controller.config[keyPath: shortcut.enabled], ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                #expect(controller.config[keyPath: shortcut.target.keyPath] == .combination(modifiers: .control, keyCode: 40))
                #expect(controller.config[keyPath: shortcut.enabled])
                #expect(controller.config.dictationHotkey == shortcut.defaultKey)
            }
        }
    }

    @Test("Quill and Meeting Recording advertise and save digit and function-key shortcuts")
    func expandedShortcutSettings() async throws {
        let digitsAndFunctionKeys = Set((0...9).map(String.init) + (1...20).map { "f\($0)" })
        for target in [ShortcutAssignment.quil, .meetingRecording] {
            let rules = target.combinationRules
            #expect(digitsAndFunctionKeys.isSubset(of: Set(rules.keys)))
        }
        let feedbackRules = ShortcutAssignment.feedbackCapture.combinationRules
        #expect(digitsAndFunctionKeys.isDisjoint(with: Set(feedbackRules.keys)))
        try await withShortcutSettings { controller, store in
            try await controller.applySetting("quill_hotkey", value: "control+1")
            try await controller.applySetting("cua_hotkey", value: "control+shift+k")
            try await controller.applySetting("meeting_hotkey", value: "control+shift+f20")
            let saved = store.load()
            #expect(saved.quilHotkey == .combination(modifiers: .control, keyCode: 18))
            #expect(saved.computerUseHotkey == .combination(modifiers: [.control, .shift], keyCode: 40))
            #expect(saved.meetingRecordingHotkey == .combination(modifiers: [.control, .shift], keyCode: 90))
            let paste = try #require(PasteKeyChord(keyCode: 47, modifiers: .maskControl))
            #expect(controller.updatePasteShortcut(.custom(paste)).didUpdate)
            for target in [ShortcutAssignment.dictation, .computerUse, .quil] {
                let shortcut = HotkeyConfig.combination(modifiers: .control, keyCode: 47)
                #expect(target.update(shortcut, controller: controller) == .conflict(message: ShortcutHotkeyPolicy.pasteConflictMessage))
                #expect(store.load()[keyPath: target.keyPath] == saved[keyPath: target.keyPath])
            }
        }
    }

    @Test("settings codec and physical capture agree for each supported key and modifier mask")
    func combinationCodecParity() throws {
        let flags: [NSEvent.ModifierFlags] = [.command, .control, .option, .shift]
        for action in ShortcutAssignment.allCases {
            for code in UInt16(0)...127 where HotkeyConfig.keyLabel(for: code) != nil {
                for mask in 1..<16 {
                    let modifiers = flags.enumerated().reduce(into: NSEvent.ModifierFlags()) { result, item in
                        if mask & (1 << item.offset) != 0 { result.insert(item.element) }
                    }
                    let chord = HotkeyConfig.combination(modifiers: modifiers, keyCode: code)
                    let accepted = ShortcutHotkeyPolicy.allowsCombination(chord, action: action)
                    if [.dictation, .computerUse, .quil].contains(action) {
                        #expect(accepted == chord.isValidVoiceShortcut)
                    }
                    let encoded = ShortcutAssignment.value(for: chord)
                    #expect(action.hotkey(for: encoded) == (accepted ? chord : nil))
                    var capture = HotkeyShortcutCaptureState(target: action)
                    capture.keyDown(keyCode: code, flags: modifiers, isRepeat: false)
                    capture.keyUp(keyCode: code, flags: [])
                    #expect(capture.completed == (accepted ? chord : nil))
                }
            }
        }
        let rules = ShortcutAssignment.dictation.combinationRules
        let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(rules)) as? [String: Any])
        #expect(json["keys"] as? [String] == rules.keys)
        #expect(rules.keys == rules.keys.sorted())
        #expect(Set(rules.keys).count == rules.keys.count)
        for entry in [("control+option+left_bracket", UInt16(33)), ("control+option+f20", 90), ("control+option+space", 49)] {
            #expect(ShortcutAssignment.dictation.hotkey(for: entry.0)?.combinationKeyCode == entry.1)
        }
        for malformed in ["control++d", "Control+d", "option+control+d", "control+escape", "control+return", "control+left ", "command+a", "shift+d"] {
            #expect(ShortcutAssignment.dictation.hotkey(for: malformed) == nil)
        }
    }

    @Test("Onboarding keycaps compose a shortcut in either mode without saving live settings", arguments: [false, true])
    func onboardingKeyboardCombos(toggle: Bool) async throws {
        try await withShortcutSettings { controller, store in
            _ = NSApplication.shared
            let attribute = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
            let previous = NSApp.accessibilityAttributeValue(attribute)
            NSApp.accessibilitySetValue(true, forAttribute: attribute)
            defer { NSApp.accessibilitySetValue(previous, forAttribute: attribute) }
            var keyboardHandler: ((NSEvent) -> NSEvent?)?
            let recorder = HotkeyShortcutRecorder(
                addMonitor: { keyboardHandler = $0; return NSObject() },
                removeMonitor: { _ in keyboardHandler = nil },
                keyWindow: { nil }
            )
            var selected = HotkeyConfig.default
            let host = NSHostingView(rootView: OnboardingKeyPicker(selection: .init(get: { selected }, set: { selected = $0 }),
                activation: .constant(toggle ? .toggle : .pushToTalk), ready: .constant(false), controller: controller, soundEnabled: false, recorder: recorder))
            let panel = FeedbackCapturePillTests.HiddenPanel(contentRect: NSRect(x: 0, y: 0, width: 640, height: 450),
                styleMask: [.borderless], backing: .buffered, defer: false)
            panel.contentView = host
            defer { panel.contentView = nil; panel.close() }
            @MainActor func button(_ label: String) throws -> FeedbackCapturePillTests.PillAccessibility {
                try #require(FeedbackCapturePillTests().accessibilityElements(host).first { $0.accessibilityLabel() == label })
            }
            @MainActor func press(_ label: String) throws {
                let key = try button(label)
                #expect(key.isAccessibilityEnabled())
                #expect(key.accessibilityPerformPress())
            }
            @MainActor func visible(_ label: String) -> Bool {
                FeedbackCapturePillTests().accessibilityElements(host).contains {
                    $0.accessibilityLabel() == label || $0.accessibilityValue() as? String == label
                }
            }
            @discardableResult @MainActor func typeKey(_ type: NSEvent.EventType, _ code: UInt16, _ flags: NSEvent.ModifierFlags) throws -> NSEvent? {
                let handler = try #require(keyboardHandler)
                let event = try #require(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0,
                    windowNumber: panel.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code))
                return handler(event)
            }
            #expect(!visible("A"))
            #expect(!visible("F12"))
            #expect(!visible("F20"))
            #expect(try button("Fn").isAccessibilityEnabled() == !toggle)
            for name in ["Control", "Option", "Command", "Shift"] {
                #expect(visible("Left " + name))
                #expect(visible("Right " + name))
            }
            #expect(visible("More shortcut options"))
            if toggle {
                if !visible("Use F13–F20 alone") { try press("More shortcut options") }
                try press("Right Control")
            } else {
                #expect(!visible("Press shortcut keys…"))
                #expect(!visible("Build a combination…"))
                try press("Fn")
                try press("More shortcut options")
                #expect(visible("Press shortcut keys…"))
                try press("Build a combination…")
                #expect(!visible("A"))
                try press("Right Option")
                #expect(visible("A"))
                try press("Back to modifiers")
                #expect(selected.keyCode == 63)
                try press("Press shortcut keys…")
                try press("Cancel key capture")
                #expect(selected.keyCode == 63)
                try press("Left Control")
                #expect(selected.keyCode == 59)
                #expect(!visible("A"))
                try press("Right Shift")
                #expect(selected.keyCode == 60)
                try press("Build a combination…")
                #expect(!visible("A"))
                try press("Left Command")
                #expect(visible("A"))
                try press("Right Shift")
                #expect(!visible("A"))
                #expect(visible("1"))
                try press("Back to modifiers")
                #expect(selected.keyCode == 60)
                #expect(!visible("F12"))
                try press("Left Control")
                try press("Build a combination…")
            }
            #expect(visible("A"))
            #expect(visible("F12"))
            #expect(try !button("Fn").isAccessibilityEnabled())
            // A mouse-selected Shift must survive navigation, and navigation alone must not add it.
            if !toggle { try press("Right Shift") }
            let shiftCode: UInt16 = toggle ? 56 : 60
            try typeKey(.flagsChanged, shiftCode, .shift)
            #expect(try typeKey(.keyDown, 48, .shift) != nil)
            #expect(try typeKey(.keyUp, 48, .shift) != nil)
            try typeKey(.flagsChanged, shiftCode, [])
            #expect(!recorder.rejectedChord)
            try press("F12")
            #expect(selected == .combination(modifiers: toggle ? .control : [.control, .shift], keyCode: 111))
            #expect(visible(toggle ? "Control + F12" : "Control + Shift + F12"))
            #expect(!visible("A"))
            #expect(!visible("F20"))
            #expect(keyboardHandler == nil)
            try press(toggle ? "Left Option" : "Build a combination…")
            try typeKey(.flagsChanged, 59, .control)
            #expect(visible("A"))
            try typeKey(.keyDown, 40, .control)
            try typeKey(.keyUp, 40, .control)
            #expect(keyboardHandler != nil)
            try typeKey(.flagsChanged, 59, [])
            let expectedFlags: NSEvent.ModifierFlags = toggle ? [.option, .control] : .control
            #expect(selected == .combination(modifiers: expectedFlags, keyCode: 40))
            #expect(keyboardHandler == nil)
            if toggle {
                try press("Use F13–F20 alone")
                #expect(!visible("A"))
                try press("F20")
                #expect(selected == .combination(modifiers: [], keyCode: 90))
                #expect(visible("F20"))
            } else {
                try press("Fn")
                try press("More shortcut options")
                #expect(!visible("Build a combination…"))
                #expect(selected.keyCode == 63)
            }
            #expect(store.load().dictationHotkey == .default)
        }
    }

    @Test("Dedicated dictation keys persist only in Toggle mode and respect shortcut conflicts")
    func dedicatedToggleKeys() async throws {
        try await withShortcutSettings { controller, store in
            let f20 = try #require(ShortcutAssignment.dictation.hotkey(for: "f20"))
            await #expect(throws: MuesliSettings.Failure.self) { try await controller.applySetting("dictation_hotkey", value: "f20") }
            for other in ShortcutAssignment.allCases where other != .dictation {
                #expect(other.hotkey(for: "f20") == nil)
            }
            try await controller.applySetting("dictation_activation", value: "toggle", dictationToggleShortcut: f20)
            #expect(store.load().dictationHotkey == f20)
            #expect(store.load().isDictationCombinationToggle)
            #expect(!controller.updateMeetingRecordingHotkey(.combination(modifiers: .control, keyCode: 90)).didUpdate)
            await #expect(throws: MuesliSettings.Failure.self) { try await controller.applySetting("dictation_activation", value: "push_to_talk") }
            #expect(store.load().isDictationCombinationToggle)
            try await controller.applySetting("dictation_hotkey", value: "f13")
            #expect(store.load().dictationHotkey.label == "F13")
            try await controller.applySetting("dictation_hotkey", value: "control+f12")
            #expect(store.load().isDictationCombinationToggle)
            #expect(store.load().dictationHotkey.combinationKeyCode == 111)
            try await controller.applySetting("dictation_activation", value: "push_to_talk")
            #expect(!store.load().isDictationCombinationToggle)
        }
    }

    @Test("recording mode uses the same guarded, verified settings transaction for UI and voice", arguments: [false, true])
    func recordingModeTransactions(manual: Bool) async throws {
        try await withShortcutSettings { controller, store in
            @MainActor func select(_ id: String, _ value: String) async throws {
                let definitions = controller.settingsDefinitions()
                let source: MuesliSettings.ApplySource = manual ? .manualUI : .voice
                _ = try await MuesliSettings.apply(.init(setting: id, value: value), settings: definitions,
                    snapshots: definitions.map { $0.snapshot(config: controller.config, source: source) },
                    source: source, config: { controller.config }, persistedConfig: { store.load() })
            }
            await #expect(throws: MuesliSettings.Failure.self) { try await select("dictation_activation", "toggle") }
            #expect(store.load().dictationCombinationActivation == .pushToTalk)
            #expect(throws: MuesliSettings.Failure.self) { try controller.updateDictationCombinationActivation(.toggle) }

            try await select("dictation_hotkey", "control+option+f8")
            #expect(store.load().dictationHotkey.combinationKeyCode == 100)
            #expect(store.load().dictationHotkey.resolvedCombinationModifiers == [.control, .option])
            try await select("dictation_activation", "toggle")
            #expect(store.load().isDictationCombinationToggle)

            let captureStarted = controller.beginShortcutCapture()
            #expect(captureStarted)
            await #expect(throws: MuesliSettings.Failure.self) { try await select("dictation_activation", "push_to_talk") }
            #expect(store.load().isDictationCombinationToggle)
            controller.endShortcutCapture()

            try await select("dictation_activation", "push_to_talk")
            #expect(!store.load().isDictationCombinationToggle)
            try await select("dictation_activation", "toggle")
            try await select("dictation_hotkey", "key:58")
            #expect(store.load().dictationCombinationActivation == .pushToTalk)
            #expect(controller.config.dictationHotkey.keyCode == 58)
        }
    }

    @Test("voice planner discovers extended dictation keys and persists a chord through the shared catalog")
    func plannerAssignsDictationChord() async throws {
        try await withShortcutSettings { controller, store in
            let result = await ComputerUseSettings.run(command: "Set my dictation shortcut",
                settings: controller.settingsDefinitions(), config: { controller.config }, persistedConfig: { store.load() }, plan: { _, catalog in
                guard let detail = catalog.first(where: { $0.id == "dictation_hotkey" }), detail.shortcutCombination != nil else {
                    return ("inspect_muesli_setting", #"{"setting":"dictation_hotkey"}"#)
                }
                #expect(detail.shortcutCombination?.keys.contains("right") == true)
                return ("set_muesli_setting", #"{"setting":"dictation_hotkey","value":"option+right"}"#)
            })
            #expect(result?.status == .done)
            #expect(store.load().dictationHotkey == .combination(modifiers: .option, keyCode: 124))
        }
    }

    @Test("summary output limit uses the shared setting and verifies persistence")
    func summaryOutputSetting() async throws {
        try await withShortcutSettings { controller, store in
            controller.updateConfig { $0.meetingSummaryBackend = "openai" }
            try await controller.applySetting("summary_output_limit", value: "20000")
            #expect(controller.config.meetingSummaryMaxOutputTokens == 20_000)
            #expect(store.load().meetingSummaryMaxOutputTokens == 20_000)
            try await controller.applySetting("summary_output_limit", value: "0")
            #expect(store.load().meetingSummaryMaxOutputTokens == nil)
            controller.updateConfig { $0.meetingSummaryBackend = "chatgpt" }
            do {
                try await controller.applySetting("summary_output_limit", value: "20000")
                Issue.record("Unsupported backend must not silently accept an output cap")
            } catch {}
            #expect(store.load().meetingSummaryMaxOutputTokens == nil)
        }
    }

    @Test("CLI discovers the live Settings catalog and saves through the app")
    func cliSettingsCatalogAndMutations() async throws {
        try await withShortcutSettings { controller, store in
            let data = try await controller.handleSettingsRequest(.init(.list))
            let catalog = try JSONDecoder().decode([[String: String]].self, from: data)
            let ids = catalog.compactMap { $0["id"] }
            #expect(Set(ids).count == ids.count)
            #expect(Set(controller.settingsDefinitions().map(\.id)).isSubset(of: Set(ids)))
            let enabled = !controller.config.openDashboardOnLaunch
            _ = try await controller.handleSettingsRequest(.init(.set, id: "open_dashboard", value: enabled ? "on" : "off"))
            #expect(controller.appState.config.openDashboardOnLaunch == enabled)
            #expect(try store.readSavedSettings().openDashboardOnLaunch == enabled)
            _ = try await controller.handleSettingsRequest(.init(.set, id: "dictation_audio_threshold_minutes", value: "23"))
            #expect(try store.readSavedSettings().dictationAudioThresholdMinutes == 23)
            for (id, value) in [("summary_retries", "-1"), ("open_dashboard", "invalid"),
                                ("cleanup_prompt", "invalid"), ("hasCompletedOnboarding", "true")] {
                await #expect(throws: (any Error).self) {
                    try await controller.handleSettingsRequest(.init(.set, id: id, value: value))
                }
            }
            let restricted = try #require(controller.settingsDefinitions().first { $0.voiceRestriction != nil && !$0.choices.isEmpty })
            await #expect(throws: (any Error).self) {
                try await controller.handleSettingsRequest(.init(.set, id: restricted.id, value: restricted.choices[0].id))
            }
        }
    }

    @Test("CLI reads and saves the dictation shortcut and push-to-talk activation delay")
    func cliDictationShortcutAndDelay() async throws {
        try await withShortcutSettings { controller, store in
            let shortcut = "control+option+space"
            _ = try await controller.handleSettingsRequest(.init(.set, id: "dictation_hotkey", value: shortcut))
            #expect(try ShortcutAssignment.value(for: store.readSavedSettings().dictationHotkey) == shortcut)

            let id = "dictation_activation_delay_ms"
            for ms in [HotkeyTriggerTiming.minThresholdMilliseconds, 350, HotkeyTriggerTiming.maxThresholdMilliseconds] {
                _ = try await controller.handleSettingsRequest(.init(.set, id: id, value: String(ms)))
                let reply = try await controller.handleSettingsRequest(.init(.get, id: id))
                #expect(try JSONDecoder().decode([String: String].self, from: reply)["current"] == String(ms))
                #expect(controller.appState.config.hotkeyTriggerThresholdMS == ms)
                #expect(try store.readSavedSettings().hotkeyTriggerThresholdMS == ms)
            }
            for invalid in [HotkeyTriggerTiming.minThresholdMilliseconds - 1, HotkeyTriggerTiming.maxThresholdMilliseconds + 1] {
                await #expect(throws: (any Error).self) {
                    try await controller.handleSettingsRequest(.init(.set, id: id, value: String(invalid)))
                }
            }
            #expect(try store.readSavedSettings().hotkeyTriggerThresholdMS == HotkeyTriggerTiming.maxThresholdMilliseconds)
        }
    }

    @Test("Every Shortcuts hold delay is discoverable, independently saved, and reset to its native default")
    func cliShortcutDelaysAndReset() async throws {
        try await withShortcutSettings { controller, store in
            let keys: [String: KeyPath<AppConfig, Int>] = [
                "dictation_activation_delay_ms": \.hotkeyTriggerThresholdMS,
                "cua_activation_delay_ms": \.computerUseHotkeyTriggerThresholdMS,
                "quill_activation_delay_ms": \.quilHotkeyTriggerThresholdMS,
                "meeting_activation_delay_ms": \.meetingRecordingHotkeyTriggerThresholdMS,
            ]
            for filter in ["ACTIVATION DELAY", "activation_delay_ms"] {
                let result = try await controller.handleSettingsRequest(.init(.list, filter: filter))
                let ids = try JSONDecoder().decode([[String: String]].self, from: result).compactMap { $0["id"] }
                #expect(ids == keys.keys.sorted())
            }
            let original = try store.readSavedSettings()
            for (offset, id) in keys.keys.sorted().enumerated() {
                let ms = 850 + offset
                for invalid in ["49", "2001", "1.5"] {
                    await #expect(throws: (any Error).self) {
                        try await controller.handleSettingsRequest(.init(.set, id: id, value: invalid))
                    }
                }
                let reply = try await controller.handleSettingsRequest(.init(.set, id: id, value: String(ms)))
                #expect(try JSONDecoder().decode([String: String].self, from: reply)["current"] == String(ms))
            }
            let saved = try store.readSavedSettings()
            for (offset, id) in keys.keys.sorted().enumerated() {
                let key = try #require(keys[id])
                #expect(saved[keyPath: key] == 850 + offset)
            }
            await #expect(throws: (any Error).self) {
                try await controller.handleSettingsRequest(.init(.reset, id: "openai_api_key"))
            }
            try #require(controller.beginShortcutCapture())
            await #expect(throws: (any Error).self) {
                try await controller.handleSettingsRequest(.init(.reset, id: "shortcuts"))
            }
            controller.endShortcutCapture()
            #expect(try store.readSavedSettings() == saved)
            _ = try await controller.handleSettingsRequest(.init(.reset, id: "shortcuts"))
            #expect(try store.readSavedSettings() == original)
            #expect(controller.appState.shortcutResetRevision == 1)
        }
    }

    @Test("Countdown reset is only available after the feature has been unlocked")
    func cliCountdownReset() async throws {
        try await withShortcutSettings { controller, store in
            let reset = SettingsServiceRequest(.reset, id: "marauders_map")
            await #expect(throws: (any Error).self) { try await controller.handleSettingsRequest(reset) }
            controller.updateConfig {
                $0.maraudersMapUnlocked = true
                $0.maraudersMapAudioClip = "custom"
                $0.maraudersMapCustomAudioPath = "/tmp/example.wav"
            }
            let data = try await controller.handleSettingsRequest(.init(.get, id: reset.id))
            #expect(try JSONDecoder().decode([String: String].self, from: data)["input"] == "reset")
            _ = try await controller.handleSettingsRequest(reset)
            let saved = try store.readSavedSettings()
            #expect(!saved.maraudersMapUnlocked)
            #expect(saved.maraudersMapCustomAudioPath == nil)
            #expect(saved.maraudersMapAudioClip == AppConfig().maraudersMapAudioClip)
        }
    }

    @Test("CLI opens the requested native dashboard destination")
    func cliSettingsDestinations() async throws {
        try await withShortcutSettings { controller, _ in
            controller.updateConfig { $0.hasCompletedOnboarding = true }
            for (id, tab, pane) in [("shortcuts", DashboardTab.shortcuts, "shortcuts"),
                                    ("recap_schedule", .timeTurner, "timeTurner"),
                                    ("meeting_templates", .meetings, "meetings"),
                                    ("openai_api_key", .settings, "meetings")] {
                let data = try await controller.handleSettingsRequest(.init(.open, id: id))
                let result = try JSONDecoder().decode([String: String].self, from: data)
                #expect(result["pane"] == pane)
                #expect(controller.appState.selectedTab == tab)
            }
            #expect(controller.appState.timeTurnerSection == .recap)
            #expect(controller.appState.isMeetingTemplatesManagerPresented)
        }
    }

    @Test("Freeform recap models use the selected recap provider and leave meeting settings alone")
    func cliCustomRecapModel() async throws {
        try await withShortcutSettings { controller, store in
            let id = "recap_model_id"
            await #expect(throws: (any Error).self) {
                try await controller.handleSettingsRequest(.init(.set, id: id, value: "test-model"))
            }
            _ = try await controller.handleSettingsRequest(.init(.set, id: "recap_provider", value: "ollama"))
            let meetingModel = controller.config.ollamaModel
            _ = try await controller.handleSettingsRequest(.init(.set, id: id, value: "  test-model  "))
            for value in [" ", String(repeating: "é", count: 129)] {
                await #expect(throws: (any Error).self) {
                    try await controller.handleSettingsRequest(.init(.set, id: id, value: value))
                }
            }
            let saved = try store.readSavedSettings()
            #expect(saved.recapModelSelection == .init(backend: "ollama", model: "test-model"))
            #expect(saved.ollamaModel == meetingModel)
        }
    }

    @Test("Meeting chat replays the verified settings result for native and compatibility providers",
          arguments: ["openai", "ollama", "compatibility"])
    func meetingChatSettingsReplay(transport: String) async throws {
        try await withShortcutSettings { controller, store in
            var config = AppConfig()
            config.meetingSummaryBackend = transport == "openai" ? "openai" : "ollama"
            let generator = SettingsChatProbe(native: transport != "compatibility")
            let evidence = MeetingChatEvidence(scope: .init(), passages: [], dependencies: [],
                coverage: .init(eligibleMeetingCount: 0, evidenceMeetingCount: 0, isPartialRecap: false))
            let (answer, _) = try await MeetingChatClient.run(question: "Set the dictation delay to 375 ms.",
                evidence: evidence, history: [], config: config, sessionID: UUID(), generator: generator, settings: true,
                execute: { call, current in
                    guard case .settings(let operation) = call else { throw MeetingChatHarnessError.toolProtocol }
                    let saved = try await controller.handleSettingsRequest(operation.request, fromMeetingChat: true)
                    return .init(evidence: current, documentOutput: String(decoding: saved, as: UTF8.self), hasSettingsContext: true)
                }, activity: { _, _ in })
            #expect(!answer.insufficientEvidence && answer.citations.isEmpty)
            #expect(try store.readSavedSettings().hotkeyTriggerThresholdMS == 375)
        }
    }

    @Test("A settings model scan runs off the UI thread and scalar preferences skip the catalog")
    func settingsMutationScansOffMain() async throws {
        try await withShortcutSettings { controller, _ in
            let scans = OSAllocatedUnfairLock(initialState: [Bool]())
            controller.settingsAvailabilityScan = { _ in
                scans.withLock { $0.append(Thread.isMainThread) }
                return SettingsModelAvailability()
            }
            _ = try await controller.handleSettingsRequest(.init(.set, id: "dictation_activation_delay_ms", value: "375"))
            #expect(scans.withLock { $0.isEmpty })
            _ = try await controller.handleSettingsRequest(.init(.set, id: "appearance", value: "dark"))
            #expect(scans.withLock { $0 } == [false])
        }
    }

    @Test("An appearance write preserves a meeting model selected during discovery")
    func appearancePreservesConcurrentMeetingModel() async throws {
        let installed = OSAllocatedUnfairLock(initialState: [BackendOption.parakeetUnified])
        try await withShortcutSettings(downloadedBackendOptions: { installed.withLock { $0 } }) { controller, store in
            let release = DispatchSemaphore(value: 0)
            let (started, signal) = AsyncStream<Void>.makeStream()
            controller.settingsAvailabilityScan = { _ in
                signal.yield(())
                signal.finish()
                _ = release.wait(timeout: .now() + 10)
                return SettingsModelAvailability()
            }
            let appearance = Task {
                defer { signal.finish() }
                return try await controller.handleSettingsRequest(.init(.set, id: "appearance", value: "dark"), fromMeetingChat: true)
            }
            for await _ in started { break }
            installed.withLock { $0.append(.whisperSmall) }
            controller.selectMeetingTranscriptionBackend(.whisperSmall, requireDownloaded: false)
            release.signal()
            _ = try await appearance.value
            #expect(controller.appState.selectedMeetingTranscriptionBackend == .whisperSmall)
            #expect(controller.config.meetingTranscriptionModel == BackendOption.whisperSmall.model)
            let saved = try store.readSavedSettings()
            #expect(saved.appearanceMode == .dark)
            #expect(saved.meetingTranscriptionModel == BackendOption.whisperSmall.model)
        }
    }

    @Test("Meeting chat discovers settings without exposing credentials or granting native-only actions")
    func meetingChatSettingsBoundary() async throws {
        try await withShortcutSettings { controller, store in
            let marker = "synthetic-settings-secret"
            controller.updateConfig { $0.openAIAPIKey = marker }
            let found = try await controller.handleSettingsRequest(.init(.list, filter: "activation delay"), fromMeetingChat: true)
            #expect(String(decoding: found, as: UTF8.self).contains("dictation_activation_delay_ms"))
            let detail = try await controller.handleSettingsRequest(.init(.get, id: "openai_api_key"), fromMeetingChat: true)
            #expect(!String(decoding: detail, as: UTF8.self).contains(marker))
            #expect(String(decoding: detail, as: UTF8.self).contains("configured"))
            let protected = NativeProviderSetting.allCases.map(\.rawValue) +
                ["meeting_hook_path", "meeting_hook", "cleanup_preset", "ollama_url", "auto_export_folder"]
            for id in protected {
                await #expect(throws: (any Error).self) {
                    try await controller.handleSettingsRequest(.init(.set, id: id, value: ""), fromMeetingChat: true)
                }
            }
            await #expect(throws: (any Error).self) {
                try await controller.handleSettingsRequest(.init(.set, id: "dictation_activation_delay_ms", value: "2001"), fromMeetingChat: true)
            }
            #expect(try store.readSavedSettings().hotkeyTriggerThresholdMS == HotkeyTriggerTiming.defaultThresholdMilliseconds)
            #expect(controller.config.openAIAPIKey == marker)
            #expect(throws: (any Error).self) {
                try MeetingChatClient.parseToolCall(#"{"tool":"muesli_settings","action":"set","key":"x","value":"y","confirmDeletion":true}"#)
            }
            #expect(throws: (any Error).self) {
                try MeetingChatToolCall.settings(.get("appearance")).checkAccess(library: true, meetings: true)
            }
        }
    }

    @Test("CLI provider settings allow status reads and require native edits")
    func cliSettingsProtectedInputs() async throws {
        try await withShortcutSettings { controller, store in
            let marker = "synthetic-private-settings-value"
            let statusIDs = ["openai_api_key", "anthropic_api_key", "custom_llm_api_key", "openrouter_api_key",
                             "custom_llm_headers", "custom_llm_key_command", "custom_llm_url"]
            func checkStatus(_ expected: String) async throws {
                for id in statusIDs {
                    let reply = try await controller.handleSettingsRequest(.init(.get, id: id))
                    let field = try JSONDecoder().decode([String: String].self, from: reply)
                    #expect(field["current"] == expected)
                    #expect(field["input"] == "interactive")
                    #expect(field["manual"]?.contains("settings open " + id) == true)
                    #expect(!String(decoding: reply, as: UTF8.self).contains(marker))
                }
            }
            try await checkStatus("unset")
            for id in statusIDs {
                await #expect(throws: (any Error).self) {
                    try await controller.handleSettingsRequest(.init(.set, id: id, value: marker, fromStdin: true))
                }
            }
            try await checkStatus("unset")

            controller.updateConfig {
                $0.openAIAPIKey = marker
                $0.anthropicAPIKey = marker
                $0.customLLMAPIKey = marker
                $0.customLLMHeaders = [.init(name: "X-Test", value: marker)]
                $0.customLLMURL = "https://example.invalid/" + marker
                $0.customLLMAPIKeyCommand = marker
                $0.anthropicWorkspaceID = "workspace-original"
            }
            #expect(controller.storeManualOpenRouterAPIKey(marker, selectMeetingSummaryBackend: false) == nil)
            try await checkStatus("configured")
            let provider = try #require(try store.credentialVault.read(ConfigCredentials.account))
            let router = try #require(try store.credentialVault.read("openrouter-auth"))
            let saved = try store.readSavedSettings()
            let list = try await controller.handleSettingsRequest(.init(.list))
            let entries = try JSONDecoder().decode([[String: String]].self, from: list)
            #expect(!String(decoding: list, as: UTF8.self).contains(marker))
            for setting in NativeProviderSetting.allCases {
                let id = setting.rawValue
                #expect(entries.first { $0["id"] == id }?["manual"]?.contains("settings open " + id) == true)
                for value in ["replacement", ""] {
                    for stdin in [false, true] {
                        do {
                            _ = try await controller.handleSettingsRequest(.init(.set, id: id, value: value,
                                                                                 fromStdin: stdin, confirmDeletion: true))
                            Issue.record("CLI changed native-only setting \(id)")
                        } catch {
                            #expect(error.localizedDescription == setting.editInstruction)
                        }
                    }
                }
            }
            _ = try await controller.handleSettingsRequest(.init(.set, id: "summary_retries", value: "2"))
            #expect(try store.credentialVault.read(ConfigCredentials.account) == provider)
            #expect(try store.credentialVault.read("openrouter-auth") == router)
            #expect(controller.config.customLLMURL == saved.customLLMURL)
            #expect(controller.config.customLLMFormat == saved.customLLMFormat)
            #expect(controller.config.anthropicWorkspaceID == saved.anthropicWorkspaceID)
            try await checkStatus("configured")
        }
    }

    @Test("CLI retention changes require explicit deletion confirmation")
    func cliRetentionConfirmation() async throws {
        try await withShortcutSettings { controller, store in
            let id = "time_turner_history_retention"
            _ = try await controller.handleSettingsRequest(.init(.set, id: id, value: "forever"))
            await #expect(throws: (any Error).self) {
                try await controller.handleSettingsRequest(.init(.set, id: id, value: "7"))
            }
            #expect(try store.readSavedSettings().timeTurnerHistoryRetention == "forever")
            _ = try await controller.handleSettingsRequest(.init(.set, id: id, value: "7", confirmDeletion: true))
            #expect(try store.readSavedSettings().timeTurnerHistoryRetention == "7")
        }
    }

    @Test("Executable settings can only open native Settings from the CLI")
    func cliSettingsManualExecutablePaths() async throws {
        try await withShortcutSettings { controller, _ in
            for id in ["meeting_hook_path", "claude_code_executable", "custom_llm_key_command"] {
                let reply = try await controller.handleSettingsRequest(.init(.get, id: id))
                let field = try JSONDecoder().decode([String: String].self, from: reply)
                #expect(field["input"] == "interactive")
                #expect(field["manual"]?.contains("settings open " + id) == true)
                await #expect(throws: (any Error).self) {
                    try await controller.handleSettingsRequest(.init(.set, id: id, value: "synthetic", fromStdin: true, confirmDeletion: true))
                }
            }
            #expect(controller.config.meetingHookPath.isEmpty)
            #expect(controller.config.customLLMAPIKeyCommand.isEmpty)
            #expect(controller.config.claudeCodeExecutablePath.isEmpty)
        }
    }

    @Test("CLI resource settings use validated inputs and expose app-specific options")
    func cliSettingsResources() async throws {
        try await withShortcutSettings { controller, store in
            let domains = "time_turner_excluded_domains"
            _ = try await controller.handleSettingsRequest(.init(.set, id: domains, value: #"["https://example.org/path", "example.org"]"#))
            #expect(try store.readSavedSettings().timeTurnerExcludedDomains == ["example.org"])
            await #expect(throws: (any Error).self) {
                try await controller.handleSettingsRequest(.init(.set, id: domains, value: #"[""]"#))
            }
            #expect(try store.readSavedSettings().timeTurnerExcludedDomains == ["example.org"])
            let app = "com.apple.TextEdit"
            _ = try await controller.handleSettingsRequest(.init(.add, id: "formatting_apps", value: app))
            _ = try await controller.handleSettingsRequest(.init(.set, id: "dictation_format_period_" + app, value: "remove"))
            let reply = try await controller.handleSettingsRequest(.init(.add, id: "formatting_templates", value: "Test template", sourceApp: app))
            let savedAtReply = try JSONDecoder().decode(AppConfig.self, from: Data(contentsOf: store.configPath()))
            let template = try #require(savedAtReply.dictationFormattingTemplates.first { $0.name == "Test template" })
            #expect(try JSONDecoder().decode([DictationFormattingTemplate].self, from: reply).contains(template))
            _ = try await controller.handleSettingsRequest(.init(.remove, id: "formatting_templates", value: template.id))
            _ = try await controller.handleSettingsRequest(.init(.remove, id: "formatting_apps", value: app))
            #expect(try store.readSavedSettings().dictationAppFormattingRules.allSatisfy { $0.bundleID != app })
            await #expect(throws: (any Error).self) {
                try await controller.handleSettingsRequest(.init(.get, id: "dictation_format_period_" + app))
            }
        }
    }

    @Test("A failed template write restores the source rule and permits the same name on retry")
    func failedFormattingTemplateCanBeRetried() async throws {
        try await withShortcutSettings { controller, store in
            let source = DictationAppFormattingRule(bundleID: "test.editor", appName: "Editor",
                                                    formatting: .lowercaseChat, templateID: "lowercase_chat")
            controller.updateConfig { $0.dictationAppFormattingRules = [source] }
            let request = SettingsServiceRequest(.add, id: "formatting_templates", value: "My style", sourceApp: source.bundleID)
            let path = store.configPath()
            let backup = path.appendingPathExtension("backup")
            try FileManager.default.moveItem(at: path, to: backup)
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
            await #expect(throws: (any Error).self) { try await controller.handleSettingsRequest(request) }
            #expect(controller.config.dictationFormattingTemplates.isEmpty)
            #expect(controller.appState.config.dictationAppFormattingRules == [source])

            #expect(throws: (any Error).self) { try store.readSavedSettings() }
            try FileManager.default.removeItem(at: path)
            try FileManager.default.moveItem(at: backup, to: path)
            _ = try await controller.handleSettingsRequest(.init(.set, id: "dictation_activation_delay_ms", value: "375"))
            #expect(try store.readSavedSettings().dictationFormattingTemplates.isEmpty)
            _ = try await controller.handleSettingsRequest(request)
            let saved = try store.readSavedSettings()
            #expect(saved.dictationFormattingTemplates.map(\.name) == ["My style"])
            #expect(saved.dictationAppFormattingRules.first?.templateID == saved.dictationFormattingTemplates.first?.id)
        }
    }

    private func withShortcutSettings(downloadedBackendOptions: @escaping @Sendable () -> [BackendOption] = { BackendOption.downloaded },
                                      _ exercise: @MainActor (MuesliController, ConfigStore) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("shortcut-settings-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = DictationStore(databaseURL: root.appendingPathComponent("test.db"))
        try database.migrateIfNeeded()
        let config = makeTestConfigStore(supportDirectory: root)
        config.save(AppConfig())
        let runtime = RuntimePaths(repoRoot: root, menuIcon: nil, appIcon: nil, bundlePath: nil)
        let subject = MuesliController(runtime: runtime, dictationStore: database, configStore: config,
                                       downloadedBackendOptions: downloadedBackendOptions)
        try await exercise(subject, config)
    }

    @Test("Calendar link filtering uses the shared settings executor and persists both choices")
    func calendarMeetingLinkSetting() async throws {
        try await withShortcutSettings { controller, store in
            let settings = controller.settingsDefinitions()
            let setting = try #require(settings.first { $0.id == "calendar_meeting_links_only" })
            #expect(setting.snapshot(config: controller.config).current == "on")
            _ = try await MuesliSettings.apply(.init(setting: setting.id, value: "off"),
                settings: settings, snapshots: [setting.snapshot(config: controller.config)],
                config: { controller.config }, persistedConfig: { store.load() })
            #expect(!controller.config.calendarMeetingLinksOnly)
            #expect(!controller.appState.config.calendarMeetingLinksOnly)
            #expect(!store.load().calendarMeetingLinksOnly)
            try await controller.applySetting(setting.id, value: "on")
            #expect(controller.appState.config.calendarMeetingLinksOnly)
            #expect(store.load().calendarMeetingLinksOnly)
        }
    }

    @Test("source-only voice requests ask for a model without changing settings", arguments: [0, 1, 2])
    func sourceFollowUp(optionCount: Int) async throws {
        var config = AppConfig()
        config.quilModel = "gemma"
        var saved = config
        var sourceWrites = 0
        let source = MuesliSetting(id: "source", label: "Quill source",
            choices: [.init(id: "local", label: "Local Models")], read: { _ in "local" },
            unavailable: { _ in nil }, apply: { _ in sourceWrites += 1 },
            followUpSelections: ["local": "model"])
        let model = MuesliSetting(id: "model", label: "Local Quill model",
            choices: Array([MuesliSetting.Choice(id: "qwen", label: "Qwen"), .init(id: "gemma", label: "Gemma")].prefix(optionCount)),
            read: { $0.quilModel }, unavailable: { _ in nil }, apply: { value in
                config.quilModel = value
                saved = config
            })
        let result = await ComputerUseSettings.run(command: "Use local models for Quill", settings: [source, model],
            config: { config }, persistedConfig: { saved }) { _, snapshots in
                if snapshots.allSatisfy({ $0.choices.isEmpty }) {
                    return ("inspect_muesli_setting", #"{"setting":"source"}"#)
                }
                #expect(snapshots.first?.followUpSelections == ["local": "model"])
                return ("set_muesli_setting", #"{"setting":"source","value":"local"}"#)
            }
        #expect(result?.status == (optionCount > 0 ? .needsConfirmation : .failed))
        #expect(sourceWrites == 0)
        #expect(config.quilModel == "gemma")
        #expect(saved.quilModel == "gemma")
        if optionCount > 0 {
            #expect(result?.message.contains("Which local Quill model") == true)
            let answer = await ComputerUseSettings.run(command: "Use Qwen for Quill", settings: [source, model],
                config: { config }, persistedConfig: { saved }) { _, snapshots in
                    if snapshots.allSatisfy({ $0.choices.isEmpty }) {
                        return ("inspect_muesli_setting", #"{"setting":"model"}"#)
                    }
                    return ("set_muesli_setting", #"{"setting":"model","value":"qwen"}"#)
                }
            #expect(answer?.status == .done)
            #expect(saved.quilModel == "qwen")
            #expect(sourceWrites == 0)
        } else {
            #expect(result?.message.contains("No options are currently available") == true)
        }
    }

    @Test("a new finite setting and option need no voice-specific registration")
    func discoversFutureSettings() async throws {
        var config = AppConfig()
        var saved = config
        let future = MuesliSetting(id: "future_setting", label: "Future selection",
            choices: [.init(id: "new-option", label: "New option")],
            read: { $0.customLLMModel }, unavailable: { _ in nil }, apply: { value in
                config.customLLMModel = value
                saved = config
            })
        let result = await ComputerUseSettings.run(command: "Select the new option", settings: [future],
            config: { config }, persistedConfig: { saved }) { _, catalog in
                #expect(catalog.count == 1)
                #expect(catalog[0].id == "future_setting")
                if catalog[0].choices.isEmpty {
                    return ("inspect_muesli_setting", #"{"setting":"future_setting"}"#)
                }
                #expect(catalog[0].choices[0].id == "new-option")
                return ("set_muesli_setting", #"{"setting":"future_setting","value":"new-option"}"#)
            }
        #expect(result?.status == .done)
        #expect(saved.customLLMModel == "new-option")
    }

    @Test("settings surfaces cannot introduce a separate toggle or dropdown binding")
    func sharedControlsGuard() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/MuesliNativeApp")
        let pattern = try NSRegularExpression(pattern: #"\b(?:Toggle|FixedWidthPopUp|settingsSwitch|settingsMenu|settingsModelMenu)\("#)
        for name in ["SettingsView.swift", "ShortcutsView.swift"] {
            let source = try String(contentsOf: root.appendingPathComponent(name), encoding: .utf8)
            #expect(pattern.numberOfMatches(in: source, range: NSRange(source.startIndex..., in: source)) == 0,
                    "Use MuesliSettingControl so this preference is also available to voice.")
        }
        var models = try String(contentsOf: root.appendingPathComponent("ModelsView.swift"), encoding: .utf8)
        // These select what model card is displayed, not a persisted setting.
        for transient in [#"Picker("Model category", selection: modelsCategorySelection)"#,
                          #"Picker("", selection: selection)"#,
                          #"Picker("Precision", selection: precisionSelection)"#] {
            models = models.replacingOccurrences(of: transient, with: "ViewFilter")
        }
        #expect(!models.contains("Picker("), "Persistent model choices must use the shared settings definitions.")
    }

    @Test("desktop discovery excludes private option names, IDs and current values")
    func scopedDiscovery() async throws {
        let h = Harness()
        let privateSetting = MuesliSetting(publicDiscovery: .init(id: "calendars", label: "Calendars"),
            id: "calendar-secret-id", label: "Private medical appointments",
            choices: [.init(id: "secret-device-id", label: "Private template")],
            read: { _ in "secret-value" }, unavailable: { _ in "secret-reason" }, apply: { _ in })
        let result = await ComputerUseSettings.run(command: "Open Chrome", settings: [h.setting, privateSetting],
            config: { h.config }, persistedConfig: { h.saved }) { _, catalog in
                let json = String(decoding: try JSONEncoder().encode(catalog), as: UTF8.self)
                #expect(!json.contains("secret"))
                #expect(!json.contains("Private"))
                #expect(catalog.allSatisfy { $0.choices.isEmpty && $0.current.isEmpty && $0.unavailable.isEmpty })
                return ("continue_desktop_task", "{}")
            }
        #expect(result == nil)
        var calls = 0
        _ = await ComputerUseSettings.run(command: "Switch indicator", settings: [h.setting, privateSetting],
            config: { h.config }, persistedConfig: { h.saved }) { _, catalog in
                calls += 1
                if calls == 1 { return ("inspect_muesli_setting", #"{"setting":"indicator"}"#) }
                #expect(catalog.map(\.id) == ["indicator"])
                return ("set_muesli_setting", #"{"setting":"indicator","value":"notch"}"#)
            }
        #expect(h.applies == 1)
    }

    @Test("an uninspected write is refused, and inspection cannot fall back to desktop")
    func requiresInspection() async {
        let h = Harness()
        let result = await ComputerUseSettings.run(command: "Switch indicator", settings: [h.setting],
            config: { h.config }, persistedConfig: { h.saved }) { _, _ in
                ("set_muesli_setting", #"{"setting":"indicator","value":"notch"}"#)
            }
        #expect(result?.status == .failed)
        #expect(h.applies == 0)
        var calls = 0
        let fallback = await ComputerUseSettings.run(command: "Switch indicator", settings: [h.setting],
            config: { h.config }, persistedConfig: { h.saved }) { _, _ in
                calls += 1
                return calls == 1 ? ("inspect_muesli_setting", #"{"setting":"indicator"}"#) : ("continue_desktop_task", "{}")
            }
        #expect(fallback?.status == .failed)
    }

    @Test("question answers continue the original task, with availability rechecked", arguments: [false, true])
    func questionContinuity(blocked: Bool) async {
        let h = Harness()
        var calls = 0
        let result = await ComputerUseSettings.run(command: "Change the indicator", settings: [h.setting],
            config: { h.config }, persistedConfig: { h.saved }, refresh: { [h.setting] }, ask: { question in
                #expect(question.options == ["Classic", "Notch"])
                #expect(h.applies == 0)
                h.blocked = blocked
                return "Notch"
            }) { context, _ in
                calls += 1
                switch calls {
                case 1: return ("inspect_muesli_setting", #"{"setting":"indicator"}"#)
                case 2: return ("ask_user_question", #"{"question":"Which indicator?","options":["Classic","Notch"]}"#)
                default:
                    #expect(context.contains("Change the indicator"))
                    #expect(context.contains("Notch"))
                    return ("set_muesli_setting", #"{"setting":"indicator","value":"notch"}"#)
                }
            }
        #expect(result?.status == (blocked ? .failed : .done))
        #expect(h.applies == (blocked ? 0 : 1))
    }

    @Test("source follow-up selects a downloaded model in the same command")
    func sourceAnswer() async {
        var config = AppConfig()
        var saved = config
        let source = MuesliSetting(id: "source", label: "Source", choices: [.init(id: "local", label: "Local")],
            read: { _ in "hosted" }, unavailable: { _ in nil }, apply: { _ in Issue.record("Do not select a default model") },
            followUpSelections: ["local": "model"])
        let model = MuesliSetting(id: "model", label: "Local Quill model", choices: [.init(id: "gemma", label: "Gemma")],
            read: { $0.quilModel }, unavailable: { _ in nil }, apply: { config.quilModel = $0; saved = config })
        var calls = 0
        let result = await ComputerUseSettings.run(command: "Use local models for Quill", settings: [source, model],
            config: { config }, persistedConfig: { saved }, ask: { question in
                #expect(question.options == ["Gemma", "Keep current settings"])
                return "Gemma"
            }) { _, _ in
                calls += 1
                return calls == 1 ? ("inspect_muesli_setting", #"{"setting":"source"}"#) : ("set_muesli_setting", #"{"setting":"source","value":"local"}"#)
            }
        #expect(result?.status == .done)
        #expect(saved.quilModel == "gemma")
    }

    @Test("free-form source follow-ups retain context and original readback", arguments: [false, true])
    func sourceFreeformContext(manualEdit: Bool) async {
        var config = AppConfig()
        var saved = config
        let originalModel = config.quilModel
        var writes = 0
        let source = MuesliSetting(id: "source", label: "Quill source", choices: [.init(id: "local", label: "Local")],
            read: { _ in "hosted" }, unavailable: { _ in nil }, apply: { _ in Issue.record("Do not select a default model") },
            followUpSelections: ["local": "model"])
        let model = MuesliSetting(id: "model", label: "Local Quill model", choices: [.init(id: "gemma", label: "Gemma")],
            read: { $0.quilModel }, unavailable: { _ in nil }, apply: { writes += 1; config.quilModel = $0; saved = config })
        var calls = 0
        var questions = 0
        let result = await ComputerUseSettings.run(command: "Use local models for Quill", settings: [source, model],
            config: { config }, persistedConfig: { saved }, ask: { _ in
                questions += 1
                if questions == 1 {
                    if manualEdit { config.quilModel = "manually-selected"; saved = config }
                    return "The Gemma one, please"
                }
                return "Gemma"
            }) { context, snapshots in
                calls += 1
                if calls == 1 { return ("inspect_muesli_setting", #"{"setting":"source"}"#) }
                if calls == 3 {
                    #expect(context.contains("Use local models for Quill"))
                    #expect(context.contains("Which local Quill model"))
                    #expect(context.contains("The Gemma one, please"))
                    #expect(Set(snapshots.map(\.id)) == ["source", "model"])
                    #expect(snapshots.first { $0.id == "model" }?.current == originalModel)
                }
                // Exercise the previously failing retry of the original source.
                return ("set_muesli_setting", #"{"setting":"source","value":"local"}"#)
            }
        #expect(questions == 2)
        #expect(result?.status == (manualEdit ? .failed : .done))
        #expect(writes == (manualEdit ? 0 : 1))
        #expect(saved.quilModel == (manualEdit ? "manually-selected" : "gemma"))
    }

    @Test("a committed change is verified even when cancellation arrives in its setter", arguments: [false, true])
    func cancelAfterCommit(throwsAfterSave: Bool) async throws {
        let h = Harness()
        let original = h.setting
        let setting = MuesliSetting(id: original.id, label: original.label, choices: original.choices,
            read: original.read, unavailable: original.unavailable, apply: { value in
                try await original.apply(value)
                withUnsafeCurrentTask { $0?.cancel() }
                if throwsAfterSave { throw CancellationError() }
            })
        let task = Task { @MainActor in
            try await MuesliSettings.apply(.init(setting: "indicator", value: "notch"), settings: [setting],
                snapshots: [setting.snapshot(config: h.config)], config: { h.config }, persistedConfig: { h.saved })
        }
        #expect(try await task.value == "Indicator: Notch")
        #expect(h.saved.recordingIndicatorStyle == .notch)
    }

    @Test("invalid questions cannot open a UI")
    func questionValidation() {
        for options in [[String](), ["Only one"], ["A", "A"], ["A", " "], ["A", "B", "C", "D", "E"]] {
            #expect(throws: (any Error).self) { try ComputerUseQuestion(question: "Choose", options: options).validate() }
        }
    }

    @Test("a free-form answer can select an option outside the suggestions")
    func freeformAnswer() async {
        let h = Harness()
        var calls = 0
        let result = await ComputerUseSettings.run(command: "Change indicator", settings: [h.setting],
            config: { h.config }, persistedConfig: { h.saved }, ask: { _ in "The notch, please" }) { context, _ in
                calls += 1
                if calls == 1 { return ("inspect_muesli_setting", #"{"setting":"indicator"}"#) }
                if calls == 2 { return ("ask_user_question", #"{"question":"Which indicator?","options":["Classic","Notch"]}"#) }
                #expect(context.contains("The notch, please"))
                return ("set_muesli_setting", #"{"setting":"indicator","value":"notch"}"#)
            }
        #expect(result?.status == .done)
    }

    @Test("closing a question cancels without changing anything")
    func cancelQuestion() async {
        let h = Harness()
        let result = await ComputerUseSettings.run(command: "Change indicator", settings: [h.setting],
            config: { h.config }, persistedConfig: { h.saved }, ask: { _ in throw CancellationError() }) { _, _ in
                ("ask_user_question", #"{"question":"Which indicator?","options":["Classic","Notch"]}"#)
            }
        #expect(result?.status == .cancelled)
        #expect(h.applies == 0)
    }

    @Test("choices removed while answering cannot be applied")
    func removedChoice() async {
        let h = Harness()
        var present = true
        var calls = 0
        let result = await ComputerUseSettings.run(command: "Change indicator", settings: [h.setting],
            config: { h.config }, persistedConfig: { h.saved }, refresh: { present ? [h.setting] : [] },
            ask: { _ in present = false; return "Notch" }) { _, _ in
                calls += 1
                if calls == 1 { return ("inspect_muesli_setting", #"{"setting":"indicator"}"#) }
                if calls == 2 { return ("ask_user_question", #"{"question":"Which indicator?","options":["Classic","Notch"]}"#) }
                return ("set_muesli_setting", #"{"setting":"indicator","value":"notch"}"#)
            }
        #expect(result?.status == .failed)
        #expect(h.applies == 0)
    }

    @Test("question session completes once and dismisses before resuming")
    func questionSessionLifecycle() async throws {
        let presenter = ComputerUseQuestionPresenter()
        var dismissals = 0
        let answer = try await presenter.ask(.init(question: "Choose", options: ["A", "B"]), present: { session in
            session.text = "  A  "
            session.answer(session.text)
            session.answer("B")
            session.cancel()
        }, dismiss: { dismissals += 1 })
        #expect(answer == "A")
        #expect(dismissals == 1)
        presenter.cancel()
        #expect(dismissals == 1)
    }

    @Test("Stop dismisses a suspended indicator question exactly once")
    func questionSessionStop() async {
        let presenter = ComputerUseQuestionPresenter()
        let (ready, signal) = AsyncStream<Bool>.makeStream()
        var dismissals = 0
        let task = Task { @MainActor in
            try await presenter.ask(.init(question: "Choose", options: ["A", "B"]), present: { _ in
                signal.yield(true); signal.finish()
            }, dismiss: { dismissals += 1 })
        }
        for await _ in ready { break }
        task.cancel()
        do { _ = try await task.value; Issue.record("Expected cancellation") }
        catch { #expect(error is CancellationError) }
        #expect(dismissals == 1)
    }

    @Test("floating question reuses the indicator window and restores its position", arguments: [RecordingIndicatorStyle.classic, .minimal])
    func floatingQuestion(style: RecordingIndicatorStyle) throws {
        _ = NSApplication.shared
        let screen = try #require(NSScreen.main)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let indicator = FloatingIndicatorController(configStore: makeTestConfigStore(supportDirectory: directory))
        defer { indicator.close() }
        var config = AppConfig()
        config.selectRecordingIndicatorStyle(style)
        config.indicatorAnchor = .custom
        config.indicatorOrigin = CGPointCodable(x: screen.visibleFrame.midX, y: screen.visibleFrame.minY + 60)
        indicator.showComputerUseTranscript("Use local models for Quill", config: config)
        let original = try #require(indicator.currentFrame)
        var cancelled = 0
        let session = ComputerUseQuestionSession(question: .init(question: "Which model?", options: ["A", "B"])) { _ in
            cancelled += 1
            indicator.hideComputerUseQuestion()
        }
        indicator.showComputerUseQuestion(session, config: config)
        let panel = try #require(NSApplication.shared.windows.first {
            ($0.contentView as? NSHostingView<ComputerUseQuestionView>)?.rootView.session.id == session.id
        })
        #expect(screen.visibleFrame.contains(panel.frame))
        #expect(panel.frame.height == ComputerUseQuestionLayout.size(in: screen.visibleFrame).height)
        #expect(panel.canBecomeKey)
        session.text = "My answer"
        indicator.setTranscribingTitle("Waiting for your answer", config: config)
        #expect((panel.contentView as? NSHostingView<ComputerUseQuestionView>)?.rootView.session.text == "My answer")
        indicator.showComputerUseTranscript("Use local models for Quill", config: config)
        indicator.hideComputerUseQuestion()
        #expect(!(panel.contentView is NSHostingView<ComputerUseQuestionView>))
        #expect(indicator.currentFrame == original)
        #expect(cancelled == 0)
        indicator.showComputerUseQuestion(session, config: config)
        indicator.close()
        #expect(cancelled == 1)
        #expect(indicator.currentFrame == nil)
    }

    @Test("notch question keeps typed input through collapse and status refresh")
    func notchQuestion() throws {
        _ = NSApplication.shared
        let screen = try #require(NSScreen.main)
        let indicator = NotchIndicatorController(resolveGeometry: { screen in
            NotchIndicatorGeometry(cutout: CGRect(x: screen.frame.midX - 90,
                y: screen.frame.maxY - 32, width: 180, height: 32), wingWidth: 110)
        })
        defer { indicator.hide() }
        let session = ComputerUseQuestionSession(question: .init(question: "Which model?", options: ["A", "B"])) { _ in }
        func show(_ question: ComputerUseQuestionSession?) {
            #expect(indicator.show(on: screen, title: "Computer use", detail: "Waiting", recording: false,
                paused: false, meeting: false, handsFree: false, active: true, icon: NSImage(), accent: .green,
                instruction: "Use local models for Quill", question: question))
        }
        show(session)
        let panel = try #require(NSApplication.shared.windows.first {
            ($0.contentView as? NSHostingView<ComputerUseQuestionView>)?.rootView.session.id == session.id
        })
        #expect(panel.canBecomeKey)
        session.text = "Keep my answer"
        (panel.contentView as? NSHostingView<ComputerUseQuestionView>)?.rootView.onCollapse?()
        #expect(!panel.isVisible)
        show(session)
        #expect(!panel.isVisible) // A status update must not undo the user's collapse.
        show(nil)
        show(session)
        #expect(panel.isVisible)
        #expect((panel.contentView as? NSHostingView<ComputerUseQuestionView>)?.rootView.session.text == "Keep my answer")
        show(nil)
        #expect(!panel.canBecomeKey)
        #expect(panel.contentView is NSHostingView<NotchLiveInstructionView>)
    }

    @Test("expanded questions stay within each screen's usable area")
    func questionPlacement() {
        for screen in [CGRect(x: 0, y: 0, width: 1440, height: 870), CGRect(x: -1920, y: 50, width: 1920, height: 1000)] {
            for center in [CGPoint(x: screen.minX, y: screen.minY), CGPoint(x: screen.maxX, y: screen.maxY)] {
                let frame = ComputerUseQuestionLayout.floatingFrame(anchor: CGRect(origin: center, size: .zero), in: screen)
                #expect(screen.contains(frame))
            }
        }
    }

}

private actor SettingsChatProbe: MeetingTextGenerating {
    let native: Bool
    private var requested = false
    private let arguments = #"{"action":"set","key":"dictation_activation_delay_ms","value":"375"}"#
    private let answer = #"{"status":"conversation","markdown":"Saved 375 ms."}"#

    init(native: Bool) { self.native = native }
    nonisolated func supportsNativeTools(config: AppConfig) -> Bool { native }

    func generate(_ request: MeetingTextGenerationRequest) async throws -> String {
        if requested {
            #expect(request.user.contains("current") && request.user.contains("375"))
            return answer
        }
        #expect(request.system.contains(ChatSettingsCall.name))
        requested = true
        return #"{"tool":"muesli_settings","# + arguments.dropFirst()
    }

    func generateNative(_ request: MeetingNativeToolRequest) async throws -> MeetingNativeToolResponse {
        if requested {
            #expect(request.allowedAnswerStatuses.contains("conversation"))
            let replay = try #require(JSONSerialization.jsonObject(with: request.inputItems) as? [[String: Any]])
            let output = try #require(replay.first { $0["call_id"] as? String == "pref" && $0["type"] as? String == "function_call_output" }?["output"] as? String)
            #expect(output.contains("375") && output.contains("current"))
            return .init(outputItems: Data("[]".utf8), calls: [], text: answer)
        }
        #expect(String(decoding: request.tools, as: UTF8.self).contains(ChatSettingsCall.name))
        requested = true
        let item = ["type": "function_call", "name": ChatSettingsCall.name, "call_id": "pref", "arguments": arguments]
        return .init(outputItems: try JSONEncoder().encode([item]), calls: [.init(id: "pref", name: ChatSettingsCall.name, arguments: arguments)], text: "")
    }
}
