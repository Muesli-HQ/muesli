import Foundation
import MuesliCore

/// The filters and page size that select one page of history.
struct HistoryPageQuery: Equatable, Sendable {
    let limit: Int
    let fromDate: String?
    let toDate: String?
    let origin: RecordOriginFilter
    let application: DictationTargetApplication?

    func timeline(in store: DictationStore, offset: Int = 0) -> [TimelineEntry] {
        (try? store.timelineEntries(limit: limit, offset: offset, fromDate: fromDate, toDate: toDate,
                                    origin: origin, targetApplication: application)) ?? []
    }

    func dictations(in store: DictationStore, offset: Int = 0) -> [DictationRecord] {
        (try? store.recentDictations(limit: limit, offset: offset, fromDate: fromDate, toDate: toDate,
                                     origin: origin, targetApplication: application)) ?? []
    }
}

/// Everything the visible history depends on. A result is only published while these still match.
struct HistoryQuery: Equatable, Sendable {
    let timeline: HistoryPageQuery
    let dictations: HistoryPageQuery
    let folderID: Int64?
    let meetingOrigin: RecordOriginFilter
}

struct HistorySnapshot: Sendable {
    let timelineRows: [TimelineEntry]
    let timelineApplications: [DictationTargetApplication]
    let dictationRows: [DictationRecord]
    let dictationApplications: [DictationTargetApplication]
    let meetings: [MeetingRecord]
    let meetingCounts: (total: Int, byFolder: [Int64: Int], directByFolder: [Int64: Int])
    let folders: [MeetingFolder]

    static func read(_ query: HistoryQuery, from store: DictationStore) -> HistorySnapshot {
        HistorySnapshot(
            timelineRows: query.timeline.timeline(in: store),
            timelineApplications: (try? store.timelineTargetApplications()) ?? [],
            dictationRows: query.dictations.dictations(in: store),
            dictationApplications: (try? store.dictationTargetApplications()) ?? [],
            meetings: (try? store.recentMeetings(limit: 200, folderID: query.folderID, origin: query.meetingOrigin)) ?? [],
            meetingCounts: (try? store.meetingCounts(origin: query.meetingOrigin)) ?? (total: 0, byFolder: [:], directByFolder: [:]),
            folders: (try? store.listFolders()) ?? []
        )
    }
}

extension AppState {
    var timelineQuery: HistoryPageQuery {
        HistoryPageQuery(limit: timelinePageSize, fromDate: timelineFromDate, toDate: timelineToDate,
                         origin: timelineOriginFilter, application: timelineApplicationFilter)
    }

    var dictationQuery: HistoryPageQuery {
        HistoryPageQuery(limit: dictationPageSize, fromDate: dictationFromDate, toDate: dictationToDate,
                         origin: dictationOriginFilter, application: dictationApplicationFilter)
    }

    var historyQuery: HistoryQuery {
        HistoryQuery(timeline: timelineQuery, dictations: dictationQuery,
                     folderID: selectedFolderID, meetingOrigin: meetingOriginFilter)
    }

    /// Observation publishes assignments even when their values have not changed.
    func publish<Value: Equatable>(_ keyPath: ReferenceWritableKeyPath<AppState, Value>, _ value: Value) {
        if self[keyPath: keyPath] != value { self[keyPath: keyPath] = value }
    }
}

/// Published rows trail the database from a refresh request until its read lands.
struct HistoryRefreshState {
    var task: Task<Void, Never>?
    var timelinePageTask: Task<Void, Never>?
    var dictationPageTask: Task<Void, Never>?
    var revision: UInt = 0
    var publishedRevision: UInt = 0
    /// A filter change shows its newest entry once the filtered rows arrive.
    var scrollsTimelineToNewest = false
    #if DEBUG
    /// Runs on the reading thread, after the query and before its result returns to the main actor.
    var onReadForTesting: (@Sendable () -> Void)?
    #endif

    var isCurrent: Bool { revision == publishedRevision }
}

extension MuesliController {
    /// Reads history off the main thread. Requests made before the read starts share it, and a
    /// result is dropped and read again when anything it depended on changed meanwhile.
    func refreshHistory() {
        history.revision &+= 1
        meetingListRevision &+= 1
        guard history.task == nil, !isShuttingDown else { return }
        history.task = Task { [weak self] in
            guard let self else { return }
            defer { history.task = nil }
            while !isShuttingDown {
                let revision = history.revision, listRevision = meetingListRevision
                let timelineRevision = appState.timelineHistoryRevision
                let query = appState.historyQuery
                let snapshot = await readHistory { HistorySnapshot.read(query, from: $0) }
                guard !isShuttingDown else { return }
                guard revision == history.revision, listRevision == meetingListRevision,
                      timelineRevision == appState.timelineHistoryRevision,
                      query == appState.historyQuery else { continue }
                history.publishedRevision = revision
                publish(snapshot)
                return
            }
        }
    }

    /// The first window waits for the first read, so it never opens on an empty list.
    func afterFirstHistoryLoad(_ present: @escaping @MainActor () -> Void) {
        let firstLoad = history.publishedRevision == 0 ? history.task : nil
        Task {
            await firstLoad?.value
            present()
        }
    }

    private func readHistory<Value: Sendable>(
        _ read: @escaping @Sendable (DictationStore) -> Value
    ) async -> Value {
        let url = dictationStore.resolvedDatabaseURL
        #if DEBUG
        let onRead = history.onReadForTesting
        #endif
        return await Task.detached(priority: .userInitiated) {
            let value = read(DictationStore(databaseURL: url, readOnly: true))
            #if DEBUG
            onRead?()
            #endif
            return value
        }.value
    }

    private func publish(_ snapshot: HistorySnapshot) {
        // Assigned even when unchanged: search and pending to-dos follow the revision this bumps,
        // which also covers mutations outside the first page.
        appState.timelineRows = snapshot.timelineRows
        appState.publish(\.hasMoreTimelineEntries, snapshot.timelineRows.count >= appState.timelinePageSize)
        if history.scrollsTimelineToNewest {
            history.scrollsTimelineToNewest = false
            appState.timelineScrollAnchor = snapshot.timelineRows.first?.id
        }
        appState.dictationRows = snapshot.dictationRows
        appState.publish(\.hasMoreDictations, snapshot.dictationRows.count >= appState.dictationPageSize)
        appState.publish(\.dictationTargetApplications, snapshot.dictationApplications)
        appState.publish(\.timelineTargetApplications, snapshot.timelineApplications)
        publishMeetingList(snapshot.meetings, counts: snapshot.meetingCounts)
        if let row = snapshot.meetings.first(where: { $0.id == appState.selectedMeetingID }) {
            appState.selectedMeetingRecord = row
        }
        publishFolders(snapshot.folders)
    }

    /// The open document must show an edit at once. `selectedMeeting` prefers the list row, so a
    /// single-row read updates both copies ahead of the list refresh.
    func publishSelectedMeeting() {
        guard let id = appState.selectedMeetingID else {
            if appState.selectedMeetingRecord != nil { appState.selectedMeetingRecord = nil }
            return
        }
        let record = meeting(id: id)
        if !history.isCurrent, let index = appState.meetingRows.firstIndex(where: { $0.id == id }) {
            if let record {
                appState.meetingRows[index] = record
            } else {
                appState.meetingRows.remove(at: index)
            }
        }
        appState.selectedMeetingRecord = record
    }

    /// A deleted row leaves the lists at once, ahead of the refresh that refills the page.
    func removeTimelineRow(id: String) {
        if let index = appState.timelineRows.firstIndex(where: { $0.id == id }) {
            appState.timelineRows.remove(at: index)
        }
    }

    /// Folder actions select or rename the new row immediately, so they cannot wait for a refresh.
    func publishFolders() {
        publishFolders((try? dictationStore.listFolders()) ?? [])
    }

    private func publishFolders(_ folders: [MeetingFolder]) {
        if config.folderOrder.isEmpty && !folders.isEmpty {
            updateConfig { $0.folderOrder = folders.map(\.id) }
        }
        // Sort folders into a depth-first tree order so children appear beneath parents.
        appState.publish(\.folders, Self.treeOrderedFolders(folders, order: config.folderOrder))
    }

    func loadMoreTimelineEntries() {
        // Quill and Vidshot updates replace timeline rows on their own, so watch their revision too.
        loadNextPage(\.timelineRows, hasMore: \.hasMoreTimelineEntries, query: \.timelineQuery,
                     rowsRevision: \.timelineHistoryRevision, task: \.history.timelinePageTask) {
            $0.timeline(in: $1, offset: $2)
        }
    }

    func loadMoreDictations() {
        loadNextPage(\.dictationRows, hasMore: \.hasMoreDictations, query: \.dictationQuery,
                     task: \.history.dictationPageTask) { $0.dictations(in: $1, offset: $2) }
    }

    private func loadNextPage<Row: Sendable>(
        _ rows: ReferenceWritableKeyPath<AppState, [Row]>,
        hasMore: ReferenceWritableKeyPath<AppState, Bool>,
        query queryPath: KeyPath<AppState, HistoryPageQuery>,
        rowsRevision: KeyPath<AppState, UInt64>? = nil,
        task: ReferenceWritableKeyPath<MuesliController, Task<Void, Never>?>,
        read: @escaping @Sendable (HistoryPageQuery, DictationStore, Int) -> [Row]
    ) {
        guard appState[keyPath: hasMore], self[keyPath: task] == nil, !isShuttingDown else { return }
        let query = appState[keyPath: queryPath]
        self[keyPath: task] = Task { [weak self] in
            guard let self else { return }
            defer { self[keyPath: task] = nil }
            while !isShuttingDown {
                // A refresh replaces the rows this offset counts, so page from what it publishes.
                await history.task?.value
                // A changed filter publishes its own first page.
                guard appState[keyPath: hasMore], query == appState[keyPath: queryPath] else { return }
                let revision = history.revision, startingRows = rowsRevision.map { self.appState[keyPath: $0] }
                let offset = appState[keyPath: rows].count
                let more = await readHistory { read(query, $0, offset) }
                guard revision == history.revision,
                      startingRows == rowsRevision.map({ self.appState[keyPath: $0] }),
                      query == appState[keyPath: queryPath] else { continue }
                appState[keyPath: rows].append(contentsOf: more)
                appState.publish(hasMore, more.count >= query.limit)
                return
            }
        }
    }
}
