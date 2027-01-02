import Foundation
import MuesliCore

struct ComputerUsePlannerRuntimeResult: Equatable {
    enum Status: Equatable {
        case done
        case timedOut
        case needsConfirmation
        case failed
        case cancelled
    }

    let status: Status
    let message: String
    let traceEvents: [ComputerUseTraceEvent]

    init(status: Status, message: String, traceEvents: [ComputerUseTraceEvent] = []) {
        self.status = status
        self.message = message
        self.traceEvents = traceEvents
    }
}

@MainActor
final class ComputerUsePlannerRuntime {
    typealias StatusHandler = @MainActor (String) -> Void
    typealias ObserveHandler = @MainActor (ComputerUseElementRegistry, Bool, ComputerUseObservationTarget?) -> ComputerUseObservation
    typealias PlanHandler = (ComputerUsePlannerRequest) async throws -> ComputerUsePlannerResponse
    typealias ExecuteHandler = @MainActor (ComputerUseToolCall, ComputerUseElementRegistry) async -> ComputerUseExecutionResult

    typealias SettleHandler = @MainActor (ComputerUseToolCall) async -> Void

    var onEvent: (@MainActor (ComputerUseTraceEvent) -> Void)?
    var onObservedApplication: (@MainActor (String, String) -> Void)?

    private let config: AppConfig
    private let maxSteps: Int?
    private let timeoutSeconds: TimeInterval
    private let now: () -> TimeInterval
    private let registry = ComputerUseElementRegistry()
    private let onStatus: StatusHandler
    private let observe: ObserveHandler
    private let plan: PlanHandler
    typealias PrepareEditHandler = @MainActor (ComputerUseToolCall, ComputerUseElementRegistry) async throws -> PreparedComputerUseTextEdit
    private let prepareEdit: PrepareEditHandler
    private let execute: ExecuteHandler
    private let maxPlannerRetries = 1
    private let maxUnchangedObservationLoops = 4
    private let maxConsecutiveToolFailures = 3
    private let settle: SettleHandler

    init(
        config: AppConfig,
        maxSteps: Int? = 100,
        timeoutSeconds: TimeInterval? = nil,
        now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        writingCoordinator: TranscriptionCoordinator? = nil,
        prepareEdit: PrepareEditHandler? = nil,
        onStatus: @escaping StatusHandler = { _ in },
        observe: @escaping ObserveHandler = { registry, includeScreenshot, target in
            ComputerUseObservationCapture.capture(
                registry: registry,
                includeScreenshot: includeScreenshot,
                target: target
            )
        },
        plan: PlanHandler? = nil,
        execute: ExecuteHandler? = nil,
        settle: @escaping SettleHandler = { call in
            try? await Task.sleep(for: ComputerUsePlannerRuntime.settleDelay(for: call))
        }
    ) {
        self.settle = settle
        let writer = writingCoordinator ?? TranscriptionCoordinator()
        self.prepareEdit = prepareEdit ?? { call, registry in
            try await ComputerUseTextEditing.prepare(call, registry: registry, config: config, coordinator: writer)
        }
        self.now = now
        self.config = config
        self.maxSteps = maxSteps
        self.timeoutSeconds = timeoutSeconds ?? TimeInterval(max(config.computerUseTimeoutSeconds, 1))
        self.onStatus = onStatus
        self.observe = observe
        self.plan = plan ?? { request in
            try await ComputerUsePlannerClient.planNextTool(request: request, config: config)
        }
        self.execute = execute ?? { toolCall, registry in
            await ComputerUseToolExecutor.execute(toolCall, registry: registry, pasteShortcut: config.pasteShortcut)
        }
    }

    /// Runs an exact one-step command without a model. nil means the planner should
    /// handle it, including when the direct attempt failed.
    func runQuickCommand(_ command: String) async -> ComputerUsePlannerRuntimeResult? {
        guard config.enableComputerUsePlanner, let call = ComputerUseQuickCommand.parse(command) else { return nil }
        let traceLog = ComputerUseTraceEventLog(onEvent: onEvent)
        traceLog.append(traceEvent(kind: "transcript", title: "Command", body: command, status: nil, step: nil))
        traceLog.append(traceEvent(kind: "tool_call", title: "Executing", body: "\(call.summary) (no model needed)", status: "executing", step: 1))
        onStatus(statusTitle(for: call))
        let result = await execute(call, registry)
        traceLog.append(ComputerUseTraceEvent(
            kind: "tool_result", title: "Tool result", body: result.message,
            compactSummary: ComputerUseTraceFormatter.compactSummary(for: call.tool, status: result.status),
            status: "\(result.status)", step: 1
        ))
        if Task.isCancelled || result.status == .cancelled {
            return cancelledResult(traceEvents: traceLog.events, step: 1)
        }
        guard result.status == .executed else { return nil }
        onStatus("Done")
        traceLog.append(traceEvent(kind: "finish", title: "Final output", body: result.message, status: "done", step: 1))
        return .init(status: .done, message: result.message, traceEvents: traceLog.events)
    }

    /// Time for the target app to react before the next screenshot. Without it the
    /// planner is shown the screen from before its own action.
    nonisolated static func settleDelay(for call: ComputerUseToolCall) -> Duration {
        switch call.tool {
        case .navigateURL, .navigateActiveBrowserTab:
            return .milliseconds(900)
        case .pressKey, .hotkey:
            return ["return", "enter"].contains(call.key?.lowercased() ?? "") ? .milliseconds(700) : .milliseconds(150)
        case .click, .clickElement, .clickPoint, .performSecondaryAction, .activateBrowserTab, .openNewBrowserTab:
            return .milliseconds(300)
        case .scroll, .drag, .setValue, .launchApp:
            return .milliseconds(150)
        default:
            return .zero
        }
    }

    func run(command: String) async -> ComputerUsePlannerRuntimeResult {
        let traceLog = ComputerUseTraceEventLog(onEvent: onEvent)
        traceLog.append(traceEvent(
            kind: "transcript", title: "Command",
            body: command.isEmpty ? "(empty)" : command,
            status: nil, step: nil
        ))

        guard config.enableComputerUsePlanner else {
            let message = "CUA planner is disabled."
            traceLog.append(traceEvent(kind: "failed", title: "Failed", body: message, status: "failed", step: nil))
            return .init(status: .failed, message: message, traceEvents: traceLog.events)
        }

        var deadline = now() + timeoutSeconds
        var priorResults: [ComputerUseToolOutcome] = []
        var unchangedActionCounts: [String: Int] = [:]
        var unchangedObservationCounts: [String: Int] = [:]
        var invalidToolCallRepairCount = 0
        var consecutiveToolFailures = 0
        let maxInvalidToolCallRepairs = 2
        // V1 keeps foreground activation, but state is scoped to a target app.
        // Later Codex-style work should replace this with background key-window tracking,
        // synthetic focus enforcement, and user-frontmost-app preservation.
        var currentTarget: ComputerUseObservationTarget?

        onStatus("Observing screen")
        var observation = observe(registry, true, currentTarget)
        traceLog.append(observationEvent(observation, step: nil))

        var step = 1
        while true {
            if Task.isCancelled {
                return cancelledResult(traceEvents: traceLog.events, step: step)
            }
            if now() >= deadline {
                traceLog.append(traceEvent(kind: "timed_out", title: "Timed out", body: "CUA timed out", status: "timed_out", step: step))
                return .init(status: .timedOut, message: "CUA timed out", traceEvents: traceLog.events)
            }
            if let maxSteps, step > maxSteps {
                traceLog.append(traceEvent(kind: "failed", title: "Failed", body: "CUA reached its step limit", status: "failed", step: maxSteps))
                return .init(status: .failed, message: "CUA reached its step limit", traceEvents: traceLog.events)
            }
            defer { step += 1 }

            let request = ComputerUsePlannerRequest(
                command: command,
                step: step,
                maxSteps: maxSteps,
                latestWindowState: ComputerUseWindowState(observation: observation),
                priorOutcomes: priorResults
            )

            let response: ComputerUsePlannerResponse
            do {
                // Only observation/action time counts. Model thinking and retry waits
                // have their own transport limits and do not consume execution time.
                let thinkingStarted = now()
                defer { deadline += max(0, now() - thinkingStarted) }
                response = try await planWithRetry(request, traceLog: traceLog)
                if response.toolCall.tool == .editText,
                   response.toolCall.elementID != nil, response.toolCall.elementIndex != nil {
                    do {
                        _ = try ComputerUseTextEditing.resolveTarget(response.toolCall,
                            byID: { registry.element(for: $0) }, byIndex: { registry.element(for: $0) })
                    } catch {
                        throw ComputerUsePlannerError.invalidToolCall(name: "edit_text",
                            arguments: formatToolCall(response.toolCall), message: error.localizedDescription)
                    }
                }
            } catch is CancellationError {
                return cancelledResult(traceEvents: traceLog.events, step: step)
            } catch ComputerUsePlannerError.invalidToolCall(let name, let arguments, let message) {
                let repairMessage = "Invalid tool call \(name): \(message). Raw arguments: \(String(arguments.prefix(800))). Choose exactly one valid tool from the current catalog and follow that tool's schema."
                traceLog.append(traceEvent(
                    kind: "planner_repair",
                    title: "Planner schema repair",
                    body: repairMessage,
                    status: "repair",
                    step: step
                ))
                priorResults.append(ComputerUseToolOutcome(
                    step: step,
                    tool: .fail,
                    status: "invalid_schema",
                    message: repairMessage,
                    appName: observation.appName,
                    bundleID: observation.bundleID,
                    windowTitle: observation.windowTitle,
                    snapshotID: observation.screenshot?.screenshotID
                ))
                invalidToolCallRepairCount += 1
                if invalidToolCallRepairCount <= maxInvalidToolCallRepairs {
                    continue
                }
                traceLog.append(traceEvent(kind: "failed", title: "Planner failed", body: repairMessage, status: "failed", step: step))
                return .init(status: .failed, message: repairMessage, traceEvents: traceLog.events)
            } catch {
                traceLog.append(traceEvent(
                    kind: "failed",
                    title: "Planner failed",
                    body: error.localizedDescription,
                    status: "failed",
                    step: step
                ))
                return .init(status: .failed, message: error.localizedDescription, traceEvents: traceLog.events)
            }

            if Task.isCancelled {
                return cancelledResult(traceEvents: traceLog.events, step: step)
            }
            let toolCall = response.toolCall
            invalidToolCallRepairCount = 0
            if let target = target(from: toolCall, fallback: currentTarget) {
                currentTarget = target
            }
            traceLog.append(traceEvent(
                kind: "model_output",
                title: "Model output",
                body: response.rawModelOutput ?? formatToolCall(toolCall),
                status: "planned",
                step: step
            ))
            if let validationFailure = toolCall.validationFailure() {
                traceLog.append(traceEvent(kind: "failed", title: "Schema rejected", body: validationFailure, status: "failed", step: step))
                return .init(status: .failed, message: validationFailure, traceEvents: traceLog.events)
            }
            if toolCall.requiresConfirmation {
                onStatus("Confirm")
                let message = "Confirm: \(toolCall.summary)"
                traceLog.append(traceEvent(kind: "confirm", title: "Confirmation required", body: message, status: "confirm", step: step))
                return .init(status: .needsConfirmation, message: message, traceEvents: traceLog.events)
            }

            switch toolCall.tool {
            case .finish:
                onStatus("Done")
                let message = toolCall.reason?.isEmpty == false ? toolCall.reason! : "Done"
                if finishIndicatesFailure(message) {
                    let blockedMessage = "Planner attempted to finish with an incomplete or blocked result: \(message)"
                    traceLog.append(traceEvent(kind: "failed", title: "Final output blocked", body: blockedMessage, status: "failed", step: step))
                    return .init(status: .failed, message: blockedMessage, traceEvents: traceLog.events)
                }
                traceLog.append(traceEvent(kind: "finish", title: "Final output", body: message, status: "done", step: step))
                return .init(status: .done, message: message, traceEvents: traceLog.events)
            case .fail:
                onStatus("Failed")
                let message = toolCall.reason?.isEmpty == false ? toolCall.reason! : "Failed"
                traceLog.append(traceEvent(kind: "failed", title: "Final output", body: message, status: "failed", step: step))
                return .init(status: .failed, message: message, traceEvents: traceLog.events)
            case .getAppState, .getWindowState:
                onStatus("Observing screen")
                let beforeObservation = observation
                let result = await execute(toolCall, registry)
                if Task.isCancelled || result.status == .cancelled {
                    return cancelledResult(traceEvents: traceLog.events, step: step)
                }
                if result.status == .failed || result.status == .unsupported {
                    let outcomeMessage = recoverableFallbackMessage(for: toolCall, result: result) ?? result.message
                    priorResults.append(outcome(
                        step: step,
                        toolCall: toolCall,
                        result: result,
                        message: outcomeMessage,
                        observation: beforeObservation,
                        delta: nil
                    ))
                    consecutiveToolFailures += 1
                    if consecutiveToolFailures < maxConsecutiveToolFailures {
                        traceLog.append(traceEvent(kind: "fallback", title: "Trying another way", body: outcomeMessage, status: "fallback", step: step))
                        continue
                    }
                    traceLog.append(traceEvent(kind: "failed", title: "Failed", body: result.message, status: "failed", step: step))
                    return .init(status: .failed, message: result.message, traceEvents: traceLog.events)
                }
                onStatus("Observing screen")
                observation = observe(registry, true, currentTarget)
                traceLog.append(observationEvent(observation, step: step))
                let feedback = observationToolFeedback(
                    before: beforeObservation,
                    after: observation,
                    toolCall: toolCall,
                    result: result,
                    counts: &unchangedObservationCounts
                )
                priorResults.append(outcome(
                    step: step,
                    toolCall: toolCall,
                    result: result,
                    message: feedback.message,
                    observation: observation,
                    delta: nil
                ))
                if let blocked = feedback.blocked {
                    traceLog.append(traceEvent(kind: "failed", title: "Repeated action stopped", body: blocked, status: "failed", step: step))
                    return .init(status: .failed, message: blocked, traceEvents: traceLog.events)
                }
                continue
            default:
                unchangedObservationCounts.removeAll()
                onStatus(statusTitle(for: toolCall))
                traceLog.append(traceEvent(
                    kind: "tool_call",
                    title: "Executing",
                    body: executionTraceBody(toolCall: toolCall, observation: observation),
                    status: "executing",
                    step: step
                ))
                let beforeObservation = observation
                let result: ComputerUseExecutionResult
                if toolCall.tool == .editText {
                    do {
                        let prepared: PreparedComputerUseTextEdit
                        do {
                            let thinkingStarted = now()
                            defer { deadline += max(0, now() - thinkingStarted) }
                            onStatus("Writing")
                            prepared = try await prepareEdit(toolCall, registry)
                        }
                        try Task.checkCancellation()
                        guard now() < deadline else {
                            traceLog.append(traceEvent(kind: "timed_out", title: "Timed out", body: "CUA timed out before applying text", status: "timed_out", step: step))
                            return .init(status: .timedOut, message: "CUA timed out before applying text", traceEvents: traceLog.events)
                        }
                        result = prepared.apply()
                    } catch is CancellationError {
                        result = .cancelled()
                    } catch {
                        result = .failed(error.localizedDescription)
                    }
                } else {
                    result = await execute(toolCall, registry)
                }
                traceLog.append(ComputerUseTraceEvent(
                    kind: "tool_result",
                    title: "Tool result",
                    body: result.message,
                    compactSummary: ComputerUseTraceFormatter.compactSummary(for: toolCall.tool, status: result.status),
                    status: "\(result.status)",
                    step: step
                ))

                if Task.isCancelled || result.status == .cancelled {
                    return cancelledResult(traceEvents: traceLog.events, step: step)
                }

                switch result.status {
                case .executed:
                    consecutiveToolFailures = 0
                    if let resultTitle = resultStatusTitle(for: toolCall, result: result) {
                        onStatus(resultTitle)
                    }
                    var delta: ComputerUseStateDelta?
                    if toolCall.isMutating {
                        await settle(toolCall)
                        if Task.isCancelled { return cancelledResult(traceEvents: traceLog.events, step: step) }
                        onStatus("Observing screen")
                        observation = observe(registry, true, currentTarget)
                        traceLog.append(observationEvent(observation, step: step))
                        delta = stateDelta(
                            before: beforeObservation,
                            after: observation,
                            toolCall: toolCall,
                            result: result
                        )
                    }
                    let outcomeMessage = verifiedOutcomeMessage(
                        base: recoverableFallbackMessage(for: toolCall, result: result) ?? result.message,
                        delta: delta
                    )
                    priorResults.append(outcome(
                        step: step,
                        toolCall: toolCall,
                        result: result,
                        message: outcomeMessage,
                        observation: observation,
                        delta: delta
                    ))
                    if let blocked = repeatedUnchangedMessage(
                        toolCall: toolCall,
                        delta: delta,
                        counts: &unchangedActionCounts
                    ) {
                        traceLog.append(traceEvent(kind: "failed", title: "Repeated action stopped", body: blocked, status: "failed", step: step))
                        return .init(status: .failed, message: blocked, traceEvents: traceLog.events)
                    }
                case .needsConfirmation:
                    priorResults.append(outcome(
                        step: step,
                        toolCall: toolCall,
                        result: result,
                        message: result.message,
                        observation: beforeObservation,
                        delta: nil
                    ))
                    traceLog.append(traceEvent(kind: "confirm", title: "Confirmation required", body: result.message, status: "confirm", step: step))
                    return .init(status: .needsConfirmation, message: result.message, traceEvents: traceLog.events)
                case .unsupported, .failed:
                    consecutiveToolFailures += 1
                    // A failed edit_text must not be retried against another target or model.
                    if toolCall.tool != .editText, consecutiveToolFailures < maxConsecutiveToolFailures {
                        let fallbackMessage = recoverableFallbackMessage(for: toolCall, result: result)
                            ?? "\(result.message). Use the refreshed state and choose a different tool or target."
                        priorResults.append(outcome(
                            step: step,
                            toolCall: toolCall,
                            result: result,
                            message: fallbackMessage,
                            observation: beforeObservation,
                            delta: nil
                        ))
                        onStatus("Screen fallback")
                        traceLog.append(traceEvent(
                            kind: "fallback",
                            title: "Screen fallback",
                            body: fallbackMessage,
                            status: "fallback",
                            step: step
                        ))
                        onStatus("Observing screen")
                        observation = observe(registry, true, currentTarget)
                        traceLog.append(observationEvent(observation, step: step))
                        continue
                    }
                    priorResults.append(outcome(
                        step: step,
                        toolCall: toolCall,
                        result: result,
                        message: result.message,
                        observation: beforeObservation,
                        delta: nil
                    ))
                    traceLog.append(traceEvent(kind: "failed", title: "Failed", body: result.message, status: "failed", step: step))
                    return .init(status: .failed, message: result.message, traceEvents: traceLog.events)
                case .cancelled:
                    return cancelledResult(traceEvents: traceLog.events, step: step)
                }
            }
        }
    }

    private func cancelledResult(traceEvents: [ComputerUseTraceEvent], step: Int) -> ComputerUsePlannerRuntimeResult {
        var events = traceEvents
        events.append(traceEvent(kind: "cancelled", title: "Cancelled", body: "CUA cancelled", status: "cancelled", step: step))
        return .init(status: .cancelled, message: "CUA cancelled", traceEvents: events)
    }

    private func outcome(
        step: Int,
        toolCall: ComputerUseToolCall,
        result: ComputerUseExecutionResult,
        message: String,
        observation: ComputerUseObservation,
        delta: ComputerUseStateDelta?
    ) -> ComputerUseToolOutcome {
        ComputerUseToolOutcome(
            step: step,
            tool: toolCall.tool,
            status: "\(result.status)",
            message: message,
            appName: observation.appName,
            bundleID: observation.bundleID,
            windowTitle: observation.windowTitle,
            snapshotID: observation.screenshot?.screenshotID,
            verificationStatus: delta?.status,
            beforeStateID: delta?.beforeStateID,
            afterStateID: delta?.afterStateID,
            stateDelta: delta
        )
    }

    private func observationEvent(_ observation: ComputerUseObservation, step: Int?) -> ComputerUseTraceEvent {
        onObservedApplication?(observation.appName, observation.bundleID)
        let app = observation.appName.isEmpty ? "Unknown app" : observation.appName
        let window = observation.windowTitle.isEmpty ? "No focused window" : observation.windowTitle
        var details = ["state \(observation.stateID)", "\(app) - \(window) - \(observation.elements.count) AX candidates"]
        if let screenshot = observation.screenshot {
            details.append("screenshot \(screenshot.screenshotID) \(screenshot.width)x\(screenshot.height)")
        }
        if let focused = observation.focusedElement {
            let text = focused.normalizedText.isEmpty ? focused.role : "\(focused.role) \(focused.normalizedText)"
            details.append("focused \(String(text.prefix(80)))")
        }
        if let selectedText = observation.selectedText, !selectedText.isEmpty {
            details.append("selected \(selectedText.count) chars")
        }
        if let cursor = observation.cursorPosition {
            details.append("cursor \(Int(cursor.x.rounded())),\(Int(cursor.y.rounded()))")
        }
        return traceEvent(
            kind: "observation",
            title: "Observation",
            body: details.joined(separator: " - "),
            status: "observed",
            step: step
        )
    }

    private func stepLimitSuffix(_ maxSteps: Int?) -> String {
        maxSteps.map { " of \($0)" } ?? ""
    }

    private func stateDelta(
        before: ComputerUseObservation,
        after: ComputerUseObservation,
        toolCall: ComputerUseToolCall,
        result: ComputerUseExecutionResult
    ) -> ComputerUseStateDelta {
        if result.status != .executed {
            return ComputerUseStateDelta(
                status: .blocked,
                summary: result.message,
                beforeStateID: before.stateID,
                afterStateID: after.stateID
            )
        }
        if toolCall.tool != .launchApp,
           !before.bundleID.isEmpty,
           !after.bundleID.isEmpty,
           before.bundleID != after.bundleID {
            return ComputerUseStateDelta(
                status: .targetLost,
                summary: "Target app changed from \(before.appName) (\(before.bundleID)) to \(after.appName) (\(after.bundleID)); re-query state before acting again.",
                beforeStateID: before.stateID,
                afterStateID: after.stateID
            )
        }

        let beforeSignature = observationSignature(before)
        let afterSignature = observationSignature(after)
        let status: ComputerUseVerificationStatus = beforeSignature == afterSignature ? .unchanged : .changed
        let summary: String
        if status == .changed {
            summary = "Observed UI state changed after \(toolCall.summary)."
        } else if toolCall.tool == .typeText || toolCall.tool == .pasteText || toolCall.tool == .setValue {
            summary = "\(toolCall.summary) executed but no focused value, selected text, or visible AX text change was observed; refocus the editable target or use a different insertion primitive."
        } else {
            summary = "\(toolCall.summary) executed but no relevant UI change was observed; choose a different strategy."
        }
        return ComputerUseStateDelta(
            status: status,
            summary: summary,
            beforeStateID: before.stateID,
            afterStateID: after.stateID
        )
    }

    private func verifiedOutcomeMessage(base: String, delta: ComputerUseStateDelta?) -> String {
        guard let delta else { return base }
        return "\(base). Verification: \(delta.summary)"
    }

    private func observationToolFeedback(
        before: ComputerUseObservation,
        after: ComputerUseObservation,
        toolCall: ComputerUseToolCall,
        result: ComputerUseExecutionResult,
        counts: inout [String: Int]
    ) -> (message: String, blocked: String?) {
        let base = recoverableFallbackMessage(for: toolCall, result: result) ?? result.message
        let key = repeatedActionKey(toolCall)
        guard observationSignature(before) == observationSignature(after) else {
            counts.removeValue(forKey: key)
            return (
                "\(base). Captured fresh state; continue from the visible AX/screenshot context.",
                nil
            )
        }

        let count = (counts[key] ?? 0) + 1
        counts[key] = count
        let message = "\(base). State is unchanged after \(toolCall.summary); choose a concrete action now and do not call get_app_state/get_window_state again unless the target app or window changes."
        guard count >= maxUnchangedObservationLoops else {
            return (message, nil)
        }
        return (
            message,
            "CUA stopped repeated \(toolCall.summary) after \(maxUnchangedObservationLoops) unchanged observations with no intervening action. Choose a concrete action instead of observing again."
        )
    }

    private func repeatedUnchangedMessage(
        toolCall: ComputerUseToolCall,
        delta: ComputerUseStateDelta?,
        counts: inout [String: Int]
    ) -> String? {
        guard shouldTrackForRepetition(toolCall.tool), let delta else { return nil }
        let key = repeatedActionKey(toolCall)
        guard delta.status == .unchanged else {
            if delta.status == .changed {
                counts.removeAll()
            } else {
                counts.removeValue(forKey: key)
            }
            return nil
        }
        let count = (counts[key] ?? 0) + 1
        counts[key] = count
        guard count >= 3 else { return nil }
        return "CUA stopped repeated \(toolCall.summary) after three unchanged attempts: no relevant UI change was observed. Choose a different strategy after running get_app_state."
    }

    private func repeatedActionKey(_ toolCall: ComputerUseToolCall) -> String {
        let parts: [String] = [
            toolCall.tool.rawValue,
            toolCall.elementID ?? "",
            toolCall.elementIndex.map(String.init) ?? "",
            toolCall.appName ?? "",
            toolCall.canonicalBundleID,
            toolCall.label ?? "",
            toolCall.actionName ?? "",
            toolCall.key ?? "",
            toolCall.text ?? "",
            toolCall.value ?? "",
            toolCall.url ?? "",
            toolCall.direction?.rawValue ?? "",
            toolCall.screenshotID ?? "",
            toolCall.x.map { String($0) } ?? "",
            toolCall.y.map { String($0) } ?? "",
        ]
        return parts.joined(separator: "|")
    }

    private func finishIndicatesFailure(_ reason: String) -> Bool {
        let lowered = reason.lowercased()
        let failurePatterns = [
            #"^\s*(blocked|failed|unsupported|incomplete|not completed?)\s*[.!]?\s*$"#,
            #"\b(requires|needs)\s+confirmation\b"#,
            #"\b(task|request|command|workflow)\s+(is\s+)?(blocked|incomplete|not completed?|failed|unsupported)\b"#,
            #"\b(cannot|can't|could not|unable to|was not able to)\s+(complete|finish|perform|do|continue|proceed|access|open|click|type|paste|navigate|find)\b"#,
            #"\b(did not|didn't)\s+(complete|finish|perform|send|post|open|click|type|paste|navigate|find)\b"#,
            #"\b(permission|permissions)\s+(required|needed|denied|missing|not granted)\b"#,
            #"\b(not authorized|not allowed|access denied)\b"#,
            #"\bfailed to\s+(complete|finish|perform|open|click|type|paste|navigate|send|post)\b"#,
        ]
        return failurePatterns.contains { pattern in
            lowered.range(of: pattern, options: .regularExpression) != nil
        }
    }

    private func shouldTrackForRepetition(_ tool: ComputerUseToolName) -> Bool {
        switch tool {
        case .editText, .moveCursor, .click, .clickElement, .clickPoint, .performSecondaryAction, .drag, .pressKey, .hotkey, .typeText, .pasteText, .setValue, .scroll, .navigateURL, .navigateActiveBrowserTab, .openNewBrowserTab, .activateBrowserTab:
            return true
        case .listApps, .launchApp, .listWindows, .getAppState, .getWindowState, .listBrowserTabs, .pageGetText, .pageQueryDOM, .finish, .fail:
            return false
        }
    }

    private func target(from toolCall: ComputerUseToolCall, fallback: ComputerUseObservationTarget?) -> ComputerUseObservationTarget? {
        if !toolCall.canonicalBundleID.isEmpty {
            return ComputerUseObservationTarget(appName: toolCall.appName, bundleID: toolCall.canonicalBundleID)
        }
        if let appName = toolCall.appName?.trimmingCharacters(in: .whitespacesAndNewlines), !appName.isEmpty {
            return ComputerUseObservationTarget(appName: appName, bundleID: nil)
        }
        switch toolCall.tool {
        case .editText, .moveCursor, .click, .clickElement, .clickPoint, .performSecondaryAction, .setValue, .typeText, .pasteText, .pressKey, .hotkey, .scroll, .drag:
            return fallback
        default:
            return nil
        }
    }

    private func observationSignature(_ observation: ComputerUseObservation) -> String {
        let screenshot = observation.screenshot.map { screenshot in
            [
                "\(screenshot.width)x\(screenshot.height)",
                rectSignature(screenshot.windowFrame),
            ].joined(separator: "@")
        } ?? ""
        let elementSignature = observation.elements.prefix(16).map { element in
            [
                "\(element.elementIndex)",
                element.role,
                element.normalizedText,
                element.frame.map(rectSignature) ?? "",
            ].joined(separator: ":")
        }.joined(separator: ";")
        return [
            observation.bundleID,
            observation.appName,
            observation.windowTitle,
            "\(observation.elements.count)",
            observation.focusedElement?.normalizedText ?? "",
            observation.selectedText ?? "",
            screenshot,
            elementSignature,
        ].joined(separator: "|")
    }

    private func rectSignature(_ rect: ComputerUseRect) -> String {
        [
            Int(rect.x.rounded()),
            Int(rect.y.rounded()),
            Int(rect.width.rounded()),
            Int(rect.height.rounded()),
        ].map(String.init).joined(separator: ",")
    }

    private func formatToolCall(_ toolCall: ComputerUseToolCall) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(toolCall),
              let text = String(data: data, encoding: .utf8) else {
            return toolCall.summary
        }
        return text
    }

    private func resultStatusTitle(
        for toolCall: ComputerUseToolCall,
        result: ComputerUseExecutionResult
    ) -> String? {
        guard result.status == .executed else { return nil }
        switch toolCall.tool {
        case .launchApp:
            return result.message.hasPrefix("Opened") ? result.message : "Opened app"
        case .click, .clickElement, .clickPoint:
            return result.message.hasPrefix("Clicked") ? result.message : "Clicked"
        case .performSecondaryAction:
            return "Performed action"
        case .moveCursor:
            return "Moving cursor"
        case .typeText:
            return "Typed text"
        case .pasteText:
            return "Pasted text"
        case .openNewBrowserTab:
            return "Opened new tab"
        case .navigateURL, .navigateActiveBrowserTab:
            return "Navigated"
        case .pressKey, .hotkey:
            return "Pressed key"
        case .scroll:
            return "Scrolled"
        case .editText:
            return "Updated text"
        case .setValue:
            return "Set value"
        case .drag:
            return "Dragged"
        case .activateBrowserTab:
            return "Switched tab"
        default:
            return nil
        }
    }

    private func statusTitle(for toolCall: ComputerUseToolCall) -> String {
        switch toolCall.tool {
        case .launchApp:
            let target = toolCall.appName?.trimmingCharacters(in: .whitespacesAndNewlines)
            return "Opening \(target?.isEmpty == false ? target! : "app")"
        case .click, .clickElement, .clickPoint:
            return "Clicking"
        case .performSecondaryAction:
            return "Performing action"
        case .moveCursor:
            return toolCall.label?.isEmpty == false ? "Moving to \(toolCall.label!)" : "Moving cursor"
        case .editText:
            return "Writing"
        case .setValue:
            return "Setting value"
        case .typeText:
            return "Typing"
        case .pasteText:
            return "Pasting"
        case .pressKey, .hotkey:
            return "Pressing key"
        case .scroll:
            return "Scrolling"
        case .drag:
            return "Dragging"
        case .openNewBrowserTab:
            return "Opening new tab"
        case .navigateURL, .navigateActiveBrowserTab:
            return "Navigating"
        case .activateBrowserTab:
            return "Switching tab"
        case .listApps, .listWindows, .listBrowserTabs, .pageGetText, .pageQueryDOM:
            return "Reading"
        case .getAppState, .getWindowState:
            return "Observing"
        case .finish:
            return "Done"
        case .fail:
            return "Failed"
        }
    }

    private func planWithRetry(
        _ request: ComputerUsePlannerRequest,
        traceLog: ComputerUseTraceEventLog
    ) async throws -> ComputerUsePlannerResponse {
        var attempt = 0
        while true {
            onStatus("Planning step \(request.step)")
            traceLog.append(traceEvent(
                kind: "planning",
                title: "Planning",
                body: "Step \(request.step)\(stepLimitSuffix(request.maxSteps)). Prior tool results: \(request.priorOutcomes.count).",
                status: "planning",
                step: request.step
            ))
            do {
                try Task.checkCancellation()
                return try await plan(request)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard attempt < maxPlannerRetries, isRecoverablePlannerError(error) else {
                    throw error
                }
                attempt += 1
                let message = "Planner request failed transiently: \(error.localizedDescription). Retrying once."
                onStatus("Retrying planner")
                traceLog.append(traceEvent(
                    kind: "planner_retry",
                    title: "Planner retry",
                    body: message,
                    status: "retrying",
                    step: request.step
                ))
                try await Task.sleep(nanoseconds: 800_000_000)
            }
        }
    }

    private func isRecoverablePlannerError(_ error: Error) -> Bool {
        if let plannerError = error as? ComputerUsePlannerError {
            switch plannerError {
            case .requestFailed:
                return true
            case .backendFailed(let statusCode, _):
                return statusCode == 408 || statusCode == 429 || statusCode >= 500
            case .notAuthenticated, .invalidResponse, .invalidToolCall:
                return false
            }
        }
        let message = error.localizedDescription.lowercased()
        return message.contains("network connection was lost")
            || message.contains("timed out")
            || message.contains("connection reset")
            || message.contains("could not be reached")
    }

    private func recoverableFallbackMessage(
        for toolCall: ComputerUseToolCall,
        result: ComputerUseExecutionResult
    ) -> String? {
        guard result.status == .failed || result.status == .unsupported else { return nil }
        let message = result.message.trimmingCharacters(in: .whitespacesAndNewlines)
        if browserToolCanFallBackToScreen(toolCall.tool), isBrowserAutomationPermissionFailure(message) {
            return "\(message). Continue with get_app_state plus AX/screenshot tools: click_element/click_point, paste_text/type_text, press_key/hotkey, and scroll. Do not retry browser page tools unless the user grants Chrome Apple Events JavaScript permission."
        }
        if (toolCall.tool == .typeText || toolCall.tool == .pasteText), isTextFocusFailure(message) {
            return "\(message). Continue with get_app_state and focus an editable target using click_element or set_value before retrying text entry. Prefer paste_text for Apple Notes and native rich-text editors. Do not repeat text entry until the focused target changes."
        }
        return nil
    }

    private func browserToolCanFallBackToScreen(_ tool: ComputerUseToolName) -> Bool {
        switch tool {
        case .listBrowserTabs, .activateBrowserTab, .openNewBrowserTab, .navigateURL, .navigateActiveBrowserTab, .pageGetText, .pageQueryDOM:
            return true
        default:
            return false
        }
    }

    private func isBrowserAutomationPermissionFailure(_ message: String) -> Bool {
        let lowered = message.lowercased()
        return lowered.contains("apple events")
            || lowered.contains("javascript permission")
            || lowered.contains("not allowed")
            || lowered.contains("not authorized")
            || lowered.contains("automation")
    }

    private func isTextFocusFailure(_ message: String) -> Bool {
        message.lowercased().contains("no focused editable text target")
    }

    private func executionTraceBody(toolCall: ComputerUseToolCall, observation: ComputerUseObservation) -> String {
        let target = [
            observation.appName,
            observation.bundleID,
            observation.windowTitle,
            observation.screenshot?.screenshotID ?? "",
        ]
        .filter { !$0.isEmpty }
        .joined(separator: " - ")
        return "\(toolCall.summary)\nTarget: \(target.isEmpty ? "unknown" : target)\nArguments:\n\(formatToolCall(toolCall))"
    }

    private func traceEvent(
        kind: String,
        title: String,
        body: String,
        status: String?,
        step: Int?
    ) -> ComputerUseTraceEvent {
        ComputerUseTraceEvent(kind: kind, title: title, body: body, status: status, step: step)
    }
}

/// A per-run log emits progress before an awaited planner request returns.
@MainActor
private final class ComputerUseTraceEventLog {
    private(set) var events: [ComputerUseTraceEvent] = []
    let onEvent: (@MainActor (ComputerUseTraceEvent) -> Void)?

    init(onEvent: (@MainActor (ComputerUseTraceEvent) -> Void)?) {
        self.onEvent = onEvent
    }

    func append(_ event: ComputerUseTraceEvent) {
        events.append(event)
        onEvent?(event)
    }
}

/// Owns one run's persisted progress. Finalization closes it to late callbacks.
@MainActor
final class ComputerUseRunTrace {
    private(set) var events: [ComputerUseTraceEvent] = []
    private(set) var isFinalized = false
    private let persist: ([ComputerUseTraceEvent], String, String) -> Void
    private let persistenceInterval: Duration
    private var lastPersistence: ContinuousClock.Instant?
    private(set) var pendingPersistence: Task<Void, Never>?

    init(
        persistenceInterval: Duration = .milliseconds(250),
        persist: @escaping ([ComputerUseTraceEvent], String, String) -> Void
    ) {
        self.persistenceInterval = persistenceInterval
        self.persist = persist
    }

    func record(_ event: ComputerUseTraceEvent) {
        guard !isFinalized else { return }
        events.append(event)
        guard let lastPersistence else {
            persistRunning()
            return
        }
        guard pendingPersistence == nil else { return }
        let remaining = persistenceInterval - lastPersistence.duration(to: .now)
        if remaining <= .zero {
            persistRunning()
        } else {
            // A trailing flush persists the latest event even if the planner then stalls.
            pendingPersistence = Task { [weak self] in
                do { try await Task.sleep(for: remaining) } catch { return }
                self?.persistRunning()
            }
        }
    }

    private func persistRunning() {
        pendingPersistence = nil
        guard !isFinalized, let latest = events.last else { return }
        lastPersistence = .now
        persist(events, "running", latest.title)
    }

    func finish(status: String, message: String, finalEvents: [ComputerUseTraceEvent]? = nil) {
        guard !isFinalized else { return }
        isFinalized = true
        pendingPersistence?.cancel()
        pendingPersistence = nil
        if let finalEvents { events = finalEvents }
        if status == "cancelled" || status == "interrupted" {
            if events.last?.kind != status {
                events.append(ComputerUseTraceEvent(kind: status, title: status == "cancelled" ? "Cancelled" : "Interrupted", body: message, status: status))
            }
        }
        persist(events, status, message)
    }
}
