import AppKit
import QuartzCore
import Foundation
import MuesliCore
import os

@MainActor
final class MeetingNotificationController {
    private static let logger = Logger(subsystem: "com.muesli.native", category: "MeetingNotification")

    private let presentPanel: (NSPanel) -> Void

    init(presentPanel: @escaping (NSPanel) -> Void = { $0.orderFrontRegardless() }) {
        self.presentPanel = presentPanel
    }

    private var panel: NSPanel?
    private var dismissTimer: Timer?
    private var progressLayer: CALayer?
    private var dismissDeadline: Date?
    private var remainingDismissDuration: TimeInterval = 0
    private var isDismissPaused = false
    private var onStartRecording: (() -> Void)?
    private var onJoinAndRecord: (() -> Void)?
    private var onJoinOnly: (() -> Void)?
    private var onDismiss: (() -> Void)?
    private var onAutoDismiss: (() -> Void)?
    private var splitButtonAlternatives: [MeetingJoinDefaultAction] = []
    private var splitButtonActionLabels: [MeetingJoinDefaultAction: String] = [:]
    private(set) var isVisible = false
    private(set) var currentPromptID: String?
    private(set) var shownAt: Date?

    private static let dismissDuration: TimeInterval = 15

    /// Fixed geometry for the split button, so swapping which action is armed never
    /// reflows the card. `splitButtonLabelFits` guards the assumption in tests.
    static let splitButtonWidth: CGFloat = 126
    static let splitButtonFont = AppFonts.font(size: 11, weight: .medium)

    static func splitButtonLabelFits(_ label: String, horizontalPadding: CGFloat = 12) -> Bool {
        let labelWidth = (label as NSString).size(withAttributes: [.font: splitButtonFont]).width
        return labelWidth + horizontalPadding <= splitButtonWidth
    }

    static func singleActionTextWidth(
        cardWidth: CGFloat,
        textX: CGFloat,
        buttonWidth: CGFloat = 126,
        trailingInset: CGFloat = 12,
        spacing: CGFloat = 8
    ) -> CGFloat {
        max(0, cardWidth - trailingInset - buttonWidth - spacing - textX)
    }

    static func singleActionCardWidth(
        requiredTextWidth: CGFloat,
        textX: CGFloat,
        buttonWidth: CGFloat = 126,
        trailingInset: CGFloat = 12,
        spacing: CGFloat = 8,
        minimumWidth: CGFloat = 344,
        maximumWidth: CGFloat = 420
    ) -> CGFloat {
        let requiredWidth = ceil(textX + requiredTextWidth + spacing + buttonWidth + trailingInset)
        return min(maximumWidth, max(minimumWidth, requiredWidth))
    }

    enum NotificationTone {
        case standard
        case error
    }

    private static let errorTintColor = NSColor(red: 0.94, green: 0.33, blue: 0.31, alpha: 1.0)
    private static let errorButtonColor = NSColor(red: 0.79, green: 0.20, blue: 0.20, alpha: 1.0)

    @discardableResult
    func showCompletion(_ notification: PendingMeetingCompletionNotification, atNotch: Bool,
                        expandedNotchFrame: CGRect? = nil, onViewNotes: @escaping (Int64) -> Void, onClose: @escaping () -> Void) -> Bool {
        if let summaryError = notification.summaryError?.trimmingCharacters(in: .whitespacesAndNewlines),
           !summaryError.isEmpty {
            let errorIcon = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Summary failed")
            return show(
                title: "Summary failed",
                subtitle: summaryError,
                actionLabel: "View Notes",
                opensFromBody: true,
                atNotch: atNotch,
                expandedNotchFrame: expandedNotchFrame,
                icon: errorIcon,
                tone: .error,
                onStartRecording: { onViewNotes(notification.meetingID) },
                onClose: onClose
            )
        }
        return show(title: "Transcription complete", subtitle: notification.title, actionLabel: "View Notes",
             atNotch: atNotch, expandedNotchFrame: expandedNotchFrame, icon: atNotch ? NSImage(systemSymbolName: "doc.text", accessibilityDescription: nil) : nil,
             onStartRecording: { onViewNotes(notification.meetingID) }, onClose: onClose)
    }

    @discardableResult
    func show(
        promptID: String? = nil,
        title: String,
        subtitle: String,
        actionLabel: String = "Start Transcribing",
        opensFromBody: Bool = false,
        meetingURL: URL? = nil,
        preferredScreen: NSScreen? = nil,
        atNotch: Bool = false,
        expandedNotchFrame: CGRect? = nil,
        platform explicitPlatform: MeetingPlatform? = nil,
        icon explicitIcon: NSImage? = nil,
        tone: NotificationTone = .standard,
        dismissAfter: TimeInterval? = nil,
        defaultAction: MeetingJoinDefaultAction = .fallback,
        actionLabels: [MeetingJoinDefaultAction: String] = [:],
        onStartRecording: @escaping () -> Void,
        onJoinAndRecord: (() -> Void)? = nil,
        onJoinOnly: (() -> Void)? = nil,
        onDismiss: (() -> Void)? = nil,
        onAutoDismiss: (() -> Void)? = nil,
        onClose: (() -> Void)? = nil
    ) -> Bool {
        // Nil out onClose before close() so the old panel's teardown
        // doesn't fire its callback (e.g. resetting isShowingCalendarNotification).
        self.onClose = nil
        close()

        let duration = dismissAfter ?? (atNotch ? 30 : Self.dismissDuration)
        self.onStartRecording = onStartRecording
        self.onJoinAndRecord = onJoinAndRecord
        self.onJoinOnly = onJoinOnly
        self.onDismiss = onDismiss
        self.onAutoDismiss = onAutoDismiss

        let hasJoinAndRecord = meetingURL != nil && onJoinAndRecord != nil
        let hasJoinOnly = meetingURL != nil && onJoinOnly != nil
        let armedAction = defaultAction.resolved(hasJoinAndRecord: hasJoinAndRecord, hasJoinOnly: hasJoinOnly)
        splitButtonAlternatives = defaultAction.availableAlternatives(
            hasJoinAndRecord: hasJoinAndRecord,
            hasJoinOnly: hasJoinOnly
        )
        splitButtonActionLabels = actionLabels
        let platform = explicitPlatform ?? meetingURL.flatMap { MeetingPlatform.detect(from: $0) }
        let platformIcon = explicitIcon ?? platform?.loadIcon()
        let frame: NSRect
        let contentView: HoverAwareView
        if atNotch, let screen = preferredScreen ?? NSScreen.main ?? screenForMouse() ?? NSScreen.screens.first,
           let geometry = NotchIndicatorController.geometry(for: screen) {
            let prompt = notchPrompt(title: title, subtitle: subtitle, icon: platformIcon, actionLabel: actionLabel, tone: tone)
            let size = prompt.bounds.size
            let top = geometry.cutout.width > 0 ? geometry.cutout.minY : min(geometry.cutout.minY, screen.visibleFrame.maxY)
            var promptFrame = CGRect(x: geometry.expandedOriginX(width: size.width, in: screen.frame),
                           y: top - size.height, width: size.width, height: size.height)
            if let expandedNotchFrame, promptFrame.intersects(expandedNotchFrame) {
                promptFrame.origin.y = expandedNotchFrame.minY - size.height
            }
            frame = promptFrame
            contentView = prompt
        } else {
            guard let card = notificationCard(title: title, subtitle: subtitle, actionLabel: actionLabel,
                                              platformIcon: platformIcon, isExplicitIcon: explicitIcon != nil,
                                              preferredScreen: preferredScreen, armedAction: armedAction,
                                              opensFromBody: opensFromBody, tone: tone) else { return false }
            (frame, contentView) = card
        }
        contentView.onMouseEntered = { [weak self] in self?.pauseDismissCountdown() }
        contentView.onMouseExited = { [weak self] in self?.resumeDismissCountdown() }
        self.onClose = onClose

        let panel = NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .screenSaver
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = !atNotch
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.becomesKeyOnlyIfNeeded = true

        panel.contentView = contentView
        panel.alphaValue = 1
        presentPanel(panel)

        self.panel = panel
        isVisible = true
        currentPromptID = promptID
        shownAt = Date()
        Self.logger.notice(
            "notification_panel_shown promptID=\(promptID ?? "nil", privacy: .public) level=\(panel.level.rawValue) frame=\(NSStringFromRect(frame), privacy: .public)"
        )

        startDismissCountdown(duration: duration)
        return true
    }

    private func notificationCard(title: String, subtitle: String, actionLabel: String,
                                  platformIcon: NSImage?, isExplicitIcon: Bool, preferredScreen: NSScreen?,
                                  armedAction: MeetingJoinDefaultAction, opensFromBody: Bool,
                                  tone: NotificationTone = .standard) -> (CGRect, HoverAwareView)? {
        let hasJoinButton = !splitButtonAlternatives.isEmpty
        let iconSize: CGFloat = 26
        let closeButtonSize = NotificationDismissButton.size
        let leadingInset: CGFloat = 14
        let textX = leadingInset + (platformIcon == nil ? 0 : iconSize + 9)
        let titleFont = AppFonts.font(size: 13, weight: .semibold)
        let subtitleFont = AppFonts.font(size: 11)

        let minimumCardWidth: CGFloat = 344
        let cardWidth: CGFloat
        if hasJoinButton {
            cardWidth = minimumCardWidth
        } else {
            let titleWidth = (title as NSString).size(withAttributes: [.font: titleFont]).width
            let subtitleWidth = (subtitle as NSString).size(withAttributes: [.font: subtitleFont]).width
            cardWidth = Self.singleActionCardWidth(
                requiredTextWidth: max(titleWidth, subtitleWidth),
                textX: textX,
                minimumWidth: minimumCardWidth
            )
        }
        let cardHeight: CGFloat = 60
        let cardX = closeButtonSize / 2 + 1
        let topGutter = cardX
        let width = cardWidth + cardX
        let height = cardHeight + topGutter
        guard let cardFrame = verifiedNotificationFrame(preferredScreen: preferredScreen, width: width,
                                                       height: height, margin: 16) else { return nil }
        let contentView = HoverAwareView(frame: CGRect(origin: .zero, size: cardFrame.size))
        contentView.wantsLayer = true
        let cardView = NSView(frame: NSRect(x: cardX, y: 0, width: cardWidth, height: cardHeight))
        cardView.wantsLayer = true
        cardView.layer?.cornerRadius = 10
        cardView.layer?.masksToBounds = true
        cardView.layer?.backgroundColor = NSColor(red: 0.10, green: 0.10, blue: 0.12, alpha: 0.97).cgColor
        cardView.layer?.borderWidth = 1
        cardView.layer?.borderColor = (tone == .error
            ? Self.errorTintColor.withAlphaComponent(0.38)
            : NSColor.white.withAlphaComponent(0.10)).cgColor
        contentView.addSubview(cardView)

        addCountdownBar(to: cardView, tone: tone)

        let dismissButton = NotificationDismissButton.make(target: self, action: #selector(handleDismiss))
        dismissButton.frame = NSRect(
            x: cardX - closeButtonSize / 2,
            y: cardHeight + topGutter - closeButtonSize,
            width: closeButtonSize,
            height: closeButtonSize
        )
        contentView.addSubview(dismissButton)
        contentView.hoverFrames = [cardView.frame, dismissButton.frame]

        // Platform icon + text layout
        if let icon = platformIcon {
            let iconView = NSImageView(image: icon)
            if isExplicitIcon { iconView.contentTintColor = tone == .error ? Self.errorTintColor : .white }
            iconView.imageScaling = .scaleProportionallyUpOrDown
            iconView.frame = NSRect(x: leadingInset, y: (cardHeight - iconSize) / 2 + 1, width: iconSize, height: iconSize)
            cardView.addSubview(iconView)
        }

        // Title label
        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = titleFont
        titleLabel.textColor = .white
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.frame = NSRect(x: textX, y: 32, width: 144, height: 18)
        cardView.addSubview(titleLabel)

        // Subtitle label
        let subtitleLabel = NSTextField(labelWithString: subtitle)
        subtitleLabel.font = subtitleFont
        subtitleLabel.textColor = tone == .error
            ? NSColor.white.withAlphaComponent(0.72)
            : NSColor.white.withAlphaComponent(0.55)
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.toolTip = subtitle
        subtitleLabel.frame = NSRect(x: textX, y: 14, width: 144, height: 16)
        cardView.addSubview(subtitleLabel)

        if hasJoinButton {
            // Split button: the armed action (main) + chevron dropdown with the others
            let buttonWidth = Self.splitButtonWidth
            let chevronWidth: CGFloat = 24
            let totalWidth = buttonWidth + chevronWidth
            let buttonX = cardWidth - totalWidth - 12
            let textMaxX = buttonX - 8
            let greenColor = NSColor.muesliHex(MuesliTheme.joinActionHex)
            let greenDarker = NSColor.muesliHex(MuesliTheme.joinActionSecondaryHex)
            let joinInk = NSColor.muesliHex(MuesliTheme.darkInkHex)

            // Clamp text labels so they don't overlap the button
            titleLabel.frame.size.width = textMaxX - textX
            subtitleLabel.frame.size.width = textMaxX - textX

            // Main button for the user's default action
            let joinButton = NSButton(
                title: splitButtonActionLabels[armedAction] ?? armedAction.buttonLabel,
                target: self,
                action: Self.selector(for: armedAction)
            )
            joinButton.font = Self.splitButtonFont
            joinButton.frame = NSRect(x: buttonX, y: 15, width: buttonWidth, height: 30)
            joinButton.wantsLayer = true
            joinButton.layer?.backgroundColor = greenColor.cgColor
            joinButton.layer?.cornerRadius = 6
            joinButton.layer?.maskedCorners = [.layerMinXMinYCorner, .layerMinXMaxYCorner]
            joinButton.isBordered = false
            Self.applyTitleColor(joinInk, to: joinButton)
            cardView.addSubview(joinButton)

            // Chevron dropdown button
            let chevronButton = NSButton(title: "▾", target: self, action: #selector(handleChevronClick(_:)))
            chevronButton.font = .systemFont(ofSize: 9, weight: .medium)
            chevronButton.frame = NSRect(x: buttonX + buttonWidth, y: 15, width: chevronWidth, height: 30)
            chevronButton.wantsLayer = true
            chevronButton.layer?.backgroundColor = greenDarker.cgColor
            chevronButton.layer?.cornerRadius = 6
            chevronButton.layer?.maskedCorners = [.layerMaxXMinYCorner, .layerMaxXMaxYCorner]
            chevronButton.isBordered = false
            Self.applyTitleColor(joinInk, to: chevronButton)
            chevronButton.toolTip = splitButtonAlternatives.map { splitButtonActionLabels[$0] ?? $0.buttonLabel }.joined(separator: " · ")
            chevronButton.setAccessibilityLabel("More join options")
            cardView.addSubview(chevronButton)
        } else {
            // Single "Start Transcribing" button
            let buttonWidth: CGFloat = 126
            let buttonX = cardWidth - buttonWidth - 12
            let textWidth = Self.singleActionTextWidth(cardWidth: cardWidth, textX: textX, buttonWidth: buttonWidth)
            titleLabel.frame.size.width = textWidth
            subtitleLabel.frame.size.width = textWidth

            if opensFromBody {
                let bodyAction = NSButton(frame: NSRect(x: 0, y: 0, width: buttonX, height: cardHeight))
                bodyAction.isBordered = false
                bodyAction.isTransparent = true
                bodyAction.title = ""
                bodyAction.target = self
                bodyAction.action = #selector(handleStartRecording)
                bodyAction.setAccessibilityElement(false)
                cardView.addSubview(bodyAction)
            }
            let startButton = NSButton(title: actionLabel, target: self, action: #selector(handleStartRecording))
            startButton.font = AppFonts.font(size: 12, weight: .medium)
            startButton.frame = NSRect(x: buttonX, y: 15, width: buttonWidth, height: 30)
            startButton.wantsLayer = true
            // Both fills carry white text at >5:1 contrast on this dark card.
            startButton.layer?.backgroundColor = (tone == .error
                ? Self.errorButtonColor
                : NSColor.muesliHex(MuesliTheme.defaultAccentLightHex)).cgColor
            startButton.layer?.cornerRadius = 6
            startButton.isBordered = false
            Self.applyTitleColor(.white, to: startButton)
            cardView.addSubview(startButton)
        }

        return (cardFrame, contentView)
    }

    private func addCountdownBar(to view: NSView, inset: CGFloat = 0, height: CGFloat = 3, tone: NotificationTone = .standard) {
        // Countdown progress bar at bottom
        let progressBar = CALayer()
        progressBar.frame = CGRect(x: 0, y: 0, width: view.bounds.width - 2 * inset, height: height)
        progressBar.backgroundColor = (tone == .error
            ? Self.errorTintColor.withAlphaComponent(0.85)
            : NSColor(red: 0.3, green: 0.6, blue: 1.0, alpha: 0.8)).cgColor
        view.layer?.addSublayer(progressBar)
        self.progressLayer = progressBar

        progressBar.anchorPoint = CGPoint(x: 0, y: 0.5)
        progressBar.position = CGPoint(x: inset, y: height / 2)
    }

    private func notchPrompt(title: String, subtitle: String, icon: NSImage?, actionLabel: String,
                             tone: NotificationTone = .standard) -> HoverAwareView {
        let label = NSTextField(labelWithString: title)
        label.font = AppFonts.medium(12)
        label.textColor = .white
        label.sizeToFit()

        let start = NSButton(title: actionLabel, target: self, action: #selector(handleStartRecording))
        start.font = AppFonts.medium(11)
        start.isBordered = false
        start.sizeToFit()
        let buttonWidth = ceil(start.frame.width) + 16
        let width = 12 + 16 + 6 + label.frame.width + 14 + buttonWidth + 4 + NotificationDismissButton.size + 8
        let bounds = CGRect(x: 0, y: 0, width: width, height: 34)
        let view = HoverAwareView(frame: bounds)
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.black.cgColor
        view.layer?.cornerRadius = 12
        view.layer?.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        view.layer?.masksToBounds = true
        view.hoverFrames = [bounds]
        view.toolTip = subtitle.isEmpty ? title : "\(title) · \(subtitle)"

        let mark = NSImageView(frame: CGRect(x: 12, y: bounds.midY - 8, width: 16, height: 16))
        mark.image = icon ?? NSImage(systemSymbolName: "video.fill", accessibilityDescription: nil)
        mark.contentTintColor = mark.image?.isTemplate == true
            ? (tone == .error ? Self.errorTintColor : .white)
            : nil
        mark.imageScaling = .scaleProportionallyUpOrDown
        view.addSubview(mark)

        label.frame.origin = CGPoint(x: mark.frame.maxX + 6, y: floor(bounds.midY - label.frame.height / 2))
        label.toolTip = view.toolTip
        label.setAccessibilityLabel(view.toolTip)
        view.addSubview(label)

        let buttonX = label.frame.maxX + 14
        let actionY = floor(bounds.midY - NotificationDismissButton.size / 2)
        let dismiss = NotificationDismissButton.make(target: self, action: #selector(handleDismiss))
        dismiss.frame.origin = CGPoint(x: buttonX + buttonWidth + 4, y: actionY)
        dismiss.layer?.borderWidth = 0
        view.addSubview(dismiss)

        start.frame = CGRect(x: buttonX, y: actionY, width: buttonWidth, height: NotificationDismissButton.size)
        start.wantsLayer = true
        start.layer?.cornerRadius = 11
        start.layer?.backgroundColor = NSColor(white: 0.18, alpha: 1).cgColor
        Self.applyTitleColor(.white, to: start)
        start.toolTip = actionLabel
        start.setAccessibilityLabel(actionLabel)
        view.addSubview(start)
        addCountdownBar(to: view, inset: 10, height: 2, tone: tone)
        return view
    }

    var onClose: (() -> Void)?

    static func suppressesCloseCallbackDuringAutoDismiss(hasAutoDismissHandler: Bool) -> Bool {
        hasAutoDismissHandler
    }

    static func firesAutoDismissCallbackAfterFade(wasDismissPaused: Bool) -> Bool {
        !wasDismissPaused
    }

    func close() {
        dismissTimer?.invalidate()
        dismissTimer = nil
        dismissDeadline = nil
        remainingDismissDuration = 0
        isDismissPaused = false
        progressLayer?.removeAllAnimations()
        progressLayer?.speed = 1
        progressLayer?.timeOffset = 0
        progressLayer?.beginTime = 0
        progressLayer = nil
        panel?.close()
        panel = nil
        onStartRecording = nil
        onJoinAndRecord = nil
        onJoinOnly = nil
        onDismiss = nil
        onAutoDismiss = nil
        splitButtonAlternatives = []
        splitButtonActionLabels = [:]
        isVisible = false
        currentPromptID = nil
        shownAt = nil
        let closed = onClose
        onClose = nil
        closed?()
    }

    private func startDismissCountdown(duration: TimeInterval) {
        remainingDismissDuration = duration
        isDismissPaused = false
        startProgressAnimation(duration: duration)
        scheduleDismissTimer(after: duration)
    }

    private func startProgressAnimation(duration: TimeInterval) {
        guard let progressLayer else { return }
        let shrink = CABasicAnimation(keyPath: "bounds.size.width")
        shrink.fromValue = progressLayer.bounds.width
        shrink.toValue = 0
        shrink.duration = duration
        shrink.timingFunction = CAMediaTimingFunction(name: .linear)
        shrink.fillMode = .forwards
        shrink.isRemovedOnCompletion = false
        progressLayer.add(shrink, forKey: "countdown")
    }

    private func scheduleDismissTimer(after duration: TimeInterval) {
        dismissTimer?.invalidate()
        dismissDeadline = Date().addingTimeInterval(duration)
        dismissTimer = Timer.scheduledTimer(withTimeInterval: duration, repeats: false) { [weak self] _ in
            DispatchQueue.main.async {
                self?.autoDismissNow()
            }
        }
    }

    private func autoDismissNow() {
        guard !isDismissPaused else { return }
        animateOut { [weak self] in
            guard let self else { return }
            let wasPaused = self.isDismissPaused
            if wasPaused {
                self.panel?.alphaValue = 1
                return
            }
            let autoDismiss = self.onAutoDismiss
            let shouldFireAutoDismiss = Self.firesAutoDismissCallbackAfterFade(wasDismissPaused: wasPaused)
            if shouldFireAutoDismiss,
               Self.suppressesCloseCallbackDuringAutoDismiss(hasAutoDismissHandler: autoDismiss != nil) {
                self.onClose = nil
            }
            self.close()
            if shouldFireAutoDismiss {
                autoDismiss?()
            }
        }
    }

    private func pauseDismissCountdown() {
        guard isVisible, !isDismissPaused else { return }
        isDismissPaused = true
        if let dismissDeadline {
            remainingDismissDuration = max(0.1, dismissDeadline.timeIntervalSinceNow)
        }
        dismissTimer?.invalidate()
        dismissTimer = nil
        dismissDeadline = nil

        guard let progressLayer else { return }
        let pausedTime = progressLayer.convertTime(CACurrentMediaTime(), from: nil)
        progressLayer.speed = 0
        progressLayer.timeOffset = pausedTime
    }

    private func resumeDismissCountdown() {
        guard isVisible, isDismissPaused else { return }
        isDismissPaused = false
        scheduleDismissTimer(after: remainingDismissDuration)

        guard let progressLayer else { return }
        let pausedTime = progressLayer.timeOffset
        progressLayer.speed = 1
        progressLayer.timeOffset = 0
        progressLayer.beginTime = 0
        progressLayer.beginTime = progressLayer.convertTime(CACurrentMediaTime(), from: nil) - pausedTime
    }

    private func animateOut(completion: @escaping () -> Void) {
        guard let panel, panel.isVisible, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            completion()
            return
        }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.2
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self, weak panel] in
            guard let panel, self?.panel === panel else { return }
            completion()
        })
    }

    @objc private func handleStartRecording() {
        let action = onStartRecording
        close()
        action?()
    }

    @objc private func handleJoinAndRecord() {
        let action = onJoinAndRecord
        close()
        action?()
    }

    @objc private func handleJoinOnly() {
        let action = onJoinOnly
        close()
        action?()
    }

    /// Sets a filled button's title color explicitly. `contentTintColor` alone is not
    /// guaranteed to recolor a title-only borderless button.
    private static func applyTitleColor(_ color: NSColor, to button: NSButton) {
        button.contentTintColor = color
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        button.attributedTitle = NSAttributedString(string: button.title, attributes: [
            .font: button.font ?? splitButtonFont,
            .foregroundColor: color,
            .paragraphStyle: paragraph,
        ])
    }

    /// Maps a join action to the handler that performs it. The transcribe-only handler is
    /// the same `onStartRecording` used by single-action prompts.
    private static func selector(for action: MeetingJoinDefaultAction) -> Selector {
        switch action {
        case .joinAndRecord:
            return #selector(handleJoinAndRecord)
        case .joinOnly:
            return #selector(handleJoinOnly)
        case .recordOnly:
            return #selector(handleStartRecording)
        }
    }

    @objc private func handleChevronClick(_ sender: NSButton) {
        let menu = NSMenu()
        for action in splitButtonAlternatives {
            let item = NSMenuItem(title: splitButtonActionLabels[action] ?? action.buttonLabel, action: Self.selector(for: action), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }

        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }

    @objc private func handleDismiss() {
        let action = onDismiss
        close()
        action?()
    }

    private func verifiedNotificationFrame(
        preferredScreen: NSScreen?,
        width: CGFloat,
        height: CGFloat,
        margin: CGFloat
    ) -> NSRect? {
        let orderedScreens = uniqueScreens(
            [preferredScreen, NSScreen.main, screenForMouse()].compactMap { $0 } + NSScreen.screens
        )

        for screen in orderedScreens {
            let frame = notificationFrame(on: screen, width: width, height: height, margin: margin)
            if NSScreen.screens.contains(where: { $0.visibleFrame.contains(frame) }) {
                return frame
            }
        }
        guard let fallbackScreen = NSScreen.main ?? NSScreen.screens.first else { return nil }
        return notificationFrame(on: fallbackScreen, width: width, height: height, margin: margin)
    }

    private func screenForMouse() -> NSScreen? {
        let mouseLocation = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { NSMouseInRect(mouseLocation, $0.frame, false) })
    }

    private func notificationFrame(
        on screen: NSScreen,
        width: CGFloat,
        height: CGFloat,
        margin: CGFloat
    ) -> NSRect {
        let visible = screen.visibleFrame
        let x = min(
            max(visible.maxX - width - margin, visible.minX + margin),
            visible.maxX - width
        )
        let y = min(
            max(visible.maxY - height - margin, visible.minY + margin),
            visible.maxY - height
        )
        return NSRect(x: x, y: y, width: width, height: height)
    }

    private func uniqueScreens(_ screens: [NSScreen]) -> [NSScreen] {
        var seen = Set<ObjectIdentifier>()
        return screens.filter { screen in
            seen.insert(ObjectIdentifier(screen)).inserted
        }
    }
}

private final class HoverAwareView: NSView {
    var onMouseEntered: (() -> Void)?
    var onMouseExited: (() -> Void)?
    var hoverFrames: [NSRect] = []
    private var isHoveringActiveFrame = false

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for trackingArea in trackingAreas {
            removeTrackingArea(trackingArea)
        }
        addTrackingArea(
            NSTrackingArea(
                rect: bounds,
                options: [.activeAlways, .mouseEnteredAndExited, .mouseMoved, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
        )
    }

    override func mouseEntered(with event: NSEvent) {
        updateHoverState(with: event)
    }

    override func mouseMoved(with event: NSEvent) {
        updateHoverState(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        setHoveringActiveFrame(false)
    }

    private func updateHoverState(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        setHoveringActiveFrame(hoverFrames.contains { $0.contains(point) })
    }

    private func setHoveringActiveFrame(_ isHovering: Bool) {
        guard isHovering != isHoveringActiveFrame else { return }
        isHoveringActiveFrame = isHovering
        if isHovering {
            onMouseEntered?()
        } else {
            onMouseExited?()
        }
    }
}

// MARK: - Meeting Platform Detection

enum MeetingPlatform: Equatable {
    case zoom
    case googleMeet
    case teams
    case slack
    case webex
    case facetime

    static func detect(from url: URL) -> MeetingPlatform? {
        guard let host = url.host?.lowercased() else { return nil }
        if host.hasSuffix("zoom.us") { return .zoom }
        if host == "meet.google.com" { return .googleMeet }
        if host.hasSuffix("teams.microsoft.com") || host == "teams.live.com" { return .teams }
        if host.hasSuffix("webex.com") { return .webex }
        if host == "facetime.apple.com" { return .facetime }
        if host == "app.slack.com" && url.path.hasPrefix("/huddle/") { return .slack }
        return nil
    }

    init?(_ platform: MeetingCandidate.Platform) {
        switch platform {
        case .zoom:
            self = .zoom
        case .googleMeet:
            self = .googleMeet
        case .teams:
            self = .teams
        case .slack:
            self = .slack
        case .webex:
            self = .webex
        case .facetime:
            self = .facetime
        case .inline, .whatsApp, .unknown:
            return nil
        }
    }

    func loadIcon() -> NSImage? {
        switch self {
        case .zoom:
            if let url = Bundle.main.url(forResource: "zoom-app", withExtension: "png"),
               let image = NSImage(contentsOf: url) {
                return image
            }
            return NSImage(systemSymbolName: "video.fill", accessibilityDescription: "Zoom")
        case .googleMeet:
            if let url = Bundle.main.url(forResource: "google-meet", withExtension: "png"),
               let image = NSImage(contentsOf: url) {
                return image
            }
            return NSImage(systemSymbolName: "video.fill", accessibilityDescription: "Google Meet")
        case .teams:
            if let url = Bundle.main.url(forResource: "teams", withExtension: "png"),
               let image = NSImage(contentsOf: url) {
                return image
            }
            return NSImage(systemSymbolName: "person.3.fill", accessibilityDescription: "Teams")
        case .slack:
            if let url = Bundle.main.url(forResource: "slack", withExtension: "png"),
               let image = NSImage(contentsOf: url) {
                return image
            }
            return NSImage(systemSymbolName: "message.fill", accessibilityDescription: "Slack")
        case .webex:
            return NSImage(systemSymbolName: "video.fill", accessibilityDescription: "Webex")
        case .facetime:
            return NSImage(systemSymbolName: "video.fill", accessibilityDescription: "FaceTime")
        }
    }
}
