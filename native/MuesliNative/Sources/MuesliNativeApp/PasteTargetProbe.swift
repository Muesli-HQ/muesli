import AppKit
import ApplicationServices
import Foundation

/// Whether the frontmost app's focused element can take a dictation paste.
enum PasteTargetKind: Equatable {
    /// A text role, a search or secure field, or an element with a settable selection.
    case text
    /// No focused element, or a control that never accepts text.
    case notText
    /// Anything else. Terminals, canvases and web content keep today's paste.
    case unknown

    var logName: String {
        switch self {
        case .text: return "text"
        case .notText: return "notText"
        case .unknown: return "unknown"
        }
    }
}

/// Classifies the focused element before a dictation paste. Only a clear
/// "nothing to type into" answer skips the paste; doubt always pastes.
enum PasteTargetProbe {
    /// The whole probe, every AX request included, must finish inside this budget.
    static let axBudget: TimeInterval = 0.05

    private static let textRoles: Set<String> = [
        kAXTextFieldRole as String, kAXTextAreaRole as String, kAXComboBoxRole as String,
    ]
    private static let textSubroles: Set<String> = [
        kAXSearchFieldSubrole as String, kAXSecureTextFieldSubrole as String,
    ]
    /// Controls that never accept pasted text. Generic containers (groups, web
    /// areas, scroll areas, windows) stay `.unknown` because terminals and
    /// canvases report them for their editable surfaces. Tables stay `.unknown`
    /// too: a selected spreadsheet cell (Numbers, Excel) reports AXTable and pastes.
    private static let controlRoles: Set<String> = [
        kAXButtonRole as String, kAXCheckBoxRole as String, kAXListRole as String,
        kAXOutlineRole as String, kAXSliderRole as String,
        kAXPopUpButtonRole as String, kAXImageRole as String, kAXRadioButtonRole as String,
        kAXMenuButtonRole as String, kAXDisclosureTriangleRole as String, kAXBrowserRole as String,
    ]

    nonisolated static func classify(role: String?, subrole: String?, selectedRangeSettable: Bool,
                                     focusError: AXError?) -> PasteTargetKind {
        if let focusError, focusError != .success {
            return focusError == .noValue ? .notText : .unknown
        }
        if let role, textRoles.contains(role) { return .text }
        if let subrole, textSubroles.contains(subrole) { return .text }
        if selectedRangeSettable { return .text }
        if let role, controlRoles.contains(role) { return .notText }
        return .unknown
    }

    @MainActor
    static func probeFrontmost() -> PasteTargetKind {
        let (kind, role) = readFrontmost()
        fputs("[muesli-native] paste_target=\(kind.logName) role=\(role ?? "none")\n", stderr)
        return kind
    }

    /// AX requests to our own process would wait on the main thread they are
    /// made from, so Muesli's windows keep today's paste.
    @MainActor
    private static func readFrontmost() -> (PasteTargetKind, String?) {
        guard AXIsProcessTrusted(),
              let application = NSWorkspace.shared.frontmostApplication,
              application.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            return (.unknown, nil)
        }
        let deadline = Date().addingTimeInterval(axBudget)
        let appElement = AXUIElementCreateApplication(application.processIdentifier)
        guard setTimeout(appElement, deadline: deadline) else { return (.unknown, nil) }
        var focused: CFTypeRef?
        let focusResult = AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &focused)
        guard focusResult == .success else {
            return (classify(role: nil, subrole: nil, selectedRangeSettable: false, focusError: focusResult), nil)
        }
        guard let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return (.unknown, nil) }
        let element = focused as! AXUIElement
        let role = string(element, kAXRoleAttribute, deadline: deadline)
        let subrole = string(element, kAXSubroleAttribute, deadline: deadline)
        var settable = DarwinBoolean(false)
        let rangeSettable = setTimeout(element, deadline: deadline)
            && AXUIElementIsAttributeSettable(element, kAXSelectedTextRangeAttribute as CFString, &settable) == .success
            && settable.boolValue
        // A read lost to the budget only removes evidence, so it can never turn
        // a field into `.notText` unless its role already says it is a control.
        return (classify(role: role, subrole: subrole, selectedRangeSettable: rangeSettable, focusError: nil), role)
    }

    private static func setTimeout(_ element: AXUIElement, deadline: Date) -> Bool {
        let remaining = Float(deadline.timeIntervalSinceNow)
        guard remaining > 0 else { return false }
        return AXUIElementSetMessagingTimeout(element, min(Float(axBudget), remaining)) == .success
    }

    private static func string(_ element: AXUIElement, _ attribute: String, deadline: Date) -> String? {
        guard setTimeout(element, deadline: deadline) else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }
}
