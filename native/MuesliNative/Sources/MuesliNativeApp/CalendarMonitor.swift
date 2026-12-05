import AppKit
import EventKit
import Foundation
import MuesliCore
import ObjectiveC.runtime

/// A local attendee snapshot sourced exclusively from EventKit. Direct Google
/// API events retain the default empty attendee list.
struct CalendarAttendee: Identifiable, Equatable, Sendable {
    let id: String
    let displayName: String
    let emailAddress: String?

    init?(identifier: String?, displayName: String?, emailAddress: String?) {
        let normalizedEmail = Self.normalizedEmail(emailAddress ?? identifier)
        let normalizedName = displayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let fallbackIdentifier = identifier?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedName = normalizedName.isEmpty ? (normalizedEmail ?? "") : normalizedName
        guard !resolvedName.isEmpty else { return nil }

        let identity = normalizedEmail.map { "email:\($0)" }
            ?? (fallbackIdentifier.isEmpty ? nil : "calendar:\(fallbackIdentifier.lowercased())")
        guard let identity else { return nil }
        self.id = identity
        self.displayName = resolvedName
        self.emailAddress = normalizedEmail
    }

    var participantDraft: MeetingParticipantDraft {
        MeetingParticipantDraft(
            participantIdentifier: id,
            displayName: displayName,
            emailAddress: emailAddress
        )
    }

    static func deduplicated(_ attendees: [CalendarAttendee]) -> [CalendarAttendee] {
        var seen = Set<String>()
        return attendees.filter { seen.insert($0.id).inserted }
    }

    private static func normalizedEmail(_ candidate: String?) -> String? {
        var value = candidate?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if value.lowercased().hasPrefix("mailto:") {
            value.removeFirst("mailto:".count)
        }
        guard value.contains("@") else { return nil }
        return value.lowercased()
    }
}

struct UpcomingMeetingEvent {
    let id: String
    let title: String
    let startDate: Date
    var calendarOccurrence: CalendarOccurrenceReference? = nil
    var meetingURL: URL? = nil
}

/// A calendar exposed by EventKit (iCloud, On-My-Mac, Exchange, an Internet
/// Account–linked Google calendar, etc.). Used by Settings to show which
/// calendars Muesli is reading from and to drive per-calendar enable/disable.
struct AvailableCalendar: Identifiable, Equatable, Sendable {
    let id: String           // EKCalendar.calendarIdentifier
    let title: String
    let sourceTitle: String  // e.g. "iCloud", "spencer@dockstreet.com"
    let colorHex: String?
    let typeLabel: String
}

final class CalendarMonitor {
    private enum State {
        case stopped
        case requesting(Int)
        case running(Int)
    }

    private let store: EKEventStore
    private let authorizationStatus: () -> EKAuthorizationStatus
    private let requestAccess: (@escaping @Sendable (Bool, Error?) -> Void) -> Void
    private let notificationCenter: NotificationCenter

    init(
        store: EKEventStore = EKEventStore(),
        authorizationStatus: @escaping () -> EKAuthorizationStatus = { EKEventStore.authorizationStatus(for: .event) },
        requestAccess: ((@escaping @Sendable (Bool, Error?) -> Void) -> Void)? = nil,
        notificationCenter: NotificationCenter = .default
    ) {
        self.store = store
        self.authorizationStatus = authorizationStatus
        self.requestAccess = requestAccess ?? { completion in store.requestFullAccessToEvents(completion: completion) }
        self.notificationCenter = notificationCenter
    }
    private var changeObserver: NSObjectProtocol?
    private var generation = 0
    private var state: State = .stopped

    /// Called when EventKit detects a calendar change (event added, moved, deleted).
    /// Delivered via NotificationCenter — immune to App Nap timer suspension.
    var onCalendarChanged: (() -> Void)?

    func start() {
        // Permission is requested explicitly by onboarding or Settings. In particular,
        // choosing “Not now” must not trigger a prompt from the background monitor.
        guard canConfirmMissingEvents else { return }
        guard case .stopped = state else { return }

        generation += 1
        let token = generation
        state = .requesting(token)

        requestAccess { [weak self] granted, error in
            DispatchQueue.main.async {
                guard let self else { return }
                guard case .requesting(let activeToken) = self.state, activeToken == token else { return }

                if !granted || !self.canConfirmMissingEvents {
                    self.state = .stopped
                    fputs("[calendar] calendar access denied: \(error?.localizedDescription ?? "none")\n", stderr)
                    return
                }

                self.registerForChanges(token: token)
                self.state = .running(token)
            }
        }
    }

    func stop() {
        generation += 1
        state = .stopped
        removeObserver()
    }

    var canConfirmMissingEvents: Bool {
        switch authorizationStatus() {
        case .fullAccess, .authorized:
            return true
        case .notDetermined, .restricted, .denied, .writeOnly:
            return false
        @unknown default:
            return false
        }
    }

    private func registerForChanges(token: Int) {
        guard changeObserver == nil else { return }
        guard case .requesting(let activeToken) = state, activeToken == token else { return }

        // EKEventStoreChangedNotification fires whenever any calendar event
        // is added, modified, or deleted — including synced changes from
        // Google Calendar, iCloud, Exchange, etc. This is push-based and
        // works regardless of App Nap or LSUIElement status.
        changeObserver = notificationCenter.addObserver(
            forName: .EKEventStoreChanged,
            object: store,
            queue: .main
        ) { [weak self] _ in
            self?.onCalendarChanged?()
        }
    }

    private func removeObserver() {
        if let changeObserver {
            notificationCenter.removeObserver(changeObserver)
            self.changeObserver = nil
        }
    }

    /// Returns the current calendar event if one is happening right now.
    func currentEvent() -> UpcomingMeetingEvent? {
        let now = Date()
        let predicate = store.predicateForEvents(withStart: now.addingTimeInterval(-3600), end: now.addingTimeInterval(60), calendars: nil)
        let events = store.events(matching: predicate)
        for event in events {
            guard !event.isAllDay else { continue }
            guard let startDate = event.startDate, let endDate = event.endDate else { continue }
            if startDate <= now && endDate > now {
                let eventID = event.eventIdentifier ?? ""
                return UpcomingMeetingEvent(
                    id: eventID,
                    title: event.title ?? "Meeting",
                    startDate: startDate,
                    calendarOccurrence: Self.occurrenceReference(
                        for: event,
                        eventID: eventID,
                        startDate: startDate
                    ),
                    meetingURL: Self.extractMeetingURL(from: event)
                )
            }
        }
        return nil
    }

    /// Returns the current or recently started event (within 15 minutes)
    /// for meeting detection. Prefers currently active events over nearby ones.
    func currentOrNearbyEvent() -> CalendarEventContext? {
        let now = Date()
        let searchStart = now.addingTimeInterval(-15 * 60)
        let searchEnd = now.addingTimeInterval(5 * 60)
        let predicate = store.predicateForEvents(withStart: searchStart, end: searchEnd, calendars: nil)
        let events = store.events(matching: predicate)

        var nearby: CalendarEventContext?
        for event in events {
            guard !event.isAllDay else { continue }
            guard let startDate = event.startDate, let endDate = event.endDate else { continue }
            let ctx = CalendarEventContext(
                id: event.eventIdentifier ?? UUID().uuidString,
                title: event.title ?? "Meeting",
                calendarOccurrence: Self.occurrenceReference(
                    for: event,
                    eventID: event.eventIdentifier ?? "",
                    startDate: startDate
                )
            )
            // Currently active — return immediately
            if startDate <= now && endDate > now {
                return ctx
            }
            // Recently started (within 15 min) or about to start (within 5 min)
            if nearby == nil {
                nearby = ctx
            }
        }
        return nearby
    }

    /// Returns upcoming timed events from the local macOS calendar (EventKit) for the selected calendar-day window.
    /// All-day events are excluded — they're not useful for meeting recording.
    /// Events from calendars listed in `disabledCalendarIDs` are filtered out.
    static func upcomingEvents(
        daysAhead: Int = UpcomingMeetingsWindow.defaultDayCount,
        hoursAhead: Int? = nil,
        disabledCalendarIDs: Set<String> = [],
        now: Date = Date(),
        includeRestOfToday: Bool = false
    ) -> [UnifiedCalendarEvent] {
        // Create a fresh EKEventStore each time to avoid stale cache.
        // EKEventStore instances cache calendar data and don't automatically
        // reflect external changes (e.g., events moved in Google Calendar).
        // Uses a local instance to avoid racing with currentEvent()/currentOrNearbyEvent().
        let freshStore = EKEventStore()
        guard let windowEnd = UpcomingMeetingsWindow.endDate(from: now, dayCount: daysAhead, hourCount: hoursAhead) else { return [] }
        let todayEnd = Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: now)) ?? windowEnd
        let future = includeRestOfToday ? max(windowEnd, todayEnd) : windowEnd
        let predicate = freshStore.predicateForEvents(withStart: now, end: future, calendars: nil)
        let events = freshStore.events(matching: predicate)
        let unified: [UnifiedCalendarEvent] = events.compactMap { event in
            guard let startDate = event.startDate, let endDate = event.endDate else { return nil }
            guard !event.isAllDay else { return nil }
            let eventID = event.eventIdentifier ?? UUID().uuidString
            return UnifiedCalendarEvent(
                id: eventID,
                title: event.title ?? "Meeting",
                startDate: startDate,
                endDate: endDate,
                isAllDay: false,
                source: .eventKit,
                calendarID: event.calendar?.calendarIdentifier,
                calendarOccurrence: Self.occurrenceReference(
                    for: event,
                    eventID: eventID,
                    startDate: startDate
                ),
                meetingURL: Self.extractMeetingURL(from: event),
                attendees: Self.attendees(from: event),
                documents: CalendarInviteDocument.extract(text: event.notes, eventURL: event.url,
                                                          meetingURL: Self.extractMeetingURL(from: event))
            )
        }
        return UnifiedCalendarEvent
            .filter(unified, disabledCalendarIDs: disabledCalendarIDs)
            .filter { $0.endDate > now && $0.startDate < future }
            .sorted { $0.startDate < $1.startDate }
    }

    static func occurrenceReference(
        for event: EKEvent,
        eventID: String,
        startDate: Date
    ) -> CalendarOccurrenceReference {
        let isRecurring = event.hasRecurrenceRules || event.isDetached
        return CalendarOccurrenceReference(
            provider: .eventKit,
            calendarID: event.calendar?.calendarIdentifier,
            eventID: eventID,
            seriesID: isRecurring
                ? (event.calendarItemExternalIdentifier ?? eventID)
                : nil,
            originalStartTime: isRecurring
                ? (event.occurrenceDate ?? startDate)
                : startDate
        )
    }

    private static func attendees(from event: EKEvent) -> [CalendarAttendee] {
        let participants = [event.organizer].compactMap { $0 } + (event.attendees ?? [])
        let attendees = participants.compactMap { participant -> CalendarAttendee? in
            guard participant.participantType != .resource,
                  participant.participantType != .room else { return nil }
            return CalendarAttendee(
                identifier: participant.url.absoluteString,
                displayName: participant.name,
                emailAddress: participant.url.absoluteString
            )
        }
        return CalendarAttendee.deduplicated(attendees)
    }

    /// Resolves participants at the persistence boundary so recording entry
    /// points only need to carry the existing occurrence identity.
    static func attendees(for occurrence: CalendarOccurrenceReference) -> [CalendarAttendee] {
        guard occurrence.provider == .eventKit else { return [] }

        let freshStore = EKEventStore()
        if let event = freshStore.event(withIdentifier: occurrence.eventID) {
            return Self.attendees(from: event)
        }

        let start = occurrence.originalStartTime.addingTimeInterval(-60)
        let end = occurrence.originalStartTime.addingTimeInterval(60)
        let predicate = freshStore.predicateForEvents(withStart: start, end: end, calendars: nil)
        guard let event = freshStore.events(matching: predicate).first(where: {
            Self.occurrenceReference(
                for: $0,
                eventID: $0.eventIdentifier ?? "",
                startDate: $0.startDate
            ).identityKey == occurrence.identityKey
        }) else {
            return []
        }
        return Self.attendees(from: event)
    }

    /// Enumerate every event calendar EventKit exposes — iCloud, On-My-Mac,
    /// Exchange, and any Google account linked via System Settings > Internet
    /// Accounts. Used by Settings to surface which calendars Muesli is reading
    /// from and to power per-calendar enable/disable.
    /// Produces a value-only snapshot so EventKit objects never cross the
    /// background boundary used by Settings and calendar-monitor refreshes.
    static func availableCalendars() -> [AvailableCalendar] {
        let freshStore = EKEventStore()
        return freshStore.calendars(for: .event)
            .map { cal in
                AvailableCalendar(
                    id: cal.calendarIdentifier,
                    title: cal.title,
                    sourceTitle: cal.source.title,
                    colorHex: Self.hexString(from: cal.cgColor),
                    typeLabel: Self.typeLabel(for: cal.type)
                )
            }
            .sorted { lhs, rhs in
                if lhs.sourceTitle != rhs.sourceTitle { return lhs.sourceTitle < rhs.sourceTitle }
                return lhs.title < rhs.title
            }
    }

    private static func hexString(from cgColor: CGColor?) -> String? {
        guard let cgColor, let nsColor = NSColor(cgColor: cgColor)?.usingColorSpace(.sRGB) else { return nil }
        let r = Int(round(nsColor.redComponent * 255))
        let g = Int(round(nsColor.greenComponent * 255))
        let b = Int(round(nsColor.blueComponent * 255))
        return String(format: "%02x%02x%02x", r, g, b)
    }

    private static func typeLabel(for type: EKCalendarType) -> String {
        switch type {
        case .local: return "Local"
        case .calDAV: return "CalDAV"
        case .exchange: return "Exchange"
        case .subscription: return "Subscription"
        case .birthday: return "Birthday"
        @unknown default: return "Calendar"
        }
    }

    // MARK: - Meeting URL Extraction

    /// Extract a meeting join URL from an EventKit event.
    /// Checks the event URL, location, and notes for known meeting link patterns.
    private static let meetingURLPattern: NSRegularExpression? = {
        let patterns = [
            "https://[a-z0-9.-]*zoom\\.us/j/[^\\s\"<>]+",
            "https://meet\\.google\\.com/[a-z]{3}-[a-z]{4}-[a-z]{3}[^\\s\"<>]*",
            "https://teams\\.microsoft\\.com/l/meetup-join/[^\\s\"<>]+",
            "https://teams\\.microsoft\\.com/meet/[^/?#\\s\"<>][^\\s\"<>]*",
            "https://teams\\.live\\.com/meet/[^/?#\\s\"<>][^\\s\"<>]*",
            "https://[a-z0-9.-]*webex\\.com/[^\\s\"<>]+/j\\.php[^\\s\"<>]*",
            "https://[a-z0-9.-]*chime\\.aws/[^\\s\"<>]+",
            "https://facetime\\.apple\\.com/join[^\\s\"<>]*",
            "https://app\\.slack\\.com/huddle/[A-Z0-9]+/[A-Z0-9]+[^\\s\"<>]*",
        ]
        return try? NSRegularExpression(pattern: "(\(patterns.joined(separator: "|")))", options: .caseInsensitive)
    }()

    static func extractMeetingURL(from event: EKEvent) -> URL? {
        // 1. Explicit event URL (set by calendar provider)
        if let raw = event.url, let url = CalendarInviteDocument.safeURL(raw.absoluteString), isMeetingURL(url) {
            return url
        }

        // 2. Calendar's separate video-call field, when available.
        if let url = meetingURLFromCalendarVideoCall(event) {
            return url
        }

        // 3. Search location field
        if let location = event.location, let url = findMeetingURL(in: location) {
            return url
        }

        // 4. Search notes/description
        if let notes = event.notes, let url = findMeetingURL(in: notes) {
            return url
        }

        return nil
    }

    /// EventKit does not publicly expose an event's separate Calendar video-call
    /// field. This undocumented accessor is best effort: verify its signature
    /// and return nil when it disappears or returns an unsupported value.
    static func meetingURLFromCalendarVideoCall(_ object: NSObject) -> URL? {
        if let raw = calendarObjectValue(object, selectorName: "conferenceURL") as? URL,
           let url = CalendarInviteDocument.safeURL(raw.absoluteString), isMeetingURL(url) {
            return url
        }
        guard let conference = calendarObjectValue(object, selectorName: "virtualConference") as? NSObject,
              let methods = calendarObjectValue(conference, selectorName: "joinMethods") as? [NSObject] else { return nil }
        for method in methods {
            if let raw = calendarObjectValue(method, selectorName: "URL") as? URL,
               let url = CalendarInviteDocument.safeURL(raw.absoluteString), isMeetingURL(url) {
                return url
            }
        }
        return nil
    }

    private static func calendarObjectValue(_ object: NSObject, selectorName: String) -> AnyObject? {
        let selector = NSSelectorFromString(selectorName)
        guard let cls = object_getClass(object),
              let method = class_getInstanceMethod(cls, selector),
              method_getNumberOfArguments(method) == 2,
              let signature = method_getTypeEncoding(method), signature.pointee == 64 else { return nil }
        return object.perform(selector)?.takeUnretainedValue()
    }

    static func isMeetingURL(_ url: URL) -> Bool {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.user == nil, url.password == nil else { return false }
        guard let host = url.host?.lowercased() else { return false }
        // Slack: only huddle URLs are meetings; app.slack.com/client/... etc. are not.
        if host == "app.slack.com" {
            return url.path.hasPrefix("/huddle/")
        }
        // Teams free: only /meet/<id> links are meetings, matching the text patterns.
        if host == "teams.microsoft.com" {
            let parts = url.path.split(separator: "/", omittingEmptySubsequences: false)
            return (parts.count > 2 && parts[1] == "meet" && !parts[2].isEmpty)
                || (parts.count > 3 && parts[1] == "l" && parts[2] == "meetup-join" && !parts[3].isEmpty)
        }
        if host == "teams.live.com" {
            let parts = url.path.split(separator: "/", omittingEmptySubsequences: false)
            return parts.count > 2 && parts[1] == "meet" && !parts[2].isEmpty
        }
        let path = url.path.lowercased()
        if host == "zoom.us" || host.hasSuffix(".zoom.us") {
            return path.range(of: #"^/(?:[jsw]/[0-9]+|my/[a-z0-9._-]+|wc/(?:join/[0-9]+|[0-9]+/join))/?$"#, options: .regularExpression) != nil
        }
        if host == "meet.google.com" {
            return path.range(of: #"^/(?:[a-z]{3}-[a-z]{4}-[a-z]{3}|lookup/[^/]+)/?$"#, options: .regularExpression) != nil
        }
        if host == "webex.com" || host.hasSuffix(".webex.com") {
            if path.range(of: #"^/(?:meet|join)/[^/]+/?$"#, options: .regularExpression) != nil { return true }
            return path.hasSuffix("/j.php") && URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.contains { $0.name.lowercased() == "mtid" && $0.value?.isEmpty == false } == true
        }
        if host == "chime.aws" || host == "www.chime.aws" {
            return path.range(of: #"^/[a-z0-9][a-z0-9-]*/?$"#, options: .regularExpression) != nil
        }
        return host == "facetime.apple.com" && path == "/join"
    }

    static func findMeetingURL(in text: String) -> URL? {
        // Resolve provider wrappers locally before classifying the destination.
        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            for match in detector.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                if let raw = match.url, let url = CalendarInviteDocument.safeURL(raw.absoluteString), isMeetingURL(url) {
                    return url
                }
            }
        }
        guard let regex = meetingURLPattern else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        for match in regex.matches(in: text, range: range) {
            if let matchRange = Range(match.range, in: text),
               let url = CalendarInviteDocument.safeURL(String(text[matchRange])), isMeetingURL(url) { return url }
        }
        return nil
    }

}
