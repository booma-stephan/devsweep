// Draws the DevSweep app icon and writes Resources/AppIcon.icns.
// Usage: swift scripts/make-icon.swift [preview.png]
// With a path, it only writes a 1024 px preview there.
import AppKit

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(
        srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
        green: CGFloat((hex >> 8) & 0xFF) / 255,
        blue: CGFloat(hex & 0xFF) / 255,
        alpha: alpha
    )
}

/// Four-pointed sparkle centred on `c`.
func sparkle(_ c: CGPoint, _ r: CGFloat) -> NSBezierPath {
    let path = NSBezierPath()
    let w = r * 0.28
    path.move(to: CGPoint(x: c.x, y: c.y + r))
    path.curve(to: CGPoint(x: c.x + r, y: c.y), controlPoint1: CGPoint(x: c.x + w, y: c.y + w), controlPoint2: CGPoint(x: c.x + w, y: c.y + w))
    path.curve(to: CGPoint(x: c.x, y: c.y - r), controlPoint1: CGPoint(x: c.x + w, y: c.y - w), controlPoint2: CGPoint(x: c.x + w, y: c.y - w))
    path.curve(to: CGPoint(x: c.x - r, y: c.y), controlPoint1: CGPoint(x: c.x - w, y: c.y - w), controlPoint2: CGPoint(x: c.x - w, y: c.y - w))
    path.curve(to: CGPoint(x: c.x, y: c.y + r), controlPoint1: CGPoint(x: c.x - w, y: c.y + w), controlPoint2: CGPoint(x: c.x - w, y: c.y + w))
    path.close()
    return path
}

/// Draws the icon into a 1024 × 1024 canvas (origin bottom left).
func drawIcon() {
    // Background: macOS icon grid, 824 pt rounded square with a soft shadow.
    let tile = NSRect(x: 100, y: 100, width: 824, height: 824)
    let tilePath = NSBezierPath(roundedRect: tile, xRadius: 185, yRadius: 185)
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = color(0x000000, 0.28)
    shadow.shadowBlurRadius = 28
    shadow.shadowOffset = NSSize(width: 0, height: -12)
    shadow.set()
    color(0x2B5BE0).setFill()
    tilePath.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(colors: [color(0x38C9DC), color(0x2F7BEA), color(0x3A3FD6)], atLocations: [0, 0.55, 1], colorSpace: .sRGB)!
        .draw(in: tilePath, angle: -90)

    // Soft highlight in the upper half.
    NSGraphicsContext.saveGraphicsState()
    tilePath.addClip()
    NSGradient(colors: [color(0xFFFFFF, 0.18), color(0xFFFFFF, 0)])!
        .draw(in: NSRect(x: 100, y: 512, width: 824, height: 412), angle: -90)
    NSGraphicsContext.restoreGraphicsState()

    // The drive.
    let drive = NSRect(x: 252, y: 236, width: 520, height: 196)
    let drivePath = NSBezierPath(roundedRect: drive, xRadius: 56, yRadius: 56)
    NSGraphicsContext.saveGraphicsState()
    let driveShadow = NSShadow()
    driveShadow.shadowColor = color(0x0B1E6B, 0.35)
    driveShadow.shadowBlurRadius = 24
    driveShadow.shadowOffset = NSSize(width: 0, height: -10)
    driveShadow.set()
    color(0xFFFFFF).setFill()
    drivePath.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(colors: [color(0xFFFFFF), color(0xE3EBF8)])!.draw(in: drivePath, angle: -90)

    // Vent line and status light.
    color(0xC3D1EA).setFill()
    NSBezierPath(roundedRect: NSRect(x: 308, y: 324, width: 190, height: 22), xRadius: 11, yRadius: 11).fill()
    color(0x22C58B).setFill()
    NSBezierPath(ovalIn: NSRect(x: 668, y: 312, width: 46, height: 46)).fill()

    // The sweep: two strokes rising from the drive to the upper right.
    func stroke(_ from: CGPoint, _ c1: CGPoint, _ c2: CGPoint, _ to: CGPoint, width: CGFloat, alpha: CGFloat) {
        let path = NSBezierPath()
        path.move(to: from)
        path.curve(to: to, controlPoint1: c1, controlPoint2: c2)
        path.lineWidth = width
        path.lineCapStyle = .round
        color(0xFFFFFF, alpha).setStroke()
        path.stroke()
    }
    stroke(CGPoint(x: 268, y: 520), CGPoint(x: 360, y: 640), CGPoint(x: 560, y: 690), CGPoint(x: 712, y: 640), width: 46, alpha: 1)
    stroke(CGPoint(x: 330, y: 488), CGPoint(x: 410, y: 570), CGPoint(x: 540, y: 600), CGPoint(x: 640, y: 572), width: 30, alpha: 0.6)

    // Sparkles: clean.
    color(0xFFFFFF).setFill()
    sparkle(CGPoint(x: 770, y: 742), 62).fill()
    color(0xFFFFFF, 0.85).setFill()
    sparkle(CGPoint(x: 812, y: 612), 30).fill()
}

func render(size: Int) -> Data {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0
    )!
    rep.size = NSSize(width: size, height: size)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let scale = CGFloat(size) / 1024
    NSGraphicsContext.current?.cgContext.scaleBy(x: scale, y: scale)
    drawIcon()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let args = CommandLine.arguments
if args.count > 1 {
    try render(size: 1024).write(to: URL(fileURLWithPath: args[1]))
    exit(0)
}

let fm = FileManager.default
let iconset = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("AppIcon-\(UUID().uuidString).iconset")
try fm.createDirectory(at: iconset, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: iconset) }
for base in [16, 32, 128, 256, 512] {
    try render(size: base).write(to: iconset.appendingPathComponent("icon_\(base)x\(base).png"))
    try render(size: base * 2).write(to: iconset.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconset.path, "-o", "Resources/AppIcon.icns"]
try iconutil.run()
iconutil.waitUntilExit()
print(iconutil.terminationStatus == 0 ? "Wrote Resources/AppIcon.icns" : "iconutil failed")
