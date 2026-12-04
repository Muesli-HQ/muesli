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

    private struct Capabilities {
        let efforts: [ReasoningEffort]
        let defaultEffort: ReasoningEffort
    }

    public func selectableEfforts(for model: String) -> [ReasoningEffort] {
        capabilities(for: model)?.efforts ?? []
    }

    public func resolvedEffort(
        for model: String,
        preferred: ReasoningEffort?
    ) -> ReasoningEffort? {
        guard let capabilities = capabilities(for: model) else { return nil }
        if let preferred, capabilities.efforts.contains(preferred) {
            return preferred
        }
        return capabilities.defaultEffort
    }

    public func apiValue(for model: String, preferred: ReasoningEffort? = nil) -> String? {
        resolvedEffort(for: model, preferred: preferred)?.rawValue
    }

    private func capabilities(for model: String) -> Capabilities? {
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
        case "gpt-6.2-sol", "gpt-6.2-astra", "gpt-6.1-terra", "gpt-6.1-sol":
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
