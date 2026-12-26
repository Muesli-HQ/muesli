import SwiftUI

/// Settings UI and CUA consume the same definition; no separate voice binding.
/// A new finite setting needs only its definition and a control with that ID.
struct MuesliSettingControl: View {
    let controller: MuesliController
    let id: String
    var scopedDefinition: MuesliSetting? = nil
    var compactAppearance = false
    var allowedChoiceIDs: Set<String>? = nil
    var onShortcutCapture: ((ShortcutAssignment, String) -> Void)? = nil
    @Environment(\.muesliSettingDefinitions) private var definitions
    @State private var errorMessage: String?
    @State private var isApplying = false

    var body: some View {
        // Permission grants can change availability without changing saved config.
        let _ = controller.appState.interactionPermissionSnapshot
        Group {
            if let setting = scopedDefinition ?? definitions.first(where: { $0.id == id }) {
                let state = filteredSnapshot(setting)
                if id == "appearance" {
                    let columns = compactAppearance
                        ? Array(repeating: GridItem(.fixed(28), spacing: 2), count: state.choices.count)
                        : Array(repeating: GridItem(.flexible(), spacing: 4), count: 2)
                    LazyVGrid(columns: columns, spacing: 4) {
                        ForEach(state.choices, id: \.id) { choice in
                            Button { apply(choice.id) } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: AppAppearanceMode(rawValue: choice.id)?.symbol ?? "desktopcomputer")
                                    if !compactAppearance { Text(choice.id == "system" ? "System" : choice.label) }
                                }
                                .font(MuesliTheme.font(size: compactAppearance ? 10 : 12, weight: .medium))
                                .padding(.horizontal, compactAppearance ? 0 : 10)
                                .frame(minWidth: 28, maxWidth: compactAppearance ? nil : .infinity, minHeight: compactAppearance ? 22 : 28)
                                .foregroundStyle(state.current == choice.id ? MuesliTheme.accentText : MuesliTheme.textSecondary)
                                .muesliSelectionOutline(state.current == choice.id, radius: 4)
                            }
                            .buttonStyle(.muesli(state.current == choice.id ? .tinted : .quiet, shape: .rounded(4)))
                            .disabled(state.unavailable[choice.id] != nil)
                            .help(choice.label)
                            .accessibilityLabel(choice.label)
                            .accessibilityAddTraits(state.current == choice.id ? .isSelected : [])
                        }
                    }
                    .padding(2)
                    .background(MuesliTheme.backgroundRaised, in: RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
                    .fixedSize(horizontal: compactAppearance, vertical: true)
                } else if Set(state.choices.map(\.id)) == ["on", "off"] {
                    let next = state.current == "on" ? "off" : "on"
                    let capture = setting.shortcutCapturePreparation(next)
                    let canCapture = capture != nil && onShortcutCapture != nil
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            if capture == nil, state.unavailable["on"] != nil,
                               let requestPermission = setting.requestPermission {
                                Button("Review access", action: requestPermission)
                                    .help(state.unavailable["on"] ?? "Grant the required permissions")
                            }
                            Spacer()
                            Toggle("", isOn: Binding(get: { state.current == "on" }, set: { enabled in
                                let value = enabled ? "on" : "off"
                                if let target = setting.shortcutCapturePreparation(value), let onShortcutCapture {
                                    onShortcutCapture(target, value)
                                } else {
                                    apply(value)
                                }
                            }))
                                .toggleStyle(.switch)
                                .tint(MuesliTheme.toggleAccent)
                                .labelsHidden()
                                .accessibilityLabel(state.label)
                                .disabled(state.unavailable[next] != nil && !canCapture)
                                .help(state.unavailable[next] ?? state.label)
                        }
                        if let reason = state.unavailable["on"], setting.requestPermission != nil || capture != nil {
                            Text(reason).font(MuesliTheme.caption()).foregroundStyle(MuesliTheme.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                } else if setting.presentation == .discreteSlider, !state.choices.isEmpty {
                    DiscreteSettingSlider(
                        label: state.label,
                        choices: state.choices,
                        current: state.current,
                        isApplying: isApplying,
                        onSelect: apply
                    )
                } else {
                    let selected = state.choices.first { $0.id == state.current }?.label ?? state.current
                    // Preserve custom/current values without manufacturing a selectable option.
                    let hasCurrent = state.choices.contains { $0.id == state.current }
                    let placeholder = selected.isEmpty ? "Choose an option…" : selected
                    let labels = (hasCurrent ? [] : [placeholder]) + state.choices.map(\.label)
                    FixedWidthPopUp(selection: hasCurrent ? selected : placeholder, options: labels,
                        disabledOptions: Set(state.choices.filter {
                            state.unavailable[$0.id] != nil
                                && !(onShortcutCapture != nil && setting.shortcutCapturePreparation($0.id) != nil)
                        }.map(\.label))
                            .union(hasCurrent ? [] : [placeholder]), onSelectIndex: { index in
                            let choiceIndex = index - (hasCurrent ? 0 : 1)
                            guard state.choices.indices.contains(choiceIndex) else { return }
                            let value = state.choices[choiceIndex].id
                            if let target = setting.shortcutCapturePreparation(value), let onShortcutCapture {
                                onShortcutCapture(target, value)
                            } else {
                                apply(value)
                            }
                        })
                        .frame(height: 24)
                        .accessibilityLabel(state.label)
                        .disabled(state.choices.isEmpty)
                }
            } else {
                Text("Setting unavailable").foregroundStyle(.secondary)
            }
        }
        .disabled(isApplying && (scopedDefinition ?? definitions.first(where: { $0.id == id }))?.presentation != .discreteSlider)
        .alert("Setting could not be changed", isPresented: Binding(
            get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
                Button("OK") { errorMessage = nil }
            } message: { Text(errorMessage ?? "") }
    }

    private func filteredSnapshot(_ setting: MuesliSetting) -> MuesliSetting.Snapshot {
        let state = setting.snapshot(config: controller.appState.config, source: .manualUI)
        guard let allowedChoiceIDs else { return state }
        return .init(id: state.id, label: state.label, current: state.current,
            choices: state.choices.filter { allowedChoiceIDs.contains($0.id) }, unavailable: state.unavailable)
    }

    private func apply(_ value: String) {
        isApplying = true
        Task { @MainActor in
            defer { isApplying = false }
            do { try await controller.applySetting(id, value: value, scopedDefinition: scopedDefinition) }
            catch is CancellationError { return }
            catch { errorMessage = error.localizedDescription }
        }
    }
}

/// Buffers drag gestures so async setting writes do not fire or disable the slider mid-drag,
/// recreates the underlying NSSlider when choice stops change, and avoids clipping macOS tick marks.
private struct DiscreteSettingSlider: View {
    let label: String
    let choices: [MuesliSetting.Choice]
    let current: String
    let isApplying: Bool
    let onSelect: (String) -> Void

    @State private var isEditing = false
    @State private var dragPosition: Double?

    private var selectedIndex: Int {
        choices.firstIndex { $0.id == current } ?? 0
    }

    private var displayedIndex: Int {
        let raw = dragPosition ?? Double(selectedIndex)
        return min(max(Int(raw.rounded()), 0), max(choices.count - 1, 0))
    }

    private var displayedLabel: String {
        guard choices.indices.contains(displayedIndex) else { return current }
        return choices[displayedIndex].label
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Slider(
                value: Binding(
                    get: { dragPosition ?? Double(selectedIndex) },
                    set: { value in
                        let clamped = min(max(Int(value.rounded()), 0), max(choices.count - 1, 0))
                        guard choices.indices.contains(clamped) else { return }
                        if isEditing {
                            dragPosition = Double(clamped)
                        } else if choices[clamped].id != current {
                            onSelect(choices[clamped].id)
                        }
                    }
                ),
                in: 0...Double(max(choices.count - 1, 1)),
                step: 1,
                onEditingChanged: { editing in
                    if editing {
                        isEditing = true
                        dragPosition = Double(selectedIndex)
                    } else {
                        let pendingPosition = dragPosition
                        isEditing = false
                        dragPosition = nil
                        guard let pendingPosition else { return }
                        let clamped = min(max(Int(pendingPosition.rounded()), 0), max(choices.count - 1, 0))
                        if choices.indices.contains(clamped), choices[clamped].id != current {
                            onSelect(choices[clamped].id)
                        }
                    }
                }
            )
            .id(choices.map(\.id))
            .tint(MuesliTheme.toggleAccent)
            .accessibilityLabel(label)
            .accessibilityValue(displayedLabel)
            .disabled(choices.count < 2 || (isApplying && !isEditing))

            Text(displayedLabel)
                .font(MuesliTheme.caption())
                .foregroundStyle(MuesliTheme.textSecondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .frame(minWidth: 64, alignment: .trailing)
        }
        .frame(minHeight: SettingsLayout.firstLineHeight)
        .onChange(of: choices) { _, _ in
            isEditing = false
            dragPosition = nil
        }
        .onChange(of: current) { _, _ in
            if !isEditing {
                dragPosition = nil
            }
        }
    }
}

private struct MuesliSettingDefinitionsKey: EnvironmentKey {
    static let defaultValue: [MuesliSetting] = []
}
extension EnvironmentValues {
    var muesliSettingDefinitions: [MuesliSetting] {
        get { self[MuesliSettingDefinitionsKey.self] }
        set { self[MuesliSettingDefinitionsKey.self] = newValue }
    }
}
