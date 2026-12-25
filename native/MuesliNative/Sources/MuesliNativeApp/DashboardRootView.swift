import AppKit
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

private enum DashboardLayoutCoordinateSpace {
    static let name = "dashboard.content.layout"
}

@Observable
final class DashboardSidebarPresentation {
    static let widthPreferenceKey = "dashboard.sidebar.width.v1"
    static let collapsedWidth: CGFloat = 68
    static let collapseDragThreshold: CGFloat = 160
    static let defaultExpandedWidth: CGFloat = 240
    static let minimumExpandedWidth: CGFloat = 240
    static let maximumExpandedWidth: CGFloat = 480
    static let minimumDetailAndDividerWidth: CGFloat = 280
    static let dividerWidth: CGFloat = 1
    static let accessibilityResizeStep: CGFloat = 20

    var isCollapsed = false
    private(set) var preferredExpandedWidth: CGFloat
    private(set) var dragPreviewWidth: CGFloat?
    private(set) var dragPreviewCollapsed: Bool?

    @ObservationIgnored private var dragStartWidth: CGFloat?
    @ObservationIgnored private var dragStartedCollapsed: Bool?
    @ObservationIgnored private let defaults: UserDefaults

    var effectiveIsCollapsed: Bool {
        dragPreviewCollapsed ?? isCollapsed
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.preferredExpandedWidth = Self.loadPreferredExpandedWidth(from: defaults)
    }

    func toggle() {
        cancelDrag()
        isCollapsed.toggle()
    }

    func maximumExpandedWidth(in containerWidth: CGFloat) -> CGFloat {
        let available = containerWidth - Self.minimumDetailAndDividerWidth
        return min(Self.maximumExpandedWidth, max(Self.minimumExpandedWidth, available))
    }

    func clampedExpandedWidth(_ width: CGFloat, in containerWidth: CGFloat) -> CGFloat {
        let candidate = width.isFinite ? width : Self.defaultExpandedWidth
        return min(max(candidate, Self.minimumExpandedWidth), maximumExpandedWidth(in: containerWidth))
    }

    func displayedWidth(in containerWidth: CGFloat) -> CGFloat {
        guard !effectiveIsCollapsed else { return Self.collapsedWidth }
        let target = dragPreviewWidth ?? preferredExpandedWidth
        return clampedExpandedWidth(target, in: containerWidth)
    }

    func updateDrag(translation: CGFloat, in containerWidth: CGFloat) {
        let (startWidth, startedCollapsed) = beginDragIfNeeded(in: containerWidth)
        let resolved = resolveDrag(
            translation: translation,
            startWidth: startWidth,
            startedCollapsed: startedCollapsed,
            in: containerWidth
        )
        if dragPreviewCollapsed != resolved.isCollapsed {
            dragPreviewCollapsed = resolved.isCollapsed
        }
        let nextPreviewWidth: CGFloat? = resolved.isCollapsed ? nil : resolved.expandedWidth
        if dragPreviewWidth != nextPreviewWidth {
            dragPreviewWidth = nextPreviewWidth
        }
    }

    func endDrag(translation: CGFloat, in containerWidth: CGFloat) {
        let (startWidth, startedCollapsed) = beginDragIfNeeded(in: containerWidth)
        let resolved = resolveDrag(
            translation: translation,
            startWidth: startWidth,
            startedCollapsed: startedCollapsed,
            in: containerWidth
        )
        cancelDrag()
        if isCollapsed != resolved.isCollapsed {
            isCollapsed = resolved.isCollapsed
        }
        if resolved.shouldCommitExpandedWidth {
            commitPreferredExpandedWidth(resolved.expandedWidth)
        }
    }

    func cancelDrag() {
        dragStartWidth = nil
        dragStartedCollapsed = nil
        if dragPreviewCollapsed != nil {
            dragPreviewCollapsed = nil
        }
        if dragPreviewWidth != nil {
            dragPreviewWidth = nil
        }
    }

    func adjustExpandedWidth(by delta: CGFloat, in containerWidth: CGFloat) {
        cancelDrag()
        if isCollapsed {
            if delta > 0 {
                isCollapsed = false
            }
            return
        }
        let current = displayedWidth(in: containerWidth)
        let updated = clampedExpandedWidth(current + delta, in: containerWidth)
        guard updated != current else { return }
        commitPreferredExpandedWidth(updated)
    }

    private struct DragResolution {
        let isCollapsed: Bool
        let expandedWidth: CGFloat
        let shouldCommitExpandedWidth: Bool
    }

    private func beginDragIfNeeded(in containerWidth: CGFloat) -> (startWidth: CGFloat, startedCollapsed: Bool) {
        if let startWidth = dragStartWidth, let startedCollapsed = dragStartedCollapsed {
            return (startWidth, startedCollapsed)
        }
        let startedCollapsed = isCollapsed
        let startWidth = startedCollapsed
            ? Self.collapsedWidth
            : clampedExpandedWidth(preferredExpandedWidth, in: containerWidth)
        dragStartWidth = startWidth
        dragStartedCollapsed = startedCollapsed
        return (startWidth, startedCollapsed)
    }

    private func resolveDrag(
        translation: CGFloat,
        startWidth: CGFloat,
        startedCollapsed: Bool,
        in containerWidth: CGFloat
    ) -> DragResolution {
        let delta = translation.isFinite ? translation : 0
        let candidate = startWidth + delta
        let restoredWidth = clampedExpandedWidth(preferredExpandedWidth, in: containerWidth)

        if candidate < Self.collapseDragThreshold {
            return DragResolution(
                isCollapsed: true,
                expandedWidth: restoredWidth,
                shouldCommitExpandedWidth: false
            )
        }

        if startedCollapsed {
            if candidate <= restoredWidth {
                return DragResolution(
                    isCollapsed: false,
                    expandedWidth: restoredWidth,
                    shouldCommitExpandedWidth: false
                )
            }
            let target = clampedExpandedWidth(candidate, in: containerWidth)
            return DragResolution(
                isCollapsed: false,
                expandedWidth: target,
                shouldCommitExpandedWidth: target != restoredWidth
            )
        }

        let target = clampedExpandedWidth(candidate, in: containerWidth)
        return DragResolution(
            isCollapsed: false,
            expandedWidth: target,
            shouldCommitExpandedWidth: target != startWidth
        )
    }

    private func commitPreferredExpandedWidth(_ width: CGFloat) {
        let clamped = Self.clampPreferredExpandedWidth(width)
        guard clamped != preferredExpandedWidth else { return }
        preferredExpandedWidth = clamped
        defaults.set(Double(clamped), forKey: Self.widthPreferenceKey)
    }

    private static func clampPreferredExpandedWidth(_ width: CGFloat) -> CGFloat {
        guard width.isFinite else { return defaultExpandedWidth }
        return min(max(width, minimumExpandedWidth), maximumExpandedWidth)
    }

    private static func loadPreferredExpandedWidth(from defaults: UserDefaults) -> CGFloat {
        guard let stored = defaults.object(forKey: widthPreferenceKey) as? NSNumber else {
            return defaultExpandedWidth
        }
        return clampPreferredExpandedWidth(CGFloat(stored.doubleValue))
    }
}

struct DashboardSidebarDivider: View {
    static let accessibilityIdentifier = "dashboard.sidebar.divider"
    static let hitAreaWidth: CGFloat = 9

    let isCollapsed: Bool
    let displayedWidth: CGFloat
    let onDragChanged: (CGFloat) -> Void
    let onDragEnded: (CGFloat) -> Void
    let onDragCancelled: () -> Void
    let onAdjust: (AccessibilityAdjustmentDirection) -> Void

    @State private var isHovered = false
    @State private var isDragging = false
    @State private var isCursorPushed = false

    private var lineColor: Color {
        if isDragging {
            return MuesliTheme.accent.opacity(0.55)
        }
        if isHovered {
            return MuesliTheme.textTertiary.opacity(0.45)
        }
        return MuesliTheme.surfaceBorder
    }

    private var hoverCursor: NSCursor {
        isCollapsed ? .resizeRight : .resizeLeftRight
    }

    var body: some View {
        Rectangle()
            .fill(lineColor)
            .frame(width: DashboardSidebarPresentation.dividerWidth)
            .frame(maxHeight: .infinity)
            .accessibilityHidden(true)
            .overlay {
                Color.clear
                    .frame(width: Self.hitAreaWidth)
                    .frame(maxHeight: .infinity)
                    .background(SidebarResizeCursorView(cursor: hoverCursor))
                    .contentShape(Rectangle())
                    .onHover { hovering in
                        if isHovered != hovering {
                            isHovered = hovering
                        }
                    }
                    .gesture(
                        DragGesture(
                            minimumDistance: 1,
                            coordinateSpace: .named(DashboardLayoutCoordinateSpace.name)
                        )
                        .onChanged { value in
                            if !isDragging {
                                isDragging = true
                                pushResizeCursorIfNeeded()
                            }
                            onDragChanged(value.translation.width)
                        }
                        .onEnded { value in
                            if isDragging {
                                isDragging = false
                            }
                            popResizeCursorIfNeeded()
                            onDragEnded(value.translation.width)
                        }
                    )
                    .accessibilityElement()
                    .accessibilityIdentifier(Self.accessibilityIdentifier)
                    .accessibilityLabel("Resize sidebar")
                    .accessibilityValue(isCollapsed ? "Collapsed" : "\(Int(displayedWidth.rounded())) points")
                    .accessibilityAdjustableAction { direction in
                        onAdjust(direction)
                    }
            }
            .zIndex(1)
            .onDisappear {
                resetInteractionState()
            }
    }

    private func pushResizeCursorIfNeeded() {
        guard !isCursorPushed else { return }
        NSCursor.resizeLeftRight.push()
        isCursorPushed = true
    }

    private func popResizeCursorIfNeeded() {
        guard isCursorPushed else { return }
        NSCursor.pop()
        isCursorPushed = false
    }

    private func resetInteractionState() {
        let wasDragging = isDragging
        if isHovered {
            isHovered = false
        }
        if isDragging {
            isDragging = false
        }
        popResizeCursorIfNeeded()
        if wasDragging {
            onDragCancelled()
        }
    }
}

private struct SidebarResizeCursorView: NSViewRepresentable {
    let cursor: NSCursor

    func makeNSView(context: Context) -> SidebarResizeCursorNSView {
        SidebarResizeCursorNSView(cursor: cursor)
    }

    func updateNSView(_ nsView: SidebarResizeCursorNSView, context: Context) {
        if nsView.cursor !== cursor {
            nsView.cursor = cursor
            nsView.window?.invalidateCursorRects(for: nsView)
        }
    }
}

private final class SidebarResizeCursorNSView: NSView {
    var cursor: NSCursor

    init(cursor: NSCursor) {
        self.cursor = cursor
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: cursor)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.invalidateCursorRects(for: self)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

/// Isolates `@Observable` sidebar width/drag reads from `DashboardRootView.body`
/// so high-frequency divider drags do not re-evaluate `detailContent`.
private struct DashboardSidebarColumn: View {
    let appState: AppState
    let controller: MuesliController
    let presentation: DashboardSidebarPresentation
    let containerWidth: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let isCollapsed = presentation.effectiveIsCollapsed
        let sidebarWidth = presentation.displayedWidth(in: containerWidth)
        HStack(spacing: 0) {
            SidebarView(
                appState: appState,
                controller: controller,
                isCollapsed: isCollapsed,
                onToggleCollapsed: {
                    if reduceMotion {
                        presentation.toggle()
                    } else {
                        withAnimation(.easeInOut(duration: 0.22)) {
                            presentation.toggle()
                        }
                    }
                }
            )
            .frame(width: sidebarWidth)

            DashboardSidebarDivider(
                isCollapsed: isCollapsed,
                displayedWidth: sidebarWidth,
                onDragChanged: { translation in
                    presentation.updateDrag(translation: translation, in: containerWidth)
                },
                onDragEnded: { translation in
                    presentation.endDrag(translation: translation, in: containerWidth)
                },
                onDragCancelled: {
                    presentation.cancelDrag()
                },
                onAdjust: { direction in
                    switch direction {
                    case .increment:
                        presentation.adjustExpandedWidth(
                            by: DashboardSidebarPresentation.accessibilityResizeStep,
                            in: containerWidth
                        )
                    case .decrement:
                        presentation.adjustExpandedWidth(
                            by: -DashboardSidebarPresentation.accessibilityResizeStep,
                            in: containerWidth
                        )
                    @unknown default:
                        break
                    }
                }
            )
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: isCollapsed)
    }
}

struct DashboardContentLayout<SidebarContent: View, DetailContent: View>: View {
    let usesCompactQuickNotes: Bool
    @ViewBuilder let sidebar: () -> SidebarContent
    @ViewBuilder let detail: () -> DetailContent

    var body: some View {
        HStack(spacing: 0) {
            if !usesCompactQuickNotes {
                sidebar()
            }

            detail()
                .environment(\.usesCompactQuickNotes, usesCompactQuickNotes)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(MuesliTheme.backgroundBase)
        }
        .coordinateSpace(name: DashboardLayoutCoordinateSpace.name)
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
            let containerWidth = proxy.size.width
            let usesCompactQuickNotes = DashboardWindowLayout.usesCompactQuickNotes(
                width: containerWidth,
                hasOpenMeeting: hasOpenMeeting
            )

            DashboardContentLayout(usesCompactQuickNotes: usesCompactQuickNotes) {
                DashboardSidebarColumn(
                    appState: appState,
                    controller: controller,
                    presentation: sidebarPresentation,
                    containerWidth: containerWidth
                )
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
                                .transition(.identity)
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
            if tab == .meetings {
                controller.activateMeetingMonitoringIfNeeded()
            }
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
                    onSetAutomaticDiagnosticIssuePrompts: { controller.setAutomaticDiagnosticIssuePrompts($0) },
                    onCheckForUpdates: { controller.checkForUpdates() },
                    onPerformUpdateAction: { controller.performUpdateAction() },
                    onCancelUpdate: { controller.cancelSparkleUpdateOperation() }
                )
            }
        }
    }
}
