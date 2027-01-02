import SwiftUI
import MuesliCore

enum MeetingBrowserFilter: Hashable {
    case all, last2Days, lastWeek, last2Weeks, lastMonth, last3Months

    var label: String {
        switch self {
        case .all: return "All time"
        case .last2Days: return "Last 2 days"
        case .lastWeek: return "Last week"
        case .last2Weeks: return "Last 2 weeks"
        case .lastMonth: return "Last month"
        case .last3Months: return "Last 3 months"
        }
    }
}

enum MeetingBrowserSort: Hashable {
    case newestFirst
    case oldestFirst

    var label: String {
        switch self {
        case .newestFirst: return "Newest first"
        case .oldestFirst: return "Oldest first"
        }
    }
}

struct MeetingBrowserPresentation {
    let meetings: [MeetingRecord]
    let meetingIDsWithFollowUps: Set<Int64>
}

enum MeetingBrowserLogic {
    static func availableFilters(
        for meetings: [MeetingRecord],
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [MeetingBrowserFilter] {
        var filters: [MeetingBrowserFilter] = [.all]
        let oldestDate = meetings.compactMap { parseDate($0.startTime) }.min()

        guard let oldest = oldestDate else { return filters }
        let daysSinceOldest = calendar.dateComponents([.day], from: oldest, to: now).day ?? 0

        if daysSinceOldest >= 1 { filters.append(.last2Days) }
        if daysSinceOldest >= 3 { filters.append(.lastWeek) }
        if daysSinceOldest >= 8 { filters.append(.last2Weeks) }
        if daysSinceOldest >= 15 { filters.append(.lastMonth) }
        if daysSinceOldest >= 31 { filters.append(.last3Months) }

        return filters
    }

    static func filteredMeetings(
        from meetings: [MeetingRecord],
        filter: MeetingBrowserFilter,
        sort: MeetingBrowserSort,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [MeetingRecord] {
        presentation(
            from: meetings,
            filter: filter,
            sort: sort,
            now: now,
            calendar: calendar
        ).meetings
    }

    static func presentation(
        from meetings: [MeetingRecord],
        filter: MeetingBrowserFilter,
        sort: MeetingBrowserSort,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> MeetingBrowserPresentation {
        let threshold = threshold(for: filter, now: now, calendar: calendar)
        var meetingIDsWithFollowUps = Set<Int64>()
        var filtered: [MeetingRecord] = []

        for meeting in meetings {
            if let followUpToID = meeting.followUpToID {
                meetingIDsWithFollowUps.insert(followUpToID)
            }
            if isAfterThreshold(meeting, threshold: threshold) {
                filtered.append(meeting)
            }
        }

        // Parse each start time once. Parsing inside the comparator costs
        // O(n log n) ISO8601 parses, which is seconds of CPU for a few hundred rows.
        let dated = filtered.map { ($0, parseDate($0.startTime) ?? Date.distantPast) }
        let sorted = dated.sorted { lhs, rhs in
            switch sort {
            case .newestFirst:
                return lhs.1 > rhs.1
            case .oldestFirst:
                return lhs.1 < rhs.1
            }
        }.map(\.0)

        return MeetingBrowserPresentation(
            meetings: sorted,
            meetingIDsWithFollowUps: meetingIDsWithFollowUps
        )
    }

    private static func threshold(
        for filter: MeetingBrowserFilter,
        now: Date,
        calendar: Calendar
    ) -> Date? {
        switch filter {
        case .all:
            return nil
        case .last2Days:
            return calendar.date(byAdding: .day, value: -2, to: now)
        case .lastWeek:
            return calendar.date(byAdding: .day, value: -7, to: now)
        case .last2Weeks:
            return calendar.date(byAdding: .day, value: -14, to: now)
        case .lastMonth:
            return calendar.date(byAdding: .month, value: -1, to: now)
        case .last3Months:
            return calendar.date(byAdding: .month, value: -3, to: now)
        }
    }

    private static func isAfterThreshold(_ meeting: MeetingRecord, threshold: Date?) -> Bool {
        guard let threshold else { return true }
        guard let date = parseDate(meeting.startTime) else { return false }
        return date >= threshold
    }

    // Start times repeat on every render of the list, the timeline and the filter
    // menu, and each uncached parse is an ICU call. Only strings with an explicit
    // UTC offset are cached: a local-time string means a different instant when the
    // system time zone changes. Failed parses are not cached.
    private static let parsedDates = NSCache<NSString, NSDate>()
    private static let localParserLock = NSLock()

    static func parseDate(_ raw: String) -> Date? {
        let key = raw as NSString
        if let cached = parsedDates.object(forKey: key) { return cached as Date }
        if let parsed = isoParsers.lazy.compactMap({ $0.date(from: raw) }).first {
            parsedDates.setObject(parsed as NSDate, forKey: key)
            return parsed
        }
        // Local timestamps follow the current zone; refresh and parse atomically
        // because background exports share these formatters with the meeting list.
        localParserLock.lock()
        defer { localParserLock.unlock() }
        let timeZone = TimeZone.current
        for parser in localParsers {
            if parser.timeZone != timeZone { parser.timeZone = timeZone }
            if let parsed = parser.date(from: raw) { return parsed }
        }
        return nil
    }

    static func formatStartTime(
        _ raw: String,
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> String {
        guard let date = parseDate(raw) else {
            return formatStartTimeFallback(raw)
        }
        return startTimeFormatter(locale: locale, timeZone: timeZone).string(from: date)
    }

    // DateFormatter construction loads ICU symbol tables, which dominated list
    // rendering when every row built its own. One formatter per locale and zone.
    private static let startTimeFormatterLock = NSLock()
    nonisolated(unsafe) private static var startTimeFormatters: [String: DateFormatter] = [:]

    // The 12/24-hour preference can change without changing the locale identifier,
    // so the identifier key alone would keep serving a stale clock format.
    private static let localeChangeObserver: NSObjectProtocol = NotificationCenter.default.addObserver(
        forName: NSLocale.currentLocaleDidChangeNotification,
        object: nil,
        queue: nil
    ) { _ in
        startTimeFormatterLock.lock()
        startTimeFormatters.removeAll()
        startTimeFormatterLock.unlock()
    }

    private static func startTimeFormatter(locale: Locale, timeZone: TimeZone) -> DateFormatter {
        _ = localeChangeObserver
        let key = "\(locale.identifier)|\(timeZone.identifier)"
        startTimeFormatterLock.lock()
        defer { startTimeFormatterLock.unlock() }
        if let cached = startTimeFormatters[key] { return cached }
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.dateStyle = .medium
        formatter.timeStyle = .medium
        startTimeFormatters[key] = formatter
        return formatter
    }

    private static func formatStartTimeFallback(_ raw: String) -> String {
        let clean = raw.replacingOccurrences(of: "T", with: " ")
        if clean.count > 16 {
            return String(clean.prefix(16))
        }
        return clean
    }

    private static let isoParsers: [ISO8601DateFormatter] = {
        let iso1 = ISO8601DateFormatter()
        iso1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let iso2 = ISO8601DateFormatter()
        iso2.formatOptions = [.withInternetDateTime]
        return [iso1, iso2]
    }()

    private static let localParsers: [DateFormatter] = {
        let local1: DateFormatter = {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = .current
            f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSSSS"
            return f
        }()
        let local2: DateFormatter = {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = .current
            f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
            return f
        }()
        return [local1, local2]
    }()
}

struct MeetingsView: View {
    let appState: AppState
    let controller: MuesliController
    @State private var hasDetectedGranola = false
    @State private var selectedFilter: MeetingBrowserFilter = .all
    @State private var selectedSort: MeetingBrowserSort = .newestFirst
    @State private var showsPeople = false
    @State private var newMeetingHovered = false
    @FocusState private var newMeetingFocused: Bool
    // Bumped when the system locale changes so cached start-time labels redraw.
    @State private var localeChangeVersion = 0

    private var scopedMeetings: [MeetingRecord] {
        appState.meetingRows
    }

    private var browserPresentation: MeetingBrowserPresentation {
        MeetingBrowserLogic.presentation(
            from: scopedMeetings,
            filter: selectedFilter,
            sort: selectedSort
        )
    }

    private var currentFolderName: String {
        guard let folderID = appState.selectedFolderID else { return "All Meetings" }
        return appState.folders.first(where: { $0.id == folderID })?.name ?? "All Meetings"
    }

    private var currentDocumentMeeting: MeetingRecord? {
        guard case let .document(id) = appState.meetingsNavigationState else { return nil }
        if appState.selectedMeetingID == id, let selectedMeeting = appState.selectedMeeting {
            return selectedMeeting
        }
        return controller.meeting(id: id)
    }

    private var activeLiveMeeting: MeetingRecord? {
        controller.activeLiveMeetingRecord()
    }

    var body: some View {
        Group {
            if let meeting = currentDocumentMeeting {
                MeetingDetailView(
                    meeting: meeting,
                    controller: controller,
                    appState: appState,
                    onBack: {
                        if appState.meetingChatDocumentTarget != nil { controller.returnToMeetingChat() }
                        else { controller.showMeetingsHome(folderID: appState.selectedFolderID) }
                    },
                    backLabel: appState.meetingChatDocumentTarget != nil ? (appState.meetingSourceReturnsToTimeTurner ? "Back to Time Turner" : "Back to Chat") : "Back to Meetings"
                )
                .id(meeting.id)
            } else {
                browserView
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(MuesliTheme.backgroundBase)
        .sheet(
            isPresented: Binding(
                get: { appState.isGranolaImportPresented },
                set: { appState.isGranolaImportPresented = $0 }
            )
        ) {
            GranolaImportView(
                controller: controller,
                onRemindLater: hasDetectedGranola ? { controller.scheduleGranolaImportReminder() } : nil
            )
        }
        .onAppear {
            controller.activateMeetingMonitoringIfNeeded()
        }
        .task {
            let detected = await Task.detached(priority: .utility) {
                ExternalAppMigrationDiscovery.isGranolaDetected()
            }.value
            hasDetectedGranola = detected
        }
        .sheet(
            isPresented: Binding(
                get: { appState.isMeetingTemplatesManagerPresented },
                set: { appState.isMeetingTemplatesManagerPresented = $0 }
            )
        ) {
            MeetingTemplatesManagerView(
                appState: appState,
                controller: controller,
                onClose: { appState.isMeetingTemplatesManagerPresented = false }
            )
        }
    }

    @ViewBuilder
    private var browserView: some View {
        ScrollView {
            let presentation = browserPresentation
            VStack(alignment: .leading, spacing: MuesliTheme.spacing24) {
                DashboardPageHeader(
                    title: "Meetings",
                    appState: appState,
                    controller: controller
                )

                Picker("Meetings view", selection: $showsPeople) {
                    Text("Meetings").tag(false)
                    Text("People").tag(true)
                }
                .pickerStyle(.segmented)
                .tint(MuesliTheme.accent)
                .labelsHidden()
                .accessibilityLabel("Meetings view")
                .onChange(of: showsPeople) { _, opened in
                    if opened { ProductAnalytics.event(.meeting_people, .opened) }
                }
                .frame(maxWidth: 240)
                .frame(maxWidth: .infinity, alignment: .center)

                if showsPeople {
                    MeetingPeopleDirectory(controller: controller)
                } else {
                if !appState.visibleUpcomingCalendarEvents.isEmpty {
                    comingUpSection
                }

                if appState.isMeetingStarting {
                    MeetingPreparationBanner(
                        status: appState.meetingStartStatus,
                        onCancel: { controller.cancelMeetingPreparation() }
                    )
                }

                if let activeLiveMeeting {
                    activeMeetingBanner(activeLiveMeeting)
                }

                browserHeader(meetingCount: presentation.meetings.count)

                if presentation.meetings.isEmpty {
                    emptyState
                } else {
                    LazyVStack(spacing: 0) {
                        ForEach(presentation.meetings) { meeting in
                            MeetingListItemView(
                                record: meeting,
                                isSelected: appState.selectedMeetingID == meeting.id,
                                hasFollowUps: presentation.meetingIDsWithFollowUps.contains(meeting.id),
                                localeVersion: localeChangeVersion,
                                folders: appState.folders,
                                browsedFolderID: appState.selectedFolderID,
                                onSelect: { controller.showMeetingDocument(id: meeting.id) },
                                onMove: { folderID in
                                    controller.moveMeeting(id: meeting.id, toFolder: folderID)
                                },
                                onCreateFolderAndMove: { name in
                                    controller.createFolderAndMoveMeeting(name: name, meetingID: meeting.id)
                                },
                                onDelete: controller.canDeleteMeeting(meeting) ? {
                                    controller.deleteMeeting(id: meeting.id)
                                } : nil
                            )
                        }
                    }
                }
                }
            }
            .frame(maxWidth: 960, alignment: .leading)
            .padding(.horizontal, MuesliTheme.pageInset)
            .padding(.top, MuesliTheme.pageTop)
            // Leave the last row accessible above the floating action.
            .padding(.bottom, 96)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .overlay(alignment: .bottomTrailing) {
            newMeetingButton
                .padding(.trailing, MuesliTheme.pageInset)
                .padding(.bottom, 20)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSLocale.currentLocaleDidChangeNotification)) { _ in
            localeChangeVersion &+= 1
        }
        .dropDestination(for: URL.self) { urls, _ in
            let files = AudioFileImportController.droppedFileURLs(from: urls)
            guard files.contains(where: AudioFileImportController.isSupportedFileURL) else { return false }
            controller.importAudioFiles(files, folderID: appState.selectedFolderID)
            return true
        }
    }

    private var newMeetingButton: some View {
        let disabled = appState.isMeetingRecording || appState.isMeetingStarting
        let highlighted = newMeetingHovered && !disabled
        let fill = highlighted ? MuesliTheme.joinAction : MuesliTheme.accent
        let ink = highlighted ? MuesliTheme.onJoinAction : MuesliTheme.onAccent
        return Button {
            controller.startQuickNoteMeeting(folderID: appState.selectedFolderID)
        } label: {
            Image(systemName: "person.wave.2")
                .font(.system(size: 22, weight: .semibold))
                .frame(width: 56, height: 56)
                .foregroundStyle(ink)
                .background(fill, in: Circle())
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: "plus")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(ink)
                        .padding(3)
                        .background(fill, in: Circle())
                        .offset(x: -7, y: -7)
                        .allowsHitTesting(false)
                }
                .overlay {
                    Circle().strokeBorder(newMeetingFocused ? MuesliTheme.textPrimary : MuesliTheme.surfaceBorder,
                                          lineWidth: newMeetingFocused ? 2 : 1)
                        .allowsHitTesting(false)
                }
                .contentShape(Circle())
                .opacity(disabled ? 0.5 : 1)
        }
        .buttonStyle(.plain)
        .focused($newMeetingFocused)
        .disabled(disabled)
        .onHover { newMeetingHovered = $0 }
        .overlay(alignment: .trailing) {
            if highlighted || newMeetingFocused {
                Text("Quick Note")
                    .font(MuesliTheme.callout())
                    .foregroundStyle(MuesliTheme.textPrimary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(MuesliTheme.surfacePrimary, in: RoundedRectangle(cornerRadius: 7))
                    .overlay {
                        RoundedRectangle(cornerRadius: 7)
                            .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
                    }
                    .fixedSize()
                    .offset(x: -68)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityLabel("Start a new meeting")
    }

    // MARK: - Coming Up

    private struct UpcomingEventGroup: Identifiable {
        let id: String
        let date: Date
        let dayLabel: String
        let dayNumber: String
        let dayOfWeek: String
        let isToday: Bool
        let events: [UnifiedCalendarEvent]
    }

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "d"; return f
    }()
    private static let monthFormatter: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "MMM"; return f
    }()
    private static let weekdayFormatter: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "EEE"; return f
    }()

    private static let maxUpcomingEvents = 5

    private var groupedUpcomingEvents: [UpcomingEventGroup] {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let timedEvents = appState.visibleUpcomingCalendarEvents
        let grouped = Dictionary(grouping: timedEvents) { event in
            calendar.startOfDay(for: event.startDate)
        }
        let dayFormatter = Self.dayFormatter
        let monthFormatter = Self.monthFormatter
        let weekdayFormatter = Self.weekdayFormatter

        let sortedDates = grouped.keys.sorted()
        var result: [UpcomingEventGroup] = []
        var remaining = Self.maxUpcomingEvents

        for date in sortedDates {
            guard remaining > 0 else { break }
            let sortedEvents = grouped[date]!.sorted { $0.startDate < $1.startDate }
            let limitedEvents = Array(sortedEvents.prefix(remaining))
            remaining -= limitedEvents.count

            let isToday = calendar.isDate(date, inSameDayAs: today)
            let isTomorrow = calendar.date(byAdding: .day, value: 1, to: today).map { calendar.isDate(date, inSameDayAs: $0) } ?? false
            let dayLabel: String
            if isToday {
                dayLabel = "Today"
            } else if isTomorrow {
                dayLabel = "Tomorrow"
            } else {
                dayLabel = monthFormatter.string(from: date)
            }
            result.append(UpcomingEventGroup(
                id: date.description,
                date: date,
                dayLabel: dayLabel,
                dayNumber: dayFormatter.string(from: date),
                dayOfWeek: weekdayFormatter.string(from: date),
                isToday: isToday,
                events: limitedEvents
            ))
        }

        return result
    }

    @ViewBuilder
    private var comingUpSection: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Coming Up")
                    .font(MuesliTheme.title2())
                    .foregroundStyle(MuesliTheme.textPrimary)

            }
            .padding(.bottom, 4)

            let groups = groupedUpcomingEvents
            let lastGroupId = groups.last?.id
            ForEach(groups) { group in
                HStack(alignment: .top, spacing: 20) {
                    // Date column
                    VStack(alignment: .center, spacing: 2) {
                        Text(group.dayNumber)
                            .font(MuesliTheme.font(size: 24))
                            .foregroundStyle(group.isToday ? MuesliTheme.accentText : MuesliTheme.textPrimary)
                        Text(group.dayLabel)
                            .font(MuesliTheme.font(size: 11, weight: .medium))
                            .foregroundStyle(group.isToday ? MuesliTheme.accentText : MuesliTheme.textSecondary)
                        Text(group.dayOfWeek)
                            .font(MuesliTheme.font(size: 10))
                            .foregroundStyle(MuesliTheme.textSecondary)
                    }
                    .frame(width: 60)

                    // Events column
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(group.events) { event in
                            HStack(spacing: 8) {
                                RoundedRectangle(cornerRadius: 1.5)
                                    .fill(group.isToday ? MuesliTheme.accent : MuesliTheme.textSecondary.opacity(0.4))
                                    .frame(width: 3, height: 36)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(event.title)
                                        .font(MuesliTheme.font(size: 13, weight: .medium))
                                        .foregroundStyle(MuesliTheme.textPrimary)
                                        .lineLimit(1)

                                    Text(formatTimeRange(event))
                                        .font(MuesliTheme.font(size: 11))
                                        .foregroundStyle(MuesliTheme.textSecondary)
                                }

                                Spacer()

                                if let meetingURL = event.meetingURL,
                                   !appState.isMeetingRecording,
                                   !appState.isMeetingStarting {
                                    joinActionControl(for: event, meetingURL: meetingURL)
                                }

                                let plannedFolder = appState.config.plannedFolderID(
                                    for: event.resolvedCalendarOccurrence.identityKey,
                                    existingFolderIDs: Set(appState.folders.map(\.id))
                                ).flatMap { id in appState.folders.first { $0.id == id } }
                                Menu {
                                    Button("All Meetings") {
                                        controller.planFolder(nil, for: event)
                                    }
                                    Divider()
                                    ForEach(appState.folders) { folder in
                                        Button(folder.name) {
                                            controller.planFolder(folder.id, for: event)
                                        }
                                    }
                                } label: {
                                    Text(plannedFolder?.name ?? "Add to folder")
                                        .font(MuesliTheme.font(size: 10, weight: .medium))
                                        .foregroundStyle(MuesliTheme.textSecondary)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(MuesliTheme.surfacePrimary)
                                        .clipShape(RoundedRectangle(cornerRadius: 4))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 4)
                                                .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 0.5)
                                        )
                                }
                                .menuStyle(.borderlessButton)
                                .fixedSize()

                                hideEventButton(event)
                            }
                        }
                    }
                }

                if group.id != lastGroupId {
                    Divider()
                        .foregroundStyle(MuesliTheme.surfaceBorder)
                }
            }
        }
        .padding(20)
        .background(MuesliTheme.backgroundRaised)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
        )
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm"; return f
    }()

    private func formatTimeRange(_ event: UnifiedCalendarEvent) -> String {
        let f = Self.timeFormatter
        return "\(f.string(from: event.startDate)) – \(f.string(from: event.endDate))"
    }

    /// Split control mirroring the meeting notification panel: the primary segment runs
    /// the default action from Settings, the chevron offers the other two.
    /// (Not `Menu(primaryAction:)` — with a plain custom label on macOS the chevron
    /// segment doesn't render, leaving the menu unreachable.)
    @ViewBuilder
    private func joinActionControl(for event: UnifiedCalendarEvent, meetingURL: URL) -> some View {
        let configured = appState.config.meetingJoinDefaultAction
        let armed = configured.resolved(hasJoinAndRecord: true, hasJoinOnly: true)
        let alternatives = configured.availableAlternatives(hasJoinAndRecord: true, hasJoinOnly: true)

        HStack(spacing: 1) {
            Button {
                performJoinAction(armed, for: event, meetingURL: meetingURL)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: armed.symbolName)
                        .font(.system(size: 9))
                    Text(armed.buttonLabel)
                        .font(MuesliTheme.font(size: 10, weight: .medium))
                }
                .foregroundStyle(MuesliTheme.onJoinAction)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(MuesliTheme.joinAction)
            }
            .buttonStyle(.plain)

            Menu {
                ForEach(alternatives, id: \.self) { action in
                    Button {
                        performJoinAction(action, for: event, meetingURL: meetingURL)
                    } label: {
                        Label(action.buttonLabel, systemImage: action.symbolName)
                    }
                }
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(MuesliTheme.onJoinAction)
                    .padding(.horizontal, 5)
                    .frame(maxHeight: .infinity)
                    .background(MuesliTheme.joinActionSecondary)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize(horizontal: true, vertical: false)
            .help(alternatives.map(\.buttonLabel).joined(separator: " · "))
            .accessibilityLabel("More join options")
        }
        .fixedSize()
        .clipShape(RoundedRectangle(cornerRadius: 5))
    }

    private func performJoinAction(
        _ action: MeetingJoinDefaultAction,
        for event: UnifiedCalendarEvent,
        meetingURL: URL
    ) {
        // Both transcribe actions must carry calendar occurrence identity: it is
        // what keeps the calendar title (MeetingSession.calendarTitleCandidate)
        // and what createMeetingFromCalendarEvent dedupes against. Without it
        // the same event can end up as two meetings.
        switch action {
        case .joinAndRecord:
            controller.joinAndRecord(
                title: event.title,
                meetingURL: meetingURL,
                endDate: event.endDate,
                calendarOccurrence: event.resolvedCalendarOccurrence
            )
        case .joinOnly:
            controller.joinOnly(meetingURL: meetingURL, endDate: event.endDate, calendarOccurrence: event.resolvedCalendarOccurrence)
        case .recordOnly:
            controller.recordOnly(
                title: event.title,
                meetingURL: meetingURL,
                endDate: event.endDate,
                calendarOccurrence: event.resolvedCalendarOccurrence
            )
        }
    }

    private func hideEventButton(_ event: UnifiedCalendarEvent) -> some View {
        Button {
            MuesliMotion.perform(.easeOut(duration: 0.2)) {
                controller.hideCalendarEvent(event)
            }
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(MuesliTheme.textSecondary)
                .frame(width: 20, height: 20)
        }
        .buttonStyle(.muesli(.quiet, shape: .circle))
        .help("Hide from Coming Up")
        .accessibilityLabel("Hide \(event.title) from Coming Up")
    }

    @ViewBuilder
    private func browserHeader(meetingCount: Int) -> some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: MuesliTheme.spacing16) {
                    browserHeaderTitle
                    Spacer(minLength: MuesliTheme.spacing16)
                    browserHeaderActions
                }

                VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
                    browserHeaderTitle
                    HStack {
                        Spacer(minLength: 0)
                        browserHeaderActions
                    }
                }
            }

            browserHeaderMeta(meetingCount: meetingCount)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: MuesliTheme.spacing12) {
                    browserOriginPicker
                    Spacer(minLength: MuesliTheme.spacing12)
                    browserSortAndFilter
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
                    browserOriginPicker
                    browserSortAndFilter
                }
            }
        }
    }

    @ViewBuilder
    private var browserHeaderTitle: some View {
        Text(currentFolderName)
            .font(MuesliTheme.title2())
            .foregroundStyle(MuesliTheme.textPrimary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func browserHeaderMeta(meetingCount: Int) -> some View {
        Text("\(meetingCount) meeting\(meetingCount == 1 ? "" : "s")")
            .font(MuesliTheme.callout())
            .foregroundStyle(MuesliTheme.textSecondary)
    }

    @ViewBuilder
    private var browserOriginPicker: some View {
        if appState.showsDeviceOriginFilter {
            RecordOriginPicker(selection: Binding(
                get: { appState.meetingOriginFilter },
                set: { controller.filterMeetings(origin: $0) }
            ))
        }
    }

    private var browserSortAndFilter: some View {
        HStack(spacing: MuesliTheme.spacing8) {
            sortButton
            dateFilterButton
        }
        .fixedSize()
    }

    @ViewBuilder
    private var browserHeaderActions: some View {
        HStack(spacing: MuesliTheme.spacing8) {
            Menu {
                Button("Audio files…") { controller.importAudioFiles(folderID: appState.selectedFolderID) }
                Button("Granola…") {
                    NewFeatureDiscovery.shared.markUsed(.granolaImport)
                    appState.isGranolaImportPresented = true
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "square.and.arrow.down")
                        .font(.system(size: 11, weight: .semibold))
                    Text("Import")
                        .font(MuesliTheme.font(size: 12, weight: .semibold))
                        .lineLimit(1)
                    NewFeatureBadge(feature: .granolaImport)
                }
                .foregroundStyle(MuesliTheme.textPrimary)
                .padding(.horizontal, MuesliTheme.spacing12)
                .padding(.vertical, 8)
                .background(MuesliTheme.surfacePrimary)
                .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
                .overlay(
                    RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall)
                        .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .disabled(appState.isMeetingRecording || appState.isMeetingStarting)
            .help("Import audio or meeting notes from Granola")
            .fixedSize()
            .featureTourTarget(.granolaImport)

            Button {
                controller.showMeetingTemplatesManager()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 11, weight: .medium))
                    Text("Templates")
                        .font(MuesliTheme.font(size: 12, weight: .semibold))
                        .lineLimit(1)
                }
                .padding(.horizontal, MuesliTheme.spacing12)
                .padding(.vertical, 8)
            }
            .buttonStyle(.muesli(.secondary))
            .fixedSize()
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder
    private func activeMeetingBanner(_ meeting: MeetingRecord) -> some View {
        HStack(spacing: MuesliTheme.spacing12) {
            HStack(spacing: 8) {
                Circle()
                    .fill(activeMeetingStatusColor(for: meeting))
                    .frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: 2) {
                    Text(meeting.title)
                        .font(MuesliTheme.font(size: 13, weight: .semibold))
                        .foregroundStyle(MuesliTheme.textPrimary)
                        .lineLimit(1)
                    Text(activeMeetingStatusText(for: meeting))
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textSecondary)
                }
            }

            Spacer(minLength: MuesliTheme.spacing12)

            Button {
                controller.showMeetingDocument(id: meeting.id)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 11, weight: .semibold))
                    Text("Open Notes")
                        .font(MuesliTheme.font(size: 12, weight: .semibold))
                }
                .padding(.horizontal, MuesliTheme.spacing12)
                .padding(.vertical, 8)
            }
            .buttonStyle(.muesli(.secondary, bordered: false))

            if meeting.status == .recording {
                Button {
                    controller.toggleMeetingRecordingPause()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: appState.isMeetingRecordingPaused ? "play.fill" : "pause.fill")
                            .font(.system(size: 10, weight: .semibold))
                        Text(appState.isMeetingRecordingPaused ? "Resume" : "Pause")
                            .font(MuesliTheme.font(size: 12, weight: .semibold))
                    }
                    .padding(.horizontal, MuesliTheme.spacing12)
                    .padding(.vertical, 8)
                }
                .buttonStyle(.muesli(appState.isMeetingRecordingPaused ? .primary : .secondary))
                .disabled(!appState.isMeetingRecording)

                Button {
                    controller.stopMeetingRecording()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 10, weight: .semibold))
                        Text("Stop")
                            .font(MuesliTheme.font(size: 12, weight: .semibold))
                    }
                    .padding(.horizontal, MuesliTheme.spacing12)
                    .padding(.vertical, 8)
                }
                .buttonStyle(.muesli(.recording))
                .disabled(!appState.isMeetingRecording)
            }
        }
        .padding(MuesliTheme.spacing12)
        .background(MuesliTheme.backgroundRaised)
        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerLarge))
        .overlay(
            RoundedRectangle(cornerRadius: MuesliTheme.cornerLarge)
                .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
        )
    }

    private func activeMeetingStatusText(for meeting: MeetingRecord) -> String {
        if let job = appState.meetingRetranscriptions[meeting.id], job.isRunning {
            return job.message
        }
        guard meeting.status == .recording else { return "Finalizing notes" }
        return appState.isMeetingRecordingPaused ? "Recording paused" : "Recording now"
    }

    private func activeMeetingStatusColor(for meeting: MeetingRecord) -> Color {
        guard meeting.status == .recording else { return MuesliTheme.accent }
        return appState.isMeetingRecordingPaused ? MuesliTheme.transcribing : MuesliTheme.recording
    }

    @ViewBuilder
    private var sortButton: some View {
        Menu {
            ForEach([MeetingBrowserSort.newestFirst, .oldestFirst], id: \.self) { option in
                Button {
                    selectedSort = option
                } label: {
                    HStack {
                        Text(option.label)
                        if selectedSort == option {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "arrow.up.arrow.down")
                    .font(.system(size: 11))
                Text(selectedSort.label)
                    .font(MuesliTheme.font(size: 11))
            }
            .foregroundStyle(selectedSort != .newestFirst ? MuesliTheme.accentText : MuesliTheme.textSecondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(selectedSort != .newestFirst ? MuesliTheme.accent.opacity(0.12) : MuesliTheme.surfacePrimary.opacity(0.5))
            .clipShape(Capsule())
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    @ViewBuilder
    private var dateFilterButton: some View {
        Menu {
            ForEach(availableFilters, id: \.self) { filter in
                Button {
                    selectedFilter = filter
                } label: {
                    HStack {
                        Text(filter.label)
                        if selectedFilter == filter {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "line.3.horizontal.decrease")
                    .font(.system(size: 11))
                if selectedFilter != .all {
                    Text(selectedFilter.label)
                        .font(MuesliTheme.font(size: 11))
                }
            }
            .foregroundStyle(selectedFilter != .all ? MuesliTheme.accentText : MuesliTheme.textTertiary)
            // Same target in both states: the "All" icon is no longer the only clickable area.
            .padding(.horizontal, 8)
            .frame(minWidth: 28, minHeight: 28)
            .background(selectedFilter != .all ? MuesliTheme.accent.opacity(0.12) : Color.clear, in: Capsule())
            .contentShape(Capsule())
        }
        .help("Filter meetings by date")
        .accessibilityLabel("Filter meetings by date")
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private var availableFilters: [MeetingBrowserFilter] {
        MeetingBrowserLogic.availableFilters(for: scopedMeetings)
    }

    @ViewBuilder
    private var emptyState: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
            Image(systemName: appState.selectedFolderID == nil ? "person.2.wave.2" : "folder")
                .font(.system(size: 30, weight: .thin))
                .foregroundStyle(MuesliTheme.textTertiary)

            Text(emptyStateTitle)
                .font(MuesliTheme.title3())
                .foregroundStyle(MuesliTheme.textSecondary)

            Text(emptyStateInstruction)
            .font(MuesliTheme.callout())
            .foregroundStyle(MuesliTheme.textTertiary)
            .frame(maxWidth: 320, alignment: .leading)
        }
        .padding(MuesliTheme.spacing24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(MuesliTheme.backgroundRaised)
        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerXL))
        .overlay(
            RoundedRectangle(cornerRadius: MuesliTheme.cornerXL)
                .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
        )
    }

    private var emptyStateTitle: String {
        switch appState.meetingOriginFilter {
        case .thisMac:
            return "No meetings from this Mac"
        case .fromIPhone:
            return "No meetings from iPhone"
        case .all:
            return appState.selectedFolderID == nil ? "No meetings yet" : "No meetings in this folder"
        }
    }

    private var emptyStateInstruction: String {
        if appState.meetingOriginFilter != .all || selectedFilter != .all {
            return "Try another source, time range, or folder."
        }
        return appState.selectedFolderID == nil
            ? "Start a recording from the menu bar to create your first meeting note."
            : "Choose another folder or move a meeting here from the browser."
    }
}


/// The meeting directory uses the same bounded indexed queries as global search.
private struct MeetingPeopleDirectory: View {
    let controller: MuesliController
    @State private var query = ""
    @State private var people: [MeetingParticipantDraft] = []
    @State private var selected: MeetingParticipantDraft?
    @State private var meetings: [GlobalSearchResult] = []
    @State private var moreMeetings = false
    @State private var displayedMeetingsRevision: [Int64]?
    @State private var meetingPageGeneration = UUID()
    @State private var duplicates: [DuplicateMeetingPeople] = []
    @State private var history: [MeetingPeopleMerge] = []
    @State private var candidate: DuplicateMeetingPeople?
    @State private var personToDelete: MeetingParticipantDraft?
    @State private var hoveredPersonID: String?
    @State private var hoveredDeletePersonID: String?
    @State private var peopleError: String?
    @State private var meetingsError: String?
    @State private var reviewError: String?
    @State private var actionError: String?
    @State private var busy = false
    @State private var revision = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let selected {
                HStack(alignment: .center, spacing: 12) {
                    Button { self.selected = nil; meetings = [] } label: {
                        Label("People", systemImage: "chevron.left")
                    }.buttonStyle(.muesli(.quiet))
                    Spacer()
                    if selected.personID != nil {
                        Button(role: .destructive) {
                            personToDelete = selected
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                        .buttonStyle(.muesli(.destructive))
                        .disabled(busy)
                        .accessibilityLabel("Delete \(selected.displayName)")
                    }
                }
                Text(selected.displayName).font(MuesliTheme.title2())
                if let email = selected.emailAddress { Text(email).foregroundStyle(MuesliTheme.textSecondary) }
                if meetings.isEmpty { Text("No meetings found.").foregroundStyle(MuesliTheme.textSecondary) }
                ForEach(meetings) { meeting in
                    Button {
                        if let id = Int64(meeting.sourceID) { controller.showMeetingDocument(id: id) }
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(meeting.title).font(MuesliTheme.headline())
                                Text(meeting.date.formatted(date: .abbreviated, time: .shortened))
                                    .font(MuesliTheme.caption()).foregroundStyle(MuesliTheme.textSecondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(MuesliTheme.textSecondary)
                        }.padding(12).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
                if moreMeetings {
                    Button("Show more meetings") { Task { await loadMeetings(selected, append: true) } }
                        .buttonStyle(.muesli(.quiet)).disabled(busy)
                }
            } else {
                TextField("Search people…", text: $query)
                    .textFieldStyle(.roundedBorder).accessibilityLabel("Search people")
                if !duplicates.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Possible duplicates", systemImage: "person.2.fill")
                            .font(MuesliTheme.headline())
                            .foregroundStyle(MuesliTheme.warningText)
                        if duplicates.count == 100 {
                            Text("Showing the first 100 pairs.").font(MuesliTheme.caption()).foregroundStyle(MuesliTheme.textSecondary)
                        }
                        ForEach(duplicates) { pair in
                            HStack {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("\(pair.first.displayName) · \(pair.second.displayName)")
                                    Text(pair.evidence.hasPrefix("contact:") ? "Same contact" : "Same email: \(pair.evidence)")
                                        .font(MuesliTheme.caption()).foregroundStyle(MuesliTheme.warningText)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .fixedSize(horizontal: false, vertical: true)
                                Button { candidate = pair } label: {
                                    Text("Review")
                                        .font(MuesliTheme.callout())
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 8)
                                }
                                .buttonStyle(.muesli(.secondary))
                                .fixedSize()
                                .disabled(busy)
                            }
                            .padding(16)
                            .background {
                                RoundedRectangle(cornerRadius: 10)
                                    .fill(MuesliTheme.backgroundRaised)
                                    .overlay {
                                        RoundedRectangle(cornerRadius: 10)
                                            .fill(MuesliTheme.warningText.opacity(0.10))
                                    }
                            }
                            .overlay {
                                RoundedRectangle(cornerRadius: 10)
                                    .strokeBorder(MuesliTheme.warningText.opacity(0.35), lineWidth: 1)
                                    .allowsHitTesting(false)
                            }
                        }
                    }
                }
                if !history.isEmpty {
                    DisclosureGroup("Merged people") {
                        ForEach(history) { merge in
                            HStack {
                                Text("\(merge.sourceName) → \(merge.targetName)")
                                Spacer()
                                Button("Undo") { Task { await undo(merge) } }.disabled(busy)
                            }.padding(.vertical, 5)
                        }
                    }
                }
                if people.isEmpty {
                    Text("No people found.").foregroundStyle(MuesliTheme.textSecondary)
                } else {
                    if people.count == 100 {
                        Text("Showing the first 100 people. Search to narrow the list.").font(MuesliTheme.caption()).foregroundStyle(MuesliTheme.textSecondary)
                    }
                    LazyVStack(spacing: 0) {
                        ForEach(people, id: \.participantIdentifier) { person in
                            personRow(person)
                        }
                    }
                }
            }
            Group {
                if let peopleError { Text(peopleError) }
                if let meetingsError { Text(meetingsError) }
                if let reviewError { Text(reviewError) }
                if let actionError { Text(actionError) }
            }.font(MuesliTheme.caption()).foregroundStyle(MuesliTheme.textSecondary)
        }
        .task(id: "\(query)|\(revision)") {
            do {
                try await Task.sleep(for: .milliseconds(200))
                let result = try await controller.globalSearchWorker.people(matching: query)
                guard !Task.isCancelled else { return }
                people = result
                peopleError = nil
            } catch is CancellationError {} catch {
                guard !Task.isCancelled else { return }
                peopleError = "People couldn’t load. Try again."
            }
        }
        .task(id: selected?.personID) {
            meetingPageGeneration = UUID()
            meetings = []; moreMeetings = false; displayedMeetingsRevision = nil; meetingsError = nil
            if let selected { await loadMeetings(selected, append: false) }
        }
        .task(id: revision) { await refreshReview() }
        .onReceive(NotificationCenter.default.publisher(for: .meetingParticipantsDidChange)) { _ in revision += 1 }
        .confirmationDialog("Merge these people?", isPresented: Binding(get: { candidate != nil }, set: { if !$0 { candidate = nil } }), titleVisibility: .visible, presenting: candidate) { pair in
            Button("Merge as \(pair.first.displayName)") { Task { await merge(pair, keep: pair.first) } }
            Button("Merge as \(pair.second.displayName)") { Task { await merge(pair, keep: pair.second) } }
            Button("Cancel", role: .cancel) { candidate = nil }
        } message: { pair in
            Text("Choose a name for the merged person. Their meetings and email addresses will be combined. You can undo this from Merged people.")
        }
        .confirmationDialog(
            "Delete \(personToDelete?.displayName ?? "person")?",
            isPresented: Binding(get: { personToDelete != nil }, set: { if !$0 { personToDelete = nil } }),
            titleVisibility: .visible,
            presenting: personToDelete
        ) { person in
            Button("Delete Person", role: .destructive) { Task { await delete(person) } }
            Button("Cancel", role: .cancel) { personToDelete = nil }
        } message: { person in
            Text("This removes \(person.displayName) from People and unlinks them from their meetings. Transcripts and Apple Contacts are not affected.")
        }
    }

    @ViewBuilder
    private func personRow(_ person: MeetingParticipantDraft) -> some View {
        let rowKey = person.personID ?? person.participantIdentifier
        let isHovered = hoveredPersonID == rowKey
        HStack(spacing: 8) {
            Button { selected = person } label: {
                HStack {
                    Image(systemName: "person.crop.circle").foregroundStyle(MuesliTheme.textSecondary)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(person.displayName).font(MuesliTheme.headline())
                        if let email = person.emailAddress {
                            Text(email).font(MuesliTheme.caption()).foregroundStyle(MuesliTheme.textSecondary)
                        }
                    }
                    Spacer()
                }.padding(.vertical, 12).padding(.leading, 12).contentShape(Rectangle())
            }.buttonStyle(.plain)

            if person.personID != nil {
                let isDeleteHovered = hoveredDeletePersonID == rowKey
                Button(role: .destructive) {
                    personToDelete = person
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(isDeleteHovered ? MuesliTheme.recording : MuesliTheme.textSecondary)
                        .frame(width: 28, height: 28)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(isDeleteHovered ? MuesliTheme.recording.opacity(MuesliTheme.destructiveTintHover) : Color.clear)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(isHovered ? 1 : 0)
                .allowsHitTesting(isHovered && !busy)
                .disabled(busy)
                .onHover { hovering in
                    hoveredDeletePersonID = hovering ? rowKey : (hoveredDeletePersonID == rowKey ? nil : hoveredDeletePersonID)
                }
                .help("Delete \(person.displayName)")
                .accessibilityLabel("Delete \(person.displayName)")
            }

            Image(systemName: "chevron.right")
                .foregroundStyle(MuesliTheme.textSecondary)
                .padding(.trailing, 12)
        }
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(isHovered ? MuesliTheme.backgroundHover : Color.clear)
        )
        .onHover { hovering in
            hoveredPersonID = hovering ? rowKey : (hoveredPersonID == rowKey ? nil : hoveredPersonID)
        }
        .contextMenu {
            if person.personID != nil {
                Button(role: .destructive) {
                    personToDelete = person
                } label: {
                    Label("Delete Person", systemImage: "trash")
                }
            }
        }
    }

    private func refreshReview() async {
        do {
            duplicates = try await controller.globalSearchWorker.duplicatePeople()
            history = try await controller.globalSearchWorker.peopleMergeHistory()
            guard !Task.isCancelled else { return }
            reviewError = nil
        } catch is CancellationError {} catch {
            guard !Task.isCancelled else { return }
            reviewError = "Duplicate review couldn’t load."
        }
    }

    private func merge(_ pair: DuplicateMeetingPeople, keep: MeetingParticipantDraft) async {
        guard let target = keep.personID else { return }
        let other = pair.first.personID == target ? pair.second.personID : pair.first.personID
        guard let other else { return }
        busy = true; defer { busy = false }
        do {
            try await controller.globalSearchWorker.mergePeople(targetID: target, sourceID: other)
            candidate = nil; actionError = nil; revision += 1
        } catch { actionError = error.localizedDescription; revision += 1 }
    }

    private func undo(_ merge: MeetingPeopleMerge) async {
        busy = true; defer { busy = false }
        do {
            try await controller.globalSearchWorker.undoPeopleMerge(id: merge.id)
            actionError = nil; revision += 1
        } catch { actionError = error.localizedDescription }
    }

    private func delete(_ person: MeetingParticipantDraft) async {
        guard let personID = person.personID else { return }
        busy = true; defer { busy = false }
        do {
            _ = try await controller.globalSearchWorker.deletePerson(id: personID)
            personToDelete = nil
            if selected?.personID == personID {
                selected = nil
                meetings = []
            }
            actionError = nil
            revision += 1
            NotificationCenter.default.post(name: .meetingParticipantsDidChange, object: nil)
        } catch {
            actionError = "Couldn’t delete \(person.displayName). Try again."
            revision += 1
        }
    }

    private func loadMeetings(_ person: MeetingParticipantDraft, append: Bool) async {
        guard !append || !busy else { return }
        if !append { meetingPageGeneration = UUID() }
        let generation = meetingPageGeneration
        if append { busy = true }
        defer { if append { busy = false } }
        do {
            var token = try await controller.globalSearchWorker.changeToken()
            guard !Task.isCancelled, meetingPageGeneration == generation, selected?.participantIdentifier == person.participantIdentifier else { return }
            if append, displayedMeetingsRevision != token {
                await loadMeetings(person, append: false)
                return
            }
            var request = GlobalSearchQuery(text: "", kinds: [.meeting], person: person, limit: 101)
            if append { request.offset = meetings.count }
            var found = try await controller.globalSearchWorker.search(request)
            guard !Task.isCancelled, meetingPageGeneration == generation, selected?.participantIdentifier == person.participantIdentifier else { return }
            var latest = try await controller.globalSearchWorker.changeToken()
            guard !Task.isCancelled, meetingPageGeneration == generation, selected?.participantIdentifier == person.participantIdentifier else { return }
            if !append && latest != token {
                token = latest
                found = try await controller.globalSearchWorker.search(request)
                latest = try await controller.globalSearchWorker.changeToken()
                guard !Task.isCancelled, meetingPageGeneration == generation, selected?.participantIdentifier == person.participantIdentifier else { return }
            }
            if latest != token {
                if append { await loadMeetings(person, append: false) }
                else { meetingsError = "Meetings changed. Try again." }
                return
            }
            if append { meetings.append(contentsOf: found.prefix(100)) }
            else { meetings = Array(found.prefix(100)) }
            moreMeetings = found.count > 100
            displayedMeetingsRevision = latest
            meetingsError = nil
        } catch is CancellationError {} catch {
            guard !Task.isCancelled, meetingPageGeneration == generation, selected?.participantIdentifier == person.participantIdentifier else { return }
            meetingsError = "Meetings couldn’t load."
        }
    }
}
