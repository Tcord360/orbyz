import AppKit

/// The logo and the menu bar icon, both drawn from the orb.
enum Icons {
    /// A rippling ring with a little spray: the orb's outline, bold enough for the menu bar. macOS colours it to match.
    static func menuBar() -> NSImage {
        let img = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            NSColor.black.set()
            let c = 9.0
            func at(_ a: Double, _ r: Double) -> NSPoint { NSPoint(x: c + cos(a) * r, y: c + sin(a) * r) }
            func dot(_ p: NSPoint, _ d: Double) { NSBezierPath(ovalIn: NSRect(x: p.x - d / 2, y: p.y - d / 2, width: d, height: d)).fill() }
            // Nearly round, with a fine ripple: heavier at the bottom, like the light on the orb.
            func edge(_ a: Double) -> Double { 6.1 + 0.20 * sin(4 * a + 0.6) + 0.17 * sin(7 * a + 2.1) }
            let ring = NSBezierPath(), n = 180
            for side in [1.0, -1.0] {
                for i in 0...n {
                    let a = side * Double(i) / Double(n) * 2 * .pi
                    let half: Double = 0.68 - 0.24 * sin(a + 0.5)
                    let p = at(a, edge(a) + side * half)
                    i == 0 ? ring.move(to: p) : ring.line(to: p)
                }
                ring.close()
            }
            ring.fill()
            let spray: [(Double, Double, Double)] = [(0.35, 8.2, 1.0), (0.95, 8.5, 0.8), (2.2, 8.3, 1.1), (2.75, 8.4, 0.75),
                                                     (3.75, 8.4, 1.0), (4.4, 8.4, 0.8), (5.35, 8.4, 1.1)]
            for (a, r, d) in spray { dot(at(a, r), d) }
            return true
        }
        img.isTemplate = true
        img.accessibilityDescription = "Orbyz"
        return img
    }

    /// One size of the app icon. Small sizes get fewer, bigger dots, or the orb would turn into grey haze.
    static func app(_ px: Int, _ orb: OrbRenderer) -> NSBitmapImageRep {
        let tile = Double(px) * 824 / 1024, side = max(512, Int(tile.rounded()))
        orb.mono = 1
        let detail = min(1, Double(px) / 512)
        orb.fixedCount = px >= 512 ? 20000 : px >= 128 ? 9000 : px >= 64 ? 3600 : 1500
        orb.weight = Float(1 + 3.6 * pow(1 - detail, 3))
        let still = orb.still(size: side, at: 4, energy: 0.35)!.0
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                   isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        let ctx = NSGraphicsContext(bitmapImageRep: rep)!; NSGraphicsContext.current = ctx
        ctx.imageInterpolation = .high
        let r = NSRect(x: (Double(px) - tile) / 2, y: (Double(px) - tile) / 2, width: tile, height: tile)
        NSBezierPath(roundedRect: r, xRadius: tile * 0.2257, yRadius: tile * 0.2257).addClip()
        NSGradient(starting: NSColor(white: 0.09, alpha: 1), ending: .black)!.draw(in: r, angle: -90)
        ctx.compositingOperation = .plusLighter
        let zoom = tile * (px < 64 ? 1.12 : 1.02)
        // Shrinking dims fine dots, so small sizes are laid over themselves to win that light back.
        for _ in 0..<(px < 64 ? 4 : px <= 64 ? 3 : 2) { NSImage(cgImage: still, size: .zero).draw(in: NSRect(x: (Double(px) - zoom) / 2, y: (Double(px) - zoom) / 2, width: zoom, height: zoom), from: .zero, operation: .plusLighter, fraction: 1) }
        NSGraphicsContext.restoreGraphicsState()
        return rep
    }

    static func write(iconset dir: String) throws {
        guard let orb = OrbRenderer.make() else { throw ControlError("No graphics processor") }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        for pt in [16, 32, 128, 256, 512] {
            for scale in [1, 2] {
                let png = app(pt * scale, orb).representation(using: .png, properties: [:])!
                try png.write(to: URL(fileURLWithPath: "\(dir)/icon_\(pt)x\(pt)\(scale == 2 ? "@2x" : "").png"))
            }
        }
    }

    /// Everything side by side, at real size and enlarged.
    static func sheet(to file: String) throws {
        guard let orb = OrbRenderer.make() else { throw ControlError("No graphics processor") }
        let W = 1240, H = 700
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: W, pixelsHigh: H, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor(white: 0.62, alpha: 1).setFill(); NSRect(x: 0, y: 0, width: W, height: H).fill()
        func show(_ s: Int, _ x: Double, _ y: Double) {
            app(s, orb).draw(in: NSRect(x: x, y: y, width: Double(s), height: Double(s)), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        show(512, 10, 180)
        var x = 540.0
        for s in [256, 128, 64, 32, 16] { show(s, x, 430); x += Double(s) + 16 }
        for (row, dark) in [(0, false), (1, true)] {
            let y = row == 0 ? 220.0 : 20.0
            (dark ? NSColor(white: 0.12, alpha: 1) : NSColor(white: 0.95, alpha: 1)).setFill(); NSRect(x: 540, y: y, width: 690, height: 190).fill()
            for s in 0..<1 {
                let m = menuBar()
                let tinted = NSImage(size: m.size, flipped: false) { r in m.draw(in: r); (dark ? NSColor.white : .black).set(); r.fill(using: .sourceAtop); return true }
                tinted.draw(in: NSRect(x: 555 + Double(s) * 228, y: y + 22, width: 144, height: 144))
                tinted.draw(in: NSRect(x: 712 + Double(s) * 228, y: y + 76, width: 36, height: 36)) // real size on a Retina screen
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: file))
    }
}
