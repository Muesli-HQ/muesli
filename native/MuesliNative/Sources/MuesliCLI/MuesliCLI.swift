import ArgumentParser
import Foundation
import MuesliCore

struct CLIContext {
    let supportDirectory: URL
    let databaseURL: URL

    init(options: GlobalOptions) {
        self.init(dbPath: options.dbPath, supportDir: options.supportDir)
    }

    init(dbPath: String?, supportDir: String?) {
        if let dbPath, !dbPath.isEmpty {
            self.databaseURL = URL(fileURLWithPath: dbPath)
            self.supportDirectory = URL(fileURLWithPath: supportDir ?? self.databaseURL.deletingLastPathComponent().path)
            return
        }

        if let supportDir, !supportDir.isEmpty {
            self.supportDirectory = URL(fileURLWithPath: supportDir)
            self.databaseURL = self.supportDirectory.appendingPathComponent("muesli.db")
            return
        }

        if let envDB = ProcessInfo.processInfo.environment["MUESLI_DB_PATH"], !envDB.isEmpty {
            self.databaseURL = URL(fileURLWithPath: envDB)
            self.supportDirectory = URL(fileURLWithPath: ProcessInfo.processInfo.environment["MUESLI_SUPPORT_DIR"] ?? self.databaseURL.deletingLastPathComponent().path)
            return
        }

        if let envSupport = ProcessInfo.processInfo.environment["MUESLI_SUPPORT_DIR"], !envSupport.isEmpty {
            self.supportDirectory = URL(fileURLWithPath: envSupport)
            self.databaseURL = self.supportDirectory.appendingPathComponent("muesli.db")
            return
        }

        self.supportDirectory = MuesliPaths.defaultSupportDirectoryURL()
        self.databaseURL = self.supportDirectory.appendingPathComponent("muesli.db")
    }

    var store: DictationStore { DictationStore(databaseURL: databaseURL) }
}

struct ErrorBody: Encodable {
    let code: String
    let message: String
    let fix: String?
}

struct MetaBody: Encodable {
    let schemaVersion: Int
    let generatedAt: String
    let dbPath: String
    let warnings: [String]
    var nextCursor: String? = nil
    var hasMore: Bool? = nil
}

struct SuccessEnvelope<T: Encodable>: Encodable {
    let ok = true
    let command: String
    let data: T
    let meta: MetaBody
}

struct FailureEnvelope: Encodable {
    let ok = false
    let command: String
    let error: ErrorBody
    let meta: MetaBody
}

enum CLIError: Error {
    case invalidInput(String, fix: String? = nil)
    case notFound(String, fix: String? = nil)
    case databaseUnavailable(String, fix: String? = nil)
    case databaseError(String, fix: String? = nil)

    var errorBody: ErrorBody {
        switch self {
        case .invalidInput(let message, let fix):
            return ErrorBody(code: "invalid_input", message: message, fix: fix)
        case .notFound(let message, let fix):
            return ErrorBody(code: "not_found", message: message, fix: fix)
        case .databaseUnavailable(let message, let fix):
            return ErrorBody(code: "database_unavailable", message: message, fix: fix)
        case .databaseError(let message, let fix):
            return ErrorBody(code: "database_error", message: message, fix: fix)
        }
    }

    var exitCode: Int32 {
        switch self {
        case .invalidInput: return 4
        case .notFound: return 3
        case .databaseUnavailable: return 5
        case .databaseError: return 6
        }
    }
}

func timestampString(_ date: Date = Date()) -> String {
    ISO8601DateFormatter().string(from: date)
}

func appBundlePath() -> String? {
    let executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
    let components = executableURL.pathComponents
    if let contentsIndex = components.lastIndex(of: "Contents"), contentsIndex >= 1 {
        let bundlePath = NSString.path(withComponents: Array(components.prefix(contentsIndex)))
        if bundlePath.hasSuffix(".app") {
            return bundlePath
        }
    }
    let defaultPath = "/Applications/Muesli.app"
    return FileManager.default.fileExists(atPath: defaultPath) ? defaultPath : nil
}

func emitSuccess<T: Encodable>(command: String, data: T, dbPath: URL?, warnings: [String] = [], nextCursor: String? = nil, hasMore: Bool? = nil, dateEncodingStrategy: JSONEncoder.DateEncodingStrategy = .deferredToDate) {
    let envelope = SuccessEnvelope(
        command: command,
        data: data,
        meta: MetaBody(schemaVersion: 1, generatedAt: timestampString(), dbPath: dbPath?.path ?? "", warnings: warnings, nextCursor: nextCursor, hasMore: hasMore)
    )
    emitJSON(envelope, dateEncodingStrategy: dateEncodingStrategy)
}

func emitFailure(command: String, error: ErrorBody, dbPath: URL?) {
    let envelope = FailureEnvelope(
        command: command,
        error: error,
        meta: MetaBody(schemaVersion: 1, generatedAt: timestampString(), dbPath: dbPath?.path ?? "", warnings: [])
    )
    emitJSON(envelope)
}

func emitJSON<T: Encodable>(_ value: T, dateEncodingStrategy: JSONEncoder.DateEncodingStrategy = .deferredToDate) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    encoder.dateEncodingStrategy = dateEncodingStrategy
    do {
        let data = try encoder.encode(value)
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data("\n".utf8))
    } catch {
        fputs("Failed to encode JSON output: \(error)\n", stderr)
    }
}

func ensureDatabaseAvailable(_ context: CLIContext, command: String) throws {
    guard context.store.databaseExists else {
        throw CLIError.databaseUnavailable(
            "No muesli database exists at the resolved path.",
            fix: "Launch muesli once or pass --db-path/--support-dir to point at the correct data directory."
        )
    }
}

/// Best-effort schema upgrade before touching the store, returning any warnings
/// for the response envelope. The app migrates its own database at launch, but
/// the CLI can be pointed at a database an older app version created
/// (--support-dir, or an updated bundle before the app's first relaunch), where
/// newer column lists fail with "no such column". Migration only adds tables and
/// columns, so older apps keep working.
///
/// A failure is reported rather than thrown because the migration write can fail
/// transiently (a busy database while the app is running) against a schema that
/// is already current, where the read would otherwise succeed. Reporting keeps
/// that read working while making a genuinely stale schema visible instead of
/// surfacing only an opaque "no such column" error.
func migrationWarnings(_ context: CLIContext) -> [String] {
    do {
        try context.store.migrateIfNeeded()
        return []
    } catch {
        return ["Schema migration failed: \(error.localizedDescription). "
                + "Results may be missing fields added by newer muesli versions."]
    }
}

/// Migrates, then runs a schema-dependent store operation, returning it with any
/// migration warnings for the response envelope. When the operation fails after
/// a failed migration, the migration error is attached as the fix so the caller
/// learns the schema is stale instead of seeing only SQLite's "no such column".
func withMigration<T>(
    _ context: CLIContext,
    migrate: (CLIContext) -> [String] = migrationWarnings,
    _ body: () throws -> T
) throws -> (T, [String]) {
    let warnings = migrate(context)
    do {
        return (try body(), warnings)
    } catch {
        guard let migrationFailure = warnings.first else { throw error }
        throw CLIError.databaseError(error.localizedDescription, fix: migrationFailure)
    }
}

struct GlobalOptions: ParsableArguments {
    @Option(name: .long, help: "Override the absolute path to muesli.db.")
    var dbPath: String?

    @Option(name: .long, help: "Override the muesli support directory. The CLI will look for muesli.db inside it.")
    var supportDir: String?
}

struct MeetingListRow: Encodable {
    let id: Int64
    let title: String
    let startTime: String
    let durationSeconds: Double
    let wordCount: Int
    let folderID: Int64?
    let status: String
    let notesState: String
    let selectedTemplateID: String
    let selectedTemplateName: String
    let selectedTemplateKind: String

    init(_ record: MeetingRecord) {
        id = record.id
        title = record.title
        startTime = record.startTime
        durationSeconds = record.durationSeconds
        wordCount = record.wordCount
        folderID = record.folderID
        status = record.status.rawValue
        notesState = record.notesState.rawValue
        selectedTemplateID = record.appliedTemplateID
        selectedTemplateName = record.appliedTemplateName
        selectedTemplateKind = record.appliedTemplateKind.rawValue
    }
}

struct MeetingDetailPayload: Encodable {
    let id: Int64
    let title: String
    let startTime: String
    let durationSeconds: Double
    let rawTranscript: String
    let formattedNotes: String
    let wordCount: Int
    let folderID: Int64?
    let status: String
    let manualNotes: String
    let notesState: String
    let calendarEventID: String?
    let micAudioPath: String?
    let systemAudioPath: String?
    let savedRecordingPath: String?
    let selectedTemplateID: String
    let selectedTemplateName: String
    let selectedTemplateKind: String
    let selectedTemplatePrompt: String?
    let visualContext: String?

    init(_ record: MeetingRecord) {
        id = record.id
        title = record.title
        startTime = record.startTime
        durationSeconds = record.durationSeconds
        rawTranscript = record.rawTranscript
        formattedNotes = record.formattedNotes
        wordCount = record.wordCount
        folderID = record.folderID
        status = record.status.rawValue
        manualNotes = record.manualNotes
        notesState = record.notesState.rawValue
        calendarEventID = record.calendarEventID
        micAudioPath = record.micAudioPath
        systemAudioPath = record.systemAudioPath
        savedRecordingPath = record.savedRecordingPath
        selectedTemplateID = record.appliedTemplateID
        selectedTemplateName = record.appliedTemplateName
        selectedTemplateKind = record.appliedTemplateKind.rawValue
        selectedTemplatePrompt = record.selectedTemplatePrompt
        visualContext = record.visualContext
    }
}

struct DictationListRow: Encodable {
    let id: Int64
    let timestamp: String
    let durationSeconds: Double
    let wordCount: Int
    let appContext: String

    init(_ record: DictationRecord) {
        id = record.id
        timestamp = record.timestamp
        durationSeconds = record.durationSeconds
        wordCount = record.wordCount
        appContext = record.appContext
    }
}

struct DictationDetailPayload: Encodable {
    let id: Int64
    let timestamp: String
    let durationSeconds: Double
    let wordCount: Int
    let appContext: String
    let rawText: String

    init(_ record: DictationRecord) {
        id = record.id
        timestamp = record.timestamp
        durationSeconds = record.durationSeconds
        wordCount = record.wordCount
        appContext = record.appContext
        rawText = record.rawText
    }
}

struct CommandSpecPayload: Encodable {
    struct SpecCommand: Encodable {
        let name: String
        let usage: String
        let summary: String
        let examples: [String]
    }

    let schemaVersion = 1
    let commands: [SpecCommand]
}

@main
struct MuesliCLI: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "muesli-cli",
        abstract: "Agent-friendly CLI for local muesli meetings, dictations, screen history, and captures.",
        subcommands: [SpecCommand.self, InfoCommand.self, ModelTermsCommand.self, TranscribeCommand.self, MeetingsCommand.self, DictationsCommand.self, TimeTurnerCommand.self, HistoryCommand.self, ChatCommand.self, SettingsCommand.self, MCPCommand.self, SkillsCommand.self, CapturesCommand.self]
    )

    static func main() async {
        // Match packaged app MLX precision even when invoked from a shell, where
        // the app's LSEnvironment Info.plist entry does not apply.
        setenv("MLX_ENABLE_TF32", "0", 1)
        // ArgumentParser's async extension driver uses its own error exit.
        // These commands expose structured errors as well as ordinary --help.
        let group = CommandLine.arguments.dropFirst().first
        let settings = group == "settings" || group == "configure"
        if group == "captures" || settings {
            do {
                var command = try parseAsRoot()
                if var asyncCommand = command as? AsyncParsableCommand { try await asyncCommand.run() }
                else { try command.run() }
            } catch {
                if settings {
                    if Self.exitCode(for: error).rawValue == 0 { SettingsCommand.exit(withError: error) }
                    // Arguments may contain private paths, values or a misplaced API key.
                    let failure = error as? CLIError ?? .invalidInput((error as? ValidationError)?.message
                        ?? "Invalid settings command. Run muesli-cli settings --help.")
                    emitFailure(command: "muesli-cli settings", error: failure.errorBody, dbPath: nil)
                    Foundation.exit(failure.exitCode)
                }
                if Self.exitCode(for: error).rawValue == 0 { CapturesCommand.exit(withError: error) }
                exit(withError: error)
            }
            return
        }
        await main(nil)
    }

    static func exit(withError error: Error? = nil) -> Never {
        guard let error else {
            Foundation.exit(0)
        }

        if let failure = CapturesCommand.failureContext(arguments: Array(CommandLine.arguments.dropFirst())),
           Self.exitCode(for: error).rawValue != 0 {
            let error = CapturesCommand.inputError(error)
            emitFailure(command: failure.command, error: error.errorBody, dbPath: failure.context.databaseURL)
            Foundation.exit(error.exitCode)
        }

        if let cliError = error as? CLIError {
            emitFailure(command: CommandLine.arguments.joined(separator: " "), error: cliError.errorBody, dbPath: nil)
            Foundation.exit(cliError.exitCode)
        }

        if let validation = error as? ValidationError {
            emitFailure(
                command: CommandLine.arguments.joined(separator: " "),
                error: ErrorBody(code: "invalid_input", message: validation.message, fix: "Run `muesli-cli spec` for valid usage."),
                dbPath: nil
            )
            Foundation.exit(4)
        }

        let code = Int32(Self.exitCode(for: error).rawValue)
        emitFailure(
            command: CommandLine.arguments.joined(separator: " "),
            error: ErrorBody(code: "usage_error", message: error.localizedDescription, fix: "Run `muesli-cli spec` for valid usage."),
            dbPath: nil
        )
        Foundation.exit(code)
    }

    func run() throws {
        let payload = Self.specPayload()
        emitSuccess(command: "muesli-cli", data: payload, dbPath: CLIContext(options: .init()).databaseURL)
    }

    static func specPayload() -> CommandSpecPayload {
        CommandSpecPayload(commands: [
            .init(name: "mcp list", usage: "muesli-cli mcp list [--support-dir PATH]", summary: "List imported servers and enabled tools.", examples: []),
            .init(name: "mcp import", usage: "muesli-cli mcp import <file|-> [--support-dir PATH]", summary: "Import a server from codex mcp get NAME --json.", examples: []),
            .init(name: "mcp tools", usage: "muesli-cli mcp tools <name> [--support-dir PATH]", summary: "Inspect the live tool catalog.", examples: []),
            .init(name: "mcp enable", usage: "muesli-cli mcp enable <name> <tools> ... [--support-dir PATH]", summary: "Allow selected tools in meeting chat.", examples: []),
            .init(name: "mcp disable", usage: "muesli-cli mcp disable <name> [tool] [--support-dir PATH]", summary: "Revoke a tool or all tools.", examples: []),
            .init(name: "mcp remove", usage: "muesli-cli mcp remove <name> [--support-dir PATH]", summary: "Remove the connection from this lane.", examples: []),
            .init(name: "settings list", usage: "muesli-cli settings list", summary: "Discover settings in the running app lane.", examples: []),
            .init(name: "settings get", usage: "muesli-cli settings get <id>", summary: "Inspect the current value, options and prerequisites.", examples: ["muesli-cli settings get appearance"]),
            .init(name: "settings set", usage: "muesli-cli settings set <id> [<value> | --stdin] [--confirm-deletion]", summary: "Validate and save a preference through the running app.", examples: ["muesli-cli settings set open_dashboard on"]),
            .init(name: "settings add", usage: "muesli-cli settings add <collection> <item> [--from-app ID]", summary: "Add an app rule or save an app’s formatting as a template.", examples: []),
            .init(name: "settings remove", usage: "muesli-cli settings remove <collection> <item>", summary: "Remove an app rule or saved formatting template.", examples: []),
            .init(name: "settings open", usage: "muesli-cli settings open [pane]", summary: "Open native Settings for interactive setup.", examples: []),
            .init(name: "chat ask", usage: "muesli-cli chat ask <question> [--meeting ID] [--mcp NAME] [--jsonl]", summary: "Start a turn in the running app. Omit meetings for general chat.", examples: ["muesli-cli chat ask 'Find deadlines' --meeting 42 --jsonl"]),
            .init(name: "chat follow", usage: "muesli-cli chat follow <thread> <question> [--mcp NAME] [--jsonl]", summary: "Continue a saved thread with its existing scope.", examples: []),
            .init(name: "chat active", usage: "muesli-cli chat active", summary: "Get the active attempt, including a turn started from the app.", examples: []),
            .init(name: "chat watch", usage: "muesli-cli chat watch <turn> [--jsonl]", summary: "Observe an attempt through completion.", examples: []),
            .init(name: "chat steer", usage: "muesli-cli chat steer <turn> --attempt <attempt> <message>", summary: "Add guidance to the active attempt.", examples: []),
            .init(name: "chat stop", usage: "muesli-cli chat stop <turn> --attempt <attempt>", summary: "Stop the named attempt.", examples: []),
            .init(name: "skills list", usage: "muesli-cli skills list", summary: "List history skills and meeting templates available in Chat.", examples: ["muesli-cli skills list"]),
            .init(name: "skills get", usage: "muesli-cli skills get <id> [--markdown] [--support-dir PATH]", summary: "Load full retrieval instructions and a task template; no execution or installation.", examples: ["muesli-cli skills get muesli-history --markdown", "muesli-cli skills get resume-work"]),
            .init(name: "history sample", usage: "muesli-cli history sample --from <ISO8601> --until <ISO8601> [--sources <meetings,dictations,commands,quill,cotypist,chat>] [--query <topic>] [--support-dir <dir>]", summary: "Bounded cross-source evidence using the same retrieval and validation as app tasks. Screen history always included; partial coverage.", examples: ["muesli-cli history sample --from 2026-11-04T00:00:00Z --until 2026-11-05T00:00:00Z --sources meetings,dictations"]),
            .init(name: "history read", usage: "muesli-cli history read <dictations|commands|quill|cotypist|chat> <id> [--support-dir <dir>]", summary: "Read current source text and revision, excluding stale/deleted evidence.", examples: ["muesli-cli history read dictations 42"]),
            .init(name: "time-turner history", usage: "muesli-cli time-turner history (--last <6h> | --from <ISO8601> --until <ISO8601> | --cursor <token>) [--app <bundle-id-or-name>] [--limit <1-1000>] [--support-dir <dir>]", summary: "Read chronological app/window observations and OCR with a fixed time range and paginated JSON; no model invocation.", examples: ["muesli-cli time-turner history --last 6h", "muesli-cli time-turner history --cursor TOKEN"]),
            .init(name: "time-turner search", usage: "muesli-cli time-turner search [--query <phrase>] [--from <ISO8601>] [--until <ISO8601>] [--app <bundle-id-or-name>] [--limit <1-1000>] [--cursor <token>] [--support-dir <dir>]", summary: "Search local screen OCR and source titles by capture time and app.", examples: ["muesli-cli time-turner search --query roadmap --app ChatGPT"]),
            .init(name: "time-turner get", usage: "muesli-cli time-turner get <id> [--output <new.png>] [--support-dir <dir>]", summary: "Read OCR and metadata; export the original still or exact archived frame as PNG for visual inspection.", examples: ["muesli-cli time-turner get CAPTURE_ID --output /tmp/capture.png"]),
            .init(name: "spec", usage: "muesli-cli spec", summary: "Show all commands, usage, and examples as JSON.", examples: ["muesli-cli spec"]),
            .init(name: "info", usage: "muesli-cli info [--db-path <path>] [--support-dir <dir>]", summary: "Show resolved support and database paths.", examples: ["muesli-cli info", "muesli-cli info --support-dir ~/Library/Application\\ Support/Muesli"]),
            .init(name: "model-terms", usage: "muesli-cli model-terms medasr [--accept]", summary: "Read MedASR's terms and optionally record acceptance on this Mac.", examples: ["muesli-cli model-terms medasr", "muesli-cli model-terms medasr --accept"]),
            .init(name: "transcribe", usage: "muesli-cli transcribe <file> [--format text|json|markdown] [--model \(TranscribeModel.allCases.map(\.rawValue).joined(separator: "|"))] [--language zh|zh-TW] [--summarize] [--save-meeting] [--title <title>] [--output <path>] [--dictionary <path>] [--canary-pair <source-target>] [--diarize]", summary: "Transcribe a local mp3, mp4, m4a, or wav file with muesli's bundled local ASR models.", examples: ["muesli-cli transcribe call.mp3", "muesli-cli transcribe call.m4a --format json", "muesli-cli transcribe call.wav --model nemotron35 --dictionary dictionary.json"]),
            .init(name: "meetings list", usage: "muesli-cli meetings list [--limit <n>] [--folder-id <id>]", summary: "List recent meetings.", examples: ["muesli-cli meetings list --limit 5", "muesli-cli meetings list --folder-id 2"]),
            .init(name: "meetings get", usage: "muesli-cli meetings get <id>", summary: "Return a full meeting record.", examples: ["muesli-cli meetings get 42"]),
            .init(name: "meetings update-notes", usage: "muesli-cli meetings update-notes <id> (--stdin | --file <path>)", summary: "Replace stored meeting notes only.", examples: ["muesli-cli meetings update-notes 42 --file notes.md", "cat notes.md | muesli-cli meetings update-notes 42 --stdin"]),
            .init(name: "dictations list", usage: "muesli-cli dictations list [--limit <n>]", summary: "List recent dictations.", examples: ["muesli-cli dictations list --limit 10"]),
            .init(name: "dictations get", usage: "muesli-cli dictations get <id>", summary: "Return a full dictation record.", examples: ["muesli-cli dictations get 7"]),
            .init(name: "captures list", usage: "muesli-cli captures list [--limit N] [--db-path <path>] [--support-dir <dir>]", summary: "List recent Vidshot captures.", examples: ["muesli-cli captures list --limit 10"]),
            .init(name: "captures get", usage: "muesli-cli captures get <id|latest> [--manifest] [--db-path <path>] [--support-dir <dir>]", summary: "Read a Vidshot summary, paths, and failures.", examples: ["muesli-cli captures get latest --manifest"]),
            .init(name: "captures frames", usage: "muesli-cli captures frames <id|latest> [--db-path <path>] [--support-dir <dir>]", summary: "Read available Vidshot screenshots.", examples: ["muesli-cli captures frames latest"]),
            .init(name: "captures zoom", usage: "muesli-cli captures zoom <id|latest> (--at M:SS | --mark N) [--db-path <path>] [--support-dir <dir>]", summary: "Render a bounded Vidshot span and overlapping narration.", examples: ["muesli-cli captures zoom latest --at 0:12", "muesli-cli captures zoom latest --mark 1"]),
        ])
    }
}

struct SpecCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "spec", abstract: "Show all commands, usage, and examples as JSON.")
    @OptionGroup var global: GlobalOptions
    func run() throws {
        let context = CLIContext(options: global)
        emitSuccess(command: "muesli-cli spec", data: MuesliCLI.specPayload(), dbPath: context.databaseURL)
    }
}

struct InfoCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "info", abstract: "Show resolved support and database paths.")
    @OptionGroup var global: GlobalOptions

    struct Payload: Encodable {
        let supportDirectory: String
        let databasePath: String
        let databaseExists: Bool
        let appBundlePath: String?
        let executablePath: String
        let schemaVersion = 1
    }

    func run() throws {
        let context = CLIContext(options: global)
        emitSuccess(
            command: "muesli-cli info",
            data: Payload(
                supportDirectory: context.supportDirectory.path,
                databasePath: context.databaseURL.path,
                databaseExists: context.store.databaseExists,
                appBundlePath: appBundlePath(),
                executablePath: URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path
            ),
            dbPath: context.databaseURL
        )
    }
}

struct MeetingsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "meetings", abstract: "Inspect and update muesli meetings.", subcommands: [MeetingsListCommand.self, MeetingsGetCommand.self, MeetingsUpdateNotesCommand.self])
}

struct MeetingsListCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "list", abstract: "List recent meetings.")
    @OptionGroup var global: GlobalOptions
    @Option(name: .long, help: "Maximum number of meetings to return.") var limit: Int = 10
    @Option(name: .long, help: "Restrict results to a specific folder ID.") var folderID: Int64?

    func run() throws {
        let context = CLIContext(options: global)
        guard limit > 0 else {
            throw CLIError.invalidInput("--limit must be greater than zero.", fix: "Pass a positive integer such as --limit 10.")
        }
        if !context.store.databaseExists {
            emitSuccess(command: "muesli-cli meetings list", data: [MeetingListRow](), dbPath: context.databaseURL, warnings: ["No muesli database exists at the resolved path."])
            return
        }
        let (rows, warnings) = try withMigration(context) {
            try context.store.recentMeetings(limit: limit, folderID: folderID).map(MeetingListRow.init)
        }
        emitSuccess(command: "muesli-cli meetings list", data: rows, dbPath: context.databaseURL, warnings: warnings)
    }
}

struct MeetingsGetCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "get", abstract: "Return a full meeting record.")
    @OptionGroup var global: GlobalOptions
    @Argument(help: "Meeting ID") var id: Int64

    func run() throws {
        let context = CLIContext(options: global)
        try ensureDatabaseAvailable(context, command: "muesli-cli meetings get")
        let (found, warnings) = try withMigration(context) { try context.store.meeting(id: id) }
        guard let meeting = found else {
            throw CLIError.notFound("No meeting exists with id \(id).", fix: "Run `muesli-cli meetings list` to find a valid ID.")
        }
        emitSuccess(command: "muesli-cli meetings get", data: MeetingDetailPayload(meeting), dbPath: context.databaseURL, warnings: warnings)
    }
}

struct MeetingsUpdateNotesCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "update-notes", abstract: "Replace stored meeting notes only.")
    @OptionGroup var global: GlobalOptions
    @Argument(help: "Meeting ID") var id: Int64
    @Flag(name: .long, help: "Read the new notes body from stdin.") var stdin = false
    @Option(name: .long, help: "Read the new notes body from a file.") var file: String?

    mutating func validate() throws {
        if stdin == (file != nil) {
            throw ValidationError("Use exactly one of --stdin or --file.")
        }
    }

    func run() throws {
        let context = CLIContext(options: global)
        try ensureDatabaseAvailable(context, command: "muesli-cli meetings update-notes")
        let (existing, warnings) = try withMigration(context) { try context.store.meeting(id: id) }
        guard existing != nil else {
            throw CLIError.notFound("No meeting exists with id \(id).", fix: "Run `muesli-cli meetings list` to find a valid ID.")
        }

        let notes: String
        if stdin {
            let data = FileHandle.standardInput.readDataToEndOfFile()
            notes = String(decoding: data, as: UTF8.self)
        } else if let file {
            notes = try String(contentsOfFile: file, encoding: .utf8)
        } else {
            throw CLIError.invalidInput("No notes source was provided.", fix: "Use --stdin or --file <path>.")
        }

        let trimmed = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw CLIError.invalidInput("Meeting notes cannot be empty.", fix: "Provide a non-empty markdown or plain text notes body.")
        }

        try context.store.updateMeetingNotes(id: id, formattedNotes: notes)
        MuesliNotifications.postDataDidChange()

        guard let updated = try context.store.meeting(id: id) else {
            throw CLIError.databaseError("The meeting was updated but could not be reloaded.")
        }
        emitSuccess(command: "muesli-cli meetings update-notes", data: MeetingDetailPayload(updated), dbPath: context.databaseURL, warnings: warnings)
    }
}

struct DictationsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "dictations", abstract: "Inspect muesli dictations.", subcommands: [DictationsListCommand.self, DictationsGetCommand.self])
}

struct DictationsListCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "list", abstract: "List recent dictations.")
    @OptionGroup var global: GlobalOptions
    @Option(name: .long, help: "Maximum number of dictations to return.") var limit: Int = 10

    func run() throws {
        let context = CLIContext(options: global)
        guard limit > 0 else {
            throw CLIError.invalidInput("--limit must be greater than zero.", fix: "Pass a positive integer such as --limit 10.")
        }
        if !context.store.databaseExists {
            emitSuccess(command: "muesli-cli dictations list", data: [DictationListRow](), dbPath: context.databaseURL, warnings: ["No muesli database exists at the resolved path."])
            return
        }
        let (rows, warnings) = try withMigration(context) {
            try context.store.recentDictations(limit: limit).map(DictationListRow.init)
        }
        emitSuccess(command: "muesli-cli dictations list", data: rows, dbPath: context.databaseURL, warnings: warnings)
    }
}

struct DictationsGetCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "get", abstract: "Return a full dictation record.")
    @OptionGroup var global: GlobalOptions
    @Argument(help: "Dictation ID") var id: Int64

    func run() throws {
        let context = CLIContext(options: global)
        try ensureDatabaseAvailable(context, command: "muesli-cli dictations get")
        let (found, warnings) = try withMigration(context) { try context.store.dictation(id: id) }
        guard let dictation = found else {
            throw CLIError.notFound("No dictation exists with id \(id).", fix: "Run `muesli-cli dictations list` to find a valid ID.")
        }
        emitSuccess(command: "muesli-cli dictations get", data: DictationDetailPayload(dictation), dbPath: context.databaseURL, warnings: warnings)
    }
}
