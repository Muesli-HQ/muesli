import Darwin
import Foundation
import ObjCExceptionBridge
import Testing
@testable import MuesliNativeApp

@Suite("BrowserMeetingActivityCollector")
struct BrowserMeetingActivityCollectorTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("browser probing allowlists partition the meeting browser resolver cleanly")
    func scriptingBridgeBrowserAllowlistStaysAlignedWithMeetingBrowserResolver() {
        let scriptingBridge = BrowserMeetingActivityCollector.scriptingBridgeActiveTabBrowserBundleIDs
        let accessibilityOnly = BrowserMeetingActivityCollector.accessibilityOnlyBrowserBundleIDs
        #expect(scriptingBridge.isDisjoint(with: accessibilityOnly))
        #expect(scriptingBridge.union(accessibilityOnly) == Set(MeetingCandidateResolver.browserApps.keys))
    }

    private func zen(isActive: Bool) -> RunningAppSnapshot {
        RunningAppSnapshot(
            bundleID: "app.zen-browser.zen",
            appName: "Zen",
            processIdentifier: 53945,
            isActive: isActive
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

    @Test("classifyDocumentURLs finds meeting URLs across split-view AXWebAreas")
    func classifyDocumentURLsFindsMeetingAcrossMultipleWebAreas() {
        let splitView = BrowserMeetingActivityCollector.classifyDocumentURLs(
            ["https://docs.google.com/document/d/123", "https://meet.google.com/qfm-jwnh-ret"],
            isFocused: true
        )
        switch splitView {
        case .meeting(let normalized, let isFocused):
            #expect(normalized.id == "googleMeet:meet.google.com/qfm-jwnh-ret")
            #expect(isFocused == true)
        default:
            Issue.record("Expected meeting URL from split-view web areas")
        }

        let ordinary = BrowserMeetingActivityCollector.classifyDocumentURLs(
            ["https://example.com"],
            isFocused: false
        )
        switch ordinary {
        case .nonMeetingDocument(let isFocused):
            #expect(isFocused == false)
        default:
            Issue.record("Expected nonMeetingDocument for ordinary URL")
        }

        let empty = BrowserMeetingActivityCollector.classifyDocumentURLs(["   "], isFocused: true)
        switch empty {
        case .noDocumentURL:
            break
        default:
            Issue.record("Expected noDocumentURL for blank URLs")
        }
    }

    @Test("accessibility-only browser (Zen) skips ScriptingBridge fallback")
    func zenSkipsScriptingBridgeActiveTabFallback() async {
        let meet = MeetingURLNormalizer.normalize("https://meet.google.com/qfm-jwnh-ret")!
        var probe: BrowserDocumentURLProbeResult = .meeting(meet, isFocused: true)
        var attemptedActiveTabFallback = false
        let collector = BrowserMeetingActivityCollector(
            documentURLProbeProvider: { _ in probe }
        )

        let initial = await collector.collect(
            runningApps: [zen(isActive: true)],
            refresh: true,
            now: now,
            shouldAttemptActiveTabFallback: { _ in
                attemptedActiveTabFallback = true
                return true
            }
        )

        // Gecko browsers expose the URL through AXWebArea; when the focused tab
        // is not a meeting, no ScriptingBridge active-tab probe is attempted.
        probe = .nonMeetingDocument(isFocused: true)
        let nonMeeting = await collector.collect(
            runningApps: [zen(isActive: true)],
            refresh: true,
            now: now.addingTimeInterval(3),
            shouldAttemptActiveTabFallback: { _ in
                attemptedActiveTabFallback = true
                return true
            }
        )

        probe = .noDocumentURL
        let noDocumentURL = await collector.collect(
            runningApps: [zen(isActive: true)],
            refresh: true,
            now: now.addingTimeInterval(6),
            shouldAttemptActiveTabFallback: { _ in
                attemptedActiveTabFallback = true
                return true
            }
        )

        #expect(attemptedActiveTabFallback == false)
        #expect(initial.map(\.normalizedID) == ["googleMeet:meet.google.com/qfm-jwnh-ret"])
        #expect(initial.first?.isFocused == true)
        #expect(nonMeeting.isEmpty)
        #expect(noDocumentURL.isEmpty)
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
}
