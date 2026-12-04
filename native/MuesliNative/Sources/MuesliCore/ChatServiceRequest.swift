import Foundation

public struct ChatServiceRequest: Codable, Sendable {
    public enum Action: String, Codable, Sendable { case ask, follow, status, stop, steer }
    public let version: Int
    public let action: Action
    public let threadID: UUID?
    public let turnID: UUID?
    public let attemptID: UUID?
    public let message: String?
    public let mcpServer: String?
    public let meetingIDs: [Int64]?
    public init(_ action: Action, threadID: UUID? = nil, turnID: UUID? = nil, attemptID: UUID? = nil,
                message: String? = nil, meetingIDs: [Int64]? = nil, mcpServer: String? = nil) {
        version = 1
        self.action = action
        self.threadID = threadID
        self.turnID = turnID
        self.attemptID = attemptID
        self.message = message
        self.meetingIDs = meetingIDs
        self.mcpServer = mcpServer
    }
}
