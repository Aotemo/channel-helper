#!/usr/bin/env swift
import AppKit
import Foundation

let defaultOutputPath = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    .appendingPathComponent("ChannelHelper/Assets.xcassets/AppIcon.appiconset", isDirectory: true)
    .path

guard CommandLine.arguments.count <= 2 else {
    fputs("Usage: generate-icon.swift [output-appiconset-dir]\n", stderr)
    exit(1)
}

let outputDir = URL(
    fileURLWithPath: CommandLine.arguments.count == 2 ? CommandLine.arguments[1] : defaultOutputPath,
    isDirectory: true
)
try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

func renderIcon(pixelSize: Int) -> Data? {
    let size = CGFloat(pixelSize)
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixelSize,
        pixelsHigh: pixelSize,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else {
        return nil
    }

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    defer { NSGraphicsContext.restoreGraphicsState() }

    let bounds = NSRect(x: 0, y: 0, width: size, height: size)
    let inset = size * 0.08
    let cardRect = bounds.insetBy(dx: inset, dy: inset)
    let radius = cardRect.width * 0.22
    let cardPath = NSBezierPath(roundedRect: cardRect, xRadius: radius, yRadius: radius)

    let gradient = NSGradient(
        starting: NSColor(calibratedRed: 0.09, green: 0.16, blue: 0.30, alpha: 1.0),
        ending: NSColor(calibratedRed: 0.14, green: 0.42, blue: 0.72, alpha: 1.0)
    )
    gradient?.draw(in: cardPath, angle: -45)

    NSColor(calibratedWhite: 1.0, alpha: 0.16).setStroke()
    cardPath.lineWidth = max(1.0, size * 0.015)
    cardPath.stroke()

    let nodeRadius = size * 0.095
    let leftCenter = NSPoint(x: size * 0.30, y: size * 0.50)
    let rightCenter = NSPoint(x: size * 0.70, y: size * 0.50)

    let linePath = NSBezierPath()
    linePath.lineWidth = max(1.5, size * 0.055)
    linePath.lineCapStyle = .round
    linePath.move(to: NSPoint(x: leftCenter.x + nodeRadius * 0.7, y: size * 0.56))
    linePath.line(to: NSPoint(x: rightCenter.x - nodeRadius * 0.7, y: size * 0.56))
    linePath.move(to: NSPoint(x: leftCenter.x + nodeRadius * 0.7, y: size * 0.44))
    linePath.line(to: NSPoint(x: rightCenter.x - nodeRadius * 0.7, y: size * 0.44))
    NSColor(calibratedRed: 0.55, green: 0.88, blue: 1.0, alpha: 0.95).setStroke()
    linePath.stroke()

    for center in [leftCenter, rightCenter] {
        let dotRect = NSRect(
            x: center.x - nodeRadius,
            y: center.y - nodeRadius,
            width: nodeRadius * 2,
            height: nodeRadius * 2
        )
        NSColor.white.setFill()
        NSBezierPath(ovalIn: dotRect).fill()

        let innerRadius = nodeRadius * 0.42
        let innerRect = NSRect(
            x: center.x - innerRadius,
            y: center.y - innerRadius,
            width: innerRadius * 2,
            height: innerRadius * 2
        )
        NSColor(calibratedRed: 0.10, green: 0.28, blue: 0.54, alpha: 1.0).setFill()
        NSBezierPath(ovalIn: innerRect).fill()
    }

    return rep.representation(using: .png, properties: [:])
}

struct IconEntry {
    let filename: String
    let pointSize: String
    let scale: String
    let pixels: Int
}

let entries: [IconEntry] = [
    IconEntry(filename: "icon_16x16.png", pointSize: "16x16", scale: "1x", pixels: 16),
    IconEntry(filename: "icon_16x16@2x.png", pointSize: "16x16", scale: "2x", pixels: 32),
    IconEntry(filename: "icon_32x32.png", pointSize: "32x32", scale: "1x", pixels: 32),
    IconEntry(filename: "icon_32x32@2x.png", pointSize: "32x32", scale: "2x", pixels: 64),
    IconEntry(filename: "icon_128x128.png", pointSize: "128x128", scale: "1x", pixels: 128),
    IconEntry(filename: "icon_128x128@2x.png", pointSize: "128x128", scale: "2x", pixels: 256),
    IconEntry(filename: "icon_256x256.png", pointSize: "256x256", scale: "1x", pixels: 256),
    IconEntry(filename: "icon_256x256@2x.png", pointSize: "256x256", scale: "2x", pixels: 512),
    IconEntry(filename: "icon_512x512.png", pointSize: "512x512", scale: "1x", pixels: 512),
    IconEntry(filename: "icon_512x512@2x.png", pointSize: "512x512", scale: "2x", pixels: 1024)
]

for entry in entries {
    guard let png = renderIcon(pixelSize: entry.pixels) else {
        fputs("Failed to render \(entry.filename)\n", stderr)
        exit(1)
    }
    try png.write(to: outputDir.appendingPathComponent(entry.filename))
}

let contentsImages = entries.map { entry in
    """
        {
          "filename" : "\(entry.filename)",
          "idiom" : "mac",
          "scale" : "\(entry.scale)",
          "size" : "\(entry.pointSize)"
        }
    """
}.joined(separator: ",\n")

let contentsJSON = """
{
  "images" : [
\(contentsImages)
  ],
  "info" : {
    "author" : "xcode",
    "version" : 1
  }
}
"""

try contentsJSON.write(
    to: outputDir.appendingPathComponent("Contents.json"),
    atomically: true,
    encoding: .utf8
)
