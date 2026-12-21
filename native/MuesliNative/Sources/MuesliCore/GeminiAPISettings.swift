import Foundation

public enum GeminiAPISettings {
    public static let defaultTextModel = "gemini-helium"
    public static let defaultTranscriptionModel = "gemini-transcribe-1"
    public static let minimumThinkingMaxOutputTokens = 32_768
    public static let modelsBaseURL = URL(string: "https://generativelanguage.googleapis.com/v1beta/models")!
    public static let interactionsURL = URL(string: "https://generativelanguage.googleapis.com/v1beta/interactions")!
    public static let filesUploadURL = URL(string: "https://generativelanguage.googleapis.com/upload/v1beta/files")!
    public static let filesBaseURL = URL(string: "https://generativelanguage.googleapis.com/v1beta/files")!
    public static let apiKeyHeader = "x-goog-api-key"
    public static let interactionsRevisionHeader = "Api-Revision"
    public static let interactionsRevision = "2026-05-20"

    /// A nonblank `GEMINI_API_KEY` environment value overrides Settings; blank values use the saved key.
    public static func resolvedAPIKey(environmentValue: String?, savedValue: String) -> String {
        if let override = environmentValue?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return override
        }
        return savedValue.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Normalizes a user-configured Gemini model ID, stripping an accidental `models/` prefix.
    public static func normalizedModel(_ model: String, default fallback: String = defaultTextModel) -> String {
        var trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("models/") {
            trimmed = String(trimmed.dropFirst("models/".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed.isEmpty ? fallback : trimmed
    }

    public static func isDedicatedTranscriptionModel(_ model: String) -> Bool {
        normalizedModel(model, default: "").lowercased().contains("-transcribe")
    }

    public static func generateContentURL(model: String) -> URL? {
        let normalized = normalizedModel(model, default: "")
        guard !normalized.isEmpty else { return nil }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        guard let encoded = normalized.addingPercentEncoding(withAllowedCharacters: allowed),
              !encoded.isEmpty else {
            return nil
        }
        return URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(encoded):generateContent")
    }

    public static func transcriptionEndpointURL(model: String) -> URL? {
        let normalized = normalizedModel(model, default: "")
        guard !normalized.isEmpty else { return nil }
        if isDedicatedTranscriptionModel(normalized) {
            return interactionsURL
        }
        return generateContentURL(model: normalized)
    }

    public static func modelsListURL() -> URL {
        URL(string: "https://generativelanguage.googleapis.com/v1beta/models?pageSize=1")!
    }
}
