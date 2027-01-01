// Purpose: Scrolling live transcript view with auto-scroll during active meetings
// Created: 2026-05-22

import AppKit
import Observation
import SwiftUI

enum LiveTranscriptCopyContent {
    static func text(transcript: String, partialYou: String, partialOthers: String) -> String {
        var sections: [String] = []
        let committed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        if !committed.isEmpty {
            sections.append(committed)
        }
        let others = partialOthers.trimmingCharacters(in: .whitespacesAndNewlines)
        if !others.isEmpty {
            sections.append("Others: \(others)")
        }
        let you = partialYou.trimmingCharacters(in: .whitespacesAndNewlines)
        if !you.isEmpty {
            sections.append("You: \(you)")
        }
        return sections.joined(separator: "\n")
    }
}

struct LiveTranscriptBubble: View {
    let speaker: String?
    let timestamp: String?
    let lines: [String]
    let isUser: Bool
    let isPartial: Bool
    var onOpen: (() -> Void)? = nil
    @State private var isHovered = false
    @State private var didCopy = false

    var body: some View {
        HStack(alignment: .bottom, spacing: 6) {
            if isUser { Spacer(minLength: 40) }
            if isUser { copyButton }
            VStack(alignment: .leading, spacing: 2) {
                if let speaker {
                    Text(speaker + (timestamp.map { "  \($0)" } ?? ""))
                        .font(MuesliTheme.font(size: 10, weight: .medium))
                        .foregroundStyle(MuesliTheme.textTertiary)
                }
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(MuesliTheme.font(size: 13))
                        .italic(isPartial)
                        .foregroundStyle(isPartial ? MuesliTheme.textSecondary : MuesliTheme.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(bubbleBackground)
            .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
            .overlay {
                RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall)
                    .strokeBorder(
                        isPartial ? MuesliTheme.surfaceBorder : committedBorder,
                        style: StrokeStyle(lineWidth: 1, dash: isPartial ? [4, 3] : [])
                    )
            }
            .contentShape(Rectangle())
            .onTapGesture { onOpen?() }
            if !isUser { copyButton }
            if !isUser { Spacer(minLength: 40) }
        }
        .frame(maxWidth: .infinity, alignment: isUser ? .trailing : .leading)
        .onHover { isHovered = $0 }
    }

    private var copyButton: some View {
        Button(action: copyMessage) {
            Image(systemName: didCopy ? "checkmark" : "doc.on.doc")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(didCopy ? MuesliTheme.success : MuesliTheme.textSecondary)
                .frame(width: 18, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Copy message")
        .opacity(isHovered ? 1 : 0)
        .allowsHitTesting(isHovered)
        .accessibilityHidden(!isHovered)
    }

    private func copyMessage() {
        let text = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        didCopy = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            didCopy = false
        }
    }

    private var bubbleBackground: Color {
        if isPartial {
            return isUser ? MuesliTheme.accent.opacity(0.06) : MuesliTheme.surfacePrimary.opacity(0.5)
        }
        return isUser ? MuesliTheme.accent.opacity(0.15) : MuesliTheme.surfacePrimary
    }

    private var committedBorder: Color {
        isUser ? MuesliTheme.accent.opacity(0.2) : MuesliTheme.surfaceBorder
    }
}

@MainActor
@Observable
final class LiveTranscriptPresentationModel {
    var transcript = ""
    var partialYou = ""
    var partialOthers = ""
    var messages: [TranscriptChatMessage] = []

    func update(transcript: String, partialYou: String, partialOthers: String) {
        guard self.transcript != transcript ||
                self.partialYou != partialYou ||
                self.partialOthers != partialOthers else { return }

        if transcript != self.transcript {
            if transcript.hasPrefix(self.transcript) {
                let appended = String(transcript.dropFirst(self.transcript.count))
                messages.append(contentsOf: TranscriptChatMessage.messages(
                    from: appended,
                    startingAt: messages.count
                ))
            } else {
                messages = TranscriptChatMessage.messages(from: transcript)
            }
            self.transcript = transcript
        }
        self.partialYou = partialYou
        self.partialOthers = partialOthers
    }

    func reset() {
        transcript = ""
        partialYou = ""
        partialOthers = ""
        messages = []
    }
}

struct LiveTranscriptFeedView: View {
    static let bottomAnchorID = "liveTranscriptBottom"

    let messages: [TranscriptChatMessage]
    let partialYou: String
    let partialOthers: String
    var horizontalPadding: CGFloat
    var topPadding: CGFloat
    var bottomPadding: CGFloat
    var onOpen: (() -> Void)? = nil
    var newestFirst = false

    private var trimmedPartialYou: String {
        partialYou.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedPartialOthers: String {
        partialOthers.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 6) {
            if messages.isEmpty && trimmedPartialYou.isEmpty && trimmedPartialOthers.isEmpty {
                Text("Waiting for speech…")
                    .font(MuesliTheme.body())
                    .foregroundStyle(MuesliTheme.textTertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, MuesliTheme.spacing8)
            } else {
                if newestFirst { partials }
                ForEach(newestFirst ? Array(messages.reversed()) : messages) { message in
                    LiveTranscriptBubble(
                        speaker: message.speaker,
                        timestamp: message.timestamp,
                        lines: [message.text],
                        isUser: message.isUser,
                        isPartial: false,
                        onOpen: onOpen
                    )
                }
                if !newestFirst { partials }
                Color.clear
                    .frame(height: 1)
                    .id(Self.bottomAnchorID)
            }
        }
        .padding(.horizontal, horizontalPadding)
        .padding(.top, topPadding)
        .padding(.bottom, bottomPadding)
    }
    @ViewBuilder
    private var partials: some View {
        if !trimmedPartialOthers.isEmpty {
            LiveTranscriptBubble(speaker: "Others", timestamp: nil,
                lines: [trimmedPartialOthers], isUser: false, isPartial: true, onOpen: onOpen)
        }
        if !trimmedPartialYou.isEmpty {
            LiveTranscriptBubble(speaker: "You", timestamp: nil,
                lines: [trimmedPartialYou], isUser: true, isPartial: true, onOpen: onOpen)
        }
    }

}

/// Order of the meeting's Live tab. The hover transcript is always oldest first.
enum LiveTranscriptOrder: String, Codable, CaseIterable {
    case oldestFirst = "oldest_first"
    case newestFirst = "newest_first"
}

enum LiveTranscriptScrollMove: Equatable {
    case up
    case down
    case unchanged

    /// Classify a clip-view change while filtering out window resizes, sub-0.5 pt
    /// SwiftUI rounding jitter, and LazyVStack height-shrink clamps at the bottom.
    static func classify(
        previousBounds: NSRect,
        previousBottom: CGFloat,
        currentBounds: NSRect,
        currentBottom: CGFloat
    ) -> LiveTranscriptScrollMove {
        guard currentBounds.size == previousBounds.size else { return .unchanged }
        if currentBounds.minY <= previousBounds.minY - 0.5 && currentBottom <= previousBottom - 0.5 {
            return .up
        }
        if currentBounds.minY >= previousBounds.minY + 0.5 {
            return .down
        }
        return .unchanged
    }
}

struct LiveTranscriptScrollTracker: Equatable {
    private(set) var lastBounds = NSRect.zero
    private(set) var lastBottom: CGFloat = 0

    mutating func reset(bounds: NSRect, bottom: CGFloat) {
        lastBounds = bounds
        lastBottom = bottom
    }

    /// Accumulate sub-0.5 pt scroll steps against the prior baseline while rebasing on
    /// classified moves, window resizes, and document-height changes.
    mutating func record(bounds: NSRect, bottom: CGFloat) -> LiveTranscriptScrollMove {
        let move = LiveTranscriptScrollMove.classify(
            previousBounds: lastBounds,
            previousBottom: lastBottom,
            currentBounds: bounds,
            currentBottom: bottom
        )
        let isSubThresholdOriginStep =
            move == .unchanged
            && bounds.size == lastBounds.size
            && bounds.minY != lastBounds.minY
            && abs(bounds.minY - lastBounds.minY) < 0.5
            && abs(bottom - lastBottom) < 0.5
        if !isSubThresholdOriginStep {
            lastBounds = bounds
            lastBottom = bottom
        }
        return move
    }
}

/// Coordinates oldest-first async scroll-to-bottom jumps with synchronous clip-view scroll
/// notifications so an upward user scroll immediately cancels any queued jump and invalidates
/// pre-scroll observer reports instead of racing behind them on the main queue.
@MainActor
final class LiveTranscriptScrollCoordinator {
    private(set) var generation: UInt64 = 0
    private(set) var hasPendingScrollUp = false
    private var pendingJumpID: UInt64 = 0
    private var pendingJump: DispatchWorkItem?

    func noteScrollUp() {
        hasPendingScrollUp = true
        generation &+= 1
        pendingJumpID &+= 1
        pendingJump?.cancel()
        pendingJump = nil
    }

    func consumeScrollUpIfCurrent(_ observedGeneration: UInt64) {
        if observedGeneration == generation {
            hasPendingScrollUp = false
        }
    }

    @discardableResult
    func beginJump() -> UInt64 {
        hasPendingScrollUp = false
        generation &+= 1
        pendingJumpID &+= 1
        pendingJump?.cancel()
        pendingJump = nil
        return generation
    }

    func scheduleJump(
        generation expectedGeneration: UInt64,
        execute: @escaping @MainActor () -> Void
    ) {
        pendingJump?.cancel()
        pendingJumpID &+= 1
        let jumpID = pendingJumpID
        let workItem = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self,
                      self.pendingJumpID == jumpID,
                      self.generation == expectedGeneration,
                      !self.hasPendingScrollUp else { return }
                self.pendingJump = nil
                execute()
            }
        }
        pendingJump = workItem
        DispatchQueue.main.async(execute: workItem)
    }

    func isCurrent(_ observedGeneration: UInt64) -> Bool {
        observedGeneration == generation
    }
}

struct LiveTranscriptView: View {
    let transcript: String
    /// Provisional streaming tails render at the newest end of committed captions
    /// and remain outside the durable transcript until their chunk is committed.
    var partialYou: String = ""
    var partialOthers: String = ""
    var newestFirst = false
    @State var presentation = LiveTranscriptPresentationModel()
    @State private var didCopy = false
    @State private var follow = LiveTranscriptFollowState()
    @State private var scrollCoordinator = LiveTranscriptScrollCoordinator()
    private let topID = "liveTranscriptTop"
    private let bottomID = "liveTranscriptEnd"

    private var input: LiveTranscriptInput {
        .init(transcript: transcript, partialYou: partialYou, partialOthers: partialOthers)
    }

    private func refreshPresentation() {
        presentation.update(transcript: transcript, partialYou: partialYou, partialOthers: partialOthers)
    }

    private var copyText: String {
        LiveTranscriptCopyContent.text(
            transcript: transcript,
            partialYou: partialYou,
            partialOthers: partialOthers
        )
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 0) {
                        Color.clear.frame(height: 1).id(topID)
                        LiveTranscriptFeedView(
                            messages: presentation.messages,
                            partialYou: presentation.partialYou,
                            partialOthers: presentation.partialOthers,
                            horizontalPadding: MuesliTheme.spacing16,
                            topPadding: 44,
                            bottomPadding: MuesliTheme.spacing8,
                            newestFirst: newestFirst
                        )
                        // Outside the lazy feed, whose estimated height can run past its last row.
                        // Scrolling to this end makes SwiftUI measure and correct that height.
                        Color.clear.frame(height: 1).id(bottomID)
                    }
                    .background {
                        LiveTranscriptScrollObserver(
                            coordinator: scrollCoordinator,
                            cancelsPendingJumpOnScrollUp: !newestFirst
                        ) { top, bottom, move in
                            var next = follow
                            let shouldRefresh = next.updateTop(newestFirst ? top : bottom, move: newestFirst ? nil : move)
                            // Catch up on return, or when a resize/layout pass moved the end out of view.
                            let catchUp = !newestFirst
                                && !scrollCoordinator.hasPendingScrollUp
                                && next.isFollowing
                                && (!follow.isFollowing || bottom < -4)
                            if next != follow { follow = next }
                            if catchUp { jumpToLatest(proxy) } else if shouldRefresh { refreshPresentation() }
                        }
                    }
                    .textSelection(.enabled)
                }
                .onChange(of: input) { _, _ in
                    if !newestFirst && scrollCoordinator.hasPendingScrollUp {
                        follow.pauseFollowing()
                    }
                    guard follow.receiveUpdate(holdingSnapshot: newestFirst) else { return }
                    if !newestFirst && follow.isFollowing { jumpToLatest(proxy) } else { refreshPresentation() }
                }
                .onChange(of: newestFirst) { _, _ in jumpToLatest(proxy) }
                .onAppear { jumpToLatest(proxy) }
                .overlay(alignment: newestFirst ? .top : .bottom) {
                    if follow.hasPendingUpdates {
                        Button { jumpToLatest(proxy) } label: {
                            Label("New messages", systemImage: newestFirst ? "arrow.up" : "arrow.down")
                                .font(MuesliTheme.callout())
                        }
                        .buttonStyle(.bordered)
                        .padding(newestFirst ? .top : .bottom, MuesliTheme.spacing8)
                    }
                }
            }

            Button(action: copyTranscript) {
                HStack(spacing: 6) {
                    Image(systemName: didCopy ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 11, weight: .semibold))
                    Text(didCopy ? "Copied" : "Copy")
                        .font(MuesliTheme.font(size: 12, weight: .semibold))
                }
                .foregroundStyle(didCopy ? MuesliTheme.success : MuesliTheme.textPrimary)
                .padding(.horizontal, MuesliTheme.spacing12)
                .frame(height: 30)
                .background(MuesliTheme.surfacePrimary)
                .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
                .overlay {
                    RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall)
                        .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
                }
            }
            .buttonStyle(.plain)
            .disabled(copyText.isEmpty)
            .padding(.top, MuesliTheme.spacing8)
            .padding(.trailing, MuesliTheme.spacing16)
        }
    }

    private func copyTranscript() {
        guard !copyText.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(copyText, forType: .string)
        didCopy = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            didCopy = false
        }
    }

    private func jumpToLatest(_ proxy: ScrollViewProxy) {
        let generation = scrollCoordinator.beginJump()
        follow.showLatest()
        refreshPresentation()
        guard !newestFirst else { return proxy.scrollTo(topID, anchor: .top) }
        // Wait for the refreshed rows to lay out; unanimated so the observer sees no midway offset.
        scrollCoordinator.scheduleJump(generation: generation) {
            guard follow.isFollowing else { return }
            proxy.scrollTo(bottomID, anchor: .bottom)
        }
    }
}

private struct LiveTranscriptInput: Equatable {
    let transcript: String
    let partialYou: String
    let partialOthers: String
}

/// Observe the actual clip view: SwiftUI geometry preferences on macOS do not
/// reliably update when the native scroll view moves its content.
private struct LiveTranscriptScrollObserver: NSViewRepresentable {
    var coordinator: LiveTranscriptScrollCoordinator
    var cancelsPendingJumpOnScrollUp: Bool
    /// Offsets past the top and bottom edges: 0 at the edge, negative when scrolled away.
    var onScroll: (_ top: CGFloat, _ bottom: CGFloat, _ move: LiveTranscriptScrollMove) -> Void

    func makeNSView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.coordinator = coordinator
        view.cancelsPendingJumpOnScrollUp = cancelsPendingJumpOnScrollUp
        return view
    }
    func updateNSView(_ view: ObserverView, context: Context) {
        view.coordinator = coordinator
        view.cancelsPendingJumpOnScrollUp = cancelsPendingJumpOnScrollUp
        view.onScroll = onScroll
        view.attach()
    }

    final class ObserverView: NSView {
        weak var coordinator: LiveTranscriptScrollCoordinator?
        var cancelsPendingJumpOnScrollUp = false
        var onScroll: ((CGFloat, CGFloat, LiveTranscriptScrollMove) -> Void)?
        private var tracker = LiveTranscriptScrollTracker()
        private weak var clip: NSClipView?
        private weak var document: NSView?
        private var observation: NSObjectProtocol?
        private var documentObservation: NSObjectProtocol?

        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); attach() }
        override func viewDidMoveToSuperview() { super.viewDidMoveToSuperview(); attach() }

        func attach() {
            let next = window == nil ? nil : enclosingScrollView?.contentView
            let nextDocument = next?.documentView
            let clipChanged = next !== clip
            let documentChanged = nextDocument !== document
            guard clipChanged || documentChanged else { return }

            if clipChanged {
                if let observation { NotificationCenter.default.removeObserver(observation) }
                observation = nil
                clip = next
                let bounds = next?.bounds ?? .zero
                tracker.reset(bounds: bounds, bottom: bounds.maxY - (nextDocument?.frame.height ?? 0))
                if let next {
                    next.postsBoundsChangedNotifications = true
                    observation = NotificationCenter.default.addObserver(
                        forName: NSView.boundsDidChangeNotification, object: next, queue: .main
                    ) { [weak self] _ in
                        MainActor.assumeIsolated { self?.report() }
                    }
                }
            }

            if documentChanged {
                if let documentObservation { NotificationCenter.default.removeObserver(documentObservation) }
                documentObservation = nil
                document = nextDocument
                if let nextDocument {
                    nextDocument.postsFrameChangedNotifications = true
                    documentObservation = NotificationCenter.default.addObserver(
                        forName: NSView.frameDidChangeNotification, object: nextDocument, queue: .main
                    ) { [weak self] _ in
                        MainActor.assumeIsolated { self?.report() }
                    }
                }
            }

            if clip != nil {
                report()
            }
        }

        private func report() {
            guard let clip else { return }
            // Read now: the lazy feed can revise its estimated height before delivery.
            let bounds = clip.bounds
            let bottom = bounds.maxY - (clip.documentView?.frame.height ?? 0)
            let move = tracker.record(bounds: bounds, bottom: bottom)
            let isScrollUpPause = cancelsPendingJumpOnScrollUp && move == .up && bottom < -1
            if isScrollUpPause {
                coordinator?.noteScrollUp()
            }
            let observedGeneration = coordinator?.generation ?? 0
            // Deliver outside SwiftUI layout/update callbacks.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.clip === clip else { return }
                if let coordinator = self.coordinator {
                    guard coordinator.isCurrent(observedGeneration) else { return }
                    if isScrollUpPause {
                        coordinator.consumeScrollUpIfCurrent(observedGeneration)
                    }
                }
                let deliveredMove = clip.bounds.size == bounds.size ? move : .unchanged
                self.onScroll?(-bounds.minY, bottom, deliveredMove)
            }
        }

        deinit {
            if let observation { NotificationCenter.default.removeObserver(observation) }
            if let documentObservation { NotificationCenter.default.removeObserver(documentObservation) }
        }
    }
}

/// Hold the visible snapshot while reading history. Prepending captions or
/// growing partials cannot shift that snapshot; pending updates appear on return.
struct LiveTranscriptFollowState: Equatable {
    private(set) var isFollowing = true
    private(set) var hasPendingUpdates = false

    /// `minY`: offset past the newest line's edge (the top in newest first, the bottom in oldest first).
    /// `move` (oldest first only): scrolling up leaves; only scrolling back down within 24 pt resumes;
    /// content or window size changes (`.unchanged`) preserve the current following state.
    mutating func updateTop(_ minY: CGFloat, move: LiveTranscriptScrollMove? = nil) -> Bool {
        let nearLatest = minY >= -24
        if let move {
            switch move {
            case .up:
                isFollowing = minY >= -1
            case .down:
                isFollowing = isFollowing || nearLatest
            case .unchanged:
                break
            }
        } else {
            isFollowing = nearLatest
        }
        guard isFollowing, hasPendingUpdates else { return false }
        hasPendingUpdates = false
        return true
    }

    /// Oldest first adds lines below the reader, so it never needs to hold the snapshot.
    mutating func receiveUpdate(holdingSnapshot: Bool = true) -> Bool {
        if !isFollowing { hasPendingUpdates = true }
        return isFollowing || !holdingSnapshot
    }

    mutating func showLatest() {
        isFollowing = true
        hasPendingUpdates = false
    }

    mutating func pauseFollowing() {
        isFollowing = false
    }
}
