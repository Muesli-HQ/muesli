import AppKit
import CoreText
import SwiftUI
import QuartzCore
import Foundation
import MuesliCore

enum FloatingIndicatorPointerIntent {
    static let dragThreshold: CGFloat = 4

    static func isDrag(from start: NSPoint, to current: NSPoint) -> Bool {
        hypot(current.x - start.x, current.y - start.y) >= dragThreshold
    }
}

class InteractiveFloatingPanel: NSPanel {
    var leftMouseDownHandler: ((NSPoint) -> Bool)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown {
            if leftMouseDownHandler?(event.locationInWindow) == true {
                return
            }
        }
        super.sendEvent(event)
    }
}

private final class FloatingIndicatorButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class FloatingIndicatorButtonCell: NSButtonCell {
    var imageHorizontalOffset: CGFloat = 0

    override func imageRect(forBounds rect: NSRect) -> NSRect {
        super.imageRect(forBounds: rect).offsetBy(dx: imageHorizontalOffset, dy: 0)
    }
}

final class MeetingOverlapStatusView: NSView {
    var paused = false { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if paused {
            NSColor.white.withAlphaComponent(0.72).setFill()
            for offset: CGFloat in [-2, 2] {
                NSBezierPath(roundedRect: NSRect(x: bounds.midX + offset - 1, y: bounds.midY - 4, width: 2, height: 8), xRadius: 1, yRadius: 1).fill()
            }
        } else {
            NSColor.systemRed.setFill()
            NSBezierPath(ovalIn: NSRect(x: bounds.midX - 4, y: bounds.midY - 4, width: 8, height: 8)).fill()
        }
    }
}

final class MeetingOverlapTitleView: NSView {
    var attributedText = NSAttributedString() { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let context = NSGraphicsContext.current?.cgContext, attributedText.length > 0 else { return }
        let line = CTLineCreateWithAttributedString(attributedText)
        let glyphBounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        context.saveGState()
        context.textMatrix = .identity
        context.textPosition = CGPoint(x: max(0, -glyphBounds.minX), y: bounds.midY - glyphBounds.midY)
        CTLineDraw(line, context)
        context.restoreGState()
    }
}

@MainActor
final class HoverIndicatorView: NSView {
    weak var owner: FloatingIndicatorController?
    private var trackingAreaRef: NSTrackingArea?
    private var mouseDownScreenLocation: NSPoint?
    private var windowOriginAtMouseDown: NSPoint?
    private var didDrag = false

    /// In shortcut-pill mode the panel is a large fixed canvas, but only the
    /// visible grip (resting) or pill + capsule (hovered) should intercept
    /// input. Outside those rects clicks fall through to apps underneath.
    override func hitTest(_ point: NSPoint) -> NSView? {
        // AppKit supplies this point in the superview's coordinates. The
        // transcript expands the panel and offsets the pill within it.
        let localPoint = convert(point, from: superview)
        if let owner, !owner.pointerInteractiveRect(in: bounds).contains(localPoint) {
            return nil
        }
        guard let hit = super.hitTest(point) else { return nil }
        // Labels and glass are decoration; keep clicks and drags on the pill
        // responder. Explicit meeting and computer-use buttons own their actions.
        return hit is NSButton ? hit : self
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        // .inVisibleRect would discard a narrowed rect and track the full
        // bounds, so only include it when the interactive rect is the full
        // bounds (classic style); shortcut-pill tracks its explicit rect.
        let interactiveRect = owner?.pointerInteractiveRect(in: bounds) ?? bounds
        var options: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeAlways]
        if interactiveRect.equalTo(bounds) {
            options.insert(.inVisibleRect)
        }
        if owner?.usesIdleHoverTracking == true, let trackingAreaRef,
           trackingAreaRef.options.subtracting(.assumeInside) == options,
           options.contains(.inVisibleRect) || trackingAreaRef.rect == interactiveRect {
            // AppKit keeps .inVisibleRect synchronized during animated resizing.
            // Retain its entered/exited state instead of replacing it each frame.
            return
        }
        if let trackingAreaRef {
            removeTrackingArea(trackingAreaRef)
        }
        if owner?.shouldAssumePointerInsideTrackingArea == true {
            // Explicit shortcut regions do change shape. Preserve the known
            // inside state so their replacement still delivers the next exit.
            options.insert(.assumeInside)
        }
        let tracking = NSTrackingArea(
            rect: interactiveRect,
            options: options,
            owner: self,
            userInfo: nil
        )
        addTrackingArea(tracking)
        trackingAreaRef = tracking
    }

    override func mouseEntered(with event: NSEvent) {
        owner?.setHovered(true)
    }

    override func mouseExited(with event: NSEvent) {
        owner?.scheduleHoverExit()
    }

    override func mouseDown(with event: NSEvent) {
        didDrag = false
        mouseDownScreenLocation = owner?.pointerLocation() ?? NSEvent.mouseLocation
        let downX = convert(event.locationInWindow, from: nil).x
        owner?.pointerInteractionBegan(atX: downX)
        windowOriginAtMouseDown = window?.frame.origin
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window,
              let mouseDownScreenLocation,
              var windowOriginAtMouseDown else { return }
        let currentScreenLocation = owner?.pointerLocation() ?? NSEvent.mouseLocation
        let deltaX = currentScreenLocation.x - mouseDownScreenLocation.x
        let deltaY = currentScreenLocation.y - mouseDownScreenLocation.y
        guard didDrag || FloatingIndicatorPointerIntent.isDrag(
            from: mouseDownScreenLocation,
            to: currentScreenLocation
        ) else { return }
        if !didDrag {
            if owner?.pointerDragBegan() == true {
                // Rebase only the transcript-collapse adjustment, not an idle
                // hover animation that moved the panel after mouse-down.
                windowOriginAtMouseDown = window.frame.origin
                self.windowOriginAtMouseDown = windowOriginAtMouseDown
            }
        }
        didDrag = true
        window.setFrameOrigin(
            NSPoint(
                x: windowOriginAtMouseDown.x + deltaX,
                y: windowOriginAtMouseDown.y + deltaY
            )
        )
    }

    override func mouseUp(with event: NSEvent) {
        if didDrag {
            owner?.savePosition()
        } else if event.modifierFlags.contains(.option) {
            owner?.handleOptionClick()
        } else {
            let clickX = convert(event.locationInWindow, from: nil).x
            owner?.handleClick(atX: clickX)
        }
        owner?.pointerInteractionEnded()
        mouseDownScreenLocation = nil
        windowOriginAtMouseDown = nil
        didDrag = false
    }

    override func rightMouseUp(with event: NSEvent) {
        owner?.handleOptionClick()
    }
}

// A self-contained rounded "shortcut pill" shown beside the idle indicator on
// hover when `IndicatorHoverStyle.shortcutPill` is configured. Drawn as one
// rounded rectangle so the label never inherits the mic surface's shape.
private final class IdleShortcutPillView: NSView {
    var title = "" {
        didSet { needsDisplay = true }
    }

    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let pillRect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let pillPath = NSBezierPath(roundedRect: pillRect, xRadius: 14, yRadius: 14)
        NSColor.black.withAlphaComponent(0.97).setFill()
        pillPath.fill()
        NSColor.white.withAlphaComponent(0.16).setStroke()
        pillPath.lineWidth = 1
        pillPath.stroke()

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let attributes: [NSAttributedString.Key: Any] = [
            .font: AppFonts.font(size: 15, weight: .regular),
            .foregroundColor: NSColor.white.withAlphaComponent(0.88),
            .paragraphStyle: paragraph
        ]
        let attributedTitle = NSAttributedString(string: title, attributes: attributes)
        let textSize = attributedTitle.size()
        attributedTitle.draw(at: NSPoint(
            x: floor((bounds.width - textSize.width) / 2),
            y: floor((bounds.height - textSize.height) / 2)
        ))
    }
}

enum BufferedDictationInsertionStopReason: Equatable {
    case cursorOwnershipLost
    case transcriptionFailed

    var title: String {
        switch self {
        case .cursorOwnershipLost: "Cursor updates stopped · Still recording"
        case .transcriptionFailed: "Live transcription stopped · Still recording"
        }
    }

    var compactTitle: String {
        switch self {
        case .cursorOwnershipLost: "Cursor stopped"
        case .transcriptionFailed: "Live text stopped"
        }
    }

    var detail: String {
        switch self {
        case .cursorOwnershipLost:
            "Cursor updates stopped. Still recording; the final dictation will be saved in history."
        case .transcriptionFailed:
            "Live transcription stopped. Still recording; audio and the available transcript will be saved for recovery when you stop."
        }
    }
}

@MainActor
final class FloatingIndicatorController: NSObject {
    private let notchIndicator: NotchIndicatorController
    private let scheduleMeetingFeedbackDismissal: (TimeInterval, DispatchWorkItem) -> Void
    private var question: ComputerUseQuestionSession?
    private var questionReturnFrame: CGRect?
    private var questionHostingView: NSHostingView<ComputerUseQuestionView>?
    private var panel: NSPanel?
    private var containerView: NSView?
    private var contentView: HoverIndicatorView?
    private var iconLabel: NSTextField?
    private var textLabel: NSTextField?
    private var meetingOverlapStatusView: MeetingOverlapStatusView?
    private var meetingOverlapTitleView: MeetingOverlapTitleView?
    private(set) var meetingFeedbackMessage: String?
    private var meetingFeedbackGeneration = 0
    private(set) var activityRevision = 0
    private var recordingUsesFloatingFallback = false
    private var geometryRevision: UInt64 = 0
    #if DEBUG
    var testingHoverGeometryReconciled: (() -> Void)?
    #endif
    var presentsWindows = true
    private(set) var state: DictationState = .idle
    private var dictationPresentation: DictationState = .idle
    private var meetingPowerProvider: (() -> Float)?
    private var hasDictationOverlap: Bool { isMeetingRecording && dictationPresentation != .idle }
    var overlapMeetingStatus: String? {
        (hasDictationOverlap || meetingFeedbackMessage != nil) ? (isMeetingRecordingPaused ? "Meeting paused" : "Meeting recording") : nil
    }
    private(set) var insertionStopReason: BufferedDictationInsertionStopReason?
    var cursorInsertionStopped: Bool { insertionStopReason != nil }
    var insertionStoppedDetail: String { (insertionStopReason ?? .cursorOwnershipLost).detail }
    private var isHovered = false
    private var lastLoadedConfig: AppConfig? {
        didSet {
            if oldValue?.indicatorAnchor != lastLoadedConfig?.indicatorAnchor { recordingUsesFloatingFallback = false }
        }
    }
    private let loadFeedbackConfiguration: () -> AppConfig
    private var preservesCollapsedLeftEdge = false
    private var hoverExitWorkItem: DispatchWorkItem?
    private let configStore: ConfigStore
    fileprivate let pointerLocation: () -> NSPoint
    private let makeFeedbackCapturePanel: @MainActor () -> NSPanel
    private let makePanel: @MainActor (NSRect) -> InteractiveFloatingPanel
    private var isMeetingRecording = false
    private var isMeetingRecordingPaused = false
    private var isMeetingTranscriptManuallyDismissed = false
    private lazy var meetingTranscriptPanel = FloatingMeetingTranscriptPanelController(
        onHoverChanged: { [weak self] hovered in
            self?.setMeetingTranscriptPanelHovered(hovered)
        },
        onOpenNotes: { [weak self] in
            self?.openMeetingNotesFromTranscript()
        },
        onDismiss: { [weak self] in
            self?.dismissMeetingTranscript()
        },
        onTogglePause: { [weak self] in
            self?.onToggleMeetingPause?()
        }
    )
    private var glassView: NSVisualEffectView?
    private var tintLayer: CALayer?
    private var idleShortcutPillView: IdleShortcutPillView?
    private var idleIconBackgroundLayer: CALayer?
    private var micIconView: NSImageView?
    private var wandIconView: NSImageView?
    private var quillIconView: NSImageView?
    private var barLayers: [CALayer] = []
    private var amplitudeTimer: Timer?
    private var smoothedAmplitude: CGFloat = 0
    private var voiceDotHistory = IndicatorWaveformDynamics.VoiceDotHistory(count: IndicatorWaveformDynamics.dotCount)
    private var shownVoiceDotOffsetX: CGFloat?
    private var waveformAnimationMode: WaveformAnimationMode = .level
    private(set) var recordingWaveformMode: WaveformAnimationMode = .level
    private var waveformAnimationStartedAt = Date()
    fileprivate var isDragging = false
    var powerProvider: (() -> Float)?
    var onStopMeeting: (() -> Void)?
    var onDiscardMeeting: (() -> Void)?
    var onToggleMeetingPause: (() -> Void)?
    var onOpenMeetingNotes: (() -> Void)?
    var onOpenHome: (() -> Void)?
    var onCancelDictation: (() -> Void)?
    var onPositionSaved: ((CGPoint) -> Void)?
    var isToggleDictation = false
    private var stopLayer: CALayer?
    private var meetingDiscardButton: NSButton?
    private var meetingStopButton: NSButton?
    private var computerUseStopButton: NSButton?
    nonisolated static let defaultTranscribingTitle = "Transcribing"
    private var transcribingTitle = defaultTranscribingTitle
    /// Quill, Computer Use and meeting work explain a slow microphone startup
    /// after this delay. Plain dictation keeps its waiting dots however long it takes.
    static let microphoneStartupLabelDelay: TimeInterval = 0.6
    static let appearFadeDuration: TimeInterval = 0.09
    static let exitFadeDuration: TimeInterval = 0.16
    /// The finished pill shrinks to this scale as it fades, unless Reduce Motion is on.
    static let exitScale: CGFloat = 0.94
    static let controlFadeDuration: TimeInterval = 0.12
    /// A hands-free pill eases between the hold and hands-free widths as its
    /// controls arrive (recording starts) or retire (recording stops).
    nonisolated static let handsFreeResizeDuration: TimeInterval = 0.14
    /// Optical horizontal offset for hands-free voice dots: shifts one dot width
    /// left so the bars read centred between the thin cancel glyph and filled finish disc.
    nonisolated static let handsFreeDotHorizontalOffset: CGFloat = -2.5
    /// Ordinary dictation keeps the recording pill while its text is produced,
    /// however long that takes.
    private(set) var compactTranscribing = false
    /// Preserves whether the most recent recording was hands-free, since
    /// `handleToggleStop()` clears `isToggleDictation` before `.transcribing`.
    private var lastRecordingWasHandsFree = false
    private var compactTranscribingHandsFree = false
    private(set) var showsMicrophoneStartupLabel = false
    private var microphoneStartupLabelWork: DispatchWorkItem?
    /// When the preparing pill appeared; the Connecting delay counts from here.
    private var preparingShownAt: Date?
    private var barLevels: [(amplitude: CGFloat, opacity: CGFloat)] = []
    /// Plain dictation draws voice dots; other work keeps the five bars.
    private var drawsVoiceDots = false
    /// Cached palette & opacities readable on the solid accent surface,
    /// refreshed from `RecordingIndicatorColors` with each layout.
    private var markPalette = IndicatorWaveformDynamics.palette(
        surface: .muesliHex(IndicatorWaveformDynamics.darkForegroundRGB))
    private var cancelMarkOpacity: CGFloat = 0.45
    private var silentDotOpacity: CGFloat = IndicatorWaveformDynamics.defaultSilentDotOpacity
    private var idleHotkeyCueOpacity: CGFloat = 0.78
    private var idleHoverPromptOpacity: CGFloat = 0.75
    private var messageTextOpacity: CGFloat = 0.92
    private enum PointerClickTarget: Equatable {
        case none, cancelPreparing, cancelComputerUse, cancelDictation, stopToggleDictation
    }
    private var mouseDownClickTarget: PointerClickTarget?
    private var mouseDownAllowsOptionClick = false
    /// Whether the panel last laid out a plain dictation activity, whose exit
    /// also shrinks. Read after `setState(.idle)` has reset the activity.
    private var pillShowsPlainDictation = false
    private var instructionTranscriptText: String?
    private var instructionTranscriptShowsProgress = false
    private var loadingSpinner: NSProgressIndicator?
    private(set) var isShowingLoading = false
    private var deferredLoadingMessage: String?
    private var isComputerUseCursorMode = false
    private var computerUseCursorReturnFrame: NSRect?
    private var computerUseCursorPoint = CGPoint.zero

    enum WaveformAnimationMode {
        case level
        case waiting
        case processing
    }

    init(configStore: ConfigStore, pointerLocation: @escaping () -> NSPoint = { NSEvent.mouseLocation },
         notchIndicator injectedNotch: NotchIndicatorController? = nil,
         loadFeedbackConfiguration: (() -> AppConfig)? = nil,
         makePanel: @escaping @MainActor (NSRect) -> InteractiveFloatingPanel = {
             InteractiveFloatingPanel(contentRect: $0, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
         },
         makeFeedbackCapturePanel: @escaping @MainActor () -> NSPanel = {
             InteractiveFloatingPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
         },
         scheduleMeetingFeedbackDismissal: @escaping (TimeInterval, DispatchWorkItem) -> Void = { duration, item in
             DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: item)
         }) {
        self.notchIndicator = injectedNotch ?? NotchIndicatorController()
        self.scheduleMeetingFeedbackDismissal = scheduleMeetingFeedbackDismissal
        self.configStore = configStore
        self.loadFeedbackConfiguration = loadFeedbackConfiguration ?? { configStore.loadForReading() }
        self.pointerLocation = pointerLocation
        self.makeFeedbackCapturePanel = makeFeedbackCapturePanel
        self.makePanel = makePanel
        super.init()
        notchIndicator.onOpenMeetingNotes = { [weak self] in self?.onOpenMeetingNotes?() }
        notchIndicator.onOpenHome = { [weak self] in self?.onOpenHome?() }
        notchIndicator.onCancel = { [weak self] in self?.cancelNotchActivity() }
        notchIndicator.onToggleMeetingPause = { [weak self] in self?.toggleNotchMeetingPause() }
        notchIndicator.onStopMeeting = { [weak self] in self?.stopNotchMeeting() }
        notchIndicator.onStopRecording = { [weak self] in
            guard let self, self.state == .recording, self.isToggleDictation || self.hasDictationOverlap else { return }
            self.onStopToggleDictation?()
        }
        notchIndicator.onStatusEnded = { [weak self] ended in
            guard let self else { return }
            switch ended {
            case .copied: self.copiedCardContent = nil
            case .hint: self.holdHintKeyLabel = nil
            default: break
            }
        }
        notchIndicator.onRecordingPanelUnavailable = { [weak self] in
            guard let self, self.state == .recording, let config = self.lastLoadedConfig else { return }
            self.recordingUsesFloatingFallback = true
            self.setState(.recording, config: config)
        }
        notchIndicator.powerProvider = { [weak self] in self?.powerProvider?() ?? -160 }
        NotificationCenter.default.addObserver(self, selector: #selector(displayConfigurationChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(activeSpaceChanged),
            name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
    }

    @objc func activeSpaceChanged() {
        guard state == .recording, let config = lastLoadedConfig,
              config.indicatorAnchor == .notch || instructionMode == .quill else { return }
        notchIndicator.cancelRecordingPanelCheck()
        recordingUsesFloatingFallback = false
        setState(state, config: config)
    }

    @objc private func displayConfigurationChanged() {
        guard let config = lastLoadedConfig, config.indicatorAnchor == .notch || (state == .recording && instructionMode == .quill) || notchIndicator.quillAnswer != nil else { return }
        // Status messages and terminal results belong to presentation, not the idle recorder.
        // Moving it must not replay idle or restart its dismissal deadline.
        if refreshNotchFeedbackPlacement() { return }
        guard !isShowingLoading, !isComputerUseCursorMode else { return }
        notchIndicator.cancelRecordingPanelCheck()
        recordingUsesFloatingFallback = false
        setState(state, config: config)
    }

    /// Transfer ordinary statuses to the pill when the target display loses its notch.
    @discardableResult
    func refreshNotchFeedbackPlacement() -> Bool {
        if notchIndicator.refreshOutcomePlacement(on: NSScreen.main) { return true }
        guard let kind = notchIndicator.status, let message = notchIndicator.statusMessage else { return false }
        let duration = notchIndicator.statusDismissAt.map { max(0, $0.timeIntervalSinceNow) }
        // Capture payloads before hide() fires onStatusEnded and clears them.
        let preservedCopied = copiedCardContent
        let preservedHintKey = holdHintKeyLabel
        notchIndicator.hide()
        switch kind {
        case .loading:
            isShowingLoading = false
            showLoading(message)
        case .cursor: showComputerUseCursor(at: computerUseCursorPoint, label: message)
        case .warning: showWarning(message, duration: duration ?? 0)
        case .success: showSuccess(message, duration: duration ?? 0)
        case .copied:
            if let remaining = duration, remaining <= 0 {
                if state == .idle { setState(.idle, config: feedbackConfiguration()) }
            } else {
                let content = preservedCopied ?? (text: message, recent: [])
                presentFloatingCopiedCard(text: content.text, recent: content.recent,
                                          duration: duration ?? IndicatorCardPanel.copiedDuration)
            }
        case .hint:
            if let remaining = duration, remaining <= 0 {
                if state == .idle { setState(.idle, config: feedbackConfiguration()) }
            } else {
                showHoldHint(keyLabel: preservedHintKey ?? feedbackConfiguration().dictationHotkey.displayLabel,
                             duration: duration ?? IndicatorCardPanel.holdHintDuration)
            }
        case .nothingHeard:
            // Too brief to move: the message ends and the dictation leaves as usual.
            if nothingHeardWork != nil {
                endNothingHeard(releasingPill: false)
                if state == .idle { setState(.idle, config: feedbackConfiguration()) }
            }
        }
        return true
    }

    var hasQuillAnswer: Bool { notchIndicator.quillAnswer != nil }

    func updateQuillQuestion(_ question: String) {
        notchIndicator.updateQuillQuestion(question)
    }

    func beginQuillTurn() {
        if notchIndicator.quillAnswer != nil { notchIndicator.hide() }
    }

    func showQuillAnswer(_ answer: String, question: String? = nil, config: AppConfig, onDismiss: @escaping () -> Void,
                         onFollowUp: @escaping () -> Void) {
        guard state == .idle || (state == .transcribing && instructionMode == .quill),
              let screen = NSScreen.main else { return }
        lastLoadedConfig = config
        if notchIndicator.showQuillAnswer(answer, question: question, on: screen, onDismiss: onDismiss, onFollowUp: onFollowUp) {
            // Commit the answer before the controller sends its idle update.
            // That update must retain this surface instead of hiding/recreating it.
            state = .idle
            instructionMode = nil
            notchInstruction = nil
            notchToolResults = []
            instructionAppName = ""
            instructionAppBundleID = ""
            instructionAppIcon = nil
            transcribingTitle = "Transcribing"
            instructionTranscriptText = nil
            instructionTranscriptShowsProgress = false
            hideInstructionProgress()
            powerProvider = nil
            prepareForNotchPresentation()
        }
    }

    var onStopToggleDictation: (() -> Void)?

    var onCancelComputerUse: (() -> Void)?
    var onReviewComputerUse: (() -> Void)?

    @discardableResult
    func showInstructionOutcome(_ outcome: NotchOutcome, mode: InstructionMode,
                                instruction: String?, message: String, config: AppConfig) -> Bool {
        guard state == .idle, config.indicatorAnchor == .notch, let screen = NSScreen.main else { return false }
        notchIndicator.onReview = { [weak self] in self?.onReviewComputerUse?() }
        let icon = mode == .quill ? QuillIcon.image() :
            NSImage(systemSymbolName: "cursorarrow", accessibilityDescription: "Computer use") ?? NSImage()
        let shown = notchIndicator.showOutcome(on: screen, outcome: outcome, instruction: instruction,
                                               message: message, icon: icon)
        if shown { prepareForNotchPresentation() }
        return shown
    }

    private(set) var isComputerUseCancellationAvailable = false
    enum InstructionMode { case quill, computerUse }
    var instructionMode: InstructionMode?
    private(set) var notchInstruction: String?
    private(set) var notchToolResults: [NotchToolResult] = []

    func recordComputerUseToolResult(_ event: ComputerUseTraceEvent, config: AppConfig) {
        guard instructionMode == .computerUse, state == .transcribing,
              let result = NotchToolResult(event),
              !notchToolResults.contains(where: { $0.id == result.id }) else { return }
        notchToolResults = Array((notchToolResults + [result]).suffix(3))
        setState(state, config: config)
    }
    private var instructionAppName = ""
    private var instructionAppIcon: NSImage?
    private var instructionAppBundleID = ""

    func updateInstructionApp(name: String, bundleID: String) {
        guard instructionAppName != name || instructionAppBundleID != bundleID else { return }
        instructionAppName = name
        instructionAppBundleID = bundleID
        instructionAppIcon = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
            .map { NSWorkspace.shared.icon(forFile: $0.path) }
        if state == .transcribing, let config = lastLoadedConfig { setState(state, config: config) }
    }

    func setComputerUseCancellationAvailable(_ available: Bool) {
        isComputerUseCancellationAvailable = available
        if !available {
            computerUseStopButton?.removeFromSuperview()
            computerUseStopButton = nil
        }
    }

    @objc private func stopComputerUse() { onCancelComputerUse?() }

    private func layoutComputerUseStopButton(in size: NSSize) {
        guard isComputerUseCancellationAvailable, let contentView else { return }
        let button = computerUseStopButton ?? NSButton(title: "✕", target: self, action: #selector(stopComputerUse))
        button.isBordered = false
        button.contentTintColor = .white
        button.toolTip = "Stop computer use"
        button.setAccessibilityLabel("Stop computer use")
        button.frame = NSRect(x: 5, y: (size.height - 28) / 2, width: 28, height: 28)
        if button.superview == nil { contentView.addSubview(button) }
        computerUseStopButton = button
        iconLabel?.isHidden = true
        wandIconView?.isHidden = true
    }

    var expandedNotchFrame: CGRect? { notchIndicator.expandedPanelFrame }

    var currentFrame: NSRect? {
        notchIndicator.screenFrame ?? indicatorScreenFrame
    }

    func pointerDragBegan() -> Bool {
        let originBeforeCollapse = panel?.frame.origin
        hideMeetingTranscript()
        return panel?.frame.origin != originBeforeCollapse
    }

    func pointerInteractionBegan(atX x: CGFloat? = nil) {
        // Own this gesture exclusively; avoid WindowServer edge-tiling previews.
        // Restore normal screen-reconfiguration behavior after the gesture.
        panel?.isMovable = false
        isDragging = true
        hoverExitWorkItem?.cancel()
        mouseDownClickTarget = pointerClickTarget(atX: x)
        mouseDownAllowsOptionClick = !ignoresPointerActions
    }

    func pointerInteractionEnded() {
        panel?.isMovable = true
        isDragging = false
        mouseDownClickTarget = nil
        mouseDownAllowsOptionClick = false
        if let message = deferredLoadingMessage {
            deferredLoadingMessage = nil
            showLoading(message)
        }
        if usesIdleHoverTracking {
            contentView?.updateTrackingAreas()
            reconcileIdleHover()
        }
    }

    private func pointerClickTarget(atX x: CGFloat?) -> PointerClickTarget {
        guard !ignoresPointerActions else { return .none }
        if state == .preparing, microphoneStartupPending { return .cancelPreparing }
        guard !isMeetingRecording else { return .none }
        if isComputerUseCancellationAvailable {
            return (x ?? 0) < 34 ? .cancelComputerUse : .none
        }
        if state == .recording, let x {
            return x < 30 ? .cancelDictation : .stopToggleDictation
        }
        if state == .recording { return .stopToggleDictation }
        return .none
    }

    func handleClick(atX x: CGFloat? = nil) {
        let current = pointerClickTarget(atX: x)
        if let recorded = mouseDownClickTarget {
            guard recorded != .none, recorded == current else { return }
        }
        switch current {
        case .none: return
        case .cancelPreparing, .cancelDictation: onCancelDictation?()
        case .cancelComputerUse: onCancelComputerUse?()
        case .stopToggleDictation: onStopToggleDictation?()
        }
    }

    private var feedbackCapturePanel: NSPanel?
    private var feedbackCaptureIsPresented = false
    /// The Copied card. While it owns the pill's place, idle refreshes leave the pill hidden.
    private var copiedCardPanel: IndicatorCardPanel?
    private var copiedCardOwnsPill = false
    private var copiedCardContent: (text: String, recent: [(text: String, age: String)])?
    var isShowingCopiedCard: Bool { copiedCardPanel?.isPresented == true }
    #if DEBUG
    var hasCopiedCardContentForTesting: Bool { copiedCardContent != nil }
    #endif
    /// The hold-to-talk hint after a quick tap: a card beside the pill's place.
    private var holdHintPanel: IndicatorCardPanel?
    private var holdHintKeyLabel: String?
    var isShowingHoldHint: Bool { holdHintPanel?.isPresented == true || notchIndicator.status == .hint }
    /// "Didn't catch that". While it is pending, the finished dictation keeps its pill.
    private var nothingHeardWork: DispatchWorkItem?
    private var nothingHeardShake: (timer: Timer, base: NSPoint, offsets: [CGFloat], step: Int)?
    var isShowingNothingHeard: Bool { nothingHeardWork != nil }
    /// A floating notice (warning or success) owns the pill until its next refresh.
    private var isShowingFloatingNotice = false

    func dismissFeedbackCapturePreservingActivity() {
        feedbackCapturePanel?.orderOut(nil); feedbackCapturePanel?.contentView = nil
        notchIndicator.dismissFeedbackCapturePreservingActivity()
        feedbackCaptureIsPresented = false
    }

    /// Return to the idle indicator only if no other presentation owns it.
    func backgroundFeedbackCapture(config: AppConfig) {
        let shouldRestore = feedbackCaptureIsPresented && state == .idle && !isShowingLoading
            && !isComputerUseCursorMode && notchIndicator.status == nil
        dismissFeedbackCapturePreservingActivity()
        if shouldRestore { setState(.idle, config: config) }
    }

    func showFeedbackCapture(_ state: FeedbackCapturePillState?, config: AppConfig,
                             power: @escaping () -> Float, finish: @escaping () -> Void,
                             discard: @escaping () -> Void, open: @escaping () -> Void,
                             repairPermission: @escaping () -> Void, copy: (() -> Void)? = nil,
                             dismiss: @escaping () -> Void = {}) {
        guard let state else {
            feedbackCapturePanel?.orderOut(nil); feedbackCapturePanel?.contentView = nil
            if feedbackCaptureIsPresented {
                notchIndicator.hide(); feedbackCaptureIsPresented = false
                setState(self.state, config: config)
            }
            return
        }
        let preservesActivity: Bool
        if case .busy = state { preservesActivity = true } else { preservesActivity = false }
        if !preservesActivity { feedbackCaptureIsPresented = true }
        let view = FeedbackCapturePillView(state: state, power: power, finish: finish,
            discard: discard, open: open, repairPermission: repairPermission, copy: copy, dismiss: dismiss)
        if !preservesActivity, config.indicatorAnchor == .notch, let screen = NSScreen.main,
           notchIndicator.showFeedbackCapture(on: screen, view: view) {
            feedbackCapturePanel?.orderOut(nil)
            return
        }
        if !preservesActivity { notchIndicator.dismissFeedbackCapturePreservingActivity() }
        let screen = NSScreen.screens.first { NSMouseInRect(pointerLocation(), $0.frame, false) } ?? NSScreen.main
        guard let screen else { return }
        let capturePanel = feedbackCapturePanel ?? makeFeedbackCapturePanel()
        let hosting: NSHostingView<FeedbackCapturePillView>
        if let current = capturePanel.contentView as? NSHostingView<FeedbackCapturePillView> {
            hosting = current; hosting.rootView = view
        } else {
            hosting = NSHostingView(rootView: view)
            capturePanel.contentView = hosting
        }
        let size = hosting.fittingSize
        capturePanel.level = .statusBar; capturePanel.backgroundColor = .clear; capturePanel.isOpaque = false
        capturePanel.hasShadow = true; capturePanel.hidesOnDeactivate = false; capturePanel.isReleasedWhenClosed = false
        capturePanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        let anchor = panel?.frame
        let proposedFrame = NSRect(x: anchor.map { $0.midX - size.width / 2 } ?? (screen.visibleFrame.midX - size.width / 2),
            y: preservesActivity ? (anchor?.maxY ?? screen.visibleFrame.minY + 40) + 8 : (anchor?.minY ?? screen.visibleFrame.minY + 40),
            width: size.width, height: size.height)
        let visibleFrame = screen.visibleFrame
        let maximumOrigin = CGPoint(x: max(visibleFrame.minX, visibleFrame.maxX - proposedFrame.width),
            y: max(visibleFrame.minY, visibleFrame.maxY - proposedFrame.height))
        let frame = NSRect(x: min(max(proposedFrame.minX, visibleFrame.minX), maximumOrigin.x),
            y: min(max(proposedFrame.minY, visibleFrame.minY), maximumOrigin.y),
            width: proposedFrame.width, height: proposedFrame.height)
        capturePanel.setFrame(frame, display: true)
        if !preservesActivity { panel?.orderOut(nil) }
        capturePanel.orderFrontRegardless(); feedbackCapturePanel = capturePanel
    }

    func showDictationCompletion() {
        guard state == .idle else { return }
        notchIndicator.showCompletion()
    }

    /// The dictation stayed on the clipboard. The pill becomes the Copied chip with
    /// a preview and recent dictations; the notch shows the same event as a status.
    func showCopiedCard(text: String, recent: [(text: String, age: String)]) {
        guard !feedbackCaptureIsPresented else { return }
        if showMeetingFeedback("Dictation copied", loading: false, duration: IndicatorCardPanel.copiedDuration) { return }
        guard state == .idle else { return }
        guard presentsWindows else { return }
        endNothingHeard(releasingPill: false)
        // Like a notice, the card takes ownership from idle loading.
        isShowingLoading = false
        deferredLoadingMessage = nil
        loadingSpinner?.stopAnimation(nil)
        loadingSpinner?.isHidden = true
        // The recent list is pill-only for now; the notch shows the preview.
        if showNotchStatus(.copied, message: CopiedCardModel.preview(text), duration: IndicatorCardPanel.copiedDuration) {
            dismissCopiedCard()
            copiedCardContent = (text: text, recent: recent)
            return
        }
        copiedCardContent = (text: text, recent: recent)
        presentFloatingCopiedCard(text: text, recent: recent)
    }

    private func presentFloatingCopiedCard(text: String, recent: [(text: String, age: String)],
                                           duration: TimeInterval = IndicatorCardPanel.copiedDuration) {
        guard presentsWindows else { return }
        let config = feedbackConfiguration()
        let pillFrame = panel?.isVisible == true ? indicatorScreenFrame : nil
        let anchor = pillFrame ?? frameForState(.recording, config: config)
        hoverExitWorkItem?.cancel()
        isHovered = false
        notchIndicator.hide()
        copiedCardContent = (text: text, recent: recent)
        panel?.orderOut(nil)
        let card = copiedCardPanel ?? IndicatorCardPanel()
        copiedCardPanel = card
        copiedCardOwnsPill = true
        card.model.surface = RecordingIndicatorColors.forHex(config.recordingColorHex).surface
        card.onDismiss = { [weak self] in self?.copiedCardDidDismiss() }
        card.showCopied(text: text, recent: recent, anchor: anchor, duration: duration)
    }

    private func copiedCardDidDismiss() {
        copiedCardOwnsPill = false
        copiedCardContent = nil
        guard state == .idle, presentsWindows else { return }
        setState(.idle, config: feedbackConfiguration())
    }

    /// Retire the card without restoring the idle pill; the caller presents next.
    private func dismissCopiedCard() {
        copiedCardOwnsPill = false
        copiedCardContent = nil
        guard let card = copiedCardPanel, card.isPresented else { return }
        card.onDismiss = nil
        card.dismiss()
    }

    // MARK: Quick tap and "Didn't catch that"

    nonisolated static let nothingHeardTitle = "Didn't catch that"
    nonisolated static let nothingHeardSize = NSSize(width: 128, height: 22)
    /// Helper-text size: the message is an explanation, not metadata.
    nonisolated static let nothingHeardFontSize: CGFloat = 12
    nonisolated static let nothingHeardDuration: TimeInterval = 1.5
    nonisolated static let nothingHeardShakeDuration: TimeInterval = 0.36

    /// The pill eases to its new width like the other plain-pill width changes,
    /// and snaps under Reduce Motion.
    nonisolated static func nothingHeardResizeDuration(reduceMotion: Bool) -> TimeInterval {
        reduceMotion ? 0 : handsFreeResizeDuration
    }

    /// The shared shake sampled at about 60 Hz, ending at rest; none under Reduce Motion.
    nonisolated static func nothingHeardShakeOffsets(reduceMotion: Bool) -> [CGFloat] {
        guard !reduceMotion else { return [] }
        let steps = 22
        return (0...steps).map {
            IndicatorWaveformDynamics.shakeOffset(
                elapsed: CGFloat(nothingHeardShakeDuration) * CGFloat($0) / CGFloat(steps), reduceMotion: false)
        }
    }

    /// The hint needs the indicator otherwise free: no activity, card, notice or answer.
    var canShowHoldHint: Bool {
        presentsWindows && state == .idle && dictationPresentation == .idle && !isMeetingRecording
            && instructionMode == nil && question == nil && !feedbackCaptureIsPresented
            && !isShowingLoading && !isShowingFloatingNotice && !isShowingCopiedCard
            && !isShowingHoldHint && !isShowingNothingHeard && !isComputerUseCursorMode
            && notchIndicator.status == nil && notchIndicator.quillAnswer == nil && notchIndicator.outcome == nil
    }

    /// A quick tap of the dictation key: how to hold it. The notch shows the same
    /// event as a status when it owns presentation; otherwise a card beside the pill.
    func showHoldHint(keyLabel: String, duration: TimeInterval = IndicatorCardPanel.holdHintDuration) {
        guard presentsWindows else { return }
        holdHintKeyLabel = keyLabel
        if showNotchStatus(.hint, message: IndicatorCardModel.holdHintTitle(keyLabel: keyLabel),
                           duration: duration) {
            holdHintPanel?.dismiss()
            return
        }
        let config = feedbackConfiguration()
        let pillFrame = panel?.isVisible == true ? indicatorScreenFrame : nil
        let anchor = pillFrame ?? frameForState(.recording, config: config)
        let card = holdHintPanel ?? IndicatorCardPanel()
        holdHintPanel = card
        card.model.surface = RecordingIndicatorColors.forHex(config.recordingColorHex).surface
        card.showHoldHint(keyLabel: keyLabel, anchor: anchor, duration: duration)
    }

    /// A new dictation retires the quick-tap hint and "Didn't catch that" at once.
    func retireDictationFeedback() {
        holdHintPanel?.dismiss()
        if notchIndicator.status?.isQuiet == true { notchIndicator.hide() }
        endNothingHeard(releasingPill: true)
    }

    /// A plain dictation that produced no words says so in its own pill, or in
    /// the notch while that shows the dictation. The words hold for 1.5 s, then
    /// the pill leaves as any finished dictation does. Call before the idle update.
    @discardableResult
    func showNothingHeard() -> Bool {
        guard presentsWindows, isPlainDictation, !feedbackCaptureIsPresented, question == nil,
              state == .preparing || state == .recording || state == .transcribing else { return false }
        endNothingHeard(releasingPill: false)
        if notchIndicator.isVisible {
            guard showNotchStatus(.nothingHeard, message: Self.nothingHeardTitle, preferNotch: true) else { return false }
        } else if panel?.isVisible == true {
            presentFloatingNothingHeard()
        } else {
            return false
        }
        let work = DispatchWorkItem { [weak self] in self?.finishNothingHeard() }
        nothingHeardWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.nothingHeardDuration, execute: work)
        return true
    }

    private func finishNothingHeard() {
        guard nothingHeardWork != nil else { return }
        nothingHeardWork = nil
        stopNothingHeardShake()
        guard state == .idle else { return }
        setState(.idle, config: feedbackConfiguration())
    }

    /// Stop the message early. `releasingPill` dissolves the pill for a new activity.
    private func endNothingHeard(releasingPill: Bool) {
        guard let work = nothingHeardWork else { return }
        work.cancel()
        nothingHeardWork = nil
        stopNothingHeardShake()
        if releasingPill, panel?.isVisible == true, !notchIndicator.isVisible { close(animated: true) }
    }

    private func presentFloatingNothingHeard() {
        guard let panel, let contentView, let iconLabel, let textLabel else { return }
        let config = feedbackConfiguration()
        let reduceMotion = Self.reducesMotion
        let size = Self.nothingHeardSize
        let duration = Self.nothingHeardResizeDuration(reduceMotion: reduceMotion)
        // The dots and any controls retire; the words take their place.
        stopWaveformAnimation()
        powerProvider = nil
        hideInstructionProgress()
        iconLabel.isHidden = true
        iconLabel.alphaValue = 0

        // The same solid surface the dictation used, and its readable mark colour.
        let colors = RecordingIndicatorColors.forHex(config.recordingColorHex)
        let surface = colors.surface
        let foreground = colors.foreground
        glassView?.isHidden = true
        tintLayer?.isHidden = false
        tintLayer?.backgroundColor = surface.cgColor
        contentView.layer?.borderWidth = 1
        contentView.layer?.borderColor = NSColor.colorWith(hex: 0xFFFFFF, alpha: 0.14).cgColor
        contentView.layer?.cornerRadius = size.height / 2
        applyTintLayerGeometry(size: size, radius: size.height / 2, duration: duration)

        Self.configureTextLabel(textLabel, forTranscript: false)
        textLabel.alignment = .center
        textLabel.font = AppFonts.font(size: Self.nothingHeardFontSize, weight: .regular)
        textLabel.textColor = foreground.withAlphaComponent(colors.messageTextOpacity)
        textLabel.stringValue = Self.nothingHeardTitle
        textLabel.toolTip = nil
        textLabel.setAccessibilityLabel(Self.nothingHeardTitle)
        textLabel.isHidden = false
        // The words stay centred on the pill while it widens around them.
        let labelSize = NSSize(width: size.width - 12, height: 17)
        let start = contentView.bounds.size
        textLabel.frame = NSRect(x: floor((start.width - labelSize.width) / 2),
                                 y: floor((start.height - labelSize.height) / 2), width: labelSize.width,
                                 height: labelSize.height)
        let labelFrame = NSRect(x: floor((size.width - labelSize.width) / 2),
                                y: floor((size.height - labelSize.height) / 2), width: labelSize.width,
                                height: labelSize.height)

        let current = panel.frame
        var target = NSRect(x: current.midX - size.width / 2, y: current.midY - size.height / 2,
                            width: size.width, height: size.height)
        if let visible = (NSScreen.screens.first { $0.frame.intersects(current) } ?? NSScreen.main)?.visibleFrame {
            target.origin.x = min(max(target.minX, visible.minX), visible.maxX - size.width)
        }
        let offsets = Self.nothingHeardShakeOffsets(reduceMotion: reduceMotion)
        textLabel.alphaValue = duration > 0 ? 0 : 1
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            context.allowsImplicitAnimation = duration > 0
            (duration > 0 ? panel.animator() : panel).setFrame(target, display: true)
            (duration > 0 ? contentView.animator() : contentView).frame = NSRect(origin: .zero, size: size)
            (duration > 0 ? textLabel.animator() : textLabel).frame = labelFrame
        } completionHandler: { [weak self, weak panel] in
            MainActor.assumeIsolated {
                guard let self, let panel, self.panel === panel, self.nothingHeardWork != nil else { return }
                self.startNothingHeardShake(offsets)
            }
        }
        if duration > 0 {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = Self.controlFadeDuration
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                textLabel.animator().alphaValue = 1
            }
        }
    }

    /// Shake the window, not its content, so the pill's edges are never clipped.
    private func startNothingHeardShake(_ offsets: [CGFloat]) {
        stopNothingHeardShake()
        guard offsets.count > 1, let panel else { return }
        let timer = Timer(timeInterval: Self.nothingHeardShakeDuration / Double(offsets.count - 1), target: self,
                          selector: #selector(nothingHeardShakeFired(_:)), userInfo: nil, repeats: true)
        RunLoop.main.add(timer, forMode: .common)
        nothingHeardShake = (timer: timer, base: panel.frame.origin, offsets: offsets, step: 0)
    }

    @objc private func nothingHeardShakeFired(_ timer: Timer) {
        guard var shake = nothingHeardShake, shake.timer === timer, let panel,
              shake.step < shake.offsets.count else {
            timer.invalidate()
            return
        }
        panel.setFrameOrigin(NSPoint(x: shake.base.x + shake.offsets[shake.step], y: shake.base.y))
        shake.step += 1
        nothingHeardShake = shake
        if shake.step == shake.offsets.count { stopNothingHeardShake() }
    }

    private func stopNothingHeardShake() {
        nothingHeardShake?.timer.invalidate()
        nothingHeardShake = nil
    }

    func cancelNotchActivity() {
        guard state != .idle else { return }
        if isMeetingRecording && !hasDictationOverlap {
            onDiscardMeeting?()
        } else {
            onCancelDictation?()
        }
    }

    func toggleNotchMeetingPause() {
        guard isMeetingRecording, !hasDictationOverlap, state == .recording else { return }
        onToggleMeetingPause?()
    }

    func stopNotchMeeting() {
        guard isMeetingRecording, !hasDictationOverlap, state == .recording else { return }
        onStopMeeting?()
    }

    func handleOptionClick() {
        if mouseDownClickTarget != nil && !mouseDownAllowsOptionClick { return }
        guard !ignoresPointerActions else { return }
        if hasDictationOverlap {
            onCancelDictation?()
        } else if isMeetingRecording, state == .recording {
            onDiscardMeeting?()
        } else if state == .recording {
            onCancelDictation?()
        }
    }

    func savePosition() {
        guard !notchIndicator.isVisible else { return }
        guard let frame = indicatorScreenFrame else { return }
        let center = Self.positionCenter(
            for: frame,
            preservesCollapsedLeftEdge: preservesCollapsedLeftEdge
        )
        onPositionSaved?(center)
    }

    func setToggleDictation(_ active: Bool, config: AppConfig) {
        isToggleDictation = active
        if active {
            lastRecordingWasHandsFree = true
            setState(.recording, config: config)
        } else {
            removeStopLayer()
            setState(.idle, config: config)
        }
    }

    func setMeetingRecording(_ recording: Bool, config: AppConfig) {
        if recording != isMeetingRecording {
            activityRevision += 1
            retireMeetingFeedback()
        }
        if recording && !isMeetingRecording { meetingPowerProvider = powerProvider }
        isMeetingRecording = recording
        recordingWaveformMode = .level
        if recording {
            deferredLoadingMessage = nil
            isShowingLoading = false
            loadingSpinner?.stopAnimation(nil)
            loadingSpinner?.isHidden = true
        }
        if !recording {
            isMeetingRecordingPaused = false
            hideMeetingTranscript(reset: true)
            notchIndicator.updateMeetingTranscript(transcript: "", partialYou: "", partialOthers: "")
        }
        setState(dictationPresentation, config: config)
        if !recording { meetingPowerProvider = nil }
    }

    func setRecordingWaveformWaiting(config: AppConfig) {
        recordingWaveformMode = .waiting
        guard state == .recording else { return }
        let targetSize = frameForState(.recording, config: config).size
        ensureWaveformAnimation(in: targetSize, mode: .waiting)
    }

    func setRecordingWaveformLevel(config: AppConfig) {
        recordingWaveformMode = .level
        guard state == .recording else {
            setState(.recording, config: config)
            return
        }
        let targetSize = frameForState(.recording, config: config).size
        ensureWaveformAnimation(in: targetSize, mode: .level)
    }

    var microphoneStartupPending = false

    func setPreparingWaveformWaiting(config: AppConfig) {
        if microphoneStartupPending {
            setState(.preparing, config: config)
            return
        }
        recordingWaveformMode = .waiting
        guard state == .preparing else {
            setState(.preparing, config: config)
            return
        }
        if let contentView {
            ensureWaveformAnimation(in: contentView.frame.size, mode: .waiting)
        }
    }

    func shouldRefreshMeetingPausePresentation(paused: Bool, hasPanel: Bool, config: AppConfig) -> Bool {
        state != .recording || !hasPanel || config.indicatorAnchor == .notch
            || (paused != isMeetingRecordingPaused && meetingFeedbackMessage != nil)
    }

    func setMeetingRecordingPaused(_ paused: Bool, config: AppConfig) {
        let refreshPresentation = shouldRefreshMeetingPausePresentation(
            paused: paused, hasPanel: panel != nil, config: config)
        if paused != isMeetingRecordingPaused {
            activityRevision += 1
            retireMeetingFeedback()
        }
        isMeetingRecordingPaused = paused
        meetingTranscriptPanel.setPaused(paused)
        guard isMeetingRecording else { return }
        if hasDictationOverlap { setState(dictationPresentation, config: config); return }
        // Preserve ordinary floating hover controls. A feedback refresh uses
        // setState's existing restoration of an expanded meeting transcript.
        guard refreshPresentation else { return }
        setState(.recording, config: config)
    }

    func updateMeetingTranscript(
        transcript: String,
        partialYou: String,
        partialOthers: String
    ) {
        notchIndicator.updateMeetingTranscript(transcript: transcript, partialYou: partialYou, partialOthers: partialOthers)
        meetingTranscriptPanel.update(
            transcript: transcript,
            partialYou: partialYou,
            partialOthers: partialOthers
        )
    }

    func refreshMeetingTranscriptPreference(config: AppConfig) {
        // Called for settings changes even when the idle floating indicator is hidden.
        lastLoadedConfig = config
        notchIndicator.meetingTranscriptEnabled = config.showMeetingTranscriptOnIndicatorHover
        guard config.showMeetingTranscriptOnIndicatorHover else {
            hideMeetingTranscript()
            return
        }
        if isMeetingRecording, !hasDictationOverlap,
           state == .recording,
           pointerIsInsidePanel(),
           panel != nil {
            showMeetingTranscript()
        }
    }

    private var indicatorScreenFrame: NSRect? {
        guard let panel, let contentView else { return nil }
        return panel.convertToScreen(contentView.frame)
    }

    private func showMeetingTranscript() {
        guard let panel,
              let containerView,
              let contentView,
              let indicatorFrame = indicatorScreenFrame else { return }
        panel.ignoresMouseEvents = false
        let screen = NSScreen.screens.first(where: { $0.frame.intersects(indicatorFrame) }) ?? NSScreen.main
        guard let visibleFrame = screen?.visibleFrame else { return }
        let transcriptFrame = FloatingMeetingTranscriptPlacement.frame(
            beside: indicatorFrame,
            visibleFrame: visibleFrame
        )
        let expandedFrame = indicatorFrame.union(transcriptFrame)
        panel.setFrame(expandedFrame, display: true)
        containerView.frame = NSRect(origin: .zero, size: expandedFrame.size)
        contentView.frame = localFrame(indicatorFrame, in: expandedFrame)
        meetingTranscriptPanel.show(
            in: containerView,
            frame: localFrame(transcriptFrame, in: expandedFrame)
        )
        panel.invalidateShadow()
    }

    private func hideMeetingTranscript(reset: Bool = false) {
        guard meetingTranscriptPanel.isVisible else {
            if reset { meetingTranscriptPanel.reset() }
            return
        }
        guard let panel,
              let containerView,
              let contentView,
              let indicatorFrame = indicatorScreenFrame else {
            if reset { meetingTranscriptPanel.reset() } else { meetingTranscriptPanel.hide() }
            return
        }
        if reset {
            meetingTranscriptPanel.reset()
        } else {
            meetingTranscriptPanel.hide()
        }
        panel.setFrame(indicatorFrame, display: true)
        containerView.frame = NSRect(origin: .zero, size: indicatorFrame.size)
        contentView.frame = NSRect(origin: .zero, size: indicatorFrame.size)
        containerView.needsDisplay = true
        panel.invalidateShadow()
    }

    private func localFrame(_ screenFrame: NSRect, in windowFrame: NSRect) -> NSRect {
        NSRect(
            x: screenFrame.minX - windowFrame.minX,
            y: screenFrame.minY - windowFrame.minY,
            width: screenFrame.width,
            height: screenFrame.height
        )
    }

    func setTranscribingTitle(_ title: String, config: AppConfig) {
        instructionTranscriptText = nil
        instructionTranscriptShowsProgress = false
        hideInstructionProgress()
        transcribingTitle = title
        guard state == .transcribing else { return }
        setState(.transcribing, config: config)
    }

    func showComputerUseQuestion(_ session: ComputerUseQuestionSession, config: AppConfig) {
        question = session
        setState(.transcribing, config: config)
    }

    func hideComputerUseQuestion() {
        guard question != nil || questionHostingView != nil else { return }
        question = nil
        restoreFloatingQuestionSurface()
        if let config = lastLoadedConfig { setState(state, config: config) }
    }

    private func restoreFloatingQuestionSurface() {
        guard questionHostingView != nil else { return }
        if panel?.isKeyWindow == true { panel?.resignKey() }
        panel?.contentView = containerView
        if let questionReturnFrame { panel?.setFrame(questionReturnFrame, display: true) }
        questionHostingView = nil
        questionReturnFrame = nil
    }

    private func renderFloatingQuestion(_ question: ComputerUseQuestionSession, config: AppConfig) {
        if panel == nil { createPanel(config: config) }
        guard let panel, let screen = NSScreen.main else { question.cancel(); return }
        stopWaveformAnimation()
        hoverExitWorkItem?.cancel()
        let view = ComputerUseQuestionView(session: question,
            accent: Color(nsColor: RecordingIndicatorPalette.accent(hex: config.recordingColorHex)))
        if let hosting = questionHostingView { hosting.rootView = view }
        else {
            questionReturnFrame = panel.frame
            questionHostingView = NSHostingView(rootView: view)
            panel.contentView = questionHostingView
        }
        panel.ignoresMouseEvents = false
        panel.setFrame(ComputerUseQuestionLayout.floatingFrame(anchor: questionReturnFrame ?? panel.frame,
            in: screen.visibleFrame), display: true)
        panel.orderFrontRegardless()
    }

    func showComputerUseTranscript(_ transcript: String, config: AppConfig) {
        notchToolResults = []
        instructionMode = .computerUse
        notchInstruction = Self.normalizedInstructionTranscript(transcript)
        showInstructionTranscript(
            transcript,
            fallbackTitle: "Starting CUA",
            showsProgress: false,
            config: config
        )
    }

    func showQuilInstruction(_ instruction: String, config: AppConfig) {
        notchToolResults = []
        instructionMode = .quill
        notchInstruction = Self.normalizedInstructionTranscript(instruction)
        showInstructionTranscript(
            instruction,
            fallbackTitle: "Working…",
            showsProgress: true,
            config: config
        )
    }

    private func showInstructionTranscript(
        _ transcript: String,
        fallbackTitle: String,
        showsProgress: Bool,
        config: AppConfig
    ) {
        let normalized = Self.normalizedInstructionTranscript(transcript)
        instructionTranscriptText = normalized.isEmpty ? nil : normalized
        instructionTranscriptShowsProgress = showsProgress && !normalized.isEmpty
        transcribingTitle = normalized.isEmpty ? fallbackTitle : normalized
        setState(.transcribing, config: config)
    }

    func setDictationState(_ state: DictationState, config: AppConfig) {
        if state != dictationPresentation {
            activityRevision += 1
            retireMeetingFeedback()
            recordingWaveformMode = .level
        }
        dictationPresentation = state
        setState(state, config: config)
    }

    /// Whether `.transcribing` keeps the recording pill. Only ordinary dictation
    /// qualifies; instructions, custom statuses, questions and meeting work keep
    /// their labeled presentations.
    nonisolated static func usesCompactTranscribing(previousState: DictationState, wasCompact: Bool,
                                                    title: String, isPlainDictation: Bool) -> Bool {
        guard isPlainDictation, title == defaultTranscribingTitle else { return false }
        return previousState == .recording || wasCompact
    }

    /// Frame duration from preparing to recording. A hands-free plain pill grows
    /// to make room for cancel and finish; a hold pill keeps its size, and
    /// other work keeps today's instant change.
    nonisolated static func preparingToRecordingResizeDuration(plainDictation: Bool, handsFree: Bool,
                                                               widthChanges: Bool) -> TimeInterval {
        plainDictation && handsFree && widthChanges ? handsFreeResizeDuration : 0
    }

    /// How long a hands-free pill takes to grow into or out of its controls:
    /// an ease, or a snap under Reduce Motion. The controls still fade.
    nonisolated static func handsFreeWidthDuration(reduceMotion: Bool) -> TimeInterval {
        reduceMotion ? 0 : handsFreeResizeDuration
    }

    /// Ordinary dictation, as opposed to Quill, Computer Use or meeting work
    /// (including dictation over a meeting). Only it uses the solid pill.
    private var isPlainDictation: Bool { instructionMode == nil && !isMeetingRecording }

    /// Held plain dictation shows only its dots; hands-free adds cancel and
    /// finish. Other recordings and insertion stops keep today's controls.
    private var recordingShowsControls: Bool {
        !isPlainDictation || isToggleDictation || cursorInsertionStopped
    }

    private var targetVoiceDotOffsetX: CGFloat {
        isPlainDictation && state == .recording && recordingShowsControls && !cursorInsertionStopped
            ? Self.handsFreeDotHorizontalOffset : 0
    }

    /// Plain dictation answers clicks only while it draws its controls, so a
    /// preparing or held pill has no invisible actions. Esc still cancels.
    private var ignoresPointerActions: Bool {
        isPlainDictation && (state == .preparing || (state == .recording && !recordingShowsControls))
    }

    /// The solid surface: plain dictation from press to dismissal, and the
    /// Classic idle pill. Everything else, insertion stops included, keeps
    /// today's glass and tint.
    private func usesSolidSurface(_ state: DictationState, config: AppConfig) -> Bool {
        switch state {
        case .idle: return config.indicatorHoverStyle != .shortcutPill
        case .preparing, .recording: return isPlainDictation && !cursorInsertionStopped
        case .transcribing: return compactTranscribing
        }
    }

    /// Bars that stand in for the live waveform on either surface.
    func syntheticWaveformActivity(for state: DictationState) -> IndicatorWaveformDynamics.SyntheticActivity? {
        switch state {
        case .preparing: return showsMicrophoneStartupLabel ? nil : .waiting
        case .transcribing: return compactTranscribing ? .processing : nil
        case .idle, .recording: return nil
        }
    }

    /// What remains of the Connecting delay at `now`, counted from the
    /// preparing pill's first appearance rather than from when the startup
    /// became pending. Zero once the deadline has passed.
    static func microphoneStartupLabelRemainingDelay(shownAt: Date, now: Date) -> TimeInterval {
        max(0, microphoneStartupLabelDelay - max(0, now.timeIntervalSince(shownAt)))
    }

    private func updateMicrophoneStartupLabel(for state: DictationState) {
        guard state == .preparing, microphoneStartupPending, !isPlainDictation else {
            microphoneStartupLabelWork?.cancel()
            microphoneStartupLabelWork = nil
            showsMicrophoneStartupLabel = false
            return
        }
        guard !showsMicrophoneStartupLabel, microphoneStartupLabelWork == nil else { return }
        // Preparation can show the waiting pill before the startup is pending:
        // wait only what remains of the delay, and none once it has passed.
        let remaining = Self.microphoneStartupLabelRemainingDelay(shownAt: preparingShownAt ?? Date(), now: Date())
        guard remaining > 0 else {
            showsMicrophoneStartupLabel = true
            return
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.microphoneStartupLabelWork = nil
            guard self.state == .preparing, self.microphoneStartupPending, !self.isPlainDictation,
                  let config = self.lastLoadedConfig else { return }
            self.showsMicrophoneStartupLabel = true
            self.setState(.preparing, config: config)
        }
        microphoneStartupLabelWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + remaining, execute: work)
    }

    /// Dissolve a panel the controller has already released. A `shrinking`
    /// view scales slightly toward its centre as it fades, unless Reduce Motion is on.
    private static func fadeOutAndClose(_ panel: NSPanel, shrinking content: NSView?) {
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        if !reducesMotion, let layer = content?.layer {
            // A view's layer scales about its anchor point; offset to the centre.
            let bounds = layer.bounds
            let dx = bounds.midX - bounds.minX - layer.anchorPoint.x * bounds.width
            let dy = bounds.midY - bounds.minY - layer.anchorPoint.y * bounds.height
            let shrink = CATransform3DTranslate(
                CATransform3DScale(CATransform3DMakeTranslation(dx, dy, 0), exitScale, exitScale, 1), -dx, -dy, 0)
            let animation = CABasicAnimation(keyPath: "transform")
            animation.fromValue = NSValue(caTransform3D: layer.transform)
            animation.toValue = NSValue(caTransform3D: shrink)
            animation.duration = exitFadeDuration
            animation.timingFunction = CAMediaTimingFunction(name: .easeIn)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.transform = shrink
            layer.add(animation, forKey: "exit")
            CATransaction.commit()
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = exitFadeDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
        } completionHandler: {
            panel.close()
        }
    }

    static func applyTransitionGeometry(
        restoresTranscript: Bool,
        geometry: (Bool, @escaping () -> Void) -> Void,
        restore: @escaping () -> Void,
        onCompletion: @escaping () -> Void = {}
    ) {
        geometry(!restoresTranscript, onCompletion)
        if restoresTranscript { restore() }
    }

    /// This is a recording notice, not a warning overlay: stop/cancel controls
    /// remain active, and ordinary recording refreshes cannot dismiss it.
    func setCursorInsertionStopped(_ stopped: Bool, config: AppConfig) {
        // A later focus notification must not replace the more important
        // inference failure with a promise of a complete transcript in history.
        if stopped, insertionStopReason == .transcriptionFailed { return }
        setInsertionStopReason(stopped ? .cursorOwnershipLost : nil, config: config)
    }

    func setLiveTranscriptionFailed(config: AppConfig) {
        setInsertionStopReason(.transcriptionFailed, config: config)
    }

    private func setInsertionStopReason(_ reason: BufferedDictationInsertionStopReason?, config: AppConfig) {
        guard insertionStopReason != reason else { return }
        insertionStopReason = reason
        if state == .recording { setState(.recording, config: config) }
    }

    func setState(_ requestedState: DictationState, config: AppConfig) {
        if feedbackCaptureIsPresented && requestedState == .idle { return }
        if requestedState != .idle || isMeetingRecording { retireDictationFeedback() }
        isShowingFloatingNotice = false
        // A new activity retires the Copied card at once. While the card is up,
        // the idle pill stays hidden beneath it instead of reappearing.
        if requestedState != .idle {
            dismissCopiedCard()
        } else if copiedCardOwnsPill, !isMeetingRecording {
            self.state = .idle
            lastLoadedConfig = config
            return
        } else if nothingHeardWork != nil {
            // The finished pill keeps "Didn't catch that" until it has been read.
            self.state = .idle
            compactTranscribing = false
            compactTranscribingHandsFree = false
            lastRecordingWasHandsFree = false
            insertionStopReason = nil
            updateMicrophoneStartupLabel(for: .idle)
            lastLoadedConfig = config
            return
        } else if config.indicatorAnchor == .notch,
                  notchIndicator.isVisible,
                  notchIndicator.status == .copied || notchIndicator.status == .hint,
                  !isMeetingRecording {
            self.state = .idle
            lastLoadedConfig = config
            return
        }
        if requestedState != .idle {
            feedbackCapturePanel?.orderOut(nil); feedbackCapturePanel?.contentView = nil; feedbackCaptureIsPresented = false
        }
        // The shared indicator also receives dictation completion/failure and
        // warmup updates. They must not retire a still-active meeting's controls.
        if requestedState == .idle, self.state == .idle, !isMeetingRecording, notchIndicator.quillAnswer != nil {
            _ = notchIndicator.refreshOutcomePlacement(on: NSScreen.main)
            return
        }
        let state: DictationState = isMeetingRecording
            ? (dictationPresentation == .idle ? .recording : dictationPresentation) : requestedState
        if state != .recording {
            recordingUsesFloatingFallback = false
        }
        if state != .recording || (isMeetingRecording && !hasDictationOverlap) { insertionStopReason = nil }
        guard presentsWindows else { self.state = state; return }
        geometryRevision &+= 1
        let geometryOwner = geometryRevision
        let restoresMeetingTranscript = isMeetingRecording && !hasDictationOverlap && state == .recording
            && meetingTranscriptPanel.isVisible && config.showMeetingTranscriptOnIndicatorHover
            && config.indicatorAnchor != .notch
        // Normalize the expanded panel before laying out its compact indicator;
        // otherwise its old child offset survives inside a newly smaller window.
        hideMeetingTranscript()
        lastLoadedConfig = config
        let previousState = self.state
        let previousHover = isHovered
        let previouslyPreservedCollapsedLeftEdge = preservesCollapsedLeftEdge
        if isComputerUseCursorMode {
            exitComputerUseCursorMode(restoreFrame: false)
        }
        self.state = state
        if state != .preparing {
            preparingShownAt = nil
        } else if previousState != .preparing || preparingShownAt == nil {
            preparingShownAt = Date()
        }
        if state != .idle {
            // Activity takes ownership of presentation from background loading.
            // Late progress/completion must not replace it or reset it to idle.
            deferredLoadingMessage = nil
            isShowingLoading = false
            loadingSpinner?.stopAnimation(nil)
            loadingSpinner?.isHidden = true
        }
        if state != .transcribing, let question {
            self.question = nil
            restoreFloatingQuestionSurface()
            question.cancel()
        }
        if state == .idle {
            notchToolResults = []
            instructionMode = nil
            notchInstruction = nil
            instructionAppName = ""
            instructionAppBundleID = ""
            instructionAppIcon = nil
        }
        if state != .idle {
            hideShortcutPillChrome()
        }
        if state != .transcribing {
            transcribingTitle = Self.defaultTranscribingTitle
            instructionTranscriptText = nil
            instructionTranscriptShowsProgress = false
            hideInstructionProgress()
        } else if !instructionTranscriptShowsProgress {
            hideInstructionProgress()
        }
        let wasCompactTranscribing = compactTranscribing
        compactTranscribing = state == .transcribing && Self.usesCompactTranscribing(
            previousState: previousState,
            wasCompact: wasCompactTranscribing,
            title: transcribingTitle,
            isPlainDictation: isPlainDictation && dictationPresentation == .transcribing
                && instructionTranscriptText == nil && question == nil && !isComputerUseCancellationAvailable
        )
        if state == .recording {
            lastRecordingWasHandsFree = isToggleDictation
            compactTranscribingHandsFree = false
        } else if compactTranscribing {
            compactTranscribingHandsFree = previousState == .recording
                ? (lastRecordingWasHandsFree || isToggleDictation)
                : (wasCompactTranscribing && compactTranscribingHandsFree)
        } else {
            compactTranscribingHandsFree = false
            if state == .idle { lastRecordingWasHandsFree = false }
        }
        updateMicrophoneStartupLabel(for: state)
        if state != .idle {
            hoverExitWorkItem?.cancel()
            isHovered = false
        }
        preservesCollapsedLeftEdge = state == .idle && isHovered
        if !config.showFloatingIndicator && config.indicatorAnchor != .notch && state == .idle {
            close(animated: true)
            return
        }
        // The same session owns both presentations; instruction text survives
        // status updates and expanding/collapsing until the session returns idle.
        if !recordingUsesFloatingFallback, config.indicatorAnchor == .notch || instructionMode == .quill,
           let screen = NSScreen.main {
            let title: String
            switch state {
            case .idle: title = "muesli"
            case .preparing: title = showsMicrophoneStartupLabel ? "Connecting" : (hasDictationOverlap ? "Preparing dictation" : "Preparing")
            case .recording: title = hasDictationOverlap ? "Dictating" : (isMeetingRecordingPaused ? "Paused" : (isMeetingRecording ? "Meeting" : "Listening"))
            case .transcribing: title = instructionMode == .quill ? "Quill" : (instructionMode == .computerUse ? "Computer use" : transcribingTitle)
            }
            notchIndicator.meetingTranscriptEnabled = config.showMeetingTranscriptOnIndicatorHover
            if notchIndicator.show(on: screen, title: meetingFeedbackMessage ?? title,
                detail: cursorInsertionStopped ? insertionStoppedDetail : (overlapMeetingStatus ?? (state == .idle ? "Dictation · \(config.dictationHotkey.label)" : title)),
                recording: state == .recording, paused: isMeetingRecordingPaused && !hasDictationOverlap,
                meeting: isMeetingRecording && !hasDictationOverlap,
                handsFree: isToggleDictation || isMeetingRecording,
                active: state != .idle,
                icon: instructionMode == .quill ? QuillIcon.image() :
                    (instructionMode == .computerUse ? NSImage(systemSymbolName: "cursorarrow", accessibilityDescription: "Computer use") ?? Self.idleIndicatorIcon(config: config) : Self.idleIndicatorIcon(config: config)),
                accent: RecordingIndicatorPalette.accent(hex: config.recordingColorHex),
                instruction: notchInstruction, instructionStatus: instructionMode == .quill && state == .recording
                    ? "Listening…" : (instructionTranscriptText == transcribingTitle ? "Working…" : transcribingTitle),
                appName: instructionMode == .quill ? "Quill" : instructionAppName,
                appIcon: instructionMode == .quill ? nil : instructionAppIcon, question: question,
                toolResults: notchToolResults, meetingStatus: overlapMeetingStatus, insertionStopReason: insertionStopReason,
                waveformActivity: syntheticWaveformActivity(for: state),
                // Same event, same state: the notch drops its words exactly while the pill is plain.
                plainDictation: state != .idle && usesSolidSurface(state, config: config)) {
                prepareForNotchPresentation()
                if state == .idle { powerProvider = nil }
                else if isMeetingRecording && !hasDictationOverlap { powerProvider = meetingPowerProvider }
                return
            }
        }
        notchIndicator.hide()
        if let question {
            renderFloatingQuestion(question, config: config)
            return
        }
        restoreFloatingQuestionSurface()
        if config.indicatorAnchor == .notch && state == .idle {
            // Notch's non-notched-display fallback is activity-only too.
            close(animated: true)
            return
        }
        if panel == nil {
            createPanel(config: config)
        }
        guard let panel, let contentView, let iconLabel, let textLabel else { return }
        pillShowsPlainDictation = state != .idle && isPlainDictation
        // Derived once per saved colour and cached; the timer reads `markPalette`.
        let colors = RecordingIndicatorColors.forHex(config.recordingColorHex)
        markPalette = (colors.foreground, colors.voice)
        cancelMarkOpacity = colors.cancelMarkOpacity
        silentDotOpacity = colors.silentDotOpacity
        idleHotkeyCueOpacity = colors.idleHotkeyCueOpacity
        idleHoverPromptOpacity = colors.idleHoverPromptOpacity
        messageTextOpacity = colors.messageTextOpacity

        // The bars persist from preparing through compact transcribing; only
        // their motion changes. Every other exit from those states retires them.
        let preservesWaveformAcrossTransition = (previousState == .preparing && state == .recording)
            || (previousState == .recording && compactTranscribing)
        if ((previousState == .recording || previousState == .preparing)
            && state != previousState
            && !preservesWaveformAcrossTransition)
            || (wasCompactTranscribing && !compactTranscribing) {
            stopWaveformAnimation()
            powerProvider = nil
        } else if previousState == .recording && compactTranscribing {
            powerProvider = nil
        }

        // Immediately snap glass elements off when leaving idle so the SF Symbol
        // mic doesn't linger/fade during the recording/transcribing transition.
        if state != .idle {
            micIconView?.isHidden = true
            glassView?.isHidden = true
            tintLayer?.isHidden = true

        }

        let style = styleForState(state, config: config)
        let customPositionCenter: CGPoint?
        if previousState == .idle,
           state != .idle,
           config.indicatorAnchor == .custom,
           let currentFrame = indicatorScreenFrame {
            customPositionCenter = Self.positionCenter(
                for: currentFrame,
                preservesCollapsedLeftEdge: previouslyPreservedCollapsedLeftEdge
            )
        } else {
            customPositionCenter = nil
        }
        let targetFrame = frameForState(
            state,
            config: config,
            customPositionCenter: customPositionCenter
        )

        // Establish geometry before showing a new/hidden panel. AppKit may defer
        // its window animation while the layer-backed content has already resized.
        // A hover expansion would then capture two different coordinate frames.
        // A newly shown activity dissolves in rather than popping on.
        let appearing = !panel.isVisible && state != .idle && !restoresMeetingTranscript
        if !panel.isVisible {
            panel.setFrame(targetFrame, display: false)
            contentView.frame = NSRect(origin: .zero, size: targetFrame.size)
        }
        if appearing { panel.alphaValue = 0 }

        // Plain dictation keeps a single 76x22 pill from preparing through
        // compact processing in both hold and hands-free modes; controls fade
        // in and out at the capsule ends without changing width.
        let widthChange = targetFrame.width - contentView.bounds.width
        let revealsHandsFreeControls = previousState == .preparing && state == .recording
            && isPlainDictation && isToggleDictation
        let growsHandsFree = revealsHandsFreeControls
            && Self.preparingToRecordingResizeDuration(
                plainDictation: isPlainDictation, handsFree: isToggleDictation, widthChanges: widthChange != 0) > 0
        let duration = revealsHandsFreeControls ? Self.controlFadeDuration : transitionDuration(
            from: previousState,
            to: state,
            wasHovered: previousHover,
            isHovered: isHovered
        )
        let resizeDuration = growsHandsFree
            ? Self.handsFreeWidthDuration(reduceMotion: Self.reducesMotion) : duration
        if revealsHandsFreeControls { iconLabel.alphaValue = 0 }

        NSAnimationContext.runAnimationGroup { context in
            context.duration = restoresMeetingTranscript ? 0 : duration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            context.allowsImplicitAnimation = !restoresMeetingTranscript

            contentView.layer?.cornerRadius = targetFrame.height / 2
            contentView.layer?.backgroundColor = style.background.cgColor
            contentView.layer?.borderWidth = 1.0
            contentView.layer?.borderColor = style.border.cgColor

            iconLabel.alignment = .center
            if state == .recording {
                // Dictation uses cancel on the left; meetings use native discard/stop buttons.
                iconLabel.isHidden = isMeetingRecording || !recordingShowsControls
                iconLabel.animator().alphaValue = 1
                iconLabel.stringValue = recordingControlSymbol()
                iconLabel.textColor = usesSolidSurface(state, config: config)
                    ? markPalette.foreground.withAlphaComponent(cancelMarkOpacity)
                    : .white.withAlphaComponent(isMeetingRecording ? 0.86 : 0.45)
                iconLabel.font = NSFont.systemFont(ofSize: isMeetingRecording ? 8 : 7, weight: .semibold)
                let xSize: CGFloat = 10
                iconLabel.frame = NSRect(
                    x: isPlainDictation && !cursorInsertionStopped ? 6 : 7,
                    y: floor((targetFrame.height - xSize) / 2),
                    width: xSize,
                    height: xSize
                )

                textLabel.animator().alphaValue = cursorInsertionStopped ? 1 : 0
                textLabel.isHidden = !cursorInsertionStopped
                if let insertionStopReason {
                    configureTextLabelForTranscript(false)
                    textLabel.stringValue = insertionStopReason.title
                    textLabel.font = AppFonts.font(size: 11, weight: .medium)
                    textLabel.textColor = .systemYellow
                    textLabel.toolTip = insertionStoppedDetail
                    textLabel.setAccessibilityLabel(insertionStoppedDetail)
                    textLabel.frame = NSRect(x: 23, y: 3, width: targetFrame.width - 46, height: 16)
                }
            } else if compactTranscribing {
                // The bars stay where they were; only the recording controls retire.
                textLabel.toolTip = nil
                textLabel.setAccessibilityLabel(nil)
                iconLabel.animator().alphaValue = 0
                textLabel.animator().alphaValue = 0
            } else {
                textLabel.toolTip = nil
                textLabel.setAccessibilityLabel(nil)
                iconLabel.isHidden = false
                iconLabel.animator().alphaValue = 1
                iconLabel.font = NSFont.systemFont(ofSize: 14, weight: .bold)
                iconLabel.stringValue = style.icon
                iconLabel.textColor = style.iconColor
                configureTextLabelForTranscript(state == .transcribing && instructionTranscriptText != nil)
                textLabel.stringValue = style.title
                textLabel.textColor = style.textColor
                textLabel.animator().alphaValue = style.title.isEmpty ? 0 : 1
                textLabel.isHidden = style.title.isEmpty
                if state == .transcribing, instructionTranscriptText != nil {
                    layoutInstructionTranscript(in: targetFrame.size, animated: true)
                } else {
                    layoutLabels(
                        iconLabel: iconLabel,
                        textLabel: textLabel,
                        in: targetFrame.size,
                        hasTitle: !style.title.isEmpty,
                        animated: true
                    )
                }
            }

            // Apply glass state last so it can override iconLabel visibility set above.
            applyGlassState(state, frameSize: targetFrame.size, config: config,
                            resizeDuration: growsHandsFree ? resizeDuration : 0)
            layoutDictationOverlap(in: targetFrame.size)
        }

        // Manage SF Symbol effects — stop everything first, then start for the new state.
        micIconView?.removeAllSymbolEffects(animated: false)
        wandIconView?.removeAllSymbolEffects(animated: false)

        switch state {
        case .recording:
            ensureWaveformAnimation(in: targetFrame.size, mode: recordingWaveformMode)
            if isMeetingRecording || !recordingShowsControls {
                removeStopLayer()
            } else {
                // Hands-free plain dictation finishes with a check; the rest keep the stop square.
                addStopLayer(in: targetFrame.size,
                             finishColorHex: isPlainDictation && !cursorInsertionStopped ? config.recordingColorHex : nil)
                if revealsHandsFreeControls {
                    fadeInStopLayer(duration: duration,
                                    slideBy: growsHandsFree ? widthChange : 0,
                                    slideDuration: growsHandsFree ? resizeDuration : 0)
                }
            }
        case .transcribing:
            if compactTranscribing {
                // Fade out the finish check in place; the pill keeps its width.
                fadeOutStopLayer(duration: duration)
                ensureWaveformAnimation(in: targetFrame.size, mode: .processing)
            } else if #available(macOS 15, *) {
                wandIconView?.addSymbolEffect(
                    .wiggle.backward.byLayer,
                    options: .repeating, animated: true
                )
            }
        case .preparing:
            hideShortcutPillChrome()
            if showsMicrophoneStartupLabel { stopWaveformAnimation() }
            else { ensureWaveformAnimation(in: targetFrame.size, mode: .waiting) }
        default:
            break
        }

        Self.applyTransitionGeometry(restoresTranscript: restoresMeetingTranscript, geometry: { animated, completion in
            // A meeting notice can expand and collapse in the same run-loop turn.
            // Keep the panel and its child in sync before another update reads their screen frame.
            let animateFrame = animated && !(isMeetingRecording && !hasDictationOverlap && state == .recording)
            NSAnimationContext.runAnimationGroup { context in
                context.duration = restoresMeetingTranscript ? 0 : resizeDuration
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                context.allowsImplicitAnimation = animateFrame
                (animateFrame ? panel.animator() : panel).setFrame(targetFrame, display: true)
                if !appearing { (animated ? panel.animator() : panel).alphaValue = style.alpha }
                (animateFrame ? contentView.animator() : contentView).frame = NSRect(origin: .zero, size: targetFrame.size)
            } completionHandler: { completion() }
            if appearing {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = Self.appearFadeDuration
                    context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    panel.animator().alphaValue = style.alpha
                }
            }
            layoutMeetingControls(in: targetFrame.size)
            layoutDictationOverlap(in: targetFrame.size)
            layoutComputerUseStopButton(in: targetFrame.size)
        }, restore: { [weak self] in
            guard let self, self.panel === panel,
                  self.isMeetingRecording, self.state == .recording,
                  self.lastLoadedConfig?.showMeetingTranscriptOnIndicatorHover == true,
                  !self.notchIndicator.isVisible else { return }
            self.showMeetingTranscript()
        }, onCompletion: { [weak self, weak panel] in
            guard let self, let panel, self.panel === panel,
                  self.geometryRevision == geometryOwner,
                  self.state == .idle, self.isHovered else { return }
            // The panel may have moved beneath a stationary pointer. Wait for
            // its actual frame animation, not the separate appearance animation.
            self.contentView?.updateTrackingAreas()
            self.reconcileIdleHover()
            #if DEBUG
            self.testingHoverGeometryReconciled?()
            #endif
        })
        if isMeetingRecording && !hasDictationOverlap { powerProvider = meetingPowerProvider }
        panel.orderFrontRegardless()
        if state == .preparing {
            contentView.displayIfNeeded()
            panel.displayIfNeeded()
        }
    }

    /// Retire the floating surface without retiring the shared recording source.
    func prepareForNotchPresentation() {
        hoverExitWorkItem?.cancel()
        isHovered = false
        hideMeetingTranscript()
        stopWaveformAnimation()
        panel?.orderOut(nil)
    }

    func showComputerUseCursor(at quartzPoint: CGPoint, label rawLabel: String?) {
        // The cursor bubble reuses this panel and disables its mouse events.
        // While a run is stoppable, deliberately keep the stationary transcript
        // and Stop control for the entire run. A simultaneous cursor bubble
        // requires a separate panel; switching this one would hide Stop.
        guard state == .idle, !isComputerUseCancellationAvailable, notchIndicator.quillAnswer == nil else { return }
        computerUseCursorPoint = quartzPoint
        endNothingHeard(releasingPill: false)
        if showNotchStatus(.cursor, message: rawLabel ?? "Computer use") { return }
        notchIndicator.hide()
        hideShortcutPillChrome()
        let config = feedbackConfiguration()
        if panel == nil {
            createPanel(config: config)
        }
        guard let panel, let contentView, let iconLabel, let textLabel else { return }

        if !isComputerUseCursorMode {
            computerUseCursorReturnFrame = panel.frame
        }
        isComputerUseCursorMode = true
        deferredLoadingMessage = nil
        hoverExitWorkItem?.cancel()
        isHovered = false
        preservesCollapsedLeftEdge = false
        isShowingLoading = false
        loadingSpinner?.stopAnimation(nil)
        loadingSpinner?.isHidden = true
        stopWaveformAnimation()
        powerProvider = nil

        let label = Self.cursorLabel(rawLabel)
        let targetSize = Self.computerUseCursorSize(label: label)
        let targetFrame = Self.computerUseCursorFrame(
            forQuartzPoint: quartzPoint,
            size: targetSize,
            offsetFromTarget: !label.isEmpty
        )

        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        glassView?.isHidden = true
        tintLayer?.isHidden = true
        micIconView?.isHidden = true
        wandIconView?.isHidden = true
        quillIconView?.isHidden = true

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.16
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            context.allowsImplicitAnimation = true

            panel.animator().setFrame(targetFrame, display: true)
            panel.animator().alphaValue = 1.0
            contentView.animator().frame = NSRect(origin: .zero, size: targetSize)
            contentView.layer?.cornerRadius = targetSize.height / 2
            contentView.layer?.backgroundColor = NSColor.colorWith(hex: 0x1455D9, alpha: 0.88).cgColor
            contentView.layer?.borderWidth = 1.0
            contentView.layer?.borderColor = NSColor.colorWith(hex: 0xFFFFFF, alpha: 0.34).cgColor

            iconLabel.isHidden = false
            iconLabel.animator().alphaValue = 1
            iconLabel.stringValue = "•"
            iconLabel.font = NSFont.systemFont(ofSize: 18, weight: .heavy)
            iconLabel.textColor = .white

            textLabel.stringValue = label
            textLabel.font = AppFonts.font(size: 11, weight: .semibold)
            textLabel.textColor = .white.withAlphaComponent(0.92)
            textLabel.isHidden = label.isEmpty
            textLabel.animator().alphaValue = label.isEmpty ? 0 : 1
            layoutLabels(
                iconLabel: iconLabel,
                textLabel: textLabel,
                in: targetSize,
                hasTitle: !label.isEmpty,
                animated: true
            )
        }
        panel.orderFrontRegardless()
    }

    func hideComputerUseCursor() {
        if notchIndicator.status == .cursor { notchIndicator.hide() }
        exitComputerUseCursorMode(restoreFrame: true)
    }

    func ensureVisible(config: AppConfig) {
        setState(state, config: config)
    }

    /// Refresh the idle icon to match the user's selected menu bar icon.
    func refreshIcon() {
        let config = configStore.loadForReading()
        lastLoadedConfig = config
        micIconView?.image = Self.idleIndicatorIcon(config: config)
        if config.indicatorAnchor == .notch, !isShowingLoading, !isComputerUseCursorMode {
            if refreshNotchFeedbackPlacement() { return }
            setState(state, config: config)
        }
    }

    private static func idleIndicatorIcon(config: AppConfig) -> NSImage {
        let fallback = NSImage(systemSymbolName: "waveform.badge.microphone", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)) ?? NSImage()
        let newImage = MenuBarIconRenderer.make(choice: config.menuBarIcon) ?? fallback
        newImage.isTemplate = true
        return newImage
    }

    /// Flash a brief warning message on the indicator pill, then snap back to idle.
    func showWarning(_ message: String, icon: String = "⚡", duration: TimeInterval = 2.5, preferNotch: Bool = false) {
        showNotice(message, icon: icon, duration: duration, background: NSColor.colorWith(hex: 0xD99A11, alpha: 0.92), preferNotch: preferNotch)
    }

    func showSuccess(_ message: String, duration: TimeInterval = 3.0, preferNotch: Bool = false) {
        showNotice(message, icon: "✓", duration: duration, background: NSColor.colorWith(hex: 0x34C759, alpha: 0.92), preferNotch: preferNotch)
    }

    private func feedbackConfiguration() -> AppConfig {
        if let config = lastLoadedConfig { return config }
        let config = loadFeedbackConfiguration()
        lastLoadedConfig = config
        return config
    }

    @discardableResult
    private func showNotchStatus(_ kind: NotchStatus, message: String, duration: TimeInterval? = nil, preferNotch: Bool = false) -> Bool {
        let config = feedbackConfiguration()
        guard (preferNotch || config.indicatorAnchor == .notch), let screen = NSScreen.main,
              notchIndicator.showStatus(on: screen, kind: kind, message: message, duration: duration) else { return false }
        lastLoadedConfig = config
        prepareForNotchPresentation()
        return true
    }

    private func interruptedIdlePlacementFrame(config: AppConfig) -> NSRect {
        isHovered ? frameForState(.idle, config: config) : panel?.frame ?? frameForState(.idle, config: config)
    }

    private func showNotice(_ message: String, icon: String, duration: TimeInterval, background: NSColor, preferNotch: Bool = false) {
        guard !feedbackCaptureIsPresented else { return }
        if showMeetingFeedback(message, loading: false, duration: duration) { return }
        guard state == .idle else { return }
        guard presentsWindows else { return }
        dismissCopiedCard()
        endNothingHeard(releasingPill: false)
        hideShortcutPillChrome()
        // A notice takes ownership from loading before either presentation is chosen.
        isShowingLoading = false
        deferredLoadingMessage = nil
        loadingSpinner?.stopAnimation(nil)
        loadingSpinner?.isHidden = true
        if showNotchStatus(icon == "✓" ? .success : .warning, message: message, duration: duration, preferNotch: preferNotch) { return }
        hoverExitWorkItem?.cancel()
        let config = feedbackConfiguration()
        let placementFrame = interruptedIdlePlacementFrame(config: config)
        isHovered = false
        notchIndicator.hide()
        if panel == nil { createPanel(config: config) }
        guard let panel, let contentView, let iconLabel, let textLabel else { return }
        guard let screen = NSScreen.main?.visibleFrame else { return }

        preservesCollapsedLeftEdge = false
        let warningFont = AppFonts.font(size: 11, weight: .medium)
        let warningSize = warningPillSize(
            message: message,
            icon: icon,
            font: warningFont,
            screen: screen
        )
        let center = CGPoint(x: placementFrame.midX, y: placementFrame.midY)
        let x = min(max(center.x - warningSize.width / 2, screen.minX), screen.maxX - warningSize.width)
        let y = min(max(center.y - warningSize.height / 2, screen.minY), screen.maxY - warningSize.height)
        let targetFrame = NSRect(x: x, y: y, width: warningSize.width, height: warningSize.height)

        // Notices use a solid status color.
        glassView?.isHidden = true
        tintLayer?.isHidden = true
        micIconView?.isHidden = true

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            context.allowsImplicitAnimation = true

            panel.animator().setFrame(targetFrame, display: true)
            panel.animator().alphaValue = 1.0
            contentView.animator().frame = NSRect(origin: .zero, size: warningSize)
            contentView.layer?.cornerRadius = warningSize.height / 2
            contentView.layer?.backgroundColor = background.cgColor
            contentView.layer?.borderWidth = 1.0
            contentView.layer?.borderColor = NSColor.colorWith(hex: 0xFFFFFF, alpha: 0.24).cgColor

            let hasIcon = !icon.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            iconLabel.isHidden = !hasIcon
            iconLabel.font = NSFont.systemFont(ofSize: 14, weight: .bold)
            iconLabel.stringValue = icon
            iconLabel.textColor = NSColor.colorWith(hex: 0x1A140D, alpha: 0.95)
            iconLabel.animator().alphaValue = hasIcon ? 1 : 0

            Self.configureTextLabel(textLabel, forTranscript: false)
            textLabel.stringValue = message
            textLabel.font = warningFont
            textLabel.textColor = NSColor.colorWith(hex: 0x1A140D, alpha: 0.95)
            textLabel.isHidden = false
            textLabel.animator().alphaValue = 1
            layoutLabels(iconLabel: iconLabel, textLabel: textLabel, in: warningSize, hasTitle: true, animated: true)
        }
        panel.orderFrontRegardless()
        isShowingFloatingNotice = true

        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in
            guard let self, self.state == .idle else { return }
            self.setState(.idle, config: self.configStore.loadForReading())
        }
    }

    func warningPillSize(message: String, icon: String, font: NSFont, screen: NSRect) -> NSSize {
        let horizontalPadding: CGFloat = 18
        let hasIcon = !icon.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let iconWidth = hasIcon
            ? max(24, ceil((icon as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 14, weight: .bold)]).width) + 2)
            : 0
        let iconGap: CGFloat = hasIcon ? 4 : 0
        let textWidth = ceil((message as NSString).size(withAttributes: [.font: font]).width) + 2
        let preferredWidth = horizontalPadding + iconWidth + iconGap + textWidth + horizontalPadding
        let minWidth: CGFloat = hasIcon ? 180 : 88
        let maxWidth = max(minWidth, min(640, screen.width - 32))
        return NSSize(width: min(max(preferredWidth, minWidth), maxWidth), height: 36)
    }

    func showLoading(_ message: String, preferNotch: Bool = false) {
        guard !feedbackCaptureIsPresented else { return }
        if showMeetingFeedback(message, loading: true) { return }
        guard state == .idle, !isMeetingRecording, notchIndicator.quillAnswer == nil else { return }
        guard presentsWindows else { isShowingLoading = true; return }
        dismissCopiedCard()
        endNothingHeard(releasingPill: false)
        if isDragging {
            deferredLoadingMessage = message
            return
        }
        if showNotchStatus(.loading, message: message, preferNotch: preferNotch) {
            isShowingLoading = true
            return
        }
        // Repeated progress callbacks must not animate or reposition the panel.
        if isShowingLoading, panel?.isVisible == true, textLabel?.stringValue == message { return }
        notchIndicator.hide()
        hideShortcutPillChrome()
        let config = feedbackConfiguration()
        if panel == nil { createPanel(config: config) }
        guard let panel, let contentView, let textLabel else { return }
        guard let screen = NSScreen.main?.visibleFrame else { return }

        // If loading interrupts an idle hover expansion, panel.frame may still
        // be between the compact and expanded frames. Center on the expanded
        // destination so the pending hover animation cannot shift the loading
        // pill after its own frame animation completes.
        let placementFrame = interruptedIdlePlacementFrame(config: config)

        hoverExitWorkItem?.cancel()
        isHovered = false
        isShowingLoading = true
        preservesCollapsedLeftEdge = false
        let loadingSize = loadingPillSize(message: message, screen: screen)
        let center = CGPoint(x: placementFrame.midX, y: placementFrame.midY)
        let x = min(max(center.x - loadingSize.width / 2, screen.minX), screen.maxX - loadingSize.width)
        let y = min(max(center.y - loadingSize.height / 2, screen.minY), screen.maxY - loadingSize.height)
        let targetFrame = NSRect(x: x, y: y, width: loadingSize.width, height: loadingSize.height)

        ensureLoadingSpinner(in: contentView)

        let spinnerSize: CGFloat = 16
        let gap: CGFloat = 8
        let horizontalPadding: CGFloat = 16
        let attrs: [NSAttributedString.Key: Any] = [.font: AppFonts.font(size: 11, weight: .medium)]
        let measuredTextW = ceil((message as NSString).size(withAttributes: attrs).width) + 2
        let availableTextW = max(40, loadingSize.width - (horizontalPadding * 2) - spinnerSize - gap)
        let textW = min(measuredTextW, availableTextW)
        let totalW = spinnerSize + gap + textW
        let startX = max(horizontalPadding, (loadingSize.width - totalW) / 2)

        micIconView?.isHidden = true
        wandIconView?.isHidden = true
        quillIconView?.isHidden = true
        iconLabel?.isHidden = true
        glassView?.isHidden = false
        tintLayer?.isHidden = false
        tintLayer?.backgroundColor = NSColor.colorWith(hexString: "1e1e2e", alpha: 0.72).cgColor
        applyTintLayerGeometry(size: loadingSize, radius: loadingSize.height / 2)

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            context.allowsImplicitAnimation = true

            panel.animator().setFrame(targetFrame, display: true)
            panel.animator().alphaValue = 1.0
            contentView.animator().frame = NSRect(origin: .zero, size: loadingSize)
            contentView.layer?.cornerRadius = loadingSize.height / 2
            contentView.layer?.backgroundColor = NSColor.clear.cgColor
            contentView.layer?.borderWidth = 1.0
            contentView.layer?.borderColor = NSColor.colorWith(hex: 0xFFFFFF, alpha: 0.16).cgColor

            loadingSpinner?.frame = NSRect(
                x: startX, y: (loadingSize.height - spinnerSize) / 2,
                width: spinnerSize, height: spinnerSize
            )
            loadingSpinner?.isHidden = false
            loadingSpinner?.startAnimation(nil)

            textLabel.stringValue = message
            textLabel.font = AppFonts.font(size: 11, weight: .medium)
            textLabel.lineBreakMode = .byTruncatingTail
            textLabel.maximumNumberOfLines = 1
            textLabel.usesSingleLineMode = true
            textLabel.cell?.wraps = false
            textLabel.cell?.isScrollable = false
            textLabel.textColor = NSColor.colorWith(hex: 0xFFFFFF, alpha: 0.82)
            let textHeight = ceil(textLabel.intrinsicContentSize.height)
            textLabel.frame = NSRect(
                x: startX + spinnerSize + gap,
                y: (loadingSize.height - textHeight) / 2,
                width: textW, height: textHeight
            )
            textLabel.isHidden = false
            textLabel.animator().alphaValue = 1
        }
        panel.orderFrontRegardless()
    }

    func loadingPillSize(message: String, screen: NSRect) -> NSSize {
        let font = AppFonts.font(size: 11, weight: .medium)
        let spinnerSize: CGFloat = 16
        let gap: CGFloat = 8
        let horizontalPadding: CGFloat = 16
        let textWidth = ceil((message as NSString).size(withAttributes: [.font: font]).width) + 2
        let preferredWidth = horizontalPadding + spinnerSize + gap + textWidth + horizontalPadding
        let minWidth = min(CGFloat(180), max(120, screen.width - 32))
        let maxWidth = max(minWidth, min(360, screen.width - 32))
        return NSSize(width: min(max(preferredWidth, minWidth), maxWidth), height: 36)
    }

    private func ensureLoadingSpinner(in contentView: NSView) {
        guard loadingSpinner == nil else { return }
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isIndeterminate = true
        spinner.appearance = NSAppearance(named: .darkAqua)
        spinner.isHidden = true
        contentView.addSubview(spinner)
        loadingSpinner = spinner
    }

    private func hideInstructionProgress() {
        guard !isShowingLoading else { return }
        loadingSpinner?.stopAnimation(nil)
        loadingSpinner?.isHidden = true
    }

    private func showMeetingFeedback(_ message: String, loading: Bool, duration: TimeInterval? = nil) -> Bool {
        guard isMeetingRecording, dictationPresentation == .idle else { return false }
        if loading && isDragging {
            deferredLoadingMessage = message
            return true
        }
        deferredLoadingMessage = nil
        meetingFeedbackGeneration &+= 1
        meetingFeedbackMessage = message
        setState(.recording, config: feedbackConfiguration())
        isShowingLoading = loading
        if let duration {
            let owner = activityRevision
            let generation = meetingFeedbackGeneration
            let dismissal = DispatchWorkItem { [weak self] in
                guard let self, self.activityRevision == owner,
                      self.meetingFeedbackGeneration == generation, self.meetingFeedbackMessage == message else { return }
                self.hideLoading()
            }
            scheduleMeetingFeedbackDismissal(duration, dismissal)
        }
        return true
    }

    private func retireMeetingFeedback() {
        deferredLoadingMessage = nil
        guard meetingFeedbackMessage != nil else { return }
        meetingFeedbackMessage = nil
        isShowingLoading = false
        hideInstructionProgress()
    }

    func hideLoading(restoreIdlePresentation: Bool = true) {
        if meetingFeedbackMessage != nil {
            retireMeetingFeedback()
            setState(dictationPresentation, config: feedbackConfiguration())
        }
        deferredLoadingMessage = nil
        guard isShowingLoading else { return }
        isShowingLoading = false
        loadingSpinner?.stopAnimation(nil)
        loadingSpinner?.isHidden = true
        // Loading does not own an activity that started during warmup.
        if state == .idle, notchIndicator.status == nil || notchIndicator.status == .loading {
            if !restoreIdlePresentation {
                notchIndicator.hide()
                panel?.orderOut(nil)
                return
            }
            setState(.idle, config: configStore.loadForReading())
        }
    }

    func setHovered(_ hovered: Bool) {
        guard !notchIndicator.isVisible else { return }
        if state == .recording, isMeetingRecording, !hasDictationOverlap, !isShowingLoading, !isDragging {
            guard hovered else {
                isMeetingTranscriptManuallyDismissed = false
                hideMeetingTranscript()
                return
            }
            guard !isMeetingTranscriptManuallyDismissed else { return }
            let config = configStore.loadForReading()
            guard config.showMeetingTranscriptOnIndicatorHover, panel != nil else { return }
            hoverExitWorkItem?.cancel()
            showMeetingTranscript()
            return
        }
        guard state == .idle, !isShowingLoading, !isDragging, nothingHeardWork == nil,
              isHovered != hovered else { return }
        hoverExitWorkItem?.cancel()
        isHovered = hovered
        let config = configStore.loadForReading()
        setState(.idle, config: config)
        contentView?.updateTrackingAreas()
        if hovered, config.indicatorHoverStyle == .shortcutPill {
            animateIdleHoverPop()
        }

    }

    func scheduleHoverExit() {
        if state == .recording, isMeetingRecording, meetingTranscriptPanel.isVisible {
            scheduleMeetingTranscriptHoverExit()
            return
        }
        guard state == .idle, !isShowingLoading, !isDragging, isHovered,
              !notchIndicator.isVisible, panel?.isVisible == true else { return }
        hoverExitWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.state == .idle, !self.isShowingLoading,
                  !self.isDragging, self.isHovered, !self.notchIndicator.isVisible,
                  self.panel?.isVisible == true else { return }
            self.hoverExitWorkItem = nil
            self.reconcileIdleHover()
        }
        hoverExitWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14, execute: workItem)
    }

    /// Geometry/interaction completion and mouse-exit events reconcile once.
    /// Keep a stationary hover dormant: no repeating timer or global monitor.
    private func reconcileIdleHover() {
        guard state == .idle, !isShowingLoading, !isDragging, isHovered,
              !notchIndicator.isVisible, panel?.isVisible == true else { return }
        if !pointerIsInsidePanel() {
            setHovered(false)
        }
    }

    fileprivate var usesIdleHoverTracking: Bool {
        state == .idle && !isShowingLoading && !isComputerUseCursorMode
    }

    fileprivate var shouldAssumePointerInsideTrackingArea: Bool {
        state == .idle && isHovered && !isShowingLoading && pointerIsInsidePanel()
    }

    func closeIfIdle() {
        if state == .idle, !isShowingLoading { close() }
    }

    /// `animated` dissolves the finished activity instead of cutting it. The
    /// controller still releases the panel at once, so the next activity gets
    /// a fresh panel rather than racing the fade.
    func close(animated: Bool = false) {
        recordingUsesFloatingFallback = false
        // Shutdown and settings changes close at once; an idle dissolve keeps the cards.
        if !animated { dismissCopiedCard(); holdHintPanel?.dismiss() }
        nothingHeardWork?.cancel()
        nothingHeardWork = nil
        stopNothingHeardShake()
        isShowingFloatingNotice = false
        feedbackCapturePanel?.close(); feedbackCapturePanel = nil; feedbackCaptureIsPresented = false
        let pendingQuestion = question
        question = nil
        questionHostingView = nil
        questionReturnFrame = nil
        notchIndicator.hide()
        let retiringPanel = animated ? panel.flatMap { $0.isVisible && $0.alphaValue > 0.01 ? $0 : nil } : nil
        if retiringPanel == nil {
            stopWaveformAnimation()
        } else {
            // Leave the last frame drawn in the retiring panel; only stop driving it.
            amplitudeTimer?.invalidate()
            amplitudeTimer = nil
            barLayers.removeAll()
            barLevels.removeAll()
            stopLayer = nil
            smoothedAmplitude = 0
            voiceDotHistory.reset()
            shownVoiceDotOffsetX = nil
            waveformAnimationMode = .level
            contentView?.owner = nil
        }
        microphoneStartupLabelWork?.cancel()
        microphoneStartupLabelWork = nil
        preparingShownAt = nil
        powerProvider = nil
        hoverExitWorkItem?.cancel()
        hoverExitWorkItem = nil
        isHovered = false
        isDragging = false
        mouseDownClickTarget = nil
        mouseDownAllowsOptionClick = false
        compactTranscribing = false
        compactTranscribingHandsFree = false
        lastRecordingWasHandsFree = false
        preservesCollapsedLeftEdge = false
        if let retiringPanel {
            Self.fadeOutAndClose(retiringPanel, shrinking: pillShowsPlainDictation ? contentView : nil)
        } else {
            panel?.close()
        }
        pillShowsPlainDictation = false
        panel = nil
        meetingDiscardButton = nil
        meetingStopButton = nil
        containerView = nil
        contentView = nil
        iconLabel = nil
        textLabel = nil
        meetingOverlapStatusView = nil
        meetingOverlapTitleView = nil
        glassView = nil
        tintLayer = nil
        micIconView = nil
        wandIconView = nil
        quillIconView = nil
        loadingSpinner = nil
        instructionTranscriptShowsProgress = false
        isShowingLoading = false
        deferredLoadingMessage = nil
        meetingTranscriptPanel.close()
        pendingQuestion?.cancel()
    }

    private func setMeetingTranscriptPanelHovered(_ hovered: Bool) {
        if hovered {
            hoverExitWorkItem?.cancel()
        } else {
            scheduleMeetingTranscriptHoverExit()
        }
    }

    private func dismissMeetingTranscript() {
        isMeetingTranscriptManuallyDismissed = true
        hoverExitWorkItem?.cancel()
        hideMeetingTranscript()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self, !self.pointerIsInsidePanel() else { return }
            self.isMeetingTranscriptManuallyDismissed = false
        }
    }

    private func openMeetingNotesFromTranscript() {
        hideMeetingTranscript()
        onOpenMeetingNotes?()
    }

    private func scheduleMeetingTranscriptHoverExit() {
        hoverExitWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard !self.pointerIsInsidePanel(),
                  !self.meetingTranscriptPanel.containsMouseLocation() else { return }
            self.hideMeetingTranscript()
        }
        hoverExitWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: workItem)
    }

    // MARK: - Stop Layer (toggle dictation)

    @objc private func discardMeetingFromPill() {
        if hasDictationOverlap { onCancelDictation?() } else { onDiscardMeeting?() }
    }
    @objc private func stopMeetingFromPill() {
        if hasDictationOverlap { onStopToggleDictation?() } else { onStopMeeting?() }
    }

    private func layoutMeetingControls(in size: NSSize) {
        guard isMeetingRecording, state == .recording || hasDictationOverlap, let contentView else {
            meetingDiscardButton?.isHidden = true
            meetingStopButton?.isHidden = true
            return
        }
        func configure(_ existing: NSButton?, symbol: String, label: String,
                       x: CGFloat, action: Selector) -> NSButton {
            let button = existing ?? FloatingIndicatorButton(title: "", target: self, action: action)
            if existing == nil {
                button.cell = FloatingIndicatorButtonCell()
                button.target = self
                button.action = action
                button.title = ""
                button.imagePosition = .imageOnly
            }
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 8, weight: .semibold))
            button.isBordered = false
            button.contentTintColor = .white
            button.toolTip = label
            button.setAccessibilityLabel(label)
            (button.cell as? FloatingIndicatorButtonCell)?.imageHorizontalOffset = hasDictationOverlap
                ? (symbol == "stop.fill" ? 3 : -3) : 0
            button.frame = NSRect(x: x, y: 0, width: 22, height: size.height)
            button.isHidden = false
            if button.superview == nil { contentView.addSubview(button) }
            return button
        }
        meetingDiscardButton = configure(meetingDiscardButton, symbol: "xmark",
            label: hasDictationOverlap ? "Cancel dictation" : "Discard meeting recording…",
            x: hasDictationOverlap ? size.width - 30 : 1, action: #selector(discardMeetingFromPill))
        meetingStopButton = configure(meetingStopButton, symbol: "stop.fill",
            label: hasDictationOverlap ? "Finish dictation" : "Stop meeting recording",
            x: hasDictationOverlap ? size.width - 54 : size.width - 23, action: #selector(stopMeetingFromPill))
        if overlapMeetingStatus != nil {
            meetingDiscardButton?.frame = NSRect(x: size.width - 30, y: 0, width: 28, height: size.height)
            meetingStopButton?.frame = NSRect(x: size.width - 58, y: 0, width: 28, height: size.height)
            meetingStopButton?.isHidden = state != .recording
        }
    }

    static func dictationOverlapText(state: DictationState, insertionStopReason: BufferedDictationInsertionStopReason?) -> NSAttributedString {
        let title = state == .preparing ? "Preparing" : (state == .recording ? (insertionStopReason?.compactTitle ?? "Dictating") : "Transcribing")
        return NSAttributedString(string: title, attributes: [
            .font: AppFonts.font(size: 10, weight: .semibold),
            .foregroundColor: insertionStopReason == nil ? NSColor.white : NSColor.systemYellow,
        ])
    }

    static func dictationOverlapSize(for text: NSAttributedString) -> NSSize {
        NSSize(width: ceil(text.size().width) + 124, height: 28)
    }

    private func layoutDictationOverlap(in size: NSSize) {
        if !hasDictationOverlap {
            meetingOverlapStatusView?.isHidden = true
            meetingOverlapTitleView?.isHidden = true
        }
        guard let status = overlapMeetingStatus, let contentView, let textLabel, let detail = iconLabel else { return }
        if hasDictationOverlap {
            let text = Self.dictationOverlapText(state: state, insertionStopReason: insertionStopReason)
            textLabel.isHidden = true
            let titleView = meetingOverlapTitleView ?? MeetingOverlapTitleView(frame: .zero)
            if titleView.superview == nil { contentView.addSubview(titleView) }
            meetingOverlapTitleView = titleView
            titleView.attributedText = text
            titleView.frame = NSRect(x: 8, y: 0, width: size.width - 116, height: size.height)
            titleView.toolTip = cursorInsertionStopped ? insertionStoppedDetail : status
            titleView.setAccessibilityElement(true)
            titleView.setAccessibilityLabel(cursorInsertionStopped ? "\(insertionStoppedDetail) \(status)." : "\(text.string). \(status).")
            titleView.isHidden = false
            detail.isHidden = true
            let statusView = meetingOverlapStatusView ?? MeetingOverlapStatusView(frame: .zero)
            if statusView.superview == nil { contentView.addSubview(statusView) }
            meetingOverlapStatusView = statusView
            statusView.paused = isMeetingRecordingPaused
            statusView.frame = NSRect(x: size.width - 107, y: (size.height - 14) / 2, width: 14, height: 14)
            statusView.toolTip = status
            statusView.setAccessibilityElement(true)
            statusView.setAccessibilityLabel(status)
            statusView.isHidden = false
            wandIconView?.isHidden = true
            if state == .transcribing {
                ensureLoadingSpinner(in: contentView)
                loadingSpinner?.frame = NSRect(x: size.width - 80, y: (size.height - 14) / 2, width: 14, height: 14)
                loadingSpinner?.isHidden = false
                loadingSpinner?.startAnimation(nil)
            } else {
                loadingSpinner?.stopAnimation(nil)
                loadingSpinner?.isHidden = true
            }
            return
        }
        textLabel.stringValue = meetingFeedbackMessage ?? (state == .preparing ? "Preparing" : (state == .recording ? (insertionStopReason?.compactTitle ?? "Dictating") : "Transcribing"))
        configureTextLabelForTranscript(false)
        textLabel.alignment = .left
        textLabel.font = AppFonts.font(size: 11, weight: .semibold)
        textLabel.textColor = cursorInsertionStopped ? .systemYellow : .white
        textLabel.toolTip = cursorInsertionStopped ? insertionStoppedDetail : nil
        textLabel.setAccessibilityLabel(cursorInsertionStopped ? insertionStoppedDetail : textLabel.stringValue)
        textLabel.frame = NSRect(x: 8, y: size.height - 16, width: size.width - 98, height: 14)
        textLabel.isHidden = false
        textLabel.alphaValue = 1
        detail.alignment = .left
        detail.stringValue = status
        detail.font = AppFonts.font(size: 9, weight: .medium)
        detail.textColor = .white.withAlphaComponent(0.7)
        detail.frame = NSRect(x: 8, y: 6, width: size.width - 98, height: 12)
        detail.isHidden = false
        wandIconView?.isHidden = true
        if state == .transcribing {
            ensureLoadingSpinner(in: contentView)
            loadingSpinner?.frame = NSRect(x: size.width - 79, y: (size.height - 16) / 2, width: 16, height: 16)
            loadingSpinner?.isHidden = false
            loadingSpinner?.startAnimation(nil)
        }
    }

    /// The right-hand control: a stop square, or with `finishColorHex` a check
    /// in the deepened surface colour on a circle in the surface's mark colour (white).
    private func addStopLayer(in size: NSSize, finishColorHex: String? = nil) {
        removeStopLayer()
        guard let contentView else { return }

        let stop = CALayer()
        if let finishColorHex {
            let diameter: CGFloat = 14
            stop.frame = CGRect(x: size.width - diameter - 4, y: floor((size.height - diameter) / 2),
                                width: diameter, height: diameter)
            stop.cornerRadius = diameter / 2
            stop.backgroundColor = markPalette.foreground.cgColor
            let check = CAShapeLayer()
            check.frame = stop.bounds
            check.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
            let path = CGMutablePath()
            path.move(to: CGPoint(x: 4, y: 7.2))
            path.addLine(to: CGPoint(x: 6.1, y: 5))
            path.addLine(to: CGPoint(x: 10, y: 9.2))
            check.path = path
            check.fillColor = nil
            check.strokeColor = RecordingIndicatorColors.forHex(finishColorHex).surface.cgColor
            check.lineWidth = 1.6
            check.lineCap = .round
            check.lineJoin = .round
            stop.addSublayer(check)
        } else {
            let sq: CGFloat = 6
            stop.frame = CGRect(
                x: size.width - sq - 8,
                y: floor((size.height - sq) / 2),
                width: sq,
                height: sq
            )
            stop.cornerRadius = 1
            stop.backgroundColor = NSColor.white.withAlphaComponent(0.85).cgColor
        }

        contentView.layer?.addSublayer(stop)
        stopLayer = stop
    }

    private func recordingControlSymbol() -> String {
        guard isMeetingRecording else { return "\u{2715}" }
        return isMeetingRecordingPaused ? "\u{25B6}" : "\u{23F8}"
    }

    private func removeStopLayer() {
        stopLayer?.removeFromSuperlayer()
        stopLayer = nil
    }

    /// Bring in the stop or finish control with the cancel glyph. `slideBy` is
    /// the right edge's growth; the control travels with it over `slideDuration`.
    private func fadeInStopLayer(duration: TimeInterval, slideBy dx: CGFloat, slideDuration: TimeInterval) {
        guard let stop = stopLayer, duration > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = stop.opacity
        fade.duration = duration
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        stop.add(fade, forKey: "reveal")
        if dx != 0, slideDuration > 0 {
            let slide = CABasicAnimation(keyPath: "position.x")
            slide.fromValue = stop.position.x - dx
            slide.toValue = stop.position.x
            slide.duration = slideDuration
            slide.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            stop.add(slide, forKey: "slide")
        }
        CATransaction.commit()
    }

    /// Retire the stop glyph together with the cancel glyph instead of cutting it.
    /// `slideBy` moves it with a resizing right edge over `slideDuration`.
    private func fadeOutStopLayer(duration: TimeInterval, slideBy dx: CGFloat = 0, slideDuration: TimeInterval = 0) {
        guard let stop = stopLayer else { return }
        stopLayer = nil
        guard duration > 0 else { stop.removeFromSuperlayer(); return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { stop.removeFromSuperlayer() }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = stop.opacity
        fade.toValue = 0
        fade.duration = duration
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        stop.opacity = 0
        stop.add(fade, forKey: "retire")
        if dx != 0 {
            // A snapped edge (Reduce Motion) moves the fading control at once.
            if slideDuration > 0 {
                let slide = CABasicAnimation(keyPath: "position.x")
                slide.fromValue = stop.position.x
                slide.toValue = stop.position.x + dx
                slide.duration = slideDuration
                slide.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                stop.add(slide, forKey: "slide")
            }
            stop.position.x += dx
        }
        CATransaction.commit()
    }

    #if DEBUG
    /// Tests force Reduce Motion on or off instead of reading the system setting.
    static var testingReducesMotion: Bool?

    /// Draw one waveform frame now, as the 30 Hz timer would.
    func tickWaveformForTesting() { drawWaveformFrame() }
    #endif

    private static var reducesMotion: Bool {
        #if DEBUG
        if let testingReducesMotion { return testingReducesMotion }
        #endif
        return NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    /// Tear down only the floating renderer. The notch shares the audio source.
    private func stopWaveformAnimation() {
        amplitudeTimer?.invalidate()
        amplitudeTimer = nil
        barLayers.forEach { $0.removeFromSuperlayer() }
        barLayers.removeAll()
        barLevels.removeAll()
        smoothedAmplitude = 0
        voiceDotHistory.reset()
        shownVoiceDotOffsetX = nil
        waveformAnimationMode = .level
        contentView?.layer?.transform = CATransform3DIdentity
        removeStopLayer()
    }

    func standingWaveformFrame(index: Int, count: Int = 5, amplitude: CGFloat, bounds: CGRect) -> CGRect {
        IndicatorWaveformDynamics.standingBarFrame(index: index, count: count, amplitude: amplitude,
            bounds: bounds, overlapsMeeting: overlapMeetingStatus != nil)
    }

    private func setupWaveformBars(in frameSize: NSSize) {
        barLayers.forEach { $0.removeFromSuperlayer() }
        barLayers.removeAll()
        guard let layer = contentView?.layer else { return }

        drawsVoiceDots = isPlainDictation
        voiceDotHistory.reset()
        let dotOffsetX = targetVoiceDotOffsetX
        shownVoiceDotOffsetX = dotOffsetX
        let bounds = CGRect(origin: .zero, size: frameSize)
        let dotBounds = bounds.offsetBy(dx: dotOffsetX, dy: 0)
        let barCount = drawsVoiceDots ? IndicatorWaveformDynamics.dotCount : 5
        for i in 0..<barCount {
            let bar = CALayer()
            if drawsVoiceDots {
                // Dots start silent and ease into whatever the mode draws.
                let silent = IndicatorWaveformDynamics.voiceDot(amplitude: 0, silentOpacity: silentDotOpacity)
                bar.backgroundColor = markPalette.foreground.cgColor
                bar.opacity = Float(silent.opacity)
                bar.frame = IndicatorWaveformDynamics.dotFrame(index: i, count: barCount, height: silent.height, bounds: dotBounds)
            } else {
                bar.backgroundColor = NSColor.white.withAlphaComponent(0.85).cgColor
                bar.frame = standingWaveformFrame(index: i, count: barCount, amplitude: 1 / 11, bounds: bounds)
            }
            bar.cornerRadius = bar.frame.width / 2
            layer.addSublayer(bar)
            barLayers.append(bar)
        }
        barLevels = Array(repeating: (amplitude: 1 / 11, opacity: 0.85), count: barCount)
    }

    private func updateWaveformBarsLayout(in frameSize: NSSize) {
        guard !barLayers.isEmpty else { return }
        let bounds = CGRect(origin: .zero, size: frameSize)
        let dotOffsetX = Self.reducesMotion ? targetVoiceDotOffsetX : (shownVoiceDotOffsetX ?? targetVoiceDotOffsetX)
        shownVoiceDotOffsetX = dotOffsetX
        let dotBounds = bounds.offsetBy(dx: dotOffsetX, dy: 0)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, bar) in barLayers.enumerated() {
            bar.frame = drawsVoiceDots
                ? IndicatorWaveformDynamics.dotFrame(index: i, count: barLayers.count, height: bar.frame.height, bounds: dotBounds)
                : standingWaveformFrame(index: i, count: barLayers.count, amplitude: (bar.frame.height - 3) / 11, bounds: bounds)
            bar.cornerRadius = bar.frame.width / 2
        }
        CATransaction.commit()
    }

    private func ensureWaveformAnimation(in frameSize: NSSize, mode: WaveformAnimationMode) {
        if cursorInsertionStopped {
            if !barLayers.isEmpty { stopWaveformAnimation() }
            return
        }
        if barLayers.isEmpty || drawsVoiceDots != isPlainDictation {
            setupWaveformBars(in: frameSize)
        } else {
            updateWaveformBarsLayout(in: frameSize)
        }
        setWaveformAnimationMode(mode)
        if amplitudeTimer == nil {
            startWaveformAnimation(mode: mode)
        }
    }

    private func setWaveformAnimationMode(_ mode: WaveformAnimationMode) {
        guard waveformAnimationMode != mode else { return }
        waveformAnimationMode = mode
        if mode == .level {
            voiceDotHistory.reset()
        }
        waveformAnimationStartedAt = Date()
    }

    private func startWaveformAnimation(mode: WaveformAnimationMode) {
        amplitudeTimer?.invalidate()
        waveformAnimationMode = mode
        waveformAnimationStartedAt = Date()
        let timer = Timer(
            timeInterval: 1.0 / 30.0,
            target: self,
            selector: #selector(waveformTimerFired(_:)),
            userInfo: nil,
            repeats: true
        )
        RunLoop.main.add(timer, forMode: .common)
        amplitudeTimer = timer
    }

    @objc private func waveformTimerFired(_ timer: Timer) { drawWaveformFrame() }

    private func drawWaveformFrame() {
        guard let contentView else { return }
        let elapsed = CGFloat(Date().timeIntervalSince(waveformAnimationStartedAt))
        let rawAmplitude: CGFloat
        let levelAmplitude: CGFloat
        if waveformAnimationMode == .level {
            let db = powerProvider?() ?? -160
            let raw = drawsVoiceDots
                ? IndicatorWaveformDynamics.voiceAmplitude(decibels: db)
                : IndicatorWaveformDynamics.amplitude(decibels: db)
            rawAmplitude = raw
            smoothedAmplitude = IndicatorWaveformDynamics.smooth(raw, previous: smoothedAmplitude)
            levelAmplitude = smoothedAmplitude
        } else {
            rawAmplitude = 0
            levelAmplitude = 0
        }

        let reduceMotion = Self.reducesMotion
        if drawsVoiceDots {
            drawVoiceDots(rawLevel: rawAmplitude, smoothedLevel: levelAmplitude,
                          elapsed: elapsed, reduceMotion: reduceMotion, in: contentView)
            return
        }
        if barLevels.count != barLayers.count {
            barLevels = Array(repeating: (amplitude: 1 / 11, opacity: 0.85), count: barLayers.count)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, bar) in barLayers.enumerated() {
            let m = IndicatorWaveformDynamics.standingWeight(index: i, count: barLayers.count)
            let level: (amplitude: CGFloat, opacity: CGFloat)
            switch waveformAnimationMode {
            case .level:
                // Audio levels are already smoothed; draw them directly.
                level = (levelAmplitude * m, 0.85)
            case .waiting, .processing:
                // Synthetic bars ease toward their target so a mode change
                // (live speech -> processing) settles instead of jumping;
                // Reduce Motion draws the target itself.
                level = IndicatorWaveformDynamics.syntheticBarStep(
                    waveformAnimationMode == .waiting ? .waiting : .processing,
                    index: i, count: barLayers.count, elapsed: elapsed, reduceMotion: reduceMotion,
                    current: barLevels[i])
            }
            barLevels[i] = level
            bar.opacity = Float(level.opacity)
            bar.frame = standingWaveformFrame(
                index: i, count: barLayers.count, amplitude: level.amplitude, bounds: contentView.bounds)
        }
        CATransaction.commit()
    }

    /// Plain dictation's dots: blue while the microphone hears speech, a white
    /// breath while it opens, and a white shimmer while the text is produced.
    /// A light accent draws all three in near-black ink instead.
    private func drawVoiceDots(rawLevel: CGFloat, smoothedLevel: CGFloat,
                               elapsed: CGFloat, reduceMotion: Bool, in contentView: NSView) {
        if waveformAnimationMode == .level && !reduceMotion {
            voiceDotHistory.record(rawLevel)
        }
        // Follow the pill's on-screen width while it eases between hold and hands-free.
        let bounds = contentView.layer?.presentation()?.bounds ?? contentView.bounds
        let targetOffset = targetVoiceDotOffsetX
        var offsetX = targetOffset
        if !reduceMotion, let shown = shownVoiceDotOffsetX {
            let next = IndicatorWaveformDynamics.approach(shown, targetOffset)
            if abs(next - targetOffset) > 0.1 { offsetX = next }
        }
        shownVoiceDotOffsetX = offsetX
        let dotBounds = bounds.offsetBy(dx: offsetX, dy: 0)
        let count = barLayers.count
        let ink = markPalette.foreground.cgColor
        let voice = markPalette.voice.cgColor
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, dot) in barLayers.enumerated() {
            let mode: IndicatorWaveformDynamics.VoiceDotMode
            let stepRate: CGFloat
            switch waveformAnimationMode {
            case .waiting:
                mode = .waiting
                stepRate = IndicatorWaveformDynamics.approachRate
            case .processing:
                mode = .processing
                stepRate = IndicatorWaveformDynamics.approachRate
            case .level:
                if reduceMotion {
                    mode = .live(smoothedLevel)
                    stepRate = IndicatorWaveformDynamics.approachRate
                } else {
                    mode = .liveSample(voiceDotHistory.level(at: i, visibleCount: count))
                    stepRate = IndicatorWaveformDynamics.scrollingApproachRate
                }
            }
            let step = IndicatorWaveformDynamics.voiceDotStep(
                mode: mode, index: i, count: count, elapsed: elapsed, reduceMotion: reduceMotion,
                current: (dot.frame.height, CGFloat(dot.opacity)), rate: stepRate, silentOpacity: silentDotOpacity)
            dot.backgroundColor = step.voiced ? voice : ink
            dot.opacity = Float(step.opacity)
            dot.frame = IndicatorWaveformDynamics.dotFrame(index: i, count: count, height: step.height, bounds: dotBounds)
        }
        CATransaction.commit()
    }


    /// The rect that should respond to pointer input right now. Classic style
    /// uses the full panel; shortcut-pill limits interaction to the visible
    /// resting grip, expanding to the label pill + mic capsule only while hovered.
    func pointerInteractiveRect(in bounds: NSRect) -> NSRect {
        if isShowingLoading { return bounds }
        // Cache: hit-testing runs on the pointer hot path; reading + decoding
        // config from disk per event would add avoidable main-thread latency.
        let config = lastLoadedConfig ?? configStore.loadForReading()
        guard state == .idle, config.indicatorHoverStyle == .shortcutPill else { return bounds }
        let placement = idleHoverPlacement(for: config.indicatorAnchor)
        if isHovered {
            let (pill, _, _, _) = shortcutPillHoverFrame(
                placement: placement,
                frameSize: bounds.size,
                config: config
            )
            return pill.insetBy(dx: -6, dy: -6).intersection(bounds)
        }
        return idleRestingHandleFrame(placement: placement, frameSize: bounds.size)
            .insetBy(dx: -6, dy: -6)
            .intersection(bounds)
    }

    /// Unified hover pill for `IndicatorHoverStyle.shortcutPill`: the classic
    /// stadium shape (icon + text in one rounded rectangle), popping
    /// bottom-to-top from the resting grip instead of left-to-right.
    private func shortcutPillHoverFrame(
        placement: IdleHoverPlacement,
        frameSize: NSSize,
        config: AppConfig
    ) -> (pill: CGRect, title: String, font: NSFont, textWidth: CGFloat) {
        let title = config.dictationStartPrompt
        let font = AppFonts.font(size: 13, weight: .regular)
        let textWidth = ceil((title as NSString).size(withAttributes: [.font: font]).width) + 4
        let pad: CGFloat = 14
        let gap: CGFloat = 6
        let iconW: CGFloat = 15
        let pillW = pad + iconW + gap + textWidth + pad
        let pillH: CGFloat = 30
        let handle = idleRestingHandleFrame(placement: placement, frameSize: frameSize)
        let pill: CGRect
        switch placement {
        case .above:
            // Grip at the canvas bottom; the pill grows upward from its baseline.
            pill = CGRect(x: handle.midX - pillW / 2, y: handle.minY, width: pillW, height: pillH)
        case .below:
            pill = CGRect(x: handle.midX - pillW / 2, y: handle.maxY - pillH, width: pillW, height: pillH)
        case .leading:
            // Grip sits at the canvas's trailing edge; pop leftward from it.
            pill = CGRect(x: handle.maxX - pillW, y: handle.midY - pillH / 2, width: pillW, height: pillH)
        case .trailing:
            // Grip sits at the leading edge; pop rightward from it.
            pill = CGRect(x: handle.minX, y: handle.midY - pillH / 2, width: pillW, height: pillH)
        }
        return (pill, title, font, textWidth)
    }

    /// Shortcut-pill chrome belongs to the idle presentation only. Every
    /// non-idle path (transcribing, loading, warning, automation cursor) must
    /// clear it or the grip/label lingers on top of those overlays.
    private func hideShortcutPillChrome() {
        idleShortcutPillView?.isHidden = true
        idleIconBackgroundLayer?.isHidden = true
    }

    /// Idle layout for `IndicatorHoverStyle.shortcutPill`: the resting state is a
    /// thin grip handle; on hover the mic capsule and an adjacent rounded label
    /// pill appear without resizing the window.
    private func layoutShortcutPillIdle(frameSize: NSSize, config: AppConfig) {
        // Transparent host: only the resting grip or the unified hover pill
        // draws. The classic canvas chrome would paint the whole area as a blob.
        tintLayer?.isHidden = true
        glassView?.isHidden = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentView?.layer?.borderWidth = 0
        contentView?.layer?.backgroundColor = NSColor.clear.cgColor
        CATransaction.commit()
        wandIconView?.isHidden = true
        quillIconView?.isHidden = true
        iconLabel?.isHidden = true
        idleShortcutPillView?.isHidden = true

        let placement = idleHoverPlacement(for: config.indicatorAnchor)
        let (pillFrame, title, font, textWidth) = shortcutPillHoverFrame(
            placement: placement,
            frameSize: frameSize,
            config: config
        )
        let restingHandle = idleRestingHandleFrame(
            placement: placement,
            frameSize: frameSize
        )

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        idleIconBackgroundLayer?.isHidden = false
        idleIconBackgroundLayer?.backgroundColor = isHovered
            ? NSColor.colorWith(hex: 0x111111, alpha: 1).cgColor
            : NSColor.colorWith(hex: 0x696969, alpha: 0.82).cgColor
        idleIconBackgroundLayer?.borderWidth = isHovered ? 1 : 0
        idleIconBackgroundLayer?.frame = isHovered ? pillFrame : restingHandle
        idleIconBackgroundLayer?.cornerRadius = isHovered ? pillFrame.height / 2 : 5
        CATransaction.commit()

        let iconSize = NSSize(width: 15, height: 15)
        micIconView?.isHidden = !isHovered
        if let mic = micIconView {
            mic.alphaValue = 1
            mic.frame = NSRect(
                x: pillFrame.minX + 14,
                y: pillFrame.midY - iconSize.height / 2,
                width: iconSize.width,
                height: iconSize.height
            )
        }

        if let textLabel {
            textLabel.stringValue = title
            textLabel.font = font
            textLabel.textColor = .white.withAlphaComponent(0.88)
            textLabel.alignment = .left
            textLabel.isHidden = !isHovered
            textLabel.alphaValue = isHovered ? 1 : 0
            let textHeight = ceil(textLabel.intrinsicContentSize.height)
            textLabel.frame = NSRect(
                x: pillFrame.minX + 14 + 15 + 6,
                y: pillFrame.midY - textHeight / 2,
                width: textWidth,
                height: textHeight
            )
        }
    }

    /// `resizeDuration` eases the fill with a shrinking pill instead of snapping it.
    private func applyGlassState(_ state: DictationState, frameSize: NSSize, config: AppConfig,
                                 resizeDuration: TimeInterval = 0) {
        let radius = frameSize.height / 2
        let themeHex = config.recordingColorHex

        // Plain dictation and the Classic idle pill are a solid accent surface.
        // Other recordings show a translucent accent; everything else frosted glass.
        let isSolid = usesSolidSurface(state, config: config)
        glassView?.isHidden = isSolid || state == .recording
        glassView?.frame = NSRect(origin: .zero, size: frameSize)
        glassView?.layer?.cornerRadius = radius
        glassView?.layer?.masksToBounds = true

        let tintAlpha: CGFloat
        let tintHex: String
        switch state {
        case _ where isSolid:
            tintAlpha = 1
            tintHex = themeHex
        case .idle:
            tintAlpha = isHovered ? 0.72 : 0.44
            tintHex = "1e1e2e"
        case .preparing, .transcribing:
            tintAlpha = 0.62
            tintHex = "1e1e2e"
        case .recording:
            tintAlpha = 0.85
            tintHex = themeHex
        }
        tintLayer?.isHidden = false
        tintLayer?.backgroundColor = isSolid
            ? RecordingIndicatorColors.forHex(themeHex).surface.cgColor
            : NSColor.colorWith(hexString: tintHex, alpha: tintAlpha).cgColor
        applyTintLayerGeometry(size: frameSize, radius: radius, duration: resizeDuration)

        let iconSize = NSSize(width: 18, height: 18)

        switch state {
        case .idle:
            // The solid Classic pill draws its mark in the accent's readable ink;
            // the shortcut pill's mark sits on its own dark capsule.
            micIconView?.contentTintColor = isSolid ? markPalette.foreground : .white
            if config.indicatorHoverStyle == .shortcutPill {
                layoutShortcutPillIdle(frameSize: frameSize, config: config)
                return
            }
            idleShortcutPillView?.isHidden = true
            idleIconBackgroundLayer?.isHidden = true
            // Mic symbol centred (or left-aligned when hovered beside text).
            wandIconView?.isHidden = true
            quillIconView?.isHidden = true
            iconLabel?.isHidden = true
            micIconView?.isHidden = false
            if let mic = micIconView {
                mic.alphaValue = 1
                if isHovered {
                    mic.frame = NSRect(
                        x: Self.idleHoverLeadingPadding,
                        y: (frameSize.height - Self.idleHoverIconSize) / 2,
                        width: Self.idleHoverIconSize,
                        height: Self.idleHoverIconSize
                    )
                    if let textLabel {
                        let textHeight: CGFloat = 16
                        textLabel.frame = NSRect(
                            x: Self.idleHoverTextX,
                            y: floor((frameSize.height - textHeight) / 2),
                            width: max(0, frameSize.width - Self.idleHoverTextX - Self.idleHoverTrailingPadding),
                            height: textHeight
                        )
                    }
                } else {
                    let showsHotkey = config.showHotkeyOnFloatingIndicator
                    let compactIconSize = NSSize(width: 14, height: 14)
                    let iconX = showsHotkey
                        ? CGFloat(6)
                        : floor((frameSize.width - compactIconSize.width) / 2)
                    mic.frame = NSRect(
                        x: iconX,
                        y: floor((frameSize.height - compactIconSize.height) / 2),
                        width: compactIconSize.width,
                        height: compactIconSize.height
                    )
                    if let textLabel, showsHotkey {
                        textLabel.stringValue = MenuBarIconRenderer.hotkeyCueLabel(
                            for: config.dictationHotkey
                        )
                        textLabel.font = NSFont.monospacedSystemFont(ofSize: 8, weight: .semibold)
                        textLabel.textColor = markPalette.foreground.withAlphaComponent(idleHotkeyCueOpacity)
                        textLabel.alignment = .center
                        textLabel.isHidden = false
                        textLabel.alphaValue = 1
                        textLabel.frame = NSRect(x: 21, y: 7, width: 18, height: 13)
                    } else {
                        textLabel?.isHidden = true
                        textLabel?.alphaValue = 0
                    }
                }
            }

        case .recording:
            hideShortcutPillChrome()
            // Waveform bars replace mic icon during recording.
            wandIconView?.isHidden = true
            quillIconView?.isHidden = true
            // Meetings have explicit controls; held plain dictation has none.
            iconLabel?.isHidden = isMeetingRecording || !recordingShowsControls
            micIconView?.isHidden = true

        case .transcribing:
            micIconView?.isHidden = true
            if compactTranscribing {
                // The processing bars are the only content; the cancel glyph
                // is dissolving and must stay in the view until it finishes.
                wandIconView?.isHidden = true
                quillIconView?.isHidden = true
                return
            }
            // Quill uses its feather mark plus a compact spinner while keeping the
            // dictated instruction visible. Other transcribing states keep the wand.
            iconLabel?.isHidden = true
            if instructionTranscriptText != nil {
                wandIconView?.isHidden = instructionTranscriptShowsProgress
                quillIconView?.isHidden = !instructionTranscriptShowsProgress
                layoutInstructionTranscript(in: frameSize, animated: false)
                return
            }
            quillIconView?.isHidden = true
            wandIconView?.isHidden = false
            if let wand = wandIconView {
                let gap: CGFloat = 6
                let horizontalPadding: CGFloat = 14
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: AppFonts.font(size: 11, weight: .regular)
                ]
                let measuredTextW = max(
                    ceil((transcribingTitle as NSString).size(withAttributes: attrs).width),
                    ceil(textLabel?.intrinsicContentSize.width ?? 0)
                ) + 8
                let availableTextW = max(0, frameSize.width - iconSize.width - gap - (horizontalPadding * 2))
                let textW = min(measuredTextW, availableTextW)
                let totalW = iconSize.width + gap + textW
                let startX = (frameSize.width - totalW) / 2
                wand.frame = NSRect(x: startX, y: (frameSize.height - iconSize.height) / 2,
                                    width: iconSize.width, height: iconSize.height)
                // Reposition text label to sit right of the wand.
                let textH = max(16, ceil(textLabel?.intrinsicContentSize.height ?? 16))
                textLabel?.frame = NSRect(x: startX + iconSize.width + gap,
                                          y: (frameSize.height - textH) / 2,
                                          width: textW, height: textH)
                textLabel?.isHidden = false
                textLabel?.alphaValue = 1
            }

        case .preparing:
            wandIconView?.isHidden = true
            quillIconView?.isHidden = true
            iconLabel?.isHidden = true
            micIconView?.isHidden = true
            if showsMicrophoneStartupLabel, let textLabel {
                textLabel.isHidden = false
                textLabel.alphaValue = 1
                textLabel.stringValue = "Connecting…"
                textLabel.alignment = .center
                textLabel.font = AppFonts.font(size: 11, weight: .regular)
                textLabel.frame = NSRect(x: 8, y: 3, width: frameSize.width - 16, height: 16)
                textLabel.toolTip = "Microphone startup is still pending. Click or press Escape to cancel."
                textLabel.setAccessibilityLabel(textLabel.toolTip)
            }
        }
    }

    private func configureTextLabelForTranscript(_ isTranscript: Bool) {
        guard let textLabel else { return }
        Self.configureTextLabel(textLabel, forTranscript: isTranscript)
    }

    private static func configureTextLabel(_ textLabel: NSTextField, forTranscript isTranscript: Bool) {
        textLabel.alignment = .left
        if isTranscript {
            textLabel.font = AppFonts.font(size: 12, weight: .medium)
            textLabel.lineBreakMode = .byWordWrapping
            textLabel.maximumNumberOfLines = 0
            textLabel.usesSingleLineMode = false
            textLabel.cell?.wraps = true
            textLabel.cell?.isScrollable = false
        } else {
            textLabel.font = AppFonts.font(size: 11, weight: .regular)
            textLabel.lineBreakMode = .byTruncatingTail
            textLabel.maximumNumberOfLines = 1
            textLabel.usesSingleLineMode = true
            textLabel.cell?.wraps = false
            textLabel.cell?.isScrollable = false
        }
    }

    private func layoutInstructionTranscript(in size: NSSize, animated: Bool) {
        guard let textLabel else { return }
        let leadingIcon = instructionTranscriptShowsProgress ? quillIconView : wandIconView
        guard let leadingIcon else { return }
        let iconSize = NSSize(width: 18, height: 18)
        let gap: CGFloat = 8
        let horizontalPadding: CGFloat = 16
        let verticalPadding: CGFloat = 12
        let textX = horizontalPadding + iconSize.width + gap
        let spinnerSize: CGFloat = instructionTranscriptShowsProgress ? 14 : 0
        let spinnerGap: CGFloat = instructionTranscriptShowsProgress ? 8 : 0
        let textWidth = max(
            40,
            size.width - textX - horizontalPadding - spinnerGap - spinnerSize
        )
        let textHeight = max(16, size.height - (verticalPadding * 2))
        let textFrame = NSRect(
            x: textX,
            y: floor((size.height - textHeight) / 2),
            width: textWidth,
            height: textHeight
        )
        let iconFrame = NSRect(
            x: horizontalPadding,
            y: floor(size.height - verticalPadding - iconSize.height),
            width: iconSize.width,
            height: iconSize.height
        )

        wandIconView?.isHidden = instructionTranscriptShowsProgress
        quillIconView?.isHidden = !instructionTranscriptShowsProgress
        leadingIcon.isHidden = false
        textLabel.isHidden = false
        if instructionTranscriptShowsProgress, let contentView {
            ensureLoadingSpinner(in: contentView)
            loadingSpinner?.frame = NSRect(
                x: size.width - horizontalPadding - spinnerSize,
                y: floor((size.height - spinnerSize) / 2),
                width: spinnerSize,
                height: spinnerSize
            )
            loadingSpinner?.isHidden = false
            loadingSpinner?.startAnimation(nil)
        } else {
            hideInstructionProgress()
        }
        if animated {
            leadingIcon.animator().alphaValue = 1
            leadingIcon.animator().frame = iconFrame
            textLabel.animator().alphaValue = 1
            textLabel.animator().frame = textFrame
        } else {
            leadingIcon.alphaValue = 1
            leadingIcon.frame = iconFrame
            textLabel.alphaValue = 1
            textLabel.frame = textFrame
        }
    }

    private func createPanel(config: AppConfig) {
        let panel = makePanel(frameForState(.idle, config: config))
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = false
        panel.isMovableByWindowBackground = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.collectionBehavior = [.canJoinAllApplications, .canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.leftMouseDownHandler = { [weak self] windowPoint in
            self?.meetingTranscriptPanel.handleClick(atWindowPoint: windowPoint) ?? false
        }

        let containerView = NSView(frame: NSRect(origin: .zero, size: panel.frame.size))
        containerView.wantsLayer = true

        let contentView = HoverIndicatorView(frame: containerView.bounds)
        contentView.owner = self
        contentView.wantsLayer = true
        contentView.layer?.cornerRadius = panel.frame.height / 2
        contentView.layer?.masksToBounds = false

        let iconLabel = NSTextField(labelWithString: "")
        iconLabel.alignment = .center
        iconLabel.font = NSFont.systemFont(ofSize: 14, weight: .bold)
        contentView.addSubview(iconLabel)

        let textLabel = NSTextField(labelWithString: "")
        textLabel.alignment = .left
        textLabel.font = AppFonts.font(size: 11, weight: .regular)
        Self.configureTextLabel(textLabel, forTranscript: false)
        contentView.addSubview(textLabel)

        containerView.addSubview(contentView)
        panel.contentView = containerView

        self.panel = panel
        self.containerView = containerView
        self.contentView = contentView
        self.iconLabel = iconLabel
        self.textLabel = textLabel

        setupGlassLayer(in: contentView, iconLabel: iconLabel, config: config)
    }

    private func exitComputerUseCursorMode(restoreFrame: Bool) {
        guard isComputerUseCursorMode else { return }
        isComputerUseCursorMode = false
        panel?.ignoresMouseEvents = false
        panel?.level = .floating
        if restoreFrame, let frame = computerUseCursorReturnFrame {
            panel?.setFrame(frame, display: true)
            contentView?.frame = NSRect(origin: .zero, size: frame.size)
        }
        computerUseCursorReturnFrame = nil
    }

    private static func cursorLabel(_ value: String?) -> String {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { return "" }
        if trimmed.count <= 24 { return trimmed }
        return String(trimmed.prefix(21)) + "..."
    }

    private static func computerUseCursorSize(label: String) -> NSSize {
        guard !label.isEmpty else {
            return NSSize(width: 36, height: 36)
        }
        let font = AppFonts.font(size: 11, weight: .semibold)
        let textWidth = ceil((label as NSString).size(withAttributes: [.font: font]).width)
        return NSSize(width: min(max(84, textWidth + 48), 190), height: 34)
    }

    private static func computerUseCursorFrame(
        forQuartzPoint point: CGPoint,
        size: NSSize,
        offsetFromTarget: Bool
    ) -> NSRect {
        let screen = NSScreen.screens.first { screen in
            let convertedY = screen.frame.maxY - point.y
            return point.x >= screen.frame.minX
                && point.x <= screen.frame.maxX
                && convertedY >= screen.frame.minY
                && convertedY <= screen.frame.maxY
        } ?? NSScreen.main

        guard let screen else {
            return NSRect(
                x: point.x - size.width / 2,
                y: point.y - size.height / 2,
                width: size.width,
                height: size.height
            )
        }

        let appKitPoint = CGPoint(x: point.x, y: screen.frame.maxY - point.y)
        let xOffset: CGFloat = offsetFromTarget ? 14 : 0
        let yOffset: CGFloat = offsetFromTarget ? 14 : 0
        let proposed = NSRect(
            x: appKitPoint.x - size.width / 2 + xOffset,
            y: appKitPoint.y - size.height / 2 - yOffset,
            width: size.width,
            height: size.height
        )
        let bounds = screen.visibleFrame.insetBy(dx: 4, dy: 4)
        return NSRect(
            x: min(max(proposed.minX, bounds.minX), bounds.maxX - size.width),
            y: min(max(proposed.minY, bounds.minY), bounds.maxY - size.height),
            width: size.width,
            height: size.height
        )
    }

    private func setupGlassLayer(in contentView: HoverIndicatorView, iconLabel: NSTextField, config: AppConfig) {
        // masksToBounds clips both the glass blur and the tint layer to the pill shape.
        // The panel's compositor-level shadow is unaffected.
        contentView.layer?.masksToBounds = true

        // NSVisualEffectView — frosted blur behind the pill.
        let vev = NSVisualEffectView(frame: contentView.bounds)
        vev.autoresizingMask = [.width, .height]
        vev.material = .hudWindow
        vev.blendingMode = .behindWindow
        vev.state = .active
        // Force dark appearance so the glass always looks dark regardless of
        // what's behind the pill (light windows, bright desktops, etc.).
        vev.appearance = NSAppearance(named: .darkAqua)
        vev.isHidden = true
        contentView.addSubview(vev, positioned: .below, relativeTo: iconLabel)
        glassView = vev

        // Dark Catppuccin Mocha tint over the blur — gives the pill a defined
        // dark glass presence rather than showing everything underneath.
        let tint = CALayer()
        tint.backgroundColor = NSColor.colorWith(hex: 0x1e1e2e, alpha: 0.44).cgColor
        tint.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
        tint.masksToBounds = false
        tint.cornerCurve = .continuous
        tint.isHidden = true
        contentView.layer?.insertSublayer(tint, at: 0)
        tintLayer = tint

        // Shortcut-pill hover style: adjacent label pill + mic capsule/handle.
        let shortcutPill = IdleShortcutPillView(frame: .zero)
        shortcutPill.wantsLayer = true
        shortcutPill.isHidden = true
        contentView.addSubview(shortcutPill)
        idleShortcutPillView = shortcutPill

        let iconBackground = CALayer()
        iconBackground.backgroundColor = NSColor.colorWith(hex: 0x111111, alpha: 1).cgColor
        iconBackground.borderColor = NSColor.white.withAlphaComponent(0.10).cgColor
        iconBackground.borderWidth = 1
        iconBackground.cornerCurve = .circular
        iconBackground.isHidden = true
        contentView.layer?.insertSublayer(iconBackground, above: tint)
        idleIconBackgroundLayer = iconBackground

        // Idle icon — uses the user's selected menu bar icon from config.
        // Falls back to waveform.badge.microphone if the configured icon can't be loaded.
        let idleImage = Self.idleIndicatorIcon(config: config)
        let micView = NSImageView(image: idleImage)
        micView.contentTintColor = .white
        micView.imageScaling = .scaleProportionallyDown
        micView.isHidden = true
        contentView.addSubview(micView)
        micIconView = micView

        // wand.and.sparkles — transcribing (animated).
        let wandConfig = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
        let wandImage = NSImage(systemSymbolName: "wand.and.sparkles", accessibilityDescription: nil)?
            .withSymbolConfiguration(wandConfig)
        let wandView = NSImageView(image: wandImage ?? NSImage())
        wandView.contentTintColor = .white
        wandView.imageScaling = .scaleProportionallyDown
        wandView.isHidden = true
        contentView.addSubview(wandView)
        wandIconView = wandView

        let quillView = NSImageView(image: QuillIcon.image())
        quillView.contentTintColor = .white
        quillView.imageScaling = .scaleProportionallyDown
        quillView.isHidden = true
        contentView.addSubview(quillView)
        quillIconView = quillView

    }

    private func applyTintLayerGeometry(size: NSSize, radius: CGFloat, duration: TimeInterval = 0) {
        CATransaction.begin()
        if duration > 0 {
            CATransaction.setAnimationDuration(duration)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeInEaseOut))
        } else {
            CATransaction.setDisableActions(true)
        }
        tintLayer?.frame = CGRect(origin: .zero, size: size)
        tintLayer?.cornerRadius = radius
        tintLayer?.cornerCurve = .continuous
        CATransaction.commit()
    }

    static func defaultIndicatorCenter(in visibleFrame: NSRect, idleSize: NSSize = NSSize(width: 44, height: 28)) -> CGPoint {
        anchorCenter(.midTrailing, in: visibleFrame, size: idleSize)
    }

    static func idlePositionCenter(
        for frame: NSRect,
        collapsedSize: NSSize = NSSize(width: 44, height: 28)
    ) -> CGPoint {
        CGPoint(x: frame.minX + collapsedSize.width / 2, y: frame.midY)
    }

    static func positionCenter(
        for frame: NSRect,
        preservesCollapsedLeftEdge: Bool,
        collapsedSize: NSSize = NSSize(width: 44, height: 28)
    ) -> CGPoint {
        guard preservesCollapsedLeftEdge else {
            return CGPoint(x: frame.midX, y: frame.midY)
        }
        return idlePositionCenter(for: frame, collapsedSize: collapsedSize)
    }

    static func customIdleFrame(
        positionCenter: CGPoint,
        size: NSSize,
        in visibleFrame: NSRect,
        collapsedSize: NSSize = NSSize(width: 44, height: 28)
    ) -> NSRect {
        let leftEdge = positionCenter.x - collapsedSize.width / 2
        let x = min(max(leftEdge, visibleFrame.minX), visibleFrame.maxX - size.width)
        let y = min(max(positionCenter.y - size.height / 2, visibleFrame.minY), visibleFrame.maxY - size.height)
        return NSRect(origin: CGPoint(x: x, y: y), size: size)
    }

    static func anchorCenter(_ anchor: IndicatorAnchor, in visibleFrame: NSRect, size: NSSize) -> CGPoint {
        let inset: CGFloat = 8
        let leadingX = visibleFrame.minX + size.width / 2 + inset
        let centerX = visibleFrame.midX
        let trailingX = visibleFrame.maxX - size.width / 2 - inset
        let topY = visibleFrame.maxY - size.height / 2 - inset
        let midY = visibleFrame.midY
        let bottomY = visibleFrame.minY + size.height / 2 + inset

        switch anchor {
        case .topLeading:
            return CGPoint(x: leadingX, y: topY)
        case .topCenter, .notch:
            return CGPoint(x: centerX, y: topY)
        case .topTrailing:
            return CGPoint(x: trailingX, y: topY)
        case .midLeading:
            return CGPoint(x: leadingX, y: midY)
        case .midTrailing:
            return CGPoint(x: trailingX, y: midY)
        case .bottomLeading:
            return CGPoint(x: leadingX, y: bottomY)
        case .bottomCenter:
            return CGPoint(x: centerX, y: bottomY)
        case .bottomTrailing:
            return CGPoint(x: trailingX, y: bottomY)
        case .custom:
            return defaultIndicatorCenter(in: visibleFrame, idleSize: size)
        }
    }

    static func isUsableIndicatorCenter(
        _ center: CGPoint,
        in visibleFrame: NSRect,
        size: NSSize
    ) -> Bool {
        let allowedRect = visibleFrame.insetBy(dx: size.width / 2, dy: size.height / 2)
        return allowedRect.contains(center)
    }

    static func visibleFrameForCustomIndicator(
        customPositionCenter: CGPoint?,
        indicatorFrame: NSRect?,
        savedPositionCenter: CGPoint?,
        availableVisibleFrames: [NSRect],
        fallback: NSRect
    ) -> NSRect {
        if let customPositionCenter,
           let matchingFrame = availableVisibleFrames.first(where: { $0.contains(customPositionCenter) }) {
            return matchingFrame
        }

        if let indicatorFrame, !indicatorFrame.isEmpty {
            let matchingFrame = availableVisibleFrames
                .compactMap { visibleFrame -> (frame: NSRect, overlap: CGFloat)? in
                    let intersection = visibleFrame.intersection(indicatorFrame)
                    guard !intersection.isNull, !intersection.isEmpty else { return nil }
                    return (visibleFrame, intersection.width * intersection.height)
                }
                .max(by: { $0.overlap < $1.overlap })?
                .frame
            if let matchingFrame {
                return matchingFrame
            }
        }

        if let savedPositionCenter,
           let matchingFrame = availableVisibleFrames.first(where: { $0.contains(savedPositionCenter) }) {
            return matchingFrame
        }

        return fallback
    }

    private func frameForState(
        _ state: DictationState,
        config: AppConfig,
        customPositionCenter: CGPoint? = nil
    ) -> NSRect {
        guard let mainVisibleFrame = NSScreen.main?.visibleFrame else {
            return NSRect(x: 0, y: 0, width: 64, height: 28)
        }
        let screen: NSRect
        if config.indicatorAnchor == .custom {
            screen = Self.visibleFrameForCustomIndicator(
                customPositionCenter: customPositionCenter,
                indicatorFrame: indicatorScreenFrame,
                savedPositionCenter: config.indicatorOrigin.map { CGPoint(x: $0.x, y: $0.y) },
                availableVisibleFrames: NSScreen.screens.map(\.visibleFrame),
                fallback: mainVisibleFrame
            )
        } else {
            screen = mainVisibleFrame
        }
        let size: NSSize
        if overlapMeetingStatus != nil {
            size = hasDictationOverlap ? Self.dictationOverlapSize(for: Self.dictationOverlapText(state: state, insertionStopReason: insertionStopReason)) : NSSize(width: 220, height: 40)
        } else { switch state {
        case .idle:
            if config.indicatorHoverStyle == .shortcutPill {
                // Fixed canvas sized to the unified hover pill: the window never
                // resizes on hover, only child visibility changes.
                let (pill, _, _, _) = shortcutPillHoverFrame(
                    placement: idleHoverPlacement(for: config.indicatorAnchor),
                    frameSize: .zero,
                    config: config
                )
                size = NSSize(width: pill.width + 4, height: 40)
            } else {
                size = isHovered
                    ? Self.idleHoverPillSize(hotkeyLabel: config.dictationHotkey.label, screenWidth: screen.width, isToggle: config.isDictationCombinationToggle)
                    : NSSize(width: 44, height: 28)
            }
        case .preparing:
            if showsMicrophoneStartupLabel {
                size = NSSize(width: 116, height: 22)
            } else {
                size = isPlainDictation
                    ? Self.recordingPillSize(handsFree: isToggleDictation, insertionStopTitle: nil, cursorInsertionStopped: false)
                    : Self.waveformPillSize
            }
        case .recording:
            size = isPlainDictation || cursorInsertionStopped
                ? Self.recordingPillSize(
                    handsFree: isToggleDictation,
                    insertionStopTitle: insertionStopReason?.title,
                    cursorInsertionStopped: cursorInsertionStopped)
                : Self.waveformPillSize
        case .transcribing:
            hideShortcutPillChrome()
            if compactTranscribing {
                size = Self.recordingPillSize(handsFree: compactTranscribingHandsFree, insertionStopTitle: nil, cursorInsertionStopped: false)
            } else if let transcript = instructionTranscriptText {
                size = Self.instructionTranscriptPillSize(
                    transcript: transcript,
                    screen: screen,
                    showsProgress: instructionTranscriptShowsProgress
                )
            } else {
                size = Self.transcribingPillSize(title: transcribingTitle, screenWidth: screen.width)
            }
        } }

        // Idle hover expansion uses the saved collapsed position as its anchor,
        // so the left edge stays fixed instead of resizing around the midpoint.
        // The expanded pill remains draggable; savePosition converts its frame
        // back to the canonical collapsed center.
        if state == .idle, config.indicatorAnchor == .custom {
            let positionCenter: CGPoint
            if let saved = config.indicatorOrigin {
                positionCenter = CGPoint(x: saved.x, y: saved.y)
            } else if let currentFrame = indicatorScreenFrame, currentFrame.width > 0 {
                positionCenter = Self.idlePositionCenter(for: currentFrame)
            } else {
                positionCenter = Self.defaultIndicatorCenter(in: screen)
            }
            return Self.customIdleFrame(positionCenter: positionCenter, size: size, in: screen)
        }

        // Non-idle custom state transitions continue to resize around the
        // current on-screen center. Preset anchors always resolve from config.
        let center: CGPoint
        if config.indicatorAnchor == .custom, let customPositionCenter {
            // When dictation starts from the left-anchored hover pill, keep the
            // compact icon position rather than jumping to the hover midpoint.
            center = customPositionCenter
        } else if config.indicatorAnchor == .custom,
           let currentFrame = indicatorScreenFrame,
           currentFrame.width > 0 {
            center = CGPoint(x: currentFrame.midX, y: currentFrame.midY)
        } else {
            switch config.indicatorAnchor {
            case .custom:
                if let saved = config.indicatorOrigin,
                   Self.isUsableIndicatorCenter(CGPoint(x: saved.x, y: saved.y), in: screen, size: size) {
                    center = CGPoint(x: saved.x, y: saved.y)
                } else {
                    center = Self.defaultIndicatorCenter(in: screen, idleSize: size)
                }
            default:
                center = Self.anchorCenter(config.indicatorAnchor, in: screen, size: size)
            }
        }

        let x = min(max(center.x - size.width / 2, screen.minX), screen.maxX - size.width)
        let y = min(max(center.y - size.height / 2, screen.minY), screen.maxY - size.height)
        return NSRect(x: x, y: y, width: size.width, height: size.height)
    }


    // MARK: - Shortcut-pill hover (IndicatorHoverStyle.shortcutPill)

    private enum IdleHoverPlacement {
        case above, below, leading, trailing
    }

    private func idleHoverPlacement(for anchor: IndicatorAnchor) -> IdleHoverPlacement {
        switch anchor {
        case .topLeading, .topCenter, .topTrailing, .notch: return .below
        case .midLeading: return .trailing
        case .midTrailing: return .leading
        case .bottomLeading, .bottomCenter, .bottomTrailing, .custom: return .above
        }
    }

    private func idleRestingHandleFrame(
        placement: IdleHoverPlacement,
        frameSize: NSSize
    ) -> CGRect {
        let inset: CGFloat = 2
        switch placement {
        case .above: return CGRect(x: (frameSize.width - 30) / 2, y: inset, width: 30, height: 8)
        case .below: return CGRect(x: (frameSize.width - 30) / 2, y: frameSize.height - inset - 8, width: 30, height: 8)
        case .leading: return CGRect(x: frameSize.width - inset - 8, y: (frameSize.height - 30) / 2, width: 8, height: 30)
        case .trailing: return CGRect(x: inset, y: (frameSize.height - 30) / 2, width: 8, height: 30)
        }
    }

    private func animateIdleHoverPop() {
        let bounce = CAKeyframeAnimation(keyPath: "transform.translation.y")
        bounce.values = [0, 2, -0.5, 0]
        bounce.keyTimes = [0, 0.45, 0.75, 1]
        bounce.duration = 0.16
        bounce.timingFunctions = [
            CAMediaTimingFunction(name: .easeOut),
            CAMediaTimingFunction(name: .easeInEaseOut),
            CAMediaTimingFunction(name: .easeInEaseOut)
        ]
        idleIconBackgroundLayer?.add(bounce, forKey: "idle-hover-bounce")
        micIconView?.layer?.add(bounce, forKey: "idle-hover-bounce")
    }

    private func styleForState(_ state: DictationState, config: AppConfig) -> (background: NSColor, border: NSColor, icon: String, title: String, iconColor: NSColor, textColor: NSColor, alpha: CGFloat) {
        // The solid surface is fully opaque with a quieter border.
        let isSolid = usesSolidSurface(state, config: config)
        let border = NSColor.colorWith(hex: 0xFFFFFF, alpha: isSolid ? 0.14 : 0.16)
        switch state {
        case .idle:
            // The solid Classic pill draws its prompt in the accent's readable ink.
            let ink = isSolid ? markPalette.foreground.withAlphaComponent(idleHoverPromptOpacity) : .colorWith(hex: 0xFFFFFF, alpha: 0.75)
            return (
                .clear,
                isSolid ? border : .colorWith(hex: 0xFFFFFF, alpha: isHovered ? 0.14 : 0.22),
                "",
                isHovered ? config.dictationStartPrompt : "",
                ink,
                ink,
                isHovered || isSolid ? 1.0 : 0.90
            )
        case .preparing:
            return (.clear, border, "", "", .white, .white, 1.0)
        case .recording:
            return (
                .clear, border,
                isMeetingRecording ? "⏹" : "",
                isMeetingRecording ? "" : "",
                .white, .white, 1.0
            )
        case .transcribing:
            return (
                .clear, border,
                "", transcribingTitle,
                .white, .colorWith(hex: 0xFFFFFF, alpha: 0.82), 1.0
            )
        }
    }

    private func transitionDuration(from oldState: DictationState, to newState: DictationState, wasHovered: Bool, isHovered: Bool) -> TimeInterval {
        if oldState == .preparing, newState == .preparing, showsMicrophoneStartupLabel {
            // A slow startup grows its explanation in place of the waiting bars.
            return Self.reducesMotion ? 0 : 0.16
        }
        if newState == .preparing {
            return 0
        }
        if newState == .transcribing, compactTranscribing {
            // Only the controls dissolve; the pill keeps its recording width.
            return Self.controlFadeDuration
        }
        if oldState == .preparing, newState == .recording {
            return 0
        }
        if oldState == .idle, newState == .idle, wasHovered != isHovered {
            return isHovered ? 0.24 : 0.2
        }
        if oldState == .idle || newState == .idle {
            return 0.18
        }
        return 0.16
    }

    private func layoutLabels(iconLabel: NSTextField, textLabel: NSTextField, in size: NSSize, hasTitle: Bool, animated: Bool) {
        if !hasTitle {
            let iconSize = iconLabel.attributedStringValue.size()
            let iconWidth = max(26, ceil(iconSize.width) + 4)
            let iconHeight = max(18, ceil(iconSize.height))
            let iconFrame = NSRect(
                x: (size.width - iconWidth) / 2,
                y: (size.height - iconHeight) / 2,
                width: iconWidth,
                height: iconHeight
            )
            if animated {
                iconLabel.animator().frame = iconFrame
                textLabel.animator().alphaValue = 0
                textLabel.animator().frame = .zero
            } else {
                iconLabel.frame = iconFrame
                textLabel.alphaValue = 0
                textLabel.frame = .zero
            }
            return
        }

        let iconSize = iconLabel.attributedStringValue.size()
        let textSize = textLabel.attributedStringValue.size()
        let hasIcon = !iconLabel.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let gap: CGFloat = hasIcon ? 4 : 0
        let horizontalPadding: CGFloat = 12

        let iconWidth = hasIcon ? max(24, ceil(iconSize.width) + 2) : 0
        let iconHeight = max(18, ceil(iconSize.height))
        let availableTextWidth = max(0, size.width - (horizontalPadding * 2) - iconWidth - gap)
        // NSTextFieldCell includes drawing insets that attributed-string sizing
        // omits; short status labels such as "Done" must not lose their last letters.
        let measuredTextWidth = max(ceil(textSize.width) + 6, ceil(textLabel.cell?.cellSize.width ?? 0))
        let textWidth = min(measuredTextWidth, availableTextWidth)
        let textHeight = max(16, ceil(textSize.height))

        let totalWidth = iconWidth + gap + textWidth
        let originX = max((size.width - totalWidth) / 2, horizontalPadding)

        let iconFrame = NSRect(
            x: originX,
            y: (size.height - iconHeight) / 2,
            width: iconWidth,
            height: iconHeight
        )
        let textFrame = NSRect(
            x: originX + iconWidth + gap,
            y: (size.height - textHeight) / 2,
            width: textWidth,
            height: textHeight
        )
        if animated {
            iconLabel.animator().alphaValue = hasIcon ? 1 : 0
            iconLabel.animator().frame = iconFrame
            textLabel.animator().alphaValue = 1
            textLabel.animator().frame = textFrame
        } else {
            iconLabel.alphaValue = hasIcon ? 1 : 0
            iconLabel.frame = iconFrame
            textLabel.alphaValue = 1
            textLabel.frame = textFrame
        }
    }

    static func transcribingPillSizeForTesting(title: String, screenWidth: CGFloat) -> NSSize {
        transcribingPillSize(title: title, screenWidth: screenWidth)
    }

    private static let idleHoverLeadingPadding: CGFloat = 14
    private static let idleHoverIconSize: CGFloat = 18
    private static let idleHoverIconTextGap: CGFloat = 8
    private static let idleHoverTextX: CGFloat = idleHoverLeadingPadding + idleHoverIconSize + idleHoverIconTextGap
    private static let idleHoverTextInsetAllowance: CGFloat = 6
    private static let idleHoverTrailingPadding: CGFloat = 12

    static func idleHoverPillSize(hotkeyLabel: String, screenWidth: CGFloat, isToggle: Bool = false) -> NSSize {
        let title = "\(isToggle ? "Press" : "Hold") \(hotkeyLabel) to dictate"
        let font = AppFonts.font(size: 11, weight: .regular)
        let textWidth = ceil((title as NSString).size(withAttributes: [.font: font]).width)
        let preferredWidth = idleHoverTextX + textWidth + idleHoverTextInsetAllowance + idleHoverTrailingPadding
        let maxWidth = max(CGFloat(120), screenWidth - 32)
        return NSSize(width: min(preferredWidth, maxWidth), height: 36)
    }

    static func computerUseTranscriptPillSizeForTesting(
        transcript: String,
        screenWidth: CGFloat,
        screenHeight: CGFloat = 900
    ) -> NSSize {
        instructionTranscriptPillSize(
            transcript: transcript,
            screen: NSRect(x: 0, y: 0, width: screenWidth, height: screenHeight),
            showsProgress: false
        )
    }

    static func quillInstructionPillSizeForTesting(
        transcript: String,
        screenWidth: CGFloat,
        screenHeight: CGFloat = 900
    ) -> NSSize {
        instructionTranscriptPillSize(
            transcript: transcript,
            screen: NSRect(x: 0, y: 0, width: screenWidth, height: screenHeight),
            showsProgress: true
        )
    }

    static func computerUseTranscriptTextHeightsForTesting(
        transcript: String,
        screenWidth: CGFloat
    ) -> (allocated: CGFloat, required: CGFloat) {
        let normalized = normalizedInstructionTranscript(transcript)
        let size = computerUseTranscriptPillSizeForTesting(transcript: normalized, screenWidth: screenWidth)
        return (
            allocated: max(16, size.height - 24),
            required: transcriptTextFieldHeight(normalized, font: AppFonts.font(size: 12, weight: .medium), width: max(40, size.width - 58))
        )
    }

    static func quillInstructionTextHeightsForTesting(
        transcript: String,
        screenWidth: CGFloat,
        screenHeight: CGFloat = 900
    ) -> (allocated: CGFloat, required: CGFloat) {
        let normalized = normalizedInstructionTranscript(transcript)
        let size = quillInstructionPillSizeForTesting(
            transcript: normalized,
            screenWidth: screenWidth,
            screenHeight: screenHeight
        )
        let textWidth = max(40, size.width - 80)
        let font = AppFonts.font(size: 12, weight: .medium)
        return (
            allocated: max(16, size.height - 24),
            required: transcriptTextFieldHeight(normalized, font: font, width: textWidth)
        )
    }

    /// Plain dictation shares the standardized 76x22 capsule in both hold and
    /// hands-free modes. An insertion stop widens it to fit its notice.
    static func recordingPillSize(handsFree: Bool, insertionStopTitle: String?, cursorInsertionStopped: Bool) -> NSSize {
        guard cursorInsertionStopped else { return waveformPillSize }
        let textWidth = ((insertionStopTitle ?? "") as NSString).size(withAttributes: [.font: AppFonts.font(size: 11, weight: .medium)]).width
        return NSSize(width: ceil(textWidth) + 54, height: 22)
    }

    /// The five-bar pill kept by meetings, Quill and Computer Use.
    static let waveformPillSize = NSSize(width: 76, height: 22)

    /// The solid surface of plain dictation and the Classic idle pill: the
    /// recording colour, fully opaque and deepened just enough to keep white
    /// waveform dots, marks, and text readable at WCAG contrast on every
    /// preset. The Appearance previews draw it too.
    static func solidSurface(hex: String) -> NSColor {
        IndicatorWaveformDynamics.deepenedForWhiteInk(.colorWith(hexString: hex, alpha: 1))
    }

    private static func transcribingPillSize(title: String, screenWidth: CGFloat) -> NSSize {
        let font = AppFonts.font(size: 11, weight: .regular)
        let iconWidth: CGFloat = 18
        let gap: CGFloat = 6
        let horizontalPadding: CGFloat = 14
        let textWidth = ceil((title as NSString).size(withAttributes: [.font: font]).width) + 8
        let preferredWidth = horizontalPadding + iconWidth + gap + textWidth + horizontalPadding
        let minWidth = min(CGFloat(190), max(120, screenWidth - 32))
        let maxWidth = max(minWidth, min(420, screenWidth - 32))
        return NSSize(width: min(max(preferredWidth, minWidth), maxWidth), height: 32)
    }

    private static func instructionTranscriptPillSize(
        transcript: String,
        screen: NSRect,
        showsProgress: Bool
    ) -> NSSize {
        let normalized = normalizedInstructionTranscript(transcript)
        let font = AppFonts.font(size: 12, weight: .medium)
        let iconWidth: CGFloat = 18
        let gap: CGFloat = 8
        let horizontalPadding: CGFloat = 16
        let verticalPadding: CGFloat = 12
        let progressWidth: CGFloat = showsProgress ? 22 : 0
        let chromeWidth = horizontalPadding + iconWidth + gap + progressWidth + horizontalPadding
        let minWidth = min(CGFloat(280), max(160, screen.width - 48))
        let maxWidth = max(minWidth, min(720, screen.width - 48))
        // NSTextFieldCell reserves a little more horizontal drawing room than
        // NSString reports. Account for it before deciding that a
        // prompt fits on one line; otherwise the cell wraps the final word even
        // when the pill still has room available.
        let textFieldInsetAllowance: CGFloat = 6
        let singleLineTextWidth = ceil(
            (normalized as NSString).size(withAttributes: [.font: font]).width
        ) + textFieldInsetAllowance
        let preferredWidth = min(maxWidth, max(minWidth, chromeWidth + singleLineTextWidth))
        let textWidth = max(40, preferredWidth - chromeWidth)
        // CUA and Quill keep the spoken instruction visible while the model works.
        // Measure that text through the same AppKit cell used to render it: the
        // NSString bounding box can disagree with NSTextField at word-wrap
        // boundaries and leave the final rendered line outside the label frame.
        let textHeight = transcriptTextFieldHeight(normalized, font: font, width: textWidth)
        let maxHeight = max(CGFloat(56), screen.height - 48)
        let preferredHeight = max(CGFloat(44), ceil(textHeight) + (verticalPadding * 2))
        return NSSize(width: preferredWidth, height: min(preferredHeight, maxHeight))
    }

    private static func transcriptTextFieldHeight(
        _ text: String,
        font: NSFont,
        width: CGFloat
    ) -> CGFloat {
        let cell = NSTextFieldCell(textCell: text)
        cell.font = font
        cell.lineBreakMode = .byWordWrapping
        cell.usesSingleLineMode = false
        cell.wraps = true
        cell.isScrollable = false
        let size = cell.cellSize(
            forBounds: NSRect(x: 0, y: 0, width: width, height: 100_000)
        )
        return max(16, ceil(size.height))
    }

    private static func normalizedInstructionTranscript(_ transcript: String) -> String {
        transcript
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private func pointerIsInsidePanel() -> Bool {
        guard let panel, let contentView else { return false }
        // Shortcut-pill's transparent canvas is larger than its visible grip.
        // Use the same region as hit testing and tracking, in screen coordinates.
        let interactiveRect = pointerInteractiveRect(in: contentView.bounds)
        let windowRect = contentView.convert(interactiveRect, to: nil)
        return panel.convertToScreen(windowRect).contains(pointerLocation())
    }
}

private extension NSColor {
    static func colorWith(hex: Int, alpha: CGFloat) -> NSColor {
        NSColor(
            red: CGFloat((hex >> 16) & 0xFF) / 255.0,
            green: CGFloat((hex >> 8) & 0xFF) / 255.0,
            blue: CGFloat(hex & 0xFF) / 255.0,
            alpha: alpha
        )
    }

    static func colorWith(hexString: String, alpha: CGFloat = 1.0) -> NSColor {
        var h = hexString.trimmingCharacters(in: .whitespacesAndNewlines)
        h = h.hasPrefix("#") ? String(h.dropFirst()) : h
        guard h.count == 6, let value = UInt64(h, radix: 16) else {
            return .colorWith(hex: 0x1e1e2e, alpha: alpha)
        }
        return .colorWith(hex: Int(value), alpha: alpha)
    }
}
