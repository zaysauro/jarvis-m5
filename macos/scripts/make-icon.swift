// Renders the JARVIS M5 app icon (glowing orb on a dark rounded square) into an .iconset.
// Usage: swift scripts/make-icon.swift <output.iconset>
import AppKit

func render(_ px: Int) -> Data {
    let s = CGFloat(px)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext
    let inset = s * 0.1, rect = CGRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset)
    let tile = CGPath(roundedRect: rect, cornerWidth: rect.width * 0.225, cornerHeight: rect.width * 0.225, transform: nil)
    // Background gradient
    ctx.saveGState(); ctx.addPath(tile); ctx.clip()
    let bg = CGGradient(colorsSpace: nil, colors: [CGColor(red: 0.03, green: 0.06, blue: 0.12, alpha: 1),
                                                    CGColor(red: 0.01, green: 0.02, blue: 0.05, alpha: 1)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(bg, start: CGPoint(x: 0, y: s), end: .zero, options: [])
    let c = CGPoint(x: s / 2, y: s / 2), r = rect.width * 0.3
    // Glow
    let glow = CGGradient(colorsSpace: nil, colors: [CGColor(red: 0.2, green: 0.85, blue: 1, alpha: 0.55),
                                                      CGColor(red: 0.1, green: 0.5, blue: 1, alpha: 0)] as CFArray, locations: [0, 1])!
    ctx.drawRadialGradient(glow, startCenter: c, startRadius: r * 0.2, endCenter: c, endRadius: r * 1.9, options: [])
    // Rings
    for (i, f) in [1.0, 0.78, 0.56].enumerated() {
        ctx.setStrokeColor(CGColor(red: 0.45, green: 0.9, blue: 1, alpha: 0.95 - Double(i) * 0.2))
        ctx.setLineWidth(max(1, s * (0.022 - CGFloat(i) * 0.005)))
        let rr = r * f
        ctx.addArc(center: c, radius: rr, startAngle: CGFloat(i) * 0.9, endAngle: CGFloat(i) * 0.9 + .pi * 1.55, clockwise: false)
        ctx.strokePath()
    }
    // Core
    let core = CGGradient(colorsSpace: nil, colors: [CGColor(red: 0.95, green: 1, blue: 1, alpha: 1),
                                                      CGColor(red: 0.3, green: 0.85, blue: 1, alpha: 1),
                                                      CGColor(red: 0.1, green: 0.45, blue: 0.95, alpha: 0)] as CFArray, locations: [0, 0.45, 1])!
    ctx.drawRadialGradient(core, startCenter: c, startRadius: 0, endCenter: c, endRadius: r * 0.42, options: [])
    ctx.restoreGState()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let out = URL(fileURLWithPath: CommandLine.arguments[1])
try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
for (name, px) in [("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64), ("128x128", 128),
                   ("128x128@2x", 256), ("256x256", 256), ("256x256@2x", 512), ("512x512", 512), ("512x512@2x", 1024)] {
    try! render(px).write(to: out.appendingPathComponent("icon_\(name).png"))
}
