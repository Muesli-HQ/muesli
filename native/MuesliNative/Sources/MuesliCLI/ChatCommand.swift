import ArgumentParser
import Foundation
import MuesliCore

private func chatIdentifier(_ value: String) throws -> UUID {
    guard let id = UUID(uuidString: value) else { throw ValidationError("Expected a UUID.") }
    return id
}

struct ChatCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "chat", abstract: "Use the running app's Chat harness.",
        subcommands: [Ask.self, Follow.self, Active.self, Watch.self, Steer.self, Stop.self])
    struct Ask: ParsableCommand {
        @Argument var question: String
        @Option(name: .long, help: "Limit to these meeting IDs. Repeat for multiple meetings.") var meeting: [Int64] = []
        @Option(help: "Allow this configured MCP connection for this message.") var mcp: String?
        @Flag var jsonl = false
        func run() throws {
            try ChatConnection().start(.init(.ask, message: question, meetingIDs: meeting.isEmpty ? nil : meeting, mcpServer: mcp), watch: jsonl)
        }
    }
    struct Follow: ParsableCommand {
        @Argument(transform: chatIdentifier) var thread: UUID
        @Argument var question: String
        @Option(help: "Allow this configured MCP connection for this message.") var mcp: String?
        @Flag var jsonl = false
        func run() throws { try ChatConnection().start(.init(.follow, threadID: thread, message: question, mcpServer: mcp), watch: jsonl) }
    }
    struct Active: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Show the app’s active turn and attempt IDs.")
        func run() throws { try ChatConnection().start(.init(.status), watch: false) }
    }
    struct Watch: ParsableCommand {
        @Argument(transform: chatIdentifier) var turn: UUID
        @Flag(help: "Emit newline-delimited snapshots (default).") var jsonl = false
        func run() throws { try ChatConnection().start(.init(.status, turnID: turn), watch: true) }
    }
    struct Steer: ParsableCommand {
        @Argument(transform: chatIdentifier) var turn: UUID
        @Option(transform: chatIdentifier) var attempt: UUID
        @Argument var message: String
        func run() throws { try ChatConnection().start(.init(.steer, turnID: turn, attemptID: attempt, message: message), watch: false) }
    }
    struct Stop: ParsableCommand {
        @Argument(transform: chatIdentifier) var turn: UUID
        @Option(transform: chatIdentifier) var attempt: UUID
        func run() throws { try ChatConnection().start(.init(.stop, turnID: turn, attemptID: attempt), watch: false) }
    }
}

private struct ChatConnection {
    let connection: AppServiceConnection

    init() throws { connection = try AppServiceConnection(socketName: "chat-v1.sock") }

    func start(_ request: ChatServiceRequest, watch: Bool) throws {
        var status = try exchange(request)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var previous: Data?
        let attempt = status.attemptID
        while true {
            guard attempt == status.attemptID else { throw CLIError.invalidInput("This attempt was replaced.") }
            let bytes = try encoder.encode(status)
            if bytes != previous {
                FileHandle.standardOutput.write(bytes + Data([10]))
                previous = bytes
            }
            guard watch, status.state.isPending else { return }
            Thread.sleep(forTimeInterval: 0.35)
            status = try exchange(.init(.status, turnID: status.turnID))
        }
    }

    private func exchange(_ request: ChatServiceRequest) throws -> ChatTurnStatus {
        let response = try connection.exchange(request)
        struct Reply: Decodable { let status: ChatTurnStatus?; let error: String? }
        let reply = try JSONDecoder().decode(Reply.self, from: response)
        guard let status = reply.status else { throw CLIError.invalidInput(reply.error ?? "Invalid chat reply.") }
        return status
    }
}
