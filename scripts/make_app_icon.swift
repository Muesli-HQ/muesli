// Rebuilds the app icon (.icns) from the full-bleed artwork, placed on Apple's
// macOS icon grid: an 824 px rounded square (continuous corners, radius 185.4)
// centred on the 1024 px canvas, over the template's soft drop shadow. macOS
// draws an app icon at its full canvas size, so this transparent margin is what
// makes the Dock icon the same size as other apps' icons (#412).
//
// assets/muesli_app_icon.png itself stays full-bleed: the menu bar mark is cut
// from its exact pixels (MenuBarIconRenderer.canonicalMarkSourceRect).
//
// Usage: swift scripts/make_app_icon.swift assets/muesli_app_icon.png assets/muesli.icns
import Foundation
import ImageIO
import SwiftUI

let arguments = CommandLine.arguments
guard arguments.count == 3 else {
    FileHandle.standardError.write(Data("usage: make_app_icon.swift <artwork.png> <out.icns>\n".utf8))
    exit(2)
}

// Apple's macOS app icon template, in pixels on the 1024 px canvas.
let canvasSize = 1024
let shapeRect = CGRect(x: 100, y: 100, width: 824, height: 824)
let cornerRadius: CGFloat = 185.4
let shadowOffset: CGFloat = 10, shadowBlur: CGFloat = 10, shadowOpacity: CGFloat = 0.3

let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("make_app_icon: \(message)\n".utf8))
    exit(1)
}

func makeContext(size: Int) -> CGContext {
    guard let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
                                  space: sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        fail("could not create a \(size) px bitmap")
    }
    return context
}

guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: arguments[1]) as CFURL, nil),
      let artwork = CGImageSourceCreateImageAtIndex(source, 0, nil),
      artwork.width == artwork.height else {
    fail("could not read a square image from \(arguments[1])")
}

// Find the artwork's opaque bounds (rows run top to bottom in the bitmap) and
// its background colour, just inside the top edge.
let reader = makeContext(size: artwork.width)
reader.draw(artwork, in: CGRect(x: 0, y: 0, width: artwork.width, height: artwork.height))
let pixels = reader.data!.assumingMemoryBound(to: UInt8.self)
var minX = artwork.width, minY = artwork.height, maxX = -1, maxY = -1
for y in 0..<artwork.height {
    for x in 0..<artwork.width where pixels[(y * artwork.width + x) * 4 + 3] > 0 {
        minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
    }
}
guard maxX >= minX else { fail("\(arguments[1]) has no opaque pixels") }
let artBounds = CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
let sample = (Int(artBounds.minY + artBounds.height * 0.1) * artwork.width + Int(artBounds.midX)) * 4
guard pixels[sample + 3] == 255, let art = artwork.cropping(to: artBounds) else {
    fail("could not sample the artwork's background colour")
}
let tile = CGColor(colorSpace: sRGB, components: [CGFloat(pixels[sample]) / 255, CGFloat(pixels[sample + 1]) / 255,
                                                  CGFloat(pixels[sample + 2]) / 255, 1])!

// The 1024 px layer: the shadowed squircle in the artwork's background colour,
// then the artwork scaled into it.
let canvas = makeContext(size: canvasSize)
canvas.interpolationQuality = .high
let shape = Path(roundedRect: shapeRect, cornerRadius: cornerRadius, style: .continuous).cgPath
canvas.setShadow(offset: CGSize(width: 0, height: -shadowOffset), blur: shadowBlur,
                 color: CGColor(colorSpace: sRGB, components: [0, 0, 0, shadowOpacity]))
canvas.addPath(shape)
canvas.setFillColor(tile)
canvas.fillPath()
canvas.setShadow(offset: .zero, blur: 0, color: nil)
canvas.addPath(shape)
canvas.clip()
canvas.draw(art, in: shapeRect)
guard var layer = canvas.makeImage() else { fail("could not render the icon") }

let work = FileManager.default.temporaryDirectory.appendingPathComponent("make_app_icon-\(UUID().uuidString)")
let iconset = work.appendingPathComponent("icon.iconset")
defer { try? FileManager.default.removeItem(at: work) }
guard (try? FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)) != nil else {
    fail("could not create \(iconset.path)")
}

// Each smaller layer halves the one above it: at exactly half size, bilinear
// sampling averages each 2x2 block, which keeps the shadow and the waveform's
// bars true down to 16 px.
let pointSizes: Set = [16, 32, 128, 256, 512]
var size = canvasSize
while true {
    var names: [String] = []
    if pointSizes.contains(size) { names.append("icon_\(size)x\(size).png") }
    if pointSizes.contains(size / 2) { names.append("icon_\(size / 2)x\(size / 2)@2x.png") }
    for name in names {
        guard let png = CGImageDestinationCreateWithURL(iconset.appendingPathComponent(name) as CFURL,
                                                        "public.png" as CFString, 1, nil) else {
            fail("could not write \(name)")
        }
        CGImageDestinationAddImage(png, layer, nil)
        guard CGImageDestinationFinalize(png) else { fail("could not write \(name)") }
    }
    guard size > 16 else { break }
    size /= 2
    let half = makeContext(size: size)
    half.interpolationQuality = .low
    half.draw(layer, in: CGRect(x: 0, y: 0, width: size, height: size))
    guard let image = half.makeImage() else { fail("could not render the \(size) px layer") }
    layer = image
}

let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconset.path, "-o", URL(fileURLWithPath: arguments[2]).path]
guard (try? iconutil.run()) != nil else { fail("could not run iconutil") }
iconutil.waitUntilExit()
guard iconutil.terminationStatus == 0 else { fail("iconutil exited with status \(iconutil.terminationStatus)") }
