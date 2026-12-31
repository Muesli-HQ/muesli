import CoreGraphics
import Foundation
import Testing
@testable import MuesliNativeApp

private struct RGBColor {
    let r: UInt8
    let g: UInt8
    let b: UInt8

    static let darkBackground = RGBColor(r: 28, g: 30, b: 34)
    static let neutralGray = RGBColor(r: 120, g: 124, b: 130)
    static let zoomGreen = RGBColor(r: 46, g: 204, b: 113)
    static let meetBlue = RGBColor(r: 26, g: 115, b: 232)
    static let teamsPurple = RGBColor(r: 123, g: 131, b: 235)
    static let redAccent = RGBColor(r: 230, g: 55, b: 55)
}

/// Renders a synthetic RGB `CGImage` where `draw` receives top-left pixel coordinates.
private func makeSyntheticImage(
    width: Int = 640,
    height: Int = 360,
    background: RGBColor = .darkBackground,
    draw: ((_ setPixel: (_ x: Int, _ y: Int, _ color: RGBColor) -> Void) -> Void)? = nil
) -> CGImage {
    let bytesPerRow = width * 4
    var pixels = [UInt8](repeating: 255, count: bytesPerRow * height)
    for y in 0..<height {
        for x in 0..<width {
            let offset = y * bytesPerRow + x * 4
            pixels[offset] = background.r
            pixels[offset + 1] = background.g
            pixels[offset + 2] = background.b
            pixels[offset + 3] = 255
        }
    }

    draw? { x, y, color in
        guard x >= 0, x < width, y >= 0, y < height else { return }
        let offset = y * bytesPerRow + x * 4
        pixels[offset] = color.r
        pixels[offset + 1] = color.g
        pixels[offset + 2] = color.b
        pixels[offset + 3] = 255
    }

    let bitmapInfo = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    let image: CGImage? = pixels.withUnsafeMutableBytes { rawBuffer in
        guard let base = rawBuffer.baseAddress,
              let ctx = CGContext(
                  data: base,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: bytesPerRow,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: bitmapInfo
              ) else { return nil }
        return ctx.makeImage()
    }
    return image!
}

/// Draws a rectangular border around a Vision normalized (bottom-left origin) box.
private func drawBorder(
    around normalizedBox: CGRect,
    imageWidth: Int,
    imageHeight: Int,
    insetOffset: Int = 6,
    thickness: Int = 3,
    color: RGBColor,
    setPixel: (_ x: Int, _ y: Int, _ color: RGBColor) -> Void
) {
    let left = Int(floor(normalizedBox.minX * Double(imageWidth))) - insetOffset
    let right = Int(ceil(normalizedBox.maxX * Double(imageWidth))) + insetOffset
    let top = Int(floor((1.0 - normalizedBox.maxY) * Double(imageHeight))) - insetOffset
    let bottom = Int(ceil((1.0 - normalizedBox.minY) * Double(imageHeight))) + insetOffset

    for t in 0..<thickness {
        for x in left...right {
            setPixel(x, top + t, color)
            setPixel(x, bottom - t, color)
        }
        for y in top...bottom {
            setPixel(left + t, y, color)
            setPixel(right - t, y, color)
        }
    }
}

@Suite("Active speaker highlight detector")
struct ActiveSpeakerHighlightDetectorTests {
    @Test("detects Zoom vivid green active-speaker border and leaves neutral nameplate unhighlighted")
    func zoomGreenBorder() {
        let aliceBox = CGRect(x: 0.08, y: 0.12, width: 0.22, height: 0.06)
        let bobBox = CGRect(x: 0.58, y: 0.12, width: 0.22, height: 0.06)

        let image = makeSyntheticImage { setPixel in
            drawBorder(around: aliceBox, imageWidth: 640, imageHeight: 360, color: .zoomGreen, setPixel: setPixel)
        }

        let results = ActiveSpeakerHighlightDetector.detectHighlightedNameplates(
            in: image,
            ocrLines: [
                (text: "Alice Chen", normalizedBox: aliceBox, confidence: 0.96),
                (text: "Bob Rivera", normalizedBox: bobBox, confidence: 0.95),
            ],
            platform: .zoom
        )

        #expect(results.count == 2)
        #expect(results[0].text == "Alice Chen")
        #expect(results[0].hasActiveSpeakerHighlight == true)
        #expect(results[0].highlightScore >= 0.5)
        #expect(results[1].text == "Bob Rivera")
        #expect(results[1].hasActiveSpeakerHighlight == false)
        #expect(results[1].highlightScore == 0)
    }

    @Test("detects Google Meet blue speaking ring and rejects green ring on Meet")
    func googleMeetBlueRing() {
        let speakerBox = CGRect(x: 0.10, y: 0.15, width: 0.20, height: 0.05)
        let greenBox = CGRect(x: 0.55, y: 0.15, width: 0.20, height: 0.05)

        let image = makeSyntheticImage { setPixel in
            drawBorder(around: speakerBox, imageWidth: 640, imageHeight: 360, color: .meetBlue, setPixel: setPixel)
            drawBorder(around: greenBox, imageWidth: 640, imageHeight: 360, color: .zoomGreen, setPixel: setPixel)
        }

        let results = ActiveSpeakerHighlightDetector.detectHighlightedNameplates(
            in: image,
            ocrLines: [
                (text: "Priya Patel", normalizedBox: speakerBox, confidence: 0.94),
                (text: "Green Banner", normalizedBox: greenBox, confidence: 0.90),
            ],
            platform: .googleMeet
        )

        #expect(results[0].hasActiveSpeakerHighlight == true)
        #expect(results[0].highlightScore >= 0.5)
        #expect(results[1].hasActiveSpeakerHighlight == false)
    }

    @Test("detects Microsoft Teams purple border and ignores unrelated red accent")
    func teamsPurpleBorder() {
        let speakerBox = CGRect(x: 0.12, y: 0.20, width: 0.24, height: 0.06)
        let alertBox = CGRect(x: 0.60, y: 0.20, width: 0.20, height: 0.06)

        let image = makeSyntheticImage { setPixel in
            drawBorder(around: speakerBox, imageWidth: 640, imageHeight: 360, color: .teamsPurple, setPixel: setPixel)
            drawBorder(around: alertBox, imageWidth: 640, imageHeight: 360, color: .redAccent, setPixel: setPixel)
        }

        let results = ActiveSpeakerHighlightDetector.detectHighlightedNameplates(
            in: image,
            ocrLines: [
                (text: "Jordan Lee", normalizedBox: speakerBox, confidence: 0.92),
                (text: "Recording", normalizedBox: alertBox, confidence: 0.98),
            ],
            platform: .teams
        )

        #expect(results[0].hasActiveSpeakerHighlight == true)
        #expect(results[0].highlightScore >= 0.5)
        #expect(results[1].hasActiveSpeakerHighlight == false)
    }

    @Test("neutral and no-border tiles abstain across all platforms")
    func neutralNoBorderAbstains() {
        let box = CGRect(x: 0.25, y: 0.25, width: 0.25, height: 0.06)
        let image = makeSyntheticImage(background: .darkBackground) { setPixel in
            drawBorder(around: box, imageWidth: 640, imageHeight: 360, color: .neutralGray, setPixel: setPixel)
        }

        for platform: MeetingCandidate.Platform? in [.zoom, .googleMeet, .teams, .webex, nil] {
            let results = ActiveSpeakerHighlightDetector.detectHighlightedNameplates(
                in: image,
                ocrLines: [(text: "Neutral Person", normalizedBox: box, confidence: 0.95)],
                platform: platform
            )
            #expect(results.count == 1)
            #expect(results[0].hasActiveSpeakerHighlight == false)
            #expect(results[0].highlightScore == 0)
        }
    }

    @Test("unknown platform fallback detects strong highlight rings and rejects tiny color noise")
    func fallbackPlatformUsesStricterCoverage() {
        let strongBox = CGRect(x: 0.10, y: 0.20, width: 0.20, height: 0.06)
        let noisyBox = CGRect(x: 0.55, y: 0.20, width: 0.20, height: 0.06)

        let image = makeSyntheticImage { setPixel in
            drawBorder(around: strongBox, imageWidth: 640, imageHeight: 360, color: .zoomGreen, setPixel: setPixel)
            // Place only 4 isolated green pixels near noisyBox — must not trigger.
            let nx = Int(noisyBox.minX * 640) - 3
            let ny = Int((1.0 - noisyBox.maxY) * 360) - 3
            for offset in 0..<4 {
                setPixel(nx + offset, ny, .zoomGreen)
            }
        }

        let results = ActiveSpeakerHighlightDetector.detectHighlightedNameplates(
            in: image,
            ocrLines: [
                (text: "Active Speaker", normalizedBox: strongBox, confidence: 0.91),
                (text: "Noisy Tile", normalizedBox: noisyBox, confidence: 0.91),
            ],
            platform: nil
        )

        #expect(results[0].hasActiveSpeakerHighlight == true)
        #expect(results[1].hasActiveSpeakerHighlight == false)
    }

    @Test("edge, corner, and out-of-bounds normalized boxes clamp safely without crashing")
    func edgeBoxesBoundsSafety() {
        let image = makeSyntheticImage(width: 200, height: 120)
        let extremeBoxes: [CGRect] = [
            CGRect(x: 0.0, y: 0.0, width: 0.15, height: 0.05),
            CGRect(x: 0.85, y: 0.95, width: 0.15, height: 0.05),
            CGRect(x: -0.2, y: -0.1, width: 0.3, height: 0.2),
            CGRect(x: 0.9, y: 0.9, width: 0.5, height: 0.5),
            CGRect(x: 0.0, y: 0.0, width: 1.0, height: 1.0),
            CGRect(x: 0.5, y: 0.5, width: 0.0, height: 0.0),
        ]

        let results = ActiveSpeakerHighlightDetector.detectHighlightedNameplates(
            in: image,
            ocrLines: extremeBoxes.enumerated().map { (text: "Edge \($0.offset)", normalizedBox: $0.element, confidence: 0.9) },
            platform: .zoom
        )

        #expect(results.count == extremeBoxes.count)
        for result in results {
            #expect(result.hasActiveSpeakerHighlight == false)
            #expect(result.highlightScore >= 0 && result.highlightScore <= 1)
        }
    }

    @Test("64x64 fingerprint deduplicates identical/near-identical frames and detects visual changes")
    func fingerprint64x64Deduplication() {
        let base = makeSyntheticImage(width: 400, height: 300, background: .darkBackground)
        let identical = makeSyntheticImage(width: 400, height: 300, background: .darkBackground)
        let tinyDot = makeSyntheticImage(width: 400, height: 300, background: .darkBackground) { setPixel in
            for y in 10..<14 {
                for x in 10..<14 {
                    setPixel(x, y, .zoomGreen)
                }
            }
        }
        let changed = makeSyntheticImage(width: 400, height: 300, background: .darkBackground) { setPixel in
            for y in 40..<260 {
                for x in 40..<360 {
                    setPixel(x, y, .meetBlue)
                }
            }
        }

        let fpBase = ActiveSpeakerHighlightDetector.computeFingerprint64x64(for: base)
        let fpIdentical = ActiveSpeakerHighlightDetector.computeFingerprint64x64(for: identical)
        let fpTinyDot = ActiveSpeakerHighlightDetector.computeFingerprint64x64(for: tinyDot)
        let fpChanged = ActiveSpeakerHighlightDetector.computeFingerprint64x64(for: changed)

        #expect(fpBase?.count == 64 * 64)
        #expect(fpIdentical?.count == 64 * 64)
        #expect(fpTinyDot?.count == 64 * 64)
        #expect(fpChanged?.count == 64 * 64)

        let sameDiff = ActiveSpeakerHighlightDetector.normalizedDifference(fpBase!, fpIdentical!)
        let tinyDiff = ActiveSpeakerHighlightDetector.normalizedDifference(fpBase!, fpTinyDot!)
        let largeDiff = ActiveSpeakerHighlightDetector.normalizedDifference(fpBase!, fpChanged!)

        #expect(sameDiff == 0.0)
        #expect(tinyDiff < ActiveSpeakerHighlightDetector.defaultFingerprintSkipThreshold)
        #expect(largeDiff > 0.15)
        #expect(ActiveSpeakerHighlightDetector.normalizedDifference([], fpBase!) == 1.0)
        #expect(ActiveSpeakerHighlightDetector.normalizedDifference([1, 2], [1]) == 1.0)
    }
}
