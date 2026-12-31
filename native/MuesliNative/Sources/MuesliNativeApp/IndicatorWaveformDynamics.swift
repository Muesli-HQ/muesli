import AppKit

/// Shared by the floating pill and notch. Rendering remains owned by each surface.
enum IndicatorWaveformDynamics {
    /// Classic capsule dimensions, also used by the notch's standing waveform.
    static func standingBarFrame(index: Int, count: Int = 5, amplitude: CGFloat, bounds: CGRect, overlapsMeeting: Bool = false) -> CGRect {
        guard count > 0, index >= 0, index < count else { return .zero }
        let bounds = overlapsMeeting
            ? CGRect(x: bounds.maxX - 85, y: bounds.minY, width: 27, height: bounds.height) : bounds
        let naturalWidth = CGFloat(count * 6 - 3)
        let scale = min(1, max(0, bounds.width) / naturalWidth)
        let width: CGFloat = 3 * scale
        let spacing: CGFloat = 3 * scale
        let total = CGFloat(count) * width + CGFloat(max(0, count - 1)) * spacing
        let height = min(bounds.height, 3 + 11 * max(0, min(1, amplitude)))
        return CGRect(x: bounds.midX - total / 2 + CGFloat(index) * (width + spacing),
                      y: bounds.midY - height / 2, width: width, height: height)
    }

    static func amplitude(decibels: Float) -> CGFloat {
        guard decibels.isFinite else { return 0 }
        return max(0, min(1, CGFloat(decibels + 68) / 38))
    }

    /// Perceptual speech curve for voice dots (-58 dB floor, -14 dB ceiling,
    /// gamma 1.5) so ambient noise stays silent, -50 dB quiet speech registers,
    /// and conversational speech (-45...-20 dB) spans the pill's height without
    /// clipping flat at -30 dB.
    static func voiceAmplitude(decibels: Float) -> CGFloat {
        guard decibels.isFinite, decibels > -58 else { return 0 }
        let normalized = min(1, CGFloat(decibels + 58) / 44)
        return pow(normalized, 1.5)
    }

    static func smooth(_ amplitude: CGFloat, previous: CGFloat) -> CGFloat {
        0.48 * amplitude + 0.52 * previous
    }

    static func standingWeight(index: Int, count: Int) -> CGFloat {
        let profile: [CGFloat] = [0.6, 0.85, 1, 0.85, 0.6]
        guard count > 1 else { return 1 }
        let position = CGFloat(index) / CGFloat(count - 1) * 4
        let lower = min(3, max(0, Int(position)))
        let fraction = position - CGFloat(lower)
        return profile[lower] + (profile[lower + 1] - profile[lower]) * fraction
    }

    /// Bars shown while no live audio level is drawn. The same bars persist
    /// from key press to dismissal, so surfaces change motion, not shape.
    enum SyntheticActivity: Equatable {
        /// The microphone is opening: bars breathe in place.
        case waiting
        /// Speech is being turned into text: bars rest low while a soft
        /// highlight glides back and forth.
        case processing
    }

    /// One processing sweep, out and back.
    static let processingSweepPeriod: CGFloat = 1.1

    /// Amplitude (0...1) and opacity for a synthetic bar. Reduce Motion holds
    /// both activities still instead of animating them.
    static func syntheticBar(_ activity: SyntheticActivity, index: Int, count: Int,
                             elapsed: CGFloat, reduceMotion: Bool) -> (amplitude: CGFloat, opacity: CGFloat) {
        let weight = standingWeight(index: index, count: count)
        switch activity {
        case .waiting:
            guard !reduceMotion else { return (0.28 + 0.22 * weight, 0.56) }
            let wave = sin(elapsed * 5.8 + CGFloat(index) * 0.72) + 1
            return (0.28 + wave * 0.22 * weight, 0.38 + wave * 0.18)
        case .processing:
            guard !reduceMotion, count > 1 else { return (0.12, 0.6) }
            let progress = (1 - cos(elapsed * 2 * .pi / processingSweepPeriod)) / 2
            let distance = abs(CGFloat(index) - CGFloat(count - 1) * progress)
            let highlight = max(0, 1 - distance / max(1.2, CGFloat(count) * 0.3))
            return (0.12 + 0.2 * highlight * weight, 0.32 + 0.63 * highlight)
        }
    }

    /// One frame of a synthetic bar on either surface, eased from `current`
    /// toward its target. Reduce Motion draws the held target itself, so a
    /// bar never grows into place.
    static func syntheticBarStep(_ activity: SyntheticActivity, index: Int, count: Int, elapsed: CGFloat,
                                 reduceMotion: Bool,
                                 current: (amplitude: CGFloat, opacity: CGFloat)) -> (amplitude: CGFloat, opacity: CGFloat) {
        let target = syntheticBar(activity, index: index, count: count, elapsed: elapsed, reduceMotion: reduceMotion)
        guard !reduceMotion else { return target }
        return (approach(current.amplitude, target.amplitude), approach(current.opacity, target.opacity))
    }

    // MARK: Voice dots

    static let dotCount = 7
    /// Blue shown on dots while the microphone hears speech.
    static let voiceColorRGB = 0x89b4fa
    static var voiceColor: NSColor { .muesliHex(voiceColorRGB) }
    /// Near-black ink for marks on a light accent; also the default surface.
    static let darkForegroundRGB = 0x1e1e2e

    // MARK: Surface palette

    /// Deepens a surface color just enough (scaling sRGB channels uniformly
    /// toward black to preserve hue) so white ink reaches `minimumContrast`
    /// against it. Colors that already meet the contrast ratio are returned
    /// unchanged.
    static func deepenedForWhiteInk(_ color: NSColor, minimumContrast: CGFloat = 4.6) -> NSColor {
        guard contrastRatio(.white, color) < minimumContrast else { return color }
        let c = srgbComponents(color)
        var low: CGFloat = 0
        var high: CGFloat = 1
        for _ in 0..<24 {
            let mid = (low + high) / 2
            let candidate = NSColor(srgbRed: c.r * mid, green: c.g * mid, blue: c.b * mid, alpha: 1)
            if contrastRatio(.white, candidate) >= minimumContrast {
                low = mid
            } else {
                high = mid
            }
        }
        return NSColor(srgbRed: c.r * low, green: c.g * low, blue: c.b * low, alpha: 1)
    }

    /// Marks (silent dots, shimmer, cancel, finish, text) and voiced dots that
    /// stay readable on a solid pill `surface`. The default dark surface keeps
    /// white marks and blue speech; a light accent such as amber gets near-black
    /// ink, and its voiced dots differ from silent ones by height and opacity.
    /// If neither white nor near-black reaches 4.5:1 (e.g. Red, Purple), pure
    /// black or white is chosen — whichever has stronger contrast.
    static func palette(surface: NSColor) -> (foreground: NSColor, voice: NSColor) {
        let dark = NSColor.muesliHex(darkForegroundRGB)
        let whiteContrast = contrastRatio(.white, surface)
        if whiteContrast >= 4.5 {
            let voice = voiceColor
            return (.white, contrastRatio(voice, surface) >= 3 ? voice : .white)
        }
        if contrastRatio(dark, surface) >= 4.5 {
            return (dark, dark)
        }
        let blackContrast = contrastRatio(.black, surface)
        let foreground: NSColor = whiteContrast >= blackContrast ? .white : .black
        let voice = foreground == .white && contrastRatio(voiceColor, surface) >= 3 ? voiceColor : foreground
        return (foreground, voice)
    }

    /// The quiet cancel mark keeps today's 0.45 wherever that reads at 3:1, and
    /// strengthens just enough to reach it where it would not.
    static func cancelMarkOpacity(foreground: NSColor, surface: NSColor) -> CGFloat {
        readableOpacity(0.45, foreground: foreground, surface: surface, minimumContrast: 3)
    }

    /// Silent dots keep 0.35 wherever that reads at 3:1 (the default pill), and
    /// strengthen just enough to reach 3:1 on colored presets.
    static let defaultSilentDotOpacity: CGFloat = 0.35

    static func silentDotOpacity(foreground: NSColor, surface: NSColor) -> CGFloat {
        readableOpacity(defaultSilentDotOpacity, foreground: foreground, surface: surface, minimumContrast: 3)
    }

    /// `opacity`, raised in 0.05 steps only where `foreground` would fall under
    /// `minimumContrast` on `surface`, and never past 1. Text wants 4.5:1, marks 3:1.
    static func readableOpacity(_ opacity: CGFloat, foreground: NSColor, surface: NSColor,
                                minimumContrast: CGFloat) -> CGFloat {
        var opacity = opacity
        while opacity < 1,
              contrastRatio(composite(foreground, opacity: opacity, over: surface), surface) < minimumContrast {
            opacity = min(1, opacity + 0.05)
        }
        return opacity
    }

    /// `color` at `opacity` composited over an opaque `surface`, in sRGB.
    static func composite(_ color: NSColor, opacity: CGFloat, over surface: NSColor) -> NSColor {
        let top = srgbComponents(color), bottom = srgbComponents(surface)
        let a = max(0, min(1, opacity))
        return NSColor(srgbRed: top.r * a + bottom.r * (1 - a), green: top.g * a + bottom.g * (1 - a),
                       blue: top.b * a + bottom.b * (1 - a), alpha: 1)
    }

    /// WCAG 2 contrast ratio between two opaque colours, from 1 to 21.
    static func contrastRatio(_ a: NSColor, _ b: NSColor) -> CGFloat {
        let la = relativeLuminance(a), lb = relativeLuminance(b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    /// WCAG 2 relative luminance of an sRGB colour.
    static func relativeLuminance(_ color: NSColor) -> CGFloat {
        func linear(_ c: CGFloat) -> CGFloat { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        let c = srgbComponents(color)
        return 0.2126 * linear(c.r) + 0.7152 * linear(c.g) + 0.0722 * linear(c.b)
    }

    private static func srgbComponents(_ color: NSColor) -> (r: CGFloat, g: CGFloat, b: CGFloat) {
        guard let c = color.usingColorSpace(.sRGB) else { return (0, 0, 0) }
        return (c.redComponent, c.greenComponent, c.blueComponent)
    }
    private static let dotWidth: CGFloat = 2.5
    private static let dotGap: CGFloat = 2.5
    private static let dotMaxHeight: CGFloat = 14
    /// Below this level a dot counts as silence and stays grey.
    private static let voiceThreshold: CGFloat = 0.06
    /// A waiting dot breathes within this opacity so it never reads as speech.
    private static let waitingOpacity: ClosedRange<CGFloat> = 0.2...0.5

    /// Height, opacity and whether the dot is tinted for a live level (0...1).
    static func voiceDot(amplitude: CGFloat,
                         silentOpacity: CGFloat = defaultSilentDotOpacity) -> (height: CGFloat, opacity: CGFloat, voiced: Bool) {
        let level = max(0, min(1, amplitude))
        guard level > voiceThreshold else { return (dotWidth, silentOpacity, false) }
        return (dotWidth + (dotMaxHeight - dotWidth) * level, 1, true)
    }

    /// Whole dots, with their gaps, that fit across `width`.
    static func dotsThatFit(width: CGFloat) -> Int {
        guard width.isFinite, width >= dotWidth else { return 0 }
        return Int((width + dotGap) / (dotWidth + dotGap))
    }

    /// Centred dot frame inside `bounds`.
    static func dotFrame(index: Int, count: Int, height: CGFloat, bounds: CGRect) -> CGRect {
        guard count > 0, index >= 0, index < count else { return .zero }
        let total = CGFloat(count) * dotWidth + CGFloat(count - 1) * dotGap
        return CGRect(x: bounds.midX - total / 2 + CGFloat(index) * (dotWidth + dotGap),
                      y: bounds.midY - height / 2, width: dotWidth, height: height)
    }

    /// Soft highlight gliding across the dots while speech is processed.
    /// Reduce Motion holds every dot at a fixed mid highlight.
    static func shimmerDot(index: Int, count: Int, elapsed: CGFloat,
                           reduceMotion: Bool) -> (height: CGFloat, opacity: CGFloat) {
        var h: CGFloat = 0.4
        if !reduceMotion, count > 1 {
            let progress = (1 - cos(elapsed * 2 * .pi / processingSweepPeriod)) / 2
            let distance = abs(CGFloat(index) - CGFloat(count - 1) * progress)
            h = max(0, 1 - distance / max(1.2, CGFloat(count) * 0.3))
        }
        return (2.5 + 2.5 * h, 0.3 + 0.7 * h)
    }

    /// What a voice dot draws this frame.
    enum VoiceDotMode: Equatable {
        /// The microphone is opening: a silent dot breathes its opacity.
        case waiting
        /// A live, already smoothed level (0...1), weighted symmetrically by position.
        case live(CGFloat)
        /// A single live history sample (0...1) drawn directly at this dot's slot.
        case liveSample(CGFloat)
        /// Speech is being turned into text: a white shimmer.
        case processing
    }

    /// Fixed-size ring buffer feeding scrolling voice dots from live audio history.
    /// Shifts the mean of each `framesPerShift` ticks so short syllables stay smooth
    /// without upward peak bias, while reacting immediately out of silence.
    struct VoiceDotHistory: Equatable {
        static let framesPerShift = 2

        private var samples: [CGFloat]
        private var writeIndex = 0
        private var pendingSum: CGFloat = 0
        private var pendingFrames = 0

        init(count: Int) {
            self.samples = Array(repeating: 0, count: max(1, count))
        }

        mutating func reset(count: Int? = nil) {
            samples = Array(repeating: 0, count: max(1, count ?? samples.count))
            writeIndex = 0
            pendingSum = 0
            pendingFrames = 0
        }

        mutating func record(_ amplitude: CGFloat) {
            let clamped = max(0, min(1, amplitude))
            pendingSum += clamped
            pendingFrames += 1
            if pendingFrames == 1, clamped > IndicatorWaveformDynamics.voiceThreshold, samples.allSatisfy({ $0 == 0 }) {
                shift(in: clamped)
                pendingSum = 0
                pendingFrames = 0
                return
            }
            if pendingFrames >= Self.framesPerShift {
                shift(in: pendingSum / CGFloat(pendingFrames))
                pendingSum = 0
                pendingFrames = 0
            }
        }

        func level(at index: Int, visibleCount: Int) -> CGFloat {
            guard visibleCount > 0, index >= 0, index < visibleCount, !samples.isEmpty else { return 0 }
            let clampedVisible = min(visibleCount, samples.count)
            let offset = samples.count - clampedVisible
            let slot = (writeIndex + offset + min(index, clampedVisible - 1)) % samples.count
            return samples[slot]
        }

        private mutating func shift(in value: CGFloat) {
            guard !samples.isEmpty else { return }
            samples[writeIndex] = value
            writeIndex = (writeIndex + 1) % samples.count
        }
    }

    /// One frame of a voice dot on either surface, eased from `current` toward
    /// its mode's target so no handoff (waiting to speech to processing) jumps.
    /// Reduce Motion draws the target itself instead of easing toward it.
    static func voiceDotStep(mode: VoiceDotMode, index: Int, count: Int, elapsed: CGFloat, reduceMotion: Bool,
                             current: (height: CGFloat, opacity: CGFloat),
                             rate: CGFloat = approachRate,
                             silentOpacity: CGFloat = defaultSilentDotOpacity) -> (height: CGFloat, opacity: CGFloat, voiced: Bool) {
        func ease(_ current: CGFloat, _ target: CGFloat) -> CGFloat {
            reduceMotion ? target : approach(current, target, rate: rate)
        }
        let silent = voiceDot(amplitude: 0, silentOpacity: silentOpacity)
        switch mode {
        case .waiting:
            // A waiting dot must not look like speech: it keeps the silent
            // height and only breathes its opacity, held still under Reduce Motion.
            let breath = syntheticBar(.waiting, index: index, count: count, elapsed: elapsed, reduceMotion: reduceMotion)
            let lower = silentOpacity > defaultSilentDotOpacity
                ? max(waitingOpacity.lowerBound, silentOpacity - 0.15) : waitingOpacity.lowerBound
            let upper = max(waitingOpacity.upperBound, silentOpacity)
            let target = reduceMotion ? silent.opacity
                : min(upper, max(lower, breath.opacity))
            return (silent.height, ease(current.opacity, target), false)
        case .live(let level):
            let live = voiceDot(amplitude: level * standingWeight(index: index, count: count),
                                silentOpacity: silentOpacity)
            return (ease(current.height, live.height), ease(current.opacity, live.opacity), live.voiced)
        case .liveSample(let sample):
            let live = voiceDot(amplitude: sample, silentOpacity: silentOpacity)
            return (ease(current.height, live.height), ease(current.opacity, live.opacity), live.voiced)
        case .processing:
            let target = shimmerDot(index: index, count: count, elapsed: elapsed, reduceMotion: reduceMotion)
            let targetOpacity = silentOpacity > defaultSilentDotOpacity
                ? max(target.opacity, silentOpacity) : target.opacity
            return (ease(current.height, target.height), ease(current.opacity, targetOpacity), false)
        }
    }

    /// Horizontal shake for a refused action: a damped wobble over 0.36 s.
    static func shakeOffset(elapsed s: CGFloat, reduceMotion: Bool) -> CGFloat {
        let duration: CGFloat = 0.36
        guard !reduceMotion, s >= 0, s < duration else { return 0 }
        return sin(s / duration * 3 * .pi) * 3 * (1 - s / duration)
    }

    /// Share of the remaining distance eased per 30 Hz frame.
    static let approachRate: CGFloat = 0.35

    /// Slightly faster ease for scrolling dots so 2-tick syllable peaks read cleanly.
    static let scrollingApproachRate: CGFloat = 0.45

    /// Ease toward a target each frame so mode changes never jump.
    static func approach(_ current: CGFloat, _ target: CGFloat, rate: CGFloat = approachRate) -> CGFloat {
        current + (target - current) * rate
    }
}
