import SwiftUI
import MuesliCore

enum MeetingDocumentMode: Hashable {
    case userNotes
    case notes
    case transcript
}

enum MeetingNotesSource {
    case summary
    case manual
}

private enum RecordingContentMode: Hashable {
    case notes
    case live
}

private enum ManualNotesSaveStatus {
    case saved
    case saving

    var label: String {
        switch self {
        case .saved: return "Saved"
        case .saving: return "Saving..."
        }
    }
}

enum MeetingHeaderLayout {
    static let contextControlHeight: CGFloat = 28
}

enum CompactMeetingFormattingPolicy {
    static func showsFormattingControls(for status: MeetingStatus, isPreparing: Bool) -> Bool {
        switch status {
        case .recording:
            return !isPreparing
        case .noteOnly:
            return true
        case .processing, .completed, .failed:
            return false
        }
    }
}

struct ResponsiveHorizontalLayout<Wide: View, Compact: View>: View {
    let wideIdentifier: String
    let compactIdentifier: String
    @ViewBuilder let wide: () -> Wide
    @ViewBuilder let compact: () -> Compact

    var body: some View {
        ViewThatFits(in: .horizontal) {
            wide()
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier(wideIdentifier)
            compact()
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier(compactIdentifier)
        }
    }
}

// Wrapper views that isolate observation of liveMeetingTranscript.
// Without these, MeetingDetailView.body would observe the property and
// re-evaluate on every chunk (every ~5s), re-rendering the entire detail view.
// Each wrapper is the sole observer — MeetingDetailView passes appState by
// reference and never reads liveMeetingTranscript in its own body.
private struct LiveTranscriptSection: View {
    let appState: AppState
    let transcriptPrefix: String

    var body: some View {
        LiveTranscriptView(
            transcript: MeetingResumePolicy.combinedResumeTranscript(
                prior: transcriptPrefix,
                new: appState.liveMeetingTranscript
            ),
            partialYou: appState.liveMeetingPartialYou,
            partialOthers: appState.liveMeetingPartialOthers,
            newestFirst: appState.config.liveTranscriptOrder == .newestFirst
        )
    }
}

struct MeetingDetailView: View {
    let meeting: MeetingRecord?
    let controller: MuesliController
    let appState: AppState
    let onBack: (() -> Void)?
    let backLabel: String
    @Environment(\.usesCompactQuickNotes) private var usesCompactQuickNotes
    @State private var showRecordingDetails = false
    @State private var hasNotesSelection = false
    private var isInProgress: Bool { meeting?.status == .recording || meeting?.status == .processing }
    private var isSummarizing: Bool {
        guard let id = meeting?.id else { return false }
        return appState.summarizingMeetingIDs.contains(id)
    }
    private var isRetranscribing: Bool {
        guard let id = meeting?.id else { return false }
        return appState.meetingRetranscriptions[id]?.isRunning == true
    }
    @State private var isEditingNotes = false
    @State private var isEditingTranscript = false
    @State private var editableTitle: String
    @State private var editableNotes: String
    @State private var editingNotesCitation: MeetingChatCitation?
    @State private var editingNotesSource: MeetingNotesSource?
    @State private var editableTranscript: String
    @State private var editableManualNotes: String
    @State private var loadedMeetingID: Int64?
    @State private var manualNotesSaveStatus: ManualNotesSaveStatus = .saved
    @State private var manualEditorCommand: MarkdownEditorCommand?
    @State private var pendingTemplateID: String
    @State private var documentMode: MeetingDocumentMode
    @State private var recordingMode: RecordingContentMode = .notes
    @State private var titleSaveTask: DispatchWorkItem?
    @State private var notesSaveTask: DispatchWorkItem?
    @State private var transcriptSaveTask: DispatchWorkItem?
    @State private var manualNotesSaveStatusTask: DispatchWorkItem?
    @State private var summaryErrorMessage: String?
    @State private var recoverySummaryBackend: MeetingSummaryBackendOption?
    @State private var retranscriptionErrorMessage: String?
    @State private var pendingRetranscriptionBackend: BackendOption?
    @State private var showDeleteConfirmation = false
    @State private var transcriptResummaryPromptMeetingID: Int64?
    @State private var transcriptEditOriginalTranscript: String?
    @State private var transcriptEditHadStructuredNotes = false
    @State private var showFolderPopover = false
    @State private var showNewFolderPrompt = false
    @State private var newFolderName = ""
    @State private var threadContext: MeetingThreadContext?
    @AppStorage("meetings.dismissedSpeakerContextPrompt") private var dismissedSpeakerContextPrompt = false
    @State private var speakerContextMetadataMeetingID: Int64?
    @State private var speakerContextParticipantCount: Int = 0
    @State private var speakerContextAttributions: [MeetingSpeakerAttribution] = []
    @State private var speakerContextReloadGeneration: Int = 0

    init(
        meeting: MeetingRecord?,
        controller: MuesliController,
        appState: AppState,
        onBack: (() -> Void)? = nil,
        backLabel: String = "Back to Meetings"
    ) {
        self.meeting = meeting
        self.controller = controller
        self.appState = appState
        self.onBack = onBack
        self.backLabel = backLabel
        let sourceTarget = appState.meetingChatDocumentTarget
        let initialTemplateID = meeting.map { controller.meetingTemplateSnapshot(for: $0).id } ?? controller.defaultMeetingTemplate().id
        _editableTitle = State(initialValue: meeting?.title ?? "")
        _editableNotes = State(initialValue: meeting.map { Self.notesContent(for: $0, citation: sourceTarget?.citation) } ?? "")
        _editableTranscript = State(initialValue: meeting?.rawTranscript ?? "")
        _editableManualNotes = State(initialValue: meeting?.manualNotes ?? "")
        _loadedMeetingID = State(initialValue: meeting?.id)
        _pendingTemplateID = State(initialValue: initialTemplateID)
        if let sourceTarget, let meeting, sourceTarget.citation.meetingID == meeting.id {
            _documentMode = State(initialValue: sourceTarget.showsTranscript ? .transcript : .notes)
        } else {
            _documentMode = State(initialValue: meeting.map(Self.defaultDocumentMode(for:)) ?? .notes)
        }
    }

    var body: some View {
        Group {
            if let meeting {
                VStack(alignment: .leading, spacing: 0) {
                    header(meeting)

                    retranscriptionStatus(for: meeting)

                    if let target = appState.meetingChatDocumentTarget, target.citation.meetingID == meeting.id {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Referenced passage · \(target.citation.kind.label)").font(MuesliTheme.font(.caption)).foregroundStyle(.secondary)
                            Text(target.citation.excerpt).textSelection(.enabled)
                            if target.locate(in: citationText(meeting, kind: target.citation.kind)) == nil {
                                Text("The exact passage has changed. This is the original excerpt from the answer.").font(MuesliTheme.font(.caption)).foregroundStyle(.orange)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(16).background(MuesliTheme.surfaceSelected)
                    }

                    Divider()
                        .background(MuesliTheme.surfaceBorder)

                    content(for: meeting)
                        .contentShape(Rectangle())
                        .clipped()
                }
                .background(MuesliTheme.backgroundBase)
                .onAppear {
                    threadContext = controller.meetingThreadContext(for: meeting.id)
                    if controller.canUseSummaryProvider(.openRouter) {
                        controller.loadOpenRouterModels(.text)
                    }
                }
                .onChange(of: meeting.id) { _, _ in
                    syncLocalState(with: meeting)
                }
                .onChange(of: meeting.status) { _, _ in
                    syncLocalState(with: meeting)
                }
                .onChange(of: appState.meetingNotesFocusRequest) { _, _ in
                    recordingMode = .notes
                }
                .onChange(of: meeting.manualNotes) { _, _ in
                    syncManualNotesState(with: meeting)
                }
                .onChange(of: appState.config.customMeetingTemplates) { _, _ in
                    syncPendingTemplateSelectionIfNeeded(for: meeting)
                }
                .task(id: "\(meeting.id)-\(meeting.status.rawValue)-\(appState.config.enableScreenContext)-\(dismissedSpeakerContextPrompt)") {
                    await reloadSpeakerContextPromptMetadata(for: meeting)
                }
                .onReceive(NotificationCenter.default.publisher(for: .meetingParticipantsDidChange)) { notification in
                    if let changedID = notification.object as? Int64, changedID != meeting.id {
                        return
                    }
                    Task { await reloadSpeakerContextPromptMetadata(for: meeting) }
                }
                .onReceive(NotificationCenter.default.publisher(for: .meetingSpeakerAttributionsDidChange)) { notification in
                    let changedID = (notification.userInfo?["meetingID"] as? Int64)
                        ?? (notification.object as? Int64)
                    if let changedID, changedID != meeting.id {
                        return
                    }
                    Task { await reloadSpeakerContextPromptMetadata(for: meeting) }
                }
            } else {
                VStack(spacing: MuesliTheme.spacing12) {
                    Text("No meeting selected")
                        .font(MuesliTheme.title3())
                        .foregroundStyle(MuesliTheme.textSecondary)
                    Text("Choose a meeting from the Meetings browser to open it here.")
                        .font(MuesliTheme.callout())
                        .foregroundStyle(MuesliTheme.textTertiary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(MuesliTheme.backgroundBase)
            }
        }
        .alert("Couldn't Save Summary", isPresented: summaryErrorBinding) {
            Button("OK", role: .cancel) {
                summaryErrorMessage = nil
            }
        } message: {
            Text(summaryErrorMessage ?? "The updated meeting notes could not be saved.")
        }
        .confirmationDialog("Re-transcribe saved recording?", isPresented: Binding(
            get: { pendingRetranscriptionBackend != nil },
            set: { if !$0 { pendingRetranscriptionBackend = nil } }
        ), titleVisibility: .visible) {
            Button("Re-transcribe") {
                if let model = pendingRetranscriptionBackend, let meeting {
                    controller.retranscribe(meeting: controller.meeting(id: meeting.id) ?? meeting, backend: model) { result in
                        if case .failure(let error) = result, appState.meetingRetranscriptions[meeting.id] == nil {
                            retranscriptionErrorMessage = error.localizedDescription
                        }
                    }
                }
                pendingRetranscriptionBackend = nil
            }
            Button("Cancel", role: .cancel) { pendingRetranscriptionBackend = nil }
        } message: {
            Text("Replaces the transcript and regenerates notes from the saved audio. Written notes are retained. A resumed meeting's recording may cover only its latest session; audio that was not saved cannot be recovered. Processing continues while you navigate elsewhere, but not after quitting muesli.")
        }
        .alert("Couldn't Re-transcribe Meeting", isPresented: retranscriptionErrorBinding) {
            Button("OK", role: .cancel) {
                retranscriptionErrorMessage = nil
            }
        } message: {
            Text(retranscriptionErrorMessage ?? "The saved recording could not be re-transcribed.")
        }
        .alert("Re-summarize Notes?", isPresented: transcriptResummaryPromptBinding) {
            if hasApiKey {
                Button("Re-summarize") {
                    resummarizeAfterTranscriptEdit()
                }
            } else {
                Button("Configure \(appState.selectedMeetingSummaryBackend.label) in Settings…") {
                    transcriptResummaryPromptMeetingID = nil
                    controller.openHistoryWindow(tab: .settings)
                }
            }
            Button("Not Now", role: .cancel) {
                transcriptResummaryPromptMeetingID = nil
            }
        } message: {
            if hasApiKey {
                Text("Your transcript edits may change the generated notes. Re-summarize now to update them from the edited transcript.")
            } else {
                Text("Your transcript edits were saved. Configure \(appState.selectedMeetingSummaryBackend.label) to regenerate notes. Existing notes are kept.")
            }
        }
        .alert("Delete Meeting", isPresented: $showDeleteConfirmation) {
            Button("Delete", role: .destructive) {
                if let meeting {
                    controller.deleteMeeting(id: meeting.id)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Are you sure you want to delete this meeting? Saved notes, transcript, and any retained recording will be removed.")
        }
    }

    @ViewBuilder
    private func header(_ meeting: MeetingRecord) -> some View {
        if usesCompactQuickNotes {
            compactQuickNotesHeader(meeting)
            MeetingMediaView(meeting: meeting, controller: controller, appState: appState, showsStartControl: !isInProgress)
                .padding(.horizontal, 20)
        } else {
            standardHeader(meeting)
        }
    }

    private func standardHeader(_ meeting: MeetingRecord) -> some View {
        let appliedTemplate = controller.meetingTemplateSnapshot(for: meeting)
        return VStack(alignment: .leading, spacing: MuesliTheme.spacing16) {
            if let onBack {
                Button(action: onBack) {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 11, weight: .semibold))
                        Text(backLabel)
                            .font(MuesliTheme.callout())
                    }
                    .foregroundStyle(MuesliTheme.textSecondary)
                    .padding(.horizontal, 6)
                    .frame(minHeight: 28)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.muesli(.quiet))
            }

            responsiveTitleAndActions(for: meeting, appliedTemplate: appliedTemplate)
            if isInProgress {
                recordingContextRow(for: meeting)
                detailModePicker(for: meeting)
            } else {
                responsiveContextControls(for: meeting)
                    .padding(MuesliTheme.spacing8)
                    .background(MuesliTheme.surfacePrimary)
                    .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium))
                    .overlay {
                        RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium)
                            .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
                    }
            }

            threadBreadcrumb

            MeetingMediaView(meeting: meeting, controller: controller, appState: appState, showsStartControl: !isInProgress)

            activeMeetingAudioWarningBanner(for: meeting)

            if showsMeetingContextSpeakerPrompt(for: meeting) {
                MeetingContextSpeakerPromptBanner(
                    onEnableMeetingContext: {
                        controller.showMeetingContextSettings()
                    },
                    onDismiss: {
                        dismissedSpeakerContextPrompt = true
                    }
                )
            }

            summaryHeaderBanner(for: meeting)
        }
        .frame(maxWidth: 980, alignment: .leading)
        .padding(.horizontal, MuesliTheme.pageInset)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, alignment: .center)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("meeting.header.standard")
    }

    private func compactQuickNotesHeader(_ meeting: MeetingRecord) -> some View {
        let appliedTemplate = controller.meetingTemplateSnapshot(for: meeting)
        return VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
            HStack(alignment: .center, spacing: MuesliTheme.spacing8) {
                if let onBack {
                    Button(action: onBack) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(MuesliTheme.textSecondary)
                            .frame(width: 30, height: 30)
                            .background(MuesliTheme.backgroundRaised)
                            .clipShape(Circle())
                            .overlay {
                                Circle().strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
                            }
                    }
                    .buttonStyle(.plain)
                    .help(backLabel)
                    .accessibilityLabel(backLabel)
                }

                VStack(alignment: .leading, spacing: 2) {
                    MarqueeTitleTextField(
                        text: $editableTitle,
                        titleSize: 24,
                        onSubmit: {
                            controller.updateMeetingTitle(id: meeting.id, title: editableTitle)
                        },
                        onTextChange: {
                            debounceSaveTitle(meetingID: meeting.id)
                        }
                    )

                    HStack(spacing: 6) {
                        metadataItem(
                            systemImage: "calendar",
                            text: (meeting.source == .granolaImport ? "Created " : "") + MeetingBrowserLogic.formatStartTime(meeting.startTime)
                        )
                        if meeting.source != .granolaImport && !isInProgress {
                            metadataDivider
                            metadataItem(systemImage: "clock", text: formatDuration(meeting.durationSeconds))
                        }
                    }
                    .lineLimit(1)
                }
                .layoutPriority(1)

                if showsManualNotesEditor(for: meeting), meeting.status != .completed {
                    failedMeetingStatusChips(for: meeting)
                    if meeting.status != .processing {
                        recordingRecoveryHeaderAction(for: meeting)
                    }
                    compactRecordingControls(for: meeting)
                } else {
                    compactHeaderActions(for: meeting, appliedTemplate: appliedTemplate)
                }
            }

            if isInProgress {
                recordingContextRow(for: meeting)
                detailModePicker(for: meeting)
            } else {
                HStack(alignment: .center, spacing: MuesliTheme.spacing8) {
                    folderPill(for: meeting)
                        .frame(maxWidth: 150)
                    if CompactMeetingFormattingPolicy.showsFormattingControls(
                        for: meeting.status,
                        isPreparing: isPreparingThisMeeting(meeting)
                    ) {
                        compactFormattingToolbar
                            .disabled(!canEditManualNotes(for: meeting))
                    } else {
                        MeetingParticipantsView(meetingID: meeting.id, controller: controller)
                            .frame(maxWidth: 150)
                    }
                    Spacer(minLength: 0)
                    detailModePicker(for: meeting)
                }
            }

            threadBreadcrumb

            activeMeetingAudioWarningBanner(for: meeting)

            if showsMeetingContextSpeakerPrompt(for: meeting) {
                MeetingContextSpeakerPromptBanner(
                    onEnableMeetingContext: {
                        controller.showMeetingContextSettings()
                    },
                    onDismiss: {
                        dismissedSpeakerContextPrompt = true
                    }
                )
            }

            summaryHeaderBanner(for: meeting)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("meeting.header.compact")
    }

    private func shouldCheckSpeakerContextPrompt(for meeting: MeetingRecord) -> Bool {
        meeting.status == .completed
            && !appState.config.enableScreenContext
            && !dismissedSpeakerContextPrompt
    }

    private func showsMeetingContextSpeakerPrompt(for meeting: MeetingRecord) -> Bool {
        guard shouldCheckSpeakerContextPrompt(for: meeting),
              speakerContextMetadataMeetingID == meeting.id else {
            return false
        }
        return MeetingSpeakerPresentation.shouldPromptEnableMeetingContext(
            meetingStatus: meeting.status,
            isScreenContextEnabled: appState.config.enableScreenContext,
            isDismissed: dismissedSpeakerContextPrompt,
            rawTranscript: meeting.rawTranscript,
            participantCount: speakerContextParticipantCount,
            attributions: speakerContextAttributions
        )
    }

    @MainActor
    private func reloadSpeakerContextPromptMetadata(for meeting: MeetingRecord) async {
        speakerContextReloadGeneration &+= 1
        let generation = speakerContextReloadGeneration
        guard shouldCheckSpeakerContextPrompt(for: meeting) else {
            speakerContextMetadataMeetingID = nil
            return
        }
        let targetID = meeting.id
        do {
            let loadedParticipants = try await controller.meetingParticipants(meetingID: targetID)
            let loadedAttributions = try await controller.meetingSpeakerAttributions(meetingID: targetID)
            guard !Task.isCancelled, speakerContextReloadGeneration == generation else { return }
            speakerContextParticipantCount = loadedParticipants.count
            speakerContextAttributions = loadedAttributions
            speakerContextMetadataMeetingID = targetID
        } catch {
            if speakerContextReloadGeneration == generation {
                speakerContextMetadataMeetingID = nil
            }
        }
    }

    @ViewBuilder
    private func compactRecordingControls(for meeting: MeetingRecord) -> some View {
        recordingControlGroup(for: meeting)
    }

    private var compactFormattingToolbar: some View {
        HStack(spacing: 4) {
            manualNotesSaveIndicator
            markdownToolbarButton(systemImage: "textformat.size", label: "Heading") {
                manualEditorCommand = MarkdownEditorCommand(kind: .heading)
            }
            markdownToolbarButton(systemImage: "bold", label: "Bold") {
                manualEditorCommand = MarkdownEditorCommand(kind: .bold)
            }
            markdownToolbarButton(systemImage: "list.bullet", label: "Bullet") {
                manualEditorCommand = MarkdownEditorCommand(kind: .bullet)
            }
            markdownToolbarButton(systemImage: "checklist", label: "Checkbox") {
                manualEditorCommand = MarkdownEditorCommand(kind: .checkbox)
            }
        }
        .fixedSize()
    }

    private func meetingIdentity(for meeting: MeetingRecord) -> some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
            MarqueeTitleTextField(
                text: $editableTitle,
                onSubmit: {
                    controller.updateMeetingTitle(id: meeting.id, title: editableTitle)
                },
                onTextChange: {
                    debounceSaveTitle(meetingID: meeting.id)
                }
            )

            HStack(spacing: MuesliTheme.spacing8) {
                metadataItem(systemImage: "calendar", text: (meeting.source == .granolaImport ? "Created " : "") + MeetingBrowserLogic.formatStartTime(meeting.startTime))
                if meeting.source != .granolaImport && !isInProgress {
                    metadataDivider
                    metadataItem(systemImage: "clock", text: formatDuration(meeting.durationSeconds))
                }
                if !isInProgress {
                    metadataDivider
                    metadataItem(systemImage: "doc.text", text: "\(meeting.wordCount) words")
                }
                if let label = SyncOriginDisplay.badgeLabel(forMeetingSource: meeting.source) {
                    SyncOriginBadge(label: label, help: SyncOriginDisplay.help(forMeetingSource: meeting.source))
                }
            }
        }
    }

    @ViewBuilder
    private func meetingHeaderActions(
        for meeting: MeetingRecord,
        appliedTemplate: MeetingTemplateSnapshot
    ) -> some View {
        if showsManualNotesEditor(for: meeting), meeting.status != .completed {
            HStack(spacing: MuesliTheme.spacing8) {
                failedMeetingStatusChips(for: meeting)
                recordingRecoveryHeaderAction(for: meeting)
                recordingControlGroup(for: meeting)
            }
        } else {
            compactHeaderActions(for: meeting, appliedTemplate: appliedTemplate)
        }
    }

    /// The wide dashboard keeps identity and recording actions on one row. In
    /// a side-by-side call layout, stack the actions below the title instead of
    /// forcing the window back to its old 900pt minimum.
    private func responsiveTitleAndActions(
        for meeting: MeetingRecord,
        appliedTemplate: MeetingTemplateSnapshot
    ) -> some View {
        ResponsiveHorizontalLayout(
            wideIdentifier: "meeting.header.wide",
            compactIdentifier: "meeting.header.compact"
        ) {
            HStack(alignment: .top, spacing: MuesliTheme.spacing24) {
                meetingIdentity(for: meeting)
                    .frame(minWidth: 260)

                Spacer(minLength: MuesliTheme.spacing16)

                VStack(alignment: .trailing, spacing: 10) {
                    meetingHeaderActions(for: meeting, appliedTemplate: appliedTemplate)
                }
            }
        } compact: {
            VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
                meetingIdentity(for: meeting)
                meetingHeaderActions(for: meeting, appliedTemplate: appliedTemplate)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    /// Folder/people controls and the Notes/Live picker share a row when space
    /// permits, then split into two rows for the compact meeting-notes window.
    private func responsiveContextControls(for meeting: MeetingRecord) -> some View {
        ResponsiveHorizontalLayout(
            wideIdentifier: "meeting.context.wide",
            compactIdentifier: "meeting.context.compact"
        ) {
            HStack(alignment: .center, spacing: MuesliTheme.spacing12) {
                meetingContextStrip(for: meeting)
                    .frame(minWidth: 280, alignment: .leading)
                    .layoutPriority(1)
                Spacer(minLength: MuesliTheme.spacing12)
                detailModePicker(for: meeting)
                    .fixedSize(horizontal: true, vertical: false)
            }
        } compact: {
            VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
                meetingContextStrip(for: meeting)
                    .frame(maxWidth: .infinity, alignment: .leading)
                detailModePicker(for: meeting)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
    }

    private func meetingContextStrip(for meeting: MeetingRecord) -> some View {
        HStack(alignment: .center, spacing: MuesliTheme.spacing16) {
            folderPill(for: meeting)
            Divider()
                .frame(height: 20)
            MeetingParticipantsView(
                meetingID: meeting.id,
                controller: controller
            )
        }
    }

    private func metadataItem(systemImage: String, text: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: systemImage)
                .font(.system(size: 10, weight: .medium))
            Text(text)
                .font(MuesliTheme.callout())
        }
        .foregroundStyle(MuesliTheme.textSecondary)
    }

    private var metadataDivider: some View {
        Text("·")
            .font(MuesliTheme.callout())
            .foregroundStyle(MuesliTheme.textTertiary)
    }

    @ViewBuilder
    private func detailModePicker(for meeting: MeetingRecord) -> some View {
        if meeting.status == .recording, showsManualNotesEditor(for: meeting) {
            recordingModePicker
        } else if meeting.status == .completed || !showsManualNotesEditor(for: meeting) {
            documentModePicker
        }
    }

    @ViewBuilder
    private func content(for meeting: MeetingRecord) -> some View {
        if showsManualNotesEditor(for: meeting) {
            if meeting.status == .recording {
                let isManualNotesEditable = canEditManualNotes(for: meeting)
                let persistedNotes = Self.notesContent(for: meeting)
                let hasPersistedNotes = !meeting.formattedNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || !meeting.rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ZStack {
                    VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
                        if hasPersistedNotes {
                            MeetingNotesView(markdown: persistedNotes)
                                .frame(maxWidth: 980, maxHeight: .infinity, alignment: .topLeading)
                                .background(MuesliTheme.backgroundBase)
                                .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
                                .overlay(
                                    RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall)
                                        .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
                                )
                        }

                        VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
                            MarkdownRichTextEditor(
                                text: $editableManualNotes,
                                command: $manualEditorCommand,
                                shouldFocus: isManualNotesEditable,
                                isEditable: isManualNotesEditable,
                                onTextChange: { notes in
                                    guard isManualNotesEditable else { return }
                                    saveManualNotes(meetingID: meeting.id, notes: notes)
                                },
                                onSelectionChange: { hasNotesSelection = $0 }
                            )
                            .background(MuesliTheme.backgroundBase)
                            .frame(maxHeight: hasPersistedNotes ? 260 : .infinity)
                            .manualNotesEditorChrome(compact: false)
                            .overlay(alignment: .topTrailing) {
                                if isManualNotesEditable {
                                    Group {
                                        if hasNotesSelection {
                                            compactFormattingToolbar
                                        } else {
                                            HStack(spacing: 6) {
                                            manualNotesSaveIndicator
                                            Menu {
                                                Button("Heading") { manualEditorCommand = MarkdownEditorCommand(kind: .heading) }
                                                Button("Bold") { manualEditorCommand = MarkdownEditorCommand(kind: .bold) }
                                                Button("Bullet") { manualEditorCommand = MarkdownEditorCommand(kind: .bullet) }
                                                Button("Checkbox") { manualEditorCommand = MarkdownEditorCommand(kind: .checkbox) }
                                            } label: {
                                                Image(systemName: "textformat")
                                            }
                                            .menuStyle(.borderlessButton)
                                            .fixedSize()
                                            .help("Format notes")
                                            .accessibilityLabel("Format notes")
                                            }
                                        }
                                    }
                                    .padding(6)
                                    .background(MuesliTheme.backgroundRaised, in: RoundedRectangle(cornerRadius: 8))
                                    .padding(6)
                                }
                            }
                        }
                        .frame(maxWidth: 980, maxHeight: hasPersistedNotes ? nil : .infinity, alignment: .topLeading)
                    }
                    .padding(.horizontal, usesCompactQuickNotes ? 24 : 40)
                    .padding(.top, usesCompactQuickNotes ? 0 : 12)
                    .padding(.bottom, 24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .opacity(recordingMode == .notes ? 1 : 0)
                    .allowsHitTesting(recordingMode == .notes)
                    .accessibilityHidden(recordingMode != .notes)

                    LiveTranscriptSection(appState: appState, transcriptPrefix: meeting.rawTranscript)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .opacity(recordingMode == .live ? 1 : 0)
                        .allowsHitTesting(recordingMode == .live)
                        .accessibilityHidden(recordingMode != .live)

                }
            } else {
                let isManualNotesEditable = canEditManualNotes(for: meeting)
                VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
                    if !usesCompactQuickNotes {
                        manualNotesToolbar(for: meeting)
                            .disabled(!isManualNotesEditable)
                    }

                    MarkdownRichTextEditor(
                        text: $editableManualNotes,
                        command: $manualEditorCommand,
                        shouldFocus: false,
                        isEditable: isManualNotesEditable,
                        onTextChange: { notes in
                            guard isManualNotesEditable else { return }
                            saveManualNotes(meetingID: meeting.id, notes: notes)
                        }
                    )
                    .frame(maxWidth: 980, maxHeight: .infinity, alignment: .topLeading)
                    .background(MuesliTheme.backgroundBase)
                    .manualNotesEditorChrome(compact: usesCompactQuickNotes)
                }
                .padding(.horizontal, usesCompactQuickNotes ? 24 : 40)
                .padding(.top, usesCompactQuickNotes ? 0 : 12)
                .padding(.bottom, 24)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
        } else if isEditingNotes {
            VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
                contentToolbar(for: meeting)

                MarkdownRichTextEditor(text: $editableNotes, command: $manualEditorCommand,
                                       renderMarkdownFormatting: false,
                                       onTextChange: { notes in
                                           editableNotes = notes
                                           debounceSaveNotes(for: meeting)
                                       })
                    .background(MuesliTheme.backgroundBase)
                    .frame(maxWidth: 980, maxHeight: .infinity, alignment: .topLeading)
            }
            .padding(.horizontal, MuesliTheme.pageInset)
            .padding(.top, 12)
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        } else if isEditingTranscript {
            VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
                contentToolbar(for: meeting)

                TextEditor(text: $editableTranscript)
                    .font(MuesliTheme.reading())
                    .foregroundStyle(MuesliTheme.textPrimary)
                    .scrollContentBackground(.hidden)
                    .padding(MuesliTheme.spacing24)
                    .background(MuesliTheme.backgroundBase)
                    .frame(maxWidth: 980, maxHeight: .infinity, alignment: .topLeading)
                    .onChange(of: editableTranscript) { _, _ in
                        debounceSaveTranscript(meetingID: meeting.id)
                    }
            }
            .padding(.horizontal, MuesliTheme.pageInset)
            .padding(.top, 12)
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        } else {
            let sourceTarget = citationTarget(for: meeting)
            VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
                contentToolbar(for: meeting)

                if documentMode == .notes, let previous = meeting.previousNotes, !previous.isEmpty {
                    DisclosureGroup("Previous notes") {
                        MeetingNotesView(markdown: previous)
                            .frame(height: 200)
                    }
                }
                if !meeting.hasSeparateUserNotes, meeting.source == .granolaImport, !meeting.manualNotes.isEmpty, !meeting.usesImportedManualNotes {
                    DisclosureGroup("Original manual notes from Granola") {
                        MeetingNotesView(markdown: meeting.manualNotes)
                            .frame(height: 200)
                    }
                }
                if meeting.source == .granolaImport, documentMode == .notes, meeting.formattedNotes.isEmpty {
                    Text("No summary was included in this export.")
                        .foregroundStyle(MuesliTheme.textSecondary)
                }
                if meeting.source == .granolaImport, documentMode == .transcript, meeting.rawTranscript.isEmpty {
                    Text("No transcript was included in this export.")
                        .foregroundStyle(MuesliTheme.textSecondary)
                }

                ZStack(alignment: .topLeading) {
                    MeetingNotesView(markdown: Self.notesContent(for: meeting, citation: sourceTarget?.citation),
                        highlightedRange: sourceTarget.flatMap { $0.showsTranscript || $0.citation.kind == .title ? nil : $0.locate(in: citationText(meeting, kind: $0.citation.kind)) },
                        footer: AnyView(RelatedMeetingsSection(meetingID: meeting.id, controller: controller)))
                        .opacity(documentMode == .notes ? 1 : 0)
                        .allowsHitTesting(documentMode == .notes)
                        .accessibilityHidden(documentMode != .notes)

                    MeetingTranscriptView(
                        meetingID: meeting.id,
                        transcript: meeting.rawTranscript,
                        controller: controller,
                        highlightedRange: sourceTarget.flatMap { $0.showsTranscript ? $0.locate(in: meeting.rawTranscript) : nil },
                        onTranscriptUpdated: { updatedTranscript in
                            editableTranscript = updatedTranscript
                        }
                    )
                        .opacity(documentMode == .transcript ? 1 : 0)
                        .allowsHitTesting(documentMode == .transcript)
                        .accessibilityHidden(documentMode != .transcript)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .frame(maxWidth: 1080, maxHeight: .infinity, alignment: .topLeading)
            .padding(.horizontal, MuesliTheme.pageInset)
            .padding(.top, 12)
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }

    private var documentModePicker: some View {
        Picker("", selection: $documentMode) {
            Text(meeting?.hasSeparateUserNotes == true ? "Summary" : "Notes").tag(MeetingDocumentMode.notes)
            if meeting?.hasSeparateUserNotes == true {
                Text(meeting?.previousNotes == nil ? "Your notes" : "Saved notes").tag(MeetingDocumentMode.userNotes)
            }
            Text("Transcript").tag(MeetingDocumentMode.transcript)
        }
        .pickerStyle(.segmented)
        .tint(MuesliTheme.accent)
        .frame(width: meeting?.hasSeparateUserNotes == true ? 330 : 220)
        .disabled(isEditingNotes || isEditingTranscript)
    }

    private func citationText(_ meeting: MeetingRecord, kind: MeetingChatSourceKind) -> String {
        switch kind { case .title: meeting.title; case .transcript: meeting.rawTranscript; case .manualNotes: meeting.manualNotes; case .generatedNotes: meeting.formattedNotes }
    }

    private func citationTarget(for meeting: MeetingRecord) -> MeetingChatDocumentTarget? {
        guard let target = appState.meetingChatDocumentTarget, target.citation.meetingID == meeting.id else { return nil }
        return target
    }

    private var recordingModePicker: some View {
        HStack(spacing: 24) {
            ForEach([RecordingContentMode.notes, .live], id: \.self) { mode in
                Button { recordingMode = mode } label: {
                    Text(mode == .notes ? "Notes" : "Live")
                        .foregroundStyle(recordingMode == mode ? MuesliTheme.textPrimary : MuesliTheme.textSecondary)
                        .padding(.vertical, 8)
                        .overlay(alignment: .bottom) {
                            if recordingMode == mode { Rectangle().fill(MuesliTheme.accent).frame(height: 2) }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(recordingMode == mode ? .isSelected : [])
            }
            Spacer()
        }
        .overlay(alignment: .bottom) { Divider().offset(y: 1) }
    }

    private func showsManualNotesEditor(for meeting: MeetingRecord) -> Bool {
        switch meeting.status {
        case .recording, .processing, .noteOnly, .failed:
            return true
        case .completed:
            return meeting.hasSeparateUserNotes && documentMode == .userNotes
        }
    }

    private func canEditManualNotes(for meeting: MeetingRecord) -> Bool {
        meeting.status == .recording || meeting.status == .noteOnly || meeting.status == .failed || (meeting.status == .completed && meeting.hasSeparateUserNotes)
    }

    private func isPreparingThisMeeting(_ meeting: MeetingRecord) -> Bool {
        meeting.status == .recording
            && appState.isMeetingStarting
            && !appState.isMeetingRecording
    }

    @ViewBuilder
    private func compactHeaderActions(for meeting: MeetingRecord, appliedTemplate: MeetingTemplateSnapshot) -> some View {
        HStack(spacing: MuesliTheme.spacing8) {
            pipelineStatusChips(for: meeting)
            recordingRecoveryHeaderAction(for: meeting)
            resumeChooserIfAvailable(for: meeting)
            exportMenu(for: meeting)

            if isEditingNotes || isEditingTranscript {
                editButton(for: meeting)
            } else {
                compactMoreActionsMenu(for: meeting, appliedTemplate: appliedTemplate)
            }
        }
    }

    private func summarizeWithSettings(_ meeting: MeetingRecord) {
        if controller.canUseConfiguredSummaryProviderOrFallback() {
            beginSummary(for: meeting)
        } else {
            controller.showMeetingSummarySettings()
        }
    }

    @ViewBuilder
    private func resummarizeMenuItems(for meeting: MeetingRecord) -> some View {
        if controller.canUseConfiguredSummaryProviderOrFallback() {
            let primary = appState.selectedMeetingSummaryBackend
            let fallback = MeetingSummaryBackendOption.resolvedFallback(
                appState.config.meetingSummaryFallbackBackend,
                excluding: primary
            )
            let label = controller.isSummaryProviderReadyForUI(primary)
                ? "Use Settings (\(primary.label))"
                : "Use Fallback (\(fallback?.label ?? primary.label))"
            Button(label) {
                beginSummary(for: meeting)
            }
        } else {
            Button("Configure \(appState.selectedMeetingSummaryBackend.label) in Settings…") {
                controller.showMeetingSummarySettings()
            }
        }
        Divider()
        ForEach(MeetingSummaryBackendOption.all, id: \.backend) { provider in
            if controller.isSummaryProviderReadyForUI(provider) {
                Menu(provider.label) {
                    ForEach(provider.summaryModels(config: appState.config,
                        openRouterModels: appState.openRouterSummaryModels
                    ), id: \.id) { model in
                        Button(model.label) {
                            beginSummary(for: meeting, summaryConfig: provider.summaryConfiguration(from: appState.config, model: model.id))
                        }
                    }
                    if provider == .openRouter {
                        if case .failed = appState.openRouterSummaryCatalogState {
                            Divider()
                            Button("Retry Loading Models") {
                                controller.loadOpenRouterModels(.text, force: true)
                            }
                        } else if appState.openRouterSummaryCatalogState == .loading {
                            Text("Loading models…")
                        }
                    }
                }
            }
        }
    }

    private func beginSummary(for meeting: MeetingRecord, summaryConfig: AppConfig? = nil) {
        guard !isSummarizing else { return }
        let completion: (Result<Void, Error>) -> Void = { [meeting] result in
            switch result {
            case .success:
                if let updated = controller.meeting(id: meeting.id) {
                    syncLocalState(with: updated)
                }
            case .failure(let error):
                syncPendingTemplateSelectionIfNeeded(
                    for: controller.meeting(id: meeting.id) ?? meeting
                )
                summaryErrorMessage = error.localizedDescription
            }
        }
        if hasPendingTemplateChange(for: meeting) {
            controller.applyMeetingTemplate(id: pendingTemplateID, to: meeting, summaryConfig: summaryConfig, completion: completion)
        } else {
            controller.resummarize(meeting: meeting, summaryConfig: summaryConfig, completion: completion)
        }
    }

    @ViewBuilder
    private func editButton(for meeting: MeetingRecord) -> some View {
        iconButton(
            isEditingNotes || isEditingTranscript ? "checkmark.circle" : "pencil",
            label: editButtonLabel
        ) {
            toggleEditing(for: meeting)
        }
        .disabled(documentMode == .userNotes || (isRetranscribing && !isEditingNotes && !isEditingTranscript))
    }

    private func toggleEditing(for meeting: MeetingRecord) {
        guard documentMode != .userNotes else { return }
        if isEditingNotes {
            notesSaveTask?.cancel()
            notesSaveTask = nil
            Self.saveNotes(for: meeting, notes: editableNotes, citation: editingNotesCitation, source: editingNotesSource, controller: controller)
            isEditingNotes = false
            editingNotesCitation = nil
            editingNotesSource = nil
        } else if isEditingTranscript {
            guard !isRetranscribing else { return }
            transcriptSaveTask?.cancel()
            transcriptSaveTask = nil
            let shouldPromptForResummary = Self.shouldPromptForTranscriptResummary(
                hadStructuredNotes: transcriptEditHadStructuredNotes,
                originalTranscript: transcriptEditOriginalTranscript,
                editedTranscript: editableTranscript
            )
            controller.updateMeetingTranscript(id: meeting.id, transcript: editableTranscript)
            isEditingTranscript = false
            transcriptEditOriginalTranscript = nil
            transcriptEditHadStructuredNotes = false
            if shouldPromptForResummary {
                transcriptResummaryPromptMeetingID = meeting.id
            }
        } else if documentMode == .transcript {
            editableTranscript = meeting.rawTranscript
            transcriptEditOriginalTranscript = meeting.rawTranscript
            transcriptEditHadStructuredNotes = meeting.notesState == .structuredNotes
            isEditingTranscript = true
        } else {
            documentMode = .notes
            editingNotesCitation = citationTarget(for: meeting)?.citation
            editingNotesSource = Self.notesSource(for: meeting, citation: editingNotesCitation)
            editableNotes = Self.notesContent(for: meeting, citation: editingNotesCitation)
            isEditingNotes = true
        }
    }

    @ViewBuilder
    private func retranscribeAction(for meeting: MeetingRecord, accessibilityIdentifier: String) -> some View {
        if hasSavedRecording(meeting),
           meeting.status != .recording, meeting.status != .noteOnly {
            Menu {
                retranscribeModelItems()
            } label: {
                Label("Re-transcribe", systemImage: "waveform")
            }
            .disabled(!controller.canRetranscribeMeeting(meeting) || isSummarizing || isEditingNotes || isEditingTranscript)
            .accessibilityIdentifier(accessibilityIdentifier)
        }
    }

    @ViewBuilder
    private func retranscribeModelItems() -> some View {
        let models = BackendOption.downloadedMeetingTranscription
        if models.isEmpty { Text("Download a meeting model in Settings") }
        ForEach(models, id: \.model) { model in
            Button(model.label) {
                pendingRetranscriptionBackend = model
            }
        }
    }

    private func hasSavedRecording(_ meeting: MeetingRecord) -> Bool {
        meeting.savedRecordingPath?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    @ViewBuilder
    private func failedMeetingStatusChips(for meeting: MeetingRecord) -> some View {
        if meeting.status == .failed {
            pipelineStatusChips(for: meeting)
        }
    }

    @ViewBuilder
    private func pipelineStatusChips(for meeting: MeetingRecord) -> some View {
        let transcription = MeetingPipelineStatus.transcription(for: meeting, isRunning: isRetranscribing)
        let summary = MeetingPipelineStatus.summary(for: meeting, isRunning: isSummarizing)
        HStack(spacing: 6) {
            if let transcription {
                transcriptionChip(for: meeting, status: transcription)
            }
            if let summary {
                summaryChip(for: meeting, status: summary)
            }
        }
        .fixedSize()
    }

    @ViewBuilder
    private func transcriptionChip(for meeting: MeetingRecord, status: MeetingStageStatus) -> some View {
        let chip = stageChip(title: "Transcript", systemImage: "waveform", status: status)
        switch status {
        case .failed(let reason) where hasSavedRecording(meeting):
            splitStageChip(title: "Transcript", systemImage: "waveform", status: status,
                           help: "Transcription failed: \(reason)",
                           menuHelp: "Choose a model to re-transcribe the saved recording",
                           action: nil) {
                retranscribeModelItems()
            }
            .disabled(!controller.canRetranscribeMeeting(meeting) || isSummarizing || isEditingNotes || isEditingTranscript)
            .accessibilityIdentifier("meeting.status.transcription.failed")
        case .failed(let reason):
            chip.help("Transcription failed: \(reason)")
        case .working:
            chip.help("Transcribing the recording")
        case .succeeded:
            chip.help("Transcribed")
        }
    }

    @ViewBuilder
    private func summaryChip(for meeting: MeetingRecord, status: MeetingStageStatus) -> some View {
        let chip = stageChip(title: "Summary", systemImage: "sparkles", status: status)
        switch status {
        case .failed(let reason):
            let retryHelp = controller.canUseConfiguredSummaryProviderOrFallback()
                ? "Click to retry with your summary settings."
                : "Click to open meeting summary settings."
            splitStageChip(title: "Summary", systemImage: "sparkles", status: status,
                           help: "Summary failed: \(reason)\n\(retryHelp)",
                           menuHelp: "Retry with another backend",
                           action: { summarizeWithSettings(meeting) }) {
                resummarizeMenuItems(for: meeting)
            }
            .disabled(isRetranscribing || isEditingNotes || isEditingTranscript)
            .accessibilityIdentifier("meeting.status.summary.failed")
        case .working:
            chip.help("Summarizing meeting")
        case .succeeded:
            chip.help("Notes generated")
        }
    }

    private func stageTint(_ status: MeetingStageStatus) -> Color {
        switch status {
        case .working: MuesliTheme.textSecondary
        case .succeeded: .green
        case .failed: .red
        }
    }

    private func stageChipContent(title: String, systemImage: String, status: MeetingStageStatus) -> some View {
        HStack(spacing: 5) {
            Image(systemName: systemImage)
                .font(.system(size: 10, weight: .semibold))
            Text(title)
                .font(MuesliTheme.font(size: 12, weight: .semibold))
            switch status {
            case .working:
                ProgressView().controlSize(.mini)
            case .succeeded:
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.green)
            case .failed:
                Image(systemName: "xmark.circle.fill").foregroundStyle(Color.red)
            }
        }
        .foregroundStyle(MuesliTheme.textPrimary)
        .padding(.horizontal, MuesliTheme.spacing8)
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }

    private func stageChip(title: String, systemImage: String, status: MeetingStageStatus) -> some View {
        let tint = stageTint(status)
        return stageChipContent(title: title, systemImage: systemImage, status: status)
            .background(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall).fill(tint.opacity(0.14)))
            .overlay(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall).strokeBorder(tint.opacity(0.35), lineWidth: 1))
    }

    /// A failed chip that offers a way to recover: the left segment runs `action` (or only explains,
    /// when nil) and the chevron segment opens `menuItems`. Built as a Button next to a Menu, like
    /// `resumeRecordingButton`: a `Menu` whose label is a styled HStack is flattened by macOS to its
    /// first icon and text, which drops the red tint and the x.
    private func splitStageChip<MenuItems: View>(
        title: String,
        systemImage: String,
        status: MeetingStageStatus,
        help: String,
        menuHelp: String,
        action: (() -> Void)?,
        @ViewBuilder menuItems: () -> MenuItems
    ) -> some View {
        let tint = stageTint(status)
        let fill = tint.opacity(0.14)
        let content = stageChipContent(title: title, systemImage: systemImage, status: status)
        return HStack(spacing: 1) {
            Group {
                if let action {
                    Button(action: action) { content }
                        .buttonStyle(.muesli(.quiet, shape: .rounded(0), compresses: false))
                } else {
                    content
                }
            }
            .background(fill)
            .help(help)

            Menu {
                menuItems()
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(MuesliTheme.textPrimary)
                    .padding(.horizontal, 7)
                    .frame(maxHeight: .infinity)
                    .background(fill)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize(horizontal: true, vertical: false)
            .help(menuHelp)
        }
        .fixedSize()
        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
        .overlay(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall).strokeBorder(tint.opacity(0.35), lineWidth: 1))
    }

    @ViewBuilder
    private func recordingRecoveryHeaderAction(for meeting: MeetingRecord) -> some View {
        retranscribeAction(for: meeting, accessibilityIdentifier: "meeting.retranscription.header.models")
            .fixedSize(horizontal: true, vertical: false)
            .featureTourTarget(.meetingRetranscription)
    }

    @ViewBuilder
    private func retranscriptionStatus(for meeting: MeetingRecord) -> some View {
        if appState.meetingRetranscriptions[meeting.id] != nil {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    if let job = appState.meetingRetranscriptions[meeting.id] {
                        if job.isRunning { ProgressView().controlSize(.small) }
                        Text(job.message).font(MuesliTheme.font(.callout))
                        Spacer()
                        if job.isRunning {
                            Button("Cancel") { controller.cancelMeetingRetranscription(id: meeting.id) }
                        } else {
                            Button("Dismiss") { appState.meetingRetranscriptions[meeting.id] = nil }
                        }
                    }
                }
                if let job = appState.meetingRetranscriptions[meeting.id], job.isRunning {
                    if job.phase == .transcribing || job.phase == .diarizing { ProgressView(value: job.fraction).tint(MuesliTheme.accent) }
                    if !job.preview.isEmpty {
                        Text(job.preview).font(MuesliTheme.font(.callout)).lineLimit(3).foregroundStyle(.secondary)
                    }
                }
                if let warning = appState.meetingRetranscriptions[meeting.id]?.warning {
                    Label(warning, systemImage: "exclamationmark.triangle")
                        .font(MuesliTheme.font(.callout))
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("meeting.retranscription.diarizationWarning")
                }
            }
            .padding(.horizontal, usesCompactQuickNotes ? 24 : 40)
            .padding(.bottom, 12)
            .accessibilityIdentifier("meeting.retranscription.status")
        }
    }

    static func showsRecordingRecoveryAction(for meeting: MeetingRecord) -> Bool {
        meeting.status == .failed && meeting.savedRecordingPath?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    private func recordingStatus(for meeting: MeetingRecord) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(appState.isMeetingRecordingPaused ? MuesliTheme.transcribing : MuesliTheme.recording)
                .frame(width: 7, height: 7)
            if appState.isMeetingRecordingPaused {
                Text("Paused")
            } else if let startedAt = controller.activeMeetingStartedAt {
                Text(startedAt, style: .timer).monospacedDigit()
            } else {
                Text("Recording")
            }
        }
        .font(MuesliTheme.font(size: 12))
        .foregroundStyle(MuesliTheme.textSecondary)
        .accessibilityLabel(appState.isMeetingRecordingPaused ? "Recording paused" : "Recording")
    }

    private func recordingContextRow(for meeting: MeetingRecord) -> some View {
        HStack(spacing: 16) {
            recordingTemplatePicker(for: meeting)
            Button { showRecordingDetails.toggle() } label: {
                HStack(spacing: 5) {
                    Text("Details")
                    Image(systemName: "chevron.down").font(.system(size: 9))
                }
                .foregroundStyle(MuesliTheme.textSecondary)
                .padding(.horizontal, 6)
                .frame(minHeight: 28)
                .contentShape(Rectangle())
            }
            .buttonStyle(.muesli(.quiet))
            .popover(isPresented: $showRecordingDetails) {
                VStack(alignment: .leading, spacing: 16) {
                    folderPill(for: meeting)
                    MeetingParticipantsView(meetingID: meeting.id, controller: controller)
                    if meeting.status == .recording, controller.visualMemory.recordingMeetingID != meeting.id {
                        Divider()
                        Button {
                            showRecordingDetails = false
                            controller.startMeetingScreenRecording()
                        } label: {
                            Label("Record Screen…", systemImage: "record.circle")
                        }
                        .disabled(controller.visualMemory.isPreparing || controller.visualMemory.isFinalizing
                                  || appState.isMeetingRecordingPaused || isPreparingThisMeeting(meeting))
                    }
                }
                .padding(20)
                .frame(width: 280)
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private func recordingTemplatePicker(for meeting: MeetingRecord) -> some View {
        if meeting.status == .recording || meeting.status == .processing {
            let template = controller.meetingTemplateSnapshot(for: meeting)
            Menu {
                templateMenuItems(for: meeting, appliedTemplate: template)
            } label: {
                Text("Template: \(template.name)")
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .fixedSize(horizontal: false, vertical: true)
            .disabled(meeting.status != .recording || isPreparingThisMeeting(meeting))
            .accessibilityIdentifier("meeting.recording.template")
        }
    }

    private func selectTemplate(_ id: String, for meeting: MeetingRecord) {
        if meeting.status == .recording || meeting.status == .processing {
            do {
                try controller.selectRecordingTemplate(id: id, meetingID: meeting.id)
                pendingTemplateID = id
            } catch {
                summaryErrorMessage = error.localizedDescription
            }
        } else {
            pendingTemplateID = id
        }
    }

    @ViewBuilder
    private func templateMenuItems(for meeting: MeetingRecord, appliedTemplate: MeetingTemplateSnapshot) -> some View {
            Button {
                selectTemplate(MeetingTemplates.autoID, for: meeting)
            } label: {
                templateMenuItem(
                    title: MeetingTemplates.auto.title,
                    systemImage: MeetingTemplates.auto.icon,
                    isSelected: pendingTemplateID == MeetingTemplates.autoID
                )
            }

            Section("Built-in Templates") {
                ForEach(controller.builtInMeetingTemplates()) { template in
                    Button {
                        selectTemplate(template.id, for: meeting)
                    } label: {
                        templateMenuItem(
                            title: template.title,
                            systemImage: template.icon,
                            isSelected: pendingTemplateID == template.id
                        )
                    }
                }
            }

            if !controller.customMeetingTemplates().isEmpty {
                Section("Custom Templates") {
                    ForEach(controller.customMeetingTemplates()) { template in
                        Button {
                            selectTemplate(template.id, for: meeting)
                        } label: {
                            let resolved = MeetingTemplates.customDefinition(from: template)
                            templateMenuItem(
                                title: template.name,
                                systemImage: resolved.icon,
                                isSelected: pendingTemplateID == template.id
                            )
                        }
                    }
                }
            }

            Divider()

            Button("Manage Templates…") {
                controller.showMeetingTemplatesManager()
            }
    }

    @ViewBuilder
    private func contentToolbar(for meeting: MeetingRecord) -> some View {
        HStack {
            Spacer()

            Button(action: {
                controller.copyToClipboard(activeCopyText(for: meeting))
            }) {
                HStack(spacing: 6) {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 10, weight: .semibold))
                    Text(copyButtonLabel)
                        .font(MuesliTheme.font(size: 12, weight: .semibold))
                }
                .foregroundStyle(MuesliTheme.accentText)
                .padding(.horizontal, MuesliTheme.spacing12)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall)
                        .fill(MuesliTheme.accent.opacity(MuesliTheme.accentTintRest))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall)
                        .strokeBorder(MuesliTheme.accent.opacity(0.35), lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: 980, alignment: .leading)
    }

    @ViewBuilder
    private func manualNotesToolbar(for meeting: MeetingRecord) -> some View {
        HStack(spacing: MuesliTheme.spacing8) {
            Spacer()

            if canEditManualNotes(for: meeting) { manualNotesSaveIndicator }

            markdownToolbarButton(systemImage: "textformat.size", label: "Heading") {
                manualEditorCommand = MarkdownEditorCommand(kind: .heading)
            }
            markdownToolbarButton(systemImage: "bold", label: "Bold") {
                manualEditorCommand = MarkdownEditorCommand(kind: .bold)
            }
            markdownToolbarButton(systemImage: "list.bullet", label: "Bullet") {
                manualEditorCommand = MarkdownEditorCommand(kind: .bullet)
            }
            markdownToolbarButton(systemImage: "checklist", label: "Checkbox") {
                manualEditorCommand = MarkdownEditorCommand(kind: .checkbox)
            }
        }
        .frame(maxWidth: 980, alignment: .leading)
    }

    private var manualNotesSaveIndicator: some View {
        Label(manualNotesSaveStatus.label, systemImage: "arrow.triangle.2.circlepath")
            .font(MuesliTheme.font(size: 12, weight: .medium))
            .foregroundStyle(MuesliTheme.textTertiary)
            .help(manualNotesSaveStatus.label)
            .accessibilityLabel(manualNotesSaveStatus.label)
    }

    @ViewBuilder
    private func statusChip(for meeting: MeetingRecord) -> some View {
        let isPreparing = isPreparingThisMeeting(meeting)
        let isPaused = meeting.status == .recording && appState.isMeetingRecordingPaused
        let label = isPreparing ? "Preparing" : isPaused ? "Paused" : meeting.status.displayLabel
        let color = isPreparing || isPaused ? MuesliTheme.transcribing : meeting.status.displayColor
        HStack(spacing: 6) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
            Text(label)
                .font(MuesliTheme.font(size: 12, weight: .semibold))
                .foregroundStyle(MuesliTheme.textSecondary)
                .lineLimit(1)
        }
        .fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, MuesliTheme.spacing8)
        .padding(.vertical, 6)
        .background(MuesliTheme.surfacePrimary)
        .clipShape(Capsule())
        .overlay(
            Capsule()
                .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
        )
        .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder
    private func recordingControlGroup(for meeting: MeetingRecord) -> some View {
        if meeting.status == .recording {
            if isPreparingThisMeeting(meeting) {
                meetingPreparationControlGroup(for: meeting)
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: MuesliTheme.spacing8) {
                        recordingStatus(for: meeting)
                        pauseResumeRecordingButton
                        stopRecordingButton
                        discardRecordingButton
                    }

                    VStack(alignment: .trailing, spacing: MuesliTheme.spacing8) {
                        recordingStatus(for: meeting)
                        HStack(spacing: MuesliTheme.spacing8) {
                            pauseResumeRecordingButton
                            stopRecordingButton
                            discardRecordingButton
                        }
                    }
                }
            }
        } else if controller.canDeleteMeeting(meeting), meeting.status == .noteOnly || meeting.status == .failed {
            HStack(spacing: MuesliTheme.spacing8) {
                statusChip(for: meeting)
                deleteButton
            }
        } else {
            statusChip(for: meeting)
        }
    }

    /// The resume control only makes sense on a finished meeting when no other
    /// recording/editing workflow is active.
    @ViewBuilder
    private func resumeChooserIfAvailable(for meeting: MeetingRecord) -> some View {
        if controller.canResumeFinishedMeeting(meeting),
           !appState.isMeetingRecording,
           !appState.isMeetingStarting,
           !isEditingNotes,
           !isEditingTranscript,
           !isSummarizing,
           !isRetranscribing {
            resumeRecordingButton(for: meeting)
        }
    }

    @ViewBuilder
    private func meetingPreparationControlGroup(for meeting: MeetingRecord) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: MuesliTheme.spacing8) {
                statusChip(for: meeting)
                meetingPreparationStatus
                cancelMeetingPreparationButton
            }
            .recordingControlsBackground()

            VStack(alignment: .trailing, spacing: MuesliTheme.spacing8) {
                statusChip(for: meeting)
                HStack(spacing: MuesliTheme.spacing8) {
                    meetingPreparationStatus
                    cancelMeetingPreparationButton
                }
                .recordingControlsBackground()
            }
        }
    }

    @ViewBuilder
    private func markdownToolbarButton(systemImage: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(MuesliTheme.textSecondary)
            .frame(width: 34, height: 30)
            .background(MuesliTheme.surfacePrimary)
            .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
            .overlay(
                RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall)
                    .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
    }

    @ViewBuilder
    private func exportMenu(for meeting: MeetingRecord) -> some View {
        let currentContent: MeetingExportContent = documentMode == .transcript ? .transcript : .notes
        let currentLabel = documentMode == .transcript ? "Export Transcript" : "Export Notes"
        Menu {
            Button {
                MeetingExporter.export(meeting: meeting, content: currentContent,
                    notesOverride: documentMode == .userNotes ? editableManualNotes : Self.notesExportOverride(for: meeting, citation: citationTarget(for: meeting)?.citation))
            } label: {
                Label(currentLabel, systemImage: documentMode == .transcript ? "text.quote" : "doc.text")
            }
            Button {
                MeetingExporter.export(meeting: meeting, content: .fullMeeting)
            } label: {
                Label("Export Full Meeting", systemImage: "doc.on.doc")
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 10, weight: .semibold))
                Text("Export")
                    .font(MuesliTheme.font(size: 12, weight: .semibold))
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
            }
            .foregroundStyle(MuesliTheme.accentText)
            .padding(.horizontal, MuesliTheme.spacing12)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall)
                    .fill(MuesliTheme.accent.opacity(MuesliTheme.accentTintRest))
            )
            .overlay(
                RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall)
                    .strokeBorder(MuesliTheme.accent.opacity(0.35), lineWidth: 1)
            )
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(isEditingNotes || isEditingTranscript)
    }

    private func compactMoreActionsMenu(
        for meeting: MeetingRecord,
        appliedTemplate: MeetingTemplateSnapshot
    ) -> some View {
        Menu {
            Menu {
                templateMenuItems(for: meeting, appliedTemplate: appliedTemplate)
            } label: {
                Label(
                    "Template: \(labelForSelection(on: meeting, appliedTemplate: appliedTemplate))",
                    systemImage: iconName(forSelectionOn: meeting, appliedTemplate: appliedTemplate)
                )
            }
            .disabled(meeting.status == .processing || isSummarizing)

            Menu {
                resummarizeMenuItems(for: meeting)
            } label: {
                Label(primarySummaryActionLabel(for: meeting), systemImage: "sparkles")
            }
            .disabled(isSummarizing || isRetranscribing)

            retranscribeAction(for: meeting, accessibilityIdentifier: "meeting.retranscription.menu.models")

            Button {
                toggleEditing(for: meeting)
            } label: {
                Label(editButtonLabel, systemImage: "pencil")
            }
            .disabled(isRetranscribing || documentMode == .userNotes)

            if meeting.savedRecordingPath != nil || controller.canDeleteMeeting(meeting) {
                Divider()

                if let savedRecordingPath = meeting.savedRecordingPath {
                    Button {
                        controller.revealRecordingInFinder(path: savedRecordingPath)
                    } label: {
                        Label("Show Recording", systemImage: "folder")
                    }
                }

                if controller.canDeleteMeeting(meeting) {
                    Button(role: .destructive) {
                        showDeleteConfirmation = true
                    } label: {
                        Label("Delete Meeting", systemImage: "trash")
                    }
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(MuesliTheme.textSecondary)
                .frame(width: 30, height: 28)
                .background(MuesliTheme.surfacePrimary)
                .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
                .overlay(
                    RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall)
                        .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
                )
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("More actions")
    }

    private func templateMenuItem(title: String, systemImage: String, isSelected: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: isSelected ? "checkmark" : systemImage)
                .frame(width: 12)
            Text(title)
        }
    }

    @ViewBuilder
    private func iconButton(_ systemImage: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.system(size: 10))
                Text(label)
                    .font(MuesliTheme.font(size: 11, weight: .medium))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(MuesliTheme.textSecondary)
            .padding(.horizontal, MuesliTheme.spacing8)
            .padding(.vertical, 5)
            .background(MuesliTheme.surfacePrimary)
            .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
            .overlay(
                RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall)
                    .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    private var deleteButton: some View {
        iconButton("trash", label: "Delete") {
            showDeleteConfirmation = true
        }
    }

    private var meetingPreparationStatus: some View {
        HStack(spacing: 6) {
            ProgressView()
                .controlSize(.small)
                .frame(width: 14, height: 14)
                .accessibilityLabel("Preparing transcription")
            Text(appState.meetingStartStatus ?? "Meeting transcription will start shortly.")
                .font(MuesliTheme.font(size: 12, weight: .semibold))
                .foregroundStyle(MuesliTheme.textSecondary)
                .lineLimit(1)
        }
        .padding(.horizontal, MuesliTheme.spacing12)
        .padding(.vertical, 7)
        .background(MuesliTheme.surfacePrimary)
        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
        .overlay(
            RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall)
                .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
        )
    }

    private var cancelMeetingPreparationButton: some View {
        iconButton("xmark", label: "Cancel") {
            controller.cancelMeetingPreparation()
        }
        .help("Cancel meeting preparation")
    }

    private var pauseResumeRecordingButton: some View {
        let isPaused = appState.isMeetingRecordingPaused
        return RecordingPauseButton(isPaused: isPaused) {
            controller.toggleMeetingRecordingPause()
        }
        .disabled(!appState.isMeetingRecording)
        .help(isPaused ? "Resume recording" : "Pause recording")
    }

    /// Shown on a finished meeting when no recording is active. A split control:
    /// the left segment resumes recording into this meeting artifact; the right
    /// chevron opens a menu that also offers starting a linked follow-up meeting.
    /// (Not `Menu(primaryAction:)` — with a plain custom label on macOS the
    /// chevron segment doesn't render, leaving the menu unreachable.)
    @ViewBuilder
    private func resumeRecordingButton(for meeting: MeetingRecord) -> some View {
        HStack(spacing: 0) {
            Button {
                controller.resumeFinishedMeeting(meetingID: meeting.id)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "record.circle")
                        .font(.system(size: 10, weight: .semibold))
                    Text("Resume")
                        .font(MuesliTheme.font(size: 12, weight: .semibold))
                }
                .foregroundStyle(MuesliTheme.onAccent)
                .padding(.horizontal, MuesliTheme.spacing12)
                .padding(.vertical, 7)
                .background(MuesliTheme.accent)
            }
            .buttonStyle(.plain)
            .help("Resume recording")

            Rectangle()
                .fill(MuesliTheme.onAccent.opacity(0.22))
                .frame(width: 1)
                .background(MuesliTheme.accent)

            Menu {
                Button {
                    controller.resumeFinishedMeeting(meetingID: meeting.id)
                } label: {
                    Label("Resume recording", systemImage: "record.circle")
                }
                Button {
                    controller.startFollowUpMeeting(fromMeetingID: meeting.id)
                } label: {
                    Label("Start a follow-up", systemImage: "arrow.turn.down.right")
                }
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(MuesliTheme.onAccent)
                    .padding(.horizontal, 8)
                    .frame(maxHeight: .infinity)
                    .background(MuesliTheme.accent)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize(horizontal: true, vertical: false)
            .help("Resume recording, or start a follow-up meeting")
            .accessibilityLabel("More resume options")
        }
        .fixedSize()
        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
        .overlay(
            RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall)
                .strokeBorder(MuesliTheme.accent.opacity(0.35), lineWidth: 1)
        )
    }

    private var stopRecordingButton: some View {
        Button {
            if let meeting {
                flushTitleSave(meetingID: meeting.id)
            }
            controller.stopMeetingRecording()
        } label: {
            RecordingControlLabel(title: "Stop", systemImage: "stop.fill")
        }
        .buttonStyle(.muesli(.recording))
        .disabled(!appState.isMeetingRecording)
        .help("Stop recording")
    }

    private var discardRecordingButton: some View {
        Button { controller.discardMeetingWithConfirmation() } label: {
            Image(systemName: "xmark")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(MuesliTheme.textSecondary)
                .frame(width: 32, height: 32)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Discard recording")
        .accessibilityLabel("Discard recording")
        .disabled(!appState.isMeetingRecording)
    }

    /// Breadcrumb strip shown when this meeting is part of a follow-up thread:
    /// a link to the direct predecessor, total thread size, and direct follow-ups
    /// in chronological order. Root meetings show no predecessor link.
    @ViewBuilder
    private var threadBreadcrumb: some View {
        if let threadContext {
            VStack(alignment: .leading, spacing: 4) {
                if let predecessor = threadContext.predecessor {
                    threadLink(
                        icon: "arrow.turn.left.up",
                        text: "Follow-up to: \(predecessor.title) \u{00B7} \(MeetingBrowserLogic.formatStartTime(predecessor.startTime))",
                        targetID: predecessor.id
                    )
                }
                Text("Thread \u{00B7} \(threadContext.count) meetings")
                    .font(MuesliTheme.font(size: 11, weight: .medium))
                    .foregroundStyle(MuesliTheme.textTertiary)
                switch threadContext.successors.count {
                case 0:
                    EmptyView()
                case 1:
                    if let successor = threadContext.successors.first {
                        threadLink(
                            icon: "arrow.turn.left.down",
                            text: "Followed by: \(successor.title) \u{00B7} \(MeetingBrowserLogic.formatStartTime(successor.startTime))",
                            targetID: successor.id
                        )
                    }
                default:
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Follow-ups (\(threadContext.successors.count))")
                            .font(MuesliTheme.font(size: 11, weight: .medium))
                            .foregroundStyle(MuesliTheme.textTertiary)
                        ForEach(threadContext.successors) { successor in
                            threadLink(
                                icon: "arrow.turn.left.down",
                                text: "\(successor.title) \u{00B7} \(MeetingBrowserLogic.formatStartTime(successor.startTime))",
                                targetID: successor.id
                            )
                        }
                    }
                }
            }
        }
    }

    private func threadLink(icon: String, text: String, targetID: Int64) -> some View {
        Button {
            if appState.meetingDetailReturnDestination == .timeline {
                controller.showTimelineMeetingDocument(id: targetID)
            } else {
                controller.showMeetingDocument(id: targetID)
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 9, weight: .semibold))
                Text(text)
                    .font(MuesliTheme.font(size: 11, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(MuesliTheme.accentText)
            // Stacked links sit 3pt apart, so only close the icon/text gap rather than grow them.
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Open this meeting")
    }

    @ViewBuilder
    private func folderPill(for meeting: MeetingRecord) -> some View {
        let currentFolder = meeting.folderID.flatMap { fid in
            appState.folders.first(where: { $0.id == fid })
        }
        let hasFolder = currentFolder != nil
        Button {
            showFolderPopover.toggle()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: hasFolder ? "folder.fill" : "folder.badge.plus")
                    .font(.system(size: 10))
                Text(currentFolder?.name ?? "Add to folder")
                    .font(MuesliTheme.font(size: 11, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.horizontal, MuesliTheme.spacing8)
            .frame(height: MeetingHeaderLayout.contextControlHeight)
        }
        .buttonStyle(.muesli(hasFolder ? .tinted : .secondary))
        .help(hasFolder ? "Change folder" : "Add to folder")
        .popover(isPresented: $showFolderPopover, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 0) {
                if !appState.folders.isEmpty {
                    ForEach(appState.folders) { folder in
                        let isActive = meeting.folderID == folder.id
                        folderPopoverRow(icon: "folder", label: folder.name, isActive: isActive) {
                            controller.moveMeeting(id: meeting.id, toFolder: isActive ? nil : folder.id)
                            showFolderPopover = false
                        }
                    }
                    Divider().padding(.vertical, 4)
                }
                folderPopoverRow(icon: "folder.badge.plus", label: "New Folder...") {
                    showFolderPopover = false
                    newFolderName = ""
                    showNewFolderPrompt = true
                }
            }
            .padding(8)
            .frame(minWidth: 200)
        }
        .alert("New Folder", isPresented: $showNewFolderPrompt) {
            TextField("Folder name", text: $newFolderName)
            Button("Create") {
                let trimmed = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return }
                controller.createFolderAndMoveMeeting(name: trimmed, meetingID: meeting.id)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Create a new folder and move this meeting into it.")
        }
    }

    @ViewBuilder
    private func folderPopoverRow(icon: String, label: String, isActive: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 11))
                    .frame(width: 16)
                Text(label)
                    .font(MuesliTheme.callout())
                Spacer()
                if isActive {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(MuesliTheme.accentText)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
        .buttonStyle(.muesli(.quiet))
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    @ViewBuilder
    private func summaryHeaderBanner(for meeting: MeetingRecord) -> some View {
        if !showsManualNotesEditor(for: meeting),
           documentMode == .notes,
           meeting.status != .recording,
           meeting.status != .processing,
           !isEditingNotes,
           MeetingSummaryClient.isSummaryFailureNotes(meeting.formattedNotes) {
            summaryFailureRecoveryBanner(for: meeting)
        } else if !showsManualNotesEditor(for: meeting), isRawTranscript(meeting), documentMode == .notes {
            transcriptCTA
        }
    }

    @ViewBuilder
    private func summaryFailureRecoveryBanner(for meeting: MeetingRecord) -> some View {
        let readyProviders = controller.readySummaryProviders()
        let selectedProvider: MeetingSummaryBackendOption? = {
            if let recoverySummaryBackend, readyProviders.contains(recoverySummaryBackend) {
                return recoverySummaryBackend
            }
            return readyProviders.first
        }()
        let titleAndCopy = HStack(alignment: .top, spacing: MuesliTheme.spacing8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(MuesliTheme.recording)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                Text("Summary couldn't be generated")
                    .font(MuesliTheme.callout().weight(.semibold))
                    .foregroundStyle(MuesliTheme.textPrimary)
                Text(selectedProvider != nil
                     ? "Pick a ready backend to generate notes now, or update your primary backend in Settings."
                     : "Configure a summary backend in Settings to generate meeting notes.")
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        let controls = HStack(spacing: MuesliTheme.spacing8) {
            if let activeProvider = selectedProvider {
                if readyProviders.count > 1 {
                    Menu {
                        ForEach(readyProviders, id: \.backend) { provider in
                            Button {
                                recoverySummaryBackend = provider
                            } label: {
                                HStack {
                                    Text(provider.label)
                                    if provider == activeProvider {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text(activeProvider.label)
                                .font(MuesliTheme.captionMedium())
                                .foregroundStyle(MuesliTheme.textPrimary)
                                .lineLimit(1)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(MuesliTheme.textTertiary)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(MuesliTheme.backgroundRaised)
                        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
                        .overlay(
                            RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall)
                                .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
                        )
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .disabled(isSummarizing)
                    .accessibilityLabel("Choose backend to generate notes")
                }
                Button {
                    resummarizeWithRecoveryBackend(meeting, backend: activeProvider)
                } label: {
                    HStack(spacing: 6) {
                        if isSummarizing {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "sparkles")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        Text(isSummarizing
                             ? "Generating…"
                             : (readyProviders.count > 1 ? "Generate notes" : "Generate with \(activeProvider.label)"))
                            .font(MuesliTheme.captionMedium())
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                }
                .buttonStyle(.muesli(.primary, shape: .rounded(MuesliTheme.cornerSmall)))
                .disabled(isSummarizing)
                Button {
                    controller.showMeetingSummarySettings()
                } label: {
                    Text("Settings")
                        .font(MuesliTheme.captionMedium())
                        .foregroundStyle(MuesliTheme.textSecondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.muesli(.quiet, shape: .rounded(MuesliTheme.cornerSmall)))
                .disabled(isSummarizing)
            } else {
                Button {
                    controller.showMeetingSummarySettings()
                } label: {
                    Text("Open Settings")
                        .font(MuesliTheme.captionMedium())
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.muesli(.primary, shape: .rounded(MuesliTheme.cornerSmall)))
            }
        }
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: MuesliTheme.spacing12) {
                titleAndCopy
                Spacer(minLength: MuesliTheme.spacing8)
                controls
            }
            VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
                titleAndCopy
                controls
            }
        }
        .padding(MuesliTheme.spacing12)
        .background(MuesliTheme.surfacePrimary)
        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
        .overlay(
            RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall)
                .strokeBorder(MuesliTheme.recording.opacity(0.35), lineWidth: 1)
        )
    }

    private func resummarizeWithRecoveryBackend(_ meeting: MeetingRecord, backend: MeetingSummaryBackendOption) {
        var overrideConfig = appState.config
        overrideConfig.meetingSummaryBackend = backend.backend
        overrideConfig.meetingSummaryFallbackBackend = ""
        beginSummary(for: meeting, summaryConfig: overrideConfig)
    }

    private var transcriptCTA: some View {
        HStack(spacing: MuesliTheme.spacing8) {
            if hasApiKey {
                Image(systemName: "sparkles")
                    .foregroundStyle(MuesliTheme.accent)
                Text("Use \(primarySummaryActionLabel) to turn this raw transcript into AI meeting notes and a cleaned-up title.")
                    .font(MuesliTheme.callout())
                    .foregroundStyle(MuesliTheme.textSecondary)
            } else {
                Image(systemName: "key.fill")
                    .foregroundStyle(MuesliTheme.accent)
                Text("Configure \(appState.selectedMeetingSummaryBackend.label) in Settings to generate meeting notes")
                    .font(MuesliTheme.callout())
                    .foregroundStyle(MuesliTheme.textSecondary)
                Spacer()
                Button("Open Settings") {
                    controller.openHistoryWindow(tab: .settings)
                }
                .font(MuesliTheme.font(size: 12, weight: .medium))
                .foregroundStyle(MuesliTheme.accentText)
                .buttonStyle(.plain)
            }
        }
        .padding(MuesliTheme.spacing12)
        .background(MuesliTheme.accent.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
    }

    @ViewBuilder
    private func activeMeetingAudioWarningBanner(for meeting: MeetingRecord) -> some View {
        let isCompletedNotice = meeting.status != .recording
        let candidateWarning = isCompletedNotice
            ? appState.completedMeetingAudioWarning
            : appState.activeMeetingAudioWarning
        if let warning = candidateWarning,
           warning.meetingID == meeting.id {
            HStack(alignment: .center, spacing: MuesliTheme.spacing8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.orange)
                Text(warning.message)
                    .font(MuesliTheme.callout())
                    .foregroundStyle(MuesliTheme.textPrimary)
                Spacer(minLength: MuesliTheme.spacing8)
                if let action = warning.action {
                    switch action {
                    case .reconnectSystemAudio:
                        Button(appState.isReconnectingMeetingSystemAudio ? "Reconnecting…" : "Reconnect audio") {
                            controller.reconnectActiveMeetingSystemAudio(meetingID: meeting.id)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(appState.isMeetingRecordingPaused || appState.isReconnectingMeetingSystemAudio)
                    case .openSystemAudioSettings:
                        Button("Open Settings") {
                            CoreAudioSystemRecorder.openSystemAudioSettings()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                if isCompletedNotice || warning.isDismissible {
                    Button {
                        if isCompletedNotice {
                            controller.dismissCompletedMeetingAudioWarning(meetingID: meeting.id)
                        } else {
                            controller.dismissActiveMeetingAudioWarning(meetingID: meeting.id)
                        }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(MuesliTheme.textSecondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss warning")
                }
            }
            .padding(MuesliTheme.spacing12)
            .background(Color.orange.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
            .overlay(
                RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall)
                    .strokeBorder(Color.orange.opacity(0.35), lineWidth: 1)
            )
        }
    }

    private var hasApiKey: Bool {
        controller.canUseConfiguredSummaryProviderOrFallback()
    }

    private var primarySummaryActionLabel: String {
        guard let meeting else { return "Re-summarize" }
        return primarySummaryActionLabel(for: meeting)
    }

    private var copyButtonLabel: String {
        "Copy"
    }

    private var editButtonLabel: String {
        if isEditingNotes || isEditingTranscript {
            return "Done"
        }
        return documentMode == .transcript ? "Edit Transcript" : "Edit Notes"
    }

    private func primarySummaryActionLabel(for meeting: MeetingRecord) -> String {
        hasPendingTemplateChange(for: meeting) ? "Apply Template" : "Re-summarize"
    }

    private func activeCopyText(for meeting: MeetingRecord) -> String {
        switch documentMode {
        case .userNotes:
            return Self.copyContent(for: meeting, content: .userNotes, editedText: editableManualNotes)
        case .notes:
            return Self.copyContent(for: meeting, content: .notes,
                                    editedText: isEditingNotes ? editableNotes : nil,
                                    citation: isEditingNotes ? editingNotesCitation : citationTarget(for: meeting)?.citation)
        case .transcript:
            return Self.copyContent(for: meeting, content: .transcript,
                                    editedText: isEditingTranscript ? editableTranscript : nil)
        }
    }

    /// Composes exactly the body selected by Copy, including unsaved edits.
    static func copyContent(
        for meeting: MeetingRecord,
        content: MeetingDocumentMode,
        editedText: String? = nil,
        citation: MeetingChatCitation? = nil
    ) -> String {
        var body: String
        switch content {
        case .userNotes:
            body = editedText ?? meeting.manualNotes
        case .notes:
            body = editedText ?? notesCopyContent(for: meeting, citation: citation)
            // The raw-notes editor includes a display-only title. Remove only
            // that exact leading heading before adding the metadata title.
            if editedText != nil, !usesManualNotes(for: meeting, citation: citation),
               meeting.notesState != .structuredNotes {
                let title = "# \(meeting.title)"
                if body == title {
                    body = ""
                } else {
                    for newline in ["\r\n", "\n"] {
                        let prefix = title + newline
                        if body.hasPrefix(prefix) {
                            body = String(body.dropFirst(prefix.count))
                            break
                        }
                    }
                }
            }
        case .transcript:
            body = editedText ?? meeting.rawTranscript
        }
        let wordCount = body.split(whereSeparator: { $0.isWhitespace }).count
        return MeetingExporter.metadataHeader(for: meeting, wordCount: wordCount) + "\n" + body
    }

    private func isRawTranscript(_ meeting: MeetingRecord) -> Bool {
        meeting.source != .granolaImport && meeting.notesState != .structuredNotes
    }

    private func hasPendingTemplateChange(for meeting: MeetingRecord) -> Bool {
        resolvedPendingTemplateDefinition(for: meeting).id != controller.meetingTemplateSnapshot(for: meeting).id
    }

    private func labelForSelection(on meeting: MeetingRecord, appliedTemplate: MeetingTemplateSnapshot) -> String {
        if pendingTemplateID == appliedTemplate.id {
            return appliedTemplate.name
        }
        return resolvedPendingTemplateDefinition(for: meeting).title
    }

    private func iconName(forSelectionOn meeting: MeetingRecord, appliedTemplate: MeetingTemplateSnapshot) -> String {
        if pendingTemplateID == appliedTemplate.id {
            return iconName(for: appliedTemplate)
        }
        return resolvedPendingTemplateDefinition(for: meeting).icon
    }

    private func iconName(for snapshot: MeetingTemplateSnapshot) -> String {
        switch snapshot.kind {
        case .auto:
            return MeetingTemplates.auto.icon
        case .builtin, .custom:
            return MeetingTemplates.resolveDefinition(
                id: snapshot.id,
                customTemplates: appState.config.customMeetingTemplates
            ).icon
        }
    }

    static func notesContent(for meeting: MeetingRecord, citation: MeetingChatCitation? = nil) -> String {
        if usesManualNotes(for: meeting, citation: citation) {
            return meeting.manualNotes
        }
        if meeting.source == .granolaImport { return meeting.formattedNotes }
        if meeting.notesState != .structuredNotes {
            return "# \(meeting.title)\n\n## Raw Transcript\n\n\(meeting.rawTranscript)"
        }
        return meeting.formattedNotes
    }

    static func saveNotes(
        for meeting: MeetingRecord,
        notes: String,
        citation: MeetingChatCitation? = nil,
        source: MeetingNotesSource? = nil,
        controller: MuesliController
    ) {
        if (source ?? notesSource(for: meeting, citation: citation)) == .manual {
            controller.updateMeetingManualNotes(id: meeting.id, notes: notes)
        } else {
            controller.updateMeetingNotes(id: meeting.id, notes: notes)
        }
    }

    /// Capture this on entering the editor; autosave can change the fallback predicate.
    static func notesSource(for meeting: MeetingRecord, citation: MeetingChatCitation? = nil) -> MeetingNotesSource {
        usesManualNotes(for: meeting, citation: citation) ? .manual : .summary
    }

    private static func usesManualNotes(for meeting: MeetingRecord, citation: MeetingChatCitation?) -> Bool {
        meeting.status == .noteOnly || meeting.usesImportedManualNotes
            || (citation?.meetingID == meeting.id && citation?.kind == .manualNotes)
    }

    /// The notes action exports the same source the detail view displays. Other
    /// export modes retain their normal transcript/full-meeting composition.
    static func notesExportOverride(for meeting: MeetingRecord, citation: MeetingChatCitation? = nil) -> String? {
        if usesManualNotes(for: meeting, citation: citation) { return meeting.manualNotes }
        return meeting.source == .granolaImport ? meeting.formattedNotes : nil
    }

    static func notesCopyContent(for meeting: MeetingRecord, citation: MeetingChatCitation? = nil) -> String {
        if usesManualNotes(for: meeting, citation: citation) {
            return meeting.manualNotes
        }
        if meeting.source == .granolaImport { return meeting.formattedNotes }
        if meeting.notesState != .structuredNotes {
            return "## Raw Transcript\n\n\(meeting.rawTranscript)"
        }
        return meeting.formattedNotes
    }

    static func defaultDocumentMode(for meeting: MeetingRecord) -> MeetingDocumentMode {
        if meeting.status == .noteOnly || meeting.status == .recording || meeting.status == .processing || meeting.status == .failed {
            return .notes
        }
        if meeting.source == .granolaImport {
            return !meeting.manualNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !meeting.formattedNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? .notes : .transcript
        }
        return meeting.notesState == .structuredNotes
            ? MeetingDocumentMode.notes
            : MeetingDocumentMode.transcript
    }

    private func debounceSaveTitle(meetingID: Int64) {
        titleSaveTask?.cancel()
        let title = editableTitle
        let c = controller
        c.cacheMeetingTitle(id: meetingID, title: title)
        let item = DispatchWorkItem { c.updateMeetingTitle(id: meetingID, title: title) }
        titleSaveTask = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: item)
    }

    private func flushTitleSave(meetingID: Int64) {
        titleSaveTask?.cancel()
        titleSaveTask = nil
        controller.updateMeetingTitle(id: meetingID, title: editableTitle)
    }

    private func debounceSaveNotes(for meeting: MeetingRecord) {
        notesSaveTask?.cancel()
        let notes = editableNotes
        let citation = editingNotesCitation
        let source = editingNotesSource
        let c = controller
        let item = DispatchWorkItem { Self.saveNotes(for: meeting, notes: notes, citation: citation, source: source, controller: c) }
        notesSaveTask = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: item)
    }

    private func debounceSaveTranscript(meetingID: Int64) {
        transcriptSaveTask?.cancel()
        let transcript = editableTranscript
        let c = controller
        let item = DispatchWorkItem { c.updateMeetingTranscript(id: meetingID, transcript: transcript) }
        transcriptSaveTask = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: item)
    }

    private func saveManualNotes(meetingID: Int64, notes: String) {
        manualNotesSaveStatus = .saving
        controller.cacheMeetingManualNotes(id: meetingID, notes: notes)
        scheduleManualNotesSaveStatusCheck(meetingID: meetingID, notes: notes)
    }

    private func scheduleManualNotesSaveStatusCheck(meetingID: Int64, notes: String) {
        manualNotesSaveStatusTask?.cancel()
        let item = DispatchWorkItem {
            guard loadedMeetingID == meetingID else { return }
            guard editableManualNotes == notes else { return }
            if controller.hasPersistedMeetingManualNotes(id: meetingID, notes: notes) {
                manualNotesSaveStatus = .saved
            }
        }
        manualNotesSaveStatusTask = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9, execute: item)
    }

    private var summaryErrorBinding: Binding<Bool> {
        Binding(
            get: { summaryErrorMessage != nil },
            set: { isPresented in
                if !isPresented {
                    summaryErrorMessage = nil
                }
            }
        )
    }

    private var retranscriptionErrorBinding: Binding<Bool> {
        Binding(
            get: { retranscriptionErrorMessage != nil },
            set: { isPresented in
                if !isPresented {
                    retranscriptionErrorMessage = nil
                }
            }
        )
    }

    private var transcriptResummaryPromptBinding: Binding<Bool> {
        Binding(
            get: { transcriptResummaryPromptMeetingID != nil },
            set: { isPresented in
                if !isPresented {
                    transcriptResummaryPromptMeetingID = nil
                }
            }
        )
    }

    private static func shouldPromptForTranscriptResummary(
        hadStructuredNotes: Bool,
        originalTranscript: String?,
        editedTranscript: String
    ) -> Bool {
        guard hadStructuredNotes, let originalTranscript else { return false }
        return originalTranscript != editedTranscript
    }

    private func resummarizeAfterTranscriptEdit() {
        guard let meetingID = transcriptResummaryPromptMeetingID else { return }
        transcriptResummaryPromptMeetingID = nil
        guard let updatedMeeting = controller.meeting(id: meetingID) else { return }
        controller.resummarize(meeting: updatedMeeting) { [meetingID] result in
            switch result {
            case .success:
                if let refreshed = controller.meeting(id: meetingID) {
                    syncLocalState(with: refreshed)
                }
            case .failure(let error):
                summaryErrorMessage = error.localizedDescription
            }
        }
    }

    private func resolvedPendingTemplateDefinition(for meeting: MeetingRecord) -> MeetingTemplateDefinition {
        if let resolved = MeetingTemplates.resolveExactDefinition(
            id: pendingTemplateID,
            customTemplates: appState.config.customMeetingTemplates
        ) {
            return resolved
        }
        return MeetingTemplates.resolveDefinition(
            id: controller.meetingTemplateSnapshot(for: meeting).id,
            customTemplates: appState.config.customMeetingTemplates
        )
    }

    private func syncPendingTemplateSelectionIfNeeded(for meeting: MeetingRecord?) {
        guard let meeting else { return }
        guard MeetingTemplates.resolveExactDefinition(
            id: pendingTemplateID,
            customTemplates: appState.config.customMeetingTemplates
        ) == nil else {
            return
        }
        pendingTemplateID = controller.meetingTemplateSnapshot(for: meeting).id
    }

    private func syncLocalState(with meeting: MeetingRecord?) {
        let previousMeetingID = loadedMeetingID
        let meetingChanged = previousMeetingID != meeting?.id
        loadedMeetingID = meeting?.id
        threadContext = meeting.flatMap { controller.meetingThreadContext(for: $0.id) }
        editableTitle = meeting?.title ?? ""
        if meetingChanged || !isEditingNotes {
            editableNotes = meeting.map { Self.notesContent(for: $0, citation: citationTarget(for: $0)?.citation) } ?? ""
        }
        if meetingChanged || !isEditingTranscript {
            editableTranscript = meeting?.rawTranscript ?? ""
        }
        if meetingChanged {
            editableManualNotes = meeting?.manualNotes ?? ""
            manualNotesSaveStatus = .saved
            transcriptResummaryPromptMeetingID = nil
            transcriptEditOriginalTranscript = nil
            transcriptEditHadStructuredNotes = false
            recoverySummaryBackend = nil
        } else {
            syncManualNotesState(with: meeting)
        }
        pendingTemplateID = meeting.map { controller.meetingTemplateSnapshot(for: $0).id } ?? controller.defaultMeetingTemplate().id
        if meetingChanged {
            hasNotesSelection = false
            showRecordingDetails = false
            documentMode = meeting.map(Self.defaultDocumentMode(for:)) ?? .notes
            isEditingNotes = false
            editingNotesCitation = nil
            editingNotesSource = nil
            isEditingTranscript = false
            showFolderPopover = false
            showNewFolderPrompt = false
            newFolderName = ""
        }
    }

    private func syncManualNotesState(with meeting: MeetingRecord?) {
        let persistedManualNotes = meeting?.manualNotes ?? ""
        if manualNotesSaveStatus == .saving, editableManualNotes != persistedManualNotes {
            return
        }
        editableManualNotes = persistedManualNotes
        manualNotesSaveStatus = .saved
    }

    private func formatDuration(_ seconds: Double) -> String {
        let rounded = Int(seconds.rounded())
        if rounded >= 3600 {
            return "\(rounded / 3600)h \((rounded % 3600) / 60)m"
        }
        if rounded >= 60 {
            let m = rounded / 60
            let s = rounded % 60
            return s == 0 ? "\(m)m" : "\(m)m \(s)s"
        }
        return "\(rounded)s"
    }
}

private extension View {
    func recordingControlsBackground() -> some View {
        padding(5)
            .background(MuesliTheme.backgroundRaised)
            .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
            .overlay(
                RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall)
                    .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
            )
    }

    @ViewBuilder
    func manualNotesEditorChrome(compact: Bool) -> some View {
        if compact {
            self
        } else {
            clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
                .overlay(
                    RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall)
                        .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
                )
        }
    }
}

struct MarqueeTitleTextField: View {
    @Binding var text: String
    var titleSize: CGFloat = 30
    let onSubmit: () -> Void
    let onTextChange: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovering = false
    @State private var contentWidth: CGFloat = 0
    @State private var containerWidth: CGFloat = 0
    @State private var marqueeOffset: CGFloat = 0
    @State private var marqueeRunID = UUID()
    @FocusState private var isTitleFocused: Bool

    private var titleFont: Font { MuesliTheme.font(size: titleSize, weight: .bold) }

    var body: some View {
        // AppKit clips the custom font in the unfocused field cell, while its
        // focused editor renders correctly. Use SwiftUI text for presentation
        // and keep the native field mounted for focus, selection, and undo.
        TextField("Meeting Title", text: $text)
            .font(titleFont)
            .foregroundStyle(isTitleFocused ? MuesliTheme.textPrimary : Color.clear)
            .textFieldStyle(.plain)
            .lineLimit(1)
            .fixedSize(horizontal: false, vertical: true)
            .focused($isTitleFocused)
            .onSubmit(onSubmit)
            .onChange(of: text) { _, _ in
                onTextChange()
                restartMarqueeIfNeeded()
            }
            .onChange(of: isTitleFocused) { _, _ in
                restartMarqueeIfNeeded()
            }
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .leading) {
                Text(text.isEmpty ? "Meeting Title" : text)
                    .font(titleFont)
                    .foregroundStyle(MuesliTheme.textPrimary)
                    .lineLimit(1)
                    .fixedSize(horizontal: shouldShowMarquee, vertical: true)
                    .offset(x: marqueeOffset)
                    .opacity(isTitleFocused ? 0 : 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .clipped()
        .contentShape(Rectangle())
        .background(
            GeometryReader { proxy in
                Color.clear.preference(key: TitleContainerWidthPreferenceKey.self, value: proxy.size.width)
            }
        )
        .overlay(
            Text(text.isEmpty ? "Meeting Title" : text)
                .font(titleFont)
                .fontWeight(.bold)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .hidden()
                .background(
                    GeometryReader { proxy in
                        Color.clear.preference(key: TitleContentWidthPreferenceKey.self, value: proxy.size.width)
                    }
                )
                .allowsHitTesting(false)
        )
        .onTapGesture {
            isTitleFocused = true
        }
        .onPreferenceChange(TitleContainerWidthPreferenceKey.self) { width in
            guard abs(containerWidth - width) > 0.5 else { return }
            containerWidth = width
            restartMarqueeIfNeeded()
        }
        .onPreferenceChange(TitleContentWidthPreferenceKey.self) { width in
            guard abs(contentWidth - width) > 0.5 else { return }
            contentWidth = width
            restartMarqueeIfNeeded()
        }
        .onHover { hovering in
            isHovering = hovering
            restartMarqueeIfNeeded()
        }
        .onChange(of: reduceMotion) { _, _ in
            restartMarqueeIfNeeded()
        }
    }

    private var overflowDistance: CGFloat {
        max(contentWidth - containerWidth, 0)
    }

    /// Reduce Motion keeps the truncated, editable title instead of scrolling it.
    private var shouldShowMarquee: Bool {
        !reduceMotion && containerWidth > 0 && isHovering && !isTitleFocused && overflowDistance > 24
    }

    private func restartMarqueeIfNeeded() {
        guard shouldShowMarquee else {
            if marqueeOffset != 0 {
                let runID = UUID()
                marqueeRunID = runID
                withAnimation(MuesliMotion.animation(.easeOut(duration: 0.18), reduceMotion: reduceMotion)) {
                    marqueeOffset = 0
                }
            }
            return
        }

        let runID = UUID()
        marqueeRunID = runID

        marqueeOffset = 0
        let distance = overflowDistance + 28
        let duration = min(max(Double(distance) / 42.0, 3.0), 12.0)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            guard marqueeRunID == runID, shouldShowMarquee else { return }
            withAnimation(.linear(duration: duration).repeatForever(autoreverses: false)) {
                marqueeOffset = -distance
            }
        }
    }
}

private struct TitleContainerWidthPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct TitleContentWidthPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

struct TranscriptChatMessage: Identifiable, Equatable {
    let id: Int
    let timestamp: String?
    let speaker: String?
    let text: String

    var isUser: Bool {
        speaker?.localizedCaseInsensitiveCompare("You") == .orderedSame
    }

    static func messages(
        from transcript: String,
        startingAt firstID: Int = 0,
        knownSpeakerLabels: Set<String> = []
    ) -> [TranscriptChatMessage] {
        let normalizedKnownLabels = Set(
            knownSpeakerLabels
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        )
        let normalized = transcript.replacingOccurrences(of: "\r\n", with: "\n")
        let rawLines = normalized
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)

        var messages: [TranscriptChatMessage] = []
        for rawLine in rawLines {
            let trimmedLine = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedLine.isEmpty else { continue }
            let parsed = parseLine(
                rawLine,
                trimmedLine: trimmedLine,
                id: firstID + messages.count,
                knownSpeakerLabels: normalizedKnownLabels
            )
            messages.append(parsed)
        }

        return messages
    }

    private static func parseLine(
        _ rawLine: String,
        trimmedLine: String,
        id: Int,
        knownSpeakerLabels: Set<String>
    ) -> TranscriptChatMessage {
        if let parsed = SpeakerTranscriptRewriter.parseSpeakerLinePrefix(
            rawLine,
            knownSpeakerLabels: knownSpeakerLabels
        ) {
            let fallbackText = String(rawLine.dropFirst(parsed.prefix.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return TranscriptChatMessage(
                id: id,
                timestamp: parsed.timestamp,
                speaker: parsed.label,
                text: parsed.body.isEmpty ? fallbackText : parsed.body
            )
        }

        if rawLine.hasPrefix("["),
           let timestampEnd = rawLine.firstIndex(of: "]") {
            let timestamp = String(rawLine[rawLine.index(after: rawLine.startIndex)..<timestampEnd])
            let remainderStart = rawLine.index(after: timestampEnd)
            let remainder = rawLine[remainderStart...]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return TranscriptChatMessage(
                id: id,
                timestamp: timestamp.isEmpty ? nil : timestamp,
                speaker: nil,
                text: remainder.isEmpty ? trimmedLine : remainder
            )
        }

        return TranscriptChatMessage(
            id: id,
            timestamp: nil,
            speaker: nil,
            text: trimmedLine
        )
    }

    static func isBuiltInSpeakerLabel(_ candidate: String) -> Bool {
        SpeakerTranscriptRewriter.isBuiltInSpeakerLabel(candidate)
    }

    static func isLikelySpeakerLabel(_ candidate: String) -> Bool {
        isLikelySpeakerLabel(candidate, allowLowercaseNonBuiltIn: true)
    }

    private static func isLikelySpeakerLabel(_ candidate: String, allowLowercaseNonBuiltIn: Bool) -> Bool {
        SpeakerTranscriptRewriter.isLikelySpeakerLabel(
            candidate,
            allowLowercaseNonBuiltIn: allowLowercaseNonBuiltIn
        )
    }
}

private struct RelatedMeetingsSection: View {
    let meetingID: Int64
    let controller: MuesliController
    @State private var meetings: [RelatedMeeting] = []
    @State private var limit = 5
    @State private var requestID = UUID()
    @State private var navigationTask: Task<Void, Never>?
    @State private var hasMore = false
    @State private var loadingMore = false

    var body: some View {
        Group {
            if !meetings.isEmpty {
                VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
                    Text("Meetings with shared people").font(MuesliTheme.title3())
                    ForEach(meetings.prefix(limit)) { meeting in
                        Button {
                            navigationTask?.cancel()
                            navigationTask = Task { await controller.showRelatedMeeting(id: meeting.meetingID, from: meetingID) }
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(meeting.title).font(MuesliTheme.body())
                                Text(meeting.sharedNames.joined(separator: ", ") + " · " + MeetingBrowserLogic.formatStartTime(meeting.startTime))
                                    .font(MuesliTheme.caption()).foregroundStyle(MuesliTheme.textSecondary)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }.buttonStyle(.plain)
                    }
                    if meetings.count > limit || hasMore {
                        Button("Show more") {
                            if meetings.count > limit { limit += 10 }
                            else { Task { await loadMore() } }
                        }.buttonStyle(.plain).disabled(loadingMore)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .task(id: meetingID) { await reload() }
        .onReceive(NotificationCenter.default.publisher(for: .meetingParticipantsDidChange)) { _ in
            Task { await reload() }
        }
        .onDisappear { requestID = UUID(); navigationTask?.cancel() }
    }

    private func reload() async {
        let token = UUID()
        requestID = token
        do {
            let found = try await controller.relatedMeetings(meetingID: meetingID, limit: 100)
            guard requestID == token, !Task.isCancelled else { return }
            meetings = found; hasMore = found.count == 100; limit = 5
        } catch {
            guard requestID == token, !Task.isCancelled else { return }
            meetings = []
        }
    }

    private func loadMore() async {
        guard !loadingMore else { return }
        loadingMore = true
        defer { loadingMore = false }
        let token = requestID
        do {
            let found = try await controller.relatedMeetings(meetingID: meetingID, limit: 100, offset: meetings.count)
            guard requestID == token, !Task.isCancelled else { return }
            meetings.append(contentsOf: found); hasMore = found.count == 100; limit += 10
        } catch { hasMore = false }
    }
}

enum MeetingSpeakerPresentation {
    static func shouldPromptEnableMeetingContext(
        meetingStatus: MeetingStatus,
        isScreenContextEnabled: Bool,
        isDismissed: Bool = false,
        rawTranscript: String,
        participantCount: Int,
        attributions: [MeetingSpeakerAttribution]
    ) -> Bool {
        guard meetingStatus == .completed,
              !isScreenContextEnabled,
              !isDismissed,
              participantCount == 0 else {
            return false
        }
        let hasNamedAttribution = attributions.contains {
            !SpeakerRenameContext.isGenericSpeakerLabel($0.displayName)
        }
        guard !hasNamedAttribution else { return false }

        let knownLabels = Set(attributions.map(\.displayName))
        let remoteLabels = SpeakerTranscriptRewriter.extractSpeakerLabels(
            from: rawTranscript,
            knownSpeakerLabels: knownLabels
        ).filter { label in
            let lower = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return !lower.isEmpty && lower != "you" && lower != "me"
        }
        guard !remoteLabels.isEmpty else { return false }
        let hasNamedRemoteTurn = remoteLabels.contains { !SpeakerRenameContext.isGenericSpeakerLabel($0) }
        return !hasNamedRemoteTurn
    }

    static func provenanceLabel(for source: SpeakerAttributionSource) -> String {
        switch source {
        case .llmSummarizer:
            return "Identified from call & notes"
        case .ocrActiveSpeaker:
            return "Matched from call screen"
        case .oneOnOneRoster:
            return "1-on-1 attendee"
        case .manual:
            return "Renamed"
        }
    }

    static func matchingAttribution(
        for speakerLabel: String,
        in attributions: [MeetingSpeakerAttribution],
        existingLabels: [String] = []
    ) -> MeetingSpeakerAttribution? {
        let trimmed = speakerLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let exact = attributions.first(where: {
            $0.displayName.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed
        }) {
            return exact
        }
        let existingExactSet = Set(existingLabels.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
        return attributions.first { attr in
            let display = attr.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard display.localizedCaseInsensitiveCompare(trimmed) == .orderedSame else { return false }
            // Never claim a folded match whose exact display label still owns a distinct turn in this transcript.
            return !existingExactSet.contains(display)
        }
    }

    static func deterministicFallbackLabel(
        for attribution: MeetingSpeakerAttribution?,
        allAttributions: [MeetingSpeakerAttribution],
        existingLabels: [String] = []
    ) -> String? {
        guard let attribution, attribution.source != .manual else { return nil }
        let currentFolded = attribution.displayName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let occupiedLabels = Set(
            existingLabels
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty && $0 != currentFolded }
        )
        let isAvailable: (String) -> Bool = { candidate in
            !occupiedLabels.contains(candidate.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        }

        let key = attribution.speakerKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if key.range(of: #"^Speaker\s+\d+$"#, options: [.regularExpression, .caseInsensitive]) != nil,
           isAvailable(key) {
            return key
        }
        let trailingNumber: (String) -> Int? = { raw in
            guard let range = raw.range(of: #"\d+$"#, options: .regularExpression) else { return nil }
            return Int(raw[range])
        }
        let allNumbers = allAttributions.compactMap { trailingNumber($0.speakerKey) }
        let isZeroBased = allNumbers.contains(0)
        if let number = trailingNumber(key) {
            let ordinal = isZeroBased ? (number + 1) : max(1, number)
            let candidate = "Speaker \(ordinal)"
            if isAvailable(candidate) {
                return candidate
            }
        }
        let sortedKeys = Array(Set(allAttributions.map(\.speakerKey))).sorted()
        if let index = sortedKeys.firstIndex(of: attribution.speakerKey) {
            let candidate = "Speaker \(index + 1)"
            if isAvailable(candidate) {
                return candidate
            }
        }
        for ordinal in 1...999 {
            let candidate = "Speaker \(ordinal)"
            if isAvailable(candidate) {
                return candidate
            }
        }
        return "Speaker 1"
    }

    static func renameContext(
        for speakerLabel: String,
        attributions: [MeetingSpeakerAttribution],
        suggestions: [SpeakerRenameSuggestion],
        existingLabels: [String] = [],
        rawTranscript: String = "",
        knownSpeakerLabels: Set<String> = [],
        requiresUntimestampedRecognition explicitRequiresUntimestamped: Bool? = nil
    ) -> (context: SpeakerRenameContext, attribution: MeetingSpeakerAttribution?) {
        let attribution = matchingAttribution(
            for: speakerLabel,
            in: attributions,
            existingLabels: existingLabels
        )
        let provenance = attribution.map { provenanceLabel(for: $0.source) }
        let canReject = attribution != nil && attribution?.source != .manual
        let fallback = canReject
            ? deterministicFallbackLabel(
                for: attribution,
                allAttributions: attributions,
                existingLabels: existingLabels
            )
            : nil
        let filteredSuggestions = suggestions.filter { suggestion in
            let folded = suggestion.displayName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return !folded.isEmpty && folded != "you" && folded != "me"
        }
        let currentFolded = SpeakerRenameContext.foldedSpeakerLabel(speakerLabel)
        var otherSpeakerLabels = Set<String>()
        for label in existingLabels {
            let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, SpeakerRenameContext.foldedSpeakerLabel(trimmed) != currentFolded else { continue }
            otherSpeakerLabels.insert(trimmed)
        }
        for attr in attributions {
            let trimmed = attr.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, SpeakerRenameContext.foldedSpeakerLabel(trimmed) != currentFolded else { continue }
            otherSpeakerLabels.insert(trimmed)
        }
        let requiresUntimestampedRecognition: Bool
        if let explicitRequiresUntimestamped {
            requiresUntimestampedRecognition = explicitRequiresUntimestamped
        } else {
            let effectiveKnownLabels = knownSpeakerLabels.isEmpty
                ? Set(attributions.map(\.displayName)).union([speakerLabel])
                : knownSpeakerLabels.union([speakerLabel])
            requiresUntimestampedRecognition = SpeakerTranscriptRewriter.hasUntimestampedTurns(
                for: speakerLabel,
                in: rawTranscript,
                knownSpeakerLabels: effectiveKnownLabels
            )
        }
        let context = SpeakerRenameContext(
            currentLabel: speakerLabel,
            provenanceLabel: provenance,
            fallbackLabel: fallback,
            canReject: canReject,
            suggestedParticipants: filteredSuggestions,
            otherSpeakerLabels: otherSpeakerLabels,
            requiresUntimestampedRecognition: requiresUntimestampedRecognition
        )
        return (context, attribution)
    }
}

private struct MeetingContextSpeakerPromptBanner: View {
    let onEnableMeetingContext: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: MuesliTheme.spacing8) {
            Image(systemName: "person.wave.2")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(MuesliTheme.textSecondary)

            HStack(spacing: 4) {
                Button(action: onEnableMeetingContext) {
                    Text("Enable Meeting Context")
                        .font(MuesliTheme.font(size: 12, weight: .semibold))
                        .foregroundStyle(MuesliTheme.accentText)
                        .underline()
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Enable Meeting Context in Settings")

                Text("to identify speakers in future meetings.")
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: MuesliTheme.spacing8)

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(MuesliTheme.textTertiary)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss speaker identification tip")
        }
        .padding(.horizontal, MuesliTheme.spacing12)
        .padding(.vertical, 8)
        .background(MuesliTheme.surfacePrimary)
        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
        .overlay(
            RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall)
                .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
                .allowsHitTesting(false)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("meeting.speakerContextPrompt")
    }
}

private struct MeetingTranscriptView: View {
    let meetingID: Int64
    let transcript: String
    let controller: MuesliController
    var highlightedRange: NSRange? = nil
    var onTranscriptUpdated: ((String) -> Void)? = nil

    @State private var displayedTranscript: String
    @State private var messages: [TranscriptChatMessage]
    @State private var attributions: [MeetingSpeakerAttribution] = []
    @State private var suggestedParticipants: [SpeakerRenameSuggestion] = []
    @State private var loadToken = UUID()
    @State private var mutationToken = UUID()
    @State private var isMutatingSpeaker = false
    @State private var speakerMutationError: String?

    init(
        meetingID: Int64,
        transcript: String,
        controller: MuesliController,
        highlightedRange: NSRange? = nil,
        onTranscriptUpdated: ((String) -> Void)? = nil
    ) {
        self.meetingID = meetingID
        self.transcript = transcript
        self.controller = controller
        self.highlightedRange = highlightedRange
        self.onTranscriptUpdated = onTranscriptUpdated
        _displayedTranscript = State(initialValue: transcript)
        _messages = State(initialValue: TranscriptChatMessage.messages(from: transcript))
    }

    var body: some View {
        ScrollViewReader { proxy in
        ScrollView {
            LazyVStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
                if messages.isEmpty {
                    Text("No transcript available")
                        .font(MuesliTheme.body())
                        .foregroundStyle(MuesliTheme.textTertiary)
                        .frame(maxWidth: MuesliTheme.readingWidth, alignment: .leading)
                        .padding(MuesliTheme.spacing24)
                } else {
                    if let speakerMutationError {
                        HStack(spacing: MuesliTheme.spacing8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(MuesliTheme.destructiveText)
                            Text(speakerMutationError)
                                .font(MuesliTheme.caption())
                                .foregroundStyle(MuesliTheme.destructiveText)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                            Button {
                                self.speakerMutationError = nil
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(MuesliTheme.textTertiary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Dismiss speaker error")
                        }
                        .padding(.horizontal, MuesliTheme.spacing12)
                        .padding(.vertical, 8)
                        .background(MuesliTheme.surfacePrimary)
                        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
                        .overlay {
                            RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall)
                                .strokeBorder(MuesliTheme.destructiveText.opacity(0.4), lineWidth: 1)
                                .allowsHitTesting(false)
                        }
                    }
                    let knownLabels = Set(attributions.map(\.displayName))
                    let existingLabels = messages.compactMap(\.speaker)
                        + SpeakerTranscriptRewriter.extractSpeakerLabels(
                            from: displayedTranscript,
                            knownSpeakerLabels: knownLabels
                        )
                    let untimestampedLabels = SpeakerTranscriptRewriter.untimestampedSpeakerLabels(
                        in: displayedTranscript,
                        knownSpeakerLabels: knownLabels
                    )
                    ForEach(messages) { message in
                        let speakerDescriptor = message.speaker.flatMap { speaker -> (context: SpeakerRenameContext, attribution: MeetingSpeakerAttribution?)? in
                            guard !message.isUser else { return nil }
                            return MeetingSpeakerPresentation.renameContext(
                                for: speaker,
                                attributions: attributions,
                                suggestions: suggestedParticipants,
                                existingLabels: existingLabels,
                                knownSpeakerLabels: knownLabels,
                                requiresUntimestampedRecognition: untimestampedLabels.contains(speaker)
                            )
                        }
                        TranscriptChatBubble(
                            message: message,
                            renameContext: speakerDescriptor?.context,
                            isRenameDisabled: isMutatingSpeaker,
                            onRenameSpeaker: speakerDescriptor.map { descriptor in
                                { newName, personID, addToPeople in
                                    renameSpeaker(
                                        currentLabel: descriptor.context.currentLabel,
                                        newName: newName,
                                        speakerKey: descriptor.attribution?.speakerKey,
                                        personID: personID,
                                        addToPeople: addToPeople
                                    )
                                }
                            },
                            onRejectSpeaker: speakerDescriptor.flatMap { descriptor in
                                guard descriptor.context.canRevertToFallback,
                                      let fallbackLabel = descriptor.context.trimmedFallbackLabel else {
                                    return nil
                                }
                                return {
                                    rejectSpeaker(
                                        currentLabel: descriptor.context.currentLabel,
                                        fallbackLabel: fallbackLabel,
                                        speakerKey: descriptor.attribution?.speakerKey
                                    )
                                }
                            }
                        )
                        .background(message.id == highlightedMessageID ? MuesliTheme.surfaceSelected : Color.clear)
                        .id(message.id)
                    }
                }
            }
            .frame(maxWidth: MuesliTheme.readingWidth, alignment: .leading)
            .padding(.horizontal, MuesliTheme.spacing24)
            .padding(.vertical, MuesliTheme.spacing16)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .onAppear { if let id = highlightedMessageID { proxy.scrollTo(id, anchor: .center) } }
        .onChange(of: highlightedRange) { _, _ in if let id = highlightedMessageID { proxy.scrollTo(id, anchor: .center) } }
        .onChange(of: transcript) { _, newTranscript in
            displayedTranscript = newTranscript
            messages = TranscriptChatMessage.messages(
                from: newTranscript,
                knownSpeakerLabels: Set(attributions.map(\.displayName))
            )
        }
        .task(id: meetingID) {
            attributions = []
            suggestedParticipants = []
            isMutatingSpeaker = false
            speakerMutationError = nil
            await reloadSpeakerMetadata()
        }
        .onReceive(NotificationCenter.default.publisher(for: .meetingParticipantsDidChange)) { notification in
            if let changedMeetingID = notification.object as? Int64, changedMeetingID != meetingID {
                return
            }
            Task { await reloadSpeakerMetadata() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .meetingSpeakerAttributionsDidChange)) { notification in
            let changedMeetingID = (notification.userInfo?["meetingID"] as? Int64)
                ?? (notification.object as? Int64)
            if let changedMeetingID, changedMeetingID != meetingID {
                return
            }
            Task { await reloadSpeakerMetadata() }
        }
        .onDisappear {
            loadToken = UUID()
            mutationToken = UUID()
            isMutatingSpeaker = false
            speakerMutationError = nil
        }
        }
    }

    private var highlightedMessageID: Int? {
        guard let range = highlightedRange else { return nil }
        return MeetingChatDocumentTarget.transcriptMessageID(in: displayedTranscript, range: range)
    }

    private func reloadSpeakerMetadata() async {
        let token = UUID()
        let targetMeetingID = meetingID
        loadToken = token

        async let loadedAttributions = (try? controller.meetingSpeakerAttributions(meetingID: targetMeetingID)) ?? []
        async let loadedSuggestions = (try? controller.speakerRenameSuggestions(meetingID: targetMeetingID)) ?? []
        let (resolvedAttributions, resolvedSuggestions) = await (loadedAttributions, loadedSuggestions)

        guard loadToken == token, meetingID == targetMeetingID, !Task.isCancelled else { return }
        attributions = resolvedAttributions
        suggestedParticipants = resolvedSuggestions
        messages = TranscriptChatMessage.messages(
            from: displayedTranscript,
            knownSpeakerLabels: Set(resolvedAttributions.map(\.displayName))
        )
    }

    private func renameSpeaker(
        currentLabel: String,
        newName: String,
        speakerKey: String?,
        personID: String?,
        addToPeople: Bool = false
    ) {
        guard !isMutatingSpeaker else { return }
        isMutatingSpeaker = true
        speakerMutationError = nil
        let token = UUID()
        let targetMeetingID = meetingID
        mutationToken = token
        Task {
            defer {
                if mutationToken == token {
                    isMutatingSpeaker = false
                }
            }
            do {
                let updated = try await controller.renameMeetingSpeaker(
                    meetingID: targetMeetingID,
                    currentLabel: currentLabel,
                    newLabel: newName,
                    speakerKey: speakerKey,
                    personID: personID,
                    addToPeople: addToPeople
                )
                guard mutationToken == token, meetingID == targetMeetingID, !Task.isCancelled else { return }
                displayedTranscript = updated.transcript
                attributions = updated.attributions
                messages = TranscriptChatMessage.messages(
                    from: updated.transcript,
                    knownSpeakerLabels: Set(updated.attributions.map(\.displayName))
                )
                onTranscriptUpdated?(updated.transcript)
                await reloadSpeakerMetadata()
            } catch {
                if mutationToken == token, meetingID == targetMeetingID {
                    speakerMutationError = error.localizedDescription
                }
                fputs("[meeting-detail] failed to rename speaker on meeting \(targetMeetingID): \(ContentPrivacy.shared.logDescription(error))\n", stderr)
            }
        }
    }

    private func rejectSpeaker(
        currentLabel: String,
        fallbackLabel: String,
        speakerKey: String?
    ) {
        guard !isMutatingSpeaker else { return }
        isMutatingSpeaker = true
        speakerMutationError = nil
        let token = UUID()
        let targetMeetingID = meetingID
        mutationToken = token
        Task {
            defer {
                if mutationToken == token {
                    isMutatingSpeaker = false
                }
            }
            do {
                let updated = try await controller.rejectMeetingSpeakerAttribution(
                    meetingID: targetMeetingID,
                    currentLabel: currentLabel,
                    fallbackLabel: fallbackLabel,
                    speakerKey: speakerKey
                )
                guard mutationToken == token, meetingID == targetMeetingID, !Task.isCancelled else { return }
                displayedTranscript = updated.transcript
                attributions = updated.attributions
                messages = TranscriptChatMessage.messages(
                    from: updated.transcript,
                    knownSpeakerLabels: Set(updated.attributions.map(\.displayName))
                )
                onTranscriptUpdated?(updated.transcript)
                await reloadSpeakerMetadata()
            } catch {
                if mutationToken == token, meetingID == targetMeetingID {
                    speakerMutationError = error.localizedDescription
                }
                fputs("[meeting-detail] failed to reject speaker attribution on meeting \(targetMeetingID): \(ContentPrivacy.shared.logDescription(error))\n", stderr)
            }
        }
    }
}

struct TranscriptChatBubble: View {
    let message: TranscriptChatMessage
    var renameContext: SpeakerRenameContext? = nil
    var isRenameDisabled: Bool = false
    var onRenameSpeaker: ((String, String?, Bool) -> Void)? = nil
    var onRejectSpeaker: (() -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHoveringSpeaker = false
    @State private var showRenamePopover = false

    private var canRenameSpeaker: Bool {
        !message.isUser && message.speaker != nil && renameContext != nil && onRenameSpeaker != nil
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: MuesliTheme.spacing8) {
            if message.isUser {
                Spacer(minLength: 80)
            }

            VStack(alignment: .leading, spacing: 4) {
                headerMetadata
                Text(message.text)
                    .font(MuesliTheme.reading())
                    .foregroundStyle(MuesliTheme.textPrimary)
                    .lineSpacing(5)
                    .textSelection(.enabled)
            }
            .padding(.horizontal, MuesliTheme.spacing12)
            .padding(.vertical, 8)
            .background(message.isUser ? MuesliTheme.accent.opacity(0.18) : MuesliTheme.surfacePrimary)
            .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
            .overlay(
                RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall)
                    .strokeBorder(message.isUser ? MuesliTheme.accent.opacity(0.25) : MuesliTheme.surfaceBorder, lineWidth: 1)
                    .allowsHitTesting(false)
            )
            .frame(maxWidth: 680, alignment: message.isUser ? .trailing : .leading)

            if !message.isUser {
                Spacer(minLength: 80)
            }
        }
        .frame(maxWidth: .infinity, alignment: message.isUser ? .trailing : .leading)
    }

    @ViewBuilder
    private var headerMetadata: some View {
        if canRenameSpeaker, let speaker = message.speaker, let context = renameContext, let onRenameSpeaker {
            HStack(alignment: .center, spacing: 6) {
                Button {
                    guard !isRenameDisabled else { return }
                    showRenamePopover = true
                } label: {
                    HStack(spacing: 4) {
                        Text(speaker)
                            .font(MuesliTheme.font(size: 11, weight: .semibold))
                            .foregroundStyle(isHoveringSpeaker || showRenamePopover ? MuesliTheme.accentText : MuesliTheme.textSecondary)
                        Image(systemName: "pencil")
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(MuesliTheme.accentText)
                            .opacity(!isRenameDisabled && (isHoveringSpeaker || showRenamePopover) ? 1 : 0)
                    }
                    .padding(.horizontal, !isRenameDisabled && (isHoveringSpeaker || showRenamePopover) ? 6 : 0)
                    .padding(.vertical, 1)
                    .background(
                        RoundedRectangle(cornerRadius: 4)
                            .fill(!isRenameDisabled && (isHoveringSpeaker || showRenamePopover) ? MuesliTheme.surfaceSelected.opacity(0.75) : Color.clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isRenameDisabled)
                .onChange(of: isRenameDisabled) { _, disabled in
                    if disabled {
                        showRenamePopover = false
                    }
                }
                .onHover { hovering in
                    if reduceMotion {
                        isHoveringSpeaker = hovering
                    } else {
                        withAnimation(.easeInOut(duration: 0.12)) {
                            isHoveringSpeaker = hovering
                        }
                    }
                }
                .help("Rename speaker \(speaker)")
                .accessibilityLabel("Rename speaker \(speaker)")
                .accessibilityHint("Opens a popover to rename or revert this speaker")
                .popover(isPresented: $showRenamePopover, arrowEdge: .bottom) {
                    SpeakerRenamePopover(
                        context: context,
                        onRename: onRenameSpeaker,
                        onReject: onRejectSpeaker,
                        onDismiss: { showRenamePopover = false }
                    )
                }

                if let timestamp = message.timestamp {
                    Text(timestamp)
                        .font(MuesliTheme.metadata())
                        .foregroundStyle(MuesliTheme.textTertiary)
                        .textSelection(.enabled)
                }
            }
        } else if let metadata = metadata {
            Text(metadata)
                .font(MuesliTheme.metadata())
                .foregroundStyle(MuesliTheme.textTertiary)
                .textSelection(.enabled)
        }
    }

    private var metadata: String? {
        switch (message.speaker, message.timestamp) {
        case let (speaker?, timestamp?):
            return "\(speaker) \(timestamp)"
        case let (speaker?, nil):
            return speaker
        case let (nil, timestamp?):
            return timestamp
        case (nil, nil):
            return nil
        }
    }
}
