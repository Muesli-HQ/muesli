import Foundation

/// Limits the hold-to-talk hint to once a minute, across the pill and the notch,
/// so repeated quick taps are never nagged. Uses a monotonic clock so wall-clock
/// jumps cannot shorten or lengthen the cooldown.
struct HoldHintThrottle {
    static let interval: Duration = .seconds(60)
    private var lastShown: ContinuousClock.Instant?

    /// Whether the hint may show now; a `true` answer counts as showing it.
    mutating func shouldShow(now: ContinuousClock.Instant = .now) -> Bool {
        if let lastShown, lastShown.duration(to: now) < Self.interval { return false }
        lastShown = now
        return true
    }
}
