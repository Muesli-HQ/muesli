import AppKit
import Foundation
import MuesliCore

struct BackendOption: Equatable {
    struct Catalog {
        let systemManaged: [BackendOption]
        let all: [BackendOption]
        let onboardingDefault: BackendOption
        let onboarding: [BackendOption]
    }

    let backend: String
    let model: String
    let label: String
    let sizeLabel: String
    let description: String
    let recommended: Bool

    static let parakeetUnified = BackendOption(
        backend: "parakeet-unified",
        model: "FluidInference/parakeet-unified-en-0.6b-coreml",
        label: "Parakeet Unified",
        sizeLabel: "~565 MB",
        description: "The best English dictation. Lowest error rate, newest architecture, instant. For other languages, choose Parakeet v3.",
        recommended: true
    )

    static let parakeetMultilingual = BackendOption(
        backend: "fluidaudio",
        model: "FluidInference/parakeet-tdt-0.6b-v3-coreml",
        label: "Parakeet v3",
        sizeLabel: "~450 MB",
        description: "Fast, reliable dictation in 25 languages.",
        recommended: false
    )

    static let parakeetRedux = BackendOption(
        backend: "fluidaudio",
        model: "FluidInference/parakeet-redux-coreml",
        label: "Parakeet Redux",
        sizeLabel: "~220 MB",
        description: "A smaller download for dictation in 25 languages.",
        recommended: false
    )

    static let phonon25 = BackendOption(
        backend: "fluidaudio",
        model: ParakeetRuntimePolicy.phonon25ModelID,
        label: "Phonon-2.5",
        sizeLabel: "~290 MB",
        description: "Compact multilingual transcription in 25 languages.",
        recommended: false
    )

    static let parakeetEnglish = BackendOption(
        backend: "fluidaudio",
        model: "FluidInference/parakeet-tdt-0.6b-v2-coreml",
        label: "Parakeet v2",
        sizeLabel: "~450 MB",
        description: "A quick, dependable English-only option. Choose it if you mainly dictate in English and prefer the older Parakeet model.",
        recommended: false
    )

    static let whisperSmall = BackendOption(
        backend: "whisper",
        model: "small",
        label: "Whisper Small Multilingual",
        sizeLabel: "~250 MB",
        description: "A balanced multilingual Whisper option for everyday notes. It handles accents and background noise better than Tiny while keeping the download modest. Auto-detect language by default, or choose one yourself.",
        recommended: false
    )

    static let whisperTiny = BackendOption(
        backend: "whisper",
        model: "tiny",
        label: "Whisper Tiny Multilingual",
        sizeLabel: "~153 MB",
        description: "The quickest Whisper download and lightest multilingual option for occasional notes. It gives up some accuracy on accents, noise, and longer speech. Auto-detect language by default, or choose one yourself.",
        recommended: false
    )

    static let whisperLargeTurbo = BackendOption(
        backend: "whisper",
        model: "large-v3-v20240930_626MB",
        label: "Whisper Large Turbo Multilingual",
        sizeLabel: "~626 MB",
        description: "Whisper's strongest multilingual option. Better for mixed languages and difficult audio, with a larger download and more processing time than Small. Auto-detect language by default, or pin a language.",
        recommended: false
    )

    static let whisperTinyEnglish = BackendOption(
        backend: "whisper",
        model: "tiny.en",
        label: "Whisper Tiny English",
        sizeLabel: "~153 MB",
        description: "The quickest English-only Whisper option for lightweight notes. Choose it when you always speak English and do not need automatic language detection.",
        recommended: false
    )

    static let whisperSmallEnglish = BackendOption(
        backend: "whisper",
        model: "small.en",
        label: "Whisper Small English",
        sizeLabel: "~250 MB",
        description: "A balanced English-only Whisper option for everyday dictation. It handles accents and background noise better than Tiny when you do not need other languages.",
        recommended: false
    )

    static let whisperMediumEnglish = BackendOption(
        backend: "whisper",
        model: "medium.en",
        label: "Whisper Medium English",
        sizeLabel: "~1.5 GB",
        description: "A larger English-only Whisper option for difficult accents and noisier recordings. It favors accuracy over download size and speed.",
        recommended: false
    )

    static let nemotron35Multilingual = BackendOption(
        backend: "nemotron35",
        model: "FluidInference/Nemotron-3.5-ASR-Streaming-Multilingual-0.6b-CoreML",
        label: "Nemotron 3.5 Multilingual",
        sizeLabel: "~665 MB",
        description: "Live text appears as you speak in 32 supported locales, including Hindi, Chinese, and Japanese, with language auto-detection and punctuation. It works for hold-to-talk, hands-free dictation, and meetings, but it only appends words—it does not go back to correct earlier text.",
        recommended: false
    )

    static let tinyASR = BackendOption(
        backend: "tinyasr",
        model: "tinyasr",
        label: "TinyASR",
        sizeLabel: "~35–44 MB",
        description: "Fast, ultra-compact on-device INT4 speech recognition across 75 languages in 38 regional packs, with automatic language detection, punctuation, and live previews.",
        recommended: false
    )

    static let medASR = BackendOption(
        backend: "medasr", model: MedASRModel.id,
        label: "MedASR", sizeLabel: "~212 MB",
        description: "English medical dictation from Google, running locally.",
        recommended: false
    )

    static let cohereTranscribe = CohereTranscribeModel.standard.option
    static let cohereTranscribeNano = CohereTranscribeModel.nano.option
    static let cohereFamily: [BackendOption] = [.cohereTranscribe, .cohereTranscribeNano]

    static let bodhanCore = BackendOption(
        backend: "bodhan", model: BodhanModel.core.rawValue,
        label: BodhanModel.core.name, sizeLabel: "~2.46 GB",
        description: "Indian-language speech in its native script. English words within Hindi or Tamil are written in that script too. Detects the language automatically, or use the language picker.", recommended: false
    )
    static let bodhanFlex = BackendOption(
        backend: "bodhan", model: BodhanModel.flex.rawValue,
        label: BodhanModel.flex.name, sizeLabel: "~2.46 GB",
        description: "For mixed-language dictation: keeps Hindi or Tamil in its own script and English words in Latin letters. Also formats spoken numbers. Try both models to compare accuracy.", recommended: false
    )

    static let bodhanCoreInt8 = BackendOption(
        backend: "bodhan", model: BodhanModel.coreInt8.rawValue,
        label: BodhanModel.coreInt8.name, sizeLabel: "~1.27 GB",
        description: "A smaller download of Core for Indian-language speech in its native script. Detects language automatically. Uses less space; transcription can differ slightly from Pro.", recommended: false
    )
    static let bodhanFlexInt8 = BackendOption(
        backend: "bodhan", model: BodhanModel.flexInt8.rawValue,
        label: BodhanModel.flexInt8.name, sizeLabel: "~1.27 GB",
        description: "A smaller download of Flex for mixed-language dictation and spoken numbers. Keeps English words in Latin letters. Uses less space; transcription can differ slightly from Pro.", recommended: false
    )
    static let bodhanFamily: [BackendOption] = [.bodhanCore, .bodhanCoreInt8, .bodhanFlex, .bodhanFlexInt8]

    static let senseVoiceSmall = BackendOption(
        backend: "sensevoice",
        model: "FluidInference/sensevoice-small-coreml",
        label: "SenseVoice Small",
        sizeLabel: SenseVoiceTranscriber.downloadedModelSizeLabel,
        description: "A compact option for Mandarin, Cantonese, English, Japanese, and Korean, with punctuation included in the result. Quality varies by language and accent, so try it with your own voice before relying on it.",
        recommended: false
    )

    static let gemma4E2BLiteRT = BackendOption(
        backend: "gemma4-litert",
        model: Gemma4LiteRTModel.e2b.repoID,
        label: Gemma4LiteRTModel.e2b.label,
        sizeLabel: Gemma4LiteRTModel.e2b.sizeLabel,
        description: "A research preview, not a dependable dictation model yet. It is large, slow to get ready, requires macOS 15 or later, and may produce an answer instead of a faithful transcript.",
        recommended: false
    )

    static let gemma4E4BLiteRT = BackendOption(
        backend: "gemma4-litert",
        model: Gemma4LiteRTModel.e4b.repoID,
        label: Gemma4LiteRTModel.e4b.label,
        sizeLabel: Gemma4LiteRTModel.e4b.sizeLabel,
        description: "A larger experimental Gemma 4 model for higher-quality local transcription and rewriting. It requires macOS 15 or later and trades additional download size and memory for stronger instruction following.",
        recommended: false
    )

    static func gemma4LiteRT(_ model: Gemma4LiteRTModel) -> BackendOption {
        switch model {
        case .e2b: .gemma4E2BLiteRT
        case .e4b: .gemma4E4BLiteRT
        case .medGemma2:
            BackendOption(backend: "gemma4-litert", model: model.repoID, label: model.label, sizeLabel: model.sizeLabel,
                          description: "On-device cleanup for medical dictation. Review medication names, doses, and negations before using the transcript.", recommended: false)
        case .muesliCleanupV2:
            BackendOption(backend: "gemma4-litert", model: model.repoID,
                          label: model.label, sizeLabel: model.sizeLabel,
                          description: "Fine-tuned from Gemma 4 E2B. More capable cleanup with app and screen context.\n\(PostProcessorOption.englishOnlyNote)", recommended: false)
        }
    }

    static let appleSpeechAnalyzer = BackendOption(
        backend: "apple-speech",
        model: "apple-speech-transcriber",
        label: "Apple Speech",
        sizeLabel: "System managed",
        description: "Apple's private, on-device speech model for macOS 26. It is designed for dictation, meetings, distant speakers, and long recordings, while macOS manages the language assets and updates.",
        recommended: false
    )

    // Default alias
    static let whisper = parakeetMultilingual

    static let parakeetFamily: [BackendOption] = [
        .parakeetUnified, .parakeetMultilingual, .parakeetRedux, .parakeetEnglish,
    ]

    static let whisperFamily: [BackendOption] = [
        .whisperTiny, .whisperTinyEnglish,
        .whisperSmall, .whisperSmallEnglish,
        .whisperMediumEnglish, .whisperLargeTurbo,
    ]

    static let qwen3Asr = BackendOption(
        backend: "qwen",
        model: "FluidInference/qwen3-asr-0.6b-coreml",
        label: "Qwen3 ASR",
        sizeLabel: "~1.3 GB",
        description: "Experimental multilingual transcription across 30 languages and 22 Chinese dialects. Accuracy can vary noticeably for accented English, so try it with your own voice before relying on it. Expect a short 2–3 second wait compared with Parakeet, and about 30 seconds of one-time preparation the first time it runs.",
        recommended: false
    )

    static let muesliProASR = MuesliProASRModel.pro.option
    static let muesliLiteASR = MuesliProASRModel.lite.option
    static let muesliProASRFamily: [BackendOption] = [.muesliProASR, .muesliLiteASR]

    var isMuesliProASR: Bool { backend == MuesliProASRModel.backendID }

    static let nemotronFamily = [FluidCatalogModel.unified.option, FluidCatalogModel.lite.option]
    static let standaloneFluidModels = [FluidCatalogModel.speechPro.option, FluidCatalogModel.barkClean.option]

    static let experimental: [BackendOption] = [
        FluidCatalogModel.canary.option,
        .senseVoiceSmall, .gemma4E2BLiteRT, .gemma4E4BLiteRT, .qwen3Asr,
    ]

    /// Native streaming backends used by low-latency product surfaces.
    /// Meeting-only helpers such as Parakeet Realtime EOU are managed by their
    /// dedicated model store and displayed alongside these options in Models.
    static let streaming: [BackendOption] = [
        .nemotron35Multilingual,
    ]

    static let onboardingRecommended: [BackendOption] = [.parakeetUnified, .cohereTranscribeNano, .muesliLiteASR]
    static let onboardingLarger: [BackendOption] = [.cohereTranscribe, .muesliProASR]
    static let onboardingOther: [BackendOption] = [.parakeetMultilingual, .whisperTiny, .whisperSmall, .nemotron35Multilingual]

    static func catalog(appleSpeechAvailable: Bool) -> Catalog {
        let systemManaged: [BackendOption] = appleSpeechAvailable ? [.appleSpeechAnalyzer] : []
        let muesliPro: [BackendOption] = MuesliProASR.isSupportedHardware ? muesliProASRFamily : []
        let all = systemManaged
            + muesliPro
            + parakeetFamily
            + whisperFamily
            + nemotronFamily
            + standaloneFluidModels
            + [FluidCatalogModel.lfm.option, .phonon25, .tinyASR, .medASR]
            + cohereFamily
            + streaming
            + bodhanFamily
            + experimental
        let onboardingDefault: BackendOption = .parakeetUnified
        let onboarding = onboardingRecommended + onboardingLarger + onboardingOther

        return Catalog(
            systemManaged: systemManaged,
            all: all,
            onboardingDefault: onboardingDefault,
            onboarding: onboarding.filter(all.contains)
        )
    }

    private static let currentCatalog: Catalog = {
        if #available(macOS 26.0, *), AppleSpeechAnalyzerTranscriber.isSupportedOnCurrentSystem {
            return catalog(appleSpeechAvailable: true)
        }
        return catalog(appleSpeechAvailable: false)
    }()

    static let systemManaged = currentCatalog.systemManaged

    /// Models available for download and use.
    static let all = currentCatalog.all

    static let onboardingDefault = currentCatalog.onboardingDefault

    /// Curated first-run choices. Experimental models are excluded by default.
    static let onboarding = currentCatalog.onboarding

    /// Models coming soon — shown greyed out in the Models tab.
    static let comingSoon: [BackendOption] = []

    /// Choices offered by model pickers; retain the full catalog for saved-ID resolution.
    static let discoverableOptions: [BackendOption] = {
        let options = compatibleOptions().filter { $0 != FluidCatalogModel.lfm.option }
        let recommended: [BackendOption] = [.muesliProASR, .cohereTranscribe, .parakeetUnified]
        return recommended.filter(options.contains) + options.filter { !recommended.contains($0) }
    }()

    static func compatibleOptions(
        _ options: [BackendOption] = all,
        currentOSVersion: OperatingSystemVersion = Self.currentOSVersion
    ) -> [BackendOption] {
        options.filter { $0.isCompatible(currentOSVersion: currentOSVersion) }
    }

    /// Cached unsupported models remain deletable, separately from inference choices.
    static func incompatibleDownloadedOptions(
        _ downloadedModelIDs: Set<String>,
        currentOSVersion: OperatingSystemVersion = Self.currentOSVersion
    ) -> [BackendOption] {
        let deletableOptions = all + Gemma4LiteRTModel.allCases.filter(\.isCleanupOnly).map(Self.gemma4LiteRT)
        return deletableOptions.filter {
            downloadedModelIDs.contains($0.model) && ($0 == FluidCatalogModel.lfm.option || !$0.isCompatible(currentOSVersion: currentOSVersion))
        }
    }

    /// Only installed models supported by this Mac are ready for inference.
    static var downloaded: [BackendOption] {
        compatibleOptions().filter { $0.isDownloaded }
    }

    /// Models that can keep up with post-meeting and imported recording transcription.
    static var downloadedMeetingTranscription: [BackendOption] {
        downloaded.filter(\.supportsMeetingTranscription)
    }

    static func resolve(backend: String, model: String) -> BackendOption? {
        if backend == "lfm3-audio-coreml", model == FluidCatalogModel.lfm.rawValue { return FluidCatalogModel.lfm.option }
        // Keep saved pre-rename choices without changing cache locations.
        let model = model.hasPrefix("phequals/") ? "Muesli-HQ/" + model.dropFirst(9) : model
        // Compatibility for saved selections from retired Cohere Transcribe v1.
        if backend == "cohere", model == CohereTranscribeModel.legacyV1ModelID {
            return .cohereTranscribe
        }
        // Compatibility for saved selections from the retired Indic backend.
        if backend == "indicasr" {
            return all.first { $0.backend == "bodhan" && $0.model == model } ?? .bodhanFlex
        }
        return all.first { $0.backend == backend && $0.model == model }
    }

    var isStreamingDictationBackend: Bool {
        Self.streaming.contains(self)
    }

    /// Buffered previews are deliberately opt-in and independent of native streaming.
    var supportsBufferedLiveTranscription: Bool {
        Self.parakeetFamily.contains(self)
            || Self.whisperFamily.contains(self)
            || Self.bodhanFamily.contains(self)
            || Self.cohereFamily.contains(self)
            || self == .phonon25
            || self == .tinyASR
            || self == .medASR
            || self == .senseVoiceSmall
            || self == FluidCatalogModel.unified.option
            || self == FluidCatalogModel.barkClean.option
            || self == FluidCatalogModel.speechPro.option
    }

    var bufferedLiveAnalyticsRoute: AnalyticsValue {
        if Self.parakeetFamily.contains(self) { return .parakeet }
        if Self.whisperFamily.contains(self) { return .whisper }
        if Self.bodhanFamily.contains(self) { return .bodhan }
        if Self.cohereFamily.contains(self) { return .cohere }
        if self == .phonon25 { return .phonon }
        if self == FluidCatalogModel.unified.option { return .nemotron }
        if self == FluidCatalogModel.barkClean.option { return .bark }
        if self == FluidCatalogModel.speechPro.option { return .fluid_speech }
        if self == .tinyASR { return .tinyasr }
        if self == .medASR { return .medasr }
        if self == .senseVoiceSmall { return .sensevoice }
        return .unknown
    }

    var supportsDictation: Bool {
        if backend == "gemma4-litert" { return !Gemma4LiteRTModel.resolved(model).isCleanupOnly }
        return self != FluidCatalogModel.lite.option
    }

    var supportsHostedDictationFallback: Bool {
        supportsDictation && !isStreamingDictationBackend
    }

    static func resolveHostedDictationFallback(
        selected: BackendOption,
        available: [BackendOption]
    ) -> BackendOption? {
        let compatible = available.filter(\.supportsHostedDictationFallback)
        return compatible.contains(selected) ? selected : compatible.first
    }

    var managedDownloadIDs: [String] {
        if backend == "tinyasr" { return [TinyASRBackend.sharedPlan().modelID] }
        if isMuesliProASR { return MuesliProASRModel.downloadIDs(for: self) }
        if backend == CohereTranscribeModel.backendID {
            return [CohereTranscribeModelStore.plan(for: CohereTranscribeModel.resolved(model)).modelID]
        }
        return FluidCatalogModel.downloadIDs(for: self)
    }

    func cancelManagedDownloads(coordinator: ModelDownloadCoordinator = .shared) async {
        for id in managedDownloadIDs {
            await ManagedASRModelDownloader.cancelAndWait(modelID: id, coordinator: coordinator)
        }
    }

    var supportsMeetingTranscription: Bool {
        self == .tinyASR || Self.parakeetFamily.contains(self) || Self.whisperFamily.contains(self)
            || Self.bodhanFamily.contains(self) || Self.cohereFamily.contains(self)
            || Self.muesliProASRFamily.contains(self) || self == .phonon25 || self == .appleSpeechAnalyzer
            || self == .nemotron35Multilingual || self == FluidCatalogModel.unified.option || self == FluidCatalogModel.lite.option
    }

    var isSystemManaged: Bool {
        backend == "apple-speech"
    }

    /// Shared OS requirements for model selection in onboarding and the library.
    /// Native `#available` checks still protect calls into newer system APIs.
    var minimumOSVersion: OperatingSystemVersion {
        if backend == "fluidaudio", ParakeetRuntimePolicy.requiresMacOS15(for: model) {
            return OperatingSystemVersion(majorVersion: 15, minorVersion: 0, patchVersion: 0)
        }
        switch backend {
        case "muesli-pro-asr", "fluid-catalog", "nemotron35", "qwen", "cohere", "bodhan", "gemma4-litert":
            return OperatingSystemVersion(majorVersion: 15, minorVersion: 0, patchVersion: 0)
        case "apple-speech":
            return OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0)
        default:
            return OperatingSystemVersion(majorVersion: 14, minorVersion: 2, patchVersion: 0)
        }
    }

    var requiresAppleSilicon: Bool {
        backend == "cohere" || (backend == "gemma4-litert" && model == Gemma4LiteRTModel.medGemma2.repoID)
    }

    static let currentIsAppleSilicon: Bool = {
        #if arch(arm64)
        return true
        #else
        return false
        #endif
    }()

    func isCompatible(
        currentOSVersion: OperatingSystemVersion = Self.currentOSVersion,
        isAppleSilicon: Bool = Self.currentIsAppleSilicon
    ) -> Bool {
        if requiresAppleSilicon && !isAppleSilicon {
            return false
        }
        let minimum = minimumOSVersion
        return (currentOSVersion.majorVersion, currentOSVersion.minorVersion, currentOSVersion.patchVersion)
            >= (minimum.majorVersion, minimum.minorVersion, minimum.patchVersion)
    }

    /// Applies even to installed models; download state does not establish OS compatibility.
    func incompatibilityReason(
        currentOSVersion: OperatingSystemVersion = Self.currentOSVersion,
        isAppleSilicon: Bool = Self.currentIsAppleSilicon
    ) -> String? {
        if requiresAppleSilicon && !isAppleSilicon {
            return "\(label) requires Apple Silicon."
        }
        guard !isCompatible(currentOSVersion: currentOSVersion, isAppleSilicon: isAppleSilicon) else { return nil }
        let minimum = minimumOSVersion
        let required = minimum.minorVersion == 0 ? "\(minimum.majorVersion)" : Self.label(for: minimum)
        return "\(label) requires macOS \(required) or later (you're on macOS \(Self.label(for: currentOSVersion)))."
    }

    enum SetupPrerequisite {
        case unsupported(String)
        case terms(HealthAIModelLicense)

        var message: String {
            switch self {
            case .unsupported(let reason): return reason
            case .terms(let license): return "Review and accept the terms for \(license.model.rawValue) in Models first."
            }
        }
    }

    func setupPrerequisite(
        currentOSVersion: OperatingSystemVersion = Self.currentOSVersion,
        isAppleSilicon: Bool = Self.currentIsAppleSilicon,
        hasAccepted: (HealthAIModelLicense) -> Bool
    ) -> SetupPrerequisite? {
        if let reason = incompatibilityReason(currentOSVersion: currentOSVersion, isAppleSilicon: isAppleSilicon) {
            return .unsupported(reason)
        }
        let license: HealthAIModelLicense
        if self == .medASR {
            license = .shared
        } else if backend == "gemma4-litert", model == Gemma4LiteRTModel.medGemma2.repoID {
            license = .medGemma
        } else {
            return nil
        }
        return hasAccepted(license) ? nil : .terms(license)
    }

    /// Restore only selectable, supported onboarding models (including after an OS downgrade).
    static func resolvedOnboardingBackend(
        _ preferred: BackendOption,
        currentOSVersion: OperatingSystemVersion = Self.currentOSVersion
    ) -> BackendOption {
        onboarding.contains(preferred) && preferred.isCompatible(currentOSVersion: currentOSVersion)
            ? preferred : onboardingDefault
    }

    /// Resolve once per launch, including the optional `MUESLI_DEBUG_OS_VERSION=14.8`
    /// UI preview. This does not override native API availability checks.
    static let currentOSVersion: OperatingSystemVersion = {
        if let raw = ProcessInfo.processInfo.environment["MUESLI_DEBUG_OS_VERSION"] {
            let parts = raw.split(separator: ".").compactMap { Int($0) }
            if parts.count >= 2 {
                return OperatingSystemVersion(majorVersion: parts[0], minorVersion: parts[1], patchVersion: 0)
            }
        }
        return ProcessInfo.processInfo.operatingSystemVersion
    }()

    private static func label(for version: OperatingSystemVersion) -> String {
        "\(version.majorVersion).\(version.minorVersion)"
    }

    /// Multilingual WhisperKit models expose language selection (auto-detect or pinned code).
    /// English-only `.en` variants do not.
    var supportsWhisperLanguageSelection: Bool {
        backend == "whisper" && !WhisperKitLanguage.isEnglishOnlyModel(model)
    }

    static func resolveDownloaded(
        backend: String,
        model: String,
        fallback: BackendOption?,
        downloadedOptions: [BackendOption],
        currentOSVersion: OperatingSystemVersion = Self.currentOSVersion
    ) -> BackendOption? {
        let downloadedOptions = compatibleOptions(downloadedOptions, currentOSVersion: currentOSVersion)
        if let selected = downloadedOptions.first(where: { $0.backend == backend && $0.model == model }) {
            return selected
        }
        if let fallback,
           downloadedOptions.contains(where: { $0.backend == fallback.backend && $0.model == fallback.model }) {
            return fallback
        }
        return downloadedOptions.first
    }

    /// Repair selections restored from a newer OS, preferring compatible installed models.
    /// File availability alone cannot make an unsupported model usable.
    @discardableResult
    static func normalizeRestoredSelections(
        in config: inout AppConfig,
        downloadedOptions: @autoclosure () -> [BackendOption],
        currentOSVersion: OperatingSystemVersion = Self.currentOSVersion
    ) -> Bool {
        let dictation = resolve(backend: config.sttBackend, model: config.sttModel)
        let meeting = resolve(backend: config.meetingTranscriptionBackend, model: config.meetingTranscriptionModel)
        let unsupportedDictation = dictation?.supportsDictation == false || dictation?.isCompatible(currentOSVersion: currentOSVersion) == false
        let unsupportedMeeting = meeting?.isCompatible(currentOSVersion: currentOSVersion) == false
        guard unsupportedDictation || unsupportedMeeting else { return false }
        let available = compatibleOptions(downloadedOptions(), currentOSVersion: currentOSVersion)
        var changed = false
        if unsupportedDictation {
            let replacement = available.first(where: \.supportsDictation) ?? .whisper
            config.sttBackend = replacement.backend
            config.sttModel = replacement.model
            changed = true
        }
        if unsupportedMeeting {
            let replacement = resolveDownloaded(
                backend: config.meetingTranscriptionBackend,
                model: config.meetingTranscriptionModel,
                fallback: resolve(backend: config.sttBackend, model: config.sttModel),
                downloadedOptions: available.filter(\.supportsMeetingTranscription),
                currentOSVersion: currentOSVersion
            ) ?? .whisper
            config.meetingTranscriptionBackend = replacement.backend
            config.meetingTranscriptionModel = replacement.model
            changed = true
        }
        return changed
    }

    /// Check if this model's files exist on disk.
    static func feedbackCaptureBackend(preferred: BackendOption?, installed: [BackendOption]) -> BackendOption? {
        // Measured families first, then the remaining local catalog in catalog order.
        let ordered = parakeetFamily.filter { $0.backend == "fluidaudio" } + whisperFamily + [appleSpeechAnalyzer] + all
        let candidates = ordered.filter { $0.supportsDictation && installed.contains($0) }
        return resolveDownloaded(backend: preferred?.backend ?? "", model: preferred?.model ?? "",
            fallback: nil, downloadedOptions: candidates)
    }

    var isDownloaded: Bool {
        let fm = FileManager.default
        if let entry = MuesliProASRModel(rawValue: model) { return entry.isAvailableLocally(fileManager: fm) }
        if let entry = FluidCatalogModel(rawValue: model) { return entry.plans.allSatisfy { $0.isAvailableLocally(fileManager: fm) } }
        switch backend {
        case "whisper":
            return WhisperKitTranscriber.isModelDownloaded(model)
        case "fluidaudio":
            let plan = FluidAudioModel.plan(for: model)
            return plan.isAvailableLocally(fileManager: fm)
        case "parakeet-unified":
            return ManagedASRModelPlans.parakeetUnified().isAvailableLocally(fileManager: fm)
        case "qwen":
            return Qwen3AsrModelStore.isModelDownloaded(fileManager: fm)
        case "nemotron35":
            return Nemotron35ModelStore.isModelDownloaded(fileManager: fm)
        case "tinyasr": return TinyASRBackend.hasAnyInstalledPack(fileManager: fm)
        case "medasr":
            return MedASRModel.plan().isAvailableLocally(fileManager: fm)
        case "cohere":
            return CohereTranscribeModelStore.isAvailableLocally(
                model: CohereTranscribeModel.resolved(model),
                fileManager: fm
            )
        case "bodhan":
            return BodhanModel(rawValue: model)?.isDownloaded ?? false
        case "sensevoice":
            return SenseVoiceTranscriber.isModelDownloaded(fileManager: fm)
        case "gemma4-litert":
            return Gemma4LiteRTModelStore.isAvailableLocally(model: Gemma4LiteRTModel.resolved(model))
        case "apple-speech":
            if #available(macOS 26.0, *) {
                return AppleSpeechAnalyzerTranscriber.isSupportedOnCurrentSystem
            }
            return false
        default:
            return false
        }
    }
}

/// Language selection for the Nemotron 3.5 multilingual backend. Maps to the
/// model's `prompt_id` encoder input (from the FluidInference `metadata.json`
/// `prompt_dictionary`). `auto` (101) lets the model detect the language.
package enum Nemotron35Language: String, CaseIterable, Codable, Sendable {
    case auto
    case arabic = "ar"
    case bulgarian = "bg"
    case chinese = "zh"
    case chineseTraditional = "zh-TW"
    case croatian = "hr"
    case czech = "cs"
    case danish = "da"
    case dutch = "nl"
    case english = "en"
    case englishBritish = "en-gb"
    case estonian = "et"
    case finnish = "fi"
    case french = "fr"
    case frenchCanadian = "fr-ca"
    case german = "de"
    case hindi = "hi"
    case hungarian = "hu"
    case italian = "it"
    case japanese = "ja"
    case korean = "ko"
    case norwegianBokmal = "nb"
    case polish = "pl"
    case portuguese = "pt"
    case portugueseBrazil = "pt-br"
    case romanian = "ro"
    case russian = "ru"
    case slovak = "sk"
    case spanish = "es"
    case spanishSpain = "es-es"
    case swedish = "sv"
    case turkish = "tr"
    case ukrainian = "uk"
    case vietnamese = "vi"

    package static let defaultLanguage: Self = .auto

    /// IDs from the multilingual/2240ms checkpoint's metadata.json, limited to NVIDIA's
    /// transcription-ready and broad-coverage locales. Reserved and adaptation-ready
    /// prompts need model changes, not just a picker entry. 101 = auto-detect.
    package var promptId: Int32 {
        switch self {
        case .auto: return 101
        case .arabic: return 7
        case .bulgarian: return 30
        case .chinese, .chineseTraditional: return 4
        case .croatian: return 29
        case .czech: return 22
        case .danish: return 25
        case .dutch: return 16
        case .english: return 0
        case .englishBritish: return 1
        case .estonian: return 60
        case .finnish: return 26
        case .french: return 8
        case .frenchCanadian: return 100
        case .german: return 9
        case .hindi: return 6
        case .hungarian: return 23
        case .italian: return 15
        case .japanese: return 10
        case .korean: return 14
        case .norwegianBokmal: return 103
        case .polish: return 17
        case .portuguese: return 13
        case .portugueseBrazil: return 12
        case .romanian: return 20
        case .russian: return 11
        case .slovak: return 28
        case .spanish: return 3
        case .spanishSpain: return 2
        case .swedish: return 24
        case .turkish: return 18
        case .ukrainian: return 19
        case .vietnamese: return 33
        }
    }

    var label: String {
        switch self {
        case .auto: return "Auto-detect"
        case .arabic: return "Arabic"
        case .bulgarian: return "Bulgarian"
        case .chinese: return "Chinese"
        case .chineseTraditional: return "Chinese (Traditional)"
        case .croatian: return "Croatian"
        case .czech: return "Czech"
        case .danish: return "Danish"
        case .dutch: return "Dutch"
        case .english: return "English"
        case .englishBritish: return "English (UK)"
        case .estonian: return "Estonian"
        case .finnish: return "Finnish"
        case .french: return "French"
        case .frenchCanadian: return "French (Canada)"
        case .german: return "German"
        case .hindi: return "Hindi"
        case .hungarian: return "Hungarian"
        case .italian: return "Italian"
        case .japanese: return "Japanese"
        case .korean: return "Korean"
        case .norwegianBokmal: return "Norwegian Bokmål"
        case .polish: return "Polish"
        case .portuguese: return "Portuguese"
        case .portugueseBrazil: return "Portuguese (Brazil)"
        case .romanian: return "Romanian"
        case .russian: return "Russian"
        case .slovak: return "Slovak"
        case .spanish: return "Spanish"
        case .spanishSpain: return "Spanish (Spain)"
        case .swedish: return "Swedish"
        case .turkish: return "Turkish"
        case .ukrainian: return "Ukrainian"
        case .vietnamese: return "Vietnamese"
        }
    }

    static func resolved(_ rawValue: String?) -> Self {
        if ChineseTranscriptionOutput.isTraditional(rawValue) { return .chineseTraditional }
        guard let rawValue,
              let language = Self(rawValue: rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) else {
            return defaultLanguage
        }
        return language
    }

    static func resolvedCode(_ rawValue: String?) -> String {
        resolved(rawValue).rawValue
    }
}

/// Language selection for the Qwen3 ASR backend.
/// `auto` leaves detection to the model; explicit codes pin the decoding
/// language (the vendored manager maps them to its own prompt languages).
enum Qwen3AsrLanguage: Hashable, Sendable {
    case auto
    case chineseTraditional
    case pinned(MuesliQwen3AsrConfig.Language)

    static let defaultLanguage: Self = .auto

    static var allCases: [Qwen3AsrLanguage] {
        [.auto, .chineseTraditional] + MuesliQwen3AsrConfig.Language.allCases.map(Qwen3AsrLanguage.pinned)
    }

    var label: String {
        switch self {
        case .auto: return "Auto-detect"
        case .chineseTraditional: return "Chinese (Traditional)"
        case .pinned(let language): return language.englishName
        }
    }

    var rawValue: String {
        switch self {
        case .auto: return "auto"
        case .chineseTraditional: return "zh-TW"
        case .pinned(let language): return language.rawValue
        }
    }

    /// ISO code passed to the model, or nil for automatic detection.
    var pinnedCode: String? {
        switch self {
        case .auto: return nil
        case .chineseTraditional: return "zh"
        case .pinned(let language): return language.rawValue
        }
    }

    static func resolved(_ rawValue: String?) -> Self {
        if ChineseTranscriptionOutput.isTraditional(rawValue) { return .chineseTraditional }
        let normalized = rawValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let normalized, !normalized.isEmpty, normalized != "auto" else {
            return defaultLanguage
        }
        if let language = MuesliQwen3AsrConfig.Language(rawValue: normalized) {
            return .pinned(language)
        }
        if let language = MuesliQwen3AsrConfig.Language(from: normalized) {
            return .pinned(language)
        }
        return defaultLanguage
    }

    static func resolvedCode(_ rawValue: String?) -> String {
        resolved(rawValue).rawValue
    }
}

/// Language selection for Parakeet TDT v2/v3.
/// `auto` leaves decoding unfiltered; explicit codes enable FluidAudio's
/// script-level token filter (v3 joint decoder; v2 ignores the hint).
enum ParakeetLanguage: String, CaseIterable, Codable, Sendable {
    case auto = "auto"
    case english = "en"
    case spanish = "es"
    case french = "fr"
    case german = "de"
    case italian = "it"
    case portuguese = "pt"
    case romanian = "ro"
    case dutch = "nl"
    case danish = "da"
    case swedish = "sv"
    case finnish = "fi"
    case hungarian = "hu"
    case estonian = "et"
    case latvian = "lv"
    case lithuanian = "lt"
    case maltese = "mt"
    case polish = "pl"
    case czech = "cs"
    case slovak = "sk"
    case slovenian = "sl"
    case croatian = "hr"
    case bosnian = "bs"
    case russian = "ru"
    case ukrainian = "uk"
    case belarusian = "be"
    case bulgarian = "bg"
    case serbian = "sr"
    case greek = "el"

    static let defaultLanguage: Self = .auto

    var label: String {
        switch self {
        case .auto: return "Auto-detect"
        case .english: return "English"
        case .spanish: return "Spanish"
        case .french: return "French"
        case .german: return "German"
        case .italian: return "Italian"
        case .portuguese: return "Portuguese"
        case .romanian: return "Romanian"
        case .dutch: return "Dutch"
        case .danish: return "Danish"
        case .swedish: return "Swedish"
        case .finnish: return "Finnish"
        case .hungarian: return "Hungarian"
        case .estonian: return "Estonian"
        case .latvian: return "Latvian"
        case .lithuanian: return "Lithuanian"
        case .maltese: return "Maltese"
        case .polish: return "Polish"
        case .czech: return "Czech"
        case .slovak: return "Slovak"
        case .slovenian: return "Slovenian"
        case .croatian: return "Croatian"
        case .bosnian: return "Bosnian"
        case .russian: return "Russian"
        case .ukrainian: return "Ukrainian"
        case .belarusian: return "Belarusian"
        case .bulgarian: return "Bulgarian"
        case .serbian: return "Serbian"
        case .greek: return "Greek"
        }
    }

    /// ISO code passed to FluidAudio's token language filter, or nil for auto.
    var isoCode: String? {
        switch self {
        case .auto: return nil
        default: return rawValue
        }
    }

    static func resolved(_ rawValue: String?) -> Self {
        guard let rawValue,
              let language = Self(rawValue: rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) else {
            return defaultLanguage
        }
        return language
    }

    static func resolvedCode(_ rawValue: String?) -> String {
        resolved(rawValue).rawValue
    }
}

/// Language selection for multilingual WhisperKit models.
/// `auto` enables WhisperKit `detectLanguage`; explicit codes pin decoding language.
enum WhisperKitLanguage: String, CaseIterable, Codable, Sendable {
    case auto
    case afrikaans = "af"
    case albanian = "sq"
    case amharic = "am"
    case arabic = "ar"
    case armenian = "hy"
    case assamese = "as"
    case azerbaijani = "az"
    case bashkir = "ba"
    case basque = "eu"
    case belarusian = "be"
    case bengali = "bn"
    case bosnian = "bs"
    case breton = "br"
    case bulgarian = "bg"
    case burmese = "my"
    case cantonese = "yue"
    case catalan = "ca"
    case chinese = "zh"
    case chineseTraditional = "zh-TW"
    case croatian = "hr"
    case czech = "cs"
    case danish = "da"
    case dutch = "nl"
    case english = "en"
    case estonian = "et"
    case faroese = "fo"
    case finnish = "fi"
    case french = "fr"
    case galician = "gl"
    case georgian = "ka"
    case german = "de"
    case greek = "el"
    case gujarati = "gu"
    case haitianCreole = "ht"
    case hausa = "ha"
    case hawaiian = "haw"
    case hebrew = "he"
    case hindi = "hi"
    case hungarian = "hu"
    case icelandic = "is"
    case indonesian = "id"
    case italian = "it"
    case japanese = "ja"
    case javanese = "jw"
    case kannada = "kn"
    case kazakh = "kk"
    case khmer = "km"
    case korean = "ko"
    case lao = "lo"
    case latin = "la"
    case latvian = "lv"
    case lingala = "ln"
    case lithuanian = "lt"
    case luxembourgish = "lb"
    case macedonian = "mk"
    case malagasy = "mg"
    case malay = "ms"
    case malayalam = "ml"
    case maltese = "mt"
    case maori = "mi"
    case marathi = "mr"
    case mongolian = "mn"
    case nepali = "ne"
    case norwegian = "no"
    case nynorsk = "nn"
    case occitan = "oc"
    case pashto = "ps"
    case persian = "fa"
    case polish = "pl"
    case portuguese = "pt"
    case punjabi = "pa"
    case romanian = "ro"
    case russian = "ru"
    case sanskrit = "sa"
    case serbian = "sr"
    case shona = "sn"
    case sindhi = "sd"
    case sinhala = "si"
    case slovak = "sk"
    case slovenian = "sl"
    case somali = "so"
    case spanish = "es"
    case sundanese = "su"
    case swahili = "sw"
    case swedish = "sv"
    case tagalog = "tl"
    case tajik = "tg"
    case tamil = "ta"
    case tatar = "tt"
    case telugu = "te"
    case thai = "th"
    case tibetan = "bo"
    case turkish = "tr"
    case turkmen = "tk"
    case ukrainian = "uk"
    case urdu = "ur"
    case uzbek = "uz"
    case vietnamese = "vi"
    case welsh = "cy"
    case yiddish = "yi"
    case yoruba = "yo"

    var decoderCode: String { self == .chineseTraditional ? "zh" : rawValue }

    static let defaultLanguage: Self = .auto

    var label: String {
        switch self {
        case .auto: return "Auto-detect"
        case .afrikaans: return "Afrikaans"
        case .albanian: return "Albanian"
        case .amharic: return "Amharic"
        case .arabic: return "Arabic"
        case .armenian: return "Armenian"
        case .assamese: return "Assamese"
        case .azerbaijani: return "Azerbaijani"
        case .bashkir: return "Bashkir"
        case .basque: return "Basque"
        case .belarusian: return "Belarusian"
        case .bengali: return "Bengali"
        case .bosnian: return "Bosnian"
        case .breton: return "Breton"
        case .bulgarian: return "Bulgarian"
        case .burmese: return "Burmese"
        case .cantonese: return "Cantonese"
        case .catalan: return "Catalan"
        case .chinese: return "Chinese"
        case .chineseTraditional: return "Chinese (Traditional)"
        case .croatian: return "Croatian"
        case .czech: return "Czech"
        case .danish: return "Danish"
        case .dutch: return "Dutch"
        case .english: return "English"
        case .estonian: return "Estonian"
        case .faroese: return "Faroese"
        case .finnish: return "Finnish"
        case .french: return "French"
        case .galician: return "Galician"
        case .georgian: return "Georgian"
        case .german: return "German"
        case .greek: return "Greek"
        case .gujarati: return "Gujarati"
        case .haitianCreole: return "Haitian Creole"
        case .hausa: return "Hausa"
        case .hawaiian: return "Hawaiian"
        case .hebrew: return "Hebrew"
        case .hindi: return "Hindi"
        case .hungarian: return "Hungarian"
        case .icelandic: return "Icelandic"
        case .indonesian: return "Indonesian"
        case .italian: return "Italian"
        case .japanese: return "Japanese"
        case .javanese: return "Javanese"
        case .kannada: return "Kannada"
        case .kazakh: return "Kazakh"
        case .khmer: return "Khmer"
        case .korean: return "Korean"
        case .lao: return "Lao"
        case .latin: return "Latin"
        case .latvian: return "Latvian"
        case .lingala: return "Lingala"
        case .lithuanian: return "Lithuanian"
        case .luxembourgish: return "Luxembourgish"
        case .macedonian: return "Macedonian"
        case .malagasy: return "Malagasy"
        case .malay: return "Malay"
        case .malayalam: return "Malayalam"
        case .maltese: return "Maltese"
        case .maori: return "Maori"
        case .marathi: return "Marathi"
        case .mongolian: return "Mongolian"
        case .nepali: return "Nepali"
        case .norwegian: return "Norwegian"
        case .nynorsk: return "Norwegian Nynorsk"
        case .occitan: return "Occitan"
        case .pashto: return "Pashto"
        case .persian: return "Persian"
        case .polish: return "Polish"
        case .portuguese: return "Portuguese"
        case .punjabi: return "Punjabi"
        case .romanian: return "Romanian"
        case .russian: return "Russian"
        case .sanskrit: return "Sanskrit"
        case .serbian: return "Serbian"
        case .shona: return "Shona"
        case .sindhi: return "Sindhi"
        case .sinhala: return "Sinhala"
        case .slovak: return "Slovak"
        case .slovenian: return "Slovenian"
        case .somali: return "Somali"
        case .spanish: return "Spanish"
        case .sundanese: return "Sundanese"
        case .swahili: return "Swahili"
        case .swedish: return "Swedish"
        case .tagalog: return "Tagalog"
        case .tajik: return "Tajik"
        case .tamil: return "Tamil"
        case .tatar: return "Tatar"
        case .telugu: return "Telugu"
        case .thai: return "Thai"
        case .tibetan: return "Tibetan"
        case .turkish: return "Turkish"
        case .turkmen: return "Turkmen"
        case .ukrainian: return "Ukrainian"
        case .urdu: return "Urdu"
        case .uzbek: return "Uzbek"
        case .vietnamese: return "Vietnamese"
        case .welsh: return "Welsh"
        case .yiddish: return "Yiddish"
        case .yoruba: return "Yoruba"
        }
    }

    static func resolved(_ rawValue: String?) -> Self {
        if ChineseTranscriptionOutput.isTraditional(rawValue) { return .chineseTraditional }
        guard let rawValue,
              let language = Self(rawValue: rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) else {
            return defaultLanguage
        }
        return language
    }

    static func resolvedCode(_ rawValue: String?) -> String {
        resolved(rawValue).rawValue
    }

    /// English-only WhisperKit checkpoints (e.g. `tiny.en`) have no multilingual language tokens.
    static func isEnglishOnlyModel(_ modelName: String) -> Bool {
        modelName.hasSuffix(".en")
    }

    /// Cantonese's token was added in large-v3; older multilingual models have 99 languages.
    func isSupported(by modelName: String) -> Bool {
        if Self.isEnglishOnlyModel(modelName) { return self == .auto }
        return self != .cantonese || modelName.contains("large-v3")
    }

    static func choices(for modelName: String) -> [Self] {
        allCases.filter { $0.isSupported(by: modelName) }
    }

    /// Preference to apply for a loaded WhisperKit model.
    /// Returns `nil` for English-only variants so callers use default `DecodingOptions`.
    static func preferenceForLoadedModel(
        _ preference: WhisperKitLanguage,
        modelName: String
    ) -> WhisperKitLanguage? {
        guard !isEnglishOnlyModel(modelName) else { return nil }
        // Missing Cantonese tokens must not silently fall back to English in WhisperKit.
        return preference.isSupported(by: modelName) ? preference : .auto
    }
}

enum MeetingLiveCaptionBackend: String, CaseIterable, Codable, Sendable {
    case parakeetRealtimeEOU = "parakeet_realtime_eou"
    case appleSpeech = "apple-speech"
    case nemotron35 = "nemotron35"
    case selectedModelBuffered = "selected_model_buffered"

    static let defaultBackend: Self = .parakeetRealtimeEOU

    var label: String {
        switch self {
        case .parakeetRealtimeEOU: return MeetingLiveCaptionModelStore.label
        case .appleSpeech: return BackendOption.appleSpeechAnalyzer.label
        case .nemotron35: return BackendOption.nemotron35Multilingual.label
        case .selectedModelBuffered: return "Use meeting model"
        }
    }

    var settingsLabel: String {
        switch self {
        case .parakeetRealtimeEOU: return "\(label) (live preview only)"
        case .appleSpeech: return "\(label) (live + final)"
        case .nemotron35: return "\(label) (live + final)"
        case .selectedModelBuffered: return label
        }
    }

    var finalTranscriptBackend: BackendOption? {
        switch self {
        case .appleSpeech: return .appleSpeechAnalyzer
        case .nemotron35: return .nemotron35Multilingual
        case .parakeetRealtimeEOU, .selectedModelBuffered: return nil
        }
    }

    var producesFinalTranscript: Bool { finalTranscriptBackend != nil }

    var isDownloaded: Bool {
        switch self {
        case .parakeetRealtimeEOU: return MeetingLiveCaptionModelStore.isDownloaded()
        // This adapter has no model of its own. Callers also validate the selected model.
        case .selectedModelBuffered: return true
        case .appleSpeech:
            if #available(macOS 26.0, *) {
                return AppleSpeechAnalyzerTranscriber.isSupportedOnCurrentSystem
            }
            return false
        case .nemotron35:
            guard #available(macOS 15, *) else { return false }
            return BackendOption.nemotron35Multilingual.isDownloaded
        }
    }

    static func resolved(_ rawValue: String?) -> Self {
        guard let rawValue, let backend = Self(rawValue: rawValue) else {
            return defaultBackend
        }
        return backend
    }
}

struct SummaryModelPreset {
    let id: String
    let label: String
    var contextWindowTokens: Int? = nil
    var maximumInputTokens: Int? = nil

    // Verified model metadata; see docs/meeting-chat-architecture.md.
    static let openAIModels: [SummaryModelPreset] = [
        SummaryModelPreset(id: OpenAIAPISettings.defaultTextModel, label: "GPT-6.2 Sol (default)", contextWindowTokens: 1_050_000, maximumInputTokens: 922_000),
        SummaryModelPreset(id: "gpt-6.3-astra", label: "GPT-6.3 Astra", contextWindowTokens: 1_050_000, maximumInputTokens: 922_000),
        SummaryModelPreset(id: "gpt-6.2-astra", label: "GPT-6.2 Astra", contextWindowTokens: 1_050_000, maximumInputTokens: 922_000),
        SummaryModelPreset(id: "gpt-6.1-terra", label: "GPT-6.1 Terra", contextWindowTokens: 1_050_000, maximumInputTokens: 922_000),
        SummaryModelPreset(id: "gpt-6.1-sol", label: "GPT-6.1 Sol", contextWindowTokens: 1_050_000, maximumInputTokens: 922_000),
        SummaryModelPreset(id: "gpt-6-astra", label: "GPT-6 Astra", contextWindowTokens: 1_050_000, maximumInputTokens: 922_000),
        SummaryModelPreset(id: "gpt-6-sol", label: "GPT-6 Sol", contextWindowTokens: 1_050_000, maximumInputTokens: 922_000),
        SummaryModelPreset(id: "gpt-6-luna", label: "GPT-6 Luna", contextWindowTokens: 1_050_000, maximumInputTokens: 922_000),
        SummaryModelPreset(id: "chat-latest", label: "Chat Latest (Instant)"),
    ]

    static let chatGPTModels: [SummaryModelPreset] = [
        SummaryModelPreset(id: OpenAIAPISettings.defaultTextModel, label: "GPT-6.2 Sol (default)", contextWindowTokens: 500_000),
        SummaryModelPreset(id: "gpt-6.3-astra", label: "GPT-6.3 Astra", contextWindowTokens: 272_000),
        SummaryModelPreset(id: "gpt-6.2-astra", label: "GPT-6.2 Astra", contextWindowTokens: 272_000),
        SummaryModelPreset(id: "gpt-6.1-terra", label: "GPT-6.1 Terra", contextWindowTokens: 500_000),
        SummaryModelPreset(id: "gpt-6.1-sol", label: "GPT-6.1 Sol", contextWindowTokens: 500_000),
        SummaryModelPreset(id: "gpt-6-astra", label: "GPT-6 Astra"),
        SummaryModelPreset(id: "gpt-6-sol", label: "GPT-6 Sol"),
        SummaryModelPreset(id: "gpt-6-luna", label: "GPT-6 Luna"),
    ]

    static let anthropicModels: [SummaryModelPreset] = [
        SummaryModelPreset(id: "claude-sonnet-5-5", label: "Claude Sonnet 5.5 (default)", contextWindowTokens: 1000000),
        SummaryModelPreset(id: "claude-opus-5-5", label: "Claude Opus 5.5", contextWindowTokens: 1000000),
        SummaryModelPreset(id: "claude-fable-5-1", label: "Claude Fable 5.1", contextWindowTokens: 1000000),
        SummaryModelPreset(id: "claude-haiku-4-5-20251001", label: "Claude Haiku 4.5", contextWindowTokens: 200000),
    ]

    static let geminiModels: [SummaryModelPreset] = [
        SummaryModelPreset(id: GeminiAPISettings.defaultTextModel, label: "Gemini Helium (default)", contextWindowTokens: 1_048_576),
        SummaryModelPreset(id: "gemini-4-hydrogen", label: "Gemini 4 Hydrogen", contextWindowTokens: 1_048_576),
        SummaryModelPreset(id: "gemini-4-neon", label: "Gemini 4 Neon", contextWindowTokens: 1_048_576),
        SummaryModelPreset(id: "gemini-4-carbon", label: "Gemini 4 Carbon", contextWindowTokens: 1_048_576),
        SummaryModelPreset(id: "gemini-3.5-flash-lite", label: "Gemini 3.5 Flash-Lite", contextWindowTokens: 1_048_576),
    ]

    static let claudeCodeModels: [SummaryModelPreset] = [
        SummaryModelPreset(id: "sonnet", label: "Claude Sonnet"),
        SummaryModelPreset(id: "opus", label: "Claude Opus"),
        SummaryModelPreset(id: "haiku", label: "Claude Haiku"),
    ]

    static let chatGPTTranscriptCleanupModels: [SummaryModelPreset] = [
        SummaryModelPreset(id: "gpt-6-luna", label: "GPT-6 Luna (default)"),
        SummaryModelPreset(id: OpenAIAPISettings.defaultTextModel, label: "GPT-6.2 Sol"),
        SummaryModelPreset(id: "gpt-6.3-astra", label: "GPT-6.3 Astra"),
        SummaryModelPreset(id: "gpt-6.2-astra", label: "GPT-6.2 Astra"),
        SummaryModelPreset(id: "gpt-6.1-terra", label: "GPT-6.1 Terra"),
        SummaryModelPreset(id: "gpt-6.1-sol", label: "GPT-6.1 Sol"),
        SummaryModelPreset(id: "gpt-6-astra", label: "GPT-6 Astra"),
        SummaryModelPreset(id: "gpt-6-sol", label: "GPT-6 Sol"),
    ]

    private static let unsupportedChatGPTModelIDs: Set<String> = [
        "chat-latest",
        "gpt-5.4-nano",
    ]

    static let computerUsePlannerModels = chatGPTModels

    static let openRouterModels: [SummaryModelPreset] = [
        SummaryModelPreset(id: "openrouter/free", label: "OpenRouter Free (default)"),
        SummaryModelPreset(id: "stepfun/step-3.5-flash:free", label: "Step 3.5 Flash (256k ctx)"),
        SummaryModelPreset(id: "nvidia/nemotron-3-super-120b-a12b:free", label: "Nemotron 3 Super 120B (262k ctx)"),
        SummaryModelPreset(id: "nvidia/nemotron-3-nano-30b-a3b:free", label: "Nemotron 3 Nano 30B (256k ctx)"),
        SummaryModelPreset(id: "arcee-ai/trinity-large-preview:free", label: "Trinity Large (131k ctx)"),
    ]

    static func menuPresets(_ presets: [SummaryModelPreset], currentModel: String) -> [SummaryModelPreset] {
        let trimmedModel = currentModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModel.isEmpty else { return presets }
        guard !presets.contains(where: { $0.id == trimmedModel }) else { return presets }
        return presets + [SummaryModelPreset(id: trimmedModel, label: "Custom: \(trimmedModel)")]
    }

    static func supportedChatGPTModel(_ model: String) -> String {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        return unsupportedChatGPTModelIDs.contains(trimmed) ? "" : trimmed
    }

    static func migratedFromGPT55(_ model: String) -> String {
        model.trimmingCharacters(in: .whitespacesAndNewlines) == "gpt-5.5"
            ? "gpt-5.6-sol"
            : model
    }
}

struct OpenRouterModelCatalog: Decodable {
    let data: [OpenRouterModel]
}

enum OpenRouterModelSelection {
    static func persistedModelID(for selectedID: String) -> String {
        selectedID.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func presetsIncludingConfiguredModel(
        _ presets: [SummaryModelPreset],
        configuredModel: String
    ) -> [SummaryModelPreset] {
        let model = persistedModelID(for: configuredModel)
        guard !model.isEmpty, !presets.contains(where: { $0.id == model }) else {
            return presets
        }
        return presets + [SummaryModelPreset(id: model, label: "Custom: \(model)")]
    }
}

struct OpenRouterModel: Decodable {
    let id: String
    let name: String
    let contextLength: Int?
    let pricing: Pricing
    let architecture: Architecture?

    struct Pricing: Decodable {
        let prompt: String?
        let completion: String?
        let request: String?

        var isFreeForTextGeneration: Bool {
            isExplicitZero(prompt)
                && isExplicitZero(completion)
                && isZeroOrMissing(request)
        }

        private func isExplicitZero(_ value: String?) -> Bool {
            guard let value else { return false }
            return Decimal(string: value, locale: Locale(identifier: "en_US_POSIX")) == 0
        }

        private func isZeroOrMissing(_ value: String?) -> Bool {
            guard let value else { return true }
            return Decimal(string: value, locale: Locale(identifier: "en_US_POSIX")) == 0
        }
    }

    struct Architecture: Decodable {
        let outputModalities: [String]?

        enum CodingKeys: String, CodingKey {
            case outputModalities = "output_modalities"
        }
    }

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case contextLength = "context_length"
        case pricing
        case architecture
    }
}

extension OpenRouterModel {
    var producesOnlyText: Bool {
        guard let outputModalities = architecture?.outputModalities else {
            return false
        }
        return outputModalities == ["text"]
    }

    var producesTranscription: Bool {
        architecture?.outputModalities?.contains("transcription") == true
    }

    var summaryPresetLabel: String {
        if let contextLength, contextLength > 0 {
            return "\(name) (\(Self.formatContextLength(contextLength)) ctx)"
        }
        return name
    }

    var transcriptionPresetLabel: String { name }

    private static func formatContextLength(_ value: Int) -> String {
        if value >= 1000 {
            return "\(value / 1000)k"
        }
        return "\(value)"
    }
}

enum OpenRouterModelCatalogFilter {
    private static let minimumSummaryContextLength = 100_000

    static func freeTextSummaryPresets(from models: [OpenRouterModel]) -> [SummaryModelPreset] {
        models
            .filter { model in
                model.producesOnlyText
                    && model.pricing.isFreeForTextGeneration
                    && (model.contextLength ?? 0) >= minimumSummaryContextLength
            }
            .sorted {
                if $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedSame {
                    return $0.id < $1.id
                }
                return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
            .map { SummaryModelPreset(id: $0.id, label: $0.summaryPresetLabel, contextWindowTokens: $0.contextLength) }
    }

    static func transcriptionPresets(from models: [OpenRouterModel]) -> [SummaryModelPreset] {
        models
            .filter(\.producesTranscription)
            .sorted {
                if $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedSame {
                    return $0.id < $1.id
                }
                return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
            .map { SummaryModelPreset(id: $0.id, label: $0.transcriptionPresetLabel) }
    }
}

extension MeetingSummaryBackendOption {
    var modelKeyPath: WritableKeyPath<AppConfig, String> {
        switch self {
        case .chatGPT: return \.chatGPTModel
        case .openAI: return \.openAIModel
        case .anthropic: return \.anthropicModel
        case .gemini: return \.geminiModel
        case .openRouter: return \.openRouterModel
        case .ollama: return \.ollamaModel
        case .lmStudio: return \.lmStudioModel
        case .gemmaMLX: return \.gemmaChatModel
        case .claudeCode: return \.claudeCodeModel
        default: return \.customLLMModel
        }
    }

    /// Copies the settings for one request without persisting a new default.
    func summaryConfiguration(from config: AppConfig, model: String) -> AppConfig {
        var snapshot = config
        snapshot.meetingSummaryBackend = backend
        snapshot[keyPath: modelKeyPath] = model
        return snapshot
    }

    static func resolvedFallback(_ rawValue: String?, excluding primary: Self) -> Self? {
        let normalized = (rawValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty,
              let option = all.first(where: { $0.backend == normalized }),
              option != primary else {
            return nil
        }
        return option
    }

    func summaryModels(config: AppConfig, openRouterModels: [SummaryModelPreset]) -> [SummaryModelPreset] {
        let presets: [SummaryModelPreset]
        switch self {
        case .chatGPT: presets = SummaryModelPreset.chatGPTModels
        case .openAI: presets = SummaryModelPreset.openAIModels
        case .anthropic: presets = SummaryModelPreset.anthropicModels
        case .gemini: presets = SummaryModelPreset.geminiModels
        case .gemmaMLX: presets = Gemma4LiteRTModel.generalPurpose.map { SummaryModelPreset(id: $0.nativeChatModelID, label: $0.label, contextWindowTokens: 131_072) }
        case .claudeCode: presets = SummaryModelPreset.claudeCodeModels
        case .openRouter:
            presets = [SummaryModelPreset.openRouterModels[0]]
                + openRouterModels.filter { $0.id != "openrouter/free" }
        case .ollama: presets = [SummaryModelPreset(id: "qwen3.5", label: "qwen3.5 (default)")]
        default: presets = []
        }
        return SummaryModelPreset.menuPresets(presets, currentModel: config[keyPath: modelKeyPath])
    }
}

struct MeetingSummaryBackendOption: Equatable {
    let backend: String
    let label: String

    static let openAI = MeetingSummaryBackendOption(
        backend: "openai",
        label: "OpenAI"
    )

    static let anthropic = MeetingSummaryBackendOption(
        backend: "anthropic",
        label: "Anthropic"
    )

    static let gemini = MeetingSummaryBackendOption(
        backend: "gemini",
        label: "Gemini"
    )

    static let openRouter = MeetingSummaryBackendOption(
        backend: "openrouter",
        label: "OpenRouter"
    )

    static let chatGPT = MeetingSummaryBackendOption(
        backend: "chatgpt",
        label: "ChatGPT"
    )

    static let ollama = MeetingSummaryBackendOption(
        backend: "ollama",
        label: "Ollama"
    )

    static let lmStudio = MeetingSummaryBackendOption(
        backend: "lmstudio",
        label: "LM Studio"
    )

    static let claudeCode = MeetingSummaryBackendOption(
        backend: "claude_code",
        label: "Claude Code"
    )

    static let customLLM = MeetingSummaryBackendOption(
        backend: "custom_llm",
        label: "Custom LLM"
    )

    static let gemmaMLX = MeetingSummaryBackendOption(backend: "gemma_mlx", label: "Gemma 4 (on-device)")

    static let all: [MeetingSummaryBackendOption] = [.gemmaMLX, .chatGPT, .openAI, .anthropic, .gemini, .claudeCode, .openRouter, .ollama, .lmStudio, .customLLM]

    static func selectable(config: AppConfig, selected: MeetingSummaryBackendOption? = nil, claudeCodeAvailable: Bool? = nil) -> [MeetingSummaryBackendOption] {
        guard !(claudeCodeAvailable ?? (ClaudeCodeSummarizer.executableURL(configuredPath: config.claudeCodeExecutablePath) != nil)),
              selected != .claudeCode else { return all }
        return all.filter { $0 != .claudeCode }
    }

    static func resolved(_ backend: String?) -> MeetingSummaryBackendOption {
        guard let backend, let option = all.first(where: { $0.backend == backend }) else {
            return .chatGPT
        }
        return option
    }
}

enum CustomLLMFormat: String, Codable, CaseIterable {
    case openAI = "openai"
    case anthropic = "anthropic"

    var label: String {
        switch self {
        case .openAI:
            return "OpenAI-compatible"
        case .anthropic:
            return "Anthropic Messages"
        }
    }
}

struct PostProcessorOption: Identifiable, Equatable {
    enum InputFormat: Hashable {
        /// The existing Muesli/Qwen cleanup prompt, which users may customize.
        case configurable
        /// S1-mini is trained on a fixed prompt and control-line contract.
        case s1Mini
        case muesliTrainedV12LFM
        case muesliTrainedV12Qwen
        case muesliTrainedV12Qwen08

        var isTrainedV12: Bool { self == .muesliTrainedV12LFM || self == .muesliTrainedV12Qwen || self == .muesliTrainedV12Qwen08 }
    }

    let id: String
    let label: String
    let sizeLabel: String
    let description: String
    let downloadURL: URL
    let filename: String
    let inputFormat: InputFormat
    let isDownloadable: Bool

    init(
        id: String,
        label: String,
        sizeLabel: String,
        description: String,
        downloadURL: URL,
        filename: String,
        inputFormat: InputFormat = .configurable,
        isDownloadable: Bool = true
    ) {
        self.id = id
        self.label = label
        self.sizeLabel = sizeLabel
        self.description = description
        self.downloadURL = downloadURL
        self.filename = filename
        self.inputFormat = inputFormat
        self.isDownloadable = isDownloadable
    }

    var cacheDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/muesli/models/postproc-\(id)", isDirectory: true)
    }

    var modelURL: URL {
        cacheDirectory.appendingPathComponent(filename)
    }

    var isDownloaded: Bool {
        cleanupSlot == nil ? FileManager.default.fileExists(atPath: modelURL.path) : installedRelease != nil
    }

    /// Muesli-published models update independently of the app; see `CleanupModelCatalog`.
    var cleanupSlot: CleanupModelSlot? { CleanupModelSlot.slot(id: id) }

    /// The complete, identified build in `cacheDirectory`. Reads a small marker file.
    var installedRelease: CleanupModelRelease? {
        cleanupSlot.flatMap { CleanupModelInstallation.installedRelease(for: $0, in: cacheDirectory) }
    }

    var logoResourceName: String {
        if self == .qwen35_0_8b { return "qwen-logo" }
        return inputFormat == .s1Mini ? "superwhisper-logo" : "muesli_app_icon"
    }

    /// Quill needs a general instruction-following model. Models fine-tuned for
    /// transcript cleanup can emit their training schema (including JSON)
    /// instead of following an arbitrary rewrite instruction.
    var supportsQuil: Bool {
        self == .qwen35_0_8b
    }

    var quilLabel: String {
        self == .qwen35_0_8b ? "Qwen 3.5 0.8B (General)" : label
    }

    /// S1-mini normalizes English transcripts only. Bodhan can emit an
    /// Indic-language transcript, so do not offer or run S1-mini for it.
    func isCompatible(with transcriptionBackend: BackendOption) -> Bool {
        inputFormat != .s1Mini || transcriptionBackend.backend != "bodhan"
    }

    /// Retired artifact metadata for migration and cache identification only.
    /// Saved selections now resolve to the current Cleanup Lite model.
    static let legacyV2 = PostProcessorOption(
        id: "qwen3-postproc-v2",
        label: "muesli Cleanup Lite (Legacy)",
        sizeLabel: "~390 MB",
        description: "Fine-tuned from Qwen3. An earlier lightweight model for filler words, corrections, and spoken lists.",
        downloadURL: URL(string: "https://huggingface.co/Muesli-HQ/qwen3-postproc-v2/resolve/main/qwen3-postproc-v2-q4_k_m.gguf")!,
        filename: "qwen3-postproc-v2-q4_k_m.gguf",
        isDownloadable: false
    )

    // Vanilla Qwen3.5-0.8B. Stable for basic cleanup; does not reliably convert spoken list cues.
    static let qwen35_0_8b = PostProcessorOption(
        id: "qwen35-0.8b",
        label: "Qwen Basic Cleanup",
        sizeLabel: "~533 MB",
        description: "A general-purpose option for typos and filler words. It may miss “scratch that” edits and spoken list formatting.",
        downloadURL: URL(string: "https://huggingface.co/unsloth/Qwen3.5-0.8B-GGUF/resolve/main/Qwen3.5-0.8B-Q4_K_M.gguf")!,
        filename: "Qwen3.5-0.8B-Q4_K_M.gguf"
    )

    // Fine-tuned Qwen3.5-0.8B v3 trained on Muesli dictation correction data.
    static let finetunedV3 = PostProcessorOption(
        id: "qwen35-postproc-v3",
        label: "muesli Cleanup Lite",
        sizeLabel: "~505 MB",
        description: "Fine-tuned from Qwen3.5-0.8B. Small and fast for everyday cleanup, with lighter correction and context capabilities than Pro.",
        downloadURL: URL(string: "https://huggingface.co/Muesli-HQ/qwen35-postproc-v3-gguf/resolve/main/qwen35-postproc-v3-Q4_K_M.gguf")!,
        filename: "qwen35-postproc-v3-Q4_K_M.gguf", isDownloadable: false
    )

    static let finetunedV4 = PostProcessorOption(
        id: "qwen35-postproc-v4",
        label: "muesli Cleanup Lite",
        sizeLabel: CleanupModelRelease.qwen08V16.artifact.downloadSizeLabel,
        description: "Fine-tuned from Qwen3.5-0.8B with extended training. Small and fast for everyday cleanup, with improved app and screen context.\n\(englishOnlyNote)",
        downloadURL: CleanupModelRelease.qwen08V16.artifact.files[0].remoteURL,
        filename: CleanupModelRelease.qwen08V16.artifact.modelFilename,
        inputFormat: .muesliTrainedV12Qwen08
    )

    static let s1Mini = PostProcessorOption(
        id: "superwhisper-s1-mini",
        label: "S1-mini by Superwhisper",
        sizeLabel: "~462 MB",
        description: "English-only speech-to-text normalization with reliable filler removal, corrections, punctuation, capitalization, and written numbers, dates, times, currency, and email addresses.",
        downloadURL: URL(string: "https://huggingface.co/superwhisper/s1-mini-GGUF/resolve/main/s1-mini-q4_k_m.gguf")!,
        filename: "s1-mini-q4_k_m.gguf",
        inputFormat: .s1Mini
    )

    static let lfmV12 = PostProcessorOption(
        id: "lfm25-cleanup-v12", label: "muesli Pro Cleanup — LFM", sizeLabel: CleanupModelRelease.lfm3.artifact.downloadSizeLabel,
        description: "Formats dictated emails, lists and numbers using app and screen context. LFM Open License v1.0.\n\(englishOnlyNote)",
        downloadURL: CleanupModelRelease.lfm3.artifact.files[0].remoteURL,
        filename: CleanupModelRelease.lfm3.artifact.modelFilename, inputFormat: .muesliTrainedV12LFM)
    static let qwenV12 = PostProcessorOption(
        id: "qwen35-2b-cleanup-v12", label: "muesli Pro Cleanup — Qwen 3.5", sizeLabel: CleanupModelRelease.qwen2BV16.artifact.downloadSizeLabel,
        description: "Fine-tuned from Qwen3.5-2B. More capable cleanup with app and screen context.\n\(englishOnlyNote)",
        downloadURL: CleanupModelRelease.qwen2BV16.artifact.files[0].remoteURL,
        filename: CleanupModelRelease.qwen2BV16.artifact.modelFilename, inputFormat: .muesliTrainedV12Qwen)
    static let all: [PostProcessorOption] = [.finetunedV4, .lfmV12, .qwenV12, .s1Mini, .qwen35_0_8b]

    static let defaultOption: PostProcessorOption = .finetunedV4
    static let defaultQuilOption: PostProcessorOption = .qwen35_0_8b

    /// Last line of each muesli cleanup model's card, worded like the language line on
    /// English-only dictation cards: they are fine-tuned on English only (#463).
    static let englishOnlyNote = "Languages: English"

    /// Intro under the Cleanup heading in Models. Plain Gemma 4 is listed there
    /// only on macOS 15 or later, so the pointer to it depends on that.
    static func cleanupSectionIntro(listsGeneralGemma: Bool) -> String {
        let intro = "Optional pass after transcription that removes filler words, follows spoken corrections, formats lists, and fixes obvious dictation errors. The muesli cleanup models are trained on English."
        return listsGeneralGemma ? intro + " For other languages, try Gemma 4 E2B or E4B under Legacy and other models." : intro
    }

    // Retired Lite artifacts are retained only as internal migration metadata.
    private static let knownOptions: [PostProcessorOption] = all

    static var downloaded: [PostProcessorOption] {
        knownOptions.filter(\.isDownloaded)
    }

    static var downloadedIDs: Set<String> {
        Set(downloaded.map(\.id))
    }

    static func resolve(id: String) -> PostProcessorOption {
        knownOptions.first { $0.id == id } ?? defaultOption
    }

    static func firstDownloaded(excluding excludedID: String? = nil) -> PostProcessorOption? {
        firstDownloaded(excluding: excludedID, downloadedIDs: downloadedIDs)
    }

    static func firstDownloaded(excluding excludedID: String? = nil, downloadedIDs: Set<String>) -> PostProcessorOption? {
        knownOptions.first { option in
            option.id != excludedID && downloadedIDs.contains(option.id)
        }
    }

    static func resolveDownloaded(id: String) -> PostProcessorOption? {
        resolveDownloaded(id: id, downloadedIDs: downloadedIDs)
    }

    static func resolveDownloaded(id: String, downloadedIDs: Set<String>) -> PostProcessorOption? {
        let resolved = resolve(id: id)
        if downloadedIDs.contains(resolved.id) { return resolved }
        return firstDownloaded(downloadedIDs: downloadedIDs)
    }

    static func runtimeOption(id: String) -> PostProcessorOption? {
        runtimeOption(
            id: id,
            downloadedIDs: downloadedIDs,
            hasDevOverride: Qwen3PostProcessorConfig.devOverrideURL() != nil
        )
    }

    static func runtimeOption(id: String, downloadedIDs: Set<String>, hasDevOverride: Bool) -> PostProcessorOption? {
        let configured = resolve(id: id)
        if downloadedIDs.contains(configured.id) || hasDevOverride { return configured }
        return firstDownloaded(downloadedIDs: downloadedIDs)
    }

    static let defaultSystemPrompt = """
    Clean up speech-to-text transcription. Only make changes when there is a clear error. If the text is already correct, output it exactly as-is.

    The user input may include an <APP-CONTEXT> section with focused app, document, URL, selected text, or OCR screen text. Use it only to resolve obvious transcription errors, names, acronyms, and formatting intent. Never copy app context into the output unless the user dictated it.

    You may: fix obvious misspellings, remove filler words (um, uh, like), apply 'scratch that' deletions, and format numbered or bullet lists when dictated.

    Do not: paraphrase, reword, add words, remove meaningful words, change the meaning in any way, wrap the output in markdown, code fences, tags, labels, or commentary, or repeat the output more than once. Preserve the speaker's original phrasing.
    """

    /// S1-mini was trained on this exact system prompt and rejects prompt customization.
    static let s1MiniSystemPrompt = "You are a text normalizer for speech-to-text transcripts. The input begins with a control line specifying the styling, structure, and context settings; clean the transcript to match those settings and output only the cleaned text."

    func effectiveSystemPrompt(configuredSystemPrompt: String) -> String {
        switch inputFormat {
        case .configurable:
            configuredSystemPrompt
        case .s1Mini:
            Self.s1MiniSystemPrompt
        case .muesliTrainedV12LFM, .muesliTrainedV12Qwen, .muesliTrainedV12Qwen08:
            MuesliCleanupV2Prompt.systemPrompt
        }
    }
}

struct TranscriptCleanupPromptPreset: Identifiable, Equatable {
    let id: String
    let name: String
    let prompt: String
    let isCustom: Bool
}

struct CustomTranscriptCleanupPrompt: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    var prompt: String

    init(id: String = UUID().uuidString, name: String, prompt: String) {
        self.id = id
        self.name = name
        self.prompt = prompt
    }
}

enum TranscriptCleanupPrompts {
    static let defaultID = "default"

    static let builtIns: [TranscriptCleanupPromptPreset] = [
        TranscriptCleanupPromptPreset(
            id: defaultID,
            name: "Default Cleanup",
            prompt: PostProcessorOption.defaultSystemPrompt,
            isCustom: false
        ),
    ]

    static func presets(custom: [CustomTranscriptCleanupPrompt]) -> [TranscriptCleanupPromptPreset] {
        builtIns + custom.map {
            TranscriptCleanupPromptPreset(id: $0.id, name: $0.name, prompt: $0.prompt, isCustom: true)
        }
    }

    static func resolve(id: String, custom: [CustomTranscriptCleanupPrompt]) -> TranscriptCleanupPromptPreset {
        presets(custom: custom).first { $0.id == id } ?? builtIns[0]
    }

    static func isBuiltInDefaultPrompt(_ systemPrompt: String) -> Bool {
        systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
            == PostProcessorOption.defaultSystemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct DictionarySuggestion: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    var observed: String
    var replacement: String
    var appContext: String
    var occurrenceCount: Int = 1
    var createdAt: String = DictionarySuggestion.timestamp()
    var lastSeenAt: String = DictionarySuggestion.timestamp()

    enum CodingKeys: String, CodingKey {
        case id
        case observed
        case replacement
        case appContext = "app_context"
        case occurrenceCount = "occurrence_count"
        case createdAt = "created_at"
        case lastSeenAt = "last_seen_at"
    }

    init(
        id: UUID = UUID(),
        observed: String,
        replacement: String,
        appContext: String = "",
        occurrenceCount: Int = 1,
        createdAt: String = DictionarySuggestion.timestamp(),
        lastSeenAt: String = DictionarySuggestion.timestamp()
    ) {
        self.id = id
        self.observed = observed
        self.replacement = replacement
        self.appContext = appContext
        self.occurrenceCount = max(occurrenceCount, 1)
        self.createdAt = createdAt
        self.lastSeenAt = lastSeenAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(UUID.self, forKey: .id)) ?? UUID()
        observed = try c.decode(String.self, forKey: .observed)
        replacement = try c.decode(String.self, forKey: .replacement)
        appContext = (try? c.decode(String.self, forKey: .appContext)) ?? ""
        occurrenceCount = max((try? c.decode(Int.self, forKey: .occurrenceCount)) ?? 1, 1)
        createdAt = (try? c.decode(String.self, forKey: .createdAt)) ?? DictionarySuggestion.timestamp()
        lastSeenAt = (try? c.decode(String.self, forKey: .lastSeenAt)) ?? DictionarySuggestion.timestamp()
    }

    var key: String {
        Self.key(observed: observed, replacement: replacement)
    }

    // Dismissals already on disk use the original case-insensitive key.
    var dismissalKey: String { "\(Self.normalize(observed))->\(Self.normalize(replacement))" }

    func conflictsWithPreferredWord(in entries: [CustomWord]) -> Bool {
        let trigger = Self.normalize(observed)
        return entries.contains { $0.kind == .vocabulary && Self.normalize($0.targetWord) == trigger }
    }

    func isCovered(by entries: [CustomWord]) -> Bool {
        let target = CustomWordDictionaryCodec.vocabularyKey(replacement)
        let trigger = Self.normalize(observed)
        return entries.contains { entry in
            CustomWordDictionaryCodec.vocabularyKey(entry.targetWord) == target
                && (Self.normalize(entry.word) == trigger || entry.aliases.contains { Self.normalize($0) == trigger })
        }
    }

    var appDisplayName: String {
        let name = appContext
            .split(separator: "|", omittingEmptySubsequences: false)
            .first
            .map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? appContext : name
    }

    static func key(observed: String, replacement: String) -> String {
        let target = replacement.trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(normalize(observed))->\(CustomWordDictionaryCodec.vocabularyKey(target))"
    }

    static func timestamp() -> String {
        iso8601Lock.lock()
        defer { iso8601Lock.unlock() }
        return iso8601.string(from: Date())
    }

    private static let iso8601 = ISO8601DateFormatter()
    private static let iso8601Lock = NSLock()

    private static func normalize(_ value: String) -> String {
        value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .lowercased()
    }
}

/// Inspect the old on-disk shape before the dictionary codec groups spelling pairs.
private struct StoredDictionaryEntry: Decodable {
    let entry: CustomWord
    let hasKind: Bool

    private enum CodingKeys: String, CodingKey { case kind }

    init(from decoder: Decoder) throws {
        entry = try CustomWord(from: decoder)
        hasKind = try decoder.container(keyedBy: CodingKeys.self).contains(.kind)
    }
}

struct ShortcutUpgradeSuggestion: Codable, Equatable, Hashable {
    let wordID: UUID
    let trigger: String
    let expansion: String
    let createdFromPair: Bool

    fileprivate static func candidates(from stored: [StoredDictionaryEntry], words: [CustomWord]) -> [Self] {
        let preferredWords = words.filter { $0.kind == .vocabulary }
        let bySpelling = Dictionary(preferredWords.map { (CustomWordDictionaryCodec.vocabularyKey($0.targetWord), $0) },
                                    uniquingKeysWith: { first, _ in first })
        let explicitWords = Set(stored.compactMap { row -> UUID? in
            let entry = row.entry
            return row.hasKind || entry.word.caseInsensitiveCompare(entry.targetWord) == .orderedSame ? entry.id : nil
        })
        var seen = Set<Self>()
        return stored.compactMap { row in
            guard !row.hasKind, let replacement = row.entry.replacement else { return nil }
            let expansion = replacement
            let trigger = row.entry.word.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trigger.isEmpty, trigger.caseInsensitiveCompare(expansion) != .orderedSame,
                  CustomWordDictionaryCodec.isShortcutReviewCandidate(expansion),
                  let word = bySpelling[CustomWordDictionaryCodec.vocabularyKey(expansion)],
                  let alias = word.aliases.first(where: { $0.caseInsensitiveCompare(trigger) == .orderedSame }) else { return nil }
            let suggestion = Self(wordID: word.id, trigger: alias, expansion: word.targetWord,
                                  createdFromPair: !explicitWords.contains(word.id))
            return seen.insert(suggestion).inserted ? suggestion : nil
        }
    }
}

extension AppConfig {
    mutating func pruneShortcutUpgradeSuggestions() {
        guard !shortcutUpgradeSuggestions.isEmpty else { return }
        let byID = Dictionary(customWords.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let shortcutTriggers = Set(customWords.filter { $0.kind == .shortcut }
            .flatMap { [$0.word] + $0.aliases }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        shortcutUpgradeSuggestions.removeAll { suggestion in
            guard let word = byID[suggestion.wordID], word.kind == .vocabulary,
                  word.targetWord == suggestion.expansion, word.aliases.contains(suggestion.trigger) else { return true }
            return shortcutTriggers.contains(suggestion.trigger.lowercased())
        }
    }

    mutating func resolveShortcutUpgradeSuggestion(_ suggestion: ShortcutUpgradeSuggestion, addShortcut: Bool) {
        pruneShortcutUpgradeSuggestions()
        guard shortcutUpgradeSuggestions.contains(suggestion) else { return }
        shortcutUpgradeSuggestions.removeAll { $0 == suggestion }
        guard addShortcut, let index = customWords.firstIndex(where: { $0.id == suggestion.wordID }) else { return }
        // Keep one shortcut per trigger, matched the way sync matches duplicates. If one
        // already exists, leave the word untouched so its spelling is not lost.
        let key = SettingsSyncContract.vocabularyMergeKey(kind: .shortcut, word: suggestion.trigger)
        guard !customWords.contains(where: { SettingsSyncContract.vocabularyMergeKey(kind: $0.kind, word: $0.word) == key }) else { return }
        customWords[index].aliases.removeAll { $0 == suggestion.trigger }
        if suggestion.createdFromPair && customWords[index].aliases.isEmpty {
            customWords.remove(at: index)
        }
        customWords.append(CustomWord(word: suggestion.trigger, replacement: suggestion.expansion, kind: .shortcut))
        pruneShortcutUpgradeSuggestions()
    }
}

extension AppConfig {
    mutating func pruneConflictingVocabularySuggestions() {
        let words = customWords
        dictionarySuggestions.removeAll { $0.conflictsWithPreferredWord(in: words) }
    }

    mutating func acceptVocabularySuggestion(_ suggestion: DictionarySuggestion) {
        let key = suggestion.key
        dictionarySuggestions.removeAll { $0.key == key }
        guard !suggestion.conflictsWithPreferredWord(in: customWords) else { return }

        // An accepted spelling owns this alias. Other aliases and explicit shortcuts keep their bindings.
        let target = CustomWordDictionaryCodec.vocabularyKey(suggestion.replacement)
        for index in customWords.indices where customWords[index].kind == .vocabulary
            && CustomWordDictionaryCodec.vocabularyKey(customWords[index].targetWord) != target {
            customWords[index].aliases.removeAll { $0.caseInsensitiveCompare(suggestion.observed) == .orderedSame }
        }
        if !suggestion.isCovered(by: customWords) {
            saveVocabularyWord(suggestion.replacement, aliases: [suggestion.observed])
        }
        dismissedDictionarySuggestionKeys.removeAll { $0 == suggestion.dismissalKey }
    }

    mutating func moveShortcutToWords(id: UUID) {
        guard let index = customWords.firstIndex(where: { $0.id == id && $0.kind == .shortcut }),
              !customWords[index].targetWord.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let shortcut = customWords.remove(at: index)
        saveVocabularyWord(shortcut.targetWord, aliases: [shortcut.word] + shortcut.aliases,
                           id: shortcut.id, threshold: shortcut.matchingThreshold,
                           importSource: shortcut.importSource)
    }

    private mutating func saveVocabularyWord(_ spelling: String, aliases: [String], id: UUID = UUID(), threshold: Double = 0.85, importSource: String? = nil) {
        let key = CustomWordDictionaryCodec.vocabularyKey(spelling)
        let index = customWords.firstIndex {
            $0.kind == .vocabulary && CustomWordDictionaryCodec.vocabularyKey($0.targetWord) == key
        } ?? customWords.endIndex
        if index == customWords.endIndex {
            customWords.append(CustomWord(id: id, word: spelling, matchingThreshold: threshold, importSource: importSource))
        }
        customWords[index].addAliases(aliases)
    }
}

enum IndicatorHoverStyle: String, Codable, CaseIterable {
    case classic = "classic"
    case shortcutPill = "shortcut_pill"

    var label: String {
        switch self {
        case .classic: return "Classic"
        case .shortcutPill: return "Shortcut pill"
        }
    }
}

enum IndicatorAnchor: String, Codable, CaseIterable {
    case notch = "notch"
    case topLeading = "top_leading"
    case topCenter = "top_center"
    case topTrailing = "top_trailing"
    case midLeading = "mid_leading"
    case midTrailing = "mid_trailing"
    case bottomLeading = "bottom_leading"
    case bottomCenter = "bottom_center"
    case bottomTrailing = "bottom_trailing"
    case custom = "custom"

    var label: String {
        switch self {
        case .notch: return "Notch"
        case .topLeading: return "Top Left"
        case .topCenter: return "Top Center"
        case .topTrailing: return "Top Right"
        case .midLeading: return "Middle Left"
        case .midTrailing: return "Middle Right"
        case .bottomLeading: return "Bottom Left"
        case .bottomCenter: return "Bottom Center"
        case .bottomTrailing: return "Bottom Right"
        case .custom: return "Custom"
        }
    }
}

struct HotkeyConfig: Codable, Equatable {
    var keyCode: UInt16 = 61
    var label: String = "Right Option"

    // Key combination support (e.g. Cmd+Shift+R).
    // When set, the hotkey fires on keyDown with these modifiers held.
    // When nil, the hotkey is a single modifier key (existing behavior).
    var combinationModifiers: UInt? = nil
    var combinationKeyCode: UInt16? = nil

    var isCombination: Bool {
        combinationModifiers != nil && combinationKeyCode != nil
    }

    var displayLabel: String {
        if isCombination { return label }
        return Self.symbolLabel(for: keyCode) ?? label
    }

    static func label(for keyCode: UInt16) -> String? {
        switch keyCode {
        case 55: return "Left Cmd"
        case 54: return "Right Cmd"
        case 63: return "Fn"
        case 59: return "Left Ctrl"
        case 62: return "Right Ctrl"
        case 58: return "Left Option"
        case 61: return "Right Option"
        case 56: return "Left Shift"
        case 60: return "Right Shift"
        default: return nil
        }
    }

    static func symbolLabel(for keyCode: UInt16) -> String? {
        switch keyCode {
        case 55: return "Left ⌘"
        case 54: return "Right ⌘"
        case 63: return "fn"
        case 59: return "Left ⌃"
        case 62: return "Right ⌃"
        case 58: return "Left ⌥"
        case 61: return "Right ⌥"
        case 56: return "Left ⇧"
        case 60: return "Right ⇧"
        default: return nil
        }
    }

    static func letterLabel(for keyCode: UInt16) -> String? {
        let letters: [UInt16: String] = [
            0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X",
            8: "C", 9: "V", 11: "B", 12: "Q", 13: "W", 14: "E", 15: "R",
            16: "Y", 17: "T", 31: "O", 32: "U", 34: "I", 35: "P", 37: "L",
            38: "J", 40: "K", 45: "N", 46: "M",
        ]
        return letters[keyCode]
    }

    static let digitAndFunctionKeyLabels: [UInt16: String] = [
        18: "1", 19: "2", 20: "3", 21: "4", 23: "5", 22: "6", 26: "7", 28: "8", 25: "9", 29: "0",
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8",
        101: "F9", 109: "F10", 103: "F11", 111: "F12", 105: "F13", 107: "F14", 113: "F15",
        106: "F16", 64: "F17", 79: "F18", 80: "F19", 90: "F20",
    ]

    /// US-layout labels for keys that can anchor a combination: letters, digits,
    /// Space, punctuation, arrows, and function keys. Modifiers, Escape, and
    /// editing keys such as Return, Tab, and Delete are not shortcut keys.
    static func keyLabel(for keyCode: UInt16) -> String? {
        if let letter = letterLabel(for: keyCode) { return letter }
        if let label = digitAndFunctionKeyLabels[keyCode] { return label }
        let keys: [UInt16: String] = [
            49: "Space",
            24: "=", 27: "-", 33: "[", 30: "]", 42: "\\", 41: ";", 39: "'", 43: ",", 47: ".", 44: "/", 50: "`",
            123: "←", 124: "→", 125: "↓", 126: "↑",
        ]
        return keys[keyCode]
    }

    static func combinationLabel(modifiers: NSEvent.ModifierFlags, keyCode: UInt16) -> String {
        let modifiers = supportedCombinationModifiers(from: modifiers)
        var parts: [String] = []
        if modifiers.contains(.command) { parts.append("⌘") }
        if modifiers.contains(.control) { parts.append("⌃") }
        if modifiers.contains(.option) { parts.append("⌥") }
        if modifiers.contains(.shift) { parts.append("⇧") }
        parts.append(keyLabel(for: keyCode) ?? "?")
        return parts.joined()
    }

    static func combination(modifiers: NSEvent.ModifierFlags, keyCode: UInt16) -> HotkeyConfig {
        let supportedModifiers = supportedCombinationModifiers(from: modifiers)
        let lbl = combinationLabel(modifiers: supportedModifiers, keyCode: keyCode)
        return HotkeyConfig(
            keyCode: UInt16.max,
            label: lbl,
            combinationModifiers: UInt(supportedModifiers.rawValue),
            combinationKeyCode: keyCode
        )
    }

    static func supportedCombinationModifiers(from modifiers: NSEvent.ModifierFlags) -> NSEvent.ModifierFlags {
        modifiers.intersection([.command, .control, .option, .shift])
    }

    var resolvedCombinationModifiers: NSEvent.ModifierFlags? {
        guard let raw = combinationModifiers else { return nil }
        return Self.supportedCombinationModifiers(from: NSEvent.ModifierFlags(rawValue: raw))
    }

    /// Dictation, Computer Use, and Quill accept one bare modifier, or a chord of a supported key with any
    /// modifiers except Shift alone, which would capture ordinary typing. Command
    /// alone is limited to keys that never type a letter: Automatic paste sends
    /// Command plus whichever key types "v" in the current layout.
    var isValidVoiceShortcut: Bool {
        guard combinationModifiers != nil || combinationKeyCode != nil else {
            return Self.label(for: keyCode) != nil
        }
        guard let modifiers = resolvedCombinationModifiers,
              let combinationKeyCode,
              Self.keyLabel(for: combinationKeyCode) != nil else { return false }
        if modifiers == .command {
            return Self.digitAndFunctionKeyLabels[combinationKeyCode] != nil
                || combinationKeyCode == 49 || (123...126).contains(combinationKeyCode)
        }
        return !modifiers.subtracting(.shift).isEmpty
    }

    /// F13-F20 are absent from most keyboards and commonly emitted by dedicated
    /// hardware or remappers, so a lone press is safe for press-to-toggle.
    static let standaloneDictationKeyCodes: Set<UInt16> = [105, 107, 113, 106, 64, 79, 80, 90]

    var isStandaloneDictationKey: Bool {
        guard combinationModifiers == 0, let combinationKeyCode else { return false }
        return Self.standaloneDictationKeyCodes.contains(combinationKeyCode)
    }

    var isValidDictationShortcut: Bool { isValidVoiceShortcut || isStandaloneDictationKey }

    static let `default` = HotkeyConfig()
    static let quilDefault = HotkeyConfig(keyCode: 63, label: "Fn")
    /// The reserved nonphysical key code with no combination represents an unassigned shortcut.
    static let unassigned = HotkeyConfig(keyCode: .max, label: "None")
    static let computerUseDefault = HotkeyConfig(keyCode: 54, label: "Right Cmd")
    static let feedbackCaptureDefault = HotkeyConfig.combination(modifiers: [.option, .shift], keyCode: 1)
    static let meetingRecordingDefault = HotkeyConfig(
        keyCode: UInt16.max,
        label: "⌘⇧R",
        combinationModifiers: UInt(NSEvent.ModifierFlags([.command, .shift]).rawValue),
        combinationKeyCode: 15
    )

}

enum OnboardingCapability: String, Codable, CaseIterable, Hashable {
    case voiceNotes = "voice_notes"
    case dictation
    case meetings
    case timeTurner = "time_turner"
}

struct OnboardingUseCase: RawRepresentable, Codable, Hashable {
    let capabilities: Set<OnboardingCapability>

    static let allCapabilities = Set(OnboardingCapability.allCases)
    static let voiceNotes = Self(capabilities: [.voiceNotes])
    static let dictation = Self(capabilities: [.dictation])
    static let meetings = Self(capabilities: [.meetings])
    static let timeTurner = Self(capabilities: [.timeTurner])
    static let voiceNotesAndDictation = Self(capabilities: [.voiceNotes, .dictation])
    static let voiceNotesAndMeetings = Self(capabilities: [.voiceNotes, .meetings])
    static let dictationAndMeetings = Self(capabilities: [.dictation, .meetings])
    static let everything = Self(capabilities: allCapabilities)

    private init(capabilities: Set<OnboardingCapability>) {
        self.capabilities = capabilities.isEmpty ? [.dictation] : capabilities
    }

    // Earlier builds wrote "everything" for the three original audio workflows.
    // Preserve that choice on resume, including the permissions it authorized.
    var rawValue: String {
        if capabilities == [.voiceNotes, .dictation, .meetings] { return "everything" }
        return OnboardingCapability.allCases.filter(capabilities.contains).map(\.rawValue).joined(separator: "_and_")
    }

    init?(rawValue: String) {
        if rawValue == "everything" {
            self.init(capabilities: [.voiceNotes, .dictation, .meetings])
            return
        }
        let parts = rawValue.components(separatedBy: "_and_")
        let capabilities = Set(parts.compactMap(OnboardingCapability.init(rawValue:)))
        guard capabilities.count == parts.count else { return nil }
        self.init(capabilities: capabilities)
    }

    var includesTimeTurner: Bool { capabilities.contains(.timeTurner) }

    var includesDictation: Bool {
        capabilities.contains(.dictation)
    }

    var includesVoiceNotes: Bool {
        capabilities.contains(.voiceNotes)
    }

    var includesPushToTalk: Bool {
        includesVoiceNotes || includesDictation
    }

    var includesMeetings: Bool {
        capabilities.contains(.meetings)
    }

    var canSwitchToVoiceNotesOnly: Bool {
        includesDictation && !includesVoiceNotes && !includesTimeTurner
    }

    func toggling(_ capability: OnboardingCapability) -> OnboardingUseCase {
        var updated = capabilities
        if updated.contains(capability) {
            guard updated.count > 1 else { return self }
            updated.remove(capability)
        } else {
            updated.insert(capability)
        }
        return Self.from(capabilities: updated)
    }

    var replacingDictationWithVoiceNotes: OnboardingUseCase {
        var updated = capabilities
        updated.remove(.dictation)
        updated.insert(.voiceNotes)
        return Self.from(capabilities: updated)
    }

    static func from(capabilities: Set<OnboardingCapability>) -> OnboardingUseCase {
        Self(capabilities: capabilities)
    }

    static func resolved(_ rawValue: String?) -> OnboardingUseCase {
        guard let rawValue, let useCase = OnboardingUseCase(rawValue: rawValue) else {
            return .dictation
        }
        return useCase
    }
}

extension AppConfig {
    /// Remembers (or, with nil, clears) the folder picked for an upcoming meeting, and drops
    /// choices for meetings that started more than a week ago. `currentStartTimes` maps occurrence
    /// keys to the start the calendar reports now, so a postponed event keeps its choice.
    mutating func planFolder(_ folderID: Int64?, for occurrenceKey: String, startTime: Date, currentStartTimes: [String: Date] = [:], now: Date = Date()) {
        for (key, start) in currentStartTimes where plannedCalendarFolders[key] != nil {
            plannedCalendarFolders[key]?.startTime = start
        }
        plannedCalendarFolders = plannedCalendarFolders.filter { $0.value.startTime > now.addingTimeInterval(-7 * 86_400) }
        plannedCalendarFolders[occurrenceKey] = folderID.map { PlannedCalendarFolder(folderID: $0, startTime: startTime) }
    }

    /// The remembered folder, or nil when none was picked or the folder no longer exists.
    func plannedFolderID(for occurrenceKey: String, existingFolderIDs: Set<Int64>) -> Int64? {
        guard let id = plannedCalendarFolders[occurrenceKey]?.folderID, existingFolderIDs.contains(id) else { return nil }
        return id
    }
}

struct PlannedCalendarFolder: Codable, Equatable {
    var folderID: Int64
    var startTime: Date
}

/// One unreadable planned-folder record drops only itself, not every other choice.
private struct LossyPlannedCalendarFolder: Decodable {
    let value: PlannedCalendarFolder?
    init(from decoder: Decoder) throws { value = try? PlannedCalendarFolder(from: decoder) }
}

enum AppAppearanceMode: String, CaseIterable {
    case light, system, dark, ultraDark = "ultra_dark"

    static let quickChoices: [Self] = [.light, .system, .dark]

    var label: String {
        switch self {
        case .light: "Light"
        case .system: "Follow System"
        case .dark: "Dark"
        case .ultraDark: "Ultra Dark"
        }
    }

    var symbol: String {
        switch self {
        case .light: "sun.max"
        case .system: "desktopcomputer"
        case .dark: "moon"
        case .ultraDark: "moon.fill"
        }
    }

    var appearanceName: NSAppearance.Name? {
        switch self {
        case .light: .aqua
        case .system: nil
        case .dark: .darkAqua
        case .ultraDark: .darkAqua
        }
    }
}

/// How much AutoType suggests at once.
enum AutoTypeSuggestionLength: String, Codable, CaseIterable {
    case word, phrase, sentence

    var label: String {
        switch self {
        case .word: "One word"
        case .phrase: "Short phrase"
        case .sentence: "Up to a sentence"
        }
    }

    var maxWords: Int {
        switch self {
        case .word: 1
        case .phrase: 3
        case .sentence: 6
        }
    }
}

/// How sure the model must be before AutoType shows anything.
enum AutoTypeFrequency: String, Codable, CaseIterable {
    case fewer, balanced, more

    var label: String {
        switch self {
        case .fewer: "Fewer, more accurate"
        case .balanced: "Balanced"
        case .more: "More often"
        }
    }
}

/// How long a pause inside a word before AutoType completes it.
enum AutoTypeWordPause: String, Codable, CaseIterable {
    case fast, normal, relaxed

    var label: String {
        switch self {
        case .fast: "Short (0.3 s)"
        case .normal: "Normal (0.5 s)"
        case .relaxed: "Long (0.8 s)"
        }
    }

    var seconds: Double {
        switch self {
        case .fast: 0.3
        case .normal: 0.5
        case .relaxed: 0.8
        }
    }
}

private enum LegacyAutoStopCodingKey: String, CodingKey {
    case zoomMeetingAutoStopEnabled = "zoom_meeting_auto_stop_enabled"
}

struct AppConfig: Codable, Equatable {

    var hasDefaultShortcuts: Bool {
        dictationHotkey == .default
            && dictationCombinationActivation == .pushToTalk
            && computerUseHotkey == .computerUseDefault
            && !enableComputerUseHotkey
            && quilHotkey == .quilDefault
            && !enableQuilMode
            && feedbackCaptureHotkey == .feedbackCaptureDefault
            && !enableFeedbackCapture
            && meetingRecordingHotkey == .meetingRecordingDefault
            && !enableMeetingRecordingHotkey
            && hotkeyTriggerThresholdMS == HotkeyTriggerTiming.defaultThresholdMilliseconds
            && computerUseHotkeyTriggerThresholdMS == HotkeyTriggerTiming.defaultThresholdMilliseconds
            && quilHotkeyTriggerThresholdMS == HotkeyTriggerTiming.defaultThresholdMilliseconds
            && meetingRecordingHotkeyTriggerThresholdMS == HotkeyTriggerTiming.defaultMeetingThresholdMilliseconds
    }

    var dictationHotkey: HotkeyConfig = .default
    var enablePushToTalk: Bool = true
    var quilHotkey: HotkeyConfig = .quilDefault
    var enableQuilMode: Bool = false
    var computerUseHotkey: HotkeyConfig = .computerUseDefault
    var enableComputerUseHotkey: Bool = false
    var meetingRecordingHotkey: HotkeyConfig = .meetingRecordingDefault
    var enableMeetingRecordingHotkey: Bool = false
    var feedbackCaptureHotkey: HotkeyConfig = .feedbackCaptureDefault
    var enableFeedbackCapture: Bool = false
    var feedbackCaptureDrawModifier: FeedbackCaptureDrawModifier = .shift
    var computerUseHotkeyDefaultDisabledMigrationApplied: Bool = true
    var enableComputerUsePlanner: Bool = true
    var computerUsePlannerModel: String = ""
    var computerUseReasoningEffort: ReasoningEffort?
    var computerUseTimeoutSeconds: Int = 120
    var sttBackend: String = BackendOption.parakeetUnified.backend
    var sttModel: String = BackendOption.parakeetUnified.model
    var dictationProvider: String = DictationProvider.defaultProvider.rawValue
    var openaiDictationModel: String = OpenAITranscriptionClient.defaultModel
    var geminiDictationModel: String = GeminiTranscriptionClient.defaultModel
    var openRouterDictationModel: String = ""
    var dictationInputDeviceUID: String? = nil
    var meetingInputDeviceUID: String? = nil
    var cohereLanguage: String = CohereTranscribeLanguage.defaultLanguage.rawValue
    var tinyASRPack: String = TinyASRPackCatalog.defaultPackID
    var tinyASRLanguage: String = TinyASRPackCatalog.autoLanguageCode
    var bodhanOutputMode: String = BodhanOutputMode.mixed.rawValue
    var bodhanLanguage: String = BodhanLanguage.defaultLanguage.rawValue
    var nemotron35Language: String = Nemotron35Language.defaultLanguage.rawValue
    var whisperLanguage: String = WhisperKitLanguage.defaultLanguage.rawValue
    var qwen3AsrLanguage: String = Qwen3AsrLanguage.defaultLanguage.rawValue
    var canaryPair: String = "en-en"
    var parakeetLanguage: String = ParakeetLanguage.defaultLanguage.rawValue
    var appleSpeechLanguage: String = AppleSpeechLanguageOption.systemIdentifier
    var meetingTranscriptionBackend: String = BackendOption.whisper.backend
    var meetingTranscriptionModel: String = BackendOption.whisper.model
    var meetingSummaryBackend: String = MeetingSummaryBackendOption.chatGPT.backend
    var meetingSummaryFallbackBackend: String = ""
    var defaultMeetingTemplateID: String = MeetingTemplates.autoID
    var whisperModel: String = BackendOption.whisper.model
    var idleTimeout: Double = 120
    var autoRecordMeetings: Bool = false
    var upcomingMeetingsHourCount: Int?
    var upcomingMeetingsWindow: UpcomingMeetingsWindow {
        .resolve(dayCount: upcomingMeetingsDayCount, hourCount: upcomingMeetingsHourCount)
    }
    var upcomingMeetingsDayCount: Int = UpcomingMeetingsWindow.defaultDayCount
    var showScheduledMeetingNotifications: Bool = true
    var scheduledMeetingNotificationLeadTime: ScheduledMeetingNotificationLeadTime = .atStart
    var meetingJoinDefaultAction: MeetingJoinDefaultAction = .fallback
    var showMeetingDetectionNotification: Bool = true
    /// Deferred until the user selects Meetings during onboarding or later opens the
    /// Meetings surface (or starts/enables a meeting feature). `nil` defaults to `true`
    /// so existing configurations without this key keep prior behavior.
    var meetingMonitoringActivated: Bool? = nil
    var isMeetingMonitoringActivated: Bool {
        meetingMonitoringActivated ?? true
    }
    var meetingAutoStopEnabled: Bool = false
    var mutedMeetingDetectionAppBundleIDs: [String] = []
    var meetingRecordingSavePolicy: MeetingRecordingSavePolicy = .never
    var meetingRecordingFileFormat: String = MeetingRecordingFileFormat.m4a.rawValue
    /// Splits microphone audio into "Local speaker N" labels for in-person meetings.
    var diarizeMicrophoneAudio: Bool = false
    var waveformCacheOrphanCleanupMigrationApplied: Bool = false
    var darkMode: Bool = true
    var followSystemAppearance: Bool = false
    var ultraDarkAppearance: Bool = false
    // Retain dark_mode for older configurations; following the system is opt-in.
    var appearanceMode: AppAppearanceMode {
        get { followSystemAppearance ? .system : (ultraDarkAppearance ? .ultraDark : (darkMode ? .dark : .light)) }
        set {
            followSystemAppearance = newValue == .system
            ultraDarkAppearance = newValue == .ultraDark
            if newValue != .system { darkMode = newValue == .dark || newValue == .ultraDark }
        }
    }
    var enableDoubleTapDictation: Bool = true
    var enableBufferedLiveDictation: Bool = false
    /// Only applies when the dictation shortcut is a key combination.
    var dictationCombinationActivation: HotkeyMonitor.CombinationActivation = .pushToTalk
    var isDictationCombinationToggle: Bool {
        dictationHotkey.isCombination && dictationHotkey.isValidDictationShortcut
            && dictationCombinationActivation == .toggle
    }

    var dictationStartPrompt: String {
        "\(isDictationCombinationToggle ? "Press" : "Hold") \(dictationHotkey.label) to dictate"
    }
    var pasteShortcut: PasteShortcut = .automatic
    var hotkeyTriggerThresholdMS: Int = HotkeyTriggerTiming.defaultThresholdMilliseconds
    var quilHotkeyTriggerThresholdMS: Int = HotkeyTriggerTiming.defaultThresholdMilliseconds
    var computerUseHotkeyTriggerThresholdMS: Int = HotkeyTriggerTiming.defaultThresholdMilliseconds
    var meetingRecordingHotkeyTriggerThresholdMS: Int = HotkeyTriggerTiming.defaultMeetingThresholdMilliseconds
    var launchAtLogin: Bool = false
    var openDashboardOnLaunch: Bool = true
    var showFloatingIndicator: Bool = true
    var showHotkeyOnFloatingIndicator: Bool = false
    var indicatorHoverStyle: IndicatorHoverStyle = .classic
    var indicatorAnchor: IndicatorAnchor = .midTrailing
    var savedFloatingIndicatorAnchor: IndicatorAnchor? = nil
    var dashboardWindowFrame: WindowFrame? = nil
    var indicatorOrigin: CGPointCodable? = nil
    var openAIAPIKey: String = ""
    var anthropicAPIKey: String = ""
    var anthropicWorkspaceID: String = ""
    var geminiAPIKey: String = ""
    var openRouterAPIKey: String = ""
    var openAIModel: String = ""
    var anthropicModel: String = ""
    var geminiModel: String = ""
    var openRouterModel: String = ""
    var chatGPTModel: String = ""
    var gemmaChatModel: String = Gemma4LiteRTModel.e2b.nativeChatModelID
    var claudeCodeModel: String = ""
    var claudeCodeExecutablePath: String = ""
    var meetingSummaryReasoningEffort: ReasoningEffort?
    var meetingSummaryMaxOutputTokens: Int? = nil
    var useVocabularyInMeetingTranscripts = false
    var meetingTranscriptVocabulary: [CustomWord] { useVocabularyInMeetingTranscripts ? customWords : [] }
    var meetingSummaryRetryCount: Int = MeetingSummaryRetryPolicy.defaultRetryCount
    var ollamaURL: String = "http://localhost:11434"
    var ollamaModel: String = "qwen3.5"
    var lmStudioURL: String = "http://localhost:1234"
    var lmStudioModel: String = ""
    var customLLMURL: String = ""
    var customLLMAPIKey: String = ""
    var customLLMAPIKeyCommand: String = ""
    var customLLMHeaders: [CustomLLMRequestHeader] = []
    var customLLMModel: String = ""
    var customLLMFormat: String = CustomLLMFormat.openAI.rawValue
    var summaryModel: String = ""
    var meetingSummaryModel: String = ""
    var hasCompletedOnboarding: Bool = false
    var onboardingUseCase: String = OnboardingUseCase.dictation.rawValue
    var userName: String = ""
    var customMeetingTemplates: [CustomMeetingTemplate] = []
    var customWords: [CustomWord] = [
        CustomWord(word: "muesli", replacement: "muesli"),
    ]
    var shortcutUpgradeSuggestions: [ShortcutUpgradeSuggestion] = []
    var dictionarySuggestions: [DictionarySuggestion] = []
    var dismissedDictionarySuggestionKeys: [String] = []
    var retainLongDictationAudio = false
    var dictationAudioThresholdMinutes = 1

    func shouldRetainDictationAudio(duration: Double) -> Bool {
        retainLongDictationAudio && duration > Double(max(1, dictationAudioThresholdMinutes)) * 60
    }

    var enableDictionaryCorrectionPrompts: Bool = false
    var enableAutomaticDiagnosticIssuePrompts: Bool = false
    var folderOrder: [Int64] = []
    var soundEnabled: Bool = true
    var quilSoundEnabled: Bool = true
    var dictationStartSound: DictationSound = .tink
    var dictationStopSound: DictationSound = .purr
    var pauseMediaDuringDictation: Bool = false
    var muteSystemAudioDuringDictation: Bool = false
    var recordingColorHex: String = "1e1e2e"   // Catppuccin Mocha base, without #
    var menuBarIcon: String = "muesli"
    var showHotkeyInMenuBar: Bool = true
    var showNextMeetingInMenuBar: Bool = true
    var calendarMenuLabelStyle: CalendarMenuLabelStyle = .titleAndTime
    var fetchInviteDocumentTitles = false
    var showInviteDocuments: Bool = true
    var maraudersMapUnlocked: Bool = false
    var maraudersMapAudioClip: String = "bbc_world_news"
    var maraudersMapCustomAudioPath: String?
    var hiddenCalendarEventIDs: [String] = []
    var hiddenCalendarEventSourceHints: [String: String] = [:]
    var disabledCalendarIDs: [String] = []
    var calendarMeetingLinksOnly: Bool = true
    var enablePostProcessor: Bool = false
    var quilBackend: String = TranscriptCleanupBackendOption.gemma4LiteRT.backend
    var quilModel: String = Gemma4LiteRTModel.e2b.repoID
    var postProcessorBackend: String = TranscriptCleanupBackendOption.local.backend
    var postProcessorGemmaModel: String = Gemma4LiteRTModel.e2b.repoID
    var activePostProcessorId: String = PostProcessorOption.defaultOption.id
    var postProcessorChatGPTModel: String = ""
    var postProcessorOpenAIModel: String = ""
    var postProcessorAnthropicModel: String = ""
    var postProcessorGeminiModel: String = ""
    var transcriptCleanupReasoningEffort: ReasoningEffort?
    var postProcessorOpenRouterModel: String = ""
    var postProcessorOllamaModel: String = ""
    var postProcessorLMStudioModel: String = ""
    var postProcessorCustomLLMModel: String = ""
    var activeTranscriptCleanupPromptId: String = TranscriptCleanupPrompts.defaultID
    var customTranscriptCleanupPrompts: [CustomTranscriptCleanupPrompt] = []
    var dictationAppFormattingRules: [DictationAppFormattingRule] = []
    var dictationFormattingTemplates: [DictationFormattingTemplate] = []
    var dictationFormattingSetupDismissed: Bool = false
    var postProcessorSystemPrompt: String = PostProcessorOption.defaultSystemPrompt
    var timeTurnerEnabled: Bool = false
    var timeTurnerPauseOnInactivity: Bool = true
    var timeTurnerCaptureScope: String = "focused"
    /// Stable display UUID → last known name; absent monitors remain selected.
    var timeTurnerSelectedDisplays: [String: String] = [:]
    var timeTurnerInterval: String = "10"
    var timeTurnerBudget: String = "10"
    var timeTurnerScreenshotRetention: String = "7"
    var timeTurnerHistoryRetention: String = "30"
    var recapModelSelection: FeatureTextModelSelection? = nil
    var recapSchedule: String = "off"
    var recapScheduleHour: String = "8"
    var recapIncludeMeetings: Bool = true
    var recapIncludeDictations: Bool = false
    var recapIncludeCommands: Bool = false
    var recapIncludeQuill: Bool = false
    var recapIncludeAutoType: Bool = false
    var recapIncludeChat: Bool = false
    var recapIncludeVidshots: Bool = false
    var timeTurnerExcludedApps: String = ""
    var timeTurnerExcludedDomains: [String] = []
    var enableScreenContext: Bool = false
    var enableDictationOCRContext: Bool = false
    var autoTypeSuggestionLength: AutoTypeSuggestionLength = .sentence
    var autoTypeFrequency: AutoTypeFrequency = .balanced
    var autoTypeCompleteWords: Bool = true
    var autoTypeWordPause: AutoTypeWordPause = .normal
    /// Bundle IDs of apps where AutoType stays quiet.
    var autoTypeDisabledApps: [String] = []
    /// Read on-screen text (OCR) as extra context when the field itself says little.
    var autoTypeUseScreenContext: Bool = true
    var autoTypeModel: AutoTypeModel = .defaultModel
    var useCoreAudioTap: Bool = true
    /// Enables the explicitly selected live meeting transcription mode.
    var enableLiveStreamingPartials: Bool = false
    var meetingLiveCaptionBackend: String = MeetingLiveCaptionBackend.defaultBackend.rawValue
    /// Reveals a compact live transcript beside the meeting waveform while the
    /// pointer is over either floating surface.
    var showMeetingTranscriptOnIndicatorHover: Bool = true
    var liveTranscriptOrder: LiveTranscriptOrder = .oldestFirst
    var meetingHookEnabled: Bool = false
    var meetingHookPath: String = ""
    var meetingHookTimeoutSeconds: Int = 30
    var autoExportMarkdownEnabled: Bool = false
    var autoExportMarkdownFolderPath: String = ""
    var autoExportMarkdownContent: String = MeetingExportContent.notes.rawValue
    var autoExportFileFormat: String = MeetingAutoExportFileFormat.markdown.rawValue
    /// Folder picked on an upcoming calendar event, keyed by the occurrence's identity key. The
    /// meeting is only created when a note or recording starts, and it then lands in this folder.
    var plannedCalendarFolders: [String: PlannedCalendarFolder] = [:]
    var iCloudSyncEnabled: Bool = false
    var showIOSCompanionPrompt: Bool = true
    var contributionPromptNextWordCount: Int?
    var contributionPromptNextMeetingCount: Int?
    var contributionGitHubStarClicked: Bool = false
    var contributionBuyMeCoffeeClicked: Bool = false
    var contributionTweetClicked: Bool = false
    var contributionLinkedInClicked: Bool = false

    enum CodingKeys: String, CodingKey {
        case dictationHotkey = "dictation_hotkey"
        case enablePushToTalk = "enable_push_to_talk"
        case quilHotkey = "quil_hotkey"
        case enableQuilMode = "enable_quil_mode"
        case computerUseHotkey = "computer_use_hotkey"
        case enableComputerUseHotkey = "enable_computer_use_hotkey"
        case meetingRecordingHotkey = "meeting_recording_hotkey"
        case enableMeetingRecordingHotkey = "enable_meeting_recording_hotkey"
        case feedbackCaptureHotkey = "feedback_capture_hotkey"
        case enableFeedbackCapture = "feedback_capture"
        case feedbackCaptureDrawModifier = "feedback_capture_draw_modifier"
        case computerUseHotkeyDefaultDisabledMigrationApplied = "computer_use_hotkey_default_disabled_migration_applied"
        case enableComputerUsePlanner = "enable_computer_use_planner"
        case computerUsePlannerModel = "computer_use_planner_model"
        case computerUseReasoningEffort = "computer_use_reasoning_effort"
        case computerUseTimeoutSeconds = "computer_use_timeout_seconds"
        case sttBackend = "stt_backend"
        case sttModel = "stt_model"
        case dictationProvider = "dictation_provider"
        case openaiDictationModel = "openai_dictation_model"
        case geminiDictationModel = "gemini_dictation_model"
        case openRouterDictationModel = "openrouter_dictation_model"
        case dictationInputDeviceUID = "dictation_input_device_uid"
        case meetingInputDeviceUID = "meeting_input_device_uid"
        case cohereLanguage = "cohere_language"
        case tinyASRPack = "tinyasr_pack"
        case tinyASRLanguage = "tinyasr_language"
        // Retained wire key for existing language preferences and synced configs.
        case bodhanOutputMode = "bodhan_output_mode"
        case bodhanLanguage = "indic_asr_language"
        case nemotron35Language = "nemotron35_language"
        case whisperLanguage = "whisper_language"
        case qwen3AsrLanguage = "qwen3_asr_language"
        case canaryPair = "canary_language_pair"
        case parakeetLanguage = "parakeet_language"
        case appleSpeechLanguage = "apple_speech_language"
        case meetingTranscriptionBackend = "meeting_transcription_backend"
        case meetingTranscriptionModel = "meeting_transcription_model"
        case meetingSummaryBackend = "meeting_summary_backend"
        case meetingSummaryFallbackBackend = "meeting_summary_fallback_backend"
        case defaultMeetingTemplateID = "default_meeting_template_id"
        case whisperModel = "whisper_model"
        case idleTimeout = "idle_timeout"
        case autoRecordMeetings = "auto_record_meetings"
        case upcomingMeetingsHourCount = "upcoming_meetings_hour_count"
        case upcomingMeetingsDayCount = "upcoming_meetings_day_count"
        case showScheduledMeetingNotifications = "show_scheduled_meeting_notifications"
        case scheduledMeetingNotificationLeadTime = "scheduled_meeting_notification_lead_time"
        case meetingJoinDefaultAction = "meeting_join_default_action"
        case showMeetingDetectionNotification = "show_meeting_detection_notification"
        case meetingMonitoringActivated = "meeting_monitoring_activated"
        case meetingAutoStopEnabled = "meeting_auto_stop_enabled"
        case mutedMeetingDetectionAppBundleIDs = "muted_meeting_detection_app_bundle_ids"
        case meetingRecordingSavePolicy = "meeting_recording_save_policy"
        case meetingRecordingFileFormat = "meeting_recording_file_format"
        case diarizeMicrophoneAudio = "diarize_microphone_audio"
        case waveformCacheOrphanCleanupMigrationApplied = "waveform_cache_orphan_cleanup_migration_applied"
        case darkMode = "dark_mode"
        case followSystemAppearance = "follow_system_appearance"
        case ultraDarkAppearance = "ultra_dark_appearance"
        case enableDoubleTapDictation = "enable_double_tap_dictation"
        case enableBufferedLiveDictation = "enable_buffered_live_dictation"
        case dictationCombinationActivation = "dictation_combination_activation"
        case pasteShortcut = "paste_shortcut"
        case hotkeyTriggerThresholdMS = "hotkey_trigger_threshold_ms"
        case quilHotkeyTriggerThresholdMS = "quil_hotkey_trigger_threshold_ms"
        case computerUseHotkeyTriggerThresholdMS = "computer_use_hotkey_trigger_threshold_ms"
        case meetingRecordingHotkeyTriggerThresholdMS = "meeting_recording_hotkey_trigger_threshold_ms"
        case launchAtLogin = "launch_at_login"
        case openDashboardOnLaunch = "open_dashboard_on_launch"
        case showFloatingIndicator = "show_floating_indicator"
        case showHotkeyOnFloatingIndicator = "show_hotkey_on_floating_indicator"
        case indicatorHoverStyle = "indicator_hover_style"
        case indicatorAnchor = "indicator_anchor"
        case savedFloatingIndicatorAnchor = "saved_floating_indicator_anchor"
        case dashboardWindowFrame = "dashboard_window_frame"
        case indicatorOrigin = "indicator_origin"
        case openAIAPIKey = "openai_api_key"
        case anthropicAPIKey = "anthropic_api_key"
        case anthropicWorkspaceID = "anthropic_workspace_id"
        case geminiAPIKey = "gemini_api_key"
        case openRouterAPIKey = "openrouter_api_key"
        case openAIModel = "openai_model"
        case anthropicModel = "anthropic_model"
        case geminiModel = "gemini_model"
        case openRouterModel = "openrouter_model"
        case chatGPTModel = "chatgpt_model"
        case gemmaChatModel = "gemma_chat_model"
        case claudeCodeModel = "claude_code_model"
        case claudeCodeExecutablePath = "claude_code_executable_path"
        case meetingSummaryReasoningEffort = "meeting_summary_reasoning_effort"
        case meetingSummaryMaxOutputTokens = "meeting_summary_max_output_tokens"
        case useVocabularyInMeetingTranscripts = "use_vocabulary_in_meeting_notes"
        case meetingSummaryRetryCount = "meeting_summary_retry_count"
        case ollamaURL = "ollama_url"
        case ollamaModel = "ollama_model"
        case lmStudioURL = "lmstudio_url"
        case lmStudioModel = "lmstudio_model"
        case customLLMURL = "custom_llm_url"
        case customLLMAPIKey = "custom_llm_api_key"
        case customLLMAPIKeyCommand = "custom_llm_api_key_command"
        case customLLMHeaders = "custom_llm_headers"
        case customLLMModel = "custom_llm_model"
        case customLLMFormat = "custom_llm_format"
        case summaryModel = "summary_model"
        case meetingSummaryModel = "meeting_summary_model"
        case hasCompletedOnboarding = "has_completed_onboarding"
        case onboardingUseCase = "onboarding_use_case"
        case userName = "user_name"
        case customMeetingTemplates = "custom_meeting_templates"
        case customWords = "custom_words"
        case shortcutUpgradeSuggestions = "shortcut_upgrade_suggestions"
        case dictionarySuggestions = "dictionary_suggestions"
        case dismissedDictionarySuggestionKeys = "dismissed_dictionary_suggestion_keys"
        case retainLongDictationAudio = "retain_long_dictation_audio"
        case dictationAudioThresholdMinutes = "dictation_audio_threshold_minutes"
        case enableDictionaryCorrectionPrompts = "enable_dictionary_correction_prompts"
        case enableAutomaticDiagnosticIssuePrompts = "enable_automatic_diagnostic_issue_prompts"
        case folderOrder = "folder_order"
        case soundEnabled = "sound_enabled"
        case quilSoundEnabled = "quil_sound_enabled"
        case dictationStartSound = "dictation_start_sound"
        case dictationStopSound = "dictation_stop_sound"
        case pauseMediaDuringDictation = "pause_media_during_dictation"
        case muteSystemAudioDuringDictation = "mute_system_audio_during_dictation"
        case recordingColorHex = "recording_color_hex"
        case menuBarIcon = "menu_bar_icon"
        case showHotkeyInMenuBar = "show_hotkey_in_menu_bar"
        case showNextMeetingInMenuBar = "show_next_meeting_in_menu_bar"
        case calendarMenuLabelStyle = "calendar_menu_label_style"
        case fetchInviteDocumentTitles = "fetch_invite_document_titles"
        case showInviteDocuments = "show_invite_documents"
        case maraudersMapUnlocked = "marauders_map_unlocked"
        case maraudersMapAudioClip = "marauders_map_audio_clip"
        case maraudersMapCustomAudioPath = "marauders_map_custom_audio_path"
        case hiddenCalendarEventIDs = "hidden_calendar_event_ids"
        case hiddenCalendarEventSourceHints = "hidden_calendar_event_source_hints"
        case disabledCalendarIDs = "disabled_calendar_ids"
        case calendarMeetingLinksOnly = "calendar_meeting_links_only"
        case enablePostProcessor = "enable_post_processor"
        case quilBackend = "quil_backend"
        case quilModel = "quil_model"
        case postProcessorBackend = "post_processor_backend"
        case postProcessorGemmaModel = "post_processor_gemma_model"
        case activePostProcessorId = "active_post_processor_id"
        case postProcessorChatGPTModel = "post_processor_chatgpt_model"
        case postProcessorOpenAIModel = "post_processor_openai_model"
        case postProcessorAnthropicModel = "post_processor_anthropic_model"
        case postProcessorGeminiModel = "post_processor_gemini_model"
        case transcriptCleanupReasoningEffort = "transcript_cleanup_reasoning_effort"
        case postProcessorOpenRouterModel = "post_processor_openrouter_model"
        case postProcessorOllamaModel = "post_processor_ollama_model"
        case postProcessorLMStudioModel = "post_processor_lmstudio_model"
        case postProcessorCustomLLMModel = "post_processor_custom_llm_model"
        case activeTranscriptCleanupPromptId = "active_transcript_cleanup_prompt_id"
        case customTranscriptCleanupPrompts = "custom_transcript_cleanup_prompts"
        case dictationAppFormattingRules = "dictation_app_formatting_rules"
        case dictationFormattingTemplates = "dictation_formatting_templates"
        case dictationFormattingSetupDismissed = "dictation_formatting_setup_dismissed"
        case postProcessorSystemPrompt = "post_processor_system_prompt"
        case timeTurnerEnabled = "time_turner_enabled"
        case timeTurnerPauseOnInactivity = "time_turner_pause_on_inactivity"
        case timeTurnerCaptureScope = "time_turner_capture_scope"
        case timeTurnerSelectedDisplays = "time_turner_selected_displays"
        case timeTurnerInterval = "time_turner_interval"
        case timeTurnerBudget = "time_turner_budget"
        case timeTurnerScreenshotRetention = "time_turner_screenshot_retention"
        case timeTurnerHistoryRetention = "time_turner_history_retention"
        case recapModelSelection = "recap_model_selection"
        case recapSchedule = "recap_schedule"
        case recapScheduleHour = "recap_schedule_hour"
        case recapIncludeMeetings = "recap_include_meetings"
        case recapIncludeDictations = "recap_include_dictations"
        case recapIncludeCommands = "recap_include_commands"
        case recapIncludeQuill = "recap_include_quill"
        case recapIncludeAutoType = "recap_include_cotypist"
        case recapIncludeChat = "recap_include_chat"
        case recapIncludeVidshots = "recap_include_vidshots"
        case timeTurnerExcludedApps = "time_turner_excluded_apps"
        case timeTurnerExcludedDomains = "time_turner_excluded_domains"
        case enableScreenContext = "enable_screen_context"
        case enableDictationOCRContext = "enable_dictation_ocr_context"
        case autoTypeSuggestionLength = "cotypist_suggestion_length"
        case autoTypeFrequency = "cotypist_frequency"
        case autoTypeCompleteWords = "cotypist_complete_words"
        case autoTypeWordPause = "cotypist_word_pause"
        case autoTypeDisabledApps = "cotypist_disabled_apps"
        case autoTypeUseScreenContext = "cotypist_use_screen_context"
        case autoTypeModel = "cotypist_model"
        case useCoreAudioTap = "use_core_audio_tap"
        case enableLiveStreamingPartials = "enable_live_streaming_partials"
        case meetingLiveCaptionBackend = "meeting_live_caption_backend"
        case showMeetingTranscriptOnIndicatorHover = "show_meeting_transcript_on_indicator_hover"
        case liveTranscriptOrder = "live_transcript_order"
        case meetingHookEnabled = "meeting_hook_enabled"
        case meetingHookPath = "meeting_hook_path"
        case meetingHookTimeoutSeconds = "meeting_hook_timeout_seconds"
        case autoExportMarkdownEnabled = "auto_export_markdown_enabled"
        case autoExportMarkdownFolderPath = "auto_export_markdown_folder_path"
        case autoExportMarkdownContent = "auto_export_markdown_content"
        case autoExportFileFormat = "auto_export_file_format"
        case plannedCalendarFolders = "planned_calendar_folders"
        case iCloudSyncEnabled = "icloud_sync_enabled"
        case showIOSCompanionPrompt = "show_ios_companion_prompt"
        case contributionPromptNextWordCount = "contribution_prompt_next_word_count"
        case contributionPromptNextMeetingCount = "contribution_prompt_next_meeting_count"
        case contributionGitHubStarClicked = "contribution_github_star_clicked"
        case contributionBuyMeCoffeeClicked = "contribution_buy_me_coffee_clicked"
        case contributionTweetClicked = "contribution_tweet_clicked"
        case contributionLinkedInClicked = "contribution_linkedin_clicked"
    }

    init() {}

    private static func decodeExcludedDomains(from config: KeyedDecodingContainer<CodingKeys>) throws -> [String] {
        guard config.contains(.timeTurnerExcludedDomains) else { return [] }
        guard var entries = try? config.nestedUnkeyedContainer(forKey: .timeTurnerExcludedDomains) else { return [""] }

        var domains: [String] = []
        var hasUnreadableEntry = false
        while !entries.isAtEnd {
            let entry = try entries.superDecoder()
            if let domain = try? String(from: entry) {
                domains.append(domain)
            } else {
                hasUnreadableEntry = true
            }
        }
        // Settings exposes the empty rule for repair. Keep every intact rule alongside it.
        if hasUnreadableEntry && !domains.contains("") { domains.append("") }
        return domains
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = AppConfig()
        dictationHotkey = (try? c.decode(HotkeyConfig.self, forKey: .dictationHotkey))
            .flatMap { $0.isValidDictationShortcut ? $0 : nil } ?? defaults.dictationHotkey
        let decodedEnablePushToTalk = try? c.decode(Bool.self, forKey: .enablePushToTalk)
        feedbackCaptureHotkey = (try? c.decode(HotkeyConfig.self, forKey: .feedbackCaptureHotkey)) ?? defaults.feedbackCaptureHotkey
        feedbackCaptureDrawModifier = (try? c.decode(FeedbackCaptureDrawModifier.self, forKey: .feedbackCaptureDrawModifier)) ?? .shift
        enableFeedbackCapture = (try? c.decode(Bool.self, forKey: .enableFeedbackCapture)) ?? defaults.enableFeedbackCapture
        quilHotkey = (try? c.decode(HotkeyConfig.self, forKey: .quilHotkey)) ?? defaults.quilHotkey
        enableQuilMode = (try? c.decode(Bool.self, forKey: .enableQuilMode)) ?? defaults.enableQuilMode
        computerUseHotkey = (try? c.decode(HotkeyConfig.self, forKey: .computerUseHotkey))
            ?? .computerUseDefault
        let hasAppliedComputerUseHotkeyDefaultMigration = c.contains(.computerUseHotkeyDefaultDisabledMigrationApplied)
        enableComputerUseHotkey = hasAppliedComputerUseHotkeyDefaultMigration
            ? ((try? c.decode(Bool.self, forKey: .enableComputerUseHotkey)) ?? defaults.enableComputerUseHotkey)
            : false
        computerUseHotkeyDefaultDisabledMigrationApplied = true
        meetingRecordingHotkey = (try? c.decode(HotkeyConfig.self, forKey: .meetingRecordingHotkey)) ?? defaults.meetingRecordingHotkey
        enableMeetingRecordingHotkey = (try? c.decode(Bool.self, forKey: .enableMeetingRecordingHotkey)) ?? defaults.enableMeetingRecordingHotkey
        enableComputerUsePlanner = (try? c.decode(Bool.self, forKey: .enableComputerUsePlanner)) ?? defaults.enableComputerUsePlanner
        computerUsePlannerModel = SummaryModelPreset.migratedFromGPT55(
            (try? c.decode(String.self, forKey: .computerUsePlannerModel)) ?? defaults.computerUsePlannerModel
        )
        computerUseReasoningEffort = try? c.decode(
            ReasoningEffort.self,
            forKey: .computerUseReasoningEffort
        )
        computerUseTimeoutSeconds = (try? c.decode(Int.self, forKey: .computerUseTimeoutSeconds)) ?? defaults.computerUseTimeoutSeconds
        sttBackend = (try? c.decode(String.self, forKey: .sttBackend)) ?? defaults.sttBackend
        sttModel = (try? c.decode(String.self, forKey: .sttModel)) ?? defaults.sttModel
        if sttBackend == "fluid-catalog", sttModel == "FluidInference/bark-3.0-coreml/bark-3.0" {
            sttModel = FluidCatalogModel.barkClean.rawValue
        }
        dictationProvider = DictationProvider.resolved(try? c.decode(String.self, forKey: .dictationProvider)).rawValue
        openaiDictationModel = (try? c.decode(String.self, forKey: .openaiDictationModel)) ?? defaults.openaiDictationModel
        geminiDictationModel = (try? c.decode(String.self, forKey: .geminiDictationModel)) ?? defaults.geminiDictationModel
        openRouterDictationModel = (try? c.decode(String.self, forKey: .openRouterDictationModel))
            ?? defaults.openRouterDictationModel
        dictationInputDeviceUID = try? c.decode(String.self, forKey: .dictationInputDeviceUID)
        meetingInputDeviceUID = try? c.decode(String.self, forKey: .meetingInputDeviceUID)
        cohereLanguage = CohereTranscribeLanguage.resolvedCode(try? c.decode(String.self, forKey: .cohereLanguage))
        let decodedTinyASRPack = try? c.decode(String.self, forKey: .tinyASRPack)
        tinyASRPack = (decodedTinyASRPack.flatMap { TinyASRPackCatalog.pack(id: $0)?.id }) ?? defaults.tinyASRPack
        let decodedTinyASRLanguage = try? c.decode(String.self, forKey: .tinyASRLanguage)
        if let code = decodedTinyASRLanguage,
           code == TinyASRPackCatalog.autoLanguageCode || (TinyASRPackCatalog.pack(id: tinyASRPack)?.languageCodes.contains(code) == true) {
            tinyASRLanguage = code
        } else {
            tinyASRLanguage = defaults.tinyASRLanguage
        }
        if sttBackend == "tinyasr" {
            let legacy = sttModel
            sttModel = BackendOption.tinyASR.model
            if decodedTinyASRLanguage == nil {
                switch legacy {
                case "tinyasr-en": tinyASRLanguage = "en"
                case "tinyasr-ru": tinyASRLanguage = "ru"
                case "tinyasr-uk": tinyASRLanguage = "uk"
                default: break
                }
            }
        }
        bodhanOutputMode = BodhanOutputMode.resolved(try? c.decode(String.self, forKey: .bodhanOutputMode)).rawValue
        bodhanLanguage = BodhanLanguage.resolvedCode(try? c.decode(String.self, forKey: .bodhanLanguage))
        nemotron35Language = Nemotron35Language.resolvedCode(try? c.decode(String.self, forKey: .nemotron35Language))
        whisperLanguage = WhisperKitLanguage.resolvedCode(try? c.decode(String.self, forKey: .whisperLanguage))
        qwen3AsrLanguage = Qwen3AsrLanguage.resolvedCode(try? c.decode(String.self, forKey: .qwen3AsrLanguage))
        if let pair = try? c.decode(String.self, forKey: .canaryPair), CanaryLanguagePair.parse(pair) != nil {
            canaryPair = pair
        }
        parakeetLanguage = ParakeetLanguage.resolvedCode(try? c.decode(String.self, forKey: .parakeetLanguage))
        appleSpeechLanguage = AppleSpeechLanguageOption.normalize(try? c.decode(String.self, forKey: .appleSpeechLanguage))
        meetingTranscriptionBackend = (try? c.decode(String.self, forKey: .meetingTranscriptionBackend)) ?? sttBackend
        meetingTranscriptionModel = (try? c.decode(String.self, forKey: .meetingTranscriptionModel)) ?? sttModel
        if meetingTranscriptionBackend == "tinyasr" {
            let legacy = meetingTranscriptionModel
            meetingTranscriptionModel = BackendOption.tinyASR.model
            if decodedTinyASRLanguage == nil {
                switch legacy {
                case "tinyasr-en": tinyASRLanguage = "en"
                case "tinyasr-ru": tinyASRLanguage = "ru"
                case "tinyasr-uk": tinyASRLanguage = "uk"
                default: break
                }
            }
        }
        if let migrated = BackendOption.resolve(backend: sttBackend, model: sttModel) {
            sttBackend = migrated.backend; sttModel = migrated.model
        }
        if let migrated = BackendOption.resolve(backend: meetingTranscriptionBackend, model: meetingTranscriptionModel) {
            meetingTranscriptionBackend = migrated.backend; meetingTranscriptionModel = migrated.model
        }
        meetingSummaryBackend = (try? c.decode(String.self, forKey: .meetingSummaryBackend)) ?? defaults.meetingSummaryBackend
        meetingSummaryFallbackBackend = (try? c.decode(String.self, forKey: .meetingSummaryFallbackBackend)) ?? defaults.meetingSummaryFallbackBackend
        defaultMeetingTemplateID = (try? c.decode(String.self, forKey: .defaultMeetingTemplateID)) ?? defaults.defaultMeetingTemplateID
        whisperModel = (try? c.decode(String.self, forKey: .whisperModel)) ?? defaults.whisperModel
        idleTimeout = (try? c.decode(Double.self, forKey: .idleTimeout)) ?? defaults.idleTimeout
        autoRecordMeetings = (try? c.decode(Bool.self, forKey: .autoRecordMeetings)) ?? defaults.autoRecordMeetings
        let decodedHours = try? c.decode(Int.self, forKey: .upcomingMeetingsHourCount)
        upcomingMeetingsHourCount = [6, 12].contains(decodedHours ?? 0) ? decodedHours : nil
        if c.contains(.upcomingMeetingsDayCount) {
            upcomingMeetingsDayCount = UpcomingMeetingsWindow
                .resolve(dayCount: try? c.decode(Int.self, forKey: .upcomingMeetingsDayCount))
                .dayCount
        } else {
            upcomingMeetingsDayCount = UpcomingMeetingsWindow.threeDays.dayCount
        }
        let decodedShowMeetingDetectionNotification = try? c.decode(Bool.self, forKey: .showMeetingDetectionNotification)
        showScheduledMeetingNotifications =
            (try? c.decode(Bool.self, forKey: .showScheduledMeetingNotifications))
            ?? decodedShowMeetingDetectionNotification
            ?? defaults.showScheduledMeetingNotifications
        scheduledMeetingNotificationLeadTime =
            (try? c.decode(ScheduledMeetingNotificationLeadTime.self, forKey: .scheduledMeetingNotificationLeadTime))
            ?? defaults.scheduledMeetingNotificationLeadTime
        meetingJoinDefaultAction =
            (try? c.decode(MeetingJoinDefaultAction.self, forKey: .meetingJoinDefaultAction))
            ?? defaults.meetingJoinDefaultAction
        showMeetingDetectionNotification = decodedShowMeetingDetectionNotification ?? defaults.showMeetingDetectionNotification
        meetingMonitoringActivated = try? c.decodeIfPresent(Bool.self, forKey: .meetingMonitoringActivated)
        let legacyAutoStop = try? decoder.container(keyedBy: LegacyAutoStopCodingKey.self)
            .decode(Bool.self, forKey: .zoomMeetingAutoStopEnabled)
        meetingAutoStopEnabled = (try? c.decode(Bool.self, forKey: .meetingAutoStopEnabled))
            ?? legacyAutoStop ?? defaults.meetingAutoStopEnabled
        mutedMeetingDetectionAppBundleIDs = (try? c.decode([String].self, forKey: .mutedMeetingDetectionAppBundleIDs)) ?? defaults.mutedMeetingDetectionAppBundleIDs
        meetingRecordingSavePolicy = (try? c.decode(MeetingRecordingSavePolicy.self, forKey: .meetingRecordingSavePolicy)) ?? defaults.meetingRecordingSavePolicy
        let decodedMeetingRecordingFileFormat = (try? c.decode(String.self, forKey: .meetingRecordingFileFormat))
            ?? defaults.meetingRecordingFileFormat
        meetingRecordingFileFormat = MeetingRecordingFileFormat(rawValue: decodedMeetingRecordingFileFormat)?.rawValue
            ?? defaults.meetingRecordingFileFormat
        diarizeMicrophoneAudio = (try? c.decode(Bool.self, forKey: .diarizeMicrophoneAudio)) ?? defaults.diarizeMicrophoneAudio
        waveformCacheOrphanCleanupMigrationApplied =
            (try? c.decode(Bool.self, forKey: .waveformCacheOrphanCleanupMigrationApplied))
            ?? defaults.waveformCacheOrphanCleanupMigrationApplied
        darkMode = (try? c.decode(Bool.self, forKey: .darkMode)) ?? defaults.darkMode
        followSystemAppearance = (try? c.decode(Bool.self, forKey: .followSystemAppearance)) ?? defaults.followSystemAppearance
        ultraDarkAppearance = (try? c.decode(Bool.self, forKey: .ultraDarkAppearance)) ?? defaults.ultraDarkAppearance
        iCloudSyncEnabled = (try? c.decode(Bool.self, forKey: .iCloudSyncEnabled)) ?? defaults.iCloudSyncEnabled
        showIOSCompanionPrompt = (try? c.decode(Bool.self, forKey: .showIOSCompanionPrompt)) ?? defaults.showIOSCompanionPrompt
        enableDoubleTapDictation = (try? c.decode(Bool.self, forKey: .enableDoubleTapDictation)) ?? defaults.enableDoubleTapDictation
        enableBufferedLiveDictation = (try? c.decode(Bool.self, forKey: .enableBufferedLiveDictation)) ?? defaults.enableBufferedLiveDictation
        dictationCombinationActivation = (try? c.decode(
            HotkeyMonitor.CombinationActivation.self,
            forKey: .dictationCombinationActivation
        )) ?? defaults.dictationCombinationActivation
        if dictationHotkey.isStandaloneDictationKey && dictationCombinationActivation != .toggle {
            dictationHotkey = defaults.dictationHotkey
        }
        if !dictationHotkey.isCombination {
            dictationCombinationActivation = .pushToTalk
        }
        pasteShortcut = (try? c.decode(PasteShortcut.self, forKey: .pasteShortcut)) ?? defaults.pasteShortcut
        hotkeyTriggerThresholdMS = HotkeyTriggerTiming.clampedMilliseconds(
            (try? c.decode(Int.self, forKey: .hotkeyTriggerThresholdMS)) ?? defaults.hotkeyTriggerThresholdMS
        )
        quilHotkeyTriggerThresholdMS = HotkeyTriggerTiming.clampedMilliseconds(
            (try? c.decode(Int.self, forKey: .quilHotkeyTriggerThresholdMS)) ?? defaults.quilHotkeyTriggerThresholdMS
        )
        computerUseHotkeyTriggerThresholdMS = HotkeyTriggerTiming.clampedMilliseconds(
            (try? c.decode(Int.self, forKey: .computerUseHotkeyTriggerThresholdMS)) ?? hotkeyTriggerThresholdMS
        )
        meetingRecordingHotkeyTriggerThresholdMS = HotkeyTriggerTiming.clampedMilliseconds(
            (try? c.decode(Int.self, forKey: .meetingRecordingHotkeyTriggerThresholdMS))
                ?? defaults.meetingRecordingHotkeyTriggerThresholdMS
        )
        launchAtLogin = (try? c.decode(Bool.self, forKey: .launchAtLogin)) ?? defaults.launchAtLogin
        openDashboardOnLaunch = (try? c.decode(Bool.self, forKey: .openDashboardOnLaunch)) ?? defaults.openDashboardOnLaunch
        showFloatingIndicator = (try? c.decode(Bool.self, forKey: .showFloatingIndicator)) ?? defaults.showFloatingIndicator
        showHotkeyOnFloatingIndicator =
            (try? c.decode(Bool.self, forKey: .showHotkeyOnFloatingIndicator))
            ?? defaults.showHotkeyOnFloatingIndicator
        indicatorHoverStyle =
            (try? c.decode(IndicatorHoverStyle.self, forKey: .indicatorHoverStyle))
            ?? defaults.indicatorHoverStyle
        indicatorAnchor = (try? c.decode(IndicatorAnchor.self, forKey: .indicatorAnchor))
            ?? ((try? c.decodeIfPresent(CGPointCodable.self, forKey: .indicatorOrigin)) != nil ? .custom : .midTrailing)
        savedFloatingIndicatorAnchor = try? c.decode(IndicatorAnchor.self, forKey: .savedFloatingIndicatorAnchor)
        dashboardWindowFrame = try? c.decode(WindowFrame.self, forKey: .dashboardWindowFrame)
        indicatorOrigin = try? c.decode(CGPointCodable.self, forKey: .indicatorOrigin)
        openAIAPIKey = (try? c.decode(String.self, forKey: .openAIAPIKey)) ?? defaults.openAIAPIKey
        anthropicAPIKey = (try? c.decode(String.self, forKey: .anthropicAPIKey)) ?? defaults.anthropicAPIKey
        anthropicWorkspaceID = (try? c.decode(String.self, forKey: .anthropicWorkspaceID)) ?? defaults.anthropicWorkspaceID
        geminiAPIKey = (try? c.decode(String.self, forKey: .geminiAPIKey)) ?? defaults.geminiAPIKey
        openRouterAPIKey = (try? c.decode(String.self, forKey: .openRouterAPIKey)) ?? defaults.openRouterAPIKey
        openAIModel = SummaryModelPreset.migratedFromGPT55(
            (try? c.decode(String.self, forKey: .openAIModel)) ?? defaults.openAIModel
        )
        anthropicModel = (try? c.decode(String.self, forKey: .anthropicModel)) ?? defaults.anthropicModel
        geminiModel = (try? c.decode(String.self, forKey: .geminiModel)) ?? defaults.geminiModel
        openRouterModel = (try? c.decode(String.self, forKey: .openRouterModel)) ?? defaults.openRouterModel
        chatGPTModel = SummaryModelPreset.supportedChatGPTModel(
            SummaryModelPreset.migratedFromGPT55(
                (try? c.decode(String.self, forKey: .chatGPTModel)) ?? defaults.chatGPTModel
            )
        )
        gemmaChatModel = (try? c.decode(String.self, forKey: .gemmaChatModel)) ?? defaults.gemmaChatModel
        claudeCodeModel = (try? c.decode(String.self, forKey: .claudeCodeModel)) ?? defaults.claudeCodeModel
        claudeCodeExecutablePath = (try? c.decode(String.self, forKey: .claudeCodeExecutablePath)) ?? defaults.claudeCodeExecutablePath
        meetingSummaryReasoningEffort = try? c.decode(
            ReasoningEffort.self,
            forKey: .meetingSummaryReasoningEffort
        )
        meetingSummaryMaxOutputTokens = MeetingSummaryOutputPolicy.normalizedLimit(
            try? c.decode(Int.self, forKey: .meetingSummaryMaxOutputTokens)
        )
        useVocabularyInMeetingTranscripts = (try? c.decode(Bool.self, forKey: .useVocabularyInMeetingTranscripts)) ?? defaults.useVocabularyInMeetingTranscripts
        meetingSummaryRetryCount = MeetingSummaryRetryPolicy.clampedRetryCount(
            (try? c.decode(Int.self, forKey: .meetingSummaryRetryCount)) ?? defaults.meetingSummaryRetryCount
        )
        ollamaURL = (try? c.decode(String.self, forKey: .ollamaURL)) ?? defaults.ollamaURL
        ollamaModel = (try? c.decode(String.self, forKey: .ollamaModel)) ?? defaults.ollamaModel
        lmStudioURL = (try? c.decode(String.self, forKey: .lmStudioURL)) ?? defaults.lmStudioURL
        lmStudioModel = (try? c.decode(String.self, forKey: .lmStudioModel)) ?? defaults.lmStudioModel
        customLLMURL = (try? c.decode(String.self, forKey: .customLLMURL)) ?? defaults.customLLMURL
        customLLMAPIKey = (try? c.decode(String.self, forKey: .customLLMAPIKey)) ?? defaults.customLLMAPIKey
        customLLMAPIKeyCommand = (try? c.decode(String.self, forKey: .customLLMAPIKeyCommand)) ?? defaults.customLLMAPIKeyCommand
        customLLMHeaders = (try? c.decode([CustomLLMRequestHeader].self, forKey: .customLLMHeaders)) ?? defaults.customLLMHeaders
        customLLMModel = (try? c.decode(String.self, forKey: .customLLMModel)) ?? defaults.customLLMModel
        let decodedCustomLLMFormat = (try? c.decode(String.self, forKey: .customLLMFormat)) ?? defaults.customLLMFormat
        customLLMFormat = CustomLLMFormat(rawValue: decodedCustomLLMFormat)?.rawValue ?? defaults.customLLMFormat
        summaryModel = (try? c.decode(String.self, forKey: .summaryModel)) ?? defaults.summaryModel
        meetingSummaryModel = (try? c.decode(String.self, forKey: .meetingSummaryModel)) ?? defaults.meetingSummaryModel
        hasCompletedOnboarding = (try? c.decode(Bool.self, forKey: .hasCompletedOnboarding)) ?? defaults.hasCompletedOnboarding
        let decodedOnboardingUseCase = try? c.decode(String.self, forKey: .onboardingUseCase)
        if let decodedOnboardingUseCase,
           OnboardingUseCase(rawValue: decodedOnboardingUseCase) != nil {
            onboardingUseCase = decodedOnboardingUseCase
        } else if hasCompletedOnboarding {
            onboardingUseCase = OnboardingUseCase.dictationAndMeetings.rawValue
        } else {
            onboardingUseCase = defaults.onboardingUseCase
        }
        // Existing installs used the onboarding selection as runtime state. Preserve that
        // behavior once, then persist future Push to Talk changes independently.
        enablePushToTalk = decodedEnablePushToTalk
            ?? OnboardingUseCase.resolved(onboardingUseCase).includesPushToTalk
        userName = (try? c.decode(String.self, forKey: .userName)) ?? defaults.userName
        customMeetingTemplates = (try? c.decode([CustomMeetingTemplate].self, forKey: .customMeetingTemplates)) ?? defaults.customMeetingTemplates
        let storedWords = try? c.decode(LossyConfigEntries<StoredDictionaryEntry>.self, forKey: .customWords).values
        customWords = storedWords.map { CustomWordDictionaryCodec.normalizeSpellingPairs($0.map(\.entry)) } ?? defaults.customWords
        if c.contains(.shortcutUpgradeSuggestions) {
            shortcutUpgradeSuggestions = (try? c.decode(LossyConfigEntries<ShortcutUpgradeSuggestion>.self, forKey: .shortcutUpgradeSuggestions).values) ?? []
        } else if let storedWords {
            shortcutUpgradeSuggestions = ShortcutUpgradeSuggestion.candidates(from: storedWords, words: customWords)
        }
        pruneShortcutUpgradeSuggestions()
        dictionarySuggestions = (try? c.decode([DictionarySuggestion].self, forKey: .dictionarySuggestions)) ?? defaults.dictionarySuggestions
        pruneConflictingVocabularySuggestions()
        dismissedDictionarySuggestionKeys = (try? c.decode([String].self, forKey: .dismissedDictionarySuggestionKeys)) ?? defaults.dismissedDictionarySuggestionKeys
        retainLongDictationAudio = (try? c.decode(Bool.self, forKey: .retainLongDictationAudio)) ?? false
        dictationAudioThresholdMinutes = max(1, (try? c.decode(Int.self, forKey: .dictationAudioThresholdMinutes)) ?? 1)
        enableDictionaryCorrectionPrompts = (try? c.decode(Bool.self, forKey: .enableDictionaryCorrectionPrompts)) ?? defaults.enableDictionaryCorrectionPrompts
        enableAutomaticDiagnosticIssuePrompts = (try? c.decode(Bool.self, forKey: .enableAutomaticDiagnosticIssuePrompts)) ?? defaults.enableAutomaticDiagnosticIssuePrompts
        folderOrder = (try? c.decode([Int64].self, forKey: .folderOrder)) ?? defaults.folderOrder
        soundEnabled = (try? c.decode(Bool.self, forKey: .soundEnabled)) ?? defaults.soundEnabled
        quilSoundEnabled = (try? c.decode(Bool.self, forKey: .quilSoundEnabled)) ?? defaults.quilSoundEnabled
        dictationStartSound = (try? c.decode(String.self, forKey: .dictationStartSound))
            .flatMap(DictationSound.init(rawValue:)) ?? defaults.dictationStartSound
        dictationStopSound = (try? c.decode(String.self, forKey: .dictationStopSound))
            .flatMap(DictationSound.init(rawValue:)) ?? defaults.dictationStopSound
        pauseMediaDuringDictation = (try? c.decode(Bool.self, forKey: .pauseMediaDuringDictation)) ?? defaults.pauseMediaDuringDictation
        muteSystemAudioDuringDictation = (try? c.decode(Bool.self, forKey: .muteSystemAudioDuringDictation)) ?? defaults.muteSystemAudioDuringDictation
        recordingColorHex = (try? c.decode(String.self, forKey: .recordingColorHex)) ?? defaults.recordingColorHex
        menuBarIcon = (try? c.decode(String.self, forKey: .menuBarIcon)) ?? defaults.menuBarIcon
        showHotkeyInMenuBar =
            (try? c.decode(Bool.self, forKey: .showHotkeyInMenuBar))
            ?? defaults.showHotkeyInMenuBar
        showNextMeetingInMenuBar = (try? c.decode(Bool.self, forKey: .showNextMeetingInMenuBar)) ?? defaults.showNextMeetingInMenuBar
        let savedLabelStyle = try? c.decode(String.self, forKey: .calendarMenuLabelStyle)
        calendarMenuLabelStyle = savedLabelStyle.flatMap(CalendarMenuLabelStyle.init(rawValue:)) ?? defaults.calendarMenuLabelStyle
        if savedLabelStyle == "icon_only" {
            showNextMeetingInMenuBar = false
        }
        fetchInviteDocumentTitles = (try? c.decode(Bool.self, forKey: .fetchInviteDocumentTitles)) ?? defaults.fetchInviteDocumentTitles
        showInviteDocuments = (try? c.decode(Bool.self, forKey: .showInviteDocuments)) ?? defaults.showInviteDocuments
        maraudersMapUnlocked = (try? c.decode(Bool.self, forKey: .maraudersMapUnlocked)) ?? defaults.maraudersMapUnlocked
        maraudersMapAudioClip = (try? c.decode(String.self, forKey: .maraudersMapAudioClip)) ?? defaults.maraudersMapAudioClip
        maraudersMapCustomAudioPath = try? c.decode(String.self, forKey: .maraudersMapCustomAudioPath)
        hiddenCalendarEventIDs = (try? c.decode([String].self, forKey: .hiddenCalendarEventIDs)) ?? defaults.hiddenCalendarEventIDs
        hiddenCalendarEventSourceHints = (try? c.decode(
            [String: String].self,
            forKey: .hiddenCalendarEventSourceHints
        )) ?? defaults.hiddenCalendarEventSourceHints
        disabledCalendarIDs = (try? c.decode([String].self, forKey: .disabledCalendarIDs)) ?? defaults.disabledCalendarIDs
        calendarMeetingLinksOnly = (try? c.decode(Bool.self, forKey: .calendarMeetingLinksOnly)) ?? defaults.calendarMeetingLinksOnly
        enablePostProcessor = (try? c.decode(Bool.self, forKey: .enablePostProcessor)) ?? defaults.enablePostProcessor
        quilBackend = TranscriptCleanupBackendOption
            .resolved((try? c.decode(String.self, forKey: .quilBackend)) ?? defaults.quilBackend)
            .backend
        let decodedQuilModel = (try? c.decode(String.self, forKey: .quilModel)) ?? defaults.quilModel
        quilModel = quilBackend == TranscriptCleanupBackendOption.local.backend
            && !PostProcessorOption.resolve(id: decodedQuilModel).supportsQuil
            ? PostProcessorOption.defaultQuilOption.id
            : decodedQuilModel
        postProcessorBackend = TranscriptCleanupBackendOption
            .resolved(try? c.decode(String.self, forKey: .postProcessorBackend))
            .backend
        postProcessorGemmaModel = Gemma4LiteRTModel
            .resolved(try? c.decode(String.self, forKey: .postProcessorGemmaModel))
            .repoID
        activePostProcessorId = (try? c.decode(String.self, forKey: .activePostProcessorId)) ?? defaults.activePostProcessorId
        if [PostProcessorOption.legacyV2.id, PostProcessorOption.finetunedV3.id].contains(activePostProcessorId) {
            activePostProcessorId = PostProcessorOption.defaultOption.id
        }
        postProcessorChatGPTModel = SummaryModelPreset.supportedChatGPTModel(
            SummaryModelPreset.migratedFromGPT55(
                (try? c.decode(String.self, forKey: .postProcessorChatGPTModel)) ?? defaults.postProcessorChatGPTModel
            )
        )
        postProcessorOpenAIModel = SummaryModelPreset.migratedFromGPT55(
            (try? c.decode(String.self, forKey: .postProcessorOpenAIModel)) ?? defaults.postProcessorOpenAIModel
        )
        postProcessorAnthropicModel = (try? c.decode(String.self, forKey: .postProcessorAnthropicModel)) ?? defaults.postProcessorAnthropicModel
        postProcessorGeminiModel = (try? c.decode(String.self, forKey: .postProcessorGeminiModel)) ?? defaults.postProcessorGeminiModel
        transcriptCleanupReasoningEffort = try? c.decode(
            ReasoningEffort.self,
            forKey: .transcriptCleanupReasoningEffort
        )
        postProcessorOpenRouterModel = (try? c.decode(String.self, forKey: .postProcessorOpenRouterModel)) ?? defaults.postProcessorOpenRouterModel
        postProcessorOllamaModel = (try? c.decode(String.self, forKey: .postProcessorOllamaModel)) ?? defaults.postProcessorOllamaModel
        postProcessorLMStudioModel = (try? c.decode(String.self, forKey: .postProcessorLMStudioModel)) ?? defaults.postProcessorLMStudioModel
        postProcessorCustomLLMModel = (try? c.decode(String.self, forKey: .postProcessorCustomLLMModel)) ?? defaults.postProcessorCustomLLMModel
        dictationAppFormattingRules = (try? c.decode(LossyConfigEntries<DictationAppFormattingRule>.self, forKey: .dictationAppFormattingRules).values) ?? []
        dictationFormattingTemplates = (try? c.decode(LossyConfigEntries<DictationFormattingTemplate>.self, forKey: .dictationFormattingTemplates).values) ?? []
        dictationFormattingSetupDismissed = (try? c.decode(Bool.self, forKey: .dictationFormattingSetupDismissed)) ?? false
        customTranscriptCleanupPrompts = (try? c.decode([CustomTranscriptCleanupPrompt].self, forKey: .customTranscriptCleanupPrompts)) ?? defaults.customTranscriptCleanupPrompts
        activeTranscriptCleanupPromptId = (try? c.decode(String.self, forKey: .activeTranscriptCleanupPromptId)) ?? defaults.activeTranscriptCleanupPromptId
        postProcessorSystemPrompt = (try? c.decode(String.self, forKey: .postProcessorSystemPrompt)) ?? defaults.postProcessorSystemPrompt
        if TranscriptCleanupPrompts.resolve(id: activeTranscriptCleanupPromptId, custom: customTranscriptCleanupPrompts).id != activeTranscriptCleanupPromptId {
            activeTranscriptCleanupPromptId = defaults.activeTranscriptCleanupPromptId
            postProcessorSystemPrompt = defaults.postProcessorSystemPrompt
        }
        timeTurnerPauseOnInactivity = (try? c.decode(Bool.self, forKey: .timeTurnerPauseOnInactivity)) ?? true
        timeTurnerEnabled = (try? c.decode(Bool.self, forKey: .timeTurnerEnabled)) ?? false
        timeTurnerCaptureScope = (try? c.decode(String.self, forKey: .timeTurnerCaptureScope)) ?? "focused"
        timeTurnerSelectedDisplays = (try? c.decode([String: String].self, forKey: .timeTurnerSelectedDisplays)) ?? [:]
        timeTurnerInterval = (try? c.decode(String.self, forKey: .timeTurnerInterval)) ?? "10"
        timeTurnerBudget = (try? c.decode(String.self, forKey: .timeTurnerBudget)) ?? "10"
        timeTurnerScreenshotRetention = (try? c.decode(String.self, forKey: .timeTurnerScreenshotRetention)) ?? "7"
        timeTurnerHistoryRetention = (try? c.decode(String.self, forKey: .timeTurnerHistoryRetention)) ?? "30"
        recapModelSelection = try? c.decode(FeatureTextModelSelection.self, forKey: .recapModelSelection)
        recapSchedule = (try? c.decode(String.self, forKey: .recapSchedule)) ?? "off"
        recapScheduleHour = (try? c.decode(String.self, forKey: .recapScheduleHour)) ?? "8"
        recapIncludeMeetings = (try? c.decode(Bool.self, forKey: .recapIncludeMeetings)) ?? true
        recapIncludeDictations = (try? c.decode(Bool.self, forKey: .recapIncludeDictations)) ?? false
        recapIncludeCommands = (try? c.decode(Bool.self, forKey: .recapIncludeCommands)) ?? false
        recapIncludeQuill = (try? c.decode(Bool.self, forKey: .recapIncludeQuill)) ?? false
        recapIncludeAutoType = (try? c.decode(Bool.self, forKey: .recapIncludeAutoType)) ?? false
        recapIncludeChat = (try? c.decode(Bool.self, forKey: .recapIncludeChat)) ?? false
        recapIncludeVidshots = (try? c.decode(Bool.self, forKey: .recapIncludeVidshots)) ?? false
        timeTurnerExcludedApps = (try? c.decode(String.self, forKey: .timeTurnerExcludedApps)) ?? ""
        timeTurnerExcludedDomains = try Self.decodeExcludedDomains(from: c)
        enableScreenContext = (try? c.decode(Bool.self, forKey: .enableScreenContext)) ?? defaults.enableScreenContext
        enableDictationOCRContext = (try? c.decode(Bool.self, forKey: .enableDictationOCRContext)) ?? defaults.enableDictationOCRContext
        autoTypeSuggestionLength = (try? c.decode(AutoTypeSuggestionLength.self, forKey: .autoTypeSuggestionLength)) ?? defaults.autoTypeSuggestionLength
        autoTypeFrequency = (try? c.decode(AutoTypeFrequency.self, forKey: .autoTypeFrequency)) ?? defaults.autoTypeFrequency
        autoTypeCompleteWords = (try? c.decode(Bool.self, forKey: .autoTypeCompleteWords)) ?? defaults.autoTypeCompleteWords
        autoTypeWordPause = (try? c.decode(AutoTypeWordPause.self, forKey: .autoTypeWordPause)) ?? defaults.autoTypeWordPause
        autoTypeDisabledApps = (try? c.decode([String].self, forKey: .autoTypeDisabledApps)) ?? defaults.autoTypeDisabledApps
        autoTypeUseScreenContext = (try? c.decode(Bool.self, forKey: .autoTypeUseScreenContext)) ?? defaults.autoTypeUseScreenContext
        autoTypeModel = (try? c.decode(AutoTypeModel.self, forKey: .autoTypeModel)) ?? defaults.autoTypeModel
        useCoreAudioTap = (try? c.decode(Bool.self, forKey: .useCoreAudioTap)) ?? defaults.useCoreAudioTap
        enableLiveStreamingPartials = (try? c.decode(Bool.self, forKey: .enableLiveStreamingPartials)) ?? defaults.enableLiveStreamingPartials
        meetingLiveCaptionBackend = MeetingLiveCaptionBackend
            .resolved(try? c.decode(String.self, forKey: .meetingLiveCaptionBackend))
            .rawValue
        showMeetingTranscriptOnIndicatorHover = (try? c.decode(Bool.self, forKey: .showMeetingTranscriptOnIndicatorHover)) ?? defaults.showMeetingTranscriptOnIndicatorHover
        liveTranscriptOrder = (try? c.decode(LiveTranscriptOrder.self, forKey: .liveTranscriptOrder)) ?? defaults.liveTranscriptOrder
        meetingHookEnabled = (try? c.decode(Bool.self, forKey: .meetingHookEnabled)) ?? defaults.meetingHookEnabled
        meetingHookPath = (try? c.decode(String.self, forKey: .meetingHookPath)) ?? defaults.meetingHookPath
        meetingHookTimeoutSeconds = (try? c.decode(Int.self, forKey: .meetingHookTimeoutSeconds)) ?? defaults.meetingHookTimeoutSeconds
        autoExportMarkdownEnabled = (try? c.decode(Bool.self, forKey: .autoExportMarkdownEnabled)) ?? defaults.autoExportMarkdownEnabled
        autoExportMarkdownFolderPath = (try? c.decode(String.self, forKey: .autoExportMarkdownFolderPath)) ?? defaults.autoExportMarkdownFolderPath
        let decodedAutoExportMarkdownContent = (try? c.decode(String.self, forKey: .autoExportMarkdownContent)) ?? defaults.autoExportMarkdownContent
        autoExportMarkdownContent = MeetingExportContent(rawValue: decodedAutoExportMarkdownContent)?.rawValue ?? defaults.autoExportMarkdownContent
        let decodedAutoExportFileFormat = (try? c.decode(String.self, forKey: .autoExportFileFormat)) ?? defaults.autoExportFileFormat
        autoExportFileFormat = MeetingAutoExportFileFormat(rawValue: decodedAutoExportFileFormat)?.rawValue ?? defaults.autoExportFileFormat
        plannedCalendarFolders = (try? c.decode([String: LossyPlannedCalendarFolder].self, forKey: .plannedCalendarFolders))?
            .compactMapValues(\.value) ?? defaults.plannedCalendarFolders
        contributionPromptNextWordCount = try? c.decode(Int.self, forKey: .contributionPromptNextWordCount)
        contributionPromptNextMeetingCount = try? c.decode(Int.self, forKey: .contributionPromptNextMeetingCount)
        contributionGitHubStarClicked = (try? c.decode(Bool.self, forKey: .contributionGitHubStarClicked)) ?? defaults.contributionGitHubStarClicked
        contributionBuyMeCoffeeClicked = (try? c.decode(Bool.self, forKey: .contributionBuyMeCoffeeClicked)) ?? defaults.contributionBuyMeCoffeeClicked
        contributionTweetClicked = (try? c.decode(Bool.self, forKey: .contributionTweetClicked)) ?? defaults.contributionTweetClicked
        contributionLinkedInClicked = (try? c.decode(Bool.self, forKey: .contributionLinkedInClicked)) ?? defaults.contributionLinkedInClicked
        reconcileOptionalShortcuts()
    }

    /// Disabled factory shortcuts yield to dictation and active owners. Custom bindings stay available for repair.
    mutating func reconcileOptionalShortcuts() {
        for shortcut in OptionalShortcut.all {
            let keyPath = shortcut.target.keyPath
            let key = self[keyPath: keyPath]
            if key == .unassigned {
                self[keyPath: shortcut.enabled] = false
                continue
            }
            guard !self[keyPath: shortcut.enabled], key == shortcut.defaultKey else { continue }
            func overlaps(_ other: HotkeyConfig, owner: ShortcutAssignment) -> Bool {
                if shortcut.target == .feedbackCapture || owner == .feedbackCapture {
                    return ShortcutHotkeyPolicy.feedbackCaptureHotkeysConflict(key, other)
                }
                return ShortcutHotkeyPolicy.hotkeysConflict(key, other)
            }
            let activeConflict = overlaps(dictationHotkey, owner: .dictation) || OptionalShortcut.all.contains { owner in
                self[keyPath: owner.enabled] && overlaps(self[keyPath: owner.target.keyPath], owner: owner.target)
            }
            if activeConflict {
                self[keyPath: keyPath] = .unassigned
            } else if key.isCombination, case .custom(let paste) = pasteShortcut,
                      ShortcutHotkeyPolicy.hotkeysConflict(key, paste.hotkey) {
                self[keyPath: keyPath] = .unassigned
            }
        }
    }

    var resolvedCohereLanguage: CohereTranscribeLanguage {
        CohereTranscribeLanguage.resolved(cohereLanguage)
    }

    var resolvedTinyASRPack: TinyASRPack {
        TinyASRPackCatalog.pack(id: tinyASRPack) ?? TinyASRPackCatalog.defaultPack
    }

    var resolvedTinyASRLanguage: String? {
        TinyASRBackend.resolveLanguageOverride(tinyASRLanguage, for: resolvedTinyASRPack)
    }

    var resolvedDictationProvider: DictationProvider {
        DictationProvider.resolved(dictationProvider)
    }

    var resolvedBodhanOutputMode: BodhanOutputMode { BodhanOutputMode.resolved(bodhanOutputMode) }

    var resolvedBodhanLanguage: BodhanLanguage {
        BodhanLanguage.resolved(bodhanLanguage)
    }

    var resolvedNemotron35Language: Nemotron35Language {
        Nemotron35Language.resolved(nemotron35Language)
    }

    var resolvedWhisperLanguage: WhisperKitLanguage {
        WhisperKitLanguage.resolved(whisperLanguage)
    }

    var resolvedQwen3AsrLanguage: Qwen3AsrLanguage {
        Qwen3AsrLanguage.resolved(qwen3AsrLanguage)
    }

    var resolvedParakeetLanguage: ParakeetLanguage {
        ParakeetLanguage.resolved(parakeetLanguage)
    }

    var resolvedAppleSpeechLanguage: String {
        AppleSpeechLanguageOption.normalize(appleSpeechLanguage)
    }

    var resolvedMeetingLiveCaptionBackend: MeetingLiveCaptionBackend {
        MeetingLiveCaptionBackend.resolved(meetingLiveCaptionBackend)
    }

    func finalMeetingBackend(selected: BackendOption) -> BackendOption {
        guard enableLiveStreamingPartials else { return selected }
        return resolvedMeetingLiveCaptionBackend.finalTranscriptBackend ?? selected
    }

    var resolvedOnboardingUseCase: OnboardingUseCase {
        OnboardingUseCase.resolved(onboardingUseCase)
    }

    var resolvedAutoExportMarkdownContent: MeetingExportContent {
        MeetingExportContent.resolved(autoExportMarkdownContent)
    }

    var resolvedAutoExportFileFormat: MeetingAutoExportFileFormat {
        MeetingAutoExportFileFormat.resolved(autoExportFileFormat)
    }

    var resolvedMeetingRecordingFileFormat: MeetingRecordingFileFormat {
        MeetingRecordingFileFormat.resolved(meetingRecordingFileFormat)
    }
}

struct WindowFrame: Codable, Equatable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double
}

struct CGPointCodable: Codable, Equatable {
    let x: Double
    let y: Double

    init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    init(from decoder: Decoder) throws {
        if var arrayContainer = try? decoder.unkeyedContainer() {
            let x = try arrayContainer.decode(Double.self)
            let y = try arrayContainer.decode(Double.self)
            self.init(x: x, y: y)
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            x: try container.decode(Double.self, forKey: .x),
            y: try container.decode(Double.self, forKey: .y)
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(x, forKey: .x)
        try container.encode(y, forKey: .y)
    }

    enum CodingKeys: String, CodingKey {
        case x, y
    }
}

enum DictationState: String {
    case idle
    case preparing
    case recording
    case transcribing
}

extension AppConfig {
    var timeTurnerRetentionPolicy: VisualMemoryRetentionPolicy {
        VisualMemoryRetentionPolicy(screenshotDays: timeTurnerScreenshotRetention == "forever" ? nil : (Int(timeTurnerScreenshotRetention) ?? 7),
            historyDays: timeTurnerHistoryRetention == "forever" ? nil : (Int(timeTurnerHistoryRetention) ?? 30),
            mediaBudgetBytes: min(max(Int64(timeTurnerBudget) ?? 10, 0), Int64.max / 1_000_000_000) * 1_000_000_000)
    }
}
