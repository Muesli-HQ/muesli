import AppKit
import Sparkle

enum SparkleUpdatePreferences {
    static let automaticDownloadsKey = "SUAutomaticallyUpdate"

    static func automaticallyDownloadsUpdates(
        defaults: UserDefaults = .standard,
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary
    ) -> Bool {
        if defaults.object(forKey: automaticDownloadsKey) != nil {
            return defaults.bool(forKey: automaticDownloadsKey)
        }
        if let plistValue = infoDictionary?[automaticDownloadsKey] as? Bool {
            return plistValue
        }
        return true
    }

    static func isAutomaticDownloadsManaged(defaults: UserDefaults = .standard) -> Bool {
        defaults.objectIsForced(forKey: automaticDownloadsKey)
    }
}

struct SparklePendingUpdateMenuItem: Equatable {
    let title: String
    let symbolName: String
    let isEnabled: Bool
    let isRestart: Bool
}

@MainActor
enum SparkleUpdatePresentation {
    static func formattedVersion(_ version: String) -> String {
        let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            return trimmed
        }
        return "v\(trimmed)"
    }

    static func showsStatusBarUpdateBadge(for status: SparkleUpdateStatus) -> Bool {
        switch status {
        case .available, .downloading, .downloaded, .preparing, .readyToRestart:
            return true
        case .idle, .checking, .busy, .installing, .upToDate, .disabled, .failed:
            return false
        }
    }

    static func pendingMenuItem(for status: SparkleUpdateStatus) -> SparklePendingUpdateMenuItem? {
        switch status {
        case .readyToRestart(let version):
            return SparklePendingUpdateMenuItem(
                title: "Restart to Update (\(formattedVersion(version)))",
                symbolName: "arrow.up.circle.fill",
                isEnabled: true,
                isRestart: true
            )
        case .available(let version):
            return SparklePendingUpdateMenuItem(
                title: "Update Available (\(formattedVersion(version)))…",
                symbolName: "arrow.up.circle.fill",
                isEnabled: true,
                isRestart: false
            )
        case .downloaded(let version):
            return SparklePendingUpdateMenuItem(
                title: "Install Update (\(formattedVersion(version)))…",
                symbolName: "arrow.up.circle.fill",
                isEnabled: true,
                isRestart: false
            )
        case .preparing(let version):
            let suffix = version.isEmpty ? "" : " (\(formattedVersion(version)))"
            return SparklePendingUpdateMenuItem(
                title: "Preparing Update\(suffix)…",
                symbolName: "arrow.up.circle",
                isEnabled: false,
                isRestart: false
            )
        case .downloading(let version, let progress):
            let suffix: String
            if let progress {
                let percent = Int((max(0, min(1, progress)) * 100).rounded())
                suffix = " (\(formattedVersion(version)) — \(percent)%)"
            } else if !version.isEmpty {
                suffix = " (\(formattedVersion(version)))"
            } else {
                suffix = ""
            }
            return SparklePendingUpdateMenuItem(
                title: "Downloading Update\(suffix)…",
                symbolName: "arrow.up.circle",
                isEnabled: false,
                isRestart: false
            )
        case .idle, .checking, .busy, .installing, .upToDate, .disabled, .failed:
            return nil
        }
    }

    static func afterMenuTracking(_ action: @escaping @MainActor @Sendable () -> Void) {
        // Unlike dispatching to the main queue, a default-mode block cannot
        // run inside NSMenu's event-tracking loop.
        RunLoop.main.perform(inModes: [.default]) {
            MainActor.assumeIsolated { action() }
        }
    }

    static func belongsToSparkle(_ type: AnyClass) -> Bool {
        let sparkleBundle = Bundle(for: SPUStandardUpdaterController.self)
        // Fail closed if a future static linkage resolves Sparkle to the app.
        return sparkleBundle != Bundle.main && Bundle(for: type) == sparkleBundle
    }

    static func isUpdaterWindow(_ window: NSWindow) -> Bool {
        guard window.isVisible || window.isMiniaturized else { return false }
        // Sparkle uses standard AppKit window classes for some dialogs, but
        // their window controllers belong to Sparkle. Never match app titles.
        return belongsToSparkle(type(of: window)) || window.windowController.map {
            belongsToSparkle(type(of: $0))
        } == true
    }

    static func bringToFront(_ window: NSWindow) {
        // Ensure a Sparkle dialog previously shown on another Space moves onto
        // the user's current Space instead of staying stranded off-screen.
        window.collectionBehavior.insert(.moveToActiveSpace)
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        window.makeKeyAndOrderFront(nil)
    }
}

/// One bounded recovery attempt per manual check. Once presented, the user's
/// subsequent focus/minimize choices take precedence over recovery.
@MainActor
final class SparkleUpdateFocusRecovery {
    private var task: Task<Void, Never>?

    func cancel() {
        task?.cancel()
        task = nil
    }

    @discardableResult
    func start(
        sleep: @escaping @MainActor (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) },
        focus: @escaping @MainActor () -> Bool
    ) -> Task<Void, Never> {
        cancel()
        let next = Task { @MainActor in
            // Relative intervals preserve the original 80ms–2.5s retry window.
            for delay: UInt64 in [80_000_000, 160_000_000, 360_000_000, 600_000_000, 1_300_000_000] {
                do { try await sleep(delay) }
                catch { return }
                guard !Task.isCancelled else { return }
                if focus() { return }
            }
        }
        task = next
        return next
    }

    deinit { task?.cancel() }
}
