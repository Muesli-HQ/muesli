import SwiftUI
import UniformTypeIdentifiers
import MuesliCore
import AIElementsSwift

struct MeetingChatView: View {
    let appState: AppState
    let controller: MuesliController
    @Bindable var coordinator: MeetingChatCoordinator
    var docked = false
    @State private var expanded = false
    @State private var showHistory = false
    @State private var skillIndex = 0
    @State private var dismissedSkill: MuesliSkillQuery?
    @State private var skillEditor: SkillEditorDraft?
    private var catalog: [MuesliHistoryTask] { MuesliHistoryTask.catalog(custom: appState.config.customMeetingTemplates) }
    private var skillQuery: MuesliSkillQuery? {
        guard !coordinator.isBusy, !coordinator.isUpdatingChat,
              let query = MuesliSkillQuery.find(in: coordinator.composerDraft, selection: composerSelection),
              query != dismissedSkill else { return nil }
        return query
    }
    @State private var showScope = false
    @State private var showModelPicker = false
    @State private var showFilePicker = false
    @State private var citation: MeetingChatCitation?
    @State private var deletingChat: UUID?
    @State private var renamingChat: UUID?
    @State private var newTitle = ""
    private var scrollAnchor: Binding<UUID?> {
        Binding(get: { coordinator.selectedSessionID.flatMap { coordinator.scrollAnchors[$0] } },
                set: { if let session = coordinator.selectedSessionID { coordinator.scrollAnchors[session] = $0 } })
    }
    @State private var participantPrompt = false
    @State private var participantName = ""
    @State private var preparedIsDraft = false
    @State private var composerSelection = NSRange(location: 0, length: 0)
    @State private var mentionIndex = 0
    @State private var dismissedMention: MeetingChatMentionQuery?
    @State private var composerFocused = false
    @State private var composerFocusRequest = UUID()
    @State private var hasRequestedComposerFocus = false
    private var mention: MeetingChatMentionQuery? {
        guard !coordinator.isBusy, !coordinator.isUpdatingChat,
              let query = MeetingChatMentionQuery.find(in: coordinator.composerDraft, selection: composerSelection),
              query != dismissedMention else { return nil }
        return query
    }
    private var mentionMatches: [MeetingChatSourceChoice] {
        guard let mention else { return [] }
        return coordinator.sourceChoices.filter {
            mention.query.isEmpty || $0.title.localizedCaseInsensitiveContains(mention.query)
        }
    }
    private var attachedMeetingIDs: [Int64]? {
        if case .meetings(let ids) = coordinator.scope.selection { return ids }
        return nil
    }
    private var requestConfig: AppConfig { appState.config }
    private var thinkingLabel: String? {
        guard [MeetingSummaryBackendOption.chatGPT.backend, MeetingSummaryBackendOption.openAI.backend].contains(requestConfig.meetingSummaryBackend) else { return nil }
        let policy = ReasoningEffortPolicy(rawValue: requestConfig.meetingSummaryBackend)
        return policy?.resolvedEffort(for: MeetingTextGenerationClient.model(requestConfig), preferred: requestConfig.meetingSummaryReasoningEffort)?.label
    }
    private var scopeLabel: String {
        switch coordinator.scope.selection {
        case .all: return "All saved meetings"
        case .folder(let id): return "\(appState.folders.first { $0.id == id }?.name ?? "Folder") · This folder only"
        case .meetings(let ids):
            if ids.isEmpty { return coordinator.scopeForRecentMeetingRequest.selection == .all ? "Saved history" : "Choose meetings" }
            if ids.count == 1, let source = coordinator.sourceChoices.first(where: { $0.id == ids[0] }) { return source.title }
            return "\(ids.count) selected meeting\(ids.count == 1 ? "" : "s")"
        }
    }
    private var suggestedScope: MeetingChatScope {
        guard docked else { return MeetingChatScopePolicy.empty }
        return MeetingChatScopePolicy.suggestedScope(tab: appState.selectedTab,
            navigation: appState.meetingsNavigationState, returnDestination: appState.meetingDetailReturnDestination,
            searchActive: appState.isSearchActive, folderID: appState.selectedFolderID)
    }
    var body: some View {
        // Share one canonical catalog across every setting control on this surface.
        let _ = appState.config
        return chatContent.environment(\.muesliSettingDefinitions, controller.settingsDefinitions())
            .aiElementsTheme(.init(surface: MuesliTheme.backgroundRaised, border: MuesliTheme.surfaceBorder,
                                   accent: MuesliTheme.accentText, focus: MuesliTheme.accentText, muted: MuesliTheme.textSecondary,
                                   textFont: { MuesliTheme.font(size: $0, weight: $1) },
                                   heading: MuesliTheme.title3(), subheading: MuesliTheme.headline()))
            .font(MuesliTheme.body())
    }

    private var chatContent: some View {
        // Lazy rows can outlive the render that created them during navigation.
        // Read neighboring turns from that same snapshot, never a newer list.
        let turns = coordinator.turns
        let scope = coordinator.scope
        return VStack(spacing: 0) {
            if !docked || expanded || (!composerIsCompact && coordinator.selectedSessionID != nil) {
                header
                    .background(docked ? MuesliTheme.backgroundDeep : MuesliTheme.backgroundBase)
                    .zIndex(1)
            }
            if docked && expanded { Divider().overlay(MuesliTheme.surfaceBorder).allowsHitTesting(false) }
            if !docked && coordinator.selectedSessionID == nil {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Chat").font(MuesliTheme.title1())
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 24)
                        recentChats
                    }.frame(maxWidth: 752).frame(maxWidth: .infinity)
                        .padding(.top, 40)
                }
            } else {
                if !docked || (expanded && (!coordinator.turns.isEmpty || coordinator.isLoadingConversation)) {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 28) {
                            if coordinator.isLoadingConversation {
                                HStack(spacing: 8) {
                                    ProgressView().controlSize(.small)
                                    Text("Loading conversation…").font(MuesliTheme.callout()).foregroundStyle(MuesliTheme.textSecondary)
                                }.accessibilityElement(children: .combine)
                            }
                            ForEach(Array(turns.enumerated()), id: \.element.id) { index, turn in
                                if (index == 0 && turn.scope != scope) ||
                                    (index > 0 && turns[index - 1].scope != turn.scope) {
                                    Text(turn.scopeLabel ?? "Meeting context changed")
                                        .font(MuesliTheme.font(.caption)).foregroundStyle(MuesliTheme.textSecondary)
                                }
                                turnView(turn).id(turn.id)
                            }
                        }.scrollTargetLayout().padding(24)
                            .frame(maxWidth: 752, alignment: .leading).frame(maxWidth: .infinity)
                    }.scrollPosition(id: scrollAnchor)
                        .frame(height: docked ? 260 : nil)
                        .contentShape(Rectangle())
                        .clipped()
                }
            }
            // Shared structural position keeps the editor mounted when the Chat index
            // becomes a conversation after the first send.
            composer.layoutPriority(1)
        }
        .background(docked && expanded ? MuesliTheme.backgroundDeep : MuesliTheme.backgroundBase)
        .clipShape(RoundedRectangle(cornerRadius: docked && expanded ? 20 : 0))
        .overlay {
            if docked && expanded {
                RoundedRectangle(cornerRadius: 20)
                    .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
                    .allowsHitTesting(false)
            }
        }
        .padding(.horizontal, docked && expanded ? 16 : 0)
        .padding(.vertical, docked && expanded ? 12 : 0)
        .background(MuesliTheme.backgroundBase)
        .sheet(item: $skillEditor) { draft in
            MeetingTemplatesManagerView(appState: appState, controller: controller, onClose: { skillEditor = nil },
                initialDraft: draft, onSaved: { id in
                    let updated = MuesliHistoryTask.catalog(custom: controller.customMeetingTemplates())
                    if let skill = updated.first(where: { $0.id == "template-" + id }) {
                        tagSkill(skill, draft: skillQuery?.removing(from: coordinator.composerDraft) ?? coordinator.composerDraft)
                    }
                    skillEditor = nil
                })
        }
        .sheet(isPresented: $showScope) { MeetingChatScopePicker(scope: coordinator.scope, folders: appState.folders, meetings: coordinator.sourceChoices) { scope in Task { await coordinator.setScope(scope) } } }
        .popover(item: $citation) { source in
            MeetingChatCitationView(citation: source, coordinator: coordinator) {
                guard let sessionID = coordinator.selectedSessionID else { return }
                citation = nil; controller.showMeetingChatSource(.init(citation: source, sessionID: sessionID))
            }
        }
        .alert("Delete this chat?", isPresented: Binding(get: { deletingChat != nil }, set: { if !$0 { deletingChat = nil } })) {
            Button("Delete", role: .destructive) { if let id = deletingChat { Task { await coordinator.deleteChat(id: id) } }; deletingChat = nil }
            Button("Cancel", role: .cancel) { deletingChat = nil }
        }
        .alert("Rename chat", isPresented: Binding(get: { renamingChat != nil }, set: { if !$0 { renamingChat = nil } })) {
            TextField("Chat title", text: $newTitle)
            Button("Save") { if let id = renamingChat, !newTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { let title = newTitle; Task { await coordinator.renameChat(id: id, title: title) } }; renamingChat = nil }
            Button("Cancel", role: .cancel) { renamingChat = nil }
        }
        .alert("Whose next steps?", isPresented: $participantPrompt) {
            TextField("Participant name", text: $participantName)
            Button("Prepare question") { let name = participantName; Task { await prepare(.myNextSteps, name: name) } }.disabled(participantName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) { }
        }
        .onChange(of: coordinator.selectedSessionID) { _, _ in citation = nil; preparedIsDraft = false }
        .onChange(of: coordinator.composerDraft) { _, _ in dismissedMention = nil }
        .fileImporter(isPresented: $showFilePicker, allowedContentTypes: ChatFileReader.supportedContentTypes, allowsMultipleSelection: true) { result in
            if case let .success(urls) = result {
                let session = coordinator.selectedSessionID
                Task {
                    guard coordinator.selectedSessionID == session else { return }
                    await coordinator.attachFiles(urls)
                    guard coordinator.selectedSessionID == session else { return }
                    focusComposer()
                }
            } else if case let .failure(error) = result { coordinator.errorMessage = error.localizedDescription }
        }
        .onChange(of: mention) { _, _ in mentionIndex = 0 }
        .onChange(of: skillQuery) { _, _ in skillIndex = 0 }
        .onChange(of: coordinator.selectedSessionID) { _, _ in dismissedSkill = nil; skillIndex = 0 }
        .onChange(of: coordinator.turns.count) { _, _ in
            if let activeID = coordinator.activeTurnID, coordinator.turns.contains(where: { $0.id == activeID }) {
                scrollAnchor.wrappedValue = activeID
            }
        }
        .onChange(of: coordinator.sourceMutationVersion) { _, _ in
            if let source = citation, !coordinator.turns.flatMap(\.citations).contains(where: { $0.meetingID == source.meetingID && $0.revision == source.revision }) { citation = nil }
        }
        .task { await coordinator.refreshChoices() }
        .onChange(of: suggestedScope, initial: true) { _, scope in
            guard scope == suggestedScope else { return }
            coordinator.prepareContextualDraft(scope: scope)
        }
    }
    private var header: some View {
        HStack(spacing: 12) {
            if !docked && coordinator.selectedSessionID != nil {
                Button { controller.showMeetingChatIndex() } label: {
                    HStack(spacing: 6) {
                        AIIcon(.arrowLeft)
                        Text("Chat")
                    }
                    .padding(.horizontal, 8)
                    .frame(minHeight: 32)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.muesli(.quiet)).help("Back to all chats")
                .accessibilityLabel("Back to Chat")
                Divider().frame(height: 16)
            }
            Button { showHistory.toggle() } label: {
                AIIcon(.clock).frame(width: 32, height: 32).contentShape(Rectangle())
            }
                .buttonStyle(.muesli(.quiet)).help("Recent chats").accessibilityLabel("Recent chats")
                .popover(isPresented: $showHistory) { history.frame(width: 280, height: 340) }
            Menu {
                ForEach(catalog) { skill in
                    Button(skill.title) { tagSkill(skill, draft: coordinator.composerDraft) }
                }
                Divider()
                Button("New skill…") { skillEditor = SkillEditorDraft() }
                Button("Import SKILL.md…") { importSkill() }
            } label: {
                Label("Skills", systemImage: "sparkles")
            }
            .buttonStyle(.muesli(.quiet))
            .disabled(coordinator.isBusy)
            .accessibilityIdentifier("chat.historyTasks")
            if docked {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Chat").font(MuesliTheme.font(size: 13, weight: .semibold))
                    if let title = coordinator.sessions.first(where: { $0.id == coordinator.selectedSessionID })?.title {
                        Text(title).font(MuesliTheme.font(.caption)).foregroundStyle(MuesliTheme.textSecondary).lineLimit(1)
                    }
                }
            } else {
                Text(coordinator.sessions.first { $0.id == coordinator.selectedSessionID }?.title ?? "Chat").lineLimit(1).font(MuesliTheme.font(size: 13, weight: .medium)).foregroundStyle(MuesliTheme.textSecondary)
            }
            Spacer()
            if docked {
                Button { controller.showMeetingChat() } label: {
                    AIIcon(.arrowUpRight).frame(width: 32, height: 32).contentShape(Rectangle())
                }
                    .buttonStyle(.muesli(.quiet)).help("Open Chat").accessibilityLabel("Open Chat")
                if expanded {
                    Button { expanded = false } label: {
                        AIIcon(.chevronDown).frame(width: 32, height: 32).contentShape(Rectangle())
                    }
                        .buttonStyle(.muesli(.quiet)).help("Hide conversation").accessibilityLabel("Hide conversation")
                } else if docked && coordinator.selectedSessionID != nil {
                    Button { expanded = true } label: {
                        AIIcon(.chevronUp).frame(width: 32, height: 32).contentShape(Rectangle())
                    }
                        .buttonStyle(.muesli(.quiet)).help("Show conversation").accessibilityLabel("Show conversation")
                }
            }
            Button {
                coordinator.startDraft()
                coordinator.prepareContextualDraft(scope: suggestedScope)
                expanded = false
                focusComposer()
            } label: {
                Label { Text("New chat") } icon: { AIIcon(.squarePen) }
                    .padding(.horizontal, 8).frame(height: 32).contentShape(Rectangle())
            }.buttonStyle(.muesli(.quiet)).disabled(coordinator.isBusy || coordinator.isUpdatingChat).help("Start a new conversation")
        }.padding(.horizontal, 24).padding(.vertical, 14)
    }

    private var history: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Conversations").font(MuesliTheme.font(size: 11, weight: .medium))
                .foregroundStyle(MuesliTheme.textSecondary).padding(.horizontal, 14).padding(.top, 16)
            ScrollView {
                LazyVStack(spacing: 3) {
                    ForEach(coordinator.sessions) { session in
                        let pending = coordinator.pendingChatMutations[session.id]
                        Button { coordinator.selectChat(id: session.id); showHistory = false; expanded = true } label: {
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(session.title).font(MuesliTheme.font(size: 12, weight: .regular)).lineLimit(2)
                                        .foregroundStyle(coordinator.selectedSessionID == session.id ? MuesliTheme.textPrimary : MuesliTheme.textSecondary)
                                    Text(pending.map(Self.pendingLabel) ?? session.updatedAt.formatted(.dateTime.month(.abbreviated).day()))
                                        .font(MuesliTheme.font(size: 10)).foregroundStyle(MuesliTheme.textTertiary)
                                }
                                Spacer(minLength: 0)
                                if pending != nil { ProgressView().controlSize(.mini) }
                            }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10).padding(.vertical, 9)
                                .contentShape(Rectangle())
                        }.buttonStyle(.muesli(coordinator.selectedSessionID == session.id ? .raised : .quiet, shape: .rounded(7), bordered: false, compresses: false))
                            .disabled(pending != nil)
                            .accessibilityAddTraits(coordinator.selectedSessionID == session.id ? .isSelected : [])
                            .contextMenu {
                                Button { renamingChat = session.id; newTitle = session.title } label: { Label { Text("Rename") } icon: { AIIcon(.squarePen) } }
                                Button(role: .destructive) { deletingChat = session.id } label: { Label { Text("Delete") } icon: { AIIcon(.trash) } }
                            }
                    }
                }.padding(.horizontal, 6).padding(.bottom, 12)
            }
        }.frame(maxWidth: .infinity).background(MuesliTheme.backgroundDeep.opacity(0.55))
    }

    private var recentChats: some View {
        VStack(alignment: .leading, spacing: 16) {
            if coordinator.sessions.isEmpty {
                Text("Your conversations will appear here.")
                    .foregroundStyle(MuesliTheme.textSecondary)
            } else {
                Text("Recent chats").font(MuesliTheme.font(.caption)).foregroundStyle(MuesliTheme.textSecondary).padding(.top, 16)
                ForEach(coordinator.sessions) { session in
                    let pending = coordinator.pendingChatMutations[session.id]
                    Button { coordinator.selectChat(id: session.id) } label: {
                        HStack(spacing: 12) {
                            AIIcon(.clock).foregroundStyle(MuesliTheme.textSecondary)
                            Text(session.title).lineLimit(1)
                            Spacer()
                            if pending != nil { ProgressView().controlSize(.mini) }
                            Text(pending.map(Self.pendingLabel) ?? session.updatedAt.formatted(.dateTime.month(.abbreviated).day()))
                                .font(MuesliTheme.font(.caption)).foregroundStyle(MuesliTheme.textTertiary)
                        }.padding(.vertical, 8).padding(.horizontal, 8).contentShape(Rectangle())
                    }.buttonStyle(.muesli(.quiet, compresses: false))
                        // The fill extends past the text column without shifting it.
                        .padding(.horizontal, -8)
                        .disabled(pending != nil)
                }
            }
        }.padding(.horizontal, 24).padding(.bottom, 24)
    }

    static func pendingLabel(_ mutation: MeetingChatPendingMutation) -> String {
        switch mutation {
        case .renaming: "Renaming…"
        case .deleting: "Deleting…"
        }
    }

    private var footerControlsDisabled: Bool { coordinator.isBusy || coordinator.isUpdatingChat || coordinator.isPreparingFiles }

    private var composerIsCompact: Bool {
        !composerFocused && coordinator.composerDraft.isEmpty && coordinator.composerFiles.isEmpty && !coordinator.isPreparingFiles
            && !coordinator.isBusy && !expanded && !showScope && !showModelPicker
            && coordinator.errorMessage == nil
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let error = coordinator.errorMessage {
                Text(error).foregroundStyle(MuesliTheme.warningText).font(MuesliTheme.font(.callout)).textSelection(.enabled)
            }
            if let skillQuery { skillSuggestions(skillQuery) }
            else if let mention { mentionSuggestions(mention) }
            if coordinator.isBusy && coordinator.activeTurnID == nil {
                AIShimmer(coordinator.phase.isEmpty ? "Saving question" : coordinator.phase)
                    .padding(.horizontal, 4).padding(.bottom, 3)
            }
            AIPromptInput(isFocused: composerFocused, isCompact: composerIsCompact, header: {
                VStack(alignment: .leading, spacing: 6) {
                    if let ids = attachedMeetingIDs, !ids.isEmpty { attachmentChips(ids) }
                    if !coordinator.composerFiles.isEmpty { fileChips }
                    if coordinator.isPreparingFiles { ProgressView("Checking attachments…").controlSize(.small) }
                }
            }, editor: {
                ZStack(alignment: .topLeading) {
                    if coordinator.composerDraft.isEmpty {
                        Text("What’s on your mind? Type / for skills.")
                            .foregroundStyle(MuesliTheme.textTertiary).padding(.leading, 5).padding(.top, 8).allowsHitTesting(false)
                    }
                    MeetingChatComposerEditor(catalog: catalog, text: $coordinator.composerDraft, selection: $composerSelection,
                                              focusRequest: hasRequestedComposerFocus ? composerFocusRequest : nil, undoIdentity: coordinator.composerUndoIdentity, onFocus: { composerFocused = $0 }, onKey: handleComposerKey)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel("Question about saved meetings. Type @ to attach a meeting or / to choose a skill.")
                }
            }, footer: {
                // Footer actions share a 28pt hit height; padding sits inside each label so
                // icon/text gaps are clickable and neighbors stay separate targets.
                HStack(spacing: 2) {
                    Button { insertMentionTrigger() } label: {
                        AIIcon(.atSign).frame(width: 28, height: 28)
                    }
                        .buttonStyle(.muesli(.quiet)).help("Attach a meeting with @")
                        .accessibilityLabel("Attach a meeting").disabled(footerControlsDisabled)
                    Button { showScope = true } label: {
                        HStack(spacing: 5) {
                            AIIcon(.slidersHorizontal)
                            if attachedMeetingIDs?.isEmpty != false { Text(scopeLabel).font(MuesliTheme.font(.caption)).lineLimit(1) }
                            if let dates = MeetingChatScopePresentation.dateLabel(coordinator.scope) {
                                Text(dates).font(MuesliTheme.font(.caption)).lineLimit(1)
                            }
                        }.padding(.horizontal, 6).frame(height: 28)
                    }
                        .buttonStyle(.muesli(.quiet)).help("Search scope: " + scopeLabel)
                        .accessibilityLabel("Choose meeting context").accessibilityIdentifier("meeting-chat-scope")
                        .disabled(footerControlsDisabled)
                    Spacer(minLength: 4)
                    Button { showModelPicker = true } label: {
                        HStack(spacing: 5) {
                            Text(MeetingSummaryBackendOption.resolved(requestConfig.meetingSummaryBackend) == .gemmaMLX
                                ? (Gemma4LiteRTModel.generalPurpose.first { $0.nativeChatModelID == requestConfig.gemmaChatModel }?.label ?? "Gemma 4")
                                : MeetingTextGenerationClient.model(requestConfig)).lineLimit(1)
                            if let thinkingLabel { Text("· " + thinkingLabel).foregroundStyle(MuesliTheme.textSecondary).lineLimit(1) }
                            AIIcon(.chevronDown, size: 10)
                        }.font(MuesliTheme.font(.caption)).padding(.horizontal, 6).frame(height: 28)
                    }.buttonStyle(.muesli(.quiet)).foregroundStyle(MuesliTheme.textSecondary).disabled(footerControlsDisabled)
                        .help("Choose the model and thinking level shared by meeting chats and summaries")
                        .accessibilityLabel("Meeting AI model and thinking level")
                        .popover(isPresented: $showModelPicker, arrowEdge: .bottom) {
                            MeetingChatModelPicker(appState: appState, controller: controller)
                        }
                    Group {
                        Menu {
                            ForEach(MeetingChatQuickAction.allCases) { action in
                                Button(action.label) { Task { await prepare(action, name: appState.config.userName) } }
                            }
                        } label: { AIIcon(.plus) }
                            .menuStyle(.borderlessButton).fixedSize().help("Prepare a question")
                            .accessibilityLabel("Prepare a question").disabled(footerControlsDisabled)
                    }
                    Button { showFilePicker = true } label: { AIIcon(.paperclip).frame(width: 28, height: 28) }
                        .buttonStyle(.muesli(.quiet)).foregroundStyle(MuesliTheme.textSecondary)
                        .help("Attach images, PDFs, Markdown or text without copying the originals")
                        .accessibilityLabel("Attach files").accessibilityIdentifier("meeting-chat-attach-files")
                        .disabled(footerControlsDisabled)
                    // Send and Stop share one 32pt circular slot so the footer does not shift.
                    if coordinator.isBusy {
                        Button { coordinator.stop() } label: { AIIcon(.square).frame(width: 32, height: 32) }
                            .buttonStyle(.muesli(.secondary, shape: .circle))
                            .help("Stop answer").accessibilityLabel("Stop answer")
                    } else {
                        Button { send() } label: {
                            AIIcon(.arrowUp, size: 16)
                                .frame(width: 32, height: 32)
                        }
                            .buttonStyle(.muesli(.primary, shape: .circle))
                            .accessibilityIdentifier("meeting-chat-send")
                            .help("Send question").accessibilityLabel("Send question")
                            .disabled(footerControlsDisabled || (coordinator.composerDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && coordinator.composerFiles.isEmpty))
                    }
                }
                // The @ glyph stays optically aligned with the editor text; its target extends into the inset.
                .padding(.leading, -6)
            })
            if !coordinator.composerFiles.isEmpty {
                Text(MeetingSummaryBackendOption.resolved(appState.config.meetingSummaryBackend) == .gemmaMLX
                    ? "Originals stay in place. Gemma reads requested document text entirely on this Mac."
                    : "Originals stay in place. Your selected AI provider receives images and the document pages it requests. PDF page images need a vision-capable model.")
                    .font(MuesliTheme.caption()).foregroundStyle(MuesliTheme.textSecondary)
                    .lineLimit(nil).layoutPriority(1)
            }
            if !composerIsCompact {
                Text("↵ Send · ⇧↵ New line")
                    .font(MuesliTheme.font(size: 10)).foregroundStyle(MuesliTheme.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }.frame(maxWidth: .infinity).padding(.horizontal, 24).padding(.top, 8).padding(.bottom, 12)
            .frame(maxWidth: .infinity)
    }
    private var fileChips: some View {
        filePreviews(coordinator.composerFiles, editable: true)
    }
    private func filePreviews(_ files: [ChatFileReference], editable: Bool, allowsPreview: Bool = true) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 8) {
                ForEach(files) { file in
                    MeetingChatAttachmentPreview(file: file, coordinator: coordinator, allowsPreview: allowsPreview,
                        onRemove: editable ? { Task { await coordinator.removeFile(file.id) } } : nil)
                        .disabled(editable && footerControlsDisabled)
                }
            }
        }.frame(height: files.contains(where: { $0.kind == .pdf || $0.kind == .image }) ? 180 : 76)
    }

    private func attachmentChips(_ ids: [Int64]) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            if !ids.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(ids, id: \.self) { id in
                            let source = coordinator.sourceChoices.first { $0.id == id }
                            AIAttachment(title: source?.title ?? "Unavailable meeting", onRemove: {
                                let sessionID = coordinator.selectedSessionID
                                Task {
                                    guard coordinator.selectedSessionID == sessionID else { return }
                                    _ = await coordinator.removeMeetingFromScope(id: id)
                                }
                            })
                            .help("Remove \(source?.title ?? "meeting") from context")
                            .disabled(coordinator.isBusy || coordinator.isUpdatingChat)
                        }
                    }
                }.frame(height: 30)
            }

        }
    }

    private func skillSuggestions(_ query: MuesliSkillQuery) -> some View {
        let matches = query.matches(in: catalog)
        return VStack(alignment: .leading, spacing: 1) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 1) {
                        if matches.isEmpty {
                            Text("No matching skills").font(MuesliTheme.callout()).padding(8)
                        } else {
                            ForEach(Array(matches.enumerated()), id: \.element.id) { index, skill in
                                Button { chooseSkill(skill, query: query) } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: skill.icon).foregroundStyle(MuesliTheme.accentText)
                                        Text(skill.title).font(MuesliTheme.callout()).lineLimit(1)
                                        Spacer(minLength: 4)
                                        if skill.personal { Text("Personal").font(MuesliTheme.caption()).foregroundStyle(.secondary) }
                                        if index == skillIndex {
                                            Image(systemName: "return").foregroundStyle(MuesliTheme.textSecondary)
                                                .accessibilityHidden(true)
                                        }
                                    }
                                    .padding(.horizontal, 8)
                                    .frame(maxWidth: .infinity, minHeight: 26, alignment: .leading)
                                    .background(index == skillIndex ? MuesliTheme.surfaceSelected : Color.clear,
                                                in: RoundedRectangle(cornerRadius: 5))
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .id(skill.id)
                                .contextMenu {
                                    Button("Duplicate…") { editSkill(skill, duplicate: true) }
                                    if skill.personal { Button("Edit…") { editSkill(skill, duplicate: false) } }
                                }
                                .help(skill.summary)
                                .accessibilityLabel("Open skill: " + skill.title)
                                .accessibilityHint(skill.summary)
                            }
                        }
                    }
                }
                .frame(height: CGFloat(min(5, max(matches.count, 1))) * 27)
                .onChange(of: skillIndex) { _, index in
                    if matches.indices.contains(index) { proxy.scrollTo(matches[index].id) }
                }
            }
            HStack {
                Button("New skill…") { skillEditor = SkillEditorDraft(name: query.query) }
                Spacer()
                Button("Import…") { importSkill() }
            }.buttonStyle(.plain).font(MuesliTheme.caption()).padding(6)
        }
        .padding(4)
        .frame(maxWidth: 248, alignment: .leading)
        .background(MuesliTheme.backgroundRaised, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(MuesliTheme.surfaceBorder).allowsHitTesting(false))
        .accessibilityIdentifier("chat.skillSuggestions")
    }

    private func editSkill(_ skill: MuesliHistoryTask, duplicate: Bool) {
        do {
            skillEditor = SkillEditorDraft(editID: duplicate ? nil : String(skill.id.dropFirst("template-".count)),
                name: duplicate ? skill.title + " copy" : skill.title,
                prompt: try skill.loadInstructions(), icon: skill.icon)
        } catch { coordinator.errorMessage = error.localizedDescription }
    }

    private func importSkill() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.allowsMultipleSelection = false
        panel.prompt = "Review skill"
        panel.begin { result in
            guard result == .OK, let url = panel.url else { return }
            do { skillEditor = try SkillEditorDraft(importing: url) }
            catch { coordinator.errorMessage = error.localizedDescription }
        }
    }

    private func chooseSkill(_ skill: MuesliHistoryTask, query: MuesliSkillQuery) {
        guard skillQuery == query, query.matches(in: catalog).contains(skill) else { return }
        // Like @ attachments, the edit goes through the native text sync/undo path.
        // Picking a skill never sends a chat turn or invokes a provider.
        tagSkill(skill, draft: query.removing(from: coordinator.composerDraft))
    }

    private func tagSkill(_ skill: MuesliHistoryTask, draft: String) {
        let prompt = MuesliSkillInvocation(draft: draft, catalog: catalog)?.prompt ?? draft
        let text = "$" + skill.id + " " + prompt
        coordinator.composerDraft = text
        composerSelection = NSRange(location: (text as NSString).length, length: 0)
        dismissedSkill = nil
        focusComposer()
    }

    private func mentionSuggestions(_ mention: MeetingChatMentionQuery) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Label { Text("Attach a meeting") } icon: { AIIcon(.atSign) }.font(MuesliTheme.font(.caption).weight(.semibold))
                Spacer()
                Text("↑↓ Choose · ↵ Attach · Esc Close").font(MuesliTheme.font(size: 10)).foregroundStyle(MuesliTheme.textSecondary)
            }.padding(12)
            Divider()
            if mentionMatches.isEmpty {
                Text("No saved meetings match “\(mention.query)”.")
                    .font(MuesliTheme.font(.callout)).foregroundStyle(MuesliTheme.textSecondary).padding(14)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                ForEach(Array(mentionMatches.enumerated()), id: \.element.id) { index, meeting in
                    Button { attachMeeting(meeting, mention: mention) } label: {
                        HStack(spacing: 10) {
                            AIIcon(.fileText).foregroundStyle(MuesliTheme.textSecondary)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(meeting.title).font(MuesliTheme.font(size: 13, weight: .medium)).lineLimit(1)
                                Text(meeting.startDate, format: .dateTime.month(.abbreviated).day().year())
                                    .font(MuesliTheme.font(.caption)).foregroundStyle(MuesliTheme.textSecondary)
                            }
                            Spacer()
                            if attachedMeetingIDs?.contains(meeting.id) == true {
                                AIIcon(.check).foregroundStyle(MuesliTheme.textSecondary)
                            }
                        }.padding(.horizontal, 12).padding(.vertical, 9).contentShape(Rectangle())
                            .background(index == mentionIndex ? MuesliTheme.surfaceSelected : Color.clear)
                    }.id(index).buttonStyle(.plain).accessibilityLabel("Attach \(meeting.title), \(meeting.startDate.formatted(date: .abbreviated, time: .omitted))")
                }
                        }
                    }.frame(height: CGFloat(min(mentionMatches.count, 3)) * 53)
                        .onChange(of: mentionIndex) { _, index in proxy.scrollTo(index, anchor: .center) }
                }
            }
            if attachedMeetingIDs == nil {
                Divider()
                Text("Attaching a meeting narrows this chat to attached meetings and clears date filters.")
                    .font(MuesliTheme.caption()).foregroundStyle(MuesliTheme.textSecondary).padding(10)
            }
        }.background(MuesliTheme.backgroundBase, in: RoundedRectangle(cornerRadius: 12))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(MuesliTheme.surfaceBorder, lineWidth: 1))
            .accessibilityIdentifier("meeting-chat-mention-suggestions")
    }

    private func focusComposer() {
        hasRequestedComposerFocus = true
        composerFocused = true
        composerFocusRequest = UUID()
    }

    private func insertMentionTrigger() {
        let text = coordinator.composerDraft
        let ns = text as NSString
        let location = min(max(0, composerSelection.location), ns.length)
        let prefix = ns.substring(to: location)
        let trigger = prefix.isEmpty || prefix.last?.isWhitespace == true ? "@" : " @"
        coordinator.composerDraft = ns.replacingCharacters(in: NSRange(location: location, length: 0), with: trigger)
        composerSelection = NSRange(location: location + (trigger as NSString).length, length: 0)
        dismissedMention = nil; focusComposer()
    }

    private func attachMeeting(_ meeting: MeetingChatSourceChoice, mention: MeetingChatMentionQuery) {
        let original = coordinator.composerDraft
        let sessionID = coordinator.selectedSessionID
        Task {
            guard coordinator.selectedSessionID == sessionID else { return }
            guard await coordinator.addMeetingToScope(id: meeting.id) else { return }
            if coordinator.composerDraft == original {
                coordinator.composerDraft = mention.removing(from: original)
                composerSelection = NSRange(location: mention.range.location, length: 0)
            }
            dismissedMention = nil; focusComposer()
        }
    }

    private func handleComposerKey(_ key: MeetingChatComposerEditor.Key) -> Bool {
        if let query = skillQuery, query.interceptsSubmission(in: catalog) {
            switch key {
            case .up: skillIndex = max(0, skillIndex - 1)
            case .down: skillIndex = min(max(0, query.matches(in: catalog).count - 1), skillIndex + 1)
            case .escape: dismissedSkill = query
            case .submit, .tab:
                if query.matches(in: catalog).indices.contains(skillIndex) { chooseSkill(query.matches(in: catalog)[skillIndex], query: query) }
            }
            return true
        }
        if let mention {
            switch key {
            case .up:
                mentionIndex = max(0, mentionIndex - 1); return true
            case .down:
                mentionIndex = min(max(0, mentionMatches.count - 1), mentionIndex + 1); return true
            case .escape:
                dismissedMention = mention; return true
            case .submit, .tab:
                if mentionMatches.indices.contains(mentionIndex) { attachMeeting(mentionMatches[mentionIndex], mention: mention) }
                return true
            }
        }
        if key == .submit { send(); return true }
        return false
    }

    private var modelContextWindow: Int? {
        guard MeetingSummaryBackendOption.resolved(appState.config.meetingSummaryBackend) == .openRouter else { return nil }
        return appState.openRouterSummaryModels.first { $0.id == appState.config.openRouterModel }?.contextWindowTokens
    }

    private func send() {
        if let query = skillQuery, query.interceptsSubmission(in: catalog) {
            if query.matches(in: catalog).indices.contains(skillIndex) { chooseSkill(query.matches(in: catalog)[skillIndex], query: query) }
            return
        }
        guard !coordinator.isBusy, !coordinator.isUpdatingChat else { return }
        guard controller.canUseSummaryProvider(MeetingSummaryBackendOption.resolved(requestConfig.meetingSummaryBackend)) else {
            coordinator.errorMessage = "Connect your meeting AI provider in AI Settings. Your question is saved here."; return
        }
        if let run = MuesliSkillInvocation(draft: coordinator.composerDraft, catalog: catalog) {
            guard !run.skill.requiresQuery || !run.prompt.isEmpty else {
                coordinator.errorMessage = "Add a project or topic after the skill tag."
                focusComposer()
                return
            }
        } else if coordinator.composerDraft.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("$template-") {
            coordinator.errorMessage = "This template is no longer available. Choose another skill or remove its tag."
            return
        }
        let question = coordinator.composerDraft; let config = appState.config; let draft = preparedIsDraft; let sessionID = coordinator.selectedSessionID
        Task {
            guard coordinator.selectedSessionID == sessionID else { return }
            await coordinator.send(question: question, config: config, isDraft: draft, contextWindowTokens: modelContextWindow)
            if coordinator.selectedSessionID == sessionID { scrollAnchor.wrappedValue = coordinator.turns.last?.id }
            else if let turnID = coordinator.activeTurnID, coordinator.turns.contains(where: { $0.id == turnID }) { scrollAnchor.wrappedValue = turnID }
        }
        preparedIsDraft = false
        if docked { expanded = true }
    }
    @ViewBuilder private func turnView(_ turn: MeetingChatTurn) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            let questionText = turn.skillTitle.map { title in
                ([title] + turn.question.split(maxSplits: 1, whereSeparator: { $0.isWhitespace }).dropFirst().map(String.init)).joined(separator: " ")
            } ?? turn.question
            HoverMessageActions(alignment: .trailing) {
                AIMessage(role: .user) {
                    VStack(alignment: .leading, spacing: 10) {
                        if let files = turn.fileAttachments, !files.isEmpty {
                            filePreviews(files, editable: false, allowsPreview: turn.state != .sourceDeleted)
                        }
                        Text(questionText).font(MuesliTheme.body()).lineSpacing(4).textSelection(.enabled)
                    }
                }
            } actions: {
                MeetingChatCopyButton(text: questionText)
                    .buttonStyle(.borderless).font(MuesliTheme.font(.caption)).foregroundStyle(MuesliTheme.textSecondary)
            }
            HoverMessageActions(alignment: .leading) {
                AIMessage(role: .assistant) {
                    VStack(alignment: .leading, spacing: 14) {
                        if turn.state.isPending {
                            VStack(alignment: .leading, spacing: 10) {
                                // Streaming reasoning already provides its own thinking indicator.
                                if !(turn.id == coordinator.activityTurnID && coordinator.reasoningIsStreaming && !visibleReasoningSummaries.isEmpty) {
                                    MeetingChatWaitingLabel(phase: turn.id == coordinator.activeTurnID && !coordinator.phase.isEmpty
                                         ? coordinator.phase
                                         : (turn.state == .finding ? "Finding meeting context" : "Writing answer"))
                                        .font(MuesliTheme.font(.callout)).foregroundStyle(MuesliTheme.textSecondary)
                                }
                                if turn.id == coordinator.activeTurnID && !coordinator.activities.isEmpty {
                                    AIDisclosure(title: "\(coordinator.activities.count) research steps", icon: .search) {
                                        activityRows
                                    }
                                }
                            }.padding(.vertical, 4).frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if turn.id == coordinator.activityTurnID {
                            if !turn.state.isPending && !coordinator.activities.isEmpty {
                                AIDisclosure(title: "Research · \(coordinator.activities.count) steps", icon: .search) {
                                    activityRows
                                }
                            }
                            if !visibleReasoningSummaries.isEmpty {
                                AIReasoning(summary: visibleReasoningSummaries.joined(separator: "\n\n"),
                                            state: coordinator.reasoningIsStreaming ? .streaming : .completed)
                            }
                        }
                        if let answer = turn.originalAnswer {
                            MeetingChatAnswerView(answer: answer, citations: turn.citations)
                                .environment(\.openURL, OpenURLAction { url in
                                    let key = String(url.path.dropFirst())
                                    guard url.scheme == "muesli-citation", let source = turn.citations.first(where: { $0.sourceKey == key }) else { return .discarded }
                                    ProductAnalytics.event(.chat, .result_action, fields: [.action: .citation_open])
                                    citation = source; return .handled
                                })
                            if !turn.citations.isEmpty {
                                MeetingChatSourcesView(citations: turn.citations) {
                                    ProductAnalytics.event(.chat, .result_action, fields: [.action: .citation_open])
                                    citation = $0
                                }
                            }
                            if let documents = turn.documentCoverage, !documents.isEmpty {
                                ForEach(documents, id: \.fileID) { document in
                                    let name = turn.fileAttachments?.first { $0.id == document.fileID }?.name ?? "PDF"
                                    Text("\(name): all \(document.totalPages) pages inspected."
                                         + (document.wasCondensed ? " Answer uses condensed notes." : "")
                                         + (document.pagesWithoutText > 0 ? " \(document.pagesWithoutText) pages had no recoverable text." : ""))
                                        .font(MuesliTheme.font(.caption)).foregroundStyle(MuesliTheme.textSecondary)
                                        .textSelection(.enabled)
                                }
                            }
                        } else if turn.state == .sourceDeleted {
                            Label { Text(turn.error ?? "Answer removed because a source meeting was deleted") } icon: { AIIcon(.fileText) }
                                .font(MuesliTheme.font(.callout)).foregroundStyle(MuesliTheme.textSecondary)
                        } else if !turn.state.isPending {
                            Label { Text(turn.error ?? (turn.state == .stopped ? "Request stopped" : "Request interrupted")) } icon: { AIIcon(.circleAlert) }
                                .font(MuesliTheme.font(.callout)).foregroundStyle(MuesliTheme.textSecondary)
                            Button {
                                let config = appState.config; Task { await coordinator.retry(turnID: turn.id, config: config, contextWindowTokens: modelContextWindow) }
                            } label: { Label { Text("Try again") } icon: { AIIcon(.rotateCcw) } }.disabled(coordinator.isBusy || coordinator.isUpdatingChat)
                        }
                    }
                }
            } actions: {
                if turn.originalAnswer != nil { answerActions(turn) }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var visibleReasoningSummaries: [String] {
        coordinator.reasoningSummaries.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private var activityRows: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(coordinator.activities) { activity in
                AITool(title: activity.title, state: toolState(activity.state),
                       input: activity.detail.isEmpty ? nil : activity.detail,
                       output: activity.output, error: activity.error)
            }
        }
    }

    private func toolState(_ state: MeetingChatActivity.State) -> AIToolState {
        switch state {
        case .running: .running
        case .completed: .completed
        case .failed: .failed
        case .cancelled: .cancelled
        }
    }

    @ViewBuilder private func answerActions(_ turn: MeetingChatTurn) -> some View {
        if let session = coordinator.sessions.first(where: { $0.id == turn.sessionID }) {
            HStack(spacing: 14) {
                MeetingChatCopyButton(text: MeetingChatExporter.clipboardText(turn: turn))
                Menu {
                    Button("Export answer…") { MeetingChatExporter.export(turn: turn, session: session, useEditedDraft: false) }
                    if turn.editableDraft != nil {
                        Button("Copy edited draft") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(MeetingChatExporter.clipboardText(turn: turn, useEditedDraft: true), forType: .string)
                        }
                        Button("Export edited draft…") { MeetingChatExporter.export(turn: turn, session: session, useEditedDraft: true) }
                    }
                } label: { Label { Text("Export") } icon: { AIIcon(.download) } }.menuStyle(.borderlessButton).fixedSize()
                if turn.editableDraft != nil { AIIcon(.check).help("Edited draft saved").accessibilityLabel("Edited draft saved") }
            }.buttonStyle(.borderless).font(MuesliTheme.font(.caption)).foregroundStyle(MuesliTheme.textSecondary)
        }
    }
    private func prepare(_ action: MeetingChatQuickAction, name: String?) async {
        let prompt = action.prepare(scope: coordinator.scope, now: Date(), calendar: .current, userDisplayName: name)
        if prompt.needsParticipantName { participantName = ""; participantPrompt = true; return }
        guard await coordinator.applyPreparedPrompt(prompt) else { return }
        preparedIsDraft = prompt.isDraft; focusComposer()
    }

}

/// Caret-aware UTF-16 ranges match NSTextView, including titles after emoji.
struct MeetingChatMentionQuery: Equatable {
    let range: NSRange
    let query: String

    static func find(in text: String, selection: NSRange) -> Self? {
        let ns = text as NSString
        guard selection.length == 0, selection.location >= 0, selection.location <= ns.length else { return nil }
        let prefix = ns.substring(to: selection.location)
        guard let at = prefix.lastIndex(of: "@"), at == prefix.startIndex || prefix[prefix.index(before: at)].isWhitespace else { return nil }
        let query = String(prefix[prefix.index(after: at)...])
        guard query.count <= 80, !query.contains(where: \.isNewline) else { return nil }
        return .init(range: NSRange(at..<prefix.endIndex, in: prefix), query: query)
    }

    func removing(from text: String) -> String {
        let ns = text as NSString
        guard range.location >= 0, range.length >= 0, range.location <= ns.length,
              range.length <= ns.length - range.location,
              ns.substring(with: range) == "@" + query else { return text }
        return ns.replacingCharacters(in: range, with: "")
    }
}

/// AppKit supplies reliable caret/IME handling on the app's macOS 14 deployment target.
private struct MeetingChatComposerEditor: NSViewRepresentable {
    enum Key { case up, down, escape, submit, tab }
    var catalog: [MuesliHistoryTask]
    @Binding var text: String
    @Binding var selection: NSRange
    var focusRequest: UUID?
    var undoIdentity: UUID
    let onFocus: (Bool) -> Void
    let onKey: (Key) -> Bool

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        let editor = Editor()
        editor.identifier = NSUserInterfaceItemIdentifier("meeting-chat-editor")
        editor.delegate = context.coordinator
        context.coordinator.editor = editor
        editor.catalog = catalog
        editor.onKey = onKey
        editor.onFocus = onFocus
        editor.isRichText = false
        editor.allowsUndo = true
        editor.insertionPointColor = .controlAccentColor
        editor.minSize = NSSize(width: 0, height: 34)
        editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.font = AppFonts.font(size: 14)
        editor.textColor = .labelColor
        editor.drawsBackground = false
        editor.textContainerInset = NSSize(width: 0, height: 8)
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        editor.autoresizingMask = [.width]
        editor.textContainer?.widthTracksTextView = true
        editor.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        editor.setAccessibilityLabel("Question about saved meetings. Type @ to attach a meeting or / to choose a skill.")
        editor.string = SkillTagPresentation.displayText(text, catalog: catalog)
        editor.styleSkillTag(in: text, accent: NSColor(MuesliTheme.accentText))
        scroll.documentView = editor
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        return scroll
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        let width = max(100, proposal.width ?? 400)
        return CGSize(width: width, height: MeetingChatComposerLayout.height(for: text, width: width, catalog: catalog))
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? Editor else { return }
        context.coordinator.parent = self
        context.coordinator.isUpdating = true
        defer { context.coordinator.isUpdating = false }
        editor.catalog = catalog
        editor.onKey = onKey
        editor.onFocus = onFocus
        guard !editor.hasMarkedText() else { return }
        MeetingChatComposerTextSync.apply(SkillTagPresentation.displayText(text, catalog: catalog), to: editor, resetUndo: context.coordinator.undoIdentity != undoIdentity)
        editor.styleSkillTag(in: text, accent: NSColor(MuesliTheme.accentText))
        context.coordinator.undoIdentity = undoIdentity
        let length = (text as NSString).length
        let safe = NSRange(location: min(selection.location, length), length: min(selection.length, max(0, length - selection.location)))
        let visible = SkillTagPresentation(draft: text, catalog: catalog)?.displayRange(for: safe) ?? safe
        if editor.selectedRange() != visible { editor.setSelectedRange(visible) }
        // A nil request means no automatic focus, not a request to resign focus.
        // Pointer focus must survive the idle-to-editing layout change.
        if let focusRequest, context.coordinator.lastFocusRequest != focusRequest {
            context.coordinator.lastFocusRequest = focusRequest
            editor.requestComposerFocus()
        }
    }
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: MeetingChatComposerEditor
        var isUpdating = false
        var lastFocusRequest: UUID?
        var undoIdentity: UUID
        weak var editor: NSTextView?
        init(_ parent: MeetingChatComposerEditor) {
            self.parent = parent
            lastFocusRequest = nil
            undoIdentity = parent.undoIdentity
            super.init()
            for name in [Notification.Name.NSUndoManagerDidUndoChange, Notification.Name.NSUndoManagerDidRedoChange] {
                NotificationCenter.default.addObserver(self, selector: #selector(undoManagerDidChange(_:)), name: name, object: nil)
            }
        }
        deinit { NotificationCenter.default.removeObserver(self) }

        @objc private func undoManagerDidChange(_ notification: Notification) {
            guard !isUpdating, let editor,
                  let manager = notification.object as? UndoManager,
                  manager === editor.undoManager else { return }
            // Native undo can update storage without the ordinary typing delegate callback.
            // Scope the notification to this editor's manager and avoid duplicate publications.
            publishEdit(editor)
        }

        func textDidChange(_ notification: Notification) {
            guard !isUpdating, let editor = notification.object as? NSTextView else { return }
            publishEdit(editor)
        }
        private func publishEdit(_ editor: NSTextView) {
            let draft = SkillTagPresentation.draft(from: editor.attributedString(), catalog: parent.catalog)
            if parent.text != draft { parent.text = draft }
            parent.selection = draft == editor.string ? editor.selectedRange() :
                (SkillTagPresentation(draft: draft, catalog: parent.catalog)?.draftRange(for: editor.selectedRange()) ?? editor.selectedRange())
        }
        func textViewDidChangeSelection(_ notification: Notification) {
            guard !isUpdating, let editor = notification.object as? NSTextView else { return }
            let draft = SkillTagPresentation.draft(from: editor.attributedString(), catalog: parent.catalog)
            parent.selection = draft == editor.string ? editor.selectedRange() :
                (SkillTagPresentation(draft: draft, catalog: parent.catalog)?.draftRange(for: editor.selectedRange()) ?? editor.selectedRange())
        }
    }
    final class Editor: NSTextView {
        var catalog: [MuesliHistoryTask] = [] {
            didSet { if oldValue != catalog { styledAccent = nil } }
        }
        private var styledDraft = ""
        private var styledAccent: NSColor?
        private var hadSkillTag = false

        func styleSkillTag(in draft: String, accent: NSColor) {
            guard !hasMarkedText(), let storage = textStorage,
                  styledDraft != draft || styledAccent != accent else { return }
            styledDraft = draft
            styledAccent = accent
            let tag = SkillTagPresentation(draft: draft, catalog: catalog)
            guard tag != nil || hadSkillTag else { return }
            hadSkillTag = tag != nil
            let body: [NSAttributedString.Key: Any] = [.font: AppFonts.regular(14), .foregroundColor: NSColor.labelColor]
            storage.beginEditing()
            storage.addAttributes(body, range: NSRange(location: 0, length: storage.length))
            let fullRange = NSRange(location: 0, length: storage.length)
            storage.removeAttribute(SkillTagPresentation.attribute, range: fullRange)
            storage.removeAttribute(.underlineStyle, range: fullRange)
            if let tag {
                storage.addAttributes([.font: AppFonts.bold(14), .foregroundColor: accent,
                    .underlineStyle: NSUnderlineStyle.single.rawValue, SkillTagPresentation.attribute: tag.skill.id],
                    range: tag.visibleRange)
            }
            storage.endEditing()
            typingAttributes.merge(body) { _, new in new }
            typingAttributes.removeValue(forKey: SkillTagPresentation.attribute)
            typingAttributes.removeValue(forKey: .underlineStyle)
        }

        override func writeSelection(to pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
            let draft = SkillTagPresentation.draft(from: attributedString(), catalog: catalog)
            if type == .string, draft != string, let tag = SkillTagPresentation(draft: draft, catalog: catalog),
               NSIntersectionRange(selectedRange(), tag.visibleRange) == tag.visibleRange {
                let selected = (draft as NSString).substring(with: tag.draftRange(for: selectedRange()))
                return pasteboard.setString(selected, forType: type)
            }
            return super.writeSelection(to: pasteboard, type: type)
        }

        private var pendingFocus = false
        func requestComposerFocus() {
            pendingFocus = true
            applyPendingFocus()
        }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            applyPendingFocus()
        }
        private func applyPendingFocus() {
            guard pendingFocus, let window else { return }
            if window.makeFirstResponder(self) { pendingFocus = false }
        }
        var onKey: ((Key) -> Bool)?
        var onFocus: ((Bool) -> Void)?
        override func becomeFirstResponder() -> Bool {
            let result = super.becomeFirstResponder()
            if result { DispatchQueue.main.async { [weak self] in self?.onFocus?(true) } }
            return result
        }
        override func resignFirstResponder() -> Bool {
            let result = super.resignFirstResponder()
            if result { DispatchQueue.main.async { [weak self] in self?.onFocus?(false) } }
            return result
        }
        override func keyDown(with event: NSEvent) {
            guard !hasMarkedText(), event.modifierFlags.intersection([.command, .option, .control]).isEmpty else { super.keyDown(with: event); return }
            let key: Key?
            switch event.keyCode {
            case 126: key = .up
            case 125: key = .down
            case 53: key = .escape
            case 48: key = .tab
            case 36, 76: key = event.modifierFlags.contains(.shift) ? nil : .submit
            default: key = nil
            }
            if let key, onKey?(key) == true { return }
            super.keyDown(with: event)
        }
    }
}


/// Keep the action strip in layout so moving onto Copy never moves the message away.
private struct HoverMessageActions<Message: View, Actions: View>: View {
    let alignment: HorizontalAlignment
    @ViewBuilder let message: () -> Message
    @ViewBuilder let actions: () -> Actions
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilityShowButtonShapes) private var showButtonShapes
    @State private var hovering = false
    @FocusState private var focused: Bool
    var body: some View {
        VStack(alignment: alignment, spacing: 4) {
            message()
            actions()
                .focusSection()
                .focused($focused)
                .opacity(hovering || focused || voiceOver || showButtonShapes ? 1 : 0)
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}

private struct MeetingChatCopyButton: View {
    let text: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var copyID: UUID?

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            if NSPasteboard.general.setString(text, forType: .string) {
                ProductAnalytics.event(.chat, .result_action, fields: [.action: .copy])
                copyID = UUID()
            }
        } label: {
            Label {
                Text(copyID == nil ? "Copy" : "Copied")
            } icon: {
                AIIcon(copyID == nil ? .copy : .check)
                    .id(copyID == nil)
                    .transition(.opacity.combined(with: .scale(scale: 0.8)))
            }
            .frame(minWidth: 64, alignment: .leading)
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: copyID == nil)
        .help(copyID == nil ? "Copy message" : "Message copied")
        .task(id: copyID) {
            guard copyID != nil else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            copyID = nil
        }
    }
}

/// Vary only a genuine provider-wait phase; retrieval/tool events retain their real labels.
private struct MeetingChatWaitingLabel: View {
    let phase: String
    @State private var startedAt = Date()
    @State private var phrases = MeetingChatWaitingStatus.phrases.shuffled()
    var body: some View {
        SwiftUI.TimelineView(.periodic(from: startedAt, by: 5)) { timeline in
            AIShimmer(MeetingChatWaitingStatus.label(phase: phase, elapsed: timeline.date.timeIntervalSince(startedAt), phrases: phrases))
        }.onChange(of: phase) { _, _ in startedAt = Date() }
    }
}

enum MeetingChatWaitingStatus {
    static let phrases = ["Thinking", "Working through your question", "Preparing your answer", "Putting the answer together"]
    static func label(phase: String, elapsed: TimeInterval, phrases: [String] = MeetingChatWaitingStatus.phrases) -> String {
        guard ["Contacting meeting AI", "Writing answer", "Preparing answer"].contains(phase), !phrases.isEmpty else { return phase }
        return phrases[Int(max(0, elapsed) / 5) % phrases.count] + "…"
    }
}


/// Measure the native font at the available width and cap long drafts for scrolling.
enum MeetingChatComposerLayout {
    static func height(for text: String, width: CGFloat, catalog: [MuesliHistoryTask] = MuesliHistoryTask.allCases) -> CGFloat {
        let content = NSMutableAttributedString(string: SkillTagPresentation.displayText(text, catalog: catalog) + "\u{200B}", attributes: [.font: AppFonts.regular(14)])
        if let range = SkillTagPresentation(draft: text, catalog: catalog)?.visibleRange {
            content.addAttribute(.font, value: AppFonts.bold(14), range: range)
        }
        let measured = content.boundingRect(with: NSSize(width: max(80, width - 10), height: CGFloat.greatestFiniteMagnitude),
                          options: [.usesLineFragmentOrigin, .usesFontLeading])
        return min(144, max(34, ceil(measured.height) + 16))
    }
}


/// Synchronize host-originated edits through NSTextView's undo registration.
/// A different draft identity (chat switch or accepted send) is a hard boundary,
/// including when the two drafts happen to contain identical text.
@MainActor
enum MeetingChatComposerTextSync {
    static func apply(_ text: String, to editor: NSTextView, resetUndo: Bool) {
        guard resetUndo || editor.string != text else { return }
        // Direct text-storage replacements do not inherit NSTextView's typing attributes
        // when the composer is empty. Supply them explicitly for presets and restored drafts.
        var attributes = editor.typingAttributes
        attributes[.font] = AppFonts.font(size: 14)
        attributes[.foregroundColor] = NSColor.labelColor
        editor.typingAttributes = attributes
        if resetUndo {
            editor.breakUndoCoalescing()
            editor.undoManager?.removeAllActions()
            if editor.string != text {
                editor.textStorage?.setAttributedString(NSAttributedString(string: text, attributes: attributes))
            }
            return
        }
        guard editor.string != text else { return }
        let range = NSRange(location: 0, length: (editor.string as NSString).length)
        editor.breakUndoCoalescing()
        guard editor.shouldChangeText(in: range, replacementString: text) else { return }
        editor.textStorage?.replaceCharacters(in: range, with: NSAttributedString(string: text, attributes: attributes))
        editor.didChangeText()
        editor.breakUndoCoalescing()
    }
}

/// Keep active date restrictions visible independently of attachment chips.
enum MeetingChatScopePresentation {
    static func dateLabel(_ scope: MeetingChatScope) -> String? {
        let start = scope.startDate?.formatted(date: .abbreviated, time: .omitted)
        let end = scope.endDateExclusive?.addingTimeInterval(-1).formatted(date: .abbreviated, time: .omitted)
        switch (start, end) {
        case let (.some(start), .some(end)): return "\(start) – \(end)"
        case let (.some(start), nil): return "From \(start)"
        case let (nil, .some(end)): return "Through \(end)"
        default: return nil
        }
    }
}
