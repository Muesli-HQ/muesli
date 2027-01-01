import AppKit
import Foundation
import SwiftUI

/// WCAG 2.x relative luminance and contrast for 8-bit sRGB hex colors.
enum MuesliContrast {
    static func luminance(_ hex: Int) -> Double {
        func channel(_ value: Int) -> Double {
            let c = Double(value) / 255
            return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel((hex >> 16) & 0xFF)
            + 0.7152 * channel((hex >> 8) & 0xFF)
            + 0.0722 * channel(hex & 0xFF)
    }

    static func ratio(_ a: Int, _ b: Int) -> Double {
        let la = luminance(a)
        let lb = luminance(b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    /// Source-over compositing in encoded sRGB, as opaque layers are usually blended.
    static func composite(_ color: Int, opacity: Double, over base: Int) -> Int {
        mix(base, toward: color, amount: opacity)
    }

    /// Moves each channel `amount` of the way toward `target`. Mixing toward black or white
    /// keeps the hue angle, so a shade stays recognisably the same accent.
    static func mix(_ color: Int, toward target: Int, amount: Double) -> Int {
        func channel(_ shift: Int) -> Int {
            let from = Double((color >> shift) & 0xFF)
            let to = Double((target >> shift) & 0xFF)
            return Int((from + (to - from) * amount).rounded())
        }
        return (channel(16) << 16) | (channel(8) << 8) | channel(0)
    }
}

/// Accent roles derived once from a saved accent for Light and Dark. Each role is a dynamic
/// color that selects a precomputed value, so views do no parsing or contrast work while
/// rendering. Ultra Dark overrides live in `MuesliTheme`.
struct MuesliAccentPalette {
    struct Values: Equatable {
        /// The raw saved accent (or adaptive default), unchanged. Used by swatches and switches.
        let fill: Int
        /// Deepened only as far as needed for 4.6:1 white-ink contrast on filled accent controls.
        let buttonFill: Int
        /// Black or white, whichever contrasts more with the raw swatch `fill`.
        let onFill: Int
        /// White ink carried by `buttonFill`.
        let onButtonFill: Int
        /// Same-hue shade with at least 6:1 on neutral surfaces and accent tints.
        let text: Int
        /// Overlay for hover/pressed `buttonFill` that deepens away from `onButtonFill`.
        let stateShade: Int
    }

    static let minimumTextContrast = 6.0
    /// Leave headroom above the text target for 8-bit blending and color conversion.
    private static let derivationTarget = minimumTextContrast + 0.1
    private static let whiteInkFillTarget = 4.6
    private static let shadeSteps = 50

    let light: Values
    let dark: Values
    let fill: Color
    let buttonFill: Color
    let onFill: Color
    let onButtonFill: Color
    let text: Color
    let stateShade: Color
    let badgeFill: Color

    init(lightFill: Int, darkFill: Int) {
        let light = Self.values(fill: lightFill, dark: false)
        let dark = Self.values(fill: darkFill, dark: true)
        self.light = light
        self.dark = dark
        fill = Self.color(light: light.fill, dark: dark.fill)
        buttonFill = Self.color(light: light.buttonFill, dark: dark.buttonFill)
        onFill = Self.color(light: light.onFill, dark: dark.onFill)
        onButtonFill = Self.color(light: light.onButtonFill, dark: dark.onButtonFill)
        text = Self.color(light: light.text, dark: dark.text)
        stateShade = Self.color(light: light.stateShade, dark: dark.stateShade)
        badgeFill = buttonFill
    }

    /// Filled accent controls and small white badges deepen pale accents just enough for white ink.
    static func filledSurfaceHex(_ fill: Int) -> Int {
        for step in 0...shadeSteps {
            let candidate = MuesliContrast.mix(fill, toward: 0x000000, amount: Double(step) / Double(shadeSteps))
            if MuesliContrast.ratio(0xFFFFFF, candidate) >= whiteInkFillTarget { return candidate }
        }
        return 0x000000
    }

    /// Small white badge labels share the same white-ink fill deepening.
    static func badgeFillHex(_ fill: Int) -> Int {
        filledSurfaceHex(fill)
    }

    /// Identical values stay plain sRGB colors, as saved accents always were.
    private static func color(light: Int, dark: Int) -> Color {
        light == dark ? Color(hex: light) : Color.adaptive(dark: dark, light: light)
    }

    func values(dark: Bool) -> Values { dark ? self.dark : light }

    private static var cache: [String: MuesliAccentPalette] = [:]

    /// Cached palette for a saved accent hex. Nil, empty, unparsable and the legacy `1e1e2e`
    /// value mean the adaptive default accent.
    static func palette(forHex hex: String?) -> MuesliAccentPalette {
        let key = hex?.lowercased() ?? ""
        if let cached = cache[key] { return cached }
        let palette: MuesliAccentPalette
        if let value = parsedHex(hex) {
            palette = MuesliAccentPalette(lightFill: value, darkFill: value)
        } else {
            palette = MuesliAccentPalette(
                lightFill: MuesliTheme.defaultAccentLightHex,
                darkFill: MuesliTheme.defaultAccentDarkHex
            )
        }
        cache[key] = palette
        return palette
    }

    /// Parses saved accents the way they have always been read: any hex digits, low 24 bits.
    static func parsedHex(_ hex: String?) -> Int? {
        guard let hex else { return nil }
        let digits = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
            .lowercased()
        guard !digits.isEmpty, digits != "1e1e2e", let value = UInt64(digits, radix: 16) else { return nil }
        return Int(value & 0xFFFFFF)
    }

    static func values(fill: Int, dark: Bool) -> Values {
        let white = 0xFFFFFF
        let ink = MuesliTheme.darkInkHex
        let buttonFill = filledSurfaceHex(fill)
        let onFill = MuesliContrast.ratio(white, fill) >= MuesliContrast.ratio(ink, fill) ? white : ink
        return Values(
            fill: fill,
            buttonFill: buttonFill,
            onFill: onFill,
            onButtonFill: white,
            text: accentText(for: fill, buttonFill: buttonFill, dark: dark),
            stateShade: ink
        )
    }

    /// Every opaque background accent text must remain legible on, including the tinted
    /// control states built from `buttonFill` (and raw `fill` when distinct).
    static func textBackgrounds(fill: Int, dark: Bool) -> [Int] {
        let tints = [MuesliTheme.accentTintRest, MuesliTheme.accentTintHover, MuesliTheme.accentTintPressed]
        let buttonFill = filledSurfaceHex(fill)
        let tintSources = buttonFill == fill ? [fill] : [fill, buttonFill]
        let tinted = MuesliTheme.tintBaseHexes(dark: dark).flatMap { base in
            tintSources.flatMap { source in
                tints.map { MuesliContrast.composite(source, opacity: $0, over: base) }
            }
        }
        return MuesliTheme.textSurfaceHexes(dark: dark) + tinted
    }

    private static func accentText(for fill: Int, buttonFill: Int, dark: Bool) -> Int {
        let backgrounds = textBackgrounds(fill: fill, dark: dark)
        let target = dark ? 0xFFFFFF : MuesliTheme.darkInkHex
        for step in 0...shadeSteps {
            let candidate = MuesliContrast.mix(fill, toward: target, amount: Double(step) / Double(shadeSteps))
            if backgrounds.allSatisfy({ MuesliContrast.ratio(candidate, $0) >= derivationTarget }) {
                return candidate
            }
        }
        return target
    }
}
