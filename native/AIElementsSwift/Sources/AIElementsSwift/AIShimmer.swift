import SwiftUI

/// A highlight that travels through the status text while a request is active.
public struct AIShimmer: View {
    private let text: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.aiElementsTheme) private var theme

    public init(_ text: String) {
        self.text = text
    }

    public var body: some View {
        if reduceMotion {
            Text(verbatim: text)
        } else {
            TimelineView(.animation(minimumInterval: 1.0 / 30)) { frame in
                Text(verbatim: text)
                    .foregroundStyle(Self.sweep(at: frame.date, base: theme.muted))
            }
        }
    }

    static func sweep(at date: Date, base: Color) -> LinearGradient {
        let duration = 1.8
        let progress = date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: duration) / duration
        // Start and finish outside the glyphs so the next sweep begins seamlessly.
        let leading = progress * 1.6 - 0.6
        return LinearGradient(
            colors: [base, .primary, base],
            startPoint: UnitPoint(x: leading, y: 0.5),
            endPoint: UnitPoint(x: leading + 0.6, y: 0.5)
        )
    }
}
