#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation
import SwiftUI

// Draws the Loop app icon (minimalist white Apple continuous squircle + bold black ring)
// and writes a multi-resolution .icns directly.
//
// 1024 grid: standard Apple 824x824 tile at (100,100), continuous squircle cornerRadius 218
// (matches modern macOS Dock squircle curvature and visual alignment), centered black ring.
//
// usage: swift Scripts/make-app-icon.swift <path/to/AppIcon.icns> [master-1024.png]

let tileRect = CGRect(x: 100, y: 100, width: 824, height: 824)
let edgeRect = CGRect(x: 101.5, y: 101.5, width: 821, height: 821)
let tileCornerRadius: CGFloat = 218
let ringCenter = CGPoint(x: 512, y: 512)
let ringRadius: CGFloat = 236
let ringStroke: CGFloat = 92

let tileTop = CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1)
let tileBottom = CGColor(red: 0xF7 / 255, green: 0xF7 / 255, blue: 0xF8 / 255, alpha: 1)
let borderColor = CGColor(red: 0, green: 0, blue: 0, alpha: 0.08)
let ringColor = CGColor(red: 0x0B / 255, green: 0x0B / 255, blue: 0x0C / 255, alpha: 1)

let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

func continuousRoundedRect(_ rect: CGRect, radius: CGFloat) -> CGPath {
    RoundedRectangle(cornerRadius: radius, style: .continuous)
        .path(in: rect)
        .cgPath
}

func render(px: Int, withShadow: Bool) -> CGImage? {
    guard let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8,
                              bytesPerRow: 0, space: sRGB,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        return nil
    }
    let scale = CGFloat(px) / 1024
    ctx.interpolationQuality = .high
    // Flip into top-left origin coordinate space.
    ctx.translateBy(x: 0, y: CGFloat(px))
    ctx.scaleBy(x: scale, y: -scale)

    let tilePath = continuousRoundedRect(tileRect, radius: tileCornerRadius)

    if withShadow {
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: 12), blur: 18,
                      color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.16))
        ctx.addPath(tilePath)
        ctx.setFillColor(tileTop)
        ctx.fillPath()
        ctx.restoreGState()
    }

    ctx.saveGState()
    ctx.addPath(tilePath)
    ctx.clip()
    if let gradient = CGGradient(colorsSpace: sRGB, colors: [tileTop, tileBottom] as CFArray, locations: [0, 1]) {
        ctx.drawLinearGradient(gradient, start: CGPoint(x: 512, y: 100), end: CGPoint(x: 512, y: 924), options: [])
    }
    ctx.restoreGState()

    // Subtle perimeter hairline so the white tile remains crisp on light wallpapers/Dock.
    ctx.saveGState()
    ctx.addPath(continuousRoundedRect(edgeRect, radius: tileCornerRadius - 1.5))
    ctx.setStrokeColor(borderColor)
    ctx.setLineWidth(3)
    ctx.strokePath()
    ctx.restoreGState()

    // Minimalist bold black ring centered on the tile.
    let ringRect = CGRect(
        x: ringCenter.x - ringRadius,
        y: ringCenter.y - ringRadius,
        width: ringRadius * 2,
        height: ringRadius * 2
    )
    ctx.saveGState()
    ctx.setStrokeColor(ringColor)
    ctx.setLineWidth(ringStroke)
    ctx.strokeEllipse(in: ringRect)
    ctx.restoreGState()

    return ctx.makeImage()
}

func pngData(px: Int, withShadow: Bool) -> Data? {
    guard let image = render(px: px, withShadow: withShadow) else { return nil }
    return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
}

// MARK: - Write standard Apple ICNS container directly (PNG-backed chunks, zero iconutil dependency)

let outputPath = CommandLine.arguments.count > 1
    ? CommandLine.arguments[1]
    : FileManager.default.currentDirectoryPath + "/AppIcon.icns"
let outputURL = URL(fileURLWithPath: outputPath)
try FileManager.default.createDirectory(
    at: outputURL.deletingLastPathComponent(),
    withIntermediateDirectories: true
)

let icnsEntries: [(String, Int)] = [
    ("icp4", 16),   // 16x16
    ("icp5", 32),   // 32x32
    ("ic11", 32),   // 16x16@2x
    ("icp6", 64),   // 64x64
    ("ic12", 64),   // 32x32@2x
    ("ic07", 128),  // 128x128
    ("ic13", 256),  // 128x128@2x
    ("ic08", 256),  // 256x256
    ("ic14", 512),  // 256x256@2x
    ("ic09", 512),  // 512x512
    ("ic10", 1024), // 512x512@2x
]

var renderedCache: [Int: Data] = [:]
var body = Data()
for (osType, px) in icnsEntries {
    let png: Data
    if let cached = renderedCache[px] {
        png = cached
    } else {
        guard let data = pngData(px: px, withShadow: px >= 64) else {
            FileHandle.standardError.write("failed to render \(px)px\n".data(using: .utf8)!)
            exit(1)
        }
        renderedCache[px] = data
        png = data
    }
    var chunkLen = UInt32(8 + png.count).bigEndian
    body.append(contentsOf: osType.utf8)
    withUnsafeBytes(of: &chunkLen) { body.append(contentsOf: $0) }
    body.append(png)
}

var icns = Data("icns".utf8)
var totalLen = UInt32(8 + body.count).bigEndian
withUnsafeBytes(of: &totalLen) { icns.append(contentsOf: $0) }
icns.append(body)
try icns.write(to: outputURL, options: .atomic)

// Optional 1024 master, kept outside the app bundle for review.
if CommandLine.arguments.count > 2, let master = renderedCache[1024] ?? pngData(px: 1024, withShadow: true) {
    try master.write(to: URL(fileURLWithPath: CommandLine.arguments[2]), options: .atomic)
}

print(outputURL.path)
