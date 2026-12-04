import Darwin
import Foundation
import Logging
import MCP
import System

/// Pull one newline-delimited frame when the SDK is ready to decode it. The only
/// read-ahead is the remainder of the most recent pipe read.
actor MCPBoundedStdio: Transport {
    nonisolated let logger = Logger(label: "muesli.mcp.stdio", factory: { _ in SwiftLogNoOpLogHandler() })
    private let input: FileDescriptor
    private let output: FileDescriptor
    private let limit: Int
    private let didFail: @Sendable (Error) -> Void
    private var connected = false
    private var remainder = Data()
    private var writing = false

    init(input: FileDescriptor, output: FileDescriptor, limit: Int, didFail: @escaping @Sendable (Error) -> Void) {
        self.input = input
        self.output = output
        self.limit = limit
        self.didFail = didFail
    }

    func connect() throws {
        for descriptor in [input, output] {
            let flags = fcntl(descriptor.rawValue, F_GETFL)
            guard flags >= 0, fcntl(descriptor.rawValue, F_SETFL, flags | O_NONBLOCK) == 0 else {
                throw Errno(rawValue: errno)
            }
        }
        connected = true
    }

    func disconnect() { connected = false }

    func receive() -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream(unfolding: { try await self.nextFrame() })
    }

    private func nextFrame() async throws -> Data? {
        var frame = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        do {
            while connected {
                try Task.checkCancellation()
                if remainder.isEmpty {
                    do {
                        let count = try buffer.withUnsafeMutableBytes { try input.read(into: $0) }
                        guard count > 0 else { throw MCPConnectionError("The MCP server closed its output.") }
                        remainder = Data(buffer.prefix(count))
                    } catch Errno.resourceTemporarilyUnavailable {
                        try await Task.sleep(for: .milliseconds(10))
                        continue
                    } catch Errno.interrupted { continue }
                }
                let newline = remainder.firstIndex(of: 10)
                let part = remainder[..<(newline ?? remainder.endIndex)]
                guard part.count <= limit - frame.count else { throw URLError(.dataLengthExceedsMaximum) }
                frame.append(part)
                if let newline {
                    remainder = remainder.suffix(from: newline + 1)
                    if !frame.isEmpty { return frame }
                } else {
                    remainder.removeAll()
                }
            }
            return nil
        } catch {
            if connected && !Task.isCancelled { didFail(error) }
            throw error
        }
    }

    func send(_ message: Data) async throws {
        // A suspended partial write still owns the frame until its delimiter.
        while writing && connected { try await Task.sleep(for: .milliseconds(10)) }
        writing = true
        defer { writing = false }
        var bytes = message
        bytes.append(10)
        while !bytes.isEmpty {
            try Task.checkCancellation()
            guard connected else { throw Errno(rawValue: ENOTCONN) }
            do {
                let count = try bytes.withUnsafeBytes { try output.write($0) }
                bytes = bytes.dropFirst(count)
            } catch Errno.resourceTemporarilyUnavailable {
                try await Task.sleep(for: .milliseconds(10))
            } catch Errno.interrupted { continue }
        }
    }
}
