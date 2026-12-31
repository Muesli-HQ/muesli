import MuesliCore
import Foundation
import MuesliLLM

enum Qwen3PostProcessorLogging {
    private static let verboseEnv = "MUESLI_DEBUG_POSTPROC_LOGS"
    private static let pairLogEnv = "MUESLI_LOG_POSTPROC_PAIRS"

    static var isVerboseEnabled: Bool {
        let raw = ProcessInfo.processInfo.environment[verboseEnv]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return raw == "1" || raw == "true" || raw == "yes"
    }

    static var isPairLoggingEnabled: Bool {
        guard ContentPrivacy.shared.mayLogContent, isVerboseEnabled else { return false }
        let raw = ProcessInfo.processInfo.environment[pairLogEnv]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return raw == "1" || raw == "true" || raw == "yes"
    }

    static func logVerbose(_ message: @autoclosure () -> String) {
        guard ContentPrivacy.shared.mayLogContent, isVerboseEnabled, !TranscriptCleanupDebugLogger.suppressContentLogging else { return }
        fputs("[muesli-native] \(message())\n", stderr)
    }
}

enum Qwen3DeletionCueDetector {
    private static let deletionCues: [String] = [
        "scratch that", "delete that", "forget that", "never mind",
    ]
    private static let retractionCommandPattern = try! NSRegularExpression(
        pattern: #"(?i)(?:^|[.!?,;:\n—–]\s*)(?:(?:actually|no|wait|oh|sorry|uh+|um+)[,\s]+)*\b(?:scratch that|delete that|forget that|never\s*mind|start over|cancel that|disregard that|erase that|scrap that)\b(?:$|[.!?,;:\n—–])"#
    )
    private static let fillerPattern = try! NSRegularExpression(
        pattern: #"(?i)\b(?:um+|uh+|er+m?|ah+|hm+|mm+|you know|i mean|sort of|kind of|basically|literally|like)\b[,\s]*"#
    )

    static func containsDeletionCue(_ text: String) -> Bool {
        let lower = text.lowercased()
        return deletionCues.contains { lower.contains($0) }
    }

    /// Returns true only when an explicit command-boundary retraction cue covers
    /// the dropped prefix (either occurring in the latter half of the input or
    /// leaving a surviving tail comparable to `outputLength`).
    static func containsWholeTranscriptRetractionCue(_ text: String, outputLength: Int) -> Bool {
        let nsText = text as NSString
        guard nsText.length > 0 else { return false }
        let matches = retractionCommandPattern.matches(
            in: text,
            range: NSRange(location: 0, length: nsText.length)
        )
        guard let last = matches.last else { return false }
        let tailLength = nsText.length - NSMaxRange(last.range)
        return last.range.location * 100 >= nsText.length * 45
            || tailLength <= max(outputLength * 2 + 40, 80)
    }

    static func stripRemovableFillers(_ text: String) -> String {
        let range = NSRange(text.startIndex..., in: text)
        let withoutFillers = fillerPattern.stringByReplacingMatches(in: text, range: range, withTemplate: " ")
        return withoutFillers
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // An empty generation supplies no surviving text to verify. Only honor a standalone
    // command or a command following one dictated clause. Keep ASR on ambiguous scope.
    static func isFullRetraction(_ text: String) -> Bool {
        let spoken = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".!?…")).lowercased()
        if deletionCues.contains(spoken) { return true }
        for cue in deletionCues {
            guard let range = spoken.range(of: cue, options: [.anchored, .backwards]) else { continue }
            var prefix = spoken[..<range.lowerBound].trimmingCharacters(in: .whitespaces)
            guard let separator = prefix.last, ",.!?;:—–\n".contains(separator) else { return false }
            prefix.removeLast()
            // Ignore decimal points in quantities but retain sentence, list and clause boundaries.
            let clause = prefix.replacingOccurrences(of: #"(?<=\d)\.(?=\d)"#, with: "", options: .regularExpression)
            return !clause.isEmpty && clause.range(of: #"[.,;:!?…—–\r\n\"“”]|\b(?:and|but|then)\b"#, options: .regularExpression) == nil
        }
        return false
    }
}

enum Qwen3PostProcessorOutputCleaner {
    private static let headingLabels = "cleaned transcription|transcription|output|response"
    private static let headingPattern = #"(?:[#>*-]+\s*)?(?:\*\*|__)?(\#(headingLabels))(?:\*\*|__)?\s*:\s*"#
    private static let outputHeading = try! NSRegularExpression(pattern: #"(?im)^\s*"# + headingPattern)
    // \G also matches immediately after the previous prefix, as in "Output: Output: 300 mL".
    private static let consecutiveHeadings = try! NSRegularExpression(pattern: #"(?im)(?:^\s*|\G)"# + headingPattern)
    private static let dictatedHeading = try! NSRegularExpression(
        pattern: #"(?im)(?:^\h*(?:[#>*-]+\h*)?(?:\*\*|__)?(\#(headingLabels))\b|\b(\#(headingLabels))\h*:)"#
    )

    private static let headingsOnly = try! NSRegularExpression(
        pattern: #"(?i)\A[\s#>*_-]*(?:(?:"# + headingLabels + #")[\h*_]*:[\s#>*_-]*)+\z"#
    )

    enum HeadingPolicy {
        case remove
        case preserveDictated(String)
        case preserveAll
    }

    private static func applyingHeadingPolicy(_ policy: HeadingPolicy, to text: String) -> String {
        let range = NSRange(text.startIndex..., in: text)
        let input: String
        switch policy {
        case .preserveAll:
            // A heading without any body is an empty cleanup result; the caller keeps the ASR text.
            return headingsOnly.firstMatch(in: text, range: range) == nil ? text : ""
        case .remove: return outputHeading.stringByReplacingMatches(in: text, range: range, withTemplate: "")
        case .preserveDictated(let transcript): input = transcript
        }
        let matches = consecutiveHeadings.matches(in: text, range: range)
        guard !matches.isEmpty else { return text }
        let source = input as NSString
        var remaining: [String: Int] = [:]
        for match in dictatedHeading.matches(in: input, range: NSRange(location: 0, length: source.length)) {
            let label = match.range(at: 1).location == NSNotFound ? match.range(at: 2) : match.range(at: 1)
            remaining[source.substring(with: label).lowercased(), default: 0] += 1
        }
        // A model may prepend a wrapper even to a transcript with its own heading.
        // Consume the dictated occurrences from the end so that extra preamble is removed.
        let result = NSMutableString(string: text)
        for match in matches.reversed() {
            let label = result.substring(with: match.range(at: 1)).lowercased()
            if remaining[label, default: 0] > 0 {
                remaining[label, default: 0] -= 1
            } else {
                result.deleteCharacters(in: match.range)
            }
        }
        return result as String
    }

    static func clean(_ text: String, headings: HeadingPolicy = .remove) -> String {
        guard !text.isEmpty else { return text }

        var result = text
        result = result.replacingOccurrences(
            of: #"<think>[\s\S]*?</think>"#,
            with: " ",
            options: .regularExpression
        )
        result = result.replacingOccurrences(
            of: #"(?is)<think\b[^>]*>[\s\S]*$"#,
            with: " ",
            options: .regularExpression
        )
        result = result.replacingOccurrences(
            of: #"<\|im_(?:start|end)\|>"#,
            with: " ",
            options: .regularExpression
        )
        result = result.replacingOccurrences(
            of: #"```[A-Za-z0-9_-]*\s*"#,
            with: " ",
            options: .regularExpression
        )
        result = result.replacingOccurrences(
            of: #"```"#,
            with: " ",
            options: .regularExpression
        )
        result = result.replacingOccurrences(
            of: #"^`+|`+$"#,
            with: " ",
            options: .regularExpression
        )
        result = result.replacingOccurrences(
            of: #"\[end of text\]"#,
            with: " ",
            options: .regularExpression
        )
        result = applyingHeadingPolicy(headings, to: result)
        // Observed model leakage from earlier prompt variants. Keep narrow so normal transcript text is not rewritten.
        result = result.replacingOccurrences(
            of: #"(?im)^\s*when the speaker is dictating a numbered list or bullet list,\s*format each item on its own line\.?\s*"#,
            with: "",
            options: .regularExpression
        )
        result = result.replacingOccurrences(
            of: #"(?im)^\s*if the speaker is dictating a list, such as saying ["“”]?first point["“”]?[,]?\s*["“”]?second point["“”]?[,]?\s*or ["“”]?bullet point["“”]?[,]?\s*format each item on its own line\.?\s*"#,
            with: "",
            options: .regularExpression
        )
        result = result.replacingOccurrences(
            of: #"(?im)^\s*(?:\*\*|__)([^*\n_]{1,80})(?:\*\*|__)\s*$"#,
            with: "$1",
            options: .regularExpression
        )
        result = result.replacingOccurrences(
            of: #"(?<=\S)[ \t]{2,}"#,
            with: " ",
            options: .regularExpression
        )
        result = result.replacingOccurrences(
            of: #"[ \t]+([,;:!?]|\.(?![./\w]))"#,
            with: "$1",
            options: .regularExpression
        )
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func shouldFallbackToInput(
        cleaned: String,
        input: String,
        preserveLength: Bool = true
    ) -> Bool {
        let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }

        let lower = trimmed.lowercased()
        if isPlaceholderOutput(trimmed) {
            return true
        }

        let assistantMarkers = [
            "the user is asking",
            "**analysis:**",
            "analysis:",
            "**action plan:**",
            "action plan:",
            "grammar/spelling:",
            "meaning:",
            "remove the filler word",
        ]
        if assistantMarkers.contains(where: { lower.contains($0) }) {
            return true
        }

        if preserveLength && isSevereTruncation(cleaned: trimmed, input: input) {
            return true
        }

        let inputLength = max(input.trimmingCharacters(in: .whitespacesAndNewlines).count, 1)
        // Cleanup should usually compress text. Treat expansion as a hallucination signal,
        // with a lower absolute floor for short dictations.
        let expansion = Double(trimmed.count) / Double(inputLength)
        if inputLength < 50 {
            return expansion > 4.0 && trimmed.count > 80
        }
        if inputLength < 150 {
            return expansion > 2.5 && trimmed.count > 150
        }
        return expansion > 2.0 && trimmed.count > 200
    }

    private static let spreadsheetFormulaCall = try! NSRegularExpression(
        pattern: #"(?i)(?:^|\s)=[A-Za-z_][A-Za-z0-9_.]*\("#
    )

    /// Detects catastrophic paragraph collapse (observed on long cross-30s late-edit
    /// dictations where Qwen 3.5 reduced a ~600-char paragraph to a single 6–10 word
    /// sentence). Triggers when, after stripping removable conversational fillers,
    /// the input is at least 300 characters, at least 220 characters are dropped, and
    /// output retention falls below 25%. Allows whole-transcript retraction commands
    /// and symbolic expressions (formulas, regexes, code, URLs/paths/identifiers).
    static func isSevereTruncation(cleaned: String, input: String) -> Bool {
        let trimmedInput = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedOutput = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveInput = Qwen3DeletionCueDetector.stripRemovableFillers(trimmedInput)
        let inputLength = effectiveInput.count
        guard inputLength >= 300,
              !Qwen3DeletionCueDetector.containsWholeTranscriptRetractionCue(
                  trimmedInput,
                  outputLength: trimmedOutput.count
              ),
              !isSymbolicExpression(trimmedOutput) else {
            return false
        }
        let droppedChars = inputLength - trimmedOutput.count
        let retention = Double(trimmedOutput.count) / Double(inputLength)
        return retention < 0.25 && droppedChars >= 220
    }

    private static func isSymbolicExpression(_ trimmed: String) -> Bool {
        guard !trimmed.isEmpty else { return false }
        if trimmed.hasPrefix("=") { return true }
        let range = NSRange(trimmed.startIndex..., in: trimmed)
        if spreadsheetFormulaCall.firstMatch(in: trimmed, range: range) != nil {
            return true
        }
        let strictSymbols = Set("=\\^$[]{}<>|*_#~`")
        let strictCount = trimmed.reduce(0) { $0 + (strictSymbols.contains($1) ? 1 : 0) }
        if strictCount >= 3 && (Double(strictCount) / Double(trimmed.count)) >= 0.10 {
            return true
        }
        if !trimmed.contains(" ") && !trimmed.contains("\n") {
            let technicalSymbols = Set("=\\^$[]{}()<>|/*_:@#~`")
            let techCount = trimmed.reduce(0) { $0 + (technicalSymbols.contains($1) ? 1 : 0) }
            if techCount >= 2 {
                return true
            }
        }
        return false
    }

    /// LLM.swift represents a genuinely empty generation as `...`; S1-mini
    /// documents an empty result as the correct normalization for noise-only input.
    static func isS1MiniEmptyOutput(_ cleaned: String) -> Bool {
        let normalized = normalizedPlaceholderOutput(cleaned)
        return normalized == "..." || normalized == ". . ."
    }

    private static func isPlaceholderOutput(_ text: String) -> Bool {
        let normalized = normalizedPlaceholderOutput(text)
        if isS1MiniEmptyOutput(normalized) {
            return true
        }
        let punctuationOnly = normalized.allSatisfy { character in
            character.isWhitespace || ".…-_,;:!?()[]{}".contains(character)
        }
        return punctuationOnly && normalized.count <= 8
    }

    private static func normalizedPlaceholderOutput(_ text: String) -> String {
        text
            .replacingOccurrences(of: "…", with: "...")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

enum Qwen3PostProcessorConfig {
    // Local development override — takes precedence over the UI-selected model when set.
    static let envOverride = "MUESLI_QWEN3_POSTPROC_GGUF"
    static let legacyDirectoryEnvOverride = "MUESLI_QWEN3_POSTPROC_DIR"
    // Dictation-only cleanup cap. Keep bounded to avoid slow local inference; long dictations may be truncated by LLM.swift.
    static let maxContextTokens: Int32 = 1024
    static let quilMaxContextTokens: Int32 = 4096
    static let defaultAppContextCharacterLimit = 1_200

    static func formatInput(
        _ text: String,
        appContext: String? = nil,
        maxAppContextCharacters: Int = defaultAppContextCharacterLimit
    ) -> String {
        var parts = ""
        if let appContext, !appContext.isEmpty {
            parts += "<APP-CONTEXT>\n\(String(appContext.prefix(maxAppContextCharacters)))\n</APP-CONTEXT>\n\n"
        }
        parts += "<USER-INPUT>\n\(text)\n</USER-INPUT>"
        return parts
    }

    /// S1-mini is a dedicated normalizer rather than an instruction-following
    /// chat model. Its training contract requires these exact control values.
    static func formatS1MiniInput(_ text: String) -> String {
        "[Styling: semi-formal] [Structure: prose] [Context: general]\n\(text)"
    }

    /// Checks for a local development env-var override and returns the resolved GGUF URL if present.
    static func devOverrideURL() -> URL? {
        let env = ProcessInfo.processInfo.environment
        for key in [envOverride, legacyDirectoryEnvOverride] {
            guard let raw = env[key], !raw.isEmpty else { continue }
            let url = URL(fileURLWithPath: raw)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                if let found = firstGGUF(in: url) { return found }
            } else if url.pathExtension.lowercased() == "gguf" {
                return url
            }
        }
        return nil
    }

    private static func firstGGUF(in directory: URL) -> URL? {
        guard let e = FileManager.default.enumerator(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]
        ) else { return nil }
        for case let f as URL in e where f.pathExtension.lowercased() == "gguf" { return f }
        return nil
    }
}

actor InferenceGate {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Bool, Never>
        let background: Bool
    }

    private var isProcessing = false
    private var waiters: [Waiter] = []

    /// Keep the permit until the caller's operation unwinds, including cancellation.
    nonisolated func withReservation<T>(
        isolation: isolated (any Actor)? = #isolation,
        onWait: (@Sendable () -> Void)? = nil,
        _ operation: () async throws -> T
    ) async throws -> T {
        try await acquire(onWait: onWait)
        do {
            try Task.checkCancellation()
            let result = try await operation()
            try Task.checkCancellation()
            await release()
            return result
        } catch {
            await release()
            throw error
        }
    }

    func acquire(background: Bool = false, onWait: (@Sendable () -> Void)? = nil) async throws {
        try Task.checkCancellation()
        if !isProcessing {
            isProcessing = true
            return
        }

        let id = UUID()
        let acquired = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiters.append(Waiter(id: id, continuation: continuation, background: background))
                onWait?()
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
        guard acquired else { throw CancellationError() }
    }

    func release() {
        isProcessing = false
        admitNext()
    }

    private func admitNext() {
        guard !isProcessing else { return }
        guard let index = waiters.firstIndex(where: { !$0.background })
            ?? waiters.indices.first else { return }
        isProcessing = true
        waiters.remove(at: index).continuation.resume(returning: true)
    }

    func withPermit<T: Sendable>(background: Bool = false, operation: @Sendable () async throws -> T) async throws -> T {
        try await acquire(background: background)
        defer { release() }
        try Task.checkCancellation()
        return try await operation()
    }

    func queuedWaiterCount() -> Int {
        waiters.count
    }

    private func cancelWaiter(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(returning: false)
    }
}

@available(macOS 15, *)
private actor Qwen3PostProcessorManager {
    private let modelURL: URL
    private let systemPrompt: String
    private let inputFormat: PostProcessorOption.InputFormat
    private let maxTokenCount: Int32
    private var bot: LLM?
    private var mlx: CleanupMLXEvaluation?
    private var metalCleanup: CleanupMetalEvaluation?
    private var isPreparedForDictation = false
    private let inferenceGate = InferenceGate()

    init(
        modelURL: URL,
        systemPrompt: String,
        inputFormat: PostProcessorOption.InputFormat,
        maxTokenCount: Int32
    ) {
        self.modelURL = modelURL
        self.systemPrompt = systemPrompt
        self.inputFormat = inputFormat
        self.maxTokenCount = maxTokenCount
    }

    func warm() async throws {
        if modelURL.pathExtension == "safetensors" {
            if mlx == nil && metalCleanup == nil {
                let start = Date()
                let slotID: String
                let model: CleanupMLXEvaluation.Model
                switch inputFormat {
                case .muesliTrainedV12LFM: (slotID, model) = (CleanupModelSlot.proLFMID, .lfm3)
                case .muesliTrainedV12Qwen08: (slotID, model) = (CleanupModelSlot.liteID, .qwen08)
                case .muesliTrainedV12Qwen: (slotID, model) = (CleanupModelSlot.proQwenID, .qwen)
                default:
                    throw NSError(domain: "Qwen3PostProcessor", code: 5,
                        userInfo: [NSLocalizedDescriptionKey: "Unsupported MLX cleanup model"])
                }
                let directory = modelURL.deletingLastPathComponent()
                // Validate against whichever build is installed; models update without an app release.
                let slot = CleanupModelSlot.slot(id: slotID)!
                let release = CleanupModelInstallation.installedRelease(for: slot, in: directory) ?? slot.bundled
                let preferMetal = CleanupMetalEvaluation.supports(model)
                    && ProcessInfo.processInfo.environment["MUESLI_CLEANUP_RUNTIME"] != "mlx"
                if preferMetal {
                    do {
                        metalCleanup = try await CleanupMetalEvaluation(directory: directory,
                            descriptor: release.artifact, model: model)
                        Qwen3PostProcessorLogging.logVerbose("cleanup release=\(release.repo)@\(release.revision) version=\(release.version)")
                        Qwen3PostProcessorLogging.logVerbose("cleanup runtime=metal model=\(inputFormat) load_seconds=\(Date().timeIntervalSince(start))")
                        return
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        Qwen3PostProcessorLogging.logVerbose("cleanup runtime=metal_fallback_to_mlx error=\(error.localizedDescription)")
                    }
                }
                mlx = try await CleanupMLXEvaluation(directory: directory,
                    descriptor: release.artifact, model: model)
                Qwen3PostProcessorLogging.logVerbose("cleanup release=\(release.repo)@\(release.revision) version=\(release.version)")
                Qwen3PostProcessorLogging.logVerbose("cleanup runtime=mlx model=\(inputFormat) load_seconds=\(Date().timeIntervalSince(start))")
            }
        } else {
            _ = try loadBot()
        }
    }

    private func makeMLXCleanupFallback() async throws -> CleanupMLXEvaluation {
        let slotID: String
        let model: CleanupMLXEvaluation.Model
        switch inputFormat {
        case .muesliTrainedV12LFM: (slotID, model) = (CleanupModelSlot.proLFMID, .lfm3)
        case .muesliTrainedV12Qwen08: (slotID, model) = (CleanupModelSlot.liteID, .qwen08)
        case .muesliTrainedV12Qwen: (slotID, model) = (CleanupModelSlot.proQwenID, .qwen)
        default:
            throw NSError(domain: "Qwen3PostProcessor", code: 5,
                userInfo: [NSLocalizedDescriptionKey: "Unsupported MLX cleanup model"])
        }
        let directory = modelURL.deletingLastPathComponent()
        let slot = CleanupModelSlot.slot(id: slotID)!
        let release = CleanupModelInstallation.installedRelease(for: slot, in: directory) ?? slot.bundled
        return try await CleanupMLXEvaluation(directory: directory, descriptor: release.artifact, model: model)
    }

    private func fallbackMetalToMLX() async throws -> CleanupMLXEvaluation {
        let fallback = try await makeMLXCleanupFallback()
        mlx = fallback
        metalCleanup = nil
        return fallback
    }

    /// Prime the selected engine once, with a bounded disposable generation.
    /// No warm-up text is exposed as a dictation or retained as chat history.
    func prepareForDictation() async throws {
        try await inferenceGate.acquire()
        do {
            try Task.checkCancellation()
            if !isPreparedForDictation {
                try await warm()
                if let activeMetal = metalCleanup {
                    do {
                        _ = try await activeMetal.process("Hello.", context: nil, maxTokens: 16)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch where CleanupMetalEvaluation.isRuntimeError(error) {
                        Qwen3PostProcessorLogging.logVerbose("cleanup runtime=metal_warmup_fallback_to_mlx error=\(error.localizedDescription)")
                        let fallback = try await fallbackMetalToMLX()
                        _ = try await fallback.process("Hello.", context: nil, maxTokens: 16)
                    }
                } else if let mlx {
                    _ = try await mlx.process("Hello.", context: nil, maxTokens: 16)
                } else {
                    let bot = try loadBot()
                    let prompt: String
                    if inputFormat.isTrainedV12 {
                        prompt = MuesliCleanupV2Prompt.ggufRequest("Hello.", appContext: nil, format: inputFormat)
                    } else {
                        let input = inputFormat == .s1Mini
                            ? Qwen3PostProcessorConfig.formatS1MiniInput("Hello.")
                            : Qwen3PostProcessorConfig.formatInput("Hello.")
                        prompt = bot.preprocess(input, [], .suppressed)
                    }
                    _ = await bot.getCompletionResult(from: prompt, maxNewTokens: 16)
                    // Raw completion keeps no history; the next request resets its KV cache.
                }
                try Task.checkCancellation()
                isPreparedForDictation = true
            }
            await inferenceGate.release()
        } catch {
            await inferenceGate.release()
            throw error
        }
    }

    func process(_ text: String, appContext: String? = nil) async throws -> Qwen3PostProcessor.Result {
        // Actors can re-enter while respond() awaits; serialize access to the cached mutable LLM.
        try await inferenceGate.acquire()
        do {
            try Task.checkCancellation()
            if modelURL.pathExtension == "safetensors" {
                try await warm()
                if let activeMetal = metalCleanup {
                    do {
                        let result = try await activeMetal.process(text, context: appContext)
                        try Task.checkCancellation()
                        Qwen3PostProcessorLogging.logVerbose("cleanup runtime=metal generation_seconds=\(result.seconds) prefill_seconds=\(result.prefillSeconds) decode_seconds=\(result.decodeSeconds) output_tokens=\(result.outputTokens) stop=\(result.stopReason)")
                        await inferenceGate.release()
                        return Qwen3PostProcessor.Result(text: result.output, rawOutput: result.raw, didFallback: result.didFallback)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        if let cap = CleanupMetalEvaluation.capacityErrorDetails(error) {
                            // One-shot MLX fallback for oversized prompts; keep Metal active for normal dictations.
                            Qwen3PostProcessorLogging.logVerbose("cleanup runtime=metal_capacity_one_shot_mlx prompt_tokens=\(cap.promptTokens) max_tokens=\(cap.maxTokens) capacity=\(cap.capacity)")
                            let oneShotMLX = try await makeMLXCleanupFallback()
                            let result = try await oneShotMLX.process(text, context: appContext)
                            try Task.checkCancellation()
                            Qwen3PostProcessorLogging.logVerbose("cleanup runtime=mlx_one_shot generation_seconds=\(result.seconds) prefill_seconds=\(result.prefillSeconds) decode_seconds=\(result.decodeSeconds) output_tokens=\(result.outputTokens) stop=\(result.stopReason)")
                            await inferenceGate.release()
                            return Qwen3PostProcessor.Result(text: result.output, rawOutput: result.raw, didFallback: result.didFallback)
                        } else if CleanupMetalEvaluation.isRuntimeError(error) {
                            Qwen3PostProcessorLogging.logVerbose("cleanup runtime=metal_process_fallback_to_mlx error=\(error.localizedDescription)")
                            _ = try await fallbackMetalToMLX()
                        } else {
                            throw error
                        }
                    }
                }
                guard let mlx else { throw CancellationError() }
                let result = try await mlx.process(text, context: appContext)
                try Task.checkCancellation()
                Qwen3PostProcessorLogging.logVerbose("cleanup runtime=mlx generation_seconds=\(result.seconds) prefill_seconds=\(result.prefillSeconds) decode_seconds=\(result.decodeSeconds) output_tokens=\(result.outputTokens) stop=\(result.stopReason)")
                await inferenceGate.release()
                return Qwen3PostProcessor.Result(text: result.output, rawOutput: result.raw, didFallback: result.didFallback)
            }
            let bot = try loadBot()
            let formattedInput: String
            switch inputFormat {
            case .configurable:
                formattedInput = Qwen3PostProcessorConfig.formatInput(text, appContext: appContext)
            case .s1Mini:
                formattedInput = Qwen3PostProcessorConfig.formatS1MiniInput(text)
            case .muesliTrainedV12LFM, .muesliTrainedV12Qwen, .muesliTrainedV12Qwen08:
                formattedInput = MuesliCleanupV2Prompt.ggufRequest(text, appContext: appContext, format: inputFormat)
            }
            if inputFormat.isTrainedV12 {
                let completion = await bot.getCompletionResult(from: formattedInput, maxNewTokens: 1024)
                let raw = completion.text
                try Task.checkCancellation()
                // Never replace a complete dictation with a budget-truncated prefix.
                let guarded = MuesliCleanupV2Prompt.guardResult(raw, input: text,
                    generationCompleted: completion.stopReason == .endOfSequence)
                let cleaned = guarded.text
                Qwen3PostProcessorLogging.logVerbose("v12 GGUF stop reason: \(completion.stopReason)")
                await inferenceGate.release()
                return Qwen3PostProcessor.Result(text: cleaned, rawOutput: raw, didFallback: guarded.didFallback)
            }
            let prompt = bot.preprocess(formattedInput, [], .suppressed)
            let completion = await bot.getCompletionResult(from: prompt, thinking: .suppressed)
            try Task.checkCancellation()
            let raw = completion.text
            guard completion.stopReason == .endOfSequence else {
                await inferenceGate.release()
                return Qwen3PostProcessor.Result(text: text, rawOutput: raw, didFallback: true)
            }
            let cleaned = Qwen3PostProcessorOutputCleaner.clean(raw)
            Qwen3PostProcessorLogging.logVerbose("Qwen3 GGUF prompt chars=\(prompt.count)")
            let result: String
            let acceptsS1MiniEmptyOutput = inputFormat == .s1Mini && (
                cleaned.isEmpty || Qwen3PostProcessorOutputCleaner.isS1MiniEmptyOutput(cleaned)
            )
            let preserveLength = inputFormat != .configurable
                || TranscriptCleanupPrompts.isBuiltInDefaultPrompt(systemPrompt)
            if !acceptsS1MiniEmptyOutput && Qwen3PostProcessorOutputCleaner.shouldFallbackToInput(
                cleaned: cleaned,
                input: text,
                preserveLength: preserveLength
            ) {
                Qwen3PostProcessorLogging.logVerbose("Qwen3 GGUF output rejected; falling back to deterministic cleanup")
                throw NSError(domain: "Qwen3PostProcessor", code: 4, userInfo: [
                    NSLocalizedDescriptionKey: "Qwen3 GGUF output was rejected by transcript safety checks",
                ])
            } else {
                result = acceptsS1MiniEmptyOutput ? "" : cleaned
            }
            await inferenceGate.release()
            return Qwen3PostProcessor.Result(text: result, rawOutput: raw)
        } catch {
            await inferenceGate.release()
            throw error
        }
    }

    func generate(_ userPrompt: String) async throws -> String {
        try await inferenceGate.acquire()
        do {
            try Task.checkCancellation()
            let bot = try loadBot()
            defer { bot.reset() }
            await bot.respond(to: userPrompt, thinking: .suppressed)
            let raw = bot.output
            await inferenceGate.release()
            return raw
        } catch {
            await inferenceGate.release()
            throw error
        }
    }

    private func loadBot() throws -> LLM {
        if let bot { return bot }
        let descriptor: ManagedCleanupModel? = switch inputFormat {
        case .muesliTrainedV12LFM: .lfm
        case .muesliTrainedV12Qwen: .qwen
        case .muesliTrainedV12Qwen08: .qwen08
        default: nil
        }
        try descriptor?.validate(modelURL: modelURL)
        guard let loaded = LLM(
            from: modelURL,
            stopSequence: inputFormat.isTrainedV12 ? "<|im_end|>" : nil,
            seed: 7,
            topK: 1,
            topP: 1.0,
            temp: 0.0,
            repeatPenalty: 1.0,
            repetitionLookback: 64,
            historyLimit: 0,
            maxTokenCount: inputFormat.isTrainedV12 ? 4096 : maxTokenCount
        ) else {
            throw NSError(domain: "Qwen3PostProcessor", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Failed to load Qwen3 GGUF model at \(modelURL.path)",
            ])
        }
        if !inputFormat.isTrainedV12 { loaded.useResolvedTemplate(systemPrompt: systemPrompt) }
        bot = loaded
        return loaded
    }
}

@available(macOS 15, *)
actor Qwen3PostProcessor {
    struct Result: Sendable {
        let text: String
        let rawOutput: String
        var didFallback = false
    }

    struct Configuration: Hashable, Sendable {
        let modelURL: URL
        let systemPrompt: String
        let inputFormat: PostProcessorOption.InputFormat
        var maxTokenCount: Int32 = Qwen3PostProcessorConfig.maxContextTokens
    }

    private struct LoadTaskState {
        let id = UUID()
        let configuration: Configuration
        let task: Task<Qwen3PostProcessorManager, Error>
    }

    private var activeConfiguration: Configuration
    private var managers: [Configuration: Qwen3PostProcessorManager] = [:]
    private var loadTasks: [Configuration: LoadTaskState] = [:]
    /// Loads started before their model folder was replaced: waiters still get
    /// the result, but it is not cached.
    private var staleLoadIDs: Set<UUID> = []

    init(modelURL: URL, systemPrompt: String, inputFormat: PostProcessorOption.InputFormat) {
        // Local development env-var override takes precedence.
        self.activeConfiguration = Configuration(
            modelURL: Qwen3PostProcessorConfig.devOverrideURL() ?? modelURL,
            systemPrompt: systemPrompt,
            inputFormat: inputFormat
        )
    }

    /// Sets the configuration used by future preloads. Existing dictations keep
    /// their captured configuration, so a settings change cannot alter an
    /// in-flight cleanup request.
    func reconfigure(modelURL: URL, systemPrompt: String, inputFormat: PostProcessorOption.InputFormat) {
        let previousConfiguration = activeConfiguration
        activeConfiguration = Configuration(
            modelURL: Qwen3PostProcessorConfig.devOverrideURL() ?? modelURL,
            systemPrompt: systemPrompt,
            inputFormat: inputFormat
        )
        // An in-flight request holds its manager locally. Releasing a stale
        // cache entry avoids retaining every model a user has switched away from.
        if previousConfiguration != activeConfiguration {
            managers[previousConfiguration] = nil
        }
    }

    func prepare() async throws {
        let manager = try await loadManager(for: activeConfiguration)
        try await manager.prepareForDictation()
    }

    func process(
        _ text: String,
        appContext: String? = nil,
        configuration: Configuration
    ) async throws -> String {
        try await processResult(text, appContext: appContext, configuration: configuration).text
    }

    /// Returns raw and guarded output from the same request, without shared mutable diagnostic state.
    func processResult(
        _ text: String,
        appContext: String? = nil,
        configuration: Configuration
    ) async throws -> Result {
        let effectiveConfiguration = Self.effectiveConfiguration(for: configuration)
        let manager = try await loadManager(for: effectiveConfiguration)
        return try await manager.process(text, appContext: appContext)
    }

    func generate(
        _ userPrompt: String,
        configuration: Configuration
    ) async throws -> String {
        let effectiveConfiguration = Self.effectiveConfiguration(for: configuration)
        let manager = try await loadManager(for: effectiveConfiguration)
        defer {
            // Quill uses a distinct system prompt. Do not retain a second LLM
            // instance after the one-shot rewrite completes.
            if effectiveConfiguration != activeConfiguration {
                managers[effectiveConfiguration] = nil
            }
        }
        return try await manager.generate(userPrompt)
    }

    nonisolated static func effectiveConfiguration(for configuration: Configuration) -> Configuration {
        Configuration(
            modelURL: Qwen3PostProcessorConfig.devOverrideURL() ?? configuration.modelURL,
            systemPrompt: configuration.systemPrompt,
            inputFormat: configuration.inputFormat,
            maxTokenCount: configuration.maxTokenCount
        )
    }

    /// Drops loaded engines. Requests keep the one they hold, and a load in progress still finishes.
    func releaseLoadedModels() {
        managers.removeAll()
    }

    func shutdown() {
        managers.removeAll()
        for task in loadTasks.values {
            task.task.cancel()
        }
        loadTasks.removeAll()
    }

    /// Forgets engines for models inside `directory` after it was replaced, so the
    /// next request loads the new build. Other models, and requests already waiting
    /// on a load, are left alone.
    func invalidateModels(in directory: URL) {
        for configuration in managers.keys where Self.configuration(configuration, isInside: directory) {
            managers[configuration] = nil
        }
        for (configuration, state) in loadTasks where Self.configuration(configuration, isInside: directory) {
            staleLoadIDs.insert(state.id)
            loadTasks[configuration] = nil
        }
    }

    /// Waits for loads reading models inside `directory`, so an update does not
    /// replace files while a load is still validating them.
    func waitForLoads(in directory: URL) async {
        let tasks = loadTasks.filter { Self.configuration($0.key, isInside: directory) }.map(\.value.task)
        for task in tasks { _ = try? await task.value }
    }

    private static func configuration(_ configuration: Configuration, isInside directory: URL) -> Bool {
        let root = directory.standardizedFileURL.path
        let path = configuration.modelURL.standardizedFileURL.path
        return path == root || path.hasPrefix(root + "/")
    }

    private func loadManager(for configuration: Configuration) async throws -> Qwen3PostProcessorManager {
        if let manager = managers[configuration] { return manager }
        if let loadTask = loadTasks[configuration] { return try await finishLoad(loadTask) }

        let requestedURL = configuration.modelURL
        let prompt = configuration.systemPrompt
        let inputFormat = configuration.inputFormat
        let maxTokenCount = configuration.maxTokenCount
        let task = Task<Qwen3PostProcessorManager, Error> {
            // The configured URL stays stable across the atomic GGUF → MLX swap.
            // Resolve the installed artifact each time a fresh engine loads.
            let url: URL
            if inputFormat == .muesliTrainedV12LFM, requestedURL.lastPathComponent == CleanupModelRelease.lfm3.artifact.modelFilename,
               let slot = CleanupModelSlot.slot(id: CleanupModelSlot.proLFMID) {
                url = slot.runtimeModelURL(in: requestedURL.deletingLastPathComponent())
            } else {
                url = requestedURL
            }
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw NSError(domain: "Qwen3PostProcessor", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "Post-processor model not found at \(url.path). Download it from the Models tab.",
                ])
            }
            let manager = Qwen3PostProcessorManager(
                modelURL: url,
                systemPrompt: prompt,
                inputFormat: inputFormat,
                maxTokenCount: maxTokenCount
            )
            try await manager.warm()
            return manager
        }
        let state = LoadTaskState(configuration: configuration, task: task)
        loadTasks[configuration] = state
        return try await finishLoad(state)
    }

    private func finishLoad(_ state: LoadTaskState) async throws -> Qwen3PostProcessorManager {
        do {
            let loaded = try await state.task.value
            // Serve the waiter, but never cache an engine for a replaced model folder.
            if staleLoadIDs.contains(state.id) { return loaded }
            if let manager = managers[state.configuration] { return manager }
            if state.configuration != activeConfiguration {
                if loadTasks[state.configuration]?.id == state.id {
                    loadTasks[state.configuration] = nil
                }
                // The caller owns this manager while its cleanup runs. Do not
                // retain it after a settings switch.
                return loaded
            }
            guard loadTasks[state.configuration]?.id == state.id else { throw CancellationError() }
            managers[state.configuration] = loaded
            loadTasks[state.configuration] = nil
            return loaded
        } catch {
            if loadTasks[state.configuration]?.id == state.id {
                loadTasks[state.configuration] = nil
            }
            throw error
        }
    }
}
