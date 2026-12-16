import Foundation

public enum OpenAIAPISettings {
    public static let defaultTextModel = "gpt-6.2-sol"

    /// A nonblank environment key overrides Settings; blank values use the saved key.
    public static func resolvedAPIKey(environmentValue: String?, savedValue: String) -> String {
        if let override = environmentValue?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return override
        }
        return savedValue.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
