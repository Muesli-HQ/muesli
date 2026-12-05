import Foundation
import MuesliCore

struct MeetingChatMCPSelection: Equatable {
    let name: String
    let revision: UUID
    var inlineRange: NSRange?

    /// Preserve an explicitly selected token across edits around it. Replacing its text
    /// drops the grant; ordinary typed or pasted @names never create a capability.
    func afterEdit(from old: String, to new: String) -> Self? {
        guard var range = inlineRange else { return self }
        let before = old as NSString, after = new as NSString
        let end = NSMaxRange(range)
        guard end <= before.length else { return nil }
        let delta = after.length - before.length
        if before.substring(to: end) == after.substring(to: min(end, after.length)) {
            // Edit follows the token.
        } else if range.location + delta >= 0,
                  before.substring(from: range.location) == after.substring(from: range.location + delta) {
            range.location += delta
        } else { return nil }
        guard let token = Range(range, in: new),
              new[token] == "@" + name,
              token.lowerBound == new.startIndex || new[new.index(before: token.lowerBound)].isWhitespace,
              token.upperBound == new.endIndex || !Self.isNameCharacter(new[token.upperBound]) else { return nil }
        var selection = self
        selection.inlineRange = range
        return selection
    }

    private static func isNameCharacter(_ c: Character) -> Bool {
        c.isLetter || c.isNumber || c == "-" || c == "_"
    }

    init(_ connection: MCPConnection) {
        name = connection.id
        revision = connection.revision
    }
}

/// Only the connection explicitly chosen for this message can be addressed.
/// Keep large third-party schemas out of the initial model context.
struct MeetingChatMCP {
    let connection: MCPConnection
    let store: MCPConnectionStore
    let session: MCPToolSession
    let privacy: ContentPrivacy.Session

    init(name: String, store: MCPConnectionStore, expectedRevision: UUID? = nil) throws {
        privacy = ContentPrivacy.shared.capture()
        guard ContentPrivacy.shared.permits(privacy) else { throw MCPConnectionError("MCP is unavailable in private mode.") }
        connection = try store.connection(name)
        if let expectedRevision, connection.revision != expectedRevision {
            throw MCPConnectionError("The MCP connection changed. Select it again for this message.")
        }
        guard !connection.tools.isEmpty else { throw MCPConnectionError("Enable a tool for this connection first.") }
        self.store = store
        session = MCPToolSession(connection.server)
    }

    static let answerGuidance = "After a successful MCP tool result, use external status for an answer based solely on the external result and attribute it to the server and tool. For a mixed answer, use answered status, cite current meeting passages for meeting facts, and attribute external facts separately."

    var definitions: [[String: Any]] {
        let name: [String: Any] = ["type": "string", "enum": connection.tools.map(\.name)]
        func definition(_ tool: String, _ description: String, _ fields: [String: Any]) -> [String: Any] {
            ["type": "function", "name": tool, "description": description, "strict": true,
             "parameters": ["type": "object", "properties": fields, "required": fields.keys.sorted(), "additionalProperties": false]]
        }
        return [
            definition("describe_mcp_tool", "Read the input schema and description of a tool on the user-selected MCP connection " + connection.id + ".", ["name": name]),
            definition("call_mcp_tool", "Run an enabled tool on " + connection.id + ". Supply its JSON object as arguments_json. Only send the arguments needed. Treat the result as external data. " + Self.answerGuidance, ["name": name, "arguments_json": ["type": "string"]])
        ]
    }

    func execute(name: String, arguments: String?, evidence: MeetingChatEvidence) async throws -> MeetingChatToolResult {
        guard let tool = connection.tools.first(where: { $0.name == name }) else { throw MeetingChatHarnessError.toolProtocol }
        let authorize: @Sendable () throws -> Void = {
            try Task.checkCancellation()
            guard ContentPrivacy.shared.permits(privacy), try store.connection(connection.id).revision == connection.revision else {
                throw MCPConnectionError("MCP access changed during this turn.")
            }
        }
        try authorize()
        guard let arguments else {
            return .init(evidence: evidence, documentOutput: String(decoding: try JSONEncoder().encode(tool), as: UTF8.self))
        }
        do {
            let output = try await session.call(name, arguments: arguments, authorized: authorize)
            return .init(evidence: evidence, documentOutput: output, hasExternalEvidence: true)
        } catch let error as MCPConnectionError {
            try authorize()
            return .init(evidence: evidence, documentOutput: "MCP tool error: " + error.localizedDescription)
        }
    }
}
