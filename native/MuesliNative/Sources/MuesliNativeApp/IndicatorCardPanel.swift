import AppKit
import Observation
import SwiftUI

/// Copy and formatting for the "Copied" card shown when a dictation could not be pasted.
struct CopiedCardModel {
    struct Row: Equatable {
        let text: String
        let age: String
    }

    static let previewLimit = 48

    /// The first line of the dictation, cut to `previewLimit` characters.
    static func preview(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let firstLine = trimmed.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let line = firstLine.trimmingCharacters(in: .whitespaces)
        guard line.count > previewLimit else { return line }
        return String(line.prefix(previewLimit - 1)) + "…"
    }

    static func age(of date: Date, now: Date = Date()) -> String {
        let seconds = now.timeIntervalSince(date)
        if seconds < 60 { return "Just now" }
        if seconds < 3600 { return "\(Int(seconds / 60))m ago" }
        if seconds < 86_400 { return "\(Int(seconds / 3600))h ago" }
        return date.formatted(.dateTime.month(.abbreviated).day())
    }

    /// History stores ISO 8601 timestamps; an unreadable one shows no age.
    static func age(timestamp: String, now: Date = Date()) -> String {
        let precise = ISO8601DateFormatter()
        precise.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = precise.date(from: timestamp) ?? ISO8601DateFormatter().date(from: timestamp) else { return "" }
        return age(of: date, now: now)
    }
}

/// State for the card. The panel owns windows and timers; views only read this.
@MainActor
@Observable
final class IndicatorCardModel {
    enum Kind: Equatable {
        case copied
        case holdHint(badge: String, title: String, detail: String)
    }

    enum Above: Equatable {
        case bubble(width: CGFloat)
        case menu(height: CGFloat)
        case hint(height: CGFloat)
    }

    struct Layout: Equatable {
        var size: NSSize
        /// `nil` when the card has no chip (the hold hint stands alone).
        var chipWidth: CGFloat?
        var above: Above?
    }

    private(set) var kind: Kind?
    private(set) var preview = ""
    private(set) var recent: [CopiedCardModel.Row] = []
    private(set) var menuOpen = false
    private(set) var copiedRow: Int?
    private(set) var previewClosed = false
    var opensAbove = true
    /// The card's fill. Its mark colours are derived here, once per change,
    /// so drawing never computes contrast.
    var surface = NSColor.muesliHex(0x1e1e2e) {
        didSet {
            guard surface != oldValue else { return }
            palette = IndicatorWaveformDynamics.palette(surface: surface)
            inkCache.removeAll()
        }
    }
    /// The pill's mark colours for this surface: white and blue by default,
    /// near-black on a light accent.
    private(set) var palette: (foreground: NSColor, voice: NSColor) =
        IndicatorWaveformDynamics.palette(surface: .muesliHex(0x1e1e2e))

    private struct InkKey: Hashable {
        let opacity: CGFloat
        let minimumContrast: CGFloat
    }
    @ObservationIgnored private var inkCache: [InkKey: NSColor] = [:]
    #if DEBUG
    /// How often ink was derived, so tests can see the cache at work.
    @ObservationIgnored private(set) var inkDerivations = 0
    #endif

    /// The foreground at `opacity`, raised only where it would read under
    /// `minimumContrast` on this surface: 4.5:1 for text, 3:1 for icons.
    /// Derived once per surface and opacity, then reused while drawing.
    func ink(_ opacity: CGFloat = 1, minimumContrast: CGFloat = 4.5) -> NSColor {
        let key = InkKey(opacity: opacity, minimumContrast: minimumContrast)
        if let cached = inkCache[key] { return cached }
        #if DEBUG
        inkDerivations += 1
        #endif
        let foreground = palette.foreground
        let color = foreground.withAlphaComponent(IndicatorWaveformDynamics.readableOpacity(
            opacity, foreground: foreground, surface: surface, minimumContrast: minimumContrast))
        inkCache[key] = color
        return color
    }

    @ObservationIgnored var copyText: (String) -> Bool = { _ in true }
    @ObservationIgnored var onLayoutChange: () -> Void = {}
    @ObservationIgnored var onClose: () -> Void = {}
    @ObservationIgnored var onHover: (Bool) -> Void = { _ in }

    /// History is off (privacy) or empty: no clock button, no menu.
    var showsHistory: Bool { !recent.isEmpty }

    func presentCopied(text: String, recent: [CopiedCardModel.Row]) {
        kind = .copied
        preview = CopiedCardModel.preview(text)
        self.recent = recent
        menuOpen = false
        copiedRow = nil
        previewClosed = false
    }

    /// Shared with the notch, which shows the same hint as a status.
    nonisolated static func holdHintTitle(keyLabel: String) -> String {
        "Hold \(keyLabel) while you speak"
    }

    func presentHoldHint(keyLabel: String) {
        // The symbol in a label such as "Right ⌥", else its first letter.
        let symbol = keyLabel.split(separator: " ").first { $0.count <= 2 }.map(String.init)
        kind = .holdHint(badge: symbol ?? String(keyLabel.prefix(1)),
                         title: Self.holdHintTitle(keyLabel: keyLabel),
                         detail: "Let go when you're done and your words get typed.")
        preview = ""
        recent = []
        menuOpen = false
        copiedRow = nil
        previewClosed = false
    }

    func reset() {
        kind = nil
        recent = []
        menuOpen = false
        copiedRow = nil
    }

    func toggleRecent() {
        guard showsHistory else { return }
        menuOpen.toggle()
        copiedRow = nil
        onLayoutChange()
    }

    func copyRecent(at index: Int) {
        guard recent.indices.contains(index) else { return }
        guard copyText(recent[index].text) else { return }
        copiedRow = index
    }

    func closePreview() {
        previewClosed = true
        onLayoutChange()
    }

    var layout: Layout {
        switch kind {
        case nil:
            return Layout(size: .zero, chipWidth: nil, above: nil)
        case .holdHint:
            let size = NSSize(width: IndicatorCardPanel.hintWidth, height: IndicatorCardPanel.hintHeight)
            return Layout(size: size, chipWidth: nil, above: .hint(height: size.height))
        case .copied:
            let chip = showsHistory ? IndicatorCardPanel.chipSize.width : IndicatorCardPanel.compactChipWidth
            let above: Above?
            if menuOpen {
                above = .menu(height: IndicatorCardPanel.menuHeight(rows: recent.count))
            } else if previewClosed || preview.isEmpty {
                above = nil
            } else {
                above = .bubble(width: IndicatorCardPanel.bubbleWidth(for: preview))
            }
            let aboveSize: NSSize
            switch above {
            case .bubble(let width): aboveSize = NSSize(width: width, height: IndicatorCardPanel.bubbleHeight)
            case .menu(let height): aboveSize = NSSize(width: IndicatorCardPanel.menuWidth, height: height)
            case .hint(let height): aboveSize = NSSize(width: IndicatorCardPanel.hintWidth, height: height)
            case nil: aboveSize = .zero
            }
            let height = IndicatorCardPanel.chipSize.height
                + (above == nil ? 0 : IndicatorCardPanel.gap + aboveSize.height)
            return Layout(size: NSSize(width: max(chip, aboveSize.width), height: height), chipWidth: chip, above: above)
        }
    }
}

/// A small nonactivating panel beside the dictation pill: the "Copied" card
/// when a dictation stays on the clipboard, and the hold-to-talk hint. It never
/// becomes key, so the user's app keeps keyboard focus.
@MainActor
final class IndicatorCardPanel {
    static let copiedDuration: TimeInterval = 6
    static let holdHintDuration: TimeInterval = 3
    /// Every action on the card has a 28 pt hit region; menu rows are 32 pt.
    static let targetSize: CGFloat = 28
    static let chipSize = NSSize(width: 112, height: 28)
    static let compactChipWidth: CGFloat = 84
    static let gap: CGFloat = 8
    static let bubbleHeight: CGFloat = 28
    static let bubbleMaxWidth: CGFloat = 260
    static let menuWidth: CGFloat = 260
    static let menuRowHeight: CGFloat = 32
    static let menuHeaderHeight: CGFloat = 22
    static let menuPadding: CGFloat = 4
    static let hintWidth: CGFloat = 272
    static let hintHeight: CGFloat = 72
    /// Card text follows the shared hierarchy: the hint's instruction is a
    /// callout, messages and previews are helper text, ages and the menu
    /// heading are metadata, and menu rows read at callout size.
    static let instructionFontSize: CGFloat = 13
    static let messageFontSize: CGFloat = 12
    static let rowFontSize: CGFloat = 13
    static let metadataFontSize: CGFloat = 11
    static let fadeDuration: TimeInterval = 0.16
    /// Leaving the card never dismisses it faster than this.
    static let minimumResumeDuration: TimeInterval = 1

    let model = IndicatorCardModel()
    var onDismiss: (() -> Void)?
    private(set) var isPresented = false

    private let pasteboard: NSPasteboard
    private let presentsWindows: Bool
    private let now: () -> Date
    private let schedule: (TimeInterval, DispatchWorkItem) -> Void
    private var panel: NSPanel?
    private var hostingView: IndicatorCardHostingView?
    private var anchor = NSRect.zero
    private var visibleFrame = NSRect.zero
    private var dismissWork: DispatchWorkItem?
    private var dismissDeadline: Date?
    private var pausedRemaining: TimeInterval?
    private var generation = 0

    init(pasteboard: NSPasteboard = .general, presentsWindows: Bool = true,
         now: @escaping () -> Date = Date.init,
         schedule: @escaping (TimeInterval, DispatchWorkItem) -> Void = { delay, work in
             DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
         }) {
        self.pasteboard = pasteboard
        self.presentsWindows = presentsWindows
        self.now = now
        self.schedule = schedule
        model.copyText = { [weak self] text in
            guard let self else { return false }
            return PasteController.copyToClipboard(text, pasteboard: self.pasteboard)
        }
        model.onLayoutChange = { [weak self] in self?.applyLayout() }
        model.onClose = { [weak self] in self?.dismiss() }
        model.onHover = { [weak self] in self?.setHovered($0) }
    }

    func showCopied(text: String, recent: [(text: String, age: String)], anchor: NSRect) {
        model.presentCopied(text: text, recent: recent.map { CopiedCardModel.Row(text: $0.text, age: $0.age) })
        present(anchor: anchor, duration: Self.copiedDuration)
    }

    func showHoldHint(keyLabel: String, anchor: NSRect) {
        model.presentHoldHint(keyLabel: keyLabel)
        present(anchor: anchor, duration: Self.holdHintDuration)
    }

    func dismiss() {
        guard isPresented else { return }
        isPresented = false
        cancelTimer()
        pausedRemaining = nil
        generation &+= 1
        let owner = generation
        if let panel, panel.isVisible {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = Self.fadeDuration
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 0
            } completionHandler: { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.generation == owner else { return }
                    panel.orderOut(nil)
                    self.model.reset()
                }
            }
        } else {
            model.reset()
        }
        let handler = onDismiss
        onDismiss = nil
        handler?()
    }

    /// Hovering holds the card; leaving resumes the countdown where it stopped.
    func setHovered(_ hovered: Bool) {
        guard isPresented else { return }
        if hovered {
            guard let deadline = dismissDeadline else { return }
            pausedRemaining = max(0, deadline.timeIntervalSince(now()))
            cancelTimer()
        } else if let remaining = pausedRemaining {
            pausedRemaining = nil
            startTimer(max(remaining, Self.minimumResumeDuration))
        }
    }

    // MARK: Placement

    /// Opens toward the middle of the screen: above a bottom pill, below a top one.
    nonisolated static func opensAbove(anchor: NSRect, in visibleFrame: NSRect) -> Bool {
        anchor.midY <= visibleFrame.midY
    }

    /// The chip (or, with `includesChip: false`, the space it would take) is
    /// centred on the pill; the rest of the card extends away from it.
    nonisolated static func frame(size: NSSize, anchor: NSRect, opensAbove: Bool,
                                  includesChip: Bool = true, in visibleFrame: NSRect) -> NSRect {
        let chipHalf = chipSize.height / 2
        let offset = includesChip ? 0 : chipSize.height + gap
        var y = opensAbove ? anchor.midY - chipHalf + offset : anchor.midY + chipHalf - offset - size.height
        var x = anchor.midX - size.width / 2
        if !visibleFrame.isEmpty {
            x = min(max(x, visibleFrame.minX), visibleFrame.maxX - size.width)
            y = min(max(y, visibleFrame.minY), visibleFrame.maxY - size.height)
        }
        return NSRect(x: x, y: y, width: size.width, height: size.height)
    }

    static func bubbleWidth(for preview: String) -> CGFloat {
        let textWidth = ceil((preview as NSString).size(withAttributes: [.font: AppFonts.font(size: messageFontSize)]).width)
        // 12 pt lead, 6 pt gap and the close button's 28 pt target at the edge.
        return min(bubbleMaxWidth, textWidth + 12 + 6 + targetSize)
    }

    nonisolated static func menuHeight(rows: Int) -> CGFloat {
        menuPadding * 2 + menuHeaderHeight + CGFloat(rows) * menuRowHeight
    }

    // MARK: Private

    private func present(anchor: NSRect, duration: TimeInterval) {
        cancelTimer()
        pausedRemaining = nil
        generation &+= 1
        isPresented = true
        self.anchor = anchor
        let screen = NSScreen.screens.first(where: { $0.frame.intersects(anchor) }) ?? NSScreen.main
        visibleFrame = screen?.visibleFrame ?? .zero
        model.opensAbove = Self.opensAbove(anchor: anchor, in: visibleFrame.isEmpty ? anchor : visibleFrame)
        if presentsWindows {
            let panel = self.panel ?? makePanel()
            applyLayout()
            if !panel.isVisible { panel.alphaValue = 0 }
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = Self.fadeDuration
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1
            }
        }
        startTimer(duration)
    }

    private func applyLayout() {
        guard presentsWindows, let panel else { return }
        let layout = model.layout
        guard layout.size.width > 0, layout.size.height > 0 else { return }
        let frame = Self.frame(size: layout.size, anchor: anchor, opensAbove: model.opensAbove,
                               includesChip: layout.chipWidth != nil, in: visibleFrame)
        panel.setFrame(frame, display: true)
        hostingView?.frame = NSRect(origin: .zero, size: frame.size)
        // The window shadow follows drawn content; refresh it after SwiftUI redraws.
        DispatchQueue.main.async { [weak panel] in panel?.invalidateShadow() }
    }

    private func makePanel() -> NSPanel {
        let panel = IndicatorCardWindow(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                        backing: .buffered, defer: false)
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isMovable = false
        panel.collectionBehavior = [.canJoinAllApplications, .canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        let hosting = IndicatorCardHostingView(rootView: IndicatorCardView(model: model))
        hosting.autoresizingMask = [.width, .height]
        panel.contentView = hosting
        self.panel = panel
        hostingView = hosting
        return panel
    }

    private func startTimer(_ duration: TimeInterval) {
        cancelTimer()
        let owner = generation
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.generation == owner else { return }
                self.dismiss()
            }
        }
        dismissWork = work
        dismissDeadline = now().addingTimeInterval(duration)
        schedule(duration, work)
    }

    private func cancelTimer() {
        dismissWork?.cancel()
        dismissWork = nil
        dismissDeadline = nil
    }
}

@MainActor
private final class IndicatorCardWindow: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class IndicatorCardHostingView: NSHostingView<IndicatorCardView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - Views

struct IndicatorCardView: View {
    let model: IndicatorCardModel

    var body: some View {
        let layout = model.layout
        VStack(spacing: IndicatorCardPanel.gap) {
            if model.opensAbove {
                above(layout)
                chip(layout)
            } else {
                chip(layout)
                above(layout)
            }
        }
        .frame(width: layout.size.width, height: layout.size.height,
               alignment: model.opensAbove ? .bottom : .top)
        .onHover { model.onHover($0) }
        .environment(\.colorScheme, .dark)
    }

    private var surface: Color { Color(nsColor: model.surface) }
    private var voice: Color { Color(nsColor: model.palette.voice) }
    /// Text in the surface's foreground, kept readable.
    private func ink(_ opacity: CGFloat = 1) -> Color { Color(nsColor: model.ink(opacity)) }
    /// Icons in the surface's foreground, kept readable as marks.
    private func mark(_ opacity: CGFloat) -> Color { Color(nsColor: model.ink(opacity, minimumContrast: 3)) }
    /// Dividers and highlights: the foreground at a fixed tint.
    private func tint(_ opacity: CGFloat) -> Color { Color(nsColor: model.palette.foreground).opacity(opacity) }

    @ViewBuilder
    private func chip(_ layout: IndicatorCardModel.Layout) -> some View {
        if let width = layout.chipWidth {
            HStack(spacing: 5) {
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(voice)
                Text("Copied")
                    .font(MuesliTheme.font(size: IndicatorCardPanel.messageFontSize))
                    .foregroundStyle(ink(0.92))
                if model.showsHistory {
                    Rectangle().fill(tint(0.18)).frame(width: 1, height: 14)
                    Button(action: model.toggleRecent) {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(mark(0.85))
                            .frame(width: 22, height: 22)
                            .background(Circle().fill(tint(model.menuOpen ? 0.16 : 0)))
                            .frame(width: IndicatorCardPanel.targetSize, height: IndicatorCardPanel.targetSize)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Recent dictations")
                    .help("Recent dictations")
                }
            }
            .padding(.leading, 10)
            .padding(.trailing, model.showsHistory ? 0 : 10)
            .frame(width: width, height: IndicatorCardPanel.chipSize.height)
            .background(Capsule().fill(surface))
            .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 1))
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Copied to clipboard")
        }
    }

    @ViewBuilder
    private func above(_ layout: IndicatorCardModel.Layout) -> some View {
        switch layout.above {
        case .bubble(let width):
            HStack(spacing: 6) {
                Text(model.preview)
                    .font(MuesliTheme.font(size: IndicatorCardPanel.messageFontSize))
                    .foregroundStyle(ink(0.92))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                closeButton(label: "Dismiss preview", action: model.closePreview)
            }
            .padding(.leading, 12)
            .frame(width: width, height: IndicatorCardPanel.bubbleHeight)
            .background(RoundedRectangle(cornerRadius: 14).fill(surface))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.white.opacity(0.14), lineWidth: 1))
        case .menu(let height):
            VStack(alignment: .leading, spacing: 0) {
                Text("Recent dictations")
                    .textCase(.uppercase)
                    .font(MuesliTheme.font(size: IndicatorCardPanel.metadataFontSize, weight: .semibold))
                    .tracking(0.54)
                    .foregroundStyle(ink(0.5))
                    .padding(.horizontal, 8)
                    .frame(maxWidth: .infinity, minHeight: IndicatorCardPanel.menuHeaderHeight,
                           maxHeight: IndicatorCardPanel.menuHeaderHeight, alignment: .leading)
                ForEach(Array(model.recent.enumerated()), id: \.offset) { index, row in
                    recentRow(row, copied: model.copiedRow == index) { model.copyRecent(at: index) }
                }
            }
            .padding(IndicatorCardPanel.menuPadding)
            .frame(width: IndicatorCardPanel.menuWidth, height: height, alignment: .top)
            .background(RoundedRectangle(cornerRadius: 12).fill(surface))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.white.opacity(0.14), lineWidth: 1))
        case .hint(let height):
            if case .holdHint(let badge, let title, let detail) = model.kind {
                HStack(alignment: .top, spacing: 8) {
                    Text(badge)
                        .font(.system(size: 12))
                        .foregroundStyle(ink())
                        .frame(width: 20, height: 20)
                        .background(RoundedRectangle(cornerRadius: 5).fill(tint(0.12)))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            .font(MuesliTheme.font(size: IndicatorCardPanel.instructionFontSize, weight: .semibold))
                            .foregroundStyle(ink())
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        Text(detail)
                            .font(MuesliTheme.font(size: IndicatorCardPanel.messageFontSize))
                            .foregroundStyle(ink(0.62))
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    closeButton(label: "Dismiss hint", action: model.onClose)
                }
                .padding(.top, 9)
                .padding(.bottom, 9)
                .padding(.leading, 10)
                .frame(width: IndicatorCardPanel.hintWidth, height: height, alignment: .top)
                .background(RoundedRectangle(cornerRadius: 12).fill(surface))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.white.opacity(0.14), lineWidth: 1))
            }
        case nil:
            EmptyView()
        }
    }

    private func recentRow(_ row: CopiedCardModel.Row, copied: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Text(row.text.replacingOccurrences(of: "\n", with: " "))
                    .font(MuesliTheme.font(size: IndicatorCardPanel.rowFontSize))
                    .foregroundStyle(ink())
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(copied ? "Copied" : row.age)
                    .font(MuesliTheme.font(size: IndicatorCardPanel.metadataFontSize))
                    .foregroundStyle(copied ? voice : ink(0.5))
                    .fixedSize()
            }
            .padding(.horizontal, 8)
            .frame(height: IndicatorCardPanel.menuRowHeight)
            .background(RoundedRectangle(cornerRadius: 7).fill(tint(copied ? 0.1 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(copied ? "\(row.text), copied" : row.text)
        .accessibilityHint("Copies this dictation again")
    }

    private func closeButton(label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(mark(0.7))
                .frame(width: IndicatorCardPanel.targetSize, height: IndicatorCardPanel.targetSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .help(label)
    }
}
