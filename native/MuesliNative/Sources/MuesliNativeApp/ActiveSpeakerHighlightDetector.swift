import CoreGraphics
import Foundation

/// A single OCR text observation annotated with visual active-speaker border/badge detection.
struct DetectedNameplate: Equatable, Sendable {
    let text: String
    let normalizedBox: CGRect
    let confidence: Float
    let hasActiveSpeakerHighlight: Bool
    let highlightScore: Double

    init(
        text: String,
        normalizedBox: CGRect,
        confidence: Float,
        hasActiveSpeakerHighlight: Bool,
        highlightScore: Double
    ) {
        self.text = text
        self.normalizedBox = normalizedBox
        self.confidence = confidence
        self.hasActiveSpeakerHighlight = hasActiveSpeakerHighlight
        self.highlightScore = highlightScore
    }
}

/// Zero-ML, memory-safe CoreGraphics helpers for frame deduplication and
/// visual active-speaker highlight detection around call participant nameplates.
enum ActiveSpeakerHighlightDetector {
    /// Frames with normalized 64x64 grayscale delta below this threshold are skipped.
    static let defaultFingerprintSkipThreshold: Double = 0.015

    private static let fingerprintSide = 64
    private static let maxHighlightAnalysisDimension = 960

    /// Downscales `image` to a 64x64 8-bit grayscale fingerprint inside an `autoreleasepool`
    /// (4 KB total, matching Time Turner's lightweight change-detection pattern).
    static func computeFingerprint64x64(for image: CGImage) -> [UInt8]? {
        guard image.width > 0, image.height > 0 else { return nil }
        return autoreleasepool {
            let side = fingerprintSide
            var pixels = [UInt8](repeating: 0, count: side * side)
            let drawn: Bool = pixels.withUnsafeMutableBytes { rawBuffer in
                guard let baseAddress = rawBuffer.baseAddress,
                      let context = CGContext(
                          data: baseAddress,
                          width: side,
                          height: side,
                          bitsPerComponent: 8,
                          bytesPerRow: side,
                          space: CGColorSpaceCreateDeviceGray(),
                          bitmapInfo: CGImageAlphaInfo.none.rawValue
                      ) else {
                    return false
                }
                context.interpolationQuality = .low
                context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
                return true
            }
            return drawn ? pixels : nil
        }
    }

    /// Mean absolute pixel difference normalized to `0.0...1.0`.
    /// Returns `1.0` when fingerprints are empty or mismatched in size.
    static func normalizedDifference(_ lhs: [UInt8], _ rhs: [UInt8]) -> Double {
        guard !lhs.isEmpty, lhs.count == rhs.count else { return 1.0 }
        var totalDiff: Int = 0
        for index in 0..<lhs.count {
            let delta = Int(lhs[index]) - Int(rhs[index])
            totalDiff += delta >= 0 ? delta : -delta
        }
        let normalized = Double(totalDiff) / (Double(lhs.count) * 255.0)
        return min(1.0, max(0.0, normalized))
    }

    /// Inspects a lightweight perimeter/badge ring around each Vision OCR text box
    /// (normalized bottom-left coordinates) for platform-characteristic active-speaker
    /// highlight borders or speaking badges.
    ///
    /// Reads image pixel bytes once inside an `autoreleasepool` and releases the
    /// temporary RGBA buffer before returning.
    static func detectHighlightedNameplates(
        in image: CGImage,
        ocrLines: [(text: String, normalizedBox: CGRect, confidence: Float)],
        platform: MeetingCandidate.Platform?
    ) -> [DetectedNameplate] {
        guard !ocrLines.isEmpty, image.width > 0, image.height > 0 else { return [] }

        return autoreleasepool {
            let scale = min(
                1.0,
                Double(maxHighlightAnalysisDimension) / Double(max(image.width, image.height))
            )
            let width = max(1, Int((Double(image.width) * scale).rounded()))
            let height = max(1, Int((Double(image.height) * scale).rounded()))
            let bytesPerRow = width * 4
            var rgba = [UInt8](repeating: 0, count: bytesPerRow * height)

            let bitmapInfo = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            let rendered: Bool = rgba.withUnsafeMutableBytes { rawBuffer in
                guard let baseAddress = rawBuffer.baseAddress,
                      let context = CGContext(
                          data: baseAddress,
                          width: width,
                          height: height,
                          bitsPerComponent: 8,
                          bytesPerRow: bytesPerRow,
                          space: CGColorSpaceCreateDeviceRGB(),
                          bitmapInfo: bitmapInfo
                      ) else {
                    return false
                }
                context.interpolationQuality = .low
                context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
                return true
            }

            guard rendered else {
                return ocrLines.map { line in
                    DetectedNameplate(
                        text: line.text,
                        normalizedBox: line.normalizedBox,
                        confidence: line.confidence,
                        hasActiveSpeakerHighlight: false,
                        highlightScore: 0
                    )
                }
            }

            let matcher = HighlightMatcher(platform: platform)
            return ocrLines.map { line in
                let analysis = analyzeNameplate(
                    box: line.normalizedBox,
                    pixels: rgba,
                    width: width,
                    height: height,
                    matcher: matcher
                )
                return DetectedNameplate(
                    text: line.text,
                    normalizedBox: line.normalizedBox,
                    confidence: line.confidence,
                    hasActiveSpeakerHighlight: analysis.isHighlighted,
                    highlightScore: analysis.score
                )
            }
        }
    }

    // MARK: - Perimeter Ring Analysis

    private struct HighlightAnalysis {
        let isHighlighted: Bool
        let score: Double
    }

    private struct HighlightMatcher {
        let platform: MeetingCandidate.Platform?
        let isStrictFallback: Bool

        init(platform: MeetingCandidate.Platform?) {
            self.platform = platform
            switch platform {
            case .zoom, .googleMeet, .teams:
                self.isStrictFallback = false
            default:
                self.isStrictFallback = true
            }
        }

        func matches(r: UInt8, g: UInt8, b: UInt8) -> Bool {
            let rf = Double(r) / 255.0
            let gf = Double(g) / 255.0
            let bf = Double(b) / 255.0

            let maxC = max(rf, max(gf, bf))
            let minC = min(rf, min(gf, bf))
            let delta = maxC - minC
            guard maxC > 0, delta > 0 else { return false }

            let saturation = delta / maxC
            let value = maxC

            var hue: Double
            if maxC == rf {
                hue = 60.0 * (((gf - bf) / delta).truncatingRemainder(dividingBy: 6.0))
            } else if maxC == gf {
                hue = 60.0 * (((bf - rf) / delta) + 2.0)
            } else {
                hue = 60.0 * (((rf - gf) / delta) + 4.0)
            }
            if hue < 0 { hue += 360.0 }

            switch platform {
            case .zoom:
                return hue >= 65.0 && hue <= 155.0 && saturation >= 0.45 && value >= 0.35
            case .googleMeet:
                return hue >= 195.0 && hue <= 238.0 && saturation >= 0.45 && value >= 0.45
            case .teams:
                return hue >= 235.0 && hue <= 295.0 && saturation >= 0.35 && value >= 0.35
            default:
                // Fallback for unknown/other platforms: accept any of the three speaking-ring
                // hue bands with stricter saturation floor to suppress UI/clothing noise.
                let isZoomGreen = hue >= 65.0 && hue <= 155.0 && saturation >= 0.55 && value >= 0.40
                let isMeetBlue = hue >= 195.0 && hue <= 238.0 && saturation >= 0.55 && value >= 0.48
                let isTeamsPurple = hue >= 235.0 && hue <= 295.0 && saturation >= 0.45 && value >= 0.40
                return isZoomGreen || isMeetBlue || isTeamsPurple
            }
        }
    }

    private static func analyzeNameplate(
        box: CGRect,
        pixels: [UInt8],
        width: Int,
        height: Int,
        matcher: HighlightMatcher
    ) -> HighlightAnalysis {
        guard width > 0, height > 0,
              box.width.isFinite, box.height.isFinite,
              box.minX.isFinite, box.minY.isFinite else {
            return HighlightAnalysis(isHighlighted: false, score: 0)
        }

        // Clamp normalized Vision bottom-left box to [0, 1] before converting to top-left pixel rows.
        let normMinX = min(1.0, max(0.0, Double(box.minX)))
        let normMaxX = min(1.0, max(normMinX, Double(box.maxX)))
        let normMinY = min(1.0, max(0.0, Double(box.minY)))
        let normMaxY = min(1.0, max(normMinY, Double(box.maxY)))

        let boxLeft = min(width - 1, max(0, Int(floor(normMinX * Double(width)))))
        let boxRight = min(width, max(boxLeft + 1, Int(ceil(normMaxX * Double(width)))))
        // Vision Y=1 is top (row 0 in CGContext buffer); Vision Y=0 is bottom (row height-1).
        let boxTop = min(height - 1, max(0, Int(floor((1.0 - normMaxY) * Double(height)))))
        let boxBottom = min(height, max(boxTop + 1, Int(ceil((1.0 - normMinY) * Double(height)))))

        let boxWidth = max(1, boxRight - boxLeft)
        let boxHeight = max(1, boxBottom - boxTop)

        // Perimeter ring thickness scales modestly with the nameplate and image dimensions,
        // staying tight enough to avoid bleeding into adjacent video tiles.
        let padX = max(4, min(28, max(boxWidth / 3, Int(Double(width) * 0.025))))
        let padY = max(4, min(24, max(boxHeight, Int(Double(height) * 0.03))))

        let outerLeft = max(0, boxLeft - padX)
        let outerRight = min(width, boxRight + padX)
        let outerTop = max(0, boxTop - padY)
        let outerBottom = min(height, boxBottom + padY)

        // 1. Check horizontal strips (top and bottom borders around the nameplate) for a
        //    continuous highlight scanline (catches thin 2-4px borders cleanly).
        var peakEdgeCoverage = 0.0
        var totalRingHits = 0
        var totalRingSamples = 0

        func scanHorizontalStrip(yStart: Int, yEnd: Int, xStart: Int, xEnd: Int) {
            guard yEnd > yStart, xEnd > xStart else { return }
            let spanWidth = xEnd - xStart
            let xStep = max(1, spanWidth / 96)
            for y in yStart..<yEnd {
                var rowHits = 0
                var rowSamples = 0
                let rowOffset = y * width * 4
                var x = xStart
                while x < xEnd {
                    let offset = rowOffset + x * 4
                    if matcher.matches(r: pixels[offset], g: pixels[offset + 1], b: pixels[offset + 2]) {
                        rowHits += 1
                    }
                    rowSamples += 1
                    x += xStep
                }
                totalRingHits += rowHits
                totalRingSamples += rowSamples
                if rowSamples >= 6 {
                    let coverage = Double(rowHits) / Double(rowSamples)
                    if coverage > peakEdgeCoverage { peakEdgeCoverage = coverage }
                }
            }
        }

        func scanVerticalStrip(xStart: Int, xEnd: Int, yStart: Int, yEnd: Int) {
            guard xEnd > xStart, yEnd > yStart else { return }
            let spanHeight = yEnd - yStart
            let yStep = max(1, spanHeight / 64)
            for x in xStart..<xEnd {
                var colHits = 0
                var colSamples = 0
                var y = yStart
                while y < yEnd {
                    let offset = (y * width + x) * 4
                    if matcher.matches(r: pixels[offset], g: pixels[offset + 1], b: pixels[offset + 2]) {
                        colHits += 1
                    }
                    colSamples += 1
                    y += yStep
                }
                totalRingHits += colHits
                totalRingSamples += colSamples
                if colSamples >= 4 {
                    let coverage = Double(colHits) / Double(colSamples)
                    if coverage > peakEdgeCoverage { peakEdgeCoverage = coverage }
                }
            }
        }

        // Top strip: [outerLeft, outerRight) x [outerTop, boxTop)
        scanHorizontalStrip(yStart: outerTop, yEnd: boxTop, xStart: outerLeft, xEnd: outerRight)
        // Bottom strip: [outerLeft, outerRight) x [boxBottom, outerBottom)
        scanHorizontalStrip(yStart: boxBottom, yEnd: outerBottom, xStart: outerLeft, xEnd: outerRight)
        // Left strip: [outerLeft, boxLeft) x [boxTop, boxBottom)
        scanVerticalStrip(xStart: outerLeft, xEnd: boxLeft, yStart: boxTop, yEnd: boxBottom)
        // Right strip: [boxRight, outerRight) x [boxTop, boxBottom)
        scanVerticalStrip(xStart: boxRight, xEnd: outerRight, yStart: boxTop, yEnd: boxBottom)

        guard totalRingSamples > 0 else {
            return HighlightAnalysis(isHighlighted: false, score: 0)
        }

        let ringDensity = Double(totalRingHits) / Double(totalRingSamples)
        // Combine border scanline coverage (strong for thin borders) and badge density
        // (strong for compact glowing speaking pills/icons next to a name).
        let densityScore = min(1.0, ringDensity / 0.25)
        let combinedScore = min(1.0, max(peakEdgeCoverage, densityScore))

        let edgeThreshold = matcher.isStrictFallback ? 0.55 : 0.35
        let densityThreshold = matcher.isStrictFallback ? 0.16 : 0.08
        let minHighlightPixels = matcher.isStrictFallback ? 16 : 8

        let isHighlighted = totalRingHits >= minHighlightPixels
            && (peakEdgeCoverage >= edgeThreshold || ringDensity >= densityThreshold)

        return HighlightAnalysis(isHighlighted: isHighlighted, score: combinedScore)
    }
}
