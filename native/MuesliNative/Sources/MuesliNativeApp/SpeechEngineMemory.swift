import Dispatch
import Foundation

/// The loaded models that current settings and a running meeting rely on, by `BackendOption.speechEngine`.
struct SpeechModelRoles: Equatable, Sendable {
    enum Role: Equatable, Sendable { case selected, fallback, unneeded }

    static let quillPreviewEngine = "quill-preview"
    /// The Muesli cleanup models, which run after a separate speech model.
    static let localCleanupEngine = "local-cleanup"

    private(set) var selected: Set<String>
    /// Only steps in when a hosted model fails or a preview is wanted.
    private(set) var fallback: Set<String> = []

    /// `active` holds models a running meeting, live dictation or the onboarding test uses, whatever the settings say now.
    init(config: AppConfig, dictation: BackendOption, isDictationHosted: Bool,
         meeting: BackendOption, active: [BackendOption] = []) {
        selected = Set(active.map(\.speechEngine))
        if isDictationHosted { fallback.insert(dictation.speechEngine) } else { selected.insert(dictation.speechEngine) }
        if config.resolvedOnboardingUseCase.includesMeetings { selected.insert(meeting.speechEngine) }

        // These two speech models clean up their own text.
        let cleansItself = !isDictationHosted && (dictation.isMuesliProASR || dictation == FluidCatalogModel.speechPro.option)
        if config.enablePostProcessor, !cleansItself,
           config.postProcessorBackend == TranscriptCleanupBackendOption.local.backend {
            selected.insert(Self.localCleanupEngine)
        }

        // The Gemma engines also write text for features the speech coordinator does not route.
        let gemma = TranscriptCleanupBackendOption.gemma4LiteRT.backend
        if config.enablePostProcessor, config.postProcessorBackend == gemma {
            selected.insert(Gemma4LiteRTModel.resolved(config.postProcessorGemmaModel).speechEngine)
        }
        if config.enableQuilMode, config.quilBackend == gemma {
            selected.insert(Gemma4LiteRTModel.resolved(config.quilModel).speechEngine)
            fallback.insert(Self.quillPreviewEngine)
        }
        if config.enableQuilMode, config.quilBackend == TranscriptCleanupBackendOption.local.backend {
            selected.insert(Self.localCleanupEngine)
        }
        if MeetingSummaryBackendOption.resolved(config.meetingSummaryBackend) == .gemmaMLX,
           let model = Gemma4LiteRTModel.generalPurpose.first(where: { $0.nativeChatModelID == config.gemmaChatModel }) {
            selected.insert(model.speechEngine)
        }
        if config.enableComputerUsePlanner,
           let model = Gemma4LiteRTModel.generalPurpose.first(where: { config.computerUsePlannerModel.hasSuffix($0.repoID) }) {
            selected.insert(model.speechEngine)
        }
    }

    func role(of engine: String) -> Role {
        selected.contains(engine) ? .selected : fallback.contains(engine) ? .fallback : .unneeded
    }
}

extension BackendOption {
    /// The engine that loads this model. An engine holds one model at a time, so models of a family share it.
    var speechEngine: String {
        backend == "gemma4-litert" ? Gemma4LiteRTModel.resolved(model).speechEngine : backend
    }
}

extension Gemma4LiteRTModel {
    /// Matches `GemmaNativeAudioTranscriber.shared(for:)`.
    var speechEngine: String {
        switch self {
        case .e2b: "gemma-e2b"
        case .e4b: "gemma-e4b"
        case .medGemma2, .muesliCleanupV2: "gemma-cleanup"
        }
    }
}

enum SpeechEngineReleasePolicy {
    /// Long enough that the chunks of one retranscription or meeting never reload the model in between.
    static let oneOffIdleTime: Duration = .seconds(60)
    /// Reloading a selected model can delay the next dictation by several seconds.
    static let selectedIdleTime: Duration = .seconds(600)

    /// - Parameters:
    ///   - isSwitchingModel: Another model is about to load, so an unneeded one should make room first.
    ///   - isBusy: Something is recording or transcribing, with any engine.
    static func shouldRelease(_ role: SpeechModelRoles.Role, inUse: Bool, idle: Duration,
                              pressure: MemoryPressure, isSwitchingModel: Bool, isBusy: Bool) -> Bool {
        guard !inUse else { return false }
        switch role {
        case .unneeded: return isSwitchingModel || pressure != .normal || idle >= oneOffIdleTime
        case .fallback: return pressure != .normal
        case .selected: return pressure == .critical && !isBusy && idle >= selectedIdleTime
        }
    }
}

enum MemoryPressure: Sendable { case normal, warning, critical }

/// Reports changes in the system's memory pressure until released.
final class MemoryPressureMonitor: @unchecked Sendable {
    private let source = DispatchSource.makeMemoryPressureSource(
        eventMask: [.normal, .warning, .critical], queue: .global(qos: .utility))

    func start(_ onChange: @escaping @Sendable (MemoryPressure) -> Void) {
        source.setEventHandler { [weak source] in
            guard let event = source?.data else { return }
            onChange(event.contains(.critical) ? .critical : event.contains(.warning) ? .warning : .normal)
        }
        source.activate()
    }

    deinit {
        source.activate() // Releasing a source that was never activated traps.
        source.cancel()
    }
}
