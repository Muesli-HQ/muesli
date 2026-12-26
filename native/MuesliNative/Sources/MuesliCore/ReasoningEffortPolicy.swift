import Foundation

public enum ReasoningEffort: String, CaseIterable, Codable, Sendable {
    case off = "none"
    case minimal
    case low
    case medium
    case high
    case xhigh
    case max

    public var label: String {
        switch self {
        case .off: return "None"
        case .minimal: return "Minimal"
        case .low: return "Low"
        case .medium: return "Medium"
        case .high: return "High"
        case .xhigh: return "Extra High"
        case .max: return "Maximum"
        }
    }
}

/// Resolves saved preferences against the reasoning levels accepted by each connection.
public enum ReasoningEffortPolicy: String {
    case openAI = "openai"
    case chatGPT = "chatgpt"
    case openRouter = "openrouter"
    case ollama = "ollama"
    case lmStudio = "lmstudio"

    private struct Capabilities {
        let efforts: [ReasoningEffort]
        let defaultEffort: ReasoningEffort
    }

    public func selectableEfforts(for model: String) -> [ReasoningEffort] {
        capabilities(for: model)?.efforts ?? []
    }

    public func resolvedEffort(
        for model: String,
        preferred: ReasoningEffort?,
        defaultEffortOverride: ReasoningEffort? = nil
    ) -> ReasoningEffort? {
        guard let capabilities = capabilities(for: model) else { return nil }
        if let preferred, capabilities.efforts.contains(preferred) {
            return preferred
        }
        if let defaultEffortOverride, capabilities.efforts.contains(defaultEffortOverride) {
            return defaultEffortOverride
        }
        return capabilities.defaultEffort
    }

    public func apiValue(
        for model: String,
        preferred: ReasoningEffort? = nil,
        defaultEffortOverride: ReasoningEffort? = nil
    ) -> String? {
        resolvedEffort(for: model, preferred: preferred, defaultEffortOverride: defaultEffortOverride)?.rawValue
    }

    /// Top-level `think` payload value for Ollama `/api/chat`:
    /// boolean `false` when disabled, or `"low"` / `"medium"` / `"high"` for active effort tiers.
    public func ollamaThinkValue(
        for model: String,
        preferred: ReasoningEffort? = nil,
        defaultEffortOverride: ReasoningEffort? = nil
    ) -> Any? {
        guard self == .ollama,
              let effort = resolvedEffort(for: model, preferred: preferred, defaultEffortOverride: defaultEffortOverride) else {
            return nil
        }
        switch effort {
        case .off: return false
        case .low, .medium, .high: return effort.rawValue
        default: return nil
        }
    }

    public static func isUnsupportedOllamaThinkError(statusCode: Int, data: Data) -> Bool {
        guard statusCode == 400 else { return false }
        let message = extractedErrorText(from: data).lowercased()
        return message.contains("does not support thinking")
            || (message.contains("think") && (
                message.contains("not supported")
                || message.contains("unknown")
                || message.contains("unsupported")
                || message.contains("invalid")
            ))
            || (message.contains("chatrequest.think") && message.contains("cannot unmarshal"))
    }

    public static func isUnsupportedReasoningEffortError(statusCode: Int, data: Data) -> Bool {
        guard statusCode == 400 else { return false }
        let message = extractedErrorText(from: data).lowercased()
        return message.contains("reasoning_effort")
            || message.contains("does not support reasoning")
            || message.contains("does not support thinking")
    }

    private static func extractedErrorText(from data: Data) -> String {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let error = json["error"] as? String, !error.isEmpty { return error }
            if let error = json["error"] as? [String: Any] {
                if let message = error["message"] as? String, !message.isEmpty { return message }
                if let code = error["code"] as? String, !code.isEmpty { return code }
            }
            if let message = json["message"] as? String, !message.isEmpty { return message }
            if let detail = json["detail"] as? String, !detail.isEmpty { return detail }
        }
        return String(data: data, encoding: .utf8) ?? ""
    }

    private func capabilities(for model: String) -> Capabilities? {
        if self == .ollama || self == .lmStudio {
            return Capabilities(
                efforts: [.off, .low, .medium, .high],
                defaultEffort: .medium
            )
        }
        switch model.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "gpt-5.4-mini", "gpt-5.4", "gpt-5.4-nano", "gpt-5.2":
            return Capabilities(
                efforts: [.off, .low, .medium, .high, .xhigh],
                defaultEffort: .off
            )
        case "gpt-5.4-pro":
            return Capabilities(efforts: [.medium, .high, .xhigh], defaultEffort: .medium)
        case "gpt-6-astra":
            return Capabilities(
                efforts: [.low, .medium, .high, .xhigh, .max],
                defaultEffort: .high
            )
        case "gpt-6.1-terra" where self == .openAI:
            return Capabilities(
                efforts: [.off, .low, .medium, .high, .xhigh, .max],
                defaultEffort: .medium
            )
        case "gpt-6.3-astra", "gpt-6.2-sol", "gpt-6.2-astra", "gpt-6.1-terra", "gpt-6.1-sol":
            return Capabilities(
                efforts: [.low, .medium, .high, .xhigh, .max],
                defaultEffort: .medium
            )
        case "gpt-6-sol", "gpt-6-luna":
            return Capabilities(
                efforts: [.off, .low, .medium, .high, .xhigh, .max],
                defaultEffort: .medium
            )
        case "gpt-5.6-sol", "gpt-5.6-terra", "gpt-5.6-luna":
            return Capabilities(
                efforts: [.off, .low, .medium, .high, .xhigh, .max],
                defaultEffort: .high
            )
        case "gpt-5-mini":
            return Capabilities(efforts: [.minimal, .low, .medium, .high], defaultEffort: .medium)
        default:
            return nil
        }
    }
}
