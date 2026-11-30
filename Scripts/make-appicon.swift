#!/usr/bin/env swift
//
// Generates the app icon (concept "C": huddle bubble + waveform +
// record dot) as a macOS .iconset of PNGs. Run via build-icon.sh, which then
// packs the result into Resources/AppIcon.icns with `iconutil`.
//
// The artwork is drawn in a 1000x1000 design space (matching the SVG mockup),
// then placed inside each tile with the standard ~9.77% macOS icon-grid margin.
//
import AppKit
import CoreGraphics
import Foundation

func rgb(_ r: Double, _ g: Double, _ b: Double) -> CGColor {
    CGColor(srgbRed: r, green: g, blue: b, alpha: 1)
}
let cTop  = rgb(124/255, 63/255, 176/255)  // #7C3FB0 — squircle top
let cBot  = rgb(72/255, 31/255, 112/255)   // #481F70 — squircle bottom
let cWave = rgb(94/255, 42/255, 147/255)   // #5E2A93 — waveform bars
let cRed  = rgb(255/255, 69/255, 58/255)   // #FF453A — record dot
let white = rgb(1, 1, 1)

/// Draws the icon into a context already scaled to the 1000x1000 design space
/// with a top-left, y-down origin.
func drawIcon(_ ctx: CGContext) {
    // Squircle background with a vertical gradient.
    let squircle = CGPath(roundedRect: CGRect(x: 0, y: 0, width: 1000, height: 1000),
                          cornerWidth: 224, cornerHeight: 224, transform: nil)
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.clip()
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let grad = CGGradient(colorsSpace: space, colors: [cTop, cBot] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(grad, start: CGPoint(x: 500, y: 0), end: CGPoint(x: 500, y: 1000), options: [])
    ctx.restoreGState()

    // Speech-bubble tail (drawn first so the bubble body overlaps it cleanly).
    ctx.beginPath()
    ctx.move(to: CGPoint(x: 340, y: 576))
    ctx.addLine(to: CGPoint(x: 243, y: 728))
    ctx.addLine(to: CGPoint(x: 437, y: 583))
    ctx.closePath()
    ctx.setFillColor(white)
    ctx.fillPath()

    // Bubble body.
    let bubble = CGPath(roundedRect: CGRect(x: 215, y: 182, width: 570, height: 400),
                        cornerWidth: 85, cornerHeight: 85, transform: nil)
    ctx.addPath(bubble)
    ctx.setFillColor(white)
    ctx.fillPath()

    // Waveform bars (x, y, height); width 42, fully rounded ends.
    let bars: [(CGFloat, CGFloat, CGFloat)] = [
        (324, 327.5, 109), (401, 291, 182), (479, 260.5, 243), (557, 291, 182), (634, 327.5, 109),
    ]
    ctx.setFillColor(cWave)
    for (x, y, h) in bars {
        ctx.addPath(CGPath(roundedRect: CGRect(x: x, y: y, width: 42, height: h),
                           cornerWidth: 21, cornerHeight: 21, transform: nil))
        ctx.fillPath()
    }

    // Record badge: white ring (disc) + red dot.
    ctx.setFillColor(white)
    ctx.fillEllipse(in: CGRect(x: 752 - 105, y: 716 - 105, width: 210, height: 210))
    ctx.setFillColor(cRed)
    ctx.fillEllipse(in: CGRect(x: 752 - 87, y: 716 - 87, width: 174, height: 174))
}

/// Renders one square PNG at `px` pixels, with the macOS icon-grid margin.
func renderPNG(px: Int) -> Data {
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
          let ctx = NSGraphicsContext(bitmapImageRep: rep) else {
        fatalError("could not create bitmap context at \(px)px")
    }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ctx
    let cg = ctx.cgContext
    cg.interpolationQuality = .high
    cg.translateBy(x: 0, y: CGFloat(px))   // flip to top-left, y-down origin
    cg.scaleBy(x: 1, y: -1)
    let margin = CGFloat(px) * 100.0 / 1024.0
    let inner = CGFloat(px) - 2 * margin
    cg.translateBy(x: margin, y: margin)
    cg.scaleBy(x: inner / 1000.0, y: inner / 1000.0)
    drawIcon(cg)
    cg.flush()
    NSGraphicsContext.restoreGraphicsState()
    guard let data = rep.representation(using: .png, properties: [:]) else {
        fatalError("PNG encode failed at \(px)px")
    }
    return data
}

guard CommandLine.arguments.count >= 2 else {
    FileHandle.standardError.write(Data("usage: make-appicon.swift <output.iconset>\n".utf8))
    exit(2)
}
let outDir = CommandLine.arguments[1]
let fm = FileManager.default
try? fm.removeItem(atPath: outDir)
try! fm.createDirectory(atPath: outDir, withIntermediateDirectories: true)

let entries: [(String, Int)] = [
    ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024),
]
var cache: [Int: Data] = [:]
for (name, px) in entries {
    let data = cache[px] ?? renderPNG(px: px)
    cache[px] = data
    fm.createFile(atPath: "\(outDir)/\(name)", contents: data)
}
print("wrote \(entries.count) PNGs (\(cache.count) unique sizes) to \(outDir)")
