import AppKit
import MuesliCore
import SwiftUI
import UniformTypeIdentifiers

enum MCPConnectionIcon {
    static let image: NSImage = {
        let logo = Bundle.module.url(forResource: "mcp-logo", withExtension: "svg")
            .flatMap { NSImage(contentsOf: $0) }
        let image = logo ?? NSImage(systemSymbolName: "network", accessibilityDescription: nil) ?? NSImage()
        image.isTemplate = true
        return image
    }()

    // Native menu rows measure the NSImage itself, outside SwiftUI's frame.
    static let menuImage: NSImage = {
        let icon = NSImage(size: NSSize(width: 14, height: 14), flipped: false) { bounds in
            image.draw(in: bounds)
            NSColor.controlAccentColor.setFill()
            bounds.fill(using: .sourceIn)
            return true
        }
        icon.isTemplate = true
        return icon
    }()
}

extension MCPConnectionStore {
    @concurrent func perform<T: Sendable>(_ operation: @Sendable (Self) throws -> T) async throws -> T {
        try operation(self)
    }

    @concurrent func loadConnections() async throws -> (connections: [MCPConnection], unreadable: [String]) {
        try Task.checkCancellation()
        return try inventory()
    }
}

struct MCPConnectionsSettings: View {
    let controller: MuesliController
    private var store: MCPConnectionStore { controller.mcpConnectionStore }
    let claudePath: String
    @State private var refreshID = UUID()
    @State private var source: MCPImportSource?
    @State private var items: [MCPConnection] = []
    @State private var unreadable: [String] = []
    @State private var inspected: (id: String, revision: UUID, tools: [MCPToolInfo])?
    @State private var importing = false
    @State private var error: String?
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Inspecting a local server runs its command on this Mac.")
                .font(MuesliTheme.caption()).foregroundStyle(MuesliTheme.textSecondary).textSelection(.enabled)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: MuesliTheme.spacing8) { importButtons }
                VStack(alignment: .center, spacing: MuesliTheme.spacing8) { importButtons }
            }
            .frame(maxWidth: .infinity, alignment: .center)
            ForEach(items) { item in
                Divider()
                HStack {
                    VStack(alignment: .leading) {
                        Text(item.id).font(MuesliTheme.headline())
                        Text(item.server.destination).textSelection(.enabled)
                    }
                    Spacer()
                    Button("Inspect tools") { inspect(item) }
                    Button("Remove") { mutate { try $0.remove(item) } }
                }
                if let args = item.server.transport.args, !args.isEmpty {
                    DisclosureGroup("Command arguments") {
                        Text(args.joined(separator: "\n")).font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                let catalog = inspected?.id == item.id && inspected?.revision == item.revision ? inspected?.tools : nil
                let available = catalog ?? []
                let tools = available + item.tools.filter { granted in !available.contains { $0.name == granted.name } }
                if tools.isEmpty {
                    Text(catalog == nil ? "No tools enabled" : "This server has no available tools.")
                        .foregroundStyle(MuesliTheme.textSecondary)
                }
                ForEach(tools) { tool in
                    let setting = MuesliController.mcpGrantDefinition(store: store, item: item, tool: tool,
                        current: { items.first { $0.id == item.id } }, didSave: { saved in
                            if let index = items.firstIndex(where: { $0.id == saved.id }) { items[index] = saved }
                            if let catalog { inspected = (saved.id, saved.revision, catalog) }
                        }, refresh: refresh)
                    HStack {
                        Text(tool.name).help(tool.description)
                        MuesliSettingControl(controller: controller, id: setting.id, scopedDefinition: setting)
                    }
                }
            }
            ForEach(unreadable, id: \.self) { name in
                Divider()
                HStack {
                    VStack(alignment: .leading) {
                        Text(name).font(MuesliTheme.headline())
                        Text("Couldn’t read this connection. Remove it to import it again.")
                            .foregroundStyle(MuesliTheme.textSecondary)
                    }
                    Spacer()
                    Button("Remove") { mutate { try $0.removeUnreadable(name) } }
                }
            }
            if busy { ProgressView().controlSize(.small) }
            if let error { Text(error).font(MuesliTheme.caption()).foregroundStyle(MuesliTheme.textSecondary) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .font(MuesliTheme.callout())
        .disabled(busy)
        .task(id: refreshID) {
            do {
                let connections = try await store.loadConnections()
                try Task.checkCancellation()
                items = connections.connections
                unreadable = connections.unreadable
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
        .sheet(item: $source) { source in
            MCPImportSheet(source: source, store: store, discovery: .init(claudePath: claudePath),
                existing: Set((items.map(\.id) + unreadable).map { $0.lowercased() })) {
                self.source = nil
                refresh()
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            mutate { store in
                let url = try result.get()
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize
                guard let size, size <= 256_000 else { throw MCPConnectionError("The connection file exceeds the import limit.") }
                try store.add(MCPServerDefinition.parse(Data(contentsOf: url)))
            }
        }
    }

    @ViewBuilder private var importButtons: some View {
        Button { source = .codex } label: {
            HStack(spacing: 6) {
                OpenAILogoShape()
                    .fill(MuesliTheme.textPrimary)
                    .frame(width: 13, height: 13)
                    .accessibilityHidden(true)
                Text("Import from Codex…")
                    .lineLimit(1)
            }
            .font(MuesliTheme.font(size: 12, weight: .medium))
            .padding(.horizontal, 10)
            .frame(minHeight: 28)
        }
        .buttonStyle(.muesli(.secondary))

        Button { source = .claude } label: {
            HStack(spacing: 6) {
                ClaudeLogoShape()
                    .fill(ClaudeLogoShape.color)
                    .frame(width: 13, height: 13)
                    .accessibilityHidden(true)
                Text("Import from Claude Code…")
                    .lineLimit(1)
            }
            .font(MuesliTheme.font(size: 12, weight: .medium))
            .padding(.horizontal, 10)
            .frame(minHeight: 28)
        }
        .buttonStyle(.muesli(.secondary))

        Menu("Add connection") {
            Button("From server URL…") { source = .remote }
            Button("From Codex JSON file…") { importing = true }
        }.fixedSize()
    }

    private func refresh() {
        refreshID = UUID()
    }

    private func mutate(_ action: @escaping @Sendable (MCPConnectionStore) throws -> Void) {
        guard !busy else { return }
        busy = true
        error = nil
        Task {
            defer { busy = false; refresh() }
            do { try await store.perform(action) }
            catch { self.error = error.localizedDescription }
        }
    }

    private func inspect(_ item: MCPConnection) {
        busy = true
        error = nil
        Task {
            defer { busy = false; refresh() }
            do { inspected = (item.id, item.revision, try await MCPToolSession.inspect(item.server)) }
            catch { self.error = error.localizedDescription }
        }
    }
}

struct MeetingChatMCPPicker: View {
    let store: MCPConnectionStore
    let selected: String?
    let manage: () -> Void
    let choose: (MCPConnection) -> Void
    @State private var items: [MCPConnection] = []
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Connection for this message").font(MuesliTheme.headline())
            Text("The model can send tool arguments, including meeting details, to the selected server.")
                .font(MuesliTheme.caption()).foregroundStyle(MuesliTheme.textSecondary)
            ForEach(items) { item in
                Button { choose(item) } label: {
                    HStack {
                        Text(item.id)
                        if item.id == selected { Image(systemName: "checkmark") }
                    }
                }.help(item.tools.map(\.name).joined(separator: ", "))
            }
            if let error { Text(error).font(MuesliTheme.caption()) }
            Divider()
            Button("Manage connections…", action: manage)
        }.font(MuesliTheme.callout()).padding(14).frame(width: 290, alignment: .leading)
            .task {
                do {
                    let connections = try await store.loadConnections()
                    try Task.checkCancellation()
                    items = connections.connections.filter { !$0.tools.isEmpty }
                    if items.isEmpty && selected == nil && !Task.isCancelled { manage() }
                }
                catch { if !Task.isCancelled { self.error = error.localizedDescription } }
            }
    }
}

struct MCPImportSheet: View {
    let source: MCPImportSource
    let store: MCPConnectionStore
    let discovery: MCPImportDiscovery
    let existing: Set<String>
    let done: () -> Void
    @State private var rows: [MCPImportCandidate] = []
    @State private var project: URL?
    @State private var pickingFolder = false
    @State private var selected: MCPImportCandidate?
    @State private var loading = true
    @State private var error: String?
    @State private var name = ""
    @State private var endpoint = ""
    @State private var bearer = ""
    @State private var addingRemote = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(source == .remote ? "Add a hosted MCP server" : "Import from " + source.rawValue)
                .font(MuesliTheme.title3())
            if source == .remote {
                TextField("Connection name", text: $name)
                TextField("MCP endpoint URL", text: $endpoint)
                TextField("Bearer token environment variable (optional)", text: $bearer)
                Button("Add connection") {
                    addingRemote = true
                }.disabled(name.isEmpty || endpoint.isEmpty || addingRemote)
                if addingRemote { ProgressView("Adding connection…").controlSize(.small) }
            } else {
                HStack {
                    Text(project?.path ?? "User configuration").lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Choose project…") { pickingFolder = true }
                }.disabled(selected != nil)
                if source == .claude {
                    Text("Claude Code checks configured servers when listing connections.")
                        .font(MuesliTheme.caption()).foregroundStyle(MuesliTheme.textSecondary)
                }
                if loading {
                    ProgressView("Finding servers…").controlSize(.small)
                } else if rows.isEmpty && error == nil {
                    Text("No MCP servers found in this configuration.")
                } else if !rows.isEmpty {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach(rows) { row in
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(row.name).font(MuesliTheme.headline())
                                        Text(row.unavailable ?? row.detail).font(MuesliTheme.caption())
                                            .foregroundStyle(MuesliTheme.textSecondary)
                                    }
                                    Spacer()
                                    if selected?.id == row.id {
                                        ProgressView("Importing…").controlSize(.small)
                                            .accessibilityLabel("Importing " + row.name)
                                    } else if existing.contains(row.name.lowercased()) { Text("Already added") }
                                    else if row.unavailable == nil {
                                        Button("Import") { error = nil; selected = row }
                                            .accessibilityLabel("Import " + row.name)
                                    }
                                }
                                Divider()
                            }
                        }
                    }.frame(maxHeight: 300).disabled(selected != nil)
                }
            }
            if let error { Text(error).foregroundStyle(MuesliTheme.warningText) }
            HStack { Spacer(); Button("Close", action: done).keyboardShortcut(.cancelAction) }
        }.font(MuesliTheme.callout()).padding(20).frame(width: 460)
            .task(id: project) {
                guard source != .remote else { return }
                loading = true; rows = []; error = nil
                do {
                    let result = try await discovery.discover(source, project: project)
                    try Task.checkCancellation()
                    rows = result
                } catch {
                    guard !Task.isCancelled else { return }
                    self.error = error.localizedDescription
                }
                loading = false
            }
            .task(id: addingRemote) {
                guard addingRemote else { return }
                defer { addingRemote = false }
                do {
                    let definition = try MCPImportDiscovery.remote(name: name, url: endpoint, bearerVariable: bearer)
                    try await store.perform { try $0.add(definition) }
                    try Task.checkCancellation()
                    done()
                } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
            }
            .task(id: selected?.id) {
                guard let selected else { return }
                do {
                    let definition = try await discovery.definition(for: selected, source: source, project: project)
                    try Task.checkCancellation()
                    try await store.perform { try $0.add(definition) }
                    try Task.checkCancellation()
                    done()
                } catch {
                    guard !Task.isCancelled else { return }
                    self.error = error.localizedDescription
                    self.selected = nil
                }
            }
            .fileImporter(isPresented: $pickingFolder, allowedContentTypes: [.folder]) { result in
                if case .success(let url) = result { project = url }
            }
    }
}
