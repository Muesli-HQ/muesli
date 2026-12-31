// Rebuilds the app icon (.icns) from the full-bleed artwork on Apple's macOS icon
// grid: an 824 px squircle (continuous corners, radius 185.4) centred on the 1024 px
// canvas, over the template's drop shadow. macOS 15 and earlier draw an app icon at
// its full canvas size, so this margin is what makes the Dock icon match other apps'
// icons (#412). The artwork PNG stays full-bleed: the menu bar mark is cut from it.
// Usage: swift scripts/make_app_icon.swift assets/muesli_app_icon.png assets/muesli.icns
import Foundation
import ImageIO
import SwiftUI

let args = CommandLine.arguments
guard args.count == 3 else {
    FileHandle.standardError.write(Data("usage: make_app_icon.swift <artwork.png> <out.icns>\n".utf8))
    exit(2)
}
let work = FileManager.default.temporaryDirectory.appendingPathComponent("make_app_icon-\(UUID().uuidString)")
let iconset = work.appendingPathComponent("icon.iconset")
let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

func fail(_ message: String) -> Never {
    try? FileManager.default.removeItem(at: work)
    FileHandle.standardError.write(Data("make_app_icon: \(message)\n".utf8))
    exit(1)
}

func makeContext(_ size: Int) -> CGContext {
    CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4, space: sRGB,
              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
}

guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: args[1]) as CFURL, nil),
      let artwork = CGImageSourceCreateImageAtIndex(source, 0, nil), artwork.width == artwork.height else {
    fail("could not read a square image from \(args[1])")
}

// Find the artwork's opaque bounds (bitmap rows run top to bottom) and sample its
// background colour 10% below its top edge.
let side = artwork.width
let reader = makeContext(side)
reader.draw(artwork, in: CGRect(x: 0, y: 0, width: side, height: side))
let pixels = reader.data!.assumingMemoryBound(to: UInt8.self)
var minX = side, minY = side, maxX = -1, maxY = -1
for y in 0..<side {
    for x in 0..<side where pixels[(y * side + x) * 4 + 3] > 0 {
        minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
    }
}
guard maxX >= 0 else { fail("\(args[1]) has no opaque pixels") }
let bounds = CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
let sample = (Int(bounds.minY + bounds.height * 0.1) * side + Int(bounds.midX)) * 4
guard pixels[sample + 3] == 255 else { fail("the artwork's background isn't opaque 10% below its top edge") }
let tile = CGColor(colorSpace: sRGB, components: (0..<3).map { CGFloat(pixels[sample + $0]) / 255 } + [1])!

// The 1024 px layer: the shadowed squircle in the background colour, then the artwork.
let shapeRect = CGRect(x: 100, y: 100, width: 824, height: 824)
let shape = Path(roundedRect: shapeRect, cornerRadius: 185.4, style: .continuous).cgPath
let canvas = makeContext(1024)
canvas.interpolationQuality = .high
canvas.setShadow(offset: CGSize(width: 0, height: -10), blur: 10, color: CGColor(colorSpace: sRGB, components: [0, 0, 0, 0.3]))
canvas.addPath(shape)
canvas.setFillColor(tile)
canvas.fillPath()
canvas.setShadow(offset: .zero, blur: 0, color: nil)
canvas.addPath(shape)
canvas.clip()
canvas.draw(artwork.cropping(to: bounds)!, in: shapeRect)

// Each smaller layer halves the one above it: at exactly half size, bilinear
// sampling averages each 2x2 block, like an area-average downscale.
var layers = [1024: canvas.makeImage()!]
for size in [512, 256, 128, 64, 32, 16] {
    let half = makeContext(size)
    half.interpolationQuality = .low
    half.draw(layers[size * 2]!, in: CGRect(x: 0, y: 0, width: size, height: size))
    layers[size] = half.makeImage()!
}
guard (try? FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)) != nil else {
    fail("could not create \(iconset.path)")
}
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
        let png = CGImageDestinationCreateWithURL(iconset.appendingPathComponent(name) as CFURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(png, layers[points * scale]!, nil)
        guard CGImageDestinationFinalize(png) else { fail("could not write \(name)") }
    }
}
let output = URL(fileURLWithPath: args[2]).path
guard let iconutil = try? Process.run(URL(fileURLWithPath: "/usr/bin/iconutil"),
                                      arguments: ["-c", "icns", iconset.path, "-o", output]) else { fail("could not run iconutil") }
iconutil.waitUntilExit()
guard iconutil.terminationStatus == 0 else { fail("iconutil exited with status \(iconutil.terminationStatus)") }
try? FileManager.default.removeItem(at: work)
