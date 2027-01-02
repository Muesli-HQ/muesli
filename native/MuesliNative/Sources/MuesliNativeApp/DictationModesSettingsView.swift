import AppKit
import SwiftUI
import MuesliCore

struct DictationModesSettingsView: View {
    let appState: AppState
    let controller: MuesliController
    var isHostedCleanupSetupRevealed: Bool = false
    var onRevealHostedCleanupSetup: (() -> Void)? = nil
    @State private var usage: [InsightsUsage] = []
    @State private var loadFailed = false
    @State private var expandedModeID: String?
    @State private var isAddingWebsite = false
    @State private var newWebsiteDraft = ""
    @State private var newWebsiteError: String?
    @State private var templateToSave: DictationMode?
    private let suggestionPreferences = DictationFormattingSuggestionPreferences.shared

    private var modes: [DictationMode] {
        appState.config.dictationModes
    }

    private var cleanupAvailability: DictationModeCleanupAvailability {
        DictationModeCleanupAvailability.resolve(
            dictationProvider: appState.dictationProvider,
            transcriptionBackend: appState.selectedBackend,
            cleanupBackend: appState.selectedPostProcessorBackend,
            config: appState.config,
            availability: appState.settingsModelAvailability,
            isChatGPTAuthenticated: appState.isChatGPTAuthenticated,
            isOpenRouterAuthenticated: appState.isOpenRouterAuthenticated
        )
    }

    private var cleanupModelUsesFixedPrompt: Bool {
        (appState.selectedPostProcessorBackend == .local
            && appState.activePostProcessor.inputFormat != .configurable)
            || (appState.selectedPostProcessorBackend == .gemma4LiteRT
                && Gemma4LiteRTModel.resolved(appState.config.postProcessorGemmaModel) == .muesliCleanupV2)
    }

    private var claimedBundleIDs: [DictationAppFormattingRule] {
        modes.flatMap { mode in
            mode.apps.map { DictationAppFormattingRule(bundleID: $0.bundleID, appName: $0.appName) }
        }
    }

    private var suggestions: [DictationFormattingSuggestion] {
        let limit = modes.isEmpty ? 5 : 3
        return Array(DictationFormattingSuggestion.ranked(
            usage: usage,
            excluding: claimedBundleIDs,
            dismissed: suggestionPreferences.dismissed
        ).prefix(limit))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(Array(modes.enumerated()), id: \.element.id) { index, mode in
                profileRow(mode)
                if index < modes.count - 1 {
                    Divider().background(MuesliTheme.surfaceBorder)
                }
            }

            if !modes.isEmpty {
                Divider().background(MuesliTheme.surfaceBorder)
            }

            HStack(spacing: 10) {
                Button(action: chooseApp) {
                    HStack(spacing: 6) {
                        Image(systemName: "plus")
                            .font(.system(size: 11, weight: .semibold))
                        Text("Add App…")
                            .lineLimit(1)
                    }
                    .font(MuesliTheme.font(size: 12, weight: .medium))
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                }
                .buttonStyle(.muesli(.secondary))

                Button {
                    isAddingWebsite = true
                    newWebsiteError = nil
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "globe")
                            .font(.system(size: 11, weight: .semibold))
                        Text("Add Website")
                            .lineLimit(1)
                    }
                    .font(MuesliTheme.font(size: 12, weight: .medium))
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                }
                .buttonStyle(.muesli(.secondary))
            }

            if isAddingWebsite {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        TextField("mail.google.com or icloud.com/mail", text: $newWebsiteDraft)
                            .font(MuesliTheme.body())
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { submitNewWebsite() }
                        Button {
                            submitNewWebsite()
                        } label: {
                            Text("Add")
                                .font(MuesliTheme.font(size: 12, weight: .medium))
                                .padding(.horizontal, 10)
                                .frame(height: 26)
                        }
                        .buttonStyle(.muesli(.primary))
                        .disabled(newWebsiteDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        Button {
                            isAddingWebsite = false
                            newWebsiteDraft = ""
                            newWebsiteError = nil
                        } label: {
                            Text("Cancel")
                                .font(MuesliTheme.font(size: 12, weight: .medium))
                                .padding(.horizontal, 10)
                                .frame(height: 26)
                        }
                        .buttonStyle(.muesli(.secondary))
                    }
                    if let newWebsiteError {
                        SettingsNote(newWebsiteError, tone: .warning)
                    }
                }
            }

            if !suggestions.isEmpty {
                Divider().background(MuesliTheme.surfaceBorder)
                Text("Most-used apps")
                    .font(MuesliTheme.callout())
                    .foregroundStyle(MuesliTheme.textSecondary)
                ForEach(suggestions) { suggestion in
                    HStack(alignment: .top) {
                        TargetApplicationIconView(
                            appName: suggestion.appName,
                            bundleIdentifier: suggestion.bundleID,
                            size: 28
                        )
                        .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(suggestion.appName).font(MuesliTheme.body())
                            Text("\(suggestion.sessions) dictations" + (suggestion.suggestsLowercaseChat
                                ? " · Try lowercase chat" : ""))
                                .font(MuesliTheme.caption())
                                .foregroundStyle(MuesliTheme.textSecondary)
                        }
                        Spacer()
                        Button("Customize") {
                            NewFeatureDiscovery.shared.markUsed(.appFormatting)
                            let created = controller.addOrRevealDictationAppProfile(
                                bundleID: suggestion.bundleID,
                                appName: suggestion.appName,
                                suggestLowercaseChat: suggestion.suggestsLowercaseChat
                            )
                            expandedModeID = created.id
                        }
                        .fixedSize()
                        .accessibilityLabel("Customize dictation in " + suggestion.appName)
                        Button {
                            suggestionPreferences.dismiss(suggestion.bundleID)
                            NewFeatureDiscovery.shared.markUsed(.appFormatting)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(MuesliTheme.textSecondary)
                                .frame(width: 24, height: 24)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Dismiss suggestion")
                        .accessibilityLabel("Dismiss suggestion for " + suggestion.appName)
                    }
                }
            } else if modes.isEmpty && loadFailed {
                Text("App usage couldn't be loaded.")
                    .font(MuesliTheme.font(.callout))
                    .foregroundStyle(MuesliTheme.textSecondary)
            }

            if !appState.config.dictationFormattingTemplates.isEmpty {
                Divider().background(MuesliTheme.surfaceBorder)
                DisclosureGroup("My templates (\(appState.config.dictationFormattingTemplates.count))") {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(appState.config.dictationFormattingTemplates) { template in
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(template.name).font(MuesliTheme.font(.body).weight(.medium))
                                    Text(template.formatting.apply(to: DictationFormattingTemplate.previewText))
                                        .font(MuesliTheme.font(.caption))
                                        .foregroundStyle(MuesliTheme.textSecondary)
                                }
                                Spacer()
                                trashButton(label: "Remove template " + template.name) {
                                    controller.removeDictationFormattingTemplate(id: template.id)
                                }
                            }
                        }
                    }
                    .padding(.top, 10)
                }
            }
        }
        .onAppear {
            controller.migrateLegacyFormattingRulesToModesIfNeeded()
        }
        .task {
            do { usage = try await controller.insightsSnapshot(range: .thirtyDays).appUsage }
            catch { loadFailed = true }
        }
        .sheet(item: $templateToSave) { mode in
            DictationProfileTemplateSheet(controller: controller, mode: mode)
        }
        .onChange(of: modes.map(\.id)) { oldIDs, newIDs in
            let current = Set(newIDs)
            if let added = newIDs.first(where: { !oldIDs.contains($0) }) {
                expandedModeID = added
            } else if let expandedModeID, !current.contains(expandedModeID) {
                self.expandedModeID = nil
            }
        }
    }

    @ViewBuilder
    private func profileRow(_ mode: DictationMode) -> some View {
        let isExpanded = expandedModeID == mode.id
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    toggleExpansion(mode.id)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(MuesliTheme.textSecondary)
                            .frame(width: 12)
                        profileIcon(mode, size: 28)
                        profileTitle(mode)
                        Spacer()
                        Text(mode.behaviorSummary(
                            savedTemplates: appState.config.dictationFormattingTemplates,
                            cleanupAvailable: cleanupAvailability.canRunCleanup
                        ))
                        .font(MuesliTheme.callout())
                        .foregroundStyle(MuesliTheme.textSecondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(mode.displayName)
                .accessibilityHint(isExpanded ? "Collapse profile settings" : "Expand profile settings")

                trashButton(label: "Remove " + mode.displayName) {
                    controller.removeDictationMode(id: mode.id)
                }
            }

            if isExpanded {
                VStack(alignment: .leading, spacing: 12) {
                    cleanupSection(for: mode)

                    SettingsRow(label: "Formatting") {
                        MuesliSettingControl(controller: controller, id: "dictation_mode_format_preset_" + mode.id)
                    }
                    if mode.formatting != .unchanged {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Preview")
                                .font(MuesliTheme.metadata())
                                .foregroundStyle(MuesliTheme.textSecondary)
                            Text(mode.formatting.apply(to: DictationFormattingTemplate.previewText))
                                .font(MuesliTheme.callout())
                                .textSelection(.enabled)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
                    }
                    DisclosureGroup("Customize style") {
                        VStack(alignment: .leading, spacing: 12) {
                            SettingsRow(label: "Capitalization") {
                                MuesliSettingControl(controller: controller, id: "dictation_mode_format_case_" + mode.id)
                            }
                            SettingsRow(label: "Final period") {
                                MuesliSettingControl(controller: controller, id: "dictation_mode_format_period_" + mode.id)
                            }
                            Button("Save as Template…") { templateToSave = mode }
                                .disabled(mode.formatting == .unchanged)
                        }
                        .padding(.top, 10)
                    }

                    // Preserve editing for any pre-existing multi-trigger profiles.
                    if mode.singleApp == nil && mode.singleWebsite == nil && (!mode.apps.isEmpty || !mode.websites.isEmpty) {
                        Divider().background(MuesliTheme.surfaceBorder)
                        ForEach(mode.apps) { app in
                            HStack(spacing: 8) {
                                TargetApplicationIconView(
                                    appName: app.appName,
                                    bundleIdentifier: app.bundleID,
                                    size: 20
                                )
                                .accessibilityHidden(true)
                                Text(app.appName).font(MuesliTheme.body()).lineLimit(1)
                                Spacer()
                                trashButton(label: "Remove \(app.appName) from \(mode.displayName)") {
                                    controller.removeAppFromDictationMode(modeID: mode.id, bundleID: app.bundleID)
                                }
                            }
                        }
                        ForEach(mode.websites) { site in
                            HStack(spacing: 8) {
                                WebsiteFaviconView(pattern: site.pattern, size: 20)
                                Text(site.pattern).font(MuesliTheme.body()).textSelection(.enabled)
                                Spacer()
                                trashButton(label: "Remove \(site.pattern) from \(mode.displayName)") {
                                    controller.removeWebsiteFromDictationMode(modeID: mode.id, pattern: site.pattern)
                                }
                            }
                        }
                    }
                }
                .padding(.leading, MuesliTheme.spacing16)
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(MuesliTheme.surfaceBorder)
                        .frame(width: 2)
                }
                .padding(.leading, 6)
                .padding(.top, 10)
            }
        }
    }

    @ViewBuilder
    private func cleanupSection(for mode: DictationMode) -> some View {
        switch cleanupAvailability {
        case .ready:
            SettingsRow(label: "AI cleanup", controlWidth: nil) {
                MuesliSettingControl(controller: controller, id: "dictation_mode_cleanup_" + mode.id)
            }
            if mode.cleanup.effectiveEnabled(globalEnabled: appState.config.enablePostProcessor)
                && !cleanupModelUsesFixedPrompt {
                SettingsRow(label: "Cleanup preset") {
                    MuesliSettingControl(controller: controller, id: "dictation_mode_prompt_" + mode.id)
                }
            }
            if appState.dictationProvider.isHosted
                && mode.cleanup.effectiveEnabled(globalEnabled: appState.config.enablePostProcessor) {
                SettingsNote("Applies if hosted dictation falls back to a local model.", tone: .helper)
            }
        case .builtInASR:
            SettingsRow(label: "AI cleanup", controlWidth: nil) {
                MuesliSettingControl(controller: controller, id: "dictation_mode_cleanup_" + mode.id)
            }
        case .needsLocalModelDownload:
            SettingsRow(label: "AI cleanup") {
                HStack(spacing: 8) {
                    compactRedirectButton("Download cleanup model", systemImage: "arrow.right") {
                        controller.showModels(category: .postProcessing)
                    }
                    if mode.cleanup == .enabled {
                        Button("Reset") {
                            controller.setSettingFromUI(
                                "dictation_mode_cleanup_" + mode.id,
                                value: "off"
                            )
                        }
                    }
                }
            }
        case .needsHostedSetup(let provider):
            SettingsRow(label: "AI cleanup") {
                HStack(spacing: 8) {
                    if !appState.config.enablePostProcessor && !isHostedCleanupSetupRevealed {
                        compactRedirectButton("Set up \(provider)", systemImage: "arrow.up") {
                            onRevealHostedCleanupSetup?()
                        }
                    } else {
                        Text("Finish \(provider) setup above")
                            .font(MuesliTheme.callout())
                            .foregroundStyle(MuesliTheme.textSecondary)
                    }
                    if mode.cleanup == .enabled {
                        Button("Reset") {
                            controller.setSettingFromUI(
                                "dictation_mode_cleanup_" + mode.id,
                                value: "off"
                            )
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func profileIcon(_ mode: DictationMode, size: CGFloat) -> some View {
        if let app = mode.singleApp {
            TargetApplicationIconView(
                appName: app.appName,
                bundleIdentifier: app.bundleID,
                size: size
            )
            .accessibilityHidden(true)
        } else if let site = mode.singleWebsite {
            WebsiteFaviconView(pattern: site.pattern, size: size)
        } else if let firstApp = mode.apps.first {
            TargetApplicationIconView(
                appName: firstApp.appName,
                bundleIdentifier: firstApp.bundleID,
                size: size
            )
            .accessibilityHidden(true)
        } else if let firstSite = mode.websites.first {
            WebsiteFaviconView(pattern: firstSite.pattern, size: size)
        } else {
            Image(systemName: "globe")
                .font(.system(size: max(11, size * 0.46), weight: .medium))
                .foregroundStyle(MuesliTheme.textSecondary)
                .frame(width: size, height: size)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private func profileTitle(_ mode: DictationMode) -> some View {
        if mode.singleApp != nil || mode.singleWebsite != nil {
            Text(mode.displayName)
                .font(MuesliTheme.body())
                .foregroundStyle(MuesliTheme.textPrimary)
        } else {
            VStack(alignment: .leading, spacing: 2) {
                Text(mode.displayName)
                    .font(MuesliTheme.body())
                    .foregroundStyle(MuesliTheme.textPrimary)
                Text(mode.triggerSummary)
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textSecondary)
            }
        }
    }

    private func trashButton(label: String, action: @escaping () -> Void) -> some View {
        Button(role: .destructive, action: action) {
            Image(systemName: "trash")
                .font(.system(size: 12))
                .foregroundStyle(MuesliTheme.destructiveText)
                .frame(width: 28, height: 28)
        }
        .buttonStyle(.muesli(.quiet))
        .help(label)
        .accessibilityLabel(label)
    }

    private func compactRedirectButton(
        _ title: String,
        systemImage: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.system(size: 11, weight: .semibold))
                Text(title)
                    .lineLimit(1)
            }
            .font(MuesliTheme.font(size: 12, weight: .medium))
            .padding(.horizontal, 10)
            .frame(height: 26)
        }
        .buttonStyle(.muesli(.secondary))
    }

    private func toggleExpansion(_ modeID: String) {
        NewFeatureDiscovery.shared.markUsed(.appFormatting)
        expandedModeID = (expandedModeID == modeID) ? nil : modeID
    }

    private func chooseApp() {
        controller.chooseDictationFormattingApp { bundleID, name in
            NewFeatureDiscovery.shared.markUsed(.appFormatting)
            let created = controller.addOrRevealDictationAppProfile(bundleID: bundleID, appName: name)
            expandedModeID = created.id
        }
    }

    private func submitNewWebsite() {
        let result = controller.addOrRevealDictationWebsiteProfile(rawPattern: newWebsiteDraft)
        if let error = result.error {
            newWebsiteError = error
        } else if let mode = result.mode {
            NewFeatureDiscovery.shared.markUsed(.appFormatting)
            expandedModeID = mode.id
            newWebsiteDraft = ""
            newWebsiteError = nil
            isAddingWebsite = false
        }
    }
}

private struct DictationProfileTemplateSheet: View {
    let controller: MuesliController
    let mode: DictationMode
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var saving = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Save a writing template").font(MuesliTheme.font(.title2).bold())
            Text("Reuse this style in other profiles. Each profile keeps its own copy of the formatting.")
                .font(MuesliTheme.font(.callout))
                .foregroundStyle(MuesliTheme.textSecondary)
            TextField("Template name", text: $name)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("Template name")
                .disabled(saving)
            Text(mode.formatting.apply(to: DictationFormattingTemplate.previewText))
                .font(MuesliTheme.font(.callout))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
            if let errorMessage {
                SettingsNote(errorMessage, tone: .error)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
                Button("Save Template") {
                    saving = true
                    Task { @MainActor in
                        defer { saving = false }
                        do {
                            try await controller.saveDictationFormattingTemplate(name: name, from: mode)
                            dismiss()
                        } catch { errorMessage = error.localizedDescription }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(saving || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(24)
        .frame(width: 440)
    }
}
