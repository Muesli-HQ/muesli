import FluidAudio
import Foundation
import MuesliCore
import os
import Testing
@testable import MuesliNativeApp

@Suite("Speech engine memory", .timeLimit(.minutes(5)))
struct SpeechEngineMemoryTests {
    // MARK: Roles

    @Test("Dictation and meeting models are both selected, and a hosted provider keeps the local one as a fallback")
    func speechRoles() {
        var config = AppConfig()
        config.onboardingUseCase = OnboardingUseCase.dictationAndMeetings.rawValue
        func roles(hosted: Bool = false, active: [BackendOption] = []) -> SpeechModelRoles {
            SpeechModelRoles(config: config, dictation: .phonon25, isDictationHosted: hosted,
                             meeting: .whisperSmall, active: active)
        }
        #expect(roles().role(of: "fluidaudio") == .selected)
        #expect(roles().role(of: "whisper") == .selected)
        #expect(roles().role(of: "cohere") == .unneeded)
        #expect(roles(hosted: true).role(of: "fluidaudio") == .fallback)

        config.onboardingUseCase = OnboardingUseCase.dictation.rawValue
        #expect(roles().role(of: "whisper") == .unneeded)
        #expect(roles(active: [.whisperSmall]).role(of: "whisper") == .selected, "A running meeting keeps its model")
    }

    @Test("Every local model maps to an engine the app can release")
    func engineKeys() {
        let gemma = Set(Gemma4LiteRTModel.allCases.map(\.speechEngine))
        for option in BackendOption.all where option.backend != "apple-speech" {
            #expect(TranscriptionCoordinator.releasableEngines.contains(option.speechEngine)
                || gemma.contains(option.speechEngine), "\(option.label)")
        }
        #expect(BackendOption.phonon25.speechEngine == BackendOption.parakeetMultilingual.speechEngine)
        #expect(BackendOption.gemma4E2BLiteRT.speechEngine != BackendOption.gemma4E4BLiteRT.speechEngine)
        #expect(Gemma4LiteRTModel.medGemma2.speechEngine == Gemma4LiteRTModel.muesliCleanupV2.speechEngine)
    }

    @Test("Gemma stays for cleanup, Quill, summaries and computer use")
    func gemmaTextRoles() {
        func role(_ change: (inout AppConfig) -> Void) -> SpeechModelRoles.Role {
            var config = AppConfig()
            config.enablePostProcessor = false
            config.enableQuilMode = false
            change(&config)
            return SpeechModelRoles(config: config, dictation: .phonon25, isDictationHosted: false, meeting: .phonon25)
                .role(of: Gemma4LiteRTModel.e4b.speechEngine)
        }
        let e4b = Gemma4LiteRTModel.e4b, gemma = TranscriptCleanupBackendOption.gemma4LiteRT.backend
        #expect(role { _ in } == .unneeded)
        #expect(role { $0.enablePostProcessor = true; $0.postProcessorBackend = gemma; $0.postProcessorGemmaModel = e4b.repoID } == .selected)
        #expect(role { $0.postProcessorBackend = gemma; $0.postProcessorGemmaModel = e4b.repoID } == .unneeded)
        #expect(role { $0.enableQuilMode = true; $0.quilBackend = gemma; $0.quilModel = e4b.repoID } == .selected)
        #expect(role { $0.meetingSummaryBackend = "gemma_mlx"; $0.gemmaChatModel = e4b.nativeChatModelID } == .selected)
        #expect(role { $0.computerUsePlannerModel = "local:gemma4-litert:" + e4b.repoID } == .selected)
        #expect(role {
            $0.computerUsePlannerModel = "local:gemma4-litert:" + e4b.repoID
            $0.enableComputerUsePlanner = false
        } == .unneeded)
    }

    @Test("The local cleanup model is needed only while something uses it")
    func localCleanupRole() {
        func role(_ dictation: BackendOption = .phonon25, hosted: Bool = false,
                  _ change: (inout AppConfig) -> Void = { _ in }) -> SpeechModelRoles.Role {
            var config = AppConfig()
            config.enablePostProcessor = true
            config.postProcessorBackend = TranscriptCleanupBackendOption.local.backend
            change(&config)
            return SpeechModelRoles(config: config, dictation: dictation, isDictationHosted: hosted, meeting: dictation)
                .role(of: SpeechModelRoles.localCleanupEngine)
        }
        let pro = MuesliProASRModel.pro.option
        #expect(role() == .selected)
        #expect(role { $0.enablePostProcessor = false } == .unneeded)
        #expect(role { $0.postProcessorBackend = TranscriptCleanupBackendOption.gemma4LiteRT.backend } == .unneeded)
        #expect(role(pro) == .unneeded, "Muesli Pro cleans up its own text")
        #expect(role(pro, hosted: true) == .selected, "Hosted transcripts still need cleanup")
        #expect(role {
            $0.enablePostProcessor = false
            $0.enableQuilMode = true
            $0.quilBackend = TranscriptCleanupBackendOption.local.backend
        } == .selected, "Quill can write with it while dictation cleanup is off")
        #expect(TranscriptionCoordinator.releasableEngines.contains(SpeechModelRoles.localCleanupEngine))
    }

    // MARK: Policy

    @Test("Release decisions follow role, idle time and memory pressure")
    func releasePolicy() {
        func release(_ role: SpeechModelRoles.Role, idle seconds: Int, _ pressure: MemoryPressure = .normal,
                     inUse: Bool = false, switching: Bool = false, busy: Bool = false) -> Bool {
            SpeechEngineReleasePolicy.shouldRelease(role, inUse: inUse, idle: .seconds(seconds), pressure: pressure,
                                                    isSwitchingModel: switching, isBusy: busy)
        }
        // Not needed: goes on a switch or a warning, otherwise once a one-off use has settled.
        #expect(release(.unneeded, idle: 0, switching: true))
        #expect(release(.unneeded, idle: 0, .warning))
        #expect(!release(.unneeded, idle: 59))
        #expect(release(.unneeded, idle: 60))

        // Fallback: any pressure, never just for being idle or for a switch.
        #expect(!release(.fallback, idle: 86_400, switching: true))
        #expect(release(.fallback, idle: 0, .warning))

        // Selected: only critical pressure, a long idle time, and nothing recording or transcribing.
        #expect(!release(.selected, idle: 86_400, switching: true))
        #expect(!release(.selected, idle: 86_400, .warning))
        #expect(!release(.selected, idle: 599, .critical))
        #expect(release(.selected, idle: 600, .critical))
        #expect(!release(.selected, idle: 600, .critical, busy: true))

        // In use beats everything.
        for role in [SpeechModelRoles.Role.selected, .fallback, .unneeded] {
            #expect(!release(role, idle: 86_400, .critical, inUse: true, switching: true))
        }
    }

    // MARK: Coordinator

    @Test("The dictation and meeting models survive each other's preparation", arguments: [true, false])
    func selectedModelsCoexist(preserve: Bool) async throws {
        let app = TestApp(dictation: .parakeetUnified, meeting: .phonon25)
        try await app.prepare(.parakeetUnified)
        try await app.prepare(.phonon25, preserveActiveDictationModels: preserve)
        #expect(app.engines.isUnifiedLoaded && app.engines.isPhononLoaded)
        try await app.prepare(.parakeetUnified)
        #expect(app.engines.isUnifiedLoaded && app.engines.isPhononLoaded)
        #expect(app.engines.loads == ["unified", BackendOption.phonon25.model], "Neither was reloaded")
    }

    @Test("Switching the dictation model frees the previous one before the next loads")
    func switchReleasesPreviousModel() async throws {
        let app = TestApp(dictation: .parakeetUnified, meeting: .parakeetUnified)
        try await app.prepare(.parakeetUnified)
        app.select(dictation: .phonon25, meeting: .phonon25)
        app.engines.onPhononLoad = { #expect(!app.engines.isUnifiedLoaded) }
        try await app.prepare(.phonon25)
        #expect(!app.engines.isUnifiedLoaded)
        #expect(app.engines.isPhononLoaded)
    }

    @Test("A one-off model leaves the selected ones alone and goes once it has settled")
    func oneOffUse() async throws {
        let app = TestApp(dictation: .phonon25, meeting: .phonon25)
        try await app.prepare(.phonon25)
        try await app.prepare(.parakeetUnified) // A retranscription prepares its own model.
        #expect(app.engines.isPhononLoaded)
        await app.coordinator.releaseIdleEngines()
        #expect(app.engines.isUnifiedLoaded, "Still settling")
        await app.coordinator.testingAgeEngines(by: SpeechEngineReleasePolicy.oneOffIdleTime)
        await app.coordinator.releaseIdleEngines()
        #expect(!app.engines.isUnifiedLoaded)
        #expect(app.engines.isPhononLoaded)
    }

    @Test("An engine that is transcribing outlives a switch and critical pressure, then goes")
    func engineInUse() async throws {
        let app = TestApp(dictation: .parakeetUnified, meeting: .parakeetUnified)
        let entered = Latch(), finish = Latch()
        await app.coordinator.testingInstallASR(prepare: { backend in
            if backend == .parakeetUnified { try await app.engines.unified.loadModels(localOnly: true) }
        }, infer: { _, _ in
            await entered.signal()
            await finish.wait()
            return .init(text: app.engines.isUnifiedLoaded ? "loaded" : "torn down", segments: [])
        })
        let transcription = Task {
            try await app.coordinator.transcribeMeeting(at: URL(fileURLWithPath: "/meeting.wav"), backend: .parakeetUnified)
        }
        await entered.wait()
        app.select(dictation: .whisperSmall, meeting: .whisperSmall)
        try await app.prepare(.whisperSmall)
        await app.coordinator.memoryPressureChanged(to: .critical)
        #expect(app.engines.isUnifiedLoaded)
        await finish.signal()
        #expect(try await transcription.value.text.lowercased() == "loaded")

        await app.coordinator.releaseIdleEngines()
        #expect(!app.engines.isUnifiedLoaded)
    }

    @available(macOS 15, *)
    @MainActor
    @Test("Switching models during a live Nemotron dictation keeps Nemotron until the dictation ends")
    func liveDictationKeepsModel() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = DictationStore(databaseURL: directory.appendingPathComponent("muesli.db"))
        try database.migrateIfNeeded()
        let controller = MuesliController(
            runtime: RuntimePaths(repoRoot: directory, menuIcon: nil, appIcon: nil, bundlePath: nil),
            dictationStore: database, configStore: makeTestConfigStore(supportDirectory: directory))
        #expect(controller.selectedBackend != .nemotron35Multilingual, "The settings already name another model")
        let coordinator = controller.transcriptionCoordinator
        await coordinator.testingInstallNemotron(Nemotron35StreamingTranscriber(
            modelLoader: { _, _ in .init(revision: nil, tokenizer: [:]) { _, _, _ in [] } }, revision: { nil }))

        let dictation = controller.startStreamingFormattingForTesting(bundleID: nil)
        _ = try await coordinator.getLoadedNemotron35Transcriber()
        await coordinator.releaseIdleEngines(before: controller.selectedBackend)
        #expect(await coordinator.testingLoadedEngines.contains("nemotron35"))

        controller.finishStreamingFormattingForTesting("", sessionID: dictation)
        await coordinator.releaseIdleEngines(before: controller.selectedBackend)
        #expect(await !coordinator.testingLoadedEngines.contains("nemotron35"))
    }

    @Test("A long recording keeps its one-off model between windows")
    func recordingHoldsModel() async throws {
        let app = TestApp(dictation: .phonon25, meeting: .phonon25)
        await app.coordinator.testingInstallASR(prepare: { _ in
            try await app.engines.unified.loadModels(localOnly: true)
        }, infer: { _, _ in .init(text: "words", segments: []) })
        let url = try WavWriter.writeTemporaryWAV(samples: [Float](repeating: 0.1, count: 32_000))
        defer { try? FileManager.default.removeItem(at: url) }
        let checks = OSAllocatedUnfairLock(initialState: 0)
        _ = try await app.coordinator.transcribeRecordedAudio(at: url, backend: .parakeetUnified, progress: { fraction, _ in
            guard fraction > 0 else { return }
            // Progress is reported between decodes, when no model reservation is held.
            await app.coordinator.memoryPressureChanged(to: .warning)
            #expect(app.engines.isUnifiedLoaded)
            checks.withLock { $0 += 1 }
        })
        #expect(checks.withLock { $0 } > 0)
        await app.coordinator.releaseIdleEngines()
        #expect(!app.engines.isUnifiedLoaded)
    }

    @Test("A live preview reloads a model that memory pressure released")
    func previewReloads() async throws {
        let app = TestApp(dictation: .parakeetUnified, meeting: .parakeetUnified)
        try await app.prepare(.parakeetUnified)
        await app.coordinator.testingAgeEngines(by: SpeechEngineReleasePolicy.selectedIdleTime)
        await app.coordinator.memoryPressureChanged(to: .critical)
        #expect(!app.engines.isUnifiedLoaded)
        try await app.previewUnified()
        #expect(app.engines.loads == ["unified", "unified"])
    }

    @Test("Live text counts as using its model")
    func previewCountsAsUse() async throws {
        let app = TestApp(dictation: .parakeetUnified, meeting: .parakeetUnified)
        try await app.prepare(.parakeetUnified)
        await app.coordinator.testingAgeEngines(by: SpeechEngineReleasePolicy.selectedIdleTime)
        try await app.previewUnified()
        await app.coordinator.memoryPressureChanged(to: .critical)
        #expect(app.engines.isUnifiedLoaded, "Used a moment ago")

        await app.coordinator.testingAgeEngines(by: SpeechEngineReleasePolicy.selectedIdleTime)
        await app.coordinator.releaseIdleEngines()
        #expect(!app.engines.isUnifiedLoaded)
        try await app.previewUnified()
        #expect(app.engines.isUnifiedLoaded)
        app.select(dictation: .phonon25, meeting: .phonon25)
        try await app.prepare(.phonon25)
        #expect(!app.engines.isUnifiedLoaded, "A model that live text reloaded still goes on a switch")
    }

    @Test("A recording that starts during a release keeps the remaining selected models")
    func recordingStartsDuringRelease() async throws {
        let engines = Engines()
        let coordinator = engines.makeCoordinator(roles: {
            var config = AppConfig()
            config.onboardingUseCase = OnboardingUseCase.dictationAndMeetings.rawValue
            return SpeechModelRoles(config: config, dictation: .parakeetUnified, isDictationHosted: false, meeting: .phonon25)
        }, foregroundActivity: {
            // Recording starts once the first engine has been released.
            engines.isUnifiedLoaded != engines.isPhononLoaded
        })
        for backend in [BackendOption.parakeetUnified, .phonon25] {
            try await coordinator.preloadRequired(backend: backend, includeMeetingHelpers: false)
        }
        await coordinator.testingAgeEngines(by: SpeechEngineReleasePolicy.selectedIdleTime)
        await coordinator.memoryPressureChanged(to: .critical)
        #expect(engines.isUnifiedLoaded != engines.isPhononLoaded)
    }

    @Test("A warning keeps selected models; critical frees them only when long idle and nothing records")
    func memoryPressure() async throws {
        let app = TestApp(dictation: .parakeetUnified, meeting: .parakeetUnified)
        try await app.prepare(.parakeetUnified)
        try await app.prepare(.phonon25)

        await app.coordinator.memoryPressureChanged(to: .warning)
        #expect(app.engines.isUnifiedLoaded)
        #expect(!app.engines.isPhononLoaded)

        await app.coordinator.memoryPressureChanged(to: .critical)
        #expect(app.engines.isUnifiedLoaded, "Used a moment ago")

        await app.coordinator.testingAgeEngines(by: SpeechEngineReleasePolicy.selectedIdleTime)
        app.isRecording.withLock { $0 = true }
        await app.coordinator.releaseIdleEngines()
        #expect(app.engines.isUnifiedLoaded, "Recording")

        app.isRecording.withLock { $0 = false }
        await app.coordinator.releaseIdleEngines()
        #expect(!app.engines.isUnifiedLoaded)
        #expect(app.readinessInvalidations.withLock { $0 } == 1)

        try await app.prepare(.parakeetUnified)
        #expect(app.engines.isUnifiedLoaded, "The next use loads it again")
    }

    @Test("Turning cleanup off frees its model at once")
    func cleanupTurnedOff() async throws {
        let isCleanupOn = OSAllocatedUnfairLock(initialState: true)
        let coordinator = Engines().makeCoordinator(roles: {
            var config = AppConfig()
            config.enablePostProcessor = isCleanupOn.withLock { $0 }
            return SpeechModelRoles(config: config, dictation: .phonon25, isDictationHosted: false, meeting: .phonon25)
        })
        // Loading fails because the file is missing, but the engine still counts as used.
        let missing = PostProcessorOption(id: "missing-\(UUID())", label: "", sizeLabel: "", description: "",
                                          downloadURL: URL(string: "https://example.com")!, filename: "missing.gguf")
        await #expect(throws: (any Error).self) {
            try await coordinator.prepareLocalCleanupForRecording(option: missing, config: AppConfig())
        }
        let engine = SpeechModelRoles.localCleanupEngine
        await coordinator.testingAgeEngines(by: SpeechEngineReleasePolicy.oneOffIdleTime)
        await coordinator.releaseIdleEngines()
        #expect(await coordinator.testingLoadedEngines.contains(engine), "Still selected")

        isCleanupOn.withLock { $0 = false }
        await coordinator.testingAgeEngines(by: .zero - SpeechEngineReleasePolicy.oneOffIdleTime) // Used just now.
        await coordinator.releaseIdleEngines()
        #expect(await coordinator.testingLoadedEngines.contains(engine), "Still settling")
        await coordinator.releaseIdleEngines(settingsChanged: true)
        #expect(await !coordinator.testingLoadedEngines.contains(engine), "The user turned it off")
    }

    @Test("Without app roles only the exclusive engines make room, as before")
    func noRoles() async throws {
        let engines = Engines()
        let coordinator = engines.makeCoordinator(roles: nil)
        try await coordinator.preloadRequired(backend: .parakeetUnified, includeMeetingHelpers: false)
        try await coordinator.preloadRequired(backend: .phonon25, includeMeetingHelpers: false)
        await coordinator.memoryPressureChanged(to: .critical)
        #expect(engines.isUnifiedLoaded && engines.isPhononLoaded)
    }

    @Test("Shutdown frees every engine")
    func shutdown() async throws {
        let app = TestApp(dictation: .parakeetUnified, meeting: .phonon25)
        try await app.prepare(.parakeetUnified)
        try await app.prepare(.phonon25)
        await app.coordinator.shutdown()
        #expect(!app.engines.isUnifiedLoaded && !app.engines.isPhononLoaded)
    }
}

/// Real transcribers with stub models. Weak references show whether a model is still in memory.
private final class Engines: @unchecked Sendable {
    private let lock = NSLock()
    private weak var unifiedModel: UnifiedAsrManager?
    private weak var phononModel: AsrManager?
    private var loadLog: [String] = []
    var onPhononLoad: (@Sendable () -> Void)?
    private(set) lazy var unified = ParakeetUnifiedTranscriber(modelLoader: { [unowned self] _, _, _, _ in
        let model = UnifiedAsrManager()
        lock.withLock { unifiedModel = model; loadLog.append("unified") }
        return model
    }, warmupRunner: { _ in })

    var isUnifiedLoaded: Bool { lock.withLock { unifiedModel != nil } }
    var isPhononLoaded: Bool { lock.withLock { phononModel != nil } }
    var loads: [String] { lock.withLock { loadLog } }

    func makeCoordinator(roles: (@MainActor @Sendable () -> SpeechModelRoles?)?,
                         foregroundActivity: @escaping @MainActor @Sendable () -> Bool = { false },
                         invalidated: @escaping @MainActor @Sendable () -> Void = {}) -> TranscriptionCoordinator {
        TranscriptionCoordinator(
            foregroundActivity: foregroundActivity,
            nativeGemmaReadinessInvalidated: invalidated,
            speechModelRoles: roles,
            fluidAudioTranscriberFactory: { [self] in
                FluidAudioTranscriber { [self] modelID, _, _, _ in
                    onPhononLoad?()
                    let model = AsrManager(config: .default)
                    lock.withLock { phononModel = model; loadLog.append(modelID) }
                    return model
                }
            },
            parakeetUnifiedTranscriberFactory: { [self] in unified },
            modelLibraryFileDownload: { _, _, _, _ in })
    }
}

/// A coordinator with changeable selections, as the app controller has.
private final class TestApp: Sendable {
    let engines = Engines()
    let coordinator: TranscriptionCoordinator
    let isRecording = OSAllocatedUnfairLock(initialState: false)
    let readinessInvalidations = OSAllocatedUnfairLock(initialState: 0)
    private let selection: OSAllocatedUnfairLock<(dictation: BackendOption, meeting: BackendOption)>

    init(dictation: BackendOption, meeting: BackendOption) {
        let selection = OSAllocatedUnfairLock(initialState: (dictation: dictation, meeting: meeting))
        self.selection = selection
        coordinator = engines.makeCoordinator(roles: {
            var config = AppConfig()
            config.onboardingUseCase = OnboardingUseCase.dictationAndMeetings.rawValue
            let models = selection.withLock { $0 }
            return SpeechModelRoles(config: config, dictation: models.dictation, isDictationHosted: false,
                                    meeting: models.meeting)
        }, foregroundActivity: { [isRecording] in isRecording.withLock { $0 } },
           invalidated: { [readinessInvalidations] in readinessInvalidations.withLock { $0 += 1 } })
    }

    func select(dictation: BackendOption, meeting: BackendOption) {
        selection.withLock { $0 = (dictation, meeting) }
    }

    func prepare(_ backend: BackendOption, preserveActiveDictationModels: Bool = false) async throws {
        try await coordinator.preloadRequired(backend: backend, includeMeetingHelpers: false,
            preserveActiveDictationModels: preserveActiveDictationModels)
    }

    /// Runs one live text decode with Parakeet Unified. The stub cannot decode, but it must be the model that
    /// fails, not a missing one.
    func previewUnified() async throws {
        let failed = AsyncStream<Void>.makeStream()
        let session = try coordinator.makeBufferedTranscriptionSession(
            backend: .parakeetUnified, whisperLanguage: .auto, parakeetLanguage: .auto, onUpdate: { _ in },
            onFailure: { error in
                #expect(!(error is ParakeetUnifiedTranscriber.TranscriberError))
                failed.continuation.finish()
            })
        session.enqueue([Float](repeating: 0.25, count: 32_000))
        for await _ in failed.stream {}
        session.cancel()
    }
}

private actor Latch {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if !isOpen { await withCheckedContinuation { waiters.append($0) } }
    }

    func signal() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters.removeAll()
    }
}
