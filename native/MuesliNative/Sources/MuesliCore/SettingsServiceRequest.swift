import Foundation

public struct SettingsServiceRequest: Codable, Sendable {
    public enum Action: String, Codable, Sendable { case list, get, set, add, remove, open }
    public static let socketName = "settings-v1.sock"
    public static let maxInputBytes = 64 * 1024
    public let version: Int
    public let action: Action
    public let id: String?
    public let value: String?
    public let sourceApp: String?
    public let fromStdin: Bool
    public let confirmDeletion: Bool

    public init(_ action: Action, id: String? = nil, value: String? = nil,
                sourceApp: String? = nil, fromStdin: Bool = false, confirmDeletion: Bool = false) {
        self.version = 1
        self.action = action
        self.id = id
        self.value = value
        self.sourceApp = sourceApp
        self.fromStdin = fromStdin
        self.confirmDeletion = confirmDeletion
    }
}
