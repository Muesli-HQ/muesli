import AppKit
import ApplicationServices
import Foundation

/// Whether the focused element (frontmost app and keyboard focus) can take a dictation paste.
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

    /// Combines the frontmost app's focus with the system-wide keyboard focus.
    /// Launcher panels (Raycast, Alfred, Spotlight) hold the keyboard focus without
    /// becoming frontmost, so the frontmost answer alone can describe the wrong app.
    /// Only agreeing evidence skips the paste; any doubt keeps today's paste.
    nonisolated static func combine(frontmost: PasteTargetKind, systemWide: PasteTargetKind?,
                                    samePid: Bool) -> PasteTargetKind {
        guard let systemWide else { return frontmost == .notText ? .unknown : frontmost }
        if systemWide == frontmost { return frontmost }
        // Another process holds the keyboard focus on a text element: it gets the paste.
        if !samePid, systemWide == .text { return .text }
        return .unknown
    }

    @MainActor
    static func probeFrontmost() -> PasteTargetKind {
        let (kind, role, focus) = readFocus()
        fputs("[muesli-native] paste_target=\(kind.logName) role=\(role ?? "none") focus=\(focus)\n", stderr)
        return kind
    }

    /// AX requests to our own process would wait on the main thread they are
    /// made from, so Muesli's windows keep today's paste. Every request shares
    /// one `axBudget` deadline; a request lost to it only removes evidence.
    @MainActor
    private static func readFocus() -> (PasteTargetKind, String?, String) {
        let ownPid = ProcessInfo.processInfo.processIdentifier
        guard AXIsProcessTrusted(),
              let application = NSWorkspace.shared.frontmostApplication,
              application.processIdentifier != ownPid else {
            return (.unknown, nil, "none")
        }
        let deadline = Date().addingTimeInterval(axBudget)

        // The keyboard focus first: it can sit in a nonactivating panel of another app.
        var systemWide: (kind: PasteTargetKind, role: String?)?
        var systemWidePid: pid_t?
        if let systemFocus = readSystemWideFocus(deadline: deadline) {
            let (result, focused) = systemFocus
            if result != .success {
                systemWide = (classify(role: nil, subrole: nil, selectedRangeSettable: false, focusError: result), nil)
            } else if let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() {
                let element = focused as! AXUIElement
                var pid: pid_t = 0
                if AXUIElementGetPid(element, &pid) == .success {
                    if pid == ownPid { return (.unknown, nil, "muesli") }
                    systemWidePid = pid
                    systemWide = describe(element, deadline: deadline)
                } else {
                    systemWide = (.unknown, nil)
                }
            } else {
                systemWide = (.unknown, nil)
            }
        }

        let frontmost = readApplicationFocus(application.processIdentifier, deadline: deadline)
        let samePid = systemWidePid.map { $0 == application.processIdentifier } ?? true
        let kind = combine(frontmost: frontmost.kind, systemWide: systemWide?.kind, samePid: samePid)
        let focus = systemWide == nil ? "unread" : (samePid ? "frontmost" : "other_app")
        return (kind, samePid ? frontmost.role : systemWide?.role, focus)
    }

    /// The system-wide focused element, read with a bounded timeout. Nil when the
    /// budget is already spent.
    private static func readSystemWideFocus(deadline: Date) -> (AXError, CFTypeRef?)? {
        let systemElement = AXUIElementCreateSystemWide()
        guard setTimeout(systemElement, deadline: deadline) else { return nil }
        // The system-wide element's timeout is the process-wide AX default; restore it (0 = system default).
        defer { _ = AXUIElementSetMessagingTimeout(systemElement, 0) }
        var focused: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(systemElement, kAXFocusedUIElementAttribute as CFString, &focused)
        return (result, focused)
    }

    private static func readApplicationFocus(_ pid: pid_t, deadline: Date) -> (kind: PasteTargetKind, role: String?) {
        let appElement = AXUIElementCreateApplication(pid)
        guard setTimeout(appElement, deadline: deadline) else { return (.unknown, nil) }
        var focused: CFTypeRef?
        let focusResult = AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &focused)
        guard focusResult == .success else {
            return (classify(role: nil, subrole: nil, selectedRangeSettable: false, focusError: focusResult), nil)
        }
        guard let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return (.unknown, nil) }
        return describe(focused as! AXUIElement, deadline: deadline)
    }

    private static func describe(_ element: AXUIElement, deadline: Date) -> (kind: PasteTargetKind, role: String?) {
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
