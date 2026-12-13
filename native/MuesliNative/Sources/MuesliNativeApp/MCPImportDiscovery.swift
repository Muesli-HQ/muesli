import Darwin
import Foundation
import MuesliCore

enum MCPImportSource: String, Identifiable {
    case codex = "Codex", claude = "Claude Code", remote = "Server URL"
    var id: Self { self }
}

struct MCPImportCandidate: Identifiable {
    let name: String
    var detail: String
    var definition: MCPServerDefinition?
    var unavailable: String?
    var id: String { name }
}

/// Discovery commands use argv directly. Only server names and destinations are shown in Settings.
struct MCPImportDiscovery {
    var environment = ProcessInfo.processInfo.environment
    var home = FileManager.default.homeDirectoryForCurrentUser
    var claudePath = ""

    func discover(_ source: MCPImportSource, project: URL?) async throws -> [MCPImportCandidate] {
        let directory = project ?? home
        switch source {
        case .codex:
            let data = try await run(.codex, ["mcp", "list", "--json"], in: directory)
            guard let rows = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                throw MCPConnectionError("Codex returned an unreadable server list.")
            }
            return rows.compactMap { row -> MCPImportCandidate? in
                guard let name = row["name"] as? String else { return nil }
                let definition = try? Self.codexDefinition(row, project: project)
                let issue: String?
                if row["enabled"] as? Bool == false { issue = "Disabled in Codex" }
                else if (row["auth_status"] as? String)?.replacingOccurrences(of: "_", with: "").lowercased() == "oauth" { issue = "Requires a separate sign-in" }
                else if definition == nil { issue = "Unsupported server configuration" }
                else { issue = nil }
                return .init(name: name, detail: definition?.destination ?? "", unavailable: issue)
            }.sorted { $0.name < $1.name }
        case .claude:
            // The CLI supplies the effective list, including approval and disabled states.
            // Its display text flattens argv. Recover the exact values from the scoped JSON.
            let data = try await run(.claude, ["mcp", "list"], in: directory)
            let configDir = environment["CLAUDE_CONFIG_DIR"].map { URL(fileURLWithPath: $0) } ?? home
            let config = try Self.jsonFile(configDir.appendingPathComponent(".claude.json"))
            let scopes = config["projects"] as? [String: [String: Any]]
            let local = scopes?[directory.path] ?? scopes?[directory.resolvingSymlinksInPath().path] ?? [:]
            let shared = try Self.jsonFile(directory.appendingPathComponent(".mcp.json"))
            var servers = config["mcpServers"] as? [String: Any] ?? [:]
            servers.merge(shared["mcpServers"] as? [String: Any] ?? [:]) { _, project in project }
            servers.merge(local["mcpServers"] as? [String: Any] ?? [:]) { _, local in local }
            return Self.claudeCandidates(list: String(decoding: data, as: UTF8.self), servers: servers, directory: directory)
        case .remote:
            return []
        }
    }

    static func claudeCandidates(list: String, servers: [String: Any], directory: URL) -> [MCPImportCandidate] {
        var candidates: [String: MCPImportCandidate] = [:]
        for line in list.components(separatedBy: .newlines) {
            guard let statusSeparator = line.range(of: " - ", options: .backwards),
                  let separator = line[..<statusSeparator.lowerBound].range(of: ": ") else { continue }
            let name = String(line[..<separator.lowerBound])
            let status = line[statusSeparator.upperBound...].lowercased()
            var candidate = MCPImportCandidate(name: name, detail: "")
            if status.contains("pending approval") || status.contains("disabled") {
                candidate.unavailable = "Approve or enable this server in Claude Code first."
            } else if status.contains("needs authentication") || status.contains("authentication required") {
                candidate.unavailable = "Requires a separate sign-in. Claude Code credentials cannot be imported."
            } else if let fields = servers[name] as? [String: Any] {
                do {
                    let definition = try Self.claudeDefinition(name: name, fields: fields, directory: directory)
                    candidate.definition = definition
                    candidate.detail = definition.destination
                } catch { candidate.unavailable = error.localizedDescription }
            } else {
                candidate.unavailable = "Managed by Claude. Add its published MCP URL separately."
            }
            candidates[name] = candidate
        }
        return candidates.values.sorted { $0.name < $1.name }
    }

    func definition(for candidate: MCPImportCandidate, source: MCPImportSource, project: URL?) async throws -> MCPServerDefinition {
        if let issue = candidate.unavailable { throw MCPConnectionError(issue) }
        if let definition = candidate.definition { return definition }
        guard source == .codex else { throw MCPConnectionError("Select an importable server.") }
        // list --json omits enabled_tools and disabled_tools. Fetch the full definition on selection.
        let data = try await run(.codex, ["mcp", "get", "--json", "--", candidate.name], in: project ?? home)
        guard let fields = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MCPConnectionError("Codex returned an unreadable server definition.")
        }
        let definition = try Self.codexDefinition(fields, project: project)
        guard fields["enabled"] as? Bool != false, definition.name == candidate.name else {
            throw MCPConnectionError("The Codex server changed. Reopen the importer.")
        }
        return definition
    }

    private static func codexDefinition(_ fields: [String: Any], project: URL?) throws -> MCPServerDefinition {
        var record = fields
        if let project, var transport = fields["transport"] as? [String: Any], transport["type"] as? String == "stdio" {
            let path = transport["cwd"] as? String ?? "."
            transport["cwd"] = URL(fileURLWithPath: path, isDirectory: true, relativeTo: project).standardizedFileURL.path
            record["transport"] = transport
        }
        return try MCPServerDefinition.parse(JSONSerialization.data(withJSONObject: record))
    }

    static func remote(name: String, url: String, bearerVariable: String = "") throws -> MCPServerDefinition {
        guard name.range(of: #"^[A-Za-z0-9_-]{1,100}$"#, options: .regularExpression) != nil else {
            throw MCPConnectionError("Use a connection name with letters, numbers, underscores or hyphens.")
        }
        var transport = ["type": "streamable_http", "url": url.trimmingCharacters(in: .whitespacesAndNewlines)]
        if !bearerVariable.isEmpty { transport["bearer_token_env_var"] = bearerVariable }
        return try MCPServerDefinition.parse(JSONSerialization.data(withJSONObject: ["name": name, "transport": transport]))
    }

    static func claudeDefinition(name: String, fields: [String: Any], directory: URL) throws -> MCPServerDefinition {
        guard fields["headersHelper"] == nil, fields["oauth"] == nil else { throw MCPConnectionError("Requires Claude-specific authentication.") }
        var transport: [String: Any] = [:]
        switch fields["type"] as? String ?? "stdio" {
        case "stdio":
            transport = ["type": "stdio", "cwd": directory.path]
            for key in ["command", "args", "env"] { transport[key] = fields[key] }
        case "streamable-http", "http":
            transport = ["type": "streamable_http"]
            transport["url"] = fields["url"]
            transport["http_headers"] = fields["headers"]
        default: throw MCPConnectionError("This transport is unsupported. Choose a stdio or Streamable HTTP server.")
        }
        return try MCPServerDefinition.parse(JSONSerialization.data(withJSONObject: ["name": name, "transport": transport, "claudeVariables": true]))
    }

    private static func jsonFile(_ url: URL) throws -> [String: Any] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let limit = 32 * 1024 * 1024
        guard let data = try handle.read(upToCount: limit + 1), data.count <= limit,
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MCPConnectionError("Claude Code’s configuration could not be read.")
        }
        return json
    }

    private func run(_ source: MCPImportSource, _ arguments: [String], in directory: URL) async throws -> Data {
        let paths = (environment["PATH"] ?? "").split(separator: ":").map(String.init).filter { $0.hasPrefix("/") }
            + [home.appendingPathComponent(".local/bin").path, "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
        let binary: URL?
        if source == .claude {
            binary = ClaudeCodeSummarizer.executableURL(configuredPath: claudePath)
        } else {
            let choices = paths.map { $0 + "/codex" } + ["/Applications/Codex.app/Contents/Resources/codex",
                "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex"]
            binary = choices.first(where: FileManager.default.isExecutableFile(atPath:)).map { URL(fileURLWithPath: $0) }
        }
        guard let binary else { throw MCPConnectionError("Couldn’t find the installed " + source.rawValue + " CLI.") }
        let process = Process(), pipe = Pipe()
        process.executableURL = binary
        process.currentDirectoryURL = directory
        process.arguments = arguments
        var env = environment
        env["PATH"] = paths.joined(separator: ":")
        env["NO_COLOR"] = "1"
        process.environment = env
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        let reader = pipe.fileHandleForReading
        defer { try? reader.close() }
        let fd = reader.fileDescriptor
        guard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) == 0 else { throw POSIXError(.EIO) }
        try Task.checkCancellation()
        try process.run()
        defer { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
        let deadline = ContinuousClock.now + .seconds(45)
        var output = Data(), buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw MCPConnectionError(source.rawValue + " discovery timed out.") }
            let count = read(fd, &buffer, buffer.count)
            if count > 0 {
                guard output.count + count <= 4_000_000 else { throw MCPConnectionError("The server list is too large.") }
                output.append(contentsOf: buffer.prefix(count))
            } else if count == 0 && !process.isRunning {
                break
            } else if count < 0 && errno != EAGAIN && errno != EINTR {
                throw POSIXError(.EIO)
            } else {
                try await Task.sleep(for: .milliseconds(25))
            }
        }
        guard process.terminationStatus == 0 else {
            throw MCPConnectionError(source.rawValue + " could not read the MCP configuration for this folder.")
        }
        return output
    }
}
