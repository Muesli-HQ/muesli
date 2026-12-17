import Foundation
import Testing
@testable import MuesliNativeApp

@Suite("MeetingCandidateResolver")
struct MeetingCandidateResolverTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func resolver() -> MeetingCandidateResolver {
        let resolver = MeetingCandidateResolver()
        resolver.selfBundleID = "com.muesli.app"
        return resolver
    }

    @Test("nearby Google Meet does not label or attach an unrelated detected Zoom call")
    func unrelatedZoomDoesNotInheritCalendarMeeting() throws {
        let meetURL = try #require(URL(string: "https://meet.google.com/abc-defg-hij"))
        let context = CalendarEventContext(id: "calendar", title: "Scheduled Meet", meetingURL: meetURL)
        let detected = try #require(resolver().resolve(snapshot(
            micActive: false, cameraActive: false, calendarEvent: context,
            audioInputProcesses: [AudioProcessActivity(pid: 4321, bundleID: "us.zoom.xos", appName: "Zoom",
                isRunningInput: true, isRunningOutput: false)]
        )))
        let candidate = try #require(MeetingCalendarAssociation.sanitize(detected, calendarEvent: context))
        #expect(candidate.platform == .zoom)
        #expect(candidate.subtitle == "Zoom")
        #expect(!candidate.evidence.contains(.calendarEvent))
        #expect(!MeetingCalendarAssociation.matches(candidate: candidate, meetingURL: meetURL))
        #expect(ScheduledMeetingNotificationPolicy.shouldNotifyAboutRecordingConflict(
            recordingRoom: MeetingAutoStopSource(candidate: candidate).normalizedURL,
            scheduledRoom: MeetingAutoStopSource(meetingURL: meetURL)?.normalizedURL
        ))
    }

    @Test("calendar association requires a matching room even for the same platform")
    func calendarAssociationRequiresRoomIdentity() throws {
        let context = CalendarEventContext(id: "calendar", title: "Scheduled Meet",
            meetingURL: URL(string: "https://meet.google.com/meet/abc-defg-hij?authuser=0"))
        func candidate(_ url: String?) -> MeetingCandidate {
            MeetingCandidate(id: "detected", platform: .googleMeet, appName: "Chrome", url: url,
                evidence: [.browserURL, .calendarEvent], startedAt: now, meetingTitle: "Old title",
                sourceBundleID: "com.google.Chrome")
        }
        let matched = try #require(MeetingCalendarAssociation.sanitize(candidate("meet.google.com/abc-defg-hij"), calendarEvent: context))
        #expect(matched.meetingTitle == "Scheduled Meet" && matched.evidence.contains(.calendarEvent))
        let other = try #require(MeetingCalendarAssociation.sanitize(candidate("meet.google.com/xyz-abcd-efg"), calendarEvent: context))
        #expect(other.meetingTitle == nil && !other.evidence.contains(.calendarEvent))
        let unknown = try #require(MeetingCalendarAssociation.sanitize(candidate(nil), calendarEvent: context))
        #expect(unknown.meetingTitle == nil && !unknown.evidence.contains(.calendarEvent))
        let noEvent = try #require(MeetingCalendarAssociation.sanitize(candidate("meet.google.com/abc-defg-hij"), calendarEvent: nil))
        #expect(noEvent.meetingTitle == nil && !noEvent.evidence.contains(.calendarEvent))
    }

    private func snapshot(
        micActive: Bool = true,
        cameraActive: Bool = true,
        calendarEvent: CalendarEventContext? = nil,
        runningApps: [RunningAppInfo] = [],
        browserMeetings: [BrowserMeetingContext] = [],
        audioInputProcesses: [AudioProcessActivity] = [],
        foregroundBundleID: String? = nil,
        now: Date? = nil
    ) -> MeetingSignalSnapshot {
        MeetingSignalSnapshot(
            micActive: micActive,
            cameraActive: cameraActive,
            calendarEvent: calendarEvent,
            runningApps: runningApps,
            browserMeetings: browserMeetings,
            audioInputProcesses: audioInputProcesses,
            foregroundBundleID: foregroundBundleID,
            now: now ?? self.now
        )
    }

    @Test("Chrome Meet active beats background WhatsApp")
    func chromeMeetBeatsBackgroundWhatsApp() {
        let candidate = resolver().resolve(snapshot(
            runningApps: [
                RunningAppInfo(bundleID: "net.whatsapp.WhatsApp", isActive: false),
                RunningAppInfo(bundleID: "com.google.Chrome", isActive: true),
            ],
            browserMeetings: [
                BrowserMeetingContext(
                    bundleID: "com.google.Chrome",
                    appName: "Chrome",
                    url: "meet.google.com/pwm-txwq-txy",
                    normalizedID: "googleMeet:meet.google.com/pwm-txwq-txy",
                    platform: .googleMeet,
                    isFocused: true
                ),
            ],
            foregroundBundleID: "com.google.Chrome"
        ))

        #expect(candidate?.id == "googleMeet:meet.google.com/pwm-txwq-txy")
        #expect(candidate?.platform == .googleMeet)
        #expect(candidate?.appName == "Chrome")
    }

    @Test("Chrome Meet audio input beats background WhatsApp")
    func chromeMeetAudioInputBeatsBackgroundWhatsApp() {
        let candidate = resolver().resolve(snapshot(
            micActive: false,
            cameraActive: false,
            runningApps: [
                RunningAppInfo(bundleID: "net.whatsapp.WhatsApp", isActive: false),
                RunningAppInfo(bundleID: "com.google.Chrome", isActive: true),
            ],
            browserMeetings: [
                BrowserMeetingContext(
                    bundleID: "com.google.Chrome",
                    appName: "Chrome",
                    pid: 1234,
                    url: "meet.google.com/pwm-txwq-txy",
                    normalizedID: "googleMeet:meet.google.com/pwm-txwq-txy",
                    platform: .googleMeet,
                    isFocused: true
                ),
            ],
            audioInputProcesses: [
                AudioProcessActivity(
                    pid: 1234,
                    bundleID: "com.google.Chrome",
                    appName: "Chrome",
                    isRunningInput: true,
                    isRunningOutput: false
                ),
            ],
            foregroundBundleID: "com.google.Chrome"
        ))

        #expect(candidate?.id == "googleMeet:meet.google.com/pwm-txwq-txy")
        #expect(candidate?.platform == .googleMeet)
        #expect(candidate?.appName == "Chrome")
        #expect(candidate?.sourcePID == 1234)
        #expect(candidate?.evidence.contains(.audioInputProcess) == true)
    }

    @Test("Meet URL with browser output-only helper does not claim audio input attribution")
    func meetURLWithBrowserOutputOnlyHelperDoesNotClaimAudioInput() {
        let candidate = resolver().resolve(snapshot(
            micActive: false,
            cameraActive: false,
            browserMeetings: [
                BrowserMeetingContext(
                    bundleID: "com.google.Chrome",
                    appName: "Chrome",
                    pid: 1234,
                    url: "meet.google.com/pwm-txwq-txy",
                    normalizedID: "googleMeet:meet.google.com/pwm-txwq-txy",
                    platform: .googleMeet,
                    isFocused: true
                ),
            ],
            audioInputProcesses: [
                AudioProcessActivity(
                    pid: 9876,
                    bundleID: "com.google.Chrome.helper",
                    appName: "Google Chrome Helper",
                    isRunningInput: false,
                    isRunningOutput: true
                ),
            ],
            foregroundBundleID: "com.google.Chrome"
        ))

        #expect(candidate?.id == "googleMeet:meet.google.com/pwm-txwq-txy")
        #expect(candidate?.sourcePID == 1234)
        #expect(candidate?.evidence.contains(.audioInputProcess) == false)
        #expect(candidate?.suppressionID == candidate?.id)
    }

    @Test("Chrome Meet audio input resolves after transient foreground loss")
    func chromeMeetAudioInputResolvesAfterForegroundLoss() {
        let candidate = resolver().resolve(snapshot(
            micActive: false,
            cameraActive: false,
            runningApps: [
                RunningAppInfo(bundleID: "com.google.Chrome", isActive: false),
                RunningAppInfo(bundleID: "com.granola.app", isActive: true),
            ],
            browserMeetings: [
                BrowserMeetingContext(
                    bundleID: "com.google.Chrome",
                    appName: "Chrome",
                    pid: 1234,
                    url: "meet.google.com/pwm-txwq-txy",
                    normalizedID: "googleMeet:meet.google.com/pwm-txwq-txy",
                    platform: .googleMeet,
                    isFocused: false
                ),
            ],
            audioInputProcesses: [
                AudioProcessActivity(
                    pid: 9876,
                    bundleID: "com.google.Chrome.helper",
                    appName: "Google Chrome Helper",
                    isRunningInput: true,
                    isRunningOutput: false
                ),
            ],
            foregroundBundleID: "com.granola.app"
        ))

        #expect(candidate?.id == "googleMeet:meet.google.com/pwm-txwq-txy")
        #expect(candidate?.platform == .googleMeet)
        #expect(candidate?.sourceBundleID == "com.google.Chrome")
        #expect(candidate?.sourcePID == 9876)
        #expect(candidate?.evidence.contains(.audioInputProcess) == true)
        #expect(candidate?.evidence.contains(.foregroundApp) == false)
    }

    @Test("Chrome URL and media fallback share suppression session")
    func chromeURLAndMediaFallbackShareSuppressionSession() {
        let resolver = resolver()
        let urlCandidate = resolver.resolve(snapshot(
            micActive: false,
            cameraActive: false,
            browserMeetings: [
                BrowserMeetingContext(
                    bundleID: "com.google.Chrome",
                    appName: "Chrome",
                    pid: 1234,
                    url: "meet.google.com/pwm-txwq-txy",
                    normalizedID: "googleMeet:meet.google.com/pwm-txwq-txy",
                    platform: .googleMeet,
                    isFocused: true
                ),
            ],
            audioInputProcesses: [
                AudioProcessActivity(
                    pid: 9876,
                    bundleID: "com.google.Chrome.helper",
                    appName: "Google Chrome Helper",
                    isRunningInput: true,
                    isRunningOutput: false
                ),
            ],
            foregroundBundleID: "com.google.Chrome",
            now: now
        ))

        let mediaCandidate = resolver.resolve(snapshot(
            micActive: false,
            cameraActive: false,
            audioInputProcesses: [
                AudioProcessActivity(
                    pid: 9876,
                    bundleID: "com.google.Chrome.helper",
                    appName: "Google Chrome Helper",
                    isRunningInput: true,
                    isRunningOutput: false
                ),
            ],
            foregroundBundleID: "com.google.Chrome",
            now: now.addingTimeInterval(5)
        ))

        #expect(urlCandidate?.id == "googleMeet:meet.google.com/pwm-txwq-txy")
        #expect(mediaCandidate?.id == "browser:com.google.Chrome:session:1800000000")
        #expect(urlCandidate?.suppressionID == "browser:com.google.Chrome:session:1800000000")
        #expect(mediaCandidate?.suppressionID == urlCandidate?.suppressionID)
    }

    @Test("Chrome audio input resolves without URL after foreground loss")
    func chromeAudioInputResolvesWithoutURLAfterForegroundLoss() {
        let candidate = resolver().resolve(snapshot(
            micActive: false,
            cameraActive: false,
            runningApps: [
                RunningAppInfo(bundleID: "com.google.Chrome", isActive: false),
                RunningAppInfo(bundleID: "com.granola.app", isActive: true),
            ],
            audioInputProcesses: [
                AudioProcessActivity(
                    pid: 9876,
                    bundleID: "com.google.Chrome.helper",
                    appName: "Google Chrome Helper",
                    isRunningInput: true,
                    isRunningOutput: false
                ),
            ],
            foregroundBundleID: "com.granola.app"
        ))

        #expect(candidate?.id == "browser:com.google.Chrome:session:1800000000")
        #expect(candidate?.suppressionID == candidate?.id)
        #expect(candidate?.platform == .unknown)
        #expect(candidate?.subtitle == "Chrome")
        #expect(candidate?.appName == "Chrome")
        #expect(candidate?.sourceBundleID == "com.google.Chrome")
        #expect(candidate?.sourcePID == 9876)
        #expect(candidate?.evidence.contains(.audioInputProcess) == true)
        #expect(candidate?.evidence.contains(.foregroundApp) == false)
    }

    @Test("Chrome audio input without URL beats background WhatsApp")
    func chromeAudioInputWithoutURLBeatsBackgroundWhatsApp() {
        let candidate = resolver().resolve(snapshot(
            micActive: false,
            cameraActive: false,
            runningApps: [
                RunningAppInfo(bundleID: "net.whatsapp.WhatsApp", isActive: false),
                RunningAppInfo(bundleID: "com.google.Chrome", isActive: true),
            ],
            audioInputProcesses: [
                AudioProcessActivity(
                    pid: 9876,
                    bundleID: "com.google.Chrome.helper",
                    appName: "Google Chrome Helper",
                    isRunningInput: true,
                    isRunningOutput: false
                ),
            ],
            foregroundBundleID: "com.google.Chrome"
        ))

        #expect(candidate?.id == "browser:com.google.Chrome:session:1800000000")
        #expect(candidate?.platform == .unknown)
        #expect(candidate?.subtitle == "Chrome")
        #expect(candidate?.appName == "Chrome")
        #expect(candidate?.sourceBundleID == "com.google.Chrome")
        #expect(candidate?.evidence.contains(.foregroundApp) == true)
    }

    @Test("foreground browser with global mic activity does not resolve without URL or input attribution")
    func foregroundBrowserWithGlobalMicDoesNotResolve() {
        let candidate = resolver().resolve(snapshot(
            micActive: true,
            cameraActive: false,
            runningApps: [
                RunningAppInfo(bundleID: "company.thebrowser.Browser", isActive: true),
            ],
            browserMeetings: [],
            audioInputProcesses: [],
            foregroundBundleID: "company.thebrowser.Browser"
        ))

        #expect(candidate == nil)
    }

    @Test("browser output-only process does not resolve without URL")
    func browserOutputOnlyProcessDoesNotResolve() {
        let candidate = resolver().resolve(snapshot(
            micActive: false,
            cameraActive: false,
            audioInputProcesses: [
                AudioProcessActivity(
                    pid: 9876,
                    bundleID: "company.thebrowser.Browser.helper",
                    appName: "Arc Helper",
                    isRunningInput: false,
                    isRunningOutput: true
                ),
            ],
            foregroundBundleID: "company.thebrowser.Browser"
        ))

        #expect(candidate == nil)
    }

    @Test("dedicated app output-only process does not resolve without URL")
    func dedicatedAppOutputOnlyProcessDoesNotResolve() {
        let candidate = resolver().resolve(snapshot(
            micActive: false,
            cameraActive: false,
            runningApps: [
                RunningAppInfo(bundleID: "us.zoom.xos", isActive: true),
            ],
            audioInputProcesses: [
                AudioProcessActivity(
                    pid: 4321,
                    bundleID: "us.zoom.xos",
                    appName: "Zoom",
                    isRunningInput: false,
                    isRunningOutput: true
                ),
            ],
            foregroundBundleID: "us.zoom.xos"
        ))

        #expect(candidate == nil)
    }

    @Test("calendar plus output-only app process does not resolve without input activity")
    func calendarPlusOutputOnlyAppProcessDoesNotResolve() {
        let candidate = resolver().resolve(snapshot(
            micActive: false,
            cameraActive: false,
            calendarEvent: CalendarEventContext(id: "evt-zoom", title: "Team sync"),
            runningApps: [
                RunningAppInfo(bundleID: "us.zoom.xos", isActive: true),
            ],
            audioInputProcesses: [
                AudioProcessActivity(
                    pid: 4321,
                    bundleID: "us.zoom.xos",
                    appName: "Zoom",
                    isRunningInput: false,
                    isRunningOutput: true
                ),
            ],
            foregroundBundleID: "us.zoom.xos"
        ))

        #expect(candidate == nil)
    }

    @Test("synthetic browser audio PID is not exposed as source PID")
    func syntheticBrowserAudioPIDIsNotExposedAsSourcePID() {
        let candidate = resolver().resolve(snapshot(
            micActive: false,
            cameraActive: false,
            audioInputProcesses: [
                AudioProcessActivity(
                    pid: 0,
                    bundleID: "com.google.Chrome",
                    appName: "Chrome",
                    isRunningInput: true,
                    isRunningOutput: false
                ),
            ],
            foregroundBundleID: "com.google.Chrome"
        ))

        #expect(candidate?.id == "browser:com.google.Chrome:session:1800000000")
        #expect(candidate?.sourcePID == nil)
    }

    @Test("background Meet URL without browser audio does not steal foreground app detection")
    func backgroundMeetURLWithoutBrowserAudioDoesNotStealForegroundAppDetection() {
        let candidate = resolver().resolve(snapshot(
            micActive: true,
            cameraActive: true,
            runningApps: [
                RunningAppInfo(bundleID: "com.google.Chrome", isActive: false),
                RunningAppInfo(bundleID: "us.zoom.xos", isActive: true),
            ],
            browserMeetings: [
                BrowserMeetingContext(
                    bundleID: "com.google.Chrome",
                    appName: "Chrome",
                    pid: 1234,
                    url: "meet.google.com/pwm-txwq-txy",
                    normalizedID: "googleMeet:meet.google.com/pwm-txwq-txy",
                    platform: .googleMeet,
                    isFocused: false
                ),
            ],
            foregroundBundleID: "us.zoom.xos"
        ))

        #expect(candidate?.id == "app:us.zoom.xos")
        #expect(candidate?.platform == .zoom)
        #expect(candidate?.appName == "Zoom")
    }

    @Test("background Zoom plus global mic activity does not resolve")
    func backgroundZoomPlusGlobalMicDoesNotResolve() {
        let candidate = resolver().resolve(snapshot(
            micActive: true,
            cameraActive: false,
            runningApps: [
                RunningAppInfo(bundleID: "us.zoom.xos", isActive: false),
            ],
            foregroundBundleID: "com.apple.finder"
        ))

        #expect(candidate == nil)
    }

    @Test("background Zoom plus global camera activity does not resolve")
    func backgroundZoomPlusGlobalCameraDoesNotResolve() {
        let candidate = resolver().resolve(snapshot(
            micActive: false,
            cameraActive: true,
            runningApps: [
                RunningAppInfo(bundleID: "us.zoom.xos", isActive: false),
            ],
            foregroundBundleID: "com.apple.finder"
        ))

        #expect(candidate == nil)
    }

    @Test("Zoom input-only process does not resolve without stronger evidence")
    func zoomInputOnlyProcessDoesNotResolveWithoutStrongerEvidence() {
        let candidate = resolver().resolve(snapshot(
            micActive: false,
            cameraActive: false,
            audioInputProcesses: [
                AudioProcessActivity(
                    pid: 4321,
                    bundleID: "us.zoom.xos",
                    appName: "Zoom",
                    isRunningInput: true,
                    isRunningOutput: false
                ),
            ],
            foregroundBundleID: "com.apple.finder"
        ))

        #expect(candidate == nil)
    }

    @Test("Zoom full-duplex process resolves to Zoom")
    func zoomFullDuplexProcessResolvesToZoom() {
        let candidate = resolver().resolve(snapshot(
            micActive: false,
            cameraActive: false,
            audioInputProcesses: [
                AudioProcessActivity(
                    pid: 4321,
                    bundleID: "us.zoom.xos",
                    appName: "Zoom",
                    isRunningInput: true,
                    isRunningOutput: true
                ),
            ],
            foregroundBundleID: "com.apple.finder"
        ))

        #expect(candidate?.id == "app:us.zoom.xos:session:1800000000")
        #expect(candidate?.suppressionID == candidate?.id)
        #expect(candidate?.platform == .zoom)
        #expect(candidate?.appName == "Zoom")
        #expect(candidate?.sourcePID == 4321)
    }

    @Test("foreground Zoom with mic and camera resolves without audio attribution")
    func foregroundZoomWithMicAndCameraResolvesWithoutAudioAttribution() {
        let candidate = resolver().resolve(snapshot(
            micActive: true,
            cameraActive: true,
            runningApps: [
                RunningAppInfo(bundleID: "us.zoom.xos", isActive: true),
            ],
            foregroundBundleID: "us.zoom.xos"
        ))

        #expect(candidate?.id == "app:us.zoom.xos")
        #expect(candidate?.platform == .zoom)
        #expect(candidate?.appName == "Zoom")
        #expect(candidate?.evidence.contains(.foregroundApp) == true)
    }

    @Test("all dedicated apps reject input-only audio attribution")
    func allDedicatedAppsRejectInputOnlyAudioAttribution() {
        for (bundleID, app) in MeetingCandidateResolver.dedicatedApps {
            let candidate = resolver().resolve(snapshot(
                micActive: false,
                cameraActive: false,
                audioInputProcesses: [
                    AudioProcessActivity(
                        pid: 4321,
                        bundleID: bundleID,
                        appName: app.name,
                        isRunningInput: true,
                        isRunningOutput: false
                    ),
                ],
                foregroundBundleID: "com.apple.finder"
            ))

            #expect(candidate == nil)
        }
    }

    @Test("all dedicated apps accept full-duplex audio attribution")
    func allDedicatedAppsAcceptFullDuplexAudioAttribution() {
        for (bundleID, app) in MeetingCandidateResolver.dedicatedApps {
            let candidate = resolver().resolve(snapshot(
                micActive: false,
                cameraActive: false,
                audioInputProcesses: [
                    AudioProcessActivity(
                        pid: 4321,
                        bundleID: bundleID,
                        appName: app.name,
                        isRunningInput: true,
                        isRunningOutput: true
                    ),
                ],
                foregroundBundleID: "com.apple.finder"
            ))

            #expect(candidate?.sourceBundleID == bundleID)
            #expect(candidate?.appName == app.name)
            #expect(candidate?.evidence.contains(.audioInputProcess) == true)
        }
    }

    @Test("full-duplex audio prefers strong meeting app over chat app")
    func fullDuplexAudioPrefersStrongMeetingAppOverChatApp() {
        let candidate = resolver().resolve(snapshot(
            micActive: false,
            cameraActive: false,
            audioInputProcesses: [
                AudioProcessActivity(
                    pid: 6789,
                    bundleID: "com.tinyspeck.slackmacgap",
                    appName: "Slack",
                    isRunningInput: true,
                    isRunningOutput: true
                ),
                AudioProcessActivity(
                    pid: 4321,
                    bundleID: "us.zoom.xos",
                    appName: "Zoom",
                    isRunningInput: true,
                    isRunningOutput: true
                ),
            ],
            foregroundBundleID: "com.apple.finder"
        ))

        #expect(candidate?.id == "app:us.zoom.xos:session:1800000000")
        #expect(candidate?.platform == .zoom)
        #expect(candidate?.appName == "Zoom")
        #expect(candidate?.sourcePID == 4321)
    }

    @Test("focused Meet URL is eligible before mic flips")
    func focusedMeetURLIsEligibleBeforeMicFlips() {
        let candidate = resolver().resolve(snapshot(
            micActive: false,
            cameraActive: false,
            browserMeetings: [
                BrowserMeetingContext(
                    bundleID: "com.google.Chrome",
                    appName: "Chrome",
                    pid: 1234,
                    url: "meet.google.com/pwm-txwq-txy",
                    normalizedID: "googleMeet:meet.google.com/pwm-txwq-txy",
                    platform: .googleMeet,
                    isFocused: true
                ),
            ],
            foregroundBundleID: "com.google.Chrome"
        ))

        #expect(candidate?.id == "googleMeet:meet.google.com/pwm-txwq-txy")
        #expect(candidate?.platform == .googleMeet)
        #expect(candidate?.sourceBundleID == "com.google.Chrome")
    }

    @Test("Teams input-only process does not resolve")
    func teamsInputOnlyProcessDoesNotResolve() {
        let candidate = resolver().resolve(snapshot(
            micActive: false,
            cameraActive: false,
            audioInputProcesses: [
                AudioProcessActivity(
                    pid: 4321,
                    bundleID: "com.microsoft.teams2",
                    appName: "Microsoft Teams",
                    isRunningInput: true,
                    isRunningOutput: false
                ),
            ]
        ))

        #expect(candidate == nil)
    }

    @Test("Teams full-duplex process resolves to Teams")
    func teamsFullDuplexProcessResolvesToTeams() {
        let candidate = resolver().resolve(snapshot(
            micActive: false,
            cameraActive: false,
            audioInputProcesses: [
                AudioProcessActivity(
                    pid: 4321,
                    bundleID: "com.microsoft.teams2",
                    appName: "Microsoft Teams",
                    isRunningInput: true,
                    isRunningOutput: true
                ),
            ]
        ))

        #expect(candidate?.id == "app:com.microsoft.teams2:session:1800000000")
        #expect(candidate?.suppressionID == candidate?.id)
        #expect(candidate?.platform == .teams)
        #expect(candidate?.appName == "Microsoft Teams")
        #expect(candidate?.sourcePID == 4321)
    }

    @Test("Slack running plus global mic activity does not resolve")
    func slackRunningPlusGlobalMicDoesNotResolve() {
        let candidate = resolver().resolve(snapshot(
            micActive: true,
            cameraActive: false,
            runningApps: [
                RunningAppInfo(bundleID: "com.tinyspeck.slackmacgap", isActive: true),
            ],
            foregroundBundleID: "com.tinyspeck.slackmacgap"
        ))

        #expect(candidate == nil)
    }

    @Test("Slack input-only process does not resolve")
    func slackInputOnlyProcessDoesNotResolve() {
        let candidate = resolver().resolve(snapshot(
            micActive: false,
            cameraActive: false,
            audioInputProcesses: [
                AudioProcessActivity(
                    pid: 6789,
                    bundleID: "com.tinyspeck.slackmacgap",
                    appName: "Slack",
                    isRunningInput: true,
                    isRunningOutput: false
                ),
            ],
            foregroundBundleID: "com.tinyspeck.slackmacgap"
        ))

        #expect(candidate == nil)
    }

    @Test("Slack full-duplex process resolves to Slack")
    func slackFullDuplexProcessResolves() {
        let candidate = resolver().resolve(snapshot(
            micActive: false,
            cameraActive: false,
            audioInputProcesses: [
                AudioProcessActivity(
                    pid: 6789,
                    bundleID: "com.tinyspeck.slackmacgap",
                    appName: "Slack",
                    isRunningInput: true,
                    isRunningOutput: true
                ),
            ],
            foregroundBundleID: "com.tinyspeck.slackmacgap"
        ))

        #expect(candidate?.id == "app:com.tinyspeck.slackmacgap:session:1800000000")
        #expect(candidate?.suppressionID == candidate?.id)
        #expect(candidate?.platform == .slack)
        #expect(candidate?.appName == "Slack")
        #expect(candidate?.sourcePID == 6789)
    }

    private func slackHelper(
        _ bundleID: String = "com.tinyspeck.slackmacgap.helper",
        input: Bool = true,
        output: Bool = true,
        pid: pid_t = 6789
    ) -> AudioProcessActivity {
        AudioProcessActivity(pid: pid, bundleID: bundleID, appName: "Slack Helper",
                             isRunningInput: input, isRunningOutput: output)
    }

    @Test("Slack helpers retain parent attribution and helper PID with or without a calendar", arguments: [
        "com.tinyspeck.slackmacgap.helper",
        "com.tinyspeck.slackmacgap.helper.Renderer",
        "COM.TINYSPECK.SLACKMACGAP.HELPER",
    ], [false, true])
    func slackHelperAttribution(bundleID: String, withCalendar: Bool) throws {
        let candidate = try #require(resolver().resolve(snapshot(
            micActive: false, cameraActive: false,
            calendarEvent: withCalendar ? CalendarEventContext(id: "slack", title: "Huddle") : nil,
            audioInputProcesses: [slackHelper(bundleID)]
        )))
        let sessionID = "app:com.tinyspeck.slackmacgap:session:1800000000"
        #expect(candidate.id == (withCalendar ? "cal:slack" : sessionID))
        #expect(candidate.suppressionID == sessionID)
        #expect(candidate.platform == .slack)
        #expect(candidate.appName == "Slack")
        #expect(candidate.sourceBundleID == "com.tinyspeck.slackmacgap")
        #expect(candidate.sourcePID == 6789)
        #expect(candidate.meetingTitle == (withCalendar ? "Huddle" : nil))
        #expect(candidate.evidence.contains(.audioInputProcess))
    }

    @Test("Slack helpers require input and output on the same process", arguments: [
        "input", "output", "idle", "split",
    ], [false, true])
    func slackHelperRequiresFullDuplex(direction: String, withCalendar: Bool) {
        var processes = [slackHelper(input: direction == "input" || direction == "split",
                                     output: direction == "output")]
        if direction == "split" {
            processes.append(slackHelper("com.tinyspeck.slackmacgap.helper.Renderer",
                                         input: false, output: true, pid: 6790))
        }
        let candidate = resolver().resolve(snapshot(
            micActive: true, cameraActive: false,
            calendarEvent: withCalendar ? CalendarEventContext(id: "slack", title: "Huddle") : nil,
            runningApps: [RunningAppInfo(bundleID: "com.tinyspeck.slackmacgap", isActive: true)],
            audioInputProcesses: processes
        ))
        #expect(candidate?.platform != .slack)
        #expect(candidate?.sourceBundleID == nil)
        #expect(candidate?.id == (withCalendar ? "cal:slack" : nil))
    }

    @Test("Slack helper mapping rejects lookalikes and does not expand other apps", arguments: [
        "com.tinyspeck.slackmacgaphelper",
        "com.tinyspeck.slackmacgap-fake.helper",
        "evil.com.tinyspeck.slackmacgap.helper",
        "com.tinyspeck.slackmacgap.other",
        "com.tinyspeck.slackmacgap.helperish",
        "net.whatsapp.WhatsApp.helper",
        "com.microsoft.teams2.helper",
    ])
    func slackHelperRejectsUnrelatedBundleIDs(bundleID: String) {
        #expect(resolver().resolve(snapshot(micActive: false, cameraActive: false,
                                           audioInputProcesses: [slackHelper(bundleID)])) == nil)
    }

    @Test("Slack helper mapping preserves self exclusion", arguments: [
        "com.tinyspeck.slackmacgap", "com.tinyspeck.slackmacgap.helper",
    ])
    func slackHelperRejectsSelf(selfBundleID: String) {
        let resolver = resolver()
        resolver.selfBundleID = selfBundleID
        #expect(resolver.resolve(snapshot(micActive: false, cameraActive: false,
                                         audioInputProcesses: [slackHelper()])) == nil)
    }

    @Test("Slack parent and helpers share suppression until the audio idle gap")
    func slackHelperSessionHandoff() throws {
        let resolver = resolver()
        let bundleIDs = ["com.tinyspeck.slackmacgap", "com.tinyspeck.slackmacgap.helper",
                         "com.tinyspeck.slackmacgap.helper.Renderer"]
        var sessionIDs: [String] = []
        for (index, bundleID) in bundleIDs.enumerated() {
            let candidate = try #require(resolver.resolve(snapshot(
                micActive: false, cameraActive: false,
                audioInputProcesses: [slackHelper(bundleID, pid: pid_t(6789 + index))],
                now: now.addingTimeInterval(Double(index * 2))
            )))
            sessionIDs.append(candidate.suppressionID)
        }
        #expect(Set(sessionIDs).count == 1)
        let later = try #require(resolver.resolve(snapshot(
            micActive: false, cameraActive: false, audioInputProcesses: [slackHelper()],
            now: now.addingTimeInterval(15)
        )))
        #expect(later.suppressionID != sessionIDs.first)
    }

    @Test("Slack audio session identity is stable while audio remains active")
    func slackAudioSessionIdentityIsStableWhileActive() {
        let resolver = resolver()
        let first = resolver.resolve(snapshot(
            micActive: false,
            cameraActive: false,
            audioInputProcesses: [
                AudioProcessActivity(
                    pid: 6789,
                    bundleID: "com.tinyspeck.slackmacgap",
                    appName: "Slack",
                    isRunningInput: true,
                    isRunningOutput: true
                ),
            ],
            foregroundBundleID: "com.tinyspeck.slackmacgap",
            now: now
        ))

        let second = resolver.resolve(snapshot(
            micActive: false,
            cameraActive: false,
            audioInputProcesses: [
                AudioProcessActivity(
                    pid: 6789,
                    bundleID: "com.tinyspeck.slackmacgap",
                    appName: "Slack",
                    isRunningInput: true,
                    isRunningOutput: true
                ),
            ],
            foregroundBundleID: "com.tinyspeck.slackmacgap",
            now: now.addingTimeInterval(5)
        ))

        #expect(first?.id == second?.id)
        #expect(second?.id == "app:com.tinyspeck.slackmacgap:session:1800000000")
    }

    @Test("Slack audio session identity resets after idle gap")
    func slackAudioSessionIdentityResetsAfterIdleGap() {
        let resolver = resolver()
        let first = resolver.resolve(snapshot(
            micActive: false,
            cameraActive: false,
            audioInputProcesses: [
                AudioProcessActivity(
                    pid: 6789,
                    bundleID: "com.tinyspeck.slackmacgap",
                    appName: "Slack",
                    isRunningInput: true,
                    isRunningOutput: true
                ),
            ],
            foregroundBundleID: "com.tinyspeck.slackmacgap",
            now: now
        ))

        let second = resolver.resolve(snapshot(
            micActive: false,
            cameraActive: false,
            audioInputProcesses: [
                AudioProcessActivity(
                    pid: 6789,
                    bundleID: "com.tinyspeck.slackmacgap",
                    appName: "Slack",
                    isRunningInput: true,
                    isRunningOutput: true
                ),
            ],
            foregroundBundleID: "com.tinyspeck.slackmacgap",
            now: now.addingTimeInterval(11)
        ))

        #expect(first?.id == "app:com.tinyspeck.slackmacgap:session:1800000000")
        #expect(second?.id == "app:com.tinyspeck.slackmacgap:session:1800000011")
        #expect(first?.id != second?.id)
    }

    @Test("WhatsApp input-only process does not resolve")
    func whatsAppInputOnlyProcessDoesNotResolve() {
        let candidate = resolver().resolve(snapshot(
            micActive: false,
            cameraActive: false,
            audioInputProcesses: [
                AudioProcessActivity(
                    pid: 2468,
                    bundleID: "net.whatsapp.WhatsApp",
                    appName: "WhatsApp",
                    isRunningInput: true,
                    isRunningOutput: false
                ),
            ],
            foregroundBundleID: "net.whatsapp.WhatsApp"
        ))

        #expect(candidate == nil)
    }

    @Test("WhatsApp full-duplex process resolves")
    func whatsAppFullDuplexProcessResolves() {
        let candidate = resolver().resolve(snapshot(
            micActive: false,
            cameraActive: false,
            audioInputProcesses: [
                AudioProcessActivity(
                    pid: 2468,
                    bundleID: "net.whatsapp.WhatsApp",
                    appName: "WhatsApp",
                    isRunningInput: true,
                    isRunningOutput: true
                ),
            ],
            foregroundBundleID: "net.whatsapp.WhatsApp"
        ))

        #expect(candidate?.id == "app:net.whatsapp.WhatsApp:session:1800000000")
        #expect(candidate?.suppressionID == candidate?.id)
        #expect(candidate?.platform == .whatsApp)
        #expect(candidate?.appName == "WhatsApp")
        #expect(candidate?.sourcePID == 2468)
    }

    @Test("calendar fallback does not label Slack without attributed audio")
    func calendarFallbackDoesNotLabelSlackWithoutAudio() {
        let candidate = resolver().resolve(snapshot(
            micActive: true,
            cameraActive: false,
            calendarEvent: CalendarEventContext(id: "evt-slack", title: "Team sync"),
            runningApps: [
                RunningAppInfo(bundleID: "com.tinyspeck.slackmacgap", isActive: true),
            ],
            foregroundBundleID: "com.tinyspeck.slackmacgap"
        ))

        #expect(candidate?.id == "cal:evt-slack")
        #expect(candidate?.platform == .unknown)
        #expect(candidate?.appName == "Meeting")
        #expect(candidate?.meetingTitle == "Team sync")
        #expect(candidate?.sourceBundleID == nil)
    }

    @Test("calendar fallback does not label WhatsApp without attributed audio")
    func calendarFallbackDoesNotLabelWhatsAppWithoutAudio() {
        let candidate = resolver().resolve(snapshot(
            micActive: true,
            cameraActive: false,
            calendarEvent: CalendarEventContext(id: "evt-whatsapp", title: "Team sync"),
            runningApps: [
                RunningAppInfo(bundleID: "net.whatsapp.WhatsApp", isActive: true),
            ],
            foregroundBundleID: "net.whatsapp.WhatsApp"
        ))

        #expect(candidate?.id == "cal:evt-whatsapp")
        #expect(candidate?.platform == .unknown)
        #expect(candidate?.appName == "Meeting")
        #expect(candidate?.meetingTitle == "Team sync")
        #expect(candidate?.sourceBundleID == nil)
    }

    @Test("calendar audio rejects WhatsApp input-only attribution")
    func calendarAudioRejectsWhatsAppInputOnlyAttribution() {
        let candidate = resolver().resolve(snapshot(
            micActive: false,
            cameraActive: false,
            calendarEvent: CalendarEventContext(id: "evt-whatsapp", title: "Team sync"),
            audioInputProcesses: [
                AudioProcessActivity(
                    pid: 2468,
                    bundleID: "net.whatsapp.WhatsApp",
                    appName: "WhatsApp",
                    isRunningInput: true,
                    isRunningOutput: false
                ),
            ],
            foregroundBundleID: "net.whatsapp.WhatsApp"
        ))

        #expect(candidate?.id == "cal:evt-whatsapp")
        #expect(candidate?.platform == .unknown)
        #expect(candidate?.appName == "Meeting")
        #expect(candidate?.meetingTitle == "Team sync")
        #expect(candidate?.sourceBundleID == nil)
        #expect(candidate?.sourcePID == nil)
    }

    @Test("calendar fallback preserves Zoom app attribution without full-duplex audio")
    func calendarFallbackPreservesZoomAppAttributionWithoutFullDuplexAudio() {
        let candidate = resolver().resolve(snapshot(
            micActive: true,
            cameraActive: false,
            calendarEvent: CalendarEventContext(id: "evt-zoom", title: "Team sync"),
            runningApps: [
                RunningAppInfo(bundleID: "us.zoom.xos", isActive: true),
            ],
            foregroundBundleID: "us.zoom.xos"
        ))

        #expect(candidate?.id == "cal:evt-zoom")
        #expect(candidate?.platform == .zoom)
        #expect(candidate?.appName == "Zoom")
        #expect(candidate?.meetingTitle == "Team sync")
        #expect(candidate?.sourceBundleID == "us.zoom.xos")
    }

    @Test("calendar fallback preserves Zoom app attribution when camera is active")
    func calendarFallbackPreservesZoomAppAttributionWhenCameraIsActive() {
        let candidate = resolver().resolve(snapshot(
            micActive: true,
            cameraActive: true,
            calendarEvent: CalendarEventContext(id: "evt-zoom", title: "Team sync"),
            runningApps: [
                RunningAppInfo(bundleID: "us.zoom.xos", isActive: true),
            ],
            foregroundBundleID: "us.zoom.xos"
        ))

        #expect(candidate?.id == "cal:evt-zoom")
        #expect(candidate?.platform == .zoom)
        #expect(candidate?.appName == "Zoom")
        #expect(candidate?.meetingTitle == "Team sync")
        #expect(candidate?.sourceBundleID == "us.zoom.xos")
        #expect(candidate?.evidence.contains(.calendarEvent) == true)
    }

    @Test("calendar audio accepts Zoom input-only attribution")
    func calendarAudioAcceptsZoomInputOnlyAttribution() {
        let candidate = resolver().resolve(snapshot(
            micActive: false,
            cameraActive: false,
            calendarEvent: CalendarEventContext(id: "evt-zoom", title: "Team sync"),
            audioInputProcesses: [
                AudioProcessActivity(
                    pid: 4321,
                    bundleID: "us.zoom.xos",
                    appName: "Zoom",
                    isRunningInput: true,
                    isRunningOutput: false
                ),
            ],
            foregroundBundleID: "us.zoom.xos"
        ))

        #expect(candidate?.id == "cal:evt-zoom")
        #expect(candidate?.platform == .zoom)
        #expect(candidate?.appName == "Zoom")
        #expect(candidate?.meetingTitle == "Team sync")
        #expect(candidate?.sourceBundleID == "us.zoom.xos")
        #expect(candidate?.sourcePID == 4321)
    }

    @Test("calendar audio candidate suppresses by app audio session")
    func calendarAudioCandidateSuppressesByAppAudioSession() {
        let candidate = resolver().resolve(snapshot(
            micActive: false,
            cameraActive: false,
            calendarEvent: CalendarEventContext(id: "evt-slack", title: "Team sync"),
            audioInputProcesses: [
                AudioProcessActivity(
                    pid: 6789,
                    bundleID: "com.tinyspeck.slackmacgap",
                    appName: "Slack",
                    isRunningInput: true,
                    isRunningOutput: true
                ),
            ],
            foregroundBundleID: "com.tinyspeck.slackmacgap"
        ))

        #expect(candidate?.id == "cal:evt-slack")
        #expect(candidate?.suppressionID == "app:com.tinyspeck.slackmacgap:session:1800000000")
        #expect(candidate?.platform == .slack)
    }

    @Test("different Meet URLs are different candidates")
    func differentMeetURLsAreDifferentCandidates() {
        let first = resolver().resolve(snapshot(browserMeetings: [
            BrowserMeetingContext(
                bundleID: "com.google.Chrome",
                appName: "Chrome",
                url: "meet.google.com/aaa-bbbb-ccc",
                normalizedID: "googleMeet:meet.google.com/aaa-bbbb-ccc",
                platform: .googleMeet,
                isFocused: true
            ),
        ]))

        let second = resolver().resolve(snapshot(browserMeetings: [
            BrowserMeetingContext(
                bundleID: "com.google.Chrome",
                appName: "Chrome",
                url: "meet.google.com/ddd-eeee-fff",
                normalizedID: "googleMeet:meet.google.com/ddd-eeee-fff",
                platform: .googleMeet,
                isFocused: true
            ),
        ]))

        #expect(first?.id != second?.id)
    }

    @Test("URL normalizer extracts stable Google Meet identity")
    func googleMeetURLNormalization() {
        let normalized = MeetingURLNormalizer.normalize("https://meet.google.com/pwm-txwq-txy?authuser=0")

        #expect(normalized?.id == "googleMeet:meet.google.com/pwm-txwq-txy")
        #expect(normalized?.url == "meet.google.com/pwm-txwq-txy")
        #expect(normalized?.platform == .googleMeet)
        let prefixed = MeetingURLNormalizer.normalize("https://meet.google.com/meet/pwm-txwq-txy?authuser=0")
        #expect(prefixed?.id == normalized?.id)
        #expect(prefixed?.url == normalized?.url)
        #expect(prefixed?.platform == .googleMeet)
    }

    @Test("URL normalizer rejects Google Meet landing pages")
    func googleMeetURLNormalizationRejectsLandingPages() {
        #expect(MeetingURLNormalizer.normalize("https://meet.google.com/landing") == nil)
        #expect(MeetingURLNormalizer.normalize("https://meet.google.com/") == nil)
        #expect(MeetingURLNormalizer.normalize("https://meet.google.com/meet/") == nil)
        #expect(MeetingURLNormalizer.normalize("https://meet.google.com/meet/landing") == nil)
    }

    @Test("Zen browser audio input resolves even when call is in a background tab")
    func zenBrowserAudioInputResolvesWithoutURL() {
        let candidate = resolver().resolve(snapshot(
            micActive: true,
            cameraActive: true,
            runningApps: [RunningAppInfo(bundleID: "app.zen-browser.zen", isActive: false)],
            audioInputProcesses: [
                AudioProcessActivity(
                    pid: 53945,
                    bundleID: "app.zen-browser.zen",
                    appName: "Zen",
                    isRunningInput: true,
                    isRunningOutput: true
                ),
            ],
            foregroundBundleID: "com.apple.Terminal"
        ))

        #expect(candidate?.appName == "Zen")
        #expect(candidate?.sourceBundleID == "app.zen-browser.zen")
        #expect(candidate?.sourcePID == 53945)
        #expect(candidate?.evidence.contains(.audioInputProcess) == true)
    }
}
