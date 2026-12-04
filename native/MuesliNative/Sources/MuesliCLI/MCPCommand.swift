import ArgumentParser
import Foundation
import MuesliCore

private struct MCPDirectory: ParsableArguments {
    @Option(help: "Override this app lane’s Application Support directory.") var supportDir: String?
    var store: MCPConnectionStore {
        if let path = supportDir ?? ProcessInfo.processInfo.environment["MUESLI_SUPPORT_DIR"] {
            return .init(supportDirectory: URL(fileURLWithPath: path, isDirectory: true))
        }
        let app = Bundle.main.executableURL?.resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let name = app.flatMap { Bundle(url: $0)?.object(forInfoDictionaryKey: "MuesliSupportDirectoryName") as? String }
        return .init(supportDirectory: MuesliPaths.defaultSupportDirectoryURL(appName: name ?? "Muesli"))
    }
}

struct MCPCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "mcp", abstract: "Manage meeting chat’s MCP connections.",
        subcommands: [List.self, Import.self, Tools.self, Enable.self, Disable.self, Remove.self])

    struct List: ParsableCommand {
        @OptionGroup fileprivate var directory: MCPDirectory
        func run() throws {
            struct Summary: Encodable { let name, transport, destination: String; let enabledTools: [String] }
            let saved = try directory.store.inventory()
            for name in saved.unreadable {
                FileHandle.standardError.write(Data("Couldn’t read MCP connection '\(name)'. Remove and import it again.\n".utf8))
            }
            let items = saved.connections.map {
                Summary(name: $0.id, transport: $0.server.transport.type, destination: $0.server.destination, enabledTools: $0.tools.map(\.name))
            }
            try MCPCommand.printJSON(items)
        }
    }
    struct Import: ParsableCommand {
        @OptionGroup fileprivate var directory: MCPDirectory
        @Argument(help: "Codex server JSON file, or - for stdin.") var file: String
        func run() throws {
            let handle = file == "-" ? FileHandle.standardInput : try FileHandle(forReadingFrom: URL(fileURLWithPath: file))
            defer { if file != "-" { try? handle.close() } }
            var data = Data()
            while data.count <= 256_000, let chunk = try handle.read(upToCount: min(8192, 256_001 - data.count)), !chunk.isEmpty { data.append(chunk) }
            let server = try MCPServerDefinition.parse(data)
            try directory.store.add(server)
            try MCPCommand.printJSON(["imported": server.name])
        }
    }
    struct Tools: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Connect and inspect the tools offered by a server.")
        @OptionGroup fileprivate var directory: MCPDirectory
        @Argument var name: String
        func run() async throws {
            let item = try directory.store.connection(name)
            try MCPCommand.printJSON(try await MCPToolSession.inspect(item.server))
        }
    }
    struct Enable: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Discover and grant named tools for use in chat.")
        @OptionGroup fileprivate var directory: MCPDirectory
        @Argument var name: String
        @Argument var tools: [String]
        func run() async throws {
            let store = directory.store
            let item = try store.connection(name)
            let discovered = try await MCPToolSession.inspect(item.server)
            let requested = Set(tools)
            let selected = discovered.filter { requested.contains($0.name) }
            guard !requested.isEmpty, Set(selected.map(\.name)) == requested else { throw ValidationError("Choose names returned by mcp tools.") }
            try store.setTools(item.tools.filter { !requested.contains($0.name) } + selected, for: item)
            try MCPCommand.printJSON(["enabled": tools])
        }
    }
    struct Disable: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Revoke a tool, or every tool when no tool is specified.")
        @OptionGroup fileprivate var directory: MCPDirectory
        @Argument var name: String
        @Argument var tool: String?
        func run() throws {
            let store = directory.store
            let item = try store.connection(name)
            if let tool, !item.tools.contains(where: { $0.name == tool }) { throw ValidationError("This tool is not enabled.") }
            try store.setTools(item.tools.filter { tool != nil && $0.name != tool }, for: item)
            try MCPCommand.printJSON(["updated": name])
        }
    }
    struct Remove: ParsableCommand {
        @OptionGroup fileprivate var directory: MCPDirectory
        @Argument var name: String
        func run() throws {
            let store = directory.store
            if try store.inventory().unreadable.contains(name) {
                try store.removeUnreadable(name)
            } else {
                try store.remove(store.connection(name))
            }
            try MCPCommand.printJSON(["removed": name])
        }
    }

    private static func printJSON<T: Encodable>(_ value: T) throws {
        FileHandle.standardOutput.write(try JSONEncoder().encode(value) + Data([10]))
    }
}
