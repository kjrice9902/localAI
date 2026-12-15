// Local AI app icon generator. Created by Claude (Anthropic).
// Draws the app's clay four-point sparkle on a warm charcoal rounded square and writes a
// 1024x1024 PNG:   swiftc icon.swift -o icongen && ./icongen icon_1024.png
import AppKit

let px = 1024
let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon_1024.png"

func c(_ hex: UInt32, _ a: CGFloat = 1) -> NSColor {
    NSColor(deviceRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
            blue: CGFloat(hex & 0xff) / 255, alpha: a)
}

guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { fputs("couldn't make the drawing surface\n", stderr); exit(1) }
rep.size = NSSize(width: px, height: px)
NSGraphicsContext.saveGraphicsState()
guard let gctx = NSGraphicsContext(bitmapImageRep: rep) else { fputs("couldn't start drawing\n", stderr); exit(1) }
NSGraphicsContext.current = gctx
let cg = gctx.cgContext
cg.clear(CGRect(x: 0, y: 0, width: px, height: px))

// Rounded square on the standard macOS icon grid (824 of 1024, ~22% corners).
let bgRect = NSRect(x: 100, y: 100, width: 824, height: 824)
let bgPath = NSBezierPath(roundedRect: bgRect, xRadius: 184, yRadius: 184)
cg.saveGState()
cg.setShadow(offset: CGSize(width: 0, height: -10), blur: 36,
             color: NSColor.black.withAlphaComponent(0.35).cgColor)
c(0x262624).setFill(); bgPath.fill()
cg.restoreGState()

// Warm charcoal, a touch lighter at the top (the app's "Calm" look).
cg.saveGState()
bgPath.addClip()
NSGradient(colors: [c(0x34332f), c(0x1f1e1d)])!.draw(in: bgRect, angle: -90)
cg.restoreGState()
// A hairline inner edge so it reads on dark Docks too.
c(0xffffff, 0.06).setStroke()
let edge = NSBezierPath(roundedRect: bgRect.insetBy(dx: 1.5, dy: 1.5), xRadius: 182, yRadius: 182)
edge.lineWidth = 3; edge.stroke()

// The sparkle: an original four-point mark (the same shape as the in-app logo),
// drawn from a 24-unit design centered on the icon.
let s: CGFloat = 25.5, ox: CGFloat = 512 - 12 * s, oy: CGFloat = 512 - 12 * s
func P(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: ox + x * s, y: oy + y * s) }
let star = NSBezierPath()
star.move(to: P(12, 1.5))
star.curve(to: P(22.5, 12), controlPoint1: P(12.7, 7.2), controlPoint2: P(16.8, 11.3))
star.curve(to: P(12, 22.5), controlPoint1: P(16.8, 12.7), controlPoint2: P(12.7, 16.8))
star.curve(to: P(1.5, 12), controlPoint1: P(11.3, 16.8), controlPoint2: P(7.2, 12.7))
star.curve(to: P(12, 1.5), controlPoint1: P(7.2, 11.3), controlPoint2: P(11.3, 7.2))
star.close()
// a faint warm glow behind it
cg.saveGState()
bgPath.addClip()
NSGradient(colors: [c(0xd97757, 0.22), c(0xd97757, 0)])!
    .draw(fromCenter: NSPoint(x: 512, y: 512), radius: 0, toCenter: NSPoint(x: 512, y: 512), radius: 330, options: [])
cg.restoreGState()
cg.saveGState()
star.addClip()
NSGradient(colors: [c(0xe8957a), c(0xc2603c)])!.draw(in: star.bounds, angle: -90)
cg.restoreGState()

NSGraphicsContext.restoreGraphicsState()
guard let png = rep.representation(using: .png, properties: [:]) else { fputs("couldn't make the PNG\n", stderr); exit(1) }
do { try png.write(to: URL(fileURLWithPath: out)) } catch { fputs("couldn't write \(out): \(error.localizedDescription)\n", stderr); exit(1) }
print("wrote \(out)")
