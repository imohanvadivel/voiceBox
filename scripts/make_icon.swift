// Generates the VoiceBox app icon as an .iconset folder of PNGs (CoreGraphics + ImageIO only).
//
// Usage: swiftc -O scripts/make_icon.swift -o <bin> && <bin> <output.iconset>
// Then:  iconutil -c icns <output.iconset> -o AppIcon.icns
//
// Design: macOS-style rounded square ("squircle-ish" continuous corners approximated by a rounded
// rect inset per Apple's icon grid), indigo → violet gradient, soft top highlight, and a centred
// white waveform glyph of rounded vertical bars.

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: a)
}

func renderIcon(pixels: Int) -> CGImage? {
    let size = CGFloat(pixels)
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(
              data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
              space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }

    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high

    // Apple icon grid: 1024 canvas, 824 body, ~185 corner radius, small drop shadow.
    let inset = size * (100.0 / 1024.0)
    let body = CGRect(x: inset, y: inset, width: size - inset * 2, height: size - inset * 2)
    let radius = body.width * 0.2247
    let bodyPath = CGPath(roundedRect: body, cornerWidth: radius, cornerHeight: radius, transform: nil)

    // Drop shadow.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -size * 0.01), blur: size * 0.03,
                  color: color(0, 0, 0, 0.35))
    ctx.addPath(bodyPath)
    ctx.setFillColor(color(60, 50, 160))
    ctx.fillPath()
    ctx.restoreGState()

    // Gradient body.
    ctx.saveGState()
    ctx.addPath(bodyPath)
    ctx.clip()
    let gradient = CGGradient(
        colorsSpace: space,
        colors: [color(88, 86, 214), color(124, 77, 255), color(175, 82, 222)] as CFArray,
        locations: [0, 0.55, 1])!
    ctx.drawLinearGradient(
        gradient,
        start: CGPoint(x: body.minX, y: body.minY),
        end: CGPoint(x: body.maxX, y: body.maxY),
        options: [])

    // Soft top highlight.
    let highlight = CGGradient(
        colorsSpace: space,
        colors: [color(255, 255, 255, 0.22), color(255, 255, 255, 0)] as CFArray,
        locations: [0, 1])!
    ctx.drawLinearGradient(
        highlight,
        start: CGPoint(x: body.midX, y: body.maxY),
        end: CGPoint(x: body.midX, y: body.midY),
        options: [])
    ctx.restoreGState()

    // Waveform glyph: symmetric rounded bars.
    let heights: [CGFloat] = [0.18, 0.34, 0.56, 0.80, 0.52, 0.94, 0.62, 0.38, 0.70, 0.44, 0.24]
    let glyphWidth = body.width * 0.62
    let barCount = CGFloat(heights.count)
    let gapRatio: CGFloat = 0.85  // gap relative to bar width
    let barWidth = glyphWidth / (barCount + (barCount - 1) * gapRatio)
    let gap = barWidth * gapRatio
    let maxBarHeight = body.height * 0.56
    var x = body.midX - glyphWidth / 2

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -size * 0.006), blur: size * 0.012,
                  color: color(30, 10, 90, 0.35))
    ctx.setFillColor(color(255, 255, 255, 0.97))
    for h in heights {
        let barHeight = max(barWidth, maxBarHeight * h)
        let rect = CGRect(x: x, y: body.midY - barHeight / 2, width: barWidth, height: barHeight)
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: barWidth / 2, cornerHeight: barWidth / 2,
                           transform: nil))
        x += barWidth + gap
    }
    ctx.fillPath()
    ctx.restoreGState()

    return ctx.makeImage()
}

func writePNG(_ image: CGImage, to url: URL) -> Bool {
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
    else { return false }
    CGImageDestinationAddImage(dest, image, nil)
    return CGImageDestinationFinalize(dest)
}

let args = CommandLine.arguments
guard args.count == 2 else {
    FileHandle.standardError.write("usage: make_icon <output.iconset>\n".data(using: .utf8)!)
    exit(2)
}

let outDir = URL(fileURLWithPath: args[1], isDirectory: true)
try? FileManager.default.removeItem(at: outDir)
do {
    try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
} catch {
    FileHandle.standardError.write("make_icon: cannot create \(outDir.path): \(error)\n".data(using: .utf8)!)
    exit(1)
}

// iconutil expects these exact names.
let variants: [(name: String, pixels: Int)] = [
    ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024),
]

for variant in variants {
    guard let image = renderIcon(pixels: variant.pixels),
          writePNG(image, to: outDir.appendingPathComponent(variant.name))
    else {
        FileHandle.standardError.write("make_icon: failed to render \(variant.name)\n".data(using: .utf8)!)
        exit(1)
    }
}
print("Wrote \(variants.count) icon images to \(outDir.path)")
