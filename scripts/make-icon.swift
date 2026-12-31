// Draws the app icon (our own design: an amber box with a zip running down its front, on a teal tile) into an
// .iconset folder. Usage: swift scripts/make-icon.swift <out.iconset>
import AppKit

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.iconset"
try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)

func draw(_ px: Int) -> Data {
    let s = CGFloat(px)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    // Tile.
    let tile = NSBezierPath(roundedRect: NSRect(x: s * 0.1, y: s * 0.1, width: s * 0.8, height: s * 0.8), xRadius: s * 0.18, yRadius: s * 0.18)
    NSGradient(colors: [NSColor(red: 0.15, green: 0.62, blue: 0.62, alpha: 1), NSColor(red: 0.06, green: 0.32, blue: 0.38, alpha: 1)])!
        .draw(in: tile, angle: -90)

    // Box body and lid.
    let a1 = NSColor(red: 0.98, green: 0.74, blue: 0.32, alpha: 1), a2 = NSColor(red: 0.86, green: 0.52, blue: 0.16, alpha: 1)
    let body = NSBezierPath(roundedRect: NSRect(x: s * 0.24, y: s * 0.22, width: s * 0.52, height: s * 0.40), xRadius: s * 0.04, yRadius: s * 0.04)
    NSGradient(colors: [a1, a2])!.draw(in: body, angle: -90)
    let lid = NSBezierPath(roundedRect: NSRect(x: s * 0.21, y: s * 0.58, width: s * 0.58, height: s * 0.13), xRadius: s * 0.035, yRadius: s * 0.035)
    NSGradient(colors: [a1.blended(withFraction: 0.2, of: .white)!, a1])!.draw(in: lid, angle: -90)
    NSColor(white: 0, alpha: 0.16).setFill()
    NSRect(x: s * 0.24, y: s * 0.565, width: s * 0.52, height: s * 0.015).fill()

    // Zip: a dark track with teeth down the middle, and a pull tab.
    let cx = s * 0.5
    NSColor(red: 0.30, green: 0.20, blue: 0.10, alpha: 0.85).setFill()
    NSRect(x: cx - s * 0.012, y: s * 0.24, width: s * 0.024, height: s * 0.45).fill()
    if px >= 32 {
        NSColor(white: 0.95, alpha: 1).setFill()
        var y = s * 0.26
        var left = true
        while y < s * 0.68 {
            NSRect(x: left ? cx - s * 0.035 : cx + s * 0.005, y: y, width: s * 0.03, height: s * 0.018).fill()
            y += s * 0.03
            left.toggle()
        }
    }
    let tab = NSBezierPath(roundedRect: NSRect(x: cx - s * 0.035, y: s * 0.30, width: s * 0.07, height: s * 0.11), xRadius: s * 0.02, yRadius: s * 0.02)
    NSColor(white: 0.97, alpha: 1).setFill()
    tab.fill()
    NSColor(red: 0.30, green: 0.20, blue: 0.10, alpha: 0.6).setFill()
    NSBezierPath(ovalIn: NSRect(x: cx - s * 0.013, y: s * 0.32, width: s * 0.026, height: s * 0.026)).fill()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for (name, px) in [("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64), ("128x128", 128), ("128x128@2x", 256),
                   ("256x256", 256), ("256x256@2x", 512), ("512x512", 512), ("512x512@2x", 1024)] {
    try! draw(px).write(to: URL(fileURLWithPath: "\(out)/icon_\(name).png"))
}
