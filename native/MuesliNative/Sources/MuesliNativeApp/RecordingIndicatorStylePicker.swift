import SwiftUI

enum RecordingIndicatorStyle: String, CaseIterable {
    case classic, minimal, notch

    var title: String { rawValue.capitalized }
    var description: String {
        switch self {
        case .classic: return "A compact floating capsule."
        case .minimal: return "A quiet bar until you need it."
        case .notch: return "Activity around your camera notch."
        }
    }
}

extension AppConfig {
    // Interpret existing preferences without resetting anyone's selection.
    var recordingIndicatorStyle: RecordingIndicatorStyle {
        if indicatorAnchor == .notch { return .notch }
        return indicatorHoverStyle == .shortcutPill ? .minimal : .classic
    }

    mutating func selectRecordingIndicatorStyle(_ style: RecordingIndicatorStyle) {
        if style == .notch {
            if indicatorAnchor != .notch { savedFloatingIndicatorAnchor = indicatorAnchor }
            indicatorAnchor = .notch
        } else {
            if indicatorAnchor == .notch {
                indicatorAnchor = savedFloatingIndicatorAnchor.flatMap { $0 == .notch ? nil : $0 } ?? .topCenter
            }
            indicatorHoverStyle = style == .minimal ? .shortcutPill : .classic
        }
    }
}

struct RecordingIndicatorStylePicker: View {
    let selection: RecordingIndicatorStyle
    /// `AppConfig.recordingColorHex`, so the previews use the real indicator's colours.
    var recordingColorHex = "1e1e2e"
    let onSelect: (RecordingIndicatorStyle) -> Void

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 210), spacing: 12)], spacing: 12) {
            ForEach(RecordingIndicatorStyle.allCases, id: \.self) { style in
                Button { onSelect(style) } label: {
                    VStack(spacing: 12) {
                        RecordingIndicatorPreview(style: style, recordingColorHex: recordingColorHex)
                            .frame(height: 200)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .accessibilityHidden(true)
                        HStack(spacing: 8) {
                            Image(systemName: selection == style ? "largecircle.fill.circle" : "circle")
                                .foregroundStyle(selection == style ? MuesliTheme.accentText : MuesliTheme.textSecondary)
                            Text(style.title).font(MuesliTheme.font(.headline))
                        }
                        .frame(maxWidth: .infinity)
                        Text(style.description).font(MuesliTheme.font(.caption)).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity, minHeight: 32, alignment: .top)
                    }
                    .padding(12)
                    .background(Color.primary.opacity(0.025))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12)
                            .strokeBorder(selection == style ? MuesliTheme.accentText : MuesliTheme.surfaceBorder,
                                          lineWidth: selection == style ? 2 : 1)
                            .allowsHitTesting(false)
                    }
                    .contentShape(RoundedRectangle(cornerRadius: 12))
                }
                .featureTourTarget(style == .notch ? .recordingIndicatorStyle : nil)
                .buttonStyle(.plain)
                .accessibilityLabel(style.title)
                .accessibilityValue(selection == style ? "Selected" : "Not selected")
                .accessibilityHint(style.description)
                .accessibilityAddTraits(selection == style ? [.isSelected] : [])
            }
        }
        // Limit the adaptive grid to three cards; otherwise wide settings panes
        // reserve empty columns after Notch and make the choices look left-aligned.
        .frame(maxWidth: 3 * 210 + 2 * 12)
        .frame(maxWidth: .infinity, alignment: .center)
    }
}

/// Resolution-independent previews of the real indicator: labels remain
/// accessible native text, and the mark, surface, dots and colours come from
/// the same renderer and helpers the floating pill and notch draw with.
struct RecordingIndicatorPreview: View {
    let style: RecordingIndicatorStyle
    /// Colours for `AppConfig.recordingColorHex`, which the real pill fills
    /// with: looked up once per preview from the shared cache, never derived
    /// while SwiftUI renders.
    private let colors: RecordingIndicatorColors

    init(style: RecordingIndicatorStyle, recordingColorHex: String = "1e1e2e") {
        self.style = style
        colors = .forHex(recordingColorHex)
    }

    /// The floating pill is drawn at 1.5x so it reads at card size.
    private static let pillScale: CGFloat = 1.5
    /// A frozen moment of speech: the middle dots voiced, the outer ones silent.
    private static let speakingSample: [CGFloat] = [0, 0, 0.4, 0.75, 1, 0.6, 0.3, 0, 0]

    /// The centred part of the speaking sample for `count` dots.
    private static func speakingLevels(count: Int) -> [CGFloat] {
        let drop = max(0, (speakingSample.count - count) / 2)
        return Array(speakingSample.dropFirst(drop).prefix(count))
    }

    var body: some View {
        GeometryReader { geometry in
            VStack(spacing: 18) {
                sample(active: false)
                sample(active: true)
            }
            .frame(width: 240, height: 200)
            .scaleEffect(min(1, geometry.size.width / 240))
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .background(LinearGradient(colors: [Color(white: 0.64), Color(white: 0.76)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing))
    }

    private func logo(size: CGFloat, ink: NSColor = .white) -> some View {
        Group {
            if let image = MenuBarIconRenderer.make(choice: "muesli") {
                Image(nsImage: image).resizable().scaledToFit()
            }
        }.frame(width: size, height: size).foregroundStyle(Color(nsColor: ink))
    }

    /// Voice dots from the shared dot math, for a frozen speaking sample.
    private func voiceDots(count: Int, ink: NSColor, voice: NSColor,
                           silentOpacity: CGFloat = IndicatorWaveformDynamics.defaultSilentDotOpacity,
                           scale: CGFloat = 1) -> some View {
        let levels = Self.speakingLevels(count: count)
        return Canvas { context, size in
            let bounds = CGRect(x: 0, y: 0, width: size.width / scale, height: size.height / scale)
            context.scaleBy(x: scale, y: scale)
            for (index, level) in levels.enumerated() {
                let dot = IndicatorWaveformDynamics.voiceDot(amplitude: level, silentOpacity: silentOpacity)
                let frame = IndicatorWaveformDynamics.dotFrame(index: index, count: count, height: dot.height, bounds: bounds)
                context.fill(Capsule().path(in: frame),
                             with: .color(Color(nsColor: dot.voiced ? voice : ink).opacity(dot.opacity)))
            }
        }
    }

    /// The solid surface shared by the Classic idle pill and plain dictation:
    /// the recording colour at full opacity with a quiet 1 pt border.
    private func solidPill<Content: View>(_ size: NSSize, @ViewBuilder content: () -> Content) -> some View {
        content()
            .frame(width: size.width * Self.pillScale, height: size.height * Self.pillScale)
            .background(Color(nsColor: colors.surface), in: Capsule())
            .overlay { Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 1) }
            .shadow(color: .black.opacity(0.22), radius: 5, y: 3)
    }

    /// Hold dictation: no controls, just the voice dots.
    private var holdPill: some View {
        solidPill(FloatingIndicatorController.recordingPillSize(
            handsFree: false, insertionStopTitle: nil, cursorInsertionStopped: false)) {
            voiceDots(count: IndicatorWaveformDynamics.dotCount, ink: colors.foreground, voice: colors.voice,
                      silentOpacity: colors.silentDotOpacity, scale: Self.pillScale)
        }
    }

    /// The Classic idle pill: 44 x 28 with the mark centred at 14 pt, in the
    /// same readable ink as the dots.
    private var idlePill: some View {
        solidPill(NSSize(width: 44, height: 28)) { logo(size: 14 * Self.pillScale, ink: colors.foreground) }
    }

    private func sample(active: Bool) -> some View {
        VStack(spacing: 12) {
            Text(active ? "Recording" : "At rest").font(MuesliTheme.font(size: 11)).foregroundStyle(.black.opacity(0.7))
            Group {
                if style == .notch {
                    notch(active: active)
                } else if active {
                    holdPill
                } else if style == .minimal {
                    Capsule().fill(.black.opacity(0.4)).frame(width: 64, height: 5)
                        .frame(height: 34)
                } else {
                    idlePill
                }
            }.frame(height: 42)
        }
    }

    private func notch(active: Bool) -> some View {
        HStack(spacing: 0) {
            if active {
                // Hold dictation shows the mark alone on the left.
                logo(size: 16).frame(width: 76)
            }
            Color.black.frame(width: 74)
            if active {
                voiceDots(count: NotchWaveformView.voiceDotCount, ink: .white, voice: IndicatorWaveformDynamics.voiceColor)
                    .frame(height: 20)
                    .padding(.horizontal, 6)
                    .frame(width: 76)
            }
        }
        .frame(height: 30)
        .background(.black)
        .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: 10, bottomTrailingRadius: 10))
        .overlay {
            if active {
                // The real notch's edge light once it settles.
                UnevenRoundedRectangle(bottomLeadingRadius: 10, bottomTrailingRadius: 10)
                    .strokeBorder(NotchIndicatorView.edgeLight(
                        accent: colors.notchAccent,
                        intensity: NotchIndicatorView.settledEdgeIntensity), lineWidth: 0.75)
            }
        }
        .frame(width: 240, height: 30, alignment: .top)
        .background(.white.opacity(0.18))
    }
}
