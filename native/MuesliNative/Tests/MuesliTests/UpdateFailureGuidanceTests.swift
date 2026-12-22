import Foundation
import AppKit
import Sparkle
import Testing
@testable import MuesliNativeApp

@Suite("Update failure guidance")
struct UpdateFailureGuidanceTests {
    @Test func alphaVersionsOrderCorrectlyWithStableVersions() {
        let comparator = SUStandardVersionComparator.default
        let versions = ["0.8.6", "0.8.7a1", "0.8.7a2",
                        "0.8.7a10", "0.8.7", "0.8.8a1"]
        for (older, newer) in zip(versions, versions.dropFirst()) {
            #expect(comparator.compareVersion(older, toVersion: newer) == .orderedAscending)
            #expect(comparator.compareVersion(newer, toVersion: older) == .orderedDescending)
        }
    }

    @MainActor
    @Test func installedFeedOverridesStaleSparklePreferences() throws {
        let base = "https://muesli-hq.github.io/muesli/"
        let stable = base + "appcast.xml"
        let alpha = base + "appcast-alpha.xml"
        for (installed, saved) in [(stable, alpha), (alpha, stable)] {
            let id = "works.muesli.test." + UUID().uuidString
            let app = FileManager.default.temporaryDirectory.appendingPathComponent(id + ".app")
            let contents = app.appendingPathComponent("Contents")
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: app) }
            let info = ["CFBundleIdentifier": id, "CFBundleVersion": "1",
                        "CFBundlePackageType": "APPL", "SUFeedURL": installed]
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: contents.appendingPathComponent("Info.plist"))
            let host = try #require(Bundle(url: app))
            let defaults = try #require(UserDefaults(suiteName: id))
            defer { defaults.removePersistentDomain(forName: id) }
            defaults.set(saved, forKey: "SUFeedURL")
            let delegate = SparkleUpdateDelegate()
            let updater = SPUUpdater(hostBundle: host, applicationBundle: host,
                                     userDriver: delegate, delegate: delegate)
            #expect(updater.feedURL?.absoluteString == installed)
            #expect(defaults.string(forKey: "SUFeedURL") == saved)
        }
    }

    @Test func alphaFallbackDoesNotSendUsersToStableDownloads() {
        #expect(UpdateFailureGuidance.downloadPageURLString(isAlpha: false) == UpdateFailureGuidance.downloadPageURLString)
        #expect(UpdateFailureGuidance.message(isAlpha: false) == UpdateFailureGuidance.message)
        #expect(UpdateFailureGuidance.downloadPageURLString(isAlpha: true).contains("releases?q=alpha"))
        #expect(UpdateFailureGuidance.message(isAlpha: true).contains("newer alpha"))
    }

    @Test("classifies Sparkle no-update errors as up to date")
    func classifiesNoUpdateErrorCode() {
        let error = NSError(domain: SUSparkleErrorDomain, code: 1001)

        #expect(UpdateFailureGuidance.isNoUpdateError(error))
    }

    @Test("classifies Sparkle no-update reason as up to date")
    func classifiesNoUpdateReason() {
        let error = NSError(
            domain: SUSparkleErrorDomain,
            code: 1002,
            userInfo: [SPUNoUpdateFoundReasonKey: 1]
        )

        #expect(UpdateFailureGuidance.isNoUpdateError(error))
    }

    @Test("does not classify localized text alone as up to date")
    func rejectsLocalizedTextWithoutSparkleSignal() {
        let error = NSError(
            domain: SUSparkleErrorDomain,
            code: 1002,
            userInfo: [NSLocalizedDescriptionKey: "You’re up to date!"]
        )

        #expect(!UpdateFailureGuidance.isNoUpdateError(error))
    }

    @Test("does not classify unrelated Sparkle errors as up to date")
    func rejectsUnrelatedSparkleErrors() {
        let error = NSError(
            domain: SUSparkleErrorDomain,
            code: 2001,
            userInfo: [NSLocalizedDescriptionKey: "The network connection was lost."]
        )

        #expect(!UpdateFailureGuidance.isNoUpdateError(error))
    }

    @Test(
        "shows fallback for Sparkle installation failures",
        arguments: [4000, 4001, 4002, 4003, 4004, 4005, 4009, 4010, 4012, 4013]
    )
    func showsFallbackForInstallationFailures(code: Int) {
        let error = NSError(domain: SUSparkleErrorDomain, code: code)

        #expect(UpdateFailureGuidance.shouldShowFallback(for: error))
    }

    @Test(
        "does not show fallback for non-install Sparkle errors",
        arguments: [1001, 3001, 3002, 4006, 4007, 4008, 4011]
    )
    func hidesFallbackForNonInstallSparkleErrors(code: Int) {
        let error = NSError(domain: SUSparkleErrorDomain, code: code)

        #expect(!UpdateFailureGuidance.shouldShowFallback(for: error))
    }

    @Test("classifies Sparkle installation cancelled error separately from failure")
    func classifiesInstallationCancelledError() {
        let cancelled = NSError(domain: SUSparkleErrorDomain, code: 4007)
        let other = NSError(domain: SUSparkleErrorDomain, code: 4005)

        #expect(UpdateFailureGuidance.isUserCancelledError(cancelled))
        #expect(!UpdateFailureGuidance.isUserCancelledError(other))
    }

    @Test("does not show fallback for unrelated errors")
    func hidesFallbackForUnrelatedErrors() {
        let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)

        #expect(!UpdateFailureGuidance.shouldShowFallback(for: error))
    }
}

@Suite("Update action routing")
struct UpdateActionRoutingTests {
    @Test("status-bar update actions route through MuesliController after menu tracking")
    func statusBarUpdateActionUsesStandardSparkleFlow() throws {
        let source = try muesliControllerSource()
        let statusBarSource = try statusBarControllerSource()

        #expect(source.contains("SparkleUpdatePresentation.afterMenuTracking { [weak self] in"))
        #expect(source.contains("self?.presentStandardUpdateCheck()"))
        #expect(source.contains("self?.executePendingUpdateAction()"))
        #expect(statusBarSource.contains("#selector(MuesliController.checkForUpdates)"))
        #expect(statusBarSource.contains("#selector(MuesliController.performUpdateAction)"))
        #expect(statusBarSource.contains("item.target = controller"))
        #expect(!statusBarSource.contains("#selector(SPUStandardUpdaterController.checkForUpdates(_:))"))
        #expect(!source.contains("func retryUpdateCheck()"))
        #expect(!source.contains("checkForUpdateInformation()"))
    }

    @Test("standard update presentation uses non-modal SPUUpdater without runModal stalls")
    func standardUpdatePresentationHandlesAllStates() throws {
        let source = try muesliControllerSource()
        let appDelegate = try appDelegateSource()

        #expect(source.contains("if let sparkleUpdateDelegate, sparkleUpdateDelegate.hasPendingRestartAction"))
        #expect(source.contains("if updater.sessionInProgress && !updater.canCheckForUpdates"))
        #expect(source.contains("updater.checkForUpdates()"))
        #expect(appDelegate.contains("final class SparkleUpdateDelegate: NSObject, SPUUpdaterDelegate, SPUUserDriver"))
        #expect(appDelegate.contains("userDriver: sparkleUpdateDelegate"))
        #expect(!appDelegate.contains("SPUStandardUpdaterController"))
        #expect(!appDelegate.contains("SPUStandardUserDriverDelegate"))
        #expect(!source.contains("func installAvailableUpdate()"))
        #expect(!source.contains("restoreStaleUpdateCheck(generation: generation, to: restoreStatus)"))
    }

    @Test("About page exposes direct update, install, cancel, and restart actions without coupling to MuesliController")
    func aboutPageExposesDirectUpdateActions() throws {
        let source = try aboutViewSource()

        #expect(!source.contains("let controller: MuesliController"))
        #expect(!source.contains("Use the menu bar icon > Check for Updates..."))
        #expect(source.contains("let onCheckForUpdates: () -> Void"))
        #expect(source.contains("let onPerformUpdateAction: () -> Void"))
        #expect(source.contains("let onCancelUpdate: () -> Void"))
        #expect(source.contains("Restart to Update"))
        #expect(source.contains("Update Now"))
        #expect(source.contains("Install Update"))
        #expect(source.contains("case .preparing(let version):"))
        #expect(source.contains("Download Manually"))
        #expect(source.contains("Check Now"))
        #expect(source.contains("updateBannerActions(banner, stacked: true)"))
    }

    @Test("Sidebar update badge reflects available and ready-to-restart states")
    func sidebarUpdateBadgeReflectsPendingStates() throws {
        let source = try sidebarViewSource()

        #expect(source.contains("private var pendingUpdateCTA: UpdateCTA?"))
        #expect(source.contains("case .readyToRestart(let version):"))
        #expect(source.contains("label: \"Restart\""))
        #expect(source.contains("label: \"Update\""))
        #expect(!source.contains("controller.checkForUpdates()"))
    }

    @Test("Info.plist enables 4-hour automatic Sparkle checks and background downloads with true Boolean values")
    func buildScriptEnablesAutomaticBackgroundUpdates() throws {
        let buildScript = try buildNativeAppScriptSource()

        #expect(buildScript.contains("""
          <key>SUEnableAutomaticChecks</key>
          <true/>
        """))
        #expect(buildScript.contains("""
          <key>SUAutomaticallyUpdate</key>
          <true/>
        """))
        #expect(buildScript.contains("""
          <key>SUScheduledCheckInterval</key>
          <integer>14400</integer>
        """))
    }

    @Test("pending update menu item formatting covers all lifecycle states")
    @MainActor
    func pendingMenuItemFormatting() {
        #expect(SparkleUpdatePresentation.formattedVersion("0.8.8") == "v0.8.8")
        #expect(SparkleUpdatePresentation.formattedVersion("v0.8.8") == "v0.8.8")

        let ready = SparkleUpdatePresentation.pendingMenuItem(for: .readyToRestart(version: "0.8.8"))
        #expect(ready?.title == "Restart to Update (v0.8.8)")
        #expect(ready?.isEnabled == true)
        #expect(ready?.isRestart == true)

        let available = SparkleUpdatePresentation.pendingMenuItem(for: .available(version: "0.8.8"))
        #expect(available?.title == "Update Available (v0.8.8)…")
        #expect(available?.isEnabled == true)
        #expect(available?.isRestart == false)

        let downloaded = SparkleUpdatePresentation.pendingMenuItem(for: .downloaded(version: "0.8.8"))
        #expect(downloaded?.title == "Install Update (v0.8.8)…")
        #expect(downloaded?.isEnabled == true)

        let preparing = SparkleUpdatePresentation.pendingMenuItem(for: .preparing(version: "0.8.8"))
        #expect(preparing?.title == "Preparing Update (v0.8.8)…")
        #expect(preparing?.isEnabled == false)
        #expect(SparkleUpdatePresentation.showsStatusBarUpdateBadge(for: .preparing(version: "0.8.8")))

        let downloading = SparkleUpdatePresentation.pendingMenuItem(for: .downloading(version: "0.8.8", progress: 0.42))
        #expect(downloading?.title == "Downloading Update (v0.8.8 — 42%)…")
        #expect(downloading?.isEnabled == false)

        #expect(SparkleUpdatePresentation.pendingMenuItem(for: .idle) == nil)
        #expect(SparkleUpdatePresentation.pendingMenuItem(for: .upToDate) == nil)
        #expect(SparkleUpdatePresentation.pendingMenuItem(for: .checking) == nil)
    }

    @Test("Sparkle user driver handles up-to-date, errors, download progress, and restart retries without blocking")
    @MainActor
    func sparkleUserDriverIsNonModalAndComplete() {
        let appState = AppState()
        let delegate = SparkleUpdateDelegate()
        var statusChanges = 0
        var openedAboutCount = 0
        delegate.appState = appState
        delegate.onStatusChanged = { statusChanges += 1 }
        delegate.onOpenAbout = { openedAboutCount += 1 }

        // 1. Up-to-date check acknowledges immediately without NSAlert.runModal()
        delegate.showUserInitiatedUpdateCheck(cancellation: {})
        #expect(appState.sparkleUpdateStatus == .checking)
        var upToDateAcknowledged = false
        let noUpdateError = NSError(domain: SUSparkleErrorDomain, code: 1001)
        delegate.showUpdateNotFoundWithError(noUpdateError) {
            upToDateAcknowledged = true
        }
        #expect(upToDateAcknowledged)
        #expect(appState.sparkleUpdateStatus == .upToDate)
        #expect(openedAboutCount == 1)

        // 2. Download progress updates and ready-to-install reply triggers cleanly
        delegate.showDownloadInitiated(cancellation: {})
        delegate.showDownloadDidReceiveExpectedContentLength(100)
        delegate.showDownloadDidReceiveData(ofLength: 50)
        if case .downloading(_, let progress) = appState.sparkleUpdateStatus {
            #expect(progress == 0.5)
        } else {
            Issue.record("Expected downloading status with 50% progress")
        }

        var readyChoice: SPUUserUpdateChoice?
        delegate.showReady { choice in
            readyChoice = choice
        }
        #expect(delegate.hasPendingRestartAction)
        #expect(delegate.invokePendingImmediateInstall())
        #expect(readyChoice == .install)

        // 3. Cancelled termination restores readyToRestart and supports retry
        var retryCalls = 0
        delegate.showInstallingUpdate(withApplicationTerminated: false) {
            retryCalls += 1
        }
        delegate.noteTerminationCancelled()
        if case .readyToRestart = appState.sparkleUpdateStatus {
            // Expected
        } else {
            Issue.record("Expected readyToRestart after termination cancellation")
        }
        #expect(delegate.invokePendingImmediateInstall())
        #expect(retryCalls == 1)

        // 4. Staged background immediate install handler survives retries
        var installInvocations = 0
        delegate.recordPendingImmediateInstall(version: "0.8.8") {
            installInvocations += 1
        }
        #expect(delegate.hasPendingImmediateInstall)
        #expect(delegate.pendingImmediateInstallVersion == "0.8.8")
        #expect(appState.sparkleUpdateStatus == .readyToRestart(version: "0.8.8"))
        #expect(delegate.invokePendingImmediateInstall())
        #expect(delegate.invokePendingImmediateInstall())
        #expect(installInvocations == 2)
        #expect(statusChanges > 0)

        // 5. Error acknowledges immediately and flags install-stage errors for manual download CTA
        var errorAcknowledged = false
        let installError = NSError(domain: SUSparkleErrorDomain, code: 4005, userInfo: [NSLocalizedDescriptionKey: "Install failed"])
        delegate.showUpdaterError(installError) {
            errorAcknowledged = true
        }
        #expect(errorAcknowledged)
        #expect(appState.sparkleUpdateStatus == .failed(message: "Install failed", showManualDownload: true))
    }

    @Test("passive update offers release Sparkle reply immediately so later checks are never blocked, and downloaded offers advance to preparing on install")
    @MainActor
    func passiveUpdateOfferReleasesReplyAndDownloadedAdvancesToPreparing() {
        let appState = AppState()
        let delegate = SparkleUpdateDelegate()
        delegate.appState = appState

        // Passive not-downloaded offer replies .dismiss immediately so Sparkle finishes the session
        var passiveReply: SPUUserUpdateChoice?
        delegate.handleUpdateFound(
            version: "0.8.9",
            infoURL: nil,
            isInformationOnly: false,
            stage: .notDownloaded,
            userInitiated: false
        ) { passiveReply = $0 }
        #expect(passiveReply == .dismiss)
        #expect(appState.sparkleUpdateStatus == .available(version: "0.8.9"))

        // Passive downloaded offer (e.g. awaiting admin authorization) replies .dismiss and stays .downloaded (awaiting Install Update)
        var downloadedPassiveReply: SPUUserUpdateChoice?
        delegate.handleUpdateFound(
            version: "0.8.9",
            infoURL: nil,
            isInformationOnly: false,
            stage: .downloaded,
            userInitiated: false
        ) { downloadedPassiveReply = $0 }
        #expect(downloadedPassiveReply == .dismiss)
        #expect(appState.sparkleUpdateStatus == .downloaded(version: "0.8.9"))

        // User clicks Install Update -> requests install on next check -> replies .install and transitions to .preparing
        delegate.requestInstallOnNextUpdateFound()
        var installReply: SPUUserUpdateChoice?
        delegate.handleUpdateFound(
            version: "0.8.9",
            infoURL: nil,
            isInformationOnly: false,
            stage: .downloaded,
            userInitiated: true
        ) { installReply = $0 }
        #expect(installReply == .install)
        #expect(appState.sparkleUpdateStatus == .preparing(version: "0.8.9"))

        // Subsequent passive offer after install request is consumed must NOT auto-install
        var laterPassiveReply: SPUUserUpdateChoice?
        delegate.handleUpdateFound(
            version: "0.8.10",
            infoURL: nil,
            isInformationOnly: false,
            stage: .notDownloaded,
            userInitiated: false
        ) { laterPassiveReply = $0 }
        #expect(laterPassiveReply == .dismiss)
        #expect(appState.sparkleUpdateStatus == .available(version: "0.8.10"))
    }

    @Test("app menu pending update item unhides directly on status changes without waiting for validateMenuItem")
    @MainActor
    func appMenuPendingUpdateItemUnhidesDirectly() throws {
        let delegate = AppDelegate()
        let appMenu = try #require(delegate.standardMenus().mainMenu.items.first?.submenu)
        let pendingItem = try #require(appMenu.items.first { $0.action == #selector(AppDelegate.performUpdateAction(_:)) })

        // Initially hidden
        #expect(pendingItem.isHidden)

        // Transitioning to available/readyToRestart directly unhides and updates title
        delegate.refreshAppMenuPendingUpdateItem(status: .available(version: "0.8.9"), updaterAvailable: true)
        #expect(!pendingItem.isHidden)
        #expect(pendingItem.title == "Update Available (v0.8.9)…")
        #expect(pendingItem.isEnabled)

        delegate.refreshAppMenuPendingUpdateItem(status: .readyToRestart(version: "0.8.9"), updaterAvailable: true)
        #expect(!pendingItem.isHidden)
        #expect(pendingItem.title == "Restart to Update (v0.8.9)")
        #expect(pendingItem.isEnabled)

        delegate.refreshAppMenuPendingUpdateItem(status: .preparing(version: "0.8.9"), updaterAvailable: true)
        #expect(!pendingItem.isHidden)
        #expect(pendingItem.title == "Preparing Update (v0.8.9)…")
        #expect(!pendingItem.isEnabled)

        delegate.refreshAppMenuPendingUpdateItem(status: .upToDate, updaterAvailable: true)
        #expect(pendingItem.isHidden)
    }

    @Test("manual checks and downloads expose one-shot Cancel callbacks and clear them when advancing")
    @MainActor
    func manualChecksAndDownloadsSupportCancelAndClearOnAdvance() {
        let appState = AppState()
        let delegate = SparkleUpdateDelegate()
        delegate.appState = appState

        // 1. Manual check cancellation
        var checkCancelCount = 0
        delegate.showUserInitiatedUpdateCheck {
            checkCancelCount += 1
        }
        #expect(appState.canCancelSparkleUpdate)
        #expect(delegate.cancelActiveUpdateOperation())
        #expect(checkCancelCount == 1)
        #expect(!appState.canCancelSparkleUpdate)
        #expect(appState.sparkleUpdateStatus == .idle)
        // Second cancel is a no-op (callback cleared before invocation)
        #expect(!delegate.cancelActiveUpdateOperation())
        #expect(checkCancelCount == 1)

        // 2. Download cancellation clears callback and restores available version
        delegate.handleUpdateFound(
            version: "0.8.9",
            infoURL: nil,
            isInformationOnly: false,
            stage: .notDownloaded,
            userInitiated: false
        ) { _ in }
        var downloadCancelCount = 0
        delegate.showDownloadInitiated {
            downloadCancelCount += 1
        }
        delegate.showDownloadDidReceiveExpectedContentLength(100)
        delegate.showDownloadDidReceiveData(ofLength: 20)
        #expect(appState.sparkleUpdateStatus == .downloading(version: "0.8.9", progress: 0.2))
        #expect(appState.canCancelSparkleUpdate)
        #expect(delegate.cancelActiveUpdateOperation())
        #expect(downloadCancelCount == 1)
        #expect(!appState.canCancelSparkleUpdate)
        #expect(appState.sparkleUpdateStatus == .available(version: "0.8.9"))
        // Queued progress delivered after cancellation must not restore `.downloading`.
        delegate.showDownloadDidReceiveData(ofLength: 30)
        #expect(appState.sparkleUpdateStatus == .available(version: "0.8.9"))
        #expect(!appState.canCancelSparkleUpdate)
        #expect(!delegate.cancelActiveUpdateOperation())

        // 3. Advancing to extraction clears cancellable state without calling cancel
        var lateCancelCount = 0
        delegate.showDownloadInitiated {
            lateCancelCount += 1
        }
        delegate.showDownloadDidReceiveExpectedContentLength(100)
        #expect(appState.canCancelSparkleUpdate)
        delegate.showDownloadDidStartExtractingUpdate()
        #expect(!appState.canCancelSparkleUpdate)
        #expect(appState.sparkleUpdateStatus == .preparing(version: "0.8.9"))
        delegate.showDownloadDidReceiveData(ofLength: 50)
        #expect(appState.sparkleUpdateStatus == .preparing(version: "0.8.9"))
        #expect(!delegate.cancelActiveUpdateOperation())
        #expect(lateCancelCount == 0)
    }

    @Test("Status bar menu places pending update first and toggles green update badge")
    @MainActor
    func statusBarMenuInsertsPendingUpdateFirstAndShowsBadge() throws {
        let runtime = try RuntimePaths.resolve()
        let controller = MuesliController(runtime: runtime)
        let delegate = SparkleUpdateDelegate()
        delegate.appState = controller.appState
        controller.sparkleUpdateDelegate = delegate

        let menu = NSMenu()
        let statusBar = StatusBarController(controller: controller, runtime: runtime, menu: menu)

        // Idle: no pending item at top, green badge hidden
        controller.appState.sparkleUpdateStatus = .idle
        statusBar.refresh()
        statusBar.menuNeedsUpdate(menu)
        #expect(!statusBar.isUpdateBadgeVisibleForTesting)
        #expect(!SparkleUpdatePresentation.showsStatusBarUpdateBadge(for: .idle))
        #expect(menu.items.first?.action != #selector(MuesliController.performUpdateAction))
        let idleTitles = menu.items.map(\.title)
        let idleCheckIndex = try #require(idleTitles.firstIndex(of: "Check for Updates…"))
        #expect(idleCheckIndex > 0)
        #expect(idleTitles[idleCheckIndex - 1] == "What's New in muesli")

        // Ready to restart: Restart to Update is the very first menu item with separator below, green badge visible
        var invoked = 0
        delegate.recordPendingImmediateInstall(version: "0.8.8") { invoked += 1 }
        statusBar.refresh()
        statusBar.menuNeedsUpdate(menu)
        #expect(statusBar.isUpdateBadgeVisibleForTesting)
        #expect(SparkleUpdatePresentation.showsStatusBarUpdateBadge(for: .readyToRestart(version: "0.8.8")))
        let restartItem = try #require(menu.items.first)
        #expect(restartItem.title == "Restart to Update (v0.8.8)")
        #expect(restartItem.isEnabled)
        #expect(restartItem.action == #selector(MuesliController.performUpdateAction))
        #expect(restartItem.target === controller)
        #expect(menu.items.count > 1 && menu.items[1].isSeparatorItem)

        // Downloading: informational disabled item is first, badge visible
        controller.appState.sparkleUpdateStatus = .downloading(version: "0.8.8")
        statusBar.refresh()
        statusBar.menuNeedsUpdate(menu)
        #expect(statusBar.isUpdateBadgeVisibleForTesting)
        let downloadingItem = try #require(menu.items.first)
        #expect(downloadingItem.title == "Downloading Update (v0.8.8)…")
        #expect(!downloadingItem.isEnabled)
        #expect(downloadingItem.action == nil)
        #expect(menu.items.count > 1 && menu.items[1].isSeparatorItem)

        // Available: Update Available is first, badge visible
        controller.appState.sparkleUpdateStatus = .available(version: "0.8.8")
        statusBar.refresh()
        statusBar.menuNeedsUpdate(menu)
        #expect(statusBar.isUpdateBadgeVisibleForTesting)
        let availableItem = try #require(menu.items.first)
        #expect(availableItem.title == "Update Available (v0.8.8)…")
        #expect(availableItem.action == #selector(MuesliController.performUpdateAction))
        #expect(menu.items.count > 1 && menu.items[1].isSeparatorItem)
        #expect(invoked == 0)

        // Up to date: green badge hides again
        controller.appState.sparkleUpdateStatus = .upToDate
        statusBar.refresh()
        #expect(!statusBar.isUpdateBadgeVisibleForTesting)
    }

    @Test("bringToFront configures moveToActiveSpace on updater windows")
    @MainActor
    func bringToFrontAddsMoveToActiveSpace() {
        let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }

        #expect(!window.collectionBehavior.contains(.moveToActiveSpace))
        SparkleUpdatePresentation.bringToFront(window)
        #expect(window.collectionBehavior.contains(.moveToActiveSpace))
    }

    @Test("automatic update download preference respects UserDefaults over Info.plist")
    func automaticDownloadPreferencePrecedence() throws {
        let suiteName = "com.muesli.tests.sparkle-auto-download.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(SparkleUpdatePreferences.automaticallyDownloadsUpdates(defaults: defaults, infoDictionary: [:]))
        #expect(!SparkleUpdatePreferences.automaticallyDownloadsUpdates(
            defaults: defaults,
            infoDictionary: [SparkleUpdatePreferences.automaticDownloadsKey: false]
        ))

        defaults.set(false, forKey: SparkleUpdatePreferences.automaticDownloadsKey)
        #expect(!SparkleUpdatePreferences.automaticallyDownloadsUpdates(
            defaults: defaults,
            infoDictionary: [SparkleUpdatePreferences.automaticDownloadsKey: true]
        ))

        defaults.set(true, forKey: SparkleUpdatePreferences.automaticDownloadsKey)
        #expect(SparkleUpdatePreferences.automaticallyDownloadsUpdates(
            defaults: defaults,
            infoDictionary: [SparkleUpdatePreferences.automaticDownloadsKey: false]
        ))
    }

    @Test("automatically_download_updates setting persists through canonical settings executor")
    @MainActor
    func automaticDownloadSettingPersistsThroughCanonicalExecutor() async throws {
        let runtime = try RuntimePaths.resolve()
        let controller = MuesliController(runtime: runtime)
        let key = SparkleUpdatePreferences.automaticDownloadsKey
        let previousValue = UserDefaults.standard.object(forKey: key)
        defer {
            if let previousValue {
                UserDefaults.standard.set(previousValue, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }

        let offApplied = await controller.applySettingFromUI("automatically_download_updates", value: "off")
        #expect(offApplied)
        #expect(!controller.appState.automaticallyDownloadsUpdates)
        #expect(UserDefaults.standard.object(forKey: key) as? Bool == false)

        let onApplied = await controller.applySettingFromUI("automatically_download_updates", value: "on")
        #expect(onApplied)
        #expect(controller.appState.automaticallyDownloadsUpdates)
        #expect(UserDefaults.standard.object(forKey: key) as? Bool == true)
    }

    @Test("manual update checks wait until menu tracking ends")
    @MainActor
    func manualCheckWaitsForDefaultRunLoop() {
        var calls = 0
        SparkleUpdatePresentation.afterMenuTracking { calls += 1 }
        #expect(calls == 0)
        RunLoop.main.run(mode: .eventTracking, before: Date().addingTimeInterval(0.02))
        #expect(calls == 0)
        let deadline = Date().addingTimeInterval(1)
        while calls == 0, Date() < deadline {
            RunLoop.main.run(mode: .default, before: deadline)
        }
        #expect(calls == 1)
    }

    @Test("updater ownership uses the framework rather than window titles or class-name fragments")
    @MainActor
    func updaterWindowOwnership() {
        #expect(Bundle(for: SPUStandardUpdaterController.self) != Bundle.main)
        #expect(SparkleUpdatePresentation.belongsToSparkle(SPUStandardUpdaterController.self))
        #expect(!SparkleUpdatePresentation.belongsToSparkle(NSWindowController.self))
        let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let controller = NSWindowController(window: window)
        defer { controller.close() }
        for title in ["Update", "New version available", "Software Updater"] {
            window.title = title
            window.orderFront(nil)
            #expect(!SparkleUpdatePresentation.isUpdaterWindow(window))
        }
    }

    @Test("focus recovery stops at the first successful presentation")
    @MainActor
    func focusRecoveryStopsAfterSuccess() async {
        let recovery = SparkleUpdateFocusRecovery()
        var attempts = 0
        var delays: [UInt64] = []
        let task = recovery.start(sleep: { delays.append($0) }) {
            attempts += 1
            return attempts == 2
        }
        await task.value
        #expect(attempts == 2)
        #expect(delays == [80_000_000, 160_000_000])
    }

    @Test("focus recovery exhausts its bounded budget when no window appears")
    @MainActor
    func focusRecoveryIsBounded() async {
        let recovery = SparkleUpdateFocusRecovery()
        var attempts = 0
        var totalDelay: UInt64 = 0
        await recovery.start(sleep: { totalDelay += $0 }) {
            attempts += 1
            return false
        }.value
        #expect(attempts == 5)
        #expect(totalDelay == 2_500_000_000)
    }

    @Test("a new check cancels an older pending focus even if its sleep ignores cancellation")
    @MainActor
    func newerCheckCancelsOldFocus() async {
        let recovery = SparkleUpdateFocusRecovery()
        let sleeping = AsyncStream<Void>.makeStream()
        var resume: CheckedContinuation<Void, Never>?
        var oldAttempts = 0
        let old = recovery.start(sleep: { _ in
            await withCheckedContinuation { continuation in
                resume = continuation
                sleeping.continuation.yield(())
            }
        }) {
            oldAttempts += 1
            return true
        }
        for await _ in sleeping.stream { break }
        var newAttempts = 0
        await recovery.start(sleep: { _ in }) {
            newAttempts += 1
            return true
        }.value
        resume?.resume()
        await old.value
        #expect(oldAttempts == 0)
        #expect(newAttempts == 1)
    }

    @Test("Sparkle delegate cannot leave the About UI checking forever")
    func sparkleDelegateRestoresStaleCheckingState() throws {
        let source = try appDelegateSource()

        #expect(source.contains("private var updateCycleGeneration = 0"))
        #expect(source.contains("let restoreStatus = recoverableUpdateStatus(appState?.sparkleUpdateStatus ?? .idle)"))
        #expect(source.contains("finishUpdateCheck(with:"))
        #expect(source.contains("30_000_000_000"))
        #expect(source.contains("self.updateCycleGeneration == generation"))
        #expect(source.contains("guard case .checking = self.appState?.sparkleUpdateStatus else { return }"))
        #expect(source.contains("self.finishUpdateCheck(with: restoreStatus)"))
    }

    @Test("Sparkle delegate never blocks the main thread with NSAlert.runModal")
    func sparkleDelegateNeverCallsRunModal() throws {
        let source = try appDelegateSource()
        let sparkleSection = try sourceSection(
            in: source,
            from: "final class SparkleUpdateDelegate",
            to: "enum UpdateFailureGuidance"
        )

        #expect(!sparkleSection.contains(".runModal()"))
        #expect(!sparkleSection.contains("orderFrontRegardless()"))
        #expect(sparkleSection.contains("func showUpdateNotFoundWithError"))
        #expect(sparkleSection.contains("func showUpdaterError"))
    }

    private func muesliControllerSource() throws -> String {
        let testFileURL = URL(fileURLWithPath: #filePath)
        let packageRoot = testFileURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let controllerURL = packageRoot
            .appendingPathComponent("Sources")
            .appendingPathComponent("MuesliNativeApp")
            .appendingPathComponent("MuesliController.swift")
        return try String(contentsOf: controllerURL, encoding: .utf8)
    }

    private func appDelegateSource() throws -> String {
        let testFileURL = URL(fileURLWithPath: #filePath)
        let packageRoot = testFileURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let appDelegateURL = packageRoot
            .appendingPathComponent("Sources")
            .appendingPathComponent("MuesliNativeApp")
            .appendingPathComponent("AppDelegate.swift")
        return try String(contentsOf: appDelegateURL, encoding: .utf8)
    }

    private func aboutViewSource() throws -> String {
        let testFileURL = URL(fileURLWithPath: #filePath)
        let packageRoot = testFileURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let aboutViewURL = packageRoot
            .appendingPathComponent("Sources")
            .appendingPathComponent("MuesliNativeApp")
            .appendingPathComponent("AboutView.swift")
        return try String(contentsOf: aboutViewURL, encoding: .utf8)
    }

    private func statusBarControllerSource() throws -> String {
        let testFileURL = URL(fileURLWithPath: #filePath)
        let packageRoot = testFileURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let statusBarControllerURL = packageRoot
            .appendingPathComponent("Sources")
            .appendingPathComponent("MuesliNativeApp")
            .appendingPathComponent("StatusBarController.swift")
        return try String(contentsOf: statusBarControllerURL, encoding: .utf8)
    }

    private func sidebarViewSource() throws -> String {
        let testFileURL = URL(fileURLWithPath: #filePath)
        let packageRoot = testFileURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sidebarViewURL = packageRoot
            .appendingPathComponent("Sources")
            .appendingPathComponent("MuesliNativeApp")
            .appendingPathComponent("SidebarView.swift")
        return try String(contentsOf: sidebarViewURL, encoding: .utf8)
    }

    private func buildNativeAppScriptSource() throws -> String {
        let testFileURL = URL(fileURLWithPath: #filePath)
        let repoRoot = testFileURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let scriptURL = repoRoot
            .appendingPathComponent("scripts")
            .appendingPathComponent("build_native_app.sh")
        return try String(contentsOf: scriptURL, encoding: .utf8)
    }

    private func sourceSection(in source: String, from start: String, to end: String) throws -> String {
        guard let startRange = source.range(of: start),
              let endRange = source[startRange.upperBound...].range(of: end) else {
            throw TestFailure("Could not find source section from \(start) to \(end)")
        }
        return String(source[startRange.lowerBound..<endRange.lowerBound])
    }

    private func index(of needle: String, in haystack: String) throws -> String.Index {
        guard let range = haystack.range(of: needle) else {
            throw TestFailure("Could not find \(needle)")
        }
        return range.lowerBound
    }
}

@Suite("Sidebar hit areas")
struct SidebarHitAreaTests {
    @Test("primary sidebar rows use their full highlighted surface as the hit target")
    func primarySidebarRowsExpandBeforeApplyingHitShape() throws {
        let source = try sidebarViewSource()
        let sidebarItem = try sourceSection(
            in: source,
            from: "private func sidebarItem",
            to: "private var darkModeToggle"
        )

        #expect(sidebarItem.contains(".frame(maxWidth: .infinity, alignment: .leading)"))
        #expect(sidebarItem.contains(".background("))
        #expect(sidebarItem.contains(".contentShape(Rectangle())"))
        #expect(try index(of: ".frame(maxWidth: .infinity, alignment: .leading)", in: sidebarItem) <
            index(of: ".contentShape(Rectangle())", in: sidebarItem))
    }

    @Test("meeting filter rows use the full row width as the hit target")
    func meetingFilterRowsExpandBeforeApplyingHitShape() throws {
        let source = try sidebarViewSource()
        let meetingFilterRow = try sourceSection(
            in: source,
            from: "private func meetingFilterRow(",
            to: "private func folderRenameField"
        )

        #expect(meetingFilterRow.contains(".frame(maxWidth: .infinity, alignment: .leading)"))
        #expect(meetingFilterRow.contains(".modifier(SidebarRowFeedback(isSelected: isSelected))"))
        #expect(meetingFilterRow.contains(".contentShape(Rectangle())"))
        #expect(try index(of: ".frame(maxWidth: .infinity, alignment: .leading)", in: meetingFilterRow) <
            index(of: ".contentShape(Rectangle())", in: meetingFilterRow))
    }

    private func sidebarViewSource() throws -> String {
        let testFileURL = URL(fileURLWithPath: #filePath)
        let packageRoot = testFileURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sidebarViewURL = packageRoot
            .appendingPathComponent("Sources")
            .appendingPathComponent("MuesliNativeApp")
            .appendingPathComponent("SidebarView.swift")
        return try String(contentsOf: sidebarViewURL, encoding: .utf8)
    }

    private func sourceSection(in source: String, from start: String, to end: String) throws -> String {
        guard let startRange = source.range(of: start),
              let endRange = source[startRange.upperBound...].range(of: end) else {
            throw TestFailure("Could not find source section from \(start) to \(end)")
        }
        return String(source[startRange.lowerBound..<endRange.lowerBound])
    }

    private func index(of needle: String, in haystack: String) throws -> String.Index {
        guard let range = haystack.range(of: needle) else {
            throw TestFailure("Could not find \(needle)")
        }
        return range.lowerBound
    }
}

private struct TestFailure: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}
