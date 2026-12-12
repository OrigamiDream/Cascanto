import AppKit

let target = URL(fileURLWithPath: CommandLine.arguments[1])
for n in [16, 32, 128, 256, 512] {
    for density in 1...2 {
        let size = n * density
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)!
        let ctx = NSGraphicsContext.current!.cgContext
        ctx.scaleBy(x: Double(size) / 1024, y: Double(size) / 1024)
        func box(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ r: Double) -> NSBezierPath {
            NSBezierPath(roundedRect: NSRect(x: x, y: y, width: w, height: h), xRadius: r, yRadius: r)
        }
        func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> NSColor {
            NSColor(srgbRed: r, green: g, blue: b, alpha: 1)
        }
        let base = box(98, 98, 828, 828, 188)
        ctx.setShadow(
            offset: CGSize(width: 0, height: -9), blur: 16, color: NSColor.black.withAlphaComponent(0.38).cgColor)
        rgb(0.08, 0.04, 0.16).setFill()
        base.fill()
        ctx.setShadow(offset: .zero, blur: 0, color: nil)
        base.addClip()
        NSGradient(starting: rgb(0.27, 0.14, 0.50), ending: rgb(0.027, 0.018, 0.07))!.draw(in: base, angle: -80)
        let colors = [rgb(0.59, 0.39, 1), rgb(0.94, 0.48, 0.97), rgb(0.49, 0.81, 1)]
        for (i, rect) in [
            (0, [245, 487, 94, 230]), (1, [466, 431, 94, 176]), (1, [466, 646, 94, 176]), (2, [686, 554, 94, 200]),
        ] {
            let p = box(Double(rect[0]), Double(rect[1]), Double(rect[2]), Double(rect[3]), 35)
            ctx.setShadow(offset: .zero, blur: 45, color: colors[i].cgColor)
            colors[i].setFill()
            p.fill()
            ctx.setShadow(offset: .zero, blur: 0, color: nil)
            NSGradient(starting: colors[i], ending: .white)!.draw(in: p, angle: 112)
        }
        for k in 0..<7 {
            let x = Double(130 + k * 110)
            NSGradient(starting: rgb(0.68, 0.65, 0.86), ending: .white)!.draw(in: box(x, 71, 104, 326, 14), angle: 90)
        }
        for k in [1, 2, 4, 5, 6] {
            rgb(0.055, 0.028, 0.13).setFill()
            box(Double(91 + k * 110), 227, 72, 184, 14).fill()
        }
        NSGraphicsContext.current = nil
        try rep.representation(using: .png, properties: [:])!.write(
            to: target.appendingPathComponent("icon_\(n)x\(n)\(density == 2 ? "@2x":"").png"))
    }
}
