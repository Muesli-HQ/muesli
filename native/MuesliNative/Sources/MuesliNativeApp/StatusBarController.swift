import AppKit
import QuartzCore
import Foundation
import MuesliCore

final class CalendarMenuMeetingPayload: NSObject {
    let event: UnifiedCalendarEvent
    let title: String
    let calendarOccurrence: CalendarOccurrenceReference
    let endDate: Date
    let autoStopSource: MeetingAutoStopSource?

    init(event: UnifiedCalendarEvent) {
        self.event = event
        self.title = event.title
        self.calendarOccurrence = event.resolvedCalendarOccurrence
        self.endDate = event.endDate
        self.autoStopSource = event.meetingURL.flatMap { MeetingAutoStopSource(meetingURL: $0) }
    }
}

/// Stable setting IDs are revalidated by the shared settings executor on selection.
final class CleanupMenuSelection: NSObject {
    let setting: String
    let value: String
    let backend: TranscriptCleanupBackendOption?

    init(setting: String, value: String, backend: TranscriptCleanupBackendOption? = nil) {
        self.setting = setting
        self.value = value
        self.backend = backend
    }
}

@MainActor
final class StatusBarController: NSObject, NSMenuDelegate, NSMenuItemValidation {
    private let controller: MuesliController
    private let runtime: RuntimePaths
    private let statusItem: NSStatusItem
    private let menu: NSMenu
    private var isTrackingMenu = false
    private var needsPresentationUpdate = true
    private var countdownOverride: String?
    private var documentMenuItems: [(item: NSMenuItem, document: CalendarInviteDocument)] = []
    private let documentTitles: CalendarDocumentTitleResolver
    private var requestedDocuments: [CalendarInviteDocument]?
    private var documentTitleTask: Task<Void, Never>?
    private var cleanupMenuRootItem: NSMenuItem?
    private var cleanupModeProbeTask: Task<Void, Never>?
    private let captureDot = NSView(frame: .zero)
    private let updateBadge = NSView(frame: .zero)
    private var updateBadgeLeadingConstraint: NSLayoutConstraint?
    private var captureIndicatorTimer: Timer?

    private var calendarTitleTimer: Timer?
    private var wakeObserver: NSObjectProtocol?
    private var clockObserver: NSObjectProtocol?

    deinit {
        captureIndicatorTimer?.invalidate()
        calendarTitleTimer?.invalidate()
        documentTitleTask?.cancel()
        cleanupModeProbeTask?.cancel()
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        if let clockObserver { NotificationCenter.default.removeObserver(clockObserver) }
    }

    init(controller: MuesliController, runtime: RuntimePaths, menu: NSMenu = NSMenu(),
         documentTitles: CalendarDocumentTitleResolver? = nil) {
        self.documentTitles = documentTitles ?? CalendarDocumentTitleResolver()
        self.controller = controller
        self.runtime = runtime
        self.menu = menu
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
        menu.delegate = self
        build()
        installCaptureIndicator()
        installUpdateBadge()
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        clockObserver = NotificationCenter.default.addObserver(
            forName: NSNotification.Name.NSSystemClockDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func setStatus(_ text: String) {}

    func refresh() {
        if !isTrackingMenu { needsPresentationUpdate = true }
        if !canFetchDocumentTitles {
            documentTitleTask?.cancel()
            requestedDocuments = nil
        }
        updateMenuBarTitle()
        updateUpdateBadge()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === self.menu, !isTrackingMenu || needsPresentationUpdate else { return }
        needsPresentationUpdate = false
        rebuildMenu()
    }

    private var canFetchDocumentTitles: Bool {
        controller.config.showInviteDocuments && controller.config.fetchInviteDocumentTitles
    }

    private func resolveInviteDocumentTitles() {
        guard canFetchDocumentTitles else { return }
        let now = Date()
        var events = CalendarMenuPresentation.ordered(controller.appState.visibleUpcomingCalendarEvents, now: now)
        if let featured = featuredEvent(now: now) { events.insert(featured, at: 0) }
        let documents = events.flatMap(\.documents)
        guard documents != requestedDocuments else { return }
        requestedDocuments = documents
        documentTitleTask?.cancel()
        documentTitleTask = Task { [weak self] in
            guard let self, self.canFetchDocumentTitles, !Task.isCancelled else { return }
            _ = await self.documentTitles.resolve(documents)
            guard !Task.isCancelled, self.canFetchDocumentTitles else { return }
            for (item, document) in self.documentMenuItems {
                item.title = self.documentTitles.title(for: document)
            }
        }
    }

    func calendarEventsDidRefresh() {
        refresh()
        if isTrackingMenu { resolveInviteDocumentTitles() }
    }

    private var currentOccurrenceKey: String? {
        controller.activeCalendarOccurrenceKey ?? controller.joinedCalendarOccurrenceKey
    }

    private func featuredEvent(now: Date) -> UnifiedCalendarEvent? {
        CalendarMenuPresentation.featured(controller.appState.visibleUpcomingCalendarEvents, now: now,
            activeOccurrenceKey: currentOccurrenceKey)
    }

    func menuWillOpen(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        // AppKit tracks the actual item objects down the whole submenu chain.
        // Replacing them while the pointer is moving dismisses the open submenu.
        isTrackingMenu = true
        resolveInviteDocumentTitles()
        resolveActiveCleanupProfileForOpenMenu()
    }

    func menuDidClose(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        requestedDocuments = nil
        documentTitleTask?.cancel()
        cleanupModeProbeTask?.cancel()
        cleanupModeProbeTask = nil
        cleanupMenuRootItem = nil
        isTrackingMenu = false
        needsPresentationUpdate = true
    }

    func setCountdownOverride(_ text: String?) {
        countdownOverride = text
        updateMenuBarTitle()
        updateUpdateBadge()
    }

    private var statusIcon: NSImage? {
        MenuBarIconRenderer.make(choice: controller.config.menuBarIcon)
    }

    func refreshIcon() {
        statusItem.button?.image = statusIcon
        updateMenuBarTitle()
        updateUpdateBadge()
    }

    func updateMenuBarTitle() {
        let detail: String?
        if let countdownOverride {
            detail = countdownOverride
        } else if controller.config.showNextMeetingInMenuBar {
            let now = Date()
            detail = featuredEvent(now: now).map {
                CalendarMenuPresentation.label($0, now: now, style: controller.config.calendarMenuLabelStyle,
                                               activeOccurrenceKey: currentOccurrenceKey)
            }
        } else {
            detail = nil
        }
        statusItem.button?.attributedTitle = MenuBarIconRenderer.statusTitle(
            hotkey: controller.config.dictationHotkey,
            showsHotkey: controller.config.showHotkeyInMenuBar,
            detail: detail,
            badge: AppIdentity.buildBadgeShort
        )
        positionUpdateBadge()
        calendarTitleTimer?.invalidate()
        let deadline = CalendarMenuPresentation.nextRefresh(controller.appState.visibleUpcomingCalendarEvents, now: Date())
        let timer = Timer(fire: deadline, interval: 0, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        RunLoop.main.add(timer, forMode: .common)
        calendarTitleTimer = timer
    }

    private func build() {
        if let button = statusItem.button {
            button.image = statusIcon
            button.imageScaling = .scaleProportionallyDown
            button.toolTip = AppIdentity.displayName
        }
        rebuildMenu()
        updateMenuBarTitle()
        statusItem.menu = menu
    }

    private func installCaptureIndicator() {
        guard let button = statusItem.button else { return }
        captureDot.wantsLayer = true
        captureDot.layer?.backgroundColor = NSColor.systemGreen.cgColor
        captureDot.layer?.cornerRadius = 4
        captureDot.layer?.borderWidth = 1
        captureDot.layer?.borderColor = NSColor.black.withAlphaComponent(0.65).cgColor
        captureDot.translatesAutoresizingMaskIntoConstraints = false
        captureDot.isHidden = true
        button.addSubview(captureDot)
        NSLayoutConstraint.activate([
            captureDot.widthAnchor.constraint(equalToConstant: 8),
            captureDot.heightAnchor.constraint(equalToConstant: 8),
            captureDot.leadingAnchor.constraint(equalTo: button.leadingAnchor, constant: 24),
            captureDot.topAnchor.constraint(equalTo: button.topAnchor, constant: 2)
        ])
        controller.visualMemory.onAmbientCaptureActivity = { [weak self] captured in
            guard let self else { return }
            self.updateCaptureIndicator()
            guard captured, !self.captureDot.isHidden,
                  !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = 0.3
            pulse.toValue = 1
            pulse.duration = 0.7
            self.captureDot.layer?.add(pulse, forKey: "capturePulse")
        }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updateCaptureIndicator() }
        }
        RunLoop.main.add(timer, forMode: .common)
        captureIndicatorTimer = timer
        updateCaptureIndicator()
    }

    private func updateCaptureIndicator() {
        let active = controller.visualMemory.ambientIndicatorActive
        captureDot.isHidden = !active
        if !active { captureDot.layer?.removeAnimation(forKey: "capturePulse") }
    }

    private func installUpdateBadge() {
        guard let button = statusItem.button else { return }
        updateBadge.wantsLayer = true
        updateBadge.layer?.backgroundColor = NSColor.systemGreen.cgColor
        updateBadge.layer?.cornerRadius = 5.5
        updateBadge.layer?.borderWidth = 1
        updateBadge.layer?.borderColor = NSColor.black.withAlphaComponent(0.55).cgColor
        updateBadge.translatesAutoresizingMaskIntoConstraints = false
        updateBadge.isHidden = true

        let arrowView = NSImageView()
        arrowView.translatesAutoresizingMaskIntoConstraints = false
        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 6.5, weight: .heavy)
        if let arrow = NSImage(systemSymbolName: "arrow.up", accessibilityDescription: "Update available")?
            .withSymbolConfiguration(symbolConfig) {
            arrowView.image = arrow
            arrowView.contentTintColor = .white
        }
        updateBadge.addSubview(arrowView)
        button.addSubview(updateBadge)

        let leading = updateBadge.leadingAnchor.constraint(equalTo: button.leadingAnchor, constant: 16)
        updateBadgeLeadingConstraint = leading
        NSLayoutConstraint.activate([
            updateBadge.widthAnchor.constraint(equalToConstant: 11),
            updateBadge.heightAnchor.constraint(equalToConstant: 11),
            leading,
            updateBadge.bottomAnchor.constraint(equalTo: button.bottomAnchor, constant: -1),
            arrowView.centerXAnchor.constraint(equalTo: updateBadge.centerXAnchor),
            arrowView.centerYAnchor.constraint(equalTo: updateBadge.centerYAnchor),
        ])
        positionUpdateBadge()
        updateUpdateBadge()
    }

    private func positionUpdateBadge() {
        guard let button = statusItem.button, let leading = updateBadgeLeadingConstraint else { return }
        let hasTitle = !button.attributedTitle.string.isEmpty
        // Place the green arrow on the bottom-right corner of the 18pt app mark
        // without colliding with either the top-right capture dot or the title/badge.
        if hasTitle {
            leading.constant = 16
        } else {
            let iconRight = button.bounds.width > 0 ? (button.bounds.midX + 9) : 24
            leading.constant = max(14, iconRight - 8)
        }
    }

    var isUpdateBadgeVisibleForTesting: Bool {
        !updateBadge.isHidden
    }

    private func updateUpdateBadge() {
        let visible = SparkleUpdatePresentation.showsStatusBarUpdateBadge(
            for: controller.appState.sparkleUpdateStatus
        )
        updateBadge.isHidden = !visible
        if visible {
            positionUpdateBadge()
        }
    }

    private func rebuildMenu() {
        documentMenuItems.removeAll()
        cleanupMenuRootItem = nil
        menu.removeAllItems()

        if let pendingUpdateItem = pendingUpdateMenuItem() {
            menu.addItem(pendingUpdateItem)
            menu.addItem(.separator())
        }

        // Upcoming calendar events
        let upcomingEvents = controller.appState.visibleUpcomingCalendarEvents
        if !upcomingEvents.isEmpty || featuredEvent(now: Date()) != nil {
            addUpcomingEventsSection(upcomingEvents)
            menu.addItem(.separator())
        }

        menu.addItem(actionItem(title: "Open \(AppIdentity.displayName)", action: #selector(MuesliController.openHistoryWindow as (MuesliController) -> () -> Void)))
        if controller.isMeetingRecording() {
            let pauseTitle = controller.isMeetingRecordingPaused() ? "Resume Meeting Recording" : "Pause Meeting Recording"
            menu.addItem(actionItem(title: pauseTitle, action: #selector(MuesliController.toggleMeetingRecordingPause)))
            if let sessionID = controller.activeMeetingRecordingSessionID {
                let stop = actionItem(title: "Stop Meeting Recording", action: #selector(MuesliController.stopMeetingRecordingFromMenuBar(_:)))
                stop.representedObject = sessionID
                menu.addItem(stop)
            }
            if controller.visualMemory.recordingMeetingID != nil {
                menu.addItem(actionItem(title: controller.visualMemory.pauseState.userPaused ? "Resume Screen Recording" : "Pause Screen Recording", action: #selector(MuesliController.toggleMeetingScreenPause)))
                menu.addItem(actionItem(title: "Stop Screen Recording", action: #selector(MuesliController.stopMeetingScreenRecording)))
            } else {
                let screen = actionItem(title: controller.visualMemory.isPreparing ? "Preparing Screen Recording…" : "Record Screen…", action: #selector(MuesliController.startMeetingScreenRecording))
                screen.isEnabled = !controller.isMeetingRecordingPaused() && !controller.visualMemory.isPreparing && !controller.visualMemory.isFinalizing
                menu.addItem(screen)
            }
            menu.addItem(actionItem(title: "Discard Meeting Recording...", action: #selector(MuesliController.discardMeetingWithConfirmation)))
        } else {
            menu.addItem(actionItem(
                title: "Start Meeting Recording",
                action: #selector(MuesliController.startMeetingRecordingFromMenuBar)
            ))
        }
        menu.addItem(.separator())

        let recentItem = NSMenuItem(title: "Recent Dictations", action: nil, keyEquivalent: "")
        let recentMenu = NSMenu()
        let recentRows = controller.recentDictations()
        if recentRows.isEmpty {
            let empty = NSMenuItem(title: "No dictations yet", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            recentMenu.addItem(empty)
        } else {
            for row in recentRows {
                let item = NSMenuItem(title: controller.truncate(row.rawText, limit: 54), action: #selector(MuesliController.copyRecentDictation(_:)), keyEquivalent: "")
                item.target = controller
                item.representedObject = row.rawText
                recentMenu.addItem(item)
            }
        }
        menu.setSubmenu(recentMenu, for: recentItem)
        menu.addItem(recentItem)

        let dictationModelItem = NSMenuItem(title: "Dictation Model", action: nil, keyEquivalent: "")
        let dictationModelMenu = NSMenu()
        dictationModelMenu.addItem(.sectionHeader(title: "Local"))
        for option in BackendOption.downloaded where option.supportsDictation {
            let isSelected = controller.selectedDictationProvider == .local
                && controller.selectedBackend == option
            let prefix = isSelected ? "✓ " : ""
            let item = NSMenuItem(
                title: "\(prefix)\(option.label)",
                action: #selector(MuesliController.selectLocalDictationModelFromMenu(_:)),
                keyEquivalent: ""
            )
            item.target = controller
            item.representedObject = option.label
            dictationModelMenu.addItem(item)
        }

        let hostedVisibility = controller.hostedDictationModelVisibility
        if hostedVisibility.shows(.openAI) {
            dictationModelMenu.addItem(.separator())
            dictationModelMenu.addItem(.sectionHeader(title: "OpenAI"))
            var openAIModels = OpenAITranscriptionClient.modelPresets
            let configuredOpenAIModel = controller.config.openaiDictationModel
            if !openAIModels.contains(configuredOpenAIModel) {
                openAIModels.append(configuredOpenAIModel)
            }
            for model in openAIModels {
                let isSelected = controller.selectedDictationProvider == .openAI
                    && configuredOpenAIModel == model
                let prefix = isSelected ? "✓ " : ""
                let item = NSMenuItem(
                    title: "\(prefix)\(model)",
                    action: #selector(MuesliController.selectOpenAIDictationModelFromMenu(_:)),
                    keyEquivalent: ""
                )
                item.target = controller
                item.representedObject = model
                dictationModelMenu.addItem(item)
            }
        }

        if hostedVisibility.shows(.gemini) {
            dictationModelMenu.addItem(.separator())
            dictationModelMenu.addItem(.sectionHeader(title: "Gemini"))
            var geminiModels = GeminiTranscriptionClient.modelPresets
            let configuredGeminiModel = GeminiTranscriptionClient.normalizeModel(controller.config.geminiDictationModel)
            if !geminiModels.contains(configuredGeminiModel) {
                geminiModels.append(configuredGeminiModel)
            }
            for model in geminiModels {
                let isSelected = controller.selectedDictationProvider == .gemini
                    && configuredGeminiModel == model
                let prefix = isSelected ? "✓ " : ""
                let item = NSMenuItem(
                    title: "\(prefix)\(model)",
                    action: #selector(MuesliController.selectGeminiDictationModelFromMenu(_:)),
                    keyEquivalent: ""
                )
                item.target = controller
                item.representedObject = model
                dictationModelMenu.addItem(item)
            }
        }

        if hostedVisibility.shows(.openRouter) {
            controller.loadOpenRouterModels(.transcription)
            dictationModelMenu.addItem(.separator())
            dictationModelMenu.addItem(.sectionHeader(title: "OpenRouter"))
            let openRouterModels = OpenRouterModelSelection.presetsIncludingConfiguredModel(
                controller.appState.openRouterTranscriptionModels,
                configuredModel: controller.config.openRouterDictationModel
            )
            if openRouterModels.isEmpty {
                let item = NSMenuItem(title: "Choose a model in Settings…", action: nil, keyEquivalent: "")
                item.isEnabled = false
                dictationModelMenu.addItem(item)
            } else {
                for preset in openRouterModels {
                    let isSelected = controller.selectedDictationProvider == .openRouter
                        && controller.config.openRouterDictationModel == preset.id
                    let prefix = isSelected ? "✓ " : ""
                    let item = NSMenuItem(
                        title: "\(prefix)\(preset.label)",
                        action: #selector(MuesliController.selectOpenRouterDictationModelFromMenu(_:)),
                        keyEquivalent: ""
                    )
                    item.target = controller
                    item.representedObject = preset.id
                    dictationModelMenu.addItem(item)
                }
            }
        }
        menu.setSubmenu(dictationModelMenu, for: dictationModelItem)
        menu.addItem(dictationModelItem)

        let cleanupItem = cleanupModelMenuItem()
        cleanupMenuRootItem = cleanupItem
        menu.addItem(cleanupItem)

        let meetingBackendItem = NSMenuItem(title: "Meetings Backend", action: nil, keyEquivalent: "")
        let meetingBackendMenu = NSMenu()
        for option in MeetingSummaryBackendOption.selectable(
            config: controller.config,
            selected: controller.selectedMeetingSummaryBackend
        ) {
            let prefix = controller.selectedMeetingSummaryBackend == option ? "✓ " : ""
            let item = NSMenuItem(
                title: "\(prefix)\(option.label)",
                action: #selector(MuesliController.selectMeetingSummaryBackendFromMenu(_:)),
                keyEquivalent: ""
            )
            item.target = controller
            item.representedObject = option.label
            meetingBackendMenu.addItem(item)
        }
        menu.setSubmenu(meetingBackendMenu, for: meetingBackendItem)
        menu.addItem(meetingBackendItem)

        menu.addItem(.separator())
        menu.addItem(timeTurnerMenuItem())
        if controller.config.enableFeedbackCapture {
            let active = controller.feedbackCaptureOwnsMicrophone
            let vidshot = actionItem(title: active ? "Finish Vidshot" : "Start Vidshot",
                action: active ? #selector(MuesliController.finishFeedbackCapture) : #selector(MuesliController.toggleFeedbackCapture))
            vidshot.image = VidshotIcon.image()
            menu.addItem(vidshot)
        }
        menu.addItem(actionItem(title: "Settings…", action: #selector(MuesliController.openSettingsTab)))
        menu.addItem(actionItem(title: "What's New in muesli", action: #selector(MuesliController.showWhatsNew)))
        menu.addItem(checkForUpdatesItem())
        menu.addItem(.separator())
        menu.addItem(actionItem(title: "Quit", action: #selector(MuesliController.quitApp)))
    }

    private func cleanupMenuPresentation(
        bundleID: String?,
        url: String?
    ) -> DictationModeCleanupMenuPresentation {
        let config = controller.config
        let resolvedMode = DictationModeResolver.resolve(
            bundleID: bundleID,
            url: url,
            modes: config.dictationModes,
            legacyRules: config.dictationAppFormattingRules
        )
        let isBuiltInASR = controller.selectedDictationProvider == .local && controller.selectedBackend.isMuesliProASR
        return DictationModeCleanupMenuPresentation.resolve(
            globalEnabled: config.enablePostProcessor,
            isBuiltInASR: isBuiltInASR,
            resolvedMode: resolvedMode,
            modes: config.dictationModes
        )
    }

    private func resolveActiveCleanupProfileForOpenMenu() {
        cleanupModeProbeTask?.cancel()
        cleanupModeProbeTask = nil
        let frontApp = NSWorkspace.shared.frontmostApplication
        let bundleID = frontApp?.bundleIdentifier
        let presentation = cleanupMenuPresentation(bundleID: bundleID, url: nil)
        cleanupMenuRootItem?.title = presentation.title

        let hasWebsiteProfiles = controller.config.dictationModes.contains {
            $0.isEnabled && !$0.websites.isEmpty
        }
        guard hasWebsiteProfiles, let frontApp else { return }
        let cachedBrowser = BrowserURLDetector.cachedIsBrowser(bundleID: bundleID)
        if cachedBrowser == false { return }
        let bundleURL = frontApp.bundleURL
        let pid = frontApp.processIdentifier
        cleanupModeProbeTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard cachedBrowser == true || BrowserURLDetector.isBrowser(bundleID: bundleID, bundleURL: bundleURL) else {
                await MainActor.run { [weak self] in
                    guard let self, !Task.isCancelled else { return }
                    self.cleanupModeProbeTask = nil
                }
                return
            }
            let url = BrowserURLDetector.activeURL(forProcessID: pid)
            await MainActor.run { [weak self] in
                guard let self, !Task.isCancelled, self.isTrackingMenu else { return }
                let updated = self.cleanupMenuPresentation(bundleID: bundleID, url: url)
                self.cleanupMenuRootItem?.title = updated.title
                self.cleanupModeProbeTask = nil
            }
        }
    }

    private func cleanupModelMenuItem() -> NSMenuItem {
        let config = controller.config
        let isBuiltInASR = controller.selectedDictationProvider == .local && controller.selectedBackend.isMuesliProASR
        let frontmostBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let presentation = cleanupMenuPresentation(bundleID: frontmostBundleID, url: nil)
        let root = NSMenuItem(title: presentation.title, action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        submenu.autoenablesItems = false

        if isBuiltInASR {
            submenu.addItem(actionItem(title: "Cleanup Settings…", action: #selector(MuesliController.openSettingsTab)))
            root.submenu = submenu
            return root
        }

        func item(_ title: String, selection: CleanupMenuSelection, selected: Bool = false, reason: String? = nil) -> NSMenuItem {
            let result = NSMenuItem(title: title, action: #selector(MuesliController.selectCleanupModelFromMenu(_:)), keyEquivalent: "")
            result.target = controller
            result.representedObject = selection
            result.state = selected ? .on : .off
            result.isEnabled = reason == nil
            result.toolTip = reason
            return result
        }
        let toggle = item(config.enablePostProcessor ? "Turn Off Cleanup" : "Turn On Cleanup",
            selection: .init(setting: "transcript_cleanup", value: config.enablePostProcessor ? "off" : "on"))
        toggle.target = self
        toggle.action = #selector(toggleCleanupFromMenu(_:))
        submenu.addItem(toggle)
        if let activeProfilesHeader = presentation.activeProfilesHeader {
            let note = NSMenuItem(title: activeProfilesHeader, action: nil, keyEquivalent: "")
            note.isEnabled = false
            submenu.addItem(note)
        }
        submenu.addItem(.separator())
        guard presentation.showsModelPicker else {
            submenu.addItem(actionItem(title: "Cleanup Settings…", action: #selector(MuesliController.openSettingsTab)))
            root.submenu = submenu
            return root
        }
        let definitions = controller.cleanupModelDefinitions()
        let selectedBackend = TranscriptCleanupBackendOption.resolved(config.postProcessorBackend)
        let downloadedLocalIDs = PostProcessorOption.downloadedIDs.union(
            Gemma4LiteRTModel.allCases.filter { Gemma4LiteRTModelStore.isAvailableLocally(model: $0) }.map(\.repoID)
        )
        if let local = definitions.first(where: { $0.id == "cleanup_on_device_model" }) {
            let choices = local.choices.filter { downloadedLocalIDs.contains($0.id) }
            if !choices.isEmpty { submenu.addItem(.sectionHeader(title: "Local Models")) }
            for choice in choices {
                submenu.addItem(item(choice.label,
                    selection: .init(setting: local.id, value: choice.id),
                    selected: selectedBackend.isOnDevice && local.read(config) == choice.id,
                    reason: local.availability(choice.id, source: .manualUI)))
            }
            if !choices.isEmpty { submenu.addItem(.separator()) }
        }
        submenu.addItem(.sectionHeader(title: "Hosted & Server Models"))
        for backend in TranscriptCleanupBackendOption.all where !backend.isOnDevice {
            let provider = NSMenuItem(title: backend.label, action: nil, keyEquivalent: "")
            let models = NSMenu()
            models.autoenablesItems = false
            let settingID = "cleanup_\(backend.backend)_model"
            let definition = definitions.first { $0.id == settingID }
            let configured = TranscriptCleanupClient.configuredModel(for: backend, config: config)
            let current = definition?.read(config) ?? configured
            var choices = definition?.choices ?? []
            // Custom/server model IDs remain editable in Settings. Here, selecting
            // their saved value only switches the source, without creating a new value.
            if !current.isEmpty && !choices.contains(where: { $0.id == current }) {
                choices.append(.init(id: current, label: current))
            }
            for choice in choices {
                let isPreset = definition?.choices.contains(where: { $0.id == choice.id }) == true
                let ready = TranscriptCleanupClient.hasRequiredSettings(for: backend, config: config,
                    isChatGPTAuthenticated: controller.appState.isChatGPTAuthenticated, modelOverride: choice.id)
                models.addItem(item(choice.label,
                    selection: .init(setting: isPreset ? settingID : "cleanup_source", value: isPreset ? choice.id : backend.backend, backend: backend),
                    selected: selectedBackend == backend && current == choice.id,
                    reason: ready ? definition?.availability(choice.id, source: .manualUI) : "Configure \(backend.label) in Settings first."))
            }
            if choices.isEmpty {
                let empty = NSMenuItem(title: "Choose a model in Settings…", action: nil, keyEquivalent: "")
                empty.isEnabled = false
                models.addItem(empty)
            }
            models.addItem(.separator())
            models.addItem(actionItem(title: "Configure in Settings…", action: #selector(MuesliController.openSettingsTab)))
            provider.state = selectedBackend == backend ? .on : .off
            provider.submenu = models
            submenu.addItem(provider)
        }
        submenu.addItem(.separator())
        submenu.addItem(actionItem(title: "Cleanup Settings…", action: #selector(MuesliController.openSettingsTab)))
        root.submenu = submenu
        return root
    }

    @objc private func toggleCleanupFromMenu(_ sender: NSMenuItem) {
        guard let selection = sender.representedObject as? CleanupMenuSelection else { return }
        Task { @MainActor in
            let didApply = await controller.applySettingFromUI(
                selection.setting,
                value: selection.value,
                errorTitle: "Cleanup could not be changed"
            )
            // AppKit dismisses action menus. After enabling succeeds, open the
            // model picker directly so choosing a model needs no second trip.
            guard didApply, selection.value == "on", controller.config.enablePostProcessor,
                  let button = statusItem.button,
                  let picker = cleanupModelMenuItem().submenu else { return }
            picker.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.minY), in: button)
        }
    }

    private func addUpcomingEventsSection(_ events: [UnifiedCalendarEvent]) {
        let now = Date()
        let calendar = Calendar.current
        let timeFormatter = DateFormatter()
        timeFormatter.dateFormat = "HH:mm"

        let featured = featuredEvent(now: now) ?? CalendarMenuPresentation.ordered(events, now: now).first
        if let featured {
            let isCurrent = featured.startDate <= now || featured.resolvedCalendarOccurrence.identityKey == currentOccurrenceKey
            addCalendarHeader(isCurrent ? "Current meeting" : "Next meeting")
            let timing = CalendarMenuPresentation.time(featured, now: now, activeOccurrenceKey: currentOccurrenceKey)
            addCalendarRow(featured, title: controller.truncate(featured.title, limit: 60), detail: " · \(timing)")
        }
        let laterEvents = CalendarMenuPresentation.ordered(events, now: now).filter {
            $0.resolvedCalendarOccurrence.identityKey != featured?.resolvedCalendarOccurrence.identityKey
        }

        let groupedEvents = Dictionary(grouping: laterEvents) { event in
            calendar.startOfDay(for: event.startDate)
        }
        for day in groupedEvents.keys.sorted() {
            let dayEvents = (groupedEvents[day] ?? []).sorted { $0.startDate < $1.startDate }
            addUpcomingEventGroup(
                title: upcomingMenuHeader(for: day, calendar: calendar),
                events: dayEvents,
                timeFormatter: timeFormatter,
                limit: 5
            )
        }
    }

    private func addUpcomingEventGroup(
        title: String,
        events: [UnifiedCalendarEvent],
        timeFormatter: DateFormatter,
        limit: Int? = nil
    ) {
        addCalendarHeader(title)
        let displayedEvents = limit.map { Array(events.prefix($0)) } ?? events
        for event in displayedEvents {
            let timeStr = "\(timeFormatter.string(from: event.startDate)) – \(timeFormatter.string(from: event.endDate))"
            addCalendarRow(event, title: event.title, detail: "\n\(timeStr)")
        }
    }

    private func addCalendarHeader(_ title: String) {
        let header = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        header.isEnabled = false
        let headerAttrs: [NSAttributedString.Key: Any] = [
            .font: AppFonts.medium(11),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]
        header.attributedTitle = NSAttributedString(string: title, attributes: headerAttrs)
        menu.addItem(header)
    }

    private func addCalendarRow(_ event: UnifiedCalendarEvent, title: String, detail: String) {
        let item = NSMenuItem(title: title + detail, action: nil, keyEquivalent: "")
        item.submenu = meetingActions(event)
        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: AppFonts.medium(13),
            .foregroundColor: NSColor.labelColor,
        ]
        let timeAttrs: [NSAttributedString.Key: Any] = [
            .font: AppFonts.regular(11),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]
        let attributed = NSMutableAttributedString(string: title, attributes: titleAttrs)
        attributed.append(NSAttributedString(string: detail, attributes: timeAttrs))
        item.attributedTitle = attributed
        menu.addItem(item)
    }

    func meetingActions(_ event: UnifiedCalendarEvent) -> NSMenu {
        let actions = NSMenu()
        actions.font = AppFonts.medium(13)
        let payload = CalendarMenuMeetingPayload(event: event)
        let joined = payload.calendarOccurrence.identityKey == controller.joinedCalendarOccurrenceKey
        let canStartRecording = !controller.isMeetingRecording() && !controller.appState.isMeetingStarting
        if let url = event.meetingURL, CalendarMonitor.isMeetingURL(url) {
            let join = actionItem(title: joined ? "Reopen Meeting Link" : "Join",
                                  action: #selector(MuesliController.joinCalendarMeetingFromMenuItem(_:)))
            join.representedObject = payload
            actions.addItem(join)
            if !joined && canStartRecording {
                let record = actionItem(title: "Join & Record", action: #selector(joinAndRecordCalendarMeeting(_:)))
                record.target = self
                record.representedObject = payload
                actions.addItem(record)
            }
        }
        if canStartRecording {
            let record = actionItem(title: joined ? "Start Recording" : "Record Only", action: #selector(recordCalendarMeeting(_:)))
            record.target = self
            record.representedObject = payload
            actions.addItem(record)
        }
        if controller.config.showInviteDocuments {
            for document in event.documents {
                let title = canFetchDocumentTitles ? documentTitles.title(for: document) : document.title
                let item = NSMenuItem(title: title, action: #selector(openInviteDocument(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = document.url
                documentMenuItems.append((item, document))
                item.toolTip = document.url.absoluteString
                item.image = NSImage(systemSymbolName: document.symbol, accessibilityDescription: "Document")
                actions.addItem(item)
            }
        }
        let hide = actionItem(title: "Hide from muesli", action: #selector(MuesliController.hideCalendarEventFromMenuItem(_:)))
        hide.representedObject = payload
        hide.toolTip = "Hide this occurrence from Coming Up and reminders. The calendar event is not deleted."
        actions.addItem(hide)
        return actions
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(recordCalendarMeeting(_:)) || menuItem.action == #selector(joinAndRecordCalendarMeeting(_:)) {
            return !controller.isMeetingRecording() && !controller.appState.isMeetingStarting
        }
        return true
    }

    @objc private func recordCalendarMeeting(_ sender: NSMenuItem) {
        controller.startMeetingFromCalendarMenuItem(sender)
    }

    @objc private func joinAndRecordCalendarMeeting(_ sender: NSMenuItem) {
        controller.joinAndRecordCalendarMeetingFromMenuItem(sender)
    }

    @objc private func openInviteDocument(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL,
              let safe = CalendarInviteDocument.safeURL(url.absoluteString),
              !CalendarMonitor.isMeetingURL(safe) else { return }
        NSWorkspace.shared.open(safe)
    }

    private func upcomingMenuHeader(for day: Date, calendar: Calendar) -> String {
        if calendar.isDateInToday(day) {
            return "Today"
        }
        if calendar.isDateInTomorrow(day) {
            return "Tomorrow"
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "EEE, MMM d"
        return formatter.string(from: day)
    }

    private func timeTurnerMenuItem() -> NSMenuItem {
        let parent = NSMenuItem(title: "Time Turner", action: nil, keyEquivalent: "")
        parent.image = TimeTurnerIcon.image()
        let submenu = NSMenu(title: "Time Turner")
        @discardableResult func add(_ title: String, _ action: Selector, to destination: NSMenu? = nil) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            (destination ?? submenu).addItem(item)
            return item
        }
        if controller.config.timeTurnerEnabled {
            let captureTitle = controller.visualMemory.ambientPaused ? "Resume Capture" : "Pause Capture"
            let displays = TimeTurnerDisplayIdentity.connected.filter { controller.visualMemory.allowsDisplayPause(uuid: $0.uuid) }
            if displays.isEmpty {
                add(captureTitle, #selector(toggleTimeTurnerPause))
            } else {
                let captureMenu = NSMenu(title: captureTitle)
                let captureItem = NSMenuItem(title: captureTitle, action: nil, keyEquivalent: "")
                captureItem.submenu = captureMenu
                submenu.addItem(captureItem)
                add(controller.visualMemory.ambientPaused ? "Resume Capture Globally" : "Pause Capture Globally",
                    #selector(toggleTimeTurnerPause), to: captureMenu)
                captureMenu.addItem(.separator())
                for display in displays {
                    let paused = controller.visualMemory.pausedDisplays.contains(display.uuid)
                    let item = add("\(paused ? "Resume" : "Pause") \(display.name)", #selector(toggleTimeTurnerDisplay(_:)), to: captureMenu)
                    item.representedObject = display.uuid
                    item.toolTip = controller.visualMemory.displayStatuses[display.uuid]
                }
            }
            add("Turn Off Time Turner", #selector(disableTimeTurner))
            if let app = NSWorkspace.shared.frontmostApplication,
               let bundle = app.bundleIdentifier, bundle != Bundle.main.bundleIdentifier {
                let excluded = controller.config.timeTurnerExcludedApps.split(separator: ",").contains { $0.trimmingCharacters(in: .whitespacesAndNewlines) == bundle }
                if !excluded {
                    let item = add("Exclude “\(app.localizedName ?? bundle)”", #selector(excludeTimeTurnerApp(_:)))
                    item.representedObject = bundle
                }
            }
        } else {
            add("Enable Time Turner…", #selector(setupTimeTurner))
        }
        submenu.addItem(.separator())
        add("Time Turner Settings…", #selector(openTimeTurnerSettings))
        parent.submenu = submenu
        return parent
    }

    @objc private func toggleTimeTurnerPause() { controller.visualMemory.toggleAmbientPause(); refresh() }
    @objc private func toggleTimeTurnerDisplay(_ sender: NSMenuItem) {
        guard let uuid = sender.representedObject as? String else { return }
        controller.visualMemory.toggleDisplayPause(uuid: uuid)
        refresh()
    }
    @objc private func disableTimeTurner() { controller.setSettingFromUI("time_turner_enabled", value: "off") }
    @objc private func setupTimeTurner() {
        controller.appState.requestsTimeTurnerSetup = true
        openTimeTurnerSettings()
    }
    @objc private func openTimeTurnerSettings() {
        controller.appState.selectedSettingsPane = .experimental
        controller.openSettingsTab()
    }
    @objc private func excludeTimeTurnerApp(_ sender: NSMenuItem) {
        guard let bundle = sender.representedObject as? String else { return }
        controller.updateConfig { config in
            var bundles = Set(config.timeTurnerExcludedApps.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
            bundles.insert(bundle)
            config.timeTurnerExcludedApps = bundles.sorted().joined(separator: ",")
        }
    }

    private func actionItem(title: String, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = controller
        return item
    }

    private func pendingUpdateMenuItem() -> NSMenuItem? {
        guard let presentation = SparkleUpdatePresentation.pendingMenuItem(
            for: controller.appState.sparkleUpdateStatus
        ) else {
            return nil
        }
        let canInvoke = presentation.isEnabled && (
            controller.updater != nil
                || controller.sparkleUpdateDelegate?.hasPendingAction == true
        )
        let item = NSMenuItem(
            title: presentation.title,
            action: canInvoke ? #selector(MuesliController.performUpdateAction) : nil,
            keyEquivalent: ""
        )
        item.target = canInvoke ? controller : nil
        item.isEnabled = canInvoke
        if let symbol = NSImage(
            systemSymbolName: presentation.symbolName,
            accessibilityDescription: presentation.title
        ) {
            if canInvoke {
                let palette = NSImage.SymbolConfiguration(paletteColors: [.white, .systemGreen])
                let configured = symbol.withSymbolConfiguration(palette) ?? symbol
                configured.isTemplate = false
                item.image = configured
            } else {
                symbol.isTemplate = true
                item.image = symbol
            }
        }
        return item
    }

    private func checkForUpdatesItem() -> NSMenuItem {
        let item = NSMenuItem(
            title: "Check for Updates…",
            action: #selector(MuesliController.checkForUpdates),
            keyEquivalent: ""
        )
        item.target = controller
        item.isEnabled = controller.updater != nil
            || controller.sparkleUpdateDelegate?.hasPendingAction == true
        return item
    }
}
