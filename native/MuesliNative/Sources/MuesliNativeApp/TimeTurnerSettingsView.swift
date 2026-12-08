import AppKit
import SwiftUI
import Combine
import UniformTypeIdentifiers
import MuesliCore

/// Shared by the dashboard sheet and Experimental settings.
struct TimeTurnerSettingsView: View {
    let controller: MuesliController
    let appState: AppState
    @State private var presentationCatalog = SettingsPresentationCatalog()
    @State private var exclusionNames: [String: String] = [:]
    @State private var domainDraft = ""
    @State private var domainError: String?
    @State private var setup = false
    @State private var chooseDisplays = false
    @State private var screen = CGPreflightScreenCaptureAccess()
    @State private var accessibility = AXIsProcessTrusted()
    private var memory: VisualMemoryController { controller.visualMemory }
    private var exclusions: [String] {
        appState.config.timeTurnerExcludedApps.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.sorted()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing24) {
            section("Time Turner", icon: TimeTurnerIcon.image()) {
                SettingsRow(label: "Screen history", description: "Searchable snapshots stored on this Mac.", controlWidth: nil) {
                    if appState.config.timeTurnerEnabled {
                        MuesliSettingControl(controller: controller, id: "time_turner_enabled")
                    } else {
                        Button("Set up…") { setup = true }
                    }
                }
                .featureTourTarget(appState.config.timeTurnerEnabled ? nil : .excludedWebsites)
                .id(appState.config.timeTurnerEnabled ? "screen-history" : FeatureTourTarget.excludedWebsites.rawValue)
                if appState.config.timeTurnerEnabled && (!screen || !accessibility) {
                    SettingsRow(label: "Capture needs permission", controlWidth: nil) {
                        Button("Review access…") { setup = true }
                    }
                }
                if appState.config.timeTurnerEnabled {
                    subsection("Capture")
                    SettingsRow(label: "Pause on inactivity", description: "Pause after 1 minute without keyboard or mouse input. Resume when you return.", controlWidth: nil) {
                        MuesliSettingControl(controller: controller, id: "time_turner_pause_on_inactivity")
                    }
                    SettingsRow(label: "Capture") {
                        MuesliSettingControl(controller: controller, id: "time_turner_capture_scope")
                    }
                    SettingsRow(label: "Displays", description: appState.config.timeTurnerSelectedDisplays.values.sorted().joined(separator: ", "), controlWidth: nil) {
                        Button("Choose displays…") { chooseDisplays = true }
                    }
                    SettingsRow(label: "Check screen every") {
                        MuesliSettingControl(controller: controller, id: "time_turner_interval")
                    }
                    SettingsNote("Saves changed screens only. Automatically resumes after lock or sleep; pauses during meeting screen recording.")
                        .padding(.top, MuesliTheme.spacing8)
                    subsection("Excluded apps")
                    SettingsRow(label: "App exclusions", controlWidth: nil) {
                        Button("Add app…") { chooseExcludedApp() }
                    }
                    ForEach(exclusions, id: \.self) { bundle in
                        HStack(spacing: MuesliTheme.spacing8) {
                            TargetApplicationIconView(appName: bundle, bundleIdentifier: bundle).accessibilityLabel(bundle)
                            Text(exclusionNames[bundle] ?? bundle).font(MuesliTheme.body()).lineLimit(1)
                            Spacer()
                            Button("Remove") { saveExclusions(exclusions.filter { $0 != bundle }) }
                                .accessibilityLabel("Remove \(exclusionNames[bundle] ?? bundle) exclusion")
                        }
                        .padding(.vertical, MuesliTheme.spacing4)
                    }
                    SettingsNote("Sensitive apps and private windows are skipped where detected. Pause before opening private content.")
                        .padding(.top, MuesliTheme.spacing8)
                    subsection("Excluded websites")
                    SettingsRow(label: "Website", description: "Includes its subdomains.") {
                        HStack(spacing: MuesliTheme.spacing8) {
                            TextField("example.com", text: $domainDraft)
                                .font(MuesliTheme.body())
                                .textFieldStyle(.roundedBorder)
                                .onSubmit(addDomain)
                            Button(action: addDomain) { Image(systemName: "plus") }
                                .help("Exclude website")
                                .accessibilityLabel("Exclude website")
                                .disabled(domainDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    .featureTourTarget(.excludedWebsites)
                    .id(FeatureTourTarget.excludedWebsites.rawValue)
                    ForEach(Array(Set(appState.config.timeTurnerExcludedDomains)).sorted(), id: \.self) { domain in
                        HStack(spacing: MuesliTheme.spacing8) {
                            Image(systemName: "globe").foregroundStyle(MuesliTheme.textSecondary)
                            Text(domain.isEmpty ? "Invalid exclusion — remove and add again" : domain)
                                .font(MuesliTheme.body()).textSelection(.enabled)
                            Spacer()
                            Button("Remove") {
                                _ = saveDomains(appState.config.timeTurnerExcludedDomains.filter { $0 != domain })
                            }
                            .accessibilityLabel("Remove \(domain) website exclusion")
                        }
                        .padding(.vertical, MuesliTheme.spacing4)
                    }
                    if let domainError { SettingsNote(domainError, tone: .warning) }
                    SettingsNote("Applies to new screenshots and searchable text. Existing history is unchanged.")
                        .padding(.top, MuesliTheme.spacing8)
                    subsection("Storage & retention")
                    SettingsRow(label: "Keep screenshots for") {
                        MuesliSettingControl(controller: controller, id: "time_turner_screenshot_retention")
                    }
                    SettingsRow(label: "Keep searchable history for") {
                        MuesliSettingControl(controller: controller, id: "time_turner_history_retention")
                    }
                    SettingsRow(label: "Screenshot storage budget") {
                        MuesliSettingControl(controller: controller, id: "time_turner_budget")
                    }
                    SettingsRow(label: "Screenshot storage", controlWidth: nil) {
                        Text(ByteCountFormatter.string(fromByteCount: memory.usedBytes, countStyle: .file))
                            .font(MuesliTheme.body()).foregroundStyle(MuesliTheme.textSecondary)
                    }
                    SettingsRow(label: "Available disk space", controlWidth: nil) {
                        Text(ByteCountFormatter.string(fromByteCount: memory.freeBytes, countStyle: .file))
                            .font(MuesliTheme.body()).foregroundStyle(MuesliTheme.textSecondary)
                    }
                    SettingsNote(estimate).padding(.top, MuesliTheme.spacing8)
                    DisclosureGroup("How retention works") {
                        VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
                            SettingsNote("Screenshots expire sooner if the budget fills. Searchable text uses separate storage.")
                            SettingsNote("Retention starts at capture, even while paused or off. Shorter limits apply to existing history.")
                            SettingsNote("History expiry or deletion also removes its screenshots and recaps, even below the storage budget.")
                        }
                        .padding(.top, MuesliTheme.spacing8)
                    }
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textSecondary)
                    .padding(.top, MuesliTheme.spacing8)
                    if let message = memory.message {
                        SettingsNote(message, tone: .warning).padding(.top, MuesliTheme.spacing8)
                    }
                }
            }
        }
        .environment(\.muesliSettingDefinitions, presentationCatalog.definitions(for: controller))
        .task(id: exclusions) {
            exclusionNames = Dictionary(exclusions.map { ($0, appName($0)) }, uniquingKeysWith: { first, _ in first })
        }
        .onAppear { refresh(); consumeSetupRequest() }
        .onChange(of: appState.requestsTimeTurnerSetup) { _, _ in consumeSetupRequest() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
        .sheet(isPresented: $setup, onDismiss: refresh) { TimeTurnerSetupView(controller: controller, appState: appState) }
        .sheet(isPresented: $chooseDisplays) {
            TimeTurnerDisplaySelectionSheet(controller: controller, selection: appState.config.timeTurnerSelectedDisplays)
        }
    }

    private func subsection(_ title: String) -> some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing16) {
            Divider()
            Text(title)
                .font(MuesliTheme.captionMedium())
                .foregroundStyle(MuesliTheme.textSecondary)
        }
        .padding(.top, MuesliTheme.spacing16)
        .padding(.bottom, MuesliTheme.spacing8)
    }

    private func section(_ title: String, icon: NSImage? = nil, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
            SettingsSectionHeading(title: title, icon: icon)
            VStack(alignment: .leading, spacing: 0, content: content)
                .padding(MuesliTheme.spacing16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(MuesliTheme.backgroundRaised)
                .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium))
                .overlay {
                    RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium)
                        .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
                        .allowsHitTesting(false)
                }
        }
    }
    private func consumeSetupRequest() {
        guard appState.requestsTimeTurnerSetup else { return }
        appState.requestsTimeTurnerSetup = false
        setup = true
    }
    private func refresh() { screen = CGPreflightScreenCaptureAccess(); accessibility = AXIsProcessTrusted(); memory.updateSpace() }
    private func appName(_ bundle: String) -> String {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) else { return bundle }
        return url.deletingPathExtension().lastPathComponent
    }
    private func saveExclusions(_ bundles: [String]) { controller.updateConfig { $0.timeTurnerExcludedApps = bundles.joined(separator: ",") } }
    private func addDomain() {
        guard let domain = TimeTurnerWebsitePrivacy.domain(domainDraft) else {
            domainError = "Enter a website domain or an http/https address. Wildcards are not needed."
            return
        }
        guard saveDomains(Array(Set(appState.config.timeTurnerExcludedDomains + [domain])).sorted()) else { return }
        domainDraft = ""
    }
    private func saveDomains(_ domains: [String]) -> Bool {
        do {
            try controller.persistTimeTurnerCaptureSettings { $0.timeTurnerExcludedDomains = domains }
        } catch {
            domainError = "Website exclusions could not be saved. The previous exclusions are still active."
            return false
        }
        domainError = nil
        return true
    }
    private func chooseExcludedApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]; panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true; panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = "Exclude"
        let completion: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK else { return }
            let selected = panel.urls.compactMap { Bundle(url: $0)?.bundleIdentifier }
            saveExclusions(Array(Set(exclusions + selected)).sorted())
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: completion)
        } else {
            panel.begin(completionHandler: completion)
        }
    }
    private var estimate: String {
        guard let average = memory.averageImageBytes else { return "Storage estimate available after capture." }
        let interval = max(2, Int64(appState.config.timeTurnerInterval) ?? 10)
        let displays = appState.config.timeTurnerCaptureScope == "selected_displays"
            ? appState.config.timeTurnerSelectedDisplays.count
            : (appState.config.timeTurnerCaptureScope == "all_displays" ? max(1, NSScreen.screens.count) : 1)
        let size = ByteCountFormatter.string(fromByteCount: average * Int64(displays) * 28_800 / interval, countStyle: .file)
        return "Estimated \(size) per 8 active hours, before compression."
    }
}

enum TimeTurnerSetupStep: Int {
    case introduction, permissions, displays, storage, reviewAccess

    static func entry(for config: AppConfig, requested: Self) -> Self {
        config.timeTurnerEnabled ? .reviewAccess : requested
    }
}

struct TimeTurnerSetupView: View {
    let controller: MuesliController
    let appState: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var presentationCatalog = SettingsPresentationCatalog()
    @State private var step = 0
    @State private var captureChoice: TimeTurnerCaptureChoice
    @State private var originalChoice: TimeTurnerCaptureChoice
    @State private var displaysInitialized: Bool
    @State private var screen = CGPreflightScreenCaptureAccess()
    @State private var accessibility = AXIsProcessTrusted()
    @State private var enabling = false
    @State private var error: String?
    @State private var permissionRefresh = Timer.publish(every: 2, on: .main, in: .common).autoconnect()
    private var ready: Bool { screen && accessibility }

    init(controller: MuesliController, appState: AppState, initialStep: TimeTurnerSetupStep = .introduction) {
        self.controller = controller
        self.appState = appState
        _step = State(initialValue: TimeTurnerSetupStep.entry(for: appState.config, requested: initialStep).rawValue)
        let choice = TimeTurnerCaptureChoice(config: appState.config)
        _captureChoice = State(initialValue: choice)
        _originalChoice = State(initialValue: choice)
        _displaysInitialized = State(initialValue: choice.scope == .selected || !choice.displays.isEmpty)
    }

    private var reviewingAccess: Bool { step == TimeTurnerSetupStep.reviewAccess.rawValue }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                Label { Text("Time Turner") } icon: { Image(nsImage: TimeTurnerIcon.image()) }.font(MuesliTheme.font(.title2).bold())
                Spacer()
                if !reviewingAccess {
                    Text("\(step + 1) of 4").font(MuesliTheme.font(.caption)).foregroundStyle(.secondary)
                }
            }
            if !reviewingAccess { ProgressView(value: Double(step + 1), total: 4) }
            if step == 0 {
                Text("Your first turn through time").font(MuesliTheme.font(.largeTitle).bold())
                Text("Find the page, conversation or idea you saw earlier—without remembering where it was.").font(MuesliTheme.font(.title3)).foregroundStyle(.secondary)
                Label("Snapshots of your windows or displays, with searchable text", systemImage: "macwindow")
                Label("Stored on this Mac, with a storage limit", systemImage: "internaldrive")
                Label("Pause anytime and choose apps to exclude", systemImage: "hand.raised")
                Text("This enables ongoing screen history, separate from dictation context or meeting recordings. Nothing is captured until you choose Start Time Turner.").font(MuesliTheme.font(.callout)).foregroundStyle(.secondary)
            } else if step == TimeTurnerSetupStep.permissions.rawValue || reviewingAccess {
                Text(ready ? "You're already set" : "A couple of permissions").font(MuesliTheme.font(.title).bold())
                Text(ready ? "Muesli already has the permissions Time Turner needs. No need to grant them again." : "Allow the missing permissions below, then return here. We'll check again automatically.").foregroundStyle(.secondary)
                permissionRow(.screenRecording, detail: "Save images of your selected capture scope.", granted: screen) {
                    PermissionRestartResumeStore.shared.save(.timeTurnerPermissions)
                    FeaturePermission.screenRecording.request()
                    refresh()
                }
                permissionRow(.accessibility, detail: "Identify the focused window and help detect secure fields.", granted: accessibility) {
                    PermissionRestartResumeStore.shared.save(.timeTurnerPermissions)
                    FeaturePermission.accessibility.request()
                    refresh()
                }
                HStack {
                    Button("Check again", action: refresh)
                    Spacer()
                    Button("Manage permissions") {
                        PermissionRestartResumeStore.shared.save(.timeTurnerPermissions)
                        dismiss()
                        controller.showPermissionsSettings()
                    }
                }
            } else if step == TimeTurnerSetupStep.displays.rawValue {
                Text("Which displays do you want to capture?")
                    .font(MuesliTheme.title2())
                TimeTurnerDisplayPicker(choice: $captureChoice, initialized: $displaysInitialized)
            } else {
                Text("Make room for your day").font(MuesliTheme.font(.title).bold())
                VStack(spacing: MuesliTheme.spacing8) {
                    SettingsRow(label: "Check screen every") {
                        MuesliSettingControl(controller: controller, id: "time_turner_interval")
                    }
                    SettingsRow(label: "Screenshot storage budget") {
                        MuesliSettingControl(controller: controller, id: "time_turner_budget")
                    }
                    SettingsRow(label: "Keep screenshots for") {
                        MuesliSettingControl(controller: controller, id: "time_turner_screenshot_retention")
                    }
                    SettingsRow(label: "Keep searchable history for") {
                        MuesliSettingControl(controller: controller, id: "time_turner_history_retention")
                    }
                }
                SettingsNote("Searchable text can outlive screenshots. Retention continues while paused.")
                SettingsNote("Pause before viewing sensitive content. Agents you authorize can read saved history.")
                if !ready { Text("A required permission is missing. Go back to review permissions.").foregroundStyle(.orange) }
            }
            if let error { Text(error).font(MuesliTheme.font(.caption)).foregroundStyle(.red) }
            if step != TimeTurnerSetupStep.displays.rawValue { Spacer(minLength: 0) }
            HStack {
                Button("Not now") { PermissionRestartResumeStore.shared.clear(); dismiss() }.keyboardShortcut(.cancelAction)
                if step > 0 && !reviewingAccess { Button("Back") { PermissionRestartResumeStore.shared.clear(); step -= 1 } }
                Spacer()
                if reviewingAccess {
                    Button("Done") { PermissionRestartResumeStore.shared.clear(); dismiss() }
                        .buttonStyle(.borderedProminent).disabled(!ready)
                } else if step < TimeTurnerSetupStep.storage.rawValue {
                    Button("Continue") {
                        refresh()
                        if step == TimeTurnerSetupStep.permissions.rawValue {
                            guard ready else { return }
                            PermissionRestartResumeStore.shared.clear()
                        }
                        step += 1
                    }.buttonStyle(.borderedProminent).disabled((step == 1 && !ready) || (step == TimeTurnerSetupStep.displays.rawValue && !captureChoice.isValid))
                } else {
                    Button("Start Time Turner") { enable() }
                        .buttonStyle(.borderedProminent).disabled(!ready || enabling || !captureChoice.isValid)
                }
            }
        }.padding(28).frame(width: 560, height: 540).font(MuesliTheme.body())
        .environment(\.muesliSettingDefinitions, presentationCatalog.definitions(for: controller))
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
        .onReceive(permissionRefresh) { _ in refresh() }
    }
    private func refresh() {
        let nextScreen = CGPreflightScreenCaptureAccess(), nextAccessibility = AXIsProcessTrusted()
        if screen != nextScreen { screen = nextScreen }
        if accessibility != nextAccessibility { accessibility = nextAccessibility }
    }
    private func permissionRow(_ permission: FeaturePermission, detail: String, granted: Bool, request: @escaping () -> Void) -> some View {
        HStack {
            Image(systemName: granted ? "checkmark.circle.fill" : "circle").foregroundStyle(granted ? Color.green : Color.secondary)
            VStack(alignment: .leading) { Text(permission.rawValue).bold(); Text(detail).font(MuesliTheme.font(.caption)).foregroundStyle(.secondary) }
            Spacer()
            if granted { Text("Allowed").font(MuesliTheme.font(.caption)) }
            else {
                Button("Allow…", action: request)
            }
        }.padding(14).background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
    }
    private func enable() {
        guard !controller.config.timeTurnerEnabled else { dismiss(); return }
        refresh(); guard ready else {
            ProductAnalytics.event(.time_turner, .activation_finished, outcome: .blocked, fields: [.stage: .permission])
            step = 1; return
        }
        guard captureChoice.isValid else { step = TimeTurnerSetupStep.displays.rawValue; return }
        enabling = true
        Task { @MainActor in
            defer { enabling = false }
            do {
                try await controller.finishTimeTurnerSetup(choice: captureChoice, original: originalChoice)
                ProductAnalytics.event(.time_turner, .activation_finished, outcome: .success)
                PermissionRestartResumeStore.shared.clear()
                dismiss()
            } catch {
                ProductAnalytics.event(.time_turner, .activation_finished, outcome: .failed, fields: [.stage: .setup])
                self.error = error.localizedDescription
            }
        }
    }
}
