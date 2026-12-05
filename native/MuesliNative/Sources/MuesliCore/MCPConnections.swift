import Darwin
import Foundation

public struct MCPConnectionError: LocalizedError {
    public let errorDescription: String?
    public init(_ message: String) { errorDescription = message }
}

/// The JSON contract of `codex mcp get NAME --json`. Configuration is private
/// to the lane. Only the server name and granted tool schemas reach the model.
public struct MCPServerDefinition: Codable, Equatable, Sendable {
    public struct Transport: Codable, Equatable, Sendable {
        public let type: String
        public let command: String?
        public let args: [String]?
        public let cwd: String?
        let env: [String: String]?
        let env_vars: [String]?
        public let url: String?
        let http_headers: [String: String]?
        let env_http_headers: [String: String]?
        let bearer_token_env_var: String?
    }
    public let name: String
    public let transport: Transport
    let claudeVariables: Bool?
    let enabled_tools: [String]?
    let disabled_tools: [String]?

    public func permits(_ name: String) -> Bool {
        (enabled_tools?.contains(name) ?? true) && !(disabled_tools?.contains(name) ?? false)
    }

    public var destination: String {
        transport.command ?? transport.url.flatMap { URL(string: $0)?.host } ?? name
    }

    public static func parse(_ data: Data) throws -> Self {
        guard data.count <= 256_000, let server = try? JSONDecoder().decode(Self.self, from: data),
              validName(server.name)
        else { throw MCPConnectionError("Use a server definition with a valid connection name and transport.") }
        let t = server.transport
        switch t.type {
        case "stdio":
            guard let command = t.command, !command.isEmpty,
                  t.cwd.map({ $0.hasPrefix("/") }) ?? true else {
                throw MCPConnectionError("A stdio server needs an executable and an absolute working directory if specified.")
            }
        case "streamable_http":
            guard let raw = t.url, validEndpoint(raw) || (server.claudeVariables == true && raw.contains("${"))
            else { throw MCPConnectionError("Use HTTPS or a loopback HTTP MCP endpoint.") }
        default: throw MCPConnectionError("Supported MCP transports are stdio and streamable_http.")
        }
        return server
    }

    fileprivate static func validName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 100 && name.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || [45,95].contains($0)
        }
    }

    private static func validEndpoint(_ raw: String) -> Bool {
        guard let url = URL(string: raw), let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil else { return false }
        return url.scheme == "https" || (url.scheme == "http" && ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host))
    }

    /// Claude substitutes environment references in the server configuration. Keep references on disk
    /// and resolve them in the process opening the connection, including after credentials rotate.
    func resolvedTransport(environment: [String: String]) throws -> Transport {
        let t = transport
        guard claudeVariables == true else { return t }
        func expand(_ input: String) throws -> String {
            var rest = input[...], value = ""
            while let start = rest.range(of: "${") {
                value += rest[..<start.lowerBound]
                let tail = rest[start.upperBound...]
                guard let end = tail.firstIndex(of: "}") else { throw MCPConnectionError("Invalid Claude environment reference.") }
                let parts = String(tail[..<end]).components(separatedBy: ":-")
                let name = parts[0]
                guard !name.isEmpty, name.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 95 }) else {
                    throw MCPConnectionError("Invalid Claude environment variable name.")
                }
                let configured = environment[name]
                if let configured, !configured.isEmpty || parts.count == 1 { value += configured }
                else if parts.count > 1 { value += parts.dropFirst().joined(separator: ":-") }
                else { throw MCPConnectionError("Set " + name + " in the environment that opens this connection.") }
                rest = tail[tail.index(after: end)...]
            }
            return value + rest
        }
        let url = try t.url.map(expand)
        if let url, !Self.validEndpoint(url) { throw MCPConnectionError("The resolved MCP URL must use HTTPS or loopback HTTP.") }
        return try Transport(type: t.type, command: t.command.map(expand), args: t.args?.map(expand), cwd: t.cwd,
            env: t.env?.mapValues(expand), env_vars: t.env_vars, url: url,
            http_headers: t.http_headers?.mapValues(expand), env_http_headers: t.env_http_headers,
            bearer_token_env_var: t.bearer_token_env_var)
    }

}

public struct MCPToolInfo: Codable, Equatable, Sendable, Identifiable {
    public var id: String { name }
    public let name: String
    public let description: String
    public let schema: String
}

public struct MCPConnection: Codable, Equatable, Sendable, Identifiable {
    public var id: String { server.name }
    public let server: MCPServerDefinition
    public fileprivate(set) var revision: UUID
    public fileprivate(set) var tools: [MCPToolInfo]
}

public struct MCPConnectionStore: Sendable {
    private let directory: URL
    public init(supportDirectory: URL) {
        directory = supportDirectory.appendingPathComponent("MCP", isDirectory: true)
    }

    public func list() throws -> [MCPConnection] {
        try inventory().connections
    }

    public func inventory() throws -> (connections: [MCPConnection], unreadable: [String]) {
        var connections = [MCPConnection](), unreadable = [String]()
        let files: [URL]
        do { files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) }
        catch CocoaError.fileReadNoSuchFile { return ([], []) }
        for url in files where url.pathExtension == "json" {
            let name = url.deletingPathExtension().lastPathComponent
            guard MCPServerDefinition.validName(name) else { continue }
            do { connections.append(try read(name)) }
            catch CocoaError.fileReadNoSuchFile { continue }
            catch { unreadable.append(name) }
        }
        return (connections.sorted { $0.id < $1.id }, unreadable.sorted())
    }

    private func read(_ name: String) throws -> MCPConnection {
        let item = try JSONDecoder().decode(MCPConnection.self, from: Data(contentsOf: file(name)))
        guard item.id == name else { throw MCPConnectionError("The saved connection name does not match its file.") }
        return item
    }

    public func connection(_ name: String) throws -> MCPConnection {
        guard MCPServerDefinition.validName(name) else { throw MCPConnectionError("Unknown MCP connection.") }
        do { return try read(name) }
        catch CocoaError.fileReadNoSuchFile { throw MCPConnectionError("Unknown MCP connection.") }
        catch { throw MCPConnectionError("Couldn’t read this connection. Remove it and import it again.") }
    }

    public func removeUnreadable(_ name: String) throws {
        try locked {
            guard MCPServerDefinition.validName(name), try inventory().unreadable.contains(name) else {
                throw MCPConnectionError("The connection changed. Refresh and try again.")
            }
            // Manifests are individual files. Never recursively remove a directory at this path.
            guard unlink(file(name).path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
    }

    public func add(_ definition: MCPServerDefinition) throws {
        guard MCPServerDefinition.validName(definition.name) else { throw MCPConnectionError("Invalid MCP connection name.") }
        try locked {
            let saved = try inventory()
            guard !(saved.connections.map(\.id) + saved.unreadable).contains(where: { $0.caseInsensitiveCompare(definition.name) == .orderedSame }) else {
                throw MCPConnectionError("This connection already exists. Remove it before importing a replacement.")
            }
            try write(.init(server: definition, revision: UUID(), tools: []))
        }
    }

    /// Compare and swap against the manifest that the user inspected.
    @discardableResult
    public func setTools(_ tools: [MCPToolInfo], for item: MCPConnection) throws -> MCPConnection {
        try locked {
            var current = try connection(item.id)
            guard current.revision == item.revision else { throw MCPConnectionError("The connection changed. Refresh and try again.") }
            guard tools.count <= 64, Set(tools.map(\.name)).count == tools.count,
                  tools.allSatisfy({ current.server.permits($0.name) }) else { throw MCPConnectionError("Invalid MCP tool selection.") }
            current.tools = tools.sorted { $0.name < $1.name }
            current.revision = UUID()
            try write(current)
            return current
        }
    }

    public func remove(_ item: MCPConnection) throws {
        try locked {
            guard try connection(item.id).revision == item.revision else { throw MCPConnectionError("The connection changed. Refresh and try again.") }
            try FileManager.default.removeItem(at: file(item.id))
        }
    }

    private func file(_ name: String) -> URL { directory.appendingPathComponent(name + ".json") }
    private func write(_ item: MCPConnection) throws {
        let path = file(item.id)
        try JSONEncoder().encode(item).write(to: path, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
    }
    private func locked<T>(_ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = open(directory.appendingPathComponent(".lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(.EACCES) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw POSIXError(.EAGAIN) }
        try Task.checkCancellation()
        return try body()
    }
}
