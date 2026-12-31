import AppKit
import CloudKit
import Foundation
import Sparkle
import TelemetryDeck
import MuesliCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private var controller: MuesliController?
    private var terminationTask: Task<Void, Never>?
    private(set) var updater: SPUUpdater?
    private let sparkleUpdateDelegate = SparkleUpdateDelegate()
    private var appMenuPendingUpdateItem: NSMenuItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        installStandardEditMenu()

        MuesliTelemetry.initialize()
        // Always drain a pending marker. TelemetryDeck's global privacy gate
        // suppresses the signal when analytics are disabled.
        DiarizerPreloadDiagnostics().reportInterruptedAttemptIfNeeded()

        do {
            let runtime = try RuntimePaths.resolve()
            AppFonts.registerIfNeeded(runtime: runtime)
            // Bundled .app builds already declare their icon in Info.plist; overwriting
            // applicationIconImage at runtime sends a raw NSImage to the Dock and drops
            // macOS 26's Liquid Glass icon rendering. Keep the override only for
            // unbundled dev launches (e.g. `swift run`) or bundles without an icon key.
            if Self.shouldOverrideApplicationIconImage(),
               let appIcon = runtime.appIcon,
               let image = NSImage(contentsOf: appIcon) {
                NSApplication.shared.applicationIconImage = image
            }
            let controller = MuesliController(runtime: runtime)
            controller.applyAppThemeAppearance()
            sparkleUpdateDelegate.appState = controller.appState
            sparkleUpdateDelegate.onStatusChanged = { [weak self, weak controller] in
                controller?.refreshStatusBar()
                self?.refreshAppMenuPendingUpdateItem()
            }
            sparkleUpdateDelegate.onOpenAbout = { [weak controller] in
                controller?.openAboutTab()
            }
            controller.sparkleUpdateDelegate = sparkleUpdateDelegate
            if Self.hasConfiguredSparkleFeed {
                let updater = SPUUpdater(
                    hostBundle: Bundle.main,
                    applicationBundle: Bundle.main,
                    userDriver: sparkleUpdateDelegate,
                    delegate: sparkleUpdateDelegate
                )
                do {
                    try updater.start()
                    controller.updater = updater
                    controller.appState.automaticallyDownloadsUpdates = updater.automaticallyDownloadsUpdates
                    self.updater = updater
                    refreshAppMenuPendingUpdateItem()
                } catch {
                    fputs("[muesli-native] Sparkle updater failed to start: \(error)\n", stderr)
                }
            }
            self.controller = controller
            controller.start()
            if controller.appState.config.hasCompletedOnboarding,
               let destination = PermissionRestartResumeStore.shared.consume(
                   fallbackToPermissions: ProcessInfo.processInfo.arguments.contains(ApplicationRelaunch.permissionsArgument)
               ) {
                controller.restorePermissionRestartDestination(destination)
            }
            NSApplication.shared.registerForRemoteNotifications()
        } catch {
            let alert = NSAlert()
            alert.messageText = "\(AppIdentity.displayName) failed to start"
            alert.informativeText = error.localizedDescription
            alert.runModal()
            ApplicationTermination.request()
        }
    }

    func application(
        _ application: NSApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        fputs("[muesli-native] registered for remote notifications\n", stderr)
    }

    func application(
        _ application: NSApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        fputs("[muesli-native] failed to register for remote notifications: \(error)\n", stderr)
    }

    func application(_ application: NSApplication, didReceiveRemoteNotification userInfo: [String: Any]) {
        controller?.handleICloudRemoteNotification(userInfo: userInfo)
    }

    /// Best-effort cleanup budget, not a measured duration or the deadlock fix.
    /// The run-loop handoff in ApplicationTermination lets this deadline run.
    private static let shutdownDeadline: TimeInterval = 8

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if terminationTask != nil {
            return .terminateLater
        }
        if let controller {
            if controller.isRelaunchRequested {
                guard controller.prepareRequestedRelaunch() else { return .terminateCancel }
            } else if !controller.shouldTerminateApplication() {
                sparkleUpdateDelegate.noteTerminationCancelled()
                return .terminateCancel
            }
        }
        guard let controller else { return .terminateNow }

        terminationTask = Task { @MainActor [weak self] in
            let finished = await ShutdownDeadline.run(seconds: Self.shutdownDeadline) {
                await controller.shutdown()
            }
            if !finished {
                fputs("[muesli-native] shutdown still waiting on step=\(controller.shutdownStep) after \(Self.shutdownDeadline) s; quitting anyway\n", stderr)
            }
            self?.terminationTask = nil
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        Self.handleReopen(
            hasVisibleWindows: flag,
            isMeetingRecording: controller?.appState.isMeetingRecording == true,
            openActiveNotes: { self.controller?.openActiveMeetingNotes() ?? false },
            openHistory: { self.controller?.openHistoryWindow() }
        )
    }

    static func handleReopen(
        hasVisibleWindows: Bool,
        isMeetingRecording: Bool,
        openActiveNotes: () -> Bool,
        openHistory: () -> Void
    ) -> Bool {
        // Preserve the user's current tab when AppKit can bring a window forward.
        guard !hasVisibleWindows else { return true }
        // This menu-bar app manages history manually; AppKit has no untitled
        // document to create when every window is closed.
        guard isMeetingRecording else {
            openHistory()
            return false
        }
        // During native shutdown the recording flag can outlive the active ID.
        if !openActiveNotes() { openHistory() }
        return false // The meeting reopen has been handled here.
    }

    static func shouldOverrideApplicationIconImage(
        bundleURL: URL = Bundle.main.bundleURL,
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary
    ) -> Bool {
        guard bundleURL.pathExtension.caseInsensitiveCompare("app") == .orderedSame else {
            return true
        }
        let iconFile = (infoDictionary?["CFBundleIconFile"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let iconName = (infoDictionary?["CFBundleIconName"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return iconFile.isEmpty && iconName.isEmpty
    }

    private static var hasConfiguredSparkleFeed: Bool {
        guard let feedURL = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String else {
            return false
        }
        return !feedURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @objc func openPreferences(_ sender: Any?) {
        controller?.openSettingsTab()
    }

    @objc func focusSearch(_ sender: Any?) {
        controller?.focusSearchField()
    }

    @objc func showWhatsNew(_ sender: Any?) {
        controller?.showWhatsNew()
    }

    @objc func performUpdateAction(_ sender: Any?) {
        controller?.performUpdateAction()
    }

    @objc func checkForUpdates(_ sender: Any?) {
        controller?.checkForUpdates()
    }

    func refreshAppMenuPendingUpdateItem(
        status: SparkleUpdateStatus? = nil,
        updaterAvailable: Bool? = nil
    ) {
        guard let menuItem = appMenuPendingUpdateItem else { return }
        let effectiveStatus = status ?? controller?.appState.sparkleUpdateStatus ?? .idle
        let hasUpdater = updaterAvailable ?? (updater != nil || sparkleUpdateDelegate.hasPendingAction)
        guard hasUpdater,
              let presentation = SparkleUpdatePresentation.pendingMenuItem(for: effectiveStatus) else {
            menuItem.isHidden = true
            menuItem.isEnabled = false
            return
        }
        // Update visibility directly on status transitions because AppKit skips
        // hidden items during automatic `validateMenuItem(_:)` passes.
        menuItem.isHidden = false
        menuItem.title = presentation.title
        menuItem.isEnabled = presentation.isEnabled
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(AppDelegate.stopMeeting(_:))
            || menuItem.action == #selector(AppDelegate.discardMeeting(_:)) {
            return Self.meetingCommandsEnabled(isMeetingRecording: controller?.appState.isMeetingRecording == true)
        }
        if menuItem.action == #selector(AppDelegate.performUpdateAction(_:)) {
            refreshAppMenuPendingUpdateItem()
            return !menuItem.isHidden && menuItem.isEnabled
        }
        if menuItem.action == #selector(AppDelegate.checkForUpdates(_:)) {
            return updater != nil || sparkleUpdateDelegate.hasPendingAction
        }
        return true
    }

    @objc func showDictations(_ sender: Any?) {
        controller?.openHistoryWindow(tab: .dictations)
    }

    @objc func showMeetings(_ sender: Any?) {
        controller?.openHistoryWindow(tab: .meetings)
    }

    static func meetingCommandsEnabled(isMeetingRecording: Bool) -> Bool {
        // Command-period belongs to modal cancellation while an alert is open.
        isMeetingRecording && NSApp.modalWindow == nil
            && !NSApp.windows.contains { $0.attachedSheet != nil }
    }

    @objc func stopMeeting(_ sender: Any?) {
        guard Self.meetingCommandsEnabled(isMeetingRecording: controller?.appState.isMeetingRecording == true) else { return }
        controller?.stopMeetingRecording()
    }

    @objc func discardMeeting(_ sender: Any?) {
        guard Self.meetingCommandsEnabled(isMeetingRecording: controller?.appState.isMeetingRecording == true) else { return }
        controller?.discardMeetingWithConfirmation()
    }

    private func installStandardEditMenu() {
        let menus = standardMenus()
        NSApp.windowsMenu = menus.windowMenu
        NSApp.mainMenu = menus.mainMenu
    }

    func standardMenus() -> (mainMenu: NSMenu, windowMenu: NSMenu) {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        let settingsItem = NSMenuItem(
            title: "Settings…",
            action: #selector(AppDelegate.openPreferences(_:)),
            keyEquivalent: ","
        )
        settingsItem.target = self
        appMenu.addItem(settingsItem)
        let whatsNewItem = NSMenuItem(
            title: "What's New in muesli",
            action: #selector(AppDelegate.showWhatsNew(_:)),
            keyEquivalent: ""
        )
        whatsNewItem.target = self
        appMenu.addItem(whatsNewItem)
        let pendingUpdateItem = NSMenuItem(
            title: "Update Available…",
            action: #selector(AppDelegate.performUpdateAction(_:)),
            keyEquivalent: ""
        )
        pendingUpdateItem.target = self
        pendingUpdateItem.isHidden = true
        appMenuPendingUpdateItem = pendingUpdateItem
        appMenu.addItem(pendingUpdateItem)
        let updatesItem = NSMenuItem(
            title: "Check for Updates…",
            action: #selector(AppDelegate.checkForUpdates(_:)),
            keyEquivalent: ""
        )
        updatesItem.target = self
        appMenu.addItem(updatesItem)
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: "Hide \(AppIdentity.displayName)",
            action: #selector(NSApplication.hide(_:)),
            keyEquivalent: "h"
        )
        let hideOthersItem = NSMenuItem(
            title: "Hide Others",
            action: #selector(NSApplication.hideOtherApplications(_:)),
            keyEquivalent: "h"
        )
        hideOthersItem.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(hideOthersItem)
        appMenu.addItem(
            withTitle: "Show All",
            action: #selector(NSApplication.unhideAllApplications(_:)),
            keyEquivalent: ""
        )
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: "Quit \(AppIdentity.displayName)",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")

        let redo = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redo)

        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Delete", action: #selector(NSText.delete(_:)), keyEquivalent: "")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenu.addItem(.separator())
        let findItem = NSMenuItem(
            title: "Find",
            action: #selector(AppDelegate.focusSearch(_:)),
            keyEquivalent: "f"
        )
        findItem.target = self
        editMenu.addItem(findItem)

        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        let viewMenuItem = NSMenuItem(title: "View", action: nil, keyEquivalent: "")
        let viewMenu = NSMenu(title: "View")
        let dictationsItem = NSMenuItem(
            title: "Dictations",
            action: #selector(AppDelegate.showDictations(_:)),
            keyEquivalent: "1"
        )
        dictationsItem.target = self
        viewMenu.addItem(dictationsItem)
        let meetingsItem = NSMenuItem(
            title: "Meetings",
            action: #selector(AppDelegate.showMeetings(_:)),
            keyEquivalent: "2"
        )
        meetingsItem.target = self
        viewMenu.addItem(meetingsItem)
        viewMenuItem.submenu = viewMenu
        mainMenu.addItem(viewMenuItem)

        let meetingMenuItem = NSMenuItem(title: "Meeting", action: nil, keyEquivalent: "")
        let meetingMenu = NSMenu(title: "Meeting")
        let stopMeetingItem = NSMenuItem(
            title: "Stop Recording",
            action: #selector(AppDelegate.stopMeeting(_:)),
            keyEquivalent: "."
        )
        stopMeetingItem.keyEquivalentModifierMask = [.command]
        stopMeetingItem.target = self
        meetingMenu.addItem(stopMeetingItem)
        let discardMeetingItem = NSMenuItem(
            title: "Discard Recording…",
            action: #selector(AppDelegate.discardMeeting(_:)),
            keyEquivalent: ""
        )
        discardMeetingItem.target = self
        meetingMenu.addItem(discardMeetingItem)
        meetingMenuItem.submenu = meetingMenu
        mainMenu.addItem(meetingMenuItem)

        let windowMenuItem = NSMenuItem(title: "Window", action: nil, keyEquivalent: "")
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(
            withTitle: "Minimize",
            action: #selector(NSWindow.performMiniaturize(_:)),
            keyEquivalent: "m"
        )
        windowMenu.addItem(
            withTitle: "Zoom",
            action: #selector(NSWindow.performZoom(_:)),
            keyEquivalent: ""
        )
        windowMenu.addItem(.separator())
        windowMenu.addItem(
            withTitle: "Close Window",
            action: #selector(NSWindow.performClose(_:)),
            keyEquivalent: "w"
        )
        windowMenu.addItem(.separator())
        windowMenu.addItem(
            withTitle: "Bring All to Front",
            action: #selector(NSApplication.arrangeInFront(_:)),
            keyEquivalent: ""
        )
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)
        return (mainMenu, windowMenu)
    }
}

/// Native, non-modal Sparkle user driver and updater delegate.
///
/// Using `SPUUserDriver` directly (instead of `SPUStandardUserDriver`) ensures
/// Sparkle never calls `NSAlert.runModal()` or spawns off-Space windows that
/// can deadlock the main thread behind the dashboard. All update states render
/// inside Muesli's own status bar, sidebar, and About page.
@MainActor
final class SparkleUpdateDelegate: NSObject, SPUUpdaterDelegate, SPUUserDriver {
    // The installed build selects the feed. Do not persist a feed override in
    // the shared defaults domain: it could leak alpha routing into a stable build.
    func feedURLString(for updater: SPUUpdater) -> String? {
        updater.hostBundle.object(forInfoDictionaryKey: "SUFeedURL") as? String
    }

    weak var appState: AppState?
    var onStatusChanged: (() -> Void)?
    var onOpenAbout: (() -> Void)?

    private var updateCycleGeneration = 0
    private var lastFoundVersion: String?
    private var isUserInitiatedCheck = false
    private var installOnNextUpdateFound = false
    private var expectedDownloadBytes: UInt64 = 0
    private var downloadedBytes: UInt64 = 0
    private var lastReportedDownloadPercent: Int = -1

    private var pendingCheckCancellation: (() -> Void)?
    private var pendingDownloadCancellation: (() -> Void)?
    private var pendingReadyToInstallReply: (version: String, reply: (SPUUserUpdateChoice) -> Void)?
    private var pendingRetryTermination: (version: String, handler: () -> Void)?
    private var pendingImmediateInstall: (version: String, handler: () -> Void)?

    var hasPendingImmediateInstall: Bool {
        pendingImmediateInstall != nil
    }

    var hasPendingRestartAction: Bool {
        pendingImmediateInstall != nil
            || pendingReadyToInstallReply != nil
            || pendingRetryTermination != nil
    }

    var hasPendingAction: Bool {
        hasPendingRestartAction
    }

    var pendingActionVersion: String? {
        pendingImmediateInstall?.version
            ?? pendingRetryTermination?.version
            ?? pendingReadyToInstallReply?.version
            ?? lastFoundVersion
    }

    var pendingImmediateInstallVersion: String? {
        pendingImmediateInstall?.version
    }

    func requestInstallOnNextUpdateFound() {
        installOnNextUpdateFound = true
    }

    func clearPendingInstallRequest() {
        installOnNextUpdateFound = false
    }

    @discardableResult
    func invokePendingImmediateInstall() -> Bool {
        if let handler = pendingImmediateInstall?.handler {
            // Keep pendingImmediateInstall intact: Sparkle 2.3+ allows invoking the
            // handler again if applicationShouldTerminate cancels (e.g. active meeting).
            handler()
            return true
        }
        if let retry = pendingRetryTermination {
            retry.handler()
            return true
        }
        if let ready = pendingReadyToInstallReply {
            pendingReadyToInstallReply = nil
            finishUpdateCheck(with: .installing(version: ready.version))
            ready.reply(.install)
            return true
        }
        return false
    }

    @discardableResult
    func cancelActiveUpdateOperation() -> Bool {
        if let cancel = pendingDownloadCancellation {
            pendingDownloadCancellation = nil
            pendingCheckCancellation = nil
            installOnNextUpdateFound = false
            syncCancellableState()
            cancel()
            if case .downloading = appState?.sparkleUpdateStatus {
                if let version = lastFoundVersion, !version.isEmpty {
                    finishUpdateCheck(with: .available(version: version))
                } else {
                    finishUpdateCheck(with: .idle)
                }
            }
            return true
        }
        if let cancel = pendingCheckCancellation {
            pendingCheckCancellation = nil
            installOnNextUpdateFound = false
            syncCancellableState()
            cancel()
            if case .checking = appState?.sparkleUpdateStatus {
                finishUpdateCheck(with: .idle)
            }
            return true
        }
        return false
    }

    func noteTerminationCancelled() {
        if let version = pendingImmediateInstall?.version ?? pendingRetryTermination?.version {
            finishUpdateCheck(with: .readyToRestart(version: version))
        }
    }

    func recordPendingImmediateInstall(version: String, handler: @escaping () -> Void) {
        pendingImmediateInstall = (version: version, handler: handler)
        lastFoundVersion = version
        finishUpdateCheck(with: .readyToRestart(version: version))
    }

    func clearPendingImmediateInstall() {
        pendingImmediateInstall = nil
    }

    // MARK: - SPUUpdaterDelegate

    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        updateCycleGeneration += 1
        let generation = updateCycleGeneration
        let restoreStatus = recoverableUpdateStatus(appState?.sparkleUpdateStatus ?? .idle)
        if case .readyToRestart = restoreStatus {
            return
        }
        isUserInitiatedCheck = (updateCheck == .updates)
        setUpdateStatus(.checking)
        restoreStaleUpdateCheck(generation: generation, to: restoreStatus)
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        lastFoundVersion = item.displayVersionString
        if case .readyToRestart = appState?.sparkleUpdateStatus {
            return
        }
        finishUpdateCheck(with: .available(version: item.displayVersionString))
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: Error) {
        let nsError = error as NSError
        installOnNextUpdateFound = false
        clearPendingImmediateInstall()
        if UpdateFailureGuidance.isNoUpdateError(nsError) {
            finishUpdateCheck(with: .upToDate)
        } else {
            finishUpdateCheck(with: .failed(
                message: nsError.localizedDescription,
                showManualDownload: UpdateFailureGuidance.shouldShowFallback(for: nsError)
            ))
        }
    }

    func updater(_ updater: SPUUpdater, willDownloadUpdate item: SUAppcastItem, with request: NSMutableURLRequest) {
        lastFoundVersion = item.displayVersionString
        expectedDownloadBytes = 0
        downloadedBytes = 0
        lastReportedDownloadPercent = -1
        finishUpdateCheck(with: .downloading(version: item.displayVersionString, progress: nil))
    }

    func updater(_ updater: SPUUpdater, didDownloadUpdate item: SUAppcastItem) {
        lastFoundVersion = item.displayVersionString
        finishUpdateCheck(with: .preparing(version: item.displayVersionString))
    }

    func updater(_ updater: SPUUpdater, failedToDownloadUpdate item: SUAppcastItem, error: Error) {
        installOnNextUpdateFound = false
        clearPendingImmediateInstall()
        let nsError = error as NSError
        finishUpdateCheck(with: .failed(
            message: nsError.localizedDescription,
            showManualDownload: UpdateFailureGuidance.shouldShowFallback(for: nsError)
        ))
    }

    func userDidCancelDownload(_ updater: SPUUpdater) {
        installOnNextUpdateFound = false
        clearPendingImmediateInstall()
        if let version = lastFoundVersion {
            finishUpdateCheck(with: .available(version: version))
        } else {
            finishUpdateCheck(with: .idle)
        }
    }

    func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        lastFoundVersion = item.displayVersionString
        finishUpdateCheck(with: .installing(version: item.displayVersionString))
    }

    func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        if let version = pendingActionVersion {
            finishUpdateCheck(with: .installing(version: version))
        }
    }

    func updater(
        _ updater: SPUUpdater,
        willInstallUpdateOnQuit item: SUAppcastItem,
        immediateInstallationBlock immediateInstallHandler: @escaping () -> Void
    ) -> Bool {
        installOnNextUpdateFound = false
        recordPendingImmediateInstall(
            version: item.displayVersionString,
            handler: immediateInstallHandler
        )
        return true
    }

    func updater(_ updater: SPUUpdater, userDidMake choice: SPUUserUpdateChoice, forUpdate item: SUAppcastItem, state: SPUUserUpdateState) {
        lastFoundVersion = item.displayVersionString
        switch choice {
        case .install:
            if state.stage == .installing {
                finishUpdateCheck(with: .installing(version: item.displayVersionString))
            } else if state.stage == .downloaded {
                finishUpdateCheck(with: .preparing(version: item.displayVersionString))
            } else {
                finishUpdateCheck(with: .downloading(version: item.displayVersionString, progress: nil))
            }
        case .dismiss where state.stage == .installing:
            finishUpdateCheck(with: .readyToRestart(version: item.displayVersionString))
        case .dismiss where state.stage == .downloaded:
            finishUpdateCheck(with: .downloaded(version: item.displayVersionString))
        case .dismiss:
            finishUpdateCheck(with: .available(version: item.displayVersionString))
        case .skip:
            installOnNextUpdateFound = false
            clearPendingImmediateInstall()
            clearDriverClosures()
            lastFoundVersion = nil
            finishUpdateCheck(with: .idle)
        @unknown default:
            finishUpdateCheck(with: .available(version: item.displayVersionString))
        }
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        let nsError = error as NSError
        installOnNextUpdateFound = false
        if UpdateFailureGuidance.isNoUpdateError(nsError) {
            clearPendingImmediateInstall()
            finishUpdateCheck(with: .upToDate)
            return
        }
        if UpdateFailureGuidance.isUserCancelledError(nsError) {
            clearPendingImmediateInstall()
            if let version = lastFoundVersion {
                finishUpdateCheck(with: .available(version: version))
            } else {
                finishUpdateCheck(with: .idle)
            }
            return
        }

        clearPendingImmediateInstall()
        finishUpdateCheck(with: .failed(
            message: nsError.localizedDescription,
            showManualDownload: UpdateFailureGuidance.shouldShowFallback(for: nsError)
        ))
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        appState?.sparkleLastCheckedAt = Date()
        isUserInitiatedCheck = false
        installOnNextUpdateFound = false
        pendingCheckCancellation = nil
        pendingDownloadCancellation = nil
        syncCancellableState()
        guard let error else { return }
        let nsError = error as NSError
        if UpdateFailureGuidance.isNoUpdateError(nsError) {
            clearPendingImmediateInstall()
            finishUpdateCheck(with: .upToDate)
        } else if UpdateFailureGuidance.isUserCancelledError(nsError) {
            clearPendingImmediateInstall()
            if let version = lastFoundVersion {
                finishUpdateCheck(with: .available(version: version))
            } else {
                finishUpdateCheck(with: .idle)
            }
        } else {
            clearPendingImmediateInstall()
            finishUpdateCheck(with: .failed(
                message: nsError.localizedDescription,
                showManualDownload: UpdateFailureGuidance.shouldShowFallback(for: nsError)
            ))
        }
    }

    // MARK: - SPUUserDriver (non-modal, in-app UI)

    func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {
        let automaticChecks = UserDefaults.standard.object(forKey: "SUEnableAutomaticChecks") as? Bool ?? true
        reply(SUUpdatePermissionResponse(automaticUpdateChecks: automaticChecks, sendSystemProfile: false))
    }

    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
        isUserInitiatedCheck = true
        pendingCheckCancellation = cancellation
        syncCancellableState()
        setUpdateStatus(.checking)
    }

    func showUpdateFound(
        with appcastItem: SUAppcastItem,
        state: SPUUserUpdateState,
        reply: @escaping (SPUUserUpdateChoice) -> Void
    ) {
        handleUpdateFound(
            version: appcastItem.displayVersionString,
            infoURL: appcastItem.infoURL,
            isInformationOnly: appcastItem.isInformationOnlyUpdate,
            stage: state.stage,
            userInitiated: state.userInitiated,
            reply: reply
        )
    }

    func handleUpdateFound(
        version: String,
        infoURL: URL?,
        isInformationOnly: Bool,
        stage: SPUUserUpdateStage,
        userInitiated: Bool,
        reply: @escaping (SPUUserUpdateChoice) -> Void
    ) {
        pendingCheckCancellation = nil
        syncCancellableState()
        lastFoundVersion = version

        let shouldInstallNow = installOnNextUpdateFound
        installOnNextUpdateFound = false

        if shouldInstallNow {
            if isInformationOnly {
                if let infoURL {
                    NSWorkspace.shared.open(infoURL)
                }
                finishUpdateCheck(with: .available(version: version))
                reply(.dismiss)
                return
            }
            switch stage {
            case .installing:
                finishUpdateCheck(with: .installing(version: version))
            case .downloaded:
                finishUpdateCheck(with: .preparing(version: version))
            case .notDownloaded:
                finishUpdateCheck(with: .downloading(version: version, progress: nil))
            @unknown default:
                finishUpdateCheck(with: .downloading(version: version, progress: nil))
            }
            if userInitiated, stage != .installing {
                onOpenAbout?()
            }
            reply(.install)
            return
        }

        // Release Sparkle's reply immediately with `.dismiss` so the session
        // finishes and future scheduled/manual checks can fetch newer versions
        // from the feed. Muesli preserves the passive status indicator in the
        // menu bar, sidebar, and About page; clicking Update/Install starts a
        // fresh check with `installOnNextUpdateFound = true`.
        switch stage {
        case .installing:
            finishUpdateCheck(with: .readyToRestart(version: version))
        case .downloaded:
            finishUpdateCheck(with: .downloaded(version: version))
        case .notDownloaded:
            finishUpdateCheck(with: .available(version: version))
        @unknown default:
            finishUpdateCheck(with: .available(version: version))
        }
        reply(.dismiss)
        if userInitiated {
            onOpenAbout?()
        }
    }

    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}

    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: Error) {}

    func showUpdateNotFoundWithError(_ error: Error, acknowledgement: @escaping () -> Void) {
        installOnNextUpdateFound = false
        clearDriverClosures()
        clearPendingImmediateInstall()
        finishUpdateCheck(with: .upToDate)
        let shouldOpenAbout = isUserInitiatedCheck
        isUserInitiatedCheck = false
        acknowledgement()
        if shouldOpenAbout {
            onOpenAbout?()
        }
    }

    func showUpdaterError(_ error: Error, acknowledgement: @escaping () -> Void) {
        installOnNextUpdateFound = false
        clearDriverClosures()
        clearPendingImmediateInstall()
        let nsError = error as NSError
        if UpdateFailureGuidance.isUserCancelledError(nsError) {
            if let version = lastFoundVersion {
                finishUpdateCheck(with: .available(version: version))
            } else {
                finishUpdateCheck(with: .idle)
            }
        } else {
            finishUpdateCheck(with: .failed(
                message: nsError.localizedDescription,
                showManualDownload: UpdateFailureGuidance.shouldShowFallback(for: nsError)
            ))
        }
        let shouldOpenAbout = isUserInitiatedCheck
        isUserInitiatedCheck = false
        acknowledgement()
        if shouldOpenAbout {
            onOpenAbout?()
        }
    }

    func showDownloadInitiated(cancellation: @escaping () -> Void) {
        pendingCheckCancellation = nil
        pendingDownloadCancellation = cancellation
        syncCancellableState()
        expectedDownloadBytes = 0
        downloadedBytes = 0
        lastReportedDownloadPercent = -1
        finishUpdateCheck(with: .downloading(version: lastFoundVersion ?? "", progress: nil))
    }

    func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {
        guard pendingDownloadCancellation != nil else { return }
        expectedDownloadBytes = expectedContentLength
    }

    func showDownloadDidReceiveData(ofLength length: UInt64) {
        guard pendingDownloadCancellation != nil else { return }
        downloadedBytes += length
        guard expectedDownloadBytes > 0 else { return }
        let ratio = min(1.0, Double(downloadedBytes) / Double(expectedDownloadBytes))
        let percent = Int((ratio * 100).rounded())
        guard percent != lastReportedDownloadPercent, percent >= lastReportedDownloadPercent + 2 || percent == 100 else {
            return
        }
        lastReportedDownloadPercent = percent
        setUpdateStatus(.downloading(version: lastFoundVersion ?? "", progress: ratio))
    }

    func showDownloadDidStartExtractingUpdate() {
        pendingDownloadCancellation = nil
        syncCancellableState()
        finishUpdateCheck(with: .preparing(version: lastFoundVersion ?? ""))
    }

    func showExtractionReceivedProgress(_ progress: Double) {
        // Keep status cleanly at .preparing while Sparkle extracts and stages.
    }

    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        pendingDownloadCancellation = nil
        syncCancellableState()
        let version = lastFoundVersion ?? ""
        pendingReadyToInstallReply = (version: version, reply: reply)
        finishUpdateCheck(with: .readyToRestart(version: version))
    }

    func showInstallingUpdate(
        withApplicationTerminated applicationTerminated: Bool,
        retryTerminatingApplication: @escaping () -> Void
    ) {
        let version = pendingActionVersion ?? ""
        if !applicationTerminated {
            pendingRetryTermination = (version: version, handler: retryTerminatingApplication)
        } else {
            pendingRetryTermination = nil
        }
        finishUpdateCheck(with: .installing(version: version))
    }

    func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
        clearDriverClosures()
        clearPendingImmediateInstall()
        acknowledgement()
    }

    func showUpdateInFocus() {
        onOpenAbout?()
    }

    func dismissUpdateInstallation() {
        installOnNextUpdateFound = false
        clearDriverClosures()
        if case .checking = appState?.sparkleUpdateStatus {
            finishUpdateCheck(with: .idle)
        }
    }

    // MARK: - Helpers

    private func clearDriverClosures() {
        pendingCheckCancellation = nil
        pendingDownloadCancellation = nil
        pendingReadyToInstallReply = nil
        pendingRetryTermination = nil
        syncCancellableState()
    }

    private func syncCancellableState() {
        appState?.canCancelSparkleUpdate = pendingCheckCancellation != nil || pendingDownloadCancellation != nil
    }

    private func setUpdateStatus(_ status: SparkleUpdateStatus) {
        appState?.sparkleUpdateStatus = status
        onStatusChanged?()
    }

    private func finishUpdateCheck(with status: SparkleUpdateStatus) {
        updateCycleGeneration += 1
        setUpdateStatus(status)
    }

    private func restoreStaleUpdateCheck(generation: Int, to restoreStatus: SparkleUpdateStatus) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            guard let self, self.updateCycleGeneration == generation else { return }
            guard case .checking = self.appState?.sparkleUpdateStatus else { return }
            self.finishUpdateCheck(with: restoreStatus)
        }
    }

    private func recoverableUpdateStatus(_ status: SparkleUpdateStatus) -> SparkleUpdateStatus {
        switch status {
        case .checking, .busy:
            return .idle
        default:
            return status
        }
    }
}

enum UpdateFailureGuidance {
    private static let noUpdateErrorCode = 1001
    private static let installationCancelledErrorCode = 4007

    static let downloadPageURLString = "https://muesli-hq.github.io/muesli/"

    static let message = """
    Please quit muesli, reopen it from Applications, and try the update once more.

    If this keeps happening, download the latest DMG and replace muesli manually. This can happen when the local updater cannot finish preparing or replacing the app.
    """

    static func downloadPageURLString(isAlpha: Bool) -> String {
        isAlpha ? "https://github.com/Muesli-HQ/muesli/releases?q=alpha&expanded=true" : downloadPageURLString
    }

    static func message(isAlpha: Bool) -> String {
        guard isAlpha else { return message }
        return "Quit muesli, reopen it from Applications, and try again. If the update still fails, download the newer alpha build and replace muesli manually. Avoid installing an older stable build over your alpha library."
    }

    static func isNoUpdateError(_ error: NSError) -> Bool {
        guard error.domain == SUSparkleErrorDomain else { return false }
        if error.code == noUpdateErrorCode { return true }
        return error.userInfo[SPUNoUpdateFoundReasonKey] != nil
    }

    static func isUserCancelledError(_ error: NSError) -> Bool {
        error.domain == SUSparkleErrorDomain && error.code == installationCancelledErrorCode
    }

    static func shouldShowFallback(for error: NSError) -> Bool {
        guard error.domain == SUSparkleErrorDomain else { return false }

        let installStageCodes: Set<Int> = [
            4000, // SUFileCopyFailure
            4001, // SUAuthenticationFailure
            4002, // SUMissingUpdateError
            4003, // SUMissingInstallerToolError
            4004, // SURelaunchError
            4005, // SUInstallationError
            4009, // SUNotValidUpdateError
            4010, // SUAgentInvalidationError
            4012, // SUInstallationWriteNoPermissionError
            4013, // SUInstallationTranslocationError
        ]

        return installStageCodes.contains(error.code)
    }
}
