import Foundation

public struct SettingsServiceRequest: Codable, Sendable {
    public enum Action: String, Codable, Sendable { case list, get, set, add, remove, open, reset }
    public static let socketName = "settings-v1.sock"
    public static let maxInputBytes = 64 * 1024
    public let version: Int
    public let action: Action
    public let id: String?
    public let value: String?
    public let filter: String?
    public let sourceApp: String?
    public let fromStdin: Bool
    public let confirmDeletion: Bool

    public init(_ action: Action, id: String? = nil, value: String? = nil,
                sourceApp: String? = nil, filter: String? = nil, fromStdin: Bool = false, confirmDeletion: Bool = false) {
        self.version = 1
        self.filter = filter
        self.action = action
        self.id = id
        self.value = value
        self.sourceApp = sourceApp
        self.fromStdin = fromStdin
        self.confirmDeletion = confirmDeletion
    }
}

// The bundled client checks before consuming stdin. The app independently applies
// this policy to requests from any version of the client.
public enum NativeProviderSetting: String, CaseIterable, Sendable {
    case openAIKey = "openai_api_key"
    case anthropicKey = "anthropic_api_key"
    case geminiKey = "gemini_api_key"
    case openRouterKey = "openrouter_api_key"
    case customKey = "custom_llm_api_key"
    case customKeyCommand = "custom_llm_key_command"
    case customHeaders = "custom_llm_headers"
    case customEndpoint = "custom_llm_url"
    case customFormat = "custom_llm_format"
    case anthropicWorkspace = "anthropic_workspace_id"

    public var editInstruction: String {
        "Run muesli-cli settings open " + rawValue + " to change this in native Settings."
    }
}
