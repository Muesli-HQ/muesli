import Foundation
import Testing
import SwiftUI
import AppKit
import Vision
import MuesliCore
@testable import MuesliNativeApp

@Suite("Recording indicator style settings")
struct RecordingIndicatorStyleTests {
    @MainActor
    @Test("Compact computer-use expansion renders bounded responses", arguments: [0, 3])
    func compactToolResponses(count: Int) throws {
        let results = ["Opened app", "Read page text", "Inspect page elements — needs approval"]
            .prefix(count).compactMap { NotchToolResult(ComputerUseTraceEvent(kind: "tool_result", title: "Tool result", body: "Full tool response", compactSummary: $0, status: "executed")) }
        let geometry = NotchIndicatorGeometry(cutout: CGRect(x: 200, y: 900, width: 180, height: 32), wingWidth: 110)
        let frame = geometry.instructionFrame(in: CGRect(x: 0, y: 0, width: 1200, height: 900), resultCount: count)
        let hosting = NSHostingView(rootView: NotchLiveInstructionView(
            instruction: "Can you open Twitter on Google Chrome?", status: "Working…",
            appName: "Instruction", appIcon: nil, accent: .blue, toolResults: results,
            onCollapse: {}, onCancel: {}).frame(width: frame.width, height: frame.height))
        let window = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: frame.width, height: frame.height),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        defer { window.close() }
        hosting.layoutSubtreeIfNeeded()
        let bitmap = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
        #expect(bitmap.pixelsHigh >= Int(frame.height))
        // Read the rendered pixels so blank or clipped instruction/response/control text fails.
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["en-US"]
        request.usesLanguageCorrection = false
        let cgImage = try #require(bitmap.cgImage)
        try VNImageRequestHandler(cgImage: cgImage).perform([request])
        let recognized = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
        func words(_ text: String) -> String {
            text.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
        }
        let expected = ["Can you open Twitter on Google Chrome?", "Cancel"] + results.map(\.message)
        for text in expected {
            #expect(words(recognized).contains(words(text)), "Missing or clipped content: \(text); rendered: \(recognized)")
        }
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: FileManager.default.temporaryDirectory.appendingPathComponent("muesli-compact-tool-responses-\(count).png"))
    }

    @MainActor
    @Test("Live instruction panel renders long text and review controls", arguments: [false, true])
    func liveInstructionPanel(review: Bool) throws {
        let renderer = ImageRenderer(content: NotchLiveInstructionView(
            instruction: String(repeating: "Make this paragraph more concise. ", count: 12),
            status: review ? "This action requires confirmation." : "Rewriting selection",
            appName: "TextEdit", appIcon: nil, accent: .blue, requiresReview: review,
            onCollapse: {}, onCancel: {}).frame(width: 440, height: review ? 180 : 115))
        renderer.scale = 2
        let image = try #require(renderer.nsImage)
        let tiff = try #require(image.tiffRepresentation)
        let bitmap = try #require(NSBitmapImageRep(data: tiff))
        #expect(bitmap.pixelsWide == 880)
        #expect(bitmap.pixelsHigh == (review ? 360 : 230))
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: FileManager.default.temporaryDirectory.appendingPathComponent("muesli-live-instruction-\(review).png"))
    }

    @Test("Indicator palette respects custom accents and keeps neutral visible")
    func palette() {
        let color = RecordingIndicatorPalette.accent(hex: "#336699")
        #expect(abs(color.redComponent - 0.2) < 0.001)
        #expect(abs(color.greenComponent - 0.4) < 0.001)
        #expect(abs(color.blueComponent - 0.6) < 0.001)
        #expect(RecordingIndicatorPalette.accent(hex: "1e1e2e") == RecordingIndicatorPalette.accent(hex: "invalid"))
    }

    @MainActor
    @Test("Expanded instruction previews render in both modes", arguments: ["Quill", "Computer use"])
    func expandedPreview(mode: String) throws {
        let renderer = ImageRenderer(content: NotchInstructionPreview(accent: .purple, mode: mode, phase: "Needs approval")
            .environment(\.colorScheme, .dark))
        renderer.scale = 2
        let image = try #require(renderer.nsImage)
        let tiff = try #require(image.tiffRepresentation)
        let bitmap = try #require(NSBitmapImageRep(data: tiff))
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: FileManager.default.temporaryDirectory.appendingPathComponent("muesli-expanded-\(mode).png"))
        #expect(bitmap.pixelsWide == 1400)
    }

    @MainActor
    @Test("Style tiles render at Retina resolution with the Muesli mark")
    func renderTiles() throws {
        let content = RecordingIndicatorStylePicker(selection: .classic, onSelect: { _ in })
            .padding(20)
            .frame(width: 900)
            .background(Color(white: 0.09))
            .environment(\.colorScheme, .dark)
        let renderer = ImageRenderer(content: content)
        renderer.scale = 2
        let image = try #require(renderer.nsImage)
        #expect(image.size.width == 900)
        let tiff = try #require(image.tiffRepresentation)
        let bitmap = try #require(NSBitmapImageRep(data: tiff))
        #expect(bitmap.pixelsWide == 1800)
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: FileManager.default.temporaryDirectory.appendingPathComponent("muesli-indicator-settings-preview.png"))
    }

    @MainActor
    @Test("Appearance previews draw the new dictation pill and notch")
    func appearancePreviewsMatchIndicator() throws {
        let voice = IndicatorWaveformDynamics.voiceColorRGB
        // Rows: "At rest" sits above y = 100 pt, "Recording" below it.
        let atRest = CGRect(x: 0, y: 0, width: 240, height: 100)
        let recording = CGRect(x: 0, y: 100, width: 240, height: 100)

        // Classic and Minimal record with the solid hold pill: default surface,
        // grey silent dots and blue voiced dots, no translucent accent capsule.
        let classic = try PreviewShot(style: .classic, hex: "1e1e2e", name: "classic.png")
        let minimal = try PreviewShot(style: .minimal, hex: "1e1e2e", name: "minimal.png")
        for (shot, name) in [(classic, "Classic"), (minimal, "Minimal")] {
            #expect(shot.count(in: recording, near: voice) >= 40, "\(name): no voiced dots in the recording pill")
            #expect(shot.count(in: recording, near: 0x1e1e2e) >= 2000, "\(name): recording pill is not the solid surface")
        }
        #expect(classic.count(in: atRest, near: 0x1e1e2e) >= 2000, "Classic at rest is not the solid surface")
        let restingMark = try #require(classic.markArea(onSurface: 0x1e1e2e, in: atRest), "No Classic idle pill")
        #expect(classic.count(in: restingMark, nearer: 0xffffff, than: 0x1e1e2e) >= 40,
                "Classic at rest should keep a white mark")

        func hexInt(_ color: NSColor) -> Int {
            let srgb = color.usingColorSpace(.sRGB) ?? color
            let r = Int((srgb.redComponent * 255).rounded())
            let g = Int((srgb.greenComponent * 255).rounded())
            let b = Int((srgb.blueComponent * 255).rounded())
            return (r << 16) | (g << 8) | b
        }

        // Colored accents deepen their solid surface so dots and resting marks stay crisp white.
        let amberSurface = hexInt(FloatingIndicatorController.solidSurface(hex: "f59e0b"))
        let amber = try PreviewShot(style: .classic, hex: "f59e0b", name: "classic-amber.png")
        #expect(amber.count(in: recording, near: amberSurface) >= 2000, "Amber recording pill is not deepened solid amber")
        #expect(amber.count(in: recording, near: voice) == 0, "Amber pill should not draw low-contrast blue dots")
        #expect(amber.count(in: recording, near: 0xffffff) >= 40, "Amber pill should draw voiced dots in white")
        #expect(amber.count(in: atRest, near: amberSurface) >= 2000, "Amber at rest is not the deepened solid surface")
        let amberMark = try #require(amber.markArea(onSurface: amberSurface, in: atRest), "No amber idle pill")
        #expect(amber.count(in: amberMark, nearer: 0xffffff, than: amberSurface) >= 40,
                "Amber at rest should draw its mark in white")

        let redSurface = hexInt(FloatingIndicatorController.solidSurface(hex: "ef4444"))
        let red = try PreviewShot(style: .classic, hex: "ef4444", name: "classic-red.png")
        #expect(red.count(in: recording, near: redSurface) >= 2000, "Red recording pill is not deepened solid red")
        #expect(red.count(in: recording, near: voice) == 0, "Red pill should not draw low-contrast blue dots")
        #expect(red.count(in: recording, near: 0xffffff) >= 40, "Red pill should draw voiced dots in white")
        let redMark = try #require(red.markArea(onSurface: redSurface, in: atRest), "No red idle pill")
        #expect(red.count(in: redMark, nearer: 0xffffff, than: redSurface) >= 40,
                "Red at rest should draw its mark in white")

        // The notch: mark alone on the left (no "Listening"), voice dots on the right.
        let notch = try PreviewShot(style: .notch, hex: "1e1e2e", name: "notch.png")
        let rows = try #require(notch.blackRows(atX: 120, in: recording), "No recording notch found")
        // Stay above the rounded bottom corners so only wing content is measured.
        let body = CGRect(x: 7, y: rows.lowerBound, width: 226, height: max(0, rows.upperBound - rows.lowerBound - 10))
        let leftWing = CGRect(x: body.minX, y: body.minY, width: 76, height: body.height)
        let rightWing = CGRect(x: body.maxX - 76, y: body.minY, width: 76, height: body.height)
        let leftContent = try #require(notch.brightExtent(in: leftWing), "Notch left wing is empty")
        #expect(leftContent.upperBound - leftContent.lowerBound <= 20,
                "Notch left wing shows more than the mark: \(leftContent)")
        #expect(notch.count(in: rightWing, near: voice) >= 20, "No voiced dots in the notch's right wing")
    }

    @MainActor
    @Test("Indicator colours are derived once per saved colour; previews reuse them")
    func indicatorColorsAreCached() throws {
        typealias D = IndicatorWaveformDynamics
        for hex in ["1e1e2e", "f59e0b", "10b981", "336699"] {
            let colors = RecordingIndicatorColors.forHex(hex)
            let surface = FloatingIndicatorController.solidSurface(hex: hex)
            let marks = D.palette(surface: surface)
            #expect(colors.surface == surface, "\(hex)")
            #expect(colors.foreground == marks.foreground && colors.voice == marks.voice, "\(hex)")
            #expect(colors.cancelMarkOpacity == D.cancelMarkOpacity(foreground: marks.foreground, surface: surface))
            #expect(colors.notchAccent == RecordingIndicatorPalette.accent(hex: hex), "\(hex)")
        }
        // A colour no other test uses: every preview, rendered twice, shares one derivation.
        let hex = "a1b2c3"
        for _ in 0..<2 {
            for style in RecordingIndicatorStyle.allCases {
                let renderer = ImageRenderer(content: RecordingIndicatorPreview(style: style, recordingColorHex: hex)
                    .frame(width: 240, height: 200))
                _ = try #require(renderer.cgImage)
            }
        }
        #expect(RecordingIndicatorColors.derivations[hex] == 1)
    }

    @Test("Legacy style and position combinations preserve their selection")
    func legacyMapping() {
        var config = AppConfig()
        #expect(config.recordingIndicatorStyle == .classic)
        config.indicatorHoverStyle = .shortcutPill
        #expect(config.recordingIndicatorStyle == .minimal)
        config.indicatorAnchor = .notch
        #expect(config.recordingIndicatorStyle == .notch)
    }

    @Test("Switching through Notch preserves position and idle preferences across reload")
    func roundTrip() throws {
        var config = AppConfig()
        config.indicatorAnchor = .bottomLeading
        config.showFloatingIndicator = false
        config.showHotkeyOnFloatingIndicator = false
        config.selectRecordingIndicatorStyle(.notch)
        config.selectRecordingIndicatorStyle(.notch)
        var decoded = try JSONDecoder().decode(AppConfig.self, from: JSONEncoder().encode(config))
        decoded.selectRecordingIndicatorStyle(.minimal)
        #expect(decoded.indicatorAnchor == .bottomLeading)
        #expect(decoded.indicatorHoverStyle == .shortcutPill)
        #expect(!decoded.showFloatingIndicator)
        #expect(!decoded.showHotkeyOnFloatingIndicator)
    }

    @Test("Legacy notch without a saved position returns to top center")
    func legacyNotch() {
        var config = AppConfig()
        config.indicatorAnchor = .notch
        config.selectRecordingIndicatorStyle(.classic)
        #expect(config.indicatorAnchor == .topCenter)
        #expect(config.recordingIndicatorStyle == .classic)
    }
}

/// One Appearance preview card rendered at 2x and read back in sRGB. A copy is
/// saved for a person to look at: in the temporary folder, or in
/// `MUESLI_PREVIEW_SHOTS_DIR` when that is set. Saving never fails the test.
@MainActor
private struct PreviewShot {
    static let scale = 2
    let width: Int
    let height: Int
    private let bytes: [UInt8]

    init(style: RecordingIndicatorStyle, hex: String, name: String) throws {
        let content = RecordingIndicatorPreview(style: style, recordingColorHex: hex)
            .frame(width: 240, height: 200)
        let renderer = ImageRenderer(content: content)
        renderer.scale = CGFloat(Self.scale)
        let image = try #require(renderer.cgImage)
        let w = image.width, h = image.height
        // Draw into a known sRGB buffer so colour checks do not depend on the renderer's space.
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: w, height: h,
                                          bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        #expect(drawn)
        width = w
        height = h
        bytes = pixels

        Self.save(image, name: name)
    }

    private static func save(_ image: CGImage, name: String) {
        guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { return }
        let file: URL
        if let folder = ProcessInfo.processInfo.environment["MUESLI_PREVIEW_SHOTS_DIR"], !folder.isEmpty {
            let url = URL(fileURLWithPath: folder, isDirectory: true)
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            file = url.appendingPathComponent(name)
        } else {
            file = FileManager.default.temporaryDirectory.appendingPathComponent("muesli-preview-\(name)")
        }
        try? png.write(to: file)
    }

    private func rgb(_ x: Int, _ y: Int) -> (r: Int, g: Int, b: Int) {
        let i = (y * width + x) * 4
        return (Int(bytes[i]), Int(bytes[i + 1]), Int(bytes[i + 2]))
    }

    /// Pixel bounds of a rect given in preview points (top-left origin).
    private func pixels(_ rect: CGRect) -> (xs: Range<Int>, ys: Range<Int>) {
        let s = CGFloat(Self.scale)
        let x0 = max(0, Int(rect.minX * s)), x1 = min(width, Int(rect.maxX * s))
        let y0 = max(0, Int(rect.minY * s)), y1 = min(height, Int(rect.maxY * s))
        return (x0..<max(x0, x1), y0..<max(y0, y1))
    }

    /// Pixels in `rect` within a few levels of an opaque `hex` colour.
    func count(in rect: CGRect, near hex: Int, tolerance: Int = 6) -> Int {
        let target = ((hex >> 16) & 255, (hex >> 8) & 255, hex & 255)
        let area = pixels(rect)
        var total = 0
        for y in area.ys {
            for x in area.xs {
                let p = rgb(x, y)
                if abs(p.r - target.0) <= tolerance, abs(p.g - target.1) <= tolerance,
                   abs(p.b - target.2) <= tolerance { total += 1 }
            }
        }
        return total
    }

    /// Pixels in `rect` closer to `ink` than to `surface`: a mark drawn in
    /// `ink`, its antialiased edges included.
    func count(in rect: CGRect, nearer ink: Int, than surface: Int) -> Int {
        func distance(_ p: (r: Int, g: Int, b: Int), _ hex: Int) -> Int {
            let r = p.r - ((hex >> 16) & 255), g = p.g - ((hex >> 8) & 255), b = p.b - (hex & 255)
            return r * r + g * g + b * b
        }
        let area = pixels(rect)
        var total = 0
        for y in area.ys {
            for x in area.xs where distance(rgb(x, y), ink) < distance(rgb(x, y), surface) { total += 1 }
        }
        return total
    }

    /// The central 20 pt square of the pill filled with `surface` inside `rect`,
    /// where its mark sits.
    func markArea(onSurface surface: Int, in rect: CGRect) -> CGRect? {
        let target = ((surface >> 16) & 255, (surface >> 8) & 255, surface & 255)
        let area = pixels(rect)
        var minX = Int.max, maxX = Int.min, minY = Int.max, maxY = Int.min
        for y in area.ys {
            for x in area.xs {
                let p = rgb(x, y)
                guard abs(p.r - target.0) <= 6, abs(p.g - target.1) <= 6, abs(p.b - target.2) <= 6 else { continue }
                minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        guard minX <= maxX else { return nil }
        let s = CGFloat(Self.scale)
        let mid = CGPoint(x: CGFloat(minX + maxX + 1) / (2 * s), y: CGFloat(minY + maxY + 1) / (2 * s))
        return CGRect(x: mid.x - 10, y: mid.y - 10, width: 20, height: 20)
    }

    /// The contiguous run of near-black rows at column `x`, in points, inside `rect`.
    func blackRows(atX x: CGFloat, in rect: CGRect) -> ClosedRange<CGFloat>? {
        let column = Int(x * CGFloat(Self.scale))
        let area = pixels(rect)
        let rows = area.ys.filter { y in
            let p = rgb(column, y)
            return p.r < 12 && p.g < 12 && p.b < 12
        }
        guard let first = rows.first, let last = rows.last else { return nil }
        return CGFloat(first) / CGFloat(Self.scale)...CGFloat(last + 1) / CGFloat(Self.scale)
    }

    /// Horizontal span, in points, of bright (mark or text) pixels inside `rect`.
    func brightExtent(in rect: CGRect) -> ClosedRange<CGFloat>? {
        let area = pixels(rect)
        var minX: Int?, maxX: Int?
        for y in area.ys {
            for x in area.xs {
                let p = rgb(x, y)
                guard p.r + p.g + p.b > 3 * 128 else { continue }
                minX = min(minX ?? x, x)
                maxX = max(maxX ?? x, x)
            }
        }
        guard let minX, let maxX else { return nil }
        return CGFloat(minX) / CGFloat(Self.scale)...CGFloat(maxX + 1) / CGFloat(Self.scale)
    }
}
