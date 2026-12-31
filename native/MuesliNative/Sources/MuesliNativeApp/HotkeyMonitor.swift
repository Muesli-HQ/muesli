import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation
import MuesliCore

enum MuesliSyntheticKeyboardEvent {
    // "MUESLI" encoded as a small Int64. CGEvent preserves eventSourceUserData
    // when an injected event is surfaced through NSEvent monitors.
    static let userDataMarker: Int64 = 0x4D_55_45_53_4C_49

    static func mark(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: userDataMarker)
    }

    static func isMarked(_ event: NSEvent) -> Bool {
        event.cgEvent?.getIntegerValueField(.eventSourceUserData) == userDataMarker
    }
}

enum HotkeyTriggerTiming {
    static let defaultThresholdMilliseconds = 250
    static let defaultMeetingThresholdMilliseconds = 600
    static let minThresholdMilliseconds = 50
    static let maxThresholdMilliseconds = 2_000
    static let doubleTapTapGuardDelay: TimeInterval = 0.18

    static func clampedMilliseconds(_ value: Int) -> Int {
        min(max(value, minThresholdMilliseconds), maxThresholdMilliseconds)
    }

    static func startDelay(forThresholdMilliseconds value: Int) -> TimeInterval {
        TimeInterval(clampedMilliseconds(value)) / 1000
    }

    static func prepareDelay(forThresholdMilliseconds value: Int) -> TimeInterval {
        let startDelay = startDelay(forThresholdMilliseconds: value)
        return min(0.15, max(0, startDelay - 0.10))
    }
}

/// A capture pause is not an enable request. Only listeners running before the
/// pause may resume, and an explicit stop while paused revokes that permission.
struct HotkeyCaptureSuspension {
    private(set) var isSuspended = false
    private var shouldResume = false

    mutating func begin(wasRunning: Bool) {
        guard !isSuspended else { return }
        isSuspended = true
        shouldResume = wasRunning
    }

    mutating func stopped() { shouldResume = false }

    mutating func end() -> Bool {
        guard isSuspended else { return false }
        let resume = shouldResume
        isSuspended = false
        shouldResume = false
        return resume
    }
}

/// Feedback's release-toggle is independent of the hold/double-tap policies.
struct FeedbackCaptureHotkeyState {
    enum Action: Equatable { case start, stop }
    private(set) var active = false
    private var pressed = false
    var isPending: Bool { pressed }
    private var keyDown = false
    private var startOnRelease = false
    private var lastStart = Date.distantPast

    mutating func press(now: Date) -> Action? {
        guard !pressed else { return nil }
        pressed = true; keyDown = true
        guard now.timeIntervalSince(lastStart) >= 0.4 else { startOnRelease = false; return nil }
        if active { active = false; startOnRelease = false; return .stop }
        startOnRelease = true
        return nil
    }
    mutating func release(keyReleased: Bool, modifiersReleased: Bool, now: Date) -> Action? {
        if keyReleased { keyDown = false }
        guard pressed, !keyDown, modifiersReleased else { return nil }
        pressed = false
        guard startOnRelease else { return nil }
        startOnRelease = false; active = true; lastStart = now
        return .start
    }
    mutating func synchronize(startedAt: Date?) {
        active = startedAt != nil; lastStart = startedAt ?? .distantPast
        startOnRelease = false
    }
    mutating func cancel() { active = false; startOnRelease = false; lastStart = .distantPast }
    mutating func reset() { self = Self() }
}

final class HotkeyMonitor {
    private var captureSuspension = HotkeyCaptureSuspension()
    enum CombinationActivation: String, Codable {
        case toggle
        case pushToTalk = "push_to_talk"
    }

    var feedbackReleaseToggle = false
    var feedbackSessionStartedAt: (() -> Date?)?
    private var feedbackToggle = FeedbackCaptureHotkeyState()

    var onArm: (() -> Void)?
    var onPrepare: (() -> Void)?
    var onStart: (() -> Void)?
    var onStop: (() -> Void)?
    var onCancel: (() -> Void)?
    /// A bare Escape while this monitor holds no press or session of its own,
    /// so its owner can cancel work the hotkey no longer holds. It is heard only
    /// while the monitor runs, that is, while the dictation hotkey is enabled.
    var onEscapeWithoutSession: (() -> Void)?
    var onToggleStart: (() -> Void)?
    var onToggleStop: (() -> Void)?
    /// A clean tap of the target key ended before recording started, and no
    /// double-tap followed. Clean means no other key, click or scroll anywhere
    /// from the press until the report. Fires once, usually just before that
    /// press's `onCancel`. A press that had prepared while double-tap is on has
    /// already cancelled at release, so it reports after `onCancel`, once the
    /// double-tap window passes. A hold-to-talk combination reports at release.
    var onShortTap: (() -> Void)?
    var targetKeyCode: UInt16 = 55
    var doubleTapEnabled: Bool = true
    var combinationActivation: CombinationActivation = .toggle
    /// Meeting shortcuts retain their hold guard; dictation opts into press-to-toggle.
    var combinationToggleRequiresHold = true
    var registersCombinationGlobally = false
    /// Escape discards a dictation take. Meeting recordings are long-running and
    /// costly to lose, so the meeting monitor opts out: Escape leaves an established
    /// toggle session running and passes through to other apps and Muesli's windows.
    var escapeCancelsToggleSession = true
    /// Dictation must work in our own editors, just as it does in other apps.
    /// Other command monitors retain their text-editing shortcut protection.
    var allowsStartsWhileEditingText = false

    // Combination mode (e.g. Cmd+Shift+R)
    var combinationModifiers: NSEvent.ModifierFlags?
    var combinationKeyCode: UInt16?

    var isCombinationMode: Bool {
        combinationModifiers != nil && combinationKeyCode != nil
    }

    /// Returns true when `event` matches the currently configured dictation hotkey
    /// (either a non-modifier combination trigger or a bare key code). Used by
    /// append-only canvas monitors so pressing the stop hotkey never cancels delivery.
    func isDictationHotkeyEvent(_ event: NSEvent) -> Bool {
        if let targetKey = combinationKeyCode, let targetMods = combinationModifiers {
            let relevant: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
            return event.keyCode == targetKey
                && event.modifierFlags.intersection(relevant) == targetMods.intersection(relevant)
        }
        return event.keyCode == targetKeyCode
    }

    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var registeredHotKey: EventHotKeyRef?
    private var registeredHotKeyHandler: EventHandlerRef?
    // Every monitor installs a handler on the same application target, so each
    // registration needs its own ID for handlers to ignore other monitors' chords.
    private static var lastRegisteredHotKeyID: UInt32 = 0
    private let registeredHotKeyID: EventHotKeyID
    // Tracks the physical chord, independent of the session: after Escape cancels
    // a held chord, it stays down and must not start another session until released.
    private var registeredHotKeyIsDown = false
    private var prepareWorkItem: DispatchWorkItem?
    private var startWorkItem: DispatchWorkItem?
    private var armCancelWorkItem: DispatchWorkItem?
    private var shortTapWorkItem: DispatchWorkItem?
    private var combinationWorkItem: DispatchWorkItem?
    private var targetKeyDown = false
    private var otherKeyPressed = false
    private var armed = false
    private var prepared = false
    private var active = false
    private var combinationKeyDown = false
    private var combinationTriggered = false

    // Double-tap detection
    private var lastTapUpTime: Date?
    private var lastTapWasShort = false
    /// System-wide input counts when the target key went down.
    private var tapInputCounts: [UInt32] = []
    /// Another modifier pressed after the target key went up during a tap report wait.
    private var interruptedByModifier = false
    /// A hold-to-talk combination press that can still end as a quick tap: it
    /// was a fresh press, not the press that stops a hands-free session.
    private var combinationTapCandidate = false
    private var toggleActive = false
    private var sessionGeneration: UInt64 = 0

    private var prepareDelay: TimeInterval
    private var startDelay: TimeInterval
    private var doubleTapWindow: TimeInterval
    private let scheduleAfter: (TimeInterval, DispatchWorkItem) -> Void
    private let now: () -> Date
    private let inputEventCounts: () -> [UInt32]
    private let registerEvents: (() -> (() -> Void))?
    private var unregisterEvents: (() -> Void)?

    init(
        prepareDelay: TimeInterval = 0.15,
        startDelay: TimeInterval = 0.25,
        doubleTapWindow: TimeInterval = 0.35,
        scheduleAfter: @escaping (TimeInterval, DispatchWorkItem) -> Void = { delay, item in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        },
        now: @escaping () -> Date = Date.init,
        inputEventCounts: @escaping () -> [UInt32] = HotkeyMonitor.systemInputEventCounts,
        registerEvents: (() -> (() -> Void))? = nil
    ) {
        self.inputEventCounts = inputEventCounts
        self.registerEvents = registerEvents
        self.prepareDelay = prepareDelay
        self.startDelay = startDelay
        self.doubleTapWindow = doubleTapWindow
        self.scheduleAfter = scheduleAfter
        self.now = now
        Self.lastRegisteredHotKeyID &+= 1
        registeredHotKeyID = EventHotKeyID(signature: 0x4D55_4553, id: Self.lastRegisteredHotKeyID) // "MUES"
    }

    func configureTriggerThreshold(milliseconds: Int) {
        let prepare = HotkeyTriggerTiming.prepareDelay(forThresholdMilliseconds: milliseconds)
        let start = HotkeyTriggerTiming.startDelay(forThresholdMilliseconds: milliseconds)
        guard prepare != prepareDelay || start != startDelay else { return }
        finishActiveSessionBeforeReconfigure()
        prepareDelay = prepare
        startDelay = start
        if isRunning
            && !targetKeyDown
            && !armed
            && !prepared
            && !active
            && !toggleActive
            && !combinationKeyDown {
            restart()
        }
    }

    func start() {
        guard !captureSuspension.isSuspended else { return }
        guard !isRunning else { return }
        synchronizeFeedbackCapture()
        if let registerEvents { unregisterEvents = registerEvents(); return }

        // Carbon registration itself does not require listen access, but the
        // companion global Escape monitor does.
        let hasListenAccess = CGPreflightListenEventAccess()
        fputs("[hotkey] listen event access: \(hasListenAccess)\n", stderr)
        if !hasListenAccess {
            let requested = CGRequestListenEventAccess()
            fputs("[hotkey] requested listen event access: \(requested)\n", stderr)
        }

        if isCombinationMode, registersCombinationGlobally {
            if startRegisteredCombination() {
                startRegisteredCombinationEscapeMonitors()
                return
            }
            fputs("[hotkey] Carbon registration failed; falling back to event monitors\n", stderr)
        }

        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.flagsChanged, .keyDown, .keyUp]) { [weak self] event in
            self?.handle(event)
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown, .keyUp]) { [weak self] event in
            guard let self else { return event }
            if self.shouldHandleLocalEvent(event) {
                let consumed = self.handle(event)
                if consumed { return nil }
            }
            return event
        }

        if globalMonitor != nil || localMonitor != nil {
            fputs("[hotkey] event monitors started\n", stderr)
        } else {
            fputs("[hotkey] failed to start event monitors\n", stderr)
        }
    }

    func stop() {
        captureSuspension.stopped()
        finishActiveSessionBeforeReconfigure()
        cancelCurrentSession()
        if let globalMonitor {
            NSEvent.removeMonitor(globalMonitor)
        }
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
        }
        globalMonitor = nil
        localMonitor = nil
        if let registeredHotKey {
            UnregisterEventHotKey(registeredHotKey)
            self.registeredHotKey = nil
        }
        if let registeredHotKeyHandler {
            RemoveEventHandler(registeredHotKeyHandler)
            self.registeredHotKeyHandler = nil
        }
        registeredHotKeyIsDown = false
        unregisterEvents?(); unregisterEvents = nil
    }

    func configure(keyCode: UInt16) {
        finishActiveSessionBeforeReconfigure()
        combinationModifiers = nil
        combinationKeyCode = nil
        targetKeyCode = keyCode
        if isRunning { restart() }
    }

    func configure(combination config: HotkeyConfig) {
        guard config.isCombination,
              let mods = config.resolvedCombinationModifiers,
              let kc = config.combinationKeyCode else { return }
        finishActiveSessionBeforeReconfigure()
        targetKeyCode = UInt16.max
        combinationModifiers = mods
        combinationKeyCode = kc
        if isRunning { restart() }
    }

    func configure(_ config: HotkeyConfig) {
        if config.isCombination {
            configure(combination: config)
        } else {
            configure(keyCode: config.keyCode)
        }
    }

    func restart() {
        stop()
        start()
    }

    private func restartIfRunning() {
        if isRunning {
            restart()
        }
    }

    private func finishActiveSessionBeforeReconfigure() {
        // The capture owner controls Finish; restarting its listener only resets
        // the gesture. start() restores the admitted session and original guard.
        if feedbackReleaseToggle, feedbackSessionStartedAt != nil { cancelCurrentSession(); return }
        guard feedbackToggle.isPending
            || targetKeyDown
            || armed
            || prepared
            || active
            || toggleActive
            || armCancelWorkItem != nil
            || combinationKeyDown
            || combinationWorkItem != nil else { return }

        let wasToggleActive = toggleActive
        let wasActive = active
        let shouldCancel = prepared || armed || armCancelWorkItem != nil

        cancelCurrentSession()

        if wasToggleActive {
            onToggleStop?()
        } else if wasActive {
            onStop?()
        } else if shouldCancel {
            onCancel?()
        }
    }

    func synchronizeFeedbackCapture() {
        guard feedbackReleaseToggle, let feedbackSessionStartedAt else { return }
        feedbackToggle.synchronize(startedAt: feedbackSessionStartedAt())
        toggleActive = feedbackToggle.active
    }

    /// UI and keyboard starts share ownership so the next shortcut submits either.
    func startToggleMode() {
        guard !hasPendingOrActiveSession else { return }
        toggleActive = true
        lastTapWasShort = false
        lastTapUpTime = nil
        onToggleStart?()
    }

    /// Call externally to stop toggle mode (e.g., from floating indicator click)
    func stopToggleMode() {
        feedbackToggle.cancel()
        if toggleActive {
            toggleActive = false
            fputs("[hotkey] toggle stopped externally\n", stderr)
            onToggleStop?()
        }
    }

    /// Cancel toggle mode without triggering onToggleStop (discard path)
    func cancelToggleMode() {
        feedbackToggle.cancel()
        if toggleActive {
            toggleActive = false
            fputs("[hotkey] toggle cancelled externally\n", stderr)
        }
    }

    /// End an interaction without emitting lifecycle callbacks. The caller owns
    /// audio/transcription cancellation. Reset before calling out so callbacks
    /// cannot leave pending key work alive or stop an already-cancelled session.
    /// Used for both held keys and hands-free sessions; safe to call repeatedly.
    func cancelCurrentSession() {
        feedbackToggle.reset()
        sessionGeneration &+= 1
        cancelTimers()
        targetKeyDown = false
        otherKeyPressed = false
        armed = false
        prepared = false
        active = false
        toggleActive = false
        combinationKeyDown = false
        combinationTriggered = false
        combinationTapCandidate = false
        lastTapWasShort = false
        lastTapUpTime = nil
    }

    var isRunning: Bool {
        globalMonitor != nil || localMonitor != nil || registeredHotKey != nil || unregisterEvents != nil
    }

    var hasPendingOrActiveSession: Bool {
        feedbackToggle.isPending || targetKeyDown || armed || prepared || active || toggleActive || combinationKeyDown
    }

    func suspendForShortcutCapture() {
        guard !captureSuspension.isSuspended else { return }
        let wasRunning = isRunning
        stop()
        captureSuspension.begin(wasRunning: wasRunning)
    }

    func resumeAfterShortcutCapture() {
        if captureSuspension.end() { start() }
    }

    var isToggleRecording: Bool {
        toggleActive
    }

    @discardableResult
    private func handle(_ event: NSEvent) -> Bool {
        // Clipboard copy/paste and direct typing generate their own keyboard
        // events. They must not look like a second physical key and cancel an
        // Fn/hold hotkey that is currently preparing or recording.
        guard !MuesliSyntheticKeyboardEvent.isMarked(event) else { return false }
        // Fn counts as held here, unlike in hotkey combinations; Caps Lock does not.
        if event.type == .keyDown, event.keyCode == 53, !event.isARepeat, !hasPendingOrActiveSession,
           event.modifierFlags.intersection([.command, .control, .option, .shift, .function]).isEmpty {
            onEscapeWithoutSession?()
        }
        if isCombinationMode {
            return handleCombination(event)
        }
        switch event.type {
        case .flagsChanged:
            handleFlagsChanged(keyCode: event.keyCode, flags: event.modifierFlags)
        case .keyDown:
            handleKeyDown(keyCode: event.keyCode)
        default:
            break
        }
        return false
    }

    @discardableResult
    private func handleCombination(_ event: NSEvent) -> Bool {
        let isRepeat = event.type == .keyDown && event.isARepeat
        return handleCombination(
            type: event.type,
            keyCode: event.keyCode,
            flags: event.modifierFlags,
            isRepeat: isRepeat
        )
    }

    @discardableResult
    private func handleCombination(
        type: NSEvent.EventType,
        keyCode: UInt16,
        flags: NSEvent.ModifierFlags,
        isRepeat: Bool
    ) -> Bool {
        if feedbackReleaseToggle {
            return handleFeedbackToggle(type: type, keyCode: keyCode, flags: flags, isRepeat: isRepeat)
        }
        if type == .keyDown && keyCode == 53 {
            if combinationActivation == .pushToTalk,
               combinationKeyDown || prepared || active {
                cancelCurrentSession()
                onCancel?()
                return true
            }
            if toggleActive {
                guard escapeCancelsToggleSession else {
                    // Back out of a pending second press so its hold timer cannot stop
                    // the session, but keep the established toggle.
                    if combinationKeyDown && !combinationTriggered {
                        cancelCombinationPending(notify: false)
                    }
                    return false
                }
                cancelCurrentSession()
                fputs("[hotkey] escape → cancel combination toggle\n", stderr)
                onCancel?()
                return true
            }
            if combinationKeyDown && !combinationTriggered {
                cancelCurrentSession()
                onCancel?()
                return true
            }
            return false
        }

        guard let targetMods = combinationModifiers,
              let targetKey = combinationKeyCode else { return false }

        if type == .flagsChanged, combinationKeyDown,
           HotkeyConfig.supportedCombinationModifiers(from: flags) != targetMods {
            // Another modifier joining the chord interrupts it: not a clean
            // tap. Releasing one of the chord's modifiers still ends the press.
            if !HotkeyConfig.supportedCombinationModifiers(from: flags).isSubset(of: targetMods) {
                combinationTapCandidate = false
            }
            if combinationActivation == .pushToTalk {
                finishCombinationPushToTalk(cancelled: false)
            } else {
                cancelCombinationPending(notify: false)
            }
            return true
        }

        if type == .keyUp, combinationKeyDown, keyCode == targetKey {
            if combinationActivation == .pushToTalk {
                finishCombinationPushToTalk(cancelled: false)
            } else {
                cancelCombinationPending(notify: false)
            }
            return true
        }

        guard type == .keyDown,
              !isRepeat,
              keyCode == targetKey,
              HotkeyConfig.supportedCombinationModifiers(from: flags) == targetMods
        else { return false }

        if combinationActivation == .pushToTalk {
            beginCombinationPushToTalk()
        } else {
            armCombinationToggle()
        }
        return true
    }

    @discardableResult
    private func handleFeedbackToggle(type: NSEvent.EventType, keyCode: UInt16,
                                      flags: NSEvent.ModifierFlags, isRepeat: Bool = false) -> Bool {
        let modifiers = combinationModifiers ?? []
        let key = combinationKeyCode ?? targetKeyCode
        var action: FeedbackCaptureHotkeyState.Action?
        if type == .keyDown, keyCode == key, !isRepeat,
           HotkeyConfig.supportedCombinationModifiers(from: flags) == modifiers {
            action = feedbackToggle.press(now: now())
        } else if feedbackToggle.isPending && (type == .flagsChanged || (type == .keyUp && keyCode == key)) {
            action = feedbackToggle.release(keyReleased: type == .keyUp && keyCode == key,
                modifiersReleased: flags.intersection(modifiers).isEmpty, now: now())
        } else { return false }
        toggleActive = feedbackToggle.active
        if let action {
            switch action { case .start: onToggleStart?(); case .stop: onToggleStop?() }
        }
        return true
    }

    private func armCombinationToggle() {
        guard !combinationKeyDown else { return }
        combinationKeyDown = true
        combinationTriggered = false
        combinationWorkItem?.cancel()
        if !combinationToggleRequiresHold {
            combinationWorkItem = nil
            combinationTriggered = true
            fireCombinationToggle()
            return
        }
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.combinationKeyDown, !self.combinationTriggered else { return }
            self.combinationTriggered = true
            self.combinationWorkItem = nil
            self.fireCombinationToggle()
        }
        combinationWorkItem = item
        scheduleAfter(startDelay, item)
        fputs("[hotkey] combination armed\n", stderr)
    }

    private func beginCombinationPushToTalk() {
        guard !combinationKeyDown else { return }
        combinationTapCandidate = !toggleActive
        tapInputCounts = inputEventCounts()
        interruptedByModifier = false
        combinationKeyDown = true
        targetKeyDown = true
        otherKeyPressed = false
        prepared = false
        active = false
        cancelTimers()
        if toggleActive {
            fireCombinationToggle()
        } else {
            scheduleTimers()
        }
    }

    private func finishCombinationPushToTalk(cancelled: Bool) {
        let wasActive = active
        let wasPrepared = prepared
        let wasTapCandidate = combinationTapCandidate
        combinationTapCandidate = false
        combinationKeyDown = false
        targetKeyDown = false
        prepared = false
        active = false
        cancelTimers()
        if cancelled {
            if wasActive || wasPrepared { onCancel?() }
        } else if wasActive {
            onStop?()
        } else {
            // Released before recording started: a quick tap, reported like the
            // bare key's, just before the press's cancel.
            if wasTapCandidate, tapStayedClean { onShortTap?() }
            if wasPrepared { onCancel?() }
        }
    }

    private func fireCombinationToggle() {
        // Keep the physical press latched until release, including immediate toggles.
        if toggleActive {
            fputs("[hotkey] combination → toggle stop\n", stderr)
            toggleActive = false
            onToggleStop?()
        } else {
            fputs("[hotkey] combination → toggle start\n", stderr)
            toggleActive = true
            onToggleStart?()
        }
    }

    private func cancelCombinationPending(notify: Bool) {
        let wasPending = combinationKeyDown && !combinationTriggered
        combinationWorkItem?.cancel()
        combinationWorkItem = nil
        combinationKeyDown = false
        combinationTriggered = false
        if notify && wasPending {
            onCancel?()
        }
    }

    @discardableResult
    private func startRegisteredCombination() -> Bool {
        guard let keyCode = combinationKeyCode,
              let modifiers = combinationModifiers else { return false }
        var eventTypes = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
        ]
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            muesliRegisteredHotKeyHandler,
            eventTypes.count,
            &eventTypes,
            Unmanaged.passUnretained(self).toOpaque(),
            &registeredHotKeyHandler
        )
        guard status == noErr else { return false }
        guard RegisterEventHotKey(
            UInt32(keyCode),
            carbonModifiers(modifiers),
            registeredHotKeyID,
            GetApplicationEventTarget(),
            0,
            &registeredHotKey
        ) == noErr else {
            RemoveEventHandler(registeredHotKeyHandler)
            registeredHotKeyHandler = nil
            return false
        }
        return true
    }

    /// Carbon owns the registered combination, but it delivers neither Escape nor
    /// modifier changes. Keep narrow monitors so a registered session remains
    /// cancellable and a held chord ends when one of its modifiers is released.
    private func startRegisteredCombinationEscapeMonitors() {
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            guard event.type == .flagsChanged || event.keyCode == 53 || (self?.feedbackReleaseToggle == true && event.type == .keyUp) else { return }
            _ = self?.handle(event)
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            guard let self else { return event }
            if event.type == .flagsChanged || (self.feedbackReleaseToggle && event.type == .keyUp) {
                _ = self.handle(event)
                return event
            }
            guard event.keyCode == 53 else { return event }
            return self.handle(event) ? nil : event
        }
    }

    fileprivate func ownsRegisteredHotKey(_ id: EventHotKeyID) -> Bool {
        id.signature == registeredHotKeyID.signature && id.id == registeredHotKeyID.id
    }

    fileprivate func handleRegisteredHotKey(kind: UInt32) {
        if feedbackReleaseToggle {
            let key = combinationKeyCode ?? targetKeyCode
            if kind == UInt32(kEventHotKeyPressed) {
                _ = handleFeedbackToggle(type: .keyDown, keyCode: key, flags: combinationModifiers ?? [])
            } else if kind == UInt32(kEventHotKeyReleased) {
                let down = CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(key))
                _ = handleFeedbackToggle(type: down ? .flagsChanged : .keyUp, keyCode: key,
                    flags: NSEvent.ModifierFlags(rawValue: UInt(CGEventSource.flagsState(.combinedSessionState).rawValue)))
            }
            return
        }
        switch kind {
        case UInt32(kEventHotKeyPressed):
            guard !registeredHotKeyIsDown else { return }
            registeredHotKeyIsDown = true
            if combinationActivation == .pushToTalk {
                beginCombinationPushToTalk()
            } else {
                armCombinationToggle()
            }
        case UInt32(kEventHotKeyReleased):
            registeredHotKeyIsDown = false
            if combinationActivation == .pushToTalk {
                finishCombinationPushToTalk(cancelled: false)
            } else {
                cancelCombinationPending(notify: false)
            }
        default:
            break
        }
    }

    private func carbonModifiers(_ modifiers: NSEvent.ModifierFlags) -> UInt32 {
        var result: UInt32 = 0
        if modifiers.contains(.command) { result |= UInt32(cmdKey) }
        if modifiers.contains(.control) { result |= UInt32(controlKey) }
        if modifiers.contains(.option) { result |= UInt32(optionKey) }
        if modifiers.contains(.shift) { result |= UInt32(shiftKey) }
        return result
    }


    private func shouldHandleLocalEvent(_ event: NSEvent) -> Bool {
        shouldHandleLocalEvent(
            type: event.type,
            keyCode: event.keyCode,
            firstResponder: NSApp.keyWindow?.firstResponder
        )
    }

    private func shouldHandleLocalEvent(
        type: NSEvent.EventType,
        keyCode: UInt16,
        firstResponder: NSResponder?
    ) -> Bool {
        let isTextEditing = firstResponder is NSTextView || firstResponder is NSTextField
        guard isTextEditing, !allowsStartsWhileEditingText else { return true }

        // Text editing owns fresh hotkey starts, but an already-armed hotkey
        // session must still receive key-up/Escape cleanup events.
        if targetKeyDown || armed || prepared || active || toggleActive || combinationKeyDown {
            return true
        }

        return type == .keyDown && keyCode == 53
    }

    func handleFlagsChanged(keyCode: UInt16, flags: NSEvent.ModifierFlags) {
        guard !feedbackReleaseToggle else { return }
        if keyCode == targetKeyCode {
            let isDown = isModifierDown(keyCode: targetKeyCode, flags: flags)
            if isDown {
                if !targetKeyDown {
                    let owesCancellation = armCancelWorkItem != nil
                    armCancelWorkItem?.cancel()
                    armCancelWorkItem = nil
                    // A new press, double-tap or not, supersedes the last tap's report.
                    shortTapWorkItem?.cancel()
                    shortTapWorkItem = nil
                    targetKeyDown = true
                    otherKeyPressed = false
                    prepared = false
                    tapInputCounts = inputEventCounts()
                    interruptedByModifier = false

                    // If in toggle mode, stop it on next key press
                    if toggleActive {
                        fputs("[hotkey] toggle stop via keypress\n", stderr)
                        toggleActive = false
                        cancelTimers()
                        onToggleStop?()
                        return
                    }

                    let hasOtherModifier = [NSEvent.ModifierFlags.command, .control, .option, .shift, .function]
                        .contains { flags.contains($0) && !isModifierDown(keyCode: targetKeyCode, flags: $0) }
                    if hasOtherModifier {
                        otherKeyPressed = true
                        armed = false
                        lastTapWasShort = false
                        lastTapUpTime = nil
                        cancelTimers()
                        if owesCancellation { onCancel?() }
                        return
                    }

                    // Check for double-tap
                    if doubleTapEnabled,
                       lastTapWasShort,
                       let lastUp = lastTapUpTime,
                       now().timeIntervalSince(lastUp) < doubleTapWindow {
                        // Double-tap detected!
                        fputs("[hotkey] double-tap → toggle start\n", stderr)
                        lastTapWasShort = false
                        lastTapUpTime = nil
                        toggleActive = true
                        cancelTimers()
                        onToggleStart?()
                        return
                    }

                    let generation = sessionGeneration
                    if let onArm {
                        armed = true
                        onArm()
                    }
                    guard sessionGeneration == generation, targetKeyDown else { return }
                    fputs("[hotkey] target key \(targetKeyCode) down\n", stderr)
                    scheduleTimers()
                }
            } else {
                fputs("[hotkey] target key \(targetKeyCode) up\n", stderr)
                let wasDown = targetKeyDown
                let wasArmed = armed
                targetKeyDown = false
                armed = false
                cancelTimers()

                if toggleActive {
                    // Don't stop toggle on key-up — only on next key-down
                    return
                }

                // Track tap timing for double-tap detection. Low trigger thresholds can
                // enter the prepared state quickly, but a release before recording starts
                // should still count as a tap.
                if wasDown && !active && !otherKeyPressed {
                    lastTapWasShort = true
                    lastTapUpTime = now()
                } else {
                    lastTapWasShort = false
                }

                if active {
                    active = false
                    prepared = false
                    onStop?()
                } else if prepared {
                    prepared = false
                    if lastTapWasShort {
                        if doubleTapEnabled { scheduleShortTapReport() } else if tapStayedClean { onShortTap?() }
                    }
                    onCancel?()
                } else if wasArmed {
                    if doubleTapEnabled, lastTapWasShort {
                        scheduleArmCancel()
                    } else {
                        if lastTapWasShort, tapStayedClean { onShortTap?() }
                        onCancel?()
                    }
                }
            }
        } else if targetKeyDown && !toggleActive {
            fputs("[hotkey] canceled by other modifier key \(keyCode)\n", stderr)
            otherKeyPressed = true
            lastTapWasShort = false
            let wasArmed = armed
            armed = false
            cancelTimers()
            if active {
                active = false
                prepared = false
                onStop?()
            } else if prepared {
                prepared = false
                onCancel?()
            } else if wasArmed {
                onCancel?()
            }
        } else if !targetKeyDown && !toggleActive && isModifierDown(keyCode: keyCode, flags: flags) {
            // Another modifier went down after the tap released: not a clean tap.
            interruptedByModifier = true
            shortTapWorkItem?.cancel()
            shortTapWorkItem = nil
        }
    }

    private func isModifierDown(keyCode: UInt16, flags: NSEvent.ModifierFlags) -> Bool {
        switch keyCode {
        case 55, 54: return flags.contains(.command)
        case 56, 60: return flags.contains(.shift)
        case 58, 61: return flags.contains(.option)
        case 59, 62: return flags.contains(.control)
        case 63:     return flags.contains(.function)
        default:     return false
        }
    }

    func handleKeyDown(keyCode: UInt16) {
        guard !feedbackReleaseToggle else { return }
        // Escape cancels any active recording
        if keyCode == 53 {
            // Escape withdraws a quick tap's pending report as well.
            shortTapWorkItem?.cancel()
            shortTapWorkItem = nil
            if toggleActive || active || armed || prepared || armCancelWorkItem != nil {
                cancelCurrentSession()
                onCancel?()
            }
            return
        }

        if targetKeyDown && !toggleActive {
            if keyCode != targetKeyCode {
                fputs("[hotkey] canceled by other key\n", stderr)
                otherKeyPressed = true
                lastTapWasShort = false
                let wasArmed = armed
                armed = false
                cancelTimers()
                if active {
                    active = false
                    prepared = false
                    onStop?()
                } else if prepared {
                    prepared = false
                    onCancel?()
                } else if wasArmed {
                    onCancel?()
                }
            }
        }
    }

    private func scheduleTimers() {
        let delays = timerDelays()
        let generation = sessionGeneration
        let prepare = DispatchWorkItem { [weak self] in
            guard let self, self.sessionGeneration == generation, self.targetKeyDown, !self.otherKeyPressed, !self.prepared, !self.active else { return }
            self.armCancelWorkItem?.cancel()
            self.armCancelWorkItem = nil
            self.prepared = true
            self.armed = false
            self.lastTapWasShort = false // Held long enough — not a tap
            fputs("[hotkey] prepared\n", stderr)
            self.onPrepare?()
        }
        let start = DispatchWorkItem { [weak self] in
            guard let self, self.sessionGeneration == generation, self.targetKeyDown, !self.otherKeyPressed, !self.active else { return }
            self.armCancelWorkItem?.cancel()
            self.armCancelWorkItem = nil
            if !self.prepared {
                self.prepared = true
                self.armed = false
                self.lastTapWasShort = false
                fputs("[hotkey] prepared\n", stderr)
                self.onPrepare?()
            }
            // Preparation can synchronously cancel/reconfigure the interaction.
            guard self.sessionGeneration == generation, self.targetKeyDown, !self.otherKeyPressed else { return }
            self.active = true
            fputs("[hotkey] start\n", stderr)
            self.onStart?()
        }
        prepareWorkItem = prepare
        startWorkItem = start
        scheduleAfter(delays.prepare, prepare)
        scheduleAfter(delays.start, start)
    }

    private func scheduleArmCancel() {
        armCancelWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self,
                  !self.targetKeyDown,
                  !self.toggleActive,
                  !self.prepared,
                  !self.active
            else { return }
            self.armCancelWorkItem = nil
            // Only a short tap waits out the double-tap window; it reports if it stayed clean.
            if self.tapStayedClean { self.onShortTap?() }
            self.onCancel?()
        }
        armCancelWorkItem = item
        scheduleAfter(doubleTapWindow, item)
    }

    /// Input that interrupts a quick tap. The monitor never sees clicks or scrolls,
    /// and misses keys where its event tap is blind, so it reads the system's counts.
    static let shortTapInterruptions: [CGEventType] = [.keyDown, .leftMouseDown, .rightMouseDown,
                                                       .otherMouseDown, .scrollWheel]

    /// Per-type counts of `shortTapInterruptions` from every source since login.
    static func systemInputEventCounts() -> [UInt32] {
        shortTapInterruptions.map { CGEventSource.counterForEventType(.combinedSessionState, eventType: $0) }
    }

    /// No key, click, scroll or follow-up modifier anywhere since the target key went down.
    private var tapStayedClean: Bool { !interruptedByModifier && inputEventCounts() == tapInputCounts }

    /// A prepared tap has already cancelled; report it once no double-tap follows.
    private func scheduleShortTapReport() {
        shortTapWorkItem?.cancel()
        let generation = sessionGeneration
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.sessionGeneration == generation,
                  !self.targetKeyDown, !self.toggleActive, !self.prepared, !self.active
            else { return }
            self.shortTapWorkItem = nil
            if self.tapStayedClean { self.onShortTap?() }
        }
        shortTapWorkItem = item
        scheduleAfter(doubleTapWindow, item)
    }

    private func timerDelays() -> (prepare: TimeInterval, start: TimeInterval) {
        // Only bare modifiers detect double-taps, so chords keep their configured threshold.
        guard doubleTapEnabled, !isCombinationMode else {
            return (prepareDelay, startDelay)
        }
        let guardedStartDelay = max(startDelay, HotkeyTriggerTiming.doubleTapTapGuardDelay)
        let guardedPrepareDelay = max(
            HotkeyTriggerTiming.doubleTapTapGuardDelay,
            min(0.15, max(0, guardedStartDelay - 0.10))
        )
        return (min(guardedPrepareDelay, guardedStartDelay), guardedStartDelay)
    }

    private func cancelTimers() {
        prepareWorkItem?.cancel()
        startWorkItem?.cancel()
        armCancelWorkItem?.cancel()
        shortTapWorkItem?.cancel()
        combinationWorkItem?.cancel()
        prepareWorkItem = nil
        startWorkItem = nil
        armCancelWorkItem = nil
        shortTapWorkItem = nil
        combinationWorkItem = nil
    }

    func setHoldRecordingActiveForTests() {
        targetKeyDown = true
        active = true
    }

    func shouldHandleLocalEventForTests(
        type: NSEvent.EventType,
        keyCode: UInt16,
        firstResponder: NSResponder?
    ) -> Bool {
        shouldHandleLocalEvent(type: type, keyCode: keyCode, firstResponder: firstResponder)
    }

    @discardableResult
    func handleCombinationForTests(
        type: NSEvent.EventType,
        keyCode: UInt16,
        flags: NSEvent.ModifierFlags,
        isRepeat: Bool = false
    ) -> Bool {
        handleCombination(type: type, keyCode: keyCode, flags: flags, isRepeat: isRepeat)
    }

    @discardableResult
    func handleEventForTests(_ event: NSEvent) -> Bool {
        handle(event)
    }

    func handleRegisteredHotKeyPressForTests() {
        handleRegisteredHotKey(kind: UInt32(kEventHotKeyPressed))
    }

    func handleRegisteredHotKeyReleaseForTests(flags: NSEvent.ModifierFlags? = nil, keyStillDown: Bool = false) {
        if feedbackReleaseToggle, let flags {
            _ = handleFeedbackToggle(type: keyStillDown ? .flagsChanged : .keyUp,
                keyCode: combinationKeyCode ?? targetKeyCode, flags: flags)
        } else { handleRegisteredHotKey(kind: UInt32(kEventHotKeyReleased)) }
    }

    var registeredHotKeyIDForTests: EventHotKeyID { registeredHotKeyID }

    func ownsRegisteredHotKeyForTests(_ id: EventHotKeyID) -> Bool {
        ownsRegisteredHotKey(id)
    }
}

private func muesliRegisteredHotKeyHandler(
    _ nextHandler: EventHandlerCallRef?,
    _ event: EventRef?,
    _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let event, let userData else { return OSStatus(eventNotHandledErr) }
    let monitor = Unmanaged<HotkeyMonitor>.fromOpaque(userData).takeUnretainedValue()
    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(
        event,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &hotKeyID
    )
    // Pass other monitors' chords down the handler chain.
    guard status == noErr, monitor.ownsRegisteredHotKey(hotKeyID) else {
        return OSStatus(eventNotHandledErr)
    }
    monitor.handleRegisteredHotKey(kind: GetEventKind(event))
    return noErr
}
