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

    struct Fades: Equatable, Sendable {
        var fadeIn = 1.5
        var fadeOut = 1.5

        mutating func limit(to duration: Double) {
            fadeIn = min(fadeIn, duration)
            fadeOut = min(fadeOut, duration)
        }
    }

    var audio = Fades()
    var audioChannels = AudioChannels.stereo
    var video = Fades()

    init(duration: Double, rate: Double, fps: Int, position: Double = 0) {
        self.rate = rate
        self.fps = fps
        totalFrames = max(1, Int((duration / rate * Double(fps)).rounded(.down)))
        let initial = Int((position / rate * Double(fps)).rounded())
        start = initial < totalFrames ? max(0, initial) : 0
        end = min(totalFrames, start + Self.maximumSeconds * fps)
        limitFades()
    }

    private mutating func limitFades() {
        audio.limit(to: duration)
        video.limit(to: duration)
    }

    var frameCount: Int { end - start }
    var duration: Double { seconds(frameCount) }
    func seconds(_ frame: Int) -> Double { Double(frame) / Double(fps) }
    var songStart: Double { seconds(start) * rate }
    var songEnd: Double { seconds(end) * rate }
    var lastFrameTime: Double { seconds(end - 1) * rate }

    /// The first and last frame are the black endpoints. Shorten overlapping
    /// ramps proportionally so even a very short video reaches full brightness.
    func videoOpacity(at elapsed: Double) -> Double {
        guard frameCount > 1 else { return 1 }
        let last = seconds(frameCount - 1)
        var leading = min(last, video.fadeIn)
        var trailing = min(last, video.fadeOut)
        if leading > 0 && trailing > 0 && leading + trailing > last {
            guard frameCount > 2 else { return 1 }
            let peak = (Double(frameCount - 1) * leading / (leading + trailing)).rounded()
            leading = seconds(max(1, min(frameCount - 2, Int(peak))))
            trailing = last - leading
        }
        if leading > 0 && elapsed < leading {
            return 1 - VideoFade(start: 0, duration: leading).opacity(at: elapsed)
        }
        if trailing > 0 {
            return VideoFade(start: last - trailing, duration: trailing).opacity(at: elapsed)
        }
        return 1
    }

    mutating func moveStart(to frame: Int) {
        let previousLength = frameCount
        start = max(0, min(frame, totalFrames - 1))
        if start >= end { end = min(totalFrames, start + previousLength) }
        end = min(end, start + Self.maximumSeconds * fps)
        limitFades()
    }

    mutating func moveEnd(to frame: Int) {
        end = min(totalFrames, start + Self.maximumSeconds * fps, max(start + 1, frame))
        limitFades()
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
    var weight = Weight.automatic

    enum Weight: String, CaseIterable, Sendable {
        case automatic = "Automatic"
        case ultraLight = "Ultra Light"
        case thin = "Thin"
        case light = "Light"
        case regular = "Regular"
        case medium = "Medium"
        case semibold = "Semibold"
        case bold = "Bold"
        case heavy = "Heavy"
        case black = "Black"

        var value: NSFont.Weight? {
            switch self {
            case .automatic: nil
            case .ultraLight: .ultraLight
            case .thin: .thin
            case .light: .light
            case .regular: .regular
            case .medium: .medium
            case .semibold: .semibold
            case .bold: .bold
            case .heavy: .heavy
            case .black: .black
            }
        }
    }

    func captionFont(size: CGFloat, defaultWeight: NSFont.Weight) -> NSFont {
        let weight = weight.value ?? defaultWeight
        if !font.isEmpty {
            // Resolve the nearest installed face in the chosen family.
            let descriptor = NSFontDescriptor(fontAttributes: [
                .family: font, .traits: [NSFontDescriptor.TraitKey.weight: weight.rawValue],
            ])
            if let face = NSFont(descriptor: descriptor, size: size) { return face }
        }
        return NSFont.systemFont(ofSize: size, weight: weight)
    }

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
            let face = captionFont(size: size, defaultWeight: weight)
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
