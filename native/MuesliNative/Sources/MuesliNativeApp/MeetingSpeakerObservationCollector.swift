import AppKit
import CoreGraphics
import Foundation
import MuesliCore
import os
import ScreenCaptureKit
import Vision

/// One line of CPU-only Vision OCR output in normalized Vision bottom-left coordinates.
struct OCRTextObservation: Equatable, Sendable {
    let text: String
    let normalizedBox: CGRect
    let confidence: Float

    init(text: String, normalizedBox: CGRect, confidence: Float) {
        self.text = text
        self.normalizedBox = normalizedBox
        self.confidence = confidence
    }
}

/// Bounded visual observation captured from the active call window during a meeting.
/// Retains only lightweight structured nameplates — never raw `CGImage` bitmaps.
struct CapturedSpeakerFrame: Equatable, Sendable {
    let meetingOffsetSeconds: TimeInterval
    let epochID: Int
    let platform: MeetingCandidate.Platform?
    let nameplates: [DetectedNameplate]
    let ocrLineCount: Int

    init(
        meetingOffsetSeconds: TimeInterval,
        epochID: Int,
        platform: MeetingCandidate.Platform?,
        nameplates: [DetectedNameplate],
        ocrLineCount: Int
    ) {
        self.meetingOffsetSeconds = meetingOffsetSeconds
        self.epochID = epochID
        self.platform = platform
        self.nameplates = nameplates
        self.ocrLineCount = ocrLineCount
    }
}

/// Lightweight metadata snapshot of a candidate window used for pure, testable window selection.
struct SpeakerWindowDescriptor: Equatable, Sendable {
    let windowID: UInt32
    let bundleID: String
    let processID: pid_t
    let title: String
    let frame: CGRect
    let windowLayer: Int
}

/// Privacy-safe capture diagnostics returned when the speaker collector stops.
struct SpeakerCollectorDiagnostics: Equatable, Sendable {
    let pollsAttempted: Int
    let noTargetWindowCount: Int
    let capturedFrameCount: Int
    let lastResolvedPlatform: MeetingCandidate.Platform?
    let lastTargetBundleID: String?
}

/// Memory-safe, zero-extra-model periodic call-window capture and CPU-only Vision OCR collector.
///
/// Design guardrails alongside on-device ASR:
/// - All CoreGraphics + Vision work runs on a dedicated private serial `.utility` queue
///   inside `autoreleasepool` — never touches `MainActor`, `chunkRotationQueue`, or ASR queues.
/// - Hardware-downscales via `SCStreamConfiguration` (`maxWidth = 1280`, `scalesToFit = true`).
/// - Strict 1-in-flight backpressure, 64x64 fingerprint dedup, `usesCPUOnly = true`,
///   `usesLanguageCorrection = false`, thermal/privacy/permission gates, and hard 300-frame cap.
actor MeetingSpeakerObservationCollector {
    static let defaultSampleInterval: TimeInterval = 4.0
    static let defaultMaxFrames = 300
    static let defaultMaxCaptureWidth = 1280
    static let initialCaptureWindowSeconds: TimeInterval = 10.0
    static let initialCaptureCount = 2

    typealias WindowImageCapture = @Sendable (MeetingCandidate?) async -> CGImage?
    typealias DetailedWindowImageCapture = @Sendable (MeetingCandidate?, Bool) async -> CapturedWindowPayload?
    typealias TextRecognizer = @Sendable (CGImage, VNRequestTextRecognitionLevel) throws -> [OCRTextObservation]

    struct CapturedWindowPayload: @unchecked Sendable {
        let image: CGImage
        let platform: MeetingCandidate.Platform?
        let bundleID: String?
    }

    /// Dedicated private serial queue for all CoreGraphics and Vision work.
    private let ocrQueue = DispatchQueue(label: "com.muesli.speaker-ocr", qos: .utility)

    /// Lock-protected remote-speech timestamp so audio callbacks can signal without Task/actor overhead.
    private let remoteSpeechTimestamp = OSAllocatedUnfairLock<Date?>(initialState: nil)

    private let captureWindowPayload: DetailedWindowImageCapture
    private let recognizeText: TextRecognizer
    private let hasScreenPermission: @Sendable () -> Bool
    private let thermalStateProvider: @Sendable () -> ProcessInfo.ThermalState
    private let contentPrivacyPermits: @Sendable () -> Bool
    private let nowProvider: @Sendable () -> Date
    private let defaultAudioOffsetProvider: (@Sendable () -> TimeInterval)?
    private let maxFrames: Int
    private let fingerprintSkipThreshold: Double

    private var isRunning = false
    private var isPaused = false
    private var lastTransitionSequence: UInt64?
    private var useCoreAudioTap = false
    private var candidate: MeetingCandidate?
    private var sampleInterval: TimeInterval = MeetingSpeakerObservationCollector.defaultSampleInterval
    private var epochID = 0
    private var activeClockAnchor: Date?
    private var accumulatedActiveDuration: TimeInterval = 0
    private var audioOffsetProvider: (@Sendable () -> TimeInterval)?
    private var initialCapturesCompleted = 0
    private var isCaptureInFlight = false
    private var lastFingerprint: [UInt8]?
    private var lastCapturedFrame: CapturedSpeakerFrame?
    private var frames: [CapturedSpeakerFrame] = []
    private var pollsAttempted = 0
    private var noTargetWindowCount = 0
    private var lastResolvedPlatform: MeetingCandidate.Platform?
    private var lastTargetBundleID: String?
    private var loopTask: Task<Void, Never>?
    private var generation: UInt64 = 0

    init(
        captureWindowImage: WindowImageCapture? = nil,
        captureWindowPayload: DetailedWindowImageCapture? = nil,
        recognizeText: TextRecognizer? = nil,
        hasScreenPermission: @escaping @Sendable () -> Bool = { CGPreflightScreenCaptureAccess() },
        thermalStateProvider: @escaping @Sendable () -> ProcessInfo.ThermalState = { ProcessInfo.processInfo.thermalState },
        contentPrivacyPermits: @escaping @Sendable () -> Bool = { !ContentPrivacy.shared.isEnabled },
        excludedBundleIDsProvider: @escaping @Sendable () -> Set<String> = {
            MeetingSpeakerObservationCollector.defaultExcludedBundleIDs
        },
        nowProvider: @escaping @Sendable () -> Date = { Date() },
        audioOffsetProvider: (@Sendable () -> TimeInterval)? = nil,
        maxFrames: Int = MeetingSpeakerObservationCollector.defaultMaxFrames,
        fingerprintSkipThreshold: Double = ActiveSpeakerHighlightDetector.defaultFingerprintSkipThreshold,
        maxCaptureWidth: Int = MeetingSpeakerObservationCollector.defaultMaxCaptureWidth
    ) {
        if let captureWindowPayload {
            self.captureWindowPayload = captureWindowPayload
        } else if let captureWindowImage {
            self.captureWindowPayload = { candidate, _ in
                guard let image = await captureWindowImage(candidate) else { return nil }
                return CapturedWindowPayload(
                    image: image,
                    platform: candidate?.platform,
                    bundleID: candidate?.sourceBundleID
                )
            }
        } else {
            self.captureWindowPayload = { candidate, allowGenericBrowserFallback in
                await Self.captureCallWindowPayload(
                    candidate: candidate,
                    maxWidth: maxCaptureWidth,
                    excludedBundleIDs: excludedBundleIDsProvider(),
                    allowGenericBrowserFallback: allowGenericBrowserFallback
                )
            }
        }
        self.recognizeText = recognizeText ?? { image, level in
            try Self.defaultRecognizeText(in: image, level: level)
        }
        self.hasScreenPermission = hasScreenPermission
        self.thermalStateProvider = thermalStateProvider
        self.contentPrivacyPermits = contentPrivacyPermits
        self.nowProvider = nowProvider
        self.defaultAudioOffsetProvider = audioOffsetProvider
        self.maxFrames = max(1, maxFrames)
        self.fingerprintSkipThreshold = fingerprintSkipThreshold
    }

    static var defaultExcludedBundleIDs: Set<String> {
        Set([
            Bundle.main.bundleIdentifier ?? "",
            "com.apple.systempreferences",
            "com.apple.keychainaccess",
            "com.1password.1password",
            "com.agilebits.onepassword7",
        ].filter { !$0.isEmpty })
    }

    // MARK: - Lifecycle

    func lifecycleState() -> (isRunning: Bool, generation: UInt64) {
        (isRunning: isRunning, generation: generation)
    }

    /// Starts periodic call-window speaker observation for an active meeting.
    func start(
        candidate: MeetingCandidate?,
        useCoreAudioTap: Bool,
        initiallyPaused: Bool = false,
        initialTransitionSequence: UInt64? = nil,
        sampleInterval: TimeInterval = MeetingSpeakerObservationCollector.defaultSampleInterval,
        startBackgroundLoop: Bool = true,
        audioOffsetProvider: (@Sendable () -> TimeInterval)? = nil
    ) {
        loopTask?.cancel()
        loopTask = nil

        generation &+= 1
        let activeGeneration = generation
        let now = nowProvider()

        self.candidate = candidate
        self.useCoreAudioTap = useCoreAudioTap
        self.sampleInterval = max(1.0, sampleInterval)
        self.isRunning = true
        self.isPaused = initiallyPaused
        self.lastTransitionSequence = initialTransitionSequence
        self.epochID = 0
        self.activeClockAnchor = initiallyPaused ? nil : now
        self.accumulatedActiveDuration = 0
        self.audioOffsetProvider = audioOffsetProvider ?? defaultAudioOffsetProvider
        self.initialCapturesCompleted = 0
        self.isCaptureInFlight = false
        self.lastFingerprint = nil
        self.lastCapturedFrame = nil
        self.frames = []
        self.pollsAttempted = 0
        self.noTargetWindowCount = 0
        self.lastResolvedPlatform = nil
        self.lastTargetBundleID = nil
        remoteSpeechTimestamp.withLock { $0 = nil }

        guard startBackgroundLoop, useCoreAudioTap else { return }
        let interval = self.sampleInterval
        loopTask = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.pollOnce(expectedGeneration: activeGeneration)
                do {
                    try await Task.sleep(for: .seconds(interval))
                } catch {
                    return
                }
            }
        }
    }

    /// Updates the detected call candidate mid-session (for example, if recording started manually
    /// before the user joined a call window).
    func updateCandidate(_ candidate: MeetingCandidate?) {
        self.candidate = candidate
    }

    /// Lightweight, lock-only signal from the system audio callback indicating remote speech.
    nonisolated func noteRemoteSpeechActivity() {
        let now = nowProvider()
        remoteSpeechTimestamp.withLock { $0 = now }
    }

    /// Freezes the active meeting clock and clears pre-pause fingerprint continuity.
    /// When `sequence` is supplied, older or duplicate transitions arriving out of order are ignored.
    func pause(sequence: UInt64? = nil) {
        guard isRunning else { return }
        if let sequence {
            if let last = lastTransitionSequence, sequence <= last {
                return
            }
            lastTransitionSequence = sequence
        }
        guard !isPaused else { return }
        let now = nowProvider()
        accumulatedActiveDuration = wallClockActiveOffsetSeconds(at: now)
        activeClockAnchor = nil
        isPaused = true
        lastFingerprint = nil
        lastCapturedFrame = nil
    }

    /// Resumes the active meeting clock and increments `epochID` so post-resume
    /// frames never bridge across pause boundaries.
    /// When `sequence` is supplied, older or duplicate transitions arriving out of order are ignored.
    func resume(sequence: UInt64? = nil) {
        guard isRunning else { return }
        if let sequence {
            if let last = lastTransitionSequence, sequence <= last {
                return
            }
            lastTransitionSequence = sequence
        }
        if !isPaused {
            // If a newer resume arrives ahead of an older pause, advance epoch and drop
            // pre-pause continuity while keeping the collector unpaused.
            if sequence != nil {
                epochID += 1
                lastFingerprint = nil
                lastCapturedFrame = nil
            }
            return
        }
        isPaused = false
        epochID += 1
        activeClockAnchor = nowProvider()
        lastFingerprint = nil
        lastCapturedFrame = nil
    }

    /// Stops capture and drains all collected frames.
    func stopAndDrain() -> [CapturedSpeakerFrame] {
        let (drained, _) = stopAndDrainWithDiagnostics()
        return drained
    }

    /// Stops capture and returns both collected frames and privacy-safe capture diagnostics.
    func stopAndDrainWithDiagnostics() -> (frames: [CapturedSpeakerFrame], diagnostics: SpeakerCollectorDiagnostics) {
        let drained = frames
        let diagnostics = SpeakerCollectorDiagnostics(
            pollsAttempted: pollsAttempted,
            noTargetWindowCount: noTargetWindowCount,
            capturedFrameCount: drained.count,
            lastResolvedPlatform: lastResolvedPlatform,
            lastTargetBundleID: lastTargetBundleID
        )
        resetState()
        return (drained, diagnostics)
    }

    /// Stops capture and discards all collected frames immediately.
    func discard() {
        resetState()
    }

    /// Stops active OCR capture and immediately purges all buffered observations.
    /// Used when the user opts out of `enableScreenContext` mid-recording.
    func stopAndDiscard() {
        resetState()
    }

    /// Alias for `stopAndDiscard()` that stops capture and clears buffered observations.
    func discardBufferedObservations() {
        resetState()
    }

    /// Returns a snapshot of frames collected so far without draining.
    func currentFrames() -> [CapturedSpeakerFrame] {
        frames
    }

    /// Current meeting-relative active clock in seconds (excludes paused wall-clock intervals).
    func currentActiveOffsetSeconds() -> TimeInterval {
        currentMeetingOffsetSeconds(at: nowProvider())
    }

    /// Executes a single capture-and-OCR poll if all gates and backpressure guards pass.
    /// Returns `true` if a frame was recorded (new OCR or continuity carry-forward).
    @discardableResult
    func pollOnce() async -> Bool {
        await pollOnce(expectedGeneration: generation)
    }

    // MARK: - Internal Sampling Pipeline

    @discardableResult
    private func pollOnce(expectedGeneration: UInt64) async -> Bool {
        guard generation == expectedGeneration, isRunning, !isPaused, useCoreAudioTap else {
            return false
        }
        // Strict 1-in-flight guard: skip tick while a capture/OCR job is still executing.
        guard !isCaptureInFlight else {
            return false
        }
        guard hasScreenPermission(), contentPrivacyPermits() else {
            return false
        }

        let thermalState = thermalStateProvider()
        guard thermalState != .serious, thermalState != .critical else {
            return false
        }

        let now = nowProvider()
        let wallClockOffset = wallClockActiveOffsetSeconds(at: now)
        let offset = currentMeetingOffsetSeconds(at: now)
        let inInitialWindow = initialCapturesCompleted < Self.initialCaptureCount
            && wallClockOffset <= Self.initialCaptureWindowSeconds
        let speechWindow = max(sampleInterval * 1.5, 6.0)
        let recentRemoteSpeech = remoteSpeechTimestamp.withLock { timestamp in
            timestamp.map { now.timeIntervalSince($0) <= speechWindow } ?? false
        }

        guard inInitialWindow || recentRemoteSpeech else {
            return false
        }

        isCaptureInFlight = true
        defer { isCaptureInFlight = false }
        pollsAttempted += 1

        let startEpoch = epochID
        let activeCandidate = candidate
        let previousFingerprint = lastFingerprint

        guard let payload = await captureWindowPayload(activeCandidate, recentRemoteSpeech) else {
            noTargetWindowCount += 1
            return false
        }

        // Revalidate lifecycle, pause epoch, and privacy after awaiting capture.
        guard generation == expectedGeneration,
              isRunning,
              !isPaused,
              epochID == startEpoch,
              contentPrivacyPermits() else {
            return false
        }

        let recognitionLevel: VNRequestTextRecognitionLevel = thermalState == .fair ? .fast : .accurate
        let platform = payload.platform ?? activeCandidate?.platform
        lastResolvedPlatform = platform
        if let bundleID = payload.bundleID {
            lastTargetBundleID = bundleID
        }
        let skipThreshold = fingerprintSkipThreshold
        let recognizer = recognizeText

        let processed = await processCapturedImage(
            payload.image,
            previousFingerprint: previousFingerprint,
            skipThreshold: skipThreshold,
            recognitionLevel: recognitionLevel,
            platform: platform,
            recognizer: recognizer
        )

        // Revalidate again after background OCR finishes before committing state.
        guard generation == expectedGeneration,
              isRunning,
              !isPaused,
              epochID == startEpoch,
              contentPrivacyPermits() else {
            return false
        }

        switch processed {
        case .unchanged:
            if inInitialWindow {
                initialCapturesCompleted += 1
            }
            // Carry forward continuity timestamp only while remote speech is active
            // and the cached frame belongs to the same uninterrupted epoch.
            if recentRemoteSpeech,
               let previous = lastCapturedFrame,
               previous.epochID == startEpoch,
               !previous.nameplates.isEmpty {
                let carried = CapturedSpeakerFrame(
                    meetingOffsetSeconds: offset,
                    epochID: startEpoch,
                    platform: previous.platform,
                    nameplates: previous.nameplates,
                    ocrLineCount: previous.ocrLineCount
                )
                appendFrame(carried)
                return true
            }
            return false

        case .recognized(let fingerprint, let nameplates, let ocrLineCount):
            lastFingerprint = fingerprint
            if inInitialWindow {
                initialCapturesCompleted += 1
            }
            let frame = CapturedSpeakerFrame(
                meetingOffsetSeconds: offset,
                epochID: startEpoch,
                platform: platform,
                nameplates: nameplates,
                ocrLineCount: ocrLineCount
            )
            lastCapturedFrame = frame
            appendFrame(frame)
            return true

        case .failed:
            return false
        }
    }

    private enum FrameProcessingOutcome: Sendable {
        case unchanged
        case recognized(fingerprint: [UInt8], nameplates: [DetectedNameplate], ocrLineCount: Int)
        case failed
    }

    private struct SendableImageBox: @unchecked Sendable {
        let image: CGImage
    }

    /// Runs fingerprint check, CPU-only Vision OCR, and CoreGraphics highlight detection
    /// sequentially on `ocrQueue` inside `autoreleasepool` so `CGImage` and Vision buffers
    /// are freed immediately when this closure exits.
    private func processCapturedImage(
        _ image: CGImage,
        previousFingerprint: [UInt8]?,
        skipThreshold: Double,
        recognitionLevel: VNRequestTextRecognitionLevel,
        platform: MeetingCandidate.Platform?,
        recognizer: @escaping TextRecognizer
    ) async -> FrameProcessingOutcome {
        let box = SendableImageBox(image: image)
        return await withCheckedContinuation { continuation in
            ocrQueue.async {
                let outcome: FrameProcessingOutcome = autoreleasepool {
                    let cgImage = box.image
                    guard let fingerprint = ActiveSpeakerHighlightDetector.computeFingerprint64x64(for: cgImage) else {
                        return .failed
                    }
                    if let previousFingerprint,
                       ActiveSpeakerHighlightDetector.normalizedDifference(previousFingerprint, fingerprint) < skipThreshold {
                        return .unchanged
                    }
                    do {
                        let observations = try recognizer(cgImage, recognitionLevel)
                        let nameplates = observations.map { observation in
                            DetectedNameplate(
                                text: observation.text,
                                normalizedBox: observation.normalizedBox,
                                confidence: observation.confidence,
                                hasActiveSpeakerHighlight: false,
                                highlightScore: 0
                            )
                        }
                        return .recognized(
                            fingerprint: fingerprint,
                            nameplates: nameplates,
                            ocrLineCount: observations.count
                        )
                    } catch {
                        return .failed
                    }
                }
                continuation.resume(returning: outcome)
            }
        }
    }

    private func appendFrame(_ frame: CapturedSpeakerFrame) {
        if frames.count >= maxFrames {
            if let dropIndex = frames.firstIndex(where: { candidate in
                !candidate.nameplates.contains(where: \.hasActiveSpeakerHighlight)
            }) {
                frames.remove(at: dropIndex)
            } else {
                frames.removeFirst()
            }
        }
        frames.append(frame)
    }

    private func currentMeetingOffsetSeconds(at now: Date) -> TimeInterval {
        if let audioOffsetProvider {
            let offset = audioOffsetProvider()
            if offset.isFinite {
                return max(0, offset)
            }
        }
        return wallClockActiveOffsetSeconds(at: now)
    }

    private func wallClockActiveOffsetSeconds(at now: Date) -> TimeInterval {
        guard isRunning else { return accumulatedActiveDuration }
        if isPaused { return accumulatedActiveDuration }
        guard let anchor = activeClockAnchor else { return accumulatedActiveDuration }
        return accumulatedActiveDuration + max(0, now.timeIntervalSince(anchor))
    }

    private func resetState() {
        generation &+= 1
        loopTask?.cancel()
        loopTask = nil
        isRunning = false
        isPaused = false
        lastTransitionSequence = nil
        useCoreAudioTap = false
        candidate = nil
        activeClockAnchor = nil
        accumulatedActiveDuration = 0
        audioOffsetProvider = nil
        initialCapturesCompleted = 0
        isCaptureInFlight = false
        lastFingerprint = nil
        lastCapturedFrame = nil
        frames = []
        pollsAttempted = 0
        noTargetWindowCount = 0
        lastResolvedPlatform = nil
        lastTargetBundleID = nil
        remoteSpeechTimestamp.withLock { $0 = nil }
    }

    // MARK: - Native Vision OCR & ScreenCaptureKit Call-Window Capture

    static func defaultRecognizeText(
        in image: CGImage,
        level: VNRequestTextRecognitionLevel
    ) throws -> [OCRTextObservation] {
        try autoreleasepool {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = level
            // Mandatory: keep Vision off Metal/ANE so on-device ASR/MLX/Whisper never contends.
            request.usesCPUOnly = true
            // Disable dictionary language correction to preserve proper names and save RAM.
            request.usesLanguageCorrection = false

            let handler = VNImageRequestHandler(cgImage: image, options: [:])
            try handler.perform([request])
            return (request.results ?? []).compactMap { observation in
                guard let top = observation.topCandidates(1).first else { return nil }
                return OCRTextObservation(
                    text: top.string,
                    normalizedBox: observation.boundingBox,
                    confidence: top.confidence
                )
            }
        }
    }

    /// Builds a hardware-downscaled `SCStreamConfiguration` matching Time Turner's
    /// single-window safety flags (`includeChildWindows = false`, `showsCursor = false`,
    /// `scalesToFit = true`, `ignoreShadowsSingleWindow = true`).
    static func downscaledConfiguration(
        windowSize: CGSize,
        pixelScale: CGFloat,
        maxWidth: Int = defaultMaxCaptureWidth
    ) -> SCStreamConfiguration {
        let pixelWidth = max(2.0, Double(windowSize.width) * Double(max(1.0, pixelScale)))
        let pixelHeight = max(2.0, Double(windowSize.height) * Double(max(1.0, pixelScale)))
        let scale = min(1.0, Double(max(2, maxWidth)) / pixelWidth)

        let configuration = SCStreamConfiguration()
        configuration.width = max(2, Int((pixelWidth * scale).rounded()) / 2 * 2)
        configuration.height = max(2, Int((pixelHeight * scale).rounded()) / 2 * 2)
        configuration.includeChildWindows = false
        configuration.showsCursor = false
        configuration.scalesToFit = true
        configuration.ignoreShadowsSingleWindow = true
        return configuration
    }

    private static func captureCallWindowPayload(
        candidate: MeetingCandidate?,
        maxWidth: Int,
        excludedBundleIDs: Set<String>,
        allowGenericBrowserFallback: Bool
    ) async -> CapturedWindowPayload? {
        guard CGPreflightScreenCaptureAccess() else { return nil }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            let frontmostPID = resolveTopNonExcludedWindowPID(excludedBundleIDs: excludedBundleIDs)
            guard let selected = selectTargetWindow(
                from: content.windows,
                candidate: candidate,
                frontmostPID: frontmostPID,
                excludedBundleIDs: excludedBundleIDs,
                allowGenericBrowserFallback: allowGenericBrowserFallback
            ) else {
                return nil
            }
            let filter = SCContentFilter(desktopIndependentWindow: selected.window)
            let configuration = downscaledConfiguration(
                windowSize: selected.window.frame.size,
                pixelScale: CGFloat(filter.pointPixelScale),
                maxWidth: maxWidth
            )
            let image = try await SCScreenshotManager.captureImage(
                contentFilter: filter,
                configuration: configuration
            )
            return CapturedWindowPayload(
                image: image,
                platform: selected.inferredPlatform,
                bundleID: selected.window.owningApplication?.bundleIdentifier
            )
        } catch {
            return nil
        }
    }

    /// Reads the topmost on-screen layer-0 non-excluded application PID in front-to-back window order.
    private static func resolveTopNonExcludedWindowPID(excludedBundleIDs: Set<String>) -> pid_t? {
        guard let rawList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return nil
        }
        return resolveTopNonExcludedWindowPID(
            windows: rawList,
            applications: NSWorkspace.shared.runningApplications.map { ($0.processIdentifier, $0.bundleIdentifier ?? "") },
            excludedBundleIDs: excludedBundleIDs
        )
    }

    static func resolveTopNonExcludedWindowPID(
        windows: [[String: Any]],
        applications: [(pid_t, String)],
        excludedBundleIDs: Set<String>
    ) -> pid_t? {
        let runningApps = RunningApplicationStore.windowOwnersByPID(applications)
        for info in windows {
            let layer = (info[kCGWindowLayer as String] as? Int) ?? -1
            guard layer == 0 else { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let width = boundsDict["Width"] as? Double,
                  let height = boundsDict["Height"] as? Double,
                  width >= 200,
                  height >= 150 else {
                continue
            }
            guard let pidNumber = info[kCGWindowOwnerPID as String] as? NSNumber else { continue }
            let pid = pid_t(pidNumber.int32Value)
            let bundleID = runningApps[pid] ?? ""
            guard !bundleID.isEmpty, !excludedBundleIDs.contains(bundleID) else { continue }
            return pid
        }
        return nil
    }

    /// Selects the call window to capture (layer 0, non-tiny, non-private, non-excluded).
    /// Prefers explicit candidate windows, then strong dedicated call apps, browser call-title
    /// windows, active frontmost/call-title Slack/WhatsApp, and finally the frontmost eligible
    /// browser window during active remote audio (covers manual-start web calls & recorded call playback).
    private static func selectTargetWindow(
        from windows: [SCWindow],
        candidate: MeetingCandidate?,
        frontmostPID: pid_t?,
        excludedBundleIDs: Set<String>,
        allowGenericBrowserFallback: Bool
    ) -> (window: SCWindow, inferredPlatform: MeetingCandidate.Platform?)? {
        var windowByID: [UInt32: SCWindow] = [:]
        var descriptors: [SpeakerWindowDescriptor] = []
        descriptors.reserveCapacity(windows.count)

        for window in windows {
            guard let app = window.owningApplication else { continue }
            let descriptor = SpeakerWindowDescriptor(
                windowID: window.windowID,
                bundleID: app.bundleIdentifier,
                processID: app.processID,
                title: window.title ?? "",
                frame: window.frame,
                windowLayer: window.windowLayer
            )
            windowByID[window.windowID] = window
            descriptors.append(descriptor)
        }

        guard let selected = selectTargetWindowDescriptor(
            from: descriptors,
            candidate: candidate,
            frontmostPID: frontmostPID,
            excludedBundleIDs: excludedBundleIDs,
            allowGenericBrowserFallback: allowGenericBrowserFallback
        ),
        let window = windowByID[selected.window.windowID] else {
            return nil
        }
        return (window, selected.inferredPlatform)
    }

    static func selectTargetWindowDescriptor(
        from windows: [SpeakerWindowDescriptor],
        candidate: MeetingCandidate?,
        frontmostPID: pid_t?,
        excludedBundleIDs: Set<String>,
        allowGenericBrowserFallback: Bool = false
    ) -> (window: SpeakerWindowDescriptor, inferredPlatform: MeetingCandidate.Platform?)? {
        let eligible = windows.filter { window in
            guard window.windowLayer == 0,
                  window.frame.width >= 100,
                  window.frame.height >= 100,
                  !window.bundleID.isEmpty,
                  !excludedBundleIDs.contains(window.bundleID),
                  !VisualMemoryDisplayPolicy.isPrivate(window.title) else {
                return false
            }
            return true
        }

        // Tier 1: Explicit meeting candidate from MeetingDetector.
        if let candidate {
            let matching = eligible.filter { window in
                if let pid = candidate.sourcePID, window.processID == pid {
                    return true
                }
                if let bundleID = candidate.sourceBundleID,
                   MeetingAutoStopPolicy.bundleIDsReferToSameApp(window.bundleID, bundleID) {
                    return true
                }
                return false
            }
            if let best = bestMatchingDescriptor(from: matching, candidate: candidate) {
                let inferred = candidate.platform == .unknown
                    ? inferPlatformFromTitle(best.title)
                    : candidate.platform
                return (best, inferred)
            }
        }

        let largeEligible = eligible.filter { $0.frame.width >= 300 && $0.frame.height >= 200 }

        // Tier 2: Strong dedicated call apps (Zoom, FaceTime, Teams, Webex — never idle Slack/WhatsApp).
        let strongDedicated = largeEligible.filter { window in
            guard let platform = dedicatedPlatform(for: window.bundleID) else { return false }
            return platform != .slack && platform != .whatsApp
        }
        if let best = pickPreferredWindow(from: strongDedicated, frontmostPID: frontmostPID) {
            return (best, dedicatedPlatform(for: best.bundleID))
        }

        // Tier 3: Browser windows whose title indicates a call platform (Google Meet, Zoom web, Teams web, Webex, Huddle).
        let browserCallWindows: [(window: SpeakerWindowDescriptor, platform: MeetingCandidate.Platform)] = largeEligible.compactMap { window in
            guard isBrowserBundleID(window.bundleID),
                  let platform = inferPlatformFromTitle(window.title) else {
                return nil
            }
            return (window, platform)
        }
        if let best = browserCallWindows.max(by: { lhs, rhs in
            comparePreferredWindows(lhs.window, rhs.window, frontmostPID: frontmostPID)
        }) {
            return (best.window, best.platform)
        }

        // Tier 4: Weak dedicated apps (Slack/WhatsApp) ONLY when frontmost or title explicitly indicates a call/huddle.
        let activeWeakDedicated = largeEligible.filter { window in
            guard let platform = dedicatedPlatform(for: window.bundleID),
                  platform == .slack || platform == .whatsApp else {
                return false
            }
            let titleIndicatesCall = window.title.localizedCaseInsensitiveContains("Huddle")
                || window.title.localizedCaseInsensitiveContains("Call")
            return titleIndicatesCall || (frontmostPID != nil && window.processID == frontmostPID)
        }
        if let best = pickPreferredWindow(from: activeWeakDedicated, frontmostPID: frontmostPID) {
            return (best, dedicatedPlatform(for: best.bundleID))
        }

        // Tier 5: Frontmost eligible browser window (covers custom web meeting domains & recorded-call playback in browser).
        // Require confirmed remote speech so silent initial polls never capture unrelated browser tabs.
        if allowGenericBrowserFallback, let frontmostPID {
            let frontmostBrowsers = largeEligible.filter { window in
                window.processID == frontmostPID && isBrowserBundleID(window.bundleID)
            }
            if let best = frontmostBrowsers.max(by: { lhs, rhs in
                lhs.frame.width * lhs.frame.height < rhs.frame.width * rhs.frame.height
            }) {
                return (best, inferPlatformFromTitle(best.title))
            }
        }

        return nil
    }

    private static func dedicatedPlatform(for bundleID: String) -> MeetingCandidate.Platform? {
        if let direct = MeetingCandidateResolver.dedicatedApps[bundleID] {
            return direct.platform
        }
        for (knownBundleID, info) in MeetingCandidateResolver.dedicatedApps {
            if MeetingAutoStopPolicy.bundleIDsReferToSameApp(bundleID, knownBundleID) {
                return info.platform
            }
        }
        return nil
    }

    private static func isBrowserBundleID(_ bundleID: String) -> Bool {
        if MeetingCandidateResolver.browserApps[bundleID] != nil {
            return true
        }
        return MeetingCandidateResolver.browserApps.keys.contains { known in
            MeetingAutoStopPolicy.bundleIDsReferToSameApp(bundleID, known)
        }
    }

    static func inferPlatformFromTitle(_ title: String) -> MeetingCandidate.Platform? {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.localizedCaseInsensitiveContains("Google Meet")
            || trimmed.localizedCaseInsensitiveContains("Meet -")
            || trimmed.localizedCaseInsensitiveContains("Meet –") {
            return .googleMeet
        }
        if trimmed.localizedCaseInsensitiveContains("Zoom Meeting")
            || trimmed.localizedCaseInsensitiveContains("Zoom Workplace")
            || trimmed.localizedCaseInsensitiveContains("Zoom") {
            return .zoom
        }
        if trimmed.localizedCaseInsensitiveContains("Microsoft Teams")
            || trimmed.localizedCaseInsensitiveContains("Teams") {
            return .teams
        }
        if trimmed.localizedCaseInsensitiveContains("Webex") {
            return .webex
        }
        if trimmed.localizedCaseInsensitiveContains("Huddle") {
            return .slack
        }
        return nil
    }

    private static func pickPreferredWindow(
        from windows: [SpeakerWindowDescriptor],
        frontmostPID: pid_t?
    ) -> SpeakerWindowDescriptor? {
        windows.max { lhs, rhs in
            comparePreferredWindows(lhs, rhs, frontmostPID: frontmostPID)
        }
    }

    private static func comparePreferredWindows(
        _ lhs: SpeakerWindowDescriptor,
        _ rhs: SpeakerWindowDescriptor,
        frontmostPID: pid_t?
    ) -> Bool {
        let lhsFront = frontmostPID != nil && lhs.processID == frontmostPID
        let rhsFront = frontmostPID != nil && rhs.processID == frontmostPID
        if lhsFront != rhsFront { return !lhsFront && rhsFront }
        return lhs.frame.width * lhs.frame.height < rhs.frame.width * rhs.frame.height
    }

    private static func bestMatchingDescriptor(
        from windows: [SpeakerWindowDescriptor],
        candidate: MeetingCandidate
    ) -> SpeakerWindowDescriptor? {
        let keywords = windowTitleKeywords(for: candidate)
        return windows.max { lhs, rhs in
            let lhsScore = windowMatchScore(lhs.title, keywords: keywords)
            let rhsScore = windowMatchScore(rhs.title, keywords: keywords)
            if lhsScore != rhsScore { return lhsScore < rhsScore }
            return lhs.frame.width * lhs.frame.height < rhs.frame.width * rhs.frame.height
        }
    }

    private static func windowTitleKeywords(for candidate: MeetingCandidate) -> [String] {
        var keywords: [String] = []
        if let title = candidate.meetingTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !title.isEmpty {
            keywords.append(title)
        }
        switch candidate.platform {
        case .googleMeet:
            if let url = candidate.url,
               let code = url.split(separator: "/").last,
               code.contains("-") {
                keywords.append(String(code))
            }
            keywords.append(contentsOf: ["Meet -", "Google Meet"])
        case .zoom:
            keywords.append(contentsOf: ["Zoom Meeting", "Zoom"])
        case .teams:
            keywords.append(contentsOf: ["Microsoft Teams", "Teams"])
        case .webex:
            keywords.append("Webex")
        case .facetime:
            keywords.append("FaceTime")
        case .slack:
            keywords.append(contentsOf: ["Huddle", "Slack"])
        case .whatsApp:
            keywords.append("WhatsApp")
        case .unknown:
            break
        }
        return keywords
    }

    private static func windowMatchScore(_ title: String, keywords: [String]) -> Int {
        guard !title.isEmpty else { return 0 }
        for (index, keyword) in keywords.enumerated() where title.localizedCaseInsensitiveContains(keyword) {
            return 100 - index
        }
        return 0
    }
}
