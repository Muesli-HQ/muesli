import Foundation

/// Limits the hold-to-talk hint to once a minute, across the pill and the notch,
/// so repeated quick taps are never nagged.
struct HoldHintThrottle {
    static let interval: TimeInterval = 60
    private var lastShown: Date?

    /// Whether the hint may show now; a `true` answer counts as showing it.
    mutating func shouldShow(now: Date) -> Bool {
        if let lastShown, now.timeIntervalSince(lastShown) < Self.interval { return false }
        lastShown = now
        return true
    }
}
