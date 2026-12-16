import AppKit
import Combine
import CloudKit
import Foundation
import Sparkle
import TelemetryDeck
import MuesliCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private var controller: MuesliController?
    private var terminationTask: Task<Void, Never>?
    private var referenceDriver: ComputerUseReferenceDriver?
    private var referenceStartup: Task<Void, Never>?
    private(set) var updaterController: SPUStandardUpdaterController?
    private let sparkleUpdateDelegate = SparkleUpdateDelegate()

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
            if Self.hasConfiguredSparkleFeed {
                let updaterController = SPUStandardUpdaterController(
                    startingUpdater: true,
                    updaterDelegate: sparkleUpdateDelegate,
                    userDriverDelegate: sparkleUpdateDelegate
                )
                controller.updaterController = updaterController
                self.updaterController = updaterController
            }
            self.controller = controller
            controller.start()
            if controller.appState.config.hasCompletedOnboarding,
               let destination = PermissionRestartResumeStore.shared.consume(
                   fallbackToPermissions: ProcessInfo.processInfo.arguments.contains(ApplicationRelaunch.permissionsArgument)
               ) {
                controller.restorePermissionRestartDestination(destination)
            }
            if let executable = ComputerUseReferenceDriver.selectedExecutable,
               CommandLine.arguments.contains("--trycua-probe-only") ||
               CommandLine.arguments.contains("--trycua-connect-approved") {
                let reference = ComputerUseReferenceDriver.shared
                referenceDriver = reference
                referenceStartup = Task { @MainActor in
                    do {
                        try await reference.start(executable: executable)
                        if CommandLine.arguments.contains("--trycua-connect-approved") {
                            await reference.connectApprovedChromeInBackground()
                        }
                    }
                    catch { fputs("[muesli-reference] \(error.localizedDescription)\n", stderr) }
                }
            }
            if Bundle.main.bundleIdentifier?.hasPrefix("com.muesli.dev") == true,
               let index = CommandLine.arguments.firstIndex(of: "--computer-use-command-file"),
               CommandLine.arguments.indices.contains(index + 1),
               let data = try? Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[index + 1])),
               data.count <= 16_384, let command = String(data: data, encoding: .utf8) {
                Task { @MainActor [weak controller] in
                    try? await Task.sleep(for: .seconds(2))
                    // Dev replay can wait for manual browser connection without
                    // restarting the host and discarding that connection.
                    if CommandLine.arguments.contains("--computer-use-wait-for-chrome") {
                        let driver = ComputerUseReferenceDriver.shared
                        for await (state, active) in driver.$chromeAccess.combineLatest(driver.$commandActive).values {
                            if Task.isCancelled { return }
                            if state == .connected && !active { break }
                        }
                    }
                    // Dev benchmark barrier: allow isolated driver probes to finish
                    // on the same approved connection before starting the planner.
                    if let index = CommandLine.arguments.firstIndex(of: "--computer-use-start-signal"),
                       CommandLine.arguments.indices.contains(index + 1) {
                        let signal = CommandLine.arguments[index + 1]
                        while !FileManager.default.fileExists(atPath: signal) {
                            do { try await Task.sleep(for: .milliseconds(200)) }
                            catch { return }
                        }
                    }
                    let repeatIndex = CommandLine.arguments.firstIndex(of: "--computer-use-command-repeat")
                    let repetitions = repeatIndex.flatMap { index in
                        CommandLine.arguments.indices.contains(index + 1) ? Int(CommandLine.arguments[index + 1]) : nil
                    } ?? 1
                    for _ in 0..<min(5, max(1, repetitions)) {
                        guard !Task.isCancelled,
                              let replay = controller?.replayComputerUseCommandForDevelopment(command.trimmingCharacters(in: .whitespacesAndNewlines)) else { break }
                        await replay.value
                        if replay.isCancelled { break }
                    }
                }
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
                return .terminateCancel
            }
        }
        guard let controller else { return .terminateNow }

        terminationTask = Task { @MainActor [weak self] in
            let referenceStartup = self?.referenceStartup
            let finished = await ShutdownDeadline.run(seconds: Self.shutdownDeadline) {
                referenceStartup?.cancel()
                await referenceStartup?.value
                await ComputerUseReferenceDriver.shared.shutdown()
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

    @objc func checkForUpdates(_ sender: Any?) {
        controller?.checkForUpdates()
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(AppDelegate.stopMeeting(_:))
            || menuItem.action == #selector(AppDelegate.discardMeeting(_:)) {
            return Self.meetingCommandsEnabled(isMeetingRecording: controller?.appState.isMeetingRecording == true)
        }
        if menuItem.action == #selector(AppDelegate.checkForUpdates(_:)) {
            return updaterController != nil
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

@MainActor
final class SparkleUpdateDelegate: NSObject, SPUUpdaterDelegate, SPUStandardUserDriverDelegate {
    weak var appState: AppState?
    private var lastPresentedAt: Date?
    private var updateCycleGeneration = 0

    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        updateCycleGeneration += 1
        let generation = updateCycleGeneration
        let restoreStatus = recoverableUpdateStatus(appState?.sparkleUpdateStatus ?? .idle)
        appState?.sparkleUpdateStatus = .checking
        restoreStaleUpdateCheck(generation: generation, to: restoreStatus)
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        finishUpdateCheck(with: .available(version: item.displayVersionString))
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: Error) {
        let nsError = error as NSError
        if UpdateFailureGuidance.isNoUpdateError(nsError) {
            finishUpdateCheck(with: .upToDate)
        } else {
            finishUpdateCheck(with: .failed(message: nsError.localizedDescription))
        }
    }

    func updater(_ updater: SPUUpdater, didDownloadUpdate item: SUAppcastItem) {
        finishUpdateCheck(with: .downloaded(version: item.displayVersionString))
    }

    func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        finishUpdateCheck(with: .installing(version: item.displayVersionString))
    }

    func updater(_ updater: SPUUpdater, userDidMake choice: SPUUserUpdateChoice, forUpdate item: SUAppcastItem, state: SPUUserUpdateState) {
        switch choice {
        case .install:
            finishUpdateCheck(with: .installing(version: item.displayVersionString))
        case .dismiss where state.stage == .downloaded:
            finishUpdateCheck(with: .downloaded(version: item.displayVersionString))
        case .dismiss:
            finishUpdateCheck(with: .available(version: item.displayVersionString))
        case .skip:
            finishUpdateCheck(with: .idle)
        @unknown default:
            finishUpdateCheck(with: .available(version: item.displayVersionString))
        }
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        let nsError = error as NSError
        if UpdateFailureGuidance.isNoUpdateError(nsError) {
            finishUpdateCheck(with: .upToDate)
            return
        }

        finishUpdateCheck(with: .failed(message: nsError.localizedDescription))
        guard UpdateFailureGuidance.shouldShowFallback(for: nsError) else { return }

        // Sparkle shows its own error alert first. Delay briefly so this
        // recovery path appears after the generic updater failure alert.
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            self?.showManualInstallGuidance()
        }
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        appState?.sparkleLastCheckedAt = Date()
        guard let error else { return }
        let nsError = error as NSError
        // didAbortWithError is the primary error callback; this keeps the
        // final-cycle handler self-contained for any Sparkle path that ends here.
        if UpdateFailureGuidance.isNoUpdateError(nsError) {
            finishUpdateCheck(with: .upToDate)
        } else {
            finishUpdateCheck(with: .failed(message: nsError.localizedDescription))
        }
    }

    private func finishUpdateCheck(with status: SparkleUpdateStatus) {
        updateCycleGeneration += 1
        appState?.sparkleUpdateStatus = status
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

    nonisolated func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool,
        forUpdate update: SUAppcastItem,
        state: SPUUserUpdateState
    ) {
        guard handleShowingUpdate else { return }
        activateBeforeSparklePresentsUI()
    }

    nonisolated func standardUserDriverWillShowModalAlert() {
        activateBeforeSparklePresentsUI()
    }

    private func showManualInstallGuidance() {
        if let lastPresentedAt, Date().timeIntervalSince(lastPresentedAt) < 60 {
            return
        }
        lastPresentedAt = Date()

        let alert = NSAlert()
        alert.messageText = "Update did not finish"
        alert.informativeText = UpdateFailureGuidance.message
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Open Download Page")
        alert.addButton(withTitle: "OK")

        if alert.runModal() == .alertFirstButtonReturn,
           let url = URL(string: UpdateFailureGuidance.downloadPageURLString) {
            NSWorkspace.shared.open(url)
        }
    }

    private nonisolated func activateBeforeSparklePresentsUI() {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                Self.activateApplicationForSparkle()
            }
        } else {
            // Sparkle calls this immediately before presenting update UI.
            // Complete activation before returning so LSUIElement update
            // prompts are ordered in front of the current app. This block only
            // performs AppKit activation and does not wait on Sparkle work.
            DispatchQueue.main.sync {
                MainActor.assumeIsolated {
                    Self.activateApplicationForSparkle()
                }
            }
        }
    }

    @MainActor
    private static func activateApplicationForSparkle() {
        // Sparkle UI is opened from an LSUIElement menu-bar app. This is a
        // user-initiated update action, so use strong activation even though
        // AppKit deprecated the argumented API on macOS 14.
        NSApplication.shared.activate(ignoringOtherApps: true)
    }
}

enum UpdateFailureGuidance {
    private static let noUpdateErrorCode = 1001

    static let downloadPageURLString = "https://muesli-hq.github.io/muesli/"

    static let message = """
    Please quit muesli, reopen it from Applications, and try the update once more.

    If this keeps happening, download the latest DMG and replace muesli manually. This can happen when the local updater cannot finish preparing or replacing the app.
    """

    static func isNoUpdateError(_ error: NSError) -> Bool {
        guard error.domain == SUSparkleErrorDomain else { return false }
        if error.code == noUpdateErrorCode { return true }
        return error.userInfo[SPUNoUpdateFoundReasonKey] != nil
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
