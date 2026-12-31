import AppKit
import ApplicationServices

/// Owns one revisable range for one hands-free session. Never writes AXValue,
/// or types deletion keystrokes. Supported rich editors use bounded, acknowledged plain-text
/// pastes for live drafts and one leased paste for final cleanup. Unsupported editors must
/// use the caller's preview/history path instead of an unverified replacement.
@MainActor
final class LiveDictationTextTarget {
    struct Snapshot: Equatable, Sendable {
        let text: String
        let selection: NSRange

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.selection == rhs.selection && lhs.text.utf16.elementsEqual(rhs.text.utf16)
        }
    }

    struct PlaceholderEvidence: Sendable {
        var value: String? = nil
        var characterCount: Double? = nil
        var structurallyVerifiedRawValue: String? = nil
        var structuralStatus = "not_checked"

        func confirmsEmptyValue(_ text: String) -> Bool {
            guard !text.isEmpty else { return false }
            return structurallyVerifiedRawValue?.utf16.elementsEqual(text.utf16) == true
                || (characterCount == 0 && value?.utf16.elementsEqual(text.utf16) == true)
        }

        var source: String {
            structurallyVerifiedRawValue != nil ? "prosemirror_structure" : "placeholder_attribute"
        }
    }

    /// Codex 26.1016.62342 (21477)'s editor applies this decoration only when
    /// doc.childCount == 1, firstChild is a paragraph, and its content.size == 0.
    /// These are Codex-specific semantics, not a generic meaning of the CSS class.
    /// AX may flatten that paragraph; absent structure is unsupported. The hint's
    /// spelling never grants ownership of real text.
    struct PlaceholderNode: Sendable {
        var role: String
        var classes: [String] = []
        var text: String? = nil
        var children: [PlaceholderNode] = []
        var complete = true
    }

    nonisolated static let placeholderMaximumNodes = 16
    nonisolated static let placeholderMaximumDepth = 5

    nonisolated static func generatedPlaceholderEvidence(rawValue: String, root: PlaceholderNode?) -> PlaceholderEvidence {
        func rejected(_ reason: String) -> PlaceholderEvidence { .init(structuralStatus: reason) }
        guard let root else { return rejected("tree_unavailable") }
        guard root.complete else { return rejected("incomplete_tree") }
        guard ["AXTextArea", "AXTextField"].contains(root.role), root.classes.contains("ProseMirror") else {
            return rejected("missing_root_class")
        }
        guard root.children.count == 1 else { return rejected("unexpected_shape") }
        let paragraph = root.children[0]
        guard ["AXGroup", "AXParagraph"].contains(paragraph.role), paragraph.classes.contains("placeholder") else {
            return rejected("no_placeholder")
        }
        var count = 1
        var failure: String?
        var leaves: [String] = []
        func visit(_ node: PlaceholderNode, depth: Int) {
            guard failure == nil else { return }
            count += 1
            guard count <= placeholderMaximumNodes else { failure = "node_limit"; return }
            guard depth <= placeholderMaximumDepth else { failure = "depth_limit"; return }
            guard node.complete else { failure = "incomplete_tree"; return }
            if depth > 1 && node.classes.contains("placeholder") { failure = "unexpected_shape"; return }
            if ["AXStaticText", "AXLineBreak"].contains(node.role) {
                guard node.children.isEmpty, let text = node.text else { failure = "incomplete_leaf"; return }
                leaves.append(text)
            } else {
                guard ["AXGroup", "AXParagraph"].contains(node.role), !node.children.isEmpty,
                      depth == 1 || (node.role == "AXGroup" && node.classes.isEmpty && node.children.count == 1) else {
                    failure = "unexpected_shape"; return
                }
                for child in node.children { visit(child, depth: depth + 1) }
            }
        }
        visit(paragraph, depth: 1)
        if let failure { return rejected(failure) }
        let nonNewlineLeaves = leaves.filter { !$0.trimmingCharacters(in: CharacterSet(charactersIn: "\n")).isEmpty }
        guard nonNewlineLeaves.count == 1 else { return rejected("unexpected_text") }
        let hint = nonNewlineLeaves[0]
        guard !hint.contains("\n"), !hint.contains("\r"), !hint.isEmpty,
              leaves.joined().trimmingCharacters(in: CharacterSet(charactersIn: "\n")).utf16.elementsEqual(hint.utf16),
              rawValue.trimmingCharacters(in: CharacterSet(charactersIn: "\n")).utf16.elementsEqual(hint.utf16) else {
            return rejected("value_mismatch")
        }
        return .init(structurallyVerifiedRawValue: rawValue, structuralStatus: "verified")
    }

    enum Transport: String, Sendable {
        case axSelectedText
        case targetedKeyboard
        case targetedPaste
        case appendOnlyCanvas
    }

    enum CanvasSurfaceMode: String, Equatable, Sendable {
        case document
        case spreadsheetCell = "spreadsheet_cell"
    }

    struct CanvasCaptureContext: Equatable, Sendable {
        let role: String?
        let subrole: String?
        let roleDescription: String?
        let bundleIdentifier: String?
        let isInWebArea: Bool
        let isInBlankIframeWebArea: Bool
        let webURL: String?
        let isEditable: Bool
        let supportsAXReplacement: Bool
        let hasReadableAXValue: Bool
        let axValueIsEmpty: Bool
        let hasFocusedWindow: Bool
    }

    struct CanvasSurfaceMatch: Equatable, Sendable {
        let mode: CanvasSurfaceMode
        let reason: String
        let requiresWebArea: Bool
        let pageIdentifier: String?
    }

    nonisolated static func canvasWebSurfaceMode(forURL rawURL: String?) -> CanvasSurfaceMode? {
        guard let rawURL else { return nil }
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host?.lowercased() else {
            return nil
        }
        let path = url.path
        if host == "docs.google.com" {
            if path.hasPrefix("/spreadsheets/") { return .spreadsheetCell }
            if path.hasPrefix("/document/") || path.hasPrefix("/presentation/") || path.hasPrefix("/drawings/") {
                return .document
            }
            return nil
        }
        if host == "excel.cloud.microsoft" || host == "excel.office.com" {
            return .spreadsheetCell
        }
        if host == "word.cloud.microsoft" || host == "powerpoint.cloud.microsoft" {
            return .document
        }
        return nil
    }

    private nonisolated static func isCanvasTextInputRole(role: String?, subrole: String?) -> Bool {
        if let role, [kAXTextFieldRole as String, kAXTextAreaRole as String, kAXComboBoxRole as String].contains(role) {
            return true
        }
        return subrole == (kAXSearchFieldSubrole as String)
    }

    private nonisolated static let explicitCanvasRoleDescriptions: Set<String> = [
        "canvas",
        "drawing area",
        "layout area",
        "text editor",
        "code editor",
        "spreadsheet",
    ]

    private nonisolated static func isExplicitCanvasRole(role: String?, subrole: String?, roleDescription: String?) -> Bool {
        if role == "AXCanvas" || role == (kAXLayoutAreaRole as String) || subrole == "AXCanvas" {
            return true
        }
        if let description = roleDescription?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           explicitCanvasRoleDescriptions.contains(description) {
            return true
        }
        return false
    }

    private nonisolated static func isSpreadsheetCanvasSurface(_ context: CanvasCaptureContext) -> Bool {
        if canvasWebSurfaceMode(forURL: context.webURL) == .spreadsheetCell {
            return true
        }
        if PasteTargetProbe.isSpreadsheetTable(
            role: context.role,
            bundleID: context.bundleIdentifier,
            focusedWindow: context.hasFocusedWindow
        ) {
            return true
        }
        if context.role == (kAXCellRole as String), PasteTargetProbe.isSpreadsheetApp(context.bundleIdentifier) {
            return true
        }
        if context.role == (kAXTableRole as String),
           context.roleDescription?.lowercased().contains("spreadsheet") == true {
            return true
        }
        return false
    }

    /// Classifies whether a focused web or native surface should use the
    /// append-only canvas transport. Healthy Tier-1 AX editors always return
    /// `nil` unless they are known broken-readback canvas proxies.
    nonisolated static func matchCanvasSurface(_ context: CanvasCaptureContext) -> CanvasSurfaceMatch? {
        guard context.hasFocusedWindow,
              !PasteTargetProbe.isFinderDesktop(bundleID: context.bundleIdentifier, focusedWindow: context.hasFocusedWindow),
              isEligibleCanvasRole(context.role, subrole: context.subrole) else {
            return nil
        }
        let pageID = context.isInWebArea ? normalizedCanvasPageIdentifier(forURL: context.webURL) : nil
        // Branch 1: pre-Tier-1 interception for broken-readback web proxies.
        if context.isInWebArea, let webMode = canvasWebSurfaceMode(forURL: context.webURL) {
            return CanvasSurfaceMatch(
                mode: webMode,
                reason: "known_canvas_web_editor",
                requiresWebArea: true,
                pageIdentifier: pageID
            )
        }
        if context.isInWebArea,
           context.isInBlankIframeWebArea,
           (isCanvasTextInputRole(role: context.role, subrole: context.subrole) || context.isEditable),
           (!context.hasReadableAXValue || context.axValueIsEmpty || !context.supportsAXReplacement) {
            return CanvasSurfaceMatch(
                mode: isSpreadsheetCanvasSurface(context) ? .spreadsheetCell : .document,
                reason: "blank_iframe_proxy",
                requiresWebArea: true,
                pageIdentifier: pageID
            )
        }
        // Never hijack healthy Tier-1 AX editors.
        guard !context.supportsAXReplacement else { return nil }
        // Branch 2: general fallback for unreadable/unwritable canvas & custom UIs.
        if isSpreadsheetCanvasSurface(context) {
            return CanvasSurfaceMatch(
                mode: .spreadsheetCell,
                reason: "spreadsheet_surface",
                requiresWebArea: context.isInWebArea,
                pageIdentifier: pageID
            )
        }
        if isCanvasTextInputRole(role: context.role, subrole: context.subrole) {
            return CanvasSurfaceMatch(
                mode: .document,
                reason: "unreadable_text_role",
                requiresWebArea: context.isInWebArea,
                pageIdentifier: pageID
            )
        }
        if context.isEditable {
            return CanvasSurfaceMatch(
                mode: .document,
                reason: "ax_editable_surface",
                requiresWebArea: context.isInWebArea,
                pageIdentifier: pageID
            )
        }
        if isExplicitCanvasRole(role: context.role, subrole: context.subrole, roleDescription: context.roleDescription) {
            return CanvasSurfaceMatch(
                mode: .document,
                reason: "canvas_role",
                requiresWebArea: context.isInWebArea,
                pageIdentifier: pageID
            )
        }
        return nil
    }

    enum NativeCanvasFocusDecision: Equatable, Sendable {
        case focused
        case pinCellEditor
        case departed(String)
    }

    nonisolated static func validateNativeCanvasFocus(
        matchesCapturedElement: Bool,
        matchesPinnedCellEditor: Bool,
        hasPinnedCellEditor: Bool,
        surfaceMode: CanvasSurfaceMode?,
        hasEnteredCellEditMode: Bool,
        role: String?,
        subrole: String?
    ) -> NativeCanvasFocusDecision {
        guard isEligibleCanvasRole(role, subrole: subrole) else {
            return .departed("focus_left_canvas")
        }
        if matchesCapturedElement { return .focused }
        if surfaceMode == .spreadsheetCell {
            if hasPinnedCellEditor {
                return matchesPinnedCellEditor ? .focused : .departed("focus_field_changed")
            }
            if hasEnteredCellEditMode,
               let role,
               [kAXTextAreaRole as String, kAXTextFieldRole as String].contains(role),
               (subrole ?? "").isEmpty {
                return .pinCellEditor
            }
        }
        return .departed("focus_field_changed")
    }

    nonisolated static func normalizedCanvasPageIdentifier(forURL rawURL: String?) -> String? {
        guard let rawURL else { return nil }
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return nil
        }
        return "\(host)\(url.path)"
    }

    private nonisolated static let ineligibleCanvasRoles: Set<String> = [
        kAXButtonRole as String,
        kAXCheckBoxRole as String,
        kAXListRole as String,
        kAXOutlineRole as String,
        kAXSliderRole as String,
        kAXPopUpButtonRole as String,
        kAXImageRole as String,
        kAXRadioButtonRole as String,
        kAXMenuButtonRole as String,
        kAXDisclosureTriangleRole as String,
        kAXBrowserRole as String,
        kAXMenuItemRole as String,
        kAXMenuRole as String,
        kAXMenuBarRole as String,
        kAXToolbarRole as String,
        kAXWindowRole as String,
        kAXSheetRole as String,
        kAXSplitGroupRole as String,
        kAXScrollBarRole as String,
        "AXLink",
        "AXTab",
        "AXTabGroup",
    ]

    nonisolated static func isEligibleCanvasRole(_ role: String?, subrole: String?) -> Bool {
        if subrole == (kAXSecureTextFieldSubrole as String) { return false }
        guard let role, !role.isEmpty else { return false }
        return !ineligibleCanvasRoles.contains(role)
    }

    nonisolated static let codexDesktopBundleID = "com.openai.codex"

    nonisolated static let richTextEditorClasses: Set<String> = [
        "ProseMirror",
        "tiptap",
        "lexical",
        "LexicalEditor",
        "ql-editor",
        "cm-content",
        "monaco-editor",
        "slate-editor",
        "DraftEditor-root",
        "public-DraftEditor-content",
    ]

    nonisolated static func transport(
        for bundleIdentifier: String?,
        role: String? = nil,
        classes: [String] = [],
        isWebContent: Bool = false,
        selectedTextSettable: Bool = true
    ) -> Transport {
        if bundleIdentifier == codexDesktopBundleID { return .targetedPaste }
        // Chromium, Electron, and WebKit rich-text areas frequently acknowledge
        // AXSelectedText writes without updating their document.
        if role == kAXTextAreaRole,
           isWebContent || !Self.richTextEditorClasses.isDisjoint(with: classes) {
            return .targetedPaste
        }
        // Mac Catalyst UITextView and custom text editors often expose readable
        // AXValue and settable AXSelectedTextRange without settable AXSelectedText.
        if !selectedTextSettable, let role, [kAXTextFieldRole, kAXTextAreaRole].contains(role) {
            return .targetedPaste
        }
        return .axSelectedText
    }

    nonisolated static func allowsEmptyLineSentinelRemoval(for transport: Transport) -> Bool {
        transport == .targetedPaste
    }

    enum FocusStatus: Equatable, Sendable {
        case focused
        case unavailable(String)
        case departed(String)
    }

    struct KeyboardStep {
        let text: String
        /// Dispatch must revalidate immediately before posting both events.
        let send: (_ validate: () -> Bool, _ onFailure: (LiveDictationKeyboardInput.DispatchFailure) -> Void) -> Bool
    }

    /// The transport is selected before any write and never changed on failure.
    struct Access {
        typealias Paste = (String, @escaping () async -> Bool, @escaping () async -> Bool, @escaping (String) -> Void) async -> Bool
        struct AsyncOperations {
            let snapshot: () async -> Snapshot?
            let focusStatus: () async -> FocusStatus
            let select: (NSRange, Snapshot) async -> Bool
            let replaceSelection: (String, Snapshot) async -> Bool
            let placeholderEvidence: () async -> PlaceholderEvidence
            var currentProcessStatus: () -> FocusStatus = { .focused }
        }
        struct AppendOnlyOperations {
            let surfaceMode: CanvasSurfaceMode
            let append: (_ delta: String, _ allowNewlines: Bool, _ validate: @escaping () async -> Bool, _ onDiagnostic: @escaping (String) -> Void) async -> Bool
        }
        var asyncOperations: AsyncOperations? = nil
        var appendOnlyOperations: AppendOnlyOperations? = nil
        let snapshot: () -> Snapshot?
        let focusStatus: () -> FocusStatus
        let select: (NSRange) -> Bool
        let replaceSelection: (String) -> Bool
        let transport: Transport
        let keyboardPlan: ((String) -> [KeyboardStep]?)?
        let allowsEmptyLineSentinelRemoval: Bool
        let paste: Paste?
        let placeholderEvidence: () -> PlaceholderEvidence

        init(snapshot: @escaping () -> Snapshot?, isFocused: @escaping () -> Bool,
             select: @escaping (NSRange) -> Bool, replaceSelection: @escaping (String) -> Bool,
             transport: Transport = .axSelectedText,
             keyboardPlan: ((String) -> [KeyboardStep]?)? = nil,
             allowsEmptyLineSentinelRemoval: Bool = false,
             paste: Paste? = nil, focusStatus: (() -> FocusStatus)? = nil,
             placeholderEvidence: @escaping () -> PlaceholderEvidence = { .init() }) {
            self.snapshot = snapshot
            self.focusStatus = focusStatus ?? { isFocused() ? .focused : .departed("focus_changed") }
            self.select = select
            self.replaceSelection = replaceSelection
            self.transport = transport
            self.keyboardPlan = keyboardPlan
            self.allowsEmptyLineSentinelRemoval = allowsEmptyLineSentinelRemoval
            self.paste = paste
            self.placeholderEvidence = placeholderEvidence
        }
    }

    struct ReadbackTiming {
        var timeout: TimeInterval = 0.5
        var availabilityTimeout: TimeInterval = 2.0
        var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
        var wait: () async -> Void = { try? await Task.sleep(for: .milliseconds(10)) }
    }

    private static weak var activeTarget: LiveDictationTextTarget?
    private let access: Access
    private var expected: Snapshot
    private var ownedRange: NSRange
    private var isClosed = false
    private var isFinishing = false
    private var operationInProgress = false
    private var operationWaiters: [CheckedContinuation<Bool, Never>] = []
    private let readbackTiming: ReadbackTiming
    private var isMutating = false
    private var pendingTextValidation = false
    private var notificationValidationTask: Task<Void, Never>?
    private var canAcknowledgeEmptyLineSentinelRemoval = false
    private var initialEmptyPlaceholderValue: String?
    private var frozenCommittedText = ""
    private var insertedCanvasText = ""
    private var nativeTarget: AccessibilityTarget?
    private let onDiagnostic: (String) -> Void
    /// Permanent ownership loss only; transient AX pauses must not announce a stop.
    var onSuspended: (() -> Void)?
    private(set) var isSuspended = false
    private(set) var isPaused = false
    private var availabilityWaitUsed: TimeInterval = 0
    private var availabilityRevision = 0
    private var lastPasteAcknowledgedAt: TimeInterval?
    private(set) var hasInsertedText = false
    /// Even an unsuccessful AX call may have reached another process. Callers
    /// must never retry by normal paste after this becomes true.
    private(set) var hasAttemptedWrite = false
    private(set) var applicationName: String?
    private(set) var bundleIdentifier: String?
    private(set) var initialSurroundingText: CursorSurroundingText?
    var isAppendOnly: Bool { access.transport == .appendOnlyCanvas }
    var canvasMode: CanvasSurfaceMode? { access.appendOnlyOperations?.surfaceMode }

    isolated deinit {
        // AXObserver uses an unretained callback context. Remove its run-loop
        // source before releasing the native target even if a caller drops its
        // lease without explicitly cancelling.
        nativeTarget?.stopObserving()
    }

    init?(access: Access, onDiagnostic: @escaping (String) -> Void = { _ in },
          readbackTiming: ReadbackTiming = .init()) {
        Self.activeTarget?.cancel()
        if access.transport == .appendOnlyCanvas {
            guard access.appendOnlyOperations != nil, access.focusStatus() == .focused else { return nil }
            self.access = access
            self.onDiagnostic = onDiagnostic
            self.readbackTiming = readbackTiming
            expected = Snapshot(text: "", selection: NSRange(location: 0, length: 0))
            ownedRange = NSRange(location: 0, length: 0)
            initialSurroundingText = nil
            Self.activeTarget = self
            return
        }
        guard access.focusStatus() == .focused, let snapshot = access.snapshot(),
              Self.isValid(snapshot.selection, in: snapshot.text) else { return nil }
        self.access = access
        self.onDiagnostic = onDiagnostic
        self.readbackTiming = readbackTiming
        expected = snapshot
        ownedRange = snapshot.selection
        canAcknowledgeEmptyLineSentinelRemoval = access.transport != .axSelectedText
            && access.allowsEmptyLineSentinelRemoval
            && snapshot.text.utf16.elementsEqual("\n".utf16)
            && snapshot.selection == NSRange(location: 0, length: 0)
        if access.transport == .targetedPaste, access.allowsEmptyLineSentinelRemoval,
           snapshot.selection == NSRange(location: 0, length: 0) {
            let evidence = access.placeholderEvidence()
            let matches = evidence.confirmsEmptyValue(snapshot.text)
            if matches { initialEmptyPlaceholderValue = snapshot.text }
            onDiagnostic("capture_placeholder:value_length=\(snapshot.text.utf16.count):placeholder_length=\(evidence.value?.utf16.count ?? -1):character_count=\(evidence.characterCount.map(String.init(describing:)) ?? "unavailable"):verified_empty=\(matches):source=\(evidence.source):structure=\(evidence.structuralStatus)")
        }
        if initialEmptyPlaceholderValue != nil || canAcknowledgeEmptyLineSentinelRemoval {
            initialSurroundingText = .empty
        } else {
            initialSurroundingText = CursorSurroundingText.from(
                text: snapshot.text,
                selection: snapshot.selection
            )
        }
        Self.activeTarget = self
    }

    static func capture(
        application: NSRunningApplication,
        isDictationHotkeyEvent: @escaping @MainActor (NSEvent) -> Bool = { _ in false },
        onDiagnostic: @escaping (String) -> Void = { _ in }
    ) async -> LiveDictationTextTarget? {
        activeTarget?.cancel()
        let result = await AccessibilityTarget.capture(application: application)
        guard let native = result.target,
              let target = LiveDictationTextTarget(access: native.access, onDiagnostic: onDiagnostic) else {
            if let reason = result.reason {
                onDiagnostic("capture_unavailable:\(reason)")
            } else {
                onDiagnostic("capture_unavailable")
            }
            return nil
        }
        target.nativeTarget = native
        target.applicationName = native.application.localizedName
        target.bundleIdentifier = native.application.bundleIdentifier
        onDiagnostic("transport:\(native.transport.rawValue)")
        if let canvasMode = native.canvasMode {
            onDiagnostic("canvas_mode:\(canvasMode.rawValue)")
        }
        if let canvasMatchReason = native.canvasMatchReason {
            onDiagnostic("canvas_reason:\(canvasMatchReason)")
        }
        guard await native.observeChanges(
            isDictationHotkeyEvent: isDictationHotkeyEvent,
            onFocusChange: { [weak target] in
                target?.focusTargetDidChange()
            }, onTextChange: { [weak target] in
                target?.textTargetDidChange()
            }, onKnownFocusDeparture: { [weak target] reason in
                target?.focusTargetDidDepart(reason: reason)
            }
        ) else {
            onDiagnostic("observer_unavailable")
            target.cancel()
            return nil
        }
        guard !Task.isCancelled, activeTarget === target else { target.cancel(); return nil }
        return target
    }

    /// One mutation at a time, including the renderer's asynchronous readback.
    /// Finalization joins the queue and rejects any subsequently offered preview.
    @discardableResult
    func update(text: String) async -> Bool {
        guard !isFinishing, await acquireOperation() else { return false }
        defer { releaseOperation() }
        return await performUpdate(text: text, frozenPrefixLength: frozenCommittedText.utf16.count)
    }

    /// A healthy preview may be deferred when it would rewrite too much tail.
    /// Commitments advance only when their complete text has been acknowledged.
    @discardableResult
    func update(committedText: String, tail: String) async -> Bool {
        guard !isFinishing, await acquireOperation() else { return false }
        defer { releaseOperation() }
        let normalizeForCell = access.transport == .appendOnlyCanvas
            && access.appendOnlyOperations?.surfaceMode == .spreadsheetCell
        let committedText = normalizeForCell ? Self.normalizeCanvasLineBreaks(committedText) : committedText
        let tail = normalizeForCell ? Self.normalizeCanvasLineBreaks(tail) : tail
        guard committedText.utf16.starts(with: frozenCommittedText.utf16) else {
            return suspend("committed_prefix_changed")
        }
        let text = committedText + tail
        let boundary = committedText.utf16.count
        var offset = 0
        let boundaries = [0] + text.map { character in
            offset += String(character).utf16.count
            return offset
        }
        guard boundaries.contains(boundary) else { return suspend("committed_boundary_invalid") }
        let accepted = await performUpdate(text: text, frozenPrefixLength: frozenCommittedText.utf16.count,
                                           maximumRewrittenGraphemes: 80)
        let acknowledgedText = (expected.text as NSString).substring(with: ownedRange)
        if accepted, acknowledgedText.utf16.elementsEqual(text.utf16) {
            frozenCommittedText = committedText
        }
        return accepted
    }

    @discardableResult
    func finish(text: String) async -> Bool {
        guard !isClosed, !isFinishing else { return false }
        isFinishing = true
        guard await acquireOperation() else { return false }
        defer { releaseOperation() }
        let delivered: Bool
        if access.transport == .appendOnlyCanvas, let canvasOps = access.appendOnlyOperations {
            let allowsNewlines = canvasOps.surfaceMode != .spreadsheetCell
            let normalized = allowsNewlines ? text : Self.normalizeCanvasLineBreaks(text)
            delivered = await performCanvasUpdate(text: normalized, allowNewlines: allowsNewlines)
        } else if let paste = access.paste {
            delivered = await performFinalPaste(text: text, paste: paste)
        } else {
            delivered = await performUpdate(text: text)
        }
        cancel()
        return delivered
    }

    private static func normalizeCanvasLineBreaks(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
    }

    private func acquireOperation() async -> Bool {
        guard !isClosed, !isSuspended, !Task.isCancelled else { return false }
        if !operationInProgress {
            operationInProgress = true
            availabilityWaitUsed = 0
            return true
        }
        return await withCheckedContinuation { operationWaiters.append($0) }
    }

    private func releaseOperation() {
        if !isClosed, !operationWaiters.isEmpty {
            availabilityWaitUsed = 0
            operationWaiters.removeFirst().resume(returning: true)
        } else {
            operationInProgress = false
        }
    }

    private func performUpdate(text: String, frozenPrefixLength: Int = 0,
                               maximumRewrittenGraphemes: Int? = nil) async -> Bool {
        if access.transport == .appendOnlyCanvas {
            guard let canvasOps = access.appendOnlyOperations else {
                return suspend("canvas_transport_unavailable")
            }
            let allowsNewlines = canvasOps.surfaceMode != .spreadsheetCell
            let normalized = allowsNewlines ? text : Self.normalizeCanvasLineBreaks(text)
            return await performCanvasUpdate(text: normalized, allowNewlines: allowsNewlines)
        }
        guard await waitForCurrent() else { return isPaused && !isClosed && !isFinishing }
        // Empty provisional hypotheses never erase existing or previously emitted text.
        if text.isEmpty { return true }
        let usesKeyboard = access.transport == .targetedKeyboard
        let usesPaste = access.transport == .targetedPaste
        let usesEvents = usesKeyboard || usesPaste
        guard !usesEvents || LiveDictationKeyboardInput.isSupported(text) else {
            return suspend("keyboard_text_unsupported")
        }
        let nextText = (expected.text as NSString).replacingCharacters(in: ownedRange, with: text)
        if nextText.utf16.elementsEqual(expected.text.utf16) { return true }
        let nextCaret = NSRange(location: ownedRange.location + (text as NSString).length, length: 0)
        let previous = (expected.text as NSString).substring(with: ownedRange).map(String.init)
        let proposed = text.map(String.init)
        var prefixCount = 0
        while prefixCount < min(previous.count, proposed.count),
              previous[prefixCount].utf16.elementsEqual(proposed[prefixCount].utf16) {
            prefixCount += 1
        }
        // Event delivery replaces one retained grapheme instead of sending
        // Delete or pasting empty text. Never replace a frozen committed grapheme.
        if usesEvents, prefixCount == proposed.count { prefixCount -= 1 }
        let prefixLength = proposed.prefix(prefixCount).reduce(0) { $0 + $1.utf16.count }
        if prefixLength < frozenPrefixLength {
            if maximumRewrittenGraphemes != nil, usesEvents,
               text.utf16.count == frozenPrefixLength,
               text.utf16.elementsEqual(frozenCommittedText.utf16) {
                onDiagnostic("preview_deferred_committed_boundary")
                return true
            }
            return suspend("committed_prefix_changed")
        }
        if let maximumRewrittenGraphemes, previous.count - prefixCount > maximumRewrittenGraphemes {
            onDiagnostic("preview_deferred_rewrite_limit")
            return true
        }
        let editRange = NSRange(location: ownedRange.location + prefixLength,
                                length: ownedRange.length - prefixLength)
        let replacement = proposed.dropFirst(prefixCount).joined()
        let pasteChunks: [String]?
        if usesPaste {
            guard access.paste != nil, let chunks = Self.livePasteChunks(replacement), !chunks.isEmpty else {
                return suspend("live_paste_unsupported")
            }
            pasteChunks = chunks
        } else { pasteChunks = nil }
        let keyboardPlan: [KeyboardStep]?
        if usesKeyboard {
            // Plan only the changed suffix, so an agreed prefix never splits a
            // burst. Preflight the complete replacement before selecting text.
            guard let plan = access.keyboardPlan?(replacement), !plan.isEmpty,
                  plan.allSatisfy({ !$0.text.isEmpty && $0.text.count <= 8 }),
                  plan.map(\.text).joined().utf16.elementsEqual(replacement.utf16) else {
                return suspend("keyboard_text_unsupported")
            }
            keyboardPlan = plan
        } else {
            keyboardPlan = nil
        }
        hasAttemptedWrite = true
        isMutating = true
        defer {
            isMutating = false
            if pendingTextValidation {
                pendingTextValidation = false
                scheduleNotificationValidation()
            }
        }
        if let pasteChunks, let paste = access.paste {
            return await performLivePasteUpdate(chunks: pasteChunks, editRange: editRange, paste: paste)
        }
        if let keyboardPlan {
            return await performKeyboardUpdate(plan: keyboardPlan, prefixLength: prefixLength)
        }
        let selected = Snapshot(text: expected.text, selection: editRange)
        guard await select(editRange, matching: expected) else { return suspend("selection_write_failed") }
        guard await awaitReadback(selected, stale: expected, stage: "selection") != nil else { return false }
        // Revalidate immediately before the second write, even after its ACK.
        guard await waitForSnapshot(matching: selected) != nil else {
            return isClosed ? false : suspend("selection_verification_unavailable")
        }
        guard await replaceSelection(replacement, matching: selected) else { return suspend("text_write_failed") }
        let next = Snapshot(text: nextText, selection: nextCaret)
        guard await awaitReadback(next, stale: selected, stage: "text") != nil else { return false }
        hasInsertedText = true
        expected = next
        ownedRange = NSRange(location: ownedRange.location, length: (text as NSString).length)
        return true
    }

    private func performCanvasUpdate(text: String, allowNewlines: Bool) async -> Bool {
        guard await waitForCanvasFocus() else { return isPaused && !isClosed && !isFinishing }
        if text.isEmpty || text.utf16.elementsEqual(insertedCanvasText.utf16) { return true }
        guard text.utf16.starts(with: insertedCanvasText.utf16) else {
            return suspend("committed_prefix_changed")
        }
        guard let deltaStart = text.utf16.index(text.utf16.startIndex, offsetBy: insertedCanvasText.utf16.count, limitedBy: text.utf16.endIndex) else {
            return suspend("committed_prefix_changed")
        }
        let delta = String(decoding: text.utf16[deltaStart...], as: UTF16.self)
        guard !delta.isEmpty else { return true }
        guard LiveDictationFinalPaste.isSupportedPasteText(delta, allowNewlines: allowNewlines) else {
            return suspend("canvas_text_unsupported")
        }
        guard let canvasOps = access.appendOnlyOperations else {
            return suspend("canvas_transport_unavailable")
        }
        hasAttemptedWrite = true
        isMutating = true
        defer {
            isMutating = false
            if pendingTextValidation {
                pendingTextValidation = false
                scheduleNotificationValidation()
            }
        }
        let delivered = await canvasOps.append(
            delta,
            allowNewlines,
            { [self] in await self.canvasPreflightIsCurrent() },
            { [self] event in self.onDiagnostic("canvas_append:\(event)") }
        )
        guard delivered else {
            if isClosed || isSuspended { return false }
            return suspend("canvas_append_failed")
        }
        guard mutationLeaseIsCurrent() else { return false }
        hasInsertedText = true
        insertedCanvasText = text
        expected = Snapshot(text: text, selection: NSRange(location: text.utf16.count, length: 0))
        ownedRange = NSRange(location: 0, length: text.utf16.count)
        onDiagnostic("canvas_append_acknowledged:characters=\(delta.count)")
        return true
    }

    private func canvasPreflightIsCurrent() async -> Bool {
        guard await waitForCanvasFocus() else { return false }
        return mutationLeaseIsCurrent()
    }

    private func waitForCanvasFocus() async -> Bool {
        while !isClosed {
            let started = readbackTiming.now()
            if await mutationIsCurrent() {
                resumeAvailability()
                return true
            }
            guard !isClosed, !isSuspended else { return false }
            availabilityWaitUsed += max(0, readbackTiming.now() - started)
            guard availabilityWaitUsed < readbackTiming.availabilityTimeout else {
                onDiagnostic("accessibility_wait_exhausted")
                return false
            }
            let waitStarted = readbackTiming.now()
            await readbackTiming.wait()
            availabilityWaitUsed += max(0, readbackTiming.now() - waitStarted)
        }
        return false
    }

    /// Small payloads avoid handing a whole dictation to the host's large-paste
    /// handling. Keep exact UTF-16 and grapheme boundaries; never retry uncertain
    /// clipboard delivery through keystrokes or a different transport.
    static func livePasteChunks(_ text: String) -> [String]? {
        let maximumUnits = 128
        var chunks: [String] = []
        var chunk = ""
        var count = 0
        for character in text {
            let value = String(character)
            let units = value.utf16.count
            guard units <= maximumUnits else { return nil }
            if count + units > maximumUnits {
                chunks.append(chunk)
                chunk = ""
                count = 0
            }
            chunk += value
            count += units
        }
        if !chunk.isEmpty { chunks.append(chunk) }
        return chunks
    }

    private func performLivePasteUpdate(chunks: [String], editRange: NSRange, paste: Access.Paste) async -> Bool {
        let base = ownedRange.location
        var range = editRange
        for chunk in chunks {
            guard await waitForCurrent() else { return isPaused && !isClosed && !isFinishing }
            let selected = Snapshot(text: expected.text, selection: range)
            let pasted = Snapshot(text: (expected.text as NSString).replacingCharacters(in: range, with: chunk),
                selection: NSRange(location: range.location + chunk.utf16.count, length: 0))
            let removesPlaceholder = isCapturedEmptyPlaceholder(selected)
            let sentinelRemoved: Snapshot? = (removesPlaceholder || (canAcknowledgeEmptyLineSentinelRemoval
                && selected.text.utf16.elementsEqual("\n".utf16)))
                && selected.selection == NSRange(location: 0, length: 0)
                ? Snapshot(text: chunk, selection: pasted.selection) : nil
            guard await preparePasteSelection(selected) else { return false }
            canAcknowledgeEmptyLineSentinelRemoval = false
            initialEmptyPlaceholderValue = nil
            var acknowledged = false
            let delivered = await paste(chunk, { [self] in
                guard await waitForSnapshot(matching: selected) != nil else { return false }
                if removesPlaceholder { return await verifyEmptyPlaceholder(selected) }
            return mutationLeaseIsCurrent()
            }, { [self] in
                guard let observed = await awaitReadback(pasted, stale: selected, stage: "live_paste",
                                                        alternate: sentinelRemoved) else { return false }
                if removesPlaceholder, observed == sentinelRemoved { onDiagnostic("live_paste_empty_placeholder_removed") }
                hasInsertedText = true
                lastPasteAcknowledgedAt = readbackTiming.now()
                expected = observed
                ownedRange = NSRange(location: base, length: observed.selection.location - base)
                acknowledged = true
                return true
            }, { [self] event in onDiagnostic("live_paste:\(event)") })
            guard delivered, acknowledged else {
                if isClosed || isSuspended { return false }
                return suspend("live_paste_failed")
            }
            // Restore of the clipboard can suspend after ACK. Recheck ownership
            // even for the final chunk before reporting this preview as delivered.
            guard await waitForCurrent() else { return isPaused && !isClosed && !isFinishing }
            onDiagnostic("live_paste_acknowledged:characters=\(chunk.count)")
            range = expected.selection
        }
        return true
    }

    /// Cleanup can change earlier words, but unchanged leading/trailing text
    /// need not disappear. Select only the differing middle and paste it once.
    /// This is chosen at capture time, never a retry after an uncertain write.
    private func performFinalPaste(text: String, paste: Access.Paste) async -> Bool {
        guard await waitForCurrent() else { return false }
        if text.isEmpty { return true }
        let allowFinalNewlines = access.transport == .targetedPaste
        guard LiveDictationFinalPaste.isSupportedPasteText(text, allowNewlines: allowFinalNewlines) else {
            return suspend("final_paste_text_unsupported")
        }
        let old = (expected.text as NSString).substring(with: ownedRange)
        if old.utf16.elementsEqual(text.utf16) { return true }
        let previous = old.map(String.init)
        let proposed = text.map(String.init)
        var prefix = 0
        while prefix < min(previous.count, proposed.count),
              previous[prefix].utf16.elementsEqual(proposed[prefix].utf16) { prefix += 1 }
        var suffix = 0
        while suffix < min(previous.count, proposed.count) - prefix,
              previous[previous.count - suffix - 1].utf16.elementsEqual(proposed[proposed.count - suffix - 1].utf16) {
            suffix += 1
        }
        // Empty clipboard text is not a reliable deletion operation. Include
        // one unchanged neighbour in the same replacement, never a Delete key.
        if prefix + suffix == proposed.count {
            if prefix > 0 { prefix -= 1 } else { suffix -= 1 }
        }
        let prefixLength = proposed.prefix(prefix).reduce(0) { $0 + $1.utf16.count }
        let suffixLength = proposed.suffix(suffix).reduce(0) { $0 + $1.utf16.count }
        let replacement = proposed[prefix..<(proposed.count - suffix)].joined()
        let editRange = NSRange(location: ownedRange.location + prefixLength,
            length: ownedRange.length - prefixLength - suffixLength)
        let selected = Snapshot(text: expected.text, selection: editRange)
        let nextText = (expected.text as NSString).replacingCharacters(in: editRange, with: replacement)
        let pasted = Snapshot(text: nextText,
            selection: NSRange(location: editRange.location + replacement.utf16.count, length: 0))
        let removesPlaceholder = isCapturedEmptyPlaceholder(selected)
        let sentinelRemoved: Snapshot? = (removesPlaceholder || (canAcknowledgeEmptyLineSentinelRemoval
            && selected.text.utf16.elementsEqual("\n".utf16)))
            && selected.selection == NSRange(location: 0, length: 0)
            ? Snapshot(text: replacement, selection: pasted.selection) : nil
        let oldBase = ownedRange.location
        hasAttemptedWrite = true
        isMutating = true
        defer {
            isMutating = false
            if pendingTextValidation {
                pendingTextValidation = false
                scheduleNotificationValidation()
            }
        }
        guard await preparePasteSelection(selected) else { return false }
        canAcknowledgeEmptyLineSentinelRemoval = false
        initialEmptyPlaceholderValue = nil
        var acknowledged = false
        let delivered = await paste(replacement, { [self] in
            guard await waitForSnapshot(matching: selected) != nil else { return false }
            if removesPlaceholder { return await verifyEmptyPlaceholder(selected) }
            return mutationLeaseIsCurrent()
        }, { [self] in
            guard let observed = await awaitReadback(pasted, stale: selected, stage: "final_paste",
                                                    alternate: sentinelRemoved) else { return false }
            if removesPlaceholder, observed == sentinelRemoved { onDiagnostic("final_paste_empty_placeholder_removed") }
            hasInsertedText = true
            lastPasteAcknowledgedAt = readbackTiming.now()
            expected = observed
            ownedRange = NSRange(location: oldBase, length: text.utf16.count)
            acknowledged = true
            return true
        }, { [self] event in onDiagnostic("final_paste:\(event)") })
        guard delivered, acknowledged else {
            if isClosed || isSuspended { return false }
            return suspend("final_paste_failed")
        }
        guard await waitForCurrent() else { return false }
        // A retained suffix leaves the paste caret in the middle; move it to
        // the end only while the exact pasted snapshot still belongs to us.
        let complete = Snapshot(text: expected.text,
            selection: NSRange(location: oldBase + text.utf16.count, length: 0))
        if expected != complete {
            guard await select(complete.selection, matching: expected) else { return suspend("selection_write_failed") }
            guard await awaitReadback(complete, stale: expected, stage: "final_caret") != nil else { return false }
            expected = complete
        }
        onDiagnostic("final_paste_acknowledged:characters=\(replacement.count)")
        return true
    }

    private func isCapturedEmptyPlaceholder(_ selected: Snapshot) -> Bool {
        guard let initialEmptyPlaceholderValue,
              selected.selection == NSRange(location: 0, length: 0) else { return false }
        return selected.text.utf16.elementsEqual(initialEmptyPlaceholderValue.utf16)
    }

    private func verifyEmptyPlaceholder(_ selected: Snapshot) async -> Bool {
        let evidence = await placeholderEvidence()
        guard evidence.confirmsEmptyValue(selected.text) else {
            onDiagnostic("placeholder_preflight:source=\(evidence.source):structure=\(evidence.structuralStatus)")
            return suspend("placeholder_evidence_changed")
        }
        // Structural IPC can take time. Check the same selection and focus again
        // on the worker after it, then check the process and lease on MainActor.
        guard await mutationIsCurrent(), let observed = await snapshot(), mutationLeaseIsCurrent() else { return false }
        guard observed == selected else { return suspend("placeholder_target_changed") }
        return mutationLeaseIsCurrent()
    }

    private func preparePasteSelection(_ selected: Snapshot) async -> Bool {
        // Rewriting an already-correct selection creates an unacknowledgeable
        // mutation: old and desired readback are identical. A delayed AX setter
        // could then land after the paste and restore the pre-paste caret.
        // Paste preflight still verifies this exact snapshot before dispatch.
        let reused = selected == expected
        onDiagnostic("paste_selection:\(reused ? "reused" : "written"):range=\(selected.selection.location):\(selected.selection.length)")
        if reused { return true }
        guard await select(selected.selection, matching: expected) else { return suspend("selection_write_failed") }
        return await awaitReadback(selected, stale: expected, stage: "selection") != nil
    }

    private func performKeyboardUpdate(plan: [KeyboardStep], prefixLength: Int) async -> Bool {
        let originalBase = ownedRange.location
        let editRange = NSRange(location: originalBase + prefixLength,
                                length: ownedRange.length - prefixLength)
        var current = Snapshot(text: expected.text, selection: editRange)
        guard await select(editRange, matching: expected) else { return suspend("selection_write_failed") }
        guard await awaitReadback(current, stale: expected, stage: "selection") != nil else { return false }
        for step in plan {
            guard await waitForSnapshot(matching: current) != nil else {
                return isClosed ? false : suspend("keyboard_target_unavailable")
            }
            let nextText = (current.text as NSString).replacingCharacters(in: current.selection, with: step.text)
            let next = Snapshot(text: nextText,
                selection: NSRange(location: current.selection.location + step.text.utf16.count, length: 0))
            // Codex can expose an empty composer as one newline, then remove
            // that placeholder on the first key. Do not normalize at capture:
            // only acknowledge this exact observed first-key transformation.
            let sentinelRemoved: Snapshot?
            if canAcknowledgeEmptyLineSentinelRemoval,
               current.text.utf16.elementsEqual("\n".utf16),
               current.selection == NSRange(location: 0, length: 0) {
                sentinelRemoved = Snapshot(text: step.text, selection: next.selection)
            } else {
                sentinelRemoved = nil
            }
            canAcknowledgeEmptyLineSentinelRemoval = false
            // The renderer can expose intermediate states of an already posted
            // burst. Only these exact prefixes may settle toward the complete ACK.
            var intermediateText = ""
            let intermediates = step.text.dropLast().map { character in
                intermediateText.append(character)
                return Snapshot(text: (current.text as NSString).replacingCharacters(in: current.selection, with: intermediateText),
                    selection: NSRange(location: current.selection.location + intermediateText.utf16.count, length: 0))
            }
            guard step.send({
                guard self.synchronousMutationIsCurrent() else { return false }
                guard let snapshot = self.access.snapshot() else {
                    self.onDiagnostic("keyboard_validation_snapshot_unavailable")
                    return false
                }
                guard snapshot == current else {
                    let textMatches = snapshot.text.utf16.elementsEqual(current.text.utf16)
                    let caretMatches = snapshot.selection == current.selection
                    self.onDiagnostic("keyboard_validation_snapshot_changed:textMatches=\(textMatches),caretMatches=\(caretMatches)")
                    return false
                }
                return true
            }, { self.onDiagnostic("keyboard_dispatch_\($0.rawValue)") }) else {
                if isClosed || isSuspended { return false }
                return suspend("keyboard_dispatch_failed")
            }
            guard let acknowledged = await awaitReadback(next, stale: current, stage: "keyboard_text",
                                                        alternate: sentinelRemoved, intermediates: intermediates) else { return false }
            if let sentinelRemoved, acknowledged == sentinelRemoved {
                onDiagnostic("keyboard_empty_line_sentinel_removed")
            }
            hasInsertedText = true
            // Track acknowledged prefixes so cancellation leaves exactly the text
            // already delivered; later events and queued updates cannot resume it.
            expected = acknowledged
            ownedRange = NSRange(location: originalBase, length: acknowledged.selection.location - originalBase)
            current = acknowledged
        }
        return true
    }

    /// An accepted native setter can precede the browser's cached AX tree update.
    /// Exact old/new text and caret components may settle independently. The
    /// optional first-key sentinel result is another exact text candidate, with
    /// the same desired caret. Only a complete desired/alternate snapshot succeeds.
    /// Polling never retries a mutation, and no queued operation can run meanwhile.
    private func awaitReadback(_ desired: Snapshot, stale: Snapshot, stage: String,
                               alternate: Snapshot? = nil, intermediates: [Snapshot] = []) async -> Snapshot? {
        var deadline = readbackTiming.now() + readbackTiming.timeout
        var reportedStates = Set<String>()
        while true {
            let before = readbackTiming.now()
            let revision = availabilityRevision
            guard let observed = await waitForSnapshot() else {
                if !isClosed { suspend("\(stage)_availability_timeout") }
                return nil
            }
            if revision != availabilityRevision { deadline += readbackTiming.now() - before }
            if observed == desired { resumeAvailability(); return observed }
            if let alternate, observed == alternate { resumeAvailability(); return observed }
            // AX value and selection are separate reads and may be refreshed by
            // the editor in either order. Only the exact allowed components are
            // eligible to settle; an intermediate snapshot never authorizes the
            // next write, even if its caret is beyond the stale text's end.
            let oldText = observed.text.utf16.elementsEqual(stale.text.utf16)
            let newText = observed.text.utf16.elementsEqual(desired.text.utf16)
            let alternateText = alternate.map { observed.text.utf16.elementsEqual($0.text.utf16) } ?? false
            let oldCaret = observed.selection == stale.selection
            let newCaret = observed.selection == desired.selection
            let intermediateText = intermediates.contains { observed.text.utf16.elementsEqual($0.text.utf16) }
            let intermediateCaret = intermediates.contains { observed.selection == $0.selection }
            let textState = newText ? "new" : oldText ? "old" : alternateText ? "alternate" : "other"
            let caretState = newCaret ? "new" : oldCaret ? "old" : "other"
            let state = "\(textState):\(caretState)"
            let timedOut = readbackTiming.now() >= deadline
            if (observed != stale || timedOut) && reportedStates.insert(state).inserted {
                let caseOnly = !newText && observed.text.lowercased().utf16.elementsEqual(desired.text.lowercased().utf16)
                func withoutTrailingNewlines(_ text: String) -> String {
                    var result = text
                    while result.last == "\n" || result.last == "\r" || result.last == "\r\n" {
                        result.removeLast()
                    }
                    return result
                }
                let trailingNewlineOnly = !newText && withoutTrailingNewlines(observed.text).utf16
                    .elementsEqual(withoutTrailingNewlines(desired.text).utf16)
                onDiagnostic("\(stage)_readback_state:text=\(textState),lengths=\(observed.text.utf16.count)/\(stale.text.utf16.count)/\(desired.text.utf16.count),caret=\(caretState),ranges=\(observed.selection.location):\(observed.selection.length)/\(stale.selection.location):\(stale.selection.length)/\(desired.selection.location):\(desired.selection.length),caseOnly=\(caseOnly),trailingNewlineOnly=\(trailingNewlineOnly)")
            }
            guard (oldText || newText || alternateText || intermediateText) && (oldCaret || newCaret || intermediateCaret) else {
                suspend("\(stage)_readback_changed")
                return nil
            }
            guard !timedOut else {
                suspend("\(stage)_readback_timeout")
                return nil
            }
            await readbackTiming.wait()
        }
    }

    private func mutationLeaseIsCurrent() -> Bool {
        guard !isClosed, !isSuspended, Self.activeTarget === self, !Task.isCancelled else { return false }
        switch access.asyncOperations?.currentProcessStatus() ?? .focused {
        case .focused: return true
        case .unavailable(let reason): pauseAvailability(reason); return false
        case .departed(let reason): return suspend(reason)
        }
    }

    private func snapshot() async -> Snapshot? {
        let result: Snapshot?
        if let operations = access.asyncOperations { result = await operations.snapshot() }
        else { result = access.snapshot() }
        return mutationLeaseIsCurrent() ? result : nil
    }

    private func placeholderEvidence() async -> PlaceholderEvidence {
        if let operations = access.asyncOperations { return await operations.placeholderEvidence() }
        return access.placeholderEvidence()
    }

    private func select(_ range: NSRange, matching snapshot: Snapshot) async -> Bool {
        guard mutationLeaseIsCurrent() else { return false }
        let success: Bool
        if let operations = access.asyncOperations { success = await operations.select(range, snapshot) }
        else { success = access.select(range) }
        return success && mutationLeaseIsCurrent()
    }

    private func replaceSelection(_ text: String, matching snapshot: Snapshot) async -> Bool {
        guard mutationLeaseIsCurrent() else { return false }
        let success: Bool
        if let operations = access.asyncOperations { success = await operations.replaceSelection(text, snapshot) }
        else { success = access.replaceSelection(text) }
        return success && mutationLeaseIsCurrent()
    }

    // Synchronous fake transports retain immediate notifications in deterministic
    // tests. Native transports always use asynchronous AX operations below.
    private func synchronousMutationIsCurrent() -> Bool {
        guard mutationLeaseIsCurrent(), access.asyncOperations == nil else { return false }
        return handleFocusStatus(access.focusStatus())
    }

    private func mutationIsCurrent() async -> Bool {
        guard !isClosed, !isSuspended, Self.activeTarget === self else { return false }
        guard !Task.isCancelled else { return suspend("cancelled") }
        let status: FocusStatus
        if let operations = access.asyncOperations { status = await operations.focusStatus() }
        else { status = access.focusStatus() }
        guard mutationLeaseIsCurrent() else { return false }
        return handleFocusStatus(status)
    }

    private func handleFocusStatus(_ status: FocusStatus) -> Bool {
        switch status {
        case .focused: return true
        case .unavailable(let reason): pauseAvailability(reason); return false
        case .departed(let reason): return suspend(reason)
        }
    }

    private func pauseAvailability(_ reason: String) {
        availabilityRevision += 1
        if !isPaused { onDiagnostic("accessibility_paused:\(reason)") }
        isPaused = true
    }

    private func resumeAvailability() {
        if isPaused { onDiagnostic("accessibility_resumed") }
        isPaused = false
    }

    /// No mutation is retried here. An unknown focus/snapshot is read again
    /// within one cumulative operation budget. Every successful verification
    /// still requires the captured field and, when supplied, the exact snapshot.
    private func waitForSnapshot(matching required: Snapshot? = nil) async -> Snapshot? {
        while !isClosed {
            let started = readbackTiming.now()
            if await mutationIsCurrent() {
                if let observed = await snapshot(), mutationLeaseIsCurrent() {
                    if let required, observed != required {
                        reportSnapshotMismatch(observed, expected: required, stage: "verification")
                        suspend("text_or_caret_changed")
                        return nil
                    }
                    if required != nil { resumeAvailability() }
                    return observed
                }
                pauseAvailability("snapshot_unavailable")
            }
            guard !isClosed else { return nil }
            availabilityWaitUsed += max(0, readbackTiming.now() - started)
            guard availabilityWaitUsed < readbackTiming.availabilityTimeout else {
                onDiagnostic("accessibility_wait_exhausted")
                return nil
            }
            let waitStarted = readbackTiming.now()
            await readbackTiming.wait()
            availabilityWaitUsed += max(0, readbackTiming.now() - waitStarted)
        }
        return nil
    }

    private func waitForCurrent() async -> Bool {
        await waitForSnapshot(matching: expected) != nil
    }

    /// Cancellation leaves already inserted text in place and rejects late work.
    func cancel() {
        isClosed = true
        let waiters = operationWaiters
        operationWaiters.removeAll()
        waiters.forEach { $0.resume(returning: false) }
        notificationValidationTask?.cancel()
        notificationValidationTask = nil
        nativeTarget?.stopObserving()
        if Self.activeTarget === self { Self.activeTarget = nil }
    }

    /// AX may deliver our own selection/value notifications reentrantly while
    /// replacing text. Validate them after the complete, verified mutation;
    /// focus-change notifications still suspend immediately.
    func textTargetDidChange() {
        if isMutating {
            pendingTextValidation = true
        } else {
            scheduleNotificationValidation()
        }
    }

    /// Editors may announce focus again for the same field while its selection
    /// changes. Revalidate the identity instead of treating every notification
    /// as a focus departure. An actual departure still permanently revokes us.
    func focusTargetDidChange() {
        guard !isClosed else { return }
        textTargetDidChange()
    }

    /// Unlike a redundant AX focus notification, this records a known departure
    /// even if its notification arrives after the original app becomes active again.
    func focusTargetDidDepart(reason: String = "focus_changed") {
        guard !isClosed else { return }
        _ = suspend(reason)
    }

    private func scheduleNotificationValidation() {
        guard !isClosed else { return }
        if access.transport == .appendOnlyCanvas {
            if access.asyncOperations == nil {
                guard synchronousMutationIsCurrent() else { return }
                resumeAvailability()
                return
            }
            guard notificationValidationTask == nil else { return }
            notificationValidationTask = Task { [weak self] in
                guard let self else { return }
                defer { self.notificationValidationTask = nil }
                guard await self.acquireOperation() else { return }
                defer { self.releaseOperation() }
                _ = await self.validateCurrent()
            }
            return
        }
        if access.asyncOperations == nil {
            guard synchronousMutationIsCurrent() else { return }
            guard let observed = access.snapshot() else { pauseAvailability("snapshot_unavailable"); return }
            if observed != expected {
                reportSnapshotMismatch(observed, expected: expected, stage: "notification")
                _ = suspend("text_or_caret_changed")
            } else { resumeAvailability() }
            return
        }
        guard notificationValidationTask == nil else { return }
        notificationValidationTask = Task { [weak self] in
            guard let self else { return }
            defer { self.notificationValidationTask = nil }
            guard await self.acquireOperation() else { return }
            defer { self.releaseOperation() }
            _ = await self.validateCurrent()
        }
    }

    @discardableResult
    private func validateCurrent() async -> Bool {
        guard await mutationIsCurrent() else { return false }
        if access.transport == .appendOnlyCanvas {
            resumeAvailability()
            return true
        }
        guard let snapshot = await snapshot(), mutationLeaseIsCurrent() else {
            pauseAvailability("snapshot_unavailable")
            return false
        }
        guard snapshot == expected else {
            reportSnapshotMismatch(snapshot, expected: expected, stage: "notification")
            return suspend("text_or_caret_changed")
        }
        resumeAvailability()
        return true
    }

    private func reportSnapshotMismatch(_ observed: Snapshot, expected: Snapshot, stage: String) {
        let textMatches = observed.text.utf16.elementsEqual(expected.text.utf16)
        let caretMatches = observed.selection == expected.selection
        let sincePaste = lastPasteAcknowledgedAt.map { Int(max(0, readbackTiming.now() - $0) * 1000) } ?? -1
        // Structural metadata only; never log the field or dictated text.
        onDiagnostic("snapshot_mismatch:stage=\(stage),textMatches=\(textMatches),caretMatches=\(caretMatches),lengths=\(observed.text.utf16.count)/\(expected.text.utf16.count),ranges=\(observed.selection.location):\(observed.selection.length)/\(expected.selection.location):\(expected.selection.length),sincePasteAckMs=\(sincePaste)")
    }

    @discardableResult
    private func suspend(_ reason: String) -> Bool {
        let firstSuspension = !isSuspended
        onDiagnostic(reason)
        isSuspended = true
        cancel()
        if firstSuspension { onSuspended?() }
        return false
    }

    private static func isValid(_ range: NSRange, in text: String) -> Bool {
        let count = (text as NSString).length
        guard range.location >= 0, range.location <= count,
              range.length >= 0, range.length <= count - range.location else { return false }
        // Foundation's Range(NSRange, in:) can represent an index between UTF-16
        // surrogate units. Check both boundaries explicitly before NSString edits.
        let units = Array(text.utf16)
        func isBoundary(_ offset: Int) -> Bool {
            guard offset > 0, offset < units.count else { return true }
            return !(0xD800...0xDBFF).contains(units[offset - 1])
                || !(0xDC00...0xDFFF).contains(units[offset])
        }
        return isBoundary(range.location) && isBoundary(range.location + range.length)
    }
}

private final class AccessibilityTarget: @unchecked Sendable {
    let application: NSRunningApplication
    private let element: AXUIElement
    let transport: LiveDictationTextTarget.Transport
    let canvasMode: LiveDictationTextTarget.CanvasSurfaceMode?
    let canvasMatchReason: String?
    private let requiresWebArea: Bool
    private let capturedWindow: AXUIElement?
    private let capturedPageID: String?
    private let domClasses: [String]
    private let appElement: AXUIElement
    @MainActor private var observer: AXObserver?
    @MainActor private var activationObserver: NSObjectProtocol?
    @MainActor private var canvasInputMonitor: Any?
    private var hasEnteredCellEditModeStorage = false
    private var pinnedNativeCellEditor: AXUIElement?
    private var hasEnteredCellEditMode: Bool {
        get { validityLock.withLock { hasEnteredCellEditModeStorage } }
        set { validityLock.withLock { hasEnteredCellEditModeStorage = newValue } }
    }
    @MainActor private var onFocusChange: (() -> Void)?
    @MainActor private var onTextChange: (() -> Void)?
    @MainActor private var onKnownFocusDeparture: ((String) -> Void)?

    private let worker = LiveDictationAXWorker()
    private let validityLock = NSLock()
    private var invalidated = false
    private var initialSnapshot: LiveDictationTextTarget.Snapshot?
    private var initialPlaceholder = LiveDictationTextTarget.PlaceholderEvidence()

    private var isValid: Bool { validityLock.withLock { !invalidated } }

    private init(application: NSRunningApplication, element: AXUIElement, appElement: AXUIElement,
                 transport: LiveDictationTextTarget.Transport, domClasses: [String] = [],
                 canvasMode: LiveDictationTextTarget.CanvasSurfaceMode? = nil,
                 canvasMatchReason: String? = nil,
                 requiresWebArea: Bool = false,
                 capturedWindow: AXUIElement? = nil,
                 capturedPageID: String? = nil) {
        self.application = application
        self.element = element
        self.transport = transport
        self.domClasses = domClasses
        self.appElement = appElement
        self.canvasMode = canvasMode
        self.canvasMatchReason = canvasMatchReason
        self.requiresWebArea = requiresWebArea
        self.capturedWindow = capturedWindow
        self.capturedPageID = capturedPageID
    }



    struct CaptureResult: @unchecked Sendable {
        let target: AccessibilityTarget?
        let reason: String?
    }

    @MainActor
    static func capture(application app: NSRunningApplication) async -> CaptureResult {
        guard AXIsProcessTrusted(),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            return .init(target: nil, reason: "untrusted_or_unfocused")
        }
        // The worker owns every AX request, including the first focused-element
        // lookup. Its deadline bounds capture even when an AX provider ignores
        // the per-IPC timeout; no late result can establish a cursor lease.
        let worker = LiveDictationAXWorker()
        let result: CaptureResult? = await worker.run(timeout: 0.75) {
            let appElement = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(appElement, 0.1)
            var raw: CFTypeRef?
            guard AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &raw) == .success,
                  let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() else {
                return .init(target: nil, reason: "no_focused_element")
            }
            let element = raw as! AXUIElement
            AXUIElementSetMessagingTimeout(element, 0.1)
            let role = string(element, kAXRoleAttribute)
            let subrole = optionalSubrole(element)
            let roleDescription = string(element, kAXRoleDescriptionAttribute)
            let isEditable = boolAttribute(element, "AXEditable")
            let selectedTextSettable = settable(element, kAXSelectedTextAttribute)
            var rawClasses: CFTypeRef?
            let hasDOMClassList = AXUIElementCopyAttributeValue(element, "AXDOMClassList" as CFString, &rawClasses) == .success
            let domClasses = (rawClasses as? [String]) ?? []
            let webContext = webAreaContext(for: element, appElement: appElement, hasDOMClassList: hasDOMClassList)
            let isWebContent = hasDOMClassList || (role == kAXTextAreaRole && webContext.isInWebArea)
            let transport = LiveDictationTextTarget.transport(
                for: app.bundleIdentifier,
                role: role,
                classes: domClasses,
                isWebContent: isWebContent,
                selectedTextSettable: selectedTextSettable
            )
            let rangeSettable = settable(element, kAXSelectedTextRangeAttribute)
            let rawAXValue = string(element, kAXValueAttribute)
            let supportsRangeRead = rawAXValue != nil
                || supportsParameterizedAttribute(element, kAXStringForRangeParameterizedAttribute)
            let hasValue = supportsRangeRead && readText(element, preferFullRange: transport == .targetedPaste) != nil
            let supportsAXReplacement = supportsReplacement(
                role: role,
                subrole: subrole,
                rangeSettable: rangeSettable,
                selectedTextSettable: selectedTextSettable,
                hasValue: hasValue,
                transport: transport
            )
            func makeCanvasTarget(_ match: LiveDictationTextTarget.CanvasSurfaceMatch) -> CaptureResult {
                let target = AccessibilityTarget(
                    application: app,
                    element: element,
                    appElement: appElement,
                    transport: .appendOnlyCanvas,
                    domClasses: domClasses,
                    canvasMode: match.mode,
                    canvasMatchReason: match.reason,
                    requiresWebArea: match.requiresWebArea,
                    capturedWindow: webContext.focusedWindow,
                    capturedPageID: match.pageIdentifier
                )
                guard target.focusStatus() == .focused else {
                    return .init(target: nil, reason: "canvas_unfocused")
                }
                return .init(target: target, reason: nil)
            }
            let canvasContext = LiveDictationTextTarget.CanvasCaptureContext(
                role: role,
                subrole: subrole,
                roleDescription: roleDescription,
                bundleIdentifier: app.bundleIdentifier,
                isInWebArea: webContext.isInWebArea,
                isInBlankIframeWebArea: webContext.isInBlankIframeWebArea,
                webURL: webContext.webURL,
                isEditable: isEditable,
                supportsAXReplacement: supportsAXReplacement,
                hasReadableAXValue: rawAXValue != nil,
                axValueIsEmpty: rawAXValue?.isEmpty ?? true,
                hasFocusedWindow: webContext.focusedWindow != nil
            )
            if let match = LiveDictationTextTarget.matchCanvasSurface(canvasContext) {
                return makeCanvasTarget(match)
            }
            guard supportsAXReplacement else {
                return .init(
                    target: nil,
                    reason: "unsupported:role=\(role ?? "nil"):subrole=\(subrole ?? "nil"):rangeSettable=\(rangeSettable):selectedTextSettable=\(selectedTextSettable):hasValue=\(hasValue)"
                )
            }
            let target = AccessibilityTarget(
                application: app,
                element: element,
                appElement: appElement,
                transport: transport,
                domClasses: domClasses
            )
            guard target.focusStatus() == .focused else {
                return .init(target: nil, reason: "snapshot_unavailable")
            }
            guard let snapshot = target.snapshot() else {
                let fallbackContext = LiveDictationTextTarget.CanvasCaptureContext(
                    role: role,
                    subrole: subrole,
                    roleDescription: roleDescription,
                    bundleIdentifier: app.bundleIdentifier,
                    isInWebArea: webContext.isInWebArea,
                    isInBlankIframeWebArea: webContext.isInBlankIframeWebArea,
                    webURL: webContext.webURL,
                    isEditable: isEditable,
                    supportsAXReplacement: false,
                    hasReadableAXValue: rawAXValue != nil,
                    axValueIsEmpty: rawAXValue?.isEmpty ?? true,
                    hasFocusedWindow: webContext.focusedWindow != nil
                )
                if let match = LiveDictationTextTarget.matchCanvasSurface(fallbackContext) {
                    return makeCanvasTarget(match)
                }
                return .init(target: nil, reason: "snapshot_unavailable")
            }
            target.initialSnapshot = snapshot
            if transport == .targetedPaste, snapshot.selection == NSRange(location: 0, length: 0) {
                target.initialPlaceholder = target.placeholderEvidence()
            }
            return .init(target: target, reason: nil)
        }
        guard !Task.isCancelled, let result,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else {
            return .init(target: nil, reason: "cancelled_or_timeout")
        }
        return result
    }

    private static let maximumFullRangeUTF16Length = 32_768

    private static func supportsParameterizedAttribute(_ element: AXUIElement, _ attribute: String) -> Bool {
        var names: CFArray?
        guard AXUIElementCopyParameterizedAttributeNames(element, &names) == .success,
              let list = names as? [String] else {
            return false
        }
        return list.contains(attribute)
    }

    private struct WebAreaContext {
        let isInWebArea: Bool
        let isInBlankIframeWebArea: Bool
        let webURL: String?
        let focusedWindow: AXUIElement?
    }

    private static func boolAttribute(_ element: AXUIElement, _ attribute: String) -> Bool {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &raw) == .success,
              let number = raw as? NSNumber else {
            return false
        }
        return number.boolValue
    }

    private static func focusedWindow(for appElement: AXUIElement) -> AXUIElement? {
        var rawWindow: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &rawWindow) == .success,
              let rawWindow, CFGetTypeID(rawWindow) == AXUIElementGetTypeID() else {
            return nil
        }
        let window = rawWindow as! AXUIElement
        AXUIElementSetMessagingTimeout(window, 0.1)
        return window
    }

    private static func httpURLString(_ element: AXUIElement, attribute: String) -> String? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &raw) == .success,
              let raw,
              let urlString = TimeTurnerWindowPrivacy.websiteString(raw) else {
            return nil
        }
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return nil
        }
        return trimmed
    }

    /// Walks from `element` (inclusive) up through `kAXParentAttribute` to find
    /// whether focus sits inside web content and the nearest enclosing HTTP(S)
    /// `AXURL`. Google Docs/Slides route input through hidden `about:blank`
    /// iframes, so inner empty/blank `AXWebArea` nodes must not stop the walk.
    private static func webAreaContext(
        for element: AXUIElement,
        appElement: AXUIElement,
        hasDOMClassList: Bool = false,
        fallbackWindow: AXUIElement? = nil,
        maxDepth: Int = 24
    ) -> WebAreaContext {
        let deadline = ProcessInfo.processInfo.systemUptime + 0.25
        var isInWebArea = hasDOMClassList
        var isInBlankIframeWebArea = false
        var resolvedURL: String?
        var current = element
        for depth in 0...maxDepth {
            if depth > 0 {
                guard ProcessInfo.processInfo.systemUptime < deadline else { break }
                var parentRaw: CFTypeRef?
                guard AXUIElementCopyAttributeValue(current, kAXParentAttribute as CFString, &parentRaw) == .success,
                      let parentRaw, CFGetTypeID(parentRaw) == AXUIElementGetTypeID() else {
                    break
                }
                let parent = parentRaw as! AXUIElement
                AXUIElementSetMessagingTimeout(parent, 0.1)
                current = parent
            }
            if string(current, kAXRoleAttribute) == "AXWebArea" {
                isInWebArea = true
                if resolvedURL == nil {
                    if let url = httpURLString(current, attribute: "AXURL") {
                        resolvedURL = url
                        break
                    } else {
                        isInBlankIframeWebArea = true
                    }
                }
            }
        }
        let window = fallbackWindow ?? focusedWindow(for: appElement)
        if isInWebArea, resolvedURL == nil, let window {
            resolvedURL = httpURLString(window, attribute: kAXDocumentAttribute as String)
        }
        return WebAreaContext(
            isInWebArea: isInWebArea,
            isInBlankIframeWebArea: isInBlankIframeWebArea,
            webURL: resolvedURL,
            focusedWindow: window
        )
    }

    private static func supportsReplacement(
        role: String?,
        subrole: String?,
        rangeSettable: Bool,
        selectedTextSettable: Bool,
        hasValue: Bool,
        transport: LiveDictationTextTarget.Transport
    ) -> Bool {
        guard let role,
              [kAXTextFieldRole, kAXTextAreaRole].contains(role),
              let subrole,
              subrole.isEmpty || subrole == kAXSearchFieldSubrole,
              rangeSettable,
              (transport != .axSelectedText || selectedTextSettable),
              hasValue else { return false }
        // Rich editors which do not expose a string value and a writable selected
        // text range are unsupported. We never reconstruct surrounding formatting.
        return true
    }

    private func snapshot() -> LiveDictationTextTarget.Snapshot? {
        guard isValid,
              let range = DictationContextCapture.selectedTextRange(element),
              range.location >= 0, range.length >= 0,
              let text = Self.readText(
                element,
                rangeEnd: range.location + range.length,
                preferFullRange: transport == .targetedPaste
              ) else { return nil }
        return .init(text: text, selection: NSRange(location: range.location, length: range.length))
    }

    private static func readText(_ element: AXUIElement, rangeEnd: Int = 0, preferFullRange: Bool = false) -> String? {
        let rawValue = string(element, kAXValueAttribute)
        let reportedCount = characterCount(element)
        if let rawValue {
            if preferFullRange {
                let expectedLength = max(rangeEnd, reportedCount ?? 0)
                if expectedLength > rawValue.utf16.count {
                    guard expectedLength <= maximumFullRangeUTF16Length else { return nil }
                    if let fullText = stringForRange(element, location: 0, length: expectedLength),
                       fullText.utf16.count >= rawValue.utf16.count {
                        return fullText
                    }
                }
            }
            return rawValue
        }
        // Mac Catalyst UITextView (e.g. WhatsApp Desktop) may omit AXValue while
        // exposing AXNumberOfCharacters + AXStringForRange.
        guard let reportedCount else { return nil }
        let expectedLength = max(rangeEnd, reportedCount)
        guard expectedLength <= maximumFullRangeUTF16Length else { return nil }
        if expectedLength == 0 { return "" }
        return stringForRange(element, location: 0, length: expectedLength)
    }

    private static func characterCount(_ element: AXUIElement) -> Int? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXNumberOfCharactersAttribute as CFString, &raw) == .success,
              let number = raw as? NSNumber else { return nil }
        let count = number.intValue
        return count >= 0 ? count : nil
    }

    private static func stringForRange(_ element: AXUIElement, location: Int, length: Int) -> String? {
        guard location >= 0, length > 0 else { return nil }
        var cfRange = CFRange(location: location, length: length)
        guard let rangeValue = AXValueCreate(.cfRange, &cfRange) else { return nil }
        var raw: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element,
            kAXStringForRangeParameterizedAttribute as CFString,
            rangeValue,
            &raw
        ) == .success else { return nil }
        return raw as? String
    }

    private func placeholderEvidence() -> LiveDictationTextTarget.PlaceholderEvidence {
        let placeholder = Self.string(element, kAXPlaceholderValueAttribute)
        var evidence = generatedPlaceholderEvidence()
        evidence.value = placeholder
        var raw: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, kAXNumberOfCharactersAttribute as CFString, &raw)
        if result == .success, let raw, CFGetTypeID(raw) == CFNumberGetTypeID(), let number = raw as? NSNumber {
            evidence.characterCount = number.doubleValue
        }
        return evidence
    }

    @MainActor
    var access: LiveDictationTextTarget.Access {
        // These synchronous values are capture-only evidence. Runtime access
        // always goes through asyncOperations and never reuses this snapshot.
        var access = LiveDictationTextTarget.Access(
            snapshot: { [self] in initialSnapshot }, isFocused: { true },
            select: { _ in false }, replaceSelection: { _ in false }, transport: transport,
            allowsEmptyLineSentinelRemoval: LiveDictationTextTarget.allowsEmptyLineSentinelRemoval(for: transport),
            paste: transport != .axSelectedText ? { [self] text, validate, acknowledge, diagnostic in
                await LiveDictationFinalPaste.perform(text: text, to: application.processIdentifier,
                    allowNewlines: transport == .targetedPaste,
                    validateTarget: validate, acknowledge: acknowledge, onDiagnostic: diagnostic)
            } : nil,
            placeholderEvidence: { [self] in initialPlaceholder })
        access.asyncOperations = .init(snapshot: { [self] in
            let observed = await worker.run { [self] in
                guard focusStatus() == .focused else { return nil as LiveDictationTextTarget.Snapshot? }
                return snapshot()
            }
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == application.processIdentifier else { return nil }
            return observed
        }, focusStatus: { [self] in
            guard !application.isTerminated else { return .departed("focus_application_terminated") }
            guard let frontmost = NSWorkspace.shared.frontmostApplication else {
                return .unavailable("frontmost_application_unavailable")
            }
            guard frontmost.processIdentifier == application.processIdentifier else { return .departed("focus_application_changed") }
            let status = await worker.run { self.focusStatus() }
            // Recheck cheap process identity after the potentially slow IPC.
            guard let afterRead = NSWorkspace.shared.frontmostApplication else {
                return .unavailable("frontmost_application_unavailable")
            }
            guard afterRead.processIdentifier == application.processIdentifier else { return .departed("focus_application_changed") }
            return status ?? .unavailable("focus_read_timeout")
        }, select: { [self] selection, expected in
            await worker.run { [self] mayProceed in
                guard isValid, focusStatus() == .focused, snapshot() == expected,
                      isValid, NSWorkspace.shared.frontmostApplication?.processIdentifier == application.processIdentifier,
                      mayProceed() else { return false }
                var range = CFRange(location: selection.location, length: selection.length)
                guard let value = AXValueCreate(.cfRange, &range) else { return false }
                return AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, value) == .success
            } ?? false
        }, replaceSelection: { [self] text, expected in
            await worker.run { [self] mayProceed in
                guard isValid, focusStatus() == .focused, snapshot() == expected,
                      isValid, NSWorkspace.shared.frontmostApplication?.processIdentifier == application.processIdentifier,
                      mayProceed() else { return false }
                return AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFString) == .success
            } ?? false
        }, placeholderEvidence: { [self] in
            await worker.run { self.placeholderEvidence() } ?? .init(structuralStatus: "read_timeout")
        })
        access.asyncOperations?.currentProcessStatus = { [self] in
            guard isValid, !application.isTerminated else { return .departed("focus_application_terminated") }
            guard let frontmost = NSWorkspace.shared.frontmostApplication else {
                return .unavailable("frontmost_application_unavailable")
            }
            return frontmost.processIdentifier == application.processIdentifier
                ? .focused : .departed("focus_application_changed")
        }
        if let canvasMode {
            access.appendOnlyOperations = .init(
                surfaceMode: canvasMode,
                append: { [self] delta, allowNewlines, validate, diagnostic in
                    await performCanvasAppend(
                        delta: delta,
                        surfaceMode: canvasMode,
                        allowNewlines: allowNewlines,
                        validate: validate,
                        onDiagnostic: diagnostic
                    )
                }
            )
        }
        return access
    }

    @MainActor
    private func performCanvasAppend(
        delta: String,
        surfaceMode: LiveDictationTextTarget.CanvasSurfaceMode,
        allowNewlines: Bool,
        validate: @escaping () async -> Bool,
        onDiagnostic: @escaping (String) -> Void
    ) async -> Bool {
        let pid = application.processIdentifier
        let runs = LiveDictationKeyboardInput.partitionCanvasRuns(text: delta)
        guard !runs.isEmpty else { return true }
        for run in runs {
            switch run {
            case .physical(let steps):
                var offset = 0
                while offset < steps.count {
                    let end = min(offset + LiveDictationKeyboardInput.maximumBurstGraphemes, steps.count)
                    let burst = Array(steps[offset..<end])
                    guard await validate() else { return false }
                    var failureReason: String?
                    let posted = LiveDictationKeyboardInput.postBurstToHID(
                        burst,
                        to: pid,
                        validateTarget: { isValid && !application.isTerminated },
                        onFailure: { failureReason = $0.rawValue }
                    )
                    guard posted else {
                        onDiagnostic("canvas_keyboard_failed:\(failureReason ?? "unknown")")
                        return false
                    }
                    hasEnteredCellEditMode = true
                    offset = end
                }
            case .paste(let text):
                if surfaceMode == .spreadsheetCell, !hasEnteredCellEditMode,
                   !text.contains("\n"), !text.contains("\r") {
                    guard await validate() else { return false }
                    var failureReason: String?
                    let posted = LiveDictationKeyboardInput.postUnicodeToHID(
                        text,
                        to: pid,
                        validateTarget: { isValid && !application.isTerminated },
                        onFailure: { failureReason = $0.rawValue }
                    )
                    guard posted else {
                        onDiagnostic("canvas_unicode_failed:\(failureReason ?? "unknown")")
                        return false
                    }
                    hasEnteredCellEditMode = true
                } else {
                    let pasted = await LiveDictationFinalPaste.performCanvasPaste(
                        text: text,
                        to: pid,
                        allowNewlines: allowNewlines,
                        validateTarget: validate,
                        canDispatchCommand: { [self] in
                            self.isValid
                                && !self.application.isTerminated
                                && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
                        },
                        onDiagnostic: onDiagnostic
                    )
                    guard pasted else { return false }
                    hasEnteredCellEditMode = true
                }
            }
        }
        return true
    }

    private func generatedPlaceholderEvidence() -> LiveDictationTextTarget.PlaceholderEvidence {
        guard transport == .targetedPaste,
              domClasses.contains("ProseMirror") || application.bundleIdentifier == LiveDictationTextTarget.codexDesktopBundleID else {
            return .init()
        }
        // This reader runs only at eligible capture and first-paste validation.
        // A provider timeout can overrun the deadline by one IPC (100 ms), never
        // by the whole subtree. No partial or unsupported read proves emptiness.
        let deadline = ProcessInfo.processInfo.systemUptime + 0.25
        var failure: String?
        var visited: [AXUIElement] = []
        func attribute(_ node: AXUIElement, _ name: String) -> CFTypeRef? {
            guard failure == nil else { return nil }
            guard ProcessInfo.processInfo.systemUptime < deadline else { failure = "time_limit"; return nil }
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(node, name as CFString, &value) == .success, let value else {
                failure = name == "AXChildren" ? "children_unavailable" : "attribute_unavailable"
                return nil
            }
            return value
        }
        func read(_ node: AXUIElement, depth: Int) -> LiveDictationTextTarget.PlaceholderNode? {
            guard depth <= LiveDictationTextTarget.placeholderMaximumDepth else { failure = "depth_limit"; return nil }
            guard visited.count < LiveDictationTextTarget.placeholderMaximumNodes else { failure = "node_limit"; return nil }
            guard !visited.contains(where: { CFEqual($0, node) }) else { failure = "tree_cycle"; return nil }
            visited.append(node)
            AXUIElementSetMessagingTimeout(node, 0.1)
            guard let role = attribute(node, "AXRole") as? String,
                  let classes = attribute(node, "AXDOMClassList") as? [String] else { return nil }
            if depth == 0 && !classes.contains("ProseMirror") { failure = "missing_root_class"; return nil }
            if depth == 1 && !classes.contains("placeholder") { failure = "no_placeholder"; return nil }
            guard let rawChildren = attribute(node, "AXChildren") as? [AnyObject] else {
                if failure == nil { failure = "children_unavailable" }; return nil
            }
            if depth == 0 && rawChildren.count != 1 { failure = "unexpected_shape"; return nil }
            guard rawChildren.count <= LiveDictationTextTarget.placeholderMaximumNodes - visited.count else {
                failure = "node_limit"; return nil
            }
            var children: [AXUIElement] = []
            for rawChild in rawChildren {
                guard ProcessInfo.processInfo.systemUptime < deadline else { failure = "time_limit"; return nil }
                guard CFGetTypeID(rawChild) == AXUIElementGetTypeID() else { failure = "invalid_child"; return nil }
                children.append(rawChild as! AXUIElement)
            }
            var text: String?
            if ["AXStaticText", "AXLineBreak"].contains(role) {
                guard let value = attribute(node, "AXValue") as? String else { return nil }
                text = value
            }
            var descendants: [LiveDictationTextTarget.PlaceholderNode] = []
            for child in children {
                guard let descendant = read(child, depth: depth + 1) else { return nil }
                descendants.append(descendant)
            }
            return .init(role: role, classes: classes, text: text, children: descendants)
        }
        guard let raw = attribute(element, "AXValue") as? String, let root = read(element, depth: 0),
              ProcessInfo.processInfo.systemUptime < deadline else {
            return .init(structuralStatus: failure ?? "incomplete_tree")
        }
        return LiveDictationTextTarget.generatedPlaceholderEvidence(rawValue: raw, root: root)
    }

    private func focusStatus() -> LiveDictationTextTarget.FocusStatus {
        if transport == .appendOnlyCanvas {
            return canvasFocusStatus()
        }
        if application.isTerminated { return .departed("focus_application_terminated") }
        guard let frontmost = NSWorkspace.shared.frontmostApplication else {
            return .unavailable("frontmost_application_unavailable")
        }
        guard frontmost.processIdentifier == application.processIdentifier else {
            return .departed("focus_application_changed")
        }
        var focused: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &focused)
        guard result == .success else { return Self.readFailure(result, attribute: "focused_element") }
        guard let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else {
            return .unavailable("focused_element_unavailable")
        }
        guard CFEqual(focused, element) else { return .departed("focus_field_changed") }
        // Capability reads are distinct from a confirmed field change. A failed
        // AX request is not evidence that the user moved focus.
        for attribute in [kAXRoleAttribute, kAXSubroleAttribute] {
            var value: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
            if attribute == kAXSubroleAttribute, status == .noValue || status == .attributeUnsupported { continue }
            guard status == .success else { return Self.readFailure(status, attribute: "capability") }
            guard let string = value as? String else { return .unavailable("capability_value_unavailable") }
            let supported = attribute == kAXRoleAttribute
                ? [kAXTextFieldRole, kAXTextAreaRole].contains(string)
                : string.isEmpty || string == kAXSearchFieldSubrole
            guard supported else { return .departed("focus_target_unsupported") }
        }
        var attributes = [kAXSelectedTextRangeAttribute]
        if transport == .axSelectedText { attributes.append(kAXSelectedTextAttribute) }
        for attribute in attributes {
            var writable = DarwinBoolean(false)
            let status = AXUIElementIsAttributeSettable(element, attribute as CFString, &writable)
            guard status == .success else { return Self.readFailure(status, attribute: "writability") }
            guard writable.boolValue else { return .departed("focus_target_read_only") }
        }
        return .focused
    }

    private func canvasFocusStatus() -> LiveDictationTextTarget.FocusStatus {
        if application.isTerminated { return .departed("focus_application_terminated") }
        guard let frontmost = NSWorkspace.shared.frontmostApplication else {
            return .unavailable("frontmost_application_unavailable")
        }
        guard frontmost.processIdentifier == application.processIdentifier else {
            return .departed("focus_application_changed")
        }
        let currentWindow = Self.focusedWindow(for: appElement)
        if let capturedWindow {
            guard let currentWindow else {
                return .unavailable("canvas_window_unavailable")
            }
            guard CFEqual(currentWindow, capturedWindow) else {
                return .departed("canvas_window_changed")
            }
        }
        var focused: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &focused)
        if result == .success, let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() {
            let focusedElement = focused as! AXUIElement
            AXUIElementSetMessagingTimeout(focusedElement, 0.1)
            let role = Self.string(focusedElement, kAXRoleAttribute)
            let subrole = Self.optionalSubrole(focusedElement)
            guard LiveDictationTextTarget.isEligibleCanvasRole(role, subrole: subrole) else {
                return .departed("focus_left_canvas")
            }
            if requiresWebArea {
                var rawClasses: CFTypeRef?
                let hasDOMClassList = AXUIElementCopyAttributeValue(focusedElement, "AXDOMClassList" as CFString, &rawClasses) == .success
                let context = Self.webAreaContext(
                    for: focusedElement,
                    appElement: appElement,
                    hasDOMClassList: hasDOMClassList,
                    fallbackWindow: currentWindow
                )
                guard context.isInWebArea else {
                    return .departed("focus_left_canvas")
                }
                if let capturedPageID {
                    guard let currentPageID = LiveDictationTextTarget.normalizedCanvasPageIdentifier(forURL: context.webURL) else {
                        return .unavailable("canvas_url_unavailable")
                    }
                    guard currentPageID == capturedPageID else {
                        return .departed("canvas_url_changed")
                    }
                }
                return .focused
            }
            let (enteredCellEdit, pinnedEditor) = validityLock.withLock {
                (hasEnteredCellEditModeStorage, pinnedNativeCellEditor)
            }
            switch LiveDictationTextTarget.validateNativeCanvasFocus(
                matchesCapturedElement: CFEqual(focusedElement, element),
                matchesPinnedCellEditor: pinnedEditor.map { CFEqual(focusedElement, $0) } ?? false,
                hasPinnedCellEditor: pinnedEditor != nil,
                surfaceMode: canvasMode,
                hasEnteredCellEditMode: enteredCellEdit,
                role: role,
                subrole: subrole
            ) {
            case .focused:
                return .focused
            case .pinCellEditor:
                validityLock.withLock {
                    if pinnedNativeCellEditor == nil {
                        pinnedNativeCellEditor = focusedElement
                    }
                }
                return .focused
            case .departed(let reason):
                return .departed(reason)
            }
        }
        if result == .noValue {
            guard requiresWebArea else {
                return .unavailable("focused_element_unavailable")
            }
            guard let capturedWindow, let currentWindow, CFEqual(currentWindow, capturedWindow) else {
                return .unavailable("focused_element_unavailable")
            }
            if let capturedPageID {
                guard let documentURL = Self.httpURLString(currentWindow, attribute: kAXDocumentAttribute as String),
                      let currentPageID = LiveDictationTextTarget.normalizedCanvasPageIdentifier(forURL: documentURL) else {
                    return .unavailable("canvas_url_unavailable")
                }
                guard currentPageID == capturedPageID else {
                    return .departed("canvas_url_changed")
                }
            }
            return .focused
        }
        return Self.readFailure(result, attribute: "focused_element")
    }

    private static func readFailure(_ error: AXError, attribute: String) -> LiveDictationTextTarget.FocusStatus {
        if error == .invalidUIElement { return .departed("focus_target_invalid") }
        if error == .apiDisabled { return .departed("accessibility_permission_lost") }
        return .unavailable("\(attribute)_error_\(error.rawValue)")
    }

    @MainActor
    func observeChanges(
        isDictationHotkeyEvent: @escaping @MainActor (NSEvent) -> Bool = { _ in false },
        onFocusChange: @escaping () -> Void,
        onTextChange: @escaping () -> Void,
        onKnownFocusDeparture: @escaping (String) -> Void
    ) async -> Bool {
        self.onFocusChange = onFocusChange
        self.onTextChange = onTextChange
        self.onKnownFocusDeparture = onKnownFocusDeparture
        var newObserver: AXObserver?
        let result = AXObserverCreate(application.processIdentifier, { _, _, notification, context in
            guard let context else { return }
            // The observer source is installed only on the main run loop.
            MainActor.assumeIsolated {
                let target = Unmanaged<AccessibilityTarget>.fromOpaque(context).takeUnretainedValue()
                if notification as String == kAXFocusedUIElementChangedNotification
                    || notification as String == kAXFocusedWindowChangedNotification
                    || notification as String == kAXMainWindowChangedNotification {
                    target.onFocusChange?()
                } else {
                    target.onTextChange?()
                }
            }
        }, &newObserver)
        guard result == .success, let newObserver else { return false }
        observer = newObserver
        let context = Unmanaged.passUnretained(self).toOpaque()
        let registration = ObserverRegistration(observer: newObserver, owner: self, context: context)
        let installed = await worker.run { registration.install() } ?? false
        guard installed, isValid, !Task.isCancelled else { stopObserving(); return false }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(newObserver), .commonModes)
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                guard let self,
                      let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.processIdentifier != self.application.processIdentifier else { return }
                self.onKnownFocusDeparture?("focus_changed")
            }
        }
        if transport == .appendOnlyCanvas {
            canvasInputMonitor = NSEvent.addGlobalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown]
            ) { [weak self] event in
                MainActor.assumeIsolated {
                    guard let self, self.isValid else { return }
                    switch event.type {
                    case .leftMouseDown, .rightMouseDown, .otherMouseDown:
                        self.onKnownFocusDeparture?("user_pointer_input")
                    case .keyDown:
                        if MuesliSyntheticKeyboardEvent.isMarked(event) { return }
                        if isDictationHotkeyEvent(event) { return }
                        self.onKnownFocusDeparture?("user_keyboard_input")
                    default:
                        break
                    }
                }
            }
        }
        return true
    }

    @MainActor
    func stopObserving() {
        validityLock.withLock {
            invalidated = true
            pinnedNativeCellEditor = nil
        }
        if let canvasInputMonitor {
            NSEvent.removeMonitor(canvasInputMonitor)
            self.canvasInputMonitor = nil
        }
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
            let registration = ObserverRegistration(observer: observer, owner: self, context: nil)
            worker.enqueue { registration.remove() }
        }
        observer = nil
        if let activationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(activationObserver)
        }
        activationObserver = nil
        onFocusChange = nil
        onTextChange = nil
        onKnownFocusDeparture = nil
    }

    private final class ObserverRegistration: @unchecked Sendable {
        let observer: AXObserver
        let owner: AccessibilityTarget
        let context: UnsafeMutableRawPointer?
        init(observer: AXObserver, owner: AccessibilityTarget, context: UnsafeMutableRawPointer?) {
            self.observer = observer; self.owner = owner; self.context = context
        }
        private var requiredNotifications: [(AXUIElement, String)] {
            if owner.transport == .appendOnlyCanvas {
                return [(owner.appElement, kAXFocusedUIElementChangedNotification)]
            }
            return [
                (owner.appElement, kAXFocusedUIElementChangedNotification),
                (owner.element, kAXValueChangedNotification),
                (owner.element, kAXSelectedTextChangedNotification),
            ]
        }
        private var optionalNotifications: [(AXUIElement, String)] {
            if owner.transport == .appendOnlyCanvas {
                return [
                    (owner.appElement, kAXFocusedWindowChangedNotification),
                    (owner.appElement, kAXMainWindowChangedNotification),
                ]
            }
            return []
        }
        func install() -> Bool {
            for (element, name) in requiredNotifications {
                guard owner.isValid,
                      AXObserverAddNotification(observer, element, name as CFString, context) == .success else { return false }
            }
            for (element, name) in optionalNotifications {
                guard owner.isValid else { return false }
                _ = AXObserverAddNotification(observer, element, name as CFString, context)
            }
            return true
        }
        func remove() {
            for (element, name) in requiredNotifications + optionalNotifications {
                AXObserverRemoveNotification(observer, element, name as CFString)
            }
        }
    }

    private static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    private static func optionalSubrole(_ element: AXUIElement) -> String? {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &value)
        if result == .noValue || result == .attributeUnsupported { return "" }
        guard result == .success else { return nil }
        return value as? String
    }

    private static func settable(_ element: AXUIElement, _ attribute: String) -> Bool {
        var value = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, attribute as CFString, &value) == .success && value.boolValue
    }
}

/// Serial AX IPC executor. A provider can ignore messaging timeouts, so callers
/// also have a wall-clock deadline. Late completions never resume a lease twice.
final class LiveDictationAXWorker: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.muesli.live-dictation.ax", qos: .userInitiated)
    private let now: @Sendable () -> TimeInterval
    private let scheduleDeadline: @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void

    init(now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         scheduleDeadline: @escaping @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void = { delay, operation in
             DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay, execute: operation)
         }) {
        self.now = now
        self.scheduleDeadline = scheduleDeadline
    }

    func run<Value: Sendable>(timeout: TimeInterval = 0.75,
                             _ operation: @escaping @Sendable () -> Value?) async -> Value? {
        await run(timeout: timeout) { _ in operation() }
    }

    func run<Value: Sendable>(timeout: TimeInterval = 0.75,
        _ operation: @escaping @Sendable (_ mayProceed: @Sendable () -> Bool) -> Value?) async -> Value? {
        guard !Task.isCancelled else { return nil }
        let completion = Completion<Value>(deadline: now() + timeout, now: now)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                completion.install(continuation)
                scheduleDeadline(timeout) { completion.finish(nil) }
                queue.async {
                    guard completion.isPending else { return }
                    completion.finish(operation { completion.isPending })
                }
            }
        } onCancel: {
            // Cancellation revokes permission immediately, even if an IPC is
            // blocked and the caller has not yet resumed on MainActor.
            completion.finish(nil)
        }
    }

    func enqueue(_ operation: @escaping @Sendable () -> Void) { queue.async(execute: operation) }

    private final class Completion<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Value?, Never>?
        private var completed = false
        private let deadline: TimeInterval
        private let now: @Sendable () -> TimeInterval
        init(deadline: TimeInterval, now: @escaping @Sendable () -> TimeInterval) { self.deadline = deadline; self.now = now }
        func install(_ continuation: CheckedContinuation<Value?, Never>) {
            let alreadyCompleted = lock.withLock {
                guard !completed else { return true }
                self.continuation = continuation
                return false
            }
            if alreadyCompleted { continuation.resume(returning: nil) }
        }
        var isPending: Bool { lock.withLock { !completed && now() < deadline } }
        func finish(_ value: Value?) {
            let (pending, result): (CheckedContinuation<Value?, Never>?, Value?) = lock.withLock {
                guard !completed else { return (nil, nil) }
                completed = true
                let pending = continuation
                continuation = nil
                return (pending, now() < deadline ? value : nil)
            }
            pending?.resume(returning: result)
        }
    }
}
