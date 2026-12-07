import Testing
import EventKit
import Foundation
import MuesliCore
@testable import MuesliNativeApp

private final class CalendarVideoCallFixture: NSObject {
    @objc var conferenceURL: NSURL?
    init(_ url: String?) { conferenceURL = url.flatMap { NSURL(string: $0) } }
}
private final class CalendarVideoCallWrongSignatureFixture: NSObject {
    @objc func conferenceURL() -> Int { 1 }
}
private final class CalendarJoinMethodFixture: NSObject {
    @objc(URL) var url: NSURL?
    init(_ value: String?) { url = value.flatMap { NSURL(string: $0) } }
}
private final class CalendarConferenceFixture: NSObject {
    @objc var joinMethods: [NSObject]
    init(_ methods: [NSObject]) { joinMethods = methods }
}
private final class CalendarVirtualEventFixture: NSObject {
    @objc var virtualConference: NSObject?
    init(_ conference: NSObject?) { virtualConference = conference }
}

@Suite("Google Calendar integration")
@MainActor
struct GoogleCalendarTests {

    // MARK: - Credentials parsing

    @Test("loads credentials from valid JSON")
    func loadsValidCredentials() throws {
        let json = """
        {"client_id": "test-id.apps.googleusercontent.com", "client_secret": "test-secret"}
        """
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("test-creds-\(UUID()).json")
        try json.data(using: .utf8)!.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let data = try Data(contentsOf: url)
        let parsed = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        let clientId = parsed["client_id"] as? String
        let clientSecret = parsed["client_secret"] as? String

        #expect(clientId == "test-id.apps.googleusercontent.com")
        #expect(clientSecret == "test-secret")
    }

    @Test("verified defaults to false when missing from JSON")
    func verifiedDefaultsFalse() throws {
        let json = """
        {"client_id": "id", "client_secret": "secret"}
        """
        let parsed = try JSONSerialization.jsonObject(with: json.data(using: .utf8)!) as! [String: Any]
        let verified = parsed["verified"] as? Bool ?? false
        #expect(verified == false)
    }

    @Test("verified reads true from JSON")
    func verifiedReadsTrue() throws {
        let json = """
        {"client_id": "id", "client_secret": "secret", "verified": true}
        """
        let parsed = try JSONSerialization.jsonObject(with: json.data(using: .utf8)!) as! [String: Any]
        let verified = parsed["verified"] as? Bool ?? false
        #expect(verified == true)
    }

    // MARK: - Event JSON parsing

    @Test("parses timed event from Google Calendar API response")
    func parsesTimedEvent() {
        let item: [String: Any] = [
            "id": "event123",
            "summary": "Sprint Planning",
            "start": ["dateTime": "2026-04-10T14:00:00+05:30"],
            "end": ["dateTime": "2026-04-10T15:00:00+05:30"],
        ]

        let event = GoogleCalendarClient().parseEvent(item, calendarID: "primary")
        #expect(event != nil)
        #expect(event?.id == "event123")
        #expect(event?.title == "Sprint Planning")
        #expect(event?.isAllDay == false)
        #expect(event?.source == .googleCalendar)
    }

    @Test("does not import people from the unreleased direct Google integration")
    func directGoogleEventsDoNotCarryPeople() throws {
        let item: [String: Any] = [
            "id": "event-with-people",
            "summary": "Sprint Planning",
            "start": ["dateTime": "2026-04-10T14:00:00Z"],
            "end": ["dateTime": "2026-04-10T15:00:00Z"],
            "organizer": [
                "email": "alice@example.test",
                "displayName": "Alice Example",
            ],
            "attendees": [
                ["email": "alice@example.test", "displayName": "Alice Example"],
                ["email": "bob@example.test", "displayName": "Bob Example"],
                ["email": "room@example.test", "displayName": "Conference Room", "resource": true],
            ],
        ]

        let event = try #require(GoogleCalendarClient().parseEvent(item, calendarID: "primary"))

        #expect(event.attendees.isEmpty)
    }

    @Test("parses all-day event from Google Calendar API response")
    func parsesAllDayEvent() {
        let item: [String: Any] = [
            "id": "allday1",
            "summary": "Company Holiday",
            "start": ["date": "2026-04-10"],
            "end": ["date": "2026-04-11"],
        ]

        let event = GoogleCalendarClient().parseEvent(item, calendarID: "primary")
        #expect(event != nil)
        #expect(event?.isAllDay == true)
        #expect(event?.title == "Company Holiday")
    }

    @Test("returns nil for event missing summary")
    func returnsNilMissingSummary() {
        let item: [String: Any] = [
            "id": "no-title",
            "start": ["dateTime": "2026-04-10T14:00:00Z"],
            "end": ["dateTime": "2026-04-10T15:00:00Z"],
        ]

        #expect(GoogleCalendarClient().parseEvent(item, calendarID: "primary") == nil)
    }

    @Test("returns nil for event missing id")
    func returnsNilMissingId() {
        let item: [String: Any] = [
            "summary": "Test",
            "start": ["dateTime": "2026-04-10T14:00:00Z"],
            "end": ["dateTime": "2026-04-10T15:00:00Z"],
        ]

        #expect(GoogleCalendarClient().parseEvent(item, calendarID: "primary") == nil)
    }

    // MARK: - Meeting URL extraction

    @Test("parses hangoutLink from Google Calendar event")
    func parsesHangoutLink() {
        let item: [String: Any] = [
            "id": "meet1",
            "summary": "Team Sync",
            "start": ["dateTime": "2026-04-10T14:00:00Z"],
            "end": ["dateTime": "2026-04-10T15:00:00Z"],
            "hangoutLink": "https://meet.google.com/abc-defg-hij",
        ]

        let event = GoogleCalendarClient().parseEvent(item, calendarID: "primary")
        #expect(event?.meetingURL?.absoluteString == "https://meet.google.com/abc-defg-hij")
    }

    @Test("parses conferenceData video entryPoint from Google Calendar event")
    func parsesConferenceDataURL() {
        let item: [String: Any] = [
            "id": "zoom1",
            "summary": "Client Call",
            "start": ["dateTime": "2026-04-10T14:00:00Z"],
            "end": ["dateTime": "2026-04-10T15:00:00Z"],
            "conferenceData": [
                "entryPoints": [
                    ["entryPointType": "video", "uri": "https://us02web.zoom.us/j/123456789"],
                ],
            ],
        ]

        let event = GoogleCalendarClient().parseEvent(item, calendarID: "primary")
        #expect(event?.meetingURL?.absoluteString == "https://us02web.zoom.us/j/123456789")
    }

    @Test("meetingURL is nil when no conference link present")
    func noMeetingURLWhenAbsent() {
        let item: [String: Any] = [
            "id": "plain1",
            "summary": "Lunch",
            "start": ["dateTime": "2026-04-10T12:00:00Z"],
            "end": ["dateTime": "2026-04-10T13:00:00Z"],
        ]

        let event = GoogleCalendarClient().parseEvent(item, calendarID: "primary")
        #expect(event?.meetingURL == nil)
    }

    @Test("CalendarMonitor extracts Zoom URL from text")
    func extractsZoomURL() {
        let url = CalendarMonitor.findMeetingURL(in: "Join at https://us02web.zoom.us/j/123456789?pwd=abc please")
        #expect(url?.host?.contains("zoom.us") == true)
    }

    @Test("CalendarMonitor extracts Google Meet URL from text")
    func extractsGoogleMeetURL() {
        let url = CalendarMonitor.findMeetingURL(in: "https://meet.google.com/abc-defg-hij")
        #expect(url?.absoluteString == "https://meet.google.com/abc-defg-hij")
    }

    @Test("CalendarMonitor extracts Slack huddle URL from text")
    func extractsSlackHuddleURL() {
        let url = CalendarMonitor.findMeetingURL(in: "Join the standup huddle: https://app.slack.com/huddle/T026CMCFV4H/D026SCN0LAU thanks")
        #expect(url?.absoluteString == "https://app.slack.com/huddle/T026CMCFV4H/D026SCN0LAU")
    }

    @Test("CalendarMonitor returns nil for non-huddle Slack URL")
    func slackNonHuddleURLNotMatched() {
        let url = CalendarMonitor.findMeetingURL(in: "Open the channel: https://app.slack.com/client/T026CMCFV4H/C026SCN0LAU")
        #expect(url == nil)
    }

    @Test("MeetingPlatform.detect recognizes Slack huddle URL")
    func detectSlackHuddle() {
        let url = URL(string: "https://app.slack.com/huddle/T026CMCFV4H/D026SCN0LAU")!
        #expect(MeetingPlatform.detect(from: url) == .slack)
    }

    @Test("MeetingPlatform.detect ignores non-huddle Slack URL")
    func detectSlackNonHuddleReturnsNil() {
        let url = URL(string: "https://app.slack.com/client/T026CMCFV4H/C026SCN0LAU")!
        #expect(MeetingPlatform.detect(from: url) == nil)
    }

    @Test("CalendarMonitor extracts huddle URL with query parameters")
    func extractsSlackHuddleURLWithQueryParams() {
        let url = CalendarMonitor.findMeetingURL(in: "Standup: https://app.slack.com/huddle/T026CMCFV4H/D026SCN0LAU?x=1")
        #expect(url?.absoluteString == "https://app.slack.com/huddle/T026CMCFV4H/D026SCN0LAU?x=1")
    }

    @Test("Google event picks up huddle URL from description")
    func googleEventHuddleFromDescription() throws {
        let item: [String: Any] = [
            "id": "huddle1",
            "summary": "Standup",
            "start": ["dateTime": "2026-04-10T14:00:00Z"],
            "end": ["dateTime": "2026-04-10T14:30:00Z"],
            "description": "Join: https://app.slack.com/huddle/T026CMCFV4H/D026SCN0LAU",
        ]
        let event = try #require(GoogleCalendarClient().parseEvent(item, calendarID: "primary"))
        #expect(event.meetingURL?.absoluteString == "https://app.slack.com/huddle/T026CMCFV4H/D026SCN0LAU")
    }

    @Test("Google event picks up huddle URL from location")
    func googleEventHuddleFromLocation() throws {
        let item: [String: Any] = [
            "id": "huddle2",
            "summary": "Standup",
            "start": ["dateTime": "2026-04-10T14:00:00Z"],
            "end": ["dateTime": "2026-04-10T14:30:00Z"],
            "location": "https://app.slack.com/huddle/T026CMCFV4H/D026SCN0LAU",
        ]
        let event = try #require(GoogleCalendarClient().parseEvent(item, calendarID: "primary"))
        #expect(event.meetingURL?.absoluteString == "https://app.slack.com/huddle/T026CMCFV4H/D026SCN0LAU")
    }

    @Test("Google event ignores non-huddle Slack URL in description")
    func googleEventNonHuddleSlackIgnored() throws {
        let item: [String: Any] = [
            "id": "notmeeting1",
            "summary": "Async update",
            "start": ["dateTime": "2026-04-10T14:00:00Z"],
            "end": ["dateTime": "2026-04-10T14:30:00Z"],
            "description": "Discuss in https://app.slack.com/client/T026CMCFV4H/C026SCN0LAU",
        ]
        let event = try #require(GoogleCalendarClient().parseEvent(item, calendarID: "primary"))
        #expect(event.meetingURL == nil)
    }

    @Test("CalendarMonitor extracts short-form Teams join URL from invite notes")
    func extractsShortFormTeamsURL() {
        let notes = """
        Microsoft Teams meeting
        Join: https://teams.microsoft.com/meet/2468013579?p=AbCdEfGh
        Meeting ID: 246 801 357 9
        Passcode: AbCdEfGh
        """
        let url = CalendarMonitor.findMeetingURL(in: notes)
        #expect(url?.absoluteString == "https://teams.microsoft.com/meet/2468013579?p=AbCdEfGh")
    }

    @Test("CalendarMonitor prefers the Teams Join link over the legacy footer link")
    func prefersShortFormTeamsJoinLinkOverLegacyFooter() {
        let notes = """
        Join: https://teams.microsoft.com/meet/2468013579?p=AbCdEfGh
        ________________________________
        Need help?<https://aka.ms/JoinTeamsMeeting?omkt=en-US> | System reference<https://teams.microsoft.com/l/meetup-join/19%3ameeting_abc%40thread.v2/0>
        """
        let url = CalendarMonitor.findMeetingURL(in: notes)
        #expect(url?.absoluteString == "https://teams.microsoft.com/meet/2468013579?p=AbCdEfGh")
    }

    @Test("CalendarMonitor extracts Teams free (teams.live.com) join URL")
    func extractsTeamsLiveURL() {
        let url = CalendarMonitor.findMeetingURL(in: "Join: https://teams.live.com/meet/9312345678901?p=XyZ123")
        #expect(url?.absoluteString == "https://teams.live.com/meet/9312345678901?p=XyZ123")
    }

    @Test("CalendarMonitor ignores the Teams meeting options link")
    func teamsMeetingOptionsURLNotMatched() {
        let url = CalendarMonitor.findMeetingURL(
            in: "For organizers: Meeting options<https://teams.microsoft.com/meetingOptions/?organizerId=abc>"
        )
        #expect(url == nil)
    }

    @Test("CalendarMonitor skips short-form Teams links without a meeting ID")
    func shortFormTeamsLinkRequiresMeetingID() {
        for host in ["teams.microsoft.com", "teams.live.com"] {
            for suffix in ["", "?p=Stale", "#fragment", "/?p=Stale"] {
                let invalidLink = "https://\(host)/meet/\(suffix)"
                #expect(CalendarMonitor.findMeetingURL(in: invalidLink) == nil)
                let notes = """
                Old link: \(invalidLink)
                Join: https://teams.microsoft.com/meet/2468013579?p=AbCdEfGh
                """
                let url = CalendarMonitor.findMeetingURL(in: notes)
                #expect(url?.absoluteString == "https://teams.microsoft.com/meet/2468013579?p=AbCdEfGh")
            }
        }
    }

    @Test("Google event picks up short-form Teams URL from description")
    func googleEventShortFormTeamsFromDescription() throws {
        let item: [String: Any] = [
            "id": "teams1",
            "summary": "Weekly sync",
            "start": ["dateTime": "2026-04-10T14:00:00Z"],
            "end": ["dateTime": "2026-04-10T15:00:00Z"],
            "description": "Microsoft Teams meeting\nJoin: https://teams.microsoft.com/meet/2468013579?p=AbCdEfGh",
        ]
        let event = try #require(GoogleCalendarClient().parseEvent(item, calendarID: "primary"))
        #expect(event.meetingURL?.absoluteString == "https://teams.microsoft.com/meet/2468013579?p=AbCdEfGh")
    }

    @Test("MeetingPlatform.detect recognizes Teams free URL")
    func detectTeamsLive() {
        let url = URL(string: "https://teams.live.com/meet/9312345678901?p=XyZ123")!
        #expect(MeetingPlatform.detect(from: url) == .teams)
    }

    @Test("EventKit event URL accepts a Teams free meeting link")
    func eventKitURLAcceptsTeamsLiveMeeting() {
        let event = EKEvent(eventStore: EKEventStore())
        event.url = URL(string: "https://teams.live.com/meet/9312345678901?p=XyZ123")
        event.notes = "Join: https://meet.google.com/abc-defg-hij"

        let url = CalendarMonitor.extractMeetingURL(from: event)
        #expect(url?.absoluteString == "https://teams.live.com/meet/9312345678901?p=XyZ123")
    }

    @Test("Calendar video-call links accept supported meeting URLs and reject other links")
    func calendarVideoCallURL() throws {
        let meeting = CalendarVideoCallFixture("https://meet.google.com/abc-defg-hij")
        #expect(CalendarMonitor.meetingURLFromCalendarVideoCall(meeting)?.host == "meet.google.com")
        #expect(CalendarMonitor.meetingURLFromCalendarVideoCall(CalendarVideoCallFixture("https://example.com/")) == nil)
        #expect(CalendarMonitor.meetingURLFromCalendarVideoCall(CalendarVideoCallFixture(nil)) == nil)
        #expect(CalendarMonitor.meetingURLFromCalendarVideoCall(NSObject()) == nil)
        #expect(CalendarMonitor.meetingURLFromCalendarVideoCall(CalendarVideoCallWrongSignatureFixture()) == nil)
    }

    @Test("Calendar virtual conference join methods provide the first supported meeting URL")
    func calendarVirtualConferenceJoinMethods() {
        let conference = CalendarConferenceFixture([
            CalendarJoinMethodFixture("https://example.com/"),
            CalendarJoinMethodFixture("https://meet.google.com/abc-defg-hij"),
            CalendarJoinMethodFixture("https://zoom.us/j/123456789")
        ])
        let event = CalendarVirtualEventFixture(conference)
        #expect(CalendarMonitor.meetingURLFromCalendarVideoCall(event)?.host == "meet.google.com")
        #expect(CalendarMonitor.meetingURLFromCalendarVideoCall(CalendarVirtualEventFixture(nil)) == nil)
        #expect(CalendarMonitor.meetingURLFromCalendarVideoCall(CalendarVirtualEventFixture(CalendarConferenceFixture([]))) == nil)
    }

    @Test("EventKit video-call field is used when the standard URL is absent")
    func eventKitVideoCallField() throws {
        let event = EKEvent(eventStore: EKEventStore())
        let setter = NSSelectorFromString("setConferenceURL:")
        guard event.responds(to: setter) else { return }
        _ = event.perform(setter, with: NSURL(string: "https://meet.google.com/abc-defg-hij"))
        #expect(CalendarMonitor.extractMeetingURL(from: event)?.absoluteString == "https://meet.google.com/abc-defg-hij")
        event.url = URL(string: "https://zoom.us/j/123456789")
        #expect(CalendarMonitor.extractMeetingURL(from: event)?.absoluteString == "https://zoom.us/j/123456789")
    }

    @Test("EventKit event URL ignores non-meeting Teams free pages and lookalike hosts")
    func eventKitURLRejectsNonMeetingTeamsLivePages() {
        for nonMeetingURL in [
            "https://teams.live.com/v2/",
            "https://teams.live.com/meet/",
            "https://teams.live.com/meet/?p=Stale",
            "https://teams.live.com/meet/#fragment",
            "https://teams.live.com/meet//?p=Stale",
            "https://notteams.live.com/meet/9312345678901",
        ] {
            let event = EKEvent(eventStore: EKEventStore())
            event.url = URL(string: nonMeetingURL)
            event.notes = "Join: https://teams.microsoft.com/meet/2468013579?p=AbCdEfGh"

            let url = CalendarMonitor.extractMeetingURL(from: event)
            #expect(url?.absoluteString == "https://teams.microsoft.com/meet/2468013579?p=AbCdEfGh")
        }
    }

    @Test("CalendarMonitor returns nil for text without meeting URLs")
    func returnsNilForNonMeetingText() {
        let url = CalendarMonitor.findMeetingURL(in: "Conference room 3B on the second floor")
        #expect(url == nil)
    }

    // MARK: - EventKit occurrence identity

    @Test("EventKit one-off event identity survives rescheduling")
    func eventKitOneOffIdentitySurvivesRescheduling() {
        let eventStore = EKEventStore()
        let event = EKEvent(eventStore: eventStore)
        let originalStart = date("2026-04-10T14:00:00Z")
        event.startDate = originalStart
        event.endDate = originalStart.addingTimeInterval(30 * 60)

        let originalReference = CalendarMonitor.occurrenceReference(
            for: event,
            eventID: "one-off-event",
            startDate: originalStart
        )

        let movedStart = originalStart.addingTimeInterval(90 * 60)
        event.startDate = movedStart
        event.endDate = movedStart.addingTimeInterval(30 * 60)
        let movedReference = CalendarMonitor.occurrenceReference(
            for: event,
            eventID: "one-off-event",
            startDate: movedStart
        )

        #expect(originalReference.seriesID == nil)
        #expect(movedReference.seriesID == nil)
        #expect(originalReference.identityKey == movedReference.identityKey)
    }

    @Test("EventKit recurrence uses the server-stable series identifier")
    func eventKitRecurrenceUsesExternalSeriesIdentifier() throws {
        let eventStore = EKEventStore()
        let event = EKEvent(eventStore: eventStore)
        let start = date("2026-04-10T14:00:00Z")
        event.startDate = start
        event.endDate = start.addingTimeInterval(30 * 60)
        event.addRecurrenceRule(
            EKRecurrenceRule(recurrenceWith: .daily, interval: 1, end: nil)
        )

        let externalIdentifier = try #require(event.calendarItemExternalIdentifier)
        let reference = CalendarMonitor.occurrenceReference(
            for: event,
            eventID: "store-local-event-id",
            startDate: start
        )

        #expect(reference.seriesID == externalIdentifier)
        #expect(reference.seriesID != reference.eventID)
        #expect(reference.originalStartTime == event.occurrenceDate)
    }

    // MARK: - Merge & dedup

    @Test("merges EventKit and Google events without duplicates")
    func mergesWithoutDuplicates() {
        let ek = [
            UnifiedCalendarEvent(id: "ek1", title: "Standup", startDate: date("2026-04-10T09:00:00Z"), endDate: date("2026-04-10T09:15:00Z"), isAllDay: false, source: .eventKit),
        ]
        let google = [
            UnifiedCalendarEvent(id: "g1", title: "Design Review", startDate: date("2026-04-10T10:00:00Z"), endDate: date("2026-04-10T11:00:00Z"), isAllDay: false, source: .googleCalendar),
        ]

        let merged = GoogleCalendarClient.mergeEvents(eventKit: ek, google: google)
        #expect(merged.count == 2)
        #expect(merged[0].title == "Standup")
        #expect(merged[1].title == "Design Review")
    }

    @Test("deduplicates events with same title and close start time")
    func deduplicatesByTitleAndTime() {
        let ek = [
            UnifiedCalendarEvent(id: "ek1", title: "Sprint Planning", startDate: date("2026-04-10T14:00:00Z"), endDate: date("2026-04-10T15:00:00Z"), isAllDay: false, source: .eventKit),
        ]
        let google = [
            UnifiedCalendarEvent(id: "g1", title: "Sprint Planning", startDate: date("2026-04-10T14:02:00Z"), endDate: date("2026-04-10T15:00:00Z"), isAllDay: false, source: .googleCalendar),
        ]

        let merged = GoogleCalendarClient.mergeEvents(eventKit: ek, google: google)
        #expect(merged.count == 1)
        #expect(merged[0].source == .eventKit)
    }

    @Test("keeps events with same title but different times")
    func keepsSameTitleDifferentTimes() {
        let ek = [
            UnifiedCalendarEvent(id: "ek1", title: "Standup", startDate: date("2026-04-10T09:00:00Z"), endDate: date("2026-04-10T09:15:00Z"), isAllDay: false, source: .eventKit),
        ]
        let google = [
            UnifiedCalendarEvent(id: "g1", title: "Standup", startDate: date("2026-04-11T09:00:00Z"), endDate: date("2026-04-11T09:15:00Z"), isAllDay: false, source: .googleCalendar),
        ]

        let merged = GoogleCalendarClient.mergeEvents(eventKit: ek, google: google)
        #expect(merged.count == 2)
    }

    @Test("merged events are sorted by start date")
    func mergedSortedByStartDate() {
        let ek = [
            UnifiedCalendarEvent(id: "ek1", title: "Late", startDate: date("2026-04-10T16:00:00Z"), endDate: date("2026-04-10T17:00:00Z"), isAllDay: false, source: .eventKit),
        ]
        let google = [
            UnifiedCalendarEvent(id: "g1", title: "Early", startDate: date("2026-04-10T08:00:00Z"), endDate: date("2026-04-10T09:00:00Z"), isAllDay: false, source: .googleCalendar),
        ]

        let merged = GoogleCalendarClient.mergeEvents(eventKit: ek, google: google)
        #expect(merged[0].title == "Early")
        #expect(merged[1].title == "Late")
    }

    // MARK: - Cached meeting detection event selection

    @Test("detected call associates only with its matching nearby calendar room")
    func detectedCallSelectsMatchingCalendarRoom() throws {
        let now = date("2026-04-10T10:00:00Z")
        let events = [
            UnifiedCalendarEvent(id: "zoom", title: "Zoom", startDate: now, endDate: now.addingTimeInterval(1800), isAllDay: false, source: .eventKit, meetingURL: URL(string: "https://zoom.us/j/111111111")),
            UnifiedCalendarEvent(id: "meet", title: "Meet", startDate: now.addingTimeInterval(120), endDate: now.addingTimeInterval(1800), isAllDay: false, source: .eventKit, meetingURL: URL(string: "https://meet.google.com/abc-defg-hij")),
        ]
        let google = MeetingCandidate(id: "meet", platform: .googleMeet, appName: "Chrome",
            url: "meet.google.com/meet/abc-defg-hij?authuser=0", evidence: [.browserURL], startedAt: now, meetingTitle: nil)
        #expect(selectMatchingCalendarEvent(for: google, from: events, now: now)?.id == "meet")
        let urlLessZoom = MeetingCandidate(id: "zoom", platform: .zoom, appName: "Zoom", url: nil,
            evidence: [.audioInputProcess], startedAt: now, meetingTitle: nil, sourceBundleID: "us.zoom.xos")
        #expect(selectMatchingCalendarEvent(for: urlLessZoom, from: events, now: now) == nil)
        let otherZoom = MeetingCandidate(id: "other", platform: .zoom, appName: "Zoom", url: "zoom.us/j/222222222",
            evidence: [.browserURL], startedAt: now, meetingTitle: nil)
        #expect(selectMatchingCalendarEvent(for: otherZoom, from: events, now: now) == nil)
        #expect(selectMatchingCalendarEvent(for: google, from: events, now: now.addingTimeInterval(1801)) == nil)
    }

    @Test("Calendar link filtering shares visibility with detection and preserves the raw cache")
    func calendarMeetingLinkVisibility() {
        let state = AppState()
        let now = date("2026-04-10T10:02:00Z")
        state.calendarSnapshotTime = now
        let url = URL(string: "https://teams.microsoft.com/meet/123?p=Test")!
        func event(_ id: String, linked: Bool, allDay: Bool = false) -> UnifiedCalendarEvent {
            UnifiedCalendarEvent(id: id, title: id, startDate: date("2026-04-10T10:00:00Z"),
                                 endDate: date("2026-04-10T10:30:00Z"), isAllDay: allDay,
                                 source: .eventKit, meetingURL: linked ? url : nil)
        }
        state.upcomingCalendarEvents = [event("focus", linked: false), event("call", linked: true),
                                        event("hidden", linked: true), event("all-day", linked: true, allDay: true)]
        state.hiddenCalendarEventIDs = ["hidden"]
        #expect(state.visibleUpcomingCalendarEvents.map(\.id) == ["call"])
        #expect(selectCurrentOrNearbyCachedCalendarEvent(from: state.visibleUpcomingCalendarEvents, now: now)?.id == "call")

        state.config.calendarMeetingLinksOnly = false
        #expect(state.visibleUpcomingCalendarEvents.map(\.id) == ["focus", "call"])
        #expect(selectCurrentOrNearbyCachedCalendarEvent(from: state.visibleUpcomingCalendarEvents, now: now)?.id == "focus")
        // Opting out of display filtering does not broaden scheduled prompts or auto-record.
        let promptNow = date("2026-04-10T10:00:30Z")
        #expect(ScheduledMeetingNotificationPolicy.upcomingCandidates(
            from: state.visibleUpcomingCalendarEvents, now: promptNow, hiddenEventIDs: state.hiddenCalendarEventIDs
        ).map(\.id) == ["call"])
        #expect(ScheduledMeetingNotificationPolicy.autoRecordCandidates(
            from: state.visibleUpcomingCalendarEvents, now: promptNow, hiddenEventIDs: state.hiddenCalendarEventIDs
        ).map(\.id) == ["call"])

        state.config.calendarMeetingLinksOnly = true
        #expect(state.visibleUpcomingCalendarEvents.map(\.id) == ["call"])
        #expect(state.upcomingCalendarEvents.count == 4)
        #expect(state.hiddenCalendarEventIDs == ["hidden"])
    }

    @Test("cached meeting detection ignores recently ended events")
    func cachedDetectionIgnoresRecentlyEndedEvents() {
        let now = date("2026-04-10T10:08:00Z")
        let events = [
            UnifiedCalendarEvent(id: "ended", title: "Already done", startDate: date("2026-04-10T09:50:00Z"), endDate: date("2026-04-10T10:00:00Z"), isAllDay: false, source: .eventKit),
        ]

        let selected = selectCurrentOrNearbyCachedCalendarEvent(from: events, now: now)
        #expect(selected == nil)
    }

    @Test("cached meeting detection prefers active over upcoming events")
    func cachedDetectionPrefersActiveEvent() {
        let now = date("2026-04-10T10:02:00Z")
        let events = [
            UnifiedCalendarEvent(id: "upcoming", title: "Next call", startDate: date("2026-04-10T10:04:00Z"), endDate: date("2026-04-10T10:30:00Z"), isAllDay: false, source: .googleCalendar),
            UnifiedCalendarEvent(id: "active", title: "Current call", startDate: date("2026-04-10T09:55:00Z"), endDate: date("2026-04-10T10:20:00Z"), isAllDay: false, source: .eventKit),
        ]

        let selected = selectCurrentOrNearbyCachedCalendarEvent(from: events, now: now)
        #expect(selected?.id == "active")
        #expect(selected?.title == "Current call")
    }

    @Test("cached meeting detection can select imminent future events")
    func cachedDetectionSelectsImminentFutureEvent() {
        let now = date("2026-04-10T10:00:00Z")
        let events = [
            UnifiedCalendarEvent(id: "later", title: "Later call", startDate: date("2026-04-10T10:20:00Z"), endDate: date("2026-04-10T11:00:00Z"), isAllDay: false, source: .eventKit),
            UnifiedCalendarEvent(id: "soon", title: "Soon call", startDate: date("2026-04-10T10:03:00Z"), endDate: date("2026-04-10T10:30:00Z"), isAllDay: false, source: .googleCalendar),
        ]

        let selected = selectCurrentOrNearbyCachedCalendarEvent(from: events, now: now)
        #expect(selected?.id == "soon")
        #expect(selected?.title == "Soon call")
    }

    // MARK: - parseCalendarListEntry

    @Test("parses a calendarList entry with summary, primary flag, and color")
    func parsesCalendarListEntry() {
        let entry: [String: Any] = [
            "id": "primary",
            "summary": "spencer@dockstreet.com",
            "primary": true,
            "backgroundColor": "#9fe1e7",
        ]
        let summary = GoogleCalendarClient.parseCalendarListEntry(entry)
        #expect(summary?.id == "primary")
        #expect(summary?.summary == "spencer@dockstreet.com")
        #expect(summary?.isPrimary == true)
        #expect(summary?.colorHex == "9fe1e7")
    }

    @Test("calendarList entry prefers summaryOverride when present")
    func calendarListPrefersOverride() {
        let entry: [String: Any] = [
            "id": "team@dockstreet.com",
            "summary": "team@dockstreet.com",
            "summaryOverride": "Team Standup",
        ]
        let summary = GoogleCalendarClient.parseCalendarListEntry(entry)
        #expect(summary?.summary == "Team Standup")
        #expect(summary?.isPrimary == false)
    }

    @Test("calendarList entry returns nil when id missing")
    func calendarListNilWithoutID() {
        let entry: [String: Any] = ["summary": "no id"]
        #expect(GoogleCalendarClient.parseCalendarListEntry(entry) == nil)
    }

    @Test("parsed event records the calendarID")
    func parsedEventCarriesCalendarID() {
        let item: [String: Any] = [
            "id": "ev1",
            "summary": "Sync",
            "start": ["dateTime": "2026-04-10T14:00:00Z"],
            "end": ["dateTime": "2026-04-10T15:00:00Z"],
        ]
        let event = GoogleCalendarClient().parseEvent(item, calendarID: "team@dockstreet.com")
        #expect(event?.calendarID == "team@dockstreet.com")
    }

    @Test("parsed recurring event keeps its immutable occurrence identity")
    func parsedRecurringEventCarriesOriginalStartTime() throws {
        let item: [String: Any] = [
            "id": "series_20260410T140000Z",
            "recurringEventId": "series",
            "summary": "Daily sync",
            "originalStartTime": ["dateTime": "2026-04-10T14:00:00Z"],
            "start": ["dateTime": "2026-04-10T15:30:00Z"],
            "end": ["dateTime": "2026-04-10T16:00:00Z"],
        ]

        let event = try #require(
            GoogleCalendarClient().parseEvent(item, calendarID: "team@dockstreet.com")
        )
        let occurrence = try #require(event.calendarOccurrence)

        #expect(occurrence.provider == .googleCalendar)
        #expect(occurrence.calendarID == "team@dockstreet.com")
        #expect(occurrence.eventID == "series_20260410T140000Z")
        #expect(occurrence.seriesID == "series")
        #expect(occurrence.originalStartTime == date("2026-04-10T14:00:00Z"))
        #expect(event.startDate == date("2026-04-10T15:30:00Z"))
    }

    @Test("calendar placeholders reconcile before start, preserve removals, and allow the next recurrence")
    func calendarPlaceholderOccurrenceDeduplication() async throws {
        let databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-calendar-occurrence-\(UUID().uuidString).db")
        let store = DictationStore(databaseURL: databaseURL)
        try store.migrateIfNeeded()
        let controller = MuesliController(
            runtime: RuntimePaths(
                repoRoot: FileManager.default.temporaryDirectory,
                menuIcon: nil,
                appIcon: nil,
                bundlePath: nil
            ),
            dictationStore: store,
            configStore: makeTestConfigStore()
        )
        let firstStart = date("2026-04-10T14:00:00Z")
        let firstOccurrence = CalendarOccurrenceReference(
            provider: .eventKit,
            calendarID: "work",
            eventID: "shared-series-id",
            seriesID: "shared-series-id",
            originalStartTime: firstStart
        )
        let attendee = try #require(CalendarAttendee(
            identifier: "alice@example.test",
            displayName: "Alice Example",
            emailAddress: "alice@example.test"
        ))
        let firstEvent = UnifiedCalendarEvent(
            id: "shared-series-id",
            title: "Daily sync",
            startDate: firstStart,
            endDate: firstStart.addingTimeInterval(30 * 60),
            isAllDay: false,
            source: .eventKit,
            calendarID: "work",
            calendarOccurrence: firstOccurrence,
            attendees: [attendee]
        )
        controller.createMeetingFromCalendarEvent(firstEvent, folderID: nil)
        controller.createMeetingFromCalendarEvent(firstEvent, folderID: nil)

        let nextStart = firstStart.addingTimeInterval(24 * 60 * 60)
        let nextOccurrence = CalendarOccurrenceReference(
            provider: .eventKit,
            calendarID: "work",
            eventID: "shared-series-id",
            seriesID: "shared-series-id",
            originalStartTime: nextStart
        )
        let nextEvent = UnifiedCalendarEvent(
            id: "shared-series-id",
            title: "Daily sync",
            startDate: nextStart,
            endDate: nextStart.addingTimeInterval(30 * 60),
            isAllDay: false,
            source: .eventKit,
            calendarID: "work",
            calendarOccurrence: nextOccurrence
        )
        controller.createMeetingFromCalendarEvent(nextEvent, folderID: nil)

        let meetings = try store.recentMeetings(limit: 10)
        #expect(meetings.count == 2)
        #expect(Set(meetings.compactMap(\.calendarOccurrence?.identityKey)) == Set([
            firstOccurrence.identityKey,
            nextOccurrence.identityKey,
        ]))
        let firstMeeting = try #require(meetings.first(where: {
            $0.calendarOccurrence?.identityKey == firstOccurrence.identityKey
        }))
        let firstMeetingParticipants = try await controller.meetingParticipants(meetingID: firstMeeting.id)
        #expect(firstMeetingParticipants.map(\.displayName) == [
            "Alice Example",
        ])

        let participant = try #require(firstMeetingParticipants.first)
        try await controller.removeMeetingParticipant(
            meetingID: firstMeeting.id,
            participantIdentifier: participant.participantIdentifier
        )
        let folderID = try store.createFolder(name: "Filed calendar meetings")
        controller.createMeetingFromCalendarEvent(firstEvent, folderID: folderID)

        #expect(try await controller.meetingParticipants(meetingID: firstMeeting.id).isEmpty)
        #expect(try store.meeting(id: firstMeeting.id)?.folderID == folderID)

        let bob = try #require(CalendarAttendee(
            identifier: "bob@example.test",
            displayName: "Bob Example",
            emailAddress: "bob@example.test"
        ))
        let refreshedEvent = UnifiedCalendarEvent(
            id: firstEvent.id,
            title: firstEvent.title,
            startDate: firstEvent.startDate,
            endDate: firstEvent.endDate,
            isAllDay: false,
            source: .eventKit,
            calendarID: firstEvent.calendarID,
            calendarOccurrence: firstOccurrence,
            attendees: [attendee, bob]
        )
        await controller.reconcilePendingEventKitCalendarAttendees(
            events: [refreshedEvent],
            now: firstStart.addingTimeInterval(-60)
        )
        #expect(try await controller.meetingParticipants(meetingID: firstMeeting.id).map(\.displayName) == [
            "Bob Example",
        ])

        let carol = try #require(CalendarAttendee(
            identifier: "carol@example.test",
            displayName: "Carol Example",
            emailAddress: "carol@example.test"
        ))
        var afterStartEvent = refreshedEvent
        afterStartEvent.attendees = [carol]
        await controller.reconcilePendingEventKitCalendarAttendees(
            events: [afterStartEvent],
            now: firstStart
        )
        #expect(try await controller.meetingParticipants(meetingID: firstMeeting.id).map(\.displayName) == [
            "Bob Example",
        ])
    }

    @Test("event sync cache resets when upcoming window changes")
    func eventSyncCacheResetsWhenWindowChanges() {
        let client = GoogleCalendarClient()

        #expect(client.resetEventSyncIfNeededForWindow(daysAhead: 1))
        #expect(!client.resetEventSyncIfNeededForWindow(daysAhead: 1))
        #expect(client.resetEventSyncIfNeededForWindow(daysAhead: 3))

        client.resetSync()
        #expect(client.resetEventSyncIfNeededForWindow(daysAhead: 3))
    }

    @Test("event sync cache resets when upcoming window advances to a new local day")
    func eventSyncCacheResetsWhenWindowDayChanges() {
        let client = GoogleCalendarClient()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!

        #expect(client.resetEventSyncIfNeededForWindow(
            daysAhead: 3,
            now: date("2026-04-10T21:00:00Z"),
            calendar: calendar
        ))
        #expect(!client.resetEventSyncIfNeededForWindow(
            daysAhead: 3,
            now: date("2026-04-10T23:00:00Z"),
            calendar: calendar
        ))
        #expect(client.resetEventSyncIfNeededForWindow(
            daysAhead: 3,
            now: date("2026-04-11T00:01:00Z"),
            calendar: calendar
        ))
    }

    // MARK: - Helpers

    private func date(_ iso: String) -> Date {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: iso)!
    }

}
