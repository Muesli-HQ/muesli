import Foundation

public struct ChatServiceError: LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// Metadata-only events, numbered in execution order within one attempt.
public struct ChatTurnEvent: Codable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case phase, toolStarted, toolFinished, steeringReceived, steeringApplied, checkpoint
    }
    public let sequence: Int
    public let kind: Kind
    public let label: String
    public init(sequence: Int, kind: Kind, label: String) {
        self.sequence = sequence
        self.kind = kind
        self.label = label
    }
}

/// Client-facing snapshot. Bookmarks, provider replay items and private draft state never cross IPC.
public struct ChatTurnStatus: Codable, Sendable {
    public let threadID: UUID
    public let turnID: UUID
    public let attemptID: UUID?
    public let state: MeetingChatTurnState
    public let phase: String?
    public let events: [ChatTurnEvent]
    public let partialAnswer: String?
    public let answer: String?
    public let citations: [MeetingChatCitation]
    public let error: String?
    public init(_ turn: MeetingChatTurn, phase: String? = nil, events: [ChatTurnEvent] = [], partialAnswer: String? = nil) {
        threadID = turn.sessionID
        turnID = turn.id
        attemptID = turn.attemptID
        state = turn.state
        self.phase = phase
        self.events = events
        self.partialAnswer = partialAnswer
        answer = turn.originalAnswer
        citations = turn.citations
        error = turn.error
    }
}
