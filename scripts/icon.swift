import AppKit

let dir = CommandLine.arguments[1]
for side in [16, 32, 128, 256, 512] {
    for multiple in 1...2 {
        let size = side * multiple
        let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        let factor = CGFloat(size) / 1024
        NSGraphicsContext.current!.cgContext.scaleBy(x: factor, y: factor)
        let square = NSBezierPath(
            roundedRect: NSRect(x: 62, y: 62, width: 900, height: 900), xRadius: 206, yRadius: 206)
        NSGradient(
            starting: NSColor(srgbRed: 0.045, green: 0.056, blue: 0.18, alpha: 1),
            ending: NSColor(srgbRed: 0.1, green: 0.35, blue: 0.41, alpha: 1))!.draw(in: square, angle: 60)
        for i in 0...1 {
            let path = NSBezierPath(
                roundedRect: NSRect(x: 190 + 172 * i, y: 253 + 155 * i, width: 472, height: 360), xRadius: 70,
                yRadius: 70)
            path.lineWidth = 51
            NSColor(srgbRed: 0.07, green: 0.18, blue: 0.26, alpha: 1).setFill()
            path.fill()
            (i == 0 ? NSColor.systemCyan : NSColor(srgbRed: 0.47, green: 1, blue: 0.83, alpha: 1)).setStroke()
            path.stroke()
        }
        let dot = NSBezierPath(ovalIn: NSRect(x: 538, y: 528, width: 120, height: 120))
        NSColor.white.setFill()
        dot.fill()
        let suffix = multiple == 1 ? "" : "@2x"
        try bitmap.representation(using: .png, properties: [:])!.write(
            to: URL(fileURLWithPath: "\(dir)/icon_\(side)x\(side)\(suffix).png"))
    }
}
