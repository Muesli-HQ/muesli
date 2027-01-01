import AppKit
import Testing
import SwiftUI
@testable import MuesliNativeApp

@Suite("Recording UX", .serialized)
struct RecordingUXTests {
    @Test("activation delay accepts intermediate keystrokes and validates only at commit")
    func activationDelayDraft() {
        var draft = ActivationDelayDraft(value: 250)
        for text in ["", "1", "10", "100"] {
            draft.text = text
            #expect(draft.text == text)
        }
        #expect((draft.commit(fallback: 250) == 100))
        draft.text = "0"
        #expect((draft.commit(fallback: 250) == 50))
        draft.text = "2500"
        #expect((draft.commit(fallback: 250) == 2000))
        for invalid in ["", "abc", "999999999999999999999999999999"] {
            draft.text = invalid
            #expect((draft.commit(fallback: 250) == 250))
            #expect(draft.text == "250")
        }
    }

    @Test("reset invalidates an edited delay even if saved value is unchanged or blur arrives late",
          arguments: [100, 250])
    func activationDelayReset(savedValue: Int) {
        var draft = ActivationDelayDraft(value: savedValue, resetRevision: 0)
        draft.text = "700"
        let result = draft.commit(fallback: 250, resetRevision: 1)
        #expect(result == 250)
        #expect(draft.text == "250")
        draft.text = "120"
        let editedAfterReset = draft.commit(fallback: 250, resetRevision: 1)
        #expect(editedAfterReset == 120)
    }

    @Test("scroll ticks within the same following region leave state unchanged")
    func transcriptFollowNoOp() {
        var state = LiveTranscriptFollowState()
        let atTop = state
        for top in [CGFloat(0), -5, -20] {
            let refresh = state.updateTop(top)
            #expect(!refresh)
            #expect(state == atTop)
        }
        _ = state.updateTop(-100)
        _ = state.receiveUpdate()
        let reading = state
        for top in [CGFloat(-110), -150, -80] {
            let refresh = state.updateTop(top)
            #expect(!refresh)
            #expect(state == reading)
        }
        let refresh = state.updateTop(0)
        #expect(refresh)
        #expect(state == atTop)
    }

    @Test("new captions and partials wait while reading history and resume at the top")
    func transcriptFollow() {
        var follow = LiveTranscriptFollowState()
        let result1 = follow.receiveUpdate()
        #expect(result1)
        let result2 = !follow.updateTop(-120)
        #expect(result2)
        let result3 = !follow.receiveUpdate()
        #expect(result3)
        let result4 = !follow.receiveUpdate()
        #expect(result4)
        #expect(follow.hasPendingUpdates)
        let result5 = !follow.updateTop(-80)
        #expect(result5)
        let result6 = follow.updateTop(0)
        #expect(result6)
        #expect(!follow.hasPendingUpdates)
        let result7 = follow.receiveUpdate()
        #expect(result7)
        _ = follow.updateTop(-200)
        _ = follow.receiveUpdate()
        follow.showLatest()
        #expect(follow.isFollowing)
        #expect(!follow.hasPendingUpdates)
    }

    @Test("oldest-first follow pauses on scroll up, stays paused across resizes, and resumes on scroll down")
    func oldestFirstFollowPreservesPauseAcrossResize() {
        var follow = LiveTranscriptFollowState()
        #expect(follow.isFollowing)
        // Scrolling up off the bottom pauses following even within 24 pt.
        _ = follow.updateTop(-10, move: .up)
        #expect(!follow.isFollowing)
        _ = follow.receiveUpdate(holdingSnapshot: false)
        #expect(follow.hasPendingUpdates)
        // Window or content resizes within the 24 pt band must NOT resume following.
        for bottom in [CGFloat(-10), -5, 0] {
            let refresh = follow.updateTop(bottom, move: .unchanged)
            #expect(!refresh)
            #expect(!follow.isFollowing)
            #expect(follow.hasPendingUpdates)
        }
        // Scrolling down but still outside 24 pt stays paused.
        let farDown = follow.updateTop(-40, move: .down)
        #expect(!farDown)
        #expect(!follow.isFollowing)
        // Scrolling down within 24 pt resumes following and clears pending updates.
        let resumed = follow.updateTop(-10, move: .down)
        #expect(resumed)
        #expect(follow.isFollowing)
        #expect(!follow.hasPendingUpdates)
    }

    @Test("scroll move classifier separates user scroll from resize, jitter, and bottom-shrink clamps")
    func scrollMoveClassifier() {
        let base = NSRect(x: 0, y: 100, width: 300, height: 250)
        // User scrolls up: both origin.y and bottom decrease by >= 0.5 pt.
        #expect(LiveTranscriptScrollMove.classify(
            previousBounds: base, previousBottom: 0,
            currentBounds: NSRect(x: 0, y: 99, width: 300, height: 250), currentBottom: -1
        ) == .up)
        // LazyVStack shrinks document height while clamped at bottom: origin.y drops, bottom stays 0.
        #expect(LiveTranscriptScrollMove.classify(
            previousBounds: base, previousBottom: 0,
            currentBounds: NSRect(x: 0, y: 80, width: 300, height: 250), currentBottom: 0
        ) == .unchanged)
        // Sub-0.5 pt SwiftUI rounding jitter is ignored.
        #expect(LiveTranscriptScrollMove.classify(
            previousBounds: base, previousBottom: 0,
            currentBounds: NSRect(x: 0, y: 99.6, width: 300, height: 250), currentBottom: -0.4
        ) == .unchanged)
        // Window resize is always unchanged even if origin moves.
        #expect(LiveTranscriptScrollMove.classify(
            previousBounds: base, previousBottom: -10,
            currentBounds: NSRect(x: 0, y: 95, width: 300, height: 255), currentBottom: -5
        ) == .unchanged)
        // User scrolls down by >= 0.5 pt.
        #expect(LiveTranscriptScrollMove.classify(
            previousBounds: base, previousBottom: -20,
            currentBounds: NSRect(x: 0, y: 110, width: 300, height: 250), currentBottom: -10
        ) == .down)
    }

    @Test("scroll tracker accumulates sub-threshold upward steps and rebases on document shrink")
    func scrollTrackerSubThresholdAccumulationAndDocShrink() {
        var tracker = LiveTranscriptScrollTracker()
        let base = NSRect(x: 0, y: 100, width: 300, height: 250)
        tracker.reset(bounds: base, bottom: 0)

        // Repeated 0.4 pt upward steps accumulate against the prior baseline and trigger .up.
        var follow = LiveTranscriptFollowState()
        var y: CGFloat = 100
        var bottom: CGFloat = 0
        for _ in 0..<4 {
            y -= 0.4
            bottom -= 0.4
            let move = tracker.record(bounds: NSRect(x: 0, y: y, width: 300, height: 250), bottom: bottom)
            _ = follow.updateTop(bottom, move: move)
        }
        #expect(!follow.isFollowing)

        // Document-only shrink (same origin, bottom moves closer to 0) rebases bottom so a subsequent
        // real upward scroll still triggers .up.
        tracker.reset(bounds: base, bottom: -30)
        let shrinkMove = tracker.record(bounds: base, bottom: -5)
        #expect(shrinkMove == .unchanged)
        let scrollUpAfterShrink = tracker.record(
            bounds: NSRect(x: 0, y: 98, width: 300, height: 250),
            bottom: -7
        )
        #expect(scrollUpAfterShrink == .up)

        // Bottom-shrink clamp (origin drops 20 pt while bottom stays 0) rebases so a subsequent
        // caption growth at the new origin does not falsely classify as .up.
        tracker.reset(bounds: base, bottom: 0)
        let clampMove = tracker.record(
            bounds: NSRect(x: 0, y: 80, width: 300, height: 250),
            bottom: 0
        )
        #expect(clampMove == .unchanged)
        let captionGrowthMove = tracker.record(
            bounds: NSRect(x: 0, y: 80, width: 300, height: 250),
            bottom: -24
        )
        #expect(captionGrowthMove == .unchanged)
    }

    @MainActor
    @Test("scroll coordinator cancels queued catch-up jump and invalidates stale reports on upward scroll")
    func scrollCoordinatorCancelsQueuedJumpOnScrollUp() async throws {
        let coordinator = LiveTranscriptScrollCoordinator()
        var executedJumps: [String] = []

        // A queued oldest-first jump is in flight on DispatchQueue.main.
        let catchUpGeneration = coordinator.beginJump()
        coordinator.scheduleJump(generation: catchUpGeneration) {
            executedJumps.append("stale-catch-up")
        }

        // Before DispatchQueue.main drains, the reader scrolls up synchronously.
        coordinator.noteScrollUp()
        let scrollUpGeneration = coordinator.generation
        #expect(coordinator.hasPendingScrollUp)
        #expect(!coordinator.isCurrent(catchUpGeneration))
        #expect(coordinator.isCurrent(scrollUpGeneration))

        // Drain the main queue and confirm the cancelled catch-up jump never fires.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        #expect(executedJumps.isEmpty)

        // Delivering an outdated scroll-up generation cannot clear a newer pending scroll-up.
        coordinator.noteScrollUp()
        let latestScrollUpGeneration = coordinator.generation
        coordinator.consumeScrollUpIfCurrent(scrollUpGeneration)
        #expect(coordinator.hasPendingScrollUp)
        coordinator.consumeScrollUpIfCurrent(latestScrollUpGeneration)
        #expect(!coordinator.hasPendingScrollUp)

        // An explicit new jump supersedes an earlier queued jump and executes once.
        let firstJump = coordinator.beginJump()
        coordinator.scheduleJump(generation: firstJump) {
            executedJumps.append("superseded")
        }
        let secondJump = coordinator.beginJump()
        coordinator.scheduleJump(generation: secondJump) {
            executedJumps.append("latest")
        }
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        #expect(executedJumps == ["latest"])
    }

    @MainActor
    @Test("recording buttons keep readable single-line labels under narrow proposals",
          arguments: [CGFloat(20), 40, 100, 300], [false, true])
    func recordingButtonSize(width: CGFloat, paused: Bool) {
        let pause = NSHostingController(rootView: RecordingPauseButton(isPaused: paused, action: {}))
        let stop = NSHostingController(rootView: Button(action: {}) {
            RecordingControlLabel(title: "Stop", systemImage: "stop.fill")
        }.buttonStyle(.muesli(.recording)))
        func check<Content: View>(_ host: NSHostingController<Content>) {
            let natural = host.sizeThatFits(in: CGSize(width: 300, height: 400))
            let constrained = host.sizeThatFits(in: CGSize(width: width, height: 400))
            #expect(abs(constrained.width - natural.width) < 0.5)
            #expect(abs(constrained.height - natural.height) < 0.5)
            #expect(constrained.height <= 36)
            #expect(constrained.width > 50)
        }
        check(pause)
        check(stop)
    }

    @MainActor
    @Test("Live tab keeps the reader's viewport while captions arrive", arguments: [360.0, 720.0], [true, false])
    func liveTranscriptViewport(width: Double, newestFirst: Bool) async throws {
        let transcript = (0..<60).map { "[00:\($0)] You: Caption \($0) with enough text to wrap on a narrow window." }.joined(separator: "\n")
        let input = TranscriptTestInput(transcript: transcript)
        let presentation = LiveTranscriptPresentationModel()
        let host = NSHostingView(rootView: TranscriptTestView(input: input, presentation: presentation, newestFirst: newestFirst))
        let window = NSWindow(contentRect: NSRect(x: 120, y: 120, width: width, height: 400),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        func settle() async throws {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(250))
        }
        func findScroll(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            return view.subviews.lazy.compactMap { findScroll($0) }.first
        }
        try await settle()
        let scroll = try #require(findScroll(host))
        func atBottom() -> Bool { scroll.contentView.bounds.maxY >= (scroll.documentView?.frame.height ?? 0) - 24 }
        func hasScrollableContent() -> Bool {
            (scroll.documentView?.frame.height ?? 0) > scroll.contentView.bounds.height + 200
        }
        func waitForBottom() async throws -> Bool {
            let deadline = ContinuousClock.now + .seconds(2)
            while !(hasScrollableContent() && atBottom()) && ContinuousClock.now < deadline {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(25))
            }
            return hasScrollableContent() && atBottom()
        }
        if !newestFirst {
            let landedAtBottom = try await waitForBottom()
            #expect(landedAtBottom)
        }
        let readingTargetY: CGFloat = newestFirst
            ? 300
            : max(40, min(300, scroll.contentView.bounds.minY - 150))
        scroll.contentView.scroll(to: NSPoint(x: 0, y: readingTargetY))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle()
        let before = scroll.contentView.bounds.origin
        try #require(presentation.transcript == transcript)
        #expect(before.y > 24)
        if !newestFirst {
            #expect(!atBottom())
        }
        let expanded = transcript + "\n[01:01] Others: Newly arrived caption."
        input.transcript = expanded
        input.partial = "More speech arriving"
        try await settle()
        #expect(abs(scroll.contentView.bounds.origin.y - before.y) < 1)
        // LazyVStack can refine its estimated height as wrapped rows are measured.
        // The reader should keep the same captions and scroll position; oldest first adds new ones below.
        #expect(presentation.transcript == (newestFirst ? transcript : expanded))
        #expect(presentation.partialYou == (newestFirst ? "" : input.partial))
        let bottom = (scroll.documentView?.frame.height ?? 0) - scroll.contentView.bounds.height
        scroll.contentView.scroll(to: NSPoint(x: 0, y: newestFirst ? 0 : bottom))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle()
        let deadline = ContinuousClock.now + .seconds(5)
        while presentation.transcript != expanded && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(presentation.transcript == expanded)
        #expect(presentation.partialYou == input.partial)
        if newestFirst {
            #expect(abs(scroll.contentView.bounds.origin.y) < 1)
            return
        }
        let returnedToBottom = try await waitForBottom()
        #expect(returnedToBottom)
        // Resizing isn't scrolling away: the newest line stays in view and the next one follows.
        for size in [NSSize(width: width, height: 400), NSSize(width: 300, height: 250)] {
            window.setContentSize(size)
            try await settle()
            let resizedAtBottom = try await waitForBottom()
            #expect(resizedAtBottom)
            input.transcript += "\n[01:02] You: One more caption."
            try await settle()
            #expect(presentation.transcript == input.transcript)
            let followedCaption = try await waitForBottom()
            #expect(followedCaption)
        }
        // Even a small, slow scroll up leaves, and neither resizing within 24 pt nor a new caption pulls the reader back.
        for _ in 0..<10 {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: scroll.contentView.bounds.minY - 1))
            try await Task.sleep(for: .milliseconds(5))
        }
        try await settle()
        let reading = scroll.contentView.bounds.minY
        window.setContentSize(NSSize(width: 300, height: 255))
        try await settle()
        #expect(abs(scroll.contentView.bounds.minY - reading) < 1)
        input.transcript += "\n[01:03] You: Later caption."
        try await settle()
        #expect(presentation.transcript == input.transcript)
        #expect(abs(scroll.contentView.bounds.minY - reading) < 1)
    }

    @MainActor
    @Test("drag rebases transcript collapse but not unrelated panel movement", arguments: [false, true], [false, true])
    func expandedMeetingDrag(transcriptOnLeft: Bool, expanded: Bool) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = ConfigStore(supportDirectory: directory)
        var config = AppConfig()
        config.indicatorAnchor = transcriptOnLeft ? .midTrailing : .bottomLeading
        config.showMeetingTranscriptOnIndicatorHover = true
        store.save(config)
        var pointer = NSPoint(x: -10000, y: -10000)
        let indicator = FloatingIndicatorController(configStore: store, pointerLocation: { pointer })
        defer { indicator.close(); try? FileManager.default.removeItem(at: directory) }
        indicator.setMeetingRecording(true, config: config)
        let original = try #require(indicator.currentFrame)
        if expanded { indicator.setHovered(true) }
        let pill = try #require(NSApp.windows.flatMap { $0.contentView?.subviews ?? [] }
            .compactMap { $0 as? HoverIndicatorView }.first { $0.owner === indicator })
        let window = try #require(pill.window)
        #expect(expanded ? window.frame.width > original.width : window.frame.width == original.width)
        pointer = NSPoint(x: original.midX, y: original.midY)
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type,
                location: window.convertPoint(fromScreen: pointer), modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        pill.mouseDown(with: try event(.leftMouseDown))
        #expect(!window.isMovable)
        #expect(indicator.currentFrame == original)
        if !expanded {
            // Simulate a hover animation moving the panel between mouse-down
            // and the first drag event; that offset must not enter drag math.
            window.setFrameOrigin(NSPoint(x: window.frame.minX + 40, y: window.frame.minY + 20))
        }
        pointer.x += 12
        pointer.y += 9
        pill.mouseDragged(with: try event(.leftMouseDragged))
        let moved = try #require(indicator.currentFrame)
        #expect(abs(moved.minX - original.minX - 12) < 0.1)
        #expect(abs(moved.minY - original.minY - 9) < 0.1)
        #expect(window.frame.size == original.size)
        pointer.x += 7
        pill.mouseDragged(with: try event(.leftMouseDragged))
        #expect(abs(try #require(indicator.currentFrame).minX - original.minX - 19) < 0.1)
        pill.mouseUp(with: try event(.leftMouseUp))
        #expect(window.isMovable)
    }
}

@MainActor
private final class TranscriptTestInput: ObservableObject {
    @Published var transcript: String
    @Published var partial = ""
    init(transcript: String) { self.transcript = transcript }
}

private struct TranscriptTestView: View {
    @ObservedObject var input: TranscriptTestInput
    let presentation: LiveTranscriptPresentationModel
    var newestFirst = false
    var body: some View {
        LiveTranscriptView(transcript: input.transcript, partialYou: input.partial, newestFirst: newestFirst, presentation: presentation)
    }
}
