import SwiftUI
import AppKit
import MuesliCore

struct ShortcutsView: View {
    @Bindable var appState: AppState
    let controller: MuesliController
    @State private var permissionMonitoringClientID = UUID()
    @State var recorder = HotkeyShortcutRecorder()
    @State private var dictationShortcutMessage: String?
    @State private var computerUseShortcutMessage: String?
    @State private var quilShortcutMessage: String?
    @State private var meetingRecordingShortcutMessage: String?
    @State private var feedbackCaptureShortcutMessage: String?
    @State private var pendingShortcut: PendingShortcut?

    private struct PendingShortcut: Equatable {
        let id = UUID()
        let target: ShortcutAssignment
        let config: HotkeyConfig
        static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    }

    var body: some View {
        // Build once for this surface; Observation refreshes dynamic choices.
        let _ = appState.config
        return settingsContent.environment(\.muesliSettingDefinitions, controller.settingsDefinitions())
    }

    private var settingsContent: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: MuesliTheme.spacing24) {
                    Text("Shortcuts")
                        .font(MuesliTheme.title1())
                        .foregroundStyle(MuesliTheme.textPrimary)

                    Text("Choose your preferred shortcuts for dictation and computer use commands.")
                        .font(MuesliTheme.body())
                        .foregroundStyle(MuesliTheme.textSecondary)

                    dictationShortcutSection

                    computerUseShortcutSection

                    quilShortcutSection.id(ShortcutAssignment.quil)

                    feedbackCaptureShortcutSection.id(ShortcutAssignment.feedbackCapture)

                    meetingRecordingShortcutSection

                    doubleTapSection

                    resetButton
                }
                .padding(.horizontal, MuesliTheme.spacing32)
                .padding(.top, MuesliTheme.pageTop)
                .padding(.bottom, MuesliTheme.spacing32)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onAppear {
                scrollToFeatureTourTarget(using: proxy)
                if let target = appState.requestedShortcutAssignment {
                    appState.requestedShortcutAssignment = nil
                    proxy.scrollTo(target, anchor: .center)
                    if hotkey(for: target) == .unassigned { startRecording(target, enableAfterCapture: true) }
                }
            }
            .onChange(of: appState.activeFeatureTourTarget) { _, _ in
                scrollToFeatureTourTarget(using: proxy)
            }
        }
        .onAppear {
            controller.beginInteractionPermissionMonitoring(clientID: permissionMonitoringClientID)
            reconcilePushToTalkState()
            reconcileIndependentShortcutState()
        }
        .onChange(of: appState.interactionPermissionSnapshot) { _, snapshot in
            guard let snapshot else { return }
            reconcilePushToTalkState(permissions: snapshot.onboardingSnapshot)
            reconcileIndependentShortcutState()
        }
        .onChange(of: appState.config.enablePushToTalk) { _, enabled in
            if !enabled, recordingTarget == .dictation { stopRecording() }
        }
        .onChange(of: appState.config.resolvedPushToTalkOutput) { previous, _ in
            if dictationShortcutMessage == previous.missingPermissionsMessage { dictationShortcutMessage = nil }
            reconcilePushToTalkState(permissions: appState.interactionPermissionSnapshot?.onboardingSnapshot)
        }
        .onChange(of: appState.config.enableComputerUseHotkey) { _, enabled in
            reconcileIndependentShortcutState()
            if !enabled, recordingTarget == .computerUse { stopRecording() }
        }
        .onChange(of: appState.config.enableQuilMode) { _, enabled in
            reconcileIndependentShortcutState()
            if !enabled, recordingTarget == .quil { stopRecording() }
        }
        .onChange(of: appState.config.enableFeedbackCapture) { _, enabled in
            if !enabled, recordingTarget == .feedbackCapture { stopRecording() }
        }
        .onChange(of: appState.config.enableMeetingRecordingHotkey) { _, enabled in
            reconcileIndependentShortcutState()
            if !enabled, recordingTarget == .meetingRecording { stopRecording() }
        }
        .onDisappear {
            controller.endInteractionPermissionMonitoring(clientID: permissionMonitoringClientID)
            stopRecording()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in stopRecording() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { notification in
            recorder.windowDidResignKey(notification.object as? NSWindow)
        }
    }

    private func scrollToFeatureTourTarget(using proxy: ScrollViewProxy) {
        guard let target = appState.activeFeatureTourTarget,
              target == .computerUseShortcut || target == .dictationRecordingMode else { return }
        DispatchQueue.main.async {
            withAnimation(.easeInOut(duration: 0.2)) {
                proxy.scrollTo(target.rawValue, anchor: .center)
            }
        }
    }

    private var recordingTarget: ShortcutTarget? { recorder.target }

    private var isDictationCombinationToggle: Bool {
        appState.config.isDictationCombinationToggle
    }

    private var dictationCombinationActivationControl: some View {
        HStack(spacing: MuesliTheme.spacing12) {
            Text("Recording mode")
                .font(MuesliTheme.caption())
                .foregroundStyle(MuesliTheme.textSecondary)
            Spacer(minLength: MuesliTheme.spacing16)
            MuesliSettingControl(
                controller: controller,
                id: "dictation_activation",
                onShortcutCapture: prepareRecordingModeShortcut
            )
            .frame(width: 200)
            .help("Choose Press to toggle to record a modifier + key shortcut or a standalone F13-F20 key.")
        }
        .id(FeatureTourTarget.dictationRecordingMode.rawValue)
        .featureTourTarget(.dictationRecordingMode)
        .disabled(!isPushToTalkEnabled || recordingTarget != nil || pendingShortcut != nil)
        .opacity(isPushToTalkEnabled ? 1 : 0.55)
    }

    private var isPushToTalkEnabled: Bool {
        appState.config.enablePushToTalk
    }

    private func shortcutSwitch(_ shortcut: OptionalShortcut) -> some View {
        MuesliSettingControl(controller: controller, id: shortcut.toggleID, onShortcutCapture: { target, _ in
            startRecording(target, enableAfterCapture: true)
        })
    }

    private func prepareRecordingModeShortcut(_ target: ShortcutAssignment, _ value: String) {
        guard target == .dictation, value == HotkeyMonitor.CombinationActivation.toggle.rawValue else { return }
        startRecording(.dictation, enableAfterCapture: true)
    }

    private var pushToTalkPermissionMessage: String {
        appState.config.resolvedPushToTalkOutput.missingPermissionsMessage
    }

    private typealias ShortcutTarget = ShortcutAssignment

    private var dictationShortcutSection: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing16) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                    Text("Dictation")
                        .font(MuesliTheme.headline())
                        .foregroundStyle(MuesliTheme.textPrimary)
                    Text(isDictationCombinationToggle
                        ? "Press once to record, press again to transcribe"
                        : "Hold to record, release to transcribe")
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textSecondary)
                }
                Spacer()
                MuesliSettingControl(controller: controller, id: "push_to_talk")
                    .toggleStyle(.switch)
                    .tint(MuesliTheme.toggleAccent)
                    .labelsHidden()
            }

            Divider()
                .background(MuesliTheme.surfaceBorder)

            dictationCombinationActivationControl

            pushToTalkControls

            if !isPushToTalkEnabled {
                pushToTalkDisabledMessage
            }

            captureGuidance(for: .dictation)
            if let dictationShortcutMessage {
                shortcutMessage(dictationShortcutMessage)
            }
        }
        .padding(MuesliTheme.spacing16)
        .background(MuesliTheme.backgroundRaised)
        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium))
        .overlay(
            RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium)
                .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
        )
    }

    private var computerUseShortcutSection: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing16) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                    Text("Computer Use Command")
                        .font(MuesliTheme.headline())
                        .foregroundStyle(MuesliTheme.textPrimary)
                    Text("Hold to record a command, release to plan and run it")
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textSecondary)
                }
                Spacer()
                shortcutSwitch(.computerUse)
                .toggleStyle(.switch)
                .tint(MuesliTheme.toggleAccent)
                .labelsHidden()
            }
            .id(FeatureTourTarget.computerUseShortcut.rawValue)
            .featureTourTarget(.computerUseShortcut)

            Divider()
                .background(MuesliTheme.surfaceBorder)

            shortcutControls(
                target: .computerUse,
                threshold: appState.config.computerUseHotkeyTriggerThresholdMS,
                isEnabled: appState.config.enableComputerUseHotkey
            ) { value in
                controller.updateConfig { $0.computerUseHotkeyTriggerThresholdMS = value }
            }

            captureGuidance(for: .computerUse)
            if appState.config.enableComputerUseHotkey,
               ShortcutHotkeyPolicy.hotkeysConflict(appState.config.computerUseHotkey, appState.config.dictationHotkey) {
                shortcutMessage(ShortcutHotkeyPolicy.conflictMessage(with: "Dictation", hotkey: appState.config.dictationHotkey))
            } else if let computerUseShortcutMessage {
                shortcutMessage(computerUseShortcutMessage)
            }
        }
        .padding(MuesliTheme.spacing16)
        .background(MuesliTheme.backgroundRaised)
        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium))
        .overlay(
            RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium)
                .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
        )
    }

    private var feedbackCaptureShortcutSection: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing16) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: MuesliTheme.spacing8) {
                        VidshotIcon().frame(width: 18, height: 18).foregroundStyle(MuesliTheme.accentText)
                        Text("Vidshot").font(MuesliTheme.headline())
                    }
                    Text("Select a window or region to record. Press again to finish.")
                        .font(MuesliTheme.caption()).foregroundStyle(MuesliTheme.textSecondary)
                }
                Spacer()
                shortcutSwitch(.vidshot)
                    .toggleStyle(.switch).tint(MuesliTheme.accent).labelsHidden()
            }
            Divider().background(MuesliTheme.surfaceBorder)
            HStack(spacing: MuesliTheme.spacing12) {
                hotkeyBadge(appState.config.feedbackCaptureHotkey)
                compactChangeButton(for: .feedbackCapture)
                Spacer()
            }
            captureGuidance(for: .feedbackCapture)
            if let feedbackCaptureShortcutMessage { shortcutMessage(feedbackCaptureShortcutMessage) }
        }
        .padding(MuesliTheme.spacing16).background(MuesliTheme.backgroundRaised)
        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium))
        .overlay(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium).strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1))
    }

    private var meetingRecordingShortcutSection: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing16) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                    Text("Meeting Recording")
                        .font(MuesliTheme.headline())
                        .foregroundStyle(MuesliTheme.textPrimary)
                    Text("Toggle meeting recording on/off")
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textSecondary)
                }
                Spacer()
                shortcutSwitch(.meeting)
                .toggleStyle(.switch)
                .tint(MuesliTheme.toggleAccent)
                .labelsHidden()
            }

            Divider()
                .background(MuesliTheme.surfaceBorder)

            shortcutControls(
                target: .meetingRecording,
                threshold: appState.config.meetingRecordingHotkeyTriggerThresholdMS,
                isEnabled: appState.config.enableMeetingRecordingHotkey
            ) { value in
                controller.updateConfig { $0.meetingRecordingHotkeyTriggerThresholdMS = value }
            }

            captureGuidance(for: .meetingRecording)
            if let meetingRecordingShortcutMessage {
                shortcutMessage(meetingRecordingShortcutMessage)
            } else if appState.config.enableMeetingRecordingHotkey,
                      let warning = ShortcutHotkeyPolicy.commonGlobalShortcutWarning(for: appState.config.meetingRecordingHotkey) {
                shortcutMessage(warning)
            }
        }
        .padding(MuesliTheme.spacing16)
        .background(MuesliTheme.backgroundRaised)
        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium))
        .overlay(
            RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium)
                .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
        )
    }

    private var quilShortcutSection: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing16) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                    HStack(spacing: MuesliTheme.spacing8) {
                        Image(nsImage: QuillIcon.image())
                            .renderingMode(.template)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 16, height: 16)
                            .foregroundStyle(MuesliTheme.accent)
                        Text("Quill")
                            .font(MuesliTheme.headline())
                            .foregroundStyle(MuesliTheme.textPrimary)
                    }
                    Text("Highlight text, hold to speak an editing instruction, then release to replace")
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textSecondary)
                }
                Spacer()
                shortcutSwitch(.quil)
                .toggleStyle(.switch)
                .tint(MuesliTheme.toggleAccent)
                .labelsHidden()
            }

            Divider().background(MuesliTheme.surfaceBorder)

            shortcutControls(
                target: .quil,
                threshold: appState.config.quilHotkeyTriggerThresholdMS,
                isEnabled: appState.config.enableQuilMode
            ) { value in
                controller.updateConfig { $0.quilHotkeyTriggerThresholdMS = value }
            }

            captureGuidance(for: .quil)
            if let quilShortcutMessage { shortcutMessage(quilShortcutMessage) }
        }
        .padding(MuesliTheme.spacing16)
        .background(MuesliTheme.backgroundRaised)
        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium))
        .overlay(
            RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium)
                .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
        )
    }

    private func hotkeyBadge(_ hotkey: HotkeyConfig) -> some View {
        Text(hotkey.displayLabel)
            .font(MuesliTheme.font(size: 12, weight: .medium, design: .rounded))
            .foregroundStyle(MuesliTheme.textPrimary)
            .padding(.horizontal, MuesliTheme.spacing12)
            .padding(.vertical, MuesliTheme.spacing4)
            .background(MuesliTheme.surfacePrimary)
            .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
            .overlay(
                RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall)
                    .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
            )
            .help(hotkey.label)
    }

    private func shortcutControls(
        target: ShortcutTarget,
        threshold: Int,
        isEnabled: Bool = true,
        onThresholdChange: @escaping (Int) -> Void
    ) -> some View {
        HStack(spacing: MuesliTheme.spacing12) {
            hotkeyBadge(displayedHotkey(for: target))
            // Keep assignment available while disabled so a saved conflict can
            // be repaired before enabling the feature.
            compactChangeButton(for: target)
            Spacer(minLength: MuesliTheme.spacing16)
            if isEnabled {
                thresholdInput(
                    value: threshold,
                    onChange: onThresholdChange
                )
            }
        }
    }

    private var pushToTalkControls: some View {
        HStack(spacing: MuesliTheme.spacing12) {
            hotkeyBadge(displayedHotkey(for: .dictation))
            compactChangeButton(for: .dictation)
            Spacer(minLength: MuesliTheme.spacing16)
            if isPushToTalkEnabled, !isDictationCombinationToggle {
                thresholdInput(
                    value: appState.config.hotkeyTriggerThresholdMS
                ) { value in
                    controller.updateConfig { $0.hotkeyTriggerThresholdMS = value }
                }
            }
        }
    }

    private func hotkey(for target: ShortcutTarget) -> HotkeyConfig {
        appState.config[keyPath: target.keyPath]
    }

    private func thresholdInput(
        value: Int,
        label: String = "Activation delay",
        onChange: @escaping (Int) -> Void
    ) -> some View {
        HStack(spacing: MuesliTheme.spacing8) {
            Text(label)
                .font(MuesliTheme.caption())
                .foregroundStyle(MuesliTheme.textSecondary)

            ActivationDelayField(value: value, resetRevision: $appState.shortcutResetRevision, onCommit: onChange)
            .textFieldStyle(.plain)
            .font(.system(size: 13, weight: .semibold, design: .monospaced))
            .foregroundStyle(MuesliTheme.textPrimary)
            .multilineTextAlignment(.trailing)
            .frame(width: 64)
            .padding(.horizontal, MuesliTheme.spacing8)
            .padding(.vertical, MuesliTheme.spacing4)
            .background(MuesliTheme.surfacePrimary)
            .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
            .overlay(
                RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall)
                    .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
            )

            Text("ms")
                .font(MuesliTheme.caption())
                .foregroundStyle(MuesliTheme.textSecondary)
        }
        .help("How long to hold the shortcut before it activates (\(HotkeyTriggerTiming.minThresholdMilliseconds)–\(HotkeyTriggerTiming.maxThresholdMilliseconds) ms).")
    }

    private var pushToTalkDisabledMessage: some View {
        HStack(spacing: MuesliTheme.spacing8) {
            Image(systemName: "info.circle")
                .foregroundStyle(MuesliTheme.accent)
            Text(pushToTalkDisabledMessageText)
                .font(MuesliTheme.caption())
                .foregroundStyle(MuesliTheme.textSecondary)
        }
    }

    private var pushToTalkDisabledMessageText: String {
        appState.config.resolvedOnboardingUseCase.includesPushToTalk
            ? "Push to Talk is turned off."
            : "Dictation wasn’t enabled during setup."
    }

    private func captureGuidance(for target: ShortcutTarget) -> some View {
        let capturing = recordingTarget == target
        let rejected = capturing && recorder.rejectedChord
        let format = capturing && target == .dictation && recorder.requiresCombination
            ? ShortcutHotkeyPolicy.toggleShortcutMessage : target.formatHint
        return Text(rejected ? "Shortcut not accepted. \(format)"
                    : capturing ? "\(format) Esc to cancel." : format)
            .font(MuesliTheme.caption())
            .foregroundStyle(rejected ? MuesliTheme.warningText : MuesliTheme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func shortcutMessage(_ message: String) -> some View {
        Text(message)
            .font(MuesliTheme.caption())
            .foregroundStyle(MuesliTheme.warningText)
    }

    private func compactChangeButton(for target: ShortcutTarget) -> some View {
        let verb = hotkey(for: target) == .unassigned ? "Assign" : "Change"
        return Button {
            if recordingTarget == target {
                stopRecording()
            } else {
                startRecording(target)
            }
        } label: {
            HStack(spacing: MuesliTheme.spacing8) {
                if pendingShortcut?.target == target {
                    ProgressView().controlSize(.small)
                }
                Text(pendingShortcut?.target == target ? "Saving…"
                     : recordingTarget == target ? "Cancel" : "\(verb)…")
                    .font(MuesliTheme.body())
                    .foregroundStyle(MuesliTheme.accentText)
            }
            .padding(.horizontal, MuesliTheme.spacing8)
            .frame(minHeight: 30)
        }
        .buttonStyle(.muesli(.quiet))
        .accessibilityLabel(recordingTarget == target ? "Cancel recording" : "\(verb) \(target.label)")
        // The text keeps its column; the invisible padding extends the target into the gap.
        .padding(.leading, -MuesliTheme.spacing8)
        // A new capture cannot start until the previous assignment is saved, so commits
        // cannot complete out of order.
        .disabled(pendingShortcut != nil)
    }



    private func reconcilePushToTalkState(
        permissions: OnboardingPermissionSnapshot? = nil
    ) {
        if let result = controller.reconcilePendingPushToTalkEnableIfReady(permissions: permissions) {
            switch result {
            case .alreadyEnabled, .enabled, .disabled:
                dictationShortcutMessage = nil
            case .shortcutConflict(let message):
                dictationShortcutMessage = message
            case .needsPermissions:
                dictationShortcutMessage = pushToTalkPermissionMessage
            }
            return
        }

        guard isPushToTalkEnabled, let permissions else { return }
        let profile = appState.config.resolvedPushToTalkOutput
        if profile.hasRequiredPermissions(permissions) {
            if dictationShortcutMessage == profile.missingPermissionsMessage {
                dictationShortcutMessage = nil
            }
        } else if dictationShortcutMessage == nil
                    || dictationShortcutMessage == profile.missingPermissionsMessage {
            dictationShortcutMessage = profile.missingPermissionsMessage
        }
    }

    private func reconcileIndependentShortcutState() {
        let meetingMessage = controller.independentShortcutPermissionMessageIfNeeded(
            isEnabled: appState.config.enableMeetingRecordingHotkey)
        if let meetingMessage { meetingRecordingShortcutMessage = meetingMessage }
        else if meetingRecordingShortcutMessage == ShortcutFeatureEnablementPolicy.missingPermissionsMessage {
            meetingRecordingShortcutMessage = nil
        }
        let permissionMessage = ShortcutFeatureEnablementPolicy.missingPermissionsMessage
        let computerUsePermissionMessage = controller.independentShortcutPermissionMessageIfNeeded(
            isEnabled: appState.config.enableComputerUseHotkey
        )
        if let computerUsePermissionMessage {
            computerUseShortcutMessage = computerUsePermissionMessage
        } else if computerUseShortcutMessage == permissionMessage {
            computerUseShortcutMessage = nil
        }

        let quilPermissionMessage = controller.independentShortcutPermissionMessageIfNeeded(
            isEnabled: appState.config.enableQuilMode
        )
        if let quilPermissionMessage {
            quilShortcutMessage = quilPermissionMessage
        } else if quilShortcutMessage == permissionMessage {
            quilShortcutMessage = nil
        }
    }

    private var doubleTapSection: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing16) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                    Text("Hands-Free Mode")
                        .font(MuesliTheme.headline())
                        .foregroundStyle(MuesliTheme.textPrimary)
                    Text("Double-tap dictation, Quill, or CUA to start; tap again to stop")
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textSecondary)
                }
                Spacer()
                MuesliSettingControl(controller: controller, id: "double_tap_dictation")
                .toggleStyle(.switch)
                .tint(MuesliTheme.toggleAccent)
                .labelsHidden()
            }
        }
        .padding(MuesliTheme.spacing16)
        .background(MuesliTheme.backgroundRaised)
        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium))
        .overlay(
            RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium)
                .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
        )
    }

    private var resetButton: some View {
        Button {
            controller.resetShortcutDefaults()
            dictationShortcutMessage = nil
            computerUseShortcutMessage = nil
            meetingRecordingShortcutMessage = nil
            quilShortcutMessage = nil
            feedbackCaptureShortcutMessage = nil
        } label: {
            Text("Reset to Defaults")
                .font(MuesliTheme.body())
                .foregroundStyle(MuesliTheme.textSecondary)
                .padding(.horizontal, MuesliTheme.spacing8)
                .frame(minHeight: 30)
        }
        .buttonStyle(.muesli(.quiet))
        .padding(.leading, -MuesliTheme.spacing8)
        .disabled(pendingShortcut != nil || appState.config.hasDefaultShortcuts)
    }

    private func startRecording(_ target: ShortcutTarget, enableAfterCapture: Bool = false) {
        guard pendingShortcut == nil else { return }
        stopRecording()
        clearShortcutMessage(for: target)
        let failure = recorder.start(
            target,
            requiresCombination: enableAfterCapture && target == .dictation,
            dictationIsToggle: isDictationCombinationToggle,
            acquire: { controller.beginShortcutCapture() },
            release: { controller.endShortcutCapture() },
            commit: { commitShortcut($0, for: target, enableAfterCapture: enableAfterCapture) }
        )
        if let failure {
            setShortcutMessage(failure, for: target)
        }
    }

    /// The captured shortcut shows immediately as "Saving…" and blocks further captures and
    /// Reset until the verified setter finishes; errors stay beside the shortcut.
    private func commitShortcut(_ config: HotkeyConfig, for target: ShortcutTarget, enableAfterCapture: Bool = false) {
        let commit = PendingShortcut(target: target, config: config)
        pendingShortcut = commit
        Task { @MainActor in
            defer { if pendingShortcut == commit { pendingShortcut = nil } }
            do {
                if enableAfterCapture && target == .dictation {
                    try await controller.applySetting("dictation_activation", value: "toggle", dictationToggleShortcut: config)
                } else {
                    try await controller.applySetting(target.settingID, value: ShortcutAssignment.value(for: config))
                    if enableAfterCapture, let shortcut = OptionalShortcut.all.first(where: { $0.target == target }) {
                        try await controller.applySetting(shortcut.toggleID, value: "on")
                    }
                }
                setShortcutMessage(ShortcutHotkeyPolicy.commonGlobalShortcutWarning(for: config), for: target)
            } catch {
                setShortcutMessage(error.localizedDescription, for: target)
            }
        }
    }

    private func displayedHotkey(for target: ShortcutTarget) -> HotkeyConfig {
        if let pendingShortcut, pendingShortcut.target == target { return pendingShortcut.config }
        return hotkey(for: target)
    }

    private func clearShortcutMessage(for target: ShortcutTarget) {
        setShortcutMessage(nil, for: target)
    }

    private func setShortcutMessage(_ message: String?, for target: ShortcutTarget) {
        switch target {
        case .dictation:
            dictationShortcutMessage = message
            if message == nil { computerUseShortcutMessage = nil; meetingRecordingShortcutMessage = nil; quilShortcutMessage = nil; feedbackCaptureShortcutMessage = nil }
        case .computerUse:
            computerUseShortcutMessage = message
            if message == nil { dictationShortcutMessage = nil; meetingRecordingShortcutMessage = nil; quilShortcutMessage = nil; feedbackCaptureShortcutMessage = nil }
        case .quil:
            quilShortcutMessage = message
            if message == nil { dictationShortcutMessage = nil; computerUseShortcutMessage = nil; meetingRecordingShortcutMessage = nil; feedbackCaptureShortcutMessage = nil }
        case .feedbackCapture:
            feedbackCaptureShortcutMessage = message
            if message == nil { dictationShortcutMessage = nil; computerUseShortcutMessage = nil; meetingRecordingShortcutMessage = nil; quilShortcutMessage = nil }
        case .meetingRecording:
            meetingRecordingShortcutMessage = message
            if message == nil { dictationShortcutMessage = nil; computerUseShortcutMessage = nil; quilShortcutMessage = nil; feedbackCaptureShortcutMessage = nil }
        }
    }

    private func stopRecording() {
        recorder.cancel()
    }
}

/// Keep an editable draft so intermediate values (including an empty field)
/// never change the saved shortcut timing.
struct ActivationDelayDraft {
    var text: String

    private(set) var resetRevision: Int

    init(value: Int, resetRevision: Int = 0) {
        text = String(value)
        self.resetRevision = resetRevision
    }

    mutating func commit(fallback: Int, resetRevision: Int = 0) -> Int {
        // A reset may remove this field before its onChange callback runs.
        // Never let a late blur/disappearance commit undo that reset.
        guard self.resetRevision == resetRevision else {
            self = Self(value: fallback, resetRevision: resetRevision)
            return fallback
        }
        let value = HotkeyTriggerTiming.clampedMilliseconds(
            Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? fallback
        )
        text = String(value)
        return value
    }
}

private struct ActivationDelayField: View {
    let value: Int
    let onCommit: (Int) -> Void
    @Binding var resetRevision: Int
    @State private var draft: ActivationDelayDraft
    @FocusState private var focused: Bool

    init(value: Int, resetRevision: Binding<Int>, onCommit: @escaping (Int) -> Void) {
        self.value = value
        self.onCommit = onCommit
        _resetRevision = resetRevision
        _draft = State(initialValue: ActivationDelayDraft(value: value, resetRevision: resetRevision.wrappedValue))
    }

    var body: some View {
        TextField("", text: $draft.text)
            .focused($focused)
            .accessibilityLabel("Activation delay in milliseconds")
            .onSubmit(commit)
            .onChange(of: focused) { _, focused in
                if !focused { commit() }
            }
            .onChange(of: value) { old, value in
                if !focused || draft.text == String(old) {
                    draft = ActivationDelayDraft(value: value, resetRevision: resetRevision)
                }
            }
            .onChange(of: resetRevision) { _, revision in
                draft = ActivationDelayDraft(value: value, resetRevision: revision)
            }
            .onDisappear { commit() }
    }

    private func commit() {
        let committed = draft.commit(fallback: value, resetRevision: resetRevision)
        if committed != value { onCommit(committed) }
    }
}
