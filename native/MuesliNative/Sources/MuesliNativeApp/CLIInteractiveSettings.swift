import Foundation

/// Settings that involve a native consent, account, or editor interaction. The
/// same IDs are accepted by "settings open" and advertised by list and get.
@MainActor
struct CLIInteractiveSetting {
    let id: String
    let pane: SettingsPane
    let field: CLISettingsField?
    var location: String? = nil

    init(_ id: String, in pane: SettingsPane, label: String, location: String? = nil, current: @escaping () -> String) {
        self.id = id
        self.pane = pane
        self.location = location
        let message = "Run muesli-cli settings open " + id + " to continue in " + pane.title + "."
        field = .init(info: .init(id: id, label: label, input: "interactive", manual: message), current: current,
                      write: { _ in throw MuesliSettings.Failure.rejected(message) })
    }

    /// The shared catalog already describes these settings.
    init(_ id: String, in pane: SettingsPane) {
        self.id = id
        self.pane = pane
        field = nil
    }
}

@MainActor
extension MuesliController {
    var cliInteractiveSettings: [CLIInteractiveSetting] {
        [
            .init("cleanup_preset", in: .dictation),
            .init("time_turner_enabled", in: .experimental),
            .init("recap_schedule", in: .experimental),
            .init("icloud_sync", in: .general, label: "iCloud pairing and sync") { self.config.iCloudSyncEnabled ? "on" : "off" },
            .init("permissions", in: .general, label: "macOS permissions") { "Review in System Settings" },
            .init("provider_sign_in", in: .meetings, label: "Provider account sign-in") { "Review in Settings" },
            .init("mcp_connections", in: .experimental, label: "MCP connections") { "Run muesli-cli mcp list" },
            .init("meeting_hook_path", in: .meetings, label: "Meeting hook executable", location: "Advanced → Hook details → Hook script") { self.config.meetingHookPath },
            .init("claude_code_executable", in: .meetings, label: "Claude Code executable", location: "Meeting Summaries → Claude Code → Advanced → Custom executable path") { self.config.claudeCodeExecutablePath },
            .init("custom_llm_key_command", in: .meetings, label: "Custom LLM credential command", location: "Meeting Summaries → Custom LLM → API key command") {
                self.config.customLLMAPIKeyCommand.isEmpty ? "unset" : "configured"
            }
        ]
    }
}
