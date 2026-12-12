import AppKit

// The window and icon centers are set in settings.py. Finder draws the two
// draggable icons and their labels. All other artwork is rendered here.
let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let bounds = NSRect(x: 0, y: 0, width: 640, height: 420)

func color(_ hex: Int, alpha: CGFloat = 1) -> NSColor {
    NSColor(
        srgbRed: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
        blue: CGFloat(hex & 255) / 255, alpha: alpha)
}

func label(_ text: String, y: CGFloat, size: CGFloat, weight: NSFont.Weight, ink: Int) {
    let font = NSFont.systemFont(ofSize: size, weight: weight)
    let line = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color(ink)])
    line.draw(at: NSPoint(x: ((bounds.width - line.size().width) / 2).rounded(), y: y))
}

func drawBackground() {
    NSGradient(colors: [color(0xf1edff), color(0xfbfaff), color(0xe8f5ff)])!.draw(in: bounds, angle: -16)
    // Finder includes the title bar in the window height. Extend the white
    // keys below the visible edge to accommodate different title bar sizes.
    NSGraphicsContext.current!.cgContext.translateBy(x: 0, y: 30)
    // Falling notes dissolve into the keys, framing the installer.
    for (x, y, length, ink) in [
        (23, 236, 130, 0xa888fa), (54, 325, 94, 0xbf85ed), (85, 294, 60, 0x9b95f9),
        (23, 118, 103, 0xcc95f3), (54, 40, 114, 0xa685ee), (85, 45, 40, 0xa59bfd),
        (555, 315, 100, 0x97a6fa), (586, 263, 84, 0x91c6fb), (617, 152, 134, 0x73c5f8),
        (555, 47, 65, 0x96a8fa), (586, 79, 88, 0x84d3f5), (617, 35, 101, 0x92b0ff),
    ] {
        let rect = NSRect(x: x - 10, y: y, width: 20, height: length)
        let bar = NSBezierPath(roundedRect: rect, xRadius: 10, yRadius: 10)
        NSGradient(starting: color(ink, alpha: 0.32), ending: color(ink, alpha: 0.06))!.draw(in: bar, angle: 90)
    }
    label("Install Cascanto", y: 321, size: 29, weight: .bold, ink: 0x281d50)
    label("Drag Cascanto to the Applications folder.", y: 294, size: 15, weight: .regular, ink: 0x544e70)

    let arrow = NSBezierPath()
    arrow.move(to: NSPoint(x: 278, y: 208))
    arrow.line(to: NSPoint(x: 360, y: 208))
    arrow.move(to: NSPoint(x: 342, y: 226))
    arrow.line(to: NSPoint(x: 360, y: 208))
    arrow.line(to: NSPoint(x: 342, y: 190))
    arrow.lineCapStyle = .round
    arrow.lineJoinStyle = .round
    arrow.lineWidth = 5.5
    color(0x8052dc).setStroke()
    arrow.stroke()

    // Three octaves. A narrow strike line uses the app icon's palette.
    let width = bounds.width / 21
    color(0xc7c4da).setFill()
    NSRect(x: 0, y: -30, width: bounds.width, height: 90).fill()
    for i in 0..<21 {
        let key = NSRect(x: width * CGFloat(i) + 0.55, y: -30, width: width - 1.1, height: 90)
        let tint = [1: 0xe7daff, 5: 0xf6d5fb, 12: 0xe3ddff, 17: 0xd1ebff][i] ?? 0xffffff
        NSGradient(starting: color(tint), ending: color(0xf1f0fc))!.draw(in: key, angle: 90)
    }
    for i in 1..<21 where [1, 2, 4, 5, 6].contains(i % 7) {
        let rect = NSRect(x: width * CGFloat(i) - 9, y: 24, width: 18, height: 40)
        let key = NSBezierPath(roundedRect: rect, xRadius: 3, yRadius: 3)
        NSGradient(starting: color(0x433959), ending: color(0x201939))!.draw(in: key, angle: 90)
    }
    NSGradient(colors: [color(0x945eff), color(0xe78cec), color(0x61bdfb)])!.draw(
        in: NSRect(x: 0, y: 60, width: bounds.width, height: 4), angle: 0)
}

for scale in 1...2 {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: 640 * scale, pixelsHigh: 420 * scale, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current!.cgContext.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
    drawBackground()
    NSGraphicsContext.current = nil
    let name = scale == 1 ? "Background.png" : "Background@2x.png"
    try rep.representation(using: .png, properties: [:])!.write(to: output.appendingPathComponent(name))
}
