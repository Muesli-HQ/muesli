import Foundation

struct MarketingVersion: Comparable, Equatable {
    let components: [Int]

    init?(_ value: String) {
        let numericPrefix = value.split(separator: "-", maxSplits: 1).first ?? Substring(value)
        let parts = numericPrefix.split(separator: ".", omittingEmptySubsequences: false)
        guard !parts.isEmpty,
              parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) else {
            return nil
        }
        var parsedComponents: [Int] = []
        parsedComponents.reserveCapacity(parts.count)
        for part in parts {
            guard let component = Int(part) else { return nil }
            parsedComponents.append(component)
        }
        components = parsedComponents
    }

    static func == (lhs: MarketingVersion, rhs: MarketingVersion) -> Bool {
        !(lhs < rhs) && !(rhs < lhs)
    }

    static func < (lhs: MarketingVersion, rhs: MarketingVersion) -> Bool {
        let count = max(lhs.components.count, rhs.components.count)
        for index in 0..<count {
            let left = index < lhs.components.count ? lhs.components[index] : 0
            let right = index < rhs.components.count ? rhs.components[index] : 0
            if left != right { return left < right }
        }
        return false
    }
}

enum FeatureTourTarget: String, Hashable {
    case spokenShortcuts, modelSearch, excludedWebsites, dictationRecordings
    case mcpConnections = "settings.mcpConnections"
    case meetingContext = "settings.meetingContext"
    case calendarMenu
    case chatSidebar
    case timeTurnerSidebar
    case vidshotsSidebar
    case searchSidebar
    case liveDictation
    case autoTypeSettings = "cotypistSettings"
    case appFormatting
    case cleanupModels
    case recordingIndicatorStyle
    case computerUseShortcut
    case meetingSummaryProvider
    case meetingRetranscription
    case dictationRecordingMode
    case quillSettings
    case dictationProviderSetting
    case parakeetFamilyCard
    case bodhanFlexCard
    case timelineSidebar
    case timelineApplications
    case appleSpeechCard
    case meetingPeople
    case timelineFilters
    case modelLibrary
    case insightsEntry
    case dictionarySuggestions
    case meetingsSidebar
    case granolaImport
    case liveCaptionsSetting
    case cloudCleanupSetting
    case streamingModels
    case experimentalModels
    case tinyASRCard
    case dictationSounds = "settings.dictationSounds"

    var navigationRoute: FeatureTourNavigationRoute {
        switch self {
        case .mcpConnections, .excludedWebsites, .quillSettings, .autoTypeSettings:
            return .settings(.experimental)
        case .dictationRecordings, .dictationProviderSetting, .cloudCleanupSetting, .liveDictation, .appFormatting:
            return .settings(.dictation)
        case .chatSidebar:
            return .tab(.meetingChat)
        case .timeTurnerSidebar:
            return .tab(.timeTurner)
        case .vidshotsSidebar:
            return .tab(.vidshots)
        case .searchSidebar:
            return .tab(.timeline)
        case .cleanupModels:
            return .models(.postProcessing)
        case .calendarMenu, .recordingIndicatorStyle, .dictationSounds:
            return .settings(.appearance)
        case .computerUseShortcut, .dictationRecordingMode:
            return .tab(.shortcuts)
        case .meetingRetranscription:
            return .meetingRetranscription
        case .liveCaptionsSetting, .meetingSummaryProvider, .meetingContext:
            return .settings(.meetings)
        case .timelineSidebar, .timelineFilters, .insightsEntry:
            return .tab(.timeline)
        case .timelineApplications:
            return .timelineApplications
        case .spokenShortcuts, .dictionarySuggestions:
            return .tab(.dictionary)
        case .meetingsSidebar, .granolaImport:
            return .meetingsBrowser
        case .meetingPeople:
            return .meetingPeople
        case .modelSearch, .modelLibrary, .appleSpeechCard, .parakeetFamilyCard, .bodhanFlexCard, .experimentalModels, .tinyASRCard:
            return .models(.dictation)
        case .streamingModels:
            return .models(.streaming)
        }
    }

    var modelsCategory: ModelsCategory? {
        guard case let .models(category) = navigationRoute else { return nil }
        return category
    }
}

enum FeatureTourNavigationRoute: Equatable {
    case settings(SettingsPane)
    case tab(DashboardTab)
    case models(ModelsCategory)
    case timelineApplications
    case meetingsBrowser
    case meetingPeople
    case meetingRetranscription
}

enum FeatureTourIcon: Equatable {
    case symbol(String)
    case quill
    case timeTurner
    case vidshot
}

enum FeatureTourLiveDemo: String, Equatable, CaseIterable {
    case speakerIdentification
    case batchAudioImport
    case fasterMetalModels
    case tinyASRMultilingual
    case canvasLiveDictation
    case cursorAwareFormatting
    case dictationIndicatorAndSounds
}

struct FeatureTourStep: Identifiable, Equatable {
    let id: String
    let eyebrow: String
    let title: String
    let message: String
    let icon: FeatureTourIcon
    let target: FeatureTourTarget?
    var poster: String? = nil
    var liveDemo: FeatureTourLiveDemo? = nil
}

struct FeatureTour: Equatable {
    let version: String
    var posterSubdirectory: String = "Tour087"
    let steps: [FeatureTourStep]

    var displayVersion: String {
        guard let marketingVersion = MarketingVersion(version) else { return version }
        var components = marketingVersion.components
        while components.count > 2, components.last == 0 {
            components.removeLast()
        }
        return components.map(String.init).joined(separator: ".")
    }
}

extension AppState {
    var activeFeatureTourTarget: FeatureTourTarget? {
        guard let activeFeatureTour,
              activeFeatureTour.steps.indices.contains(featureTourStepIndex) else { return nil }
        return activeFeatureTour.steps[featureTourStepIndex].target
    }
}

enum FeatureTourCatalog {
    static let latest = FeatureTour(version: "0.8.9", steps: [
        FeatureTourStep(
            id: "tinyasr-multilingual",
            eyebrow: "MODELS",
            title: "Offline speech in 75 languages",
            message: "Download TinyASR packs for fast, private dictation, meetings, and streaming across 75 languages—with automatic local language detection.",
            icon: .symbol("globe"),
            target: .tinyASRCard,
            liveDemo: .tinyASRMultilingual
        ),
        FeatureTourStep(
            id: "canvas-live-dictation",
            eyebrow: "DICTATIONS",
            title: "Live dictation in more apps & models",
            message: "With Local dictation and a supported model such as TinyASR, Cohere, Parakeet, Bodhan, or Whisper, turn on live dictation to watch words stream in inside browsers, Docs, Notion, and more.",
            icon: .symbol("text.cursor"),
            target: .liveDictation,
            liveDemo: .canvasLiveDictation
        ),
        FeatureTourStep(
            id: "cursor-aware-formatting",
            eyebrow: "DICTATIONS",
            title: "Formatting that fits your cursor",
            message: "muesli reads nearby text around your cursor so dictated words match capitalization, spacing, and punctuation automatically—even mid-sentence.",
            icon: .symbol("text.badge.checkmark"),
            target: .appFormatting,
            liveDemo: .cursorAwareFormatting
        ),
        FeatureTourStep(
            id: "solid-pill-and-sounds",
            eyebrow: "DICTATION UX",
            title: "Crisper indicator, paste notices & sounds",
            message: "Solid dictation pills now use deepened accent surfaces with crisp white waveforms on every preset. Plus clipboard fallback notices and custom start/stop sounds in Settings → Appearance.",
            icon: .symbol("waveform.circle.fill"),
            target: .dictationSounds,
            liveDemo: .dictationIndicatorAndSounds
        ),
    ])

    static let release088 = FeatureTour(version: "0.8.8", steps: [
        FeatureTourStep(
            id: "speaker-identification",
            eyebrow: "MEETINGS",
            title: "Identify speakers automatically",
            message: "Turn on Meeting Context (which shares on-device screen context with dictation) to match call speakers with names from your call window, Calendar, and Contacts. Click any speaker label to rename, revert, or link them to People.",
            icon: .symbol("person.2.wave.2"),
            target: .meetingContext,
            liveDemo: .speakerIdentification
        ),
        FeatureTourStep(
            id: "batch-audio-import",
            eyebrow: "MEETINGS",
            title: "Import multiple recordings at once",
            message: "Select multiple audio files, or drag them from Finder onto Meetings, to transcribe them back to back into separate meetings in your current folder.",
            icon: .symbol("square.and.arrow.down.on.square"),
            target: .granolaImport,
            liveDemo: .batchAudioImport
        ),
        FeatureTourStep(
            id: "faster-metal-models",
            eyebrow: "MODELS",
            title: "Faster, lighter local models",
            message: "Native Apple Silicon Metal engines now speed up dictation and cleanup across Bodhan, Cleanup Lite, Pro Cleanup, and LFM3, with faster, lower-memory Cohere, muesli Pro, and muesli Lite on macOS 26+.",
            icon: .symbol("bolt.fill"),
            target: .modelLibrary,
            liveDemo: .fasterMetalModels
        ),
    ])

    static let release087 = FeatureTour(version: "0.8.7", posterSubdirectory: "Tour087", steps: [
        FeatureTourStep(id: "meeting-note-images", eyebrow: "MEETING NOTES", title: "Paste images into meeting notes",
                        message: "Paste a diagram or screenshot into your written notes. Select the image and drag its bottom-right corner to resize it.",
                        icon: .symbol("photo"), target: .meetingsSidebar, poster: "notes"),
        FeatureTourStep(id: "dictation-recordings", eyebrow: "DICTATIONS", title: "Replay and retranscribe a dictation",
                        message: "Turn on Keep long dictation recordings and choose a minimum duration. In dictation history, play saved audio or choose Retranscribe with… to replace the transcript using a downloaded model.",
                        icon: .symbol("waveform"), target: .dictationRecordings, poster: "recordings"),
        FeatureTourStep(id: "spoken-shortcuts", eyebrow: "VOCABULARY", title: "Create a spoken shortcut",
                        message: "Give a phrase its own replacement. Say “studio link” to insert a full address when you dictate.",
                        icon: .symbol("text.quote"), target: .spokenShortcuts, poster: "shortcuts"),
        FeatureTourStep(id: "new-speech-models", eyebrow: "MODELS", title: "New models to download",
                        message: "Explore new and updated speech models for dictation, speaker-labeled meeting transcripts, and translation. Choose the ones you want to download.",
                        icon: .symbol("arrow.down.circle"), target: .modelLibrary, poster: "downloads"),
        FeatureTourStep(id: "model-search", eyebrow: "DICTATION MODELS", title: "Find a model by dialect",
                        message: "Search by input language or dialect. Try “Sichuan” to find a model that lists it.",
                        icon: .symbol("magnifyingglass"), target: .modelSearch, poster: "models"),
        FeatureTourStep(id: "chat-and-cli-settings", eyebrow: "SETTINGS", title: "Change settings from Chat or the CLI",
                        message: "Ask Chat to change a preference like dictation activation delay, or use the bundled muesli-cli settings command. Both update the same setting.",
                        icon: .symbol("slider.horizontal.3"), target: .chatSidebar, poster: "chat-settings"),
        FeatureTourStep(id: "mcp-connections", eyebrow: "CHAT", title: "Bring your MCP servers into Chat",
                        message: "Import a server from Codex or Claude Code, inspect and enable its tools, then select its @mention for one message. Tool arguments can include meeting details.",
                        icon: .symbol("puzzlepiece.extension"), target: .mcpConnections, poster: "mcp"),
        FeatureTourStep(id: "calendar-menu", eyebrow: "MEETINGS", title: "Join from the menu bar",
                        message: "Open a calendar meeting in the menu bar to join, start a recording, or open a document linked in the invite.",
                        icon: .symbol("calendar"), target: .calendarMenu, poster: "calendar"),
        FeatureTourStep(id: "timeline-todos", eyebrow: "TIMELINE", title: "Finish recap to-dos from Timeline",
                        message: "When a Time Turner recap has open to-dos, they appear on Timeline. Complete a task there or open its linked recap for context.",
                        icon: .timeTurner, target: .timelineSidebar, poster: "todos"),
        FeatureTourStep(id: "excluded-websites", eyebrow: "TIME TURNER", title: "Exclude websites from screen history",
                        message: "After setting up Time Turner, add a domain to skip future screenshots and searchable text from that site and its subdomains. Earlier history stays available.",
                        icon: .timeTurner, target: .excludedWebsites, poster: "websites"),
    ])

    static func forVersion(_ version: String) -> FeatureTour {
        guard let current = MarketingVersion(version) else { return release086 }
        if let latestVersion = MarketingVersion(latest.version), current >= latestVersion {
            return latest
        }
        if let v088 = MarketingVersion(release088.version), current >= v088 {
            return release088
        }
        if let v087 = MarketingVersion(release087.version), current >= v087 {
            return release087
        }
        return release086
    }

    static var release086: FeatureTour {
        FeatureTour(version: "0.8.6", steps: [
            FeatureTourStep(
                id: "granola-import",
                eyebrow: "GRANOLA IMPORT",
                title: "Import your Granola conversations",
                message: "Bring meeting notes, summaries and transcripts from a Granola ZIP or CSV export into muesli. Open Meetings → Import → Granola… to preview your meetings before importing.",
                icon: .symbol("square.and.arrow.down"),
                target: .granolaImport
            ),
            FeatureTourStep(
                id: "vidshots",
                eyebrow: "VIDSHOTS",
                title: "Show it with a Vidshot",
                message: "Record a window or screen region with spoken narration. Revisit the recording and transcript in Vidshots. Enable Vidshot in Settings → Experimental to get started.",
                icon: .vidshot,
                target: .vidshotsSidebar
            ),
            FeatureTourStep(
                id: "ask-meetings",
                eyebrow: "CHAT",
                title: "Ask your meetings",
                message: "Chat with saved meetings and referenced documents. Use on-device Gemma 4 or your preferred AI provider, attach meetings with @, and follow meeting citations to their source.",
                icon: .symbol("bubble.left.and.bubble.right"),
                target: .chatSidebar
            ),
            FeatureTourStep(
                id: "time-turner",
                eyebrow: "EXPERIMENTAL",
                title: "Revisit your day with Time Turner",
                message: "Browse and search captured screen text and screenshots in Time Turner. Capture is off by default; enable it in Settings → Experimental. Screen history stays on this Mac. Generating a recap sends sampled text to your selected Meetings provider.",
                icon: .timeTurner,
                target: .timeTurnerSidebar
            ),
            FeatureTourStep(
                id: "live-dictation",
                eyebrow: "HANDS-FREE DICTATION",
                title: "Words as you speak",
                message: "With a supported local model, turn on “Watch text appear during hands-free mode” in Settings → Dictations. See words appear as you speak; enabled cleanup runs when you stop.",
                icon: .symbol("waveform"),
                target: .liveDictation
            ),
            FeatureTourStep(
                id: "quill-assistant",
                eyebrow: "QUILL",
                title: "Your spoken assistant",
                message: "Ask a question, follow up, or ask Quill to rewrite selected text. Answers appear in the notch; explicit editing requests can update your text. Configure Quill in Settings → Experimental. Hosted models receive the context needed for your request.",
                icon: .quill,
                target: .quillSettings
            ),
            FeatureTourStep(
                id: "cotypist",
                eyebrow: "EXPERIMENTAL",
                title: "A little help with your next words",
                message: "AutoType suggests text as you type, using an on-device model. Set it up in Settings → Experimental, then use Tab to accept a suggestion or Option + Right Arrow to accept one word.",
                icon: .symbol("text.cursor"),
                target: .autoTypeSettings
            ),
            FeatureTourStep(
                id: "app-formatting",
                eyebrow: "APP FORMATTING",
                title: "Dictation that fits each app",
                message: "Choose a writing style for each app in Settings → Dictations → App Formatting. Customize capitalization and the final period, or reuse a saved template. Your rules apply when you dictate into that app.",
                icon: .symbol("textformat"),
                target: .appFormatting
            ),
            FeatureTourStep(
                id: "meeting-screen-recording",
                eyebrow: "MEETINGS",
                title: "Keep the screen with your meeting",
                message: "During a meeting, open the recording controls and choose Record Screen… Select a window or display and confirm. The video is saved locally with the meeting; recording starts only when you choose it.",
                icon: .symbol("record.circle"),
                target: .meetingsSidebar
            ),
            FeatureTourStep(
                id: "global-search",
                eyebrow: "SEARCH",
                title: "One search across muesli",
                message: "Use Search in the sidebar or press ⌘F to find saved dictations, meetings, chats, writing history and Time Turner screen text. Filter by type, date or app, then open a result at its source.",
                icon: .symbol("magnifyingglass"),
                target: .searchSidebar
            ),
            FeatureTourStep(
                id: "asr-models",
                eyebrow: "LOCAL TRANSCRIPTION",
                title: "More models to try",
                message: "Explore Parakeet Redux and Phonon-2.5 for multilingual transcription, or try MedASR for English medical dictation. Download and compare them in Models → Dictation. MedASR requires acceptance of Google’s model terms.",
                icon: .symbol("cpu"),
                target: .modelLibrary
            ),
            FeatureTourStep(
                id: "cleanup-updates",
                eyebrow: "CLEANUP MODELS",
                title: "Better cleanup, easier updates",
                message: "Try the updated muesli Cleanup Lite and Pro Cleanup — Qwen 3.5 models. In Models → Cleanup, an Update button appears when an installed model has a newer release. Choose when to download it; your current model stays available until the update finishes.",
                icon: .symbol("sparkles"),
                target: .cleanupModels
            )
        ])
    }
}

enum FeatureTourPresentationPolicy {
    static func shouldPresentAutomatically(
        currentVersion: String,
        previousVersion: String?,
        lastPresentedTourVersion: String?,
        hasCompletedOnboarding: Bool,
        tour: FeatureTour
    ) -> Bool {
        guard hasCompletedOnboarding,
              let current = MarketingVersion(currentVersion),
              let target = MarketingVersion(tour.version),
              current >= target else {
            return false
        }

        let lastPresented = lastPresentedTourVersion.flatMap(MarketingVersion.init)
        if let lastPresented, lastPresented >= target {
            return false
        }

        guard let previousVersion else {
            // A completed onboarding with no version marker identifies an
            // existing install rather than a fresh install.
            return true
        }
        guard let previous = MarketingVersion(previousVersion) else { return true }
        if previous < target {
            return true
        }

        // Prerelease builds can share a marketing version even when a newer
        // walkthrough first ships between those builds. A prior tour marker
        // distinguishes that upgrade from a fresh install at the same version.
        return previous == target && lastPresented != nil
    }
}

final class FeatureTourStore {
    private enum Key {
        static let lastLaunchedVersion = "featureTour.lastLaunchedVersion"
        static let lastPresentedVersion = "featureTour.lastPresentedVersion"
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func automaticTour(
        currentVersion: String,
        hasCompletedOnboarding: Bool,
        canPresent: Bool,
        tour: FeatureTour = FeatureTourCatalog.latest
    ) -> FeatureTour? {
        if !hasCompletedOnboarding {
            defaults.set(currentVersion, forKey: Key.lastLaunchedVersion)
            return nil
        }

        // Permission-repair onboarding owns the foreground. Leave the previous
        // version untouched so the tour remains eligible on the next healthy launch.
        guard canPresent else { return nil }

        let shouldPresent = FeatureTourPresentationPolicy.shouldPresentAutomatically(
            currentVersion: currentVersion,
            previousVersion: defaults.string(forKey: Key.lastLaunchedVersion),
            lastPresentedTourVersion: defaults.string(forKey: Key.lastPresentedVersion),
            hasCompletedOnboarding: true,
            tour: tour
        )
        defaults.set(currentVersion, forKey: Key.lastLaunchedVersion)
        return shouldPresent ? tour : nil
    }

    func markOffered(_ tour: FeatureTour) {
        defaults.set(tour.version, forKey: Key.lastPresentedVersion)
    }
}

/// Which visible Dictations control owns the `.liveDictation` tour spotlight
/// when the live toggle itself is not mounted.
enum LiveDictationTourTarget: Equatable {
    case toggle
    case model
    case provider

    static func resolve(isLocalProvider: Bool, supportsLiveDictation: Bool) -> Self {
        guard isLocalProvider else { return .provider }
        return supportsLiveDictation ? .toggle : .model
    }
}

/// A scroll belongs to one tour target and its destination pane, never an old onAppear.
struct SettingsTourScrollRequest: Equatable {
    let target: FeatureTourTarget?
    let pane: SettingsPane

    static let timeTurnerSetupID = "settings.timeTurner.setup"
    static let liveDictationModelID = "settings.liveDictation.model"

    func scrollID(
        timeTurnerEnabled: Bool,
        liveDictationTarget: LiveDictationTourTarget = .toggle
    ) -> String? {
        if scrollTarget == .excludedWebsites && !timeTurnerEnabled { return Self.timeTurnerSetupID }
        if scrollTarget == .liveDictation {
            switch liveDictationTarget {
            case .toggle: return FeatureTourTarget.liveDictation.rawValue
            case .model: return Self.liveDictationModelID
            case .provider: return FeatureTourTarget.dictationProviderSetting.rawValue
            }
        }
        return scrollTarget?.rawValue
    }

    var scrollTarget: FeatureTourTarget? {
        guard let target, case .settings(let destination) = target.navigationRoute,
              destination == pane else { return nil }
        return target
    }
}


/// Category changes cancel old model-card scrolls, including rapid Next/Back.
struct ModelsTourScrollRequest: Equatable {
    let target: FeatureTourTarget?
    let category: ModelsCategory

    var scrollTarget: FeatureTourTarget? {
        guard let target, target.modelsCategory == category else { return nil }
        return target
    }
}


extension DashboardTab {
    var sidebarFeatureTourTarget: FeatureTourTarget? {
        switch self {
        case .timeline: .timelineSidebar
        case .meetings: .meetingsSidebar
        case .meetingChat: .chatSidebar
        case .vidshots: .vidshotsSidebar
        case .timeTurner: .timeTurnerSidebar
        default: nil
        }
    }
}
