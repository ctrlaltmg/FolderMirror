// Draws the FolderMirror app icon and writes an .iconset folder.
// Usage: swift scripts/make-icon.swift <output.iconset>
import AppKit

let out = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.iconset")
try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

func draw(size: CGFloat) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size), bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = size / 1024
    let ctx = NSGraphicsContext.current!.cgContext
    ctx.scaleBy(x: s, y: s)

    // Background tile (macOS icon grid: 824pt tile inside a 1024 canvas).
    let tile = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 185, yRadius: 185)
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.3)
    shadow.shadowOffset = NSSize(width: 0, height: -12)
    shadow.shadowBlurRadius = 24
    shadow.set()
    NSColor.black.setFill()
    tile.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(starting: NSColor(calibratedRed: 0.20, green: 0.78, blue: 0.80, alpha: 1),
               ending: NSColor(calibratedRed: 0.13, green: 0.36, blue: 0.86, alpha: 1))!.draw(in: tile, angle: -90)

    // Two curved arrows chasing each other.
    let center = NSPoint(x: 512, y: 512), radius: CGFloat = 235, width: CGFloat = 78
    NSColor.white.set()
    for (start, end) in [(CGFloat(25), CGFloat(155)), (CGFloat(205), CGFloat(335))] {
        let arc = NSBezierPath()
        arc.appendArc(withCenter: center, radius: radius, startAngle: start, endAngle: end - 18)
        arc.lineWidth = width
        arc.lineCapStyle = .round
        arc.stroke()

        // Arrowhead at the end of the arc, pointing along the direction of travel (counter-clockwise).
        let a = end * .pi / 180
        let tip = NSPoint(x: center.x + radius * cos(a), y: center.y + radius * sin(a))
        let back = (end - 30) * .pi / 180
        let baseCenter = NSPoint(x: center.x + radius * cos(back), y: center.y + radius * sin(back))
        let nx = cos(back), ny = sin(back), half: CGFloat = 92
        let head = NSBezierPath()
        head.move(to: NSPoint(x: tip.x - 6 * cos(a), y: tip.y - 6 * sin(a)))
        head.line(to: NSPoint(x: baseCenter.x + nx * half, y: baseCenter.y + ny * half))
        head.line(to: NSPoint(x: baseCenter.x - nx * half, y: baseCenter.y - ny * half))
        head.close()
        head.lineJoinStyle = .round
        head.lineWidth = 16
        head.fill()
        head.stroke()
    }
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

for base in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let px = CGFloat(base * scale)
        let name = scale == 1 ? "icon_\(base)x\(base).png" : "icon_\(base)x\(base)@2x.png"
        try! draw(size: px).representation(using: .png, properties: [:])!.write(to: out.appendingPathComponent(name))
    }
}
print("wrote \(out.path)")
