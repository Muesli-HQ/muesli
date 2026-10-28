import SwiftUI
import MuesliCore

struct AboutView<AnalyticsControl: View>: View {
    let appState: AppState
    let analyticsControl: AnalyticsControl
    let onShare: (ContributionMilestoneAction) -> Void
    let onOpenManualDiagnosticReport: () -> Void
    let onSetAutomaticDiagnosticIssuePrompts: (Bool) -> Void
    let onCheckForUpdates: () -> Void
    let onPerformUpdateAction: () -> Void
    let onCancelUpdate: () -> Void

    private let githubURL = "https://github.com/Muesli-HQ/muesli"
    private let donateURL = "https://buymeacoffee.com/phequals7"
    private let actionButtonWidth: CGFloat = 136

    private var version: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.2.0"
        return "v\(v)"
    }

    private var appDataPath: String {
        AppIdentity.supportDirectoryURL.path
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: MuesliTheme.spacing32) {
                Text("About")
                    .font(MuesliTheme.title1())
                    .foregroundStyle(MuesliTheme.textPrimary)

                if let banner = updateBanner {
                    updateBannerView(banner)
                }

                // MARK: - App Info
                sectionHeader("App Info")
                aboutCard {
                    aboutRow("Version") {
                        Text(version)
                            .font(.system(size: 15, weight: .semibold, design: .monospaced))
                            .foregroundStyle(MuesliTheme.textPrimary)
                    }

                    Divider().background(MuesliTheme.surfaceBorder)

                    aboutRow("Updates") {
                        updateRowControl
                    }
                }

                if PlusPreviewShareView.enabled {
                    sectionHeader("Muesli Plus Account")
                    aboutCard {
                        PlusPreviewAccountView()
                    }
                }

                // MARK: - Support
                sectionHeader("Support")
                aboutCard {
                    aboutRow("Support Development") {
                        Button {
                            if let url = URL(string: donateURL) { NSWorkspace.shared.open(url) }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "heart.fill")
                                    .font(.system(size: 12))
                                Text("Donate")
                                    .font(MuesliTheme.font(size: 13, weight: .semibold))
                            }
                            .padding(.horizontal, MuesliTheme.spacing20)
                            .padding(.vertical, MuesliTheme.spacing8)
                            .frame(width: actionButtonWidth)
                        }
                        .buttonStyle(.muesli(.success))
                    }

                    Divider().background(MuesliTheme.surfaceBorder)

                    aboutRow("Source Code") {
                        actionButton("GitHub", icon: "arrow.up.right.square") {
                            if let url = URL(string: githubURL) { NSWorkspace.shared.open(url) }
                        }
                    }

                    Divider().background(MuesliTheme.surfaceBorder)

                    aboutRow("Report a Problem") {
                        actionButton("Open Report", icon: "exclamationmark.bubble") {
                            onOpenManualDiagnosticReport()
                        }
                    }

                    Divider().background(MuesliTheme.surfaceBorder)

                    aboutRow("Automatic issue reporting prompts") {
                        Toggle("Auto reporting", isOn: Binding(
                            get: { appState.config.enableAutomaticDiagnosticIssuePrompts },
                            set: onSetAutomaticDiagnosticIssuePrompts
                        ))
                        .toggleStyle(.switch)
                .tint(MuesliTheme.toggleAccent)
                        .labelsHidden()
                        .help("Suggest an anonymized GitHub issue after an app error")
                        .accessibilityLabel("Automatic issue reporting prompts")
                    }
                }

                if ContributionSocialShare.completedWordMilestone(totalWords: appState.dictationStats.totalWords) != nil {
                    sectionHeader("Spread the Word")
                    aboutCard {
                        aboutRow("Share muesli") {
                            HStack(spacing: MuesliTheme.spacing12) {
                                Button("Post on X") { onShare(.tweetAboutMuesli) }
                                Button("LinkedIn") { onShare(.postOnLinkedIn) }
                            }
                            .buttonStyle(.plain)
                            .font(MuesliTheme.callout())
                            .foregroundStyle(MuesliTheme.accentText)
                        }
                    }
                }

                sectionHeader("Privacy")
                aboutCard {
                    VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
                        SettingsRow(label: "Disable anonymous analytics", controlWidth: nil) {
                            analyticsControl
                        }
                        SettingsNote("Stops anonymous usage and error analytics from being sent to TelemetryDeck. Applies immediately on this Mac. Requests already sent cannot be recalled.")
                    }
                }

                // MARK: - Data
                sectionHeader("Data")
                aboutCard {
                    VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
                        Text("App Data Directory")
                            .font(MuesliTheme.body())
                            .foregroundStyle(MuesliTheme.textPrimary)

                        HStack {
                            Text(appDataPath)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(MuesliTheme.textTertiary)
                                .lineLimit(2)
                                .truncationMode(.middle)
                                .frame(maxWidth: .infinity, alignment: .leading)

                            actionButton("Open", icon: "folder") {
                                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: appDataPath)
                            }
                        }
                    }
                }

                // MARK: - Acknowledgements
                sectionHeader("Acknowledgements")
                aboutCard {
                    acknowledgement(
                        name: "FluidAudio by FluidInference",
                        description: "CoreML speech stack powering Parakeet, Qwen3 ASR, Silero VAD, and speaker diarization on Apple Silicon."
                    )
                    Divider().background(MuesliTheme.surfaceBorder)
                    acknowledgement(
                        name: "tinyasr by Dmytro Karaush / Telegram",
                        description: "On-device INT4 speech recognition and language identification across 75 languages. Apache 2.0 license included with the app; Silero VAD is MIT."
                    )
                    Divider().background(MuesliTheme.surfaceBorder)
                    acknowledgement(
                        name: "LocalVQE by localai-org",
                        description: "On-device acoustic echo cancellation powering cleaner meeting transcription."
                    )
                    Divider().background(MuesliTheme.surfaceBorder)
                    acknowledgement(
                        name: "WhisperKit by Argmax",
                        description: "Swift Whisper inference on CoreML/ANE powering the app's Whisper Small, Medium, and Large Turbo backends."
                    )
                    Divider().background(MuesliTheme.surfaceBorder)
                    acknowledgement(name: "MLX and MLX Swift LM by ml-explore",
                        description: "Native Gemma inference and multi-token prediction. MIT licenses included with the app.")
                    Divider().background(MuesliTheme.surfaceBorder)
                    acknowledgement(name: "Hugging Face Transformers and XGrammar",
                        description: "Swift tokenization, Gemma audio algorithms, and constrained tool generation. Apache 2.0 licenses and notices included with the app.")
                    Divider().background(MuesliTheme.surfaceBorder)
                    acknowledgement(name: "MCP Swift SDK and EventSource",
                        description: "Connects chat to MCP servers and reads streamed tool replies. Licenses included with the app.")
                    Divider().background(MuesliTheme.surfaceBorder)
                    acknowledgement(name: "Nunito Sans by the Nunito Sans Project Authors",
                        description: "The app’s typeface, shared with muesli.works. SIL Open Font License included with the app.")
                }

                Spacer(minLength: MuesliTheme.spacing32)
            }
            .padding(.horizontal, MuesliTheme.spacing32)
            .padding(.top, MuesliTheme.pageTop)
            .padding(.bottom, MuesliTheme.spacing32)
        }
        .background(MuesliTheme.backgroundBase)
    }

    // MARK: - Components

    @ViewBuilder
    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(MuesliTheme.font(size: 11, weight: .semibold))
            .foregroundStyle(MuesliTheme.textTertiary)
            .textCase(.uppercase)
            .padding(.leading, 2)
    }

    @ViewBuilder
    private func aboutCard(@ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            content()
        }
        .padding(MuesliTheme.spacing20)
        .background(MuesliTheme.backgroundRaised)
        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium))
        .overlay(
            RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium)
                .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
        )
    }

    private struct UpdateBannerAction {
        let title: String
        let icon: String
        let isPrimary: Bool
        let handler: () -> Void
    }

    private struct UpdateBanner {
        let icon: String
        let title: String
        let message: String
        let tint: Color
        let progress: Double?
        let action: UpdateBannerAction?
        let secondaryAction: UpdateBannerAction?

        init(
            icon: String,
            title: String,
            message: String,
            tint: Color,
            progress: Double? = nil,
            action: UpdateBannerAction? = nil,
            secondaryAction: UpdateBannerAction? = nil
        ) {
            self.icon = icon
            self.title = title
            self.message = message
            self.tint = tint
            self.progress = progress
            self.action = action
            self.secondaryAction = secondaryAction
        }
    }

    @ViewBuilder
    private var updateRowControl: some View {
        switch appState.sparkleUpdateStatus {
        case .idle, .upToDate, .failed:
            actionButton("Check Now", icon: "arrow.triangle.2.circlepath") {
                onCheckForUpdates()
            }
        case .checking:
            updateRowStatus("Checking…")
        case .busy:
            updateRowStatus("Updater busy…")
        case .downloading(let version, let progress):
            if let progress {
                let percent = Int((max(0, min(1, progress)) * 100).rounded())
                updateRowStatus("Downloading \(SparkleUpdatePresentation.formattedVersion(version)) (\(percent)%)…")
            } else {
                updateRowStatus("Downloading \(SparkleUpdatePresentation.formattedVersion(version))…")
            }
        case .available(let version):
            updateRowStatus("\(SparkleUpdatePresentation.formattedVersion(version)) available")
        case .downloaded(let version):
            updateRowStatus("\(SparkleUpdatePresentation.formattedVersion(version)) downloaded")
        case .preparing(let version):
            updateRowStatus("Preparing \(SparkleUpdatePresentation.formattedVersion(version))…")
        case .readyToRestart(let version):
            updateRowStatus("\(SparkleUpdatePresentation.formattedVersion(version)) ready")
        case .installing(let version):
            updateRowStatus("Installing \(SparkleUpdatePresentation.formattedVersion(version))…")
        case .disabled:
            updateRowStatus("Disabled for this build")
        }
    }

    @ViewBuilder
    private func updateRowStatus(_ text: String) -> some View {
        Text(text)
            .font(MuesliTheme.callout())
            .foregroundStyle(MuesliTheme.textSecondary)
            .multilineTextAlignment(.trailing)
    }

    private var updateBanner: UpdateBanner? {
        switch appState.sparkleUpdateStatus {
        case .idle:
            return nil
        case .checking:
            return UpdateBanner(
                icon: "arrow.triangle.2.circlepath",
                title: "Checking for updates",
                message: "Checking for the latest version of muesli.",
                tint: MuesliTheme.transcribing,
                action: appState.canCancelSparkleUpdate ? UpdateBannerAction(
                    title: "Cancel",
                    icon: "xmark",
                    isPrimary: false,
                    handler: onCancelUpdate
                ) : nil
            )
        case .busy(let message):
            return UpdateBanner(
                icon: "clock.arrow.circlepath",
                title: "Updater is busy",
                message: message,
                tint: MuesliTheme.transcribing
            )
        case .available(let version):
            let displayVersion = SparkleUpdatePresentation.formattedVersion(version)
            return UpdateBanner(
                icon: "arrow.up.circle.fill",
                title: "muesli \(displayVersion) is available",
                message: "A newer version of muesli is ready to download and install.",
                tint: MuesliTheme.transcribing,
                action: UpdateBannerAction(
                    title: "Update Now",
                    icon: "arrow.down.circle",
                    isPrimary: true,
                    handler: onPerformUpdateAction
                )
            )
        case .downloading(let version, let progress):
            let displayVersion = SparkleUpdatePresentation.formattedVersion(version)
            let progressLabel = progress.map { " (\(Int((max(0, min(1, $0)) * 100).rounded()))%)" } ?? ""
            return UpdateBanner(
                icon: "arrow.down.circle",
                title: "Downloading muesli \(displayVersion)\(progressLabel)",
                message: "muesli is downloading the update in the background. You can keep working until it is ready to restart.",
                tint: MuesliTheme.transcribing,
                progress: progress,
                action: appState.canCancelSparkleUpdate ? UpdateBannerAction(
                    title: "Cancel",
                    icon: "xmark",
                    isPrimary: false,
                    handler: onCancelUpdate
                ) : nil
            )
        case .downloaded(let version):
            let displayVersion = SparkleUpdatePresentation.formattedVersion(version)
            return UpdateBanner(
                icon: "arrow.up.circle.fill",
                title: "muesli \(displayVersion) is ready to install",
                message: "The update has been downloaded and is ready to install.",
                tint: MuesliTheme.transcribing,
                action: UpdateBannerAction(
                    title: "Install Update",
                    icon: "arrow.down.circle",
                    isPrimary: true,
                    handler: onPerformUpdateAction
                )
            )
        case .preparing(let version):
            let displayVersion = SparkleUpdatePresentation.formattedVersion(version)
            return UpdateBanner(
                icon: "arrow.clockwise.circle.fill",
                title: "Preparing muesli \(displayVersion)",
                message: "Extracting and verifying the update. Restart to Update will appear as soon as it is ready.",
                tint: MuesliTheme.transcribing
            )
        case .readyToRestart(let version):
            let displayVersion = SparkleUpdatePresentation.formattedVersion(version)
            return UpdateBanner(
                icon: "arrow.up.circle.fill",
                title: "muesli \(displayVersion) is ready to install",
                message: "Restart now to apply it, or it will install automatically when you quit.",
                tint: MuesliTheme.success,
                action: UpdateBannerAction(
                    title: "Restart to Update",
                    icon: "arrow.clockwise",
                    isPrimary: true,
                    handler: onPerformUpdateAction
                )
            )
        case .installing(let version):
            let displayVersion = SparkleUpdatePresentation.formattedVersion(version)
            return UpdateBanner(
                icon: "arrow.down.circle.fill",
                title: "Installing muesli \(displayVersion)",
                message: "Applying the update. muesli will relaunch when installation finishes.",
                tint: MuesliTheme.transcribing
            )
        case .upToDate:
            return UpdateBanner(
                icon: "checkmark.circle.fill",
                title: "muesli is up to date",
                message: "No updates are required at the moment.",
                tint: MuesliTheme.success
            )
        case .disabled(let message):
            return UpdateBanner(
                icon: "minus.circle.fill",
                title: "Updates are disabled",
                message: message,
                tint: MuesliTheme.textTertiary
            )
        case .failed(let message, let showManualDownload):
            let isAlpha = Bundle.main.object(forInfoDictionaryKey: "MuesliReleaseChannel") as? String == "alpha"
            let downloadAction: UpdateBannerAction? = showManualDownload ? UpdateBannerAction(
                title: "Download Manually",
                icon: "arrow.up.right.square",
                isPrimary: false,
                handler: {
                    if let url = URL(string: UpdateFailureGuidance.downloadPageURLString(isAlpha: isAlpha)) {
                        NSWorkspace.shared.open(url)
                    }
                }
            ) : nil
            return UpdateBanner(
                icon: "xmark.octagon.fill",
                title: "Update check failed",
                message: showManualDownload ? "\(message)\n\n\(UpdateFailureGuidance.message(isAlpha: isAlpha))" : message,
                tint: MuesliTheme.recording,
                action: UpdateBannerAction(
                    title: "Try Again",
                    icon: "arrow.triangle.2.circlepath",
                    isPrimary: false,
                    handler: onCheckForUpdates
                ),
                secondaryAction: downloadAction
            )
        }
    }

    @ViewBuilder
    private func updateBannerView(_ banner: UpdateBanner) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: MuesliTheme.spacing12) {
                updateBannerContent(banner)
                Spacer(minLength: MuesliTheme.spacing16)
                updateBannerActions(banner, stacked: false)
            }

            VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
                updateBannerContent(banner)
                updateBannerActions(banner, stacked: true)
                    .padding(.leading, 34)
            }
        }
        .padding(MuesliTheme.spacing16)
        .background(banner.tint.opacity(0.14))
        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium))
        .overlay(
            RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium)
                .strokeBorder(banner.tint.opacity(0.45), lineWidth: 1)
        )
    }

    @ViewBuilder
    private func updateBannerActions(_ banner: UpdateBanner, stacked: Bool) -> some View {
        if banner.action != nil || banner.secondaryAction != nil {
            if stacked {
                VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
                    if let action = banner.action {
                        updateBannerActionButton(action)
                    }
                    if let secondaryAction = banner.secondaryAction {
                        updateBannerActionButton(secondaryAction)
                    }
                }
            } else {
                HStack(spacing: MuesliTheme.spacing8) {
                    if let secondaryAction = banner.secondaryAction {
                        updateBannerActionButton(secondaryAction)
                    }
                    if let action = banner.action {
                        updateBannerActionButton(action)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func updateBannerContent(_ banner: UpdateBanner) -> some View {
        HStack(alignment: .top, spacing: MuesliTheme.spacing12) {
            Image(systemName: banner.icon)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(banner.tint)
                .frame(width: 22)

            VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                Text(banner.title)
                    .font(MuesliTheme.headline())
                    .foregroundStyle(MuesliTheme.textPrimary)
                Text(banner.message)
                    .font(MuesliTheme.callout())
                    .foregroundStyle(MuesliTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let progress = banner.progress {
                    ProgressView(value: progress)
                        .progressViewStyle(.linear)
                        .tint(banner.tint)
                        .padding(.top, MuesliTheme.spacing4)
                }
            }
        }
    }

    @ViewBuilder
    private func updateBannerActionButton(_ action: UpdateBannerAction) -> some View {
        let button = Button(action: action.handler) {
            HStack(spacing: 6) {
                Image(systemName: action.icon)
                    .font(.system(size: 12, weight: .semibold))
                Text(action.title)
                    .font(MuesliTheme.font(size: 13, weight: .semibold))
                    .lineLimit(1)
            }
            .padding(.horizontal, MuesliTheme.spacing16)
            .padding(.vertical, MuesliTheme.spacing8)
            .fixedSize()
        }
        if action.isPrimary {
            button.buttonStyle(.muesli(.primary))
        } else {
            button.buttonStyle(.muesli(.secondary))
        }
    }

    @ViewBuilder
    private func aboutRow(_ label: String, @ViewBuilder control: () -> some View) -> some View {
        HStack {
            Text(label)
                .font(MuesliTheme.body())
                .foregroundStyle(MuesliTheme.textPrimary)
            Spacer()
            control()
        }
        .padding(.vertical, MuesliTheme.spacing8)
    }

    @ViewBuilder
    private func acknowledgement(name: String, description: String) -> some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
            Text(name)
                .font(MuesliTheme.font(size: 14, weight: .semibold))
                .foregroundStyle(MuesliTheme.textPrimary)
            Text(description)
                .font(MuesliTheme.callout())
                .foregroundStyle(MuesliTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, MuesliTheme.spacing8)
    }

    @ViewBuilder
    private func actionButton(_ title: String, icon: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 11))
                }
                Text(title)
                    .font(MuesliTheme.font(size: 13, weight: .medium))
            }
            .padding(.horizontal, MuesliTheme.spacing16)
            .padding(.vertical, MuesliTheme.spacing8)
            .frame(width: actionButtonWidth)
        }
        .buttonStyle(.muesli(.secondary))
    }
}
