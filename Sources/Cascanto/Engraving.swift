import CoreText
import Foundation
import Synchronization

struct SystemKey: Hashable, Sendable {
    let id: UUID, first: Int, width: Int, height: Int, options: ScoreOptions
    func next() -> Self {
        Self(id: id, first: first + options.pageStride, width: width, height: height, options: options)
    }
}
struct InkHead: Sendable {
    let x: Double, y: Double, on: Int, off: Int, value: Int
    var alternation: Int?
    var small = false
}

/// The three Bravura heads, rasterized once per page at the same scale and
/// fractional pixel origins as the Core Text batch on the paper.
struct NoteheadMasks: Sendable {
    static let ink = 0.065
    private static let phases = 4, padding = 2
    private let glyphs: [CGGlyph], centers: [Double]
    private let cellWidth: Int, cellHeight: Int
    let width: Int, height: Int, pixels: Data

    init?(font: CTFont, scale: Double, includeSmall: Bool = false) {
        var codes: [UniChar] = [0xe0a2, 0xe0a3, 0xe0a4]
        if includeSmall { codes += codes }
        var glyphs = [CGGlyph](repeating: 0, count: codes.count)
        guard CTFontGetGlyphsForCharacters(font, codes, &glyphs, codes.count) else { return nil }
        self.glyphs = glyphs
        let bounds = glyphs.compactMap { CTFontCreatePathForGlyph(font, $0, nil)?.boundingBoxOfPath }
        guard bounds.count == glyphs.count else { return nil }
        centers = bounds.enumerated().map { $0.element.midX * scale * ($0.offset >= 3 ? 0.7 : 1) }
        let box = bounds.reduce(CGRect.null) { $0.union($1) }
        cellWidth = Int(ceil(box.maxX * scale)) + 2 * Self.padding
        cellHeight = 2 * (Int(ceil(max(-box.minY, box.maxY) * scale)) + Self.padding)
        let n = Self.phases
        width = cellWidth * n * glyphs.count
        height = cellHeight * n
        guard
            let ctx = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return nil }
        // Core Text smooths small light-on-dark glyphs differently. Use dark
        // ink on light paper here too, then invert the sample in Metal.
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(gray: 0, alpha: 1)
        ctx.scaleBy(x: scale, y: scale)
        ctx.setShouldSubpixelPositionFonts(true)
        var symbols = [CGGlyph]()
        var locations = [CGPoint]()
        for (index, glyph) in glyphs.enumerated() {
            for row in 0..<n {
                for col in 0..<n {
                    let x = Double((index * n + col) * cellWidth + Self.padding) + (Double(col) + 0.5) / Double(n)
                    let y = Double(row * cellHeight + cellHeight / 2) + (Double(row) + 0.5) / Double(n)
                    symbols.append(glyph)
                    locations.append(CGPoint(x: x / scale, y: (Double(height) - y) / scale))
                }
            }
        }
        let count = 3 * n * n
        CTFontDrawGlyphs(font, symbols, locations, count, ctx)
        if includeSmall {
            let small = CTFontCreateCopyWithAttributes(font, CTFontGetSize(font) * 0.7, nil, nil)
            CTFontDrawGlyphs(small, Array(symbols.dropFirst(count)), Array(locations.dropFirst(count)), count, ctx)
        }
        guard let bytes = ctx.data else { return nil }
        pixels = Data(bytes: bytes, count: width * height)
    }

    /// Quantize only the raster origin. Keep the exact attack coordinates for timing.
    func placement(_ head: InkHead, scale: Double) -> (glyph: CGGlyph, origin: CGPoint, rect: Vec, uv: Vec) {
        let index = (head.value == 1 ? 0 : head.value == 2 ? 1 : 2) + (head.small ? 3 : 0)
        let n = Double(Self.phases)
        let x = head.x * scale - centers[index]
        let y = head.y * scale
        let col = floor((x - floor(x)) * n)
        let row = floor((y - floor(y)) * n)
        let origin = CGPoint(x: floor(x) + (col + 0.5) / n, y: floor(y) + (row + 0.5) / n)
        let rect = Vec(
            Float(floor(x)) - Float(Self.padding), Float(floor(y)) - Float(cellHeight / 2),
            Float(cellWidth), Float(cellHeight))
        let u = Float(cellWidth) / Float(width)
        let v = Float(cellHeight) / Float(height)
        let uv = Vec(Float(Double(index) * n + col) * u, Float(row) * v, u, v)
        return (glyphs[index], origin, rect, uv)
    }
}

/// One layout for both staves. A plain measure boundary has no symbols.
/// The first boundary also includes the space for the brace and clefs.
private struct ScoreBoundary {
    typealias Symbol = (code: Int, x: Double, treble: Double, bass: Double)
    let tick: Int, width: Double
    let symbols: [Symbol]

    init(tick: Int, previous: Int, fifths: Int, meter: Meter?, headerKeys: Int? = nil, inset: Double = 0) {
        self.tick = tick
        var symbols = [Symbol]()
        let signWidth = 0.98
        var x = (headerKeys != nil ? 6.8 : 0.0) + inset
        func signs(_ k: Int, cancel: Bool) {
            let offsets = k > 0 ? [4, 1, 5, 2, -1, 3, 0] : [0, 3, -1, 2, -2, 1, -3]
            for i in 0..<abs(k) {
                if cancel && fifths.signum() == k.signum() && i < abs(fifths) { continue }
                let y = -Double(offsets[i]) / 2
                symbols.append((cancel ? 0xe261 : k > 0 ? 0xe262 : 0xe260, x, y, y + 1))
                x += signWidth
            }
        }
        if previous != fifths {
            if headerKeys == nil { x += 1 }
            signs(previous, cancel: true)
            signs(fifths, cancel: false)
        }
        if let meter {
            let digitsWide = Double(max(String(meter.count).count, String(meter.unit).count))
            x += 0.52 + digitsWide * 0.89
            for (n, y) in [(meter.count, -1.0), (meter.unit, 1.0)] {
                let digits = String(n).compactMap(\.wholeNumberValue)
                for (j, d) in digits.enumerated() {
                    let u = x + (Double(j) - Double(digits.count - 1) / 2) * 1.73
                    symbols.append((0xe080 + d, u, y, y))
                }
            }
            x += digitsWide * 0.89
        }
        // Keep the initial beat aligned across systems, even when the key changes.
        if let headerKeys { x += 0.55 + Double(headerKeys - abs(fifths)) * signWidth }
        width = x
        self.symbols = symbols
    }

    static func system(_ measures: ArraySlice<Measure>, song: Song, showKeys: Bool) -> [Self] {
        let maxKeys = showKeys ? song.keys.lazy.map { abs($0.fifths) }.max() ?? 0 : 0
        var result = [Self]()
        var previous = 0
        var meter: Meter?
        for bar in measures {
            let fifths = showKeys ? song.key(bar.start) : 0
            result.append(
                Self(
                    tick: bar.start, previous: previous, fifths: fifths, meter: meter == bar.meter ? nil : bar.meter,
                    headerKeys: result.isEmpty ? maxKeys : nil))
            meter = bar.meter
            previous = fifths
            guard showKeys else { continue }
            let start = song.keys.boundary { $0.tick > bar.start }
            for change in song.keys.dropFirst(start).prefix(while: { $0.tick < bar.end })
            where change.fifths != previous {
                result.append(Self(tick: change.tick, previous: previous, fifths: change.fifths, meter: nil))
                previous = change.fifths
            }
        }
        return result
    }
}

struct Anchor: Sendable {
    let tick: Int, x: Double, jump: Double
}

/// Bar lines and printed signature changes occupy paper but no musical time.
/// Cross each gap in one step, keeping the same slope between all boundaries.
struct ScoreAxis: Sendable {
    fileprivate static let boundaryGap = 5.25
    let anchors: [Anchor]
    let unitsPerTick: Double, gap: Double, leading: Double, width: Double, margin: Double
    var rightEdge: Double { width - margin }

    fileprivate init(
        measures: ArraySlice<Measure>, bars: Int, boundaries: [ScoreBoundary], pageWidth: Double, minimumWidth: Double
    ) {
        let first = measures.first!.start
        let last = measures.last!
        let ticks = last.end - last.start
        let span = last.end - first + (bars - measures.count) * ticks
        let padding = Self.boundaryGap
        let inset = padding * 0.56
        let gaps = bars + boundaries.count - measures.count
        let reserved = boundaries.reduce(0.0) { $0 + $1.width } + Double(gaps) * padding
        // Even an unusually dense sequence of changes must leave room for time to advance.
        let minimumContentWidth = max(minimumWidth, reserved + Double(bars) * 8)
        // Reserve both margins before fitting the staff so narrow views keep their minimum note spacing.
        let marginFraction = 0.01
        width = max(pageWidth, minimumContentWidth / (1 - 2 * marginFraction))
        margin = width * marginFraction
        let scale = (width - 2 * margin - reserved) / Double(span)
        unitsPerTick = scale
        gap = padding
        leading = inset
        var starts = [Anchor]()
        var offset = margin + inset + boundaries[0].width
        starts.append(Anchor(tick: first, x: offset, jump: 0))
        for boundary in boundaries.dropFirst() {
            let jump = padding + boundary.width
            offset += jump
            let x = offset + Double(boundary.tick - first) * scale
            starts.append(Anchor(tick: boundary.tick, x: x, jump: jump))
        }
        // At the end there is no next downbeat. Cross only the space up
        // to the barline so the playhead finishes on the printed rule.
        let closingGap = padding - inset
        let end = offset + Double(last.end - first) * scale + closingGap
        starts.append(Anchor(tick: last.end, x: end, jump: closingGap))
        anchors = starts
    }

    func barline(at tick: Int) -> Double {
        let anchor = anchors[anchors.boundary { $0.tick >= tick }]
        return anchor.x - anchor.jump + gap - leading
    }

    func x(_ tick: Double) -> Double {
        let end = anchors.boundary { Double($0.tick) > tick }
        if end == 0 { return anchors[0].x }
        let anchor = anchors[end - 1]
        return end == anchors.count ? anchor.x : anchor.x + (tick - Double(anchor.tick)) * unitsPerTick
    }
}

struct SystemImage: Sendable {
    let key: SystemKey
    let pixels: Data
    let scale: Double
    let masks: NoteheadMasks
    let heads: [InkHead]
    let axis: ScoreAxis
    var anchors: [Anchor] { axis.anchors }
    private let index: IntervalIndex<Int>
    init(key: SystemKey, pixels: Data, scale: Double, masks: NoteheadMasks, heads: [InkHead], axis: ScoreAxis) {
        self.key = key
        self.pixels = pixels
        self.scale = scale
        self.masks = masks
        self.heads = heads
        self.axis = axis
        index = IntervalIndex(heads, end: { $0.off })
    }
    func visitActive(at tick: Double, _ body: (InkHead) -> Void) {
        let at = Int(tick.rounded(.down))
        index.visit(
            heads, from: at, through: at, start: { $0.on }, end: { $0.off },
            { head in
                if let step = head.alternation, !((at - head.on) / step).isMultiple(of: 2) { return }
                body(head)
            })
    }
    func cursor(_ tick: Double) -> Double { axis.x(tick) }
}

protocol ScoreRendering: Sendable {
    func render(song: Song, key: SystemKey) throws -> SystemImage
}

struct Engraver: ScoreRendering {
    func render(song: Song, key: SystemKey) throws -> SystemImage {
        try Task.checkCancellation()
        guard song.measures.indices.contains(key.first), key.height > 0, key.width > 0, key.options.bars > 0,
            let canvas = Paper(key, song: song)
        else { throw CocoaError(.fileReadUnknown) }
        return try canvas.draw(song)
    }
}

/// The entire page uses staff spaces. A private bitmap and Core Text paths
/// live only on the rendering task, never on the display link.
private final class Paper {
    private let key: SystemKey, ctx: CGContext, font: CTFont
    private let masks: NoteheadMasks
    private let w: Double, h: Double, scale: Double, labelY: Double
    private let boundaries: [ScoreBoundary], axis: ScoreAxis
    private let signatures: [[ScoreBoundary]]
    private let isWritten: Bool
    private var staffCenters = [Double]()
    private var signatureSpaces = [Range<Double>]()
    private var glyphs = [Int: CGPath]()
    private var heads = [InkHead]()
    private var symbols = [CGGlyph](), locations = [CGPoint]()
    private var codes = [Int: CGGlyph]()
    init?(_ key: SystemKey, song: Song) {
        self.key = key
        let extent = song.extent
        let bars = key.options.bars
        let measures = song.measures[key.first..<min(key.first + bars, song.measures.count)]
        isWritten = song.written != nil
        if let score = song.written {
            let result = measures.indices.map { i in
                let first = i == key.first
                let meter = i == 0 || song.measures[i - 1].meter != measures[i].meter ? measures[i].meter : nil
                return score.staves.indices.map { staff in
                    let line = score.lines[i][staff]
                    let previous = first ? nil : score.lines[i - 1][staff]
                    return ScoreBoundary(
                        tick: measures[i].start, previous: previous?.fifths ?? 0,
                        fifths: line.fifths, meter: meter, headerKeys: first ? abs(line.fifths) : nil,
                        inset: first ? 7 : previous?.clef(at: measures[i].start - 1) != line.clef ? 4 : 0)
                }
            }
            signatures = result
            var changes = [ScoreBoundary]()
            for (j, i) in measures.indices.enumerated() {
                changes.append(result[j].max { $0.width < $1.width }!)
                let ticks = Set(score.lines[i].flatMap { $0.changes.map(\.tick) })
                for tick in ticks.sorted() where tick > measures[i].start && tick < measures[i].end {
                    changes.append(ScoreBoundary(tick: tick, previous: 0, fifths: 0, meter: nil, inset: 2.6))
                }
            }
            boundaries = changes
        } else {
            signatures = []
            boundaries = ScoreBoundary.system(measures, song: song, showKeys: key.options.useKeySignatures)
        }
        // Hold the staff scale fixed across page turns. Leave space for ledger lines,
        // stems and the tempo annotation even for the full 0...127 MIDI range.
        let excess = max(0, 21 - extent.lowerBound, extent.upperBound - 108)
        let vertical = (song.written.map { 28.0 + ($0.staffOffsets.last ?? 0) } ?? 50.0) + Double(excess) * 0.80
        // Keep enough room for a run of sixteenths even when clef changes
        // occupy much of the system. All beats still use one linear scale.
        let extra = isWritten ? boundaries.reduce(0.0) { $0 + $1.width + ScoreAxis.boundaryGap } : 13
        axis = ScoreAxis(
            measures: measures, bars: bars, boundaries: boundaries,
            pageWidth: Double(key.width) * vertical / Double(key.height), minimumWidth: Double(bars) * 28.5 + extra)
        let s = Double(key.width) / axis.width
        guard let provider = CGDataProvider(url: Assets.root.appendingPathComponent("Bravura.otf") as CFURL),
            let face = CGFont(provider)
        else { return nil }
        scale = s
        w = axis.width
        h = Double(key.height) / s
        labelY = 1.9
        font = CTFontCreateWithGraphicsFont(face, 4, nil, nil)
        let hasSmallHeads =
            song.written.map { score in
                measures.indices.contains { i in
                    score.lines[i].contains { line in
                        line.chords.contains { !$0.marks.grace.isEmpty || $0.heads.contains(where: \.small) }
                    }
                }
            } ?? false
        guard let masks = NoteheadMasks(font: font, scale: s, includeSmall: hasSmallHeads) else { return nil }
        self.masks = masks
        guard
            let c = CGContext(
                data: nil, width: key.width, height: key.height, bitsPerComponent: 8,
                bytesPerRow: key.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        ctx = c
        c.translateBy(x: 0, y: Double(key.height))
        c.scaleBy(x: s, y: -s)
        c.setFillColor(red: 0.977, green: 0.971, blue: 0.953, alpha: 1)
        c.fill(CGRect(x: 0, y: 0, width: w, height: h))
        c.setFillColor(gray: NoteheadMasks.ink, alpha: 1)
        c.setStrokeColor(gray: NoteheadMasks.ink, alpha: 1)
    }

    private func line(_ x: Double, _ y: Double, _ u: Double, _ v: Double, _ weight: Double = 0.095) {
        ctx.setLineWidth(max(0.85 / scale, weight))
        ctx.move(to: CGPoint(x: x, y: y))
        ctx.addLine(to: CGPoint(x: u, y: v))
        ctx.strokePath()
    }
    private func staffLines(from left: Double, mid: Double) {
        // The final double barline ends the music, but the staff continues to the page edge.
        for j in -2...2 { line(left, mid + Double(j), w, mid + Double(j)) }
    }
    private func path(_ code: Int) -> CGPath {
        if let cached = glyphs[code] { return cached }
        var ch = UniChar(code)
        var g = CGGlyph()
        CTFontGetGlyphsForCharacters(font, &ch, &g, 1)
        codes[code] = g
        let p = CTFontCreatePathForGlyph(font, g, nil) ?? CGMutablePath()
        glyphs[code] = p
        return p
    }
    private func glyph(_ code: Int, _ x: Double, _ y: Double, factor: Double = 1, centered: Bool = true) {
        let p = path(code)
        if factor == 1, let g = codes[code] {
            // Core Text batches the standard-size symbols and reuses glyph masks.
            symbols.append(g)
            locations.append(CGPoint(x: x - (centered ? p.boundingBoxOfPath.midX : 0), y: h - y))
            return
        }
        ctx.saveGState()
        ctx.translateBy(x: x, y: y)
        ctx.scaleBy(x: factor, y: -factor)
        if centered { ctx.translateBy(x: -p.boundingBoxOfPath.midX, y: 0) }
        ctx.addPath(p)
        ctx.fillPath()
        ctx.restoreGState()
    }
    // The current page, next page and preset previews can all start at once.
    // Resolve each face once, avoiding concurrent synchronous font registry
    // requests from every engraving task. Only the point size varies by label.
    private static let roman = Mutex(CTFontCreateWithName("TimesNewRomanPSMT" as CFString, 12, nil))
    private static let italic = Mutex(CTFontCreateWithName("TimesNewRomanPS-ItalicMT" as CFString, 12, nil))

    private func text(
        _ string: String, _ x: Double, _ y: Double, _ size: Double = 1.28, italic: Bool = false, right: Bool = false,
        centered: Bool = false, fit: Bool = false
    ) {
        let f = italic
            ? Self.italic.withLock { CTFontCreateCopyWithAttributes($0, size, nil, nil) }
            : Self.roman.withLock { CTFontCreateCopyWithAttributes($0, size, nil, nil) }
        let attributes = [NSAttributedString.Key(kCTFontAttributeName as String): f]
        let l = CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: attributes))
        ctx.saveGState()
        ctx.translateBy(x: x, y: y)
        ctx.scaleBy(x: 1, y: -1)
        ctx.textMatrix = .identity
        let width = right || centered || fit ? CTLineGetTypographicBounds(l, nil, nil, nil) : 0
        var offset = centered ? -width / 2 : right ? -width : 0
        if fit { offset = max(axis.margin - x, min(offset, axis.rightEdge - x - width)) }
        ctx.textPosition = CGPoint(x: offset, y: 0)
        CTLineDraw(l, ctx)
        ctx.restoreGState()
    }
    private func dots(_ count: Int, _ x: Double, _ y: Double) {
        for j in 0..<count {
            ctx.fillEllipse(in: CGRect(x: x + 0.48 * Double(j), y: y - 0.14, width: 0.28, height: 0.28))
        }
    }
    private func tie(_ a: Double, _ b: Double, _ y: Double, _ up: Bool, dense: Bool) {
        // Ties stay connected across ordinary barlines, but resume on the
        // far side of a printed signature, as they would at a system break.
        var start = a
        let first = signatureSpaces.boundary { $0.upperBound > a }
        for space in signatureSpaces.dropFirst(first).prefix(while: { $0.lowerBound < b }) {
            arc(start, space.lowerBound - 0.08, y, up, dense: dense)
            start = space.upperBound + 0.25
        }
        arc(start, b, y, up, dense: dense)
    }
    private func arc(_ a: Double, _ b: Double, _ y: Double, _ up: Bool, dense: Bool) {
        guard b > a else { return }
        // Parallel ties in a chromatic stack keep a shallow profile so the
        // arcs cannot open a white channel through the middle of the chord.
        let t = (dense ? 0.32 : min(1.42, 0.48 + (b - a) * 0.076)) * (up ? 1 : -1)
        let u = a + (b - a) * 0.3
        let v = b - (b - a) * 0.3
        ctx.move(to: CGPoint(x: a, y: y))
        ctx.addCurve(to: CGPoint(x: b, y: y), control1: CGPoint(x: u, y: y + t), control2: CGPoint(x: v, y: y + t))
        ctx.addCurve(
            to: CGPoint(x: a, y: y), control1: CGPoint(x: v, y: y + t * 0.85), control2: CGPoint(x: u, y: y + t * 0.85))
        // A filled taper alone can become subpixel-thin well before a long
        // tie reaches its destination. Keep its hairline continuous.
        ctx.setLineWidth(max(0.85 / scale, 0.078))
        ctx.drawPath(using: .fillStroke)
    }

    private func point(_ tick: Int) -> Double { axis.x(Double(tick)) }

    func draw(_ song: Song) throws -> SystemImage {
        if let score = song.written {
            try drawWritten(song, score)
        } else {
            try drawMIDI(song)
        }
        try Task.checkCancellation()
        ctx.saveGState()
        ctx.translateBy(x: 0, y: h)
        ctx.scaleBy(x: 1, y: -1)
        ctx.textMatrix = .identity
        ctx.setShouldSubpixelPositionFonts(true)
        CTFontDrawGlyphs(font, symbols, locations, symbols.count, ctx)
        ctx.restoreGState()
        guard let bytes = ctx.data else { throw CocoaError(.fileReadUnknown) }
        return SystemImage(
            key: key, pixels: Data(bytes: bytes, count: key.height * key.width * 4),
            scale: scale, masks: masks, heads: heads.sorted { $0.on < $1.on }, axis: axis)
    }

    private func drawMIDI(_ song: Song) throws {

        let options = key.options
        let notation = Notation(song: song, options: options)
        let upper = h / 2 - 5.95
        let lower = h / 2 + 8.05
        let top = upper - 2
        let bottom = lower + 2
        let left = axis.margin + 2
        let first = key.first
        let last = min(first + options.bars, song.measures.count)
        drawBrace(left, top, bottom)
        line(left, top, left, bottom, 0.15)
        for mid in [upper, lower] {
            staffLines(from: left, mid: mid)
            glyph(mid == upper ? 0xe050 : 0xe062, left + 2.1, mid + (mid == upper ? 1 : -1))
        }
        for (boundary, anchor) in zip(boundaries, axis.anchors) where !boundary.symbols.isEmpty {
            let end = anchor.x - axis.leading
            let start = end - boundary.width
            if anchor.jump > 0 { signatureSpaces.append(start..<end) }
            for symbol in boundary.symbols {
                glyph(symbol.code, start + symbol.x, upper + symbol.treble)
                glyph(symbol.code, start + symbol.x, lower + symbol.bass)
            }
        }
        if options.annotate { text("Piano 1", left, top - 2, 1.32) }
        var tempoX = -Double.infinity
        var lastBPM = 0
        var pedals: [(x: Double, down: Bool)] = []
        var pedalChannels = Set<Int>()
        func pedal(_ event: Change) {
            if event.b >= 64 { pedalChannels.insert(event.route) } else { pedalChannels.remove(event.route) }
        }
        if options.annotate {
            // Recover the pedal state on a backwards seek before merging channel transitions.
            let stop = song.controls.boundary { $0.tick >= song.measures[first].start }
            for event in song.controls[..<stop] where event.a == 64 && event.status >> 4 == 11 { pedal(event) }
        }
        for i in first..<last {
            try Task.checkCancellation()
            let m = song.measures[i]
            let end = axis.barline(at: m.end)
            let a = notation.staff(i, upper: true)
            let b = notation.staff(i, upper: false)
            try Task.checkCancellation()
            let topLine = plan(a, upper: true, measure: m, ppq: song.ppq)
            let bottomLine = plan(b, upper: false, measure: m, ppq: song.ppq)
            if options.annotate {
                let ts = song.map.values
                var t = ts.boundary { $0.tick > m.start }
                func tempo(_ bpm: Double, _ u: Double) {
                    let rounded = Int((bpm * 100).rounded())
                    guard rounded != lastBPM, u - tempoX >= 5.4 else { return }
                    tempoX = u
                    lastBPM = rounded
                    text(String(format: "%.2f", bpm), u, labelY, 1.36, fit: true)
                }
                if ts[t - 1].tick == m.start || (i == first && options.skipLead && i == song.firstBar(options)) {
                    tempo(ts[t - 1].bpm, point(m.start))
                }
                while t < ts.count && ts[t].tick < m.end {
                    tempo(ts[t].bpm, point(ts[t].tick))
                    t += 1
                }
                let mark = song.markers.boundary { $0.tick >= m.start }
                for item in song.markers.dropFirst(mark).prefix(while: { $0.tick < m.end }) {
                    text(String(item.name.prefix(24)), point(item.tick), h - 1.1, 1.25, italic: true, fit: true)
                }
                let firstControl = song.controls.boundary { $0.tick >= m.start }
                for item in song.controls.dropFirst(firstControl).prefix(while: { $0.tick < m.end })
                where item.a == 64 && item.status >> 4 == 11 {
                    let wasDown = !pedalChannels.isEmpty
                    pedal(item)
                    guard wasDown != (!pedalChannels.isEmpty) else { continue }
                    let u = point(item.tick)
                    if let previous = pedals.last, u - previous.x < 2.5 {
                        if previous.down { continue }
                        pedals.removeLast()
                    }
                    pedals.append((u, !pedalChannels.isEmpty))
                }
            }
            drawStaff(a, plan: topLine, upper: true, mid: upper, measure: m)
            drawStaff(b, plan: bottomLine, upper: false, mid: lower, measure: m, staffIndex: 1)
            line(end, top, end, bottom, i == song.measures.count - 1 ? 0.36 : 0.105)
            if i == song.measures.count - 1 { line(end - 0.54, top, end - 0.54, bottom) }
        }
        let finalTick = song.measures[last - 1].end
        let x = axis.barline(at: finalTick)
        // Only ties that actually leave the system end at its right edge.
        for (target, origin) in pendingTies where target.tick == finalTick {
            tie(origin.x, x - 0.08, origin.y, origin.below, dense: origin.dense)
        }
        for item in pedals {
            glyph(item.down ? 0xe650 : 0xe655, item.x, h - 2.9, factor: 0.74)
        }
    }

    private struct StaffPlan {
        var up: [Bool]
        var beams: [[Int]]
    }

    /// Determine whole groups before placing noteheads. This keeps stems on
    /// one side of a beam, even across wide bass arpeggios and voice crossings.
    private func plan(
        _ staff: [Chord], upper: Bool, measure: Measure, ppq: Int, clef: Clef? = nil
    ) -> StaffPlan {
        let beat = measure.meter.beat(ppq)
        let center = clef?.center ?? (upper ? 34 : 22)
        var voices = [Int: [Int]]()
        var result = StaffPlan(up: Array(repeating: upper, count: staff.count), beams: [])
        for (index, chord) in staff.enumerated() where !chord.rest {
            voices[chord.voice, default: []].append(index)
        }
        // A beamed run moved in from a neighbouring staff does not
        // change the stem convention of the receiving voice.
        let independentVoices = voices.values.filter { indices in
            indices.contains { staff[$0].marks.crossBeam == nil }
        }.count
        // A held chord or a single interjection can change the voice ranks
        // without changing which part carries the running melody.
        let runs = voices.values.filter { indices in
            zip(indices, indices.dropFirst()).contains { a, b in
                staff[b].canBeam(after: staff[a])
            }
        }
        let lowRun =
            !upper
            && runs.contains { indices in
                indices.allSatisfy { staff[$0].heads.last!.pitch.step < center }
            }
        for voice in voices.keys.sorted() {
            let indices = voices[voice]!
            var i = 0
            while i < indices.count {
                let at = indices[i]
                let first = staff[at]
                var j = i + 1
                if first.marks.beam == .begin && first.rhythm.beams > 0 {
                    while j < indices.count {
                        let c = staff[indices[j]]
                        guard c.rhythm.beams > 0, c.marks.beam == .middle || c.marks.beam == .end else { break }
                        j += 1
                        if c.marks.beam == .end { break }
                    }
                } else if first.rhythm.beams > 0 && first.marks.beam == nil {
                    // Four straight eighths form a half-bar group in 4/4.
                    // Subdivided beats and tuplets retain their individual beams.
                    let startsHalfBar =
                        measure.meter == Meter() && (first.tick - measure.start).isMultiple(of: 2 * beat)
                    let eighths =
                        startsHalfBar && first.rhythm.denominator == 8
                        && first.rhythm.dots == 0 && first.rhythm.tuplet == 0
                        && i + 3 < indices.count
                        && (1...3).allSatisfy { k in
                            let c = staff[indices[i + k]]
                            return c.rhythm.denominator == 8 && c.rhythm.dots == 0
                                && c.rhythm.tuplet == 0 && c.tick == first.tick + k * ppq / 2
                        }
                    // Two detached attacks on consecutive beats can share the
                    // same half-bar span in the outer voice, clear of inner chords.
                    let repeated =
                        startsHalfBar && voice == 0 && first.rhythm.beams >= 3
                        && j < indices.count && staff[indices[j]].detachedBeam
                        && staff[indices[j]].tick == first.tick + beat
                        && staff[indices[j]].rhythm.beams == first.rhythm.beams
                        && (j + 1 == indices.count || staff[indices[j + 1]].tick >= first.tick + 2 * beat)
                    let span = eighths || repeated ? beat * 2 : beat
                    let group = (first.tick - measure.start) / span
                    let boundary = axis.anchors[axis.anchors.boundary { $0.tick > first.tick }].tick
                    while j < indices.count {
                        let c = staff[indices[j]]
                        guard c.tick < boundary, c.marks.beam == nil || c.marks.beam == .middle,
                            c.canBeam(after: staff[indices[j - 1]]),
                            (c.tick - measure.start) / span == group,
                            first.rhythm.tuplet == c.rhythm.tuplet,
                            first.rhythm.tuplet == 0 || j - i < first.rhythm.tuplet
                        else { break }
                        j += 1
                    }
                }
                let group = Array(indices[i..<j])
                let up: Bool
                // Keep detached low blocks outside the staff when another
                // part already occupies the space above them.
                let outerBass =
                    !upper && voice == 0 && voices.count > 1 && group.dropFirst().contains { staff[$0].detachedBeam }
                let lowAccompaniment =
                    !upper && group.count > 1 && !outerBass
                    && group.allSatisfy { staff[$0].heads.first!.pitch.step < center }
                if let clef {
                    // Respect explicit stems. In polyphony, odd-numbered written
                    // voices point up on both clefs, including the bass staff.
                    if let explicit = group.compactMap({ staff[$0].marks.stemUp }).first {
                        up = explicit
                    } else if independentVoices > 1 {
                        up = voice.isMultiple(of: 2)
                    } else {
                        let distance = group.reduce(0) { total, k in
                            let heads = staff[k].heads
                            let middle = staff[k].marks.clef?.center ?? clef.center
                            return total + heads.first!.pitch.step + heads.last!.pitch.step - 2 * middle
                        }
                        up = distance < 0
                    }
                } else if lowAccompaniment || (upper && group.count > 1 && runs.count == 1) {
                    up = true
                } else if lowRun && first.rhythm.beams == 0 && first.heads.first!.pitch.step > center {
                    // Keep high held notes on a separate stem from the low beam.
                    up = false
                } else if voices.count > 1 {
                    up = voice.isMultiple(of: 2) == upper
                } else if upper {
                    up = true
                } else {
                    let distance = group.reduce(0) { sum, k in
                        let heads = staff[k].heads
                        return sum + heads.first!.pitch.step + heads.last!.pitch.step - center * 2
                    }
                    // Flag a block spanning the staff on the outside. A low
                    // run uses the register of the group, regardless of density.
                    let spansStaff =
                        first.heads.first!.pitch.step <= center - 4
                        && first.heads.last!.pitch.step >= center + 4
                    let limit = first.rhythm.beams == 0 ? 0 : -4 * group.count
                    up = distance < limit && !spansStaff
                }
                for k in group { result.up[k] = up }
                if first.rhythm.denominator > 1 { result.beams.append(group) }
                i = j
            }
        }
        return result
    }

    private struct TieTarget: Hashable {
        let staff: Int, pitch: Pitch, tick: Int
    }
    private struct TieStart {
        let x: Double, y: Double, below: Bool, dense: Bool
    }
    private var pendingTies = [TieTarget: TieStart]()
    private struct SlurAnchor {
        let tick: Int, top: Double, bottom: Double
        let up: Bool
    }
    private var slurAnchors = [[SlurAnchor]]()
    private var crossBeams = [ScoreMarks.CrossBeam: [Stem]]()

    private struct Stem {
        let x: Double, headX: Double, mid: Double, low: Double, high: Double, up: Bool, staff: Int, chord: Chord
        var sharedTip: Double?
        var tip: Double {
            if let sharedTip { return sharedTip }
            let length = 3.35 + Double(max(0, chord.rhythm.beams - 1)) * 0.68
            let tip = up ? high - length : low + length
            if chord.marks.clef != nil { return up ? min(tip, mid) : max(tip, mid) }
            return tip
        }
    }
    private func drawStaff(
        _ staff: [Chord], plan: StaffPlan, upper: Bool, mid: Double, measure: Measure, clef: Clef? = nil,
        staffIndex: Int = 0
    ) {
        var stems = [Int: Stem](minimumCapacity: staff.count)
        var tieHeights = [Int: [Double]]()
        let multipleVoices = isWritten && Set(staff.map(\.voice)).count > 1
        var occupied = [Int: Int]()
        var tremolos = [Int: Int]()
        var priorTick = -1
        var priorX = 0.0
        for (index, chord) in staff.enumerated() {
            let center = chord.marks.clef?.center ?? clef?.center ?? (upper ? 34 : 22)
            // Rhythm analysis chooses the printed duration and beaming.
            // Stems follow the first actual attack of the group.
            var u = point(isWritten ? chord.tick : chord.heads.lazy.map(\.on).min() ?? chord.tick)
            if isWritten {
                // Very short subdivisions (e.g. a final 32nd-note triplet)
                // can use the unoccupied barline padding without moving time.
                if priorTick != chord.tick {
                    priorTick = chord.tick
                    let next = axis.anchors.boundary { $0.tick > chord.tick }
                    let edge = axis.barline(at: axis.anchors[next].tick) - 0.85
                    priorX = min(edge, max(u, priorX + 1.32))
                }
                u = priorX
            }
            let r = chord.rhythm
            if chord.rest {
                // The geometric center can fall inside a mid-measure key change.
                let midpoint = Double(measure.start + measure.end) / 2
                let z = chord.wholeRest ? axis.x(midpoint) + axis.gap / 2 - axis.leading : u
                var y = mid
                if multipleVoices {
                    let above = chord.voice.isMultiple(of: 2)
                    y += above ? -2 : 2
                    for other in staff where other.tick == chord.tick && !other.rest {
                        if above, let highest = other.heads.last {
                            y = min(y, mid - Double(highest.pitch.step - center) / 2 - 2)
                        } else if let lowest = other.heads.first {
                            y = max(y, mid - Double(lowest.pitch.step - center) / 2 + 2)
                        }
                    }
                }
                glyph(0xe4e3 + r.denominator.trailingZeroBitCount, z, y - (r.denominator == 1 ? 1 : 0))
                dots(r.dots, z + 0.82, y - 0.5)
                continue
            }
            let low = mid - Double(chord.heads.first!.pitch.step - center) / 2
            let high = mid - Double(chord.heads.last!.pitch.step - center) / 2
            let up = chord.marks.crossBeam == nil ? plan.up[index] : chord.marks.stemUp ?? plan.up[index]
            let side = up ? 1.0 : -1.0
            if multipleVoices {
                // Keep an open head visible when a second voice plays a
                // shorter note at the same pitch. Only the ink moves.
                if index == 0 || staff[index - 1].tick != chord.tick { occupied.removeAll(keepingCapacity: true) }
                let shape = min(r.denominator, 4)
                let conflict = chord.heads.contains { head in
                    let step = head.pitch.step
                    return (occupied[step] ?? shape) != shape || (head.small && occupied[step] != nil)
                        || occupied[step - 1] != nil || occupied[step + 1] != nil
                }
                if conflict { u += chord.heads.allSatisfy(\.small) ? 1.04 : side * 1.16 }
                for head in chord.heads { occupied[head.pitch.step] = shape }
            }
            var ledger = SIMD2<Int>(repeating: 0)
            var previousStep: Int?
            var mirrored = false
            var extended = false
            // Compress accidental columns at the edge of a signature or page, never the onset.
            let limit = signatureSpaces.boundary { $0.upperBound > u }
            let left = limit == 0 ? axis.margin : signatureSpaces[limit - 1].upperBound
            let available = max(0, u - left - 1.90) / Double(max(1, chord.columns - 1))
            let columnStep = min(chord.accidentalFan ? 1.48 : 1.01, available)
            for i in chord.heads.indices {
                let head = chord.heads[up ? i : chord.heads.count - i - 1]
                let step = head.pitch.step - center
                let y = mid - Double(step) / 2
                // A second in a chord straddles the stem. Successive seconds
                // in a larger cluster alternate back to the original side.
                mirrored = isWritten && !mirrored && previousStep.map { abs($0 - step) == 1 } == true
                previousStep = step
                extended = extended || mirrored
                let z = isWritten ? u + (mirrored ? side * 1.06 : 0) : point(head.on)
                let slot = step < 0 ? 0 : 1
                ledger[slot] = max(ledger[slot], abs(step) / 2)
                if let alt = head.accidental {
                    glyph(
                        alt == -2 ? 0xe264 : alt == 2 ? 0xe263 : 0xe261 + alt,
                        (isWritten ? min(u, z) : z) - 1.24 - Double(head.column) * columnStep, y
                    )
                }
                func drawHead(_ attack: Int, _ release: Int) {
                    let centerX = isWritten ? z : point(attack)
                    let ink = InkHead(
                        x: centerX, y: y, on: attack, off: release, value: head.headValue ?? r.denominator,
                        alternation: head.alternation, small: head.small)
                    let stamp = masks.placement(ink, scale: scale)
                    if head.small {
                        glyph(ink.value == 1 ? 0xe0a2 : ink.value == 2 ? 0xe0a3 : 0xe0a4, centerX, y, factor: 0.7)
                    } else {
                        symbols.append(stamp.glyph)
                        locations.append(CGPoint(x: stamp.origin.x / scale, y: h - stamp.origin.y / scale))
                    }
                    if chord.marks.breve {
                        for dx in [-1.03, -0.83, 0.83, 1.03] {
                            line(centerX + dx, y - 0.74, centerX + dx, y + 0.74, 0.115)
                        }
                    }
                    dots(r.dots, centerX + (chord.marks.breve ? 1.44 : 0.84), y - (step % 2 == 0 ? 0.5 : 0))
                    if release > attack { heads.append(ink) }
                }
                drawHead(head.on, head.off)
                for gate in head.extraGates { drawHead(gate.lowerBound, gate.upperBound) }
                if head.incoming || head.outgoing {
                    let below = chord.heads.count == 1 ? up : y >= (low + high) / 2
                    let dense = chord.heads.count >= 12
                    let offset = y + (below ? 1 : -1) * (dense ? 0.12 : 0.39)
                    let edge = r.denominator == 1 ? 0.64 : 0.42
                    if head.incoming {
                        let target = TieTarget(staff: staffIndex, pitch: head.pitch, tick: chord.tick)
                        if let origin = pendingTies.removeValue(forKey: target) {
                            tie(origin.x, z - edge, origin.y, origin.below, dense: origin.dense)
                        } else if chord.tick == measure.start {
                            tie(point(measure.start) - axis.leading - 0.18, z - edge, offset, below, dense: dense)
                        }
                    }
                    if head.outgoing {
                        if !isWritten {
                            // Reserve the crest of an outgoing arc for tuplets
                            // starting on this beat, including in another voice.
                            tieHeights[chord.tick, default: []].append(offset + (below ? 1 : -1))
                        }
                        let target = TieTarget(staff: staffIndex, pitch: head.pitch, tick: chord.end)
                        let clearance = isWritten && r.dots > 0 ? 0.6 + 0.48 * Double(r.dots) : 0
                        pendingTies[target] = TieStart(x: z + edge + clearance, y: offset, below: below, dense: dense)
                    }
                }
            }
            // Each ledger line is stroked once, even for 88 simultaneous pitches.
            for slot in 0..<2 where ledger[slot] >= 3 {
                let z = u
                for j in 3...ledger[slot] {
                    let ly = mid + Double(slot == 0 ? j : -j)
                    line(z - 0.98 - (extended && !up ? 1.06 : 0), ly, z + 0.98 + (extended && up ? 1.06 : 0), ly, 0.135)
                }
            }
            let offset = chord.heads.allSatisfy(\.small) ? 0.36 : 0.53
            let stem = Stem(
                x: u + side * offset, headX: u, mid: mid, low: low, high: high, up: up, staff: staffIndex, chord: chord)
            if r.denominator > 1 || chord.marks.tremolo != nil { stems[index] = stem }
            if isWritten {
                if r.denominator == 1 {
                    recordAnchor(stem, tip: nil, staff: staffIndex)
                    drawMarks(chord, x: u, stem: stem, mid: mid, center: center)
                }
                if let tremolo = chord.marks.tremolo {
                    switch tremolo.kind {
                    case .single: tremoloLines(stem, nil, strokes: tremolo.strokes)
                    case .start: tremolos[chord.voice] = index
                    case .stop:
                        if let j = tremolos[chord.voice], var first = stems[j] {
                            if stem.up == first.up {
                                let tip = stem.up ? min(first.tip, stem.tip) : max(first.tip, stem.tip)
                                first.sharedTip = tip
                                stems[j]?.sharedTip = tip
                                stems[index]?.sharedTip = tip
                            }
                            tremoloLines(first, stems[index], strokes: tremolo.strokes)
                        }
                    }
                }
            }
        }
        for group in plan.beams {
            var local = [Stem]()
            for index in group {
                guard let stem = stems[index] else { continue }
                if let key = stem.chord.marks.crossBeam {
                    crossBeams[key, default: []].append(stem)
                } else {
                    local.append(stem)
                }
            }
            if !local.isEmpty { beam(local, tieHeights: tieHeights) }
        }
        if isWritten { drawTuplets(staff, stems: stems, plan: plan, mid: mid) }
    }

    private func drawTuplets(_ chords: [Chord], stems: [Int: Stem], plan: StaffPlan, mid: Double) {
        var groups = [Int: [Int]]()
        let beamed = Set(plan.beams.filter { $0.count > 1 })
        func draw(_ group: [Int]) {
            guard let first = group.first, let last = group.last, first != last else { return }
            let members = group.compactMap { stems[$0] }
            guard !members.isEmpty else { return }
            let marks = chords[first].marks
            guard marks.tupletLabel != "", marks.crossBeam?.fullTuplet != true else { return }
            let above = marks.tupletAbove ?? (members.filter(\.up).count * 2 > members.count)
            let direction = above ? -1.0 : 1.0
            let bracket = !beamed.contains(group)
            let start = stems[first]?.headX ?? point(chords[first].tick)
            let end = stems[last]?.headX ?? point(chords[last].tick)
            let center = (start + end) / 2
            var limit = mid + direction * 2.5
            for stem in members {
                limit = above ? min(limit, stem.high, stem.tip) : max(limit, stem.low, stem.tip)
            }
            let y = limit + direction * 1.15
            let count = chords[first].rhythm.tuplet
            let label = marks.tupletLabel ?? String(count)
            text(String(label.prefix(12)), center, y + 0.5, 1.52, italic: true, centered: true)
            if bracket && end - start > 1.6 {
                for (x, edge) in [(start, center - 0.7), (end, center + 0.7)] {
                    line(x, y - direction * 0.65, x, y)
                    line(x, y, edge, y)
                }
            }
        }
        for (i, chord) in chords.enumerated() {
            let voice = chord.voice
            if chord.marks.tupletStart || chord.rhythm.tuplet == 0 {
                if let group = groups.removeValue(forKey: voice) { draw(group) }
            }
            guard chord.rhythm.tuplet > 0 else { continue }
            groups[voice, default: []].append(i)
            if chord.marks.tupletEnd || groups[voice]?.count == chord.rhythm.tuplet {
                if let group = groups.removeValue(forKey: voice) { draw(group) }
            }
        }
        for group in groups.values { draw(group) }
    }
    private func recordAnchor(_ stem: Stem, tip: Double?, staff: Int) {
        let marks = stem.chord.marks
        let extra = Double(marks.articulations.count)
        let below = marks.below ?? stem.up
        var top = min(stem.high, tip ?? stem.high)
        var bottom = max(stem.low, tip ?? stem.low)
        if extra > 0 {
            if below { bottom = max(bottom, stem.mid + 2) + extra } else { top = min(top, stem.mid - 2) - extra }
        }
        slurAnchors[staff].append(
            SlurAnchor(
                tick: stem.chord.tick, top: top, bottom: bottom,
                up: stem.up))
    }
    private func beam(_ group: [Stem], tieHeights: [Int: [Double]] = [:]) {
        let a = group.first!
        let b = group.last!
        let side = a.up ? 1.0 : -1.0
        let crossing = group.contains { $0.up != a.up }
        let rise = crossing ? b.mid - a.mid : b.tip - a.tip
        let slope = max(-0.18, min(0.18, rise / max(1, b.x - a.x)))
        var y = a.tip
        if crossing {
            let top = group.filter { !$0.up }.map { $0.low - slope * ($0.x - a.x) }.max()!
            let bottom = group.filter(\.up).map { $0.high - slope * ($0.x - a.x) }.min()!
            y = (top + bottom) / 2
        } else {
            for s in group {
                let bound = s.tip - slope * (s.x - a.x)
                y = a.up ? min(y, bound) : max(y, bound)
            }
        }
        func tip(_ x: Double) -> Double { y + slope * (x - a.x) }
        // A cross-staff tuplet has one number at the shared beam. Neither
        // staff alone has the complete group or the final beam height.
        if a.chord.marks.crossBeam?.fullTuplet == true, a.chord.marks.tupletLabel != "" {
            let above = a.chord.marks.tupletAbove ?? a.up
            let label = a.chord.marks.tupletLabel ?? String(a.chord.rhythm.tuplet)
            let center = (a.x + b.x) / 2
            let offset = above ? -1.1 : 1.1
            text(String(label.prefix(12)), center, tip(center) + offset + 0.5, 1.52, italic: true, centered: true)
        }
        for i in group.indices {
            let s = group[i]
            let r = s.chord.rhythm
            if isWritten {
                var resolved = s
                resolved.sharedTip = tip(s.x)
                recordAnchor(s, tip: resolved.tip, staff: s.staff)
                drawMarks(s.chord, x: s.headX, stem: resolved, mid: s.mid, center: s.chord.marks.clef?.center ?? 34)
            }
            let extensionY = crossing && s.up != a.up ? side * Double(max(0, r.beams - 1)) * 0.72 : 0
            line(s.x, (s.up ? s.low : s.high) - (s.up ? 0.14 : -0.14), s.x, tip(s.x) + extensionY, 0.125)
            if r.beams > 0 && group.count == 1 {
                glyph(0xe240 + (r.beams - 1) * 2 + (s.up ? 0 : 1), s.x - 0.06, s.tip, centered: false)
            } else if r.beams > 0 {
                for layer in 0..<r.beams {
                    let next = i + 1 < group.endIndex && group[i + 1].chord.rhythm.beams > layer
                    let prior = i > group.startIndex && group[i - 1].chord.rhythm.beams > layer
                    if !next && prior { continue }
                    let hook =
                        i + 1 == group.endIndex
                        ? -min(1, (s.x - group[i - 1].x) * 0.55)
                        : min(1, (group[i + 1].x - s.x) * 0.55)
                    let to = next ? group[i + 1].x : s.x + hook
                    let shift = side * (Double(layer) * 0.72 + 0.16)
                    line(s.x, tip(s.x) + shift, to, tip(to) + shift, 0.43)
                }
            }
            if !isWritten && r.tuplet > 0 && i % r.tuplet == 0 && i + 1 < group.endIndex {
                let last = group[min(group.endIndex - 1, i + r.tuplet - 1)]
                let x = (s.x + last.x) / 2
                var label = a.mid - side * max(3, side * (a.mid - tip(x)) + 1)
                for crest in tieHeights[s.chord.tick] ?? [] where abs(label - crest) < 1 {
                    label = crest - side
                }
                text(String(r.tuplet), x, label + 0.45, 1.38, italic: true, centered: true)
            }
        }
    }
}

// Written scores share the MIDI renderer’s paper, time axis, beam drawing,
// ties and highlight masks. Their staff membership and symbols come from the file.
extension Paper {
    private func drawClef(_ clef: Clef, x: Double, mid: Double, scale: Double = 1) {
        switch clef {
        case .treble, .treble8va, .treble8vb:
            glyph(clef == .treble8va ? 0xe053 : clef == .treble8vb ? 0xe052 : 0xe050, x, mid + 1, factor: scale)
        case .bass, .bass8vb: glyph(clef == .bass8vb ? 0xe064 : 0xe062, x, mid - 1, factor: scale)
        case .alto, .tenor: glyph(0xe05c, x, mid - (clef == .tenor ? 1 : 0), factor: scale)
        case .percussion: glyph(0xe069, x, mid, factor: scale)
        }
    }

    private func drawWritten(_ song: Song, _ score: WrittenScore) throws {
        let first = key.first
        let last = min(first + key.options.bars, score.measures.count)
        let from = score.measures[first].start
        let to = score.measures[last - 1].end
        let left = axis.margin + 9
        let origin = (h - (score.staffOffsets.last ?? 0)) / 2
        let centers = score.staffOffsets.map { origin + $0 }
        staffCenters = centers
        slurAnchors = Array(repeating: [], count: centers.count)
        let top = centers[0] - 2
        let bottom = centers.last! + 2
        let annotate = key.options.annotate
        var pedalY = centers.map { $0 + 6.8 }
        if annotate {
            let titleY = max(3.45, top - 11)
            if first == 0, let title = score.title, !title.isEmpty {
                text(String(title.prefix(42)), w / 2, titleY, 2.45, centered: true)
            }
            if first == 0, let subtitle = score.subtitle {
                text(String(subtitle.prefix(48)), w / 2, titleY + 2.1, 1.65, centered: true)
            }
            if first == 0, let composer = score.composer {
                for (i, row) in composer.split(separator: "\n").prefix(2).enumerated() {
                    text(String(row.prefix(32)), axis.rightEdge, Double(i) * 1.65 + titleY - 1.35, 1.35, right: true)
                }
            }
            if first > 0 { text(String(first + 1), left, top - 2.2, 1.45, italic: true) }
        }
        line(left, top, left, bottom, 0.15)
        for (staff, mid) in centers.enumerated() {
            staffLines(from: left, mid: mid)
            let part = score.staves[staff]
            if staff == 0 || part.part != score.staves[staff - 1].part {
                let end = score.staves.lastIndex { $0.part == part.part } ?? staff
                if end > staff || part.brace { drawBrace(left, mid - 2, centers[end] + 2) }
                if annotate {
                    let name = first == 0 ? part.name : part.abbreviation ?? part.name
                    text(String(name.prefix(9)), left - 2.4, (mid + centers[end]) / 2 + 0.5, 1.5, right: true)
                }
            }
        }
        for (j, boundary) in boundaries.enumerated() where j > 0 && boundary.width > 0 {
            let edge = axis.anchors[j].x - axis.leading
            signatureSpaces.append((edge - boundary.width)..<edge)
        }
        for i in first..<last {
            try Task.checkCancellation()
            let measure = score.measures[i]
            let index = axis.anchors.boundary { $0.tick >= measure.start }
            let anchor = axis.anchors[index]
            let end = axis.barline(at: measure.end)
            let edge = anchor.x - axis.leading
            let width = boundaries[index].width
            for (staff, mid) in centers.enumerated() {
                let source = score.lines[i][staff]
                let clef = source.clef
                if i == first || clef != score.lines[i - 1][staff].clef(at: measure.start - 1) {
                    let x = i == first ? left + 2.1 : edge - width + 2
                    drawClef(clef, x: x, mid: mid, scale: i == first ? 1 : 0.8)
                }
                for change in source.changes where change.tick < measure.end {
                    drawClef(change.clef, x: point(change.tick) - axis.leading - 1.3, mid: mid, scale: 0.8)
                }
                let signature = signatures[i - first][staff]
                for symbol in signature.symbols {
                    let offset = clef.isBass ? symbol.bass : symbol.treble
                    glyph(symbol.code, edge - signature.width + symbol.x, mid + offset)
                }
                let chords = source.chords.compactMap { input -> Chord? in
                    guard !input.marks.hidden else { return nil }
                    var chord = input
                    if input.heads.contains(where: \.hidden) {
                        chord.heads.removeAll(where: \.hidden)
                        if chord.rest {
                            // A separate hidden voice can supply a trill over
                            // a visible, sustained note in another voice.
                            if chord.marks.ornament == .trill {
                                let high =
                                    input.heads.map { mid - Double($0.pitch.step - clef.center) / 2 }.min() ?? mid
                                glyph(0xe566, point(input.tick), min(mid - 4.3, high - 3.5))
                            }
                            return nil
                        }
                    }
                    return chord
                }
                let plan = plan(chords, upper: !clef.isBass, measure: measure, ppq: song.ppq, clef: clef)
                drawStaff(
                    chords, plan: plan, upper: !clef.isBass, mid: mid, measure: measure, clef: clef, staffIndex: staff)
                if annotate {
                    for mark in source.expressions {
                        let dynamic = source.dynamics.first { $0.tick == mark.tick }
                        let indent = dynamic.map { 1.1 + Double(min(8, $0.name.count)) * 0.64 } ?? -0.45
                        text(
                            String(mark.name.prefix(64)), point(mark.tick) + indent, mid + 5.5, 1.55, italic: true,
                            fit: true)
                        pedalY[staff] = max(pedalY[staff], mid + 7.35)
                    }
                }
                for mark in source.dynamics {
                    let codes = [
                        "pppp": 0xe529, "ppp": 0xe52a, "pp": 0xe52b, "p": 0xe520, "mp": 0xe52c, "mf": 0xe52d,
                        "f": 0xe522, "ff": 0xe52f, "fff": 0xe530, "ffff": 0xe531, "fffff": 0xe532,
                        "fp": 0xe534, "sfz": 0xe539, "sffz": 0xe53b,
                    ]
                    var y = mid + 5.5
                    for (j, chord) in chords.enumerated() where chord.tick == mark.tick {
                        guard let lowest = chord.heads.first else { continue }
                        let stem = plan.up[j] || chord.rhythm.denominator == 1 ? 0.0 : 3.8
                        let center = chord.marks.clef?.center ?? clef.center
                        y = max(y, mid - Double(lowest.pitch.step - center) / 2 + stem + 3.1)
                    }
                    if let code = codes[mark.name] {
                        glyph(code, point(mark.tick), y)
                    } else {
                        text(String(mark.name.prefix(8)), point(mark.tick), y, 1.5, italic: true)
                    }
                    pedalY[staff] = max(pedalY[staff], y + 1.85)
                }
            }
            for group in crossBeams.values { beam(group.sorted { $0.chord.tick < $1.chord.tick }) }
            crossBeams.removeAll(keepingCapacity: true)
            line(end, top, end, bottom, i == score.measures.count - 1 ? 0.36 : 0.105)
            if i == score.measures.count - 1 || score.lines[i].contains(where: \.doubleBar) {
                line(end - 0.54, top, end - 0.54, bottom)
            }
        }
        let edge = axis.barline(at: to)
        for (target, origin) in pendingTies where target.tick == to {
            tie(origin.x, edge - 0.08, origin.y, origin.below, dense: origin.dense)
        }
        // The same instrument can have separate right- and left-hand pedal
        // passages. Keep each line on its own staff and clear of ledger notes.
        for span in score.spans where span.kind == .hairpin && !span.hidden && span.start < to && span.end > from {
            pedalY[span.staff] = max(pedalY[span.staff], centers[span.staff] + 8.5)
        }
        for staff in centers.indices {
            let lowest = slurAnchors[staff].map(\.bottom).max() ?? centers[staff]
            let ceiling = staff + 1 < centers.count ? centers[staff] + 9.25 : h - 1.2
            pedalY[staff] = min(ceiling, max(pedalY[staff], lowest + 3.25))
        }
        for span in score.spans where span.start < to && (span.end > from || (span.kind == .slur && span.end == from)) {
            if span.hidden && span.kind != .pedal { continue }
            let a = span.start < from ? point(from) - axis.leading : point(span.start)
            let b = span.end >= to ? edge : point(span.end)
            let mid = centers[span.staff]
            switch span.kind {
            case .slur:
                let finish = span.endStaff ?? span.staff
                let anchors = slurAnchors[span.staff].filter { (span.start...span.end).contains($0.tick) }
                let startsUp = anchors.first { $0.tick == span.start }?.up == true
                let automaticBelow = !anchors.isEmpty && (anchors.allSatisfy(\.up) || (startsUp && anchors.count > 4))
                let below = span.value == -1 || (span.value == 0 && finish == span.staff && automaticBelow)
                let side = below ? 1.0 : -1.0
                var firstHeight = 0.0
                var lastHeight = 0.0
                var peak = 0.0
                // Use the finished beam slope and stem directions, including
                // explicit overrides and voices that cross the middle line.
                for anchor in anchors {
                    let height = (side < 0 ? mid - anchor.top : anchor.bottom - mid) + 1.05
                    if anchor.tick == span.start { firstHeight = max(firstHeight, height) }
                    if anchor.tick == span.end { lastHeight = max(lastHeight, height) }
                    peak = max(peak, height)
                }
                if finish != span.staff, let end = slurAnchors[finish].first(where: { $0.tick == span.end }) {
                    lastHeight = (below ? end.bottom - mid : mid - end.top) + 1.05
                    peak = max(peak, lastHeight)
                }
                if span.start < from { firstHeight = peak }
                if span.end >= to { lastHeight = peak }
                let lift = max(1.4, min(3.6, (b - a) * 0.11))
                let control = mid + side * max(peak + 0.6, (firstHeight + lastHeight) / 2 + lift)
                let y1 = mid + side * firstHeight
                let y2 = mid + side * lastHeight
                let dx = (b - a) * 0.22
                ctx.move(to: CGPoint(x: a, y: y1))
                ctx.addCurve(
                    to: CGPoint(x: b, y: y2), control1: CGPoint(x: a + dx, y: control),
                    control2: CGPoint(x: b - dx, y: control))
                ctx.addCurve(
                    to: CGPoint(x: a, y: y1), control1: CGPoint(x: b - dx, y: control - side * 0.15),
                    control2: CGPoint(x: a + dx, y: control - side * 0.15))
                ctx.setLineWidth(0.065)
                ctx.drawPath(using: .fillStroke)
            case .octave:
                let sign = span.value > 0 ? -1.0 : 1.0
                let y = mid + sign * 9.5
                text(abs(span.value) == 2 ? "15" : "8", a - 0.65, y + 0.55, 1.56, italic: true)
                ctx.setLineDash(phase: 0, lengths: [0.8, 0.45])
                if b > a + 1.3 { line(a + 1.3, y, b, y) }
                ctx.setLineDash(phase: 0, lengths: [])
                if span.end <= to { line(b, y, b, y - sign * 0.9) }
            case .pedal where annotate:
                let y = pedalY[span.staff]
                let begin = span.start >= from
                let stop = span.end <= to
                let gap = min(0.55, (b - a) / 5)
                let x = begin ? a + gap : a
                let z = stop ? b - gap : b
                ctx.saveGState()
                if span.hidden { ctx.setStrokeColor(gray: 0.46, alpha: 1) }
                if begin { line(x, y - 1, x, y, 0.13) }
                line(x, y, z, y, 0.13)
                if stop { line(z, y, z, y - 1, 0.13) }
                ctx.restoreGState()
            case .hairpin:
                let y = mid + 6.5
                let z = span.end > to ? b : b - min(1.5, (b - a) * 0.18)
                if span.value == 2 || span.value == 3 {
                    let start = span.start >= from
                    if start { text(span.crescendo ? "cresc." : "dim.", a, y + 0.45, 1.5, italic: true) }
                    let x = start ? a + (span.crescendo ? 4.1 : 3.6) : a
                    ctx.saveGState()
                    ctx.setLineDash(phase: 0, lengths: [0.75, 0.5])
                    if z > x { line(x, y, z, y) }
                    ctx.restoreGState()
                } else {
                    // Preserve the opening through a page turn.
                    func spread(_ tick: Int) -> Double {
                        let progress = Double(tick - span.start) / Double(span.end - span.start)
                        return 0.6 * (span.crescendo ? progress : 1 - progress)
                    }
                    let begin = spread(max(from, span.start))
                    let end = spread(min(to, span.end))
                    for sign in [-1.0, 1.0] { line(a, y + sign * begin, z, y + sign * end) }
                }
            case .textLine where annotate:
                line(a, mid - 4, b, mid - 4, 0.13)
            case .trill:
                for x in stride(from: a + 1.6, to: b, by: 0.96) { glyph(0xeaa4, x, mid - 5.6) }
            default: break
            }
        }
        for (start, slide) in score.glissandi where !slide.hidden && start.tick < to && slide.end.tick > from {
            func height(_ anchor: WrittenScore.Glissando.Anchor) -> Double {
                let line = score.lines[song.bar(anchor.tick)][anchor.staff]
                return centers[anchor.staff] - Double(anchor.pitch.step - line.clef(at: anchor.tick).center) / 2
            }
            let a = start.tick < from ? point(from) - axis.leading : point(start.tick) + 0.85
            let target = slide.end.tick
            let boundary = score.measures[song.bar(target)].start == target
            let b = target >= to ? edge : (boundary ? axis.barline(at: target) : point(target)) - 0.75
            let y = height(start)
            let z = height(slide.end)
            if b > a {
                line(a, y, b, z, 0.13)
                if b - a > 4 { text("gliss.", (a + b) / 2, (y + z) / 2 - 0.5, 1.28, italic: true, centered: true) }
            }
        }
        if annotate {
            for tempo in song.map.values where (from..<to).contains(tempo.tick) && score.tempoMarks.contains(tempo.tick)
            {
                let x = point(tempo.tick)
                if let words = score.tempoWords[tempo.tick] {
                    text(String(words.prefix(48)), x - 0.85, top - 6.55, 1.72, right: true, fit: true)
                }
                glyph(0xeca5, x, top - 6.8, factor: 0.83)
                text("= \(Int(tempo.bpm.rounded()))", x + 0.9, top - 6.55, 1.72)
            }
            for item in song.markers where (from..<to).contains(item.tick) {
                text(String(item.name.prefix(24)), point(item.tick), labelY, 1.25, italic: true, fit: true)
            }
        }
    }

    private func drawBrace(_ left: Double, _ top: Double, _ bottom: Double) {
        let brace = path(0xe000)
        let bounds = brace.boundingBoxOfPath
        ctx.saveGState()
        let width = min(1.42, (bottom - top) * 0.14)
        ctx.translateBy(x: left - width - 0.48, y: bottom)
        ctx.scaleBy(x: width / bounds.width, y: -(bottom - top) / bounds.height)
        ctx.translateBy(x: -bounds.minX, y: -bounds.minY)
        ctx.addPath(brace)
        ctx.fillPath()
        ctx.restoreGState()
    }

    private func drawMarks(_ chord: Chord, x: Double, stem: Stem, mid: Double, center: Int) {
        let marks = chord.marks
        let up = stem.up
        let whole = chord.rhythm.denominator == 1
        let high = min(mid - 2, up && !whole ? stem.tip : stem.high)
        let low = max(mid + 2, up || whole ? stem.low : stem.tip)
        var above = high - 1
        var below = low + 1
        func centered(_ code: Int, y: Double) {
            glyph(code, x, y + path(code).boundingBoxOfPath.midY)
        }
        for accent in marks.articulations {
            if accent != .fermata && (marks.below ?? up) {
                centered(accent.rawValue + 1, y: below)
                below += 1.05
            } else {
                centered(accent.rawValue, y: above)
                above -= 1.05
            }
        }
        if let ornament = marks.ornament {
            let code: Int
            switch ornament {
            case .trill: code = 0xe566
            case .turn: code = 0xe567
            case .invertedTurn: code = 0xe568
            case .mordent: code = 0xe56d
            case .invertedMordent: code = 0xe56c
            }
            centered(code, y: min(above - 0.5, mid - 4.3))
        }
        if let roll = marks.roll {
            let u = min(x, point(chord.tick)) - 1.55 - Double(chord.columns) * 1.02
            let a = stem.high - 0.64
            let b = stem.low + 0.64
            let n = max(2, Int((b - a).rounded()))
            let segment = (b - a) / Double(n)
            ctx.move(to: CGPoint(x: u, y: a))
            for i in 0..<n {
                let y = a + Double(i) * segment
                ctx.addCurve(
                    to: CGPoint(x: u, y: y + segment),
                    control1: CGPoint(x: u - 0.68, y: y + segment * 0.4),
                    control2: CGPoint(x: u + 0.68, y: y + segment * 0.6))
            }
            ctx.setLineWidth(0.28)
            ctx.strokePath()
            if roll != .plain {
                let y = roll == .down ? b + 0.58 : a - 0.58
                for d in [-0.47, 0.47] { line(u, y, u + d, y + (roll == .down ? -0.75 : 0.75), 0.23) }
            }
        }
        if !marks.grace.isEmpty { drawGrace(chord, x: x, mid: mid, center: center) }
        if let lyric = marks.lyric { text(String(lyric.prefix(24)), x - 0.45, max(mid + 5, below + 1), 1.42) }
    }

    private func drawGrace(_ chord: Chord, x: Double, mid: Double, center: Int) {
        let marks = chord.marks
        let grace = marks.grace
        let width = Double(chord.end - chord.tick) * axis.unitsPerTick
        let edge = marks.graceAfter ? x + width : x - 0.5
        let spacing = marks.graceAfter ? min(1.45, max(0.55, (width - 1.6) / Double(grace.count))) : 1.12
        let start = edge - Double(grace.count) * spacing
        var first = 0
        while first < grace.count {
            let staff = grace[first].staff
            let origin = staff.map { staffCenters[$0] } ?? mid
            let clef = grace[first].clef?.center ?? center
            var end = first + 1
            while end < grace.count, !grace[end].beamStart, grace[end].staff == staff { end += 1 }
            let up = origin >= mid
            let sign = up ? 1.0 : -1.0
            let ys = grace[first..<end].map { group in
                group.heads.map { origin - Double($0.pitch.step - clef) / 2 }
            }
            let tip = (up ? ys.joined().min() ?? origin : ys.joined().max() ?? origin) - sign * 2.25
            let left = start + Double(first) * spacing + sign * 0.34
            for i in first..<end {
                let u = start + Double(i) * spacing
                let stem = u + sign * 0.34
                let heights = ys[i - first]
                for (head, y) in zip(grace[i].heads, heights) where !head.hidden {
                    if let alt = head.accidental {
                        glyph(alt == -2 ? 0xe264 : alt == 2 ? 0xe263 : 0xe261 + alt, u - 0.68, y, factor: 0.64)
                    }
                    let steps = Int(abs(y - origin))
                    if steps >= 3 {
                        for j in 3...steps {
                            let ledger = origin + (y < origin ? -1 : 1) * Double(j)
                            line(u - 0.57, ledger, u + 0.57, ledger)
                        }
                    }
                    glyph(0xe0a4, u, y, factor: 0.7)
                    if grace[i].staff != nil && !head.muted && head.off > head.on {
                        heads.append(InkHead(x: u, y: y, on: head.on, off: head.off, value: 4, small: true))
                    }
                }
                line(stem, up ? heights.max() ?? origin : heights.min() ?? origin, stem, tip)
                if grace[i].slash { line(stem - 0.6, tip + 1.65, stem + 0.62, tip + 0.55, 0.11) }
                if grace[i].slur, let bottom = heights.max() {
                    let finish = marks.graceAfter ? point(chord.end) : x
                    arc(u, finish, bottom + 0.55, true, dense: false)
                }
            }
            if end - first == 1 {
                glyph(0xe240 + (marks.graceBeams - 1) * 2 + (up ? 0 : 1), left, tip, factor: 0.6, centered: false)
            } else {
                for j in 0..<marks.graceBeams {
                    let y = tip + sign * Double(j) * 0.44
                    line(left, y, left + Double(end - first - 1) * spacing, y, 0.26)
                }
            }
            first = end
        }
    }

    private func tremoloLines(_ first: Stem, _ second: Stem?, strokes: Int) {
        if first.chord.rhythm.denominator == 1 {
            // Whole notes have no stems. Centre a short, sloped tremolo
            // between the written heads instead of drawing a continuous beam.
            let x = (first.headX + (second?.headX ?? first.headX)) / 2
            let y = min(first.high, second?.high ?? first.high) - 2.2
            let radius = second.map { min(3.6, abs($0.headX - first.headX) * 0.34) } ?? 0.8
            for i in 0..<strokes {
                let offset = (Double(i) - Double(strokes - 1) * 0.5) * 0.73
                line(x - radius, y + offset + 0.36, x + radius, y + offset - 0.36, 0.46)
            }
            return
        }
        let a = first.x + (second == nil ? -0.62 : 0.34)
        let b = second.map { $0.x - 0.34 } ?? (first.x + 0.62)
        func center(_ stem: Stem) -> Double { stem.tip + (stem.up ? 1.55 : -1.55) }
        let y = center(first)
        let delta = second.map { max(-1.8, min(1.8, center($0) - y)) } ?? -0.48
        for i in 0..<strokes {
            let offset = (Double(i) - Double(strokes - 1) * 0.5) * 0.62
            line(a, y + offset, b, y + delta + offset, 0.36)
        }
    }
}
