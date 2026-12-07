import ArgumentParser
import Darwin
import Foundation
import MuesliCore

struct SettingsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "settings",
        abstract: "Inspect or change the running muesli app’s settings.",
        subcommands: [List.self, Get.self, Set.self, Add.self, Remove.self, Open.self], aliases: ["configure"])

    struct List: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List available setting IDs and input types.")
        func run() throws { try SettingsCommand.send(.init(.list)) }
    }

    struct Get: ParsableCommand {
        @Argument(help: "Setting ID from settings list.") var id: String
        func run() throws { try SettingsCommand.send(.init(.get, id: id)) }
    }

    struct Set: ParsableCommand {
        @Argument(help: "Setting ID from settings list.") var id: String
        @Argument(help: "Option ID or text. Change provider credentials in native Settings.") var value: String?
        @Flag(help: "Read a UTF-8 value from standard input. Removes one trailing newline.") var stdin = false
        @Flag(help: "Allow this change to delete history under the new retention limit.") var confirmDeletion = false

        func run() throws {
            if let protected = NativeProviderSetting(rawValue: id) {
                throw ValidationError(protected.editInstruction)
            }
            guard (value == nil) == stdin else { throw ValidationError("Supply one value or --stdin.") }
            let input: String
            if let value { input = value }
            else {
                guard isatty(STDIN_FILENO) == 0 else {
                    throw ValidationError("Pipe the value to --stdin, or redirect a file.")
                }
                var data = Data()
                while let chunk = try FileHandle.standardInput.read(upToCount: 8192), !chunk.isEmpty {
                    data.append(chunk)
                    guard data.count <= SettingsServiceRequest.maxInputBytes else { throw ValidationError("Input exceeds 64 KiB.") }
                }
                guard var text = String(data: data, encoding: .utf8) else { throw ValidationError("Expected UTF-8 input.") }
                if text.last?.isNewline == true { text.removeLast() }
                input = text
            }
            guard input.utf8.count <= SettingsServiceRequest.maxInputBytes else { throw ValidationError("Input exceeds 64 KiB.") }
            try SettingsCommand.send(.init(.set, id: id, value: input, fromStdin: stdin, confirmDeletion: confirmDeletion))
        }
    }

    struct Add: ParsableCommand {
        @Argument(help: "formatting_apps, formatting_templates, or quiet_apps.") var collection: String
        @Argument(help: "Installed app bundle ID or new template name.") var item: String
        @Option(help: "App bundle ID whose formatting to save as a template.") var fromApp: String?
        func run() throws { try SettingsCommand.send(.init(.add, id: collection, value: item, sourceApp: fromApp)) }
    }

    struct Remove: ParsableCommand {
        @Argument(help: "formatting_apps, formatting_templates, or quiet_apps.") var collection: String
        @Argument(help: "App bundle ID or saved template ID.") var item: String
        func run() throws { try SettingsCommand.send(.init(.remove, id: collection, value: item)) }
    }

    struct Open: ParsableCommand {
        @Argument(help: "A Settings pane or interactive setting ID, such as meeting_hook_path.") var pane: String?
        func run() throws { try SettingsCommand.send(.init(.open, id: pane)) }
    }

    private static func send(_ request: SettingsServiceRequest) throws {
        let data = try AppServiceConnection(socketName: SettingsServiceRequest.socketName).exchange(request)
        guard let reply = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CLIError.invalidInput("Invalid settings reply.")
        }
        if let error = reply["error"] as? String { throw CLIError.invalidInput(error) }
        guard let result = reply["result"] else { throw CLIError.invalidInput("Invalid settings reply.") }
        let output = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
        FileHandle.standardOutput.write(output + Data([10]))
    }
}
