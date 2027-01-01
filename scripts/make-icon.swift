// Draws the app icon and writes the asset catalog entry, or the same icon for the browser extension.
//   swift scripts/make-icon.swift App/MacDM/Assets.xcassets
//   swift scripts/make-icon.swift --extension Extensions/WebExtension/icons
import AppKit

let arguments = Array(CommandLine.arguments.dropFirst())
let forExtension = arguments.first == "--extension"
guard arguments.count == (forExtension ? 2 : 1) else {
    FileHandle.standardError.write(Data("usage: swift scripts/make-icon.swift [--extension] <folder>\n".utf8))
    exit(EX_USAGE)
}
let catalog = URL(filePath: arguments.last!)
let iconSet = forExtension ? catalog : catalog.appending(path: "AppIcon.appiconset")
try FileManager.default.createDirectory(at: iconSet, withIntermediateDirectories: true)

func colour(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

/// A progress ring, three quarters full, around a download arrow, on a deep green plate.
/// All coordinates are in a 1024-point square with the origin at the bottom left.
/// `whole`: the plate fills the picture, as a browser's toolbar wants it; the Dock wants the margin.
func draw(pixels: Int, whole: Bool = false) -> Data {
    let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
        hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let context = NSGraphicsContext(bitmapImageRep: bitmap)!
    NSGraphicsContext.current = context
    let cg = context.cgContext
    cg.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
    if whole {
        cg.scaleBy(x: 1024.0 / 824, y: 1024.0 / 824)
        cg.translateBy(x: -100, y: -100)
    }
    // The smallest sizes get heavier strokes and no soft effects, so the shape still reads.
    let small = pixels <= 64

    // Apple's icon grid: an 824-point rounded square centred in the canvas.
    let plateRect = NSRect(x: 100, y: 100, width: 824, height: 824)
    let plate = NSBezierPath(roundedRect: plateRect, xRadius: 185, yRadius: 185)
    if !small {
        cg.saveGState()
        cg.setShadow(offset: CGSize(width: 0, height: -10 * CGFloat(pixels) / 1024),
                     blur: 24 * CGFloat(pixels) / 1024, color: colour(0x000000, 0.35).cgColor)
        colour(0x0A2F2A).setFill()
        plate.fill()
        cg.restoreGState()
    }
    NSGradient(starting: colour(0x061D1A), ending: colour(0x12463E))!.draw(in: plate, angle: 90)
    if !small {
        // A faint light from above, kept inside the plate.
        cg.saveGState()
        plate.addClip()
        NSGradient(colors: [colour(0x35F2A7, 0.16), colour(0x35F2A7, 0)])!
            .draw(fromCenter: NSPoint(x: 512, y: 980), radius: 0, toCenter: NSPoint(x: 512, y: 980), radius: 620)
        cg.restoreGState()
        colour(0xFFFFFF, 0.10).setStroke()
        let edge = NSBezierPath(roundedRect: plateRect.insetBy(dx: 3, dy: 3), xRadius: 182, yRadius: 182)
        edge.lineWidth = 6
        edge.stroke()
    }

    let centre = NSPoint(x: 512, y: 512)
    let radius: CGFloat = small ? 236 : 250
    let ringWidth: CGFloat = small ? 112 : 78

    // The track.
    let track = NSBezierPath()
    track.appendArc(withCenter: centre, radius: radius, startAngle: 0, endAngle: 360)
    track.lineWidth = ringWidth
    colour(0xFFFFFF, small ? 0.14 : 0.09).setStroke()
    track.stroke()

    // Three quarters done: from the top, clockwise, to the left.
    let arc = CGMutablePath()
    arc.addArc(center: centre, radius: radius, startAngle: .pi / 2, endAngle: .pi, clockwise: true)
    let filled = arc.copy(strokingWithWidth: ringWidth, lineCap: .round, lineJoin: .round, miterLimit: 10)
    if !small {
        cg.saveGState()
        cg.setShadow(offset: .zero, blur: 46 * CGFloat(pixels) / 1024, color: colour(0x35F2A7, 0.55).cgColor)
        cg.addPath(filled)
        cg.setFillColor(colour(0x35F2A7).cgColor)
        cg.fillPath()
        cg.restoreGState()
    }
    cg.saveGState()
    cg.addPath(filled)
    cg.clip()
    let sweep = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                           colors: [colour(0x7CFFCB).cgColor, colour(0x35F2A7).cgColor, colour(0x10C2B0).cgColor] as CFArray,
                           locations: [0, 0.45, 1])!
    cg.drawLinearGradient(sweep, start: CGPoint(x: 760, y: 800), end: CGPoint(x: 240, y: 260),
                          options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    cg.restoreGState()

    // The arrow.
    let arrow = NSBezierPath()
    arrow.lineWidth = small ? 104 : 74
    arrow.lineCapStyle = .round
    arrow.lineJoinStyle = .round
    let reach: CGFloat = small ? 96 : 104
    arrow.move(to: NSPoint(x: 512, y: 646))
    arrow.line(to: NSPoint(x: 512, y: 392))
    arrow.move(to: NSPoint(x: 512 - reach, y: 384 + reach))
    arrow.line(to: NSPoint(x: 512, y: 384))
    arrow.line(to: NSPoint(x: 512 + reach, y: 384 + reach))
    NSColor.white.setStroke()
    arrow.stroke()

    context.flushGraphics()
    return bitmap.representation(using: .png, properties: [:])!
}

if forExtension {
    for pixels in [16, 32, 48, 128] { try draw(pixels: pixels, whole: true).write(to: iconSet.appending(path: "icon\(pixels).png")) }
    print("Wrote \(iconSet.path)")
    exit(EXIT_SUCCESS)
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
