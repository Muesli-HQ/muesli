import ArgumentParser
import Darwin
import Foundation
import MuesliCore

private extension CommandSpecPayload.SpecCommand {
    var help: CommandConfiguration {
        CommandConfiguration(abstract: summary, discussion: "Examples\n" + examples.joined(separator: "\n"))
    }
}

struct SettingsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "settings",
        abstract: "Inspect or change the running muesli app’s settings.",
        discussion: """
        Use the CLI bundled with the running app you want to configure. Results are JSON.
        Find an ID with list, inspect its current value and accepted inputs with get, then set a value.
        For interactive settings, use open and let the user finish in the app.

        muesli-cli settings list --filter "activation delay"
        muesli-cli settings get dictation_hotkey
        muesli-cli settings set dictation_activation_delay_ms 350

        Each subcommand has examples in --help. Use muesli-cli spec for machine-readable usage.
        """,
        subcommands: [List.self, Get.self, Set.self, Add.self, Remove.self, Open.self, Reset.self], aliases: ["configure"])

    static let specs = [List.spec, Get.spec, Set.spec, Add.spec, Remove.spec, Open.spec, Reset.spec]


    struct List: ParsableCommand {
        static let spec = CommandSpecPayload.SpecCommand(name: "settings list", usage: "muesli-cli settings list [--filter <text>]",
            summary: "Discover setting IDs and input types available in the running app.",
            examples: ["muesli-cli settings list", "muesli-cli settings list --filter 'activation delay'"])
        static let configuration = spec.help
        @Option(help: "Match part of a setting ID or label, ignoring case.") var filter: String?
        func run() throws { try SettingsCommand.send(.init(.list, filter: filter)) }
    }

    struct Get: ParsableCommand {
        static let spec = CommandSpecPayload.SpecCommand(name: "settings get", usage: "muesli-cli settings get <id>",
            summary: "Read the saved preference, available choices, and any prerequisites. For a collection, list its items.",
            examples: ["muesli-cli settings get dictation_hotkey",
                       "muesli-cli settings get meeting_activation_delay_ms",
                       "muesli-cli settings get formatting_templates",
                       "muesli-cli settings get openai_api_key"])
        static let configuration = spec.help
        @Argument(help: "Setting ID from settings list.") var id: String
        func run() throws { try SettingsCommand.send(.init(.get, id: id)) }
    }

    struct Set: ParsableCommand {
        static let spec = CommandSpecPayload.SpecCommand(name: "settings set", usage: "muesli-cli settings set <id> [<value> | --stdin] [--confirm-deletion]",
            summary: "Save a preference. Use get to inspect choices, shortcut syntax, or numeric ranges. Edit credentials in native Settings.",
            examples: ["muesli-cli settings set dictation_hotkey control+option+space",
                       "muesli-cli settings set meeting_activation_delay_ms 650",
                       "muesli-cli settings set computer_use_timeout 90",
                       "muesli-cli settings set time_turner_excluded_domains --stdin < domains.json"])
        static let configuration = spec.help
        @Argument(help: "Setting ID from settings list.") var id: String
        @Argument(help: "Option ID or text. Change provider credentials in native Settings.") var value: String?
        @Flag(help: "Read a nonsecret UTF-8 value, up to 64 KiB. For example, domains.json contains [\"example.org\"]. Removes one trailing newline.") var stdin = false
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
        static let spec = CommandSpecPayload.SpecCommand(name: "settings add", usage: "muesli-cli settings add <collection> <item> [--from-app <bundle-id>]",
            summary: "Add an installed app by bundle ID, or save an existing app formatting rule as a named template.",
            examples: ["muesli-cli settings add formatting_apps com.apple.TextEdit",
                       "muesli-cli settings add formatting_templates 'Writing' --from-app com.apple.TextEdit"])
        static let configuration = spec.help
        @Argument(help: "formatting_apps, formatting_templates, or quiet_apps.") var collection: String
        @Argument(help: "Installed app bundle ID or new template name.") var item: String
        @Option(help: "App bundle ID whose formatting to save as a template.") var fromApp: String?
        func run() throws { try SettingsCommand.send(.init(.add, id: collection, value: item, sourceApp: fromApp)) }
    }

    struct Remove: ParsableCommand {
        static let spec = CommandSpecPayload.SpecCommand(name: "settings remove", usage: "muesli-cli settings remove <collection> <item>",
            summary: "Remove one collection item. Use get to find its bundle ID or saved template ID.",
            examples: ["muesli-cli settings get formatting_apps",
                       "muesli-cli settings remove formatting_apps com.apple.TextEdit"])
        static let configuration = spec.help
        @Argument(help: "formatting_apps, formatting_templates, or quiet_apps.") var collection: String
        @Argument(help: "App bundle ID or saved template ID.") var item: String
        func run() throws { try SettingsCommand.send(.init(.remove, id: collection, value: item)) }
    }

    struct Open: ParsableCommand {
        static let spec = CommandSpecPayload.SpecCommand(name: "settings open", usage: "muesli-cli settings open [pane-or-interactive-id]",
            summary: "Open General, Dictations, Meetings, Appearance, Experimental, Shortcuts, or the native control for an interactive setting.",
            examples: ["muesli-cli settings open shortcuts",
                       "muesli-cli settings open openai_api_key",
                       "muesli-cli settings open mcp_connections",
                       "muesli-cli settings open meeting_templates"])
        static let configuration = spec.help
        @Argument(help: "A Settings pane or interactive setting ID, such as meeting_hook_path.") var pane: String?
        func run() throws { try SettingsCommand.send(.init(.open, id: pane)) }
    }

    struct Reset: ParsableCommand {
        static let spec = CommandSpecPayload.SpecCommand(name: "settings reset", usage: "muesli-cli settings reset <target>",
            summary: "Restore a group of preferences. Resetting shortcuts restores the five key bindings, activation mode, and hold delays and disables the optional Quill, Computer Use, meeting, and Vidshot shortcuts.",
            examples: ["muesli-cli settings reset shortcuts",
                       "muesli-cli settings get dictation_hotkey",
                       "muesli-cli settings list --filter activation_delay_ms"])
        static let configuration = spec.help
        @Argument(help: "Use shortcuts, or a setting listed with input type reset.") var target: String
        func run() throws {
            try SettingsCommand.send(.init(.reset, id: target))
        }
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
