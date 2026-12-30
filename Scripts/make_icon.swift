import AppKit
let target = CommandLine.arguments[1]
let fm = FileManager.default
try fm.createDirectory(atPath: target, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = size * scale
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        let context = NSGraphicsContext.current!.cgContext
        context.scaleBy(x: CGFloat(pixels)/512, y: CGFloat(pixels)/512)
        let background = NSBezierPath(roundedRect: NSRect(x: 36, y: 36, width: 440, height: 440), xRadius: 100, yRadius: 100)
        NSGradient(starting: NSColor(calibratedWhite: 0.24, alpha: 1), ending: NSColor(calibratedWhite: 0.09, alpha: 1))!.draw(in: background, angle: -90)
        NSColor(calibratedRed: 0.62, green: 0.83, blue: 0.96, alpha: 1).setStroke()
        let frame = NSBezierPath()
        frame.lineWidth = 20; frame.lineCapStyle = .round; frame.lineJoinStyle = .round
        for (x, y, dx, dy) in [(130.0, 130.0, 1.0, 1.0), (382,130,-1,1), (130,382,1,-1), (382,382,-1,-1)] {
            frame.move(to: NSPoint(x:x, y:y+dy*63))
            frame.line(to: NSPoint(x:x, y:y))
            frame.line(to: NSPoint(x:x+dx*63, y:y))
        }
        frame.stroke()
        NSColor.white.setFill()
        NSBezierPath(ovalIn: NSRect(x: 269, y: 273, width: 45, height: 45)).fill()
        NSColor(calibratedRed: 0.62, green: 0.83, blue: 0.96, alpha: 1).setStroke()
        let hill = NSBezierPath(); hill.lineWidth = 16; hill.lineCapStyle = .round; hill.lineJoinStyle = .round
        hill.move(to:NSPoint(x:182,y:202)); hill.line(to:NSPoint(x:228,y:258)); hill.line(to:NSPoint(x:281,y:201)); hill.line(to:NSPoint(x:329,y:238)); hill.stroke()
        NSGraphicsContext.restoreGraphicsState()
        let name = "icon_\(size)x\(size)" + (scale == 2 ? "@2x" : "") + ".png"
        try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: target).appendingPathComponent(name))
    }
}
