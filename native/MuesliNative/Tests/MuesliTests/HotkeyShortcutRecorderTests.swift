import AppKit
import Testing
@testable import MuesliNativeApp

@Suite("Hotkey shortcut recorder", .serialized)
@MainActor
struct HotkeyShortcutRecorderTests {
    @Test("Feedback assignment rejects bare modifiers in recorder, settings, and direct validation")
    func feedbackRequiresLetterChord() async throws {
        let bare = HotkeyConfig(keyCode: 61, label: "Right Option")
        #expect(!ShortcutHotkeyPolicy.validateFeedbackCaptureHotkey(bare, config: AppConfig()).didUpdate)
        #expect(!ShortcutHotkeyPolicy.validateFeedbackCaptureHotkey(.combination(modifiers: [], keyCode: 1), config: AppConfig()).didUpdate)
        #expect(ShortcutAssignment.feedbackCapture.hotkey(for: "key:61") == nil)
        var saved: [HotkeyConfig] = []
        var handler: ((NSEvent) -> NSEvent?)?
        let recorder = HotkeyShortcutRecorder(addMonitor: { handler = $0; return NSObject() }, removeMonitor: { _ in })
        defer { recorder.cancel() }
        _ = recorder.start(.feedbackCapture, acquire: { true }, release: {}, commit: { saved.append($0) })
        _ = handler?(try event(.flagsChanged, key: 61, flags: .option))
        _ = handler?(try event(.flagsChanged, key: 61))
        #expect(saved.isEmpty)
        #expect(recorder.target == .feedbackCapture && recorder.rejectedChord && recorder.requiresCombination)
        _ = handler?(try event(.keyDown, key: 1, flags: [.option, .shift]))
        _ = handler?(try event(.keyUp, key: 1))
        #expect(saved == [.feedbackCaptureDefault])
    }

    @Test("toggle setup refuses a bare modifier and keeps capturing until a chord is released")
    func toggleRequiresCombination() throws {
        var handler: ((NSEvent) -> NSEvent?)?
        var saved: [HotkeyConfig] = []
        var releases = 0
        let recorder = HotkeyShortcutRecorder(addMonitor: { handler = $0; return NSObject() }, removeMonitor: { _ in }, keyWindow: { nil })
        _ = recorder.start(.dictation, requiresCombination: true, acquire: { true },
            release: { releases += 1 }, commit: { saved.append($0) })
        _ = handler?(try event(.flagsChanged, key: 59, flags: .control))
        _ = handler?(try event(.flagsChanged, key: 59))
        #expect(recorder.target == .dictation)
        #expect(recorder.requiresCombination)
        #expect(recorder.rejectedChord)
        #expect(saved.isEmpty)

        _ = handler?(try event(.keyDown, key: 2, flags: [.control, .option]))
        #expect(!recorder.rejectedChord)
        _ = handler?(try event(.keyUp, key: 2, flags: [.control, .option]))
        #expect(saved.isEmpty)
        _ = handler?(try event(.flagsChanged, key: 59, flags: .option))
        _ = handler?(try event(.flagsChanged, key: 58))
        #expect(saved == [.combination(modifiers: [.control, .option], keyCode: 2)])
        #expect(releases == 1)
        #expect(recorder.target == nil)
        #expect(!recorder.requiresCombination)
    }

    @Test("toggle setup accepts F13-F20 alone, but not other unmodified keys")
    func toggleAcceptsStandaloneDedicatedFunctionKeys() throws {
        for keyCode: UInt16 in [105, 107, 113, 106, 64, 79, 80, 90] {
            var capture = HotkeyShortcutCaptureState(target: .dictation, requiresCombination: true)
            capture.keyDown(keyCode: keyCode, flags: [], isRepeat: false)
            capture.keyUp(keyCode: keyCode, flags: [])
            #expect(capture.completed == .combination(modifiers: [], keyCode: keyCode))
        }

        var ordinaryFunctionKey = HotkeyShortcutCaptureState(target: .dictation, requiresCombination: true)
        ordinaryFunctionKey.keyDown(keyCode: 122, flags: [], isRepeat: false)
        ordinaryFunctionKey.keyUp(keyCode: 122, flags: [])
        #expect(ordinaryFunctionKey.completed == nil)

        var holdCapture = HotkeyShortcutCaptureState(target: .dictation)
        holdCapture.keyDown(keyCode: 90, flags: [], isRepeat: false)
        holdCapture.keyUp(keyCode: 90, flags: [])
        #expect(holdCapture.completed == nil)

        #expect(ShortcutAssignment.dictation.hotkey(for: "f20")
                == .combination(modifiers: [], keyCode: 90))
        #expect(ShortcutAssignment.dictation.hotkey(for: "f12") == nil)
        #expect(ShortcutAssignment.value(for: .combination(modifiers: [], keyCode: 90)) == "f20")
    }

    @Test("cancelling toggle setup clears its intent without saving")
    func cancelToggleSetup() throws {
        var handler: ((NSEvent) -> NSEvent?)?
        let recorder = HotkeyShortcutRecorder(addMonitor: { handler = $0; return NSObject() }, removeMonitor: { _ in }, keyWindow: { nil })
        for escape in [false, true] {
            _ = recorder.start(.dictation, requiresCombination: true, acquire: { true }, release: {},
                commit: { _ in Issue.record("Cancelled toggle setup saved a shortcut") })
            if escape { _ = handler?(try event(.keyDown, key: 53)) }
            else { recorder.cancel() }
            #expect(recorder.target == nil)
            #expect(!recorder.requiresCombination)
        }
        _ = recorder.start(.dictation, acquire: { true }, release: {}, commit: { _ in })
        #expect(!recorder.requiresCombination)
        recorder.cancel()
    }

    @Test("bare modifier commits on release only when pressed alone")
    func bareModifier() {
        var capture = HotkeyShortcutCaptureState(target: .dictation)
        capture.flagsChanged(keyCode: 54, flags: .command)
        #expect(capture.completed == nil)
        capture.flagsChanged(keyCode: 54, flags: [])
        #expect(capture.completed == HotkeyConfig(keyCode: 54, label: "Right Cmd"))

        var withOtherModifier = HotkeyShortcutCaptureState(target: .dictation)
        withOtherModifier.flagsChanged(keyCode: 55, flags: .command)
        withOtherModifier.flagsChanged(keyCode: 56, flags: [.command, .shift])
        withOtherModifier.flagsChanged(keyCode: 56, flags: .command)
        withOtherModifier.flagsChanged(keyCode: 55, flags: [])
        #expect(withOtherModifier.completed == nil)
        #expect(withOtherModifier.rejectedChord)

        // A rejected chord must not fall back to recording its modifier.
        var computerUse = HotkeyShortcutCaptureState(target: .computerUse)
        computerUse.flagsChanged(keyCode: 55, flags: .command)
        computerUse.keyDown(keyCode: 0, flags: .command, isRepeat: false)
        computerUse.keyUp(keyCode: 0, flags: .command)
        computerUse.flagsChanged(keyCode: 55, flags: [])
        #expect(computerUse.completed == nil)
        #expect(computerUse.rejectedChord)
    }

    @Test("an unsupported modifier shows a rejection and a fresh bare modifier can still be saved")
    func unsupportedModifierRetry() {
        var capture = HotkeyShortcutCaptureState(target: .computerUse)
        capture.flagsChanged(keyCode: 57, flags: .capsLock)
        #expect(capture.rejectedChord)
        #expect(capture.completed == nil)
        capture.flagsChanged(keyCode: 54, flags: [.capsLock, .command])
        capture.flagsChanged(keyCode: 54, flags: .capsLock)
        #expect(capture.completed == .computerUseDefault)
        #expect(!capture.rejectedChord)
    }

    @Test("chord waits for every key, ignores repeats, and normalizes device flags")
    func chordCompletion() {
        var capture = HotkeyShortcutCaptureState(target: .meetingRecording)
        capture.flagsChanged(keyCode: 55, flags: .command)
        capture.flagsChanged(keyCode: 56, flags: [.command, .shift])
        capture.keyDown(keyCode: 15, flags: [.command, .shift, .capsLock, .function], isRepeat: false)
        capture.keyDown(keyCode: 0, flags: [.command, .shift], isRepeat: true)
        capture.keyUp(keyCode: 15, flags: [.command, .shift])
        #expect(capture.completed == nil)
        capture.flagsChanged(keyCode: 55, flags: .shift)
        #expect(capture.completed == nil)
        capture.flagsChanged(keyCode: 56, flags: .capsLock)
        #expect(capture.completed == .meetingRecordingDefault)

        var modifiersFirst = HotkeyShortcutCaptureState(target: .quil)
        modifiersFirst.keyDown(keyCode: 12, flags: .control, isRepeat: false)
        modifiersFirst.flagsChanged(keyCode: 59, flags: [])
        #expect(modifiersFirst.completed == nil)
        modifiersFirst.keyUp(keyCode: 12, flags: [])
        #expect(modifiersFirst.completed?.label == "⌃Q")
    }

    @Test("dictation chord waits for every key, ignores repeats, and normalizes device flags")
    func dictationChord() {
        var capture = HotkeyShortcutCaptureState(target: .dictation)
        capture.flagsChanged(keyCode: 59, flags: .control)
        capture.flagsChanged(keyCode: 58, flags: [.control, .option])
        capture.keyDown(keyCode: 49, flags: [.control, .option, .capsLock, .function], isRepeat: false)
        capture.keyDown(keyCode: 0, flags: [.control, .option], isRepeat: true)
        capture.keyUp(keyCode: 49, flags: [.control, .option])
        #expect(capture.completed == nil)
        capture.flagsChanged(keyCode: 59, flags: .option)
        #expect(capture.completed == nil)
        capture.flagsChanged(keyCode: 58, flags: .capsLock)
        #expect(capture.completed == HotkeyConfig.combination(modifiers: [.control, .option], keyCode: 49))
        #expect(capture.completed?.label == "⌃⌥Space")

        var modifiersFirst = HotkeyShortcutCaptureState(target: .dictation)
        modifiersFirst.keyDown(keyCode: 124, flags: [.command, .shift, .numericPad, .function], isRepeat: false)
        modifiersFirst.flagsChanged(keyCode: 55, flags: [])
        #expect(modifiersFirst.completed == nil)
        modifiersFirst.keyUp(keyCode: 124, flags: [])
        #expect(modifiersFirst.completed?.label == "⌘⇧→")
    }

    struct ChordRule: Sendable, CustomTestStringConvertible {
        let target: ShortcutAssignment
        let modifiers: NSEvent.ModifierFlags
        let keyCode: UInt16
        let accepted: Bool

        var testDescription: String { "\(target) \(modifiers.rawValue)+\(keyCode) accepted=\(accepted)" }
    }

    @Test("each target keeps its own chord rules", arguments: [
        ChordRule(target: .dictation, modifiers: .shift, keyCode: 0, accepted: false),
        ChordRule(target: .dictation, modifiers: [.control, .option], keyCode: 49, accepted: true),
        ChordRule(target: .dictation, modifiers: .command, keyCode: 36, accepted: false),
        ChordRule(target: .dictation, modifiers: .command, keyCode: 2, accepted: false),
        ChordRule(target: .dictation, modifiers: .command, keyCode: 18, accepted: true),
        ChordRule(target: .dictation, modifiers: [.command, .shift], keyCode: 18, accepted: true),
        ChordRule(target: .quil, modifiers: .control, keyCode: 12, accepted: true),
        ChordRule(target: .quil, modifiers: [.control, .option], keyCode: 12, accepted: true),
        ChordRule(target: .meetingRecording, modifiers: [.command, .shift], keyCode: 15, accepted: true),
        ChordRule(target: .meetingRecording, modifiers: .command, keyCode: 49, accepted: false),
        ChordRule(target: .quil, modifiers: .control, keyCode: 18, accepted: true), // Control+1
        ChordRule(target: .quil, modifiers: .option, keyCode: 90, accepted: true), // Option+F20
        ChordRule(target: .quil, modifiers: [.control, .option], keyCode: 18, accepted: true),
        ChordRule(target: .quil, modifiers: .option, keyCode: 47, accepted: true),
        ChordRule(target: .meetingRecording, modifiers: [.control, .option], keyCode: 29, accepted: true),
        ChordRule(target: .meetingRecording, modifiers: [.command, .function], keyCode: 122, accepted: true),
        ChordRule(target: .meetingRecording, modifiers: [], keyCode: 90, accepted: false),
        ChordRule(target: .feedbackCapture, modifiers: .option, keyCode: 18, accepted: false),
        ChordRule(target: .feedbackCapture, modifiers: .option, keyCode: 122, accepted: false),
        ChordRule(target: .computerUse, modifiers: [], keyCode: 18, accepted: false),
        ChordRule(target: .computerUse, modifiers: .command, keyCode: 0, accepted: false),
    ])
    func targetRules(rule: ChordRule) {
        var capture = HotkeyShortcutCaptureState(target: rule.target)
        capture.keyDown(keyCode: rule.keyCode, flags: rule.modifiers, isRepeat: false)
        capture.keyUp(keyCode: rule.keyCode, flags: [])
        #expect((capture.completed != nil) == rule.accepted)
        #expect(capture.rejectedChord == !rule.accepted)
    }

    @Test("switching a chord back to a bare modifier saves once after resuming monitors")
    func chordBackToBareModifier() throws {
        var handler: ((NSEvent) -> NSEvent?)?
        var events: [String] = []
        var saved: HotkeyConfig?
        let recorder = HotkeyShortcutRecorder(
            addMonitor: { handler = $0; return NSObject() },
            removeMonitor: { _ in events.append("removed") },
            keyWindow: { nil }
        )
        let failure = recorder.start(
            .dictation,
            acquire: { events.append("suspended"); return true },
            release: { events.append("resumed") },
            commit: { saved = $0; events.append("saved") }
        )
        #expect(failure == nil)
        #expect(recorder.target == .dictation)

        let down = try event(.flagsChanged, key: 61, flags: .option)
        #expect(handler?(down) === down)
        _ = handler?(try event(.flagsChanged, key: 61))

        #expect(saved == HotkeyConfig(keyCode: 61, label: "Right Option"))
        #expect(events == ["suspended", "removed", "resumed", "saved"])
        #expect(recorder.target == nil)
    }

    @Test("The builder captures physical chords, modifier taps, and a typed key after a mouse selection")
    func combinationBuilderKeyboardInput() throws {
        var handler: ((NSEvent) -> NSEvent?)?
        var staged = NSEvent.ModifierFlags.option
        var gestures: [HotkeyConfig] = []
        var releases = 0
        let recorder = HotkeyShortcutRecorder(addMonitor: { handler = $0; return NSObject() },
                                              removeMonitor: { _ in }, keyWindow: { nil })
        defer { recorder.cancel() }
        let failure = recorder.start(.dictation, builderModifiers: { $0.isEmpty ? staged : $0 }, acquire: { true }, release: { releases += 1 }) {
            gestures.append($0)
        }
        #expect(failure == nil)
        _ = handler?(try event(.flagsChanged, key: 59, flags: .control))
        #expect(recorder.heldModifiers == .control)
        _ = handler?(try event(.keyDown, key: 111, flags: [.control, .function]))
        _ = handler?(try event(.keyUp, key: 111, flags: [.control, .function]))
        #expect(gestures.isEmpty)
        _ = handler?(try event(.flagsChanged, key: 59))
        #expect(gestures == [.combination(modifiers: .control, keyCode: 111)])
        #expect(recorder.heldModifiers.isEmpty)

        // Releasing Shift before Tab still leaves the next standalone Shift tap available.
        _ = handler?(try event(.flagsChanged, key: 56, flags: .shift))
        let tabDown = try event(.keyDown, key: 48, flags: .shift)
        #expect(handler?(tabDown) === tabDown)
        _ = handler?(try event(.flagsChanged, key: 56))
        let tabUp = try event(.keyUp, key: 48)
        #expect(handler?(tabUp) === tabUp)
        #expect(gestures.count == 1)
        #expect(!recorder.rejectedChord)

        _ = handler?(try event(.flagsChanged, key: 56, flags: .shift))
        _ = handler?(try event(.flagsChanged, key: 56))
        #expect(gestures.last == HotkeyConfig(keyCode: 56, label: "Left Shift"))
        staged = [.control, .shift]
        _ = handler?(try event(.keyDown, key: 36))
        #expect(recorder.rejectedChord)
        _ = handler?(try event(.keyDown, key: 111, flags: .function))
        _ = handler?(try event(.keyUp, key: 111, flags: .function))
        #expect(gestures.last == .combination(modifiers: staged, keyCode: 111))
        #expect(!recorder.rejectedChord)
        #expect(releases == 0)
        _ = handler?(try event(.keyDown, key: 53))
        #expect(recorder.target == nil)
        #expect(releases == 1)
        #expect(gestures.count == 3)
    }

    @Test("Escape, teardown, and failures restore monitors without saving")
    func cancellationAndFailures() throws {
        var handler: ((NSEvent) -> NSEvent?)?
        var removed = 0
        var released = 0
        let recorder = HotkeyShortcutRecorder(addMonitor: { handler = $0; return NSObject() }, removeMonitor: { _ in removed += 1 }, keyWindow: { nil })
        _ = recorder.start(.quil, acquire: { true }, release: { released += 1 }, commit: { _ in Issue.record("unexpected save") })
        #expect(handler?(try event(.keyDown, key: 12, flags: .control)) == nil)
        #expect(handler?(try event(.keyDown, key: 53, flags: .control)) == nil)
        #expect(recorder.target == nil)
        recorder.cancel() // onDisappear / app deactivation after Escape
        #expect(removed == 1)
        #expect(released == 1)

        _ = recorder.start(.dictation, acquire: { true }, release: { released += 1 }, commit: { _ in Issue.record("unexpected save") })
        recorder.cancel()
        recorder.cancel()
        #expect(released == 2)

        var installed = false
        let busy = HotkeyShortcutRecorder(addMonitor: { _ in installed = true; return NSObject() }, keyWindow: { nil })
        let busyMessage = busy.start(.dictation, acquire: { false }, release: { released += 1 }, commit: { _ in })
        #expect(busyMessage == HotkeyShortcutRecorder.busyMessage)
        #expect(!installed)
        #expect(released == 2)

        let broken = HotkeyShortcutRecorder(addMonitor: { _ in nil }, keyWindow: { nil })
        let brokenMessage = broken.start(.dictation, acquire: { true }, release: { released += 1 }, commit: { _ in })
        #expect(brokenMessage == HotkeyShortcutRecorder.installFailedMessage)
        #expect(broken.target == nil)
        #expect(released == 3)
    }

    @Test("capture times out and restores monitors")
    func captureTimesOut() async throws {
        var released = 0
        let recorder = HotkeyShortcutRecorder(
            addMonitor: { _ in NSObject() },
            removeMonitor: { _ in },
            keyWindow: { nil },
            timeout: .milliseconds(20)
        )
        _ = recorder.start(.dictation, acquire: { true }, release: { released += 1 }, commit: { _ in })
        #expect(recorder.target == .dictation)

        for _ in 0..<100 where recorder.target != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(recorder.target == nil)
        #expect(released == 1)
    }

    @Test("only the capturing window resigning key ends capture")
    func windowResignation() {
        // This is the only fixture that needs AppKit windows; it must also work
        // when run alone, before another suite initializes the application.
        _ = NSApplication.shared
        let captureWindow = NSWindow()
        let otherWindow = NSWindow()
        var released = 0
        let recorder = HotkeyShortcutRecorder(
            addMonitor: { _ in NSObject() },
            removeMonitor: { _ in },
            keyWindow: { captureWindow }
        )
        _ = recorder.start(.dictation, acquire: { true }, release: { released += 1 }, commit: { _ in })

        recorder.windowDidResignKey(otherWindow)
        recorder.windowDidResignKey(nil)
        #expect(recorder.target == .dictation)

        recorder.windowDidResignKey(captureWindow)
        #expect(recorder.target == nil)
        #expect(released == 1)
    }

    @Test("rejected dictation chords keep recording and surface guidance")
    func rejectedChordKeepsRecording() throws {
        var handler: ((NSEvent) -> NSEvent?)?
        let recorder = HotkeyShortcutRecorder(addMonitor: { handler = $0; return NSObject() }, removeMonitor: { _ in }, keyWindow: { nil })
        _ = recorder.start(.dictation, acquire: { true }, release: {}, commit: { _ in Issue.record("unexpected save") })
        #expect(handler?(try event(.keyDown, key: 0, flags: .shift)) == nil)
        #expect(recorder.rejectedChord)
        #expect(recorder.target == .dictation)
        recorder.cancel()
    }

    private func event(_ type: NSEvent.EventType, key: UInt16, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0,
            windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: key))
    }
}
