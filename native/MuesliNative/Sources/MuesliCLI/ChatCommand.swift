import ArgumentParser
import Darwin
import Foundation
import MuesliCore
import Security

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
    let socketPath: String
    let hostRequirement: SecRequirement
    init() throws {
        guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else { throw CLIError.invalidInput("Use the app’s bundled muesli-cli.") }
        let app = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        var code: SecStaticCode?, requirement: SecRequirement?
        guard let bundle = Bundle(url: app), let name = bundle.object(forInfoDictionaryKey: "MuesliSupportDirectoryName") as? String,
              SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecCodeCopyDesignatedRequirement(code, [], &requirement) == errSecSuccess, let requirement else {
            throw CLIError.invalidInput("Use the running app’s bundled muesli-cli.")
        }
        hostRequirement = requirement
        socketPath = MuesliPaths.defaultSupportDirectoryURL(appName: name).appendingPathComponent("chat-v1.sock").path
    }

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
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        defer { close(fd) }
        var noSignal: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let path = Array(socketPath.utf8CString)
        guard path.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw POSIXError(.ENAMETOOLONG) }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.map { UInt8(bitPattern: $0) }) }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else { throw CLIError.invalidInput("Open this muesli app lane to use chat.") }
        var token = audit_token_t()
        var length = socklen_t(MemoryLayout<audit_token_t>.size)
        var peer: SecCode?
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &length) == 0,
              SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit: withUnsafeBytes(of: &token) { Data($0) }] as CFDictionary, [], &peer) == errSecSuccess,
              let peer, SecCodeCheckValidity(peer, [], hostRequirement) == errSecSuccess else { throw CLIError.invalidInput("Chat host signature does not match this app.") }
        var sendTimeout = timeval(tv_sec: 30, tv_usec: 0)
        guard setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &sendTimeout, socklen_t(MemoryLayout<timeval>.size)) == 0 else { throw POSIXError(.EIO) }
        let data = try JSONEncoder().encode(request) + Data([10])
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw POSIXError(.EIO) }
                offset += count
            }
        }
        let response: Data
        do { response = try ChatServiceReplyReader.read(from: fd) }
        catch let error as POSIXError where error.code == .ETIMEDOUT {
            throw CLIError.invalidInput("The muesli app didn’t reply within 30 seconds. Check the turn in the app before retrying.")
        } catch { throw CLIError.invalidInput("Chat service disconnected or returned an oversized response.") }
        struct Reply: Decodable { let status: ChatTurnStatus?; let error: String? }
        let reply = try JSONDecoder().decode(Reply.self, from: response)
        guard let status = reply.status else { throw CLIError.invalidInput(reply.error ?? "Invalid chat reply.") }
        return status
    }
}
