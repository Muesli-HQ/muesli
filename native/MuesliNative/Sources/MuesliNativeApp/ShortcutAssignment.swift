import AppKit

/// Shared by the key recorder and settings tools. Values describe keys, never code.
enum ShortcutAssignment: String, CaseIterable {
    case dictation, computerUse, quil, meetingRecording, feedbackCapture

    var settingID: String {
        switch self {
        case .dictation: "dictation_hotkey"
        case .computerUse: "cua_hotkey"
        case .quil: "quill_hotkey"
        case .meetingRecording: "meeting_hotkey"
        case .feedbackCapture: "feedback_capture_hotkey"
        }
    }

    var label: String {
        switch self {
        case .dictation: "Dictation shortcut key"
        case .computerUse: "Computer use shortcut key"
        case .quil: "Quill shortcut key"
        case .meetingRecording: "Meeting recording shortcut key"
        case .feedbackCapture: "Vidshot shortcut key"
        }
    }

    var keyPath: WritableKeyPath<AppConfig, HotkeyConfig> {
        switch self {
        case .dictation: \.dictationHotkey
        case .computerUse: \.computerUseHotkey
        case .quil: \.quilHotkey
        case .meetingRecording: \.meetingRecordingHotkey
        case .feedbackCapture: \.feedbackCaptureHotkey
        }
    }

    var usesVoiceShortcutRules: Bool {
        switch self {
        case .dictation, .computerUse, .quil: true
        case .meetingRecording, .feedbackCapture: false
        }
    }

    struct CombinationRules: Codable {
        let modifiers: [String]
        let keys: [String]
        let maximumModifiers: Int
        let valueFormat: String
    }

    var combinationRules: CombinationRules {
        return .init(modifiers: Self.modifiers.map(\.name), keys: availableKeyTokens.sorted(),
                     maximumModifiers: Self.modifiers.count,
                     valueFormat: usesVoiceShortcutRules
                        ? "Use modifier names in the supplied order, then a key: control+space. Shift alone cannot start a chord. Command alone requires a digit, space, arrow or function key. Bare modifiers use the listed key: values, including their side." + (self == .dictation ? " In Press to toggle, f13 through f20 also work alone." : "")
                        : "Join modifiers in listed order and one key from the supplied list with +, e.g. control+k. Do not infer left/right for single modifier keys.")
    }

    static let singleKeys: [HotkeyConfig] = (UInt16(0)...127).compactMap { code in
        HotkeyConfig.label(for: code).map { HotkeyConfig(keyCode: code, label: $0) }
    }
    var assignableSingleKeys: [HotkeyConfig] { self == .feedbackCapture ? [] : Self.singleKeys }

    private static let modifiers: [(name: String, flags: NSEvent.ModifierFlags)] = [
        ("command", .command), ("control", .control), ("option", .option), ("shift", .shift)
    ]
    // Persisted hotkeys contain physical key codes. Tool values are a small,
    // deterministic vocabulary, independent of the user's input source.
    private static func token(for code: UInt16) -> String? {
        switch code {
        case 24: "equal"
        case 27: "minus"
        case 30: "right_bracket"
        case 33: "left_bracket"
        case 39: "quote"
        case 41: "semicolon"
        case 42: "backslash"
        case 43: "comma"
        case 44: "slash"
        case 47: "period"
        case 50: "grave"
        case 123: "left"
        case 124: "right"
        case 125: "down"
        case 126: "up"
        default: HotkeyConfig.keyLabel(for: code)?.lowercased()
        }
    }

    private static let codeByToken: [String: UInt16] = Dictionary(uniqueKeysWithValues:
        (UInt16(0)...127).compactMap { code in token(for: code).map { ($0, code) } })

    func allowsCombinationKey(_ code: UInt16) -> Bool {
        switch self {
        case .dictation, .computerUse, .quil: HotkeyConfig.keyLabel(for: code) != nil
        case .meetingRecording:
            HotkeyConfig.letterLabel(for: code) != nil || HotkeyConfig.digitAndFunctionKeyLabels[code] != nil
        case .feedbackCapture: HotkeyConfig.letterLabel(for: code) != nil
        }
    }

    private var availableKeyTokens: [String] {
        Self.codeByToken.compactMap { name, code in allowsCombinationKey(code) ? name : nil }
    }

    static let letterDigitFunctionKeyRange = "A–Z, 0–9, or F1–F20"

    var formatHint: String {
        switch self {
        case .dictation: ShortcutHotkeyPolicy.voiceShortcutMessage + " In Press to toggle, F13–F20 also work alone."
        case .computerUse, .quil: ShortcutHotkeyPolicy.voiceShortcutMessage
        case .meetingRecording: "Use a single modifier, or hold one or more of ⌘, ⌃, ⌥, ⇧ and press \(Self.letterDigitFunctionKeyRange)."
        case .feedbackCapture: "Hold one or more of ⌘, ⌃, ⌥, ⇧ and press a letter (A–Z)."
        }
    }

    static func value(for hotkey: HotkeyConfig) -> String {
        if hotkey == .unassigned { return "none" }
        guard hotkey.isCombination, let flags = hotkey.resolvedCombinationModifiers,
              let code = hotkey.combinationKeyCode, let name = token(for: code) else {
            return "key:\(hotkey.keyCode)"
        }
        return (modifiers.filter { flags.contains($0.flags) }.map(\.name) + [name]).joined(separator: "+")
    }

    func hotkey(for value: String) -> HotkeyConfig? {
        if let key = assignableSingleKeys.first(where: { Self.value(for: $0) == value }) { return key }
        if self == .dictation,
           let code = Self.codeByToken[value],
           HotkeyConfig.standaloneDictationKeyCodes.contains(code) {
            return HotkeyConfig.combination(modifiers: [], keyCode: code)
        }
        let parts = value.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2, parts.count - 1 <= Self.modifiers.count,
              let name = parts.last, let code = Self.codeByToken[name] else { return nil }
        var flags: NSEvent.ModifierFlags = []
        for name in parts.dropLast() {
            guard let modifier = Self.modifiers.first(where: { $0.name == name }),
                  !flags.contains(modifier.flags) else { return nil }
            flags.insert(modifier.flags)
        }
        let key = HotkeyConfig.combination(modifiers: flags, keyCode: code)
        guard ShortcutHotkeyPolicy.allowsCombination(key, action: self) else { return nil }
        return Self.value(for: key) == value ? key : nil
    }

    @MainActor
    func update(_ hotkey: HotkeyConfig, controller: MuesliController) -> ShortcutHotkeyUpdateResult {
        switch self {
        case .dictation: controller.updateDictationHotkey(hotkey)
        case .computerUse: controller.updateComputerUseHotkey(hotkey)
        case .quil: controller.updateQuilHotkey(hotkey)
        case .meetingRecording: controller.updateMeetingRecordingHotkey(hotkey)
        case .feedbackCapture: controller.updateFeedbackCaptureHotkey(hotkey)
        }
    }
}

/// Global shortcuts that can be enabled independently of dictation.
struct OptionalShortcut {
    let target: ShortcutAssignment
    let name: String
    let toggleID: String
    let enabled: WritableKeyPath<AppConfig, Bool>
    let defaultKey: HotkeyConfig

    static let computerUse = Self(target: .computerUse, name: "Computer Use", toggleID: "cua_shortcut",
                                  enabled: \.enableComputerUseHotkey, defaultKey: .computerUseDefault)
    static let quil = Self(target: .quil, name: "Quill", toggleID: "quill",
                           enabled: \.enableQuilMode, defaultKey: .quilDefault)
    static let meeting = Self(target: .meetingRecording, name: "Meeting Recording", toggleID: "meeting_shortcut",
                              enabled: \.enableMeetingRecordingHotkey, defaultKey: .meetingRecordingDefault)
    static let vidshot = Self(target: .feedbackCapture, name: "Vidshot", toggleID: "feedback_capture",
                              enabled: \.enableFeedbackCapture, defaultKey: .feedbackCaptureDefault)
    static let all = [computerUse, quil, meeting, vidshot]

    var assignmentPrompt: String { "Assign a shortcut to enable \(name)." }
}
