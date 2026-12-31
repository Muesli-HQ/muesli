import AppKit

/// A guarded plain-text replacement used by bounded live updates and final
/// cleanup, after the target has selected and acknowledged its owned range.
/// Clipboard ownership never substitutes for target readback.
enum LiveDictationFinalPaste {
    struct Flavor: Sendable, Equatable {
        let type: String
        let data: Data
    }
    struct Snapshot: Sendable, Equatable {
        let generation: Int
        let items: [[Flavor]]
    }
    struct Ownership: Equatable, Sendable {
        let generation: Int
        let marker: Data?
    }
    struct StageResult {
        let succeeded: Bool
        let ownership: Ownership?
    }
    struct EventPair {
        let down: CGEvent
        let up: CGEvent
    }

    @MainActor
    struct Access {
        var snapshot: () async -> Snapshot?
        var generation: () -> Int
        var stage: (String, Int) -> StageResult
        var owns: (Ownership) -> Bool
        var ownsOffMain: @Sendable (Ownership) -> Bool = { _ in true }
        var restore: (Snapshot, Ownership) -> Bool
        var createEvents: () -> EventPair?
        var processIsCurrent: (pid_t) -> Bool
        var post: (CGEvent, pid_t) -> Void
        var eventsAreCurrent: (EventPair) -> Bool = { _ in true }
        var snapshotTimeout: Duration = .seconds(1)
    }

    static func isSupportedPasteText(_ text: String, allowNewlines: Bool) -> Bool {
        guard !text.isEmpty else { return false }
        if !allowNewlines {
            return LiveDictationKeyboardInput.isSupported(text)
        }
        return text.unicodeScalars.allSatisfy { scalar in
            scalar == "\n" || LiveDictationKeyboardInput.isSupported(String(scalar))
        }
    }

    @MainActor
    static func perform(text: String, to pid: pid_t,
                        allowNewlines: Bool = false,
                        validateTarget: @escaping () async -> Bool,
                        acknowledge: @escaping () async -> Bool,
                        onDiagnostic: @escaping (String) -> Void) async -> Bool {
        await perform(text: text, to: pid, allowNewlines: allowNewlines, validateTarget: validateTarget,
                      acknowledge: acknowledge, onDiagnostic: onDiagnostic, access: nativeAccess())
    }

    @MainActor
    static func perform(text: String, to pid: pid_t,
                        allowNewlines: Bool = false,
                        validateTarget: @escaping () async -> Bool,
                        acknowledge: @escaping () async -> Bool,
                        onDiagnostic: @escaping (String) -> Void,
                        access: Access) async -> Bool {
        guard !Task.isCancelled, isSupportedPasteText(text, allowNewlines: allowNewlines),
              pid > 0, pid != ProcessInfo.processInfo.processIdentifier else {
            onDiagnostic("final_paste_invalid_request")
            return false
        }
        guard let events = access.createEvents() else {
            onDiagnostic("final_paste_event_creation_failed")
            return false
        }
        // Before staging or posting any event, an external clipboard refresh
        // can safely be re-snapshotted once. The fresh contents become the
        // restoration snapshot; target, cancellation, layout and PID are all
        // revalidated. Never retry a staged or possibly dispatched paste.
        var preparation: Snapshot?
        for attempt in 0..<2 {
            guard let saved = await boundedSnapshot(timeout: access.snapshotTimeout, operation: access.snapshot) else {
                onDiagnostic("final_paste_snapshot_incomplete")
                return false
            }
            guard validatePreflight(events: events, pid: pid, targetValid: await validateTarget(),
                                          access: access, stage: "preflight", onDiagnostic: onDiagnostic) else { return false }
            if access.generation() != saved.generation {
                if attempt == 0 {
                    onDiagnostic("final_paste_preflight_retry:clipboard_generation")
                    continue
                }
                onDiagnostic("final_paste_preflight_changed:clipboard_generation")
                return false
            }
            preparation = saved
            break
        }
        guard let saved = preparation else { return false }
        let stage = access.stage(text, saved.generation)
        var dispatched = false
        var acknowledged = false
        defer {
            if let owner = stage.ownership, access.owns(owner) {
                if !dispatched || acknowledged {
                    if !access.restore(saved, owner) { onDiagnostic("final_paste_restore_failed") }
                } else {
                    // A delayed renderer must not read the previous clipboard
                    // as the still-pending paste's payload. No fallback is sent.
                    onDiagnostic("final_paste_unacknowledged_clipboard_retained")
                }
            }
        }
        guard stage.succeeded, let owner = stage.ownership else {
            onDiagnostic("final_paste_stage_failed")
            return false
        }
        guard validatePreflight(events: events, pid: pid, targetValid: await validateTarget(),
                                      access: access, stage: "dispatch_preflight", onDiagnostic: onDiagnostic) else { return false }
        guard access.owns(owner) else {
            onDiagnostic("final_paste_dispatch_preflight_changed:clipboard_ownership")
            return false
        }
        // No suspension or early return may split the pair. Both always target
        // the captured process, even if focus changes while the event is handled.
        dispatched = true
        access.post(events.down, pid)
        access.post(events.up, pid)
        acknowledged = await acknowledge()
        guard acknowledged, !Task.isCancelled else {
            onDiagnostic("final_paste_not_acknowledged")
            return false
        }
        return true
    }

    /// Guarded plain-text paste for append-only canvas editors that do not
    /// expose readable AX text for readback acknowledgment. Uses off-main clipboard
    /// snapshotting, transient/concealed staging, ownership checks, off-main
    /// Edit -> Paste AX command dispatch (with fallback revalidation and no
    /// double-paste on ambiguous AXPress timeouts), and delayed restoration once
    /// the target has had time to consume the paste.
    @MainActor
    static func performCanvasPaste(
        text: String,
        to pid: pid_t,
        allowNewlines: Bool = false,
        validateTarget: @escaping () async -> Bool,
        canDispatchCommand: @escaping @Sendable () -> Bool = { true },
        pasteDelay: Duration = .milliseconds(200),
        onDiagnostic: @escaping (String) -> Void,
        access: Access? = nil,
        dispatchTargetCommand: (@Sendable (pid_t, @escaping @Sendable () -> Bool) async -> PasteController.TargetPasteCommandResult)? = nil,
        sleep: @escaping (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) async -> Bool {
        let access = access ?? nativeCanvasAccess()
        guard !Task.isCancelled, isSupportedPasteText(text, allowNewlines: allowNewlines),
              pid > 0, pid != ProcessInfo.processInfo.processIdentifier else {
            onDiagnostic("canvas_paste_invalid_request")
            return false
        }
        guard let events = access.createEvents() else {
            onDiagnostic("canvas_paste_event_creation_failed")
            return false
        }
        var preparation: Snapshot?
        for attempt in 0..<2 {
            guard let saved = await boundedSnapshot(timeout: access.snapshotTimeout, operation: access.snapshot) else {
                onDiagnostic("canvas_paste_snapshot_incomplete")
                return false
            }
            guard validatePreflight(events: events, pid: pid, targetValid: await validateTarget(),
                                    access: access, stage: "canvas_preflight", onDiagnostic: onDiagnostic) else { return false }
            if access.generation() != saved.generation {
                if attempt == 0 {
                    onDiagnostic("canvas_paste_preflight_retry:clipboard_generation")
                    continue
                }
                onDiagnostic("canvas_paste_preflight_changed:clipboard_generation")
                return false
            }
            preparation = saved
            break
        }
        guard let saved = preparation else { return false }
        let stage = access.stage(text, saved.generation)
        var dispatched = false
        var restoreAllowed = true
        defer {
            if let owner = stage.ownership, access.owns(owner) {
                if !dispatched || restoreAllowed {
                    if !access.restore(saved, owner) { onDiagnostic("canvas_paste_restore_failed") }
                } else {
                    // A delayed target may still be reading the staged pasteboard;
                    // never restore the user's previous clipboard underneath it.
                    onDiagnostic("canvas_paste_unacknowledged_clipboard_retained")
                }
            }
        }
        guard stage.succeeded, let owner = stage.ownership else {
            onDiagnostic("canvas_paste_stage_failed")
            return false
        }
        guard validatePreflight(events: events, pid: pid, targetValid: await validateTarget(),
                                access: access, stage: "canvas_dispatch_preflight", onDiagnostic: onDiagnostic) else { return false }
        guard access.owns(owner) else {
            onDiagnostic("canvas_paste_dispatch_preflight_changed:clipboard_ownership")
            return false
        }
        let ownsOffMain = access.ownsOffMain
        let guardedCanDispatch: @Sendable () -> Bool = {
            canDispatchCommand() && ownsOffMain(owner)
        }
        let commandResult: PasteController.TargetPasteCommandResult
        if let dispatchTargetCommand {
            commandResult = await dispatchTargetCommand(pid, guardedCanDispatch)
        } else {
            commandResult = await boundedTargetCommand(timeout: .milliseconds(500), canDispatch: guardedCanDispatch) { tryBeginPress in
                await Task.detached(priority: .userInitiated) {
                    PasteController.performTargetPasteCommandResult(in: pid, canDispatch: tryBeginPress)
                }.value
            }
        }
        switch commandResult {
        case .performed:
            dispatched = true
            restoreAllowed = false
            onDiagnostic("canvas_paste_command_dispatched")
            await sleep(pasteDelay)
            guard !Task.isCancelled else { return false }
            restoreAllowed = true
            return true
        case .revoked:
            onDiagnostic("canvas_paste_command_revoked")
            return false
        case .uncertain:
            dispatched = true
            restoreAllowed = false
            onDiagnostic("canvas_paste_command_uncertain")
            return false
        case .unavailable, .rejected:
            guard validatePreflight(events: events, pid: pid, targetValid: await validateTarget(),
                                    access: access, stage: "canvas_fallback_preflight", onDiagnostic: onDiagnostic) else { return false }
            guard access.owns(owner) else {
                onDiagnostic("final_paste_canvas_fallback_preflight_changed:clipboard_ownership")
                return false
            }
            // No suspension or early return may split the pair.
            dispatched = true
            restoreAllowed = false
            access.post(events.down, pid)
            access.post(events.up, pid)
            onDiagnostic("canvas_paste_shortcut_dispatched")
            await sleep(pasteDelay)
            guard !Task.isCancelled else { return false }
            restoreAllowed = true
            return true
        }
    }

    /// Keep the final synchronous guards after the asynchronous target check.
    /// Log only the failed invariant, never clipboard or editor contents.
    @MainActor
    private static func validatePreflight(events: EventPair, pid: pid_t,
                                          targetValid: Bool, access: Access,
                                          stage: String, onDiagnostic: (String) -> Void) -> Bool {
        let reason: String?
        if !targetValid { reason = "target" }
        else if Task.isCancelled { reason = "cancelled" }
        else if !access.eventsAreCurrent(events) { reason = "keyboard_layout" }
        else if !access.processIsCurrent(pid) { reason = "foreground_process" }
        else { reason = nil }
        if let reason {
            onDiagnostic("final_paste_\(stage)_changed:\(reason)")
            return false
        }
        return true
    }

    /// All advertised representations must materialize within one unchanged
    /// generation. Native callers run this synchronous provider work off-main.
    static func materialize(generation: () -> Int, items: () -> [[String]]?,
                            data: (Int, String) -> Data?) -> Snapshot? {
        let before = generation()
        guard let types = items() else { return nil }
        var saved: [[Flavor]] = []
        for (index, itemTypes) in types.enumerated() {
            guard !itemTypes.isEmpty else { return nil }
            var flavors: [Flavor] = []
            for type in itemTypes {
                guard let bytes = data(index, type) else { return nil }
                flavors.append(.init(type: type, data: bytes))
            }
            saved.append(flavors)
        }
        guard generation() == before else { return nil }
        return Snapshot(generation: before, items: saved)
    }

    private static let ownershipType = NSPasteboard.PasteboardType("com.muesli.live-final-paste-owner")

    /// A blocked external pasteboard provider must not keep finalization waiting.
    /// Unstructured tasks deliberately outlive the deadline; late read-only results
    /// are ignored, and no task-group scope waits for a blocked provider to return.
    @MainActor
    private static func boundedSnapshot(timeout: Duration,
                                        operation: @escaping () async -> Snapshot?) async -> Snapshot? {
        let gate = SnapshotGate()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                gate.install(continuation)
                guard !Task.isCancelled else { gate.resolve(nil); return }
                Task { @MainActor in gate.resolve(await operation()) }
                Task.detached {
                    try? await Task.sleep(for: timeout)
                    gate.resolve(nil)
                }
            }
        } onCancel: {
            gate.resolve(nil)
        }
    }

    private final class SnapshotGate: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Snapshot?, Never>?
        private var completed = false
        private var result: Snapshot?
        func install(_ continuation: CheckedContinuation<Snapshot?, Never>) {
            lock.lock()
            if completed {
                let result = result
                lock.unlock()
                continuation.resume(returning: result)
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }
        func resolve(_ result: Snapshot?) {
            lock.lock()
            guard !completed else { lock.unlock(); return }
            completed = true
            self.result = result
            let continuation = continuation
            self.continuation = nil
            lock.unlock()
            continuation?.resume(returning: result)
        }
    }

    /// Runs target Paste menu AX lookup/press off the main actor with a wall
    /// deadline and an atomic revocation gate. Timeout or cancellation before
    /// `tryBeginPress` revokes the worker so AXPress never runs (`.revoked`);
    /// timeout or cancellation after `tryBeginPress` returns `.uncertain` so the
    /// caller retains staged clipboard contents instead of restoring underneath
    /// an in-flight paste.
    static func boundedTargetCommand(
        timeout: Duration = .milliseconds(500),
        canDispatch: @escaping @Sendable () -> Bool = { true },
        operation: @escaping @Sendable (@escaping @Sendable () -> Bool) async -> PasteController.TargetPasteCommandResult
    ) async -> PasteController.TargetPasteCommandResult {
        let gate = CommandGate()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                gate.install(continuation)
                guard !Task.isCancelled else { gate.revokeAndResolve(); return }
                let tryBeginPress: @Sendable () -> Bool = {
                    gate.tryBeginPress(targetPermits: canDispatch)
                }
                Task.detached(priority: .userInitiated) {
                    gate.resolve(await operation(tryBeginPress))
                }
                Task.detached {
                    try? await Task.sleep(for: timeout)
                    gate.revokeAndResolve()
                }
            }
        } onCancel: {
            gate.revokeAndResolve()
        }
    }

    private final class CommandGate: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<PasteController.TargetPasteCommandResult, Never>?
        private var completed = false
        private var revoked = false
        private var pressEntered = false
        private var result: PasteController.TargetPasteCommandResult = .uncertain
        func install(_ continuation: CheckedContinuation<PasteController.TargetPasteCommandResult, Never>) {
            lock.lock()
            if completed {
                let result = result
                lock.unlock()
                continuation.resume(returning: result)
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }
        func tryBeginPress(targetPermits: () -> Bool) -> Bool {
            lock.lock()
            if completed || revoked {
                lock.unlock()
                return false
            }
            lock.unlock()
            guard targetPermits() else { return false }
            lock.lock()
            defer { lock.unlock() }
            guard !completed, !revoked else { return false }
            pressEntered = true
            return true
        }
        func revokeAndResolve() {
            lock.lock()
            revoked = true
            guard !completed else { lock.unlock(); return }
            completed = true
            let resolved: PasteController.TargetPasteCommandResult = pressEntered ? .uncertain : .revoked
            self.result = resolved
            let continuation = continuation
            self.continuation = nil
            lock.unlock()
            continuation?.resume(returning: resolved)
        }
        func resolve(_ result: PasteController.TargetPasteCommandResult) {
            lock.lock()
            guard !completed else { lock.unlock(); return }
            completed = true
            self.result = result
            let continuation = continuation
            self.continuation = nil
            lock.unlock()
            continuation?.resume(returning: result)
        }
    }

    @MainActor
    static func nativeCanvasAccess(board: NSPasteboard = .general) -> Access {
        var access = nativeAccess(board: board)
        access.post = { event, _ in event.post(tap: .cghidEventTap) }
        return access
    }

    @MainActor
    static func nativeAccess(board: NSPasteboard = .general) -> Access {
        let boardName = board.name
        var access = Access(snapshot: {
            // NSPasteboardItem providers may synchronously perform IPC or fetch
            // promised data. Neither they nor their objects cross to MainActor.
            await Task.detached(priority: .userInitiated) {
                let source = NSPasteboard(name: boardName)
                var sourceItems: [NSPasteboardItem] = []
                return materialize(generation: { source.changeCount }, items: {
                    if let items = source.pasteboardItems {
                        sourceItems = items
                        return items.map { $0.types.map(\.rawValue) }
                    }
                    return (source.types ?? []).isEmpty ? [] : nil
                }, data: { index, type in
                    sourceItems[index].data(forType: .init(type))
                })
            }.value
        }, generation: { board.changeCount }, stage: { text, expected in
            let marker = Data(UUID().uuidString.utf8)
            let item = NSPasteboardItem()
            guard item.setString(text, forType: .string), item.setData(marker, forType: ownershipType),
                  item.setData(Data(), forType: .init("org.nspasteboard.TransientType")),
                  item.setData(Data(), forType: .init("org.nspasteboard.ConcealedType")),
                  board.changeCount == expected else { return .init(succeeded: false, ownership: nil) }
            let cleared = Ownership(generation: board.prepareForNewContents(with: .currentHostOnly), marker: nil)
            guard board.changeCount == cleared.generation else { return .init(succeeded: false, ownership: nil) }
            let written = board.writeObjects([item])
            let staged = Ownership(generation: board.changeCount, marker: marker)
            if owns(staged, board: board) { return .init(succeeded: written, ownership: staged) }
            return .init(succeeded: false, ownership: owns(cleared, board: board) ? cleared : nil)
        }, owns: { owns($0, board: board) }, restore: { saved, owner in
            var items: [NSPasteboardItem] = []
            for flavors in saved.items {
                let item = NSPasteboardItem()
                for flavor in flavors {
                    guard item.setData(flavor.data, forType: .init(flavor.type)) else { return false }
                }
                items.append(item)
            }
            guard owns(owner, board: board) else { return false }
            let clearedGeneration = board.clearContents()
            guard board.changeCount == clearedGeneration else { return false }
            return items.isEmpty || board.writeObjects(items)
        }, createEvents: {
            guard let chord = PasteKeyboardLayout.resolve(.automatic), chord.flags == .maskCommand,
                  ![36, 48, 51, 53, 76, 117].contains(chord.keyCode) else { return nil }
            return makeEvents(keyCode: chord.keyCode)
        }, processIsCurrent: { pid in
            NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
                && NSRunningApplication(processIdentifier: pid).map { !$0.isTerminated } == true
        }, post: { event, pid in event.postToPid(pid) }, eventsAreCurrent: { events in
            guard let chord = PasteKeyboardLayout.resolve(.automatic) else { return false }
            return chord.flags == .maskCommand
                && events.down.getIntegerValueField(.keyboardEventKeycode) == Int64(chord.keyCode)
                && events.up.getIntegerValueField(.keyboardEventKeycode) == Int64(chord.keyCode)
        })
        access.ownsOffMain = { owner in
            let checkBoard = NSPasteboard(name: boardName)
            guard checkBoard.changeCount == owner.generation else { return false }
            guard let marker = owner.marker else { return true }
            return checkBoard.data(forType: ownershipType) == marker
                && checkBoard.changeCount == owner.generation
        }
        return access
    }

    @MainActor
    private static func owns(_ owner: Ownership, board: NSPasteboard) -> Bool {
        guard board.changeCount == owner.generation else { return false }
        guard let marker = owner.marker else { return true }
        return board.data(forType: ownershipType) == marker && board.changeCount == owner.generation
    }

    static func makeEvents(keyCode: CGKeyCode) -> EventPair? {
        guard let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else { return nil }
        for event in [down, up] {
            event.flags = .maskCommand
            event.setIntegerValueField(.keyboardEventAutorepeat, value: 0)
            MuesliSyntheticKeyboardEvent.mark(event)
        }
        return EventPair(down: down, up: up)
    }
}
