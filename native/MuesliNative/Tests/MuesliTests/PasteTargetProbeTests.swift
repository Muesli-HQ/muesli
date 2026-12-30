import AppKit
import ApplicationServices
import Foundation
import Testing
@testable import MuesliNativeApp

@Suite("Paste target probe and Copied card")
struct PasteTargetProbeTests {
    @Test("Text roles paste") func textRoles() {
        #expect(PasteTargetProbe.classify(role: "AXTextArea", subrole: nil, selectedRangeSettable: true, focusError: nil) == .text)
        #expect(PasteTargetProbe.classify(role: "AXTextField", subrole: "AXSecureTextField", selectedRangeSettable: false, focusError: nil) == .text)
        #expect(PasteTargetProbe.classify(role: "AXGroup", subrole: nil, selectedRangeSettable: true, focusError: nil) == .text)
    }

    @Test("Controls and empty focus are not text") func notText() {
        for role in ["AXButton", "AXCheckBox", "AXList", "AXOutline", "AXSlider", "AXPopUpButton", "AXImage"] {
            #expect(PasteTargetProbe.classify(role: role, subrole: nil, selectedRangeSettable: false, focusError: nil) == .notText)
        }
        #expect(PasteTargetProbe.classify(role: nil, subrole: nil, selectedRangeSettable: false, focusError: .noValue,
                                          focusedWindow: false) == .notText)
    }

    /// Review finding: an app can report no focused element while one of its
    /// windows is focused (canvases, some terminals). Only an app with no
    /// focused window has nowhere to paste.
    @Test("No focused element skips the paste only when no window is focused either")
    func noFocusedElementNeedsNoFocusedWindow() {
        #expect(PasteTargetProbe.classify(role: nil, subrole: nil, selectedRangeSettable: false, focusError: .noValue,
                                          focusedWindow: false) == .notText)
        #expect(PasteTargetProbe.classify(role: nil, subrole: nil, selectedRangeSettable: false, focusError: .noValue,
                                          focusedWindow: true) == .unknown, "A focused window keeps today's paste")
        #expect(PasteTargetProbe.classify(role: nil, subrole: nil, selectedRangeSettable: false, focusError: .noValue,
                                          focusedWindow: nil) == .unknown, "An unread window keeps today's paste")
        // The window only speaks for an empty focus: it never turns a control into text.
        #expect(PasteTargetProbe.classify(role: "AXButton", subrole: nil, selectedRangeSettable: false, focusError: nil,
                                          focusedWindow: true) == .notText)
        #expect(PasteTargetProbe.classify(role: nil, subrole: nil, selectedRangeSettable: false,
                                          focusError: .cannotComplete, focusedWindow: false) == .unknown)
        // Both reads find no element, but a window is focused: paste as today.
        #expect(PasteTargetProbe.combine(frontmost: .unknown, systemWide: .unknown, samePid: true) == .unknown)
    }

    /// Live finding: with only the desktop in front, Finder focuses an AXGroup and
    /// the paste landed nowhere. Finder with no focused window is its desktop;
    /// every other ambiguous target keeps today's paste.
    @Test("Finder's desktop is not a text box; other windowless groups still paste")
    func finderDesktopIsNotText() {
        let finder = "com.apple.finder"
        func group(window: Bool?, app: String?) -> PasteTargetKind {
            PasteTargetProbe.classify(role: "AXGroup", subrole: nil, selectedRangeSettable: false, focusError: nil,
                                      focusedWindow: window, frontmostBundleID: app)
        }
        #expect(group(window: false, app: finder) == .notText)
        #expect(group(window: true, app: finder) == .unknown, "A Finder window keeps today's paste")
        #expect(group(window: nil, app: finder) == .unknown, "An unread window keeps today's paste")
        #expect(group(window: false, app: "com.mitchellh.ghostty") == .unknown, "Only Finder's desktop")
        #expect(group(window: false, app: nil) == .unknown)
        // Renaming an icon on the desktop focuses a text field: it still pastes.
        #expect(PasteTargetProbe.classify(role: "AXTextField", subrole: nil, selectedRangeSettable: true,
                                          focusError: nil, focusedWindow: false, frontmostBundleID: finder) == .text)
        // A launcher's search field over the desktop still gets the words.
        #expect(PasteTargetProbe.combine(frontmost: group(window: false, app: finder), systemWide: .text,
                                         samePid: false) == .text)
        #expect(PasteTargetProbe.combine(frontmost: group(window: false, app: finder),
                                         systemWide: group(window: false, app: finder), samePid: true) == .notText)
    }

    @Test("Ambiguous targets keep today's paste") func unknown() {
        // A selected spreadsheet cell (Numbers, Excel) reports AXTable and must still paste.
        for role in ["AXGroup", "AXWindow", "AXWebArea", "AXScrollArea", "AXTable"] {
            #expect(PasteTargetProbe.classify(role: role, subrole: nil, selectedRangeSettable: false, focusError: nil) == .unknown)
        }
        #expect(PasteTargetProbe.classify(role: nil, subrole: nil, selectedRangeSettable: false, focusError: .cannotComplete) == .unknown)
    }

    @Test("Preview is the first line, cut at 48 characters") func preview() {
        #expect(CopiedCardModel.preview("Short") == "Short")
        #expect(CopiedCardModel.preview("Line one\nLine two") == "Line one")
        #expect(CopiedCardModel.preview(String(repeating: "a", count: 60)) == String(repeating: "a", count: 47) + "…")
    }

    /// Review focus: terminals and canvases (Ghostty, iTerm, Figma) expose
    /// custom or generic roles. Anything not known to refuse text still pastes.
    @Test("Terminal, canvas and secure targets still paste")
    func terminalsCanvasesAndPasswordsPaste() {
        for role in ["AXGroup", "AXUnknown", "AXLayoutArea", "AXWebArea", "AXScrollArea"] {
            #expect(PasteTargetProbe.classify(role: role, subrole: nil, selectedRangeSettable: false, focusError: nil) != .notText)
        }
        #expect(PasteTargetProbe.classify(role: nil, subrole: nil, selectedRangeSettable: false, focusError: nil) == .unknown)
        for error: AXError in [.apiDisabled, .attributeUnsupported, .notImplemented, .failure] {
            #expect(PasteTargetProbe.classify(role: nil, subrole: nil, selectedRangeSettable: false, focusError: error) == .unknown)
        }
        #expect(PasteTargetProbe.classify(role: "AXTextField", subrole: "AXSecureTextField", selectedRangeSettable: false, focusError: nil) == .text)
        #expect(PasteTargetProbe.classify(role: "AXTextField", subrole: "AXSearchField", selectedRangeSettable: false, focusError: nil) == .text)
    }

    /// Review finding: launcher panels (Raycast, Alfred, Spotlight) take the keyboard
    /// focus without becoming frontmost. Only agreeing evidence skips the paste.
    @Test("Keyboard focus in another app decides; only agreement skips the paste")
    func combinesFrontmostAndKeyboardFocus() {
        // A launcher's search field over Finder with a file selected.
        #expect(PasteTargetProbe.combine(frontmost: .notText, systemWide: .text, samePid: false) == .text)
        #expect(PasteTargetProbe.combine(frontmost: .text, systemWide: .text, samePid: false) == .text)
        // Disagreement keeps today's paste.
        #expect(PasteTargetProbe.combine(frontmost: .notText, systemWide: .unknown, samePid: false) == .unknown)
        #expect(PasteTargetProbe.combine(frontmost: .text, systemWide: .notText, samePid: false) == .unknown)
        #expect(PasteTargetProbe.combine(frontmost: .notText, systemWide: .unknown, samePid: true) == .unknown)
        #expect(PasteTargetProbe.combine(frontmost: .notText, systemWide: .text, samePid: true) == .unknown)
        #expect(PasteTargetProbe.combine(frontmost: .text, systemWide: .notText, samePid: true) == .unknown)
        // Both sources agree there is nothing to type into.
        #expect(PasteTargetProbe.combine(frontmost: .notText, systemWide: .notText, samePid: true) == .notText)
        #expect(PasteTargetProbe.combine(frontmost: .notText, systemWide: .notText, samePid: false) == .notText)
        // No keyboard-focus evidence: never skip the paste on the frontmost answer alone.
        #expect(PasteTargetProbe.combine(frontmost: .text, systemWide: nil, samePid: true) == .text)
        #expect(PasteTargetProbe.combine(frontmost: .unknown, systemWide: nil, samePid: true) == .unknown)
        #expect(PasteTargetProbe.combine(frontmost: .notText, systemWide: nil, samePid: true) == .unknown)
    }

    @Test("Ages read as just now, minutes, hours, then a date")
    func ages() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(CopiedCardModel.age(of: now.addingTimeInterval(-20), now: now) == "Just now")
        #expect(CopiedCardModel.age(of: now.addingTimeInterval(-12 * 60), now: now) == "12m ago")
        #expect(CopiedCardModel.age(of: now.addingTimeInterval(-3 * 3600 - 50), now: now) == "3h ago")
        let old = CopiedCardModel.age(of: now.addingTimeInterval(-3 * 86_400), now: now)
        #expect(!old.isEmpty && !old.hasSuffix("ago") && old != "Just now")
        let stored = ISO8601DateFormatter().string(from: now.addingTimeInterval(-5 * 60))
        #expect(CopiedCardModel.age(timestamp: stored, now: now) == "5m ago")
        #expect(CopiedCardModel.age(timestamp: "not a date", now: now).isEmpty)
    }

    @MainActor
    private func makePasteboard() throws -> NSPasteboard {
        let board: NSPasteboard? = NSPasteboard(name: .init("muesli-copied-card-\(UUID())"))
        return try #require(board, "These tests require a macOS login session with a working pasteboard.")
    }

    @Test("Recent rows copy their full text and history hides when it is off")
    @MainActor
    func recentRowsCopy() throws {
        let board = try makePasteboard()
        defer { board.releaseGlobally() }
        var scheduled: [(TimeInterval, DispatchWorkItem)] = []
        let card = IndicatorCardPanel(pasteboard: board, presentsWindows: false,
            schedule: { scheduled.append(($0, $1)) })
        let anchor = NSRect(x: 600, y: 40, width: 64, height: 22)
        #expect(IndicatorCardPanel.copiedDuration == 5)
        card.showCopied(text: "Newest words", recent: [("Newest words", "Just now"), ("Draft a reply to the thread", "12m ago")], anchor: anchor)
        #expect(card.isPresented)
        #expect(card.model.showsHistory)
        #expect(card.model.preview == "Newest words")
        #expect(scheduled.map(\.0) == [IndicatorCardPanel.copiedDuration])
        card.model.toggleRecent()
        #expect(card.model.menuOpen)
        card.model.copyRecent(at: 1)
        #expect(board.string(forType: .string) == "Draft a reply to the thread")
        #expect(card.model.copiedRow == 1)

        card.showCopied(text: "Private words", recent: [], anchor: anchor)
        #expect(!card.model.showsHistory)
        #expect(!card.model.menuOpen && card.model.copiedRow == nil)
        #expect(scheduled.first?.1.isCancelled == true, "A replaced card cancels its old dismissal")
        var dismissals = 0
        card.onDismiss = { dismissals += 1 }
        card.model.onClose()
        #expect(!card.isPresented)
        #expect(dismissals == 1)
    }

    @Test("Hover pauses the dismissal and leaving resumes it")
    @MainActor
    func hoverPausesDismissal() throws {
        let board = try makePasteboard()
        defer { board.releaseGlobally() }
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var scheduled: [(TimeInterval, DispatchWorkItem)] = []
        let card = IndicatorCardPanel(pasteboard: board, presentsWindows: false,
            now: { now }, schedule: { scheduled.append(($0, $1)) })
        var dismissals = 0
        card.onDismiss = { dismissals += 1 }
        card.showCopied(text: "Words", recent: [], anchor: NSRect(x: 0, y: 0, width: 64, height: 22))
        now = now.addingTimeInterval(2)
        card.setHovered(true)
        #expect(scheduled.last?.1.isCancelled == true)
        now = now.addingTimeInterval(30)
        card.setHovered(false)
        let resumed = try #require(scheduled.last)
        #expect(abs(resumed.0 - (IndicatorCardPanel.copiedDuration - 2)) < 0.01)
        resumed.1.perform()
        #expect(!card.isPresented)
        #expect(dismissals == 1)
    }

    @Test("The card opens toward the middle of the screen and centres the chip on the pill")
    func placement() {
        let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let bottom = NSRect(x: 688, y: 40, width: 64, height: 22)
        let top = NSRect(x: 688, y: 840, width: 64, height: 22)
        #expect(IndicatorCardPanel.opensAbove(anchor: bottom, in: screen))
        #expect(!IndicatorCardPanel.opensAbove(anchor: top, in: screen))
        let size = NSSize(width: 250, height: 60)
        let above = IndicatorCardPanel.frame(size: size, anchor: bottom, opensAbove: true, in: screen)
        #expect(above.midX == bottom.midX)
        #expect(above.minY == bottom.midY - IndicatorCardPanel.chipSize.height / 2)
        let below = IndicatorCardPanel.frame(size: size, anchor: top, opensAbove: false, in: screen)
        #expect(below.maxY == top.midY + IndicatorCardPanel.chipSize.height / 2)
        let edge = IndicatorCardPanel.frame(size: size, anchor: NSRect(x: 0, y: 40, width: 64, height: 22),
                                            opensAbove: true, in: screen)
        #expect(edge.minX >= screen.minX)
    }

    @Test("Changing frontmost app during the probe downgrades notText to unknown")
    func frontmostStabilityCheck() {
        #expect(PasteTargetProbe.validateFrontmostStability(kind: .notText, initialPid: 100, currentPid: 100) == .notText)
        #expect(PasteTargetProbe.validateFrontmostStability(kind: .notText, initialPid: 100, currentPid: 200) == .unknown)
        #expect(PasteTargetProbe.validateFrontmostStability(kind: .notText, initialPid: 100, currentPid: nil) == .unknown)
        #expect(PasteTargetProbe.validateFrontmostStability(kind: .text, initialPid: 100, currentPid: 200) == .text)
        #expect(PasteTargetProbe.validateFrontmostStability(kind: .unknown, initialPid: 100, currentPid: 200) == .unknown)
    }

    @Test("Muesli's own editable text views paste; non-text responders do not")
    @MainActor
    func ownAppFirstResponderClassification() {
        let editable = NSTextView()
        editable.isEditable = true
        let readOnly = NSTextView()
        readOnly.isEditable = false

        #expect(PasteTargetProbe.classifyOwnAppFirstResponder(editable) == .text)
        #expect(PasteTargetProbe.classifyOwnAppFirstResponder(readOnly) == .notText)
        #expect(PasteTargetProbe.classifyOwnAppFirstResponder(NSView()) == .notText)
        #expect(PasteTargetProbe.classifyOwnAppFirstResponder(nil) == .notText)
    }

    @Test("Focused terminal windows paste unless a non-text control has focus")
    func terminalWithFocusedWindowIsText() {
        for bundleID in ["com.mitchellh.ghostty", "com.googlecode.iterm2"] {
            #expect(PasteTargetProbe.classify(role: "AXGroup", subrole: nil, selectedRangeSettable: false,
                                              focusError: nil, focusedWindow: true,
                                              frontmostBundleID: bundleID) == .text)
            #expect(PasteTargetProbe.classify(role: nil, subrole: nil, selectedRangeSettable: false,
                                              focusError: .noValue, focusedWindow: true,
                                              frontmostBundleID: bundleID) == .text)
            #expect(PasteTargetProbe.classify(role: "AXGroup", subrole: nil, selectedRangeSettable: false,
                                              focusError: nil, focusedWindow: false,
                                              frontmostBundleID: bundleID) != .text)
            #expect(PasteTargetProbe.classify(role: "AXButton", subrole: nil, selectedRangeSettable: false,
                                              focusError: nil, focusedWindow: true,
                                              frontmostBundleID: bundleID) == .notText)
        }
    }

    @Test("Selected spreadsheet tables paste in focused Numbers, Excel and LibreOffice windows")
    func spreadsheetTableIsText() {
        for bundleID in ["com.apple.iWork.Numbers", "com.microsoft.Excel", "org.libreoffice.script"] {
            #expect(PasteTargetProbe.classify(role: "AXTable", subrole: nil, selectedRangeSettable: false,
                                              focusError: nil, focusedWindow: true,
                                              frontmostBundleID: bundleID) == .text)
            #expect(PasteTargetProbe.classify(role: "AXTable", subrole: nil, selectedRangeSettable: false,
                                              focusError: nil, focusedWindow: false,
                                              frontmostBundleID: bundleID) == .unknown)
        }
        #expect(PasteTargetProbe.classify(role: "AXTable", subrole: nil, selectedRangeSettable: false,
                                          focusError: nil, focusedWindow: true,
                                          frontmostBundleID: "com.example.other") == .unknown)
    }

    @Test("Launcher keyboard focus overrides Muesli when Muesli has no key window")
    func ownAppLauncherFocusCheck() {
        #expect(PasteTargetProbe.resolveOwnAppFocus(hasKeyWindow: false, ownResponderKind: .notText,
                                                    externalSystemWide: .text) == .text)
        #expect(PasteTargetProbe.resolveOwnAppFocus(hasKeyWindow: true, ownResponderKind: .text,
                                                    externalSystemWide: .notText) == .text)
        #expect(PasteTargetProbe.resolveOwnAppFocus(hasKeyWindow: true, ownResponderKind: .notText,
                                                    externalSystemWide: .text) == .notText)
        #expect(PasteTargetProbe.resolveOwnAppFocus(hasKeyWindow: false, ownResponderKind: .notText,
                                                    externalSystemWide: .notText) == .notText)
        #expect(PasteTargetProbe.resolveOwnAppFocus(hasKeyWindow: false, ownResponderKind: .notText,
                                                    externalSystemWide: nil) == .unknown)
    }

    @Test("SubroleRead fails closed for cursor context reads when subrole is secure or unavailable")
    func subroleReadAllowsCursorContextOnlyWhenVerifiedSafe() {
        #expect(PasteTargetProbe.SubroleRead.absent.allowsCursorContextRead)
        #expect(PasteTargetProbe.SubroleRead.value(kAXSearchFieldSubrole as String).allowsCursorContextRead)
        #expect(!PasteTargetProbe.SubroleRead.value(kAXSecureTextFieldSubrole as String).allowsCursorContextRead)
        #expect(!PasteTargetProbe.SubroleRead.unavailable.allowsCursorContextRead)
    }
}
