import Foundation
import EventKit
import Testing
@testable import MuesliNativeApp

@Suite("Calendar invite documents")
@MainActor
struct CalendarInviteDocumentTests {
    @Test func attachmentTitlesAndDeduplication() {
        let documents = CalendarInviteDocument.extract(
            attachments: [["fileUrl": "https://drive.google.com/open?id=abc", "title": "Design brief"]],
            text: "<a href=\"https://docs.google.com/document/d/abc/edit?usp=sharing\">Brief</a> https://docs.google.com/document/d/abc/view")
        #expect(documents.count == 1)
        #expect(documents.first?.title == "Design brief")
    }

    @Test func wrappedLinksAndConferenceSeparation() {
        let documents = CalendarInviteDocument.extract(text: """
        <a href="https://www.google.com/url?q=https%3A%2F%2Fdocs.google.com%2Fspreadsheets%2Fd%2Fsheet%2Fedit&amp;sa=D">Budget &amp; forecast</a>
        https://meet.google.com/abc-defg-hij
        https://example.com/agenda.pdf
        """)
        #expect(documents.contains { $0.title == "Budget & forecast" && $0.url.host == "docs.google.com" && $0.symbol == "tablecells" })
        #expect(!documents.contains { $0.url.host == "meet.google.com" })
        #expect(documents.contains { $0.title == "agenda" })
        #expect(CalendarInviteDocument.safeURL("https://nam01.safelinks.protection.outlook.com/?url=https%3A%2F%2Fexample.com%2Fbrief")?.absoluteString == "https://example.com/brief")
    }

    @Test(arguments: ["HTTP API design", "HTTPS migration plan", "https://example.com", "HTTP://example.com"])
    func labelsBeginningWithHTTP(_ title: String) throws {
        let link = "<a href=\"https://docs.google.com/document/d/brief/edit\">\(title)</a>"
        let document = try #require(CalendarInviteDocument.extract(text: link).first)
        let expectedTitle = title.contains("://") ? "Google document" : title
        #expect(document.title == expectedTitle)
        #expect(document.hasInviteTitle == (expectedTitle == title))
    }

    @Test func ignoresDefaultMeetBoilerplate() {
        let documents = CalendarInviteDocument.extract(text: """
        https://meet.google.com/abc-defg-hij
        https://tel.meet/abc-defg-hij?pin=123456
        https://support.google.com/meet/answer/7317473
        https://www.google.com/url?q=https%3A%2F%2Ftel.meet%2Fabc-defg-hij
        <a href="https://docs.google.com/forms/d/form-id/viewform">form</a>
        <a href="https://docs.google.com/spreadsheets/d/sheet-id/edit">Google Sheet</a>
        """)
        #expect(documents.map(\.title) == ["Google form", "Google spreadsheet"])
        #expect(documents.allSatisfy { $0.needsResolvedTitle })
        #expect(!CalendarInviteDocument.isConferenceBoilerplate(URL(string: "https://support.google.com/docs/answer/1")!))
    }

    @Test func wrappedConferenceDiscovery() {
        let store = EKEventStore()
        let event = EKEvent(eventStore: store)
        event.url = URL(string: "https://www.google.com/url?q=https%3A%2F%2Fmeet.google.com%2Fabc-defg-hij")
        #expect(CalendarMonitor.extractMeetingURL(from: event)?.host == "meet.google.com")
        #expect(CalendarMonitor.findMeetingURL(in: "https://www.google.com/url?q=https%3A%2F%2Fmeet.google.com%2Fabc-defg-hij")?.host == "meet.google.com")
        #expect(CalendarMonitor.findMeetingURL(in: "https://nam01.safelinks.protection.outlook.com/?url=https%3A%2F%2Fmeet.google.com%2Fabc-defg-hij")?.host == "meet.google.com")
    }

    @Test func providerPageBeforeWrappedJoinLink() {
        let notes = "Setup: https://zoom.us/test Join: https://www.google.com/url?q=https%3A%2F%2Fus02web.zoom.us%2Fj%2F123456789%3Fpwd%3Dabc"
        #expect(CalendarMonitor.findMeetingURL(in: notes)?.absoluteString == "https://us02web.zoom.us/j/123456789?pwd=abc")
        #expect(CalendarMonitor.findMeetingURL(in: "Details at https://zoom.us/pricing") == nil)
    }

    @Test func publishedDocumentsUseTheirOwnIDs() {
        let form = "https://docs.google.com/forms/d/e/FORM_A/viewform"
        let other = "https://docs.google.com/forms/d/e/FORM_B/viewform"
        let regular = "https://docs.google.com/document/d/FORM_A/edit"
        let documents = CalendarInviteDocument.extract(text: [form, other, form + "?usp=sharing", regular].joined(separator: " "))
        #expect(documents.map { $0.url.absoluteString } == [form, other, regular])
    }

    @Test func fragmentRoutedDocumentsAndChimeAliases() {
        let first = "https://app.diagrams.net/#Gfirst"
        let second = "https://app.diagrams.net/#Gsecond"
        let documents = CalendarInviteDocument.extract(text: [first, second, first].joined(separator: " "))
        #expect(documents.map { $0.url.absoluteString } == [first, second])
        #expect(CalendarMonitor.findMeetingURL(in: "Join https://chime.aws/team123")?.path == "/team123")
    }

    @Test func prefixedGoogleMeetLink() throws {
        let url = try #require(URL(string: "https://meet.google.com/meet/abc-defg-hij?authuser=0"))
        let event = EKEvent(eventStore: EKEventStore())
        event.url = url
        #expect(CalendarMonitor.extractMeetingURL(from: event) == url)
        #expect(CalendarMonitor.findMeetingURL(in: "Join here: " + url.absoluteString) == url)
        #expect(CalendarInviteDocument.extract(eventURL: url).isEmpty)
        #expect(CalendarMonitor.findMeetingURL(in: "https://meet.google.com/meet/help") == nil)
    }

    @Test func rejectsUnsafeLinks() {
        for value in ["file:///etc/passwd", "javascript:alert(1)", "data:text/html,test", "https://user:secret@example.com/doc",
                      "https://www.google.com/url?q=javascript%3Aalert(1)", "https://www.google.com/url?q=file%3A%2F%2F%2Ftmp%2Fa"] {
            #expect(CalendarInviteDocument.safeURL(value) == nil)
        }
        #expect(CalendarInviteDocument.extract(eventURL: URL(string: "file:///tmp/private")).isEmpty)
        #expect(!CalendarMonitor.isMeetingURL(URL(string: "https://evilzoom.us/path")!))
        #expect(!CalendarMonitor.isMeetingURL(URL(string: "file://meet.google.com/path")!))
    }

    @Test func eventURLAndFallbackTitles() {
        let documents = CalendarInviteDocument.extract(text: "https://docs.google.com/presentation/d/slides/edit",
                                                        eventURL: URL(string: "https://example.com/context"))
        #expect(documents.map(\.title) == ["Google presentation", "example.com"])
        #expect(documents.first?.symbol == "rectangle.on.rectangle")
    }

    @Test func mergedInvitesPreferProvidedTitles() {
        let fallback = CalendarInviteDocument.extract(text: "https://docs.google.com/document/d/abc/edit")
        let titled = CalendarInviteDocument.extract(attachments: [["fileUrl": "https://drive.google.com/file/d/abc/view", "title": "Plan"]])
        #expect(CalendarInviteDocument.merge(fallback + titled).map(\.title) == ["Plan"])
        let now = Date()
        var ek = UnifiedCalendarEvent(id: "ek", title: "Review", startDate: now, endDate: now.addingTimeInterval(1800), isAllDay: false, source: .eventKit)
        var google = UnifiedCalendarEvent(id: "g", title: "Review", startDate: now, endDate: now.addingTimeInterval(1800), isAllDay: false, source: .googleCalendar)
        ek.documents = fallback
        google.documents = titled
        #expect(GoogleCalendarClient.mergeEvents(eventKit: [ek], google: [google]).first?.documents.map(\.title) == ["Plan"])
    }
}
