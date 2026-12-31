import AppKit
import ApplicationServices
import Foundation
import ObjCExceptionBridge
import ScriptingBridge
import os.log

struct RunningAppSnapshot: Sendable {
    let bundleID: String
    let appName: String
    let processIdentifier: pid_t
    let isActive: Bool
}

// Not thread-safe; MeetingSignalCollector owns this collector from a single actor context.
final class BrowserMeetingActivityCollector {
    private static let logger = Logger(subsystem: "com.muesli.native", category: "MeetingDetection")
    private let browserBundleIDs = Set(MeetingCandidateResolver.browserApps.keys)
    private let cachedMeetingTTL: TimeInterval
    private let focusedDocumentURLProvider: ((RunningAppSnapshot) -> String?)?
    private let documentURLProbeProvider: ((RunningAppSnapshot) -> BrowserDocumentURLProbeResult)?
    private let activeTabURLProviderOverride: ((RunningAppSnapshot) -> String?)?
    private let activeTabProbeResultProvider: ((RunningAppSnapshot) -> BrowserActiveTabProbeResult)?
    private let automationPermissionStatusProvider: (@Sendable (RunningAppSnapshot) -> OSStatus)?
    private let automationPermissionRequester: (@Sendable (RunningAppSnapshot) -> Void)?
    private let activeTabFallbackEnabled: Bool
    private var cachedMeetings: [String: CachedBrowserMeeting] = [:]
    private var activeTabFallbacksAwaitingFreshResult: Set<String> = []
    private var loggedAutomationFailures: Set<String> = []
    private var automationConsentRequestedBundleIDs: Set<String> = []

    init(
        cachedMeetingTTL: TimeInterval = 30,
        focusedDocumentURLProvider: ((RunningAppSnapshot) -> String?)? = nil,
        documentURLProbeProvider: ((RunningAppSnapshot) -> BrowserDocumentURLProbeResult)? = nil,
        activeTabURLProvider: ((RunningAppSnapshot) -> String?)? = nil,
        activeTabProbeResultProvider: ((RunningAppSnapshot) -> BrowserActiveTabProbeResult)? = nil,
        automationPermissionStatusProvider: (@Sendable (RunningAppSnapshot) -> OSStatus)? = nil,
        automationPermissionRequester: (@Sendable (RunningAppSnapshot) -> Void)? = nil,
        activeTabFallbackEnabled: Bool = true
    ) {
        self.cachedMeetingTTL = cachedMeetingTTL
        self.focusedDocumentURLProvider = focusedDocumentURLProvider
        self.documentURLProbeProvider = documentURLProbeProvider
        self.activeTabURLProviderOverride = activeTabURLProvider
        self.activeTabProbeResultProvider = activeTabProbeResultProvider
        self.automationPermissionStatusProvider = automationPermissionStatusProvider
        self.automationPermissionRequester = automationPermissionRequester
        self.activeTabFallbackEnabled = activeTabFallbackEnabled
    }

    func collect(
        runningApps: [RunningAppSnapshot],
        refresh: Bool,
        now: Date = Date(),
        shouldAttemptActiveTabFallback: (String) -> Bool = { _ in true }
    ) async -> [BrowserMeetingContext] {
        let browserApps = runningApps.filter { browserBundleIDs.contains($0.bundleID) }
        let runningBrowserIDs = Set(browserApps.map(\.bundleID))

        pruneCache(runningBrowserIDs: runningBrowserIDs, now: now)
        guard refresh else {
            return cachedContexts(runningApps: browserApps)
        }

        var liveMeetings: [BrowserMeetingContext] = []
        for app in browserApps {
            let probeResult = await probeFocusedMeetingURL(
                for: app,
                shouldAttemptActiveTabFallback: shouldAttemptActiveTabFallback
            )

            switch probeResult {
            case .meeting(let normalized, let isFocused):
                let context = BrowserMeetingContext(
                    bundleID: app.bundleID,
                    appName: app.appName,
                    pid: app.processIdentifier,
                    url: normalized.url,
                    normalizedID: normalized.id,
                    platform: normalized.platform,
                    isFocused: isFocused
                )
                cachedMeetings[app.bundleID] = CachedBrowserMeeting(context: context, observedAt: now)
                activeTabFallbacksAwaitingFreshResult.remove(app.bundleID)
                liveMeetings.append(context)
            case .noMeeting:
                cachedMeetings.removeValue(forKey: app.bundleID)
                activeTabFallbacksAwaitingFreshResult.remove(app.bundleID)
            case .inconclusive:
                activeTabFallbacksAwaitingFreshResult.insert(app.bundleID)
                if let cached = cachedMeetings[app.bundleID] {
                    liveMeetings.append(context(cached.context, runningApps: browserApps))
                }
            case .skipped:
                if activeTabFallbacksAwaitingFreshResult.contains(app.bundleID),
                   let cached = cachedMeetings[app.bundleID] {
                    liveMeetings.append(context(cached.context, runningApps: browserApps))
                }
            }
        }

        // Refresh passes return fresh probe results unless the active-tab
        // fallback is inconclusive. Follow-up throttled skips may reuse the
        // TTL-bound cache only until a fresh active-tab result resolves that
        // inconclusive state.
        return liveMeetings
    }

    private func probeFocusedMeetingURL(
        for app: RunningAppSnapshot,
        shouldAttemptActiveTabFallback: (String) -> Bool
    ) async -> BrowserMeetingURLProbeResult {
        var observedFocusedNonMeetingDocumentURL = false
        if let focusedDocumentURLProvider {
            if let rawURL = focusedDocumentURLProvider(app) {
                if let normalized = MeetingURLNormalizer.normalize(rawURL) {
                    return .meeting(normalized, isFocused: app.isActive)
                }
                observedFocusedNonMeetingDocumentURL = true
            }
        }

        let documentURLProbe = documentURLProbeProvider?(app) ?? axDocumentURLProbe(for: app)
        switch documentURLProbe {
        case .meeting(let normalized, let isFocused):
            return .meeting(normalized, isFocused: app.isActive && isFocused)
        case .nonMeetingDocument(let isFocused):
            if isFocused {
                observedFocusedNonMeetingDocumentURL = true
            }
        case .noDocumentURL:
            break
        }

        guard activeTabFallbackEnabled || activeTabURLProviderOverride != nil || activeTabProbeResultProvider != nil else {
            return observedFocusedNonMeetingDocumentURL ? .noMeeting : .skipped
        }
        guard shouldAttemptActiveTabFallback(app.bundleID) else {
            return observedFocusedNonMeetingDocumentURL ? .noMeeting : .skipped
        }
        let activeTabResult = await activeTabURL(for: app)
        switch activeTabResult {
        case .failed(let code):
            let key = "\(app.bundleID):\(code)"
            if loggedAutomationFailures.insert(key).inserted {
                Self.logger.notice("Browser active-tab lookup failed for \(app.bundleID, privacy: .public), error code \(code, privacy: .public)")
            }
        case .exception(let name, let reason):
            let key = "\(app.bundleID):exception:\(name)"
            if loggedAutomationFailures.insert(key).inserted {
                Self.logger.notice(
                    "Browser active-tab lookup raised Objective-C exception for \(app.bundleID, privacy: .public): \(name, privacy: .public) (\(reason, privacy: .public))"
                )
            }
        case .url, .noURL, .timedOut, .pendingConsent:
            break
        }
        guard case .url(let url) = activeTabResult else {
            switch activeTabResult {
            case .timedOut, .pendingConsent:
                return observedFocusedNonMeetingDocumentURL ? .noMeeting : .inconclusive
            default:
                return .noMeeting
            }
        }
        guard let normalized = MeetingURLNormalizer.normalize(url) else {
            return .noMeeting
        }
        return .meeting(normalized, isFocused: app.isActive)
    }

    private func pruneCache(runningBrowserIDs: Set<String>, now: Date) {
        cachedMeetings = cachedMeetings.filter { bundleID, cached in
            runningBrowserIDs.contains(bundleID) && now.timeIntervalSince(cached.observedAt) <= cachedMeetingTTL
        }
        activeTabFallbacksAwaitingFreshResult.formIntersection(cachedMeetings.keys)
    }

    private func cachedContexts(runningApps: [RunningAppSnapshot]) -> [BrowserMeetingContext] {
        cachedMeetings.values.map { cached in
            context(cached.context, runningApps: runningApps)
        }
    }

    private func context(
        _ cached: BrowserMeetingContext,
        runningApps: [RunningAppSnapshot]
    ) -> BrowserMeetingContext {
        let app = runningApps.first { $0.bundleID == cached.bundleID }
        return BrowserMeetingContext(
            bundleID: cached.bundleID,
            appName: app?.appName ?? cached.appName,
            pid: app?.processIdentifier ?? cached.pid,
            url: cached.url,
            normalizedID: cached.normalizedID,
            platform: cached.platform,
            isFocused: cached.isFocused && (app?.isActive ?? false)
        )
    }

    private func axDocumentURLProbe(for app: RunningAppSnapshot) -> BrowserDocumentURLProbeResult {
        guard AXIsProcessTrusted() else { return .noDocumentURL }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        var observedFocusedNonMeetingDocumentURL = false
        var observedBackgroundNonMeetingDocumentURL = false
        var probedWindowIDs = Set<CFHashCode>()

        if let window = axWindowAttribute(kAXFocusedWindowAttribute, from: axApp) {
            probedWindowIDs.insert(CFHash(window))
            switch documentURLProbe(from: window, isFocused: true) {
            case .meeting(let normalized, let isFocused):
                return .meeting(normalized, isFocused: isFocused)
            case .nonMeetingDocument:
                observedFocusedNonMeetingDocumentURL = true
            case .noDocumentURL:
                break
            }
        }
        if let window = axWindowAttribute(kAXMainWindowAttribute, from: axApp) {
            if probedWindowIDs.insert(CFHash(window)).inserted {
                switch documentURLProbe(from: window, isFocused: false) {
                case .meeting(let normalized, let isFocused):
                    return .meeting(normalized, isFocused: isFocused)
                case .nonMeetingDocument:
                    observedBackgroundNonMeetingDocumentURL = true
                case .noDocumentURL:
                    break
                }
            }
        }

        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let windows = windowsRef as? [AXUIElement] else {
            if observedFocusedNonMeetingDocumentURL {
                return .nonMeetingDocument(isFocused: true)
            }
            return observedBackgroundNonMeetingDocumentURL ? .nonMeetingDocument(isFocused: false) : .noDocumentURL
        }

        for window in windows {
            guard probedWindowIDs.insert(CFHash(window)).inserted else {
                continue
            }
            switch documentURLProbe(from: window, isFocused: false) {
            case .meeting(let normalized, let isFocused):
                return .meeting(normalized, isFocused: isFocused)
            case .nonMeetingDocument:
                observedBackgroundNonMeetingDocumentURL = true
            case .noDocumentURL:
                continue
            }
        }

        if observedFocusedNonMeetingDocumentURL {
            return .nonMeetingDocument(isFocused: true)
        }
        return observedBackgroundNonMeetingDocumentURL ? .nonMeetingDocument(isFocused: false) : .noDocumentURL
    }

    private func axWindowAttribute(_ attribute: String, from app: AXUIElement) -> AXUIElement? {
        var windowRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, attribute as CFString, &windowRef) == .success,
              let window = windowRef,
              CFGetTypeID(window) == AXUIElementGetTypeID() else {
            return nil
        }
        // CFGetTypeID above verifies this bridge before the force cast.
        return (window as! AXUIElement)
    }

    private func documentURLProbe(from window: AXUIElement, isFocused: Bool) -> BrowserDocumentURLProbeResult {
        var documentRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXDocumentAttribute as CFString, &documentRef) == .success,
              let rawURL = documentRef as? String else {
            return .noDocumentURL
        }

        if let normalized = MeetingURLNormalizer.normalize(rawURL) {
            return .meeting(normalized, isFocused: isFocused)
        }
        return .nonMeetingDocument(isFocused: isFocused)
    }

    private func activeTabURL(for app: RunningAppSnapshot) async -> BrowserActiveTabProbeResult {
        if let activeTabProbeResultProvider {
            return activeTabProbeResultProvider(app)
        }
        if let activeTabURLProviderOverride {
            return activeTabURLProviderOverride(app).map(BrowserActiveTabProbeResult.url) ?? .noURL
        }
        guard Self.browserSupportsScriptingBridgeActiveTab(app.bundleID) else {
            return .noURL
        }
        let permissionStatus = automationPermissionStatusProvider?(app)
            ?? Self.automationPermissionStatus(for: app.processIdentifier, askUserIfNeeded: false)
        if permissionStatus == OSStatus(errAEEventWouldRequireUserConsent) {
            if automationConsentRequestedBundleIDs.insert(app.bundleID).inserted {
                if let automationPermissionRequester {
                    automationPermissionRequester(app)
                } else {
                    await Self.requestAutomationPermissionRestoringFocusIfNeeded(
                        for: app.processIdentifier
                    )
                }
            }
            return .pendingConsent
        }
        guard permissionStatus == noErr else {
            return .failed(Int(permissionStatus))
        }
        return await Self.activeTabURLViaScriptingBridge(for: app, deadline: Self.activeTabFallbackDeadline)
    }

    static func automationPermissionStatus(
        for processIdentifier: pid_t,
        askUserIfNeeded: Bool
    ) -> OSStatus {
        var pid = processIdentifier
        var target = AEAddressDesc()
        let createStatus = AECreateDesc(
            DescType(typeKernelProcessID),
            &pid,
            MemoryLayout<pid_t>.size,
            &target
        )
        guard createStatus == noErr else { return OSStatus(createStatus) }
        defer { AEDisposeDesc(&target) }
        return AEDeterminePermissionToAutomateTarget(
            &target,
            AEEventClass(typeWildCard),
            AEEventID(typeWildCard),
            askUserIfNeeded
        )
    }

    private static func requestAutomationPermissionRestoringFocusIfNeeded(
        for processIdentifier: pid_t
    ) async {
        let session = await MainActor.run { BrowserAutomationConsentFocusSession() }
        DispatchQueue.global(qos: .utility).async {
            _ = Self.automationPermissionStatus(for: processIdentifier, askUserIfNeeded: true)
            let completedAt = Date()
            Task { @MainActor in
                session.finish(promptCompletedAt: completedAt)
            }
        }
    }

    private static let activeTabFallbackDeadline: TimeInterval = 1.8
    private static let appleEventTicksPerSecond = 60
    private static let scriptingBridgeTimeoutSlackTicks = 12
    private static let scriptingBridgeTimeoutTicks = Int(
        (activeTabFallbackDeadline * Double(appleEventTicksPerSecond)).rounded(.up)
    ) + scriptingBridgeTimeoutSlackTicks

    private static func activeTabURLViaScriptingBridge(
        for app: RunningAppSnapshot,
        deadline: TimeInterval
    ) async -> BrowserActiveTabProbeResult {
        await withCheckedContinuation { continuation in
            let completion = BrowserActiveTabProbeCompletion(continuation)
            DispatchQueue.global(qos: .utility).async {
                completion.resume(Self.activeTabURLViaScriptingBridgeSync(for: app))
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + deadline) {
                completion.resume(.timedOut)
            }
        }
    }

    private static func activeTabURLViaScriptingBridgeSync(for app: RunningAppSnapshot) -> BrowserActiveTabProbeResult {
        // Target the existing process by PID inside an Objective-C @try/@catch
        // boundary. Bundle-id targets can relaunch a quit browser, and unguarded
        // KVC on SBObject can raise NSUndefinedKeyException (which Swift cannot
        // catch and aborts the process).
        guard browserSupportsScriptingBridgeActiveTab(app.bundleID) else {
            return .noURL
        }

        let errorDelegate = BrowserScriptingBridgeErrorDelegate()
        // SBApplication.timeout is in Apple Event ticks (1/60 s). Keep the
        // ScriptingBridge timeout slightly above the 1.8 s outer deadline so
        // the async fallback reports .timedOut before a stalled Apple Event
        // can return nil and clear cache state.
        let result = MuesliScriptingBridgeReadActiveTabURLForPID(
            app.processIdentifier,
            scriptingBridgeTabKey(for: app.bundleID),
            Self.scriptingBridgeTimeoutTicks,
            errorDelegate
        )
        return mapScriptingBridgeResult(result, errorCode: errorDelegate.errorCode)
    }

    static func scriptingBridgeTabKey(for bundleID: String) -> String {
        bundleID == "com.apple.Safari" ? "currentTab" : "activeTab"
    }

    static func activeTabURLViaScriptingBridgeObject(
        _ browser: NSObject,
        bundleID: String
    ) -> BrowserActiveTabProbeResult {
        guard browserSupportsScriptingBridgeActiveTab(bundleID) else {
            return .noURL
        }
        let result = MuesliScriptingBridgeReadActiveTabURLFromObject(
            browser,
            scriptingBridgeTabKey(for: bundleID)
        )
        return mapScriptingBridgeResult(result, errorCode: nil)
    }

    private static func mapScriptingBridgeResult(
        _ result: MuesliScriptingBridgeTabURLResult,
        errorCode: Int?
    ) -> BrowserActiveTabProbeResult {
        if let url = result.url {
            return .url(url)
        }
        if let exceptionName = result.exceptionName {
            return .exception(
                name: exceptionName,
                reason: result.exceptionReason ?? exceptionName
            )
        }
        return errorCode.map(BrowserActiveTabProbeResult.failed) ?? .noURL
    }

    // Keep aligned with MeetingCandidateResolver.browserApps in
    // native/MuesliNative/Sources/MuesliNativeApp/MeetingCandidateResolver.swift.
    // This remains an explicit allowlist because these bundle IDs are known to
    // expose window and active-tab URL fields through ScriptingBridge.
    static let scriptingBridgeActiveTabBrowserBundleIDs: Set<String> = [
        "com.apple.Safari",
        "com.google.Chrome",
        "com.brave.Browser",
        "company.thebrowser.Browser",
        "com.microsoft.edgemac",
    ]

    private static func browserSupportsScriptingBridgeActiveTab(_ bundleID: String) -> Bool {
        scriptingBridgeActiveTabBrowserBundleIDs.contains(bundleID)
    }
}

private enum BrowserMeetingURLProbeResult {
    case meeting(NormalizedMeetingURL, isFocused: Bool)
    case noMeeting
    case inconclusive
    case skipped
}

enum BrowserDocumentURLProbeResult {
    case meeting(NormalizedMeetingURL, isFocused: Bool)
    case nonMeetingDocument(isFocused: Bool)
    case noDocumentURL
}

enum BrowserActiveTabProbeResult: Equatable {
    case url(String)
    case noURL
    case timedOut
    case pendingConsent
    case failed(Int)
    case exception(name: String, reason: String)
}

private struct CachedBrowserMeeting {
    let context: BrowserMeetingContext
    let observedAt: Date
}

private final class BrowserScriptingBridgeErrorDelegate: NSObject, SBApplicationDelegate {
    private(set) var errorCode: Int?
    func eventDidFail(_ event: UnsafePointer<AppleEvent>, withError error: Error) -> Any? {
        errorCode = (error as NSError).code
        return nil
    }
}

private final class BrowserActiveTabProbeCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<BrowserActiveTabProbeResult, Never>?

    init(_ continuation: CheckedContinuation<BrowserActiveTabProbeResult, Never>) {
        self.continuation = continuation
    }

    func resume(_ value: BrowserActiveTabProbeResult) {
        lock.lock()
        let continuation = continuation
        self.continuation = nil
        lock.unlock()

        continuation?.resume(returning: value)
    }
}

enum BrowserAutomationConsentFocusPolicy {
    static let dismissTransitionGraceInterval: TimeInterval = 0.5
    static let userNotificationCenterBundleID = "com.apple.UserNotificationCenter"
    static let systemSettingsBundleID = "com.apple.systempreferences"

    static func shouldRecordExternalAppActivation(
        bundleID: String?,
        muesliBundleID: String?
    ) -> Bool {
        guard let bundleID, !bundleID.isEmpty else { return false }
        if bundleID == muesliBundleID { return false }
        if bundleID == userNotificationCenterBundleID { return false }
        return true
    }

    static func shouldRestoreMuesliFocus(
        wasMuesliActiveBeforePrompt: Bool,
        hasVisibleMainWindow: Bool,
        lastExternalAppBundleID: String?,
        lastExternalAppActivationAt: Date?,
        promptCompletedAt: Date
    ) -> Bool {
        guard wasMuesliActiveBeforePrompt, hasVisibleMainWindow else { return false }
        guard let lastExternalAppActivationAt else { return true }
        guard lastExternalAppBundleID == systemSettingsBundleID else { return false }
        return promptCompletedAt.timeIntervalSince(lastExternalAppActivationAt) <= dismissTransitionGraceInterval
    }

    static func shouldRetryRestoreFocus(frontmostBundleID: String?) -> Bool {
        frontmostBundleID == userNotificationCenterBundleID
            || frontmostBundleID == systemSettingsBundleID
    }
}

@MainActor
private final class BrowserAutomationConsentFocusSession {
    private let wasMuesliActiveBeforePrompt: Bool
    private let muesliBundleID: String?
    private var lastExternalAppBundleID: String?
    private var lastExternalAppActivationAt: Date?
    private var observer: NSObjectProtocol?

    init() {
        let muesliBundleID = Bundle.main.bundleIdentifier
        self.muesliBundleID = muesliBundleID
        let hasVisibleWindow = Self.hasVisibleMainWindow()
        self.wasMuesliActiveBeforePrompt = NSApplication.shared.isActive && hasVisibleWindow
        if wasMuesliActiveBeforePrompt {
            observer = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let bundleID = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
                MainActor.assumeIsolated {
                    self?.recordActivation(bundleID: bundleID)
                }
            }
        }
    }

    private func recordActivation(bundleID: String?) {
        if BrowserAutomationConsentFocusPolicy.shouldRecordExternalAppActivation(
            bundleID: bundleID,
            muesliBundleID: muesliBundleID
        ) {
            lastExternalAppBundleID = bundleID
            lastExternalAppActivationAt = Date()
        }
    }

    func finish(promptCompletedAt: Date = Date()) {
        if let observer {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            self.observer = nil
        }
        guard BrowserAutomationConsentFocusPolicy.shouldRestoreMuesliFocus(
            wasMuesliActiveBeforePrompt: wasMuesliActiveBeforePrompt,
            hasVisibleMainWindow: Self.hasVisibleMainWindow(),
            lastExternalAppBundleID: lastExternalAppBundleID,
            lastExternalAppActivationAt: lastExternalAppActivationAt,
            promptCompletedAt: promptCompletedAt
        ) else {
            return
        }
        let frontmostBeforeRestore = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        Self.restoreMuesliFrontmostFocus()
        if frontmostBeforeRestore == BrowserAutomationConsentFocusPolicy.userNotificationCenterBundleID {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                guard Self.hasVisibleMainWindow(),
                      BrowserAutomationConsentFocusPolicy.shouldRetryRestoreFocus(
                          frontmostBundleID: NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                      ) else {
                    return
                }
                Self.restoreMuesliFrontmostFocus()
            }
        }
    }

    private static func hasVisibleMainWindow() -> Bool {
        NSApplication.shared.windows.contains { window in
            window.isVisible && !window.isMiniaturized && window.canBecomeMain
        }
    }

    private static func restoreMuesliFrontmostFocus() {
        if let mainWindow = NSApplication.shared.windows.first(where: {
            $0.isVisible && !$0.isMiniaturized && $0.canBecomeMain
        }) {
            mainWindow.makeKeyAndOrderFront(nil)
            mainWindow.orderFrontRegardless()
        }
        NSRunningApplication.current.activate(options: [.activateAllWindows])
        NSApplication.shared.activate(ignoringOtherApps: true)
    }
}

enum BrowserAutomationTargetAuthorization: Equatable, Sendable {
    case granted
    case notDetermined
    case denied
    case unavailable

    init(status: OSStatus) {
        switch status {
        case noErr:
            self = .granted
        case OSStatus(errAEEventWouldRequireUserConsent):
            self = .notDetermined
        case OSStatus(errAEEventNotPermitted):
            self = .denied
        default:
            self = .unavailable
        }
    }
}

struct BrowserAutomationTargetStatus: Equatable, Sendable {
    let bundleID: String
    let appName: String
    let processIdentifier: pid_t
    let authorization: BrowserAutomationTargetAuthorization
}

struct BrowserAutomationPermissionSnapshot: Equatable, Sendable {
    let targets: [BrowserAutomationTargetStatus]

    var granted: Bool {
        !targets.isEmpty && targets.allSatisfy { $0.authorization == .granted }
    }

    var canRequest: Bool {
        targets.contains { $0.authorization == .notDetermined }
    }

    var actionTitle: String {
        canRequest ? "Grant" : "Open Settings"
    }

    var description: String? {
        guard !targets.isEmpty else {
            return "Open a supported browser to check or grant access."
        }
        guard !granted else { return nil }
        let grantedTargets = targets.filter { $0.authorization == .granted }
        guard !grantedTargets.isEmpty else { return nil }
        let grantedNames = Self.formattedNames(grantedTargets.map(\.appName))
        let pendingTargets = targets.filter { $0.authorization == .notDetermined }
        if !pendingTargets.isEmpty {
            let pendingNames = Self.formattedNames(pendingTargets.map(\.appName))
            return "\(grantedNames) granted; grant access for \(pendingNames)."
        }
        let deniedTargets = targets.filter { $0.authorization == .denied }
        if !deniedTargets.isEmpty {
            let deniedNames = Self.formattedNames(deniedTargets.map(\.appName))
            return "\(grantedNames) granted; allow \(deniedNames) in System Settings."
        }
        return nil
    }

    private static func formattedNames(_ names: [String]) -> String {
        switch names.count {
        case 0: return ""
        case 1: return names[0]
        case 2: return "\(names[0]) and \(names[1])"
        default:
            let head = names.dropLast().joined(separator: ", ")
            return "\(head), and \(names.last ?? "")"
        }
    }

    static func runningSupportedBrowsers(
        from runningApplications: [NSRunningApplication] = NSWorkspace.shared.runningApplications
    ) -> [RunningAppSnapshot] {
        var byBundleID: [String: RunningAppSnapshot] = [:]
        for app in runningApplications {
            guard let bundleID = app.bundleIdentifier,
                  BrowserMeetingActivityCollector.scriptingBridgeActiveTabBrowserBundleIDs.contains(bundleID),
                  app.processIdentifier > 0 else {
                continue
            }
            let snapshot = RunningAppSnapshot(
                bundleID: bundleID,
                appName: app.localizedName ?? MeetingCandidateResolver.browserApps[bundleID] ?? bundleID,
                processIdentifier: app.processIdentifier,
                isActive: app.isActive
            )
            if let existing = byBundleID[bundleID], existing.isActive, !snapshot.isActive {
                continue
            }
            byBundleID[bundleID] = snapshot
        }
        return byBundleID.values.sorted {
            $0.appName.localizedCaseInsensitiveCompare($1.appName) == .orderedAscending
        }
    }

    static func evaluate(
        runningBrowsers: [RunningAppSnapshot],
        statusProvider: @Sendable (RunningAppSnapshot) -> OSStatus = {
            BrowserMeetingActivityCollector.automationPermissionStatus(
                for: $0.processIdentifier,
                askUserIfNeeded: false
            )
        }
    ) -> Self {
        let targets = runningBrowsers.compactMap { browser -> BrowserAutomationTargetStatus? in
            let authorization = BrowserAutomationTargetAuthorization(status: statusProvider(browser))
            guard authorization != .unavailable else { return nil }
            return BrowserAutomationTargetStatus(
                bundleID: browser.bundleID,
                appName: browser.appName,
                processIdentifier: browser.processIdentifier,
                authorization: authorization
            )
        }
        return Self(targets: targets)
    }
}

@MainActor
@Observable
final class BrowserAutomationPermissionState {
    private(set) var snapshot = BrowserAutomationPermissionSnapshot(targets: [])
    private(set) var hasChecked = false
    private(set) var requesting = false

    private var refreshGeneration = 0
    private var refreshTask: Task<Void, Never>?

    private let runningBrowsersProvider: @MainActor () -> [RunningAppSnapshot]
    private let statusProvider: @Sendable (RunningAppSnapshot) -> OSStatus
    private let consentRequester: @Sendable (BrowserAutomationTargetStatus) -> OSStatus
    private let openAutomationSettings: @MainActor () -> Void

    init(
        runningBrowsersProvider: @escaping @MainActor () -> [RunningAppSnapshot] = {
            BrowserAutomationPermissionSnapshot.runningSupportedBrowsers()
        },
        statusProvider: @escaping @Sendable (RunningAppSnapshot) -> OSStatus = {
            BrowserMeetingActivityCollector.automationPermissionStatus(
                for: $0.processIdentifier,
                askUserIfNeeded: false
            )
        },
        consentRequester: @escaping @Sendable (BrowserAutomationTargetStatus) -> OSStatus = {
            BrowserMeetingActivityCollector.automationPermissionStatus(
                for: $0.processIdentifier,
                askUserIfNeeded: true
            )
        },
        openAutomationSettings: @escaping @MainActor () -> Void = {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
                NSWorkspace.shared.open(url)
            }
        }
    ) {
        self.runningBrowsersProvider = runningBrowsersProvider
        self.statusProvider = statusProvider
        self.consentRequester = consentRequester
        self.openAutomationSettings = openAutomationSettings
    }

    func refresh() {
        refreshTask?.cancel()
        refreshGeneration &+= 1
        let generation = refreshGeneration
        let browsers = runningBrowsersProvider()
        let statusProvider = self.statusProvider
        refreshTask = Task { @MainActor [weak self] in
            let captured = await Task.detached(priority: .utility) {
                BrowserAutomationPermissionSnapshot.evaluate(
                    runningBrowsers: browsers,
                    statusProvider: statusProvider
                )
            }.value
            guard let self, !Task.isCancelled, self.refreshGeneration == generation else { return }
            self.snapshot = captured
            self.hasChecked = true
            self.refreshTask = nil
        }
    }

    func cancelRefresh() {
        refreshTask?.cancel()
        refreshTask = nil
    }

    func requestAccess() async {
        guard !requesting else { return }
        refreshTask?.cancel()
        refreshTask = nil
        requesting = true
        defer { requesting = false }

        let initialBrowsers = runningBrowsersProvider()
        let statusProvider = self.statusProvider
        let current = await Task.detached(priority: .utility) {
            BrowserAutomationPermissionSnapshot.evaluate(
                runningBrowsers: initialBrowsers,
                statusProvider: statusProvider
            )
        }.value
        refreshGeneration &+= 1
        snapshot = current
        hasChecked = true

        let pendingTargets = current.targets.filter { $0.authorization == .notDetermined }
        guard !pendingTargets.isEmpty else {
            if !current.granted {
                openAutomationSettings()
            }
            return
        }

        let consentRequester = self.consentRequester
        for target in pendingTargets {
            let focusSession = BrowserAutomationConsentFocusSession()
            let completedAt = await Task.detached(priority: .utility) { () -> Date in
                _ = consentRequester(target)
                return Date()
            }.value
            focusSession.finish(promptCompletedAt: completedAt)
        }

        let updatedBrowsers = runningBrowsersProvider()
        let updated = await Task.detached(priority: .utility) {
            BrowserAutomationPermissionSnapshot.evaluate(
                runningBrowsers: updatedBrowsers,
                statusProvider: statusProvider
            )
        }.value
        refreshGeneration &+= 1
        snapshot = updated
        hasChecked = true
    }
}
