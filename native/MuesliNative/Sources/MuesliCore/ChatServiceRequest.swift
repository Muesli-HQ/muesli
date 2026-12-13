import Darwin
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

/// Each exchange has its own deadline, so a healthy long-running watch can keep polling.
package enum ChatServiceReplyReader {
    package static func read(from fd: Int32, timeout: TimeInterval = 30) throws -> Data {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        while response.last != 10 {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw POSIXError(.ETIMEDOUT) }
            let ready = poll(&descriptor, 1, Int32(ceil(remaining * 1000)))
            if ready < 0 && errno == EINTR { continue }
            guard ready != 0 else { throw POSIXError(.ETIMEDOUT) }
            guard ready > 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let count = recv(fd, &buffer, buffer.count, MSG_DONTWAIT)
            if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard count > 0 else { throw POSIXError(.ECONNRESET) }
            guard response.count + count <= 2_000_000 else { throw POSIXError(.EMSGSIZE) }
            response.append(contentsOf: buffer.prefix(count))
        }
        return response
    }
}
