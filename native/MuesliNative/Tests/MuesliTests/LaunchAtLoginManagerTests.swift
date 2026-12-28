import Foundation
import Testing
@testable import MuesliNativeApp

@Suite("Launch at login")
struct LaunchAtLoginManagerTests {
    @Test("startup reconciliation reflects actual enabled status when config is off")
    func startupReconciliationReflectsActualEnabledStatus() {
        var config = AppConfig()
        config.launchAtLogin = false
        let manager = FakeLaunchAtLoginManager(registrationState: .enabled)
        let coordinator = LaunchAtLoginCoordinator(manager: manager)

        let result = coordinator.reconcileOnStartup(config: config, state: manager.registrationState)

        #expect(result.error == nil)
        #expect(result.config.launchAtLogin)
        #expect(manager.requests.isEmpty)
    }

    @Test("startup reconciliation applies legacy saved enabled setting")
    func startupReconciliationAppliesLegacySavedEnabledSetting() {
        var config = AppConfig()
        config.launchAtLogin = true
        let manager = FakeLaunchAtLoginManager(registrationState: .disabled)
        let coordinator = LaunchAtLoginCoordinator(manager: manager)

        let result = coordinator.reconcileOnStartup(config: config, state: manager.registrationState)

        #expect(result.error == nil)
        #expect(result.config.launchAtLogin)
        #expect(manager.requests == [true])
    }

    @Test("setting launch at login delegates to backend and stores actual status")
    func settingLaunchAtLoginUsesBackendStatus() {
        var config = AppConfig()
        config.launchAtLogin = false
        let manager = FakeLaunchAtLoginManager(registrationState: .disabled)
        let coordinator = LaunchAtLoginCoordinator(manager: manager)

        let result = coordinator.setEnabled(true, config: config)

        #expect(result.error == nil)
        #expect(result.config.launchAtLogin)
        #expect(manager.requests == [true])
    }

    @Test("failed backend update rolls config back to actual status")
    func failedBackendUpdateRollsBackConfig() {
        var config = AppConfig()
        config.launchAtLogin = true
        let manager = FakeLaunchAtLoginManager(registrationState: .disabled)
        manager.errorToThrow = TestLaunchAtLoginError.denied
        let coordinator = LaunchAtLoginCoordinator(manager: manager)

        let result = coordinator.setEnabled(true, config: config)

        #expect(result.error != nil)
        #expect(result.config.launchAtLogin == false)
        #expect(manager.requests == [true])
    }

    @Test("requires approval stays requested instead of reverting to off")
    func requiresApprovalStaysRequested() {
        var config = AppConfig()
        config.launchAtLogin = false
        let manager = FakeLaunchAtLoginManager(registrationState: .disabled)
        manager.stateAfterSuccessfulSet = .requiresApproval
        let coordinator = LaunchAtLoginCoordinator(manager: manager)

        let result = coordinator.setEnabled(true, config: config)

        #expect(result.error == nil)
        #expect(result.registrationState == .requiresApproval)
        #expect(result.config.launchAtLogin)
        #expect(manager.requests == [true])
    }

    @Test("startup reconciliation reflects pending approval as requested")
    func startupReconciliationReflectsPendingApprovalAsRequested() {
        var config = AppConfig()
        config.launchAtLogin = false
        let manager = FakeLaunchAtLoginManager(registrationState: .requiresApproval)
        let coordinator = LaunchAtLoginCoordinator(manager: manager)

        let result = coordinator.reconcileOnStartup(config: config, state: manager.registrationState)

        #expect(result.error == nil)
        #expect(result.registrationState == .requiresApproval)
        #expect(result.config.launchAtLogin)
        #expect(manager.requests.isEmpty)
    }

    @Test("status refresh re-queries approval without re-registering")
    func statusRefreshRequeriesApprovalWithoutReregistering() {
        var config = AppConfig()
        config.launchAtLogin = true
        let manager = FakeLaunchAtLoginManager(registrationState: .enabled)
        let coordinator = LaunchAtLoginCoordinator(manager: manager)

        let result = coordinator.refreshStatus(config: config, state: manager.registrationState)

        #expect(result.error == nil)
        #expect(result.registrationState == .enabled)
        #expect(result.config.launchAtLogin)
        #expect(manager.requests.isEmpty)
    }

    @Test("status refresh reflects external disable")
    func statusRefreshReflectsExternalDisable() {
        var config = AppConfig()
        config.launchAtLogin = true
        let manager = FakeLaunchAtLoginManager(registrationState: .disabled)
        let coordinator = LaunchAtLoginCoordinator(manager: manager)

        let result = coordinator.refreshStatus(config: config, state: manager.registrationState)

        #expect(result.error == nil)
        #expect(result.registrationState == .disabled)
        #expect(result.config.launchAtLogin == false)
        #expect(manager.requests.isEmpty)
    }

    @Test("opening login item settings delegates to backend")
    func openLoginItemSettingsDelegatesToBackend() {
        let manager = FakeLaunchAtLoginManager(registrationState: .requiresApproval)
        let coordinator = LaunchAtLoginCoordinator(manager: manager)

        coordinator.openSystemSettingsLoginItems()

        #expect(manager.openedSettings)
    }
}

private enum TestLaunchAtLoginError: Error {
    case denied
}

private final class FakeLaunchAtLoginManager: LaunchAtLoginManaging, @unchecked Sendable {
    var registrationState: LaunchAtLoginRegistrationState
    var requests: [Bool] = []
    var errorToThrow: Error?
    var openedSettings = false
    var stateAfterSuccessfulSet: LaunchAtLoginRegistrationState?

    init(registrationState: LaunchAtLoginRegistrationState) {
        self.registrationState = registrationState
    }

    func setEnabled(_ enabled: Bool) throws {
        requests.append(enabled)
        if let errorToThrow {
            throw errorToThrow
        }
        registrationState = stateAfterSuccessfulSet ?? (enabled ? .enabled : .disabled)
    }

    func openSystemSettingsLoginItems() {
        openedSettings = true
    }
}

/// Answers status queries off the main thread, holding the first until released.
private final class SlowLaunchAtLoginManager: LaunchAtLoginManaging, @unchecked Sendable {
    private let lock = NSLock()
    private let release = DispatchSemaphore(value: 0)
    private var state: LaunchAtLoginRegistrationState
    private var requested: [Bool] = []
    private var queries = 0
    private var queriedOnMain = false

    init(state: LaunchAtLoginRegistrationState) { self.state = state }

    var requests: [Bool] { lock.withLock { requested } }
    var firstQueryStarted: Bool { lock.withLock { queries > 0 } }
    var firstQueryWasOnMain: Bool { lock.withLock { queriedOnMain } }
    func releaseFirstQuery() { release.signal() }

    var registrationState: LaunchAtLoginRegistrationState {
        let (isFirst, observed) = lock.withLock {
            queries += 1
            if queries == 1 { queriedOnMain = Thread.isMainThread }
            return (queries == 1, state)
        }
        // Bounded so a failed test cannot keep a pool thread for the rest of the run.
        if isFirst, !Thread.isMainThread { _ = release.wait(timeout: .now() + 180) }
        return observed
    }

    func setEnabled(_ enabled: Bool) throws {
        lock.withLock {
            requested.append(enabled)
            state = enabled ? .enabled : .disabled
        }
    }

    func openSystemSettingsLoginItems() {}
}

@MainActor
@Suite("Launch at login checks", .serialized)
struct LaunchAtLoginCheckTests {
    private func makeController(_ manager: SlowLaunchAtLoginManager, launchAtLogin: Bool) -> MuesliController {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-login-\(UUID().uuidString)", isDirectory: true)
        let configStore = makeTestConfigStore(supportDirectory: directory)
        var config = AppConfig()
        config.launchAtLogin = launchAtLogin
        configStore.save(config)
        return MuesliController(
            runtime: RuntimePaths(repoRoot: directory, menuIcon: nil, appIcon: nil, bundlePath: nil),
            configStore: configStore, launchAtLoginManager: manager)
    }

    private func waitForQuery(_ manager: SlowLaunchAtLoginManager) async throws {
        let deadline = ContinuousClock.now + .seconds(120)
        while !manager.firstQueryStarted {
            try #require(ContinuousClock.now < deadline, "the status query never started")
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    @Test("a check queries off the main thread and applies the status")
    func appliesExternalChange() async throws {
        let manager = SlowLaunchAtLoginManager(state: .enabled)
        let controller = makeController(manager, launchAtLogin: false)
        controller.refreshLaunchAtLoginState()
        try await waitForQuery(manager)
        #expect(!manager.firstQueryWasOnMain)
        #expect(!controller.config.launchAtLogin)
        manager.releaseFirstQuery()
        await controller.launchAtLoginCheck?.value
        #expect(controller.config.launchAtLogin)
        #expect(controller.appState.launchAtLoginRegistrationState == .enabled)
        #expect(manager.requests.isEmpty)
    }

    @Test("turning the setting off during the startup check does not register it again")
    func toggleOffWinsOverStartupCheck() async throws {
        let manager = SlowLaunchAtLoginManager(state: .disabled)
        let controller = makeController(manager, launchAtLogin: true)
        controller.syncLaunchAtLoginConfigWithSystem()
        try await waitForQuery(manager)
        controller.setLaunchAtLogin(false)
        manager.releaseFirstQuery()
        await controller.launchAtLoginCheck?.value
        #expect(manager.requests == [false])
        #expect(!controller.config.launchAtLogin)
        #expect(controller.appState.launchAtLoginRegistrationState == .disabled)
    }

    @Test("turning the setting on during a check is not undone by the older status")
    func toggleOnWinsOverRefresh() async throws {
        let manager = SlowLaunchAtLoginManager(state: .disabled)
        let controller = makeController(manager, launchAtLogin: false)
        controller.refreshLaunchAtLoginState()
        try await waitForQuery(manager)
        controller.setLaunchAtLogin(true)
        manager.releaseFirstQuery()
        await controller.launchAtLoginCheck?.value
        #expect(controller.config.launchAtLogin)
        #expect(controller.appState.launchAtLoginRegistrationState == .enabled)
    }

    @Test("a refresh during the startup check cannot discard the saved setting")
    func refreshWaitsForStartupCheck() async throws {
        let manager = SlowLaunchAtLoginManager(state: .disabled)
        let controller = makeController(manager, launchAtLogin: true)
        controller.syncLaunchAtLoginConfigWithSystem()
        controller.refreshLaunchAtLoginState()
        try await waitForQuery(manager)
        manager.releaseFirstQuery()
        await controller.launchAtLoginCheck?.value
        #expect(manager.requests == [true])
        #expect(controller.config.launchAtLogin)
    }
}
