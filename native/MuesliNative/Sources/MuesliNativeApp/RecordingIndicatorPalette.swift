import AppKit
import SwiftUI

/// The notch is always black (it surrounds camera hardware). The neutral theme
/// uses the app's default dark accent so activity stays visible on that surface.
enum RecordingIndicatorPalette {
    static func accent(hex: String) -> NSColor {
        let value = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "").lowercased()
        let parsed = value.count == 6 && value != "1e1e2e" ? UInt64(value, radix: 16) : nil
        let rgb = parsed ?? UInt64(MuesliTheme.defaultAccentDarkHex)
        return NSColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255,
                       green: CGFloat((rgb >> 8) & 255) / 255,
                       blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }
}

/// The dictation indicator's colours for one saved `recordingColorHex`,
/// derived once and cached per hex like `MuesliAccentPalette`, so neither the
/// pill's layout nor the Appearance previews parse hex or compute contrast
/// while drawing.
struct RecordingIndicatorColors {
    /// The solid, fully opaque pill surface.
    let surface: NSColor
    /// Readable marks on `surface`: silent dots, shimmer, cancel, finish, the idle mark.
    let foreground: NSColor
    /// Voiced dots on `surface`.
    let voice: NSColor
    /// The quiet cancel mark's opacity on `surface` (at least 3:1).
    let cancelMarkOpacity: CGFloat
    /// Silent dots' opacity on `surface` (at least 3:1).
    let silentDotOpacity: CGFloat
    /// Classic idle hotkey cue opacity on `surface` (at least 4.5:1).
    let idleHotkeyCueOpacity: CGFloat
    /// Classic idle hover prompt opacity on `surface` (at least 4.5:1).
    let idleHoverPromptOpacity: CGFloat
    /// Plain-pill message text ("Didn't catch that") opacity on `surface` (at least 4.5:1).
    let messageTextOpacity: CGFloat
    /// The notch's accent, for its edge light.
    let notchAccent: NSColor

    /// Bounded by its inputs: keys are only the seven Appearance presets and
    /// the saved `recordingColorHex` (there is no free colour picker), so the
    /// cache and the DEBUG count hold a handful of entries for the process.
    @MainActor private static var cache: [String: RecordingIndicatorColors] = [:]
    #if DEBUG
    /// How often each hex was derived, so tests can see the cache at work.
    @MainActor private(set) static var derivations: [String: Int] = [:]
    #endif

    @MainActor static func forHex(_ hex: String) -> RecordingIndicatorColors {
        if let cached = cache[hex] { return cached }
        #if DEBUG
        derivations[hex, default: 0] += 1
        #endif
        let surface = FloatingIndicatorController.solidSurface(hex: hex)
        let marks = IndicatorWaveformDynamics.palette(surface: surface)
        let colors = RecordingIndicatorColors(
            surface: surface,
            foreground: marks.foreground,
            voice: marks.voice,
            cancelMarkOpacity: IndicatorWaveformDynamics.cancelMarkOpacity(foreground: marks.foreground, surface: surface),
            silentDotOpacity: IndicatorWaveformDynamics.silentDotOpacity(foreground: marks.foreground, surface: surface),
            idleHotkeyCueOpacity: IndicatorWaveformDynamics.readableOpacity(0.78, foreground: marks.foreground, surface: surface, minimumContrast: 4.5),
            idleHoverPromptOpacity: IndicatorWaveformDynamics.readableOpacity(0.75, foreground: marks.foreground, surface: surface, minimumContrast: 4.5),
            messageTextOpacity: IndicatorWaveformDynamics.readableOpacity(0.92, foreground: marks.foreground, surface: surface, minimumContrast: 4.5),
            notchAccent: RecordingIndicatorPalette.accent(hex: hex))
        cache[hex] = colors
        return colors
    }
}
