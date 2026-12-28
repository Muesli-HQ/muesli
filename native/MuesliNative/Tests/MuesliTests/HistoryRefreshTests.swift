import Foundation
import Testing
import MuesliCore
@testable import MuesliNativeApp

/// Counts history reads and can hold one after its query, before its result reaches the main actor.
private final class HistoryReadGate: @unchecked Sendable {
    private let lock = NSLock()
    private let release = DispatchSemaphore(value: 0)
    private var readCount = 0
    private var mainThreadReadCount = 0
    private var holdsNext = false
    private var holding = false

    var reads: Int { lock.withLock { readCount } }
    var mainThreadReads: Int { lock.withLock { mainThreadReadCount } }

    func didRead() {
        let holds = lock.withLock {
            readCount += 1
            if Thread.isMainThread { mainThreadReadCount += 1 }
            defer { holdsNext = false }
            holding = holdsNext
            return holdsNext
        }
        // Bounded so a failed test cannot keep a pool thread for the rest of the run.
        if holds { _ = release.wait(timeout: .now() + 180) }
    }

    func holdNextRead() { lock.withLock { holdsNext = true } }

    func waitUntilHeld() async throws {
        let deadline = ContinuousClock.now + .seconds(120)
        while !lock.withLock({ holding }) {
            try #require(ContinuousClock.now < deadline, "the read never started")
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    func releaseRead() {
        lock.withLock { holding = false }
        release.signal()
    }
}

@MainActor
@Suite("History refresh", .serialized)
struct HistoryRefreshTests {
    private let store: DictationStore
    private let controller: MuesliController
    private let gate = HistoryReadGate()
    private var state: AppState { controller.appState }

    init() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-history-refresh-\(UUID().uuidString)", isDirectory: true)
        store = DictationStore(databaseURL: directory.appendingPathComponent("muesli.db"))
        try store.migrateIfNeeded()
        controller = MuesliController(
            runtime: RuntimePaths(repoRoot: directory, menuIcon: nil, appIcon: nil, bundlePath: nil),
            dictationStore: store,
            configStore: makeTestConfigStore(supportDirectory: directory)
        )
        controller.history.onReadForTesting = { [gate] in gate.didRead() }
    }

    @discardableResult
    private func dictate(_ index: Int, app: String = "TextEdit") throws -> Int64 {
        let end = Date(timeIntervalSince1970: 1_776_000_000 + Double(index) * 10)
        return try store.insertDictation(text: "Row \(index)", durationSeconds: 1,
            targetAppName: app, targetAppBundleID: "com.example.\(app)",
            startedAt: end.addingTimeInterval(-1), endedAt: end)
    }

    private func insertMeeting(_ title: String) throws -> Int64 {
        let start = Date(timeIntervalSince1970: 1_776_000_000)
        return try store.insertMeeting(title: title, calendarEventID: nil, startTime: start,
            endTime: start.addingTimeInterval(60), rawTranscript: "Transcript", formattedNotes: "Old notes",
            micAudioPath: nil, systemAudioPath: nil)
    }

    private func refresh() async {
        controller.syncAppState()
        await controller.history.task?.value
    }

    private func timelineIDs(_ count: Int) throws -> [String] {
        try store.timelineEntries(limit: count).map(\.id)
    }

    @Test("requests share a read, and requests during a read cause one more")
    func coalescesRequests() async throws {
        try dictate(0)
        controller.syncAppState()
        controller.syncAppState()
        controller.refreshUI()
        await controller.history.task?.value
        #expect(gate.reads == 1)

        gate.holdNextRead()
        controller.syncAppState()
        try await gate.waitUntilHeld()
        for index in 1...4 {
            try dictate(index)
            controller.syncAppState()
        }
        gate.releaseRead()
        await controller.history.task?.value
        #expect(gate.reads == 3)
        #expect(state.dictationRows.count == 5)
    }

    @Test("history and page reads stay off the main thread")
    func readsOffMainThread() async throws {
        for index in 0..<5 { try dictate(index) }
        state.timelinePageSize = 2
        state.dictationPageSize = 2
        controller.syncAppState()
        #expect(state.timelineRows.isEmpty)
        await controller.history.task?.value
        controller.loadMoreTimelineEntries()
        controller.loadMoreDictations()
        #expect(state.timelineRows.count == 2)
        await controller.history.timelinePageTask?.value
        await controller.history.dictationPageTask?.value
        #expect(state.timelineRows.count == 4)
        #expect(state.dictationRows.count == 4)
        #expect(gate.reads == 3)
        #expect(gate.mainThreadReads == 0)
    }

    @Test("rows read before a filter change are never published")
    func dropsStaleFilterResult() async throws {
        try dictate(0, app: "Notes")
        try dictate(1)
        await refresh()
        let revision = state.timelineHistoryRevision

        gate.holdNextRead()
        controller.syncAppState()
        try await gate.waitUntilHeld()
        controller.filterTimeline(application: DictationTargetApplication(name: "Notes", bundleID: "com.example.Notes"))
        #expect(state.timelineScrollAnchor == nil)
        gate.releaseRead()
        await controller.history.task?.value

        // One publication, so the unfiltered result never reached the screen.
        #expect(state.timelineHistoryRevision == revision + 1)
        #expect(state.timelineRows.count == 1)
        #expect(state.timelineScrollAnchor == state.timelineRows.first?.id)
    }

    @Test("a deleted row leaves at once and the page refills")
    func deleteIsImmediate() async throws {
        try dictate(0)
        try dictate(1)
        let newest = try dictate(2)
        state.timelinePageSize = 2
        state.dictationPageSize = 2
        await refresh()

        controller.deleteDictation(id: newest)
        #expect(!state.timelineRows.contains { $0.id == "dictation:\(newest)" })
        #expect(!state.dictationRows.contains { $0.id == newest })
        #expect(state.timelineRows.count == 1)

        await controller.history.task?.value
        #expect(state.timelineRows.map(\.id) == (try timelineIDs(2)))
        #expect(state.dictationRows.count == 2)
    }

    @Test("a new dictation appears when its refresh lands, without emptying the list")
    func insertAppears() async throws {
        try dictate(0)
        await refresh()
        let id = try dictate(1)
        controller.syncAppState()
        #expect(state.dictationRows.count == 1)
        await controller.history.task?.value
        #expect(state.dictationRows.first?.id == id)
        #expect(state.timelineRows.first?.id == "dictation:\(id)")
    }

    @Test("an edit to the open meeting and its lookup are current before the refresh lands")
    func openMeetingEditIsImmediate() async throws {
        let id = try insertMeeting("Planning")
        await refresh()
        controller.showMeetingDocument(id: id)

        controller.updateMeetingNotes(id: id, notes: "New notes")
        #expect(!controller.history.isCurrent)
        #expect(state.selectedMeeting?.formattedNotes == "New notes")
        #expect(controller.meeting(id: id)?.formattedNotes == "New notes")
        await controller.history.task?.value
        #expect(state.selectedMeeting?.formattedNotes == "New notes")

        // Reopening a row the list has not caught up with must not show the old copy.
        controller.showMeetingsHome()
        await controller.history.task?.value
        state.selectedMeetingID = nil
        controller.updateMeetingTitle(id: id, title: "Renamed")
        controller.showMeetingDocument(id: id)
        #expect(state.selectedMeeting?.title == "Renamed")

        controller.deleteMeeting(id: id)
        #expect(state.meetingRows.isEmpty)
        #expect(state.selectedMeeting == nil)
    }

    @Test("a created folder is available before the refresh lands")
    func folderIsImmediate() throws {
        let id = try #require(controller.createFolder(name: "Project"))
        #expect(state.folders.map(\.id) == [id])
        controller.renameFolder(id: id, name: "Client")
        #expect(state.folders.map(\.name) == ["Client"])
        controller.deleteFolder(id: id)
        #expect(state.folders.isEmpty)
    }

    @Test("a refresh landing during a page read leaves no duplicates or gaps")
    func refreshDuringPage() async throws {
        for index in 0..<8 { try dictate(index) }
        state.timelinePageSize = 3
        state.dictationPageSize = 3
        await refresh()

        gate.holdNextRead()
        controller.loadMoreTimelineEntries()
        try await gate.waitUntilHeld()
        controller.loadMoreTimelineEntries()
        try dictate(8)
        controller.syncAppState()
        await controller.history.task?.value
        gate.releaseRead()
        await controller.history.timelinePageTask?.value
        #expect(state.timelineRows.map(\.id) == (try timelineIDs(6)))

        gate.holdNextRead()
        controller.loadMoreDictations()
        try await gate.waitUntilHeld()
        try dictate(9)
        controller.syncAppState()
        await controller.history.task?.value
        gate.releaseRead()
        await controller.history.dictationPageTask?.value
        #expect(state.dictationRows.map(\.id) == (try store.recentDictations(limit: 6).map(\.id)))
    }

    @Test("a page requested while a refresh is pending survives it")
    func pageWaitsForRefresh() async throws {
        for index in 0..<8 { try dictate(index) }
        state.timelinePageSize = 3
        await refresh()
        controller.syncAppState()
        controller.loadMoreTimelineEntries()
        await controller.history.timelinePageTask?.value
        #expect(state.timelineRows.map(\.id) == (try timelineIDs(6)))
    }

    @Test("a page read under an old filter is dropped")
    func filterChangeDuringPage() async throws {
        for index in 0..<8 { try dictate(index, app: index.isMultiple(of: 2) ? "Notes" : "TextEdit") }
        state.timelinePageSize = 3
        await refresh()
        gate.holdNextRead()
        controller.loadMoreTimelineEntries()
        try await gate.waitUntilHeld()
        let notes = DictationTargetApplication(name: "Notes", bundleID: "com.example.Notes")
        controller.filterTimeline(application: notes)
        await controller.history.task?.value
        gate.releaseRead()
        await controller.history.timelinePageTask?.value
        #expect(state.timelineRows.map(\.id)
            == (try store.timelineEntries(limit: 3, targetApplication: notes).map(\.id)))
        #expect(state.hasMoreTimelineEntries)
    }

    @Test("an imported meeting survives a refresh that read before it was saved")
    func importDuringRefresh() async throws {
        gate.holdNextRead()
        controller.syncAppState()
        try await gate.waitUntilHeld()
        let id = try insertMeeting("Imported")
        let item = AudioFileImportBatch.Item(url: URL(fileURLWithPath: "/tmp/call.wav"), number: 1, total: 2)
        let importing = Task { await controller.refreshAfterAudioImport(item) }
        await Task.yield()
        gate.releaseRead()
        await importing.value
        await controller.history.task?.value
        #expect(state.meetingRows.map(\.id) == [id])
    }

    @Test("backend label updates publish runtime state without reading history")
    func backendLabelReadsNoHistory() throws {
        let window = try #require(controller.installRefreshWindowsForTesting(history: true, preferences: false))
        defer { _ = controller.installRefreshWindowsForTesting(history: false, preferences: false) }
        let revision = controller.history.revision
        state.selectedMeetingSummaryBackend = .openAI
        window.updateBackendLabel()
        #expect(controller.history.revision == revision)
        #expect(controller.history.task == nil)
        #expect(state.selectedMeetingSummaryBackend != .openAI)
    }

    @Test("the first window waits for the first rows")
    func firstWindowWaitsForRows() async throws {
        try dictate(0)
        gate.holdNextRead()
        controller.syncAppState()
        var rowsAtPresentation: Int?
        controller.afterFirstHistoryLoad { rowsAtPresentation = controller.appState.timelineRows.count }
        try await gate.waitUntilHeld()
        #expect(rowsAtPresentation == nil)
        gate.releaseRead()
        let deadline = ContinuousClock.now + .seconds(120)
        while rowsAtPresentation == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
        #expect(rowsAtPresentation == 1)
    }

    @Test("launch cleanup deletes leftovers but not files created after it starts")
    func cleanupKeepsNewRecordings() async throws {
        let name = "muesli-cleanup-test-\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let leftovers = (0..<200).map { directory.appendingPathComponent("old-\($0).wav") }
        for file in leftovers { try Data().write(to: file) }

        let cleanup = try #require(controller.cleanupTemporaryDirectory(named: name, logDescription: "test files"))
        let recording = directory.appendingPathComponent("new.wav")
        try Data().write(to: recording)
        await cleanup.value
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["new.wav"])
        #expect(controller.cleanupTemporaryDirectory(named: "missing-\(name)", logDescription: "test files") == nil)
    }
}
