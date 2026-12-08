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
}

/// Physical macOS key codes in keyboard order. The caps use the same legends as saved shortcuts.
enum OnboardingKeyboard {
    static let functionRow: [UInt16] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]
    static let extendedRow: [UInt16] = [105, 107, 113, 106, 64, 79, 80, 90]
    static let typingRows: [[UInt16]] = [
        [50, 18, 19, 20, 21, 23, 22, 26, 28, 25, 29, 27, 24],
        [12, 13, 14, 15, 17, 16, 32, 34, 31, 35, 33, 30, 42],
        [0, 1, 2, 3, 5, 4, 38, 40, 37, 41, 39],
        [56, 6, 7, 8, 9, 11, 45, 46, 43, 47, 44, 60],
        [63, 59, 58, 55, 49, 54, 61, 62, 123, 126, 125, 124]
    ]
}

struct OnboardingKeyPicker: View {
    @Binding var selection: HotkeyConfig
    @Binding var activation: HotkeyMonitor.CombinationActivation
    @Binding var ready: Bool
    let controller: MuesliController
    let soundEnabled: Bool
    @State private var recorder = HotkeyShortcutRecorder()
    @State private var modifierKeys: [UInt16] = []
    @State private var extended = false
    @State private var held: UInt16?
    @State private var message: String?
    @State private var click: NSSound?

    private var recording: Bool { recorder.target != nil }
    private var stagedFlags: NSEvent.ModifierFlags {
        modifierKeys.compactMap(ShortcutHotkeyPolicy.modifierFlag(for:))
            .reduce(into: NSEvent.ModifierFlags()) { $0.formUnion($1) }
    }
    private var selectingChord: Bool {
        modifierKeys.count > 1 || (!modifierKeys.isEmpty && activation == .toggle)
    }
    private var canContinue: Bool { !recording && !selectingChord && message == nil }

    private var keyboardPrompt: String {
        if recording { return "Press and release your shortcut. Esc cancels." }
        if modifierKeys.isEmpty {
            return activation == .toggle
                ? "Click a modifier to start, or choose F13–F20."
                : "Click a modifier to use it alone or start a combination."
        }
        if stagedFlags == .shift { return "Add Control, Option, or Command to combine Shift with a key." }
        return "Click an available key, or add another modifier."
    }

    var body: some View {
        VStack(spacing: MuesliTheme.spacing12) {
            Text("Dictation shortcut").font(MuesliTheme.title1())
            Picker("Recording mode", selection: $activation) {
                Text("Hold to talk").tag(HotkeyMonitor.CombinationActivation.pushToTalk)
                Text("Press to toggle").tag(HotkeyMonitor.CombinationActivation.toggle)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 246)
            Text(keyboardPrompt)
                .font(MuesliTheme.body())
                .foregroundStyle(MuesliTheme.textSecondary)

            VStack(spacing: 4) {
                HStack(spacing: 3) {
                    keys(extended ? OnboardingKeyboard.extendedRow : OnboardingKeyboard.functionRow)
                    Button(extended ? "F1–F12" : "F13–F20") { extended.toggle() }
                        .buttonStyle(.borderless)
                        .font(MuesliTheme.caption())
                        .accessibilityLabel(extended ? "Show F1 through F12" : "Show F13 through F20")
                }
                ForEach(OnboardingKeyboard.typingRows.indices, id: \.self) { row in
                    HStack(spacing: 3) { keys(OnboardingKeyboard.typingRows[row]) }
                }
            }
            .padding(8)
            .background(MuesliTheme.backgroundRaised, in: RoundedRectangle(cornerRadius: 10))
            .disabled(recording)

            HStack(spacing: MuesliTheme.spacing12) {
                Text(selectingChord ? modifierKeys.compactMap(HotkeyConfig.symbolLabel(for:)).joined(separator: " + ") + " + …" : "Selected: " + selection.spokenKeycapName)
                    .font(MuesliTheme.body())
                Button(recording ? "Cancel recording" : "Record shortcut") {
                    if recording { recorder.cancel() } else { record() }
                }
                .buttonStyle(.muesli(.secondary))
            }
            if let feedback {
                Text(feedback)
                    .font(MuesliTheme.caption())
                    .foregroundStyle(recording && !recorder.rejectedChord ? MuesliTheme.textSecondary : MuesliTheme.warningText)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .foregroundStyle(MuesliTheme.textPrimary)
        .padding(.horizontal, MuesliTheme.spacing16)
        .background {
            if !recording {
                ModifierKeyListener(held: $held) { code in
                    modifierKeys.removeAll()
                    if let label = HotkeyConfig.label(for: code) { accept(HotkeyConfig(keyCode: code, label: label)) }
                }
            }
        }
        .onAppear {
            extended = selection.combinationKeyCode.map(OnboardingKeyboard.extendedRow.contains) ?? false
            message = problem(with: selection)
            ready = canContinue
        }
        .onChange(of: canContinue) { _, value in ready = value }
        .onChange(of: activation) { _, _ in
            recorder.cancel()
            modifierKeys.removeAll()
            message = problem(with: selection)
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
            return activation == .toggle ? ShortcutHotkeyPolicy.toggleShortcutMessage : ShortcutHotkeyPolicy.voiceShortcutMessage
        }
        if recording { return nil }
        return message ?? (selectingChord ? nil : ShortcutHotkeyPolicy.commonGlobalShortcutWarning(for: selection))
    }

    private func keys(_ codes: [UInt16]) -> some View {
        ForEach(codes, id: \.self) { code in
            let modifier = HotkeyConfig.label(for: code)
            let name = modifier ?? HotkeyConfig.keyLabel(for: code) ?? ""
            let legend = HotkeyConfig.symbolLabel(for: code)?.components(separatedBy: " ").last ?? name
            let selected = held == code || modifierKeys.contains(code)
            let enabled = canChoose(code)
            Button { choose(code) } label: {
                Text(legend)
                    .font(MuesliTheme.font(size: 13, weight: selected ? .bold : .medium))
                    .frame(minWidth: code == 49 ? 50 : 25, maxWidth: code == 49 ? 114 : 35, minHeight: 26)
                    .foregroundStyle(selected ? MuesliTheme.accentText : enabled ? MuesliTheme.textPrimary : MuesliTheme.textTertiary)
                    .background(selected ? MuesliTheme.surfaceSelected : MuesliTheme.backgroundBase,
                                in: RoundedRectangle(cornerRadius: 5))
                    .overlay {
                        RoundedRectangle(cornerRadius: 5)
                            .strokeBorder(selected ? MuesliTheme.accent : MuesliTheme.surfaceBorder, lineWidth: selected ? 2 : 1)
                            .allowsHitTesting(false)
                    }
            }
            .buttonStyle(.plain)
            .disabled(!enabled)
            .accessibilityLabel(modifier.map { HotkeyConfig(keyCode: code, label: $0).spokenKeycapName } ?? name)
            .accessibilityAddTraits(selected ? .isSelected : [])
        }
    }

    private func canChoose(_ code: UInt16) -> Bool {
        if ShortcutHotkeyPolicy.modifierFlag(for: code) != nil { return true }
        if HotkeyConfig.label(for: code) != nil { return activation == .pushToTalk && modifierKeys.isEmpty }
        let candidate = HotkeyConfig.combination(modifiers: stagedFlags, keyCode: code)
        return ShortcutHotkeyPolicy.allowsCombination(candidate, action: .dictation)
            || (activation == .toggle && candidate.isStandaloneDictationKey)
    }

    private func choose(_ code: UInt16) {
        if let label = HotkeyConfig.label(for: code) {
            message = nil
            if let flag = ShortcutHotkeyPolicy.modifierFlag(for: code) {
                let alreadySelected = modifierKeys.contains(code)
                modifierKeys.removeAll { ShortcutHotkeyPolicy.modifierFlag(for: $0) == flag }
                if !alreadySelected { modifierKeys.append(code) }
                if modifierKeys.isEmpty { message = problem(with: selection); return }
                guard modifierKeys.count == 1, activation == .pushToTalk, let single = modifierKeys.first,
                      let name = HotkeyConfig.label(for: single) else { return }
                accept(HotkeyConfig(keyCode: single, label: name))
            } else {
                modifierKeys.removeAll()
                accept(HotkeyConfig(keyCode: code, label: label))
            }
            return
        }
        let candidate = HotkeyConfig.combination(modifiers: stagedFlags, keyCode: code)
        if accept(candidate) { modifierKeys.removeAll() }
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
        if let code = shortcut.combinationKeyCode, HotkeyConfig.digitAndFunctionKeyLabels[code]?.hasPrefix("F") == true {
            extended = OnboardingKeyboard.extendedRow.contains(code)
        }
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        if soundEnabled { click?.play() }
        return true
    }

    private func record() {
        modifierKeys.removeAll()
        message = problem(with: selection)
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
