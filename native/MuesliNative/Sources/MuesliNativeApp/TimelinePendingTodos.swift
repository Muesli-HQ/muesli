import SwiftUI
import MuesliCore

struct TimelinePendingTodos: View {
    let appState: AppState
    let controller: MuesliController
    @State private var items: [TimeTurnerRecapStore.TimelineTodo] = []
    @State private var revision = UUID()
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !items.isEmpty || error != nil {
                TimelinePendingTodosCard(items: items, error: error, complete: complete,
                    openList: { appState.openTimeTurnerTodo() },
                    openRecap: { appState.openTimeTurnerRecap(selection: $0) })
                .padding(.horizontal, MuesliTheme.pageInset)
                .padding(.bottom, MuesliTheme.spacing16)
            }
        }
        .task(id: revision) {
            let db = controller.timeTurnerRecapDatabaseURL
            let root = await controller.visualMemory.initializedHistoryRoot
            guard !Task.isCancelled else { return }
            let read = Task.detached(priority: .utility) {
                try TimeTurnerRecapStore.timelineTodos(root: root, databaseURL: db)
            }
            do {
                let result = try await withTaskCancellationHandler {
                    try await read.value
                } onCancel: { read.cancel() }
                guard !Task.isCancelled else { return }
                items = result
                error = nil
            } catch {
                guard !Task.isCancelled else { return }
                items = []
                self.error = error.localizedDescription
            }
        }
        .onChange(of: appState.timelineHistoryRevision) { _, _ in
            // Local edits and deletions can invalidate the evidence behind a visible task.
            if !items.isEmpty { revision = UUID() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .timeTurnerTodosChanged)) { _ in revision = UUID() }
        .onReceive(DistributedNotificationCenter.default().publisher(for: MuesliNotifications.dataDidChange)) { _ in revision = UUID() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in revision = UUID() }
    }

    private func complete(_ id: String) async {
        let db = controller.timeTurnerRecapDatabaseURL
        do {
            try await Task.detached(priority: .utility) {
                try TimeTurnerRecapStore(databaseURL: db).setTodo(id, completed: true)
            }.value
            items.removeAll { $0.id == id }
            NotificationCenter.default.post(name: .timeTurnerTodosChanged, object: nil)
        } catch { self.error = error.localizedDescription }
    }
}

struct TimelinePendingTodosCard: View {
    private static let timeTurnerIcon = TimeTurnerIcon.image()
    let items: [TimeTurnerRecapStore.TimelineTodo]
    let error: String?
    let complete: (String) async -> Void
    let openList: () -> Void
    let openRecap: (TimeTurnerRecapSelection) -> Void
    @State private var completingIDs: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
            HStack {
                Label {
                    Text("Pending to-dos")
                } icon: {
                    Image(nsImage: Self.timeTurnerIcon).accessibilityHidden(true)
                }
                .font(MuesliTheme.headline())
                .accessibilityLabel("Time Turner pending to-dos")
                .accessibilityAddTraits(.isHeader)
                Spacer()
                Button("View all", action: openList)
                    .accessibilityLabel("View all Time Turner to-dos")
            }
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    if index == 0 || items[index - 1].origin?.selection.key != item.origin?.selection.key {
                        if index > 0 { Divider().padding(.vertical, 4) }
                        if let origin = item.origin { recapLink(origin, isUpdate: false) }
                    }
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        let saving = completingIDs.contains(item.id)
                        Button {
                            guard completingIDs.insert(item.id).inserted else { return }
                            Task {
                                defer { completingIDs.remove(item.id) }
                                await complete(item.id)
                            }
                        } label: {
                            Image(systemName: saving ? "hourglass" : "circle")
                                .frame(width: 28, height: 28)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(saving)
                        .accessibilityLabel((saving ? "Saving completion for " : "Complete ") + item.title)
                        Text(item.title)
                            .font(MuesliTheme.body())
                            .fixedSize(horizontal: false, vertical: true)
                            .help(timing(for: item))
                            .accessibilityValue(timing(for: item))
                        if let update = item.update {
                            Spacer(minLength: 0)
                            recapLink(update, isUpdate: true)
                        }
                    }
                }
            }
            if let error { Text(error).font(MuesliTheme.caption()) }
        }
        .padding(MuesliTheme.spacing16)
        .background(MuesliTheme.backgroundRaised, in: RoundedRectangle(cornerRadius: 12))
    }

    private func timing(for item: TimeTurnerRecapStore.TimelineTodo) -> String {
        var text = "Created " + item.createdAt.formatted(date: .abbreviated, time: .shortened)
        if let update = item.update {
            text += " · Updated " + update.generatedAt.formatted(date: .abbreviated, time: .shortened)
        }
        return text
    }

    private func recapLink(_ source: TimeTurnerRecapStore.TimelineTodo.Source, isUpdate: Bool) -> some View {
        let day = source.selection.dayLabel
        let description = (isUpdate ? "Latest update from " : "Open recap for ") + day
        return Button { openRecap(source.selection) } label: {
            HStack(spacing: 4) {
                Image(systemName: isUpdate ? "arrow.clockwise" : "doc.text")
                Text(isUpdate ? "Updated" : day + " recap")
            }
            .font(MuesliTheme.captionMedium())
            .foregroundStyle(MuesliTheme.textSecondary)
            .frame(minWidth: 28, minHeight: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityLabel(description)
        .help(description + " · Generated " + source.generatedAt.formatted(date: .abbreviated, time: .shortened))
    }
}
