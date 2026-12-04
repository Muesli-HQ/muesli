import SwiftUI
import XCTest
@testable import AIElementsSwift

final class ShimmerTests: XCTestCase {
    @MainActor
    func testHighlightMovesAcrossRenderedGlyphsInBothAppearances() throws {
        for scheme in [ColorScheme.light, .dark] {
            let base = Color(white: scheme == .dark ? 0.65 : 0.4)
            func pixels(at seconds: Double) throws -> Data {
                let date = Date(timeIntervalSinceReferenceDate: seconds)
                let label = Text(verbatim: "Working through your question…")
                    .foregroundStyle(AIShimmer.sweep(at: date, base: base))
                    .environment(\.colorScheme, scheme)
                let image = try XCTUnwrap(ImageRenderer(content: label).cgImage)
                return try XCTUnwrap(image.dataProvider?.data) as Data
            }

            let start = try pixels(at: 0)
            let left = try pixels(at: 0.6)
            let right = try pixels(at: 1.2)
            XCTAssertNotEqual(left, start)
            XCTAssertNotEqual(right, start)
            XCTAssertNotEqual(left, right)
            XCTAssertEqual(try pixels(at: 1.8), start)
        }
    }
}
