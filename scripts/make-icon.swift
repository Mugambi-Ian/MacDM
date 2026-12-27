// Draws the app icon and writes the asset catalog entry.
//   swift scripts/make-icon.swift App/MacDM/Assets.xcassets
import AppKit

guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write(Data("usage: swift scripts/make-icon.swift <Assets.xcassets>\n".utf8))
    exit(EX_USAGE)
}
let catalog = URL(filePath: CommandLine.arguments[1])
let iconSet = catalog.appending(path: "AppIcon.appiconset")
try FileManager.default.createDirectory(at: iconSet, withIntermediateDirectories: true)

/// All coordinates are in a 1024-point square with the origin at the bottom left.
func draw(pixels: Int) -> Data {
    let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
        hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let context = NSGraphicsContext(bitmapImageRep: bitmap)!
    NSGraphicsContext.current = context
    context.cgContext.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)

    // Apple's icon grid: an 824-point rounded square centred in the canvas.
    let plate = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 185, yRadius: 185)
    NSGradient(starting: NSColor(srgbRed: 0.10, green: 0.33, blue: 0.86, alpha: 1),
               ending: NSColor(srgbRed: 0.25, green: 0.69, blue: 0.98, alpha: 1))!.draw(in: plate, angle: 90)

    NSColor.white.setStroke()
    let glyph = NSBezierPath()
    glyph.lineWidth = 64
    glyph.lineCapStyle = .round
    glyph.lineJoinStyle = .round
    // Arrow.
    glyph.move(to: NSPoint(x: 512, y: 748))
    glyph.line(to: NSPoint(x: 512, y: 420))
    glyph.move(to: NSPoint(x: 382, y: 546))
    glyph.line(to: NSPoint(x: 512, y: 416))
    glyph.line(to: NSPoint(x: 642, y: 546))
    // Tray.
    glyph.move(to: NSPoint(x: 294, y: 430))
    glyph.line(to: NSPoint(x: 294, y: 350))
    glyph.appendArc(withCenter: NSPoint(x: 354, y: 350), radius: 60, startAngle: 180, endAngle: 270)
    glyph.line(to: NSPoint(x: 670, y: 290))
    glyph.appendArc(withCenter: NSPoint(x: 670, y: 350), radius: 60, startAngle: 270, endAngle: 0)
    glyph.line(to: NSPoint(x: 730, y: 430))
    glyph.stroke()

    context.flushGraphics()
    return bitmap.representation(using: .png, properties: [:])!
}

var images: [[String: String]] = []
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = points * scale
        let name = "icon_\(pixels).png"
        try draw(pixels: pixels).write(to: iconSet.appending(path: name))
        images.append(["filename": name, "idiom": "mac", "scale": "\(scale)x", "size": "\(points)x\(points)"])
    }
}
let info: [String: Any] = ["author": "xcode", "version": 1]
func write(_ object: [String: Any], to url: URL) throws {
    try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]).write(to: url)
}
try write(["images": images, "info": info], to: iconSet.appending(path: "Contents.json"))
try write(["info": info], to: catalog.appending(path: "Contents.json"))
print("Wrote \(iconSet.path)")
