import AppKit
import SwiftUI
import MuesliCore
import UniformTypeIdentifiers

private enum DictionaryRowMetrics {
    static let thresholdWidth: CGFloat = 76
    static let actionButtonSize: CGFloat = 28
    static let suggestionPageSize = 10
}

struct DictionaryView: View {
    let appState: AppState
    let controller: MuesliController

    @State private var selection: CustomWord.Kind = .vocabulary
    @State private var isAdding = false
    @State private var isShowingAccessibilityPrompt = false
    @State private var suggestionPage = 0
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: MuesliTheme.spacing24) {
                header
                sectionToolbar
                    .featureTourTarget(.spokenShortcuts)
                if selection == .vocabulary, let suggestion = appState.config.shortcutUpgradeSuggestions.first {
                    shortcutUpgradeReview(suggestion)
                }
                if selection == .vocabulary, !appState.config.dictionarySuggestions.isEmpty {
                    suggestionList
                }
                wordList
            }
            .padding(.horizontal, MuesliTheme.spacing32)
            .padding(.top, MuesliTheme.pageTop)
            .padding(.bottom, MuesliTheme.spacing32)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(MuesliTheme.backgroundBase)
        .onAppear {
            controller.reconcilePendingDictionaryCorrectionAccessibilityEnable()
        }
        .onChange(of: appState.activeFeatureTourTarget, initial: true) { _, target in
            if target == .dictionarySuggestions { selection = .vocabulary }
            if target == .spokenShortcuts { selection = .shortcut }
        }
        .sheet(isPresented: $isAdding) {
            DictionaryEntryEditor(kind: selection, original: nil, controller: controller)
        }
        .alert("Enable Accessibility?", isPresented: $isShowingAccessibilityPrompt) {
            Button("Cancel", role: .cancel) {
                controller.cancelDictionaryCorrectionAccessibilityEnableRequest()
            }
            Button("Enable") {
                controller.requestDictionaryCorrectionAccessibilityEnable()
            }
        } message: {
            Text("Vocabulary suggestions briefly read focused app text via Accessibility after dictation. Grant access, then relaunch muesli to turn suggestions on.")
        }
        .alert(
            "Vocabulary",
            isPresented: Binding(
                get: { appState.dictionaryFileMessage != nil },
                set: { if !$0 { appState.dictionaryFileMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) { appState.dictionaryFileMessage = nil }
        } message: {
            Text(appState.dictionaryFileMessage ?? "")
        }
    }

    private var header: some View {
        HStack {
            Text("Vocabulary")
                .font(MuesliTheme.title1())
                .foregroundStyle(MuesliTheme.textPrimary)
            Spacer()
            Button {
                importDictionary()
            } label: {
                actionLabel("Import", systemImage: "square.and.arrow.down", busy: appState.dictionaryFileOperation == .importing)
            }
            .buttonStyle(.muesli(.secondary))
            .disabled(appState.dictionaryFileOperation != nil)
            .help("Import words and shortcuts from JSON")
            Button {
                exportDictionary()
            } label: {
                actionLabel("Export", systemImage: "square.and.arrow.up", busy: appState.dictionaryFileOperation == .exporting)
            }
            .buttonStyle(.muesli(.secondary))
            .disabled(appState.dictionaryFileOperation != nil)
            .help("Export all words and shortcuts as JSON")
        }
    }

    private var sectionToolbar: some View {
        ViewThatFits(in: .horizontal) {
            HStack {
                tabs
                Spacer()
                sectionActions
            }
            VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
                tabs
                sectionActions
            }
        }
    }

    private var tabs: some View {
        Picker("Vocabulary section", selection: $selection) {
            Text("Words").tag(CustomWord.Kind.vocabulary)
            Text("Shortcuts").tag(CustomWord.Kind.shortcut)
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .tint(MuesliTheme.accent)
        .fixedSize()
    }

    @ViewBuilder private var sectionActions: some View {
        if selection == .vocabulary {
            Toggle(
                "Vocabulary suggestions",
                isOn: Binding(
                    get: { appState.config.enableDictionaryCorrectionPrompts },
                    set: { handleDictionaryCorrectionPromptsToggle($0) }
                )
            )
            .toggleStyle(.switch)
            .tint(MuesliTheme.toggleAccent)
            .font(MuesliTheme.caption())
            .foregroundStyle(MuesliTheme.textSecondary)
            .help("Briefly reads focused app text after dictation to detect corrections.")
            .featureTourTarget(.dictionarySuggestions)
        }
        Button {
            isAdding = true
        } label: {
            actionLabel(selection == .vocabulary ? "Add word" : "Add shortcut", systemImage: "plus", busy: false)
        }
        .buttonStyle(.muesli(.secondary))
    }

    private func actionLabel(_ title: String, systemImage: String, busy: Bool) -> some View {
        HStack(spacing: 6) {
            if busy {
                ProgressView().controlSize(.mini)
            } else {
                Image(systemName: systemImage)
            }
            Text(title)
        }
        .font(MuesliTheme.font(size: 12, weight: .medium))
        .padding(.horizontal, MuesliTheme.spacing12)
        .padding(.vertical, MuesliTheme.spacing8)
    }

    private func handleDictionaryCorrectionPromptsToggle(_ enabled: Bool) {
        if controller.setDictionaryCorrectionPromptsFromToggle(enabled) == .needsAccessibilityPermission {
            isShowingAccessibilityPrompt = true
        }
    }

    private func importDictionary() {
        let panel = NSOpenPanel()
        panel.title = "Import vocabulary and shortcuts"
        panel.message = "Choose a JSON dictionary file"
        panel.prompt = "Import"
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canCreateDirectories = false

        presentFilePanel(panel) { url in controller.importDictionary(from: url) }
    }

    private func exportDictionary() {
        let panel = NSSavePanel()
        panel.title = "Export vocabulary and shortcuts"
        panel.prompt = "Export"
        panel.nameFieldStringValue = "muesli-dictionary.json"
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true

        presentFilePanel(panel) { url in controller.exportDictionary(to: url) }
    }

    private func presentFilePanel(_ panel: NSSavePanel, onPick: @escaping (URL) -> Void) {
        NSApp.activate()
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            panel.beginSheetModal(for: window) { response in
                guard response == .OK, let url = panel.url else { return }
                onPick(url)
            }
        } else {
            panel.begin { response in
                guard response == .OK, let url = panel.url else { return }
                onPick(url)
            }
        }
    }

    private func shortcutUpgradeReview(_ suggestion: ShortcutUpgradeSuggestion) -> some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
            HStack {
                Text("Suggested shortcut")
                    .font(MuesliTheme.headline())
                Spacer()
                let count = appState.config.shortcutUpgradeSuggestions.count
                if count > 1 {
                    Text("\(count) to review")
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textSecondary)
                }
            }
            Text(verbatim: "\(suggestion.trigger) → \(suggestion.expansion)")
                .font(MuesliTheme.body())
                .textSelection(.enabled)
                .accessibilityLabel(Text(verbatim: "\(suggestion.trigger) expands to \(suggestion.expansion)"))
            HStack(spacing: MuesliTheme.spacing8) {
                Button {
                    controller.resolveShortcutUpgradeSuggestion(suggestion, addShortcut: true)
                } label: {
                    actionLabel("Add to Shortcuts", systemImage: "plus", busy: false)
                }
                .buttonStyle(.muesli(.primary))
                Button {
                    controller.resolveShortcutUpgradeSuggestion(suggestion, addShortcut: false)
                } label: {
                    actionLabel("Add to Words", systemImage: "character.book.closed", busy: false)
                }
                .buttonStyle(.muesli(.secondary))
            }
        }
        .foregroundStyle(MuesliTheme.textPrimary)
        .padding(MuesliTheme.spacing16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(MuesliTheme.backgroundRaised, in: RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium))
        .overlay {
            RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium)
                .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
                .allowsHitTesting(false)
        }
    }

    private var suggestionList: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Suggested Corrections")
                        .font(MuesliTheme.headline())
                        .foregroundStyle(MuesliTheme.textPrimary)
                    Text("Corrections muesli noticed by briefly reading focused app text after dictation.")
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textTertiary)
                }
                Spacer()
            }
            .padding(.horizontal, MuesliTheme.spacing16)
            .padding(.vertical, MuesliTheme.spacing12)

            Divider().background(MuesliTheme.surfaceBorder)

            ForEach(visibleDictionarySuggestions) { suggestion in
                DictionarySuggestionRow(suggestion: suggestion, controller: controller)
                Divider().background(MuesliTheme.surfaceBorder)
            }

            if suggestionPageCount > 1 {
                suggestionPaginationControls
            }
        }
        .background(MuesliTheme.backgroundRaised)
        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium))
        .overlay(
            RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium)
                .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
        )
    }

    private var visibleDictionarySuggestions: [DictionarySuggestion] {
        let suggestions = appState.config.dictionarySuggestions
        guard !suggestions.isEmpty else { return [] }
        let startIndex = boundedSuggestionPage * DictionaryRowMetrics.suggestionPageSize
        let endIndex = min(startIndex + DictionaryRowMetrics.suggestionPageSize, suggestions.count)
        return Array(suggestions[startIndex..<endIndex])
    }

    private var suggestionPageCount: Int {
        let count = appState.config.dictionarySuggestions.count
        guard count > 0 else { return 0 }
        return (count + DictionaryRowMetrics.suggestionPageSize - 1) / DictionaryRowMetrics.suggestionPageSize
    }

    private var boundedSuggestionPage: Int {
        min(max(suggestionPage, 0), max(suggestionPageCount - 1, 0))
    }

    private var suggestionRangeText: String {
        let count = appState.config.dictionarySuggestions.count
        guard count > 0 else { return "" }
        let start = boundedSuggestionPage * DictionaryRowMetrics.suggestionPageSize + 1
        let end = min(start + DictionaryRowMetrics.suggestionPageSize - 1, count)
        return "\(start)-\(end) of \(count)"
    }

    private var suggestionPaginationControls: some View {
        HStack(spacing: MuesliTheme.spacing8) {
            Text(suggestionRangeText)
                .font(MuesliTheme.caption())
                .foregroundStyle(MuesliTheme.textTertiary)

            Spacer()

            DictionaryIconButton(
                systemName: "chevron.left",
                label: "Previous suggestions",
                tint: MuesliTheme.textSecondary,
                isDisabled: boundedSuggestionPage == 0
            ) {
                suggestionPage = max(boundedSuggestionPage - 1, 0)
            }

            DictionaryIconButton(
                systemName: "chevron.right",
                label: "Next suggestions",
                tint: MuesliTheme.textSecondary,
                isDisabled: boundedSuggestionPage >= suggestionPageCount - 1
            ) {
                suggestionPage = min(boundedSuggestionPage + 1, max(suggestionPageCount - 1, 0))
            }
        }
        .padding(.horizontal, MuesliTheme.spacing16)
        .padding(.vertical, MuesliTheme.spacing8)
    }

    private var wordList: some View {
        let entries = appState.config.customWords.filter { $0.kind == selection }
        return VStack(spacing: 0) {
            if entries.isEmpty {
                emptyState
            } else {
                ForEach(entries) { word in
                    DictionaryWordEditorRow(word: word, controller: controller)
                    Divider().background(MuesliTheme.surfaceBorder)
                }
            }
        }
        .background(MuesliTheme.backgroundRaised)
        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium))
        .overlay(
            RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium)
                .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
        )
    }

    private var emptyState: some View {
        VStack(spacing: MuesliTheme.spacing8) {
            Image(systemName: selection == .vocabulary ? "character.book.closed" : "text.insert")
                .font(.system(size: 28))
                .foregroundStyle(MuesliTheme.textTertiary)
            Text(selection == .vocabulary ? "No words yet" : "No shortcuts yet")
                .font(MuesliTheme.body())
                .foregroundStyle(MuesliTheme.textSecondary)
            Text(selection == .vocabulary ? "Add a preferred spelling and any common mishearings." : "Add a spoken phrase and the text it should insert.")
                .font(MuesliTheme.caption())
                .foregroundStyle(MuesliTheme.textTertiary)
        }
        .frame(maxWidth: .infinity)
        .padding(MuesliTheme.spacing32)
    }
}

private struct DictionarySuggestionRow: View {
    let suggestion: DictionarySuggestion
    let controller: MuesliController

    var body: some View {
        HStack(spacing: MuesliTheme.spacing8) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: MuesliTheme.spacing8) {
                    Text(suggestion.observed)
                        .font(MuesliTheme.body())
                        .foregroundStyle(MuesliTheme.textPrimary)
                        .lineLimit(1)
                    Image(systemName: "arrow.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(MuesliTheme.textTertiary)
                    Text(suggestion.replacement)
                        .font(MuesliTheme.body())
                        .foregroundStyle(MuesliTheme.textPrimary)
                        .lineLimit(1)
                }
                Text(detailText)
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textTertiary)
                    .lineLimit(1)
            }
            Spacer()
            DictionaryIconButton(
                systemName: "checkmark",
                label: "Add correction",
                tint: MuesliTheme.accent
            ) {
                controller.acceptDictionarySuggestion(id: suggestion.id)
            }
            DictionaryIconButton(
                systemName: "xmark",
                label: "Dismiss correction",
                tint: MuesliTheme.textTertiary
            ) {
                controller.dismissDictionarySuggestion(id: suggestion.id)
            }
        }
        .padding(.horizontal, MuesliTheme.spacing16)
        .padding(.vertical, MuesliTheme.spacing12)
    }

    private var detailText: String {
        var parts = ["Seen \(suggestion.occurrenceCount)x"]
        if !suggestion.appDisplayName.isEmpty {
            parts.append(suggestion.appDisplayName)
        }
        return parts.joined(separator: " | ")
    }
}

private struct DictionaryWordEditorRow: View {
    let word: CustomWord
    let controller: MuesliController

    @State private var editing = false

    var body: some View {
        HStack(spacing: MuesliTheme.spacing8) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: MuesliTheme.spacing8) {
                    Text(word.kind == .vocabulary ? word.targetWord : word.word)
                        .font(MuesliTheme.body())
                        .foregroundStyle(MuesliTheme.textPrimary)
                    if let importSource = word.importSource, !importSource.isEmpty {
                        Text("Imported from \(importSource)")
                            .font(MuesliTheme.metadata())
                            .foregroundStyle(MuesliTheme.textSecondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(MuesliTheme.surfacePrimary)
                            .clipShape(Capsule())
                    }
                }
                if word.kind == .shortcut {
                    Text(word.targetWord.isEmpty ? "Removes the spoken phrase" : "Inserts  ·  \(word.targetWord)")
                        .font(MuesliTheme.callout())
                        .foregroundStyle(MuesliTheme.textSecondary)
                        .lineLimit(3)
                }
                if !word.aliases.isEmpty {
                    let label = word.kind == .vocabulary ? "Also heard as" : "Also triggered by"
                    Text("\(label)  ·  \(word.aliases.joined(separator: ", "))")
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textSecondary)
                }
            }
            Spacer()
            DictionaryIconButton(systemName: "pencil", label: "Edit entry", tint: MuesliTheme.textSecondary) {
                editing = true
            }
            if word.kind == .shortcut, !word.targetWord.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                DictionaryIconButton(systemName: "arrow.left", label: "Move to Words", tint: MuesliTheme.textSecondary) {
                    controller.moveShortcutToWords(id: word.id)
                }
                .accessibilityLabel("Move \(word.word) to Words")
            }
            DictionaryIconButton(systemName: "trash", label: "Delete \(word.word)",
                                 tint: MuesliTheme.destructiveText, weight: .regular, role: .destructive) {
                controller.removeCustomWord(id: word.id)
            }
        }
        .padding(.horizontal, MuesliTheme.spacing16)
        .padding(.vertical, MuesliTheme.spacing12)
        .sheet(isPresented: $editing) {
            DictionaryEntryEditor(kind: word.kind, original: word, controller: controller)
        }
    }
}

struct DictionaryEntryEditor: View {
    @Environment(\.dismiss) private var dismiss
    private let shortcut: Bool
    @State private var word: String
    @State private var replacement: String
    @State private var aliases: [String]
    @State private var addingAlias = false
    @State private var pendingAlias = ""
    @FocusState private var aliasFieldFocused: Bool
    @State private var threshold: Double

    @State private var saveError: String?
    @State private var original: CustomWord?
    let controller: MuesliController

    init(kind: CustomWord.Kind, original: CustomWord?, controller: MuesliController) {
        _original = State(initialValue: original)
        self.controller = controller
        shortcut = kind == .shortcut
        _word = State(initialValue: (kind == .shortcut ? original?.word : original?.targetWord) ?? "")
        _replacement = State(initialValue: original?.replacement ?? "")
        _aliases = State(initialValue: original?.aliases ?? [])
        _threshold = State(initialValue: original?.matchingThreshold ?? 0.85)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
            Text(shortcut ? (original == nil ? "Add shortcut" : "Edit shortcut") : (original == nil ? "Add word" : "Edit word"))
                .font(MuesliTheme.headline())
            TextField(shortcut ? "Spoken phrase" : "Preferred spelling", text: $word)
            if shortcut {
                TextField("Replacement text", text: $replacement, axis: .vertical)
            }
            aliasEditor
            if !shortcut {
                HStack {
                    Text("Matching threshold")
                    ThresholdEditor(value: $threshold)
                }
            }
            if let saveError {
                Text(saveError)
                    .font(MuesliTheme.callout())
                    .foregroundStyle(MuesliTheme.destructiveText)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") { commit() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(addingAlias || trimmedWord.isEmpty || (shortcut && replacement.isEmpty && original?.replacement != ""))
            }
        }
        .font(MuesliTheme.body())
        .textFieldStyle(.roundedBorder)
        .padding(MuesliTheme.spacing24)
        .frame(minWidth: 340, idealWidth: 420)
    }

    private var aliasEditor: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
            HStack {
                Text(shortcut ? "Alternate spoken phrases" : "Common mishearings")
                    .font(MuesliTheme.callout())
                Spacer()
                Button {
                    addingAlias = true
                } label: {
                    Label("Add alias", systemImage: "plus")
                }
                .disabled(addingAlias)
            }
            if !aliases.isEmpty {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(Array(aliases.enumerated()), id: \.offset) { index, alias in
                            HStack {
                                Text(alias)
                                    .lineLimit(1)
                                    .help(alias)
                                Spacer()
                                DictionaryIconButton(systemName: "xmark", label: "Remove \(alias)",
                                                     tint: MuesliTheme.textSecondary) {
                                    aliases.remove(at: index)
                                }
                            }
                        }
                    }
                }
                .frame(height: CGFloat(min(aliases.count, 5)) * DictionaryRowMetrics.actionButtonSize)
            }
            if addingAlias {
                HStack(spacing: MuesliTheme.spacing8) {
                    TextField(shortcut ? "Alternate spoken phrase" : "Misheard word or phrase", text: $pendingAlias)
                        .focused($aliasFieldFocused)
                        .task {
                            await Task.yield()
                            guard !Task.isCancelled else { return }
                            aliasFieldFocused = true
                        }
                        .onSubmit(confirmAlias)
                    DictionaryIconButton(systemName: "checkmark", label: "Confirm alias", tint: MuesliTheme.textPrimary,
                                         isDisabled: trimmedAlias.isEmpty || duplicateAlias, action: confirmAlias)
                    DictionaryIconButton(systemName: "xmark", label: "Discard alias", tint: MuesliTheme.textSecondary) {
                        pendingAlias = ""
                        addingAlias = false
                    }
                }
                if duplicateAlias {
                    Text("This alias is already listed.")
                        .font(MuesliTheme.callout())
                        .foregroundStyle(MuesliTheme.textSecondary)
                }
            }
        }
    }

    private var trimmedAlias: String {
        pendingAlias.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var duplicateAlias: Bool {
        aliases.contains { $0.caseInsensitiveCompare(trimmedAlias) == .orderedSame }
    }

    private func confirmAlias() {
        guard addingAlias, !trimmedAlias.isEmpty, !duplicateAlias else { return }
        aliases.append(trimmedAlias)
        pendingAlias = ""
        addingAlias = false
    }

    private func commit() {
        let savedWord = !shortcut && word == original?.targetWord ? word : trimmedWord
        let entry = CustomWord(id: original?.id ?? UUID(), word: savedWord,
                               replacement: shortcut ? replacement : nil, matchingThreshold: threshold,
                               aliases: aliases, kind: shortcut ? .shortcut : .vocabulary,
                               importSource: original?.importSource)
        if let original {
            if let error = controller.updateCustomWord(entry, replacing: original) {
                saveError = error
                return
            }
        } else if let error = controller.addCustomWord(entry) {
            saveError = error
            return
        }
        dismiss()
    }

    private var trimmedWord: String {
        word.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private struct ThresholdEditor: View {
    @Binding var value: Double

    @State private var isPresented = false
    @State private var draftPercent = ""

    private static let bounds = 0.70...0.95
    private static let sliderTint = Color.adaptive(dark: 0xFFFFFF, light: 0x000000)

    var body: some View {
        Button {
            draftPercent = Self.percentString(for: value)
            isPresented = true
        } label: {
            HStack(spacing: 3) {
                Text(Self.label(for: value))
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
            }
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(MuesliTheme.textSecondary)
                .padding(.horizontal, 8)
                .frame(minHeight: 28)
        }
        .buttonStyle(.muesli(.secondary))
        .frame(width: DictionaryRowMetrics.thresholdWidth, alignment: .leading)
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            thresholdPopover
        }
        .help("Matching threshold")
        .accessibilityLabel("Matching threshold")
        .accessibilityValue(Self.label(for: value))
    }

    private static func label(for value: Double) -> String {
        "\(Int(round(value * 100)))%"
    }

    private static func percentString(for value: Double) -> String {
        "\(Int(round(clamp(value) * 100)))"
    }

    private static func clamp(_ value: Double) -> Double {
        min(max(value, bounds.lowerBound), bounds.upperBound)
    }

    private var thresholdPopover: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
            HStack {
                Text("Threshold")
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textTertiary)
                Spacer()
                HStack(spacing: 4) {
                    TextField("85", text: $draftPercent)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .frame(width: 48)
                        .onSubmit(commitDraftPercent)
                    Text("%")
                        .font(MuesliTheme.font(size: 12, weight: .medium))
                        .foregroundStyle(MuesliTheme.textSecondary)
                }
            }

            ThresholdSlider(
                value: Binding(
                    get: { Self.clamp(value) },
                    set: { newValue in
                        value = Self.clamp(newValue)
                        draftPercent = Self.percentString(for: value)
                    }
                ),
                bounds: Self.bounds,
                tint: Self.sliderTint
            )

            HStack {
                Text("70%")
                Spacer()
                Text("95%")
            }
            .font(.system(size: 10, weight: .medium, design: .monospaced))
            .foregroundStyle(MuesliTheme.textTertiary)
        }
        .padding(MuesliTheme.spacing16)
        .frame(width: 240)
        .onAppear {
            draftPercent = Self.percentString(for: value)
        }
        .onChange(of: value) { _, newValue in
            draftPercent = Self.percentString(for: newValue)
        }
    }

    private func commitDraftPercent() {
        let normalized = draftPercent.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "%", with: "")
        guard let percent = Double(normalized) else {
            draftPercent = Self.percentString(for: value)
            return
        }
        value = Self.clamp(percent / 100)
        draftPercent = Self.percentString(for: value)
    }
}

private struct ThresholdSlider: View {
    @Binding var value: Double

    let bounds: ClosedRange<Double>
    let tint: Color

    private let trackHeight: CGFloat = 6
    private let thumbSize: CGFloat = 18

    var body: some View {
        GeometryReader { proxy in
            let width = max(proxy.size.width, 1)
            let progress = progress(for: value)
            let thumbX = progress * width

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(MuesliTheme.surfacePrimary)
                    .frame(height: trackHeight)

                Capsule()
                    .fill(tint)
                    .frame(width: max(thumbX, thumbSize / 2), height: trackHeight)

                Circle()
                    .fill(tint)
                    .frame(width: thumbSize, height: thumbSize)
                    .offset(x: min(max(thumbX - thumbSize / 2, 0), width - thumbSize))
                    .shadow(color: .black.opacity(0.18), radius: 2, x: 0, y: 1)
            }
            .frame(height: thumbSize)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        updateValue(locationX: gesture.location.x, width: width)
                    }
            )
        }
        .frame(height: thumbSize)
        .accessibilityElement()
        .accessibilityLabel("Matching threshold")
        .accessibilityValue("\(Int(round(value * 100)))%")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment:
                value = clamped(value + 0.01)
            case .decrement:
                value = clamped(value - 0.01)
            @unknown default:
                break
            }
        }
    }

    private func progress(for value: Double) -> CGFloat {
        CGFloat((clamped(value) - bounds.lowerBound) / (bounds.upperBound - bounds.lowerBound))
    }

    private func updateValue(locationX: CGFloat, width: CGFloat) {
        let progress = min(max(Double(locationX / width), 0), 1)
        let rawValue = bounds.lowerBound + progress * (bounds.upperBound - bounds.lowerBound)
        value = clamped((rawValue * 100).rounded() / 100)
    }

    private func clamped(_ value: Double) -> Double {
        min(max(value, bounds.lowerBound), bounds.upperBound)
    }
}

private struct DictionaryIconButton: View {
    let systemName: String
    let label: String
    let tint: Color
    var weight: Font.Weight = .bold
    var role: ButtonRole? = nil
    var isDisabled = false
    let action: () -> Void

    var body: some View {
        Button(role: role, action: action) {
            Image(systemName: systemName)
                .font(.system(size: 11, weight: weight))
                .foregroundStyle(tint)
                .frame(
                    width: DictionaryRowMetrics.actionButtonSize,
                    height: DictionaryRowMetrics.actionButtonSize
                )
        }
        .buttonStyle(.muesli(.quiet))
        .disabled(isDisabled)
        .help(label)
        .accessibilityLabel(label)
    }
}
