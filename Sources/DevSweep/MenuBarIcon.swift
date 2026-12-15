import AppKit

/// The menu bar icon: a drive with a sweep and a sparkle, matching the app icon.
/// It's a template image, so macOS tints it for light and dark menu bars.
/// When disk space is low, the drive is drawn solid ("full") and the sparkle goes.
enum MenuBarIcon {
    static let normal = make(low: false)
    static let low = make(low: true)

    static func make(low: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: 20, height: 16), flipped: false) { _ in
            NSColor.black.set()

            let drive = NSBezierPath(roundedRect: NSRect(x: 1.5, y: 1.25, width: 17, height: 6.75), xRadius: 2.6, yRadius: 2.6)
            if low {
                drive.fill()
                // Punch the status light and vent line out of the solid drive.
                NSGraphicsContext.current?.compositingOperation = .destinationOut
                NSBezierPath(ovalIn: NSRect(x: 13.6, y: 3.5, width: 2.4, height: 2.4)).fill()
                NSBezierPath(roundedRect: NSRect(x: 4, y: 4.1, width: 5.5, height: 1.3), xRadius: 0.65, yRadius: 0.65).fill()
                NSGraphicsContext.current?.compositingOperation = .sourceOver
            } else {
                drive.lineWidth = 1.4
                drive.stroke()
                NSBezierPath(ovalIn: NSRect(x: 13.7, y: 3.6, width: 2.2, height: 2.2)).fill()
                NSBezierPath(roundedRect: NSRect(x: 4, y: 4.1, width: 5.5, height: 1.3), xRadius: 0.65, yRadius: 0.65).fill()
            }

            let sweep = NSBezierPath()
            sweep.move(to: NSPoint(x: 3, y: 10.2))
            sweep.curve(to: NSPoint(x: 13.2, y: 13.6), controlPoint1: NSPoint(x: 5, y: 13.6), controlPoint2: NSPoint(x: 9.5, y: 14.8))
            sweep.lineWidth = 1.6
            sweep.lineCapStyle = .round
            sweep.stroke()

            if !low {
                sparkle(center: NSPoint(x: 17, y: 13.2), radius: 2.6).fill()
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = low ? "DevSweep, disk space is low" : "DevSweep"
        return image
    }

    private static func sparkle(center c: NSPoint, radius r: CGFloat) -> NSBezierPath {
        let w = r * 0.28
        let path = NSBezierPath()
        path.move(to: NSPoint(x: c.x, y: c.y + r))
        path.curve(to: NSPoint(x: c.x + r, y: c.y), controlPoint1: NSPoint(x: c.x + w, y: c.y + w), controlPoint2: NSPoint(x: c.x + w, y: c.y + w))
        path.curve(to: NSPoint(x: c.x, y: c.y - r), controlPoint1: NSPoint(x: c.x + w, y: c.y - w), controlPoint2: NSPoint(x: c.x + w, y: c.y - w))
        path.curve(to: NSPoint(x: c.x - r, y: c.y), controlPoint1: NSPoint(x: c.x - w, y: c.y - w), controlPoint2: NSPoint(x: c.x - w, y: c.y - w))
        path.curve(to: NSPoint(x: c.x, y: c.y + r), controlPoint1: NSPoint(x: c.x - w, y: c.y + w), controlPoint2: NSPoint(x: c.x - w, y: c.y + w))
        path.close()
        return path
    }
}
