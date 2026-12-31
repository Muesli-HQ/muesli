import Darwin
import Foundation
import ObjCExceptionBridge
import Testing
@testable import MuesliNativeApp

@Suite("BrowserMeetingActivityCollector")
struct BrowserMeetingActivityCollectorTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("ScriptingBridge browser allowlist stays aligned with meeting browser resolver")
    func scriptingBridgeBrowserAllowlistStaysAlignedWithMeetingBrowserResolver() {
        #expect(
            BrowserMeetingActivityCollector.scriptingBridgeActiveTabBrowserBundleIDs
                == Set(MeetingCandidateResolver.browserApps.keys)
        )
    }

    private func chrome(isActive: Bool) -> RunningAppSnapshot {
        RunningAppSnapshot(
            bundleID: "com.google.Chrome",
            appName: "Chrome",
            processIdentifier: 1234,
            isActive: isActive
        )
    }

    private func brave(isActive: Bool) -> RunningAppSnapshot {
        RunningAppSnapshot(
            bundleID: "com.brave.Browser",
            appName: "Brave Browser",
            processIdentifier: 4321,
            isActive: isActive
        )
    }

    @Test("automation failure does not invent a meeting and recovers on a later lookup")
    func automationFailureThenRecovery() async {
        var result: BrowserActiveTabProbeResult = .failed(-1743)
        let collector = BrowserMeetingActivityCollector(
            documentURLProbeProvider: { _ in .noDocumentURL },
            activeTabProbeResultProvider: { _ in result }
        )
        let failed = await collector.collect(runningApps: [chrome(isActive: true)], refresh: true, now: now)
        #expect(failed.isEmpty)
        result = .url("https://meet.google.com/pwm-txwq-txy")
        let recovered = await collector.collect(runningApps: [chrome(isActive: true)], refresh: true, now: now.addingTimeInterval(1))
        #expect(recovered.first?.platform == .googleMeet)
    }

    @Test("refresh probes inactive uncached browsers")
    func refreshProbesInactiveUncachedBrowsers() async {
        let collector = BrowserMeetingActivityCollector(
            focusedDocumentURLProvider: { app in
                app.bundleID == "com.google.Chrome" ? "https://meet.google.com/pwm-txwq-txy" : nil
            }
        )

        let meetings = await collector.collect(
            runningApps: [chrome(isActive: false)],
            refresh: true,
            now: now,
            shouldAttemptActiveTabFallback: { _ in false }
        )

        #expect(meetings.map(\.normalizedID) == ["googleMeet:meet.google.com/pwm-txwq-txy"])
        #expect(meetings.first?.isFocused == false)
    }

    @Test("refresh clears stale cached room when focused document is not a meeting URL")
    func refreshClearsStaleCachedRoomWhenFocusedDocumentIsNotMeetingURL() async {
        var focusedURL: String? = "https://meet.google.com/pwm-txwq-txy"
        let collector = BrowserMeetingActivityCollector(
            focusedDocumentURLProvider: { _ in focusedURL }
        )

        let first = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: true,
            now: now,
            shouldAttemptActiveTabFallback: { _ in false }
        )

        focusedURL = "https://example.com"
        let second = await collector.collect(
            runningApps: [chrome(isActive: false)],
            refresh: true,
            now: now.addingTimeInterval(1),
            shouldAttemptActiveTabFallback: { _ in false }
        )
        let cachedAfterFailedRefresh = await collector.collect(
            runningApps: [chrome(isActive: false)],
            refresh: false,
            now: now.addingTimeInterval(2),
            shouldAttemptActiveTabFallback: { _ in false }
        )

        #expect(first.count == 1)
        #expect(second.isEmpty)
        #expect(cachedAfterFailedRefresh.isEmpty)
    }

    @Test("refresh falls through to active-tab fallback when document URL is not a meeting")
    func refreshFallsThroughToActiveTabFallbackWhenDocumentURLIsNotMeeting() async {
        let collector = BrowserMeetingActivityCollector(
            focusedDocumentURLProvider: { _ in "https://example.com" },
            activeTabURLProvider: { _ in "https://meet.google.com/pwm-txwq-txy" }
        )

        let meetings = await collector.collect(
            runningApps: [chrome(isActive: false)],
            refresh: true,
            now: now,
            shouldAttemptActiveTabFallback: { _ in true }
        )

        #expect(meetings.map(\.normalizedID) == ["googleMeet:meet.google.com/pwm-txwq-txy"])
    }

    @Test("refresh prefers listed meeting URL over focused non-meeting document")
    func refreshPrefersListedMeetingURLOverFocusedNonMeetingDocument() async {
        let collector = BrowserMeetingActivityCollector(
            focusedDocumentURLProvider: { _ in "https://example.com" },
            documentURLProbeProvider: { _ in
                .meeting(
                    MeetingURLNormalizer.normalize("https://meet.google.com/pwm-txwq-txy")!,
                    isFocused: false
                )
            }
        )

        let meetings = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: true,
            now: now,
            shouldAttemptActiveTabFallback: { _ in false }
        )

        #expect(meetings.map(\.normalizedID) == ["googleMeet:meet.google.com/pwm-txwq-txy"])
        #expect(meetings.first?.isFocused == false)
    }

    @Test("refresh skips cached room when ordinary active-tab fallback probe is throttled")
    func refreshSkipsCachedRoomWhenOrdinaryActiveTabFallbackProbeIsThrottled() async {
        var activeTabURL: String? = "https://meet.google.com/pwm-txwq-txy"
        let collector = BrowserMeetingActivityCollector(
            activeTabURLProvider: { _ in activeTabURL }
        )

        let first = await collector.collect(
            runningApps: [chrome(isActive: false)],
            refresh: true,
            now: now,
            shouldAttemptActiveTabFallback: { _ in true }
        )

        activeTabURL = nil
        let second = await collector.collect(
            runningApps: [chrome(isActive: false)],
            refresh: true,
            now: now.addingTimeInterval(1),
            shouldAttemptActiveTabFallback: { _ in false }
        )
        let cachedAfterSkippedRefresh = await collector.collect(
            runningApps: [chrome(isActive: false)],
            refresh: false,
            now: now.addingTimeInterval(2),
            shouldAttemptActiveTabFallback: { _ in false }
        )

        #expect(first.count == 1)
        #expect(second.isEmpty)
        #expect(cachedAfterSkippedRefresh.map(\.normalizedID) == ["googleMeet:meet.google.com/pwm-txwq-txy"])
    }

    @Test("refresh returns cached room when active-tab fallback times out")
    func refreshReturnsCachedRoomWhenActiveTabFallbackTimesOut() async {
        var activeTabResult: BrowserActiveTabProbeResult = .url("https://meet.google.com/pwm-txwq-txy")
        var documentURLProbe: BrowserDocumentURLProbeResult = .noDocumentURL
        let collector = BrowserMeetingActivityCollector(
            documentURLProbeProvider: { _ in documentURLProbe },
            activeTabProbeResultProvider: { _ in activeTabResult }
        )

        let first = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: true,
            now: now,
            shouldAttemptActiveTabFallback: { _ in true }
        )

        activeTabResult = .timedOut
        let second = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: true,
            now: now.addingTimeInterval(1),
            shouldAttemptActiveTabFallback: { _ in true }
        )
        let cachedAfterTimeout = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: false,
            now: now.addingTimeInterval(2),
            shouldAttemptActiveTabFallback: { _ in false }
        )
        let throttledAfterTimeout = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: true,
            now: now.addingTimeInterval(3),
            shouldAttemptActiveTabFallback: { _ in false }
        )

        documentURLProbe = .nonMeetingDocument(isFocused: false)
        let throttledAfterBackgroundNonMeetingDocument = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: true,
            now: now.addingTimeInterval(4),
            shouldAttemptActiveTabFallback: { _ in false }
        )

        documentURLProbe = .nonMeetingDocument(isFocused: true)
        let clearedByNonMeetingDocument = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: true,
            now: now.addingTimeInterval(5),
            shouldAttemptActiveTabFallback: { _ in false }
        )
        let cachedAfterNonMeetingDocument = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: false,
            now: now.addingTimeInterval(6),
            shouldAttemptActiveTabFallback: { _ in false }
        )

        #expect(first.count == 1)
        #expect(second.map(\.normalizedID) == ["googleMeet:meet.google.com/pwm-txwq-txy"])
        #expect(cachedAfterTimeout.map(\.normalizedID) == ["googleMeet:meet.google.com/pwm-txwq-txy"])
        #expect(throttledAfterTimeout.map(\.normalizedID) == ["googleMeet:meet.google.com/pwm-txwq-txy"])
        #expect(throttledAfterBackgroundNonMeetingDocument.map(\.normalizedID) == ["googleMeet:meet.google.com/pwm-txwq-txy"])
        #expect(clearedByNonMeetingDocument.isEmpty)
        #expect(cachedAfterNonMeetingDocument.isEmpty)
    }

    @Test("refresh clears cache when active-tab fallback probe runs and finds no meeting URL")
    func refreshClearsCacheWhenActiveTabFallbackProbeFindsNoMeetingURL() async {
        var activeTabURL: String? = "https://meet.google.com/pwm-txwq-txy"
        let collector = BrowserMeetingActivityCollector(
            activeTabURLProvider: { _ in activeTabURL }
        )

        let first = await collector.collect(
            runningApps: [chrome(isActive: false)],
            refresh: true,
            now: now,
            shouldAttemptActiveTabFallback: { _ in true }
        )

        activeTabURL = "https://example.com"
        let second = await collector.collect(
            runningApps: [chrome(isActive: false)],
            refresh: true,
            now: now.addingTimeInterval(1),
            shouldAttemptActiveTabFallback: { _ in true }
        )
        let cachedAfterFailedRefresh = await collector.collect(
            runningApps: [chrome(isActive: false)],
            refresh: false,
            now: now.addingTimeInterval(2),
            shouldAttemptActiveTabFallback: { _ in false }
        )

        #expect(first.count == 1)
        #expect(second.isEmpty)
        #expect(cachedAfterFailedRefresh.isEmpty)
    }

    @Test("refresh clears cache when active-tab fallback has no URL")
    func refreshClearsCacheWhenActiveTabFallbackHasNoURL() async {
        var activeTabURL: String? = "https://meet.google.com/pwm-txwq-txy"
        let collector = BrowserMeetingActivityCollector(
            activeTabURLProvider: { _ in activeTabURL }
        )

        let first = await collector.collect(
            runningApps: [chrome(isActive: false)],
            refresh: true,
            now: now,
            shouldAttemptActiveTabFallback: { _ in true }
        )

        activeTabURL = nil
        let second = await collector.collect(
            runningApps: [chrome(isActive: false)],
            refresh: true,
            now: now.addingTimeInterval(1),
            shouldAttemptActiveTabFallback: { _ in true }
        )
        let cachedAfterMissingURL = await collector.collect(
            runningApps: [chrome(isActive: false)],
            refresh: false,
            now: now.addingTimeInterval(2),
            shouldAttemptActiveTabFallback: { _ in false }
        )

        #expect(first.count == 1)
        #expect(second.isEmpty)
        #expect(cachedAfterMissingURL.isEmpty)
    }

    @Test("refresh skips active-tab fallback when fallback is disabled")
    func refreshSkipsActiveTabFallbackWhenFallbackIsDisabled() async {
        var didAttemptActiveTabFallbackProbe = false
        let collector = BrowserMeetingActivityCollector(activeTabFallbackEnabled: false)

        let meetings = await collector.collect(
            runningApps: [brave(isActive: false)],
            refresh: true,
            now: now,
            shouldAttemptActiveTabFallback: { _ in
                didAttemptActiveTabFallbackProbe = true
                return true
            }
        )

        #expect(meetings.isEmpty)
        #expect(didAttemptActiveTabFallbackProbe == false)
    }

    @Test("refresh preserves cache when fallback is disabled and document URL is unavailable")
    func refreshPreservesCacheWhenFallbackIsDisabledAndDocumentURLIsUnavailable() async {
        var focusedURL: String? = "https://meet.google.com/pwm-txwq-txy"
        let collector = BrowserMeetingActivityCollector(
            focusedDocumentURLProvider: { _ in focusedURL },
            activeTabFallbackEnabled: false
        )

        let first = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: true,
            now: now,
            shouldAttemptActiveTabFallback: { _ in true }
        )

        focusedURL = nil
        let second = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: true,
            now: now.addingTimeInterval(1),
            shouldAttemptActiveTabFallback: { _ in true }
        )
        let cachedAfterUnavailableDocument = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: false,
            now: now.addingTimeInterval(2),
            shouldAttemptActiveTabFallback: { _ in false }
        )

        #expect(first.count == 1)
        #expect(second.isEmpty)
        #expect(cachedAfterUnavailableDocument.map(\.normalizedID) == ["googleMeet:meet.google.com/pwm-txwq-txy"])
    }

    @Test("non-refresh pass can reuse recent cached browser room")
    func nonRefreshPassCanReuseRecentCachedRoom() async {
        var focusedURL: String? = "https://meet.google.com/pwm-txwq-txy"
        let collector = BrowserMeetingActivityCollector(
            focusedDocumentURLProvider: { _ in focusedURL }
        )

        _ = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: true,
            now: now,
            shouldAttemptActiveTabFallback: { _ in false }
        )

        focusedURL = nil
        let cached = await collector.collect(
            runningApps: [chrome(isActive: false)],
            refresh: false,
            now: now.addingTimeInterval(1),
            shouldAttemptActiveTabFallback: { _ in false }
        )

        #expect(cached.map(\.normalizedID) == ["googleMeet:meet.google.com/pwm-txwq-txy"])
        #expect(cached.first?.isFocused == false)
    }

    @Test("non-refresh pass does not promote cached background room to focused")
    func nonRefreshPassDoesNotPromoteCachedBackgroundRoomToFocused() async {
        let collector = BrowserMeetingActivityCollector(
            activeTabURLProvider: { _ in "https://meet.google.com/pwm-txwq-txy" }
        )

        _ = await collector.collect(
            runningApps: [chrome(isActive: false)],
            refresh: true,
            now: now,
            shouldAttemptActiveTabFallback: { _ in true }
        )

        let cached = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: false,
            now: now.addingTimeInterval(1),
            shouldAttemptActiveTabFallback: { _ in false }
        )

        #expect(cached.map(\.normalizedID) == ["googleMeet:meet.google.com/pwm-txwq-txy"])
        #expect(cached.first?.isFocused == false)
    }

    // MARK: - Objective-C ScriptingBridge Exception Boundary

    private final class MockScriptingBridgeBrowser: NSObject {
        @objc let windows: Any
        init(windows: Any) {
            self.windows = windows
        }
    }

    private final class MockChromiumWindow: NSObject {
        @objc let activeTab: Any?
        init(activeTab: Any?) {
            self.activeTab = activeTab
        }
    }

    private final class MockSafariWindow: NSObject {
        @objc let currentTab: Any?
        init(currentTab: Any?) {
            self.currentTab = currentTab
        }
    }

    private final class MockBrowserTab: NSObject {
        @objc let URL: Any?
        init(url: Any?) {
            self.URL = url
        }
    }

    private final class ThrowingScriptingBridgeBrowser: NSObject {
        @objc var windows: Any {
            NSException(name: .genericException, reason: "Simulated ScriptingBridge failure").raise()
            return []
        }
    }

    @Test("ScriptingBridge bridge catches NSUndefinedKeyException on missing windows key")
    func scriptingBridgeCatchesMissingWindowsKey() {
        let bareObject = NSObject()
        let result = BrowserMeetingActivityCollector.activeTabURLViaScriptingBridgeObject(
            bareObject,
            bundleID: "com.google.Chrome"
        )

        guard case .exception(let name, _) = result else {
            Issue.record("Expected .exception, got \(result)")
            return
        }
        #expect(name == NSExceptionName.undefinedKeyException.rawValue)
    }

    @Test("ScriptingBridge bridge catches NSUndefinedKeyException on missing tab key",
          arguments: ["com.google.Chrome", "com.apple.Safari", "company.thebrowser.Browser"])
    func scriptingBridgeCatchesMissingTabKey(bundleID: String) {
        let browser = MockScriptingBridgeBrowser(windows: [NSObject()])
        let result = BrowserMeetingActivityCollector.activeTabURLViaScriptingBridgeObject(
            browser,
            bundleID: bundleID
        )

        guard case .exception(let name, _) = result else {
            Issue.record("Expected .exception for \(bundleID), got \(result)")
            return
        }
        #expect(name == NSExceptionName.undefinedKeyException.rawValue)
    }

    @Test("ScriptingBridge bridge catches NSUndefinedKeyException on missing URL key")
    func scriptingBridgeCatchesMissingURLKey() {
        let browser = MockScriptingBridgeBrowser(windows: [MockChromiumWindow(activeTab: NSObject())])
        let result = BrowserMeetingActivityCollector.activeTabURLViaScriptingBridgeObject(
            browser,
            bundleID: "com.google.Chrome"
        )

        guard case .exception(let name, _) = result else {
            Issue.record("Expected .exception, got \(result)")
            return
        }
        #expect(name == NSExceptionName.undefinedKeyException.rawValue)
    }

    @Test("ScriptingBridge bridge catches arbitrary NSException from dynamic getter")
    func scriptingBridgeCatchesDynamicGetterException() {
        let result = BrowserMeetingActivityCollector.activeTabURLViaScriptingBridgeObject(
            ThrowingScriptingBridgeBrowser(),
            bundleID: "com.apple.Safari"
        )

        guard case .exception(let name, let reason) = result else {
            Issue.record("Expected .exception, got \(result)")
            return
        }
        #expect(name == NSExceptionName.genericException.rawValue)
        #expect(reason.contains("Simulated ScriptingBridge failure"))
    }

    @Test("ScriptingBridge bridge handles empty windows, NSNull entries, and valid Chrome/Safari tabs")
    func scriptingBridgeHandlesEmptyNullAndValidTabs() {
        let emptyResult = BrowserMeetingActivityCollector.activeTabURLViaScriptingBridgeObject(
            MockScriptingBridgeBrowser(windows: []),
            bundleID: "com.google.Chrome"
        )
        #expect(emptyResult == .noURL)

        let nullWindowResult = BrowserMeetingActivityCollector.activeTabURLViaScriptingBridgeObject(
            MockScriptingBridgeBrowser(windows: [NSNull()]),
            bundleID: "com.google.Chrome"
        )
        #expect(nullWindowResult == .noURL)

        let chromeBrowser = MockScriptingBridgeBrowser(
            windows: [MockChromiumWindow(activeTab: MockBrowserTab(url: "https://meet.google.com/abc-defg-hij"))]
        )
        #expect(
            BrowserMeetingActivityCollector.activeTabURLViaScriptingBridgeObject(
                chromeBrowser,
                bundleID: "com.google.Chrome"
            ) == .url("https://meet.google.com/abc-defg-hij")
        )

        let safariBrowser = MockScriptingBridgeBrowser(
            windows: [MockSafariWindow(currentTab: MockBrowserTab(url: "https://meet.google.com/xyz-uvwx-rst"))]
        )
        #expect(
            BrowserMeetingActivityCollector.activeTabURLViaScriptingBridgeObject(
                safariBrowser,
                bundleID: "com.apple.Safari"
            ) == .url("https://meet.google.com/xyz-uvwx-rst")
        )
    }

    @Test("collector treats ScriptingBridge exception as non-fatal and recovers on later lookup")
    func exceptionProbeDoesNotInventMeetingAndRecovers() async {
        var result: BrowserActiveTabProbeResult = .exception(
            name: NSExceptionName.undefinedKeyException.rawValue,
            reason: "undefined key"
        )
        let collector = BrowserMeetingActivityCollector(
            activeTabProbeResultProvider: { _ in result }
        )

        let first = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: true,
            now: now,
            shouldAttemptActiveTabFallback: { _ in true }
        )
        #expect(first.isEmpty)

        result = .url("https://meet.google.com/abc-defg-hij")
        let second = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: true,
            now: now.addingTimeInterval(15),
            shouldAttemptActiveTabFallback: { _ in true }
        )
        #expect(second.map(\.normalizedID) == ["googleMeet:meet.google.com/abc-defg-hij"])
    }

    @Test("ScriptingBridge bridge releases intermediate proxies when a later KVC getter throws")
    func scriptingBridgeReleasesProxiesWhenGetterThrows() {
        weak var weakBrowser: MockScriptingBridgeBrowser?
        weak var weakWindow: NSObject?
        weak var weakTab: NSObject?

        autoreleasepool {
            let throwingWindow = NSObject()
            let browser = MockScriptingBridgeBrowser(windows: [throwingWindow])
            weakBrowser = browser
            weakWindow = throwingWindow

            let result = BrowserMeetingActivityCollector.activeTabURLViaScriptingBridgeObject(
                browser,
                bundleID: "com.google.Chrome"
            )
            guard case .exception(let name, _) = result else {
                Issue.record("Expected .exception on missing activeTab, got \(result)")
                return
            }
            #expect(name == NSExceptionName.undefinedKeyException.rawValue)
        }
        #expect(weakBrowser == nil)
        #expect(weakWindow == nil)

        autoreleasepool {
            let throwingTab = NSObject()
            let window = MockChromiumWindow(activeTab: throwingTab)
            let browser = MockScriptingBridgeBrowser(windows: [window])
            weakBrowser = browser
            weakWindow = window
            weakTab = throwingTab

            let result = BrowserMeetingActivityCollector.activeTabURLViaScriptingBridgeObject(
                browser,
                bundleID: "com.google.Chrome"
            )
            guard case .exception(let name, _) = result else {
                Issue.record("Expected .exception on missing URL, got \(result)")
                return
            }
            #expect(name == NSExceptionName.undefinedKeyException.rawValue)
        }
        #expect(weakBrowser == nil)
        #expect(weakWindow == nil)
        #expect(weakTab == nil)
    }

    @Test("live PID ScriptingBridge probe against non-scriptable process catches real SBObject NSUndefinedKeyException")
    func livePIDScriptingBridgeProbeCatchesRealSBObjectException() {
        let result = MuesliScriptingBridgeReadActiveTabURLForPID(
            getpid(),
            "activeTab",
            120,
            nil
        )

        #expect(result.url == nil)
        #expect(result.exceptionName == NSExceptionName.undefinedKeyException.rawValue)
    }

    @Test("undetermined Automation permission requests consent once without sending a short-timeout AppleEvent")
    func undeterminedAutomationPermissionRequestsConsentOnce() async {
        var consentRequests = 0
        let collector = BrowserMeetingActivityCollector(
            documentURLProbeProvider: { _ in .noDocumentURL },
            automationPermissionStatusProvider: { _ in OSStatus(-1744) },
            automationPermissionRequester: { _ in consentRequests += 1 }
        )

        let first = await collector.collect(runningApps: [chrome(isActive: true)], refresh: true, now: now)
        let second = await collector.collect(runningApps: [chrome(isActive: true)], refresh: true, now: now.addingTimeInterval(20))

        #expect(first.isEmpty)
        #expect(second.isEmpty)
        #expect(consentRequests == 1)
    }

    @Test("pending Automation consent preserves cached AX room until TTL or focused non-meeting document")
    func pendingAutomationConsentPreservesCachedRoomUntilFocusedNonMeetingDocument() async {
        var documentProbe: BrowserDocumentURLProbeResult = .meeting(
            MeetingURLNormalizer.normalize("https://meet.google.com/pwm-txwq-txy")!,
            isFocused: true
        )
        let collector = BrowserMeetingActivityCollector(
            documentURLProbeProvider: { _ in documentProbe },
            automationPermissionStatusProvider: { _ in OSStatus(-1744) },
            automationPermissionRequester: { _ in }
        )

        let initial = await collector.collect(runningApps: [chrome(isActive: true)], refresh: true, now: now)
        #expect(initial.map(\.normalizedID) == ["googleMeet:meet.google.com/pwm-txwq-txy"])

        // When AX temporarily cannot read a document URL while Automation consent is pending, preserve cached room.
        documentProbe = .noDocumentURL
        let whilePending = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: true,
            now: now.addingTimeInterval(5)
        )
        #expect(whilePending.map(\.normalizedID) == ["googleMeet:meet.google.com/pwm-txwq-txy"])

        // A focused non-meeting AX document still clears stale evidence immediately.
        documentProbe = .nonMeetingDocument(isFocused: true)
        let afterNonMeeting = await collector.collect(
            runningApps: [chrome(isActive: true)],
            refresh: true,
            now: now.addingTimeInterval(10)
        )
        #expect(afterNonMeeting.isEmpty)
    }

    @Test("denied Automation permission does not re-prompt")
    func deniedAutomationPermissionDoesNotReprompt() async {
        var consentRequests = 0
        let collector = BrowserMeetingActivityCollector(
            documentURLProbeProvider: { _ in .noDocumentURL },
            automationPermissionStatusProvider: { _ in OSStatus(-1743) },
            automationPermissionRequester: { _ in consentRequests += 1 }
        )

        let meetings = await collector.collect(runningApps: [chrome(isActive: true)], refresh: true, now: now)

        #expect(meetings.isEmpty)
        #expect(consentRequests == 0)
    }

    @Test("Automation consent focus policy ignores Muesli and UserNotificationCenter activations")
    func automationConsentFocusPolicyIgnoresSelfAndNotificationCenter() {
        #expect(
            !BrowserAutomationConsentFocusPolicy.shouldRecordExternalAppActivation(
                bundleID: "com.muesli.dev.c",
                muesliBundleID: "com.muesli.dev.c"
            )
        )
        #expect(
            !BrowserAutomationConsentFocusPolicy.shouldRecordExternalAppActivation(
                bundleID: BrowserAutomationConsentFocusPolicy.userNotificationCenterBundleID,
                muesliBundleID: "com.muesli.dev.c"
            )
        )
        #expect(
            !BrowserAutomationConsentFocusPolicy.shouldRecordExternalAppActivation(
                bundleID: nil,
                muesliBundleID: "com.muesli.dev.c"
            )
        )
        #expect(
            BrowserAutomationConsentFocusPolicy.shouldRecordExternalAppActivation(
                bundleID: "com.apple.systempreferences",
                muesliBundleID: "com.muesli.dev.c"
            )
        )
    }

    @Test("Automation consent focus policy restores Muesli when dismissal activates background System Settings")
    func automationConsentFocusPolicyRestoresFocusAcrossDismissalTransition() {
        let completedAt = now.addingTimeInterval(5)
        #expect(
            BrowserAutomationConsentFocusPolicy.shouldRestoreMuesliFocus(
                wasMuesliActiveBeforePrompt: true,
                hasVisibleMainWindow: true,
                lastExternalAppBundleID: nil,
                lastExternalAppActivationAt: nil,
                promptCompletedAt: completedAt
            )
        )
        #expect(
            BrowserAutomationConsentFocusPolicy.shouldRestoreMuesliFocus(
                wasMuesliActiveBeforePrompt: true,
                hasVisibleMainWindow: true,
                lastExternalAppBundleID: BrowserAutomationConsentFocusPolicy.systemSettingsBundleID,
                lastExternalAppActivationAt: completedAt.addingTimeInterval(-0.02),
                promptCompletedAt: completedAt
            )
        )
        #expect(
            !BrowserAutomationConsentFocusPolicy.shouldRestoreMuesliFocus(
                wasMuesliActiveBeforePrompt: true,
                hasVisibleMainWindow: true,
                lastExternalAppBundleID: "com.apple.dt.Xcode",
                lastExternalAppActivationAt: completedAt.addingTimeInterval(-0.02),
                promptCompletedAt: completedAt
            )
        )
        #expect(
            !BrowserAutomationConsentFocusPolicy.shouldRestoreMuesliFocus(
                wasMuesliActiveBeforePrompt: true,
                hasVisibleMainWindow: true,
                lastExternalAppBundleID: BrowserAutomationConsentFocusPolicy.systemSettingsBundleID,
                lastExternalAppActivationAt: completedAt.addingTimeInterval(-2.0),
                promptCompletedAt: completedAt
            )
        )
        #expect(
            !BrowserAutomationConsentFocusPolicy.shouldRestoreMuesliFocus(
                wasMuesliActiveBeforePrompt: false,
                hasVisibleMainWindow: true,
                lastExternalAppBundleID: nil,
                lastExternalAppActivationAt: nil,
                promptCompletedAt: completedAt
            )
        )
        #expect(
            !BrowserAutomationConsentFocusPolicy.shouldRestoreMuesliFocus(
                wasMuesliActiveBeforePrompt: true,
                hasVisibleMainWindow: false,
                lastExternalAppBundleID: nil,
                lastExternalAppActivationAt: nil,
                promptCompletedAt: completedAt
            )
        )
        #expect(
            BrowserAutomationConsentFocusPolicy.shouldRetryRestoreFocus(
                frontmostBundleID: BrowserAutomationConsentFocusPolicy.userNotificationCenterBundleID
            )
        )
        #expect(
            BrowserAutomationConsentFocusPolicy.shouldRetryRestoreFocus(
                frontmostBundleID: BrowserAutomationConsentFocusPolicy.systemSettingsBundleID
            )
        )
        #expect(
            !BrowserAutomationConsentFocusPolicy.shouldRetryRestoreFocus(
                frontmostBundleID: "com.apple.dt.Xcode"
            )
        )
    }

    @Test("BrowserAutomationPermissionSnapshot reports granted, grantable, denied, mixed, and no-browser states")
    func browserAutomationPermissionSnapshotStates() {
        let chromeApp = RunningAppSnapshot(bundleID: "com.google.Chrome", appName: "Google Chrome", processIdentifier: 101, isActive: true)
        let safariApp = RunningAppSnapshot(bundleID: "com.apple.Safari", appName: "Safari", processIdentifier: 102, isActive: false)

        let noBrowsers = BrowserAutomationPermissionSnapshot.evaluate(runningBrowsers: [])
        #expect(!noBrowsers.granted)
        #expect(!noBrowsers.canRequest)
        #expect(noBrowsers.actionTitle == "Open Settings")
        #expect(noBrowsers.description != nil)

        let grantedOnly = BrowserAutomationPermissionSnapshot.evaluate(
            runningBrowsers: [chromeApp],
            statusProvider: { _ in noErr }
        )
        #expect(grantedOnly.granted)
        #expect(!grantedOnly.canRequest)
        #expect(grantedOnly.description == nil)

        let pendingOnly = BrowserAutomationPermissionSnapshot.evaluate(
            runningBrowsers: [chromeApp],
            statusProvider: { _ in OSStatus(-1744) }
        )
        #expect(!pendingOnly.granted)
        #expect(pendingOnly.canRequest)
        #expect(pendingOnly.actionTitle == "Grant")
        #expect(pendingOnly.description == nil)

        let deniedOnly = BrowserAutomationPermissionSnapshot.evaluate(
            runningBrowsers: [chromeApp],
            statusProvider: { _ in OSStatus(-1743) }
        )
        #expect(!deniedOnly.granted)
        #expect(!deniedOnly.canRequest)
        #expect(deniedOnly.actionTitle == "Open Settings")
        #expect(deniedOnly.description == nil)

        let mixedPending = BrowserAutomationPermissionSnapshot.evaluate(
            runningBrowsers: [chromeApp, safariApp],
            statusProvider: { $0.bundleID == "com.google.Chrome" ? noErr : OSStatus(-1744) }
        )
        #expect(!mixedPending.granted)
        #expect(mixedPending.canRequest)
        #expect(mixedPending.actionTitle == "Grant")
        #expect(mixedPending.description == "Google Chrome granted; grant access for Safari.")

        let mixedDenied = BrowserAutomationPermissionSnapshot.evaluate(
            runningBrowsers: [chromeApp, safariApp],
            statusProvider: { $0.bundleID == "com.google.Chrome" ? noErr : OSStatus(-1743) }
        )
        #expect(!mixedDenied.granted)
        #expect(!mixedDenied.canRequest)
        #expect(mixedDenied.actionTitle == "Open Settings")
        #expect(mixedDenied.description == "Google Chrome granted; allow Safari in System Settings.")
    }

    @Test("BrowserAutomationPermissionState prompts only undetermined browsers and falls back to System Settings when denied")
    @MainActor
    func browserAutomationPermissionStateRequestFlow() async {
        let chromeApp = RunningAppSnapshot(bundleID: "com.google.Chrome", appName: "Google Chrome", processIdentifier: 201, isActive: true)
        let safariApp = RunningAppSnapshot(bundleID: "com.apple.Safari", appName: "Safari", processIdentifier: 202, isActive: false)

        final class LockedState: @unchecked Sendable {
            private let lock = NSLock()
            var statuses: [String: OSStatus] = [
                "com.google.Chrome": noErr,
                "com.apple.Safari": OSStatus(-1744),
            ]
            var requestedBundleIDs: [String] = []
            func status(for bundleID: String) -> OSStatus {
                lock.lock(); defer { lock.unlock() }
                return statuses[bundleID] ?? OSStatus(-600)
            }
            func grant(bundleID: String) -> OSStatus {
                lock.lock(); defer { lock.unlock() }
                requestedBundleIDs.append(bundleID)
                statuses[bundleID] = noErr
                return noErr
            }
            func denyAll() {
                lock.lock(); defer { lock.unlock() }
                statuses["com.google.Chrome"] = OSStatus(-1743)
                statuses["com.apple.Safari"] = OSStatus(-1743)
            }
        }

        let locked = LockedState()
        var openedSettingsCount = 0
        let state = BrowserAutomationPermissionState(
            runningBrowsersProvider: { [chromeApp, safariApp] },
            statusProvider: { locked.status(for: $0.bundleID) },
            consentRequester: { locked.grant(bundleID: $0.bundleID) },
            openAutomationSettings: { openedSettingsCount += 1 }
        )

        await state.requestAccess()
        #expect(locked.requestedBundleIDs == ["com.apple.Safari"])
        #expect(state.snapshot.granted)
        #expect(openedSettingsCount == 0)

        locked.denyAll()
        await state.requestAccess()
        #expect(!state.snapshot.granted)
        #expect(openedSettingsCount == 1)
    }
}
