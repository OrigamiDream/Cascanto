import AppKit
import CoreText

/// The handles move in output frames. Only the player and the MIDI renderer
/// need song seconds, which can run faster or slower than the movie.
struct ShortsClip: Equatable, Sendable {
    static let maximumSeconds = 30
    let fps: Int
    let rate: Double
    let totalFrames: Int
    private(set) var start: Int
    private(set) var end: Int
    var fadeIn = 0.0
    var fadeOut = 0.0

    init(duration: Double, rate: Double, fps: Int, position: Double = 0) {
        self.rate = rate
        self.fps = fps
        totalFrames = max(1, Int((duration / rate * Double(fps)).rounded(.down)))
        let initial = Int((position / rate * Double(fps)).rounded())
        start = initial < totalFrames ? max(0, initial) : 0
        end = min(totalFrames, start + Self.maximumSeconds * fps)
    }

    var frameCount: Int { end - start }
    var duration: Double { seconds(frameCount) }
    func seconds(_ frame: Int) -> Double { Double(frame) / Double(fps) }
    var songStart: Double { seconds(start) * rate }
    var songEnd: Double { seconds(end) * rate }
    var lastFrameTime: Double { seconds(end - 1) * rate }

    mutating func moveStart(to frame: Int) {
        let previousLength = frameCount
        start = max(0, min(frame, totalFrames - 1))
        if start >= end { end = min(totalFrames, start + previousLength) }
        end = min(end, start + Self.maximumSeconds * fps)
    }

    mutating func moveEnd(to frame: Int) {
        end = min(totalFrames, start + Self.maximumSeconds * fps, max(start + 1, frame))
    }

    mutating func slide(to frame: Int) {
        let length = frameCount
        start = max(0, min(frame, totalFrames - length))
        end = start + length
    }
}

struct ShortsDesign: Equatable, Sendable {
    static let width = 1080, height = 1920
    let performance: CGSize
    var title: String
    var subtitle = ""
    var font = ""

    init(video: MovieSettings, title: String) {
        self.title = title
        // Leave space for both captions even for a custom portrait source.
        let maxHeight = Double(Self.height) * 0.7
        let scale = min(Double(Self.width) / Double(video.width), maxHeight / Double(video.height))
        performance = CGSize(
            width: (Double(video.width) * scale / 2).rounded() * 2,
            height: (Double(video.height) * scale / 2).rounded() * 2)
    }

    var inset: CGPoint {
        CGPoint(x: (CGFloat(Self.width) - performance.width) / 2, y: (CGFloat(Self.height) - performance.height) / 2)
    }

    /// Render once per design change. Preview and export use the same pixels,
    /// including line breaking and fallback fonts for non-Latin text.
    func artwork() throws -> CGImage {
        let width = Self.width
        let height = Self.height
        guard
            let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { throw GPUError(message: "Couldn’t create the Shorts canvas.") }
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let box = CGRect(x: 64, y: 48, width: width - 128, height: Int(inset.y) - 96)
        draw(title, in: box.offsetBy(dx: 0, dy: CGFloat(height) - inset.y), size: 84, weight: .bold, on: context)
        draw(subtitle, in: box, size: 58, weight: .medium, on: context)
        guard let image = context.makeImage() else { throw GPUError(message: "Couldn’t draw the Shorts captions.") }
        return image
    }

    private func draw(
        _ text: String, in box: CGRect, size: CGFloat, weight: NSFont.Weight, on context: CGContext
    ) {
        guard !text.isEmpty else { return }
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        var size = size
        while true {
            let face = NSFont(name: font, size: size) ?? NSFont.systemFont(ofSize: size, weight: weight)
            let string = NSAttributedString(
                string: text, attributes: [.font: face, .foregroundColor: NSColor.white, .paragraphStyle: paragraph])
            let typesetter = CTFramesetterCreateWithAttributedString(string)
            let range = CFRange(location: 0, length: 0)
            let fit = CTFramesetterSuggestFrameSizeWithConstraints(
                typesetter, range, nil, CGSize(width: box.width, height: .greatestFiniteMagnitude), nil)
            if fit.height <= box.height || size <= 12 {
                let height = min(box.height, ceil(fit.height) + 2)
                let bounds = CGRect(x: box.minX, y: box.midY - height / 2, width: box.width, height: height)
                let frame = CTFramesetterCreateFrame(typesetter, range, CGPath(rect: bounds, transform: nil), nil)
                context.saveGState()
                context.clip(to: box)
                CTFrameDraw(frame, context)
                context.restoreGState()
                return
            }
            size = max(12, floor(size * 0.9))
        }
    }
}

struct ShortsMovie: Sendable {
    let clip: ShortsClip
    let design: ShortsDesign
}
