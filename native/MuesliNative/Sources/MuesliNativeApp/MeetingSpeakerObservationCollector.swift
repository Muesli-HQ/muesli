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
    typealias TextRecognizer = @Sendable (CGImage, VNRequestTextRecognitionLevel) throws -> [OCRTextObservation]

    /// Dedicated private serial queue for all CoreGraphics and Vision work.
    private let ocrQueue = DispatchQueue(label: "com.muesli.speaker-ocr", qos: .utility)

    /// Lock-protected remote-speech timestamp so audio callbacks can signal without Task/actor overhead.
    private let remoteSpeechTimestamp = OSAllocatedUnfairLock<Date?>(initialState: nil)

    private let captureWindowImage: WindowImageCapture
    private let recognizeText: TextRecognizer
    private let hasScreenPermission: @Sendable () -> Bool
    private let thermalStateProvider: @Sendable () -> ProcessInfo.ThermalState
    private let contentPrivacyPermits: @Sendable () -> Bool
    private let nowProvider: @Sendable () -> Date
    private let maxFrames: Int
    private let fingerprintSkipThreshold: Double

    private var isRunning = false
    private var isPaused = false
    private var useCoreAudioTap = false
    private var candidate: MeetingCandidate?
    private var sampleInterval: TimeInterval = MeetingSpeakerObservationCollector.defaultSampleInterval
    private var epochID = 0
    private var activeClockAnchor: Date?
    private var accumulatedActiveDuration: TimeInterval = 0
    private var initialCapturesCompleted = 0
    private var isCaptureInFlight = false
    private var lastFingerprint: [UInt8]?
    private var lastCapturedFrame: CapturedSpeakerFrame?
    private var frames: [CapturedSpeakerFrame] = []
    private var loopTask: Task<Void, Never>?
    private var generation: UInt64 = 0

    init(
        captureWindowImage: WindowImageCapture? = nil,
        recognizeText: TextRecognizer? = nil,
        hasScreenPermission: @escaping @Sendable () -> Bool = { CGPreflightScreenCaptureAccess() },
        thermalStateProvider: @escaping @Sendable () -> ProcessInfo.ThermalState = { ProcessInfo.processInfo.thermalState },
        contentPrivacyPermits: @escaping @Sendable () -> Bool = { !ContentPrivacy.shared.isEnabled },
        excludedBundleIDsProvider: @escaping @Sendable () -> Set<String> = {
            MeetingSpeakerObservationCollector.defaultExcludedBundleIDs
        },
        nowProvider: @escaping @Sendable () -> Date = { Date() },
        maxFrames: Int = MeetingSpeakerObservationCollector.defaultMaxFrames,
        fingerprintSkipThreshold: Double = ActiveSpeakerHighlightDetector.defaultFingerprintSkipThreshold,
        maxCaptureWidth: Int = MeetingSpeakerObservationCollector.defaultMaxCaptureWidth
    ) {
        self.captureWindowImage = captureWindowImage ?? { candidate in
            await Self.captureCallWindowImage(
                candidate: candidate,
                maxWidth: maxCaptureWidth,
                excludedBundleIDs: excludedBundleIDsProvider()
            )
        }
        self.recognizeText = recognizeText ?? { image, level in
            try Self.defaultRecognizeText(in: image, level: level)
        }
        self.hasScreenPermission = hasScreenPermission
        self.thermalStateProvider = thermalStateProvider
        self.contentPrivacyPermits = contentPrivacyPermits
        self.nowProvider = nowProvider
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

    /// Starts periodic call-window speaker observation for an active meeting.
    func start(
        candidate: MeetingCandidate?,
        useCoreAudioTap: Bool,
        sampleInterval: TimeInterval = MeetingSpeakerObservationCollector.defaultSampleInterval,
        startBackgroundLoop: Bool = true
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
        self.isPaused = false
        self.epochID = 0
        self.activeClockAnchor = now
        self.accumulatedActiveDuration = 0
        self.initialCapturesCompleted = 0
        self.isCaptureInFlight = false
        self.lastFingerprint = nil
        self.lastCapturedFrame = nil
        self.frames = []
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
    func pause() {
        guard isRunning, !isPaused else { return }
        let now = nowProvider()
        accumulatedActiveDuration = currentMeetingOffsetSeconds(at: now)
        activeClockAnchor = nil
        isPaused = true
        lastFingerprint = nil
        lastCapturedFrame = nil
    }

    /// Resumes the active meeting clock and increments `epochID` so post-resume
    /// frames never bridge across pause boundaries.
    func resume() {
        guard isRunning, isPaused else { return }
        isPaused = false
        epochID += 1
        activeClockAnchor = nowProvider()
        lastFingerprint = nil
        lastCapturedFrame = nil
    }

    /// Stops capture and drains all collected frames.
    func stopAndDrain() -> [CapturedSpeakerFrame] {
        let drained = frames
        resetState()
        return drained
    }

    /// Stops capture and discards all collected frames immediately.
    func discard() {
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
        let offset = currentMeetingOffsetSeconds(at: now)
        let inInitialWindow = initialCapturesCompleted < Self.initialCaptureCount
            && offset <= Self.initialCaptureWindowSeconds
        let speechWindow = max(sampleInterval * 1.5, 6.0)
        let recentRemoteSpeech = remoteSpeechTimestamp.withLock { timestamp in
            timestamp.map { now.timeIntervalSince($0) <= speechWindow } ?? false
        }

        guard inInitialWindow || recentRemoteSpeech else {
            return false
        }

        isCaptureInFlight = true
        defer { isCaptureInFlight = false }

        let startEpoch = epochID
        let activeCandidate = candidate
        let previousFingerprint = lastFingerprint

        guard let image = await captureWindowImage(activeCandidate) else {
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
        let platform = activeCandidate?.platform
        let skipThreshold = fingerprintSkipThreshold
        let recognizer = recognizeText

        let processed = await processCapturedImage(
            image,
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
                        let lines = observations.map {
                            (text: $0.text, normalizedBox: $0.normalizedBox, confidence: $0.confidence)
                        }
                        let nameplates = ActiveSpeakerHighlightDetector.detectHighlightedNameplates(
                            in: cgImage,
                            ocrLines: lines,
                            platform: platform
                        )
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
        useCoreAudioTap = false
        candidate = nil
        activeClockAnchor = nil
        accumulatedActiveDuration = 0
        initialCapturesCompleted = 0
        isCaptureInFlight = false
        lastFingerprint = nil
        lastCapturedFrame = nil
        frames = []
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

    private static func captureCallWindowImage(
        candidate: MeetingCandidate?,
        maxWidth: Int,
        excludedBundleIDs: Set<String>
    ) async -> CGImage? {
        guard CGPreflightScreenCaptureAccess() else { return nil }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            guard let targetWindow = selectTargetWindow(
                from: content.windows,
                candidate: candidate,
                excludedBundleIDs: excludedBundleIDs
            ) else {
                return nil
            }
            let filter = SCContentFilter(desktopIndependentWindow: targetWindow)
            let configuration = downscaledConfiguration(
                windowSize: targetWindow.frame.size,
                pixelScale: CGFloat(filter.pointPixelScale),
                maxWidth: maxWidth
            )
            return try await SCScreenshotManager.captureImage(
                contentFilter: filter,
                configuration: configuration
            )
        } catch {
            return nil
        }
    }

    /// Selects the call window to capture (layer 0, non-tiny, non-private, non-excluded).
    /// Prefers browser/app windows whose title matches the meeting platform or title,
    /// falling back to the largest qualifying window of the meeting app.
    private static func selectTargetWindow(
        from windows: [SCWindow],
        candidate: MeetingCandidate?,
        excludedBundleIDs: Set<String>
    ) -> SCWindow? {
        let eligible = windows.filter { window in
            guard window.windowLayer == 0,
                  window.frame.width >= 100,
                  window.frame.height >= 100,
                  let app = window.owningApplication else {
                return false
            }
            let bundleID = app.bundleIdentifier
            guard !bundleID.isEmpty, !excludedBundleIDs.contains(bundleID) else {
                return false
            }
            let title = window.title ?? ""
            guard !VisualMemoryDisplayPolicy.isPrivate(title) else {
                return false
            }
            return true
        }

        if let candidate {
            let matching = eligible.filter { window in
                guard let app = window.owningApplication else { return false }
                if let pid = candidate.sourcePID, app.processID == pid {
                    return true
                }
                if let bundleID = candidate.sourceBundleID,
                   MeetingAutoStopPolicy.bundleIDsReferToSameApp(app.bundleIdentifier, bundleID) {
                    return true
                }
                return false
            }
            if !matching.isEmpty {
                return bestMatchingWindow(from: matching, candidate: candidate)
            }
        }

        // Fallback when no explicit candidate was provided: only match known dedicated
        // call apps (never capture arbitrary unrelated desktop windows).
        let dedicated = eligible.filter { window in
            guard let bundleID = window.owningApplication?.bundleIdentifier else { return false }
            return MeetingCandidateResolver.dedicatedApps[bundleID] != nil
                && window.frame.width >= 300
                && window.frame.height >= 200
        }
        return dedicated.max { lhs, rhs in
            lhs.frame.width * lhs.frame.height < rhs.frame.width * rhs.frame.height
        }
    }

    private static func bestMatchingWindow(
        from windows: [SCWindow],
        candidate: MeetingCandidate
    ) -> SCWindow? {
        let keywords = windowTitleKeywords(for: candidate)
        return windows.max { lhs, rhs in
            let lhsScore = windowMatchScore(lhs, keywords: keywords)
            let rhsScore = windowMatchScore(rhs, keywords: keywords)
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

    private static func windowMatchScore(_ window: SCWindow, keywords: [String]) -> Int {
        let title = window.title ?? ""
        guard !title.isEmpty else { return 0 }
        for (index, keyword) in keywords.enumerated() where title.localizedCaseInsensitiveContains(keyword) {
            return 100 - index
        }
        return 0
    }
}
