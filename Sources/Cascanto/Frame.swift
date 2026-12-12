import Foundation

typealias Vec = SIMD4<Float>

struct PianoLayout {
    struct Key {
        let x: Float, width: Float, black: Bool
        var middle: Float { x + width / 2 }
    }
    static func black(_ pitch: Int) -> Bool {
        switch pitch % 12 {
        case 1, 3, 6, 8, 10: true
        default: false
        }
    }
    let pitches: ClosedRange<Int>, width: Float
    private let keys: [Key]
    init(range: KeyRange, extent: ClosedRange<Int>, width screen: Float) {
        var low = 21
        var high = 108
        switch range {
        case .automatic:
            if extent.lowerBound < 21 || extent.upperBound > 108 {
                low = 0
                high = 127
            }
        case .piano: break
        case .fit:
            low = max(0, extent.lowerBound - 2)
            high = min(127, extent.upperBound + 2)
            while high - low < 23 {
                low = max(0, low - 1)
                high = min(high + 1, 127)
            }
            if Self.black(low) { low -= 1 }
            if Self.black(high) { high += 1 }
        case .full:
            low = 0
            high = 127
        }
        pitches = low...high
        let count = pitches.filter { !Self.black($0) }.count
        let step = screen / Float(count)
        width = step
        var white = 0
        var result = [Key]()
        for p in pitches {
            let black = Self.black(p)
            let w = black ? step * 0.617 : step
            let left = Float(white) * step - (black ? w / 2 : 0)
            result.append(Key(x: left, width: w, black: black))
            if !black { white += 1 }
        }
        keys = result
    }
    subscript(_ pitch: Int) -> Key { keys[pitch - pitches.lowerBound] }
}

struct Instance {
    let rect: Vec, color: Vec, edge: Vec, params: Vec
}
struct Uniforms {
    let width: Float, height: Float, strike: Float, split: Float
}

struct Stage {
    let width: Int, height: Int, split: Int
    init(width: Int, height: Int, divider: Double) {
        self.width = width
        self.height = height
        split = max(1, Int((Double(height) * divider).rounded()))
    }
    func key(song: Song, tick: Int, options: ScoreOptions) -> SystemKey {
        let lead = song.firstBar(options)
        let first = lead + max(0, song.bar(tick) - lead) / options.pageStride * options.pageStride
        return SystemKey(id: song.id, first: first, width: width, height: split, options: options)
    }
}

/// Retains instance storage across redraws. Both halves are submitted together.
final class Frame {
    private(set) var items = [Instance]()
    private var keys = [Vec](repeating: .zero, count: 128)
    private var energy = [Float](repeating: 0, count: 128)
    private var mist = [Instance]()
    private var bars = [Instance]()
    private var layout: PianoLayout?
    private var lastWidth = 0, lastMode = KeyRange.piano, lastID: UUID?
    private var lastTrail = [Double](repeating: -.infinity, count: 128)
    @inline(__always) private func add(
        _ kind: Float, _ rect: Vec, _ color: Vec, _ amp: Float = 1,
        _ a: Float = 0, _ b: Float = 0
    ) {
        items.append(Instance(rect: rect, color: color, edge: .zero, params: Vec(kind, amp, a, b)))
    }
    func make(stage: Stage, song: Song, time: Double, settings s: Settings, page: SystemImage?) -> Uniforms {
        items.removeAll(keepingCapacity: true)
        mist.removeAll(keepingCapacity: true)
        bars.removeAll(keepingCapacity: true)
        let w = Float(stage.width)
        let h = Float(stage.height)
        let split = Float(stage.split)
        let look = s.look
        let keyboard = max(1, min((h - split) * Float(look.keyHeight), w * 0.112))
        let strike = h - keyboard
        let horizon = strike - split
        let tick = song.map.tick(time)
        if let page {
            let dx = w / Float(page.key.width)
            let dy = split / Float(page.key.height)
            let sx = Float(page.scale) * dx
            let resize = Vec(dx, dy, dx, dy)
            add(1, Vec(0, 0, w, split), .zero)
            page.visitActive(at: tick) { head in
                let stamp = page.masks.placement(head, scale: page.scale)
                items.append(
                    Instance(
                        rect: stamp.rect * resize, color: s.highlight.vector, edge: stamp.uv,
                        params: Vec(2, Float(NoteheadMasks.ink), 0, 0)))
            }
            let x = Float(page.cursor(tick)) * sx
            add(0, Vec(x - max(0.65, 0.065 * sx), 0, max(1.3, 0.13 * sx), split), s.cursor.vector * Vec(1, 1, 1, 0.72))
        } else {
            add(0, Vec(0, 0, w, split), Vec(0.994, 0.991, 0.979, 1))
        }

        if lastWidth != stage.width || lastMode != s.keys || lastID != song.id {
            layout = PianoLayout(range: s.keys, extent: song.extent, width: w)
            lastWidth = stage.width
            lastMode = s.keys
            lastID = song.id
        }
        let piano = layout!
        let unit = piano.width
        let glow = Float(s.glow)
        add(3, Vec(0, split, w, horizon), look.background.vector)
        for k in piano.pitches {
            keys[k] = .zero
            energy[k] = 0
            lastTrail[k] = -.infinity
            if (look.guides && k % 12 == 0) || (s.beats && k % 12 == 5) {
                add(
                    0, Vec(piano[k].x, split, max(1, w / 1760), horizon),
                    Vec(0.84, 0.84, 0.96, k % 12 == 0 ? 0.10 : 0.05))
            }
        }
        let speed = horizon / Float(s.fallTime)
        if s.beats {
            for bar in song.measures.dropFirst(song.bar(Int(tick))) {
                if song.map.seconds(bar.start) > time + s.fallTime { break }
                for b in stride(from: bar.start, to: bar.end, by: bar.meter.beat(song.ppq)) {
                    let y = strike - Float(song.map.seconds(b) - time) * speed
                    if y >= split && y <= strike {
                        add(0, Vec(0, y, w, max(1, w / 1700)), Vec(1, 1, 1, b == bar.start ? 0.18 : 0.064))
                    }
                }
            }
        }
        if glow > 0 {
            add(8, Vec(-w / 2, strike - unit * 1.65, 2 * w, unit * 3.3), look.flare.vector, glow * 0.17, 0.66, 0)
        }
        let history = s.trails && glow > 0 ? look.trailLength : 0
        song.visit(from: time - history, through: time + s.fallTime) { n in
            guard piano.pitches.contains(n.pitch) else { return }
            let key = piano[n.pitch]
            let color: Vec
            switch s.style {
            case .tracks: color = look.palette[(song.trackCount == 1 ? Int(n.channel) : n.track) % 8].vector
            case .duet: color = n.pitch < s.score.splitPitch ? look.fill.vector : look.flare.vector
            default: color = look.fill.vector
            }
            let light = (s.style == .tracks || s.style == .duet) ? color : look.flare.vector
            let force = Float(min(1, Double(n.velocity) * s.velocity / 110))
            let age = time - n.start
            let isActive = age >= 0 && time < n.end
            if isActive {
                keys[n.pitch] = color
                energy[n.pitch] = max(
                    energy[n.pitch], (0.5 + force * 0.55) * (0.56 + 0.65 * max(0, 1 - Float(age) * 5)))
            }
            if history > 0 && age >= 0 && age < history && n.start - lastTrail[n.pitch] > history / 7 {
                lastTrail[n.pitch] = n.start
                let t = Float(age / history)
                let seed = Float((n.tick &* 31 &+ n.pitch &* 19) & 1023)
                let drift = sin(seed) * t * unit * 1.96
                let cx = key.middle + drift
                let cy = strike - t * min(unit * 6, horizon * 0.74)
                let size = unit * (1.3 + 1.6 * t)
                mist.append(
                    Instance(
                        rect: Vec(cx - size * 0.5, cy - size * 0.82, size, size * 1.64),
                        color: light, edge: .zero, params: Vec(10, glow * (1 - t) * force * 0.76, t, seed)))
            }
            guard n.end > time else { return }
            let bottom = min(strike + unit * 0.6, strike + Float(age) * speed)
            let top = max(split - unit, min(bottom - max(2, w / 900), strike - Float(n.end - time) * speed))
            let bw = max(1.5, key.width * Float(look.barWidth))
            let bh = max(1.5, bottom - top)
            let edge = look.coloredEdges ? (color * 0.55 + Vec(repeating: 0.45)) : look.edge.vector
            let x = key.middle - bw * 0.5
            if glow > 0 && bars.count < 3500 {
                let halo = min(unit * 1.1, bw)
                add(
                    8, Vec(x - halo, top - halo, bw + 2 * halo, bh + 2 * halo), color, glow * 0.24 * force,
                    bw / (bw + 2 * halo), bh / (bh + 2 * halo))
            }
            let intensity = (key.black ? 0.70 : 0.96) * (0.68 + 0.38 * force)
            bars.append(
                Instance(
                    rect: Vec(x, top, bw, bh), color: color, edge: edge,
                    params: Vec(look.facets ? 4 : 5, intensity, Float(look.edgeWidth) * w / 1500, Float(look.rounding)))
            )
        }
        items.append(contentsOf: bars)
        items.append(contentsOf: mist)
        add(0, Vec(0, strike, w, keyboard), Vec(0.035, 0.033, 0.05, 1))
        for black in [false, true] {
            for pitch in piano.pitches where piano[pitch].black == black {
                let key = piano[pitch]
                add(
                    black ? 7 : 6, Vec(key.x, strike, key.width, keyboard * (black ? 0.64 : 1)), keys[pitch],
                    energy[pitch])
            }
        }
        if glow > 0 {
            add(0, Vec(0, strike - max(1, w / 1200), w, max(1, w / 1100)), look.edge.vector * Vec(1, 1, 1, glow * 0.76))
            for k in piano.pitches where energy[k] > 0 {
                let size = unit * 5.3
                let color = s.style == .tracks || s.style == .duet ? keys[k] : look.flare.vector
                add(
                    9, Vec(piano[k].middle - size / 2, strike - size * 0.36, size, size * 0.72), color, glow * energy[k]
                )
            }
        }
        return Uniforms(width: w, height: h, strike: strike, split: split)
    }
}
