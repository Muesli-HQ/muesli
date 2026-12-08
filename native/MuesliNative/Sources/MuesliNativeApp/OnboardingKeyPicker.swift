import AppKit
import SwiftUI

struct OnboardingKeycap: View {
    let shortcut: HotkeyConfig
    let selected: Bool
    let pressed: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        let legend = shortcut.displayLabel.components(separatedBy: " ").last ?? shortcut.displayLabel
        ZStack(alignment: .top) {
            shape.fill(MuesliTheme.surfaceBorder)
            VStack(spacing: 1) {
                if shortcut.keyCode == 63 && !shortcut.isCombination {
                    Image(systemName: "globe")
                        .font(.system(size: 18))
                    Text("fn").font(MuesliTheme.caption())
                } else {
                    Text(shortcut.isCombination ? shortcut.displayLabel : legend)
                        .font(.system(size: 21, weight: .medium))
                    if !shortcut.isCombination {
                        Text(shortcut.label.hasPrefix("Right") ? "Right" : "Left")
                            .font(MuesliTheme.caption())
                    }
                }
            }
            .foregroundStyle(selected ? MuesliTheme.accentText : MuesliTheme.textPrimary)
            .padding(.horizontal, 10)
            .frame(minWidth: 52, minHeight: 49)
            .background(shape.fill(selected ? MuesliTheme.surfaceSelected : MuesliTheme.backgroundRaised))
            .overlay(shape.strokeBorder(selected ? MuesliTheme.accent : MuesliTheme.surfaceBorder,
                                       lineWidth: selected ? 2 : 1))
            .offset(y: pressed ? 4 : 0)
        }
        .fixedSize(horizontal: true, vertical: false)
        .frame(height: 54)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.08), value: pressed)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(shortcut.spokenKeycapName)
    }
}

private extension HotkeyConfig {
    var spokenKeycapName: String {
        if isCombination, let code = combinationKeyCode, let key = HotkeyConfig.keyLabel(for: code) {
            let modifiers = ShortcutAssignment.value(for: self).split(separator: "+").dropLast().map { $0.capitalized }
            return (modifiers + [key]).joined(separator: " + ")
        }
        return label.replacingOccurrences(of: "Cmd", with: "Command")
            .replacingOccurrences(of: "Ctrl", with: "Control")
    }

    var modifierName: String { spokenKeycapName.components(separatedBy: " ").last ?? label }
}

private extension View {
    func onboardingKeySurface(selected: Bool, background: Color) -> some View {
        let shape = RoundedRectangle(cornerRadius: 6)
        return self
            .background {
                shape.fill(background)
                if selected { shape.fill(MuesliTheme.success.opacity(0.1)) }
            }
            .overlay {
                shape.strokeBorder(selected ? MuesliTheme.successText : MuesliTheme.surfaceBorder,
                                   lineWidth: selected ? 2 : 1)
                    .allowsHitTesting(false)
            }
    }
}

/// Physical macOS key codes in keyboard order. The caps use the same legends as saved shortcuts.
enum OnboardingKeyboard {
    static let leftBottomRow: [UInt16] = [63, 59, 58, 55]
    static let rightBottomRow: [UInt16] = [54, 61, 62]
    static let functionRow: [UInt16] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]
    static let extendedRow: [UInt16] = [105, 107, 113, 106, 64, 79, 80, 90]
    static let typingRows: [[UInt16]] = [
        [50, 18, 19, 20, 21, 23, 22, 26, 28, 25, 29, 27, 24],
        [12, 13, 14, 15, 17, 16, 32, 34, 31, 35, 33, 30, 42],
        [0, 1, 2, 3, 5, 4, 38, 40, 37, 41, 39],
    ]
    static let shiftRow: [UInt16] = [6, 7, 8, 9, 11, 45, 46, 43, 47, 44]
    static let arrows: [UInt16] = [123, 126, 125, 124]
}

struct OnboardingKeyPicker: View {
    @Binding var selection: HotkeyConfig
    @Binding var activation: HotkeyMonitor.CombinationActivation
    @Binding var ready: Bool
    let controller: MuesliController
    let soundEnabled: Bool
    @State private var recorder = HotkeyShortcutRecorder()
    private enum MouseStep { case modifiers, combination, functionKey }
    @State private var optionsExpanded = false
    @State private var step = MouseStep.modifiers
    @State private var pickedModifier: UInt16?
    @State private var stagedFlags = NSEvent.ModifierFlags()
    @State private var hasSuggestedModifier = false
    @State private var extended = false
    @State private var held: UInt16?
    @State private var message: String?
    @State private var click: NSSound?

    private var flags: NSEvent.ModifierFlags { builderFlags(holding: recorder.heldModifiers) }

    private func builderFlags(holding physical: NSEvent.ModifierFlags) -> NSEvent.ModifierFlags {
        // Typing a chord replaces the suggested starting modifier. Explicit key choices combine with held keys.
        if hasSuggestedModifier && !physical.isEmpty { return physical }
        return stagedFlags.union(physical)
    }

    private var recording: Bool { recorder.target != nil && step != .combination }
    private var firstKey: UInt16? { pickedModifier ?? (selection.isCombination ? nil : selection.keyCode) }
    private var toggleNeedsKey: Bool { activation == .toggle && !selection.isCombination }
    private var canContinue: Bool { !recording && step == .modifiers && !toggleNeedsKey && message == nil }

    private var keyboardPrompt: String {
        if recording { return "Press and release your shortcut keys. Esc cancels." }
        switch step {
        case .modifiers:
            if activation == .toggle {
                return toggleNeedsKey ? "Choose a modifier to start a toggle shortcut." : "Press your shortcut once to start dictation and again to finish."
            }
            return selection.isCombination
                ? "Hold your shortcut to dictate, or choose a single key below."
                : "Choose one key to hold while you speak. Release it to finish."
        case .combination:
            return "Press your shortcut, or choose its keys one at a time. Esc cancels."
        case .functionKey:
            return "Choose a function key to toggle dictation on its own."
        }
    }

    var body: some View {
        VStack(spacing: MuesliTheme.spacing12) {
            Text("Dictation shortcut").font(MuesliTheme.title1())
            Text(keyboardPrompt)
                .font(MuesliTheme.body())
                .foregroundStyle(MuesliTheme.textSecondary)

            if !recording {
                switch step {
                case .modifiers: modifierRows
                case .combination: combinationPicker
                case .functionKey:
                    HStack(spacing: 4) { keys(OnboardingKeyboard.extendedRow) }
                }
            }

            if recording {
                actionButton("Cancel key capture") { recorder.cancel() }
            } else if step == .modifiers {
                shortcutOptions
            } else {
                Button("Back to modifiers") { resetPicker() }
                    .buttonStyle(.borderless)
            }
            if let feedback {
                Text(feedback)
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.warningText)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .foregroundStyle(MuesliTheme.textPrimary)
        .padding(.horizontal, MuesliTheme.spacing16)
        .background {
            if !recording && step == .modifiers {
                ModifierKeyListener(held: $held) { code in
                    guard step == .modifiers, recorder.target == nil else { return }
                    resetPicker()
                    if let label = HotkeyConfig.label(for: code) { accept(HotkeyConfig(keyCode: code, label: label)) }
                }
            }
        }
        .onAppear {
            optionsExpanded = activation == .toggle
            resetPicker()
            ready = canContinue
        }
        .onChange(of: recorder.target) { _, target in
            if target == nil && step == .combination { resetPicker() }
        }
        .onChange(of: canContinue) { _, value in ready = value }
        .onChange(of: activation) { _, _ in
            recorder.cancel()
            resetPicker()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) {
            recorder.windowDidResignKey($0.object as? NSWindow)
        }
        .onDisappear { recorder.cancel() }
        .task(id: soundEnabled) {
            guard soundEnabled, click == nil else { return }
            let data = await Task.detached(priority: .utility) { () -> Data? in
                guard let url = SoundController.bundledLifecycleSoundURL(named: "keycap-click") else { return nil }
                return try? Data(contentsOf: url)
            }.value
            guard !Task.isCancelled, let data else { return }
            click = NSSound(data: data)
        }
    }

    private var feedback: String? {
        if recorder.rejectedChord {
            if step == .combination { return ShortcutHotkeyPolicy.voiceChordFormat }
            return activation == .toggle ? ShortcutHotkeyPolicy.toggleShortcutMessage : ShortcutHotkeyPolicy.voiceShortcutMessage
        }
        if recording { return nil }
        return message ?? (step == .modifiers && !toggleNeedsKey ? ShortcutHotkeyPolicy.commonGlobalShortcutWarning(for: selection) : nil)
    }

    private var shortcutOptions: some View {
        VStack(spacing: MuesliTheme.spacing8) {
            Button {
                optionsExpanded.toggle()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: optionsExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                    Text("More shortcut options").font(MuesliTheme.callout())
                }
                .foregroundStyle(MuesliTheme.textSecondary)
                .padding(.vertical, 4)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("More shortcut options")
            .accessibilityValue(optionsExpanded ? "Expanded" : "Collapsed")

            if optionsExpanded {
                Picker("Recording mode", selection: $activation) {
                    Text("Hold to talk").tag(HotkeyMonitor.CombinationActivation.pushToTalk)
                    Text("Press to toggle").tag(HotkeyMonitor.CombinationActivation.toggle)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 246)

                HStack(spacing: MuesliTheme.spacing16) {
                    if activation == .toggle {
                        Button("Use F13–F20 alone") { step = .functionKey; message = nil }
                    } else {
                        Button("Build a combination…") {
                            startCombination(firstKey.flatMap(ShortcutHotkeyPolicy.modifierFlag(for:)) ?? [], suggested: true)
                        }
                    }
                    Button(action: record) {
                        Label("Press shortcut keys…", systemImage: "keyboard")
                    }
                    .accessibilityLabel("Press shortcut keys…")
                }
                .font(MuesliTheme.callout())
                .buttonStyle(.borderless)
            }
        }
    }

    private func actionButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(MuesliTheme.callout())
                .padding(.horizontal, MuesliTheme.spacing12)
                .padding(.vertical, 6)
        }
        .buttonStyle(.muesli(.secondary))
    }

    // The two bottom rows keep the same physical order when the letter keys appear.
    private var modifierRows: some View {
        let composing = step == .combination
        return VStack(spacing: composing ? 4 : 7) {
            HStack(spacing: 3) {
                modifierCap(56)
                Spacer(minLength: 0)
                if composing {
                    keys(OnboardingKeyboard.shiftRow)
                } else if selection.isCombination && canContinue {
                    Text(selection.displayLabel)
                        .font(MuesliTheme.headline())
                        .padding(.horizontal, 12)
                        .frame(height: 32)
                        .onboardingKeySurface(selected: true, background: MuesliTheme.backgroundRaised)
                        .accessibilityLabel(selection.spokenKeycapName)
                        .accessibilityAddTraits(.isSelected)
                }
                Spacer(minLength: 0)
                modifierCap(60)
            }
            HStack(spacing: composing ? 3 : 5) {
                ForEach(OnboardingKeyboard.leftBottomRow, id: \.self) { modifierCap($0) }
                Spacer(minLength: 8)
                if composing { keys([49]) }
                Spacer(minLength: 8)
                ForEach(OnboardingKeyboard.rightBottomRow, id: \.self) { modifierCap($0) }
                if composing { keys(OnboardingKeyboard.arrows) }
            }
        }
        .frame(maxWidth: 536)
    }

    private func modifierCap(_ code: UInt16) -> some View {
        let key = HotkeyConfig(keyCode: code, label: HotkeyConfig.label(for: code) ?? "")
        let flag = ShortcutHotkeyPolicy.modifierFlag(for: code)
        let composing = step == .combination
        let holdOnly = code == 63 && (activation == .toggle || composing)
        let selected = composing ? flag.map(flags.contains) == true
            : canContinue && !selection.isCombination && selection.keyCode == code
        let legend = key.displayLabel.components(separatedBy: " ").last ?? key.modifierName
        return Button {
            if composing, let flag {
                toggleBuilderModifier(flag)
            } else {
                selectFirstModifier(code)
            }
        } label: {
            VStack(spacing: 2) {
                if code == 63 && !holdOnly {
                    Image(systemName: "globe").font(.system(size: 18))
                } else {
                    Text(legend).font(composing ? MuesliTheme.headline() : MuesliTheme.title2())
                }
                if !composing {
                    Text(holdOnly ? "Hold only" : key.modifierName).font(MuesliTheme.caption())
                }
            }
            .frame(width: composing ? 30 : 60, height: composing ? 26 : 49)
            .onboardingKeySurface(selected: selected, background: held == code ? MuesliTheme.surfaceSelected : MuesliTheme.backgroundRaised)
        }
        .buttonStyle(.plain)
        .disabled(holdOnly)
        .accessibilityLabel(key.spokenKeycapName)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(holdOnly ? "Fn works on its own in Hold to talk." : key.spokenKeycapName)
    }

    private var combinationPicker: some View {
        VStack(spacing: 5) {
            if !flags.isEmpty && flags != .shift {
                HStack(spacing: 3) {
                    keys(extended ? OnboardingKeyboard.extendedRow : OnboardingKeyboard.functionRow)
                    Button(extended ? "F1–F12" : "F13–F20") { extended.toggle() }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(extended ? "Show F1 through F12" : "Show F13 through F20")
                }
                ForEach(OnboardingKeyboard.typingRows.indices, id: \.self) { row in
                    HStack(spacing: 3) { keys(OnboardingKeyboard.typingRows[row]) }
                }
            }
            modifierRows
        }
        .padding(8)
        .background(MuesliTheme.backgroundRaised, in: RoundedRectangle(cornerRadius: 10))
    }

    private func keys(_ codes: [UInt16]) -> some View {
        ForEach(codes, id: \.self) { code in
            let candidate = HotkeyConfig.combination(modifiers: flags, keyCode: code)
            if ShortcutHotkeyPolicy.allowsCombination(candidate, action: .dictation)
                || (step == .functionKey && activation == .toggle && candidate.isStandaloneDictationKey) {
                Button {
                    if accept(candidate) { resetPicker() }
                } label: {
                    Text(HotkeyConfig.keyLabel(for: code) ?? "")
                        .font(MuesliTheme.callout())
                        .frame(minWidth: code == 49 ? 50 : 25, maxWidth: code == 49 ? 114 : 35, minHeight: 26)
                        .onboardingKeySurface(selected: selection == candidate, background: MuesliTheme.backgroundBase)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selection == candidate ? .isSelected : [])
            }
        }
    }

    private func resetPicker() {
        recorder.cancel()
        step = .modifiers
        stagedFlags = []
        hasSuggestedModifier = false
        pickedModifier = nil
        extended = false
        message = toggleNeedsKey ? nil : problem(with: selection)
    }

    private func toggleBuilderModifier(_ flag: NSEvent.ModifierFlags) {
        stagedFlags.formSymmetricDifference(flag)
        hasSuggestedModifier = false
        message = nil
    }

    private func startCombination(_ flag: NSEvent.ModifierFlags, suggested: Bool = false) {
        stagedFlags = flag
        hasSuggestedModifier = suggested
        extended = false
        message = nil
        step = .combination
        let failure = recorder.start(.dictation, builderModifiers: builderFlags(holding:),
                                     acquire: controller.beginShortcutCapture, release: controller.endShortcutCapture) { gesture in
            if gesture.isCombination {
                if accept(gesture) { resetPicker() }
            } else if let modifier = ShortcutHotkeyPolicy.modifierFlag(for: gesture.keyCode) {
                if hasSuggestedModifier { stagedFlags = [] }
                toggleBuilderModifier(modifier)
            } else {
                message = "Fn works on its own in Hold to talk."
            }
        }
        if let failure {
            resetPicker()
            message = failure
        }
    }

    private func selectFirstModifier(_ code: UInt16) {
        guard let label = HotkeyConfig.label(for: code) else { return }
        if activation == .toggle, let flag = ShortcutHotkeyPolicy.modifierFlag(for: code) {
            startCombination(flag)
        } else {
            resetPicker()
            pickedModifier = code
            accept(HotkeyConfig(keyCode: code, label: label))
        }
    }

    private func problem(with shortcut: HotkeyConfig) -> String? {
        let result = controller.validateOnboardingDictationHotkey(shortcut, activation: activation)
        return result.didUpdate ? nil : result.message
    }

    @discardableResult
    private func accept(_ shortcut: HotkeyConfig) -> Bool {
        message = problem(with: shortcut)
        guard message == nil else { return false }
        selection = shortcut
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        if soundEnabled { click?.play() }
        return true
    }

    private func record() {
        resetPicker()
        if let failure = recorder.start(.dictation, requiresCombination: activation == .toggle,
                                       acquire: controller.beginShortcutCapture, release: controller.endShortcutCapture,
                                       commit: { _ = accept($0) }) {
            message = failure
        }
    }
}

/// Observe bare modifier gestures only inside the picker window. Leave normal
/// shortcuts and keyboard navigation to AppKit and discard interrupted gestures.
private struct ModifierKeyListener: NSViewRepresentable {
    @Binding var held: UInt16?
    let select: (UInt16) -> Void

    func makeNSView(context: Context) -> Listener {
        let view = Listener()
        view.update = { held = $0 }
        view.select = select
        return view
    }

    func updateNSView(_ view: Listener, context: Context) {
        view.update = { held = $0 }
        view.select = select
    }

    static func dismantleNSView(_ view: Listener, coordinator: ()) {
        view.stop()
    }

    final class Listener: NSView {
        var update: ((UInt16?) -> Void)?
        var select: ((UInt16) -> Void)?
        private var gesture = ModifierKeyGesture()
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard let window else { return }
            NotificationCenter.default.addObserver(self, selector: #selector(resetGesture),
                name: NSWindow.didResignKeyNotification, object: window)
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown, .leftMouseDown]) { [weak self, weak window] event in
                guard let self, let window, window.isKeyWindow, (event.window == nil || event.window === window) else { return event }
                self.handle(event)
                return event
            }
        }

        private func handle(_ event: NSEvent) {
            let previous = gesture.held
            let selection = gesture.receive(event.type, keyCode: event.type == .leftMouseDown ? 0 : event.keyCode,
                                            flags: event.modifierFlags)
            if previous != gesture.held { update?(gesture.held) }
            if let selection { select?(selection) }
        }

        @objc private func resetGesture() {
            let wasHeld = gesture.held != nil
            gesture = ModifierKeyGesture()
            if wasHeld { update?(nil) }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
            resetGesture()
        }
    }
}

/// A selection is committed on the matching release. Once a second key or a
/// click interrupts a gesture, wait for all modifiers to rise before rearming.
struct ModifierKeyGesture {
    private(set) var held: UInt16?
    private var awaitingRelease = false

    mutating func receive(_ type: NSEvent.EventType, keyCode: UInt16, flags: NSEvent.ModifierFlags) -> UInt16? {
        let modifiers = flags.intersection([.command, .option, .control, .shift, .function])
        guard type == .flagsChanged else {
            if !modifiers.isEmpty {
                awaitingRelease = true
                held = nil
            }
            return nil
        }
        if modifiers.isEmpty {
            let selection = held == keyCode ? held : nil
            self = Self()
            return selection
        }
        if !awaitingRelease && modifiers.rawValue.nonzeroBitCount == 1 && HotkeyConfig.label(for: keyCode) != nil {
            held = keyCode
        } else {
            held = nil
        }
        awaitingRelease = true
        return nil
    }
}
