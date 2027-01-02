import Foundation

/// Immutable snapshot passed into `PasteController.paste` so resetting the session
/// coordinator after dispatch cannot discard the resolved mode before the async paste turn runs.
struct DictationModePasteContext: Equatable, Sendable {
    let resolvedMode: ResolvedDictationMode
    let startingBundleID: String?
    let modes: [DictationMode]
    let legacyRules: [DictationAppFormattingRule]

    func formatting(forRecipientBundleID bundleID: String?) -> DictationAppFormatting {
        if resolvedMode.matchKind == .website, bundleID == startingBundleID {
            return resolvedMode.formatting
        }
        return DictationModeResolver.resolve(
            bundleID: bundleID,
            url: nil,
            modes: modes,
            legacyRules: legacyRules
        ).formatting
    }
}

/// Owns per-session dictation mode resolution and off-MainActor browser URL capture.
@MainActor
final class DictationModeCoordinator {
    private var sessionID: UUID?
    private var modes: [DictationMode] = []
    private var legacyRules: [DictationAppFormattingRule] = []
    private var globalCleanupEnabled = false
    private var startingBundleID: String?
    private var startingIsBrowser = false
    private var immediateResolution: ResolvedDictationMode = .none
    private var capturedURL: String?
    private var urlTask: Task<Void, Never>?

    var hasPendingURLTask: Bool { urlTask != nil }

    func beginSession(
        sessionID: UUID = UUID(),
        enabled: Bool,
        globalCleanupEnabled: Bool = false,
        frontmostBundleID: String?,
        frontmostPID: pid_t?,
        frontmostBundleURL: URL?,
        modes: [DictationMode],
        legacyRules: [DictationAppFormattingRule],
        urlOverride: (() -> String?)? = nil,
        browserCheck: ((String?, URL?) -> Bool)? = nil,
        urlProbe: (@Sendable (pid_t) -> String?)? = nil
    ) {
        reset()
        self.sessionID = sessionID
        guard enabled else { return }

        self.modes = modes
        self.legacyRules = legacyRules
        self.globalCleanupEnabled = globalCleanupEnabled
        startingBundleID = frontmostBundleID
        immediateResolution = DictationModeResolver.resolve(
            bundleID: frontmostBundleID,
            url: nil,
            modes: modes,
            legacyRules: legacyRules
        )

        let hasWebsiteRules = modes.contains { $0.isEnabled && !$0.websites.isEmpty }
        guard hasWebsiteRules else {
            startingIsBrowser = false
            return
        }

        if let browserCheck {
            startingIsBrowser = browserCheck(frontmostBundleID, frontmostBundleURL)
            guard startingIsBrowser else { return }
        } else {
            switch BrowserURLDetector.cachedIsBrowser(bundleID: frontmostBundleID) {
            case .some(false):
                startingIsBrowser = false
                return
            case .some(true):
                startingIsBrowser = true
            case nil:
                startingIsBrowser = false
                guard urlOverride == nil, let pid = frontmostPID else { return }
                let probe = urlProbe ?? { BrowserURLDetector.activeURL(forProcessID: $0) }
                urlTask = Task.detached(priority: .userInitiated) { [weak self] in
                    guard BrowserURLDetector.isBrowser(bundleID: frontmostBundleID, bundleURL: frontmostBundleURL) else {
                        await MainActor.run { [weak self] in
                            guard let self, !Task.isCancelled, self.sessionID == sessionID else { return }
                            self.urlTask = nil
                        }
                        return
                    }
                    let url = probe(pid)
                    await MainActor.run { [weak self] in
                        guard let self, !Task.isCancelled, self.sessionID == sessionID else { return }
                        self.startingIsBrowser = true
                        self.capturedURL = url
                        self.urlTask = nil
                    }
                }
                return
            }
        }

        if let urlOverride {
            capturedURL = urlOverride()
            return
        }
        guard let pid = frontmostPID else { return }
        let probe = urlProbe ?? { BrowserURLDetector.activeURL(forProcessID: $0) }
        urlTask = Task.detached(priority: .userInitiated) { [weak self] in
            let url = probe(pid)
            await MainActor.run { [weak self] in
                guard let self, !Task.isCancelled, self.sessionID == sessionID else { return }
                self.capturedURL = url
                self.urlTask = nil
            }
        }
    }

    var currentResolvedMode: ResolvedDictationMode {
        if let capturedURL, !capturedURL.isEmpty {
            return DictationModeResolver.resolve(
                bundleID: startingBundleID,
                url: capturedURL,
                modes: modes,
                legacyRules: legacyRules
            )
        }
        return immediateResolution
    }

    var shouldBufferStreaming: Bool {
        DictationModeResolver.shouldBufferStreaming(
            bundleID: startingBundleID,
            isBrowser: startingIsBrowser,
            modes: modes,
            legacyRules: legacyRules,
            globalCleanupEnabled: globalCleanupEnabled
        )
    }

    func resolvedModeAwaitingURLIfNeeded() async -> ResolvedDictationMode {
        if let urlTask {
            await urlTask.value
        }
        return currentResolvedMode
    }

    func makePasteContext(resolved: ResolvedDictationMode? = nil) -> DictationModePasteContext {
        DictationModePasteContext(
            resolvedMode: resolved ?? currentResolvedMode,
            startingBundleID: startingBundleID,
            modes: modes,
            legacyRules: legacyRules
        )
    }

    func reset() {
        urlTask?.cancel()
        urlTask = nil
        sessionID = nil
        modes = []
        legacyRules = []
        globalCleanupEnabled = false
        startingBundleID = nil
        startingIsBrowser = false
        immediateResolution = .none
        capturedURL = nil
    }
}
