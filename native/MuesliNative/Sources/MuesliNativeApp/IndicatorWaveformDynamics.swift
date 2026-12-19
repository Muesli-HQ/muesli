import Foundation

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

    /// Ease toward a target each frame so mode changes never jump.
    static func approach(_ current: CGFloat, _ target: CGFloat, rate: CGFloat = 0.35) -> CGFloat {
        current + (target - current) * rate
    }
}
