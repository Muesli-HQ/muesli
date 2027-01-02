import Testing
import AppKit
import AVFoundation
import Foundation
import MuesliCore
import SQLite3
import Observation
@testable import MuesliNativeApp

private actor ParticipantSuggestionTransportProbe {
    private var captured: (url: String, body: Data)?
    private(set) var callCount = 0

    func load(_ request: URLRequest) throws -> (Data, URLResponse) {
        callCount += 1
        let url = try #require(request.url)
        captured = (url.absoluteString, try #require(request.httpBody))
        let result = #"[{"name":"Maya","source":"transcript","excerpt":"Maya joined the meeting"}]"#
        let data = try JSONSerialization.data(withJSONObject: ["content": [["type": "text", "text": result]]])
        return (data, try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
    }

    func snapshot() -> (url: String, body: Data)? { captured }
}

@MainActor
private final class HistoryRefreshPublicationCounter {
    private(set) var count = 0

    func observe(_ state: AppState) {
        withObservationTracking {
            _ = state.dictationStats
        } onChange: { [weak self, weak state] in
            MainActor.assumeIsolated {
                guard let self, let state else { return }
                self.count += 1
                self.observe(state)
            }
        }
    }
}

private enum OpenRouterDisconnectTestError: Error {
    case expected
}

private final class DisconnectHostedDictationSessionSpy: HostedDictationSession {
    let acceptsLiveAudio = false
    private(set) var cancelCount = 0
    private(set) var finishCount = 0

    func append(_: [Float]) {}

    func finish(recordedWAVURL _: URL) async throws -> HostedDictationResult {
        finishCount += 1
        return HostedDictationResult(text: "unexpected", backend: "test")
    }

    func cancel() {
        cancelCount += 1
    }
}

private actor OpenRouterCatalogVisibilityProbe {
    private(set) var requestCount = 0

    func recordRequest() {
        requestCount += 1
    }

    func waitForRequest() async {
        for _ in 0..<100 where requestCount == 0 {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}

private actor OpenRouterCatalogRaceProbe {
    private struct PendingResponse {
        let url: URL
        let continuation: CheckedContinuation<(Data, URLResponse), Never>
    }

    private var nextRequestID = 0
    private var pendingResponses: [Int: PendingResponse] = [:]
    private var returnedRequestIDs = Set<Int>()

    func load(_ request: URLRequest) async -> (id: Int, data: Data, response: URLResponse) {
        nextRequestID += 1
        let requestID = nextRequestID
        let result = await withCheckedContinuation { continuation in
            pendingResponses[requestID] = PendingResponse(
                url: request.url!,
                continuation: continuation
            )
        }
        returnedRequestIDs.insert(requestID)
        return (requestID, result.0, result.1)
    }

    func waitForRequestCount(_ count: Int) async {
        for _ in 0..<100 where nextRequestID < count {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    func waitForReturn(_ requestID: Int) async {
        for _ in 0..<100 where !returnedRequestIDs.contains(requestID) {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    func complete(_ requestID: Int, modelID: String, name: String) {
        guard let pending = pendingResponses.removeValue(forKey: requestID) else { return }
        let data = Data("""
        {"data":[
          {"id":"\(modelID)","name":"\(name)","pricing":{},"architecture":{"output_modalities":["transcription"]}}
        ]}
        """.utf8)
        let response = HTTPURLResponse(
            url: pending.url,
            statusCode: 200,
            httpVersion: nil,
            headerFields: nil
        )!
        pending.continuation.resume(returning: (data, response))
    }
}

@MainActor
@Suite("Meetings navigation")
struct MeetingsNavigationTests {
    @Test("Participant suggestion action discloses and sends bounded meeting text to the configured provider")
    func participantSuggestionsSendOnlyBoundedMeetingText() async throws {
        let store = try makeStore()
        let support = makeSupportDirectory()
        defer { try? FileManager.default.removeItem(at: support) }
        let controller = makeController(dictationStore: store, configStore: makeTestConfigStore(supportDirectory: support))
        controller.updateConfig { $0.meetingSummaryBackend = MeetingSummaryBackendOption.anthropic.backend }
        let transcript = "Maya joined the meeting. " + String(repeating: "t", count: 40_001) + "TRANSCRIPT_TAIL"
        let notes = "Synthetic notes. " + String(repeating: "n", count: 20_001) + "NOTES_TAIL"
        let id = try store.insertMeeting(title: "Private synthetic title", calendarEventID: nil,
            startTime: Date(), endTime: Date(), rawTranscript: transcript, formattedNotes: "Private formatted notes",
            micAudioPath: nil, systemAudioPath: nil)
        try store.updateMeetingManualNotes(id: id, manualNotes: notes)
        let probe = ParticipantSuggestionTransportProbe()
        var generator = MeetingTextGenerationClient()
        generator.credentialResolver = { _ in "synthetic-test-key" }
        generator.load = { request in try await probe.load(request) }
        let truncated = try await controller.findParticipantSuggestions(meetingID: id, generator: generator)
        let captured = try #require(await probe.snapshot())
        let envelope = try #require(JSONSerialization.jsonObject(with: captured.body) as? [String: Any])
        let messages = try #require(envelope["messages"] as? [[String: String]])
        let user = try #require(messages.first?["content"])
        let payload = try #require(JSONSerialization.jsonObject(with: Data(user.utf8)) as? [String: String])
        #expect(await probe.callCount == 1)
        #expect(captured.url == "https://api.anthropic.com/v1/messages")
        #expect(payload.count == 2)
        #expect(payload["transcript"] == String(transcript.prefix(40_000)))
        #expect(payload["notes"] == String(notes.prefix(20_000)))
        #expect(!user.contains("Private synthetic title"))
        #expect(!user.contains("Private formatted notes"))
        #expect(truncated)
        #expect(ParticipantSuggestionPrivacy.disclosure.contains("provider"))
        #expect(try store.participantSuggestions(meetingID: id).map(\.name) == ["Maya"])
        #expect(try store.listMeetingParticipants(meetingID: id).isEmpty)
    }
    @Test func timelinePaginationKeepsRowsButChangedSearchInvalidatesThem() {
        let completed = TimelineSearchRequest(scope: "release|revision1", limit: 50)
        #expect(completed.canDisplay(completed))
        #expect(TimelineSearchRequest(scope: completed.scope, limit: 100).canDisplay(completed))
        #expect(!TimelineSearchRequest(scope: "different query|revision1", limit: 100).canDisplay(completed))
        #expect(!TimelineSearchRequest(scope: "release|revision2", limit: 100).canDisplay(completed))
        #expect(!TimelineSearchRequest(scope: completed.scope, limit: 25).canDisplay(completed))
        #expect(!completed.canDisplay(nil))
    }


    @Test("a final audio save after cancellation refreshes meetings and timeline without taking over the UI")
    func cancelledAudioImportFinishesSaving() async throws {
        let store = try makeStore()
        let controller = makeController(dictationStore: store)
        let state = controller.appState
        controller.syncAppState()
        await controller.history.task?.value
        let revision = state.timelineHistoryRevision
        let item = AudioFileImportBatch.Item(url: URL(fileURLWithPath: "/tmp/call.wav"), number: 1, total: 1)

        let savedID = try await Task { @MainActor in
            // Cancel already refreshed the list, but the recording copy was still running.
            withUnsafeCurrentTask { $0?.cancel() }
            state.meetingStartStatus = "Newer progress"
            let id = try insertMeeting(in: store, title: "Late save", savedRecordingPath: nil)
            await controller.refreshAfterAudioImport(item)
            return id
        }.value

        #expect(state.meetingRows.map(\.id) == [savedID])
        #expect(state.totalMeetingCount == 1)
        #expect(state.timelineRows.map(\.id) == ["meeting:\(savedID)"])
        #expect(state.timelineHistoryRevision == revision + 1)
        #expect(state.meetingStartStatus == "Newer progress")
        #expect(state.selectedMeetingID == nil)

        // Respect active Timeline origin filter on cancelled late saves.
        state.timelineOriginFilter = .fromIPhone
        await Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            await controller.refreshAfterAudioImport(item)
        }.value
        #expect(state.timelineRows.isEmpty)
    }

    @Test("between audio files only the current meeting list and folder counts refresh")
    func intermediateAudioImportRefresh() async throws {
        let store = try makeStore()
        let folder = try store.createFolder(name: "Project")
        let child = try store.createFolder(name: "Calls", parentID: folder)
        let controller = makeController(dictationStore: store)
        controller.showMeetingsHome(folderID: folder)
        await controller.history.task?.value
        let state = controller.appState
        let revision = state.timelineHistoryRevision
        let id = try insertMeeting(in: store, title: "Project call", savedRecordingPath: nil)
        try store.moveMeeting(id: id, toFolder: child)
        try insertMeeting(in: store, title: "Outside project", savedRecordingPath: nil)
        let item = AudioFileImportBatch.Item(url: URL(fileURLWithPath: "/tmp/call.wav"), number: 1, total: 2)
        await controller.refreshAfterAudioImport(item)

        #expect(state.meetingRows.map(\.id) == [id])
        #expect(state.totalMeetingCount == 2)
        #expect(state.meetingCountsByFolder[folder] == 1)
        #expect(state.directMeetingCountsByFolder[child] == 1)
        #expect(state.timelineHistoryRevision == revision)

        state.meetingOriginFilter = .fromIPhone
        await controller.refreshAfterAudioImport(item)
        #expect(state.meetingRows.isEmpty)
        #expect(state.totalMeetingCount == 0)
        #expect(state.meetingCountsByFolder[folder] == 0)
    }

    @Test("UI refresh publishes history once regardless of windows", arguments: [false, true], [false, true])
    func refreshUIPublishesHistoryOnce(hasHistoryWindow: Bool, hasPreferencesWindow: Bool) async throws {
        let directory = makeSupportDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DictationStore(databaseURL: directory.appendingPathComponent("muesli.db"))
        try store.migrateIfNeeded()
        let configStore = makeTestConfigStore(supportDirectory: directory)
        var config = AppConfig()
        config.showFloatingIndicator = false
        configStore.save(config)
        let controller = makeController(dictationStore: store, configStore: configStore)
        let history = controller.installRefreshWindowsForTesting(
            history: hasHistoryWindow, preferences: hasPreferencesWindow
        )
        defer { _ = controller.installRefreshWindowsForTesting(history: false, preferences: false) }
        let counter = HistoryRefreshPublicationCounter()
        counter.observe(controller.appState)

        for expectedCount in 1...2 {
            let id = try store.insertDictation(
                text: "Fresh history", durationSeconds: 1,
                startedAt: Date(), endedAt: Date()
            )
            controller.refreshUI()
            await controller.history.task?.value
            await controller.historyStatsTask?.value
            #expect(counter.count == expectedCount)
            #expect(controller.appState.dictationRows.contains { $0.id == id })
            #expect(controller.appState.dictationStats.totalSessions == expectedCount)
        }

        // Standalone reload callers must still refresh history themselves.
        if let history {
            history.reload()
            await controller.history.task?.value
            await controller.historyStatsTask?.value
            #expect(counter.count == 3)
        }
    }

    private func makeController(
        dictationStore: DictationStore? = nil,
        configStore: ConfigStore? = nil
    ) -> MuesliController {
        MuesliController(
            runtime: RuntimePaths(
                repoRoot: FileManager.default.temporaryDirectory,
                menuIcon: nil,
                appIcon: nil,
                bundlePath: nil
            ),
            dictationStore: dictationStore,
            configStore: configStore ?? makeTestConfigStore(supportDirectory: makeSupportDirectory())
        )
    }

    private func makeStore() throws -> DictationStore {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-nav-test-\(UUID().uuidString).db")
        let store = DictationStore(databaseURL: url)
        try store.migrateIfNeeded()
        return store
    }

    private func makeSupportDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-nav-support-\(UUID().uuidString)", isDirectory: true)
    }

    @discardableResult
    private func insertMeeting(
        in store: DictationStore,
        title: String,
        savedRecordingPath: String?
    ) throws -> Int64 {
        let now = Date()
        return try store.insertMeeting(
            title: title,
            calendarEventID: nil,
            startTime: now,
            endTime: now.addingTimeInterval(60),
            rawTranscript: "Transcript",
            formattedNotes: "## Notes",
            micAudioPath: nil,
            systemAudioPath: nil,
            savedRecordingPath: savedRecordingPath
        )
    }

    @Test("recording template changes persist without summarizing or changing the default",
          arguments: [false, true])
    func recordingTemplateSelection(paused: Bool) throws {
        let store = try makeStore()
        let id = try insertMeeting(in: store, title: "Planning", savedRecordingPath: nil)
        let controller = makeController(dictationStore: store)
        try store.updateMeetingStatus(id: id, status: .recording)
        controller.updateConfig {
            $0.defaultMeetingTemplateID = "one-to-one"
            $0.customMeetingTemplates = [CustomMeetingTemplate(
                id: "custom-test", name: "Interview", prompt: "Interview notes", icon: "doc.text"
            )]
        }
        // Pausing leaves the meeting's status as recording, so the choice remains editable.
        controller.appState.isMeetingRecordingPaused = paused
        try controller.selectRecordingTemplate(id: "custom-test", meetingID: id)
        let selected = try #require(try store.meeting(id: id))
        #expect(selected.selectedTemplateID == "custom-test")
        #expect(selected.selectedTemplatePrompt == "Interview notes")
        #expect(selected.title == "Planning")
        #expect(selected.formattedNotes == "## Notes")
        #expect(selected.rawTranscript == "Transcript")
        #expect(selected.status == .recording)
        #expect(controller.config.defaultMeetingTemplateID == "one-to-one")
        // Explicit Auto must not resolve back to the configured default.
        try controller.selectRecordingTemplate(id: MeetingTemplates.autoID, meetingID: id)
        let automatic = try #require(try store.meeting(id: id))
        #expect(controller.meetingTemplateSnapshot(for: automatic).id == MeetingTemplates.autoID)
        try controller.selectRecordingTemplate(id: "one-to-one", meetingID: id)
        #expect(try store.meeting(id: id)?.selectedTemplateID == "one-to-one")
    }

    @Test("Stop freezes the template and rejects late selections")
    func recordingTemplateLocksAtStop() throws {
        let store = try makeStore()
        let id = try insertMeeting(in: store, title: "Meeting", savedRecordingPath: nil)
        let controller = makeController(dictationStore: store)
        try store.updateMeetingStatus(id: id, status: .recording)
        controller.updateConfig {
            $0.customMeetingTemplates = [CustomMeetingTemplate(
                id: "custom-test", name: "Interview", prompt: "Original prompt", icon: "doc.text"
            )]
        }
        try controller.selectRecordingTemplate(id: "custom-test", meetingID: id)
        let frozen = try #require(controller.lockMeetingTemplateForProcessing(id: id))
        #expect(try store.meeting(id: id)?.status == .processing)
        #expect(throws: MeetingTemplateSelectionError.self) {
            try controller.selectRecordingTemplate(id: "one-to-one", meetingID: id)
        }
        controller.deleteCustomMeetingTemplate(id: "custom-test")
        #expect(frozen.id == "custom-test")
        #expect(frozen.prompt == "Original prompt")
        let persisted = try #require(try store.meeting(id: id))
        #expect(controller.meetingTemplateSnapshot(for: persisted).prompt == frozen.prompt)
        for status in [MeetingStatus.completed, .failed, .noteOnly] {
            try store.updateMeetingStatus(id: id, status: status)
            #expect(throws: MeetingTemplateSelectionError.self) {
                try controller.selectRecordingTemplate(id: MeetingTemplates.autoID, meetingID: id)
            }
        }
    }

    @Test("Stop retains the last saved template when the database read fails", arguments: [false, true])
    func recordingTemplateReadFailure(explicitAuto: Bool) throws {
        let store = try makeStore()
        let id = try insertMeeting(in: store, title: "Meeting", savedRecordingPath: nil)
        let controller = makeController(dictationStore: store)
        try store.updateMeetingStatus(id: id, status: .recording)
        controller.updateConfig {
            $0.customMeetingTemplates = [CustomMeetingTemplate(
                id: "custom-test", name: "Interview", prompt: "Original prompt", icon: "doc.text"
            )]
        }
        let selectedID = explicitAuto ? MeetingTemplates.autoID : "custom-test"
        try controller.selectRecordingTemplate(id: selectedID, meetingID: id)
        // A rejected choice must not replace the last successfully saved selection.
        #expect(throws: MeetingTemplateSelectionError.self) {
            try controller.selectRecordingTemplate(id: "deleted-template", meetingID: id)
        }
        var db: OpaquePointer?
        #expect(sqlite3_open(store.resolvedDatabaseURL.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        #expect(sqlite3_exec(db, "ALTER TABLE meetings RENAME TO unavailable_meetings", nil, nil, nil) == SQLITE_OK)
        defer { sqlite3_exec(db, "ALTER TABLE unavailable_meetings RENAME TO meetings", nil, nil, nil) }
        #expect(throws: (any Error).self) { _ = try store.meeting(id: id) }
        // A different capture must never inherit this meeting's choice.
        #expect(controller.lockMeetingTemplateForProcessing(id: id + 1) == nil)
        let frozen = try #require(controller.lockMeetingTemplateForProcessing(id: id))
        #expect(frozen.id == selectedID)
        if !explicitAuto { #expect(frozen.prompt == "Original prompt") }
        // The fallback is consumed at Stop, not retained indefinitely.
        #expect(controller.lockMeetingTemplateForProcessing(id: id) == nil)
    }

    @Test("a deleted template cannot silently replace a recording's selection")
    func recordingTemplateRejectsMissingChoice() throws {
        let store = try makeStore()
        let id = try insertMeeting(in: store, title: "Meeting", savedRecordingPath: nil)
        let controller = makeController(dictationStore: store)
        try store.updateMeetingStatus(id: id, status: .recording)
        try controller.selectRecordingTemplate(id: "one-to-one", meetingID: id)
        #expect(throws: MeetingTemplateSelectionError.self) {
            try controller.selectRecordingTemplate(id: "deleted-template", meetingID: id)
        }
        #expect(try store.meeting(id: id)?.selectedTemplateID == "one-to-one")
    }

    @Test("re-summarize rejects unconfigured Anthropic without changing saved notes")
    func resummarizeWithoutAnthropicKeyPreservesNotes() throws {
        guard MeetingSummaryClient.resolvedAnthropicAPIKey(config: AppConfig()).isEmpty else { return }
        let store = try makeStore()
        let meetingID = try insertMeeting(in: store, title: "Customer review", savedRecordingPath: nil)
        let storedMeeting = try store.meeting(id: meetingID)
        let meeting = try #require(storedMeeting)
        let controller = makeController(dictationStore: store)
        controller.updateConfig {
            $0.meetingSummaryBackend = MeetingSummaryBackendOption.anthropic.backend
            $0.anthropicAPIKey = ""
        }

        #expect(!controller.canUseSummaryProvider(.anthropic))
        var outcome: Result<Void, Error>?
        controller.resummarize(meeting: meeting) { outcome = $0 }
        guard case .failure(let error)? = outcome else {
            Issue.record("Expected re-summarization to reject the missing key")
            return
        }
        guard case .notConfigured(let backend) = error as? MeetingSummaryError else {
            Issue.record("Unexpected error: \(error)")
            return
        }
        #expect(backend == "Anthropic")
        let savedNotes = try store.meeting(id: meetingID)?.formattedNotes
        #expect(savedNotes == "## Notes")
    }

    @Test("Claude Code re-summarization reports the backend failure and preserves saved notes")
    func claudeCodeResummaryFailurePreservesError() async throws {
        let directory = makeSupportDirectory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appendingPathComponent("claude")
        try #"""
        #!/bin/sh
        printf '%s' '{"type":"result","subtype":"error_during_execution","is_error":true,"errors":["Authentication expired"]}'
        """#.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let store = try makeStore()
        let meetingID = try insertMeeting(in: store, title: "Customer review", savedRecordingPath: nil)
        let storedMeeting = try store.meeting(id: meetingID)
        let meeting = try #require(storedMeeting)
        let controller = makeController(dictationStore: store)
        controller.updateConfig {
            $0.meetingSummaryBackend = MeetingSummaryBackendOption.claudeCode.backend
            $0.claudeCodeExecutablePath = executable.path
        }

        let outcome: Result<Void, Error> = await withCheckedContinuation { continuation in
            controller.resummarize(meeting: meeting) { continuation.resume(returning: $0) }
        }
        guard case .failure(let error) = outcome else {
            Issue.record("Expected the CLI error to propagate")
            return
        }
        #expect(error is ClaudeCodeSummaryError)
        #expect(!(error is MeetingSummaryPersistenceError))
        #expect(error.localizedDescription.contains("Authentication expired"))
        #expect(error.localizedDescription.contains("CLAUDE_CODE_5"))
        #expect(try store.meeting(id: meetingID)?.formattedNotes == "## Notes")
    }

    @Test("a running re-summarize is marked app-wide until it ends, so the Summary chip survives navigation")
    func runningResummaryIsMarkedUntilItEnds() async throws {
        let directory = makeSupportDirectory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appendingPathComponent("claude")
        try #"""
        #!/bin/sh
        sleep 0.4
        printf '%s' '{"type":"result","subtype":"error_during_execution","is_error":true,"errors":["Authentication expired"]}'
        """#.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let store = try makeStore()
        let meetingID = try insertMeeting(in: store, title: "Customer review", savedRecordingPath: nil)
        let meeting = try #require(try store.meeting(id: meetingID))
        let controller = makeController(dictationStore: store)
        controller.updateConfig {
            $0.meetingSummaryBackend = MeetingSummaryBackendOption.claudeCode.backend
            $0.claudeCodeExecutablePath = executable.path
        }

        var markedWhileRunning = false
        _ = await withCheckedContinuation { continuation in
            controller.resummarize(meeting: meeting) { continuation.resume(returning: $0) }
            markedWhileRunning = controller.appState.summarizingMeetingIDs.contains(meetingID)
        }
        #expect(markedWhileRunning)
        #expect(!controller.appState.summarizingMeetingIDs.contains(meetingID))
    }

    @Test("a second re-summarize of a meeting already summarizing is rejected and leaves the first run's mark")
    func overlappingResummaryIsRejected() async throws {
        let directory = makeSupportDirectory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appendingPathComponent("claude")
        try #"""
        #!/bin/sh
        sleep 0.4
        printf '%s' '{"type":"result","subtype":"error_during_execution","is_error":true,"errors":["Authentication expired"]}'
        """#.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let store = try makeStore()
        let meetingID = try insertMeeting(in: store, title: "Customer review", savedRecordingPath: nil)
        let meeting = try #require(try store.meeting(id: meetingID))
        let controller = makeController(dictationStore: store)
        controller.updateConfig {
            $0.meetingSummaryBackend = MeetingSummaryBackendOption.claudeCode.backend
            $0.claudeCodeExecutablePath = executable.path
        }

        var secondResult: Result<Void, Error>?
        var markedAfterRejection = false
        _ = await withCheckedContinuation { continuation in
            controller.resummarize(meeting: meeting) { continuation.resume(returning: $0) }
            controller.resummarize(meeting: meeting) { secondResult = $0 }
            markedAfterRejection = controller.appState.summarizingMeetingIDs.contains(meetingID)
        }
        guard case .failure(let error) = secondResult else {
            Issue.record("expected the overlapping run to be rejected")
            return
        }
        #expect(error is MeetingResummaryError)
        #expect(markedAfterRejection)
        #expect(!controller.appState.summarizingMeetingIDs.contains(meetingID))
    }

    @Test("app state defaults meetings to browser mode")
    func meetingsDefaultToBrowser() {
        let appState = AppState()

        #expect(appState.selectedTab == .timeline)
        #expect(appState.meetingsNavigationState == .browser)
        #expect(appState.selectedMeeting == nil)
    }

    @Test("foreground meeting starts open and present notes")
    func foregroundMeetingStartPresentation() {
        let presentation = MeetingStartPresentation.foregroundNotes

        #expect(presentation.opensMeetingDocument)
        #expect(presentation.presentsHistoryWindow)
    }

    @Test("background meeting starts only transition the recording pill")
    func backgroundMeetingStartPresentation() {
        let presentation = MeetingStartPresentation.backgroundPill

        #expect(!presentation.opensMeetingDocument)
        #expect(!presentation.presentsHistoryWindow)
    }

    @Test("each dashboard statistic opens insights with its originating section")
    func dashboardStatisticsOpenInsights() {
        let controller = makeController()

        for section in InsightsSection.allCases {
            controller.openInsights(section: section)
            #expect(controller.appState.selectedTab == .insights)
            #expect(controller.appState.insightsInitialSection == section)
        }
    }

    @Test("closing insights returns to the originating history view")
    func closingInsightsReturnsToOrigin() {
        let controller = makeController()
        controller.openInsights(section: .meetings)
        #expect(controller.appState.insightsBackLabel == "Back to Timeline")

        controller.closeInsights()

        #expect(controller.appState.selectedTab == .timeline)
        #expect(controller.appState.insightsInitialSection == .meetings)

        controller.appState.selectedTab = .dictations
        controller.openInsights(section: .words)
        #expect(controller.appState.insightsBackLabel == "Back to Dictations")
        controller.closeInsights()
        #expect(controller.appState.selectedTab == .dictations)
    }

    @Test("discard confirmation maps checkbox selections to meeting discard resolutions")
    func discardConfirmationResolutionMapping() {
        #expect(
            MuesliController.discardResolution(
                for: .alertFirstButtonReturn,
                deleteManualNotes: nil
            ) == .discardRecording
        )
        #expect(
            MuesliController.discardResolution(
                for: .alertFirstButtonReturn,
                deleteManualNotes: false
            ) == .keepManualNotes
        )
        #expect(
            MuesliController.discardResolution(
                for: .alertFirstButtonReturn,
                deleteManualNotes: true
            ) == .deleteDraft
        )
        #expect(
            MuesliController.discardResolution(
                for: .alertSecondButtonReturn,
                deleteManualNotes: false
            ) == nil
        )
    }

    @Test("selectedMeeting resolves the selected row only")
    func selectedMeetingUsesExplicitSelection() {
        let appState = AppState()
        let first = makeMeeting(id: 101, title: "First")
        let second = makeMeeting(id: 202, title: "Second")
        appState.meetingRows = [first, second]

        #expect(appState.selectedMeeting == nil)

        appState.selectedMeetingID = 202
        #expect(appState.selectedMeeting?.id == 202)
        #expect(appState.selectedMeeting?.title == "Second")
    }

    @Test("selectedMeeting falls back to the stored document record outside the browser slice")
    func selectedMeetingUsesStoredRecordWhenNotInRows() {
        let appState = AppState()
        let visible = makeMeeting(id: 101, title: "Visible")
        let selected = makeMeeting(id: 202, title: "Selected Outside Slice")
        appState.meetingRows = [visible]
        appState.selectedMeetingID = 202
        appState.selectedMeetingRecord = selected

        #expect(appState.selectedMeeting?.id == 202)
        #expect(appState.selectedMeeting?.title == "Selected Outside Slice")
    }

    @Test("showMeetingDocument enters meetings document route and records selection")
    func showMeetingDocumentRoutesToDocument() {
        let controller = makeController()

        controller.appState.selectedTab = .dictations
        controller.appState.selectedFolderID = 55

        controller.showMeetingDocument(id: 202)

        #expect(controller.appState.selectedTab == .meetings)
        #expect(controller.appState.selectedMeetingID == 202)
        #expect(controller.appState.meetingsNavigationState == .document(202))
        #expect(controller.appState.selectedFolderID == 55)
    }

    @Test("timeline meeting route preserves timeline filters and scroll anchor")
    func timelineMeetingRoutePreservesTimelineState() throws {
        let store = try makeStore()
        let meetingID = try insertMeeting(in: store, title: "Timeline meeting", savedRecordingPath: nil)
        let controller = makeController(dictationStore: store)
        controller.appState.hasMobileOriginHistory = true
        controller.appState.timelineOriginFilter = .fromIPhone
        controller.appState.timelineDateFilter = .lastWeek
        controller.appState.timelineFromDate = "2026-08-09T00:00:00Z"
        let notes = DictationTargetApplication(name: "Notes", bundleID: "com.apple.Notes")
        controller.appState.timelineApplicationFilter = notes
        controller.appState.timelineScrollAnchor = "dictation:77"

        controller.showTimelineMeetingDocument(id: meetingID)

        #expect(controller.appState.selectedTab == .timeline)
        #expect(controller.appState.meetingDetailReturnDestination == .timeline)
        #expect(controller.appState.meetingsNavigationState == .document(meetingID))
        #expect(controller.appState.timelineOriginFilter == .fromIPhone)
        #expect(controller.appState.timelineDateFilter == .lastWeek)
        #expect(controller.appState.timelineFromDate == "2026-08-09T00:00:00Z")
        #expect(controller.appState.timelineApplicationFilter == notes)
        #expect(controller.appState.timelineScrollAnchor == "dictation:77")

        controller.showTimelineHome()
        #expect(controller.appState.meetingsNavigationState == .browser)
        #expect(controller.appState.selectedMeetingID == nil)
        #expect(controller.appState.timelineOriginFilter == .fromIPhone)
        #expect(controller.appState.timelineDateFilter == .lastWeek)
        #expect(controller.appState.timelineApplicationFilter == notes)
        #expect(controller.appState.timelineScrollAnchor == "dictation:77")
    }

    @Test("timeline search invalidates after deleting a match outside the visible page")
    func timelineSearchInvalidatesHiddenDeletion() async throws {
        let store = try makeStore()
        let base = Date(timeIntervalSince1970: 1_776_000_000)
        let oldID = try store.insertDictation(text: "older needle", durationSeconds: 1,
            startedAt: base, endedAt: base.addingTimeInterval(1))
        _ = try store.insertDictation(text: "newest unrelated", durationSeconds: 1,
            startedAt: base.addingTimeInterval(2), endedAt: base.addingTimeInterval(3))
        let controller = makeController(dictationStore: store)
        controller.appState.timelinePageSize = 1
        controller.syncAppState()
        await controller.history.task?.value
        let firstID = controller.appState.timelineRows.first?.id
        let revision = controller.appState.timelineHistoryRevision
        #expect(try await controller.searchTimeline(text: "needle", activity: "All activity", limit: 50).count == 1)
        controller.deleteDictation(id: oldID)
        await controller.history.task?.value
        #expect(controller.appState.timelineRows.first?.id == firstID)
        #expect(controller.appState.timelineHistoryRevision != revision)
        #expect(try await controller.searchTimeline(text: "needle", activity: "All activity", limit: 50).isEmpty)
    }

    @Test("timeline pagination and filter changes reset to the newest composite anchor")
    func timelinePaginationAndFilterReset() async throws {
        let store = try makeStore()
        let base = Date(timeIntervalSince1970: 1_776_000_000)
        let notes = DictationTargetApplication(name: "Notes", bundleID: "com.apple.Notes")
        for index in 0..<3 {
            let endedAt = base.addingTimeInterval(Double(index))
            _ = try store.insertDictation(
                text: "Row \(index)",
                durationSeconds: 1,
                targetAppName: index == 0 ? notes.name : "TextEdit",
                targetAppBundleID: index == 0 ? notes.bundleID : "com.apple.TextEdit",
                startedAt: endedAt.addingTimeInterval(-1),
                endedAt: endedAt
            )
        }
        let controller = makeController(dictationStore: store)
        controller.appState.timelinePageSize = 2
        controller.syncAppState()
        await controller.history.task?.value

        #expect(controller.appState.timelineRows.count == 2)
        #expect(controller.appState.hasMoreTimelineEntries)
        controller.loadMoreTimelineEntries()
        await controller.history.timelinePageTask?.value
        #expect(controller.appState.timelineRows.count == 3)
        #expect(!controller.appState.hasMoreTimelineEntries)

        controller.appState.timelineScrollAnchor = controller.appState.timelineRows.last?.id
        controller.appState.hasMobileOriginHistory = true
        controller.filterTimeline(origin: .thisMac)
        await controller.history.task?.value
        #expect(controller.appState.timelineRows.count == 2)
        #expect(controller.appState.timelineScrollAnchor == controller.appState.timelineRows.first?.id)

        controller.filterTimeline(dateFilter: .last2Days)
        await controller.history.task?.value
        #expect(controller.appState.timelineDateFilter == .last2Days)
        #expect(controller.appState.timelineScrollAnchor == controller.appState.timelineRows.first?.id)

        controller.filterTimeline(dateFilter: .all)
        controller.filterTimeline(application: notes)
        await controller.history.task?.value
        #expect(controller.appState.timelineApplicationFilter == notes)
        #expect(controller.appState.timelineRows.count == 1)
        #expect(controller.appState.timelineScrollAnchor == controller.appState.timelineRows.first?.id)

        controller.filterDictations(application: notes)
        await controller.history.task?.value
        await controller.historyStatsTask?.value
        #expect(controller.appState.dictationApplicationFilter == notes)
        #expect(controller.appState.dictationRows.count == 1)
        #expect(controller.appState.filteredDictationStats.totalSessions == 1)
    }

    @Test("showMeetingsHome returns to browser and preserves prior meeting selection")
    func showMeetingsHomeReturnsToBrowser() {
        let controller = makeController()

        controller.appState.selectedMeetingID = 303
        controller.appState.meetingsNavigationState = .document(303)

        controller.showMeetingsHome(folderID: 99)

        #expect(controller.appState.selectedTab == .meetings)
        #expect(controller.appState.selectedFolderID == 99)
        #expect(controller.appState.meetingsNavigationState == .browser)
        #expect(controller.appState.selectedMeetingID == 303)
    }

    @Test("showMeetingsHome with nil folder resets browser to all meetings")
    func showMeetingsHomeResetsFolderFilter() {
        let controller = makeController()

        controller.appState.selectedFolderID = 11
        controller.appState.meetingsNavigationState = .document(404)

        controller.showMeetingsHome(folderID: nil)

        #expect(controller.appState.selectedFolderID == nil)
        #expect(controller.appState.meetingsNavigationState == .browser)
    }

    @Test("deleteMeeting clears selected detail state and removes saved recording")
    func deleteMeetingClearsSelection() throws {
        let store = try makeStore()
        let savedRecordingURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("meeting-recording-\(UUID().uuidString).wav")
        try Data("test".utf8).write(to: savedRecordingURL)

        let now = Date()
        try store.insertMeeting(
            title: "Delete Target",
            calendarEventID: nil,
            startTime: now,
            endTime: now.addingTimeInterval(60),
            rawTranscript: "Transcript",
            formattedNotes: "## Notes",
            micAudioPath: nil,
            systemAudioPath: nil,
            savedRecordingPath: savedRecordingURL.path
        )

        let controller = makeController(dictationStore: store)
        let meetingID = try store.recentMeetings(limit: 1).first!.id
        controller.appState.selectedMeetingID = meetingID
        controller.appState.selectedMeetingRecord = try store.meeting(id: meetingID)
        controller.appState.meetingsNavigationState = .document(meetingID)

        controller.deleteMeeting(id: meetingID)

        #expect(try store.meeting(id: meetingID) == nil)
        #expect(controller.appState.selectedMeetingID == nil)
        #expect(controller.appState.selectedMeetingRecord == nil)
        #expect(controller.appState.meetingsNavigationState == .browser)
        #expect(FileManager.default.fileExists(atPath: savedRecordingURL.path) == false)
    }

    @Test("deleteMeeting removes saved recording waveform cache")
    func deleteMeetingRemovesSavedRecordingWaveformCache() throws {
        let store = try makeStore()
        let supportDirectory = makeSupportDirectory()
        defer { try? FileManager.default.removeItem(at: supportDirectory) }
        let configStore = makeTestConfigStore(supportDirectory: supportDirectory)
        let recordingsDirectory = supportDirectory.appendingPathComponent("meeting-recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: recordingsDirectory, withIntermediateDirectories: true)
        let savedRecordingURL = recordingsDirectory.appendingPathComponent("meeting.m4a")
        try Data("recording".utf8).write(to: savedRecordingURL)
        let cacheURL = try RecordingWaveformCacheFiles.cacheURL(
            for: savedRecordingURL,
            supportDirectory: supportDirectory
        )
        try Data("cache".utf8).write(to: cacheURL)
        let meetingID = try insertMeeting(
            in: store,
            title: "Delete Cache Target",
            savedRecordingPath: savedRecordingURL.path
        )
        let controller = makeController(dictationStore: store, configStore: configStore)

        controller.deleteMeeting(id: meetingID)

        #expect(try store.meeting(id: meetingID) == nil)
        #expect(FileManager.default.fileExists(atPath: savedRecordingURL.path) == false)
        #expect(FileManager.default.fileExists(atPath: cacheURL.path) == false)
    }

    @Test("deleteMeeting removes saved recording when waveform cache removal fails")
    func deleteMeetingRemovesSavedRecordingWhenWaveformCacheRemovalFails() throws {
        let store = try makeStore()
        let supportDirectory = makeSupportDirectory()
        defer { try? FileManager.default.removeItem(at: supportDirectory) }
        let configStore = makeTestConfigStore(supportDirectory: supportDirectory)
        let recordingsDirectory = supportDirectory.appendingPathComponent("meeting-recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: recordingsDirectory, withIntermediateDirectories: true)
        let savedRecordingURL = recordingsDirectory.appendingPathComponent("meeting.wav")
        try Data("recording".utf8).write(to: savedRecordingURL)
        let cacheURL = try RecordingWaveformCacheFiles.cacheURL(
            for: savedRecordingURL,
            supportDirectory: supportDirectory
        )
        try Data("cache".utf8).write(to: cacheURL)
        let cacheDirectory = cacheURL.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: cacheDirectory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cacheDirectory.path) }
        let meetingID = try insertMeeting(
            in: store,
            title: "Delete Cache Failure Target",
            savedRecordingPath: savedRecordingURL.path
        )
        let controller = makeController(dictationStore: store, configStore: configStore)

        controller.deleteMeeting(id: meetingID)

        #expect(try store.meeting(id: meetingID) == nil)
        #expect(FileManager.default.fileExists(atPath: savedRecordingURL.path) == false)
        #expect(FileManager.default.fileExists(atPath: cacheURL.path))
    }

    @Test("clearMeetingHistory removes saved recordings and waveform cache")
    func clearMeetingHistoryRemovesSavedRecordingsAndWaveformCache() throws {
        let store = try makeStore()
        let supportDirectory = makeSupportDirectory()
        defer { try? FileManager.default.removeItem(at: supportDirectory) }
        let configStore = makeTestConfigStore(supportDirectory: supportDirectory)
        let recordingsDirectory = supportDirectory.appendingPathComponent("meeting-recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: recordingsDirectory, withIntermediateDirectories: true)
        let savedRecordingURL = recordingsDirectory.appendingPathComponent("meeting.m4a")
        try Data("recording".utf8).write(to: savedRecordingURL)
        let cacheURL = try RecordingWaveformCacheFiles.cacheURL(
            for: savedRecordingURL,
            supportDirectory: supportDirectory
        )
        try Data("cache".utf8).write(to: cacheURL)
        let strandedCacheURL = RecordingWaveformCacheFiles
            .cacheDirectory(supportDirectory: supportDirectory)
            .appendingPathComponent("stranded.mwf")
        try Data("old-cache".utf8).write(to: strandedCacheURL)
        try insertMeeting(in: store, title: "Clear Target", savedRecordingPath: savedRecordingURL.path)
        let controller = makeController(dictationStore: store, configStore: configStore)

        controller.clearMeetingHistory()

        #expect(try store.recentMeetings(limit: 10).isEmpty)
        #expect(FileManager.default.fileExists(atPath: recordingsDirectory.path) == false)
        #expect(FileManager.default.fileExists(atPath: cacheURL.path) == false)
        #expect(FileManager.default.fileExists(atPath: strandedCacheURL.path) == false)
    }

    @Test("clearMeetingHistory proceeds when waveform cache removal fails")
    func clearMeetingHistoryProceedsWhenWaveformCacheRemovalFails() throws {
        let store = try makeStore()
        let supportDirectory = makeSupportDirectory()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: supportDirectory.path)
            let cacheDirectory = RecordingWaveformCacheFiles.cacheDirectory(supportDirectory: supportDirectory)
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cacheDirectory.path)
            try? FileManager.default.removeItem(at: supportDirectory)
        }
        let configStore = makeTestConfigStore(supportDirectory: supportDirectory)
        let recordingsDirectory = supportDirectory.appendingPathComponent("meeting-recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: recordingsDirectory, withIntermediateDirectories: true)
        let savedRecordingURL = recordingsDirectory.appendingPathComponent("meeting.m4a")
        try Data("recording".utf8).write(to: savedRecordingURL)
        let cacheURL = try RecordingWaveformCacheFiles.cacheURL(
            for: savedRecordingURL,
            supportDirectory: supportDirectory
        )
        try Data("cache".utf8).write(to: cacheURL)
        let cacheDirectory = cacheURL.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: cacheDirectory.path)
        try insertMeeting(in: store, title: "Clear Cache Failure Target", savedRecordingPath: savedRecordingURL.path)
        let controller = makeController(dictationStore: store, configStore: configStore)

        controller.clearMeetingHistory()

        #expect(try store.recentMeetings(limit: 10).isEmpty)
        #expect(FileManager.default.fileExists(atPath: recordingsDirectory.path) == false)
        #expect(FileManager.default.fileExists(atPath: cacheURL.path))
    }

    @Test("deleteMeeting keeps shared saved recording and waveform cache")
    func deleteMeetingKeepsSharedSavedRecordingAndWaveformCache() throws {
        let store = try makeStore()
        let supportDirectory = makeSupportDirectory()
        defer { try? FileManager.default.removeItem(at: supportDirectory) }
        let configStore = makeTestConfigStore(supportDirectory: supportDirectory)
        try FileManager.default.createDirectory(at: supportDirectory, withIntermediateDirectories: true)
        let savedRecordingURL = supportDirectory.appendingPathComponent("shared.m4a")
        try Data("recording".utf8).write(to: savedRecordingURL)
        let cacheURL = try RecordingWaveformCacheFiles.cacheURL(
            for: savedRecordingURL,
            supportDirectory: supportDirectory
        )
        try Data("cache".utf8).write(to: cacheURL)
        let firstID = try insertMeeting(in: store, title: "Shared A", savedRecordingPath: savedRecordingURL.path)
        let secondID = try insertMeeting(in: store, title: "Shared B", savedRecordingPath: savedRecordingURL.path)
        let controller = makeController(dictationStore: store, configStore: configStore)

        controller.deleteMeeting(id: firstID)

        #expect(try store.meeting(id: firstID) == nil)
        #expect(try store.meeting(id: secondID) != nil)
        #expect(FileManager.default.fileExists(atPath: savedRecordingURL.path))
        #expect(FileManager.default.fileExists(atPath: cacheURL.path))
    }

    @Test("orphan sweep removes waveform cache when source recording is gone")
    func orphanSweepRemovesCacheWhenSourceRecordingIsGone() throws {
        let supportDirectory = makeSupportDirectory()
        defer { try? FileManager.default.removeItem(at: supportDirectory) }
        try FileManager.default.createDirectory(at: supportDirectory, withIntermediateDirectories: true)
        let liveRecordingURL = supportDirectory.appendingPathComponent("live.m4a")
        let missingRecordingURL = supportDirectory.appendingPathComponent("missing.m4a")
        try Data("live".utf8).write(to: liveRecordingURL)
        try Data("missing".utf8).write(to: missingRecordingURL)
        let liveCacheURL = try RecordingWaveformCacheFiles.cacheURL(
            for: liveRecordingURL,
            supportDirectory: supportDirectory
        )
        let missingCacheURL = try RecordingWaveformCacheFiles.cacheURL(
            for: missingRecordingURL,
            supportDirectory: supportDirectory
        )
        try Data("live-cache".utf8).write(to: liveCacheURL)
        try Data("missing-cache".utf8).write(to: missingCacheURL)
        try FileManager.default.removeItem(at: missingRecordingURL)

        let result = RecordingWaveformCacheFiles.sweepOrphanedCachedWaveforms(
            retainedRecordingURLs: [liveRecordingURL, missingRecordingURL],
            supportDirectory: supportDirectory,
            logger: nil
        )

        #expect(result == .completed(removed: 1))
        #expect(FileManager.default.fileExists(atPath: liveCacheURL.path))
        #expect(FileManager.default.fileExists(atPath: missingCacheURL.path) == false)
    }

    @Test("historical waveform cache cleanup runs only once")
    func historicalWaveformCacheCleanupRunsOnlyOnce() throws {
        let store = try makeStore()
        let supportDirectory = makeSupportDirectory()
        defer { try? FileManager.default.removeItem(at: supportDirectory) }
        try FileManager.default.createDirectory(at: supportDirectory, withIntermediateDirectories: true)
        let configStore = makeTestConfigStore(supportDirectory: supportDirectory)
        let firstMissingRecordingURL = supportDirectory.appendingPathComponent("first-missing.m4a")
        try Data("first".utf8).write(to: firstMissingRecordingURL)
        let firstCacheURL = try RecordingWaveformCacheFiles.cacheURL(
            for: firstMissingRecordingURL,
            supportDirectory: supportDirectory
        )
        try Data("first-cache".utf8).write(to: firstCacheURL)
        let firstLegacyJSONURL = firstCacheURL.deletingPathExtension().appendingPathExtension("json")
        try Data(#"{"peaks":[0.1],"duration":1.0}"#.utf8).write(to: firstLegacyJSONURL)
        try FileManager.default.removeItem(at: firstMissingRecordingURL)
        let controller = makeController(dictationStore: store, configStore: configStore)

        controller.cleanupHistoricalMeetingWaveformCacheFilesIfNeeded()

        #expect(FileManager.default.fileExists(atPath: firstCacheURL.path) == false)
        #expect(FileManager.default.fileExists(atPath: firstLegacyJSONURL.path) == false)
        #expect(configStore.load().waveformCacheOrphanCleanupMigrationApplied)

        let secondMissingRecordingURL = supportDirectory.appendingPathComponent("second-missing.m4a")
        try Data("second".utf8).write(to: secondMissingRecordingURL)
        let secondCacheURL = try RecordingWaveformCacheFiles.cacheURL(
            for: secondMissingRecordingURL,
            supportDirectory: supportDirectory
        )
        try Data("second-cache".utf8).write(to: secondCacheURL)
        let secondLegacyJSONURL = secondCacheURL.deletingPathExtension().appendingPathExtension("json")
        try Data(#"{"peaks":[0.2],"duration":2.0}"#.utf8).write(to: secondLegacyJSONURL)
        try FileManager.default.removeItem(at: secondMissingRecordingURL)
        let nextLaunchController = makeController(dictationStore: store, configStore: configStore)

        nextLaunchController.cleanupHistoricalMeetingWaveformCacheFilesIfNeeded()

        #expect(FileManager.default.fileExists(atPath: secondCacheURL.path))
        #expect(FileManager.default.fileExists(atPath: secondLegacyJSONURL.path))
    }

    @Test("deleteMeeting refuses live meeting rows")
    func deleteMeetingRefusesLiveRows() throws {
        let store = try makeStore()
        let meetingID = try store.createLiveMeeting(
            title: "Live Quick Note",
            calendarEventID: nil,
            startTime: Date()
        )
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

        let liveMeeting = try #require(try store.meeting(id: meetingID))
        #expect(controller.canDeleteMeeting(liveMeeting) == false)

        controller.deleteMeeting(id: meetingID)

        #expect(try store.meeting(id: meetingID) != nil)
    }

    @Test("retranscribe missing recording preserves completed meeting status")
    func retranscribeMissingRecordingPreservesCompletedStatus() async throws {
        let store = try makeStore()
        let missingRecordingURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("missing-meeting-recording-\(UUID().uuidString).wav")
        let now = Date()
        let meetingID = try store.insertMeeting(
            title: "Recovered Meeting",
            calendarEventID: nil,
            startTime: now,
            endTime: now.addingTimeInterval(60),
            rawTranscript: "Existing transcript",
            formattedNotes: "## Existing notes",
            micAudioPath: nil,
            systemAudioPath: nil,
            savedRecordingPath: missingRecordingURL.path
        )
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
        let meeting = try #require(try store.meeting(id: meetingID))

        let result = await withCheckedContinuation { continuation in
            controller.retranscribe(meeting: meeting) { result in
                continuation.resume(returning: result)
            }
        }

        switch result {
        case .success:
            Issue.record("Expected re-transcription to fail when the retained recording is missing")
        case .failure(let error):
            #expect(error is MeetingRetranscriptionError)
        }

        let updated = try #require(try store.meeting(id: meetingID))
        #expect(updated.status == .completed)
        #expect(updated.rawTranscript == "Existing transcript")
        #expect(updated.formattedNotes == "## Existing notes")
    }

    @Test("retranscribe empty transcript restores original meeting status")
    func retranscribeEmptyTranscriptRestoresOriginalMeetingStatus() {
        #expect(MuesliController.retranscriptionFailureStatus(
            originalStatus: .completed,
            didSetProcessing: true,
            error: MeetingRetranscriptionError.emptyTranscript
        ) == .completed)
        #expect(MuesliController.retranscriptionFailureStatus(
            originalStatus: .failed,
            didSetProcessing: true,
            error: MeetingRetranscriptionError.emptyTranscript
        ) == .failed)
    }

    @Test("retry registration survives navigation, rejects duplicate jobs, and cancellation preserves data")
    func retryRegistrationAndCancellation() async throws {
        let store = try makeStore()
        let id = try store.insertMeeting(
            title: "Existing meeting", calendarEventID: nil, startTime: Date(), endTime: Date(),
            rawTranscript: "Original transcript", formattedNotes: "Original notes",
            micAudioPath: nil, systemAudioPath: nil,
            savedRecordingPath: "/missing/retry-test.wav"
        )
        let controller = makeController(dictationStore: store)
        let meeting = try #require(try store.meeting(id: id))
        let result = await withCheckedContinuation { continuation in
            controller.retranscribe(meeting: meeting) { continuation.resume(returning: $0) }
            #expect(controller.appState.meetingRetranscriptions[id]?.isRunning == true)
            #expect(!controller.canRetranscribeMeeting(meeting))
            #expect(!controller.canDeleteMeeting(meeting))
            #expect(!controller.canModifyModelFiles)
            #expect(controller.beginModelFileMutation() == nil)
            controller.appState.selectedMeetingID = nil
            controller.appState.selectedMeetingRecord = nil
            controller.appState.meetingsNavigationState = .browser
            #expect(controller.appState.meetingRetranscriptions[id]?.isRunning == true)
            controller.retranscribe(meeting: meeting) { duplicate in
                guard case .failure(let error) = duplicate,
                      case .busy = error as? MeetingRetranscriptionError else {
                    Issue.record("Expected synchronous busy rejection")
                    return
                }
            }
            controller.cancelMeetingRetranscription(id: id)
        }
        guard case .failure(let error) = result else { Issue.record("Expected cancellation"); return }
        #expect(error is CancellationError)
        #expect(controller.appState.meetingRetranscriptions[id]?.phase == .cancelled)
        #expect(controller.canRetranscribeMeeting(meeting))
        #expect(controller.canDeleteMeeting(meeting))
        #expect(controller.canModifyModelFiles)
        let restored = try #require(try store.meeting(id: id))
        #expect(restored.rawTranscript == meeting.rawTranscript)
        #expect(restored.formattedNotes == meeting.formattedNotes)
        #expect(restored.savedRecordingPath == meeting.savedRecordingPath)
        #expect(restored.status == .completed)
    }

    @Test("shutdown asynchronously drains retry cleanup and prevents new retries")
    func shutdownDrainsRetranscription() async throws {
        let store = try makeStore()
        let id = try store.insertMeeting(
            title: "Existing", calendarEventID: nil, startTime: Date(), endTime: Date(),
            rawTranscript: "Original transcript", formattedNotes: "Original notes",
            micAudioPath: nil, systemAudioPath: nil, savedRecordingPath: "/missing/shutdown.wav"
        )
        let controller = makeController(dictationStore: store)
        let meeting = try #require(try store.meeting(id: id))
        var completed = false
        controller.retranscribe(meeting: meeting) { result in
            guard case .failure(let error) = result else { Issue.record("Expected cancellation"); return }
            #expect(error is CancellationError)
            completed = true
        }
        await controller.cancelMeetingRetranscriptionsForShutdown()
        #expect(completed)
        #expect(!controller.canModifyModelFiles)
        #expect(controller.beginModelFileMutation() == nil)
        #expect(controller.appState.meetingRetranscriptions[id]?.phase == .cancelled)
        #expect(!controller.canRetranscribeMeeting(meeting))
        #expect(controller.canDeleteMeeting(meeting)) // job registry was drained by defer
        #expect(try store.meeting(id: id)?.rawTranscript == "Original transcript")
        #expect(try store.meeting(id: id)?.formattedNotes == "Original notes")
        await controller.cancelMeetingRetranscriptionsForShutdown() // idempotent drain
    }

    @Test("meeting video lookup and deletion stay within meeting storage", arguments: [false, true])
    func meetingVideoStorageIsIndependentOfTimeTurner(deleteAll: Bool) async throws {
        let database = try makeStore()
        let support = makeSupportDirectory()
        defer { try? FileManager.default.removeItem(at: support) }
        let id = try database.createLiveMeeting(title: "Video", calendarEventID: nil, startTime: Date())
        let controller = VisualMemoryController(databaseURL: database.resolvedDatabaseURL, supportDirectory: support)
        await controller.refreshCatalog()
        let history = try #require(controller.store)
        let videos = try MeetingVideoStore(databaseURL: database.resolvedDatabaseURL,
            root: support.appendingPathComponent("meeting-recordings/videos"))
        let clip = VisualMemoryItem(id: "shared-id", kind: .meetingVideo, meetingID: id, source: "Display", path: "clip.mp4")
        let moment = VisualMemoryItem(id: clip.id, kind: .moment, source: "Editor", path: clip.path)
        let historyURL = try history.url(for: moment.path)
        try Data([1]).write(to: historyURL)
        try history.save([moment])
        let videoURL = try videos.url(for: clip.path)
        // A missing meeting file must never resolve to a file in Time Turner.
        #expect(controller.mediaURL(clip) == videoURL)
        #expect(controller.mediaURL(moment) == historyURL)
        try FileManager.default.createDirectory(at: videos.root, withIntermediateDirectories: true)
        try Data([2]).write(to: videoURL)
        try videos.save([clip])
        await controller.refreshCatalog()
        #expect(controller.items == [clip])
        if deleteAll { try controller.deleteAllMeetings() }
        else { try controller.deleteMeeting(id) }
        await controller.refreshCatalog()
        #expect(controller.items.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: videoURL.path))
        #expect(try history.items() == [moment])
        #expect(try Data(contentsOf: historyURL) == Data([1]))
    }

    @Test("a corrupt Time Turner catalog cannot disable meeting video storage")
    func corruptTimeTurnerCatalogKeepsPrimaryVideoStorage() async throws {
        let database = try makeStore()
        let support = makeSupportDirectory()
        defer { try? FileManager.default.removeItem(at: support) }
        let history = support.appendingPathComponent("visual-memory")
        try FileManager.default.createDirectory(at: history, withIntermediateDirectories: true)
        try Data("not a SQLite database".utf8).write(to: history.appendingPathComponent("catalog.sqlite"))
        let id = try database.createLiveMeeting(title: "Video", calendarEventID: nil, startTime: Date())
        let controller = VisualMemoryController(databaseURL: database.resolvedDatabaseURL, supportDirectory: support)
        await controller.refreshCatalog()
        #expect(controller.store == nil)
        #expect(!controller.hasMedia(meetingID: id))
        let videos = try MeetingVideoStore(databaseURL: database.resolvedDatabaseURL,
            root: support.appendingPathComponent("meeting-recordings/videos"))
        let clip = VisualMemoryItem(kind: .meetingVideo, meetingID: id, source: "Display", path: "saved.mp4")
        try videos.save([clip])
        await controller.refreshCatalog()
        #expect(controller.items == [clip])
    }

    @Test("a failed initial meeting keeps video without retained audio or notes")
    func failedMeetingKeepsVideo() throws {
        let store = try makeStore()
        let support = makeSupportDirectory()
        defer { try? FileManager.default.removeItem(at: support) }
        let config = makeTestConfigStore(supportDirectory: support)
        let id = try store.createLiveMeeting(title: "Video recovery", calendarEventID: nil, startTime: Date())
        let videos = try MeetingVideoStore(databaseURL: store.resolvedDatabaseURL,
            root: support.appendingPathComponent("meeting-recordings/videos"))
        let clip = VisualMemoryItem(kind: .meetingVideo, meetingID: id, source: "Display", path: "saved.mp4")
        try FileManager.default.createDirectory(at: videos.root, withIntermediateDirectories: true)
        try Data([1]).write(to: videos.url(for: clip.path))
        try videos.save([clip])
        let controller = makeController(dictationStore: store, configStore: config)
        controller.resolveLiveMeetingAfterStopFailure(id: id)
        #expect(try store.meeting(id: id)?.status == .failed)
        #expect(try videos.items() == [clip])
    }

    @Test("a failed initial meeting keeps its retained audio even without manual notes")
    func failedMeetingKeepsRetainedAudio() throws {
        let store = try makeStore()
        let id = try store.createLiveMeeting(title: "Failed meeting", calendarEventID: nil, startTime: Date())
        try store.updateMeetingSavedRecordingPath(id: id, path: "/retained/meeting.wav")
        let controller = makeController(dictationStore: store)
        controller.resolveLiveMeetingAfterStopFailure(id: id)
        let recovered = try #require(try store.meeting(id: id))
        #expect(recovered.status == .failed)
        #expect(recovered.savedRecordingPath == "/retained/meeting.wav")
        #expect(controller.canRetranscribeMeeting(recovered))
        #expect(MeetingDetailView.showsRecordingRecoveryAction(for: recovered))
    }

    @Test("prominent recording recovery action is hidden for successful meetings and failures without audio")
    func recordingRecoveryActionVisibility() throws {
        let store = try makeStore()
        let id = try store.insertMeeting(title: "Saved", calendarEventID: nil, startTime: Date(), endTime: Date(), rawTranscript: "text", formattedNotes: "notes", micAudioPath: nil, systemAudioPath: nil, savedRecordingPath: "/saved.wav")
        let meeting = try #require(try store.meeting(id: id))
        #expect(!MeetingDetailView.showsRecordingRecoveryAction(for: meeting))
        let controller = makeController(dictationStore: store)
        #expect(controller.canRetranscribeMeeting(meeting)) // Overflow action remains available.
        let failedID = try store.createLiveMeeting(title: "Failed", calendarEventID: nil, startTime: Date())
        try store.updateMeetingManualNotes(id: failedID, manualNotes: "Keep draft")
        controller.resolveLiveMeetingAfterStopFailure(id: failedID)
        let failed = try #require(try store.meeting(id: failedID))
        #expect(failed.status == .failed)
        #expect(!MeetingDetailView.showsRecordingRecoveryAction(for: failed))
    }

    @Test("early recording path failure remains nonfatal and preserves the recovery draft")
    func earlyAttachmentFailurePreservesRecovery() throws {
        let store = try makeStore()
        let id = try store.createLiveMeeting(title: "Recoverable", calendarEventID: nil, startTime: Date())
        var db: OpaquePointer?
        #expect(sqlite3_open(store.resolvedDatabaseURL.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = "CREATE TRIGGER fail_recording_path BEFORE UPDATE OF saved_recording_path ON meetings BEGIN SELECT RAISE(FAIL, 'injected path failure'); END;"
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        let controller = makeController(dictationStore: store)
        #expect(!controller.attachEarlyMeetingRecording(id: id, path: "/saved/recovery.wav"))
        // Even a second path-write failure must not delete a draft with saved audio.
        controller.resolveLiveMeetingAfterStopFailure(id: id, retainedRecordingPath: "/saved/recovery.wav")
        #expect(try store.meeting(id: id)?.status == .failed)
        #expect(sqlite3_exec(db, "DROP TRIGGER fail_recording_path", nil, nil, nil) == SQLITE_OK)
        #expect(controller.attachEarlyMeetingRecording(id: id, path: "/saved/recovery.wav"))
        #expect(try store.meeting(id: id)?.savedRecordingPath == "/saved/recovery.wav")
    }

    @Test("Recording recovery references decode legacy and pending decisions")
    func recordingRecoveryDecisionCompatibility() throws {
        let legacy = Data(#"{"meetingID":1,"startTime":"date","databasePath":"/local"}"#.utf8)
        #expect(try JSONDecoder().decode(MeetingRecordingRecoveryReference.self, from: legacy).pendingRetentionDecision == nil)
        let pending = MeetingRecordingRecoveryReference(meetingID: 1, startTime: "date", databasePath: "/local", pendingRetentionDecision: true)
        let encoded = try JSONEncoder().encode(pending)
        #expect(try JSONDecoder().decode(MeetingRecordingRecoveryReference.self, from: encoded).pendingRetentionDecision == true)
        let malformed = Data(#"{"meetingID":1,"startTime":"date","databasePath":"/local","pendingRetentionDecision":"invalid"}"#.utf8)
        let recovered = try JSONDecoder().decode(MeetingRecordingRecoveryReference.self, from: malformed)
        #expect(recovered.meetingID == 1 && recovered.pendingRetentionDecision == true)
        let refused = MeetingRecordingRecoveryReference(meetingID: 1, startTime: "date", databasePath: "/local", pendingRetentionDecision: false)
        #expect(try JSONDecoder().decode(MeetingRecordingRecoveryReference.self, from: JSONEncoder().encode(refused)).pendingRetentionDecision == false)
    }

    @Test("retained recording reference survives restart and repeated database failure")
    func retainedRecordingReferenceSurvivesRestart() throws {
        let store = try makeStore()
        let support = makeSupportDirectory()
        let recordings = support.appendingPathComponent("meeting-recordings")
        try FileManager.default.createDirectory(at: recordings, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: support) }
        let audio = recordings.appendingPathComponent("recovery.wav")
        try Data([0, 1, 2]).write(to: audio)
        let reference = MeetingRecordingRecoveryReference.url(for: audio)
        let id = try store.createLiveMeeting(title: "Recovery", calendarEventID: nil, startTime: Date())
        let meeting = try #require(try store.meeting(id: id))
        var db: OpaquePointer?
        #expect(sqlite3_open(store.resolvedDatabaseURL.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        #expect(sqlite3_exec(db, "CREATE TRIGGER fail_path BEFORE UPDATE OF saved_recording_path ON meetings BEGIN SELECT RAISE(FAIL, 'injected'); END;", nil, nil, nil) == SQLITE_OK)
        do {
            let controller = makeController(dictationStore: store, configStore: makeTestConfigStore(supportDirectory: support))
            try controller.preserveMeetingRecordingReference(meeting: meeting, path: audio.path)
            #expect(!controller.attachEarlyMeetingRecording(id: id, path: audio.path))
            let result = MeetingSessionResult(
                title: "Recovery", originalTitle: "Recovery", calendarEventID: nil,
                startTime: Date(), endTime: Date(), durationSeconds: 1,
                rawTranscript: "Retained speech", formattedNotes: "Notes",
                retainedRecordingURL: nil, retainedRecordingError: nil,
                systemRecordingURL: nil, templateSnapshot: MeetingTemplates.auto.snapshot
            )
            #expect(throws: (any Error).self) {
                _ = try controller.persistCompletedMeetingResult(result, existingMeetingID: id,
                    preparedRecordingSave: PreparedMeetingRecordingSave(path: audio.path, error: nil))
            }
            controller.resolveLiveMeetingAfterStopFailure(id: id, retainedRecordingPath: audio.path)
            #expect(try store.meeting(id: id)?.savedRecordingPath == nil)
        }
        // A fresh controller has no in-memory path; failed recovery keeps the file.
        do {
            let restarted = makeController(dictationStore: store, configStore: makeTestConfigStore(supportDirectory: support))
            restarted.recoverRetainedMeetingRecordings()
            #expect(try store.meeting(id: id)?.savedRecordingPath == nil)
            #expect(FileManager.default.fileExists(atPath: reference.path))
        }
        #expect(sqlite3_exec(db, "DROP TRIGGER fail_path", nil, nil, nil) == SQLITE_OK)
        let recovered = makeController(dictationStore: store, configStore: makeTestConfigStore(supportDirectory: support))
        recovered.recoverRetainedMeetingRecordings()
        let recoveredPath = try #require(try store.meeting(id: id)?.savedRecordingPath)
        #expect(URL(fileURLWithPath: recoveredPath).resolvingSymlinksInPath() == audio.resolvingSymlinksInPath())
        #expect(try store.meeting(id: id)?.status == .failed)
        #expect(!FileManager.default.fileExists(atPath: reference.path))
        #expect(FileManager.default.fileExists(atPath: audio.path))
        recovered.recoverRetainedMeetingRecordings() // Idempotent after success.
        #expect(try store.meeting(id: id)?.savedRecordingPath == recoveredPath)
    }

    @Test("recording recovery leaves newer recordings and unrelated identities untouched")
    func recordingReferenceIdentityGuards() throws {
        let store = try makeStore()
        let support = makeSupportDirectory()
        let recordings = support.appendingPathComponent("meeting-recordings")
        try FileManager.default.createDirectory(at: recordings, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: support) }
        let audio = recordings.appendingPathComponent("old.wav")
        let reference = MeetingRecordingRecoveryReference.url(for: audio)
        try Data([0]).write(to: audio)
        let id = try store.createLiveMeeting(title: "Identity", calendarEventID: nil, startTime: Date())
        let meeting = try #require(try store.meeting(id: id))
        let controller = makeController(dictationStore: store, configStore: makeTestConfigStore(supportDirectory: support))
        try MeetingRecordingRecoveryReference(meetingID: id, startTime: "wrong", databasePath: store.resolvedDatabaseURL.path).write(beside: audio)
        controller.recoverRetainedMeetingRecordings()
        #expect(try store.meeting(id: id)?.savedRecordingPath == nil)
        #expect(!FileManager.default.fileExists(atPath: reference.path))
        #expect(FileManager.default.fileExists(atPath: audio.path))
        try controller.preserveMeetingRecordingReference(meeting: meeting, path: audio.path)
        let newerAudio = recordings.appendingPathComponent("newer.wav")
        try Data([1]).write(to: newerAudio)
        try store.updateMeetingSavedRecordingPath(id: id, path: newerAudio.path)
        controller.recoverRetainedMeetingRecordings()
        #expect(try store.meeting(id: id)?.savedRecordingPath == newerAudio.path)
        #expect(FileManager.default.fileExists(atPath: newerAudio.path))
        #expect(!FileManager.default.fileExists(atPath: reference.path))
        #expect(FileManager.default.fileExists(atPath: audio.path))
        try controller.preserveMeetingRecordingReference(meeting: meeting, path: audio.path)
        try store.deleteMeeting(id: id)
        controller.recoverRetainedMeetingRecordings()
        #expect(try store.meeting(id: id) == nil)
        #expect(!FileManager.default.fileExists(atPath: reference.path))
        #expect(FileManager.default.fileExists(atPath: audio.path))
    }

    @Test("verified recovery replaces a missing saved path only after successful persistence")
    func recoveryReplacesMissingSavedPath() throws {
        let store = try makeStore()
        let support = makeSupportDirectory()
        let recordings = support.appendingPathComponent("meeting-recordings")
        try FileManager.default.createDirectory(at: recordings, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: support) }
        let audio = recordings.appendingPathComponent("recovery.wav")
        try Data([0, 1, 2]).write(to: audio)
        let missing = recordings.appendingPathComponent("missing.wav").path
        let id = try store.createLiveMeeting(title: "Recovery", calendarEventID: nil, startTime: Date())
        try store.updateMeetingSavedRecordingPath(id: id, path: missing)
        let meeting = try #require(try store.meeting(id: id))
        let controller = makeController(dictationStore: store, configStore: makeTestConfigStore(supportDirectory: support))
        try controller.preserveMeetingRecordingReference(meeting: meeting, path: audio.path)
        let reference = MeetingRecordingRecoveryReference.url(for: audio)
        var db: OpaquePointer?
        #expect(sqlite3_open(store.resolvedDatabaseURL.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        #expect(sqlite3_exec(db, "CREATE TRIGGER fail_path BEFORE UPDATE OF saved_recording_path ON meetings BEGIN SELECT RAISE(FAIL, 'injected'); END;", nil, nil, nil) == SQLITE_OK)
        controller.recoverRetainedMeetingRecordings()
        #expect(try store.meeting(id: id)?.savedRecordingPath == missing)
        #expect(FileManager.default.fileExists(atPath: reference.path))
        #expect(sqlite3_exec(db, "DROP TRIGGER fail_path", nil, nil, nil) == SQLITE_OK)
        controller.recoverRetainedMeetingRecordings()
        let recovered = try #require(try store.meeting(id: id)?.savedRecordingPath)
        #expect(URL(fileURLWithPath: recovered).resolvingSymlinksInPath() == audio.resolvingSymlinksInPath())
        #expect(!FileManager.default.fileExists(atPath: reference.path))
        #expect(try Data(contentsOf: audio) == Data([0, 1, 2]))
    }

    @Test("recording recovery cleans missing audio references but preserves foreign and unreadable references")
    func recordingReferenceCleanupScope() throws {
        let store = try makeStore()
        let support = makeSupportDirectory()
        let recordings = support.appendingPathComponent("meeting-recordings")
        try FileManager.default.createDirectory(at: recordings, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: support) }
        let id = try store.createLiveMeeting(title: "Recovery", calendarEventID: nil, startTime: Date())
        let meeting = try #require(try store.meeting(id: id))
        let controller = makeController(dictationStore: store, configStore: makeTestConfigStore(supportDirectory: support))
        let missingAudio = recordings.appendingPathComponent("missing.wav")
        try controller.preserveMeetingRecordingReference(meeting: meeting, path: missingAudio.path)
        let foreignAudio = recordings.appendingPathComponent("foreign.wav")
        try MeetingRecordingRecoveryReference(meetingID: id, startTime: meeting.startTime,
            databasePath: store.resolvedDatabaseURL.path + ".other").write(beside: foreignAudio)
        let unreadable = MeetingRecordingRecoveryReference.url(for: recordings.appendingPathComponent("unreadable.wav"))
        let malformed = Data("not JSON".utf8)
        try malformed.write(to: unreadable)

        controller.recoverRetainedMeetingRecordings()
        controller.recoverRetainedMeetingRecordings() // Cleanup is idempotent.
        #expect(!FileManager.default.fileExists(atPath: MeetingRecordingRecoveryReference.url(for: missingAudio).path))
        #expect(FileManager.default.fileExists(atPath: MeetingRecordingRecoveryReference.url(for: foreignAudio).path))
        #expect(try Data(contentsOf: unreadable) == malformed)
        #expect(try store.meeting(id: id)?.savedRecordingPath == nil)
    }

    @Test("stuck meeting recovery repairs unclosed staged WAV and attaches savedRecordingPath (#829)")
    func recoverStagedMeetingRecordingAfterStuckStop() throws {
        let store = try makeStore()
        let support = makeSupportDirectory()
        defer { try? FileManager.default.removeItem(at: support) }

        let id = try store.createLiveMeeting(title: "Stuck Stop Meeting", calendarEventID: nil, startTime: Date())
        try store.appendLiveTranscriptCheckpoints(meetingID: id, entries: [
            LiveTranscriptCheckpointEntry(
                timestampLabel: "00:00:01",
                speaker: "You",
                startSeconds: 1,
                endSeconds: 3,
                text: "Recovered transcript line"
            )
        ])
        let meeting = try #require(try store.meeting(id: id))

        // Simulate an unclosed staged WAV (header dataSize = 0, raw PCM flushed to disk)
        // left behind when MeetingSession.stop() hung and the app was force-quit.
        let stagingDir = MeetingRecordingWriter.stagingDirectory(in: support)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        let stagedURL = stagingDir.appendingPathComponent("meeting-\(id)-stuck.wav")
        var unclosedWAV = WavWriter.header(dataSize: 0)
        let pcmSamples: [Int16] = [1000, -1000, 2000, -2000, 1500, -1500]
        pcmSamples.withUnsafeBufferPointer { unclosedWAV.append(Data(buffer: $0)) }
        try unclosedWAV.write(to: stagedURL)
        let reference = MeetingRecordingRecoveryReference(
            meetingID: id,
            startTime: meeting.startTime,
            databasePath: store.resolvedDatabaseURL.standardizedFileURL.path,
            pendingRetentionDecision: false
        )
        try reference.write(beside: stagedURL)

        // Also place a foreign-DB staged file and an empty 44-byte staged file to verify scoping.
        let foreignStaged = stagingDir.appendingPathComponent("foreign.wav")
        try unclosedWAV.write(to: foreignStaged)
        try MeetingRecordingRecoveryReference(
            meetingID: 999,
            startTime: meeting.startTime,
            databasePath: store.resolvedDatabaseURL.standardizedFileURL.path + ".other"
        ).write(beside: foreignStaged)

        let configStore = makeTestConfigStore(supportDirectory: support)
        var config = configStore.load()
        config.meetingRecordingSavePolicy = .always
        try configStore.save(config)
        let controller = makeController(dictationStore: store, configStore: configStore)
        controller.recoverRetainedMeetingRecordings()
        controller.recoverStaleLiveMeetings()

        let recoveredMeeting = try #require(try store.meeting(id: id))
        #expect(recoveredMeeting.status == .completed)
        #expect(recoveredMeeting.rawTranscript.contains("Recovered transcript line"))
        let savedPath = try #require(recoveredMeeting.savedRecordingPath)
        let savedURL = URL(fileURLWithPath: savedPath)
        #expect(savedURL.deletingLastPathComponent().lastPathComponent == "meeting-recordings")
        #expect(savedURL.pathExtension == "wav")
        #expect(!FileManager.default.fileExists(atPath: stagedURL.path))
        #expect(!FileManager.default.fileExists(atPath: MeetingRecordingRecoveryReference.url(for: stagedURL).path))
        #expect(!FileManager.default.fileExists(atPath: MeetingRecordingRecoveryReference.url(for: savedURL).path))
        // Foreign staged file must remain untouched.
        #expect(FileManager.default.fileExists(atPath: foreignStaged.path))
        // Repaired WAV header must be readable by AVAudioFile with the full PCM length.
        let audioFile = try AVAudioFile(forReading: savedURL)
        #expect(audioFile.length == AVAudioFramePosition(pcmSamples.count))
    }

    @Test("staged recovery discards staged audio when retention policy is switched to never")
    func recoverStagedMeetingRecordingHonorsNeverPolicy() throws {
        let store = try makeStore()
        let support = makeSupportDirectory()
        defer { try? FileManager.default.removeItem(at: support) }

        let id = try store.createLiveMeeting(title: "Opted Out Meeting", calendarEventID: nil, startTime: Date())
        let meeting = try #require(try store.meeting(id: id))

        let stagingDir = MeetingRecordingWriter.stagingDirectory(in: support)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        let stagedURL = stagingDir.appendingPathComponent("meeting-\(id)-optout.wav")
        var unclosedWAV = WavWriter.header(dataSize: 0)
        let pcmSamples: [Int16] = [1000, -1000]
        pcmSamples.withUnsafeBufferPointer { unclosedWAV.append(Data(buffer: $0)) }
        try unclosedWAV.write(to: stagedURL)
        try MeetingRecordingRecoveryReference(
            meetingID: id,
            startTime: meeting.startTime,
            databasePath: store.resolvedDatabaseURL.standardizedFileURL.path,
            pendingRetentionDecision: false
        ).write(beside: stagedURL)

        let configStore = makeTestConfigStore(supportDirectory: support)
        var config = configStore.load()
        config.meetingRecordingSavePolicy = .never
        try configStore.save(config)
        let controller = makeController(dictationStore: store, configStore: configStore)
        controller.recoverRetainedMeetingRecordings()

        #expect(try store.meeting(id: id)?.savedRecordingPath == nil)
        #expect(!FileManager.default.fileExists(atPath: stagedURL.path))
        #expect(!FileManager.default.fileExists(atPath: MeetingRecordingRecoveryReference.url(for: stagedURL).path))
    }

    @Test("pending model deletion blocks retry until all mutation leases end")
    func modelMutationExcludesRetry() throws {
        let store = try makeStore()
        let id = try store.insertMeeting(title: "Saved", calendarEventID: nil, startTime: Date(), endTime: Date(), rawTranscript: "text", formattedNotes: "notes", micAudioPath: nil, systemAudioPath: nil, savedRecordingPath: "/saved.wav")
        let controller = makeController(dictationStore: store)
        let meeting = try #require(try store.meeting(id: id))
        let first = try #require(controller.beginModelFileMutation())
        let second = try #require(controller.beginModelFileMutation())
        #expect(!controller.canRetranscribeMeeting(meeting))
        controller.endModelFileMutation(first)
        #expect(!controller.canRetranscribeMeeting(meeting))
        controller.endModelFileMutation(second)
        #expect(controller.canRetranscribeMeeting(meeting))
        #expect(controller.appState.modelFileMutationCount == 0)
        controller.appState.activeAudioImportCount = 1
        #expect(!controller.canModifyModelFiles)
        #expect(controller.beginModelFileMutation() == nil)
        #expect(!controller.canRetranscribeMeeting(meeting))
        controller.appState.activeAudioImportCount = 0
        #expect(controller.canModifyModelFiles)
    }

    @Test("per-model operations refuse a repeat on the same model without blocking other leases")
    func modelOperationExcludesSameModelOnly() throws {
        let controller = makeController(dictationStore: try makeStore())
        let delete = try #require(controller.beginModelFileOperation(.deleting, modelID: "model-a"))
        #expect(controller.appState.pendingModelFileOperations["model-a"] == .deleting)
        // A repeat click or a conflicting update of the same files is refused synchronously.
        #expect(controller.beginModelFileOperation(.deleting, modelID: "model-a") == nil)
        #expect(controller.beginModelFileOperation(.updating, modelID: "model-a") == nil)
        // Leases still overlap across models and for plain lease holders.
        let other = try #require(controller.beginModelFileOperation(.updating, modelID: "model-b"))
        let lease = try #require(controller.beginModelFileMutation())
        #expect(controller.appState.modelFileMutationCount == 3)

        controller.endModelFileOperation(delete, modelID: "model-a", failure: "Couldn’t delete model A")
        #expect(controller.appState.pendingModelFileOperations["model-a"] == nil)
        #expect(controller.appState.modelFileOperationErrors["model-a"] == "Couldn’t delete model A")
        #expect(controller.appState.modelFileMutationCount == 2)

        // Starting again clears the previous failure; the reservation is per model.
        let retry = try #require(controller.beginModelFileOperation(.deleting, modelID: "model-a"))
        #expect(controller.appState.modelFileOperationErrors["model-a"] == nil)
        controller.endModelFileOperation(retry, modelID: "model-a")
        controller.endModelFileOperation(other, modelID: "model-b")
        controller.endModelFileMutation(lease)
        #expect(controller.appState.pendingModelFileOperations.isEmpty)
        #expect(controller.appState.modelFileOperationErrors.isEmpty)
        #expect(controller.appState.modelFileMutationCount == 0)

        // Global prerequisites still apply before any per-model reservation is recorded.
        controller.appState.activeAudioImportCount = 1
        #expect(controller.beginModelFileOperation(.deleting, modelID: "model-a") == nil)
        #expect(controller.appState.pendingModelFileOperations.isEmpty)
    }

    @Test("prompt policy surfaces writer errors without asking to save a nonexistent file")
    func retentionPolicyPreservesWriterFailure() async {
        #expect(await MuesliController.shouldRetainMeetingRecording(policy: .prompt, hasRecording: false, writerFailed: true, prompt: {
            Issue.record("No prompt expected for a failed writer")
            return false
        }))
        #expect(!(await MuesliController.shouldRetainMeetingRecording(policy: .never, hasRecording: false, writerFailed: true, prompt: { true })))
        #expect(!(await MuesliController.shouldRetainMeetingRecording(policy: .prompt, hasRecording: true, writerFailed: false, prompt: { false })))
        #expect(await MuesliController.shouldRetainMeetingRecording(policy: .prompt, hasRecording: true, writerFailed: false, prompt: { true }))
    }

    @Test("prompt policy asks before retaining a recording with a finalization error")
    func promptPolicyAsksBeforeRetainingRecordingWithWriterFailure() async {
        var didPrompt = false
        let shouldRetain = await MuesliController.shouldRetainMeetingRecording(
            policy: .prompt, hasRecording: true, writerFailed: true,
            prompt: {
                didPrompt = true
                return false
            }
        )
        #expect(didPrompt)
        #expect(!shouldRetain)

        #expect(!(await MuesliController.shouldRetainMeetingRecording(
            policy: .never, hasRecording: true, writerFailed: true,
            prompt: {
                Issue.record("Never policy must not ask to retain audio")
                return true
            }
        )))
    }

    @Test("alert fallback logging omits private content")
    func alertFallbackLogOmitsPrivateContent() {
        let privateContext = "Customer roadmap review"
        let privateTitle = "Acme renewal planning"
        let privatePath = "/tmp/acme-renewal-planning.wav"
        let message = "The recording was saved at \(privatePath)."
        let fallbackLog = MuesliController.alertFallbackLogMessage(
            context: privateContext,
            title: privateTitle,
            informativeText: message
        )

        #expect(fallbackLog.contains("[muesli-native] unable to present"))
        #expect(!fallbackLog.contains(privateContext))
        #expect(!fallbackLog.contains(privateTitle))
        #expect(!fallbackLog.contains(privatePath))
        #expect(!fallbackLog.contains(message))
    }

    @Test("System suspension retains audio without waiting for its prompt")
    func systemSuspensionDefersRetentionPrompt() async {
        let retained = await MuesliController.shouldRetainMeetingRecording(
            policy: .prompt, hasRecording: true, writerFailed: false, deferPrompt: true,
            prompt: { Issue.record("The retention prompt must not block finalization"); return false }
        )
        #expect(retained)
    }

    @Test("explicit screen recording retains audio without another save prompt")
    func screenRecordingSkipsRetentionPrompt() async {
        #expect(await MuesliController.shouldRetainMeetingRecording(
            policy: .prompt, hasRecording: true, writerFailed: false,
            hasScreenRecording: true, prompt: {
                Issue.record("Screen recording already opted into retaining media")
                return false
            }
        ))
        // The separate audio preference must not override an explicit never policy.
        #expect(!(await MuesliController.shouldRetainMeetingRecording(
            policy: .never, hasRecording: true, writerFailed: false,
            hasScreenRecording: true, prompt: { true }
        )))
    }

    @Test("WAV recovery reports success and double failure reports the fallback error")
    func recordingFallbackOutcome() async {
        let request = MeetingRecordingSaveRequest(tempURL: URL(fileURLWithPath: "/unused.wav"), meetingTitle: "Test", startedAt: Date(), supportDirectory: URL(fileURLWithPath: "/unused"), fileFormat: .m4a)
        let recovered = await MuesliController.prepareRecoverableMeetingRecording(request, save: { request in
            request.fileFormat == .wav
                ? PreparedMeetingRecordingSave(path: "/saved/recovery.wav", error: nil)
                : PreparedMeetingRecordingSave(path: nil, error: .failedToSaveRecording(underlying: CocoaError(.fileWriteUnknown)))
        })
        #expect(recovered.path == "/saved/recovery.wav")
        #expect(recovered.error == nil)
        let failed = await MuesliController.prepareRecoverableMeetingRecording(request, save: { _ in
            PreparedMeetingRecordingSave(path: nil, error: .failedToSaveRecording(underlying: CocoaError(.fileWriteNoPermission)))
        })
        #expect(failed.path == nil)
        #expect(failed.error != nil)
    }

    @Test("retranscribe status is unchanged before processing starts")
    func retranscribeStatusIsUnchangedBeforeProcessingStarts() {
        #expect(MuesliController.retranscriptionFailureStatus(
            originalStatus: .completed,
            didSetProcessing: false,
            error: MeetingRetranscriptionError.recordingUnavailable
        ) == nil)
    }

    @Test("retranscribe save failures restore original meeting status")
    func retranscribeSaveFailuresRestoreOriginalMeetingStatus() {
        #expect(MuesliController.retranscriptionFailureStatus(
            originalStatus: .completed,
            didSetProcessing: true,
            error: MeetingRetranscriptionError.failedToSave(underlying: CocoaError(.fileWriteUnknown))
        ) == .completed)
    }

    @Test("retranscribe processing failures preserve original meeting status")
    func retranscribeProcessingFailuresPreserveOriginalMeetingStatus() {
        #expect(MuesliController.retranscriptionFailureStatus(
            originalStatus: .completed,
            didSetProcessing: true,
            error: CocoaError(.fileReadUnknown)
        ) == .completed)
    }

    @Test("cached manual notes are persisted before debounce")
    func cachedManualNotesPersistImmediately() throws {
        let store = try makeStore()
        let meetingID = try store.createLiveMeeting(
            title: "Live Quick Note",
            calendarEventID: nil,
            startTime: Date()
        )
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

        controller.cacheMeetingManualNotes(id: meetingID, notes: "Decision before crash")

        let persisted = try #require(try store.meeting(id: meetingID))
        #expect(persisted.manualNotes == "Decision before crash")
    }

    @Test("failed manual note persistence retries on later flush")
    func failedManualNotePersistenceRetriesOnFlush() throws {
        let store = try makeStore()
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

        controller.cacheMeetingManualNotes(id: 1, notes: "Draft survives retry")
        let meetingID = try store.createLiveMeeting(
            title: "Live Quick Note",
            calendarEventID: nil,
            startTime: Date()
        )
        #expect(meetingID == 1)

        controller.flushCachedMeetingManualNotes(id: meetingID, sync: false)

        let stored = try #require(try store.meeting(id: meetingID))
        #expect(stored.manualNotes == "Draft survives retry")
    }

    @Test("manual note cache coalesces repeated writes until flush")
    func cachedManualNotesCoalesceRepeatedWrites() throws {
        let store = try makeStore()
        let meetingID = try store.createLiveMeeting(
            title: "Live Quick Note",
            calendarEventID: nil,
            startTime: Date()
        )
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

        controller.cacheMeetingManualNotes(id: meetingID, notes: "First durable note")
        #expect(controller.hasPersistedMeetingManualNotes(id: meetingID, notes: "First durable note"))
        controller.cacheMeetingManualNotes(id: meetingID, notes: "Second cached note")
        #expect(!controller.hasPersistedMeetingManualNotes(id: meetingID, notes: "Second cached note"))

        let beforeFlush = try #require(try store.meeting(id: meetingID))
        #expect(beforeFlush.manualNotes == "First durable note")

        controller.flushCachedMeetingManualNotes(id: meetingID, sync: false)
        #expect(controller.hasPersistedMeetingManualNotes(id: meetingID, notes: "Second cached note"))

        let afterFlush = try #require(try store.meeting(id: meetingID))
        #expect(afterFlush.manualNotes == "Second cached note")
    }

    @Test("persistCompletedMeetingResult keeps transcript when recording save fails")
    func persistCompletedMeetingResultPreservesMeetingOnRecordingFailure() async throws {
        let store = try makeStore()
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
        controller.updateConfig { $0.meetingRecordingSavePolicy = .always }

        let invalidRecordingURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("missing-\(UUID().uuidString)")
            .appendingPathExtension("wav")
        let result = MeetingSessionResult(
            title: "Customer Review",
            originalTitle: "Meeting",
            calendarEventID: nil,
            startTime: Date(),
            endTime: Date().addingTimeInterval(90),
            durationSeconds: 90,
            rawTranscript: "Discussed roadmap and blockers.",
            formattedNotes: "## Summary\nRoadmap reviewed.",
            retainedRecordingURL: invalidRecordingURL,
            retainedRecordingError: nil,
            systemRecordingURL: nil,
            templateSnapshot: MeetingTemplates.auto.snapshot
        )

        let preparedRecordingSave = await controller.prepareMeetingRecordingSave(for: result)
        let persistenceResult = try controller.persistCompletedMeetingResult(
            result,
            preparedRecordingSave: preparedRecordingSave
        )

        #expect(persistenceResult.recordingSaveError != nil)
        let storedMeeting = try store.meeting(id: persistenceResult.meetingID)
        #expect(storedMeeting?.title == "Customer Review")
        #expect(storedMeeting?.rawTranscript == "Discussed roadmap and blockers.")
        #expect(storedMeeting?.savedRecordingPath == nil)
    }

    @Test("persistCompletedMeetingResult honors prompt recording save decision")
    func persistCompletedMeetingResultHonorsPromptRecordingSaveDecision() async throws {
        let store = try makeStore()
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
        controller.updateConfig { $0.meetingRecordingSavePolicy = .prompt }

        let retainedRecordingURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("retained-\(UUID().uuidString)")
            .appendingPathExtension("wav")
        try Data("recording".utf8).write(to: retainedRecordingURL)

        let result = MeetingSessionResult(
            title: "Prompt Decision",
            originalTitle: "Meeting",
            calendarEventID: nil,
            startTime: Date(),
            endTime: Date().addingTimeInterval(30),
            durationSeconds: 30,
            rawTranscript: "Prompt decision transcript.",
            formattedNotes: "## Summary\nPrompt decision notes.",
            retainedRecordingURL: retainedRecordingURL,
            retainedRecordingError: nil,
            systemRecordingURL: nil,
            templateSnapshot: MeetingTemplates.auto.snapshot
        )

        let preparedRecordingSave = await controller.prepareMeetingRecordingSave(
            for: result,
            saveDecision: false
        )
        let persistenceResult = try controller.persistCompletedMeetingResult(
            result,
            preparedRecordingSave: preparedRecordingSave
        )

        let storedMeeting = try store.meeting(id: persistenceResult.meetingID)
        #expect(storedMeeting?.rawTranscript == "Prompt decision transcript.")
        #expect(storedMeeting?.savedRecordingPath == nil)
        #expect(FileManager.default.fileExists(atPath: retainedRecordingURL.path) == false)
    }

    @Test("persistCompletedMeetingResult honors explicit recording save decision after policy drift")
    func persistCompletedMeetingResultHonorsExplicitRecordingSaveDecisionAfterPolicyDrift() async throws {
        let store = try makeStore()
        let supportDirectory = makeSupportDirectory()
        defer { try? FileManager.default.removeItem(at: supportDirectory) }
        let controller = makeController(
            dictationStore: store,
            configStore: makeTestConfigStore(supportDirectory: supportDirectory)
        )
        controller.updateConfig {
            $0.meetingRecordingSavePolicy = .never
            $0.meetingRecordingFileFormat = MeetingRecordingFileFormat.wav.rawValue
        }

        let retainedRecordingURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("retained-policy-drift-\(UUID().uuidString)")
            .appendingPathExtension("wav")
        try WavWriter.writeWAV(
            samples: [Float](repeating: 0.25, count: 1_600),
            to: retainedRecordingURL
        )

        let result = MeetingSessionResult(
            title: "Policy Drift",
            originalTitle: "Meeting",
            calendarEventID: nil,
            startTime: Date(),
            endTime: Date().addingTimeInterval(30),
            durationSeconds: 30,
            rawTranscript: "Policy drift transcript.",
            formattedNotes: "## Summary\nPolicy drift notes.",
            retainedRecordingURL: retainedRecordingURL,
            retainedRecordingError: nil,
            systemRecordingURL: nil,
            templateSnapshot: MeetingTemplates.auto.snapshot
        )

        let preparedRecordingSave = await controller.prepareMeetingRecordingSave(
            for: result,
            saveDecision: true
        )
        let persistenceResult = try controller.persistCompletedMeetingResult(
            result,
            preparedRecordingSave: preparedRecordingSave
        )

        let storedMeeting = try #require(try store.meeting(id: persistenceResult.meetingID))
        let savedRecordingPath = try #require(storedMeeting.savedRecordingPath)
        #expect(FileManager.default.fileExists(atPath: savedRecordingPath))
        #expect(savedRecordingPath.hasPrefix(supportDirectory.path + "/"))
        #expect(FileManager.default.fileExists(atPath: retainedRecordingURL.path) == false)
    }

    @Test("persistCompletedMeetingResult surfaces prompt policy retained recording failures without decision")
    func persistCompletedMeetingResultSurfacesPromptPolicyRetainedRecordingFailuresWithoutDecision() async throws {
        let store = try makeStore()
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
        controller.updateConfig { $0.meetingRecordingSavePolicy = .prompt }

        let result = MeetingSessionResult(
            title: "Failed Retention",
            originalTitle: "Meeting",
            calendarEventID: nil,
            startTime: Date(),
            endTime: Date().addingTimeInterval(30),
            durationSeconds: 30,
            rawTranscript: "Retention failure transcript.",
            formattedNotes: "## Summary\nRetention failure notes.",
            retainedRecordingURL: nil,
            retainedRecordingError: CocoaError(.fileWriteUnknown),
            systemRecordingURL: nil,
            templateSnapshot: MeetingTemplates.auto.snapshot
        )

        let preparedRecordingSave = await controller.prepareMeetingRecordingSave(for: result)
        let persistenceResult = try controller.persistCompletedMeetingResult(
            result,
            preparedRecordingSave: preparedRecordingSave
        )

        let storedMeeting = try #require(try store.meeting(id: persistenceResult.meetingID))
        #expect(storedMeeting.savedRecordingPath == nil)
        #expect(persistenceResult.recordingSaveError != nil)
    }

    @Test("persistCompletedMeetingResult surfaces retained recording failures after explicit save decision")
    func persistCompletedMeetingResultSurfacesRetainedRecordingFailuresAfterExplicitSaveDecision() async throws {
        let store = try makeStore()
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
        controller.updateConfig { $0.meetingRecordingSavePolicy = .prompt }

        let result = MeetingSessionResult(
            title: "Explicit Save Failed Retention",
            originalTitle: "Meeting",
            calendarEventID: nil,
            startTime: Date(),
            endTime: Date().addingTimeInterval(30),
            durationSeconds: 30,
            rawTranscript: "Explicit save retention failure transcript.",
            formattedNotes: "## Summary\nExplicit save retention failure notes.",
            retainedRecordingURL: nil,
            retainedRecordingError: CocoaError(.fileWriteUnknown),
            systemRecordingURL: nil,
            templateSnapshot: MeetingTemplates.auto.snapshot
        )

        let preparedRecordingSave = await controller.prepareMeetingRecordingSave(
            for: result,
            saveDecision: true
        )
        let persistenceResult = try controller.persistCompletedMeetingResult(
            result,
            preparedRecordingSave: preparedRecordingSave
        )

        let storedMeeting = try #require(try store.meeting(id: persistenceResult.meetingID))
        #expect(storedMeeting.savedRecordingPath == nil)
        #expect(persistenceResult.recordingSaveError != nil)
    }

    @Test("persistCompletedMeetingResult preserves user-edited live meeting title")
    func persistCompletedMeetingResultPreservesEditedLiveTitle() async throws {
        let store = try makeStore()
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
        let start = Date()
        let liveID = try store.createLiveMeeting(title: "Meeting", calendarEventID: nil, startTime: start)
        try store.updateMeetingTitle(id: liveID, title: "Investor Follow-up")

        let result = MeetingSessionResult(
            title: "Generated Summary Title",
            originalTitle: "Meeting",
            calendarEventID: nil,
            startTime: start,
            endTime: start.addingTimeInterval(120),
            durationSeconds: 120,
            rawTranscript: "Discussed fundraising updates.",
            formattedNotes: "## Summary\nFundraising updates discussed.",
            retainedRecordingURL: nil,
            retainedRecordingError: nil,
            systemRecordingURL: nil,
            templateSnapshot: MeetingTemplates.auto.snapshot
        )

        _ = try controller.persistCompletedMeetingResult(
            result,
            existingMeetingID: liveID,
            preparedRecordingSave: .none
        )

        let storedMeeting = try #require(try store.meeting(id: liveID))
        #expect(storedMeeting.title == "Investor Follow-up")
        #expect(storedMeeting.formattedNotes == "## Summary\nFundraising updates discussed.")
    }

    @Test("persistCompletedMeetingResult uses wall-clock duration for normal existing meetings")
    func persistCompletedMeetingResultUsesWallClockDurationForNormalExistingMeetings() async throws {
        let store = try makeStore()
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
        let start = Date()
        let liveID = try store.createLiveMeeting(title: "Meeting", calendarEventID: nil, startTime: start)
        let result = MeetingSessionResult(
            title: "Generated Summary Title",
            originalTitle: "Meeting",
            calendarEventID: nil,
            startTime: start,
            endTime: start.addingTimeInterval(120),
            durationSeconds: 30,
            rawTranscript: "Discussed regular completion.",
            formattedNotes: "## Summary\nRegular completion.",
            retainedRecordingURL: nil,
            retainedRecordingError: nil,
            systemRecordingURL: nil,
            templateSnapshot: MeetingTemplates.auto.snapshot
        )

        _ = try controller.persistCompletedMeetingResult(
            result,
            existingMeetingID: liveID,
            preparedRecordingSave: .none
        )

        let storedMeeting = try #require(try store.meeting(id: liveID))
        #expect(storedMeeting.durationSeconds == 120)
    }

    @Test("persistCompletedMeetingResult preserves cached live title before debounce")
    func persistCompletedMeetingResultPreservesCachedLiveTitle() async throws {
        let store = try makeStore()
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
        let start = Date()
        let liveID = try store.createLiveMeeting(title: "Meeting", calendarEventID: nil, startTime: start)
        controller.cacheMeetingTitle(id: liveID, title: "Status Bar Stop Title")

        let result = MeetingSessionResult(
            title: "Generated Summary Title",
            originalTitle: "Meeting",
            calendarEventID: nil,
            startTime: start,
            endTime: start.addingTimeInterval(120),
            durationSeconds: 120,
            rawTranscript: "Discussed follow-up items.",
            formattedNotes: "## Summary\nFollow-up items discussed.",
            retainedRecordingURL: nil,
            retainedRecordingError: nil,
            systemRecordingURL: nil,
            templateSnapshot: MeetingTemplates.auto.snapshot
        )

        _ = try controller.persistCompletedMeetingResult(
            result,
            existingMeetingID: liveID,
            preparedRecordingSave: .none
        )

        let storedMeeting = try #require(try store.meeting(id: liveID))
        #expect(storedMeeting.title == "Status Bar Stop Title")
        #expect(storedMeeting.formattedNotes == "## Summary\nFollow-up items discussed.")
    }

    @Test("legacy combined documents remain unchanged and are not matched")
    func legacyNotesRemainIntact() {
        let combined = "## Summary\nDiscussed pricing tiers\n\n### Written notes\n\nPricing"
        let meeting = makeMeeting(id: 909, title: "Legacy", formattedNotes: combined, manualNotes: "Pricing")
        #expect(MuesliController.notesContextForResummary(meeting) == combined)
        #expect(MuesliController.manualNotesForResummary(meeting).isEmpty)
        #expect(!meeting.hasSeparateUserNotes)
    }

    @Test("replacing a legacy summary retains both documents and never replays deleted references")
    func replacingLegacySummaryPreservesSources() throws {
        let store = try makeStore()
        let activeImage = "![Image](muesli-note-image:\(UUID().uuidString)?width=320)"
        let oldImage = "![Image](muesli-note-image:\(UUID().uuidString))"
        let visible = "## Notes\r\nDiscussed pricing tiers\r\n" + activeImage
        let historical = "Pricing\n" + oldImage
        let date = Date()
        let record = SyncTextRecord(id: UUID().uuidString, kind: .meeting, title: "Legacy",
            text: "Transcript", summaryText: visible, manualNotes: historical, createdAt: date,
            updatedAt: date, durationSeconds: 1, wordCount: 1)
        _ = try store.upsertSyncedTextRecord(record)
        let id = try #require(try store.recentMeetings().first?.id)
        func save(_ summary: String) throws {
            try store.updateMeetingSummary(id: id, title: "Legacy", formattedNotes: summary,
                selectedTemplateID: "auto", selectedTemplateName: "Auto", selectedTemplateKind: .auto, selectedTemplatePrompt: "")
        }
        try save("Provider returned text only")
        let first = try #require(try store.meeting(id: id))
        #expect(first.hasSeparateUserNotes)
        #expect(first.formattedNotes == "Provider returned text only")
        #expect(first.manualNotes == visible)
        #expect(first.previousNotes == historical)
        #expect(MuesliController.notesContextForResummary(first) == nil)
        #expect(MuesliController.manualNotesForResummary(first) == visible)
        let export = MeetingExporter.buildMarkdown(meeting: first, content: .fullMeeting)
        #expect(export.contains(visible) && export.contains(historical))
        try store.updateMeetingManualNotes(id: id, manualNotes: "Edited source with no images")
        try save("Another summary")
        let next = try #require(try store.meeting(id: id))
        #expect(next.previousNotes == historical)
        #expect(MuesliController.manualNotesForResummary(next) == "Edited source with no images")
        #expect(MuesliController.notesContextForResummary(next) == nil)
    }

    @Test("re-transcription retains the completed document even while processing")
    func retranscriptionRetainsLegacyDocument() throws {
        let store = try makeStore()
        let date = Date()
        let visible = "Old notes\n![Image](muesli-note-image:\(UUID().uuidString))"
        let legacy = SyncTextRecord(id: UUID().uuidString, kind: .meeting, title: "Legacy",
            text: "Transcript", summaryText: visible, manualNotes: "", createdAt: date,
            updatedAt: date, durationSeconds: 1, wordCount: 1)
        _ = try store.upsertSyncedTextRecord(legacy)
        let id = try #require(try store.recentMeetings().first?.id)
        try store.updateMeetingStatus(id: id, status: .processing)
        try store.updateMeetingTranscriptAndSummary(id: id, rawTranscript: "Updated transcript",
            formattedNotes: "Generated replacement", selectedTemplateID: "auto", selectedTemplateName: "Auto",
            selectedTemplateKind: .auto, selectedTemplatePrompt: "", originalStatus: .completed)
        let stored = try #require(try store.meeting(id: id))
        #expect(stored.status == .completed)
        #expect(stored.manualNotes == visible)
        #expect(stored.previousNotes == "")
        #expect(MuesliController.manualNotesForResummary(stored) == visible)
    }

    @Test("finishing a legacy resume keeps live written notes editable and the previous document accessible")
    func completingLegacyResumePreservesSources() throws {
        let store = try makeStore()
        let date = Date()
        let combined = "Original combined doc\n![Image](muesli-note-image:\(UUID().uuidString))"
        let live = "Written during resume\r\n![Image](muesli-note-image:\(UUID().uuidString)?width=240)"
        let record = SyncTextRecord(id: UUID().uuidString, kind: .meeting, title: "Legacy",
            text: "Prior transcript", summaryText: combined, manualNotes: "Prior manual notes",
            createdAt: date, updatedAt: date, durationSeconds: 1, wordCount: 1)
        _ = try store.upsertSyncedTextRecord(record)
        let id = try #require(try store.recentMeetings().first?.id)
        _ = try store.prepareMeetingForResume(id: id)
        try store.updateMeetingSummary(id: id, title: "Legacy", formattedNotes: combined,
            selectedTemplateID: "auto", selectedTemplateName: "Auto", selectedTemplateKind: .auto,
            selectedTemplatePrompt: "", replacingSummary: false)
        #expect(try store.meeting(id: id)?.hasSeparateUserNotes == false)
        try store.updateMeetingManualNotes(id: id, manualNotes: live)
        try store.completeLiveMeeting(id: id, title: "Resumed", calendarEventID: nil, startTime: date, endTime: date,
            rawTranscript: "Prior and new transcript", formattedNotes: "New AI summary", micAudioPath: nil, systemAudioPath: nil)
        let finished = try #require(try store.meeting(id: id))
        #expect(finished.hasSeparateUserNotes)
        #expect(finished.status == .completed)
        #expect(finished.manualNotes == live)
        #expect(finished.previousNotes == combined)
        #expect(finished.formattedNotes == "New AI summary")
        #expect(MuesliController.manualNotesForResummary(finished) == live)
        #expect(MeetingDetailView.copyContent(for: finished, content: .userNotes).contains(live))
        let export = MeetingExporter.buildMarkdown(meeting: finished, content: .fullMeeting)
        #expect(export.contains(combined) && export.contains(live) && export.contains("New AI summary"))
    }

    @Test("new summaries use exact current user notes and exclude older generated content")
    func separateNotesAreAuthoritative() {
        let removed = "![Image](muesli-note-image:\(UUID().uuidString))"
        let current = "Pricing\r\nSecond  line\n![Image](muesli-note-image:\(UUID().uuidString))"
        let meeting = makeMeeting(id: 910, title: "New", formattedNotes: "## Summary\nDiscussed pricing tiers\n" + removed,
            manualNotes: current, notesLayoutVersion: 1)
        #expect(MuesliController.notesContextForResummary(meeting) == nil)
        #expect(MuesliController.manualNotesForResummary(meeting) == current)
        #expect(!MuesliController.manualNotesForResummary(meeting).contains(removed))
        #expect(MeetingDetailView.copyContent(for: meeting, content: .userNotes).contains(current))
        let exported = MeetingExporter.buildMarkdown(meeting: meeting, content: .fullMeeting)
        #expect(exported.contains("## Your notes\n" + current))
        #expect(exported.contains(meeting.formattedNotes))
    }

    @Test("cleared user notes stay empty after summarization")
    func separateNotesStayDeleted() throws {
        let store = try makeStore()
        let id = try store.createLiveMeeting(title: "Test", calendarEventID: nil, startTime: Date())
        let original = "First line\nSecond line\n![Image](muesli-note-image:\(UUID().uuidString))"
        try store.updateMeetingManualNotes(id: id, manualNotes: original)
        try store.updateMeetingSummary(id: id, title: "Test", formattedNotes: "## Summary\n" + original,
            selectedTemplateID: "auto", selectedTemplateName: "Auto", selectedTemplateKind: .auto, selectedTemplatePrompt: "")
        #expect(try store.meeting(id: id)?.manualNotes == original)
        try store.updateMeetingManualNotes(id: id, manualNotes: "")
        let meeting = try #require(try store.meeting(id: id))
        #expect(meeting.hasSeparateUserNotes)
        #expect(MuesliController.manualNotesForResummary(meeting).isEmpty)
        #expect(MuesliController.notesContextForResummary(meeting) == nil)
    }

    @Test("sync preserves separated notes and accepts legacy metadata")
    func separatedNotesSync() throws {
        let store = try makeStore()
        let date = Date()
        var record = SyncTextRecord(id: UUID().uuidString, kind: .meeting, title: "Synced",
            text: "Transcript", summaryText: "Generated", manualNotes: "User notes",
            previousNotes: "Preserved document", notesLayoutVersion: 1, createdAt: date, updatedAt: date, durationSeconds: 1, wordCount: 1)
        #expect(try store.upsertSyncedTextRecord(record))
        let first = try #require(try store.recentMeetings().first)
        #expect(first.hasSeparateUserNotes)
        #expect(first.manualNotes == "User notes")
        record.updatedAt = date.addingTimeInterval(1)
        record.notesLayoutVersion = nil
        record.previousNotes = nil
        record.summaryText = "Updated summary"
        #expect(try store.upsertSyncedTextRecord(record))
        let updated = try #require(try store.meeting(id: first.id))
        #expect(updated.hasSeparateUserNotes)
        #expect(updated.manualNotes == "User notes")
        #expect(updated.formattedNotes == "Updated summary")
        #expect(updated.previousNotes == "Preserved document")
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any])
        object["notesLayoutVersion"] = "unknown"
        let decoded = try JSONDecoder().decode(SyncTextRecord.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(decoded.notesLayoutVersion == nil)
        #expect(decoded.manualNotes == record.manualNotes)
    }

    @Test("schema upgrade leaves legacy meeting documents byte-for-byte intact")
    func legacyNotesMigration() throws {
        let store = try makeStore()
        let id = try store.createLiveMeeting(title: "Legacy fixture", calendarEventID: nil, startTime: Date())
        let original = "Pricing\r\n![Image](muesli-note-image:\(UUID().uuidString))"
        let combined = "## Summary\nDiscussed pricing tiers\n" + original
        try store.updateMeetingManualNotes(id: id, manualNotes: original)
        try store.updateMeetingNotes(id: id, formattedNotes: combined)
        var db: OpaquePointer?
        #expect(sqlite3_open(store.resolvedDatabaseURL.path, &db) == SQLITE_OK)
        // Synthetic fixture only: emulate the pre-column schema.
        #expect(sqlite3_exec(db, "ALTER TABLE meetings DROP COLUMN notes_layout_version", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)
        let reopened = DictationStore(databaseURL: store.resolvedDatabaseURL)
        try reopened.migrateIfNeeded()
        let legacy = try #require(try reopened.meeting(id: id))
        #expect(!legacy.hasSeparateUserNotes)
        #expect(legacy.manualNotes == original)
        #expect(legacy.formattedNotes == combined)
    }

    @Test("legacy serialized meetings decode without the layout marker")
    func legacyMeetingDecoding() throws {
        let legacy = makeMeeting(id: 911, title: "Legacy", manualNotes: "Original")
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(legacy)) as? [String: Any])
        object.removeValue(forKey: "notesLayoutVersion")
        let decoded = try JSONDecoder().decode(MeetingRecord.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(!decoded.hasSeparateUserNotes)
        #expect(decoded.manualNotes == legacy.manualNotes)
        #expect(decoded.formattedNotes == legacy.formattedNotes)
        object["notesLayoutVersion"] = "invalid"
        #expect(try JSONDecoder().decode(MeetingRecord.self, from: JSONSerialization.data(withJSONObject: object)).notesLayoutVersion == 0)
    }

    @Test("unfinished meeting resummary retains current manual notes")
    func unfinishedMeetingUsesManualNotes() {
        let meeting = makeMeeting(id: 913, title: "Draft", formattedNotes: "", status: .failed, manualNotes: "Current draft")
        #expect(MuesliController.manualNotesForResummary(meeting) == "Current draft")
    }

    @Test("startup recovery preserves stale live meetings with notes")
    func startupRecoveryPreservesStaleLiveMeetingWithNotes() throws {
        let store = try makeStore()
        let id = try store.createLiveMeeting(title: "Crashed Draft", calendarEventID: nil, startTime: Date())
        try store.updateMeetingManualNotes(id: id, manualNotes: "Important draft")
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

        controller.recoverStaleLiveMeetings()

        let meeting = try #require(try store.meeting(id: id))
        #expect(meeting.status == .failed)
        #expect(meeting.manualNotes == "Important draft")
    }

    @Test("startup recovery marks empty stale live drafts as failed")
    func startupRecoveryMarksEmptyStaleLiveDraftsFailed() throws {
        let store = try makeStore()
        let id = try store.createLiveMeeting(title: "Empty Draft", calendarEventID: nil, startTime: Date())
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

        controller.recoverStaleLiveMeetings()

        let meeting = try #require(try store.meeting(id: id))
        #expect(meeting.status == .failed)
    }

    @Test("startup recovery uses live transcript checkpoints before failing stale meetings")
    func startupRecoveryUsesLiveTranscriptCheckpoints() throws {
        let store = try makeStore()
        let id = try store.createLiveMeeting(title: "Checkpoint Draft", calendarEventID: nil, startTime: Date())
        try store.appendLiveTranscriptCheckpoints(meetingID: id, entries: [
            LiveTranscriptCheckpointEntry(timestampLabel: "11:45:02", speaker: "Others", startSeconds: 2, endSeconds: 3, text: "The fallback transcript survived.")
        ])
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

        controller.recoverStaleLiveMeetings()

        let meeting = try #require(try store.meeting(id: id))
        #expect(meeting.status == .completed)
        #expect(meeting.notesState == .rawTranscriptFallback)
        #expect(meeting.rawTranscript == "[11:45:02] Others: The fallback transcript survived.")
        #expect(try store.liveTranscriptCheckpointText(meetingID: id) == nil)
    }

    @Test("showMeetingTemplatesManager preserves current meetings context and presents manager")
    func showMeetingTemplatesManagerPresentsManager() {
        let controller = makeController()

        controller.appState.selectedTab = .settings
        controller.appState.meetingsNavigationState = .document(404)
        controller.appState.isMeetingTemplatesManagerPresented = false

        controller.showMeetingTemplatesManager()

        #expect(controller.appState.selectedTab == .meetings)
        #expect(controller.appState.meetingsNavigationState == .document(404))
        #expect(controller.appState.isMeetingTemplatesManagerPresented == true)
    }

    @Test("deleteCustomMeetingTemplate resets default template when deleting the active default")
    func deletingDefaultCustomTemplateResetsDefaultToAuto() {
        let controller = makeController()
        let customTemplate = CustomMeetingTemplate(
            id: "tmpl_customer_followup",
            name: "Customer Follow-Up",
            prompt: "## Summary",
            icon: "person.2.fill"
        )

        controller.updateConfig {
            $0.customMeetingTemplates = [customTemplate]
            $0.defaultMeetingTemplateID = customTemplate.id
        }

        controller.deleteCustomMeetingTemplate(id: customTemplate.id)

        #expect(controller.config.defaultMeetingTemplateID == MeetingTemplates.autoID)
        #expect(controller.appState.config.defaultMeetingTemplateID == MeetingTemplates.autoID)
        #expect(controller.config.customMeetingTemplates.isEmpty)
    }

    @Test("meeting transcription backend selection is independent from dictation backend")
    func meetingTranscriptionBackendSelectionIsIndependent() {
        let controller = makeController()

        controller.selectBackend(.parakeetEnglish)
        controller.selectMeetingTranscriptionBackend(.whisperLargeTurbo, requireDownloaded: false)

        #expect(controller.appState.selectedBackend == .parakeetEnglish)
        #expect(controller.appState.selectedMeetingTranscriptionBackend == .whisperLargeTurbo)
        #expect(controller.appState.config.sttModel == BackendOption.parakeetEnglish.model)
        #expect(controller.appState.config.meetingTranscriptionModel == BackendOption.whisperLargeTurbo.model)
    }

    @Test("selecting Gemma dictation replaces conflicting Gemma cleanup")
    func selectingGemmaDictationReplacesGemmaCleanup() {
        let controller = makeController()
        controller.selectPostProcessorBackend(.gemma4LiteRT)

        #expect(controller.appState.selectedPostProcessorBackend == .gemma4LiteRT)

        controller.selectBackend(.gemma4E2BLiteRT)

        #expect(controller.appState.selectedBackend == .gemma4E2BLiteRT)
        #expect(controller.appState.selectedPostProcessorBackend == .local)
        #expect(controller.appState.config.postProcessorBackend == TranscriptCleanupBackendOption.local.backend)
    }

    @Test("switching to Bodhan disables S1-mini cleanup")
    func switchingToBodhanDisablesS1MiniCleanup() {
        let controller = makeController()
        controller.updateConfig {
            $0.sttBackend = BackendOption.parakeetMultilingual.backend
            $0.sttModel = BackendOption.parakeetMultilingual.model
            $0.activePostProcessorId = PostProcessorOption.s1Mini.id
            $0.enablePostProcessor = true
        }

        controller.selectBackend(.bodhanFlex)

        #expect(controller.appState.config.activePostProcessorId == PostProcessorOption.s1Mini.id)
        #expect(!controller.appState.config.enablePostProcessor)
    }

    @Test("switching from hosted cleanup to local disables incompatible S1-mini cleanup")
    func switchingFromHostedCleanupToLocalDisablesIncompatibleS1MiniCleanup() {
        let controller = makeController()
        controller.updateConfig {
            $0.sttBackend = BackendOption.bodhanFlex.backend
            $0.sttModel = BackendOption.bodhanFlex.model
            $0.postProcessorBackend = LLMBackendOption.chatGPT.backend
            $0.activePostProcessorId = PostProcessorOption.s1Mini.id
            $0.enablePostProcessor = true
        }

        controller.selectPostProcessorBackend(.local)

        #expect(controller.selectedPostProcessorBackend == .local)
        #expect(!controller.appState.config.enablePostProcessor)
    }

    @Test("disconnecting OpenRouter updates future providers without interrupting active dictation")
    func disconnectingOpenRouterFallsBackSafely() throws {
        let supportDirectory = makeSupportDirectory()
        let configStore = makeTestConfigStore(supportDirectory: supportDirectory)
        let credentialStore = makeTestOpenRouterCredentialStore(supportDirectory: supportDirectory)
        let openRouterAuth = OpenRouterAuthManager(
            credentialStore: credentialStore,
            loadData: { _ in throw URLError(.unsupportedURL) },
            openURL: { _ in false },
            environment: { [:] }
        )
        try openRouterAuth.storeManualAPIKey("sk-or-v1-test")
        let controller = MuesliController(
            runtime: RuntimePaths(
                repoRoot: FileManager.default.temporaryDirectory,
                menuIcon: nil,
                appIcon: nil,
                bundlePath: nil
            ),
            configStore: configStore,
            openRouterAuth: openRouterAuth
        )
        controller.updateConfig {
            $0.meetingSummaryBackend = MeetingSummaryBackendOption.openRouter.backend
            $0.postProcessorBackend = LLMBackendOption.openRouter.backend
            $0.quilBackend = LLMBackendOption.openRouter.backend
            $0.quilModel = "openai/gpt-5.4"
            $0.dictationProvider = DictationProvider.openRouter.rawValue
            $0.openRouterDictationModel = "provider/transcribe"
        }
        let recordingSession = DisconnectHostedDictationSessionSpy()
        let finalizingSession = DisconnectHostedDictationSessionSpy()
        controller.installHostedDictationSessionsForTesting(
            recording: recordingSession,
            finalizing: finalizingSession
        )

        #expect(controller.signOutOpenRouter() == nil)

        #expect(!openRouterAuth.isAuthenticated)
        #expect(recordingSession.cancelCount == 0)
        #expect(recordingSession.finishCount == 0)
        #expect(finalizingSession.cancelCount == 0)
        #expect(finalizingSession.finishCount == 0)
        #expect(controller.hostedDictationSessionPresenceForTesting.recording)
        #expect(controller.hostedDictationSessionPresenceForTesting.finalizing)
        #expect(controller.selectedDictationProvider == .local)
        #expect(controller.dictationBackendReadiness == .preparing)
        #expect(controller.selectedMeetingSummaryBackend == .openAI)
        #expect(controller.config.meetingSummaryBackend == MeetingSummaryBackendOption.openAI.backend)
        #expect(controller.selectedPostProcessorBackend == .local)
        #expect(controller.config.postProcessorBackend == TranscriptCleanupBackendOption.local.backend)
        let availableQuillModel = Gemma4LiteRTModel.allCases.first {
            !$0.isCleanupOnly && Gemma4LiteRTModelStore.isAvailableLocally(model: $0)
        }
        #expect(controller.config.quilBackend == TranscriptCleanupBackendOption.gemma4LiteRT.backend)
        #expect(controller.config.quilModel == (availableQuillModel ?? .e2b).repoID)
        if availableQuillModel == nil {
            #expect(!controller.config.enableQuilMode)
        }

        let persisted = configStore.load()
        #expect(persisted.meetingSummaryBackend == MeetingSummaryBackendOption.openAI.backend)
        #expect(persisted.postProcessorBackend == TranscriptCleanupBackendOption.local.backend)
        #expect(persisted.quilBackend == TranscriptCleanupBackendOption.gemma4LiteRT.backend)
        #expect(persisted.quilModel == controller.config.quilModel)
        #expect(persisted.resolvedDictationProvider == .local)
        #expect(persisted.openRouterDictationModel == "provider/transcribe")
    }

    @Test("Settings loads OpenRouter presets before the first picker visit")
    func settingsLoadsOpenRouterPresets() async throws {
        let directory = makeSupportDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = makeTestConfigStore(supportDirectory: directory)
        store.save(AppConfig())
        let probe = OpenRouterCatalogVisibilityProbe()
        let client = OpenRouterModelCatalogClient { request in
            await probe.recordRequest()
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            let data = Data(#"{"data":[{"id":"test/text","name":"Test","context_length":128000,"pricing":{"prompt":"0","completion":"0"},"architecture":{"output_modalities":["text"]}}]}"#.utf8)
            return (data, response)
        }
        let controller = MuesliController(
            runtime: RuntimePaths(repoRoot: directory, menuIcon: nil, appIcon: nil, bundlePath: nil),
            dictationStore: try makeStore(), configStore: store, openRouterModelCatalogClient: client
        )
        let id = "summary_openrouter_model"
        #expect(controller.appState.openRouterSummaryModels.isEmpty)
        _ = try await controller.handleSettingsRequest(.init(.set, id: id, value: "test/text"))
        #expect(try store.readSavedSettings().openRouterModel == "test/text")
        let result = try await controller.handleSettingsRequest(.init(.get, id: id), fromMeetingChat: true)
        let detail = try #require(try JSONSerialization.jsonObject(with: result) as? [String: Any])
        #expect((detail["choices"] as? [[String: Any]])?.first?["id"] as? String == "test/text")
        #expect(await probe.requestCount == 1)
    }

    @Test("OpenRouter transcription catalog stays hidden until authentication")
    func openRouterCatalogRequiresAuthentication() async throws {
        let supportDirectory = makeSupportDirectory()
        let openRouterAuth = OpenRouterAuthManager(
            credentialStore: makeTestOpenRouterCredentialStore(supportDirectory: supportDirectory),
            loadData: { _ in throw URLError(.unsupportedURL) },
            openURL: { _ in false },
            environment: { [:] }
        )
        let probe = OpenRouterCatalogVisibilityProbe()
        let catalogClient = OpenRouterModelCatalogClient { request in
            await probe.recordRequest()
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil
            )!
            let data = Data("""
            {"data":[
              {"id":"provider/asr","name":"Provider ASR","pricing":{},"architecture":{"output_modalities":["transcription"]}}
            ]}
            """.utf8)
            return (data, response)
        }
        let controller = MuesliController(
            runtime: RuntimePaths(
                repoRoot: FileManager.default.temporaryDirectory,
                menuIcon: nil,
                appIcon: nil,
                bundlePath: nil
            ),
            configStore: makeTestConfigStore(supportDirectory: supportDirectory),
            openRouterAuth: openRouterAuth,
            openRouterModelCatalogClient: catalogClient
        )
        controller.appState.openRouterTranscriptionModels = [
            SummaryModelPreset(id: "stale/model", label: "Stale")
        ]
        controller.appState.openRouterTranscriptionCatalogState = .loaded

        controller.loadOpenRouterModels(.transcription, force: true)
        await Task.yield()

        let unauthenticatedRequestCount = await probe.requestCount
        #expect(unauthenticatedRequestCount == 0)
        #expect(!controller.canUseSummaryProvider(.openRouter))
        #expect(controller.appState.openRouterTranscriptionModels.isEmpty)
        #expect(controller.appState.openRouterTranscriptionCatalogState == .idle)

        try openRouterAuth.storeManualAPIKey("sk-or-v1-test")
        controller.updateConfig { _ in }
        #expect(controller.canUseSummaryProvider(.openRouter))
        controller.loadOpenRouterModels(.transcription, force: true)
        await probe.waitForRequest()
        for _ in 0..<100 where controller.appState.openRouterTranscriptionCatalogState != .loaded {
            try? await Task.sleep(for: .milliseconds(10))
        }

        let authenticatedRequestCount = await probe.requestCount
        #expect(authenticatedRequestCount == 1)
        #expect(controller.appState.openRouterTranscriptionModels.map(\.id) == ["provider/asr"])
        #expect(controller.appState.openRouterTranscriptionCatalogState == .loaded)
    }

    @Test("legacy OpenRouter credentials expose the same model controls as stored credentials")
    func legacyOpenRouterCredentialShowsModels() {
        let configDirectory = makeSupportDirectory()
        let authDirectory = makeSupportDirectory()
        let openRouterAuth = OpenRouterAuthManager(
            credentialStore: makeTestOpenRouterCredentialStore(supportDirectory: authDirectory),
            loadData: { _ in throw URLError(.unsupportedURL) },
            openURL: { _ in false },
            environment: { [:] }
        )
        let controller = MuesliController(
            runtime: RuntimePaths(
                repoRoot: FileManager.default.temporaryDirectory,
                menuIcon: nil,
                appIcon: nil,
                bundlePath: nil
            ),
            configStore: makeTestConfigStore(supportDirectory: configDirectory),
            openRouterAuth: openRouterAuth
        )
        controller.updateConfig { $0.openRouterAPIKey = " sk-or-v1-legacy " }

        #expect(!openRouterAuth.isAuthenticated)
        #expect(controller.hostedDictationModelVisibility.shows(.openRouter))
        #expect(controller.canUseSummaryProvider(.openRouter))
    }

    @Test("an older cancelled catalog request cannot overwrite a newer reload")
    func staleOpenRouterCatalogLoadCannotReplaceNewerModels() async throws {
        let supportDirectory = makeSupportDirectory()
        let openRouterAuth = OpenRouterAuthManager(
            credentialStore: makeTestOpenRouterCredentialStore(supportDirectory: supportDirectory),
            loadData: { _ in throw URLError(.unsupportedURL) },
            openURL: { _ in false },
            environment: { [:] }
        )
        try openRouterAuth.storeManualAPIKey("sk-or-v1-first")
        let probe = OpenRouterCatalogRaceProbe()
        let catalogClient = OpenRouterModelCatalogClient { request in
            let result = await probe.load(request)
            return (result.data, result.response)
        }
        let controller = MuesliController(
            runtime: RuntimePaths(
                repoRoot: FileManager.default.temporaryDirectory,
                menuIcon: nil,
                appIcon: nil,
                bundlePath: nil
            ),
            configStore: makeTestConfigStore(supportDirectory: supportDirectory),
            openRouterAuth: openRouterAuth,
            openRouterModelCatalogClient: catalogClient
        )

        controller.loadOpenRouterModels(.transcription, force: true)
        await probe.waitForRequestCount(1)
        #expect(controller.signOutOpenRouter() == nil)

        try openRouterAuth.storeManualAPIKey("sk-or-v1-second")
        controller.loadOpenRouterModels(.transcription, force: true)
        await probe.waitForRequestCount(2)
        await probe.complete(2, modelID: "new/model", name: "New Model")
        for _ in 0..<100 where controller.appState.openRouterTranscriptionCatalogState != .loaded {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(controller.appState.openRouterTranscriptionModels.map(\.id) == ["new/model"])

        await probe.complete(1, modelID: "stale/model", name: "Stale Model")
        await probe.waitForReturn(1)
        for _ in 0..<20 { await Task.yield() }

        #expect(controller.appState.openRouterTranscriptionModels.map(\.id) == ["new/model"])
        #expect(controller.appState.openRouterTranscriptionCatalogState == .loaded)
    }

    @Test("failed OpenRouter credential deletion preserves provider selections")
    func failedOpenRouterDisconnectPreservesSelections() throws {
        let supportDirectory = makeSupportDirectory()
        let configStore = makeTestConfigStore(supportDirectory: supportDirectory)
        let credentialStore = makeTestOpenRouterCredentialStore(supportDirectory: supportDirectory)
        try credentialStore.save(OpenRouterCredential(apiKey: "sk-or-v1-retained", userID: nil))
        let openRouterAuth = OpenRouterAuthManager(
            credentialStore: credentialStore,
            loadData: { _ in throw URLError(.unsupportedURL) },
            openURL: { _ in false },
            environment: { [:] },
            deleteCredential: { throw OpenRouterDisconnectTestError.expected }
        )
        let controller = MuesliController(
            runtime: RuntimePaths(
                repoRoot: FileManager.default.temporaryDirectory,
                menuIcon: nil,
                appIcon: nil,
                bundlePath: nil
            ),
            configStore: configStore,
            openRouterAuth: openRouterAuth
        )
        controller.updateConfig {
            $0.meetingSummaryBackend = MeetingSummaryBackendOption.openRouter.backend
            $0.postProcessorBackend = LLMBackendOption.openRouter.backend
            $0.quilBackend = LLMBackendOption.openRouter.backend
        }

        let error = controller.signOutOpenRouter()

        #expect(error == OpenRouterAuthError.credentialDeletionFailed.errorDescription)
        #expect(openRouterAuth.isAuthenticated)
        #expect(controller.selectedMeetingSummaryBackend == .openRouter)
        #expect(controller.selectedPostProcessorBackend == .hosted(.openRouter))
        #expect(controller.config.quilBackend == LLMBackendOption.openRouter.backend)
    }

    @Test("environment OpenRouter credential survives local disconnect without resetting providers")
    func environmentOpenRouterCredentialPreservesSelections() throws {
        let supportDirectory = makeSupportDirectory()
        let configStore = makeTestConfigStore(supportDirectory: supportDirectory)
        let credentialStore = makeTestOpenRouterCredentialStore(supportDirectory: supportDirectory)
        let openRouterAuth = OpenRouterAuthManager(
            credentialStore: credentialStore,
            loadData: { _ in throw URLError(.unsupportedURL) },
            openURL: { _ in false },
            environment: { ["OPENROUTER_API_KEY": "sk-or-v1-environment"] }
        )
        try openRouterAuth.storeManualAPIKey("sk-or-v1-local")
        let controller = MuesliController(
            runtime: RuntimePaths(
                repoRoot: FileManager.default.temporaryDirectory,
                menuIcon: nil,
                appIcon: nil,
                bundlePath: nil
            ),
            configStore: configStore,
            openRouterAuth: openRouterAuth
        )
        controller.updateConfig {
            $0.meetingSummaryBackend = MeetingSummaryBackendOption.openRouter.backend
            $0.postProcessorBackend = LLMBackendOption.openRouter.backend
            $0.quilBackend = LLMBackendOption.openRouter.backend
        }

        #expect(controller.signOutOpenRouter() == nil)

        #expect(openRouterAuth.isAuthenticated)
        #expect(openRouterAuth.hasEnvironmentCredential)
        #expect(!openRouterAuth.hasStoredCredential)
        #expect(controller.appState.isOpenRouterEnvironmentManaged)
        #expect(controller.selectedMeetingSummaryBackend == .openRouter)
        #expect(controller.selectedPostProcessorBackend == .hosted(.openRouter))
        #expect(controller.config.quilBackend == LLMBackendOption.openRouter.backend)
    }

    @Test("startup repairs a persisted Gemma dictation and cleanup conflict")
    func startupRepairsPersistedGemmaConflict() {
        let configStore = makeTestConfigStore(supportDirectory: makeSupportDirectory())
        var config = AppConfig()
        config.sttBackend = BackendOption.gemma4E2BLiteRT.backend
        config.sttModel = BackendOption.gemma4E2BLiteRT.model
        config.postProcessorBackend = TranscriptCleanupBackendOption.gemma4LiteRT.backend
        config.enablePostProcessor = true
        configStore.save(config)
        let persistedConfig = configStore.load()
        #expect(persistedConfig.sttBackend == BackendOption.gemma4E2BLiteRT.backend)
        #expect(persistedConfig.sttModel == BackendOption.gemma4E2BLiteRT.model)

        let controller = makeController(configStore: configStore)

        #expect(controller.selectedPostProcessorBackend == .local)
        #expect(controller.config.postProcessorBackend == TranscriptCleanupBackendOption.local.backend)
        #expect(!controller.config.enablePostProcessor)
        #expect(controller.selectedBackend == .gemma4E2BLiteRT)
    }

    @Test("updateConfig persists normalized meeting transcription backend")
    func updateConfigPersistsNormalizedMeetingTranscriptionBackend() {
        let controller = makeController()
        let originalConfig = controller.config
        defer {
            controller.updateConfig { config in
                config = originalConfig
            }
        }

        controller.updateConfig {
            $0.sttBackend = BackendOption.parakeetMultilingual.backend
            $0.sttModel = BackendOption.parakeetMultilingual.model
            $0.meetingTranscriptionBackend = BackendOption.medASR.backend
            $0.meetingTranscriptionModel = BackendOption.medASR.model
        }

        #expect(controller.appState.selectedMeetingTranscriptionBackend.supportsMeetingTranscription)
        #expect(controller.appState.config.meetingTranscriptionBackend != BackendOption.medASR.backend)
        #expect(controller.appState.config.meetingTranscriptionModel != BackendOption.medASR.model)
        #expect(controller.config.meetingTranscriptionBackend == controller.appState.selectedMeetingTranscriptionBackend.backend)
        #expect(controller.config.meetingTranscriptionModel == controller.appState.selectedMeetingTranscriptionBackend.model)
    }

    private func makeMeeting(
        id: Int64,
        title: String,
        formattedNotes: String = "## Summary",
        status: MeetingStatus = .completed,
        manualNotes: String = "",
        notesLayoutVersion: Int = 0
    ) -> MeetingRecord {
        MeetingRecord(
            id: id,
            title: title,
            startTime: "2026-03-24 10:00",
            durationSeconds: 1800,
            rawTranscript: "Transcript",
            formattedNotes: formattedNotes,
            wordCount: 42,
            folderID: nil,
            calendarEventID: nil,
            micAudioPath: nil,
            systemAudioPath: nil,
            status: status,
            manualNotes: manualNotes,
            notesLayoutVersion: notesLayoutVersion,
            selectedTemplateID: MeetingTemplates.autoID,
            selectedTemplateName: "Auto",
            selectedTemplateKind: .auto,
            selectedTemplatePrompt: ""
        )
    }
}

@Suite("Meeting browser logic")
struct MeetingBrowserLogicTests {

    @Test("available filters expand with older meeting history")
    func availableFiltersExpandWithHistory() {
        let now = Date(timeIntervalSince1970: 1_710_000_000)
        let calendar = Calendar(identifier: .gregorian)
        let meetings = [
            makeMeeting(id: 1, daysAgo: 40, title: "Oldest"),
            makeMeeting(id: 2, daysAgo: 1, title: "Recent")
        ]

        let filters = MeetingBrowserLogic.availableFilters(for: meetings, now: now, calendar: calendar)

        #expect(filters == [.all, .last2Days, .lastWeek, .last2Weeks, .lastMonth, .last3Months])
    }

    @Test("filtering excludes invalid dates and sorts newest first")
    func filteringNewestFirst() {
        let now = Date(timeIntervalSince1970: 1_710_000_000)
        let calendar = Calendar(identifier: .gregorian)
        let meetings = [
            makeMeeting(id: 1, daysAgo: 10, title: "Too old"),
            makeMeeting(id: 2, daysAgo: 2, title: "Recent A"),
            makeMeeting(id: 3, daysAgo: 1, title: "Recent B"),
            makeMeeting(id: 4, rawDate: "not-a-date", title: "Invalid")
        ]

        let filtered = MeetingBrowserLogic.filteredMeetings(
            from: meetings,
            filter: .lastWeek,
            sort: .newestFirst,
            now: now,
            calendar: calendar
        )

        #expect(filtered.map(\.id) == [3, 2])
    }

    @Test("all filter keeps invalid dates and oldest-first pushes them to the front")
    func allFilterOldestFirst() {
        let now = Date(timeIntervalSince1970: 1_710_000_000)
        let calendar = Calendar(identifier: .gregorian)
        let meetings = [
            makeMeeting(id: 10, daysAgo: 2, title: "Recent"),
            makeMeeting(id: 11, daysAgo: 8, title: "Older"),
            makeMeeting(id: 12, rawDate: "invalid-date", title: "Invalid")
        ]

        let filtered = MeetingBrowserLogic.filteredMeetings(
            from: meetings,
            filter: .all,
            sort: .oldestFirst,
            now: now,
            calendar: calendar
        )

        #expect(filtered.map(\.id) == [12, 11, 10])
    }

    @Test("formatStartTime converts UTC ISO timestamps to the requested timezone")
    func formatStartTimeConvertsUTC() {
        let timeZone = TimeZone(identifier: "America/Los_Angeles")!
        guard let date = MeetingBrowserLogic.parseDate("2025-06-15T19:30:45Z") else {
            Issue.record("Expected ISO timestamp to parse")
            return
        }

        let formatted = MeetingBrowserLogic.formatStartTime(
            "2025-06-15T19:30:45Z",
            locale: Locale(identifier: "en_US"),
            timeZone: timeZone
        )

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let components = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)

        #expect(components.year == 2025)
        #expect(components.month == 6)
        #expect(components.day == 15)
        #expect(components.hour == 12)
        #expect(components.minute == 30)
        #expect(formatted.contains("Jun 15, 2025"))
        #expect(formatted.contains("12:30"))
        #expect(formatted.localizedCaseInsensitiveContains("PM"))
    }

    @Test("local timestamps follow time-zone changes while explicit offsets stay fixed")
    func localDatesFollowTimeZoneChanges() async {
        // Keep process-wide TZ changes isolated from other tests and macOS settings.
        await #expect(processExitsWith: .success) {
            setenv("TZ", "UTC", 1)
            tzset()
            NSTimeZone.resetSystemTimeZone()
            let local = "2025-01-01T12:00:00"
            let absolute = "2025-01-01T12:00:00Z"
            let before = try #require(MeetingBrowserLogic.parseDate(local))
            let fixed = try #require(MeetingBrowserLogic.parseDate(absolute))

            setenv("TZ", "America/Los_Angeles", 1)
            tzset()
            NSTimeZone.resetSystemTimeZone()
            let after = try #require(MeetingBrowserLogic.parseDate(local))
            #expect(after.timeIntervalSince(before) == 8 * 60 * 60)
            #expect(MeetingBrowserLogic.parseDate(absolute) == fixed)
        }
    }

    private static func isoDate(daysAgo: Int, now: Date, calendar: Calendar) -> String {
        let date = calendar.date(byAdding: .day, value: -daysAgo, to: now) ?? now
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    private func makeMeeting(id: Int64, daysAgo: Int, title: String) -> MeetingRecord {
        let now = Date(timeIntervalSince1970: 1_710_000_000)
        let calendar = Calendar(identifier: .gregorian)
        return makeMeeting(
            id: id,
            rawDate: Self.isoDate(daysAgo: daysAgo, now: now, calendar: calendar),
            title: title
        )
    }

    private func makeMeeting(id: Int64, rawDate: String, title: String) -> MeetingRecord {
        MeetingRecord(
            id: id,
            title: title,
            startTime: rawDate,
            durationSeconds: 1800,
            rawTranscript: "Transcript",
            formattedNotes: "## Summary",
            wordCount: 42,
            folderID: nil,
            calendarEventID: nil,
            micAudioPath: nil,
            systemAudioPath: nil,
            selectedTemplateID: MeetingTemplates.autoID,
            selectedTemplateName: "Auto",
            selectedTemplateKind: .auto,
            selectedTemplatePrompt: ""
        )
    }
}
