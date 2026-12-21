import AppKit
import SwiftUI
import MuesliCore
import os

/// A bounded display summary. Full tool responses belong in the Timeline trace.
struct NotchToolResult: Identifiable, Equatable {
    let id: UUID
    let message: String
    let failed: Bool

    init?(_ event: ComputerUseTraceEvent) {
        guard event.kind == "tool_result", let summary = event.compactSummary else { return nil }
        let text = summary.prefix(181).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard !text.isEmpty else { return nil }
        id = event.id
        message = text.count > 180 ? String(text.prefix(179)) + "…" : text
        failed = ["failed", "unsupported", "cancelled", "needsConfirmation"].contains(event.status ?? "")
    }
}

enum NotchStatus: Equatable {
    /// `copied`: a dictation stayed on the clipboard because it could not be pasted.
    /// `hint`: a quick tap of the dictation key; `nothingHeard`: a dictation without words.
    case loading, warning, success, cursor, copied, hint, nothingHeard

    /// Explanations rather than work: no spinner, no result glyph.
    var isQuiet: Bool { self == .hint || self == .nothingHeard }
}

enum NotchOutcome: Equatable {
    case success, needsInput, failure

    var color: NSColor {
        switch self {
        case .success: return .systemGreen
        case .needsInput: return .systemYellow
        case .failure: return NSColor.muesliHex(MuesliTheme.recordingFillHex)
        }
    }
    var title: String {
        switch self {
        case .success: return "Done"
        case .needsInput: return "Needs input"
        case .failure: return "Failed"
        }
    }
    var duration: TimeInterval? {
        switch self {
        case .success: return 2
        case .needsInput: return nil
        case .failure: return 5
        }
    }

    static func quillFailure(_ error: Error) -> Self {
        guard let error = error as? QuilTransformationError else { return .failure }
        switch error {
        case .noTextTarget, .accessibilityPermissionRequired, .selectionTooLong,
             .emptyInstruction, .selectionChanged, .unsupportedModel, .modelUnavailable:
            return .needsInput
        case .emptyResponse, .responseTooLong, .nonReplacementResponse:
            return .failure
        }
    }

    static func computerUse(_ status: ComputerUsePlannerRuntimeResult.Status) -> Self? {
        switch status {
        case .done: return .success
        case .needsConfirmation: return .needsInput
        case .failed, .timedOut: return .failure
        case .cancelled: return nil
        }
    }
}

/// Plain dictation's notch controls, left to right, matching the floating pill.
enum NotchDictationControl: Equatable {
    case cancel, finish
}

/// Visual noise gate only; never changes captured audio or transcription.
enum NotchWaveformLevel {
    static func amplitude(decibels: Float) -> CGFloat {
        guard decibels.isFinite, decibels > -50 else { return 0 }
        let normalized = CGFloat(min(1, (decibels + 50) / 30))
        return normalized * normalized
    }
}

struct NotchActivityVisibility {
    private(set) var active = false
    private(set) var dismissAt: Date?

    mutating func update(active: Bool, now: Date) -> Bool {
        let wasActive = self.active
        if active {
            dismissAt = nil
        } else if self.active {
            // Defer only to the next UI turn so the synchronous successful-paste
            // callback can request its completion pulse. No idle grace period.
            dismissAt = now
        }
        self.active = active
        return active || wasActive || (dismissAt.map { now < $0 } ?? false)
    }

    mutating func complete(now: Date) {
        guard !active else { return }
        dismissAt = now.addingTimeInterval(NotchCompletionTiming.duration)
    }
}

/// Screen coordinates come from AppKit, in points, including nonzero display origins.
struct NotchIndicatorGeometry: Equatable {
    let cutout: CGRect
    private(set) var leftWingWidth: CGFloat
    private(set) var rightWingWidth: CGFloat

    init(cutout: CGRect, wingWidth: CGFloat) {
        self.cutout = cutout
        rightWingWidth = cutout.width > 0 ? min(wingWidth, 78) : wingWidth
        leftWingWidth = rightWingWidth
    }

    static func resolve(screen: CGRect, topInset: CGFloat, left: CGRect?, right: CGRect?) -> Self? {
        guard topInset.isFinite, topInset > 0, topInset < screen.height / 4,
              let left, let right,
              left.width > 0, right.width > 0,
              left.maxX < right.minX,
              left.minX >= screen.minX, right.maxX <= screen.maxX,
              abs(left.maxY - screen.maxY) < 1,
              abs(right.maxY - screen.maxY) < 1 else { return nil }
        let width = right.minX - left.maxX
        guard width < screen.width / 2 else { return nil }
        let wing = min(110, left.width, right.width)
        guard wing >= 80 else { return nil }
        return Self(cutout: CGRect(x: left.maxX, y: screen.maxY - topInset,
                                  width: width, height: topInset), wingWidth: wing)
    }

    /// External displays use the same surface, with no space reserved for a camera.
    static func presentation(screen: CGRect, visibleFrame: CGRect, topInset: CGFloat,
                             left: CGRect?, right: CGRect?) -> Self {
        if let physical = resolve(screen: screen, topInset: topInset, left: left, right: right) {
            return physical
        }
        // Keep controls usable when the menu bar is hidden, and stay at the screen's top edge.
        let height = max(CGFloat(28), min(32, screen.maxY - visibleFrame.maxY))
        return Self(cutout: CGRect(x: screen.midX, y: screen.maxY - height, width: 0, height: height),
                    wingWidth: min(110, screen.width / 2))
    }

    func frame() -> CGRect {
        let height = cutout.height
        return CGRect(x: cutout.minX - leftWingWidth, y: cutout.maxY - height,
                      width: leftWingWidth + cutout.width + rightWingWidth, height: height)
    }

    var hasRoomForRecordingControls: Bool {
        min(leftWingWidth, rightWingWidth) >= 22
    }

    func clearingMenuBar(_ items: [CGRect]) -> Self {
        guard cutout.width > 0 else { return self }
        var result = self
        for item in items where item.intersects(frame()) {
            if item.minX >= cutout.maxX {
                result.rightWingWidth = min(result.rightWingWidth, item.minX - cutout.maxX)
            } else if item.maxX <= cutout.minX {
                result.leftWingWidth = min(result.leftWingWidth, cutout.minX - item.maxX)
            }
        }
        return result
    }

    func instructionFrame(in screen: CGRect, requiresReview: Bool = false, resultCount: Int = 0) -> CGRect {
        let width = min(440, screen.width)
        // Two 10pt Nunito Sans lines plus the VStack gap need 34pt per result.
        let height: CGFloat = requiresReview ? 180 : 100 + CGFloat(min(max(resultCount, 0), 3)) * 34
        return CGRect(x: expandedOriginX(width: width, in: screen),
                      y: cutout.minY - height, width: width, height: height)
    }

    func expandedOriginX(width: CGFloat, in screen: CGRect) -> CGFloat {
        min(max(cutout.midX - width / 2, screen.minX), screen.maxX - width)
    }
}

@MainActor
private final class NotchIndicatorPanel: NSPanel {
    var acceptsKeyboardInput = false
    override var canBecomeKey: Bool { acceptsKeyboardInput }
    override var canBecomeMain: Bool { false }
}

/// Owns only presentation; recording and meeting state remain in the existing controller.
@MainActor
final class NotchIndicatorController {
    #if DEBUG
    private static let lifecycleLogger = Logger(subsystem: "com.muesli.native", category: "NotchLifecycle")
    #endif

    /// Local debug metadata only: no transcript, tool response, or application names.
    private func logPresentation(_ action: String) {
        #if DEBUG
        let frame = panel.map { NSStringFromRect($0.frame) } ?? "none"
        Self.lifecycleLogger.notice("\(action, privacy: .public) active=\(self.visibility.active) visible=\(self.isVisible) appHidden=\(NSApp?.isHidden ?? false) hasContent=\(self.panel?.contentView != nil) frame=\(frame, privacy: .public)")
        #endif
    }

    private var panel: NSPanel?
    private var geometry: NotchIndicatorGeometry?
    private var title = "Ready"
    private var detail = ""
    private var recording = false
    /// Bars shown while preparing or processing, matching the floating pill.
    private(set) var waveformActivity: IndicatorWaveformDynamics.SyntheticActivity?
    private(set) var insertionStopReason: BufferedDictationInsertionStopReason?
    private var paused = false
    private var meeting = false
    private(set) var meetingStatus: String?
    private var handsFree = false
    /// Plain dictation drops its words and draws voice dots, exactly while
    /// the floating pill draws its plain look. A finished session keeps it
    /// while it dissolves.
    private(set) var plainDictation = false
    /// Keeps the last rendered dots frozen (without sampling mic levels)
    /// while a finished plain dictation fades out.
    private(set) var freezesPlainWaveform = false
    /// Fired when a `NotchStatus` ends (hidden, expired, or replaced).
    var onStatusEnded: ((NotchStatus) -> Void)?
    private var activationID = 0
    private var completionID = 0
    private var dismissActivity: DispatchWorkItem?
    private var visibility = NotchActivityVisibility()
    private var icon = NSImage()
    private var accent = RecordingIndicatorPalette.accent(hex: "")
    private var instructionPanel: NSPanel?
    private var question: ComputerUseQuestionSession?
    private var instruction: String?
    private var instructionStatus = ""
    private var toolResults: [NotchToolResult] = []
    private(set) var appName = ""
    private(set) var appIcon: NSImage?
    private var transcriptHovered = false
    private var transcriptDismissed = false
    private var transcriptExit: DispatchWorkItem?
    var meetingTranscriptEnabled = false {
        didSet {
            guard oldValue != meetingTranscriptEnabled else { return }
            transcriptDismissed = false
            if !meetingTranscriptEnabled { closeMeetingTranscript() }
        }
    }
    private lazy var meetingTranscript = FloatingMeetingTranscriptPanelController(
        usesNotchBackground: true,
        onHoverChanged: { [weak self] in self?.setMeetingTranscriptHovered($0) },
        onOpenNotes: { [weak self] in self?.closeMeetingTranscript(); self?.onOpenMeetingNotes?() },
        onDismiss: { [weak self] in self?.dismissMeetingTranscript() },
        onTogglePause: { [weak self] in self?.onToggleMeetingPause?() }
    )
    var onOpenMeetingNotes: (() -> Void)?
    var meetingTranscriptFrame: CGRect? {
        meetingTranscript.isVisible ? instructionPanel?.frame : nil
    }

    func updateMeetingTranscript(transcript: String, partialYou: String, partialOthers: String) {
        meetingTranscript.update(transcript: transcript, partialYou: partialYou, partialOthers: partialOthers)
    }

    func setMeetingTranscriptHovered(_ hovered: Bool) {
        transcriptExit?.cancel()
        guard meeting, recording, meetingTranscriptEnabled else { return }
        if hovered {
            guard !transcriptDismissed else { return }
            transcriptHovered = true
            renderInstruction()
        } else {
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let point = self.pointerLocation()
                guard self.panel?.frame.contains(point) != true,
                      self.meetingTranscriptFrame?.contains(point) != true else { return }
                self.transcriptDismissed = false
                self.closeMeetingTranscript()
            }
            transcriptExit = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: work)
        }
    }

    func dismissMeetingTranscript() {
        transcriptDismissed = true
        closeMeetingTranscript()
    }

    var expandedPanelFrame: CGRect? {
        instructionPanel?.isVisible == true ? instructionPanel?.frame : nil
    }

    private func closeMeetingTranscript(renderImmediately: Bool = true) {
        transcriptExit?.cancel()
        transcriptHovered = false
        meetingTranscript.hide()
        if renderImmediately { renderInstruction() }
    }

    private var expanded = true
    private var screenBounds = CGRect.zero
    private var requiresReview = false
    private(set) var quillAnswer: String?
    private(set) var quillQuestion: String?
    private var onQuillDismiss: (() -> Void)?
    private var onQuillFollowUp: (() -> Void)?
    private(set) var outcome: NotchOutcome?
    private(set) var status: NotchStatus?
    private(set) var statusDismissAt: Date?
    var statusMessage: String? { status == nil ? nil : instruction }
    // AppKit can keep an ordered panel marked visible while WindowServer omits it
    // from the current desktop. Query just our own window; no screen capture.
    private var recordingPanelCheck: Task<Void, Never>?
    var onRecordingPanelUnavailable: (() -> Void)?
    private let isPanelOnScreen: @MainActor (NSPanel) async -> Bool

    static func windowServerShows(_ panel: NSPanel) async -> Bool {
        let id = CGWindowID(panel.windowNumber)
        return await Task.detached {
            let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]]
            return info?.first?[kCGWindowIsOnscreen as String] as? Bool == true
        }.value
    }

    private let baseGeometry: @MainActor (NSScreen) -> NotchIndicatorGeometry?
    private let scansMenuBar: Bool
    private var menuBarItems: [CGRect] = []
    private var clearanceTask: Task<Void, Never>?

    private func resolveGeometry(_ screen: NSScreen) -> NotchIndicatorGeometry? {
        baseGeometry(screen)?.clearingMenuBar(menuBarItems)
    }

    private let pointerLocation: () -> NSPoint
    private let makeFeedbackCapturePanel: @MainActor () -> NSPanel
    private let scheduleOutcomeDismissal: @MainActor (TimeInterval, DispatchWorkItem) -> Void

    init(resolveGeometry: (@MainActor (NSScreen) -> NotchIndicatorGeometry?)? = nil,
         isPanelOnScreen: @escaping @MainActor (NSPanel) async -> Bool = NotchIndicatorController.windowServerShows,
         pointerLocation: @escaping () -> NSPoint = { NSEvent.mouseLocation },
         scheduleOutcomeDismissal: @escaping @MainActor (TimeInterval, DispatchWorkItem) -> Void = { duration, work in
             DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
         },
         makeFeedbackCapturePanel: @escaping @MainActor () -> NSPanel = {
             NotchIndicatorPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
         }) {
        self.isPanelOnScreen = isPanelOnScreen
        self.pointerLocation = pointerLocation
        self.baseGeometry = resolveGeometry ?? NotchIndicatorController.geometry
        self.scansMenuBar = resolveGeometry == nil
        self.scheduleOutcomeDismissal = scheduleOutcomeDismissal
        self.makeFeedbackCapturePanel = makeFeedbackCapturePanel
    }
    var onReview: (() -> Void)?
    var onOpenHome: (() -> Void)?
    var onCancel: (() -> Void)?
    var onToggleMeetingPause: (() -> Void)?
    var onStopMeeting: (() -> Void)?
    var onStopRecording: (() -> Void)?
    var powerProvider: (() -> Float)?

    var isVisible: Bool { panel?.isVisible == true }
    var screenFrame: CGRect? { isVisible ? panel?.frame : nil }

    static func geometry(for screen: NSScreen) -> NotchIndicatorGeometry? {
        NotchIndicatorGeometry.presentation(screen: screen.frame, visibleFrame: screen.visibleFrame,
            topInset: screen.safeAreaInsets.top,
            left: screen.auxiliaryTopLeftArea, right: screen.auxiliaryTopRightArea)
    }

    private nonisolated static func menuBarItemFrames(desktopTop: CGFloat, level: Int) -> [CGRect] {
        guard let owner = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.controlcenter").first,
              let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, 0) as? [[String: Any]] else { return [] }
        return windows.compactMap { window -> CGRect? in
            guard window[kCGWindowOwnerPID as String] as? Int32 == owner.processIdentifier,
                  window[kCGWindowLayer as String] as? Int == level,
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds) else { return nil }
            return CGRect(x: rect.minX, y: desktopTop - rect.maxY, width: rect.width, height: rect.height)
        }
    }

    private func refreshMenuBarClearance(on screen: NSScreen) {
        clearanceTask?.cancel()
        guard let base = baseGeometry(screen), base.cutout.width > 0,
              let desktopTop = NSScreen.screens.first?.frame.maxY else { return }
        let scansMenuBar = self.scansMenuBar
        let level = NSWindow.Level.statusBar.rawValue
        clearanceTask = Task { [weak self] in
            // Give Control Centre time to place its microphone item after capture starts.
            if self?.recording == true {
                do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            }
            let items = scansMenuBar ? await Task.detached {
                Self.menuBarItemFrames(desktopTop: desktopTop, level: level)
            }.value : []
            guard !Task.isCancelled, let self else { return }
            self.menuBarItems = items
            let updated = base.clearingMenuBar(items)
            if self.recording && !updated.hasRoomForRecordingControls {
                self.onRecordingPanelUnavailable?()
            } else if self.geometry != updated {
                self.geometry = updated
                self.render()
            }
        }
    }

    /// Retire only feedback, retaining its host for a later style transition.
    func dismissFeedbackCapturePreservingActivity() {
        guard panel?.contentView is NSHostingView<FeedbackCapturePillView> else { return }
        panel?.orderOut(nil)
    }

    /// The feedback surface shares its state and controls with the floating pill.
    @discardableResult
    func showFeedbackCapture(on screen: NSScreen, view: FeedbackCapturePillView) -> Bool {
        guard let geometry = resolveGeometry(screen) else { return false }
        let hosting: NSHostingView<FeedbackCapturePillView>
        if let current = panel?.contentView as? NSHostingView<FeedbackCapturePillView> {
            hosting = current; hosting.rootView = view
        } else {
            hide()
            if panel == nil { panel = makeFeedbackCapturePanel() }
            hosting = NSHostingView(rootView: view)
            panel?.contentView = hosting
        }
        guard let panel else { return false }
        panel.level = .statusBar; panel.backgroundColor = .clear; panel.isOpaque = false
        panel.hasShadow = false; panel.hidesOnDeactivate = false; panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllApplications, .canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        let size = hosting.fittingSize
        // Leave the camera housing clear, using the existing geometry's placement.
        let frame = geometry.frame()
        panel.setFrame(NSRect(x: screen.frame.midX - size.width / 2,
            y: min(frame.minY, screen.visibleFrame.maxY) - size.height - 4,
            width: size.width, height: size.height), display: true)
        self.panel = panel
        panel.orderFrontRegardless()
        return true
    }

    @discardableResult
    func show(on screen: NSScreen, title: String, detail: String,
              recording: Bool, paused: Bool, meeting: Bool, handsFree: Bool, active: Bool, icon: NSImage,
              accent: NSColor, instruction: String? = nil, instructionStatus: String = "",
              appName: String = "", appIcon: NSImage? = nil, question: ComputerUseQuestionSession? = nil,
              toolResults: [NotchToolResult] = [], status: NotchStatus? = nil,
              meetingStatus: String? = nil, insertionStopReason: BufferedDictationInsertionStopReason? = nil,
              waveformActivity: IndicatorWaveformDynamics.SyntheticActivity? = nil, plainDictation: Bool = false,
              renderImmediately: Bool = true) -> Bool {
        guard let geometry = resolveGeometry(screen) else { hide(); return false }
        if !recording { cancelRecordingPanelCheck() }
        let continuesStatus = status != nil && self.status == status && isVisible
        quillAnswer = nil
        quillQuestion = nil
        onQuillDismiss = nil
        onQuillFollowUp = nil
        requiresReview = false
        let previousStatus = self.status
        let wasPlain = self.plainDictation && (self.visibility.active || self.freezesPlainWaveform)
        self.status = status
        statusDismissAt = nil
        outcome = status == .warning ? .needsInput : (status == .success ? .success : nil)
        dismissActivity?.cancel()
        dismissActivity = nil
        let now = Date()
        if active && !visibility.active {
            expanded = true
            activationID += 1
            completionID = 0
        }
        guard visibility.update(active: active, now: now) else {
            hide()
            // Supported but intentionally hidden: do not show the floating fallback.
            return true
        }
        self.icon = icon
        if self.question?.id != question?.id { expanded = true }
        self.question = question
        self.instruction = instruction
        self.instructionStatus = instructionStatus
        self.toolResults = toolResults
        self.appName = appName
        self.appIcon = appIcon
        if self.screenBounds != screen.visibleFrame {
            transcriptDismissed = false
        }
        self.screenBounds = screen.visibleFrame
        self.accent = accent
        self.geometry = geometry
        self.title = title
        self.detail = detail
        self.meetingStatus = meetingStatus
        self.recording = recording
        self.waveformActivity = recording || !active || status != nil ? nil : waveformActivity
        self.insertionStopReason = recording && !meeting ? insertionStopReason : nil
        if active {
            // Statuses and insertion stops keep their labelled presentation.
            self.plainDictation = plainDictation && status == nil && self.insertionStopReason == nil
            self.freezesPlainWaveform = false
        } else if wasPlain && status == nil && self.outcome == nil {
            self.plainDictation = true
            self.freezesPlainWaveform = true
        } else if status != nil || self.outcome != nil {
            self.freezesPlainWaveform = false
        }
        self.paused = paused
        if !meeting || !recording {
            closeMeetingTranscript(renderImmediately: false)
            meetingTranscript.reset()
            transcriptDismissed = false
        }
        meetingTranscript.setPaused(paused)
        self.meeting = meeting
        self.handsFree = handsFree
        if panel == nil {
            panel = makeRecordingPanel(frame: geometry.frame())
        }
        if status != nil && !continuesStatus { expanded = true }
        if renderImmediately {
            render()
            panel?.orderFrontRegardless()
            if recording, let panel {
                verifyRecordingPanel(panel)
            }
        }
        refreshMenuBarClearance(on: screen)
        if let previousStatus, status != previousStatus {
            onStatusEnded?(previousStatus)
        }
        logPresentation("show")
        scheduleDismissal()
        return true
    }

    private func makeRecordingPanel(frame: CGRect) -> NSPanel {
        let panel = NotchIndicatorPanel(contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllApplications, .canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        return panel
    }

    private func verifyRecordingPanel(_ initialPanel: NSPanel) {
        guard recordingPanelCheck == nil else { return }
        recordingPanelCheck = Task { @MainActor [weak self] in
            var candidate = initialPanel
            for attempt in 0..<2 {
                do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                guard let self, self.panel === candidate, self.recording else { return }
                let visible = await self.isPanelOnScreen(candidate)
                guard !Task.isCancelled, self.panel === candidate, self.recording else { return }
                if visible {
                    if attempt == 1 { self.logPresentation("replacement confirmed on screen") }
                    self.recordingPanelCheck = nil
                    return
                }
                if attempt == 0 {
                    self.logPresentation("recording absent from WindowServer: replace")
                    let replacement = self.makeRecordingPanel(frame: candidate.frame)
                    candidate.orderOut(nil)
                    candidate.contentView = nil
                    candidate.close()
                    self.panel = replacement
                    self.render()
                    replacement.orderFrontRegardless()
                    candidate = replacement
                } else {
                    self.logPresentation("replacement absent from WindowServer: fallback")
                    self.recordingPanelCheck = nil
                    self.onRecordingPanelUnavailable?()
                }
            }
        }
    }

    func cancelRecordingPanelCheck() {
        recordingPanelCheck?.cancel()
        recordingPanelCheck = nil
    }

    private func scheduleDismissal() {
        dismissActivity?.cancel()
        dismissActivity = nil
        if let deadline = visibility.dismissAt {
            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.visibility.active,
                      self.visibility.dismissAt == deadline else { return }
                self.hide(fadingOut: true)
            }
            dismissActivity = work
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0, deadline.timeIntervalSinceNow), execute: work)
        }
    }

    /// `fadingOut` dissolves a finished activity. The panel is released at once,
    /// so a new activity builds a fresh one instead of racing the fade.
    func hide(reason: String = #function, fadingOut: Bool = false) {
        cancelRecordingPanelCheck()
        let endedStatus = status
        waveformActivity = nil
        plainDictation = false
        freezesPlainWaveform = false
        clearanceTask?.cancel()
        closeMeetingTranscript(renderImmediately: false)
        transcriptDismissed = false
        logPresentation("hide from \(reason)")
        quillAnswer = nil
        quillQuestion = nil
        onQuillDismiss = nil
        onQuillFollowUp = nil
        status = nil
        insertionStopReason = nil
        statusDismissAt = nil
        outcome = nil
        requiresReview = false
        instructionPanel?.orderOut(nil)
        instructionPanel?.contentView = nil
        instruction = nil
        question = nil
        dismissActivity?.cancel()
        dismissActivity = nil
        visibility = NotchActivityVisibility()
        completionID = 0
        if fadingOut, let retiring = panel, retiring.isVisible,
           retiring.contentView is NSHostingView<NotchIndicatorView> {
            panel = nil
            retiring.ignoresMouseEvents = true
            NSAnimationContext.runAnimationGroup { context in
                context.duration = FloatingIndicatorController.exitFadeDuration
                context.timingFunction = CAMediaTimingFunction(name: .easeIn)
                retiring.animator().alphaValue = 0
            } completionHandler: {
                retiring.orderOut(nil)
                // Releasing the hosted view cancels waveform/activation tasks.
                retiring.contentView = nil
                retiring.close()
            }
            if let endedStatus { onStatusEnded?(endedStatus) }
            return
        }
        panel?.orderOut(nil)
        // Releasing the hosted view cancels waveform/activation tasks while hidden.
        panel?.contentView = nil
        if let endedStatus { onStatusEnded?(endedStatus) }
    }

    /// Geometry-only update: retain the result, disclosure state, callbacks and
    /// original dismissal task. A detached built-in display must not lose a
    /// pending review; show that existing result below the external menu bar.
    @discardableResult
    func refreshOutcomePlacement(on screen: NSScreen?) -> Bool {
        guard outcome != nil || status != nil || quillAnswer != nil else { return false }
        guard let screen else { return true }
        let resolved = resolveGeometry(screen)
        if status != nil && resolved == nil { return false }
        screenBounds = screen.visibleFrame
        geometry = resolved ?? NotchIndicatorGeometry(
            cutout: CGRect(x: screen.visibleFrame.midX, y: screen.visibleFrame.maxY - 32,
                           width: 0, height: 32), wingWidth: 110)
        render()
        panel?.orderFrontRegardless()
        refreshMenuBarClearance(on: screen)
        return true
    }

    @discardableResult
    func showStatus(on screen: NSScreen, kind: NotchStatus, message: String,
                    duration: TimeInterval? = nil) -> Bool {
        if duration == nil, status == kind, instruction == message, isVisible {
            if refreshOutcomePlacement(on: screen) { return true }
            hide()
            return false
        }
        let title: String
        let color: NSColor
        switch kind {
        case .loading: title = "Working"; color = .systemBlue
        case .warning: title = "Notice"; color = .systemYellow
        case .success: title = "Done"; color = .systemGreen
        case .cursor: title = "Computer use"; color = .systemBlue
        case .copied: title = "Copied"; color = IndicatorWaveformDynamics.voiceColor
        case .hint: title = "Tip"; color = IndicatorWaveformDynamics.voiceColor
        case .nothingHeard: title = "Dictation"; color = IndicatorWaveformDynamics.voiceColor
        }
        let symbol: String
        switch kind {
        case .copied: symbol = "doc.on.clipboard"
        case .hint: symbol = "keyboard"
        default: symbol = "waveform"
        }
        guard show(on: screen, title: title, detail: message, recording: false,
                   paused: false, meeting: false, handsFree: false, active: true,
                   icon: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage(),
                   accent: color, instruction: message, status: kind) else { return false }
        if let duration {
            statusDismissAt = Date().addingTimeInterval(duration)
            let work = DispatchWorkItem { [weak self] in self?.hide() }
            dismissActivity = work
            DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
        }
        return true
    }

    func showCompletion() {
        guard outcome == nil else { return }
        guard isVisible, !visibility.active else { return }
        visibility.complete(now: Date())
        completionID += 1
        render()
        scheduleDismissal()
    }

    @discardableResult
    func showOutcome(on screen: NSScreen, outcome: NotchOutcome, instruction: String?, message: String, icon: NSImage) -> Bool {
        guard show(on: screen, title: outcome.title, detail: message, recording: false, paused: false,
                   meeting: false, handsFree: false, active: true,
                   icon: icon, accent: outcome.color,
                   instruction: outcome == .success ? nil : (instruction ?? message), instructionStatus: message) else { return false }
        self.outcome = outcome
        requiresReview = outcome == .needsInput
        expanded = true
        render()
        if let duration = outcome.duration {
            let work = DispatchWorkItem { [weak self] in self?.hide() }
            dismissActivity = work
            scheduleOutcomeDismissal(duration, work)
        }
        return true
    }

    @discardableResult
    func showQuillAnswer(_ answer: String, question: String? = nil, on screen: NSScreen, onDismiss: @escaping () -> Void,
                         onFollowUp: @escaping () -> Void) -> Bool {
        guard show(on: screen, title: "Quill", detail: "Response", recording: false, paused: false,
            meeting: false, handsFree: false, active: true, icon: QuillIcon.image(), accent: .white,
            instruction: answer, renderImmediately: false) else { return false }
        quillAnswer = answer
        quillQuestion = question
        onQuillDismiss = onDismiss
        onQuillFollowUp = onFollowUp
        expanded = true
        render()
        panel?.orderFrontRegardless()
        return true
    }

    func updateQuillQuestion(_ question: String) {
        guard quillAnswer != nil else { return }
        quillQuestion = question
        render()
    }

    private func dismissQuillAnswer() {
        guard quillAnswer != nil else { return }
        let callback = onQuillDismiss
        hide()
        callback?()
    }

    func toggleInstructionExpansion() {
        expanded.toggle()
        render()
    }

    private func render() {
        guard let geometry, let panel else { return }
        let frame = geometry.frame()
        panel.setFrame(frame, display: true)
        let view = NotchIndicatorView(geometry: geometry, active: visibility.active, activationID: activationID,
            completionID: completionID, handsFree: handsFree, accent: accent,
            title: title, detail: detail, recording: recording, paused: paused, meeting: meeting,
            meetingStatus: meetingStatus, icon: icon,
            onCancel: { [weak self] in self?.cancelOrDismiss() },
            onToggleMeetingPause: { [weak self] in self?.onToggleMeetingPause?() },
            onStopMeeting: { [weak self] in self?.onStopMeeting?() },
            onStopRecording: { [weak self] in self?.onStopRecording?() },
            onOpenHome: { [weak self] in self?.onOpenHome?() },
            hasInstruction: instruction != nil || question != nil, expanded: expanded, requiresReview: requiresReview, outcome: outcome, isStatus: status != nil || quillAnswer != nil, isQuillAnswer: quillAnswer != nil,
            isCopied: status == .copied, isQuietStatus: status?.isQuiet == true,
            onToggleInstruction: { [weak self] in self?.toggleInstructionExpansion() },
            power: { [weak self] in self?.powerProvider?() ?? -160 },
            onHover: { [weak self] in self?.setMeetingTranscriptHovered($0) },
            waveformActivity: waveformActivity, plainDictation: plainDictation,
            frozenPlainDots: freezesPlainWaveform)
        if let hosting = panel.contentView as? NSHostingView<NotchIndicatorView> {
            hosting.rootView = view
        } else {
            panel.contentView = NSHostingView(rootView: view)
        }
        renderInstruction()
    }

    private func renderInstruction() {
        let showsTranscript = meeting && recording && meetingTranscriptEnabled && transcriptHovered
        let showsInstruction = expanded && (question != nil || instruction?.isEmpty == false)
        let warning = showsInstruction ? nil : insertionStopReason
        guard let geometry, visibility.active, showsTranscript || showsInstruction || warning != nil else {
            meetingTranscript.hide()
            instructionPanel?.orderOut(nil)
            instructionPanel?.contentView = nil
            return
        }
        if instructionPanel == nil {
            let panel = NotchIndicatorPanel(contentRect: .zero,
                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.level = .statusBar
            panel.backgroundColor = .clear
            panel.isOpaque = false
            panel.hasShadow = false
            panel.hidesOnDeactivate = false
            panel.isReleasedWhenClosed = false
            panel.collectionBehavior = [.canJoinAllApplications, .canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            instructionPanel = panel
        }
        instructionPanel?.ignoresMouseEvents = warning != nil
        if showsTranscript, let instructionPanel {
            let size = FloatingMeetingTranscriptPlacement.panelSize
            let frame = CGRect(x: geometry.expandedOriginX(width: size.width, in: screenBounds),
                y: max(screenBounds.minY, geometry.cutout.minY - size.height),
                width: size.width, height: size.height)
            (instructionPanel as? NotchIndicatorPanel)?.acceptsKeyboardInput = false
            if !meetingTranscript.isVisible {
                instructionPanel.contentView = NSView(frame: CGRect(origin: .zero, size: size))
            }
            instructionPanel.setFrame(frame, display: true)
            if let container = instructionPanel.contentView {
                meetingTranscript.show(in: container, frame: container.bounds)
            }
            instructionPanel.orderFrontRegardless()
            return
        }
        meetingTranscript.hide()
        (instructionPanel as? NotchIndicatorPanel)?.acceptsKeyboardInput = question != nil
        if let warning, let instructionPanel {
            if instructionPanel.isKeyWindow { instructionPanel.resignKey() }
            let bar = geometry.frame()
            let view = NotchInsertionWarning(reason: warning, width: bar.width)
            let hosting: NSHostingView<NotchInsertionWarning>
            if let current = instructionPanel.contentView as? NSHostingView<NotchInsertionWarning> {
                hosting = current
                hosting.rootView = view
            } else {
                hosting = NSHostingView(rootView: view)
                instructionPanel.contentView = hosting
            }
            let height = ceil(hosting.fittingSize.height)
            instructionPanel.setFrame(CGRect(x: bar.minX, y: bar.minY - height,
                                             width: bar.width, height: height), display: true)
            instructionPanel.orderFrontRegardless()
            return
        }
        if let quillAnswer {
            let width = min(geometry.frame().width, screenBounds.width)
            let naturalHeight = QuillAssistantLayout.contentHeight(answer: quillAnswer, question: quillQuestion, width: width)
            let height = QuillAssistantLayout.height(contentHeight: naturalHeight,
                maximumHeight: min(420, screenBounds.height))
            let frame = CGRect(x: geometry.expandedOriginX(width: width, in: screenBounds),
                y: max(screenBounds.minY, geometry.cutout.minY - height), width: width, height: height)
            let view = QuillAssistantView(answer: quillAnswer, question: quillQuestion,
                contentHeight: max(1, height - QuillAssistantLayout.chromeHeight),
                onFollowUp: { [weak self] in
                    guard let self, self.quillAnswer != nil else { return }
                    self.onQuillFollowUp?()
                },
                onDismiss: { [weak self] in self?.dismissQuillAnswer() })
            if let hosting = instructionPanel?.contentView as? NSHostingView<QuillAssistantView> {
                hosting.rootView = view
            } else { instructionPanel?.contentView = NSHostingView(rootView: view) }
            instructionPanel?.setFrame(frame, display: true)
            instructionPanel?.orderFrontRegardless()
            return
        }
        if status != nil {
            let bar = geometry.frame()
            let frame = CGRect(x: bar.minX,
                y: max(screenBounds.minY, bar.minY - 64), width: bar.width, height: 64)
            let view = NotchStatusView(message: instruction ?? "")
            if let hosting = instructionPanel?.contentView as? NSHostingView<NotchStatusView> {
                hosting.rootView = view
            } else { instructionPanel?.contentView = NSHostingView(rootView: view) }
            instructionPanel?.setFrame(frame, display: true)
            instructionPanel?.orderFrontRegardless()
            return
        }
        if let question {
            let size = ComputerUseQuestionLayout.size(in: screenBounds)
            let frame = CGRect(x: geometry.expandedOriginX(width: size.width, in: screenBounds),
                y: max(screenBounds.minY, geometry.cutout.minY - size.height), width: size.width, height: size.height)
            let view = ComputerUseQuestionView(session: question, notch: true,
                onCollapse: { [weak self] in self?.expanded = false; self?.render() }, accent: Color(nsColor: accent))
            if let hosting = instructionPanel?.contentView as? NSHostingView<ComputerUseQuestionView> {
                hosting.rootView = view
            } else { instructionPanel?.contentView = NSHostingView(rootView: view) }
            instructionPanel?.setFrame(frame, display: true)
            instructionPanel?.orderFrontRegardless()
            return
        }
        if instructionPanel?.isKeyWindow == true { instructionPanel?.resignKey() }
        let frame = geometry.instructionFrame(in: screenBounds, requiresReview: requiresReview, resultCount: toolResults.count)
        let view = NotchLiveInstructionView(instruction: instruction ?? "", status: instructionStatus,
            appName: appName, appIcon: appIcon, accent: Color(nsColor: accent),
            requiresReview: requiresReview, outcome: outcome, toolResults: toolResults,
            onReview: { [weak self] in self?.onReview?(); self?.hide() },
            onCollapse: { [weak self] in self?.expanded = false; self?.render() },
            onCancel: { [weak self] in self?.cancelOrDismiss() })
        if let hosting = instructionPanel?.contentView as? NSHostingView<NotchLiveInstructionView> {
            hosting.rootView = view
        } else { instructionPanel?.contentView = NSHostingView(rootView: view) }
        instructionPanel?.setFrame(frame, display: true)
        instructionPanel?.orderFrontRegardless()
    }

    private func cancelOrDismiss() {
        if quillAnswer != nil { dismissQuillAnswer() }
        else if outcome != nil || status != nil { hide() } else { onCancel?() }
    }
}

private struct NotchInsertionWarning: View {
    let reason: BufferedDictationInsertionStopReason
    let width: CGFloat

    var body: some View {
        Text(reason.title)
            .font(MuesliTheme.font(size: 12, weight: .medium))
            .foregroundStyle(.yellow)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(width: width)
            .background(.black)
            .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: 12, bottomTrailingRadius: 12))
            .accessibilityLabel(reason.detail)
    }
}

private struct NotchStatusView: View {
    let message: String

    var body: some View {
        Text(message)
            .font(MuesliTheme.font(size: 13, weight: .medium))
            .foregroundStyle(.white)
            .multilineTextAlignment(.center)
            .lineLimit(2)
            .help(message)
            .padding(.horizontal, 18)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.black)
            .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: 18, bottomTrailingRadius: 18))
            .preferredColorScheme(.dark)
    }
}

struct NotchLiveInstructionView: View {
    let instruction: String
    let status: String
    let appName: String
    let appIcon: NSImage?
    let accent: Color
    var requiresReview = false
    var outcome: NotchOutcome? = nil
    var toolResults: [NotchToolResult] = []
    var onReview: () -> Void = {}
    let onCollapse: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                if let appIcon { Image(nsImage: appIcon).resizable().frame(width: 18, height: 18) }
                Text(appName.isEmpty ? "Instruction" : appName).font(MuesliTheme.font(.caption)).foregroundStyle(.white.opacity(0.65))
                Spacer()
                Button(action: onCollapse) { Image(systemName: "chevron.up") }
                    .accessibilityLabel("Collapse instruction")
            }
            ScrollView {
                Text(instruction).font(MuesliTheme.font(size: 13, weight: .medium))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            HStack {
                if outcome != nil || requiresReview {
                    Image(systemName: "exclamationmark.bubble").foregroundStyle(accent)
                } else { ProgressView().controlSize(.small).tint(accent) }
                Text(status).font(MuesliTheme.font(.caption)).lineLimit(2)
                Spacer()
                Button(outcome != nil || requiresReview ? "Dismiss" : "Cancel", action: onCancel).buttonStyle(.bordered)
            }
            if !requiresReview && outcome == nil {
                ForEach(toolResults.suffix(3)) { result in
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: result.failed ? "exclamationmark.circle" : "checkmark.circle")
                            .foregroundStyle(result.failed ? Color.orange : accent)
                            .accessibilityLabel(result.failed ? "Tool did not complete" : "Tool response")
                        Text(result.message)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .font(MuesliTheme.font(size: 10))
                    .foregroundStyle(.white.opacity(0.75))
                    .frame(minHeight: 28, alignment: .top)
                    .help("Full response available in Timeline")
                }
            }
            if requiresReview {
                Text("Your attention is needed. Review the details in muesli.")
                    .font(MuesliTheme.caption()).foregroundStyle(.white.opacity(0.65))
                Button("Review in app", action: onReview).buttonStyle(.borderedProminent)
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(white: 0.055))
        .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: 18, bottomTrailingRadius: 18))
        .overlay {
            UnevenRoundedRectangle(bottomLeadingRadius: 18, bottomTrailingRadius: 18)
                .strokeBorder(accent.opacity(0.5), lineWidth: 0.75).allowsHitTesting(false)
        }
        .font(MuesliTheme.callout())
        .foregroundStyle(.white).tint(accent).preferredColorScheme(.dark)
    }
}

struct NotchIndicatorView: View {
    private static let recordingMark = MenuBarIconRenderer.make()
    /// The design guide's smallest hit region for an icon action.
    static let controlTarget: CGFloat = 28
    /// Hands-free cancel and finish sit this far in from the notch's outer edges.
    private static let controlEdgeInset: CGFloat = 2
    /// Home's inset at each end of the left wing, as before cancel had a target.
    private static let homeInset: CGFloat = 7
    /// Where the edge light rests after an activation's brief flare.
    nonisolated static let settledEdgeIntensity = 0.18

    /// The accent-tinted light along the notch's edge.
    static func edgeLight(accent: NSColor, intensity: Double) -> LinearGradient {
        LinearGradient(colors: [Color(nsColor: accent).opacity(intensity), .white.opacity(0.07),
                                Color(nsColor: accent).opacity(intensity * 0.6)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    /// Plain dictation's controls: none while the key is held (Esc still
    /// cancels), cancel and finish hands-free. Meetings keep pause and stop.
    static func dictationControls(handsFree: Bool, recording: Bool, meeting: Bool) -> [NotchDictationControl] {
        recording && handsFree && !meeting ? [.cancel, .finish] : []
    }

    /// Plain dictation's hit targets, each in its own wing's coordinates.
    struct PlainTargets: Equatable {
        /// Opens Home; it starts after cancel while cancel is shown.
        var home: CGRect
        /// Hands-free cancel, at the left wing's outer edge.
        var cancel: CGRect
        /// Hands-free finish, at the right wing's outer edge.
        var finish: CGRect
    }

    /// Cancel and finish each get a target 28 pt wide and the notch's full height,
    /// and Home gives way to cancel, so no two targets overlap. The mark, the
    /// glyphs and the dots keep their places; only cancel moves, to mirror finish.
    static func plainTargets(in geometry: NotchIndicatorGeometry, showsCancel: Bool) -> PlainTargets {
        let height = geometry.cutout.height
        let controlHeight = max(controlTarget, height)
        let cancel = CGRect(x: controlEdgeInset, y: 0, width: controlTarget, height: controlHeight)
        let homeStart = showsCancel ? cancel.maxX : homeInset
        let home = CGRect(x: homeStart, y: 0,
                          width: max(0, geometry.leftWingWidth - homeInset - homeStart), height: height)
        let finish = CGRect(x: geometry.rightWingWidth - controlEdgeInset - controlTarget, y: 0,
                            width: controlTarget, height: controlHeight)
        return PlainTargets(home: home, cancel: cancel, finish: finish)
    }

    let geometry: NotchIndicatorGeometry
    let active: Bool
    let activationID: Int
    let completionID: Int
    let handsFree: Bool
    let accent: NSColor
    let title: String
    let detail: String
    let recording: Bool
    let paused: Bool
    let meeting: Bool
    let meetingStatus: String?
    let icon: NSImage
    let onCancel: () -> Void
    let onToggleMeetingPause: () -> Void
    let onStopMeeting: () -> Void
    let onStopRecording: () -> Void
    let onOpenHome: () -> Void
    let hasInstruction: Bool
    let expanded: Bool
    let requiresReview: Bool
    let outcome: NotchOutcome?
    var isStatus = false
    var isQuillAnswer = false
    /// A finished check instead of the working spinner, like the pill's Copied chip.
    var isCopied = false
    /// A tip or "Didn't catch that": nothing is working, so no spinner.
    var isQuietStatus = false
    let onToggleInstruction: () -> Void
    let power: () -> Float
    var onHover: (Bool) -> Void = { _ in }
    var waveformActivity: IndicatorWaveformDynamics.SyntheticActivity? = nil
    /// Mark and voice dots without state words, like the floating pill.
    var plainDictation = false
    /// Keep the last dot frame frozen during dismissal fade-out.
    var frozenPlainDots = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var plainControls: [NotchDictationControl] {
        plainDictation && active
            ? Self.dictationControls(handsFree: handsFree, recording: recording, meeting: meeting) : []
    }

    /// Live bars while recording; synthetic bars while preparing or processing,
    /// and frozen final dots while a finished plain dictation fades out.
    private var showsWaveform: Bool {
        ((recording && !paused) || (active && waveformActivity != nil) || (plainDictation && frozenPlainDots))
            && outcome == nil && !isStatus
    }
    @State private var edgeIntensity = Self.settledEdgeIntensity

    private var silhouette: UnevenRoundedRectangle {
        UnevenRoundedRectangle(bottomLeadingRadius: 12, bottomTrailingRadius: 12)
    }

    private var waveformWidth: CGFloat {
        let controlWidth: CGFloat = active ? (meeting ? 40 : (recording && handsFree ? 42 : 22)) : 0
        let gaps: CGFloat = active ? ((meeting || (recording && handsFree)) ? 8 : 4) : 0
        return max(0, min(58, geometry.rightWingWidth - 12 - controlWidth - gaps))
    }

    var body: some View {
        HStack(spacing: 0) {
            if geometry.cutout.width > 0 && min(geometry.leftWingWidth, geometry.rightWingWidth) < 78 {
                Menu {
                    Button("Open muesli home", action: onOpenHome)
                    if hasInstruction {
                        Button(expanded ? "Collapse instruction" : "Expand instruction", action: onToggleInstruction)
                    }
                    if active && meeting {
                        Button(paused ? "Resume meeting" : "Pause meeting", action: onToggleMeetingPause)
                        Button("Discard meeting…", action: onCancel)
                    } else if active && recording && handsFree {
                        Button("Cancel recording", action: onCancel)
                    }
                } label: {
                    Color.clear.frame(width: geometry.leftWingWidth, height: 24)
                        .contentShape(Rectangle())
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .accessibilityLabel(detail.isEmpty ? title : detail)
                .help(detail.isEmpty ? title : detail)
                .buttonStyle(.plain)
                .frame(width: geometry.leftWingWidth)
                .overlay {
                    HStack(spacing: 5) {
                        Image(nsImage: recording && !paused ? (Self.recordingMark ?? icon) : icon)
                            .resizable().scaledToFit().frame(width: 16, height: 16)
                        if showsWaveform && geometry.leftWingWidth >= 38 {
                            NotchWaveform(power: power, scrolling: handsFree, reduceMotion: reduceMotion, accent: accent,
                                          activity: recording ? nil : waveformActivity, voiceDots: plainDictation,
                                          frozen: !active && frozenPlainDots)
                                .frame(width: min(48, geometry.leftWingWidth - 29), height: 18)
                        }
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
                .clipped()
                Color.black.frame(width: geometry.cutout.width).allowsHitTesting(false).accessibilityHidden(true)
                Group {
                    if plainDictation && active {
                        // Hands-free finishes here, across the wing it has to
                        // itself; cancel stays in the wing's menu.
                        Button(action: onStopRecording) {
                            finishMark
                                .frame(width: geometry.rightWingWidth, height: geometry.cutout.height)
                                .contentShape(Rectangle())
                        }
                            .accessibilityLabel("Finish dictation")
                            .help("Finish dictation")
                            .modifier(NotchControlFade(visible: plainControls.contains(.finish)))
                    } else if active && (meeting || (recording && handsFree)) {
                        Button(action: meeting ? onStopMeeting : onStopRecording) {
                            Image(systemName: "stop.fill")
                        }.accessibilityLabel(meeting ? "Stop meeting recording" : "Finish recording")
                    } else if active {
                        Button(action: onCancel) {
                            Image(systemName: "xmark")
                        }.accessibilityLabel(outcome != nil || isStatus ? "Dismiss result" : "Cancel activity")
                    } else {
                        Color.clear
                    }
                }
                .frame(width: geometry.rightWingWidth)
                .clipped()
            } else if plainDictation {
                plainLeftWing
                // The physical camera region must stay black and noninteractive.
                Color.black.frame(width: geometry.cutout.width).allowsHitTesting(false)
                    .accessibilityHidden(true)
                plainRightWing
            } else {
                HStack(spacing: 4) {
                    if active && meeting {
                        Button(action: onCancel) {
                            Image(systemName: "xmark")
                                .font(.system(size: 9, weight: .semibold))
                                .frame(width: 22, height: 22)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("Discard meeting")
                        .help("Discard meeting…")
                    }
                    Button(action: onOpenHome) {
                        HStack(spacing: 5) {
                            if geometry.cutout.width == 0 || (!meeting && !hasInstruction) {
                                Image(nsImage: icon).resizable().scaledToFit().frame(width: 16, height: 16)
                            }
                            VStack(alignment: .leading, spacing: 0) {
                                Text(title).font(MuesliTheme.font(size: 10, weight: .semibold))
                                if let meetingStatus {
                                    Text(meetingStatus == "Meeting recording" ? "Meeting on" : meetingStatus)
                                        .font(MuesliTheme.font(size: 9)).foregroundStyle(.secondary)
                                }
                            }.lineLimit(1).minimumScaleFactor(0.8)
                        }
                        .frame(maxWidth: .infinity, minHeight: geometry.cutout.height)
                        .contentShape(Rectangle())
                    }
                    .accessibilityLabel("\(title). \(meetingStatus.map { $0 + ". " } ?? "")Open muesli home")
                    .help("Open muesli home")
                    if hasInstruction {
                        Button(action: onToggleInstruction) {
                            Image(systemName: expanded ? "chevron.up" : "chevron.down")
                                .frame(width: 20, height: 22)
                        }.accessibilityLabel(expanded ? "Collapse instruction" : "Expand instruction")
                    }
                }
                .padding(.horizontal, 7)
                .frame(width: geometry.leftWingWidth)

                // The physical camera region must stay black and noninteractive.
                Color.black.frame(width: geometry.cutout.width).allowsHitTesting(false)
                    .accessibilityHidden(true)

                HStack(spacing: 4) {
                    Group {
                        if showsWaveform {
                            NotchWaveform(power: power, scrolling: handsFree, reduceMotion: reduceMotion, accent: accent,
                                          activity: recording ? nil : waveformActivity)
                                .frame(width: waveformWidth,
                                       height: min(20, geometry.cutout.height - 8))
                        } else if paused {
                            Image(systemName: "pause.fill")
                        } else if let outcome {
                            Image(systemName: outcome == .success ? "circle.fill" : "exclamationmark.triangle.fill")
                        } else if isQuillAnswer {
                            Image(systemName: "text.bubble")
                        } else if isCopied {
                            Image(systemName: "checkmark")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(Color(nsColor: accent))
                        } else if isQuietStatus {
                            Color.clear
                        } else if active {
                            ProgressView().controlSize(.mini).tint(Color(nsColor: accent))
                        } else {
                            Color.clear
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .accessibilityHidden(true)
                    if active && meeting {
                        Button(action: onToggleMeetingPause) {
                            Image(systemName: paused ? "play.fill" : "pause.fill")
                                .font(.system(size: 10, weight: .semibold))
                                .frame(width: 20, height: 22)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel(paused ? "Resume meeting" : "Pause meeting")
                        .help(paused ? "Resume meeting" : "Pause meeting")
                        Button(action: onStopMeeting) {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 10, weight: .semibold))
                                .frame(width: 20, height: 22)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("Stop meeting recording")
                        .help("Stop and save meeting")
                    } else if active {
                        if recording && handsFree {
                            Button(action: onStopRecording) {
                                Image(systemName: "stop.fill").font(.system(size: 10))
                                    .frame(width: 20, height: 22)
                            }.accessibilityLabel(meetingStatus == nil ? "Finish instruction recording" : "Finish dictation")
                        }
                        Button(action: onCancel) {
                            Image(systemName: "xmark").font(.system(size: 9, weight: .semibold))
                                .frame(width: 22, height: 22)
                                .background {
                                    Circle().fill(LinearGradient(colors: [.white.opacity(0.16), .white.opacity(0.06)],
                                                                 startPoint: .top, endPoint: .bottom))
                                }
                                .overlay { Circle().strokeBorder(.white.opacity(0.12), lineWidth: 0.5) }
                                .contentShape(Circle())
                        }
                        .accessibilityLabel((outcome != nil || isStatus) ? "Dismiss result" : (meeting ? "Discard meeting" : (meetingStatus == nil ? "Cancel activity" : "Cancel dictation")))
                        .help((outcome != nil || isStatus) ? "Dismiss result" : (meeting ? "Discard meeting…" : (meetingStatus == nil ? "Cancel · Esc" : "Cancel dictation")))
                    }
                }
                .padding(.horizontal, 6)
                .frame(width: geometry.rightWingWidth)
            }
        }
        .onHover(perform: onHover)
        .buttonStyle(.plain)
        .foregroundStyle(outcome == .needsInput || outcome == .success ? .black : .white)
        .frame(width: geometry.frame().width, height: geometry.frame().height)
        .background(outcome.map { Color(nsColor: $0.color) } ?? .black)
        .overlay {
            silhouette.strokeBorder(Self.edgeLight(accent: accent, intensity: edgeIntensity), lineWidth: 0.75)
                .allowsHitTesting(false)
        }
        // Clip after lighting so neither the waveform glow nor the edge spills
        // below the menu bar. The AppKit panel itself has no shadow.
        .overlay {
            NotchCompletionAnimation(completionID: completionID, reduceMotion: reduceMotion, accent: accent)
                .allowsHitTesting(false)
        }
        .clipShape(silhouette)
        .task(id: activationID) {
            edgeIntensity = reduceMotion ? 0.25 : 0.7
            guard !reduceMotion else { return }
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            withAnimation(.easeOut(duration: 1.2)) { edgeIntensity = Self.settledEdgeIntensity }
        }
        .preferredColorScheme(.dark)
        .ignoresSafeArea()
    }

    /// The pill's finish check: a white disc with the check cut out of it.
    /// Each caller gives it a target.
    private var finishMark: some View {
        Image(systemName: "checkmark")
            .font(.system(size: 7, weight: .heavy))
            .foregroundStyle(.black)
            .frame(width: 14, height: 14)
            .background(Circle().fill(.white))
    }

    /// The mark alone. Hands-free puts cancel on the left, as the pill does,
    /// which leaves the right wing room for the dots and the finish check.
    /// Cancel has its own target and Home's begins where it ends.
    private var plainLeftWing: some View {
        let targets = Self.plainTargets(in: geometry, showsCancel: plainControls.contains(.cancel))
        return ZStack(alignment: .leading) {
            Button(action: onOpenHome) {
                Image(nsImage: icon).resizable().scaledToFit().frame(width: 16, height: 16)
                    // The mark stays at the wing's centre while Home's target gives way to cancel.
                    .offset(x: geometry.leftWingWidth / 2 - targets.home.midX)
                    .frame(width: targets.home.width, height: targets.home.height)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("\(title). Open muesli home")
            .help("Open muesli home")
            .padding(.leading, targets.home.minX)
            Button(action: onCancel) {
                Image(systemName: "xmark").font(.system(size: 9, weight: .semibold))
                    .frame(width: 22, height: 22)
                    .background {
                        Circle().fill(LinearGradient(colors: [.white.opacity(0.16), .white.opacity(0.06)],
                                                     startPoint: .top, endPoint: .bottom))
                    }
                    .overlay { Circle().strokeBorder(.white.opacity(0.12), lineWidth: 0.5) }
                    .frame(width: targets.cancel.width, height: targets.cancel.height)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Cancel dictation")
            .help("Cancel · Esc")
            .padding(.leading, targets.cancel.minX)
            .modifier(NotchControlFade(visible: plainControls.contains(.cancel)))
        }
        .frame(width: geometry.leftWingWidth, alignment: .leading)
    }

    /// Voice dots, then the finish check hands-free in its own target. The
    /// dots glide aside for the check instead of jumping.
    private var plainRightWing: some View {
        let showsFinish = plainControls.contains(.finish)
        let finish = Self.plainTargets(in: geometry, showsCancel: false).finish
        let dotsPadding: CGFloat = 6
        return ZStack(alignment: .leading) {
            Group {
                if showsWaveform {
                    // The dots end where finish's target begins.
                    NotchWaveform(power: power, scrolling: false, reduceMotion: reduceMotion, accent: accent,
                                  activity: recording ? nil : waveformActivity, voiceDots: true,
                                  trailingInset: showsFinish ? geometry.rightWingWidth - dotsPadding - finish.minX : 0,
                                  frozen: !active && frozenPlainDots)
                        .frame(height: min(20, geometry.cutout.height - 8))
                } else if active {
                    ProgressView().controlSize(.mini).tint(Color(nsColor: accent))
                } else {
                    Color.clear
                }
            }
            .frame(maxWidth: .infinity)
            .accessibilityHidden(true)
            .padding(.horizontal, dotsPadding)
            Button(action: onStopRecording) {
                finishMark
                    .frame(width: finish.width, height: finish.height)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Finish dictation")
            .help("Finish dictation")
            .padding(.leading, finish.minX)
            .modifier(NotchControlFade(visible: showsFinish))
        }
        .frame(width: geometry.rightWingWidth)
    }
}

/// Controls fade over the pill's 0.12 s instead of popping in or out.
private struct NotchControlFade: ViewModifier {
    let visible: Bool

    func body(content: Content) -> some View {
        content
            .opacity(visible ? 1 : 0)
            .allowsHitTesting(visible)
            .accessibilityHidden(!visible)
            .animation(.easeOut(duration: FloatingIndicatorController.controlFadeDuration), value: visible)
    }
}

/// Keep per-frame work out of SwiftUI layout, matching the floating pill's
/// common-mode timer + fixed CALayer bars. The representable owns its timer.
struct NotchWaveform: NSViewRepresentable {
    let power: () -> Float
    let scrolling: Bool
    let reduceMotion: Bool
    let accent: NSColor
    /// Nil draws live audio levels.
    var activity: IndicatorWaveformDynamics.SyntheticActivity? = nil
    /// Plain dictation's voice dots instead of accent bars.
    var voiceDots = false
    /// Trailing room the dots leave clear for a control.
    var trailingInset: CGFloat = 0
    /// Freeze the last drawn dot frame without continuing to sample power.
    var frozen = false

    func makeNSView(context: Context) -> NotchWaveformView { NotchWaveformView() }
    func updateNSView(_ view: NotchWaveformView, context: Context) {
        view.configure(power: power, scrolling: scrolling, reduceMotion: reduceMotion, accent: accent,
                       activity: activity, voiceDots: voiceDots, trailingInset: trailingInset, frozen: frozen)
    }
    static func dismantleNSView(_ view: NotchWaveformView, coordinator: ()) { view.stop() }
}

@MainActor
final class NotchWaveformView: NSView {
    private var bars: [CALayer] = []
    private var timer: Timer?
    private var power: () -> Float = { -160 }
    private var scrolling = false
    private var reduceMotion = false
    private var smoothed: CGFloat = 0
    private var samples = Array(repeating: CGFloat(0), count: 15)
    private var nextSample = 0
    private(set) var activity: IndicatorWaveformDynamics.SyntheticActivity?
    private var activityStartedAt = Date()
    private var syntheticLevels = Array(repeating: (amplitude: CGFloat(0), opacity: CGFloat(1)), count: 15)
    /// Plain dictation draws the pill's voice dots, fewer than the pill's 9
    /// because the wing is narrow, with the same size, gap, colours and threshold.
    static let voiceDotCount = 7
    private var voiceDots = false
    /// The pill's level scale, so both surfaces call the same sound speech.
    private var voiceLevel: CGFloat = 0
    private var voiceHistory = IndicatorWaveformDynamics.VoiceDotHistory(count: NotchWaveformView.voiceDotCount)
    private var trailingInset: CGFloat = 0
    private var shownInset: CGFloat?
    private(set) var isFrozen = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        // Keep both bars and their glow inside the space reserved beside controls.
        layer?.masksToBounds = true
        for _ in 0..<15 {
            let bar = CALayer()
            bar.cornerRadius = 1
            bar.shadowRadius = 3
            bar.shadowOffset = .zero
            layer?.addSublayer(bar)
            bars.append(bar)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(power: @escaping () -> Float, scrolling: Bool, reduceMotion: Bool, accent: NSColor,
                   activity: IndicatorWaveformDynamics.SyntheticActivity? = nil,
                   voiceDots: Bool = false, trailingInset: CGFloat = 0, frozen: Bool = false) {
        self.power = power
        self.isFrozen = frozen
        if frozen {
            stop()
            return
        }
        if self.voiceDots != voiceDots {
            self.voiceDots = voiceDots
            if voiceDots { resetToSilentDots() }
        }
        self.trailingInset = trailingInset
        if self.activity != activity {
            if self.activity == nil && !voiceDots {
                // Start synthetic motion from the bars currently drawn.
                for (index, bar) in bars.enumerated() {
                    syntheticLevels[index] = (max(0, (bar.frame.height - 3) / 11), CGFloat(bar.opacity))
                }
            }
            if activity == nil && voiceDots {
                voiceHistory.reset()
            }
            self.activity = activity
            activityStartedAt = Date()
        }
        if !voiceDots {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for bar in bars {
                bar.backgroundColor = accent.cgColor
                bar.shadowColor = accent.cgColor
            }
            CATransaction.commit()
        }
        let changed = self.scrolling != scrolling
        self.scrolling = scrolling
        if changed {
            samples = Array(repeating: smoothed, count: 15)
            nextSample = 0
        }
        if self.reduceMotion != reduceMotion { stop() }
        self.reduceMotion = reduceMotion
        startIfNeeded()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { stop() } else { startIfNeeded() }
    }

    override func layout() {
        super.layout()
        guard !isFrozen else { return }
        drawBars()
    }

    private func startIfNeeded() {
        guard window != nil, timer == nil, !isFrozen else { return }
        tick()
        let timer = Timer(timeInterval: reduceMotion ? 0.1 : 1.0 / 30.0,
                          target: self, selector: #selector(timerFired(_:)),
                          userInfo: nil, repeats: true)
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    @objc private func timerFired(_ timer: Timer) { tick() }

    func tick() {
        let decibels = power()
        if voiceDots {
            let raw = IndicatorWaveformDynamics.voiceAmplitude(decibels: decibels)
            voiceLevel = IndicatorWaveformDynamics.smooth(raw, previous: voiceLevel)
            if activity == nil && !reduceMotion {
                voiceHistory.record(raw)
            }
            drawBars()
            return
        }
        let level = NotchWaveformLevel.amplitude(decibels: decibels)
        smoothed = IndicatorWaveformDynamics.smooth(level, previous: smoothed)
        if level == 0 {
            for index in samples.indices { samples[index] *= 0.55 }
        }
        samples[nextSample] = smoothed
        nextSample = (nextSample + 1) % samples.count
        drawBars()
    }

    /// Dots start silent and ease into whatever the mode draws.
    private func resetToSilentDots() {
        let silent = IndicatorWaveformDynamics.voiceDot(amplitude: 0)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, bar) in bars.enumerated() {
            bar.backgroundColor = NSColor.white.cgColor
            bar.shadowOpacity = 0
            bar.opacity = Float(silent.opacity)
            bar.frame = IndicatorWaveformDynamics.dotFrame(
                index: index, count: Self.voiceDotCount, height: silent.height, bounds: bounds)
        }
        CATransaction.commit()
        voiceLevel = 0
        voiceHistory.reset()
        shownInset = nil
    }

    /// The pill's dots: blue while the microphone hears speech, a white breath
    /// while it opens, a white shimmer while the text is produced.
    private func drawVoiceDots() {
        // Reduce Motion (10 Hz here) draws every target directly: the shared
        // step stops easing and the dots' room for a control snaps.
        var inset = trailingInset
        if !reduceMotion, let shown = shownInset {
            let next = IndicatorWaveformDynamics.approach(shown, trailingInset)
            if abs(next - trailingInset) > 0.25 { inset = next }
        }
        shownInset = inset
        let count = min(Self.voiceDotCount, IndicatorWaveformDynamics.dotsThatFit(width: bounds.width - trailingInset))
        let area = CGRect(x: bounds.minX, y: bounds.minY, width: max(0, bounds.width - inset), height: bounds.height)
        let elapsed = CGFloat(Date().timeIntervalSince(activityStartedAt))
        let white = NSColor.white.cgColor
        let voice = IndicatorWaveformDynamics.voiceColor.cgColor
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, dot) in bars.enumerated() {
            dot.isHidden = index >= count
            guard index < count else { continue }
            let mode: IndicatorWaveformDynamics.VoiceDotMode
            let stepRate: CGFloat
            switch activity {
            case .waiting:
                mode = .waiting
                stepRate = IndicatorWaveformDynamics.approachRate
            case .processing:
                mode = .processing
                stepRate = IndicatorWaveformDynamics.approachRate
            case nil:
                if reduceMotion {
                    mode = .live(voiceLevel)
                    stepRate = IndicatorWaveformDynamics.approachRate
                } else {
                    mode = .liveSample(voiceHistory.level(at: index, visibleCount: count))
                    stepRate = IndicatorWaveformDynamics.scrollingApproachRate
                }
            }
            let step = IndicatorWaveformDynamics.voiceDotStep(
                mode: mode, index: index, count: count, elapsed: elapsed, reduceMotion: reduceMotion,
                current: (dot.frame.height, CGFloat(dot.opacity)), rate: stepRate)
            dot.backgroundColor = step.voiced ? voice : white
            dot.opacity = Float(step.opacity)
            dot.frame = IndicatorWaveformDynamics.dotFrame(index: index, count: count, height: step.height, bounds: area)
            dot.cornerRadius = dot.frame.width / 2
            dot.shadowOpacity = 0
        }
        CATransaction.commit()
    }

    private func drawBars() {
        if voiceDots {
            drawVoiceDots()
            return
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Synthetic bars always stand: they describe activity, not a level history.
        let isStanding = !scrolling || reduceMotion || activity != nil
        let count = isStanding ? 7 : bars.count
        let elapsed = CGFloat(Date().timeIntervalSince(activityStartedAt))
        for (index, bar) in bars.enumerated() {
            bar.isHidden = index >= count
            guard index < count else { continue }
            let amplitude: CGFloat
            if let activity {
                let level = IndicatorWaveformDynamics.syntheticBarStep(
                    activity, index: index, count: count, elapsed: elapsed, reduceMotion: reduceMotion,
                    current: syntheticLevels[index])
                syntheticLevels[index] = level
                amplitude = level.amplitude
                bar.opacity = Float(level.opacity)
            } else {
                amplitude = scrolling && !reduceMotion
                    ? samples[(nextSample + index) % samples.count]
                    : smoothed * IndicatorWaveformDynamics.standingWeight(index: index, count: count)
                bar.opacity = 1
            }
            if isStanding {
                bar.frame = IndicatorWaveformDynamics.standingBarFrame(
                    index: index, count: count, amplitude: amplitude, bounds: bounds)
            } else {
                let height = 0.75 + amplitude * max(0, min(14, bounds.height) - 0.75)
                let stride = bounds.width / CGFloat(count)
                let width = min(1.25, stride * 0.5)
                bar.frame = CGRect(x: CGFloat(index) * stride + (stride - width) / 2,
                                   y: (bounds.height - height) / 2, width: width, height: height)
            }
            bar.cornerRadius = min(bar.frame.width, bar.frame.height) / 2
            bar.shadowOpacity = Float(amplitude * 0.2)
            bar.shadowPath = CGPath(roundedRect: bar.bounds, cornerWidth: bar.cornerRadius,
                                   cornerHeight: bar.cornerRadius, transform: nil)
        }
        CATransaction.commit()
    }
}
