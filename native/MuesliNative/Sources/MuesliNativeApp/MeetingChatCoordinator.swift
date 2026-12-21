import Foundation
import Observation
import MuesliCore

actor MeetingChatWorker {
    let store: MeetingChatStore
    let retrieval: MeetingChatRetrieval
    private var summaryValidation: (turnID: UUID, sourceVersion: Int64)?
    init(databaseURL: URL) { store = .init(databaseURL: databaseURL); retrieval = .init(databaseURL: databaseURL) }
    func permitsLibrary(sessionID: UUID) throws -> Bool {
        try store.permitsLibrary(sessionID: sessionID)
    }
    func interruptPendingTurns() throws { try store.interruptPendingTurns() }
    func createChat(scope: MeetingChatScope, expectedSourceVersion: Int64? = nil, implicit: Bool = false) throws -> MeetingChatSession { try store.createSession(scope: scope, title: "New chat", expectedSourceVersion: expectedSourceVersion, allowsRequestedMeetingDiscovery: implicit) }
    func updateSession(id: UUID, title: String? = nil, scope: MeetingChatScope? = nil) throws { try store.updateSession(id: id, title: title, scope: scope) }
    func beginTurn(sessionID: UUID?, question: String, scope: MeetingChatScope, config: AppConfig, attemptID: UUID, files: [ChatFileReference] = [], skillTitle: String? = nil, recentScope: MeetingChatScope? = nil, implicitNewSession: Bool = false, expectedSourceVersion: Int64? = nil) throws -> MeetingChatTurn {
        if let sessionID { try validateFileSources(sessionID: sessionID) }
        return try store.beginTurn(sessionID: sessionID, question: question, scope: scope,
            provider: MeetingSummaryBackendOption.resolved(config.meetingSummaryBackend).label,
            model: MeetingTextGenerationClient.model(config), attemptID: attemptID, fileAttachments: files, skillTitle: skillTitle, skillRecentMeetingScope: recentScope, implicitNewSession: implicitNewSession, expectedSourceVersion: expectedSourceVersion)
    }
    func fileReferences(urls: [URL], existing: [ChatFileReference]) throws -> [ChatFileReference] {
        try ChatFileReader.references(urls: urls, existing: existing)
    }
    func setFiles(sessionID: UUID, files: [ChatFileReference]) throws {
        try store.setFileAttachments(sessionID: sessionID, files: files)
    }
    func consumeFiles(sessionID: UUID, matching files: [ChatFileReference]) throws {
        try store.consumeFileAttachments(sessionID: sessionID, matching: files)
    }
    func prepareFiles(_ files: [ChatFileReference], config: AppConfig, question: String,
        budget: MeetingChatContextBudget, sessionID: UUID?, beforeOrdinal: Int? = nil,
        generator: any MeetingTextGenerating, progress: @Sendable (String) async -> Void
    ) async throws -> PreparedChatFiles {
        if let sessionID { try validateFileSources(sessionID: sessionID) }
        return try await ChatPDFProcessing.prepare(files, config: config, question: question, budget: budget,
            sessionID: sessionID ?? UUID(), generator: generator, progress: progress)
    }
    func inheritedDocuments(_ prepared: PreparedChatFiles, turn: MeetingChatTurn) throws -> PreparedChatFiles {
        try validateFileSources(sessionID: turn.sessionID)
        let documents = (turn.fileDependencies ?? turn.fileAttachments ?? []).filter { $0.kind != .image }
        // Dependencies were captured by beginTurn from valid, in-context history.
        // Preserve the image context and rebuild only the document manifest.
        var result = prepared
        if !prepared.documents.isEmpty {
            result.context = result.context.replacingOccurrences(of: try ChatDocumentTools.manifest(prepared.documents), with: "")
        }
        result.documents = documents
        if !documents.isEmpty { result.context += try ChatDocumentTools.manifest(documents) }
        return result
    }

    private var thumbnailCache: [String: (stamp: String, data: Data)] = [:]
    private var thumbnailOrder: [String] = []
    func thumbnail(for file: ChatFileReference) -> Data? {
        do {
            try Task.checkCancellation()
            let stamp = try ChatFileReader.metadataStamp(file)
            if let cached = thumbnailCache[file.id], cached.stamp == stamp { return cached.data }
            thumbnailCache[file.id] = nil; thumbnailOrder.removeAll { $0 == file.id }
            guard let data = try ChatFileReader.thumbnail(file) else { return nil }
            try Task.checkCancellation()
            while thumbnailOrder.count >= 12 { thumbnailCache[thumbnailOrder.removeFirst()] = nil }
            thumbnailOrder.append(file.id); thumbnailCache[file.id] = (stamp, data)
            return data
        } catch {
            thumbnailCache[file.id] = nil; thumbnailOrder.removeAll { $0 == file.id }
            return nil
        }
    }
    private var validatedFileStamps: [String: String] = [:]
    private func validateFileSources(sessionID: UUID, force: Bool = false) throws {
        let turns = try store.turns(sessionID: sessionID)
        var checked = Set<String>(); var invalid = Set<String>()
        for file in turns.filter({ $0.state != .sourceDeleted }).flatMap({ $0.fileDependencies ?? $0.fileAttachments ?? [] }) where checked.insert(file.id).inserted {
            do {
                let stamp = try ChatFileReader.metadataStamp(file)
                if force || validatedFileStamps[file.id] != stamp {
                    try ChatFileReader.validate([file])
                    validatedFileStamps[file.id] = stamp
                }
            }
            catch is CancellationError { throw CancellationError() }
            catch { invalid.insert(file.id) }
        }
        try store.invalidateFileSources(sessionID: sessionID, ids: invalid)
    }
    func restartTurn(id: UUID, config: AppConfig) throws -> MeetingChatTurn? {
        try store.restartTurn(id: id, provider: MeetingSummaryBackendOption.resolved(config.meetingSummaryBackend).label, model: MeetingTextGenerationClient.model(config))
    }
    func setTurnState(id: UUID, state: MeetingChatTurnState, error: String? = nil, attemptID: UUID?) throws {
        try store.setTurnState(id: id, state: state, error: error, attemptID: attemptID)
    }
    func deleteChats(ids: Set<UUID>) throws { try store.deleteSessions(ids: ids) }
    /// History for the sidebar/index plus the requested conversation, read off the main actor.
    func history(selecting sessionID: UUID?) throws -> MeetingChatHistorySnapshot {
        if let sessionID { try validateFileSources(sessionID: sessionID) }
        let sessions = try store.sessions()
        let hasChatHistory = try store.hasChatHistory()
        let turns = try sessionID.flatMap { id in sessions.contains { $0.id == id } ? id : nil }
            .map { try store.turns(sessionID: $0) } ?? []
        return .init(sessions: sessions, hasChatHistory: hasChatHistory, turns: turns)
    }
    func validateClientTurnFiles(_ id: UUID) throws -> UUID? {
        guard let turn = try store.currentTurn(id) else { throw MeetingChatError.missingSession }
        try validateFileSources(sessionID: turn.sessionID)
        return turn.attemptID
    }
    func hasCompletedAnswer(sessionID: UUID) throws -> Bool {
        try store.turns(sessionID: sessionID).contains { $0.state == .completed && $0.originalAnswer != nil }
    }
    func saveDraft(turnID: UUID, text: String) throws { try store.saveDraft(turnID: turnID, text: text) }
    func warmIndex() throws { try retrieval.prepareIndex() }
    func choices() throws -> [MeetingChatSourceChoice] { try store.sourceChoices() }
    func source(_ id: Int64) throws -> MeetingChatSourceSnapshot? { try store.sourceSnapshots(scope: .init(selection: .meetings([id]))).first }
    func rollingSummary(for turn: MeetingChatTurn) throws -> MeetingChatRollingSummary? {
        try store.rollingSummary(before: turn)
    }
    func saveRollingSummary(_ text: String, coveredTurns: [MeetingChatTurn], turn: MeetingChatTurn) throws -> Bool {
        try store.saveRollingSummary(text: text, coveredTurns: coveredTurns, for: turn)
    }
    func evidence(for turn: MeetingChatTurn) throws -> (MeetingChatEvidence, [MeetingChatTurn]) {
        try Task.checkCancellation()
        try validateFileSources(sessionID: turn.sessionID)
        if turn.fileDependencies?.isEmpty == false {
            guard let current = try store.turns(sessionID: turn.sessionID).first(where: { $0.id == turn.id }),
                  current.state.isPending, current.attemptID == turn.attemptID else { throw ChatFileError.unavailable }
        }
        let context = try store.historyContext(before: turn)
        let history = context.turns
        // Prior conversation can be transformed without re-reading meetings. Start with
        // no source packet and let the model explicitly search the current scope if it
        // needs new facts. Removing a meeting affects retrieval, not validated history.
        let explicitlyEmpty: Bool
        if case .meetings(let ids) = turn.scope.selection { explicitlyEmpty = ids.isEmpty } else { explicitlyEmpty = false }
        let hasAttachedMeetings: Bool
        if case .meetings(let ids) = turn.scope.selection { hasAttachedMeetings = !ids.isEmpty } else { hasAttachedMeetings = false }
        if !hasAttachedMeetings || turn.skillTitle != nil || !history.isEmpty || turn.fileAttachments?.isEmpty == false {
            let eligible = explicitlyEmpty ? [] : try store.sourceChoices().filter { source in
                switch turn.scope.selection {
                case .all: break
                case .folder(let id): if source.folderID != id { return false }
                case .meetings(let ids): if !ids.contains(source.id) { return false }
                }
                return (turn.scope.startDate == nil || source.startDate >= turn.scope.startDate!) &&
                    (turn.scope.endDateExclusive == nil || source.startDate < turn.scope.endDateExclusive!)
            }
            let evidence = MeetingChatEvidence(scope: turn.scope, passages: [], dependencies: context.dependencies,
                coverage: .init(eligibleMeetingCount: eligible.count, evidenceMeetingCount: 0, isPartialRecap: false))
            try store.attachEvidence(turnID: turn.id, dependencies: context.dependencies, attemptID: turn.attemptID)
            return (evidence, history)
        }
        // Supply relevant context from an explicitly selected source. Additional retrieval is model-directed.
        let evidence = try retrieval.retrieve(question: turn.question, scope: turn.scope, priorQuestions: history.map(\.question), includeScopeContext: true)
        try store.attachEvidence(turnID: turn.id, dependencies: evidence.dependencies, attemptID: turn.attemptID)
        return (evidence, history)
    }
    func execute(_ call: MeetingChatToolCall, turn: MeetingChatTurn, evidence: MeetingChatEvidence, nextSourceKey: Int, native: Bool = false) throws -> (MeetingChatEvidence, Int, Int, Int?) {
        try Task.checkCancellation()
        guard try store.dependenciesAreCurrent(evidence.dependencies) else { throw MeetingChatError.sourceChanged }
        let incoming: [MeetingChatPassage]
        var eligibleCount = evidence.coverage.eligibleMeetingCount
        var incomingIsPartialRecap = false
        var nextPage: Int?
        switch call {
        case .settings, .library, .readSkill, .mcp: throw MeetingChatError.invalidResponse
        case .findMeetings(let query):
            guard let scope = query.intersecting(turn.skillRecentMeetingScope ?? turn.scope) else {
                return (evidence, nextSourceKey, 0, nil)
            }
            let result = try store.discoverMeetings(in: scope, title: query.title, limit: query.limit, asOf: Date())
            incoming = result.passages
            incomingIsPartialRecap = result.hasMore
            eligibleCount = max(eligibleCount, incoming.count)
        case .document: throw MeetingChatError.invalidResponse // Dispatched to the attempt-owned document reader.
        case .search(let query, let filter):
            var permitted = turn.skillRecentMeetingScope ?? turn.scope
            var filterDependencies: [MeetingChatDependency] = []
            if let filter {
                guard let range = filter.intersecting(permitted) else { return (evidence, nextSourceKey, 0, nil) }
                permitted = range
                if filter.restrictToLatest || !filter.title.isEmpty {
                    let matches = try store.discoverMeetings(in: range, title: filter.title, limit: filter.limit, asOf: Date())
                    permitted.selection = .meetings(matches.passages.map(\.meetingID))
                    filterDependencies = matches.passages.map { .init(meetingID: $0.meetingID, revision: $0.revision) }
                    incomingIsPartialRecap = matches.hasMore
                }
            }
            let retrieved = try retrieval.retrieve(question: query, scope: permitted)
            guard try store.dependenciesAreCurrent(filterDependencies) else { throw MeetingChatError.sourceChanged }
            eligibleCount = retrieved.coverage.eligibleMeetingCount
            incoming = retrieved.passages
            incomingIsPartialRecap = incomingIsPartialRecap || retrieved.coverage.isPartialRecap
        case .browse:
            let permitted = try store.permitsLibrary(sessionID: turn.sessionID) ? (turn.skillRecentMeetingScope ?? turn.scope) : turn.scope
            let retrieved = try retrieval.retrieve(question: turn.question, scope: permitted, broadRecap: true)
            eligibleCount = retrieved.coverage.eligibleMeetingCount
            incoming = retrieved.passages
            incomingIsPartialRecap = retrieved.coverage.isPartialRecap
        case .read(let key):
            guard let passage = evidence.passages.first(where: { $0.sourceKey == key }),
                let snapshot = try scopedSource(passage.meetingID, scope: turn.skillRecentMeetingScope ?? turn.scope), snapshot.revision == passage.revision else { throw MeetingChatError.sourceChanged }
            // The capability is an issued source marker, never a model-supplied meeting ID.
            if passage.kind == .title {
                incoming = Array(MeetingChatPassages.extract(from: snapshot).prefix(4))
                break
            }
            let sameKind = MeetingChatPassages.extract(from: snapshot).filter { $0.kind == passage.kind }
            guard let index = sameKind.firstIndex(where: { $0.id == passage.id }) else { throw MeetingChatError.sourceChanged }
            incoming = Array(sameKind[max(0, index - 2)...min(sameKind.count - 1, index + 2)])
        case .readMeeting(let meetingID, let page):
            let issued = evidence.passages.contains { $0.meetingID == meetingID }
            let library = try store.permitsLibrary(sessionID: turn.sessionID)
            let permittedScope = (issued || library) ? (turn.skillRecentMeetingScope ?? turn.scope) : turn.scope
            guard let snapshot = try scopedSource(meetingID, scope: permittedScope) else { throw MeetingChatError.sourceChanged }
            let pageResult = try Self.meetingPage(snapshot, page: page, byteLimit: native ? 40_000 : 6_000)
            incoming = pageResult.passages
            nextPage = pageResult.nextPage
            incomingIsPartialRecap = nextPage != nil || page > 0
        }
        var result = evidence
        var selected: [MeetingChatPassage] = []
        var seen = Set<String>(); var bytes = 0
        var nextKey = nextSourceKey
        var omittedForBudget = false
        // An empty refinement does not erase evidence already gathered.
        for var passage in incoming + evidence.passages {
            guard seen.insert(passage.id).inserted else { continue }
            passage.sourceKey = evidence.passages.first(where: { $0.id == passage.id })?.sourceKey ?? "S\(nextKey)"
            let size = MeetingChatPassages.promptByteCount(passage)
            guard bytes + size <= (native ? 200_000 : 10_000) else {
                // A native tool result must never quietly discard earlier pages
                // or claim to have read a full page that the model cannot see.
                if native { throw MeetingChatError.promptTooLarge }
                omittedForBudget = true; continue
            }
            if !evidence.passages.contains(where: { $0.id == passage.id }) { nextKey += 1 }
            bytes += size; selected.append(passage)
        }
        result.passages = selected
        result.dependencies = Array(Set(evidence.dependencies + selected.map { .init(meetingID: $0.meetingID, revision: $0.revision) }))
        result.coverage.eligibleMeetingCount = eligibleCount
        result.coverage.evidenceMeetingCount = Set(selected.map(\.meetingID)).count
        // A focused search need not match every eligible meeting. Preserve the
        // retriever's completeness assessment and record actual packet eviction.
        result.coverage.isPartialRecap = evidence.coverage.isPartialRecap || incomingIsPartialRecap || omittedForBudget
        // Attach before the next network call so deletion invalidates every source already disclosed.
        try store.attachEvidence(turnID: turn.id, dependencies: result.dependencies, attemptID: turn.attemptID)
        return (result, nextKey, incoming.count, nextPage)
    }
    private func scopedSource(_ id: Int64, scope: MeetingChatScope) throws -> MeetingChatSourceSnapshot? {
        if case .meetings(let ids) = scope.selection, !ids.contains(id) { return nil }
        let selected = MeetingChatScope(selection: .meetings([id]), startDate: scope.startDate, endDateExclusive: scope.endDateExclusive)
        guard let snapshot = try store.sourceSnapshots(scope: selected).first else { return nil }
        if case .folder(let folderID) = scope.selection, snapshot.folderID != folderID { return nil }
        return snapshot
    }
    /// Stable pages cover every source kind in original order with exact ranges.
    /// Page boundaries reserve room for issued source markers before serialization.
    static func meetingPage(_ source: MeetingChatSourceSnapshot, page: Int, byteLimit: Int = 40_000) throws -> (passages: [MeetingChatPassage], nextPage: Int?) {
        guard (0..<10_000).contains(page) else { throw MeetingChatError.invalidResponse }
        var currentPage = 0
        var selected: [MeetingChatPassage] = []
        var bytes = 0
        for passage in MeetingChatPassages.extract(from: source) {
            try Task.checkCancellation()
            let size = MeetingChatPassages.promptByteCount(passage) + 16
            guard size <= byteLimit else { throw MeetingChatError.promptTooLarge }
            if bytes + size > byteLimit {
                if currentPage == page { return (selected, page + 1) }
                currentPage += 1
                bytes = 0
            }
            if currentPage == page { selected.append(passage) }
            bytes += size
        }
        guard currentPage == page else { throw MeetingChatError.invalidResponse }
        return (selected, nil)
    }
    func canPublishSummary(turn: MeetingChatTurn) throws -> Bool {
        try validateFileSources(sessionID: turn.sessionID)
        guard let current = try store.turns(sessionID: turn.sessionID).first(where: { $0.id == turn.id }),
              current.state.isPending, current.attemptID == turn.attemptID else { return false }
        let version = try store.sourceMutationVersion()
        if summaryValidation?.turnID == turn.id, summaryValidation?.sourceVersion == version { return true }
        guard try store.dependenciesAreCurrent(store.dependencies(turnID: turn.id)) else { return false }
        summaryValidation = (turn.id, version)
        return true
    }
    func titleContext(turn: MeetingChatTurn) throws -> (question: String, answer: String)? {
        try validateFileSources(sessionID: turn.sessionID)
        guard let session = try store.sessions().first(where: { $0.id == turn.sessionID }),
              session.titleIsAutomatic == true, session.generatedTitleTurnID == nil,
              session.scope == (turn.composerScopeAtSend ?? turn.scope), turn.ordinal >= session.contextStartOrdinal,
              let latest = try store.turns(sessionID: turn.sessionID).last,
              latest.id == turn.id, latest.attemptID == turn.attemptID, latest.state == .completed,
              let answer = latest.originalAnswer,
              try store.dependenciesAreCurrent(store.dependencies(turnID: turn.id)) else { return nil }
        return (latest.question, answer)
    }
    func saveTitle(turn: MeetingChatTurn, title: String) throws -> Bool {
        try validateFileSources(sessionID: turn.sessionID)
        guard let attemptID = turn.attemptID else { return false }
        return try store.updateTitleIfAutomatic(turnID: turn.id, attemptID: attemptID, title: title)
    }
    func finish(turn: MeetingChatTurn, answer: MeetingChatAnswer, dependencies: [MeetingChatDependency], isDraft: Bool, documentCoverage: [ChatDocumentCoverage] = []) throws -> MeetingChatTurn? {
        try validateFileSources(sessionID: turn.sessionID, force: true)
        guard try store.finishTurn(turnID: turn.id, steeringMessages: turn.steeringMessages, answer: answer.markdown, citations: answer.citations, dependencies: dependencies, coverage: answer.coverage, isDraft: isDraft, attemptID: turn.attemptID, documentCoverage: documentCoverage.isEmpty ? nil : documentCoverage),
              let saved = try store.currentTurn(turn.id), saved.state == .completed, saved.attemptID == turn.attemptID else { return nil }
        return saved
    }
}

struct MeetingChatHistorySnapshot: Sendable {
    let sessions: [MeetingChatSession]
    let hasChatHistory: Bool
    let turns: [MeetingChatTurn]
}

/// A rename or delete awaiting the worker. The row stays visible but inert until it settles.
enum MeetingChatPendingMutation: Equatable {
    case renaming, deleting
}

@MainActor @Observable
final class MeetingChatCoordinator {
    let store: MeetingChatStore
    @ObservationIgnored private let worker: MeetingChatWorker
    @ObservationIgnored private let settingsService: (@MainActor (ChatSettingsCall) async throws -> Data)?
    @ObservationIgnored private let generator: any MeetingTextGenerating
    @ObservationIgnored private var filePreparation: (id: UUID, task: Task<PreparedChatFiles, Error>)?
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var titleTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var titleAttempts: [UUID: UUID] = [:]
    @ObservationIgnored private var initialization: Task<Void, Never>?
    /// Each history read gets a generation; only the newest may publish, so a slow
    /// read for an earlier selection can never revert later navigation.
    @ObservationIgnored private var historyGeneration = 0
    @ObservationIgnored private var historyLoad: Task<Void, Never>?
    @ObservationIgnored private var activitySessionID: UUID?
    private var selectionVersion = UUID()
    private(set) var sessions: [MeetingChatSession] = []
    private(set) var hasChatHistory = false
    private(set) var turns: [MeetingChatTurn] = []
    /// The conversation whose turns `turns` holds; differs from the selection while it loads.
    private(set) var turnsSessionID: UUID?
    private var historyReadFailed = false
    private(set) var pendingChatMutations: [UUID: MeetingChatPendingMutation] = [:]
    var isLoadingConversation: Bool { selectedSessionID != nil && turnsSessionID != selectedSessionID }
    private(set) var selectedSessionID: UUID?
    @ObservationIgnored private var privacyGeneration = 0
    private(set) var activeRequestID: UUID?
    private(set) var activeTurnID: UUID?
    private(set) var activeSessionID: UUID?
    private(set) var turnControl: ChatTurnControl?
    var canSteerSelection: Bool {
        activeTurnID != nil && activeSessionID == selectedSessionID && turnControl?.closed == false
    }
    private(set) var phase = "" {
        didSet {
            if !phase.isEmpty, oldValue != phase, turnControl?.attemptID == activeRequestID {
                turnControl?.record(.phase, phase)
            }
        }
    }
    private(set) var activities: [MeetingChatActivity] = []
    private(set) var reasoningIsStreaming = false
    private(set) var reasoningSummaries: [String] = []
    private(set) var activityTurnID: UUID?
    private var fileDrafts: [UUID?: [ChatFileReference]] = [:]
    // Keep recovery references privately while preparation is running, rather
    // than showing a submitted attachment as an unsent composer selection.
    private var submittedFileDraft: (requestID: UUID, sessionID: UUID?)?
    private(set) var isPreparingFiles = false
    var composerFiles: [ChatFileReference] {
        if let submittedFileDraft, submittedFileDraft.sessionID == selectedSessionID { return [] }
        return fileDrafts[selectedSessionID] ?? sessions.first(where: { $0.id == selectedSessionID })?.fileAttachments ?? []
    }
    func fileThumbnail(_ file: ChatFileReference) async -> Data? { await worker.thumbnail(for: file) }
    func attachFiles(_ urls: [URL]) async {
        guard !isBusy, !isUpdatingChat, !isPreparingFiles else { return }
        let key = selectedSessionID; let version = selectionVersion; let existing = composerFiles
        isPreparingFiles = true
        defer { isPreparingFiles = false }
        do {
            let files = try await worker.fileReferences(urls: urls, existing: existing)
            guard key == selectedSessionID, version == selectionVersion, !Task.isCancelled else { return }
            if let key { try await worker.setFiles(sessionID: key, files: files) }
            guard key == selectedSessionID, version == selectionVersion, !Task.isCancelled else { return }
            fileDrafts[key] = files
            if key == nil, !files.isEmpty, draftScope != MeetingChatScopePolicy.empty { draftScopeWasChosen = true }
            errorMessage = nil
        } catch {
            if key == selectedSessionID, version == selectionVersion { errorMessage = error.localizedDescription }
        }
    }
    func removeFile(_ id: String) async {
        guard !isBusy, !isUpdatingChat, !isPreparingFiles else { return }
        let key = selectedSessionID; let version = selectionVersion
        let files = composerFiles.filter { $0.id != id }
        isPreparingFiles = true
        defer { isPreparingFiles = false }
        do {
            if let key { try await worker.setFiles(sessionID: key, files: files) }
            guard key == selectedSessionID, version == selectionVersion else { return }
            fileDrafts[key] = files; errorMessage = nil
        } catch {
            if key == selectedSessionID, version == selectionVersion { errorMessage = error.localizedDescription }
        }
    }
    private var composerDrafts: [UUID?: String] = [:]
    private var composerEditVersion = UUID()
    private var untitledComposerUndoIdentity = UUID()
    private var composerUndoIdentities: [UUID: UUID] = [:]
    private var mcpDrafts: [UUID: MeetingChatMCPSelection] = [:]
    var composerMCPSelection: MeetingChatMCPSelection? {
        get { mcpDrafts[composerUndoIdentity] }
        set { mcpDrafts[composerUndoIdentity] = newValue }
    }
    var composerUndoIdentity: UUID {
        guard let id = selectedSessionID else { return untitledComposerUndoIdentity }
        return composerUndoIdentities[id] ?? id
    }
    private func finishUntitledDraftTransfer(to sessionID: UUID) {
        composerUndoIdentities[sessionID] = untitledComposerUndoIdentity
        untitledComposerUndoIdentity = UUID()
        draftScope = MeetingChatScopePolicy.empty
        draftScopeWasChosen = false
        draftHadExplicitScope = false
    }
    var composerDraft: String {
        get { composerDrafts[selectedSessionID] ?? "" }
        set {
            if let selection = composerMCPSelection, selection.inlineRange != nil {
                composerMCPSelection = selection.afterEdit(from: composerDraft, to: newValue)
            }
            composerDrafts[selectedSessionID] = newValue; composerEditVersion = UUID()
            // A nonempty general draft is protected by prepareContextualDraft's content
            // guards. Once cleared, it should follow the next note like a fresh draft.
            if selectedSessionID == nil, !newValue.isEmpty, draftScope != MeetingChatScopePolicy.empty { draftScopeWasChosen = true }
        }
    }
    /// Text drafts in other conversations are still in memory. Existing-chat
    /// file references are already persisted; only untitled attachments are transient.
    var hasUnsentComposerContent: Bool {
        composerDrafts.values.contains { !$0.isEmpty } || !(fileDrafts[nil] ?? []).isEmpty
    }
    var errorMessage: String?
    var scrollAnchors: [UUID: UUID] = [:]
    private(set) var sourceMutationVersion: Int64 = 0
    private(set) var sourceChoices: [MeetingChatSourceChoice] = []
    private var draftScope = MeetingChatScopePolicy.empty
    private var draftScopeWasChosen = false
    private var draftHadExplicitScope = false
    var scopeForRecentMeetingRequest: MeetingChatScope {
        if let selectedSessionID {
            guard let session = sessions.first(where: { $0.id == selectedSessionID }) else { return MeetingChatScopePolicy.empty }
            if session.scope == MeetingChatScopePolicy.empty, session.allowsRequestedMeetingDiscovery == true { return .init(selection: .all) }
            return session.scope
        }
        if !draftHadExplicitScope, scope == MeetingChatScopePolicy.empty {
            // An implicit general draft can query saved history within its captured scope.
            return .init(selection: .all)
        }
        return scope
    }
    var scope: MeetingChatScope { sessions.first { $0.id == selectedSessionID }?.scope ?? draftScope }

    /// Return to the index without discarding per-conversation drafts or stopping a response.
    func showIndex() {
        selectionVersion = UUID()
        selectedSessionID = nil
        turns = []; turnsSessionID = nil
        errorMessage = nil
    }

    /// Opening a composer is not a persisted conversation. The first send registers it.
    func startDraft(scope: MeetingChatScope? = nil) {
        guard !isBusy, !isUpdatingChat else { return }
        selectionVersion = UUID()
        selectedSessionID = nil
        turns = []; turnsSessionID = nil
        draftScope = scope ?? MeetingChatScopePolicy.empty
        draftHadExplicitScope = scope != nil
        draftScopeWasChosen = scope != nil
        fileDrafts[nil] = []
        composerDraft = ""
        mcpDrafts[untitledComposerUndoIdentity] = nil
        untitledComposerUndoIdentity = UUID()
        errorMessage = nil
    }

    /// Browsing notes may seed an unused draft, never retarget an existing conversation.
    func prepareMeetingDraft(id: Int64) {
        guard selectedSessionID == nil, composerDraft.isEmpty, composerFiles.isEmpty, !isBusy, !isUpdatingChat else { return }
        draftScope = .init(selection: .meetings([id]))
        draftScopeWasChosen = true
    }
    /// Only an unused, implicit draft follows the visible page. Explicit picks,
    /// typed questions, attached files and existing conversations keep their scope.
    func prepareContextualDraft(scope: MeetingChatScope) {
        guard selectedSessionID == nil, !draftScopeWasChosen, composerDraft.isEmpty,
              composerFiles.isEmpty, !isBusy, !isUpdatingChat else { return }
        draftScope = scope
    }

    func editComposerDraft(_ text: String, pageScope: MeetingChatScope) {
        // A native edit can arrive before SwiftUI delivers the page-change callback.
        if composerDraft.isEmpty && !text.isEmpty { prepareContextualDraft(scope: pageScope) }
        composerDraft = text
    }
    var isBusy: Bool { activeRequestID != nil }
    private(set) var isUpdatingChat = false

    init(databaseURL: URL, generator: any MeetingTextGenerating = MeetingTextGenerationClient(),
         settingsService: (@MainActor (ChatSettingsCall) async throws -> Data)? = nil) {
        self.settingsService = settingsService
        store = .init(databaseURL: databaseURL); worker = .init(databaseURL: databaseURL); self.generator = generator
        reload()
        sourceMutationVersion = (try? store.sourceMutationVersion()) ?? 0
        let worker = worker
        initialization = Task {
            do { try await worker.interruptPendingTurns(); await refreshHistory() }
            catch { errorMessage = "Could not recover meeting chat history." }
        }
        Task {
            await initialization?.value
            do { sourceChoices = try await worker.choices() }
            catch { errorMessage = "Could not prepare meeting search. Retry by asking a question." }
        }
    }
    /// Synchronous read for construction and source invalidation, where deleted evidence must
    /// disappear before the caller returns. Navigation and chat mutations use `refreshHistory`.
    func reload() {
        // This read is newer than any worker read still in flight.
        historyGeneration &+= 1
        let requested = selectedSessionID
        do {
            let sessions = try store.sessions()
            let hasChatHistory = try store.hasChatHistory()
            let turns = try requested.flatMap { id in sessions.contains { $0.id == id } ? id : nil }
                .map { try store.turns(sessionID: $0) } ?? []
            publishHistory(.init(sessions: sessions, hasChatHistory: hasChatHistory, turns: turns), requested: requested)
        } catch { failHistoryLoad(requested: requested) }
    }
    /// Reads history on the worker and returns once the newest scheduled read has published.
    func refreshHistory() async {
        scheduleHistoryReload()
        await settleHistory()
    }
    private func settleHistory() async {
        var observed = -1
        while observed != historyGeneration {
            observed = historyGeneration
            await historyLoad?.value
        }
    }
    private func scheduleHistoryReload() {
        historyGeneration &+= 1
        let generation = historyGeneration
        let requested = selectedSessionID
        let worker = worker
        historyLoad = Task { [weak self] in
            let snapshot: MeetingChatHistorySnapshot?
            do { snapshot = try await worker.history(selecting: requested) } catch { snapshot = nil }
            guard let self, self.historyGeneration == generation else { return }
            if let snapshot { self.publishHistory(snapshot, requested: requested) }
            else { self.failHistoryLoad(requested: requested) }
        }
    }
    private func publishHistory(_ snapshot: MeetingChatHistorySnapshot, requested: UUID?) {
        sessions = snapshot.sessions
        hasChatHistory = snapshot.hasChatHistory
        let sessionIDs = Set(sessions.map(\.id))
        composerDrafts = composerDrafts.filter { $0.key == nil || sessionIDs.contains($0.key!) }
        // Navigation that moved on without a read keeps its own (already reset) turns.
        guard selectedSessionID == requested else { return }
        historyReadFailed = false
        if errorMessage == Self.historyReadError || errorMessage == Self.previousAnswersReadError { errorMessage = nil }
        if let id = requested, sessionIDs.contains(id) { turns = snapshot.turns; turnsSessionID = id }
        else { selectedSessionID = nil; turns = []; turnsSessionID = nil }
    }
    private func failHistoryLoad(requested: UUID?) {
        // Index/new-draft navigation may intentionally skip another read. An error
        // from the conversation we left must not appear in that new composer.
        guard selectedSessionID == requested else { return }
        historyReadFailed = true
        errorMessage = Self.historyReadError
        // End the loading state; the conversation stays selected so the user can retry.
        if turnsSessionID != requested { turns = []; turnsSessionID = requested }
    }
    @discardableResult
    func createChat(scope: MeetingChatScope, implicit: Bool = false) async -> UUID? {
        guard !isUpdatingChat else { return nil }
        isUpdatingChat = true
        defer { isUpdatingChat = false }
        let version = UUID(); selectionVersion = version
        do {
            let expectedSourceVersion = try store.sourceMutationVersion()
            await initialization?.value
            guard selectionVersion == version, !Task.isCancelled else { return nil }
            let session = try await worker.createChat(scope: scope, expectedSourceVersion: expectedSourceVersion, implicit: implicit)
            if selectionVersion == version { showCreatedSession(session.id); errorMessage = nil }
            await refreshHistory()
            return session.id
        } catch { errorMessage = error.localizedDescription; return nil }
    }
    /// A session registered moments ago has no turns, so it is shown without a load.
    private func showCreatedSession(_ id: UUID) {
        selectedSessionID = id; turns = []; turnsSessionID = id
    }
    /// Selection is immediate; the conversation's turns load on the worker. Drafts and scope
    /// are keyed by selection and remain available while it loads.
    func selectChat(id: UUID) {
        guard pendingChatMutations[id] != .deleting else { return }
        selectionVersion = UUID(); errorMessage = nil
        if selectedSessionID != id {
            selectedSessionID = id
            turns = []; turnsSessionID = nil
        }
        scheduleHistoryReload()
    }
    @discardableResult
    func setScope(_ newScope: MeetingChatScope) async -> UUID? {
        guard MeetingChatScopePolicy.validDates(newScope) else {
            errorMessage = MeetingChatScopePolicy.invalidDatesMessage
            return nil
        }
        if selectedSessionID == nil {
            guard let id = await createChat(scope: newScope) else { return nil }
            adoptUntitledComposerDraft(sessionID: id)
            return id
        }
        guard let id = selectedSessionID, !isUpdatingChat else { return nil }
        isUpdatingChat = true
        defer { isUpdatingChat = false }
        do { try await worker.updateSession(id: id, scope: newScope); await refreshHistory(); return id }
        catch { errorMessage = error.localizedDescription; return nil }
    }
    /// Composer attachments are an explicit scope, never a hint that can widen retrieval.
    @discardableResult
    func addMeetingToScope(id: Int64) async -> Bool {
        await updateMeetingAttachment(id: id, adding: true)
    }
    @discardableResult
    func removeMeetingFromScope(id: Int64) async -> Bool {
        await updateMeetingAttachment(id: id, adding: false)
    }
    private func updateMeetingAttachment(id: Int64, adding: Bool) async -> Bool {
        guard !isBusy, !isUpdatingChat else { return false }
        let target = selectedSessionID
        let expectedSourceVersion: Int64
        do { expectedSourceVersion = try store.sourceMutationVersion() }
        catch { errorMessage = error.localizedDescription; return false }
        let version = selectionVersion
        var attached: [Int64] = []
        if case .meetings(let ids) = scope.selection { attached = ids }
        if !adding && !attached.contains(id) { return false }
        var newScope = scope
        if adding {
            if !attached.contains(id) { attached.append(id) }
            // A chosen meeting must not remain hidden behind an old date filter.
            newScope.startDate = nil; newScope.endDateExclusive = nil
        } else { attached.removeAll { $0 == id } }
        newScope.selection = .meetings(attached)
        isUpdatingChat = true
        defer { isUpdatingChat = false }
        await initialization?.value
        guard selectionVersion == version, !Task.isCancelled else { return false }
        do {
            if adding {
                guard let source = try await worker.source(id),
                      !(source.transcript + source.manualNotes + source.generatedNotes).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    errorMessage = "This meeting is no longer available for chat."
                    return false
                }
            }
            guard selectionVersion == version, !Task.isCancelled else { return false }
            if let target {
                try await worker.updateSession(id: target, scope: newScope)
            } else {
                let session = try await worker.createChat(scope: newScope, expectedSourceVersion: expectedSourceVersion)
                // Preserve the untitled composer's latest edits while registration awaits.
                if selectionVersion == version {
                    composerDrafts[session.id] = composerDrafts[nil]
                    composerDrafts[nil] = nil
                    if let files = fileDrafts.removeValue(forKey: nil) {
                        fileDrafts[session.id] = files
                        try await worker.setFiles(sessionID: session.id, files: files)
                    }
                    guard selectionVersion == version, !Task.isCancelled else { return false }
                    finishUntitledDraftTransfer(to: session.id)
                    showCreatedSession(session.id)
                }
            }
            await refreshHistory()
            guard selectionVersion == version, !Task.isCancelled else { return false }
            errorMessage = nil
            return true
        } catch {
            if selectionVersion == version { errorMessage = error.localizedDescription }
            return false
        }
    }
    func applyPreparedPrompt(_ prompt: MeetingChatPreparedPrompt) async -> Bool {
        let editVersion = composerEditVersion
        let target: UUID?
        if prompt.scope != scope {
            guard let id = await setScope(prompt.scope) else { return false }
            target = id
        } else { target = selectedSessionID }
        guard selectedSessionID == target else { return false }
        // setScope already transfers any edits made during registration.
        guard composerEditVersion == editVersion else { return false }
        composerDraft = prompt.text
        return true
    }
    /// One rename or delete per chat at a time; repeats while the worker is busy are ignored.
    func renameChat(id: UUID, title: String) async {
        guard pendingChatMutations[id] == nil else { return }
        pendingChatMutations[id] = .renaming
        defer { pendingChatMutations[id] = nil }
        cancelTitle(sessionID: id)
        do { try await worker.updateSession(id: id, title: title); await refreshHistory() } catch { errorMessage = error.localizedDescription }
    }
    private static let historyReadError = "Could not load meeting chat history."
    private static let previousAnswersReadError = "Could not read this chat’s previous answers. Please retry. Your question is still in the composer."
    private static let emptyScopeMessage = "Attach a meeting or choose All saved meetings before sending. Your question is still in the composer."
    var needsMeetingSelection: Bool { errorMessage == Self.emptyScopeMessage }
    var mcpStore: MCPConnectionStore { .init(supportDirectory: store.databaseURL.deletingLastPathComponent()) }

    func send(question: String, config: AppConfig, isDraft: Bool = false, contextWindowTokens: Int? = nil, mcpSelection: MeetingChatMCPSelection? = nil) async {
        guard !isBusy, !isUpdatingChat, !isPreparingFiles else { return }
        let mcp: MeetingChatMCP?
        do { mcp = try mcpSelection.map { try MeetingChatMCP(name: $0.name, store: mcpStore, expectedRevision: $0.revision) } }
        catch { errorMessage = error.localizedDescription; return }
        let files = composerFiles
        let entered = question.trimmingCharacters(in: .whitespacesAndNewlines)
        let question = entered.isEmpty && !files.isEmpty ? "Describe the attached files." : entered
        guard !question.isEmpty else { return }
        guard question.count <= 2_000 else { errorMessage = MeetingChatError.questionTooLong.localizedDescription; return }
        let invocation = MuesliSkillInvocation(draft: question, catalog: MuesliHistoryTask.catalog(custom: config.customMeetingTemplates))
        let requestScope = scope
        let composerScope = scope
        let recentScope = scopeForRecentMeetingRequest
        guard MeetingChatScopePolicy.validDates(requestScope) else {
            errorMessage = MeetingChatScopePolicy.invalidDatesMessage
            return
        }
        var explicitlyEmpty = false
        if case .meetings(let ids) = requestScope.selection, ids.isEmpty { explicitlyEmpty = true }
        // Turns decide whether an empty selection is a valid follow-up. When they have not
        // loaded yet, the worker answers below after the request is reserved.
        let historyLoaded = turnsSessionID == selectedSessionID && (selectedSessionID == nil || !historyReadFailed)
        if mcp == nil, recentScope == MeetingChatScopePolicy.empty, invocation == nil, files.isEmpty, explicitlyEmpty, historyLoaded,
           !turns.contains(where: { $0.state == .completed && $0.originalAnswer != nil }) {
            errorMessage = Self.emptyScopeMessage
            return
        }
        let requestID = UUID()
        activeRequestID = requestID; phase = "Saving question"
        reasoningSummaries = []; activityTurnID = nil
        let draftKey = selectedSessionID; let submittedDraft = composerDraft
        if !files.isEmpty { submittedFileDraft = (requestID, draftKey) }
        activeSessionID = draftKey
        defer {
            if submittedFileDraft?.requestID == requestID { submittedFileDraft = nil }
            if activeRequestID == requestID, tasks[requestID] == nil {
                activeRequestID = nil; activeTurnID = nil; activeSessionID = nil; phase = ""
            }
        }
        if mcp == nil, recentScope == MeetingChatScopePolicy.empty, invocation == nil, files.isEmpty, explicitlyEmpty, !historyLoaded, let draftKey {
            do {
                let answered = try await worker.hasCompletedAnswer(sessionID: draftKey)
                guard activeRequestID == requestID, !Task.isCancelled else { return }
                guard answered else { errorMessage = Self.emptyScopeMessage; return }
            } catch {
                guard activeRequestID == requestID, !Task.isCancelled else { return }
                errorMessage = Self.previousAnswersReadError
                return
            }
        }
        await initialization?.value
        guard activeRequestID == requestID, !Task.isCancelled else { return }
        let prepared: PreparedChatFiles?
        do {
            if files.isEmpty { prepared = nil }
            else {
                phase = "Preparing attachments"
                let worker = worker
                let budget = MeetingChatContextBudget(config: config, contextWindowTokens: contextWindowTokens)
                let generator = generator
                let task = Task { try await worker.prepareFiles(files, config: config, question: question,
                    budget: budget, sessionID: draftKey, generator: generator, progress: { [weak self] message in
                        await MainActor.run {
                            guard let self, self.activeRequestID == requestID else { return }
                            self.phase = message
                        }
                    }) }
                filePreparation = (requestID, task)
                defer { if filePreparation?.id == requestID { filePreparation = nil } }
                prepared = try await task.value
            }
        } catch {
            guard activeRequestID == requestID, !Task.isCancelled else { return }
            errorMessage = Self.failureMessage(error)
            return
        }
        guard activeRequestID == requestID, !Task.isCancelled else { return }
        var requestSessionID = draftKey
        var submittedDraftKey = draftKey
        if requestSessionID == nil {
            guard selectedSessionID == nil else { return }
            requestSessionID = await createChat(scope: composerScope, implicit: !draftHadExplicitScope && composerScope == MeetingChatScopePolicy.empty)
            if let id = requestSessionID {
                submittedDraftKey = id
                // An implicit first send turns the untitled composer into this chat.
                // Move its latest text, including edits or a Stop during registration.
                adoptUntitledComposerDraft(sessionID: id)
            }
        }
        guard activeRequestID == requestID, !Task.isCancelled, let id = requestSessionID else { return }
        activeSessionID = id
        do {
            let requestConfig = config
            let savingGeneration = privacyGeneration
            try await worker.setFiles(sessionID: id, files: files)
            // Stop preserves the submitted turn as stopped; a privacy transition discards it.
            guard savingGeneration == privacyGeneration, !Task.isCancelled else { return }
            let turn = try await worker.beginTurn(sessionID: id, question: question, scope: requestScope, config: requestConfig, attemptID: requestID, files: files, skillTitle: invocation?.skill.title, recentScope: recentScope)
            guard activeRequestID == requestID, !Task.isCancelled else {
                try? await worker.setTurnState(id: turn.id, state: .stopped, attemptID: requestID)
                await refreshHistory(); return
            }
            activeTurnID = turn.id
            guard activeRequestID == requestID, !Task.isCancelled else {
                try? await worker.setTurnState(id: turn.id, state: .stopped, attemptID: requestID)
                await refreshHistory(); return
            }
            // An accepted send is an undo boundary even if the user started a new draft while saving.
            mcpDrafts[composerUndoIdentities[id] ?? id] = nil
            composerUndoIdentities[id] = UUID()
            if composerDrafts[submittedDraftKey] == submittedDraft, submittedDraft.trimmingCharacters(in: .whitespacesAndNewlines) == question { composerDrafts[submittedDraftKey] = nil }
            fileDrafts[id] = []
            // Launch takes request ownership before the history read yields.
            errorMessage = nil; launch(turn, config: requestConfig, isDraft: isDraft, contextWindowTokens: contextWindowTokens, preparedAttachments: prepared, mcp: mcp)
            // Persistence and immutable turn references are separate: follow-ups
            // retain valid history without resending or reprocessing this file.
            do { try await worker.consumeFiles(sessionID: id, matching: files) }
            catch { if activeRequestID == requestID { errorMessage = error.localizedDescription } }
            // Publish the already-persisted turn without waiting behind retrieval.
            // launch first owns cancellation if observation triggers Stop here.
            if selectedSessionID == id, turnsSessionID == id, !turns.contains(where: { $0.id == turn.id }) {
                turns.append(turn)
            }
            await refreshHistory()
        } catch {
            guard activeRequestID == requestID else { return }
            if let turnID = activeTurnID { try? await worker.setTurnState(id: turnID, state: .failed, error: error.localizedDescription, attemptID: requestID) }
            guard activeRequestID == requestID else { return }
            activeRequestID = nil; activeTurnID = nil; activeSessionID = nil; phase = ""
            errorMessage = error.localizedDescription; await refreshHistory()
        }
    }
    /// Registration may finish after refresh invalidated its selection ownership.
    /// Only the session actually showing the composer may take its unsent text.
    func adoptUntitledComposerDraft(sessionID: UUID) {
        guard selectedSessionID == sessionID, composerDrafts[sessionID] == nil else { return }
        composerDrafts[sessionID] = composerDrafts[nil]
        composerDrafts[nil] = nil
        if let files = fileDrafts.removeValue(forKey: nil) { fileDrafts[sessionID] = files }
        finishUntitledDraftTransfer(to: sessionID)
        if submittedFileDraft?.requestID == activeRequestID { submittedFileDraft?.sessionID = sessionID }
    }
    func retry(turnID: UUID, config: AppConfig, contextWindowTokens: Int? = nil) async {
        guard !isBusy, !isUpdatingChat else { return }
        guard let previous = turns.first(where: { $0.id == turnID }), previous.sessionID == selectedSessionID else { return }
        let draftID = composerUndoIdentity
        let selection = composerMCPSelection
        let mcp: MeetingChatMCP?
        do { mcp = try selection.map { try MeetingChatMCP(name: $0.name, store: mcpStore, expectedRevision: $0.revision) } }
        catch { errorMessage = error.localizedDescription; return }
        if mcp == nil, previous.skillTitle == nil, (previous.skillRecentMeetingScope ?? previous.scope) == MeetingChatScopePolicy.empty, previous.fileAttachments?.isEmpty != false, case .meetings(let ids) = previous.scope.selection, ids.isEmpty,
           !turns.contains(where: { $0.ordinal < previous.ordinal && $0.state == .completed && $0.originalAnswer != nil }) {
            errorMessage = "This question had no meetings attached. Attach a meeting or choose All saved meetings, then send the question again."
            return
        }
        let reservation = UUID(); activeRequestID = reservation; phase = "Saving question"
        reasoningSummaries = []; activityTurnID = nil
        activeSessionID = turns.first(where: { $0.id == turnID })?.sessionID
        defer {
            if activeRequestID == reservation { activeRequestID = nil; activeSessionID = nil; phase = "" }
        }
        do {
            let requestConfig = config
            guard let turn = try await worker.restartTurn(id: turnID, config: requestConfig) else {
                if activeRequestID == reservation { activeRequestID = nil; phase = "" }; return
            }
            guard activeRequestID == reservation, !Task.isCancelled else {
                try? await worker.setTurnState(id: turn.id, state: .stopped, attemptID: turn.attemptID)
                await refreshHistory(); return
            }
            if mcpDrafts[draftID] == selection { mcpDrafts[draftID] = nil }
            errorMessage = nil
            launch(turn, config: requestConfig, isDraft: turn.isDraft, contextWindowTokens: contextWindowTokens, attemptKind: .retry, mcp: mcp)
            await refreshHistory()
        } catch {
            if activeRequestID == reservation { activeRequestID = nil; phase = ""; errorMessage = error.localizedDescription }
        }
    }
    /// Start from an explicit client request without selecting a thread or touching a UI draft.
    func startClientTurn(question: String, sessionID: UUID?, meetingIDs: [Int64]?, config: AppConfig,
                         contextWindowTokens: Int?, mcpServer: String? = nil) async throws -> MeetingChatTurn {
        let mcp = try mcpServer.map { try MeetingChatMCP(name: $0, store: mcpStore) }
        guard !isBusy, !isUpdatingChat else { throw ChatServiceError("A turn is already running.") }
        let text = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 2_000 else { throw MeetingChatError.questionTooLong }
        let expectedSourceVersion = sessionID == nil ? try store.sourceMutationVersion() : nil
        let request = UUID()
        activeRequestID = request
        defer { if activeRequestID == request && tasks[request] == nil { activeRequestID = nil } }
        await initialization?.value
        guard activeRequestID == request else { throw CancellationError() }
        let skill = MuesliSkillInvocation(draft: text, catalog: MuesliHistoryTask.catalog(custom: config.customMeetingTemplates))
        guard skill?.skill.requiresQuery != true || skill?.prompt.isEmpty == false else { throw ChatServiceError("Add a topic after the skill tag.") }
        let scope: MeetingChatScope
        let implicit: Bool
        if let sessionID {
            guard meetingIDs == nil, let thread = try await worker.history(selecting: sessionID).sessions.first(where: { $0.id == sessionID }) else { throw MeetingChatError.missingSession }
            scope = thread.scope
            implicit = thread.allowsRequestedMeetingDiscovery == true
        } else {
            scope = .init(selection: .meetings(meetingIDs ?? []))
            implicit = meetingIDs == nil
        }
        guard MeetingChatScopePolicy.validDates(scope) else { throw ChatServiceError(MeetingChatScopePolicy.invalidDatesMessage) }
        let discovery = scope == MeetingChatScopePolicy.empty && implicit
        if mcp == nil, !discovery, scope == MeetingChatScopePolicy.empty {
            guard let sessionID, try await worker.hasCompletedAnswer(sessionID: sessionID) else { throw ChatServiceError(Self.emptyScopeMessage) }
        }
        guard activeRequestID == request else { throw CancellationError() }
        let turn = try await worker.beginTurn(sessionID: sessionID, question: text, scope: scope, config: config,
            attemptID: request, skillTitle: skill?.skill.title, recentScope: discovery ? .init(selection: .all) : scope,
            implicitNewSession: implicit, expectedSourceVersion: expectedSourceVersion)
        guard activeRequestID == request else {
            try await worker.setTurnState(id: turn.id, state: .stopped, attemptID: request)
            throw CancellationError()
        }
        launch(turn, config: config, isDraft: false, contextWindowTokens: contextWindowTokens, mcp: mcp)
        scheduleHistoryReload()
        return turn
    }

    func stopForClient(turnID: UUID, attemptID: UUID) async throws -> @Sendable () throws -> ChatTurnStatus {
        guard activeTurnID == turnID, activeRequestID == attemptID else {
            throw ChatServiceError("The requested attempt is no longer active.")
        }
        cancelActiveTurn()
        defer { scheduleHistoryReload() }
        try await worker.setTurnState(id: turnID, state: .stopped, attemptID: attemptID)
        return try await prepareStatusForClient(turnID: turnID, expectedAttemptID: attemptID)
    }

    func prepareStatusForClient(turnID: UUID, expectedAttemptID: UUID? = nil) async throws -> @Sendable () throws -> ChatTurnStatus {
        let attempt = try await worker.validateClientTurnFiles(turnID)
        if let expectedAttemptID, attempt != expectedAttemptID { throw ChatServiceError("This attempt was replaced.") }
        let live = activeRequestID == attempt && activeTurnID == turnID
        let phase = live ? self.phase : nil
        let control = turnControl
        let events = control?.attemptID == attempt ? control?.events ?? [] : []
        let preview = live && control?.attemptID == attempt && control?.answerPreview.isEmpty == false ? control?.answerPreview : nil

        // Resolve the persisted answer in the socket handler after the last actor hop.
        // Deletion can commit while file validation or the coordinator handoff is suspended.
        return { [store] in
            guard let turn = try store.currentTurn(turnID) else { throw MeetingChatError.missingSession }
            guard turn.attemptID == attempt else { throw ChatServiceError("This attempt was replaced.") }
            return ChatTurnStatus(turn, phase: turn.state.isPending ? phase : nil,
                events: turn.state == .sourceDeleted ? [] : events,
                partialAnswer: turn.state.isPending ? preview : nil)
        }
    }

    private func launch(_ turn: MeetingChatTurn, config: AppConfig, isDraft: Bool, contextWindowTokens: Int? = nil, preparedAttachments: PreparedChatFiles? = nil, attemptKind: AnalyticsValue = .initial, mcp: MeetingChatMCP? = nil) {
        cancelTitle(sessionID: turn.sessionID)
        let requestID = turn.attemptID ?? UUID(); activeRequestID = requestID; activeTurnID = turn.id; activeSessionID = turn.sessionID; phase = "Finding meeting context"
        let control = ChatTurnControl(requestID, updates: turn.steeringMessages ?? [])
        turnControl = control
        activities = []; reasoningSummaries = []; reasoningIsStreaming = false; activityTurnID = turn.id; activitySessionID = turn.sessionID
        let worker = worker; let unpreparedGenerator = generator
        let scope: AnalyticsValue
        switch turn.scope.selection {
        case .all: scope = .all
        case .folder: scope = .selected
        case .meetings(let ids): scope = ids.isEmpty ? .none : .selected
        }
        let analytics = AnalyticsAttempt(.chat, fields: [.scope: scope, .attempt_kind: attemptKind], model: .summary(config))
        for file in turn.fileAttachments ?? [] { analytics.usedChatSource(.init(file.kind)) }
        tasks[requestID] = Task {
            var analyticsOutcome: AnalyticsOutcome = .cancelled
            defer { analytics.finish(analyticsOutcome) }
            defer {
                if let mcp { Task { await mcp.session.close() } }
                control.close()
                tasks.removeValue(forKey: requestID)
                if activeRequestID == requestID { activeRequestID = nil; activeTurnID = nil; activeSessionID = nil; phase = ""; reasoningIsStreaming = false }
                scheduleHistoryReload()
            }
            do {
                phase = "Checking model capabilities"
                let generator = try await unpreparedGenerator.preparedForChat(config: config)
                try Task.checkCancellation()
                guard activeRequestID == requestID else { return }
                let budget = MeetingChatContextBudget(config: config, contextWindowTokens: generator.chatContextTokens(config: config) ?? contextWindowTokens)
                var attachments: PreparedChatFiles
                if let preparedAttachments { attachments = preparedAttachments }
                else {
                    phase = "Preparing attachments"
                    attachments = try await worker.prepareFiles(turn.fileAttachments ?? [], config: config, question: turn.question,
                        budget: budget, sessionID: turn.sessionID, beforeOrdinal: turn.ordinal, generator: generator,
                        progress: { [weak self] message in
                            await MainActor.run {
                                guard let self, self.activeRequestID == requestID else { return }
                                self.phase = message
                            }
                        })
                }
                attachments = try await worker.inheritedDocuments(attachments, turn: turn)
                let documentTools = ChatDocumentTools(files: attachments.documents,
                    supportsVision: [.chatGPT, .openAI, .openRouter, .anthropic, .gemini].contains(MeetingSummaryBackendOption.resolved(config.meetingSummaryBackend)),
                    maximumTextBytes: min(256_000, max(256, budget.maximumInputTokens * 3 / 4)), analytics: analytics)
                let (evidence, history) = try await worker.evidence(for: turn)
                if !evidence.passages.isEmpty { analytics.usedChatSource(.meeting) }
                let savedSummary = try await worker.rollingSummary(for: turn)
                let plan = budget.plan(history: history, existingSummaryThroughOrdinal: savedSummary?.throughOrdinal)
                var rollingSummary = savedSummary?.text
                if !plan.olderTurns.isEmpty || rollingSummary.map({ MeetingChatContextBudget.estimateTokens($0) > budget.summaryTokens }) == true {
                    phase = "Updating conversation memory"
                    rollingSummary = try await budget.summarize(olderTurns: plan.olderTurns, previousSummary: rollingSummary,
                        config: config, sessionID: turn.sessionID, generator: generator, validateContext: {
                            guard try await worker.canPublishSummary(turn: turn) else { throw MeetingChatError.sourceChanged }
                        })
                    try Task.checkCancellation()
                    guard activeRequestID == requestID, let summary = rollingSummary else { return }
                    let through = plan.olderTurns.last?.ordinal ?? savedSummary?.throughOrdinal ?? -1
                    let covered = history.filter { $0.ordinal <= through }
                    guard try await worker.saveRollingSummary(summary, coveredTurns: covered, turn: turn) else { throw MeetingChatError.sourceChanged }
                }
                try Task.checkCancellation()
                guard activeRequestID == requestID else { return }
                let skill = turn.skillTitle == nil ? nil : MuesliSkillInvocation(draft: turn.question, catalog: MuesliHistoryTask.catalog(custom: config.customMeetingTemplates))?.skill
                if turn.skillTitle != nil, skill == nil { throw ChatSkillError.unavailable }
                phase = "Writing answer"
                var nextSourceKey = (evidence.passages.compactMap { Int($0.sourceKey.dropFirst()) }.max() ?? 0) + 1
                let candidate = turn.scope == MeetingChatScopePolicy.empty && turn.skillRecentMeetingScope?.selection == .all
                let generalChat = candidate ? try await worker.permitsLibrary(sessionID: turn.sessionID) : false
                let library = generalChat ? ChatLibraryTools(turn: turn, databaseURL: worker.store.databaseURL, analytics: analytics) : nil
                var lastHistoryCursor: String?
                var historyPages = 0
                let (answer, finalEvidence) = try await MeetingChatClient.run(question: turn.question,
                    evidence: evidence, history: plan.recentTurns, config: config, sessionID: turn.sessionID, generator: generator, skill: skill,
                    skillCatalog: MuesliHistoryTask.catalog(custom: config.customMeetingTemplates),
                    discovery: (turn.skillRecentMeetingScope ?? turn.scope) != MeetingChatScopePolicy.empty, library: generalChat, settings: settingsService != nil, mcp: mcp,
                    validateContext: {
                        guard try await worker.canPublishSummary(turn: turn) else { throw MeetingChatError.sourceChanged }
                    }, execute: { call, current in
                        try Task.checkCancellation()
                        if case .settings(let operation) = call {
                            guard let settingsService = self.settingsService else { throw MeetingChatHarnessError.toolProtocol }
                            guard try await worker.canPublishSummary(turn: turn), self.activeRequestID == requestID else {
                                throw MeetingChatError.sourceChanged
                            }
                            try Task.checkCancellation()
                            let output: String
                            do {
                                let data = try await settingsService(operation)
                                output = String(decoding: data, as: UTF8.self)
                            } catch let failure as MuesliSettings.Failure {
                                output = String(decoding: try JSONEncoder().encode(["error": failure.localizedDescription]), as: UTF8.self)
                            }
                            return MeetingChatToolResult(evidence: current, documentOutput: output, hasSettingsContext: true)
                        }
                        if case .mcp(let name, let arguments) = call {
                            guard let mcp, self.activeRequestID == requestID, try await worker.canPublishSummary(turn: turn) else { throw MeetingChatError.sourceChanged }
                            return try await mcp.execute(name: name, arguments: arguments, evidence: current)
                        }
                        if case .library(let operation) = call {
                            guard let library else { throw MeetingChatHarnessError.toolProtocol }
                            let result = try await library.execute(operation, evidence: current)
                            lastHistoryCursor = result.nextHistoryCursor
                            if self.activeRequestID == requestID, let index = self.activities.indices.last {
                                let prefix = historyPages > 1 ? "Page \(historyPages) · " : ""
                                self.activities[index].output = result.activitySummary.map { prefix + $0 }
                            }
                            return result
                        }
                        if case .readSkill(let id) = call {
                            guard let chosen = MuesliHistoryTask.catalog(custom: config.customMeetingTemplates).first(where: { $0.id == id }) else { throw ChatSkillError.unavailable }
                            let instructions = try chosen.loadInstructions()
                            return .init(evidence: current, documentOutput: instructions)
                        }
                        if case .document(let request) = call {
                            let result = try await documentTools.execute(request)
                            if self.activeRequestID == requestID, let index = self.activities.indices.last {
                                self.activities[index].output = "Attachment content returned"
                            }
                            return MeetingChatToolResult(evidence: current, documentOutput: result.output, images: result.images)
                        }
                        analytics.usedChatSource(.meeting)
                        let (result, next, count, nextPage) = try await worker.execute(call, turn: turn, evidence: current, nextSourceKey: nextSourceKey, native: generator.supportsNativeTools(config: config))
                        nextSourceKey = next
                        if self.activeRequestID == requestID, let index = self.activities.indices.last {
                            self.activities[index].output = "\(count) passages returned · \(result.coverage.evidenceMeetingCount) meetings in the current source packet"
                        }
                        return MeetingChatToolResult(evidence: result, matchedPassageCount: count, nextPage: nextPage)
                    }, activity: { call, completed in
                        guard self.activeRequestID == requestID else { return }
                        self.reasoningIsStreaming = false
                        let title = call.activityTitle(connection: mcp?.connection.id)
                        control.record(completed ? .toolFinished : .toolStarted, title)
                        if completed {
                            if let index = self.activities.indices.last { self.activities[index].state = .completed }
                            self.phase = "Writing answer"
                        } else {
                            let detail: String
                            if case .document(let request) = call {
                                detail = (attachments.documents.first { $0.id == request.fileID }?.name ?? "Attachment") + " · " + request.detail
                            } else { detail = call.detail }
                            if case .library(.more(let cursor)) = call, cursor == lastHistoryCursor,
                               let index = self.activities.indices.last {
                                historyPages += 1
                                self.activities[index].state = .running
                            } else {
                                historyPages = 1
                                self.activities.append(.init(title: title, detail: detail, state: .running))
                            }
                            lastHistoryCursor = nil
                            self.phase = title
                        }
                    }, progress: { phase in
                        guard self.activeRequestID == requestID else { return }
                        self.reasoningIsStreaming = false
                        self.phase = phase
                    }, control: control, rollingSummary: rollingSummary, contextBudget: budget, attachments: attachments, reasoningSummary: { [weak self] iteration, summary in
                        guard let self, self.activeRequestID == requestID, !Task.isCancelled else { return }
                        // Summaries contain meeting data too. Check persisted invalidation before
                        // displaying a delta, even when the UI has not yet refreshed after deletion.
                        let valid = (try? await worker.canPublishSummary(turn: turn)) == true
                        guard self.activeRequestID == requestID, !Task.isCancelled else { return }
                        guard valid else { self.reasoningSummaries = []; self.stop(); return }
                        while self.reasoningSummaries.count <= iteration { self.reasoningSummaries.append("") }
                        self.reasoningIsStreaming = true
                        self.reasoningSummaries[iteration] = summary
                        self.phase = "Preparing answer"
                    })
                try Task.checkCancellation()
                guard activeRequestID == requestID else { return }
                var completed = turn
                completed.steeringMessages = control.updates.isEmpty ? nil : control.updates
                guard let saved = try await worker.finish(turn: completed, answer: answer, dependencies: finalEvidence.dependencies, isDraft: isDraft, documentCoverage: attachments.documentCoverage) else { throw MeetingChatError.sourceChanged }
                guard activeRequestID == requestID, !Task.isCancelled else { return }
                if selectedSessionID == saved.sessionID, let index = turns.firstIndex(where: { $0.id == saved.id && $0.state.isPending }) {
                    turns[index] = saved
                }
                analyticsOutcome = answer.insufficientEvidence ? .partial : .success
                if !answer.insufficientEvidence { scheduleTitle(turn: completed, config: config) }
            } catch {
                control.clearPreview()
                analyticsOutcome = Task.isCancelled || error is CancellationError ? .cancelled : .failed
                guard activeRequestID == requestID else { return }
                let stopped = Task.isCancelled || error is CancellationError
                let message = stopped ? nil : Self.failureMessage(error)
                reasoningIsStreaming = false
                for index in activities.indices where activities[index].state == .running {
                    activities[index].state = stopped ? .cancelled : .failed
                    activities[index].error = message
                }
                try? await worker.setTurnState(id: turn.id, state: stopped ? .stopped : .failed, error: message, attemptID: turn.attemptID)
            }
        }
    }
    private func cancelTitle(sessionID: UUID) {
        titleTasks.removeValue(forKey: sessionID)?.cancel()
        titleAttempts.removeValue(forKey: sessionID)
    }
    private func scheduleTitle(turn: MeetingChatTurn, config: AppConfig) {
        cancelTitle(sessionID: turn.sessionID)
        let token = UUID(); titleAttempts[turn.sessionID] = token
        let worker = worker; let generator = generator
        titleTasks[turn.sessionID] = Task { [weak self] in
            defer {
                if let self, self.titleAttempts[turn.sessionID] == token {
                    self.titleTasks.removeValue(forKey: turn.sessionID)
                    self.titleAttempts.removeValue(forKey: turn.sessionID)
                }
            }
            do {
                guard let exchange = try await worker.titleContext(turn: turn) else { return }
                try Task.checkCancellation()
                let request = try MeetingChatClient.conversationTitleRequest(question: exchange.question, answer: exchange.answer, config: config, sessionID: turn.sessionID)
                guard let raw = try await generator.generateConversationTitle(request),
                      let title = MeetingChatClient.validatedConversationTitle(raw) else { return }
                try Task.checkCancellation()
                guard let self, self.titleAttempts[turn.sessionID] == token else { return }
                if try await worker.saveTitle(turn: turn, title: title) { await self.refreshHistory() }
            } catch {
                // A title is optional metadata. Keep the provisional title and completed answer.
            }
        }
    }
    func waitForTitles() async { while let task = titleTasks.values.first { await task.value } }

    static func failureMessage(_ error: Error) -> String {
        if error is ChatFileError || error is ChatPDFProcessingError || error is GemmaMeetingChatError { return error.localizedDescription }
        if error is ChatSkillError || error is TimeTurnerRecapError { return error.localizedDescription }
        if error is MeetingChatError || error is MeetingChatHarnessError || error is MeetingTextGenerationError || error is MeetingNativeToolTransportError { return error.localizedDescription }
        if error is MeetingChatContextBudget.SummaryError { return "Could not fit conversation memory into this model’s context budget. Try again or choose a model with a larger context window. Your conversation is still saved." }
        if error is ChatGPTAuthError { return "Your ChatGPT connection needs attention. Sign in again in AI Settings, then retry." }
        if case let ChatGPTResponsesError.backendFailed(status, _) = error {
            switch status {
            case 401, 403: return "ChatGPT could not authorize this request. Sign in again in AI Settings, then retry."
            case 429: return "ChatGPT has reached a usage or rate limit. Wait and retry, or choose another provider in AI Settings."
            case 400, 404, 422: return "ChatGPT rejected this request. Check the selected model and reasoning level in AI Settings, then retry."
            case 500...599: return "ChatGPT is temporarily unavailable. Please retry shortly."
            default: return "ChatGPT could not complete this request (HTTP \(status)). Please retry or check AI Settings."
            }
        }
        if let network = error as? URLError {
            if network.code == .timedOut { return "The meeting AI connection timed out. Please retry." }
            return "Could not connect to meeting AI. Check your internet connection and retry."
        }
        return "Meeting AI request failed. Please retry or check your connection settings."
    }
    func discardForPrivacyTransition() {
        turnControl?.close()
        turnControl = nil
        mcpDrafts.removeAll()
        privacyGeneration &+= 1
        activeRequestID = nil
        activeTurnID = nil
        activeSessionID = nil
        submittedFileDraft = nil
        filePreparation?.task.cancel()
        filePreparation = nil
        for task in tasks.values { task.cancel() }
        for task in titleTasks.values { task.cancel() }
        initialization?.cancel(); historyLoad?.cancel()
        tasks.removeAll(); titleTasks.removeAll()
        sessions = []; turns = []; turnsSessionID = nil
    }

    func stop() {
        let turnID = activeTurnID, attemptID = activeRequestID
        cancelActiveTurn()
        guard let turnID, let attemptID else { return }
        let cleanupID = UUID()
        tasks[cleanupID] = Task {
            defer { tasks.removeValue(forKey: cleanupID); scheduleHistoryReload() }
            try? await worker.setTurnState(id: turnID, state: .stopped, attemptID: attemptID)
        }
    }

    private func cancelActiveTurn() {
        turnControl?.close()
        submittedFileDraft = nil
        filePreparation?.task.cancel(); filePreparation = nil
        reasoningIsStreaming = false
        reasoningSummaries = []; activityTurnID = nil
        guard let id = activeRequestID else { return }
        tasks[id]?.cancel()
        if let turnID = activeTurnID, let index = turns.firstIndex(where: { $0.id == turnID && $0.state.isPending }) {
            turns[index].state = .stopped
        }
        activeRequestID = nil; activeTurnID = nil; activeSessionID = nil; phase = ""
    }
    func deleteChat(id: UUID) async {
        await deleteChats(ids: [id])
    }
    func deleteChats(ids: Set<UUID>) async {
        guard !ids.isEmpty, ids.allSatisfy({ pendingChatMutations[$0] == nil }) else { return }
        for id in ids {
            pendingChatMutations[id] = .deleting
            cancelTitle(sessionID: id)
        }
        defer { for id in ids { pendingChatMutations[id] = nil } }
        if let activitySessionID, ids.contains(activitySessionID) {
            reasoningSummaries = []; activityTurnID = nil
        }
        if let activeSessionID, ids.contains(activeSessionID) { stop() }
        do {
            try await worker.deleteChats(ids: ids)
            for id in ids {
                composerDrafts[id] = nil
                fileDrafts[id] = nil
                mcpDrafts[composerUndoIdentities[id] ?? id] = nil
                composerUndoIdentities[id] = nil
                scrollAnchors[id] = nil
            }
            await refreshHistory()
        } catch { errorMessage = error.localizedDescription }
    }
    func saveDraft(turnID: UUID, text: String) async {
        do { try await worker.saveDraft(turnID: turnID, text: text); await refreshHistory() } catch { errorMessage = error.localizedDescription }
    }
    func refreshChoices() async { do { sourceChoices = try await worker.choices() } catch { errorMessage = error.localizedDescription } }
    func source(_ id: Int64) async -> MeetingChatSourceSnapshot? { try? await worker.source(id) }
    func waitForIdle() async {
        await initialization?.value
        while let task = tasks.values.first { await task.value }
        await settleHistory()
    }
    func refreshForSourceChanges() {
        guard let version = try? store.sourceMutationVersion(), version != sourceMutationVersion else { return }
        turnControl?.clearPreview()
        sourceMutationVersion = version
        // Invalidate setup ownership too: there may not be a turn/session ID yet.
        selectionVersion = UUID()
        if activeRequestID != nil, activeTurnID == nil { stop() }
        for sessionID in Array(titleTasks.keys) { cancelTitle(sessionID: sessionID) }
        reasoningSummaries = []; activityTurnID = nil
        if let sessionID = activeSessionID, let turnID = activeTurnID {
            let current = try? store.turns(sessionID: sessionID).first { $0.id == turnID }
            if current == nil || current?.state == .sourceDeleted { stop() }
        }
        reload()
        Task { await refreshChoices() }
    }
}
