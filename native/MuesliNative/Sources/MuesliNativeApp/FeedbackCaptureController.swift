import AppKit
import AVFoundation
import CoreAudio
import MuesliCore
import Observation
import ScreenCaptureKit

struct FeedbackCaptureAdmission {
    static func missingPermission(_ snapshot: InteractionPermissionSnapshot) -> String? {
        if !snapshot.screenRecording { return "Screen Recording" }
        if !snapshot.microphone { return "Microphone" }
        if !snapshot.accessibility { return "Accessibility" }
        if !snapshot.inputMonitoring { return "Input Monitoring" }
        return nil
    }
    static func mustFinish(start: Date, now: Date, original: FeedbackCaptureTarget,
                           current: FeedbackCaptureTarget?) -> Bool {
        now.timeIntervalSince(start) >= 600 || current?.displayId != original.displayId || current?.frame != original.frame
    }
}

/// One attempt owns its devices, files and clock journal through actual writer completion.
/// Native microphone commands share a queue, so cancellation cannot race a late start.
final class FeedbackCaptureAttempt: @unchecked Sendable {
    enum Phase { case preparing, recording, stopping }
    private var phase = Phase.preparing
    private var resourcesInstalled = false
    let target: FeedbackCaptureTarget
    let drawModifier: FeedbackCaptureDrawModifier
    let admittedAt: Date
    private var recordingStart: Date?
    let queue = DispatchQueue(label: "com.muesli.feedback-microphone", qos: .userInitiated)
    private let lock = NSRecursiveLock()
    private(set) var microphone: (any StreamingDictationRecording & MicrophoneCaptureReporting)?
    private var drainEndFrame: Int64?
    private var manifest: FeedbackCaptureManifest?
    private var writer: (any FeedbackCaptureAudioWriting)?
    private let makeAudioWriter: (URL) throws -> any FeedbackCaptureAudioWriting
    private(set) var video: ScreenVideoRecorder?
    @MainActor private var inputMonitor: FeedbackCaptureInputMonitor?
    private var lastSample: Date?
    private var power: Float = -160
    let store: FeedbackCaptureStore
    var onFailure: (@Sendable (String) -> Void)?

    init(target: FeedbackCaptureTarget, store: FeedbackCaptureStore, now: Date = Date(),
         makeAudioWriter: @escaping (URL) throws -> any FeedbackCaptureAudioWriting = { try MeetingRecordingWriter(destination: $0) },
         drawModifier: FeedbackCaptureDrawModifier = .shift) {
        self.target = target; self.store = store; admittedAt = now
        self.makeAudioWriter = makeAudioWriter; self.drawModifier = drawModifier
    }
    var isCurrent: Bool { lock.withLock { phase != .stopping } }
    var hasResources: Bool { lock.withLock { resourcesInstalled } }
    var startedAt: Date? { lock.withLock { recordingStart } }
    func didStart(at now: Date, frame: Int64 = MicrophoneCaptureAudio.frame(atHostTime: mach_absolute_time())) {
        let didStart = lock.withLock { () -> Bool in
            guard phase == .preparing else { return false }
            phase = .recording; recordingStart = now
            if manifest?.microphoneStartFrame == nil {
                manifest?.microphoneStartFrame = frame
                manifest?.alignClocks()
            }
            guard let origin = manifest?.microphoneStartFrame else { return false }
            writer?.setMicrophoneOrigin(at: origin)
            return true
        }
        guard didStart else { return }
        checkpointClocks()
    }
    static func temporaryDirectoryNames(identity: String = AppIdentity.supportDirectoryName) -> [String] {
        ["muesli-feedback-mic-" + identity, "muesli-feedback-mic-fallback-" + identity]
    }
    func prepareResources(device: AudioObjectID?) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do { try self.install(device: device); continuation.resume() }
                catch { continuation.resume(throwing: error) }
            }
        }
    }
    /// Close fresh admission immediately, but retain captured input through Finish
    /// until the microphone has drained its native and processing queues.
    func finishAdmission(through frame: Int64 = MicrophoneCaptureAudio.frame(atHostTime: mach_absolute_time())) {
        let recorder = lock.withLock {
            phase = .stopping; drainEndFrame = frame
            return video
        }
        recorder?.requestStop(at: CMTime(value: frame, timescale: 16_000))
    }
    private var stopDrainRange: Range<Int64>? {
        lock.withLock { drainEndFrame.map { 0..<max(0, $0) } }
    }
    func snapshot() -> FeedbackCaptureManifest? { lock.withLock { manifest } }
    func meter(now: Date) -> (Bool, Float) {
        lock.withLock { (FeedbackCapturePillState.microphoneIsDead(lastSample: lastSample, startedAt: recordingStart ?? admittedAt, now: now), power) }
    }
    /// Production installation runs on the device queue, after discovery admission.
    func install(device: AudioObjectID?, microphone suppliedMicrophone: (any StreamingDictationRecording & MicrophoneCaptureReporting)? = nil) throws {
        try lock.withLock {
            guard phase == .preparing, !resourcesInstalled else { throw CancellationError() }
            resourcesInstalled = true
        }
        let created = try store.begin(target: target)
        lock.withLock { manifest = created }
        let writer = try makeAudioWriter(store.mediaURL(id: created.id, path: "narration.wav"))
        lock.withLock { self.writer = writer }
        let video = ScreenVideoRecorder(url: try store.mediaURL(id: created.id, path: "recording.mp4"), feedbackCapture: true)
        lock.withLock { self.video = video }
        video.onFirstVideoFrame = { [weak self] frame in self?.videoBegan(frame) }
        if target.windowID != nil {
            video.onWindowLayout = { [weak self] videoMs, rect in
                self?.lock.withLock { self?.manifest?.windowLayouts.append(.init(videoMs: videoMs, rect: rect)) }
            }
        }
        video.onFailure = { [weak self] message in self?.onFailure?(message) }
        let mic: any StreamingDictationRecording & MicrophoneCaptureReporting = suppliedMicrophone ?? FallbackStreamingDictationRecorder(
            primary: AudioQueueInputRecorder(directoryName: Self.temporaryDirectoryNames()[0]),
            fallback: StreamingMicRecorder(directoryName: Self.temporaryDirectoryNames()[1],
                recoversFromInputConfigurationChanges: false, observesInputConfigurationChanges: false))
        mic.preferredInputDeviceID = device
        mic.shouldAdmitSamples = { [weak self] in self?.isCurrent == true }
        mic.nativeStopDrainRange = { [weak self] in self?.stopDrainRange }
        mic.onCapturedAudio = { [weak self] block in self?.receive(block) }
        mic.onRecordingFailed = { [weak self] error in self?.onFailure?(error.localizedDescription) }
        lock.withLock { microphone = mic }
        if !isCurrent, let cutoff = lock.withLock({ drainEndFrame }) {
            video.requestStop(at: CMTime(value: cutoff, timescale: 16_000))
        }
    }
    @MainActor func startInputMonitoring() throws {
        guard isCurrent, inputMonitor == nil, let id = snapshot()?.id else { return }
        let monitor = FeedbackCaptureInputMonitor(target: target, url: try store.mediaURL(id: id, path: "events.jsonl"),
            origin: { [weak self] in self?.snapshot()?.microphoneStartFrame },
            admitted: { [weak self] in self?.isCurrent == true },
            onFailure: { [weak self] in self?.addFailure(stage: "events", message: $0) },
            onGap: { [weak self] gap in self?.lock.withLock { self?.manifest?.inputGaps.append(gap) } }, modifier: drawModifier)
        inputMonitor = monitor; monitor.start()
    }
    @MainActor func stopInputMonitoring() {
        if let cutoff = lock.withLock({ drainEndFrame }) { inputMonitor?.stop(frame: cutoff) }
        else { inputMonitor?.stop() }
    }
    @MainActor func drainInput() async { await inputMonitor?.drain(); inputMonitor = nil }
    func startMicrophone() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                do {
                    guard isCurrent, let microphone else { throw CancellationError() }
                    try microphone.prepare()
                    guard isCurrent else { throw CancellationError() }
                    try microphone.start()
                    guard isCurrent else { throw CancellationError() }
                    continuation.resume()
                } catch { continuation.resume(throwing: error) }
            }
        }
    }
    func stopMicrophone() async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                let microphone = microphone
                if let url = microphone?.stop() { try? FileManager.default.removeItem(at: url) }
                microphone?.cancel()
                lock.withLock { drainEndFrame = nil }
                continuation.resume()
            }
        }
    }
    private func checkpointClocks() {
        queue.async { [self] in
            guard let manifest = snapshot() else { return }
            do { try store.checkpoint(manifest) }
            catch { addFailure(stage: "journal", message: error.localizedDescription); onFailure?(error.localizedDescription) }
        }
    }
    func drainJournal() async {
        await withCheckedContinuation { continuation in queue.async { continuation.resume() } }
    }
    private func videoBegan(_ frame: Int64) {
        lock.withLock { manifest?.videoStartFrame = frame; manifest?.alignClocks() }
        checkpointClocks()
    }
    func receive(_ incoming: MicrophoneCaptureAudio, now: Date = Date()) {
        guard incoming.admitted, !incoming.samples.isEmpty else { return }
        let admitted = lock.withLock { () -> (MicrophoneCaptureAudio, Bool)? in
            guard manifest != nil else { return nil }
            var block = incoming
            if phase == .stopping {
                guard let end = drainEndFrame, block.startFrame < end else { return nil }
                block.samples = Array(block.samples.prefix(Int(min(Int64(block.samples.count), end - block.startFrame))))
            }
            let first = manifest?.microphoneStartFrame == nil
            if first { manifest?.microphoneStartFrame = block.startFrame; manifest?.alignClocks() }
            return (block, first)
        }
        guard let (block, first) = admitted else { return }
        if first { checkpointClocks() }
        // Device callbacks drain before stop returns. Never hold the admission
        // lock across file I/O: Finish must establish its cutoff synchronously.
        do {
            try writer?.appendMicrophone(block.samples, startFrame: block.startFrame)
            video?.appendAudio(block.samples, microphone: true, startFrame: block.startFrame)
            let peak = block.samples.reduce(Float(0)) { max($0, abs(Float($1)) / 32768) }
            lock.withLock {
                lastSample = now; power = peak > 0 ? 20 * log10(peak) : -160
                let duration = max(manifest!.durationMs,
                    FeedbackCaptureManifest.milliseconds(frame: block.endFrame, origin: manifest!.microphoneStartFrame!))
                manifest?.durationMs = duration
            }
        } catch { onFailure?(error.localizedDescription) }
    }
    func finishAudio() {
        do {
            let hasAudio = try writer?.finishMicrophone() != nil
            if hasAudio { lock.withLock { manifest?.audio = "narration.wav" } }
            else { addFailure(stage: "audio", message: "No microphone samples were captured.") }
        } catch { addFailure(stage: "audio", message: error.localizedDescription) }
    }
    func finishVideo() async {
        guard let video else { return }
        let result: Result<Double, Error> = await withCheckedContinuation { continuation in
            video.onFinalizationResult = { result in continuation.resume(returning: result) }
            // The UI timeout must not retire the attempt's journal or release its files.
            Task { _ = try? await video.stop() }
        }
        lock.withLock {
            switch result {
            case .success(let seconds):
                manifest?.video = "recording.mp4"
                let duration = max(manifest!.durationMs, Int64(seconds * 1000) + (manifest?.videoOffsetMs ?? 0))
                manifest?.durationMs = duration
            case .failure(let error): manifest?.failures.append(.init(stage: "video", message: error.localizedDescription))
            }
        }
    }
    func addFailure(stage: String, message: String) {
        lock.withLock { manifest?.failures.append(.init(stage: stage, message: message)) }
    }
}

@MainActor @Observable
final class FeedbackCaptureController {
    private(set) var state: FeedbackCapturePillState?
    private(set) var ownsMicrophone = false
    private(set) var records: [FeedbackCaptureRecord] = []
    private(set) var retryingTranscriptionIDs: Set<String> = []
    private(set) var errorMessage: String?
    private(set) var latestID: String?
    private(set) var recoveryRevision: UInt64 = 0
    let store: FeedbackCaptureStore?
    var finalizer = FeedbackCaptureFinalizer()
    var onStateChanged: ((FeedbackCapturePillState?) -> Void)?
    var onCatalogChanged: (() -> Void)?
    /// Published only after the saved capture has finished processing and reloaded.
    var onCompleted: ((String, FeedbackCapturePillState) -> Void)?
    var onMicrophoneReleased: (() -> Void)?
    var onAdmissionReset: (() -> Void)?
    private var attempt: FeedbackCaptureAttempt?
    /// Stopping/finalizing attempts retain their files independently of the next recording.
    private var processingAttempts: Set<ObjectIdentifier> = []
    private var picker: (any FeedbackCaptureSelecting)?
    private var selectionStartedAt: Date?
    private let makePicker: @MainActor () -> any FeedbackCaptureSelecting
    private let usePicker: Bool
    private let selectionPermissions: @MainActor () -> InteractionPermissionSnapshot
    private var startTask: Task<Void, Never>?
    private var startupDeadline: Task<Void, Never>?
    private var dismissal: Task<Void, Never>?
    private var catalogRequestID: UInt64 = 0
    @ObservationIgnored nonisolated(unsafe) private var timer: Timer?
    @ObservationIgnored nonisolated(unsafe) private var observers: [NSObjectProtocol] = []
    private var windowController: FeedbackCaptureWindowController?
    private let pointerTarget: @MainActor () -> FeedbackCaptureTarget?
    private let currentDisplayTarget: @MainActor (FeedbackCaptureTarget) -> FeedbackCaptureTarget?
    private let prepareScreen: (@MainActor (FeedbackCaptureAttempt, AudioObjectID?) async throws -> Void)?
    private let startupTimeout: Duration
    private let waiterTimeout: Duration
    private let waiterNow: @MainActor () -> ContinuousClock.Instant
    private let waiterSleep: @MainActor () async -> Void
    private(set) var presentationID: UInt64 = 0
    private(set) var presentedCaptureID: String?
    private let dismissalDelay: Duration
    private let openCapture: (@MainActor (String?) -> Void)?
    private let now: () -> Date
    private let observeInput: Bool
    private let repairAudio: @Sendable (URL) throws -> Int64?
    var hasAttempt: Bool { attempt != nil || picker != nil || !processingAttempts.isEmpty }
    var admittedAt: Date? { attempt.flatMap { $0.isCurrent ? $0.admittedAt : nil } ?? selectionStartedAt }

    init(databaseURL: URL, supportDirectory: URL,
         pointerTarget: @escaping @MainActor () -> FeedbackCaptureTarget? = FeedbackCaptureController.pointerDisplayTarget,
         currentDisplayTarget: @escaping @MainActor (FeedbackCaptureTarget) -> FeedbackCaptureTarget? = FeedbackCaptureController.displayTarget,
         prepareScreen: (@MainActor (FeedbackCaptureAttempt, AudioObjectID?) async throws -> Void)? = nil,
         startupTimeout: Duration = .seconds(8), now: @escaping () -> Date = Date.init,
         observeSystem: Bool = true, dismissalDelay: Duration = .seconds(15),
         openCapture: (@MainActor (String?) -> Void)? = nil, waiterTimeout: Duration = .seconds(8),
         waiterNow: @escaping @MainActor () -> ContinuousClock.Instant = { .now },
         waiterSleep: @escaping @MainActor () async -> Void = { try? await Task.sleep(for: .milliseconds(10)) },
         repairAudio: @escaping @Sendable (URL) throws -> Int64? = { try WavWriter.repairIncrementalWAV(at: $0) },
         pickerFactory: (@MainActor () -> any FeedbackCaptureSelecting)? = nil,
         selectionPermissions: @escaping @MainActor () -> InteractionPermissionSnapshot = { .captureSystemSnapshot() }) {
        observeInput = observeSystem
        self.makePicker = pickerFactory ?? { FeedbackCapturePicker() }
        self.usePicker = prepareScreen == nil || pickerFactory != nil
        self.selectionPermissions = selectionPermissions
        self.repairAudio = repairAudio
        self.waiterTimeout = waiterTimeout
        self.waiterNow = waiterNow; self.waiterSleep = waiterSleep
        self.dismissalDelay = dismissalDelay; self.openCapture = openCapture
        self.pointerTarget = pointerTarget; self.currentDisplayTarget = currentDisplayTarget
        self.prepareScreen = prepareScreen; self.startupTimeout = startupTimeout; self.now = now
        do { store = try FeedbackCaptureStore(databaseURL: databaseURL, support: supportDirectory) }
        catch { store = nil; errorMessage = error.localizedDescription }
        guard observeSystem else { return }
        let stop: @Sendable (Notification) -> Void = { [weak self] _ in
            Task { @MainActor in self?.finish() }
        }
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main, using: stop))
        observers.append(DistributedNotificationCenter.default().addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main, using: stop))
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.checkLifetime() }
        })
    }
    deinit {
        timer?.invalidate()
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            DistributedNotificationCenter.default().removeObserver(observer)
        }
    }
    private var recoveryTask: Task<Void, Never>?
    func recover() async {
        if let recoveryTask { await recoveryTask.value; return }
        recoveryTask = Task { await resumeInterruptedCaptures() }
        await recoveryTask?.value
        recoveryTask = nil
        recoveryRevision &+= 1
    }
    private func resumeInterruptedCaptures() async {
        guard let store else { return }
        var presentation = presentationID
        do {
            let (pending, recoveryErrors) = try await Task.detached(priority: .utility) {
                var errors: [String] = []
                let pending = try store.recover(audioDuration: WavWriter.repairIncrementalWAV, videoDuration: Self.videoDuration) {
                    errors.append("\($0): \($1.localizedDescription)")
                }
                return (pending, errors)
            }.value
            var errors = recoveryErrors
            if !errors.isEmpty { errorMessage = errors.joined(separator: "\n") }
            await reload()
            for manifest in pending {
                do {
                    _ = try await finalizer.finish(manifest,
                        context: .init(store: store, finishPasteboardChangeCount: NSPasteboard.general.changeCount), completionState: .recovered)
                    if attempt == nil, presentationID == presentation {
                        latestID = manifest.id; present(.recovered, captureID: manifest.id)
                        presentation = presentationID
                    }
                } catch {
                    errors.append("\(manifest.id): \(error.localizedDescription)")
                    errorMessage = errors.joined(separator: "\n")
                }
                await Task.detached { store.release(id: manifest.id) }.value
                await reload()
            }
        } catch { errorMessage = error.localizedDescription }
    }
    nonisolated static func videoDuration(_ url: URL) throws -> Int64? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return VisualMemoryController.recoverableDuration(url).map { Int64($0 * 1000) }
    }
    static func target(screen: NSScreen, appName: String) -> FeedbackCaptureTarget? {
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
        let frame = CGDisplayBounds(number.uint32Value)
        return .init(displayId: number.uint32Value,
            frame: .init(x: frame.minX, y: frame.minY, width: frame.width, height: frame.height, scale: screen.backingScaleFactor), appName: appName)
    }
    static func pointerDisplayTarget() -> FeedbackCaptureTarget? {
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }) else { return nil }
        return target(screen: screen, appName: NSWorkspace.shared.frontmostApplication?.localizedName ?? "Screen")
    }
    static func displayTarget(_ original: FeedbackCaptureTarget) -> FeedbackCaptureTarget? {
        NSScreen.screens.compactMap { target(screen: $0, appName: original.appName) }.first { $0.displayId == original.displayId }
    }
    func start(permissions: InteractionPermissionSnapshot, busyActivity: String?, device: @escaping () -> AudioObjectID?,
               selectedTarget: FeedbackCaptureTarget? = nil, drawModifier: FeedbackCaptureDrawModifier = .shift) -> Bool {
        if let permission = FeedbackCaptureAdmission.missingPermission(permissions) {
            present(.blocked(permission: permission)); return false
        }
        guard attempt == nil, picker == nil else {
            if !ownsMicrophone { onStateChanged?(.busy(activity: "Wait for feedback processing")) }
            return false
        }
        if let busyActivity { present(.busy(activity: busyActivity)); return false }
        if usePicker, selectedTarget == nil {
            let picker = makePicker()
            self.picker = picker; selectionStartedAt = now(); ownsMicrophone = true
            picker.show { [weak self, weak picker] target in
                guard let self, self.picker === picker else { return }
                self.picker = nil; self.selectionStartedAt = nil; self.ownsMicrophone = false
                guard let target else {
                    self.present(nil); self.onAdmissionReset?(); self.onMicrophoneReleased?(); return
                }
                if !self.start(permissions: self.selectionPermissions(), busyActivity: nil, device: device, selectedTarget: target, drawModifier: drawModifier) {
                    self.onAdmissionReset?(); self.onMicrophoneReleased?()
                }
            }
            return true
        }
        guard let store, let target = selectedTarget ?? pointerTarget() else {
            present(.failed(stage: "Preparation", message: errorMessage ?? "Display unavailable", retainedMedia: false)); return false
        }
        let capture = FeedbackCaptureAttempt(target: target, store: store, now: now(), drawModifier: drawModifier)
        errorMessage = nil
        attempt = capture; ownsMicrophone = true; present(.preparing)
        ProductAnalytics.event(.vidshot, .started)
        capture.onFailure = { [weak self, weak capture] message in
            Task { @MainActor in
                guard let self, let capture, self.attempt === capture, capture.isCurrent else { return }
                capture.addFailure(stage: "recording", message: message); self.finish()
            }
        }
        startTask = Task { [weak self] in
            guard let self else { return }
            do {
                if let prepareScreen = self.prepareScreen {
                    try await prepareScreen(capture, device())
                } else {
                    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                    guard self.attempt === capture, capture.isCurrent else { return }
                    guard let display = content.displays.first(where: { $0.displayID == target.displayId }),
                          let ownApp = content.applications.first(where: { $0.processID == ProcessInfo.processInfo.processIdentifier }) else {
                        throw ScreenVideoRecorder.error("Cannot exclude Muesli from this display")
                    }
                    guard let current = self.currentTarget(capture), current.displayId == target.displayId,
                          current.frame == target.frame else { throw ScreenVideoRecorder.error("Display geometry changed") }
                    try await capture.prepareResources(device: device())
                    guard capture.isCurrent else { return }
                    let filter: SCContentFilter
                    let width: Int, height: Int
                    var sourceRect: CGRect?
                    if let windowID = target.windowID {
                        guard let window = content.windows.first(where: { $0.windowID == windowID }),
                              window.owningApplication?.processID != ProcessInfo.processInfo.processIdentifier else {
                            throw ScreenVideoRecorder.error("Selected window is no longer available")
                        }
                        filter = SCContentFilter(desktopIndependentWindow: window)
                        width = Int((window.frame.width * target.frame.scale).rounded())
                        height = Int((window.frame.height * target.frame.scale).rounded())
                    } else {
                        filter = SCContentFilter(display: display, excludingApplications: [ownApp], exceptingWindows: [])
                        if let region = target.region {
                            sourceRect = CGRect(x: region.x, y: region.y, width: region.width, height: region.height)
                            width = Int((region.width * Double(display.width) / target.frame.width).rounded())
                            height = Int((region.height * Double(display.height) / target.frame.height).rounded())
                        } else { width = display.width; height = display.height }
                    }
                    try await capture.video!.start(filter: filter, width: width, height: height, sourceRect: sourceRect)
                }
                guard self.attempt === capture, capture.isCurrent else { return }
                try await capture.startMicrophone()
                guard self.attempt === capture, capture.isCurrent else { return }
                capture.didStart(at: self.now()); self.startupDeadline?.cancel()
                if self.observeInput { try capture.startInputMonitoring() }
                self.present(.recording(seconds: 0, deadMicrophone: false))
                let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated { self?.checkLifetime() }
                }
                self.timer = timer
                RunLoop.main.add(timer, forMode: .common)
                // Native startup is complete; catalog I/O must not delay teardown.
                self.startTask = nil
                await self.reload()
            } catch {
                guard self.attempt === capture, capture.isCurrent else { return }
                capture.addFailure(stage: "preparation", message: error.localizedDescription)
                self.errorMessage = error.localizedDescription
                self.finish()
            }
        }
        startupDeadline = Task { [weak self] in
            try? await Task.sleep(for: self?.startupTimeout ?? .seconds(8))
            guard !Task.isCancelled, let self, self.attempt === capture, capture.isCurrent else { return }
            capture.addFailure(stage: "preparation", message: "Startup timed out")
            self.errorMessage = "Startup timed out"; self.finish()
            let id = capture.snapshot()?.id
            self.present(.failed(stage: "Preparation", message: "Startup timed out", retainedMedia: id != nil), captureID: id)
        }
        return true
    }
    private func currentTarget(_ capture: FeedbackCaptureAttempt) -> FeedbackCaptureTarget? {
        currentDisplayTarget(capture.target)
    }
    func checkLifetime() {
        guard let capture = attempt, capture.isCurrent else { return }
        let now = now()
        let start = capture.startedAt ?? now
        if FeedbackCaptureAdmission.mustFinish(start: start, now: now, original: capture.target, current: currentTarget(capture)) { finish(); return }
        guard state?.isRecording == true else { return }
        let seconds = Int(now.timeIntervalSince(start))
        let dead = capture.meter(now: now).0
        let next: FeedbackCapturePillState = .recording(seconds: seconds, deadMicrophone: dead)
        guard next != state else { return }
        present(next)
    }
    func discard() {
        guard state?.isRecording == true else { return }
        finish(discard: true)
    }
    func finish(discard: Bool = false) {
        if let picker { picker.cancel(); return }
        guard let capture = attempt, capture.isCurrent else { return }
        let changeCount = NSPasteboard.general.changeCount
        capture.finishAdmission(); capture.stopInputMonitoring(); onAdmissionReset?()
        var shouldDiscard = discard
        var discardError: String?
        if discard {
            do {
                guard let id = capture.snapshot()?.id else { throw ScreenVideoRecorder.error("Capture is unavailable") }
                try capture.store.markForDiscard(id: id)
            } catch {
                shouldDiscard = false
                let message = "Could not discard Vidshot: \(error.localizedDescription)"
                discardError = message
                capture.addFailure(stage: "discard", message: message)
            }
        }
        let discardRecorded = shouldDiscard
        timer?.invalidate(); timer = nil; startupDeadline?.cancel(); startTask?.cancel()
        // No native acquisition has begun: invalidate immediately. Discovery may
        // remain suspended, but its attempt can never install or start resources.
        guard capture.hasResources else {
            attempt = nil; startTask = nil; ownsMicrophone = false; onMicrophoneReleased?()
            present(.failed(stage: "Preparation", message: errorMessage ?? "No media captured", retainedMedia: false))
            return
        }
        present(.processing, captureID: capture.snapshot()?.id)
        if let discardError {
            present(.failed(stage: "Discard", message: discardError, retainedMedia: true), captureID: capture.snapshot()?.id)
        }
        let processingID = ObjectIdentifier(capture)
        processingAttempts.insert(processingID)
        let presentation = presentationID
        let pendingStart = startTask
        let microphoneStop = Task { [weak self] in
            await pendingStart?.value
            await capture.stopMicrophone()
            guard let self, self.attempt === capture else { return }
            self.attempt = nil; self.startTask = nil
            self.ownsMicrophone = false; self.onMicrophoneReleased?()
        }
        var selectedFinalizer = self.finalizer
        if discard && !discardRecorded {
            // A failed discard must not copy the retained capture to the clipboard.
            selectedFinalizer.stages.removeAll { $0.name == .copy }
        }
        let finalizer = selectedFinalizer
        let repairAudio = self.repairAudio
        Task { [weak self] in
            await microphoneStop.value
            await capture.drainInput()
            await Task.detached { capture.finishAudio() }.value
            await capture.finishVideo()
            await capture.drainJournal()
            guard let self else { return }
            defer { self.processingAttempts.remove(processingID) }
            guard let manifest = capture.snapshot() else {
                if self.presentationID == presentation {
                    self.present(.failed(stage: "Preparation", message: self.errorMessage ?? "No media captured", retainedMedia: false))
                }
                return
            }
            let id = manifest.id
            if !discardRecorded, self.presentationID == presentation { self.latestID = id }
            var completionNotice: FeedbackCapturePillState?
            do {
                let result = try await Task.detached { () throws -> (manifest: FeedbackCaptureManifest, retainsContent: Bool)? in
                    if discardRecorded {
                        try capture.store.finishDiscard(id: id); return nil
                    }
                    // Successful writers already established their media. Probe
                    // uncertain outputs independently, including partial failures.
                    return capture.store.reconcileMedia(manifest,
                        audioDuration: { manifest.audio == nil ? try repairAudio($0) : nil },
                        videoDuration: { manifest.video == nil ? try Self.videoDuration($0) : nil })
                }.value
                if let result {
                    let context = FeedbackCaptureFinalizer.Context(store: capture.store, finishPasteboardChangeCount: changeCount)
                    let completed = try await finalizer.finish(result.manifest, context: context)
                    let completedState = Self.completionState(completed, delivery: context.delivery.result,
                        retainsContent: result.retainsContent)
                    completionNotice = completedState
                    if self.presentationID == presentation {
                        self.present(completedState, captureID: id)
                    }
                } else if self.presentationID == presentation { self.present(nil) }
            } catch {
                let failure = FeedbackCapturePillState.failed(stage: "Saving", message: error.localizedDescription, retainedMedia: true)
                completionNotice = failure
                if self.presentationID == presentation {
                    self.errorMessage = error.localizedDescription
                    self.present(failure, captureID: id)
                }
            }
            await Task.detached { capture.store.release(id: id) }.value
            await self.reload()
            if let completionNotice { self.onCompleted?(id, completionNotice) }
        }
    }
    private func waitUntil(_ complete: () -> Bool) async -> Bool {
        let deadline = waiterNow().advanced(by: waiterTimeout)
        while !complete() {
            if Task.isCancelled || waiterNow() >= deadline { return false }
            await waiterSleep()
        }
        return true
    }
    /// Deadlines release callers only; actual teardown owns the microphone and files.
    @discardableResult func finishAndReleaseMicrophone() async -> Bool {
        finish()
        let released = await waitUntil { !ownsMicrophone }
        if !released { errorMessage = "Microphone teardown timed out" }
        return released
    }
    @discardableResult func shutdown() async -> Bool {
        finish()
        let completed = await waitUntil { attempt == nil && processingAttempts.isEmpty && recoveryTask == nil }
        if !completed { errorMessage = "Feedback finalization timed out" }
        return completed
    }
    @discardableResult func reload(requestedID: String? = nil) async -> Bool {
        guard let store else { return false }
        catalogRequestID &+= 1
        let request = catalogRequestID
        do {
            let loaded = try await Task.detached {
                var records = try store.list()
                if let requestedID, let record = try store.get(id: requestedID) {
                    records.removeAll { $0.id == requestedID }; records.insert(record, at: 0)
                }
                return records
            }.value
            guard catalogRequestID == request else { return false }
            records = loaded; onCatalogChanged?(); return true
        } catch {
            if catalogRequestID == request { errorMessage = error.localizedDescription }
            return false
        }
    }
    func open(id: String? = nil) {
        let requested = id ?? presentedCaptureID ?? latestID
        if let openCapture { openCapture(requested); return }
        Task {
            guard await reload(requestedID: requested) else { return }
            if windowController == nil { windowController = FeedbackCaptureWindowController(controller: self) }
            windowController?.show(id: requested)
        }
    }
    /// Retry in place, using the same local transcription stage as initial capture.
    /// The expensive work holds no storage lock; commit rechecks the exact source.
    func retryTranscription(id: String) async throws {
        guard let store, !retryingTranscriptionIDs.contains(id), !store.isActive(id: id),
              let stage = finalizer.stages.first(where: { $0.name == .transcribe }) else {
            throw ScreenVideoRecorder.error("This Vidshot cannot be transcribed right now.")
        }
        retryingTranscriptionIDs.insert(id)
        defer { retryingTranscriptionIDs.remove(id) }
        let original = try await Task.detached(priority: .utility) { try store.manifest(id: id) }.value
        guard original.audio != nil, original.transcript == nil || original.transcript?.missing != nil else {
            throw ScreenVideoRecorder.error("No failed narration is available to retry.")
        }
        var updated = original
        updated.transcript = nil
        updated.failures.removeAll { $0.stage == "transcribe" }
        let context = FeedbackCaptureFinalizer.Context(store: store, finishPasteboardChangeCount: NSPasteboard.general.changeCount)
        try await stage.run(&updated, context)
        try Task.checkCancellation()
        guard let transcript = updated.transcript, transcript.missing == nil,
              !transcript.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ScreenVideoRecorder.error(updated.transcript?.missing?.reason ?? "No text was recognized. The narration is still available.")
        }
        FeedbackCaptureContext.reassignNarration(&updated, transcript: transcript)
        let final = updated
        let worker = Task.detached(priority: .utility) {
            try Task.checkCancellation()
            return try store.withExistingBundleMutation(id: id) { _ in
                guard try store.manifest(id: id) == original else { throw ScreenVideoRecorder.error("The Vidshot changed while transcribing. Try again.") }
                try Task.checkCancellation()
                let summary = FeedbackCaptureContext.summary(final, bundle: try store.bundleURL(id: id))
                try Data(summary.utf8).write(to: store.mediaURL(id: id, path: "summary.md"), options: .atomic)
                try store.publish(final)
                return true
            } ?? false
        }
        let saved = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
        guard saved else { throw ScreenVideoRecorder.error("This Vidshot is no longer available.") }
        _ = await finalizer.discardRedundantAudioIfSafe(final, store: store)
        recoveryRevision &+= 1
        await reload()
    }
    func delete(id: String) async throws {
        guard !retryingTranscriptionIDs.contains(id) else { throw ScreenVideoRecorder.error("Transcription is still in progress.") }
        if let store { try await Task.detached { try store.delete(id: id) }.value }
        await reload()
        if latestID == id { latestID = records.first?.id }
        if presentedCaptureID == id { present(nil) }
    }
    static func completionState(_ manifest: FeedbackCaptureManifest, delivery: FeedbackCaptureDelivery.Result?,
                                retainsContent: Bool) -> FeedbackCapturePillState {
        if let delivery {
            var partial: [String] = []
            for failure in manifest.failures where failure.stage != "copy" {
                let name = failure.stage == "transcribe" ? "no transcript"
                    : ["keyframes", "render"].contains(failure.stage) ? "frames failed" : "\(failure.stage) failed"
                if !partial.contains(name) { partial.append(name) }
            }
            let detail = partial.isEmpty ? nil : partial.joined(separator: ", ")
            switch delivery {
            case .copied: return .copied(partial: detail)
            case .skipped: return .readyToCopy(partial: detail)
            case .failed:
                return .failed(stage: "Copy", message: manifest.failures.last { $0.stage == "copy" }?.message ?? "Cannot copy feedback summary", retainedMedia: true)
            }
        }
        if let failure = manifest.failures.first {
            return .failed(stage: failure.stage, message: failure.message,
                retainedMedia: retainsContent || manifest.audio != nil || manifest.video != nil || (!manifest.events.isEmpty || !manifest.strokes.isEmpty))
        }
        return manifest.state == .ready ? .ready : .failed(stage: "Recording", message: "No media captured", retainedMedia: false)
    }
    func copy(id: String, expectedPresentationID: UInt64? = nil, pasteboard: NSPasteboard = .general,
              video: Bool = false, imageOnly: Bool = false, videoAndContextFiles: Bool = false) async -> FeedbackCaptureDelivery.Result {
        guard let store else { return .failed }
        if let expectedPresentationID, presentationID != expectedPresentationID { return .skipped }
        let request = presentationID
        do {
            let payload = try await Task.detached(priority: .utility) { () -> (String, Data?, URL?) in
                let summaryURL = try store.mediaURL(id: id, path: "summary.md")
                let savedSummary = imageOnly ? ((try? String(contentsOf: summaryURL, encoding: .utf8)) ?? "")
                                        : try String(contentsOf: summaryURL, encoding: .utf8)
                let summary = FeedbackCaptureContext.clipboardSummary(savedSummary, bundle: try store.bundleURL(id: id))
                let manifest = try? store.manifest(id: id)
                if video || videoAndContextFiles {
                    guard let path = manifest?.video, let url = try? store.mediaURL(id: id, path: path),
                          FileManager.default.fileExists(atPath: url.path) else { throw ScreenVideoRecorder.error("Video unavailable") }
                    return (summary, nil, url)
                }
                let image = manifest?.contactSheet.flatMap { path -> Data? in
                    guard let url = try? store.mediaURL(id: id, path: path) else { return nil }
                    return try? Data(contentsOf: url)
                }
                return (summary, image, nil)
            }.value
            guard !Task.isCancelled else { return .skipped }
            if let expectedPresentationID, presentationID != expectedPresentationID { return .skipped }
            let result: FeedbackCaptureDelivery.Result
            if videoAndContextFiles {
                guard let videoURL = payload.2 else { throw ScreenVideoRecorder.error("Video unavailable") }
                let contextURL = try store.mediaURL(id: id, path: "summary.md")
                result = FeedbackCaptureDelivery.writeVideoAndContextFiles(video: videoURL, context: contextURL, to: pasteboard)
            } else if imageOnly {
                guard let image = payload.1 else { throw ScreenVideoRecorder.error("Frames unavailable") }
                result = FeedbackCaptureDelivery.writeImage(image, to: pasteboard)
            } else {
                result = FeedbackCaptureDelivery.write(payload.0, image: payload.1, video: payload.2, to: pasteboard)
            }
            if presentationID == request, presentedCaptureID == id, state?.isComplete == true {
                if result == .copied {
                    let manifest = try? await Task.detached { try store.manifest(id: id) }.value
                    guard presentationID == request else { return result }
                    if let manifest { present(Self.completionState(manifest, delivery: result, retainsContent: true), captureID: id) }
                    else { present(.copied(partial: nil), captureID: id) }
                } else { present(.failed(stage: "Copy", message: "Cannot copy feedback summary", retainedMedia: true), captureID: id) }
            }
            return result
        } catch {
            if !Task.isCancelled, presentationID == request { errorMessage = "Copy: " + error.localizedDescription }
            return Task.isCancelled ? .skipped : .failed
        }
    }
    func powerLevel() -> Float { attempt?.meter(now: Date()).1 ?? -160 }
    func dismissCompletion(expectedPresentationID: UInt64) {
        guard presentationID == expectedPresentationID, state?.isComplete == true else { return }
        present(nil)
    }
    private func present(_ state: FeedbackCapturePillState?, captureID: String? = nil) {
        dismissal?.cancel(); dismissal = nil; presentationID &+= 1
        presentedCaptureID = captureID
        let identity = presentationID
        self.state = state; onStateChanged?(state)
        let delay: Duration
        if state?.isComplete == true { delay = dismissalDelay }
        else if case .busy = state { delay = .seconds(25) }
        else { return }
        dismissal = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, self?.presentationID == identity else { return }
            self?.present(nil)
        }
    }
}
