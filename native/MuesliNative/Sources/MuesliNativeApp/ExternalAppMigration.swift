import AppKit
import Foundation
import MuesliCore
import SQLite3

enum ExternalDictationAppKind: String, CaseIterable, Identifiable, Sendable {
    case wisprFlow
    case willowVoice
    case granola

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .wisprFlow: "Wispr Flow"
        case .willowVoice: "Willow Voice"
        case .granola: "Granola"
        }
    }

    var bundleIdentifiers: [String] {
        switch self {
        case .wisprFlow: ["com.electron.wispr-flow"]
        case .willowVoice: ["com.seewillow.WillowMac"]
        case .granola: ["com.granola.app"]
        }
    }

    var appBundleNames: [String] {
        switch self {
        case .wisprFlow: ["Wispr Flow.app"]
        case .willowVoice: ["Willow Voice.app"]
        case .granola: ["Granola.app"]
        }
    }

    var supportDirectoryNames: [String] {
        switch self {
        case .wisprFlow: ["Wispr Flow"]
        case .willowVoice: ["com.seewillow.WillowMac"]
        case .granola: ["Granola"]
        }
    }

    var fallbackSymbolName: String {
        switch self {
        case .wisprFlow: "waveform.circle.fill"
        case .willowVoice: "mic.circle.fill"
        case .granola: "note.text"
        }
    }
}

struct ExternalAppImportPayload: Equatable, Sendable {
    let words: [CustomWord]
    let vocabularyCount: Int
    let correctionCount: Int
    let shortcutCount: Int

    var hasImportableData: Bool {
        !words.isEmpty
    }

    func summaryText(conflictCount: Int = 0) -> String {
        var parts: [String] = []
        let totalVocab = vocabularyCount + correctionCount
        if totalVocab > 0 {
            parts.append("\(totalVocab) dictionary \(totalVocab == 1 ? "word" : "words")")
        }
        if shortcutCount > 0 {
            parts.append("\(shortcutCount) \(shortcutCount == 1 ? "shortcut" : "shortcuts")")
        }
        if conflictCount > 0 {
            parts.append("\(conflictCount) \(conflictCount == 1 ? "conflict" : "conflicts") to review")
        }
        return parts.joined(separator: " · ")
    }
}

enum ExternalShortcutConflict: Equatable, Sendable {
    /// Identical shortcut is already present in muesli.
    case alreadyInMuesli
    /// Same spoken phrase exists in muesli with a different replacement.
    case existingMuesliShortcut(currentReplacement: String)
    /// Same spoken phrase exists in another detected app with a different replacement.
    case otherAppShortcut(appKind: ExternalDictationAppKind, appName: String, otherReplacement: String)
    /// Identical shortcut exists in a more recently updated detected app.
    case duplicateInOtherApp(appKind: ExternalDictationAppKind, appName: String)

    var badgeText: String {
        switch self {
        case .alreadyInMuesli:
            return "Already in muesli"
        case .existingMuesliShortcut(let currentReplacement):
            return currentReplacement.isEmpty
                ? "Replaces existing muesli shortcut"
                : "Replaces muesli shortcut (→ \(currentReplacement))"
        case .otherAppShortcut(_, let appName, _):
            return "Conflicts with \(appName)"
        case .duplicateInOtherApp(_, let appName):
            return "Also in \(appName)"
        }
    }

    var shouldDeselectByDefault: Bool {
        true
    }
}

struct ExternalAppImportSelection: Equatable, Sendable {
    /// Stable keys for deselected dictionary words / shortcuts (selected unless excluded).
    var excludedWordKeys: Set<String> = []

    static func wordSelectionKey(for word: CustomWord) -> String {
        let normalizedWord = CustomWordDictionaryCodec.normalizedWordKey(word.word)
        let replacementKey: String
        if word.kind == .shortcut {
            replacementKey = word.replacement ?? ""
        } else {
            replacementKey = (word.replacement ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
        }
        return "\(word.kind.rawValue)::\(normalizedWord)::\(replacementKey)"
    }

    static func shortcutPhraseKey(for word: CustomWord) -> String {
        CustomWordDictionaryCodec.normalizedWordKey(word.word)
    }

    func isWordSelected(_ word: CustomWord) -> Bool {
        !excludedWordKeys.contains(Self.wordSelectionKey(for: word))
    }

    mutating func setWord(_ word: CustomWord, selected: Bool) {
        let key = Self.wordSelectionKey(for: word)
        if selected {
            excludedWordKeys.remove(key)
        } else {
            excludedWordKeys.insert(key)
        }
    }

    mutating func toggleWord(_ word: CustomWord) {
        setWord(word, selected: !isWordSelected(word))
    }

    mutating func selectAll() {
        excludedWordKeys.removeAll()
    }

    mutating func deselectAll(in payload: ExternalAppImportPayload) {
        excludedWordKeys = Set(payload.words.map(Self.wordSelectionKey(for:)))
    }

    func totalItemCount(in payload: ExternalAppImportPayload) -> Int {
        payload.words.count
    }

    func selectedItemCount(in payload: ExternalAppImportPayload) -> Int {
        payload.words.filter { isWordSelected($0) }.count
    }

    func filtering(
        _ payload: ExternalAppImportPayload,
        reviewedWords: [CustomWord]? = nil
    ) -> ExternalAppImportPayload {
        let allowedKeys: Set<String>? = reviewedWords.map { words in
            Set(words.filter { isWordSelected($0) }.map(Self.wordSelectionKey(for:)))
        }
        let filteredWords = payload.words.filter { word in
            if let allowedKeys {
                return allowedKeys.contains(Self.wordSelectionKey(for: word))
            }
            return isWordSelected(word)
        }
        let shortcutCount = filteredWords.filter { $0.kind == .shortcut }.count
        let vocabCount = filteredWords.filter { $0.kind == .vocabulary }.count
        return ExternalAppImportPayload(
            words: filteredWords,
            vocabularyCount: vocabCount,
            correctionCount: 0,
            shortcutCount: shortcutCount
        )
    }
}

/// Resolves duplicate and conflicting shortcuts both against muesli's existing
/// dictionary and across multiple detected external apps.
enum ExternalShortcutConflictResolver {
    struct Resolution: Equatable, Sendable {
        let defaultSelections: [ExternalDictationAppKind: ExternalAppImportSelection]
        let conflictsByApp: [ExternalDictationAppKind: [String: ExternalShortcutConflict]]

        func conflict(for word: CustomWord, in kind: ExternalDictationAppKind) -> ExternalShortcutConflict? {
            guard word.kind == .shortcut else { return nil }
            let key = ExternalAppImportSelection.wordSelectionKey(for: word)
            return conflictsByApp[kind]?[key]
        }

        func reviewableConflictCount(for kind: ExternalDictationAppKind) -> Int {
            guard let appConflicts = conflictsByApp[kind] else { return 0 }
            return appConflicts.values.filter {
                switch $0 {
                case .existingMuesliShortcut, .otherAppShortcut:
                    return true
                case .alreadyInMuesli, .duplicateInOtherApp:
                    return false
                }
            }.count
        }
    }

    static func resolve(
        apps: [DetectedExternalApp],
        existingWords: [CustomWord]
    ) -> Resolution {
        let existingShortcutsByPhrase: [String: CustomWord] = {
            var map: [String: CustomWord] = [:]
            for word in existingWords where word.kind == .shortcut {
                let key = ExternalAppImportSelection.shortcutPhraseKey(for: word)
                if !key.isEmpty, map[key] == nil {
                    map[key] = word
                }
            }
            return map
        }()

        // Sort apps by most recently modified data so the fresher app wins cross-app defaults.
        let orderedApps = apps.sorted { lhs, rhs in
            let lDate = lhs.lastModifiedAt ?? .distantPast
            let rDate = rhs.lastModifiedAt ?? .distantPast
            if lDate != rDate { return lDate > rDate }
            return lhs.kind.rawValue < rhs.kind.rawValue
        }

        var selections: [ExternalDictationAppKind: ExternalAppImportSelection] = [:]
        var conflictsByApp: [ExternalDictationAppKind: [String: ExternalShortcutConflict]] = [:]
        var winningShortcutByPhrase: [String: (app: DetectedExternalApp, word: CustomWord)] = [:]

        for app in orderedApps {
            var selection = ExternalAppImportSelection()
            var appConflicts: [String: ExternalShortcutConflict] = [:]

            for word in app.directPayload?.words ?? [] where word.kind == .shortcut {
                let phraseKey = ExternalAppImportSelection.shortcutPhraseKey(for: word)
                let itemKey = ExternalAppImportSelection.wordSelectionKey(for: word)
                guard !phraseKey.isEmpty else { continue }
                let incomingReplacement = word.replacement ?? ""

                if let existing = existingShortcutsByPhrase[phraseKey] {
                    let existingReplacement = existing.replacement ?? ""
                    if existingReplacement == incomingReplacement {
                        appConflicts[itemKey] = .alreadyInMuesli
                    } else {
                        appConflicts[itemKey] = .existingMuesliShortcut(
                            currentReplacement: existingReplacement.trimmingCharacters(in: .whitespacesAndNewlines)
                        )
                    }
                    selection.setWord(word, selected: false)
                    continue
                }

                if let winner = winningShortcutByPhrase[phraseKey] {
                    let winnerReplacement = winner.word.replacement ?? ""
                    if winnerReplacement == incomingReplacement {
                        appConflicts[itemKey] = .duplicateInOtherApp(
                            appKind: winner.app.kind,
                            appName: winner.app.kind.displayName
                        )
                    } else {
                        appConflicts[itemKey] = .otherAppShortcut(
                            appKind: winner.app.kind,
                            appName: winner.app.kind.displayName,
                            otherReplacement: winnerReplacement.trimmingCharacters(in: .whitespacesAndNewlines)
                        )
                    }
                    selection.setWord(word, selected: false)
                } else {
                    winningShortcutByPhrase[phraseKey] = (app, word)
                }
            }

            selections[app.kind] = selection
            conflictsByApp[app.kind] = appConflicts
        }

        return Resolution(defaultSelections: selections, conflictsByApp: conflictsByApp)
    }

    /// Selecting a shortcut in one app automatically deselects any shortcut with the same
    /// normalized spoken phrase in other detected apps so two apps never race on the same trigger.
    static func enforceMutualExclusion(
        selecting word: CustomWord,
        in sourceKind: ExternalDictationAppKind,
        apps: [DetectedExternalApp],
        selections: inout [ExternalDictationAppKind: ExternalAppImportSelection]
    ) {
        guard word.kind == .shortcut else { return }
        let phraseKey = ExternalAppImportSelection.shortcutPhraseKey(for: word)
        guard !phraseKey.isEmpty else { return }

        for otherApp in apps where otherApp.kind != sourceKind {
            guard let words = otherApp.directPayload?.words else { continue }
            var otherSelection = selections[otherApp.kind] ?? ExternalAppImportSelection()
            var changed = false
            for otherWord in words where otherWord.kind == .shortcut {
                if ExternalAppImportSelection.shortcutPhraseKey(for: otherWord) == phraseKey,
                   otherSelection.isWordSelected(otherWord) {
                    otherSelection.setWord(otherWord, selected: false)
                    changed = true
                }
            }
            if changed {
                selections[otherApp.kind] = otherSelection
            }
        }
    }
}

struct DetectedExternalApp: Equatable, Identifiable, Sendable {
    let kind: ExternalDictationAppKind
    let appURL: URL?
    let supportDirectoryURL: URL?
    let directPayload: ExternalAppImportPayload?
    let supportsGuidedMeetingImport: Bool
    let lastModifiedAt: Date?

    init(
        kind: ExternalDictationAppKind,
        appURL: URL?,
        supportDirectoryURL: URL?,
        directPayload: ExternalAppImportPayload?,
        supportsGuidedMeetingImport: Bool,
        lastModifiedAt: Date? = nil
    ) {
        self.kind = kind
        self.appURL = appURL
        self.supportDirectoryURL = supportDirectoryURL
        self.directPayload = directPayload
        self.supportsGuidedMeetingImport = supportsGuidedMeetingImport
        self.lastModifiedAt = lastModifiedAt
    }

    var id: ExternalDictationAppKind { kind }

    var hasDirectImportableData: Bool {
        directPayload?.hasImportableData == true
    }

    var hasAnyImportableWorkflow: Bool {
        hasDirectImportableData || supportsGuidedMeetingImport
    }

    func detailText(conflictCount: Int = 0) -> String {
        if let directPayload, directPayload.hasImportableData {
            let summary = directPayload.summaryText(conflictCount: conflictCount)
            if !summary.isEmpty { return summary }
        }
        if supportsGuidedMeetingImport {
            return "Import past meetings from a Granola ZIP or CSV export"
        }
        return "Detected on this Mac — no local dictionary entries found"
    }
}

struct ExternalAppImportOutcome: Equatable, Sendable {
    let wordsAdded: Int
    let wordsUpdated: Int
    let wordsSkipped: Int

    var summaryText: String {
        let changedWords = wordsAdded + wordsUpdated
        if changedWords > 0 {
            return "Imported \(changedWords) dictionary \(changedWords == 1 ? "entry" : "entries")"
        }
        return wordsSkipped > 0 ? "Already up to date" : "Imported"
    }
}

enum ExternalAppImportState: Equatable, Sendable {
    case idle
    case importing
    case imported(String)
    case failed(String)

    var isImporting: Bool {
        if case .importing = self { return true }
        return false
    }

    var isImported: Bool {
        if case .imported = self { return true }
        return false
    }
}

enum ExternalAppMigrationError: Error, Equatable, LocalizedError {
    case localDataUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .localDataUnavailable(let appName):
            return "Couldn’t read local dictionary data from \(appName). Make sure the app is installed and try again."
        }
    }
}

enum ExternalAppMigrationLifecycle {
    static func canStartImport(state: ExternalAppImportState) -> Bool {
        switch state {
        case .idle, .failed:
            return true
        case .importing, .imported:
            return false
        }
    }

    static func isAnyImportInProgress(
        states: [ExternalDictationAppKind: ExternalAppImportState],
        isPresentingGuidedImport: Bool
    ) -> Bool {
        isPresentingGuidedImport || states.values.contains(where: \.isImporting)
    }

    static func canNavigate(
        states: [ExternalDictationAppKind: ExternalAppImportState],
        isPresentingGuidedImport: Bool
    ) -> Bool {
        !isAnyImportInProgress(states: states, isPresentingGuidedImport: isPresentingGuidedImport)
    }

    static func pendingDirectImportApps(
        in apps: [DetectedExternalApp],
        states: [ExternalDictationAppKind: ExternalAppImportState]
    ) -> [DetectedExternalApp] {
        apps.filter { app in
            app.hasDirectImportableData && canStartImport(state: states[app.kind] ?? .idle)
        }
    }

    static func granolaOutcomeSummary(importedCount: Int) -> String {
        if importedCount > 0 {
            return "Imported \(importedCount) \(importedCount == 1 ? "meeting" : "meetings")"
        }
        return "Meetings already in muesli"
    }
}

/// Caches official macOS app icons resolved directly from installed app bundles so
/// SwiftUI never performs disk I/O during layout or redraws.
@MainActor
enum ExternalAppIconCache {
    private static var cache: [URL: NSImage] = [:]

    static func icon(for app: DetectedExternalApp) -> NSImage? {
        guard let appURL = app.appURL else { return nil }
        if let cached = cache[appURL] { return cached }
        let resolved = resolveOfficialIcon(at: appURL)
        if let resolved { cache[appURL] = resolved }
        return resolved
    }

    private static func resolveOfficialIcon(at appURL: URL) -> NSImage? {
        if let bundle = Bundle(url: appURL),
           let iconFile = bundle.object(forInfoDictionaryKey: "CFBundleIconFile") as? String {
            let resourceName = (iconFile as NSString).deletingPathExtension
            let ext = (iconFile as NSString).pathExtension.isEmpty ? "icns" : (iconFile as NSString).pathExtension
            if let iconURL = bundle.url(forResource: resourceName, withExtension: ext),
               let image = NSImage(contentsOf: iconURL) {
                return image
            }
        }
        return NSWorkspace.shared.icon(forFile: appURL.path)
    }
}

/// Read-only discovery and local data extraction for pre-existing dictation and
/// meeting apps on this Mac. Never modifies external app files or databases.
enum ExternalAppMigrationDiscovery {
    static func detectGranola(
        applicationDirectories: [URL] = defaultApplicationDirectories,
        applicationSupportDirectory: URL = defaultApplicationSupportDirectory,
        bundleURLResolver: (String) -> URL? = defaultBundleURLResolver
    ) -> DetectedExternalApp? {
        let appURL = findAppURL(
            for: .granola,
            applicationDirectories: applicationDirectories,
            bundleURLResolver: bundleURLResolver
        )
        let supportURL = findSupportDirectory(
            for: .granola,
            applicationSupportDirectory: applicationSupportDirectory
        )
        guard appURL != nil || supportURL != nil else { return nil }
        return DetectedExternalApp(
            kind: .granola,
            appURL: appURL,
            supportDirectoryURL: supportURL,
            directPayload: nil,
            supportsGuidedMeetingImport: true,
            lastModifiedAt: supportURL.flatMap(modificationDate(of:))
        )
    }

    static func isGranolaDetected(
        applicationDirectories: [URL] = defaultApplicationDirectories,
        applicationSupportDirectory: URL = defaultApplicationSupportDirectory,
        bundleURLResolver: (String) -> URL? = defaultBundleURLResolver
    ) -> Bool {
        detectGranola(
            applicationDirectories: applicationDirectories,
            applicationSupportDirectory: applicationSupportDirectory,
            bundleURLResolver: bundleURLResolver
        ) != nil
    }

    /// Lightweight filesystem-only presence check for step ordering before the user
    /// reaches the Import screen. Never opens or reads private SQLite contents.
    static func hasPotentialImportableApps(
        applicationDirectories: [URL] = defaultApplicationDirectories,
        applicationSupportDirectory: URL = defaultApplicationSupportDirectory,
        bundleURLResolver: (String) -> URL? = defaultBundleURLResolver
    ) -> Bool {
        if isGranolaDetected(
            applicationDirectories: applicationDirectories,
            applicationSupportDirectory: applicationSupportDirectory,
            bundleURLResolver: bundleURLResolver
        ) {
            return true
        }
        if let wisprSupport = findSupportDirectory(
            for: .wisprFlow,
            applicationSupportDirectory: applicationSupportDirectory
        ) {
            let sqliteURL = wisprSupport.appendingPathComponent("flow.sqlite")
            if let fileSize = (try? sqliteURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
               fileSize > 0 {
                return true
            }
        }
        return false
    }

    static func detectInstalledApps(
        applicationDirectories: [URL] = defaultApplicationDirectories,
        applicationSupportDirectory: URL = defaultApplicationSupportDirectory,
        bundleURLResolver: (String) -> URL? = defaultBundleURLResolver
    ) -> [DetectedExternalApp] {
        ExternalDictationAppKind.allCases.compactMap { kind in
            let appURL = findAppURL(
                for: kind,
                applicationDirectories: applicationDirectories,
                bundleURLResolver: bundleURLResolver
            )
            let supportURL = findSupportDirectory(
                for: kind,
                applicationSupportDirectory: applicationSupportDirectory
            )
            guard appURL != nil || supportURL != nil else { return nil }

            let detected: DetectedExternalApp
            switch kind {
            case .wisprFlow:
                let sqliteURL = supportURL?.appendingPathComponent("flow.sqlite")
                let payload = supportURL.map { readWisprFlowPayload(in: $0) }
                detected = DetectedExternalApp(
                    kind: kind,
                    appURL: appURL,
                    supportDirectoryURL: supportURL,
                    directPayload: payload,
                    supportsGuidedMeetingImport: false,
                    lastModifiedAt: sqliteURL.flatMap(modificationDate(of:)) ?? supportURL.flatMap(modificationDate(of:))
                )
            case .willowVoice:
                // Willow Voice stores its dictionary in the cloud; only surface it if
                // local dictionary data is actually present on disk.
                detected = DetectedExternalApp(
                    kind: kind,
                    appURL: appURL,
                    supportDirectoryURL: supportURL,
                    directPayload: nil,
                    supportsGuidedMeetingImport: false,
                    lastModifiedAt: supportURL.flatMap(modificationDate(of:))
                )
            case .granola:
                detected = DetectedExternalApp(
                    kind: kind,
                    appURL: appURL,
                    supportDirectoryURL: supportURL,
                    directPayload: nil,
                    supportsGuidedMeetingImport: true,
                    lastModifiedAt: supportURL.flatMap(modificationDate(of:))
                )
            }
            return detected.hasAnyImportableWorkflow ? detected : nil
        }
    }

    /// Re-reads the latest local data for a detected app right before import so
    /// changes made while onboarding is open are respected and missing files fail cleanly.
    static func loadFreshPayload(for app: DetectedExternalApp) throws -> ExternalAppImportPayload {
        guard let supportURL = app.supportDirectoryURL,
              FileManager.default.fileExists(atPath: supportURL.path) else {
            throw ExternalAppMigrationError.localDataUnavailable(app.kind.displayName)
        }
        let payload: ExternalAppImportPayload
        switch app.kind {
        case .wisprFlow:
            payload = readWisprFlowPayload(in: supportURL)
        case .willowVoice, .granola:
            throw ExternalAppMigrationError.localDataUnavailable(app.kind.displayName)
        }
        guard payload.hasImportableData else {
            throw ExternalAppMigrationError.localDataUnavailable(app.kind.displayName)
        }
        return payload
    }

    static var defaultApplicationDirectories: [URL] {
        [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true),
        ]
    }

    static var defaultApplicationSupportDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
    }

    private static func defaultBundleURLResolver(_ bundleIdentifier: String) -> URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier)
    }

    private static func modificationDate(of url: URL) -> Date? {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }

    private static func findAppURL(
        for kind: ExternalDictationAppKind,
        applicationDirectories: [URL],
        bundleURLResolver: (String) -> URL?
    ) -> URL? {
        let fm = FileManager.default
        for dir in applicationDirectories {
            for name in kind.appBundleNames {
                let candidate = dir.appendingPathComponent(name, isDirectory: true)
                if fm.fileExists(atPath: candidate.path) {
                    return candidate
                }
            }
        }
        for bundleID in kind.bundleIdentifiers {
            if let resolved = bundleURLResolver(bundleID), fm.fileExists(atPath: resolved.path) {
                return resolved
            }
        }
        return nil
    }

    private static func findSupportDirectory(
        for kind: ExternalDictationAppKind,
        applicationSupportDirectory: URL
    ) -> URL? {
        let fm = FileManager.default
        for name in kind.supportDirectoryNames {
            let candidate = applicationSupportDirectory.appendingPathComponent(name, isDirectory: true)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: candidate.path, isDirectory: &isDir), isDir.boolValue {
                return candidate
            }
        }
        return nil
    }

    // MARK: - Wispr Flow

    static func readWisprFlowPayload(in supportDirectory: URL) -> ExternalAppImportPayload {
        let sqliteURL = supportDirectory.appendingPathComponent("flow.sqlite")
        let parsedDict = readWisprFlowDictionary(at: sqliteURL)
        return ExternalAppImportPayload(
            words: parsedDict.words,
            vocabularyCount: parsedDict.vocabularyCount,
            correctionCount: parsedDict.correctionCount,
            shortcutCount: parsedDict.shortcutCount
        )
    }

    static func readWisprFlowDictionary(at sqliteURL: URL) -> (words: [CustomWord], vocabularyCount: Int, correctionCount: Int, shortcutCount: Int) {
        guard FileManager.default.fileExists(atPath: sqliteURL.path) else {
            return ([], 0, 0, 0)
        }
        var db: OpaquePointer?
        guard sqlite3_open_v2(sqliteURL.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
              let db else {
            if let db { sqlite3_close(db) }
            return ([], 0, 0, 0)
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 1000)

        let columns = tableColumns(named: "Dictionary", in: db)
        guard columns.contains("phrase") else { return ([], 0, 0, 0) }

        let replacementExpr = columns.contains("replacement") ? "replacement" : "NULL"
        let snippetExpr = columns.contains("isSnippet") ? "COALESCE(isSnippet, 0)" : "0"
        let deletedFilter = columns.contains("isDeleted") ? "WHERE COALESCE(isDeleted, 0) = 0" : ""
        var orderClauses: [String] = []
        if columns.contains("frequencyUsed") { orderClauses.append("COALESCE(frequencyUsed, 0) DESC") }
        if columns.contains("modifiedAt") { orderClauses.append("modifiedAt DESC") }
        let orderSQL = orderClauses.isEmpty ? "" : " ORDER BY \(orderClauses.joined(separator: ", "))"
        let query = "SELECT phrase, \(replacementExpr), \(snippetExpr) FROM Dictionary \(deletedFilter)\(orderSQL)"

        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK, let statement else {
            return ([], 0, 0, 0)
        }
        defer { sqlite3_finalize(statement) }

        var rawWords: [CustomWord] = []
        var seenShortcutPhrases: Set<String> = []
        var vocabularyCount = 0
        var correctionCount = 0
        var shortcutCount = 0
        let importSource = ExternalDictationAppKind.wisprFlow.displayName

        while sqlite3_step(statement) == SQLITE_ROW {
            guard let phraseCStr = sqlite3_column_text(statement, 0) else { continue }
            let phrase = String(cString: phraseCStr).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !phrase.isEmpty else { continue }

            let rawReplacement = sqlite3_column_text(statement, 1).map { String(cString: $0) }
            let trimmedReplacement = rawReplacement.flatMap { value -> String? in
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            let isSnippet = sqlite3_column_int(statement, 2) != 0

            if isSnippet {
                guard let rawReplacement, !rawReplacement.isEmpty else { continue }
                if isWisprReferralShortcut(phrase: phrase, replacement: rawReplacement) {
                    continue
                }
                let normalizedPhrase = CustomWordDictionaryCodec.normalizedWordKey(phrase)
                // Deduplicate same-phrase shortcuts within the same app, keeping the
                // highest-frequency / most-recent entry from the sorted query.
                guard seenShortcutPhrases.insert(normalizedPhrase).inserted else { continue }
                rawWords.append(CustomWord(
                    word: phrase,
                    replacement: rawReplacement,
                    kind: .shortcut,
                    importSource: importSource
                ))
                shortcutCount += 1
            } else if let trimmedReplacement, phrase.caseInsensitiveCompare(trimmedReplacement) != .orderedSame {
                rawWords.append(CustomWord(
                    word: phrase,
                    replacement: trimmedReplacement,
                    kind: .vocabulary,
                    importSource: importSource
                ))
                correctionCount += 1
            } else {
                rawWords.append(CustomWord(
                    word: phrase,
                    kind: .vocabulary,
                    importSource: importSource
                ))
                vocabularyCount += 1
            }
        }

        let normalized = CustomWordDictionaryCodec.normalizeSpellingPairs(rawWords)
        return (normalized, vocabularyCount, correctionCount, shortcutCount)
    }

    /// Excludes Wispr Flow's built-in referral link shortcut (e.g. `wisprflow.ai/r/...`)
    /// so migrating users do not bring promotional snippets into muesli, while keeping
    /// legitimate links or references to Wispr's site or documentation.
    static func isWisprReferralShortcut(phrase: String, replacement: String) -> Bool {
        let lowerReplacement = replacement.lowercased()
        let lowerPhrase = phrase.lowercased()
        let referralURLMarkers = [
            "wisprflow.ai/r/",
            "ref.wisprflow.ai",
            "wispr.ai/r/",
            "trywispr.com/r/",
            "wispr.flow/r/",
        ]
        if referralURLMarkers.contains(where: { lowerReplacement.contains($0) }) {
            return true
        }
        let wisprDomains = ["wisprflow.ai", "wispr.ai", "trywispr.com", "wispr.flow"]
        let mentionsWisprDomain = wisprDomains.contains(where: { lowerReplacement.contains($0) })
        let hasReferralCue = lowerReplacement.contains("referral")
            || lowerReplacement.contains("free month")
            || lowerReplacement.contains("?ref=")
            || lowerReplacement.contains("&ref=")
            || lowerReplacement.contains("/invite/")
            || lowerReplacement.contains("invite-a-friend")
            || lowerReplacement.contains("invite a friend")
        if mentionsWisprDomain && (hasReferralCue || lowerPhrase.contains("referral")) {
            return true
        }
        if lowerPhrase.contains("wispr")
            && (lowerPhrase.contains("referral") || hasReferralCue) {
            return true
        }
        return false
    }

    // MARK: - SQLite Helpers

    private static func tableColumns(named tableName: String, in db: OpaquePointer) -> Set<String> {
        var columns: Set<String> = []
        var statement: OpaquePointer?
        let query = "PRAGMA table_info(\"\(tableName)\")"
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK, let statement else {
            return columns
        }
        defer { sqlite3_finalize(statement) }
        while sqlite3_step(statement) == SQLITE_ROW {
            if let cStr = sqlite3_column_text(statement, 1) {
                columns.insert(String(cString: cStr))
            }
        }
        return columns
    }
}

@MainActor
extension MuesliController {
    func applyExternalAppImport(_ payload: ExternalAppImportPayload) -> ExternalAppImportOutcome {
        guard !payload.words.isEmpty else {
            return ExternalAppImportOutcome(wordsAdded: 0, wordsUpdated: 0, wordsSkipped: 0)
        }
        let mergeResult = CustomWordDictionaryCodec.merge(payload.words, into: config.customWords)
        if mergeResult.addedCount > 0 || mergeResult.updatedCount > 0 {
            updateConfig { config in
                config.customWords = mergeResult.words
            }
        }
        return ExternalAppImportOutcome(
            wordsAdded: mergeResult.addedCount,
            wordsUpdated: mergeResult.updatedCount,
            wordsSkipped: mergeResult.skippedCount
        )
    }
}
