import AppKit

let directory = URL(fileURLWithPath: CommandLine.arguments[1])
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let size = points * scale
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8,
                                      samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                      bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        let graphics = NSGraphicsContext(bitmapImageRep: bitmap)!
        NSGraphicsContext.current = graphics
        graphics.cgContext.scaleBy(x: CGFloat(size) / 1024, y: CGFloat(size) / 1024)
        let box = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 184, yRadius: 184)
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.22)
        shadow.shadowOffset = NSSize(width: 0, height: -12)
        shadow.shadowBlurRadius = 24
        NSGraphicsContext.saveGraphicsState()
        shadow.set()
        NSColor.systemBlue.setFill()
        box.fill()
        NSGraphicsContext.restoreGraphicsState()
        NSGradient(colors: [NSColor(srgbRed: 0.19, green: 0.79, blue: 1, alpha: 1),
                            NSColor(srgbRed: 0.02, green: 0.46, blue: 1, alpha: 1),
                            NSColor(srgbRed: 0.06, green: 0.19, blue: 0.88, alpha: 1)])!.draw(in: box, angle: -78)
        NSColor.white.withAlphaComponent(0.35).setStroke()
        box.lineWidth = 5
        box.stroke()
        let bolt = NSBezierPath()
        bolt.move(to: NSPoint(x: 595, y: 814))
        for (x,y) in [(305,476),(478,476),(429,210),(719,548),(546,548)] {
            bolt.line(to: NSPoint(x: x, y: y))
        }
        bolt.close()
        bolt.lineJoinStyle = .round
        bolt.lineWidth = 40
        NSColor.white.set()
        bolt.stroke()
        bolt.fill()
        NSGraphicsContext.restoreGraphicsState()
        let suffix = scale == 2 ? "@2x" : ""
        try bitmap.representation(using: .png, properties: [:])!.write(
            to: directory.appendingPathComponent("icon_\(points)x\(points)\(suffix).png"))
    }
}
