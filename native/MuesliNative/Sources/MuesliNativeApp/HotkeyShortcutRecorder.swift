import AppKit
import Observation

/// Records either one bare modifier or a modifier chord, and completes only after
/// every recorded key is released so resumed global monitors never see its tail.
struct HotkeyShortcutCaptureState {
    let target: ShortcutAssignment
    let requiresCombination: Bool
    let allowsStandaloneDictationKey: Bool
    private(set) var completed: HotkeyConfig?
    private(set) var rejectedChord = false
    private var bareModifierKeyCode: UInt16?
    private var shiftUsedForNavigation = false
    private var pendingCombination: HotkeyConfig?
    private var combinationKeyIsDown = false

    init(target: ShortcutAssignment, requiresCombination: Bool = false, dictationIsToggle: Bool = false) {
        self.allowsStandaloneDictationKey = target == .dictation && (requiresCombination || dictationIsToggle)
        self.target = target
        self.requiresCombination = requiresCombination || target == .feedbackCapture
    }

    private static let heldModifierFlags: NSEvent.ModifierFlags = [.command, .control, .option, .shift, .function]

    mutating func navigationTabDown(shiftHeld: Bool) {
        bareModifierKeyCode = nil
        shiftUsedForNavigation = shiftHeld
    }

    mutating func keyDown(keyCode: UInt16, flags: NSEvent.ModifierFlags, isRepeat: Bool) {
        bareModifierKeyCode = nil
        guard pendingCombination == nil, !isRepeat else { return }
        let modifiers = HotkeyConfig.supportedCombinationModifiers(from: flags)
        let candidate = HotkeyConfig.combination(modifiers: modifiers, keyCode: keyCode)
        guard (allowsStandaloneDictationKey && candidate.isStandaloneDictationKey)
                || ShortcutHotkeyPolicy.allowsCombination(candidate, action: target) else {
            rejectedChord = true
            return
        }
        rejectedChord = false
        pendingCombination = candidate
        combinationKeyIsDown = true
    }

    mutating func keyUp(keyCode: UInt16, flags: NSEvent.ModifierFlags) {
        if pendingCombination?.combinationKeyCode == keyCode {
            combinationKeyIsDown = false
        }
        completeCombinationIfReleased(flags: flags)
    }

    mutating func flagsChanged(keyCode: UInt16, flags: NSEvent.ModifierFlags) {
        defer { completeCombinationIfReleased(flags: flags) }
        if shiftUsedForNavigation, Self.modifierFlag(for: keyCode) == .shift, !flags.contains(.shift) {
            shiftUsedForNavigation = false
            return
        }
        guard pendingCombination == nil else { return }
        guard let label = HotkeyConfig.label(for: keyCode) else {
            bareModifierKeyCode = nil
            rejectedChord = true
            return
        }
        let otherModifiers = flags.intersection(Self.heldModifierFlags)
            .subtracting(Self.modifierFlag(for: keyCode))
        if Self.isModifierDown(keyCode: keyCode, flags: flags) {
            // Only a modifier pressed on its own can become a bare-modifier shortcut.
            bareModifierKeyCode = otherModifiers.isEmpty ? keyCode : nil
        } else if bareModifierKeyCode == keyCode {
            bareModifierKeyCode = nil
            if otherModifiers.isEmpty {
                if requiresCombination {
                    rejectedChord = true
                } else {
                    rejectedChord = false
                    completed = HotkeyConfig(keyCode: keyCode, label: label)
                }
            }
        } else {
            bareModifierKeyCode = nil
            if otherModifiers.isEmpty { rejectedChord = true }
        }
    }

    private mutating func completeCombinationIfReleased(flags: NSEvent.ModifierFlags) {
        guard let pendingCombination, !combinationKeyIsDown,
              HotkeyConfig.supportedCombinationModifiers(from: flags).isEmpty else { return }
        completed = pendingCombination
    }

    private static func modifierFlag(for keyCode: UInt16) -> NSEvent.ModifierFlags {
        switch keyCode {
        case 55, 54: return .command
        case 56, 60: return .shift
        case 58, 61: return .option
        case 59, 62: return .control
        case 63: return .function
        default: return []
        }
    }

    private static func isModifierDown(keyCode: UInt16, flags: NSEvent.ModifierFlags) -> Bool {
        let flag = modifierFlag(for: keyCode)
        return !flag.isEmpty && flags.contains(flag)
    }
}

/// Owns one Shortcuts-page capture: global hotkey monitors stay suspended from
/// start until commit, Escape, or teardown, and are resumed before saving.
@MainActor @Observable
final class HotkeyShortcutRecorder {
    static let busyMessage = "Finish recording or processing before changing shortcuts."
    static let installFailedMessage = "Could not start shortcut recording. Try again."

    private(set) var heldModifiers = NSEvent.ModifierFlags()
    private(set) var target: ShortcutAssignment?
    private(set) var rejectedChord = false
    private(set) var requiresCombination = false
    /// The window that was key when capture started; only its resignation ends capture.
    private(set) weak var window: NSWindow?
    private var state: HotkeyShortcutCaptureState?
    private var monitor: Any?
    private var timeoutTask: Task<Void, Never>?
    private var release: (() -> Void)?
    private let addMonitor: (@escaping (NSEvent) -> NSEvent?) -> Any?
    private let removeMonitor: (Any) -> Void
    private let keyWindow: @MainActor () -> NSWindow?
    private let timeout: Duration

    init(
        addMonitor: @escaping (@escaping (NSEvent) -> NSEvent?) -> Any? = {
            NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged], handler: $0)
        },
        removeMonitor: @escaping (Any) -> Void = { NSEvent.removeMonitor($0) },
        keyWindow: @escaping @MainActor () -> NSWindow? = { NSApp?.keyWindow },
        timeout: Duration = .seconds(30)
    ) {
        self.addMonitor = addMonitor
        self.removeMonitor = removeMonitor
        self.keyWindow = keyWindow
        self.timeout = timeout
    }

    /// Returns a message when capture could not start.
    func start(
        _ target: ShortcutAssignment,
        requiresCombination: Bool = false,
        dictationIsToggle: Bool = false,
        builderModifiers: ((NSEvent.ModifierFlags) -> NSEvent.ModifierFlags)? = nil,
        acquire: () -> Bool,
        release: @escaping () -> Void,
        commit: @escaping (HotkeyConfig) -> Void
    ) -> String? {
        cancel()
        guard acquire() else { return Self.busyMessage }
        self.release = release
        self.target = target
        let capture = HotkeyShortcutCaptureState(target: target, requiresCombination: requiresCombination, dictationIsToggle: dictationIsToggle)
        self.requiresCombination = capture.requiresCombination
        window = keyWindow()
        state = capture
        monitor = addMonitor { [weak self] event in
            guard let self else { return event }
            return self.handle(event, builderModifiers: builderModifiers, commit: commit) ? nil : event
        }
        guard monitor != nil else {
            cancel()
            return Self.installFailedMessage
        }
        // Every global shortcut stays paused while capture is open.
        timeoutTask = Task { [weak self, timeout] in
            do { try await Task.sleep(for: timeout) } catch { return }
            self?.cancel()
        }
        return nil
    }

    func windowDidResignKey(_ resigned: NSWindow?) {
        guard let window, resigned === window else { return }
        cancel()
    }

    func cancel() {
        if let monitor { removeMonitor(monitor) }
        monitor = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        target = nil
        window = nil
        state = nil
        heldModifiers = []
        rejectedChord = false
        requiresCombination = false
        let finish = release
        release = nil
        finish?()
    }

    /// Returns true when the event belongs to the recorder and must not reach the app.
    private func handle(_ event: NSEvent, builderModifiers: ((NSEvent.ModifierFlags) -> NSEvent.ModifierFlags)?, commit: (HotkeyConfig) -> Void) -> Bool {
        guard var state else { return false }
        if let window, let eventWindow = event.window, eventWindow !== window { return false }
        let physical = HotkeyConfig.supportedCombinationModifiers(from: event.modifierFlags)
        if builderModifiers != nil {
            heldModifiers = physical
            // Tab and Shift-Tab are navigation, and never a valid shortcut anchor.
            if event.type != .flagsChanged && event.keyCode == 48 && physical.subtracting(.shift).isEmpty {
                if event.type == .keyDown {
                    state.navigationTabDown(shiftHeld: physical.contains(.shift))
                    self.state = state
                }
                return false
            }
        }
        switch event.type {
        case .keyDown:
            if event.keyCode == 53 {
                cancel()
                return true
            }
            let flags = builderModifiers?(physical) ?? event.modifierFlags
            state.keyDown(keyCode: event.keyCode, flags: flags, isRepeat: event.isARepeat)
        case .keyUp:
            state.keyUp(keyCode: event.keyCode, flags: event.modifierFlags)
        case .flagsChanged:
            state.flagsChanged(keyCode: event.keyCode, flags: event.modifierFlags)
        default:
            return false
        }
        self.state = state
        rejectedChord = state.rejectedChord
        if let hotkey = state.completed {
            if builderModifiers != nil {
                // Deliver each released gesture to the open builder. It ends capture when it accepts a shortcut.
                self.state = HotkeyShortcutCaptureState(target: state.target)
            } else {
                // Settings saves may reconfigure and start the global monitors.
                cancel()
            }
            commit(hotkey)
        }
        return event.type != .flagsChanged
    }
}
