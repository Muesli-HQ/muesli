import Darwin
import Foundation
import MCP
import System

/// One connection per inspection or chat attempt. No child process or server
/// instructions are shared between unrelated conversations.
public actor MCPToolSession {
    private let definition: MCPServerDefinition
    private let client = Client(name: "muesli", version: "1")
    private var process: Process?
    private var handles: [FileHandle] = []
    private var connecting = false
    private var connected = false
    private var closed = false

    // Allow JSON escaping and protocol metadata in addition to the decoded text.
    static let toolWireLimit = 256 * 1024
    static let catalogWireLimit = 36 * 1024 * 1024
    private let wireLimit: Int
    private var transportFailure: MCPConnectionError?

    public init(_ definition: MCPServerDefinition) {
        self.definition = definition
        self.wireLimit = Self.toolWireLimit
    }

    init(_ definition: MCPServerDefinition, wireLimit: Int) {
        self.definition = definition
        self.wireLimit = wireLimit
    }

    public static func inspect(_ definition: MCPServerDefinition) async throws -> [MCPToolInfo] {
        let session = MCPToolSession(definition, wireLimit: catalogWireLimit)
        do {
            let tools = try await session.discover()
            await session.close()
            return tools
        } catch {
            await session.close()
            throw error
        }
    }

    private func discover() async throws -> [MCPToolInfo] {
        try await bounded {
            var result: [MCPToolInfo] = []
            var cursor: String?
            var seen = Set<String>()
            var names = Set<String>()
            repeat {
                let page = try await self.client.listTools(cursor: cursor)
                for tool in page.tools where self.definition.permits(tool.name) {
                    let schema = try JSONEncoder().encode(tool.inputSchema)
                    guard schema.count <= 32_000, !tool.name.isEmpty, tool.name.utf8.count <= 128 else { continue }
                    guard names.insert(tool.name).inserted else { throw MCPConnectionError("The MCP catalog contains duplicate tool names.") }
                    result.append(.init(name: tool.name, description: String((tool.description ?? "").prefix(500)), schema: String(decoding: schema, as: UTF8.self)))
                }
                cursor = page.nextCursor
                if let cursor, !seen.insert(cursor).inserted { throw MCPConnectionError("MCP server repeated a tool page.") }
                guard result.count <= 1024, seen.count <= 64 else { throw MCPConnectionError("The MCP tool catalog is too large.") }
            } while cursor != nil
            return result.sorted { $0.name < $1.name }
        }
    }

    public func call(_ name: String, arguments: String, authorized: @Sendable () throws -> Void) async throws -> String {
        guard arguments.utf8.count <= 4096, let values = try? JSONDecoder().decode([String: Value].self, from: Data(arguments.utf8)) else {
            throw MCPConnectionError("Tool arguments must be a JSON object.")
        }
        try authorized()
        return try await bounded {
            try authorized()
            let result = try await self.client.callTool(name: name, arguments: values)
            try authorized()
            guard result.isError != true else { throw MCPConnectionError("The MCP tool returned an error.") }
            let texts = result.content.compactMap { item -> String? in
                if case .text(let text, _, _) = item { return text }
                return nil
            }
            guard !texts.isEmpty else { throw MCPConnectionError("The MCP tool returned no text content.") }
            let text = texts.joined(separator: "\n")
            guard text.utf8.count <= 24_000 else { throw MCPConnectionError("The MCP result exceeds the chat limit. Narrow the tool request.") }
            return text
        }
    }

    private func bounded<T>(_ operation: () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        guard !closed else { throw MCPConnectionError("The MCP connection has closed.") }
        let deadline = Task {
            try await Task.sleep(for: .seconds(30))
            await close()
        }
        defer { deadline.cancel() }
        return try await withTaskCancellationHandler {
            do {
                if !connected {
                    guard !connecting else { throw MCPConnectionError("This MCP connection is still starting.") }
                    connecting = true
                    defer { connecting = false }
                    do {
                        let transport = try makeTransport()
                        let info = try await client.connect(transport: transport)
                        guard !closed else { throw MCPConnectionError("MCP connection timed out or closed.") }
                        guard info.capabilities.tools != nil else { throw MCPConnectionError("This MCP server does not offer tools.") }
                        connected = true
                    } catch {
                        let failure = transportFailure ?? error as? MCPConnectionError ?? MCPConnectionError(closed
                            ? "MCP connection timed out or closed."
                            : "Couldn’t start the MCP connection. Check the server and its credentials.")
                        await close()
                        throw failure
                    }
                }
                try Task.checkCancellation()
                return try await operation()
            } catch {
                try Task.checkCancellation()
                if let transportFailure { throw transportFailure }
                if let error = error as? MCPConnectionError { throw error }
                throw MCPConnectionError(closed ? "MCP connection timed out or closed." : "MCP request failed. Check the server, its credentials, and its tool arguments.")
            }
        } onCancel: {
            Task { await self.close() }
        }
    }

    private func makeTransport() throws -> any Transport {
        let environment = ProcessInfo.processInfo.environment
        let t = try definition.resolvedTransport(environment: environment)
        func variable(_ key: String) throws -> String {
            guard let value = environment[key], !value.isEmpty else {
                throw MCPConnectionError("The MCP server requires environment variable " + key + " in the process opening it.")
            }
            return value
        }
        if t.type == "streamable_http", let raw = t.url, let url = URL(string: raw) {
            var headers = t.http_headers ?? [:]
            for (header, key) in t.env_http_headers ?? [:] { headers[header] = try variable(key) }
            if let key = t.bearer_token_env_var { headers["Authorization"] = "Bearer " + (try variable(key)) }
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [MCPOriginBoundHTTP.self]
            config.httpShouldSetCookies = false
            config.urlCredentialStorage = nil
            config.timeoutIntervalForResource = 30
            let policy = MCPHTTPResponsePolicy(limit: wireLimit) { [weak self] in
                Task { await self?.transportDidFail(URLError(.dataLengthExceedsMaximum)) }
            }
            // Chat and catalog inspection consume request-scoped POST replies (JSON or SSE).
            // They have no consumer for unsolicited events from a long-lived GET listener.
            return HTTPClientTransport(endpoint: url, configuration: config, streaming: false, requestModifier: { request in
                var request = request
                for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
                return policy.attach(to: request)
            })
        }
        guard let command = t.command else { throw MCPConnectionError("Missing MCP server command.") }
        var env = environment.filter { ["PATH","HOME","USER","TMPDIR","LANG"].contains($0.key) }
        let paths = [env["PATH"] ?? "", "/opt/homebrew/bin", "/usr/local/bin", FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin").path]
        env["PATH"] = paths.joined(separator: ":")
        for key in t.env_vars ?? [] { env[key] = try variable(key) }
        env.merge(t.env ?? [:]) { _, imported in imported }
        let cwd = t.cwd.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.homeDirectoryForCurrentUser
        let executable: URL?
        if command.contains("/") {
            executable = URL(fileURLWithPath: command, relativeTo: cwd).absoluteURL
        } else {
            executable = (env["PATH"] ?? "").split(separator: ":").filter { $0.hasPrefix("/") }
                .map { URL(fileURLWithPath: String($0)).appendingPathComponent(command) }
                .first { FileManager.default.isExecutableFile(atPath: $0.path) }
        }
        guard let executable, FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw MCPConnectionError("MCP executable unavailable. Import an absolute executable path.")
        }
        let child = Process(), input = Pipe(), output = Pipe()
        child.executableURL = executable
        child.currentDirectoryURL = cwd
        child.arguments = t.args ?? []
        child.environment = env
        child.standardInput = input
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        let writer = input.fileHandleForWriting, reader = output.fileHandleForReading
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        try child.run()
        self.process = child
        self.handles = [reader, writer]
        return MCPBoundedStdio(input: FileDescriptor(rawValue: reader.fileDescriptor),
            output: FileDescriptor(rawValue: writer.fileDescriptor), limit: wireLimit) { [weak self] error in
            Task { await self?.transportDidFail(error) }
        }
    }

    private func transportDidFail(_ error: Error) async {
        guard !closed else { return }
        transportFailure = (error as? URLError)?.code == .dataLengthExceedsMaximum
            ? MCPConnectionError("The MCP response exceeded the connection limit.")
            : MCPConnectionError("The MCP server closed its output.")
        await close()
    }

    public func close() async {
        guard !closed else { return }
        closed = true
        if let child = process, child.isRunning { child.terminate() }
        await client.disconnect()
        for handle in handles { try? handle.close() }
        handles.removeAll()
        if let child = process, child.isRunning { kill(child.processIdentifier, SIGKILL) }
        process = nil
    }
}

/// URLProtocol properties stay local to URL loading and survive URLSession request copies.
final class MCPHTTPResponsePolicy: NSObject, Sendable {
    private static let key = "muesli.mcp.responsePolicy"
    let limit: Int
    let exceeded: @Sendable () -> Void

    init(limit: Int, exceeded: @escaping @Sendable () -> Void) {
        self.limit = limit
        self.exceeded = exceeded
    }

    func attach(to request: URLRequest) -> URLRequest {
        let copy = (request as NSURLRequest).mutableCopy() as! NSMutableURLRequest
        URLProtocol.setProperty(self, forKey: Self.key, in: copy)
        return copy as URLRequest
    }

    static func from(_ request: URLRequest) -> MCPHTTPResponsePolicy? {
        URLProtocol.property(forKey: key, in: request) as? MCPHTTPResponsePolicy
    }
}

/// The SDK accepts a URLSessionConfiguration but owns its session and delegate.
/// Forward only that session's HTTP traffic, including incremental SSE data,
/// through a session whose redirect delegate enforces the configured origin.
final class MCPOriginBoundHTTP: URLProtocol, URLSessionDataDelegate, @unchecked Sendable {
    private lazy var policy = MCPHTTPResponsePolicy.from(request)
    private var responseLimit: Int { policy?.limit ?? MCPToolSession.toolWireLimit }
    private var received = 0
    private var rejected = false
    private var forwardingTask: URLSessionDataTask?

    override class func canInit(with request: URLRequest) -> Bool {
        ["https", "http"].contains(request.url?.scheme?.lowercased() ?? "")
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 30
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        var outgoing = request
        // URLProtocol receives upload bodies as streams. The system needs replayable
        // data for same-origin 307/308 redirects.
        if outgoing.httpBody == nil, let stream = outgoing.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var body = Data()
            var block = [UInt8](repeating: 0, count: 4096)
            while true {
                let read = stream.read(&block, maxLength: block.count)
                guard read >= 0 else {
                    client?.urlProtocol(self, didFailWithError: stream.streamError ?? URLError(.cannotDecodeRawData))
                    session.invalidateAndCancel()
                    return
                }
                if read == 0 { break }
                body.append(block, count: read)
            }
            outgoing.httpBody = body
        }
        let task = session.dataTask(with: outgoing)
        forwardingTask = task
        task.resume()
        session.finishTasksAndInvalidate()
    }

    override func stopLoading() {
        forwardingTask?.cancel()
        forwardingTask = nil
    }

    static func permitsRedirect(from origin: URL?, to destination: URL?) -> Bool {
        guard let origin, let destination, let scheme = origin.scheme?.lowercased(),
              ["http", "https"].contains(scheme), destination.scheme?.lowercased() == scheme,
              let host = origin.host?.lowercased(), destination.host?.lowercased() == host,
              destination.user == nil, destination.password == nil else { return false }
        let defaultPort = scheme == "https" ? 443 : 80
        return (origin.port ?? defaultPort) == (destination.port ?? defaultPort)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest redirect: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(Self.permitsRedirect(from: request.url, to: redirect.url) ? redirect : nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard response.expectedContentLength <= Int64(responseLimit) else {
            reject(dataTask)
            completionHandler(.cancel)
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !rejected else { return }
        guard data.count <= responseLimit - received else { reject(dataTask); return }
        received += data.count
        client?.urlProtocol(self, didLoad: data)
    }

    private func reject(_ task: URLSessionTask) {
        rejected = true
        task.cancel()
        policy?.exceeded()
        client?.urlProtocol(self, didFailWithError: URLError(.dataLengthExceedsMaximum))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard !rejected else { return }
        if let error { client?.urlProtocol(self, didFailWithError: error) }
        else { client?.urlProtocolDidFinishLoading(self) }
    }
}
