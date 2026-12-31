import AppKit
import ApplicationServices
import Foundation

/// Whether the focused element (frontmost app and keyboard focus) can take a dictation paste.
enum PasteTargetKind: Equatable {
    /// A text role, a search or secure field, or an element with a settable selection.
    case text
    /// No focused element in an app with no focused window, Finder's desktop,
    /// or a control that never accepts text.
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

struct PasteTargetSnapshot: Equatable, Sendable {
    let kind: PasteTargetKind
    let surroundingText: CursorSurroundingText?
}

/// Classifies the focused element before a dictation paste. Only a clear
/// "nothing to type into" answer skips the paste; doubt always pastes.
enum PasteTargetProbe {
    /// The whole probe, every AX request included, must finish inside this budget.
    static let axBudget: TimeInterval = 0.05
    static let finderBundleID = "com.apple.finder"
    /// Terminal emulators expose generic container roles or no focused element
    /// for their active shell surface; paste whenever one of their windows has focus.
    static let terminalBundleIDs: Set<String> = [
        "com.apple.Terminal",
        "com.mitchellh.ghostty",
        "com.googlecode.iterm2",
        "dev.warp.Warp-Stable",
        "net.kovidgoyal.kitty",
        "org.alacritty",
        "com.github.wez.wezterm",
        "co.zeit.hyper",
        "org.tabby",
        "com.raphaelamorim.rio",
    ]
    /// Spreadsheet apps expose selected cells as AXTable.
    static let spreadsheetBundleIDs: Set<String> = [
        "com.apple.iWork.Numbers",
        "com.microsoft.Excel",
        "org.libreoffice.script",
    ]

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

    /// `focusedWindow` is whether the frontmost app reports a focused window, nil
    /// when unread. An empty focus skips the paste only without one: an app whose
    /// focused window holds no focused element (a canvas, some terminals) keeps
    /// today's paste. `frontmostBundleID` names the frontmost app when the element
    /// belongs to it; Finder with no focused window is the desktop.
    nonisolated static func classify(role: String?, subrole: String?, selectedRangeSettable: Bool,
                                     focusError: AXError?, focusedWindow: Bool? = nil,
                                     frontmostBundleID: String? = nil) -> PasteTargetKind {
        if let focusError, focusError != .success {
            if focusError == .noValue && focusedWindow == true
                && isTerminalWindow(bundleID: frontmostBundleID, focusedWindow: focusedWindow) {
                return .text
            }
            return focusError == .noValue && focusedWindow == false ? .notText : .unknown
        }
        if let role, textRoles.contains(role) { return .text }
        if let subrole, textSubroles.contains(subrole) { return .text }
        if selectedRangeSettable { return .text }
        if let role, controlRoles.contains(role) { return .notText }
        if isFinderDesktop(bundleID: frontmostBundleID, focusedWindow: focusedWindow) { return .notText }
        if isTerminalWindow(bundleID: frontmostBundleID, focusedWindow: focusedWindow) { return .text }
        if isSpreadsheetTable(role: role, bundleID: frontmostBundleID, focusedWindow: focusedWindow) { return .text }
        return .unknown
    }

    /// The desktop's icons sit in an AXGroup, which elsewhere can be a terminal or
    /// a canvas. Only Finder with no focused window is known to be the desktop.
    nonisolated static func isFinderDesktop(bundleID: String?, focusedWindow: Bool?) -> Bool {
        bundleID == finderBundleID && focusedWindow == false
    }

    nonisolated static func isTerminalApp(_ bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        return terminalBundleIDs.contains(bundleID)
    }

    nonisolated static func isTerminalWindow(bundleID: String?, focusedWindow: Bool?) -> Bool {
        isTerminalApp(bundleID) && focusedWindow == true
    }

    nonisolated static func isSpreadsheetApp(_ bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        return spreadsheetBundleIDs.contains(bundleID)
    }

    nonisolated static func isSpreadsheetTable(role: String?, bundleID: String?, focusedWindow: Bool?) -> Bool {
        role == (kAXTableRole as String) && isSpreadsheetApp(bundleID) && focusedWindow == true
    }

    /// Resolves focus when Muesli is frontmost: a key window owns focus directly;
    /// when Muesli has no key window (e.g. a launcher panel holds keyboard focus),
    /// prefer external system-wide focus.
    nonisolated static func resolveOwnAppFocus(
        hasKeyWindow: Bool,
        ownResponderKind: PasteTargetKind,
        externalSystemWide: PasteTargetKind?
    ) -> PasteTargetKind {
        if hasKeyWindow { return ownResponderKind }
        if externalSystemWide == .text { return .text }
        if externalSystemWide == .notText { return .notText }
        return .unknown
    }

    /// Classify Muesli's own focused responder directly on MainActor without AX IPC.
    @MainActor
    static func classifyOwnAppFirstResponder(_ responder: NSResponder?) -> PasteTargetKind {
        if let textView = responder as? NSTextView, textView.isEditable {
            return .text
        }
        return .notText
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

    /// Downgrades `.notText` to `.unknown` if the frontmost app changed while the probe ran.
    nonisolated static func validateFrontmostStability(kind: PasteTargetKind, initialPid: pid_t, currentPid: pid_t?) -> PasteTargetKind {
        guard kind == .notText else { return kind }
        return currentPid == initialPid ? .notText : .unknown
    }

    enum SubroleRead: Equatable, Sendable {
        case value(String)
        case absent
        case unavailable

        var rawValue: String? {
            if case .value(let subrole) = self { return subrole }
            return nil
        }

        var allowsCursorContextRead: Bool {
            switch self {
            case .absent: return true
            case .value(let subrole): return subrole != (kAXSecureTextFieldSubrole as String)
            case .unavailable: return false
            }
        }
    }

    enum ExternalSurroundingTextResult: Equatable, Sendable {
        case text(CursorSurroundingText, targetPid: pid_t, fromOtherApp: Bool)
        case ownAppFocused
        case none
    }

    @MainActor
    static func probeFrontmost() -> PasteTargetKind {
        let (kind, role, focus, _) = readFocus(includeSurroundingText: false, targetApplication: nil)
        fputs("[muesli-native] paste_target=\(kind.logName) role=\(role ?? "none") focus=\(focus)\n", stderr)
        return kind
    }

    @MainActor
    static func probeFrontmostWithContext() -> PasteTargetSnapshot {
        let (kind, role, focus, surroundingText) = readFocus(includeSurroundingText: true, targetApplication: nil)
        let contextMeta: String
        if let surroundingText {
            contextMeta = " before=\(surroundingText.before.count) after=\(surroundingText.after.count)"
        } else {
            contextMeta = ""
        }
        fputs("[muesli-native] paste_target=\(kind.logName) role=\(role ?? "none") focus=\(focus)\(contextMeta)\n", stderr)
        return PasteTargetSnapshot(kind: kind, surroundingText: surroundingText)
    }

    @MainActor
    static func readSurroundingText(for targetApplication: NSRunningApplication?) -> CursorSurroundingText? {
        guard let targetApplication else { return nil }
        return readFocus(includeSurroundingText: true, targetApplication: targetApplication).3
    }

    /// Reads bounded cursor context from an external process off the main actor
    /// using a single shared `axBudget` deadline for both focus and text reads.
    nonisolated static func probeExternalSurroundingText(
        frontmostPid: pid_t?,
        frontmostBundleID: String?,
        ownPid: pid_t
    ) -> ExternalSurroundingTextResult {
        guard AXIsProcessTrusted() else { return .none }
        let deadline = Date().addingTimeInterval(axBudget)

        if frontmostPid == ownPid {
            guard let (result, focused) = readSystemWideFocus(deadline: deadline),
                  result == .success,
                  let focused,
                  CFGetTypeID(focused) == AXUIElementGetTypeID() else {
                return .none
            }
            let element = focused as! AXUIElement
            var pid: pid_t = 0
            guard AXUIElementGetPid(element, &pid) == .success else { return .none }
            if pid == ownPid { return .ownAppFocused }
            let external = describe(element, deadline: deadline, bundleID: nil, focusedWindow: { nil })
            guard external.kind == .text, external.subrole.allowsCursorContextRead,
                  let surrounding = DictationCursorContextReader.readFromAXElement(
                      element,
                      subrole: external.subrole.rawValue,
                      deadline: deadline
                  ),
                  currentSystemWideFocusedPid(deadline: deadline) == pid else {
                return .none
            }
            return .text(surrounding, targetPid: pid, fromOtherApp: true)
        }

        guard let frontmostPid else { return .none }
        let appElement = AXUIElementCreateApplication(frontmostPid)
        var windowAnswer: Bool??
        func focusedWindow() -> Bool? {
            if let windowAnswer { return windowAnswer }
            let answer = readFocusedWindow(appElement, deadline: deadline)
            windowAnswer = .some(answer)
            return answer
        }

        var systemWide: (kind: PasteTargetKind, role: String?, subrole: SubroleRead, element: AXUIElement?)?
        var systemWidePid: pid_t?
        if let systemFocus = readSystemWideFocus(deadline: deadline) {
            let (result, focused) = systemFocus
            if result != .success {
                systemWide = (
                    classify(
                        role: nil,
                        subrole: nil,
                        selectedRangeSettable: false,
                        focusError: result,
                        focusedWindow: result == .noValue ? focusedWindow() : nil,
                        frontmostBundleID: frontmostBundleID
                    ),
                    nil,
                    .unavailable,
                    nil
                )
            } else if let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() {
                let element = focused as! AXUIElement
                var pid: pid_t = 0
                if AXUIElementGetPid(element, &pid) == .success {
                    if pid == ownPid { return .ownAppFocused }
                    systemWidePid = pid
                    systemWide = describe(
                        element,
                        deadline: deadline,
                        bundleID: pid == frontmostPid ? frontmostBundleID : nil,
                        focusedWindow: focusedWindow
                    )
                } else {
                    systemWide = (.unknown, nil, .unavailable, nil)
                }
            } else {
                systemWide = (.unknown, nil, .unavailable, nil)
            }
        }

        let frontmost: (kind: PasteTargetKind, role: String?, subrole: SubroleRead, element: AXUIElement?)
        if systemWidePid == frontmostPid, let systemWide {
            frontmost = systemWide
        } else {
            frontmost = readApplicationFocus(
                appElement,
                bundleID: frontmostBundleID,
                deadline: deadline,
                focusedWindow: focusedWindow
            )
        }
        let samePid = systemWidePid.map { $0 == frontmostPid } ?? true
        let kind = combine(frontmost: frontmost.kind, systemWide: systemWide?.kind, samePid: samePid)
        let winner = samePid ? frontmost : (systemWide ?? frontmost)
        let winnerPid = samePid ? frontmostPid : (systemWidePid ?? frontmostPid)
        guard kind == .text,
              winner.subrole.allowsCursorContextRead,
              let element = winner.element,
              let surrounding = DictationCursorContextReader.readFromAXElement(
                  element,
                  subrole: winner.subrole.rawValue,
                  deadline: deadline
              ) else {
            return .none
        }
        if !samePid {
            guard currentSystemWideFocusedPid(deadline: deadline) == winnerPid else {
                return .none
            }
        }
        return .text(surrounding, targetPid: winnerPid, fromOtherApp: !samePid)
    }

    private static func currentSystemWideFocusedPid(deadline: Date) -> pid_t? {
        guard let (result, focused) = readSystemWideFocus(deadline: deadline),
              result == .success,
              let focused,
              CFGetTypeID(focused) == AXUIElementGetTypeID() else {
            return nil
        }
        var pid: pid_t = 0
        guard AXUIElementGetPid(focused as! AXUIElement, &pid) == .success else { return nil }
        return pid
    }

    /// AX requests to our own process would wait on the main thread they are
    /// made from, so inspect Muesli's own key window first responder directly.
    /// Every external request shares one `axBudget` deadline; a request lost to
    /// it only removes evidence.
    @MainActor
    private static func readFocus(
        includeSurroundingText: Bool,
        targetApplication: NSRunningApplication?
    ) -> (PasteTargetKind, String?, String, CursorSurroundingText?) {
        let ownPid = ProcessInfo.processInfo.processIdentifier
        guard let application = targetApplication ?? NSWorkspace.shared.frontmostApplication else {
            return (.unknown, nil, "none", nil)
        }
        if application.processIdentifier == ownPid {
            if let keyWindow = NSApp.keyWindow {
                let responder = keyWindow.firstResponder
                let kind = classifyOwnAppFirstResponder(responder)
                let surrounding = (includeSurroundingText && kind == .text)
                    ? (responder as? NSTextView).flatMap { DictationCursorContextReader.readFromOwnTextView($0) }
                    : nil
                return (kind, nil, "muesli", surrounding)
            }
            guard AXIsProcessTrusted() else {
                return (.notText, nil, "muesli", nil)
            }
            let deadline = Date().addingTimeInterval(axBudget)
            if let (result, focused) = readSystemWideFocus(deadline: deadline) {
                if result == .success, let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() {
                    let element = focused as! AXUIElement
                    var pid: pid_t = 0
                    if AXUIElementGetPid(element, &pid) == .success, pid != ownPid {
                        let external = describe(element, deadline: deadline, bundleID: nil, focusedWindow: { nil })
                        let resolved = resolveOwnAppFocus(hasKeyWindow: false, ownResponderKind: .notText,
                                                          externalSystemWide: external.kind)
                        let surrounding = (includeSurroundingText && resolved == .text && external.subrole.allowsCursorContextRead)
                            ? DictationCursorContextReader.readFromAXElement(
                                element,
                                subrole: external.subrole.rawValue,
                                deadline: deadline
                            )
                            : nil
                        return (resolved, external.role, "other_app", surrounding)
                    }
                } else if result == .noValue {
                    return (.notText, nil, "muesli", nil)
                }
            }
            return (.unknown, nil, "muesli", nil)
        }
        guard AXIsProcessTrusted() else {
            return (.unknown, nil, "none", nil)
        }
        let deadline = Date().addingTimeInterval(axBudget)
        let frontmostPid = application.processIdentifier
        let appElement = AXUIElementCreateApplication(frontmostPid)
        // Read at most once, and only when the answer can matter: an empty focus,
        // or Finder in front.
        var windowAnswer: Bool??
        func focusedWindow() -> Bool? {
            if let windowAnswer { return windowAnswer }
            let answer = readFocusedWindow(appElement, deadline: deadline)
            windowAnswer = .some(answer)
            return answer
        }

        // The keyboard focus first: it can sit in a nonactivating panel of another app.
        var systemWide: (kind: PasteTargetKind, role: String?, subrole: SubroleRead, element: AXUIElement?)?
        var systemWidePid: pid_t?
        if let systemFocus = readSystemWideFocus(deadline: deadline) {
            let (result, focused) = systemFocus
            if result != .success {
                systemWide = (classify(role: nil, subrole: nil, selectedRangeSettable: false, focusError: result,
                                       focusedWindow: result == .noValue ? focusedWindow() : nil,
                                       frontmostBundleID: application.bundleIdentifier), nil, .unavailable, nil)
            } else if let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() {
                let element = focused as! AXUIElement
                var pid: pid_t = 0
                if AXUIElementGetPid(element, &pid) == .success {
                    if pid == ownPid {
                        let responder = NSApp.keyWindow?.firstResponder
                        let kind = classifyOwnAppFirstResponder(responder)
                        let surrounding = (includeSurroundingText && kind == .text)
                            ? (responder as? NSTextView).flatMap { DictationCursorContextReader.readFromOwnTextView($0) }
                            : nil
                        return (kind, nil, "muesli", surrounding)
                    }
                    systemWidePid = pid
                    systemWide = describe(element, deadline: deadline,
                                          bundleID: pid == frontmostPid ? application.bundleIdentifier : nil,
                                          focusedWindow: focusedWindow)
                } else {
                    systemWide = (.unknown, nil, .unavailable, nil)
                }
            } else {
                systemWide = (.unknown, nil, .unavailable, nil)
            }
        }

        // The keyboard focus already sits in the frontmost app: it is that app's
        // focused element too, so it is described once.
        let frontmost: (kind: PasteTargetKind, role: String?, subrole: SubroleRead, element: AXUIElement?)
        if systemWidePid == frontmostPid, let systemWide {
            frontmost = systemWide
        } else {
            frontmost = readApplicationFocus(appElement, bundleID: application.bundleIdentifier,
                                             deadline: deadline, focusedWindow: focusedWindow)
        }
        let samePid = systemWidePid.map { $0 == frontmostPid } ?? true
        let rawKind = combine(frontmost: frontmost.kind, systemWide: systemWide?.kind, samePid: samePid)
        let currentPid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let kind = validateFrontmostStability(
            kind: rawKind,
            initialPid: frontmostPid,
            currentPid: currentPid
        )
        if rawKind == .notText, kind == .unknown {
            return (.unknown, nil, "focus_changed", nil)
        }
        let winner = samePid ? frontmost : (systemWide ?? frontmost)
        let surrounding: CursorSurroundingText?
        if includeSurroundingText,
           kind == .text,
           winner.subrole.allowsCursorContextRead,
           let element = winner.element,
           (!samePid || currentPid == frontmostPid) {
            surrounding = DictationCursorContextReader.readFromAXElement(
                element,
                subrole: winner.subrole.rawValue,
                deadline: deadline
            )
        } else {
            surrounding = nil
        }
        let onDesktop = kind == .notText
            && isFinderDesktop(bundleID: application.bundleIdentifier, focusedWindow: windowAnswer ?? nil)
        let focus = onDesktop ? "desktop" : systemWide == nil ? "unread" : (samePid ? "frontmost" : "other_app")
        return (kind, winner.role, focus, surrounding)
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

    private static func readApplicationFocus(_ appElement: AXUIElement, bundleID: String?, deadline: Date,
                                             focusedWindow: () -> Bool?) -> (kind: PasteTargetKind, role: String?, subrole: SubroleRead, element: AXUIElement?) {
        guard setTimeout(appElement, deadline: deadline) else { return (.unknown, nil, .unavailable, nil) }
        var focused: CFTypeRef?
        let focusResult = AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &focused)
        guard focusResult == .success else {
            return (classify(role: nil, subrole: nil, selectedRangeSettable: false, focusError: focusResult,
                             focusedWindow: focusResult == .noValue ? focusedWindow() : nil,
                             frontmostBundleID: bundleID), nil, .unavailable, nil)
        }
        guard let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return (.unknown, nil, .unavailable, nil) }
        return describe(focused as! AXUIElement, deadline: deadline, bundleID: bundleID, focusedWindow: focusedWindow)
    }

    /// Whether the app reports a focused window. Nil when the read fails or the
    /// budget is spent, so only a clear "no window" can skip the paste.
    private static func readFocusedWindow(_ appElement: AXUIElement, deadline: Date) -> Bool? {
        guard setTimeout(appElement, deadline: deadline) else { return nil }
        var window: CFTypeRef?
        switch AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &window) {
        case .success: return window == nil ? nil : true
        case .noValue: return false
        default: return nil
        }
    }

    /// `bundleID` is the frontmost app's when the element belongs to it, else nil.
    private static func describe(_ element: AXUIElement, deadline: Date, bundleID: String?,
                                 focusedWindow: () -> Bool?) -> (kind: PasteTargetKind, role: String?, subrole: SubroleRead, element: AXUIElement?) {
        let role = string(element, kAXRoleAttribute, deadline: deadline)
        let subrole = readSubrole(element, deadline: deadline)
        var settable = DarwinBoolean(false)
        let rangeSettable = setTimeout(element, deadline: deadline)
            && AXUIElementIsAttributeSettable(element, kAXSelectedTextRangeAttribute as CFString, &settable) == .success
            && settable.boolValue
        // Finder's desktop, terminal windows and spreadsheet tables depend on whether a window is focused.
        let window = (bundleID == finderBundleID || isTerminalApp(bundleID) || isSpreadsheetApp(bundleID))
            ? focusedWindow() : nil
        // A read lost to the budget only removes evidence, so it can never turn a
        // field into `.notText` unless its role or Finder's desktop already says so.
        return (classify(role: role, subrole: subrole.rawValue, selectedRangeSettable: rangeSettable, focusError: nil,
                         focusedWindow: window, frontmostBundleID: bundleID), role, subrole, element)
    }

    private static func readSubrole(_ element: AXUIElement, deadline: Date) -> SubroleRead {
        guard setTimeout(element, deadline: deadline) else { return .unavailable }
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &value)
        switch error {
        case .success:
            guard let subrole = value as? String else { return .unavailable }
            return .value(subrole)
        case .noValue, .attributeUnsupported:
            return .absent
        default:
            return .unavailable
        }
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
