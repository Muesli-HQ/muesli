import Foundation
import MuesliCore

@MainActor
extension MuesliController {
    func openInsights(section: InsightsSection) {
        if appState.selectedTab == .timeline || appState.selectedTab == .dictations {
            appState.insightsReturnTab = appState.selectedTab
        }
        appState.insightsInitialSection = section
        appState.selectedTab = .insights
    }

    func showModels(category: ModelsCategory) {
        if appState.isSearchActive {
            clearSearch()
        }
        appState.selectedModelsCategory = category
        appState.selectedTab = .models
    }

    @objc func showWhatsNew() {
        let tour = latestFeatureTour()
        guard beginFeatureTour(tour, source: "manual") else { return }
        featureTourStore.markOffered(tour)
    }

    func latestFeatureTour() -> FeatureTour {
        FeatureTourCatalog.forVersion(AppIdentity.marketingVersion)
    }

    @discardableResult
    func offerFeatureTour(_ tour: FeatureTour) -> Bool {
        guard !tour.steps.isEmpty,
              !isFeatureTourPresentationQueued,
              appState.pendingFeatureTourInvitation == nil,
              appState.activeFeatureTour == nil,
              ensureOnboardingBeforeDashboard() else { return false }

        isFeatureTourPresentationQueued = true
        presentHistoryWindow(whenReady: { [weak self] in
            guard let self else { return }
            self.isFeatureTourPresentationQueued = false
            guard self.appState.pendingFeatureTourInvitation == nil,
                  self.appState.activeFeatureTour == nil else { return }

            self.appState.pendingFeatureTourInvitation = tour
            MuesliTelemetry.signal("feature_walkthrough.invitation_shown", parameters: [
                "version": tour.version,
                "step_count": "\(tour.steps.count)",
            ])
        })
        // The normal startup preload task continues while this invitation and
        // the walkthrough are on screen, so no second backend load is started.
        return true
    }

    func acceptFeatureTourInvitation() {
        guard let tour = appState.pendingFeatureTourInvitation else { return }
        appState.pendingFeatureTourInvitation = nil
        MuesliTelemetry.signal("feature_walkthrough.decision", parameters: [
            "version": tour.version,
            "decision": "accepted",
            "step_count": "\(tour.steps.count)",
        ])
        beginFeatureTour(tour, source: "automatic")
    }

    func skipFeatureTourInvitation() {
        guard let tour = appState.pendingFeatureTourInvitation else { return }
        appState.pendingFeatureTourInvitation = nil
        MuesliTelemetry.signal("feature_walkthrough.decision", parameters: [
            "version": tour.version,
            "decision": "skipped",
            "step_count": "\(tour.steps.count)",
        ])
    }

    @discardableResult
    private func beginFeatureTour(_ tour: FeatureTour, source: String) -> Bool {
        guard !tour.steps.isEmpty,
              !isFeatureTourPresentationQueued,
              ensureOnboardingBeforeDashboard() else { return false }

        appState.pendingFeatureTourInvitation = nil
        isFeatureTourPresentationQueued = true
        presentHistoryWindow(whenReady: { [weak self] in
            guard let self else { return }
            self.isFeatureTourPresentationQueued = false
            self.appState.activeFeatureTour = tour
            self.appState.featureTourStepIndex = 0
            self.navigateToFeatureTourStep(tour.steps[0])
            MuesliTelemetry.signal("feature_walkthrough.started", parameters: [
                "version": tour.version,
                "source": source,
                "step_count": "\(tour.steps.count)",
            ])
        })
        return true
    }

    func showPreviousFeatureTourStep() {
        guard let tour = appState.activeFeatureTour else { return }
        let index = max(0, appState.featureTourStepIndex - 1)
        showFeatureTourStep(index, in: tour)
    }

    func showNextFeatureTourStep() {
        guard let tour = appState.activeFeatureTour else { return }
        let nextIndex = appState.featureTourStepIndex + 1
        guard tour.steps.indices.contains(nextIndex) else {
            completeFeatureTour()
            return
        }
        showFeatureTourStep(nextIndex, in: tour)
    }

    func dismissFeatureTour() {
        if let tour = appState.activeFeatureTour,
           tour.steps.indices.contains(appState.featureTourStepIndex) {
        }
        appState.activeFeatureTour = nil
        appState.featureTourStepIndex = 0
    }

    private func completeFeatureTour() {
        if let tour = appState.activeFeatureTour {
            MuesliTelemetry.signal("feature_walkthrough.completed", parameters: [
                "version": tour.version,
                "step_count": "\(tour.steps.count)",
            ])
        }
        appState.activeFeatureTour = nil
        appState.featureTourStepIndex = 0
        appState.selectedTab = .timeline
    }

    private func showFeatureTourStep(_ index: Int, in tour: FeatureTour) {
        guard tour.steps.indices.contains(index) else { return }
        appState.featureTourStepIndex = index
        navigateToFeatureTourStep(tour.steps[index])
    }

    private func navigateToFeatureTourStep(_ step: FeatureTourStep) {
        appState.globalSearchPresented = false
        if appState.isSearchActive {
            clearSearch()
        }
        guard let target = step.target else { return }
        switch target.navigationRoute {
        case let .settings(pane):
            appState.selectedSettingsPane = pane
            appState.selectedTab = .settings
        case let .tab(tab):
            if tab == .timeline {
                showTimelineHome()
            } else {
                appState.selectedTab = tab
            }
        case let .models(category):
            showModels(category: category)
        case .timelineApplications:
            guard (try? dictationStore.timelineTargetApplications().isEmpty) == false else {
                completeFeatureTour()
                return
            }
            appState.selectedTab = .timeline
        case .meetingsBrowser:
            appState.selectedTab = .meetings
            appState.meetingsNavigationState = .browser
            appState.selectedMeetingID = nil
            appState.selectedMeetingRecord = nil
        case .meetingRetranscription:
            if let meeting = (try? dictationStore.recentMeetings(limit: 100))?.first(where: {
                $0.savedRecordingPath?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                    && ($0.status == .completed || $0.status == .failed)
            }) {
                showMeetingDocument(id: meeting.id)
            } else {
                appState.selectedTab = .meetings
                appState.meetingsNavigationState = .browser
                appState.selectedMeetingID = nil
                appState.selectedMeetingRecord = nil
            }
        case .meetingPeople:
            guard let meetingID = (try? dictationStore.recentMeetings(limit: 1))?.first?.id else {
                completeFeatureTour()
                return
            }
            showMeetingDocument(id: meetingID)
        }
    }

    func closeInsights() {
        appState.selectedTab = appState.insightsReturnTab
    }

    func insightsSnapshot(range: InsightsRange) async throws -> InsightsSnapshot {
        let databaseURL = dictationStore.resolvedDatabaseURL
        return try await Task.detached(priority: .utility) {
            try Task.checkCancellation()
            return try DictationStore(databaseURL: databaseURL).insightsSnapshot(range: range)
        }.value
    }

    func insightsWordsBeforeCodeSwitch(range: InsightsRange, now: Date) async throws -> Double? {
        let databaseURL = dictationStore.resolvedDatabaseURL
        let worker = Task.detached(priority: .utility) {
            try Task.checkCancellation()
            return try DictationStore(databaseURL: databaseURL)
                .insightsWordsBeforeCodeSwitch(range: range, now: now)
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }
}
