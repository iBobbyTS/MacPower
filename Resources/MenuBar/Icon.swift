// 从矢量路径构建应用图标，构建过程不访问网络。
import AppKit

let output = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = base * scale
        let size = CGFloat(pixels)
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)!
        let transform = NSAffineTransform()
        transform.scale(by: size / 1024)
        transform.concat()
        let rect = NSRect(x: 94, y: 94, width: 836, height: 836)
        let path = NSBezierPath(roundedRect: rect, xRadius: 192, yRadius: 192)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowOffset = NSSize(width: 0, height: -size * 0.02)
        shadow.shadowBlurRadius = size * 0.025
        shadow.shadowColor = .black.withAlphaComponent(0.3)
        shadow.set()
        NSColor.black.setFill()
        path.fill()
        NSGraphicsContext.restoreGraphicsState()
        NSGradient(
            starting: NSColor(srgbRed: 0.05, green: 0.24, blue: 0.27, alpha: 1),
            ending: NSColor(srgbRed: 0.018, green: 0.07, blue: 0.115, alpha: 1))!.draw(in: path, angle: -68)
        NSColor.white.withAlphaComponent(0.16).setStroke()
        path.lineWidth = 7
        path.stroke()
        let aqua = NSColor(srgbRed: 0.31, green: 0.96, blue: 0.78, alpha: 1)
        func arc(_ start: CGFloat, _ end: CGFloat, _ color: NSColor) {
            let ring = NSBezierPath()
            ring.appendArc(
                withCenter: NSPoint(x: 512, y: 492), radius: 271,
                startAngle: start, endAngle: end, clockwise: true)
            ring.lineCapStyle = .round
            ring.lineWidth = 63
            color.setStroke()
            ring.stroke()
        }
        arc(223, 65, aqua)
        arc(42, -43, .white.withAlphaComponent(0.28))
        let bolt = NSBezierPath()
        bolt.move(to: NSPoint(x: 569, y: 660))
        for (x, y) in [(369, 442), (498, 442), (452, 262), (657, 504), (528, 504)] {
            bolt.line(to: NSPoint(x: x, y: y))
        }
        bolt.close()
        NSColor.white.set()
        bolt.lineWidth = 25
        bolt.lineJoinStyle = .round
        bolt.fill()
        bolt.stroke()
        NSGraphicsContext.restoreGraphicsState()
        let name = "icon_\(base)x\(base)" + (scale == 2 ? "@2x" : "") + ".png"
        try rep.representation(using: .png, properties: [:])!.write(to: output.appendingPathComponent(name))
    }
}
