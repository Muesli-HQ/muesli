import AppKit
import Foundation

/// Per-mode AI transcript cleanup override.
enum DictationModeCleanupBehavior: String, Codable, CaseIterable, Sendable {
    case inherit
    case enabled
    case disabled

    var label: String {
        switch self {
        case .inherit: "Default"
        case .enabled: "On"
        case .disabled: "Off"
        }
    }

    func effectiveEnabled(globalEnabled: Bool) -> Bool {
        switch self {
        case .inherit: globalEnabled
        case .enabled: true
        case .disabled: false
        }
    }
}

struct DictationModeAppTrigger: Codable, Equatable, Identifiable, Sendable {
    var bundleID: String
    var appName: String
    var id: String { bundleID }
}

struct DictationModeWebsiteTrigger: Codable, Equatable, Identifiable, Sendable {
    /// Canonical pattern produced by `DictationModeWebsiteMatcher.normalizePattern`.
    var pattern: String
    var id: String { pattern }
}

/// A named per-app / per-website dictation profile.
/// Prompt selection remains manual-only via `MuesliSettingsDefinitions.swift`.
struct DictationMode: Codable, Equatable, Identifiable, Sendable {
    var id: String = UUID().uuidString
    var name: String
    var isEnabled: Bool = true
    var apps: [DictationModeAppTrigger] = []
    var websites: [DictationModeWebsiteTrigger] = []
    var cleanup: DictationModeCleanupBehavior = .inherit
    var cleanupPromptPresetID: String?
    var formatting: DictationAppFormatting = .unchanged
    var formattingTemplateID: String?

    var hasEffectiveCustomization: Bool {
        cleanup != .inherit || cleanupPromptPresetID != nil || formatting != .unchanged
    }

    var singleApp: DictationModeAppTrigger? {
        apps.count == 1 && websites.isEmpty ? apps.first : nil
    }

    var singleWebsite: DictationModeWebsiteTrigger? {
        websites.count == 1 && apps.isEmpty ? websites.first : nil
    }

    var displayName: String {
        singleApp?.appName ?? singleWebsite?.pattern ?? (name.isEmpty ? "Untitled Profile" : name)
    }

    var triggerSummary: String {
        var parts: [String] = []
        if !apps.isEmpty {
            parts.append(apps.count == 1 ? "1 app" : "\(apps.count) apps")
        }
        if !websites.isEmpty {
            parts.append(websites.count == 1 ? "1 site" : "\(websites.count) sites")
        }
        return parts.isEmpty ? "No triggers yet" : parts.joined(separator: " · ")
    }

    func behaviorSummary(
        savedTemplates: [DictationFormattingTemplate],
        cleanupAvailable: Bool = true
    ) -> String {
        var parts: [String] = []
        switch cleanup {
        case .inherit:
            if cleanupPromptPresetID != nil && cleanupAvailable {
                parts.append("Custom prompt")
            }
        case .enabled:
            parts.append(cleanupAvailable ? "Cleanup on" : "Needs cleanup model")
        case .disabled:
            if cleanupAvailable {
                parts.append("Cleanup off")
            }
        }
        if formatting != .unchanged {
            let label = DictationFormattingTemplate.selected(
                for: DictationAppFormattingRule(
                    bundleID: "",
                    appName: "",
                    formatting: formatting,
                    templateID: formattingTemplateID
                ),
                saved: savedTemplates
            )?.name ?? "Custom formatting"
            parts.append(label)
        }
        return parts.isEmpty ? "Default" : parts.joined(separator: " · ")
    }

    init(
        id: String = UUID().uuidString,
        name: String,
        isEnabled: Bool = true,
        apps: [DictationModeAppTrigger] = [],
        websites: [DictationModeWebsiteTrigger] = [],
        cleanup: DictationModeCleanupBehavior = .inherit,
        cleanupPromptPresetID: String? = nil,
        formatting: DictationAppFormatting = .unchanged,
        formattingTemplateID: String? = nil
    ) {
        self.id = id
        self.name = name
        self.isEnabled = isEnabled
        self.apps = apps
        self.websites = websites
        self.cleanup = cleanup
        self.cleanupPromptPresetID = cleanupPromptPresetID
        self.formatting = formatting
        self.formattingTemplateID = formattingTemplateID
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        name = try c.decode(String.self, forKey: .name)
        isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        apps = (try? c.decode(LossyConfigEntries<DictationModeAppTrigger>.self, forKey: .apps).values) ?? []
        websites = (try? c.decode(LossyConfigEntries<DictationModeWebsiteTrigger>.self, forKey: .websites).values) ?? []
        cleanup = (try? c.decodeIfPresent(DictationModeCleanupBehavior.self, forKey: .cleanup)) ?? .inherit
        cleanupPromptPresetID = try? c.decodeIfPresent(String.self, forKey: .cleanupPromptPresetID)
        formatting = (try? c.decodeIfPresent(DictationAppFormatting.self, forKey: .formatting)) ?? .unchanged
        formattingTemplateID = try? c.decodeIfPresent(String.self, forKey: .formattingTemplateID)
    }
}

/// Website normalization and subdomain/path-segment prefix matching.
enum DictationModeWebsiteMatcher {
    struct MatchSpecificity: Comparable, Equatable, Sendable {
        let hasPath: Bool
        let pathLength: Int
        let hostLength: Int
        let hasPort: Bool

        static func < (lhs: Self, rhs: Self) -> Bool {
            if lhs.hasPath != rhs.hasPath { return !lhs.hasPath && rhs.hasPath }
            if lhs.pathLength != rhs.pathLength { return lhs.pathLength < rhs.pathLength }
            if lhs.hostLength != rhs.hostLength { return lhs.hostLength < rhs.hostLength }
            return !lhs.hasPort && rhs.hasPort
        }
    }

    struct ParsedPattern: Equatable, Sendable {
        let host: String
        let port: Int?
        let path: String

        var canonical: String {
            host + (port.map { ":\($0)" } ?? "") + path
        }
    }

    /// Accepts a hostname, host/path, or pasted HTTP(S) URL.
    /// Rejects wildcards, whitespace, credentials, non-HTTP(S) schemes, and invalid DNS labels.
    static func normalizePattern(_ input: String) -> String? {
        parsePattern(input)?.canonical
    }

    static func parse(_ input: String) -> ParsedPattern? {
        parsePattern(input)
    }

    static func parsePattern(_ input: String) -> ParsedPattern? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains(where: { $0.isWhitespace }),
              !trimmed.contains("\\"),
              !trimmed.contains("*") else { return nil }
        let candidate = trimmed.contains("://") ? trimmed : "https://" + trimmed
        guard let components = URLComponents(string: candidate),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              components.user == nil,
              components.password == nil,
              let rawHost = components.host else { return nil }

        if let port = components.port, !(1...65535).contains(port) {
            return nil
        }

        guard let host = normalizedHost(rawHost) else { return nil }
        let path = normalizedPath(components.percentEncodedPath)
        return ParsedPattern(host: host, port: components.port, path: path)
    }

    static func parseCapturedURL(_ rawURL: String) -> ParsedPattern? {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let rawHost = components.host else { return nil }

        if let port = components.port, !(1...65535).contains(port) {
            return nil
        }

        guard let host = normalizedHost(rawHost) else { return nil }
        let path = normalizedPath(components.percentEncodedPath)
        return ParsedPattern(host: host, port: components.port, path: path)
    }

    static func matchSpecificity(pattern: String, against rawURL: String) -> MatchSpecificity? {
        guard let parsedPattern = parsePattern(pattern),
              let parsedURL = parseCapturedURL(rawURL) else { return nil }
        guard parsedURL.host == parsedPattern.host || parsedURL.host.hasSuffix("." + parsedPattern.host) else {
            return nil
        }
        if let requiredPort = parsedPattern.port, parsedURL.port != requiredPort {
            return nil
        }
        if !parsedPattern.path.isEmpty {
            let matchesPath = parsedURL.path == parsedPattern.path
                || parsedURL.path.hasPrefix(parsedPattern.path + "/")
            guard matchesPath else { return nil }
        }
        return MatchSpecificity(
            hasPath: !parsedPattern.path.isEmpty,
            pathLength: parsedPattern.path.count,
            hostLength: parsedPattern.host.count,
            hasPort: parsedPattern.port != nil
        )
    }

    private static func normalizedHost(_ raw: String) -> String? {
        var host = raw.lowercased()
        while host.hasSuffix(".") { host.removeLast() }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        guard !host.isEmpty, host.utf8.count <= 253 else { return nil }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.allSatisfy({ label in
            !label.isEmpty && label.utf8.count <= 63
                && !label.hasPrefix("-") && !label.hasSuffix("-")
                && label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
        }) else { return nil }
        return host
    }

    private static func normalizedPath(_ rawPath: String) -> String {
        var path = rawPath.lowercased()
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        if path == "/" { return "" }
        if !path.isEmpty && !path.hasPrefix("/") { path = "/" + path }
        return path
    }
}

struct ResolvedDictationMode: Equatable, Sendable {
    enum MatchKind: Equatable, Sendable {
        case website
        case app
        case legacyApp
        case none
    }

    let modeID: String?
    let modeName: String?
    let matchKind: MatchKind
    let cleanup: DictationModeCleanupBehavior
    let cleanupPromptPresetID: String?
    let formatting: DictationAppFormatting

    static let none = ResolvedDictationMode(
        modeID: nil,
        modeName: nil,
        matchKind: .none,
        cleanup: .inherit,
        cleanupPromptPresetID: nil,
        formatting: .unchanged
    )

    func effectiveCleanupEnabled(globalEnabled: Bool) -> Bool {
        cleanup.effectiveEnabled(globalEnabled: globalEnabled)
    }

    var effectiveMuesliProCleanupEnabled: Bool {
        cleanup != .disabled
    }

    func effectiveSystemPrompt(config: AppConfig) -> String {
        guard let presetID = cleanupPromptPresetID, !presetID.isEmpty else {
            return config.postProcessorSystemPrompt
        }
        return TranscriptCleanupPrompts.resolve(
            id: presetID,
            custom: config.customTranscriptCleanupPrompts
        ).prompt
    }
}

/// Precedence: most-specific website match (ties first-match-wins) -> first matching app -> legacy formatting rule -> none.
enum DictationModeResolver {
    static func resolve(
        bundleID: String?,
        url: String?,
        modes: [DictationMode],
        legacyRules: [DictationAppFormattingRule]
    ) -> ResolvedDictationMode {
        let enabledModes = modes.filter(\.isEnabled)

        if let url, !url.isEmpty {
            var bestMatch: (mode: DictationMode, specificity: DictationModeWebsiteMatcher.MatchSpecificity)?
            for mode in enabledModes {
                for website in mode.websites {
                    guard let specificity = DictationModeWebsiteMatcher.matchSpecificity(
                        pattern: website.pattern,
                        against: url
                    ) else { continue }
                    if bestMatch == nil || specificity > bestMatch!.specificity {
                        bestMatch = (mode, specificity)
                    }
                }
            }
            if let matched = bestMatch?.mode {
                return ResolvedDictationMode(
                    modeID: matched.id,
                    modeName: matched.displayName,
                    matchKind: .website,
                    cleanup: matched.cleanup,
                    cleanupPromptPresetID: matched.cleanupPromptPresetID,
                    formatting: matched.formatting
                )
            }
        }

        if let bundleID, !bundleID.isEmpty {
            if let matched = enabledModes.first(where: { mode in
                mode.apps.contains(where: { $0.bundleID == bundleID })
            }) {
                return ResolvedDictationMode(
                    modeID: matched.id,
                    modeName: matched.displayName,
                    matchKind: .app,
                    cleanup: matched.cleanup,
                    cleanupPromptPresetID: matched.cleanupPromptPresetID,
                    formatting: matched.formatting
                )
            }
        }

        if let bundleID, !bundleID.isEmpty,
           let legacy = legacyRules.first(where: { $0.bundleID == bundleID && $0.formatting != .unchanged }) {
            return ResolvedDictationMode(
                modeID: nil,
                modeName: legacy.appName,
                matchKind: .legacyApp,
                cleanup: .inherit,
                cleanupPromptPresetID: nil,
                formatting: legacy.formatting
            )
        }

        return .none
    }

    static func shouldBufferStreaming(
        bundleID: String?,
        isBrowser: Bool,
        modes: [DictationMode],
        legacyRules: [DictationAppFormattingRule],
        globalCleanupEnabled: Bool = false
    ) -> Bool {
        let resolved = resolve(bundleID: bundleID, url: nil, modes: modes, legacyRules: legacyRules)
        if resolved.formatting != .unchanged
            || resolved.cleanup == .enabled
            || (globalCleanupEnabled && resolved.cleanup == .inherit && resolved.cleanupPromptPresetID != nil) {
            return true
        }
        if isBrowser,
           modes.contains(where: { mode in
               mode.isEnabled && !mode.websites.isEmpty && (
                   mode.formatting != .unchanged
                   || mode.cleanup == .enabled
                   || (globalCleanupEnabled && mode.cleanup == .inherit && mode.cleanupPromptPresetID != nil)
               )
           }) {
            return true
        }
        return false
    }

    /// Migrates each active legacy app formatting rule 1-to-1 into its own app profile.
    static func migrateLegacyRules(
        _ rules: [DictationAppFormattingRule],
        templates: [DictationFormattingTemplate]
    ) -> [DictationMode] {
        let active = DictationAppFormattingRule.activeRules(rules)
        var seen = Set<String>()
        return active.compactMap { rule in
            guard seen.insert(rule.bundleID).inserted else { return nil }
            return DictationMode(
                name: rule.appName,
                isEnabled: true,
                apps: [DictationModeAppTrigger(bundleID: rule.bundleID, appName: rule.appName)],
                websites: [],
                cleanup: .inherit,
                cleanupPromptPresetID: nil,
                formatting: rule.formatting,
                formattingTemplateID: rule.templateID
            )
        }
    }
}

/// Pure presentation helper derived from cached `SettingsModelAvailability` and auth flags.
/// Live mutation paths continue to validate disk files and credentials directly.
enum DictationModeCleanupAvailability: Equatable, Sendable {
    case builtInASR
    case ready
    case needsLocalModelDownload
    case needsHostedSetup(providerLabel: String)

    var canRunCleanup: Bool {
        switch self {
        case .builtInASR, .ready: true
        case .needsLocalModelDownload, .needsHostedSetup: false
        }
    }

    static func resolve(
        dictationProvider: DictationProvider,
        transcriptionBackend: BackendOption,
        cleanupBackend: TranscriptCleanupBackendOption,
        config: AppConfig,
        availability: SettingsModelAvailability,
        isChatGPTAuthenticated: Bool,
        isOpenRouterAuthenticated: Bool
    ) -> Self {
        if dictationProvider == .local && transcriptionBackend.isMuesliProASR {
            return .builtInASR
        }
        if cleanupBackend.isOnDevice {
            let hasCompatibleLocal = TranscriptCleanupBackendOption.local.isCompatible(with: transcriptionBackend)
                && PostProcessorOption.all.contains {
                    availability.postProcessorIDs.contains($0.id) && $0.isCompatible(with: transcriptionBackend)
                }
            let hasCompatibleGemma = TranscriptCleanupBackendOption.gemma4LiteRT.isCompatible(with: transcriptionBackend)
                && Gemma4LiteRTModel.allCases.contains { availability.gemmaIDs.contains($0.rawValue) }
            return (hasCompatibleLocal || hasCompatibleGemma) ? .ready : .needsLocalModelDownload
        }
        let ready = TranscriptCleanupClient.hasRequiredSettings(
            for: cleanupBackend,
            config: config,
            isChatGPTAuthenticated: isChatGPTAuthenticated,
            isOpenRouterAuthenticated: isOpenRouterAuthenticated
        )
        return ready ? .ready : .needsHostedSetup(providerLabel: cleanupBackend.label)
    }
}

/// Pure presentation for the status bar's cleanup submenu title and model picker visibility.
struct DictationModeCleanupMenuPresentation: Equatable, Sendable {
    let title: String
    let showsModelPicker: Bool
    let activeProfilesHeader: String?

    static func resolve(
        globalEnabled: Bool,
        isBuiltInASR: Bool,
        resolvedMode: ResolvedDictationMode,
        modes: [DictationMode]
    ) -> Self {
        let cleanupProfiles = modes.filter { $0.isEnabled && $0.cleanup == .enabled }
        let hasProfileCleanupOn = !cleanupProfiles.isEmpty
        if isBuiltInASR {
            if resolvedMode.cleanup == .disabled {
                return Self(
                    title: "Cleanup: Off (\(shortLabel(resolvedMode.modeName)))",
                    showsModelPicker: false,
                    activeProfilesHeader: nil
                )
            }
            return Self(title: "Cleanup: Built-in", showsModelPicker: false, activeProfilesHeader: nil)
        }

        let activeProfilesHeader: String?
        if !globalEnabled && hasProfileCleanupOn {
            if cleanupProfiles.count == 1 {
                activeProfilesHeader = "Active in \(shortLabel(cleanupProfiles[0].displayName, maxLength: 28))"
            } else if cleanupProfiles.count == 2 {
                activeProfilesHeader = "Active in \(shortLabel(cleanupProfiles[0].displayName, maxLength: 16)), \(shortLabel(cleanupProfiles[1].displayName, maxLength: 16))"
            } else {
                activeProfilesHeader = "Active in \(cleanupProfiles.count) profiles"
            }
        } else {
            activeProfilesHeader = nil
        }

        if resolvedMode.cleanup == .enabled && !globalEnabled {
            return Self(
                title: "Cleanup: On (\(shortLabel(resolvedMode.modeName)))",
                showsModelPicker: true,
                activeProfilesHeader: activeProfilesHeader
            )
        }
        if resolvedMode.cleanup == .disabled && globalEnabled {
            return Self(
                title: "Cleanup: Off (\(shortLabel(resolvedMode.modeName)))",
                showsModelPicker: true,
                activeProfilesHeader: nil
            )
        }
        if globalEnabled {
            return Self(title: "Cleanup Model", showsModelPicker: true, activeProfilesHeader: nil)
        }
        return Self(
            title: "Cleanup: Off",
            showsModelPicker: hasProfileCleanupOn,
            activeProfilesHeader: activeProfilesHeader
        )
    }

    private static func shortLabel(_ raw: String?, maxLength: Int = 28) -> String {
        let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Profile" }
        guard trimmed.count > maxLength else { return trimmed }
        return String(trimmed.prefix(max(1, maxLength - 1))) + "…"
    }
}
