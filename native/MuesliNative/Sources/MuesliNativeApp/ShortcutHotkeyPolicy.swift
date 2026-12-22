import AppKit

enum ShortcutHotkeyUpdateResult: Equatable {
    case updated(notice: String?)
    case conflict(message: String)
    case unavailable(message: String)

    var message: String? {
        switch self {
        case .updated(let notice):
            return notice
        case .conflict(let message), .unavailable(let message):
            return message
        }
    }

    var didUpdate: Bool {
        switch self {
        case .updated:
            return true
        case .conflict, .unavailable:
            return false
        }
    }

    static var updated: ShortcutHotkeyUpdateResult {
        .updated(notice: nil)
    }
}

struct ShortcutHotkeyPolicy {
    /// Shared validation for physical recording and settings-tool values.
    /// Moved from the signed shortcut-recorder foundation.
    static func allowsCombination(_ hotkey: HotkeyConfig, action: ShortcutAssignment) -> Bool {
        guard let keyCode = hotkey.combinationKeyCode, action.allowsCombinationKey(keyCode),
              let modifiers = hotkey.resolvedCombinationModifiers, !modifiers.isEmpty else { return false }
        return !action.usesVoiceShortcutRules || hotkey.isValidVoiceShortcut
    }

    static func dictationActivationUnavailableReason(
        state: DictationState,
        hasHotkeySession: Bool,
        isCapturingShortcut: Bool
    ) -> String? {
        guard state == .idle, !hasHotkeySession, !isCapturingShortcut else {
            return "Finish dictation or shortcut recording before changing activation."
        }
        return nil
    }

    static func conflictMessage(with action: String, hotkey: HotkeyConfig) -> String {
        "This shortcut overlaps with \(action) (\(hotkey.displayLabel)). Choose a different shortcut."
    }

    private static func conflict(with action: String, hotkey: HotkeyConfig) -> ShortcutHotkeyUpdateResult {
        .conflict(message: conflictMessage(with: action, hotkey: hotkey))
    }
    static let commonGlobalShortcutWarning = "This shortcut is commonly used by other apps. muesli listens globally, so choose a less common combination if it conflicts with your workflow."
    static let commandSpaceWarning = "Command-Space may already open Spotlight or switch input sources. Choose another shortcut, or change the conflicting shortcut in System Settings > Keyboard > Keyboard Shortcuts."
    static let pasteConflictMessage = "muesli uses this shortcut to paste. Choose a different shortcut."
    static let voiceChordFormat = "Hold Control, Option, or Command–Shift with a letter, digit, punctuation key, Space, arrow, or F1–F20. With Command alone, use a digit, Space, arrow, or F1–F20."
    static let voiceShortcutMessage = "Press a single modifier, or use a combination. " + voiceChordFormat
    static let standaloneKeyModeMessage = "Standalone F13–F20 keys require Press to toggle. Choose a modifier or a combination for Hold to talk."
    static let toggleShortcutMessage = "Press F13–F20 alone or use a combination. " + voiceChordFormat

    // The previous Quill policy allowed any single chord modifier.
    // Keep an existing assignment usable when re-enabling the feature.
    private static func isLegacyQuilShortcut(_ hotkey: HotkeyConfig) -> Bool {
        guard let flags = hotkey.resolvedCombinationModifiers, flags == .command || flags == .shift,
              let key = hotkey.combinationKeyCode else { return false }
        return HotkeyConfig.letterLabel(for: key) != nil || HotkeyConfig.digitAndFunctionKeyLabels[key] != nil
    }

    static func validateQuilHotkey(
        _ hotkey: HotkeyConfig,
        dictationHotkey: HotkeyConfig,
        computerUseHotkey: HotkeyConfig,
        isComputerUseEnabled: Bool,
        meetingRecordingHotkey: HotkeyConfig,
        isMeetingRecordingEnabled: Bool,
        enablingSavedShortcut: Bool = false
    ) -> ShortcutHotkeyUpdateResult {
        guard hotkey != .unassigned else { return .unavailable(message: OptionalShortcut.quil.assignmentPrompt) }
        guard hotkey.isValidVoiceShortcut || (enablingSavedShortcut && isLegacyQuilShortcut(hotkey)) else {
            return .conflict(message: voiceShortcutMessage)
        }
        if hotkeysConflict(hotkey, dictationHotkey) {
            return conflict(with: "Dictation", hotkey: dictationHotkey)
        }
        if isComputerUseEnabled && hotkeysConflict(hotkey, computerUseHotkey) {
            return conflict(with: "Computer Use Command", hotkey: computerUseHotkey)
        }
        if isMeetingRecordingEnabled && hotkeysConflict(hotkey, meetingRecordingHotkey) {
            return conflict(with: "Meeting Recording", hotkey: meetingRecordingHotkey)
        }
        return .updated(notice: commonGlobalShortcutWarning(for: hotkey))
    }

    /// Bare modifiers start only when pressed alone: HotkeyMonitor rejects other
    /// held modifiers and cancels pending holds on later modifiers or keys;
    /// feedback admission refuses active dictation. Keep the shared overlap rule unchanged.
    static func feedbackCaptureHotkeysConflict(_ a: HotkeyConfig, _ b: HotkeyConfig) -> Bool {
        a.isCombination && b.isCombination && hotkeysConflict(a, b)
    }

    static func validateFeedbackCaptureHotkey(_ hotkey: HotkeyConfig, config: AppConfig) -> ShortcutHotkeyUpdateResult {
        guard hotkey != .unassigned else { return .unavailable(message: OptionalShortcut.vidshot.assignmentPrompt) }
        guard allowsCombination(hotkey, action: .feedbackCapture) else {
            return .conflict(message: ShortcutAssignment.feedbackCapture.formatHint)
        }
        let others: [(String, HotkeyConfig, Bool)] = [
            ("Dictation", config.dictationHotkey, true),
            ("Computer Use Command", config.computerUseHotkey, config.enableComputerUseHotkey),
            ("Quill", config.quilHotkey, config.enableQuilMode),
            ("Meeting Recording", config.meetingRecordingHotkey, config.enableMeetingRecordingHotkey)
        ]
        for (name, key, enabled) in others where enabled && feedbackCaptureHotkeysConflict(hotkey, key) {
            return conflict(with: name, hotkey: key)
        }
        return .updated
    }

    static func hotkeysConflict(_ a: HotkeyConfig, _ b: HotkeyConfig) -> Bool {
        guard a != .unassigned, b != .unassigned else { return false }
        if a.isCombination != b.isCombination {
            let bare = a.isCombination ? b : a
            let chord = a.isCombination ? a : b
            guard let modifier = modifierFlag(for: bare.keyCode),
                  let modifiers = chord.resolvedCombinationModifiers else { return false }
            // Chords are side-independent, so either physical Control key, for
            // example, overlaps a chord containing Control.
            return modifiers.contains(modifier)
        }
        if a.isCombination {
            guard a.combinationKeyCode == b.combinationKeyCode,
                  let lhs = a.resolvedCombinationModifiers,
                  let rhs = b.resolvedCombinationModifiers else { return false }
            // Ctrl-D and Ctrl-Shift-D can trigger in sequence as modifiers are
            // added; sharing only a modifier with a different base key is safe.
            return lhs.isSubset(of: rhs) || rhs.isSubset(of: lhs)
        }
        return a.keyCode == b.keyCode
    }

    static func modifierFlag(for keyCode: UInt16) -> NSEvent.ModifierFlags? {
        switch keyCode {
        case 54, 55: return .command
        case 56, 60: return .shift
        case 58, 61: return .option
        case 59, 62: return .control
        default: return nil
        }
    }

    static func validateDictationHotkey(
        _ hotkey: HotkeyConfig,
        computerUseHotkey: HotkeyConfig,
        isComputerUseEnabled: Bool,
        meetingRecordingHotkey: HotkeyConfig = .meetingRecordingDefault,
        isMeetingRecordingEnabled: Bool = false
    ) -> ShortcutHotkeyUpdateResult {
        guard hotkey.isValidDictationShortcut else {
            return .conflict(message: voiceShortcutMessage)
        }
        if isComputerUseEnabled && hotkeysConflict(hotkey, computerUseHotkey) {
            return conflict(with: "Computer Use Command", hotkey: computerUseHotkey)
        }
        if isMeetingRecordingEnabled && hotkeysConflict(hotkey, meetingRecordingHotkey) {
            return conflict(with: "Meeting Recording", hotkey: meetingRecordingHotkey)
        }
        return .updated(notice: commonGlobalShortcutWarning(for: hotkey))
    }

    /// Onboarding dictation setup takes precedence over every secondary feature shortcut
    /// (Quill, Computer Use, Meeting Recording, Vidshot) so first-time users never see
    /// conflicts for features they haven't configured yet.
    static func validateOnboardingDictationHotkey(
        _ hotkey: HotkeyConfig,
        activation: HotkeyMonitor.CombinationActivation,
        pasteHotkey: HotkeyConfig? = nil
    ) -> ShortcutHotkeyUpdateResult {
        if activation == .toggle && !hotkey.isCombination {
            return .conflict(message: "Choose a key combination or F13–F20 for Press to toggle.")
        }
        if hotkey.isStandaloneDictationKey && activation != .toggle {
            return .conflict(message: standaloneKeyModeMessage)
        }
        guard hotkey.isValidDictationShortcut else {
            return .conflict(message: voiceShortcutMessage)
        }
        if hotkey.isCombination, let pasteHotkey, hotkeysConflict(hotkey, pasteHotkey) {
            return .conflict(message: pasteConflictMessage)
        }
        return .updated(notice: commonGlobalShortcutWarning(for: hotkey))
    }

    /// Disables any secondary feature hotkey that overlaps with the dictation shortcut
    /// chosen during onboarding so Dictation cleanly owns the binding.
    static func applyOnboardingDictationPrecedence(hotkey: HotkeyConfig, to config: inout AppConfig) {
        if config.enableQuilMode, hotkeysConflict(hotkey, config.quilHotkey) {
            config.enableQuilMode = false
        }
        if config.enableComputerUseHotkey, hotkeysConflict(hotkey, config.computerUseHotkey) {
            config.enableComputerUseHotkey = false
        }
        if config.enableMeetingRecordingHotkey, hotkeysConflict(hotkey, config.meetingRecordingHotkey) {
            config.enableMeetingRecordingHotkey = false
        }
        if config.enableFeedbackCapture, feedbackCaptureHotkeysConflict(hotkey, config.feedbackCaptureHotkey) {
            config.enableFeedbackCapture = false
        }
    }

    static func validateComputerUseHotkey(
        _ hotkey: HotkeyConfig,
        dictationHotkey: HotkeyConfig,
        isComputerUseEnabled: Bool,
        meetingRecordingHotkey: HotkeyConfig = .meetingRecordingDefault,
        isMeetingRecordingEnabled: Bool = false
    ) -> ShortcutHotkeyUpdateResult {
        guard hotkey != .unassigned else { return .unavailable(message: OptionalShortcut.computerUse.assignmentPrompt) }
        guard hotkey.isValidVoiceShortcut else { return .conflict(message: voiceShortcutMessage) }
        if hotkeysConflict(hotkey, dictationHotkey) {
            return conflict(with: "Dictation", hotkey: dictationHotkey)
        }
        if isMeetingRecordingEnabled && hotkeysConflict(hotkey, meetingRecordingHotkey) {
            return conflict(with: "Meeting Recording", hotkey: meetingRecordingHotkey)
        }
        return .updated(notice: commonGlobalShortcutWarning(for: hotkey))
    }

    static func validateMeetingRecordingHotkey(
        _ hotkey: HotkeyConfig,
        dictationHotkey: HotkeyConfig,
        computerUseHotkey: HotkeyConfig,
        isComputerUseEnabled: Bool
    ) -> ShortcutHotkeyUpdateResult {
        guard hotkey != .unassigned else { return .unavailable(message: OptionalShortcut.meeting.assignmentPrompt) }
        if hotkeysConflict(hotkey, dictationHotkey) {
            return conflict(with: "Dictation", hotkey: dictationHotkey)
        }
        if isComputerUseEnabled && hotkeysConflict(hotkey, computerUseHotkey) {
            return conflict(with: "Computer Use Command", hotkey: computerUseHotkey)
        }
        return .updated(notice: commonGlobalShortcutWarning(for: hotkey))
    }

    static func commonGlobalShortcutWarning(for hotkey: HotkeyConfig) -> String? {
        guard hotkey.isCombination,
              let modifiers = hotkey.resolvedCombinationModifiers,
              let keyCode = hotkey.combinationKeyCode else { return nil }

        if modifiers == .command, keyCode == 49 { return commandSpaceWarning }

        let commonAppShortcuts: Set<HotkeySignature> = [
            HotkeySignature(modifiers: [.command], keyCode: 12), // Cmd+Q
            HotkeySignature(modifiers: [.command], keyCode: 13), // Cmd+W
            HotkeySignature(modifiers: [.command], keyCode: 15), // Cmd+R
            HotkeySignature(modifiers: [.command, .shift], keyCode: 15), // Cmd+Shift+R
        ]
        let signature = HotkeySignature(modifiers: modifiers, keyCode: keyCode)
        return commonAppShortcuts.contains(signature) ? commonGlobalShortcutWarning : nil
    }

    static func resolvedComputerUseHotkeyWhenEnabling(
        currentHotkey: HotkeyConfig,
        dictationHotkey: HotkeyConfig,
        meetingRecordingHotkey: HotkeyConfig = .meetingRecordingDefault,
        isMeetingRecordingEnabled: Bool = false
    ) -> (hotkey: HotkeyConfig, result: ShortcutHotkeyUpdateResult) {
        (currentHotkey, validateComputerUseHotkey(
            currentHotkey,
            dictationHotkey: dictationHotkey,
            isComputerUseEnabled: true,
            meetingRecordingHotkey: meetingRecordingHotkey,
            isMeetingRecordingEnabled: isMeetingRecordingEnabled
        ))
    }

    private struct HotkeySignature: Hashable {
        let modifiersRawValue: UInt
        let keyCode: UInt16

        init(modifiers: NSEvent.ModifierFlags, keyCode: UInt16) {
            self.modifiersRawValue = UInt(HotkeyConfig.supportedCombinationModifiers(from: modifiers).rawValue)
            self.keyCode = keyCode
        }
    }
}
