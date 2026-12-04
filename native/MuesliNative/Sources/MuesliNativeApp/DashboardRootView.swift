import SwiftUI
import MuesliCore

enum DashboardWindowLayout {
    /// Narrow enough to sit beside a call window while preserving a useful
    /// notes editor when the sidebar is collapsed or hidden.
    static let minimumContentWidth: CGFloat = 520
    static let minimumContentHeight: CGFloat = 600
    static let compactQuickNotesThreshold: CGFloat = 600

    static func usesCompactQuickNotes(width: CGFloat, hasOpenMeeting: Bool) -> Bool {
        hasOpenMeeting && width < compactQuickNotesThreshold
    }
}

private struct CompactQuickNotesEnvironmentKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var usesCompactQuickNotes: Bool {
        get { self[CompactQuickNotesEnvironmentKey.self] }
        set { self[CompactQuickNotesEnvironmentKey.self] = newValue }
    }
}

@Observable
final class DashboardSidebarPresentation {
    var isCollapsed = false

    func toggle() {
        isCollapsed.toggle()
    }
}

struct DashboardContentLayout<SidebarContent: View, DetailContent: View>: View {
    let usesCompactQuickNotes: Bool
    @ViewBuilder let sidebar: () -> SidebarContent
    @ViewBuilder let detail: () -> DetailContent

    var body: some View {
        HSplitView {
            if !usesCompactQuickNotes {
                sidebar()
            }

            detail()
                .environment(\.usesCompactQuickNotes, usesCompactQuickNotes)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(MuesliTheme.backgroundBase)
        }
    }
}

struct DashboardRootView: View {
    let appState: AppState
    let controller: MuesliController
    @State private var featureTourTargetFrames: [FeatureTourTarget: CGRect] = [:]
    @State private var sidebarPresentation: DashboardSidebarPresentation

    init(
        appState: AppState,
        controller: MuesliController,
        sidebarPresentation: DashboardSidebarPresentation = DashboardSidebarPresentation()
    ) {
        self.appState = appState
        self.controller = controller
        _sidebarPresentation = State(initialValue: sidebarPresentation)
    }

    var sidebarView: SidebarView {
        SidebarView(
            appState: appState,
            controller: controller,
            isCollapsed: sidebarPresentation.isCollapsed,
            onToggleCollapsed: {
                withAnimation(.easeInOut(duration: 0.22)) {
                    sidebarPresentation.toggle()
                }
            }
        )
    }

    var body: some View {
        GeometryReader { proxy in
            let usesCompactQuickNotes = DashboardWindowLayout.usesCompactQuickNotes(
                width: proxy.size.width,
                hasOpenMeeting: hasOpenMeeting
            )

            DashboardContentLayout(usesCompactQuickNotes: usesCompactQuickNotes) {
                sidebarView
                .frame(width: sidebarPresentation.isCollapsed ? 68 : 240)
            } detail: {
                VStack(spacing: 0) {
                    detailContent.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        // One structural location across all three destinations preserves the
                        // native editor, selection and undo stack while browsing.
                        if showsPersistentChat {
                            MeetingChatView(appState: appState, controller: controller,
                                            coordinator: controller.meetingChatCoordinator, docked: true)
                                .id(appState.privateMode)
                        }
                    }
                    .overlayPreferenceValue(DockedChatSuggestions.self) { popup in
                        if let popup {
                            GeometryReader { proxy in
                                let input = proxy[popup.anchor]
                                let bottom = max(0, min(input.minY - 6, proxy.size.height))
                                popup.content
                                    .frame(width: input.width, height: bottom, alignment: .bottomLeading)
                                    .clipped()
                                    .offset(x: input.minX)
                            }
                        }
                    }
            }
        }
        .tint(MuesliTheme.accent)
        .frame(
            minWidth: DashboardWindowLayout.minimumContentWidth,
            minHeight: DashboardWindowLayout.minimumContentHeight
        )
        .onPreferenceChange(FeatureTourTargetPreferenceKey.self) { frames in
            guard FeatureTourFrameTracking.hasMeaningfulChange(
                from: featureTourTargetFrames,
                to: frames
            ) else { return }
            featureTourTargetFrames = frames
        }
        .overlay {
            GeometryReader { proxy in
                if let invitation = appState.pendingFeatureTourInvitation {
                    FeatureTourInvitationView(
                        tour: invitation,
                        onAccept: { controller.acceptFeatureTourInvitation() },
                        onSkip: { controller.skipFeatureTourInvitation() }
                    )
                    .frame(width: proxy.size.width, height: proxy.size.height)
                    .zIndex(101)
                } else if let tour = appState.activeFeatureTour,
                          tour.steps.indices.contains(appState.featureTourStepIndex) {
                    let step = tour.steps[appState.featureTourStepIndex]
                    let globalRootFrame = proxy.frame(in: .global)
                    let targetFrame = step.target
                        .flatMap { featureTourTargetFrames[$0] }
                        .map {
                            $0.offsetBy(
                                dx: -globalRootFrame.minX,
                                dy: -globalRootFrame.minY
                            )
                        }
                    // Missing or not-yet-laid-out targets use the centered callout.
                    // Keep navigation available even for an empty meeting library.
                    FeatureTourOverlay(
                        tour: tour,
                        stepIndex: appState.featureTourStepIndex,
                        spotlightRect: targetFrame,
                        containerSize: proxy.size,
                        onBack: { controller.showPreviousFeatureTourStep() },
                        onNext: { controller.showNextFeatureTourStep() },
                        onDismiss: { controller.dismissFeatureTour() }
                    )
                    .zIndex(100)
                }
            }
        }
        .sheet(isPresented: Binding(get: { appState.globalSearchPresented },
                                    set: { appState.globalSearchPresented = $0 })) {
            GlobalSearchPanel(controller: controller, appState: appState)
        }
        .onChange(of: appState.selectedTab) { _, tab in
            if appState.activeFeatureTour == nil, let feature = NewFeature.sidebar(tab) {
                NewFeatureDiscovery.shared.markUsed(feature)
            }
        }
        .onChange(of: appState.focusSearchField) { _, focus in
            if focus {
                appState.focusSearchField = false
                appState.globalSearchPresented = true
            }
        }
        .alert(
            appState.contributionMilestonePrompt?.title ?? "muesli milestone",
            isPresented: Binding(
                get: { appState.contributionMilestonePrompt != nil },
                set: { if !$0 { controller.dismissContributionMilestonePrompt() } }
            )
        ) {
            if appState.contributionMilestonePrompt?.showGitHubStar == true {
                Button("Star on GitHub") {
                    controller.openContributionMilestoneAction(.githubStar)
                }
            }
            if appState.contributionMilestonePrompt?.showBuyMeCoffee == true {
                Button("Buy Me a Coffee") {
                    controller.openContributionMilestoneAction(.buyMeCoffee)
                }
            }
            if appState.contributionMilestonePrompt?.showTweetAboutMuesli == true {
                Button("Tweet about muesli") {
                    controller.openContributionMilestoneAction(.tweetAboutMuesli)
                }
            }
            if appState.contributionMilestonePrompt?.showPostOnLinkedIn == true {
                Button("Post about muesli on LinkedIn") {
                    controller.openContributionMilestoneAction(.postOnLinkedIn)
                }
            }
            Button("Later", role: .cancel) {
                controller.dismissContributionMilestonePrompt()
            }
        } message: {
            Text(appState.contributionMilestonePrompt?.message ?? "")
        }
        .onAppear {
            controller.recordContributionMilestonePromptSeen()
        }
        .onChange(of: appState.contributionMilestonePrompt?.id) { _, _ in
            controller.recordContributionMilestonePromptSeen()
        }
        .sheet(
            item: Binding<DiagnosticIncident?>(
                get: { appState.pendingDiagnosticIncident },
                set: { if $0 == nil { controller.dismissDiagnosticIncidentPrompt() } }
            )
        ) { incident in
            DiagnosticIncidentReportView(
                incident: incident,
                onOpenIssue: { controller.openDiagnosticIncidentIssue(incident) },
                onDismiss: { controller.dismissDiagnosticIncidentPrompt() }
            )
        }
        .font(MuesliTheme.body())
    }

    private var showsPersistentChat: Bool {
        [.timeline, .dictations, .meetings].contains(appState.selectedTab)
    }

    private var hasOpenMeeting: Bool {
        if case .document = appState.meetingsNavigationState {
            return true
        }
        return false
    }

    @ViewBuilder
    private var detailContent: some View {
        if appState.isSearchActive,
           case .document(let id) = appState.meetingsNavigationState {
            MeetingDetailView(
                meeting: appState.selectedMeeting,
                controller: controller,
                appState: appState,
                onBack: {
                    appState.meetingsNavigationState = .browser
                    appState.selectedMeetingID = nil
                    appState.selectedMeetingRecord = nil
                },
                backLabel: "Back to Search"
            )
            .id(id)
        } else if appState.selectedTab == .timeline,
                  appState.meetingDetailReturnDestination == .timeline,
                  case .document(let id) = appState.meetingsNavigationState {
            MeetingDetailView(
                meeting: appState.selectedMeeting,
                controller: controller,
                appState: appState,
                onBack: { controller.showTimelineHome() },
                backLabel: "Back to Timeline"
            )
            .id(id)
        } else if appState.isSearchActive {
            SearchResultsView(appState: appState, controller: controller)
        } else {
            switch appState.selectedTab {
            case .timeline:
                TimelineView(appState: appState, controller: controller)
            case .timeTurner:
                TimeTurnerPage(appState: appState, controller: controller)
            case .dictations:
                DictationsView(appState: appState, controller: controller)
            case .vidshots:
                VidshotsPage(appState: appState, controller: controller)
            case .insights:
                InsightsView(
                    initialSection: appState.insightsInitialSection,
                    loadSnapshot: { range in try await controller.insightsSnapshot(range: range) },
                    loadCuriosity: { range, now in
                        try await controller.insightsWordsBeforeCodeSwitch(range: range, now: now)
                    },
                    onBack: { controller.closeInsights() },
                    backLabel: appState.insightsBackLabel
                )
            case .meetings:
                MeetingsView(appState: appState, controller: controller)
            case .meetingChat:
                MeetingChatView(appState: appState, controller: controller, coordinator: controller.meetingChatCoordinator)
                    .id(appState.privateMode)
            case .dictionary:
                DictionaryView(appState: appState, controller: controller)
            case .models:
                ModelsView(appState: appState, controller: controller)
            case .shortcuts:
                ShortcutsView(appState: appState, controller: controller)
            case .settings:
                SettingsView(appState: appState, controller: controller)
            case .about:
                AboutView(
                    appState: appState,
                    analyticsControl: MuesliSettingControl(controller: controller, id: "disable_anonymous_analytics")
                        .environment(\.muesliSettingDefinitions, [controller.anonymousAnalyticsDefinition()]),
                    onShare: { controller.openContributionSidebarShare($0) },
                    onOpenManualDiagnosticReport: { controller.openManualDiagnosticReport() },
                    onSetAutomaticDiagnosticIssuePrompts: { controller.setAutomaticDiagnosticIssuePrompts($0) }
                )
            }
        }
    }
}
