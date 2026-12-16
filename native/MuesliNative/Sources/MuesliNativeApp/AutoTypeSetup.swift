import AppKit
import Carbon
import Foundation
import MuesliCore

struct AutoTypeModelDeletionPlan: Equatable {
    /// Another downloaded model to switch `autoTypeModel` to when deleting the selected model.
    let fallbackModel: AutoTypeModel?
    /// Whether AutoType must be turned off because the selected model is being deleted with no downloaded fallback.
    let shouldTurnOffAutoType: Bool

    static func plan(
        deleting model: AutoTypeModel,
        selectedModel: AutoTypeModel,
        autoTypeState: AutoTypeSetup.State,
        downloadedModels: Set<AutoTypeModel>
    ) -> Self {
        guard model == selectedModel else {
            return Self(fallbackModel: nil, shouldTurnOffAutoType: false)
        }
        let fallback = AutoTypeModel.allCases.first { $0 != model && downloadedModels.contains($0) }
        return Self(
            fallbackModel: fallback,
            shouldTurnOffAutoType: fallback == nil && autoTypeState != .off
        )
    }
}

/// Turning AutoType on and off. "On" means the AutoType input source is the active one.
///
/// macOS won't let an app add an input source to the user's list: enabling from code isn't
/// persisted, and selecting a source that hasn't been added fails. Once the user has added it,
/// selecting it from code works. So turning on tries to select it; if that fails, Muesli opens
/// Keyboard settings with a guide and keeps retrying, which succeeds the moment it's been added.
@MainActor
final class AutoTypeSetup: ObservableObject {
    static let shared = AutoTypeSetup()

    enum State: Equatable {
        case off
        case on
        /// Waiting for the user to add the input source in System Settings.
        case addingInputSource
    }

    @Published private(set) var state: State = .off
    /// Guidance that took long enough to suggest the input-source cache needs a re-login.
    @Published private(set) var suggestsRelogin = false

    /// A typeahead model on this Mac. Turning AutoType on downloads the selected one when it's
    /// missing; the Models tab downloads, selects and deletes any of them.
    enum ModelState: Equatable {
        case ready
        case missing
        /// Not downloadable yet: the 4-bit conversion has no published, pinned home.
        case unavailable
        case downloading(Double)
        case failed(String)
    }
    /// Set by MuesliController: the model the user selected.
    var selectedModel: () -> AutoTypeModel = { .defaultModel }
    /// Set by MuesliController: refreshes shared `SettingsModelAvailability` after downloads settle.
    var onModelsChanged: () -> Void = {}
    @Published private(set) var modelStates: [AutoTypeModel: ModelState] = Dictionary(
        uniqueKeysWithValues: AutoTypeModel.allCases.map { ($0, AutoTypeSetup.diskState($0)) })
    private var modelDownloads: [AutoTypeModel: Task<Void, Never>] = [:]
    private var deletingModels: Set<AutoTypeModel> = []
    /// The shared downloader's latest progress per model (phase, file, speed, time left), for the
    /// same progress view the other model cards use.
    @Published private(set) var downloadSnapshots: [AutoTypeModel: ModelDownloadProgress] = [:]

    /// The selected model's state, for Settings.
    var modelState: ModelState { state(of: selectedModel()) }

    /// All AutoType models whose cached state is ready on this Mac.
    var downloadedModels: [AutoTypeModel] { AutoTypeModel.allCases.filter { state(of: $0) == .ready } }

    func state(of model: AutoTypeModel) -> ModelState { modelStates[model] ?? Self.diskState(model) }

    private static func diskState(_ model: AutoTypeModel) -> ModelState {
        model.isDownloaded ? .ready : (model.release == nil ? .unavailable : .missing)
    }

    /// The build includes the input method (bundled by default; see `MUESLI_INCLUDE_AUTOTYPE` in
    /// build_native_app.sh). Availability does not select or enable the input source.
    static var isAvailable: Bool { FileManager.default.fileExists(atPath: embeddedInputMethodURL.path) }
    nonisolated static var embeddedInputMethodURL: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Library/Input Methods/MuesliCotypist.app")
    }

    static var inputModeID: String { (Bundle.main.bundleIdentifier ?? "com.muesli.app") + ".inputmethod.Cotypist.en" }
    static var displayName: String { "\(AppIdentity.displayName) AutoType" }

    private static let previousSourceKey = "cotypistPreviousInputSourceID"
    private static let keyboardSettingsURL = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension")!
    private static let retryInterval: TimeInterval = 0.5
    private static let reloginHintAfter: TimeInterval = 60
    private static let giveUpAfter: TimeInterval = 300

    private let guide = AutoTypeSetupGuideController()
    private var retryTimer: Timer?
    private var guidanceStartedAt: Date?
    private var selectionObserver: NSObjectProtocol?

    private init() {
        // Track switches made elsewhere (the input menu, ⌃Space) so the toggle stays truthful.
        selectionObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        refresh()
    }

    /// The Settings toggle (and voice). The model is loaded and freed here, not when the keyboard
    /// is switched: a quick switch away and back keeps suggestions instant.
    func setOn(_ on: Bool) {
        on ? turnOn() : turnOff()
        AutoTypeService.shared.autoTypeToggled(on: on)
    }

    func turnOn() {
        rememberPreviousSource()
        if Self.selectAutoType() {
            finishGuidance()
            state = .on
            return
        }
        startGuidance()
    }

    func turnOff() {
        finishGuidance()
        if Self.currentSourceID() == Self.inputModeID {
            let previous = UserDefaults.standard.string(forKey: Self.previousSourceKey)
            if !(previous.map(Self.select) ?? false) {
                // Fall back to the keyboard layout macOS uses for plain ASCII typing.
                if let layout = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue() {
                    TISSelectInputSource(layout)
                }
            }
        }
        refresh()
    }

    /// Re-opens Keyboard settings and the guide while waiting for the input source to be added.
    func showGuide() {
        guard state == .addingInputSource else { return }
        NSWorkspace.shared.open(Self.keyboardSettingsURL)
        guide.show(inputSourceName: Self.displayName, suggestsRelogin: suggestsRelogin)
    }

    private func refresh() {
        if Self.currentSourceID() == Self.inputModeID {
            finishGuidance()
            state = .on
        } else if state != .addingInputSource {
            state = .off
        }
    }

    // MARK: - Model

    /// Downloads a model through the shared, resumable, SHA-256-verified downloader.
    func download(_ model: AutoTypeModel) {
        guard Self.isAvailable, modelDownloads[model] == nil, !deletingModels.contains(model) else { return }
        guard !model.isDownloaded else { modelStates[model] = .ready; return }
        guard let release = model.release else { modelStates[model] = .unavailable; return }
        modelStates[model] = .downloading(0)
        let analytics = AnalyticsAttempt(.model_setup, fields: [.stage: .download], model: .catalog(provider: "local", model: model.rawValue))
        modelDownloads[model] = Task { @MainActor [weak self] in
            defer {
                analytics.finish(Task.isCancelled ? .cancelled : .failed)
                self?.onModelsChanged()
            }
            do {
                // Pause cancels this task; with no one left observing, the transfer itself stops
                // (the partial download is kept for resuming).
                try await ModelDownloadCoordinator.shared.download(
                    release.manifest(id: model.downloadID), to: model.directory, cancelWhenUnobserved: true
                ) { progress in
                    let fraction = progress.fractionCompleted ?? 0
                    Task { @MainActor in
                        guard case .downloading = self?.modelStates[model] else { return }
                        self?.modelStates[model] = .downloading(fraction)
                        self?.downloadSnapshots[model] = progress
                    }
                }
                if model.isDownloaded { analytics.finish(.success) }
                self?.modelStates[model] = model.isDownloaded ? .ready : .failed("The download didn't complete.")
            } catch is CancellationError {
                self?.modelStates[model] = Self.diskState(model)
            } catch {
                self?.modelStates[model] = .failed(error.localizedDescription)
            }
            self?.modelDownloads[model] = nil
            self?.downloadSnapshots[model] = nil
        }
    }

    func cancelDownload(_ model: AutoTypeModel) {
        modelDownloads[model]?.cancel()
    }

    /// Removes a model's files off the main actor, cancelling any in-flight download first.
    /// Any model — including the selected one — can be deleted; callers handle switching to a
    /// fallback or turning AutoType off before removing files.
    func deleteFiles(for model: AutoTypeModel) async throws {
        guard !deletingModels.contains(model) else { return }
        deletingModels.insert(model)
        defer {
            deletingModels.remove(model)
            modelStates[model] = Self.diskState(model)
            downloadSnapshots[model] = nil
        }
        let downloadTask = modelDownloads[model]
        downloadTask?.cancel()
        await downloadTask?.value
        await ModelDownloadCoordinator.shared.cancelAndWait(modelID: model.downloadID)
        let directory = model.directory
        try await Task.detached(priority: .userInitiated) {
            try Self.removeDirectoryIfPresent(at: directory, fileManager: .default)
        }.value
    }

    nonisolated static func removeDirectoryIfPresent(at url: URL, fileManager: FileManager = .default) throws {
        guard fileManager.fileExists(atPath: url.path) else { return }
        try fileManager.removeItem(at: url)
    }

    // MARK: - Guidance

    private func startGuidance() {
        state = .addingInputSource
        suggestsRelogin = false
        guidanceStartedAt = Date()
        NSWorkspace.shared.open(Self.keyboardSettingsURL)
        guide.onClose = { [weak self] in self?.cancelGuidance() }
        guide.show(inputSourceName: Self.displayName, suggestsRelogin: false)
        retryTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: Self.retryInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.retrySelection() }
        }
        RunLoop.main.add(timer, forMode: .common)
        retryTimer = timer
    }

    /// Selecting fails until the input source has been added; the first success completes setup.
    private func retrySelection() {
        guard state == .addingInputSource, let startedAt = guidanceStartedAt else { return }
        if Self.selectAutoType() {
            finishGuidance()
            state = .on
            return
        }
        let waited = Date().timeIntervalSince(startedAt)
        if waited > Self.giveUpAfter {
            cancelGuidance()
        } else if waited > Self.reloginHintAfter && !suggestsRelogin {
            // A newly installed input method can be missing from Settings until macOS rebuilds
            // its input-source cache, which happens at login.
            suggestsRelogin = true
            guide.show(inputSourceName: Self.displayName, suggestsRelogin: true)
        }
    }

    private func cancelGuidance() {
        finishGuidance()
        refresh()
    }

    private func finishGuidance() {
        retryTimer?.invalidate()
        retryTimer = nil
        guidanceStartedAt = nil
        guide.dismiss()
        if state == .addingInputSource { state = .off }
    }

    // MARK: - Text Input Sources

    private func rememberPreviousSource() {
        guard let current = Self.currentSourceID(), current != Self.inputModeID else { return }
        UserDefaults.standard.set(current, forKey: Self.previousSourceKey)
    }

    private static func selectAutoType() -> Bool { select(inputModeID) }

    @discardableResult
    private static func select(_ sourceID: String) -> Bool {
        let filter = [kTISPropertyInputSourceID as String: sourceID] as CFDictionary
        guard let sources = TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource],
              let source = sources.first else { return false }
        return TISSelectInputSource(source) == noErr && currentSourceID() == sourceID
    }

    static func currentSourceID() -> String? {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let id = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return nil }
        return Unmanaged<CFString>.fromOpaque(id).takeUnretainedValue() as String
    }
}
