import CoreText
import Foundation

struct SystemKey: Hashable, Sendable {
    let id: UUID, first: Int, width: Int, height: Int, options: ScoreOptions
    func next() -> Self {
        Self(id: id, first: first + options.pageStride, width: width, height: height, options: options)
    }
}
struct InkHead: Sendable {
    let x: Double, y: Double, on: Int, off: Int, value: Int
}

/// The three Bravura heads, rasterized once per page at the same scale and
/// fractional pixel origins as the Core Text batch on the paper.
struct NoteheadMasks: Sendable {
    static let ink = 0.065
    private static let phases = 4, padding = 2
    private let glyphs: [CGGlyph], centers: [Double]
    private let cellWidth: Int, cellHeight: Int
    let width: Int, height: Int, pixels: Data

    init?(font: CTFont, scale: Double) {
        let codes: [UniChar] = [0xe0a2, 0xe0a3, 0xe0a4]
        var glyphs = [CGGlyph](repeating: 0, count: codes.count)
        guard CTFontGetGlyphsForCharacters(font, codes, &glyphs, codes.count) else { return nil }
        self.glyphs = glyphs
        let bounds = glyphs.compactMap { CTFontCreatePathForGlyph(font, $0, nil)?.boundingBoxOfPath }
        guard bounds.count == glyphs.count else { return nil }
        centers = bounds.map { $0.midX * scale }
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
        CTFontDrawGlyphs(font, symbols, locations, symbols.count, ctx)
        guard let bytes = ctx.data else { return nil }
        pixels = Data(bytes: bytes, count: width * height)
    }

    /// Quantize only the raster origin. Keep the exact attack coordinates for timing.
    func placement(_ head: InkHead, scale: Double) -> (glyph: CGGlyph, origin: CGPoint, rect: Vec, uv: Vec) {
        let index = head.value == 1 ? 0 : head.value == 2 ? 1 : 2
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

    init(tick: Int, previous: Int, fifths: Int, meter: Meter?, headerKeys: Int? = nil) {
        self.tick = tick
        var symbols = [Symbol]()
        let signWidth = 0.98
        var x = headerKeys != nil ? 6.8 : 0.0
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
    let anchors: [Anchor]
    let unitsPerTick: Double, gap: Double, leading: Double, trailingBar: Double, width: Double

    fileprivate init(measures: ArraySlice<Measure>, bars: Int, boundaries: [ScoreBoundary], minimumWidth: Double) {
        let first = measures.first!.start
        let last = measures.last!
        let ticks = last.end - last.start
        let span = last.end - first + (bars - measures.count) * ticks
        let padding = 5.25
        let inset = padding * 0.56
        let gaps = bars + boundaries.count - measures.count
        let reserved = boundaries.reduce(0.0) { $0 + $1.width } + Double(gaps) * padding
        // Even an unusually dense sequence of changes must leave room for time to advance.
        width = max(minimumWidth, reserved + Double(bars) * 8 + 0.5)
        let scale = (width - 0.5 - reserved) / Double(span)
        unitsPerTick = scale
        gap = padding
        leading = inset
        trailingBar = Double(ticks) * scale + padding
        var starts = [Anchor]()
        var offset = inset + boundaries[0].width
        starts.append(Anchor(tick: first, x: offset, jump: 0))
        for boundary in boundaries.dropFirst() {
            let jump = padding + boundary.width
            offset += jump
            let x = offset + Double(boundary.tick - first) * scale
            starts.append(Anchor(tick: boundary.tick, x: x, jump: jump))
        }
        starts.append(Anchor(tick: last.end, x: offset + Double(last.end - first) * scale, jump: 0))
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
        index.visit(heads, from: at, through: at, start: { $0.on }, end: { $0.off }, body)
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
        boundaries = ScoreBoundary.system(measures, song: song, showKeys: key.options.useKeySignatures)
        // Hold the staff scale fixed across page turns. Leave space for ledger lines,
        // stems and the tempo annotation even for the full 0...127 MIDI range.
        let excess = max(0, 21 - extent.lowerBound, extent.upperBound - 108)
        let vertical = 50.0 + Double(excess) * 0.80
        let minimumWidth = max(Double(key.width) * vertical / Double(key.height), Double(bars) * 28.5 + 13)
        axis = ScoreAxis(measures: measures, bars: bars, boundaries: boundaries, minimumWidth: minimumWidth)
        let s = Double(key.width) / axis.width
        guard let provider = CGDataProvider(url: Assets.root.appendingPathComponent("Bravura.otf") as CFURL),
            let face = CGFont(provider)
        else { return nil }
        scale = s
        w = axis.width
        h = Double(key.height) / s
        labelY = 1.9
        font = CTFontCreateWithGraphicsFont(face, 4, nil, nil)
        guard let masks = NoteheadMasks(font: font, scale: s) else { return nil }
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
    private func text(_ string: String, _ x: Double, _ y: Double, _ size: Double = 1.28, italic: Bool = false) {
        let f = CTFontCreateWithName((italic ? "TimesNewRomanPS-ItalicMT" : "TimesNewRomanPSMT") as CFString, size, nil)
        let attributes = [NSAttributedString.Key(kCTFontAttributeName as String): f]
        let l = CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: attributes))
        ctx.saveGState()
        ctx.translateBy(x: x, y: y)
        ctx.scaleBy(x: 1, y: -1)
        ctx.textMatrix = .identity
        ctx.textPosition = .zero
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
        let options = key.options
        let notation = Notation(song: song, options: options)
        let upper = h / 2 - 5.95
        let lower = h / 2 + 8.05
        let top = upper - 2
        let bottom = lower + 2
        let left = 2.5
        let right = w - 0.5
        let first = key.first
        let last = min(first + options.bars, song.measures.count)
        let brace = path(0xe000)
        let bounds = brace.boundingBoxOfPath
        ctx.saveGState()
        ctx.translateBy(x: left - 1.9, y: bottom)
        ctx.scaleBy(x: 1.42 / bounds.width, y: -(bottom - top) / bounds.height)
        ctx.translateBy(x: -bounds.minX, y: -bounds.minY)
        ctx.addPath(brace)
        ctx.fillPath()
        ctx.restoreGState()
        line(left, top, left, bottom, 0.15)
        for mid in [upper, lower] {
            for j in -2...2 { line(left, mid + Double(j), right, mid + Double(j)) }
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
        var pedalChannels: UInt16 = 0
        func pedal(_ event: Change) {
            let channel = UInt16(1) << (event.status & 15)
            if event.b >= 64 { pedalChannels |= channel } else { pedalChannels &= ~channel }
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
                    text(String(format: "%.2f", bpm), u, labelY, 1.36)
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
                    text(String(item.name.prefix(24)), point(item.tick), h - 1.1, 1.25, italic: true)
                }
                let firstControl = song.controls.boundary { $0.tick >= m.start }
                for item in song.controls.dropFirst(firstControl).prefix(while: { $0.tick < m.end })
                where item.a == 64 && item.status >> 4 == 11 {
                    let wasDown = pedalChannels != 0
                    pedal(item)
                    guard wasDown != (pedalChannels != 0) else { continue }
                    let u = point(item.tick)
                    if let previous = pedals.last, u - previous.x < 2.5 {
                        if previous.down { continue }
                        pedals.removeLast()
                    }
                    pedals.append((u, pedalChannels != 0))
                }
            }
            drawStaff(a, plan: topLine, upper: true, mid: upper, measure: m)
            drawStaff(b, plan: bottomLine, upper: false, mid: lower, measure: m)
            line(end, top, end, bottom, i == song.measures.count - 1 ? 0.36 : 0.105)
            if i == song.measures.count - 1 { line(end - 0.54, top, end - 0.54, bottom) }
        }
        let finalTick = song.measures[last - 1].end
        var x = axis.barline(at: finalTick)
        // Only ties that actually leave the system end at its right edge.
        for (target, origin) in pendingTies where target.tick == finalTick {
            tie(origin.x, x - 0.08, origin.y, origin.below, dense: origin.dense)
        }
        for _ in last..<(first + options.bars) {
            for mid in [upper, lower] { glyph(0xe4e3, x + axis.trailingBar / 2, mid - 1) }
            x += axis.trailingBar
            line(x, top, x, bottom)
        }
        for item in pedals {
            glyph(item.down ? 0xe650 : 0xe655, item.x, h - 2.9, factor: 0.74)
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

    private struct StaffPlan {
        var up: [Bool]
        var beams: [[Int]]
    }

    /// Determine whole groups before placing noteheads. This keeps stems on
    /// one side of a beam, even across wide bass arpeggios and voice crossings.
    private func plan(
        _ staff: [Chord], upper: Bool, measure: Measure, ppq: Int
    ) -> StaffPlan {
        let beat = measure.meter.beat(ppq)
        let center = upper ? 34 : 22
        var voices = [Int: [Int]]()
        var result = StaffPlan(up: Array(repeating: upper, count: staff.count), beams: [])
        for (index, chord) in staff.enumerated() where !chord.rest {
            voices[chord.voice, default: []].append(index)
        }
        for voice in voices.keys.sorted() {
            let indices = voices[voice]!
            var i = 0
            while i < indices.count {
                let at = indices[i]
                let first = staff[at]
                var j = i + 1
                if first.rhythm.beams > 0 {
                    // Four straight eighths form a half-bar group in 4/4.
                    // Subdivided beats and tuplets retain their individual beams.
                    let pair =
                        measure.meter == Meter() && first.rhythm.denominator == 8
                        && first.rhythm.dots == 0 && first.rhythm.tuplet == 0
                        && (first.tick - measure.start) % (2 * beat) == 0
                        && i + 3 < indices.count
                        && (1...3).allSatisfy { k in
                            let c = staff[indices[i + k]]
                            return c.rhythm.denominator == 8 && c.rhythm.dots == 0
                                && c.rhythm.tuplet == 0 && c.tick == first.tick + k * ppq / 2
                        }
                    let span = pair ? beat * 2 : beat
                    let group = (first.tick - measure.start) / span
                    let boundary = axis.anchors[axis.anchors.boundary { $0.tick > first.tick }].tick
                    while j < indices.count {
                        let c = staff[indices[j]]
                        guard c.tick < boundary, c.rhythm.beams > 0, staff[indices[j - 1]].end == c.tick,
                            (c.tick - measure.start) / span == group,
                            first.rhythm.tuplet == c.rhythm.tuplet,
                            first.rhythm.tuplet == 0 || j - i < first.rhythm.tuplet
                        else { break }
                        j += 1
                    }
                }
                let group = Array(indices[i..<j])
                let up: Bool
                let lowAccompaniment =
                    !upper && group.count > 1
                    && group.allSatisfy {
                        let heads = staff[$0].heads
                        return heads.count <= 3 && heads.first!.pitch.step < center
                    }
                if lowAccompaniment {
                    up = true
                } else if voices.count > 1 {
                    up = voice.isMultiple(of: 2) == upper
                } else if upper {
                    up = true
                } else {
                    let distance = group.reduce(0) { sum, k in
                        let heads = staff[k].heads
                        return sum + heads.first!.pitch.step + heads.last!.pitch.step - center * 2
                    }
                    // Low accompaniment uses an upper beam. Wide block chords
                    // keep the beam outside the lower staff.
                    let limit = first.rhythm.beams == 0 ? 0 : -4 * group.count
                    up = distance < limit && (group.count == 1 || first.heads.count < 6)
                }
                for k in group { result.up[k] = up }
                if first.rhythm.denominator > 1 { result.beams.append(group) }
                i = j
            }
        }
        return result
    }

    private struct TieTarget: Hashable {
        let upper: Bool, pitch: Pitch, tick: Int
    }
    private struct TieStart {
        let x: Double, y: Double, below: Bool, dense: Bool
    }
    private var pendingTies = [TieTarget: TieStart]()

    private struct Stem {
        let x: Double, low: Double, high: Double, up: Bool, chord: Chord
        var tip: Double {
            let length = 3.35 + Double(max(0, chord.rhythm.beams - 1)) * 0.68
            return up ? high - length : low + length
        }
    }
    private func drawStaff(_ staff: [Chord], plan: StaffPlan, upper: Bool, mid: Double, measure: Measure) {
        var stems = [Int: Stem](minimumCapacity: staff.count)
        let center = upper ? 34 : 22
        for (index, chord) in staff.enumerated() {
            // Rhythm analysis chooses the printed duration and beaming.
            // Stems follow the first actual attack of the group.
            let u = point(chord.heads.lazy.map(\.on).min() ?? chord.tick)
            let r = chord.rhythm
            if chord.rest {
                // The geometric center can fall inside a mid-measure key change.
                let midpoint = Double(measure.start + measure.end) / 2
                let z = chord.wholeRest ? axis.x(midpoint) + axis.gap / 2 - axis.leading : u
                glyph(0xe4e3 + r.denominator.trailingZeroBitCount, z, mid - (r.denominator == 1 ? 1 : 0))
                dots(r.dots, z + 0.82, mid - 0.5)
                continue
            }
            let low = mid - Double(chord.heads.first!.pitch.step - center) / 2
            let high = mid - Double(chord.heads.last!.pitch.step - center) / 2
            let up = plan.up[index]
            let side = up ? 1.0 : -1.0
            var ledger = SIMD2<Int>(repeating: 0)
            // Compress accidental columns at the edge of a signature or page, never the onset.
            let limit = signatureSpaces.boundary { $0.upperBound > u }
            let left = limit == 0 ? 0 : signatureSpaces[limit - 1].upperBound
            let available = max(0, u - left - 1.90) / Double(max(1, chord.columns - 1))
            let columnStep = min(chord.accidentalFan ? 1.48 : 1.01, available)
            for i in chord.heads.indices {
                let head = chord.heads[up ? i : chord.heads.count - i - 1]
                let step = head.pitch.step - center
                let y = mid - Double(step) / 2
                let z = point(head.on)
                let slot = step < 0 ? 0 : 1
                ledger[slot] = max(ledger[slot], abs(step) / 2)
                if let alt = head.accidental {
                    glyph(
                        0xe261 + alt, z - 1.24 - Double(head.column) * columnStep, y
                    )
                }
                func drawHead(_ attack: Int, _ release: Int) {
                    let centerX = point(attack)
                    let ink = InkHead(x: centerX, y: y, on: attack, off: release, value: r.denominator)
                    let stamp = masks.placement(ink, scale: scale)
                    symbols.append(stamp.glyph)
                    locations.append(CGPoint(x: stamp.origin.x / scale, y: h - stamp.origin.y / scale))
                    dots(r.dots, centerX + 0.84, y - (step % 2 == 0 ? 0.5 : 0))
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
                        let target = TieTarget(upper: upper, pitch: head.pitch, tick: chord.tick)
                        if let origin = pendingTies.removeValue(forKey: target) {
                            tie(origin.x, z - edge, origin.y, origin.below, dense: origin.dense)
                        } else if chord.tick == measure.start {
                            tie(point(measure.start) - axis.leading - 0.18, z - edge, offset, below, dense: dense)
                        }
                    }
                    if head.outgoing {
                        let target = TieTarget(upper: upper, pitch: head.pitch, tick: chord.end)
                        pendingTies[target] = TieStart(x: z + edge, y: offset, below: below, dense: dense)
                    }
                }
            }
            // Each ledger line is stroked once, even for 88 simultaneous pitches.
            for slot in 0..<2 where ledger[slot] >= 3 {
                let z = u
                for j in 3...ledger[slot] {
                    let ly = mid + Double(slot == 0 ? j : -j)
                    line(z - 0.98, ly, z + 0.98, ly, 0.135)
                }
            }
            if r.denominator > 1 {
                stems[index] = Stem(x: u + side * 0.53, low: low, high: high, up: up, chord: chord)
            }
        }
        for group in plan.beams { beam(group.map { stems[$0]! }) }
    }
    private func beam(_ group: [Stem]) {
        let a = group.first!
        let b = group.last!
        let side = a.up ? 1.0 : -1.0
        let slope = max(-0.18, min(0.18, (b.tip - a.tip) / max(1, b.x - a.x)))
        var y = a.tip
        for s in group {
            let bound = s.tip - slope * (s.x - a.x)
            y = a.up ? min(y, bound) : max(y, bound)
        }
        func tip(_ x: Double) -> Double { y + slope * (x - a.x) }
        for i in group.indices {
            let s = group[i]
            let r = s.chord.rhythm
            line(s.x, (s.up ? s.low : s.high) - side * 0.14, s.x, tip(s.x), 0.125)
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
            if r.tuplet > 0 && i % r.tuplet == 0 && i + 1 < group.endIndex {
                let last = group[min(group.endIndex - 1, i + r.tuplet - 1)]
                let x = (s.x + last.x) / 2
                text(String(r.tuplet), x - 0.35, tip(x) - side * 0.94 + 0.45, 1.38, italic: true)
            }
        }
    }
}
