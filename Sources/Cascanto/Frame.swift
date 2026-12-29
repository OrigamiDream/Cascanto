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
    static func pitchRange(_ range: KeyRange, extent: ClosedRange<Int>) -> ClosedRange<Int> {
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
        return low...high
    }
    init(range: KeyRange, extent: ClosedRange<Int>, width screen: Float) {
        pitches = Self.pitchRange(range, extent: extent)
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
        split = Int((Double(height) * divider).rounded())
    }

    // Return the bottom margin to the score as the roll collapses.
    var rollFade: Double { min(1, Double(height - split) / (0.08 * Double(max(1, height)))) }

    // Lay out the entire system, including pedal marks and captions, above
    // the transition. Keep that space stable while adjusting blur strength.
    func notationHeight(for style: ScoreStyle) -> Int {
        guard style == .nocturne else { return split }
        let margin = min(Double(split) * 0.10, Double(height) * 0.05 * rollFade)
        return split - Int(margin.rounded())
    }

    func key(song: Song, tick: Int, options: ScoreOptions, style: ScoreStyle = .paper) -> SystemKey? {
        guard split > 0 else { return nil }
        let lead = song.firstBar(options)
        let first = lead + max(0, song.bar(tick) - lead) / options.pageStride * options.pageStride
        return SystemKey(
            id: song.revision, first: first, width: width, height: notationHeight(for: style), options: options)
    }
}

/// A live view samples both clocks. Offscreen stills use song time for both.
struct PlaybackSample {
    let now: Double
    let clock: Playhead?
}

/// A separate PCG hash stream for each onset. Sampling a burst at any age
/// gives the same trajectories, independent of the number of frames drawn.
private struct StrikeRandom {
    private var state: UInt32

    init(_ note: Note) {
        state = UInt32(truncatingIfNeeded: note.tick &* 128 &+ note.pitch)
    }

    mutating func next() -> Float {
        state = state &* 747_796_405 &+ 2_891_336_453
        let word = ((state >> ((state >> 28) + 4)) ^ state) &* 277_803_737
        return Float(((word >> 22) ^ word) >> 8) / 16_777_216
    }
}

/// Only the playhead can trigger a strike. Once triggered, its lifetime is
/// measured in host seconds, including time spent paused or past the last note.
private struct StrikeEffects {
    struct Trail {
        let birth: Double, pitch: Int, color: Vec, force: Float, random: StrikeRandom
    }
    struct KeyLight {
        static let fadeTime = 0.2
        var lastTrail = -Double.infinity, lastStrike = -Double.infinity, lastLit = -Double.infinity
        var color = Vec.zero
        var strength: Float = 0

        func intensity(at now: Double) -> Float {
            let release = max(0, 1 - Float((now - lastLit) / Self.fadeTime))
            return strength * release * release
        }
    }
    private(set) var trails = [Trail]()
    private(set) var lights = [KeyLight](repeating: KeyLight(), count: 128)
    private var lastPosition: Double?
    private var epoch: Double?
    private(set) var now = 0.0
    private var rate = 1.0
    private var firstOnset: Double?
    private var lifetime = 0.0

    static func trailLifetime(_ settings: Settings) -> Double {
        settings.trails && settings.glow > 0 ? settings.look.trailLength : 0
    }

    /// Return the earliest time to query, including short notes that started
    /// and ended between frames. Paused views only need the visible roll.
    mutating func begin(time: Double, sample: PlaybackSample?, settings: Settings) -> Double {
        let clock = sample?.clock
        now = sample?.now ?? time
        rate = clock?.rate ?? 1
        lifetime = Self.trailLifetime(settings)
        trails.removeAll { now - $0.birth >= lifetime }

        if sample == nil {
            firstOnset = 0
        } else if let clock, now >= clock.hostTime {
            // On resume, don't re-emit an onset exactly at the paused position.
            if let lastPosition, epoch == clock.hostTime || lastPosition == clock.position {
                firstOnset = lastPosition.nextUp
            } else {
                firstOnset = clock.position
            }
            lastPosition = time
            epoch = clock.hostTime
        } else {
            firstOnset = nil
        }
        guard let firstOnset else { return time }
        let history = settings.glow > 0 ? max(KeyLight.fadeTime, lifetime) : 0
        return min(time, max(firstOnset, time - history * rate))
    }

    mutating func visit(_ note: Note, time: Double, light: Vec, force: Float) {
        guard let firstOnset else { return }
        let k = note.pitch
        if note.start >= firstOnset {
            let birth = now - (time - note.start) / rate
            lights[k].lastStrike = birth
            if now - birth < lifetime && birth - lights[k].lastTrail > lifetime / 7 {
                lights[k].lastTrail = birth
                trails.append(Trail(birth: birth, pitch: k, color: light, force: force, random: StrikeRandom(note)))
            }
        }
        // Let each key decay independently on release, even for a staccato
        // note that passed entirely between two samples of the playhead.
        guard time < note.end || note.start >= firstOnset else { return }
        let lit = now - max(0, time - note.end) / rate
        let attack = max(0, 1 - Float((lit - lights[k].lastStrike) / KeyLight.fadeTime))
        let strength = (0.42 + force * 0.68) * (0.68 + 0.58 * attack * attack)
        if lit > lights[k].lastLit || (lit == lights[k].lastLit && strength > lights[k].strength) {
            lights[k].lastLit = lit
            lights[k].color = light
            lights[k].strength = strength
        }
    }
}

/// Retains instance storage across redraws. Both halves are submitted together.
final class Frame {
    /// Real seconds from playback start. Trails start on attack, but the
    /// last key to release may belong to an earlier, longer note.
    static func effectsEnd(song: Song, settings: Settings) -> Double {
        guard settings.divider < 1, settings.glow > 0 else { return 0 }
        // The duration preview uses the editor song before the movie is prepared.
        var attack = 0
        var release = 0
        for lane in song.lanes where !song.mutedLines.contains(lane.id) {
            attack = max(attack, lane.lastAttack)
            release = max(release, lane.end)
        }
        guard release > 0 else { return 0 }
        return max(
            song.map.seconds(attack) / settings.rate + StrikeEffects.trailLifetime(settings),
            song.map.seconds(release) / settings.rate + StrikeEffects.KeyLight.fadeTime)
    }

    private(set) var items = [Instance]()
    private(set) var scoreStart = 0
    private(set) var animating = false
    private var effects = StrikeEffects()
    private var keys = [Vec](repeating: .zero, count: 128)
    private var whiteBars = [Instance]()
    private var blackBars = [Instance]()
    private var layout: PianoLayout?
    private var lastWidth = 0, lastMode = KeyRange.piano, lastID: UUID?
    @inline(__always) private func add(
        _ kind: Float, _ rect: Vec, _ color: Vec, _ amp: Float = 1,
        _ a: Float = 0, _ b: Float = 0
    ) {
        items.append(Instance(rect: rect, color: color, edge: .zero, params: Vec(kind, amp, a, b)))
    }
    func make(
        stage: Stage, song: Song, time: Double, settings s: Settings, page: SystemImage?, sample: PlaybackSample? = nil
    ) -> Uniforms {
        items.removeAll(keepingCapacity: true)
        whiteBars.removeAll(keepingCapacity: true)
        blackBars.removeAll(keepingCapacity: true)
        animating = false
        let w = Float(stage.width)
        let h = Float(stage.height)
        let split = Float(stage.split)
        // A movie's clock keeps advancing after the final release. Leave
        // the score and beat lines in place while the effects finish.
        let position = min(time, song.duration)
        let tick = song.map.tick(position)
        let night = s.scoreStyle == .nocturne
        // The roll has its own full-window coordinate system. Dragging the
        // overlay must never move the strike line or change the falling speed.
        let keyboard = max(1, h * Float(s.look.keyHeight))
        let strike = split == h ? h : h - keyboard
        if night || split < h {
            add(3, Vec(0, 0, w, night ? h : strike), s.look.background.vector)
        }
        if split < h {
            roll(stage: stage, strike: strike, song: song, time: time, position: position, tick: tick,
                 settings: s, sample: sample)
        }
        scoreStart = items.count
        if split > 0, let page {
            let notationHeight = Float(stage.notationHeight(for: s.scoreStyle))
            let dx = w / Float(page.key.width)
            let dy = notationHeight / Float(page.key.height)
            let sx = Float(page.scale) * dx
            let resize = Vec(dx, dy, dx, dy)
            add(1, Vec(0, 0, w, notationHeight), .zero, Float(NoteheadMasks.ink), night ? 1 : 0)
            let highlight = night ? s.nocturne.highlight : s.highlight
            page.visitActive(at: tick) { head in
                let stamp = page.masks.placement(head, scale: page.scale)
                items.append(
                    Instance(
                        rect: stamp.rect * resize, color: highlight.vector, edge: stamp.uv,
                        params: Vec(2, Float(NoteheadMasks.ink), night ? 1 : 0, 0)))
            }
            let x = Float(page.cursor(tick)) * sx
            let cursor = night ? s.nocturne.cursor : s.cursor
            add(
                night ? 12 : 0, Vec(x - max(0.65, 0.065 * sx), 0, max(1.3, 0.13 * sx), split),
                cursor.vector * Vec(1, 1, 1, 0.72))
        } else if split > 0 && !night {
            add(0, Vec(0, 0, w, split), Vec(0.994, 0.991, 0.979, 1))
        }

        return Uniforms(width: w, height: h, strike: strike, split: split)
    }

    private func roll(
        stage: Stage, strike: Float, song: Song, time: Double, position: Double, tick: Double,
        settings s: Settings, sample: PlaybackSample?
    ) {
        let w = Float(stage.width)
        let keyboard = Float(stage.height) - strike
        let horizon = strike
        if lastID != song.revision || sample == nil { effects = StrikeEffects() }
        let from = effects.begin(time: time, sample: sample, settings: s)
        let look = s.look
        if lastWidth != stage.width || lastMode != s.keys || lastID != song.revision {
            layout = PianoLayout(range: s.keys, extent: song.extent, width: w)
            lastWidth = stage.width
            lastMode = s.keys
            lastID = song.revision
        }
        let piano = layout!
        let unit = piano.width
        let glow = Float(s.glow)
        for k in piano.pitches {
            keys[k] = .zero
            if (look.guides && k % 12 == 0) || (s.beats && k % 12 == 5) {
                add(
                    0, Vec(piano[k].x, 0, max(1, w / 1760), horizon),
                    Vec(0.84, 0.84, 0.96, k % 12 == 0 ? 0.10 : 0.05))
            }
        }
        let speed = horizon / Float(s.fallTime)
        if s.beats {
            for bar in song.measures.dropFirst(song.bar(Int(tick))) {
                if song.map.seconds(bar.start) > position + s.fallTime { break }
                for b in stride(from: bar.start, to: bar.end, by: bar.meter.beat(song.ppq)) {
                    let y = strike - Float(song.map.seconds(b) - position) * speed
                    if y >= 0 && y <= strike {
                        add(0, Vec(0, y, w, max(1, w / 1700)), Vec(1, 1, 1, b == bar.start ? 0.18 : 0.064))
                    }
                }
            }
        }
        if glow > 0 {
            add(8, Vec(0, strike - unit * 2, w, unit * 4), look.flare.vector, glow * 0.24)
        }
        // Include the leading glow before the bar itself enters the canvas.
        let margin = glow > 0 ? max(1.5, unit * Float(look.barWidth)) * 2 : 0
        let clipTop = -max(unit, margin * 2)
        var remainingHalos = 3500
        song.visit(from: from, through: time + s.fallTime + Double(margin / max(1, speed))) { n in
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
            if age >= 0 {
                if time < n.end { keys[n.pitch] = color }
                if glow > 0 { effects.visit(n, time: time, light: light, force: force) }
            }
            guard n.end > time else { return }
            let bottom = min(strike + unit * 0.6, strike + Float(age) * speed)
            let top = max(clipTop, min(bottom - max(2, w / 900), strike - Float(n.end - time) * speed))
            let bw = max(1.5, key.width * Float(look.barWidth))
            let bh = max(1.5, bottom - top)
            let edge = look.coloredEdges ? (color * 0.55 + Vec(repeating: 0.45)) : look.edge.vector
            let x = key.middle - bw * 0.5
            if glow > 0 && remainingHalos > 0 {
                let halo = bw * 2
                guard bottom + halo > 0 else { return }
                remainingHalos -= 1
                add(
                    8, Vec(x - halo, top - halo, bw + 2 * halo, bh + 2 * halo), color,
                    glow * (0.25 + 0.75 * force), halo, Float(look.rounding))
            }
            guard bottom > 0 else { return }
            let intensity = (key.black ? 0.70 : 0.96) * (0.68 + 0.38 * force)
            let bar = Instance(
                rect: Vec(x, top, bw, bh), color: color, edge: edge,
                params: Vec(look.facets ? 4 : 5, intensity, Float(look.edgeWidth) * w / 1500, Float(look.rounding)))
            if key.black { blackBars.append(bar) } else { whiteBars.append(bar) }
        }
        // Match the keyboard's stacking order while preserving onset order within each layer.
        items.append(contentsOf: whiteBars)
        items.append(contentsOf: blackBars)
        for trail in effects.trails where piano.pitches.contains(trail.pitch) {
            let t = Float((effects.now - trail.birth) / look.trailLength)
            drawTrail(trail, age: t, piano: piano, strike: strike, horizon: horizon, glow: glow)
            animating = true
        }
        add(0, Vec(0, strike, w, keyboard), Vec(0.035, 0.033, 0.05, 1))
        for black in [false, true] {
            for pitch in piano.pitches where piano[pitch].black == black {
                let key = piano[pitch]
                add(
                    black ? 7 : 6, Vec(key.x, strike, key.width, keyboard * (black ? 0.64 : 1)), keys[pitch],
                    keys[pitch].w)
            }
        }
        if glow > 0 {
            add(0, Vec(0, strike - max(1, w / 1200), w, max(1, w / 1100)), look.edge.vector * Vec(1, 1, 1, glow * 0.76))
            for k in piano.pitches {
                let flare = effects.lights[k]
                let intensity = flare.intensity(at: effects.now)
                guard intensity > 0 else { continue }
                let size = unit * (5.4 + 1.2 * intensity)
                add(
                    9, Vec(piano[k].middle - size / 2, strike - size * 0.4, size, size * 0.8),
                    flare.color, glow * intensity)
                animating = true
            }
        }
    }

    private func drawTrail(
        _ trail: StrikeEffects.Trail, age t: Float, piano: PianoLayout, strike: Float, horizon: Float, glow: Float
    ) {
        var random = trail.random
        let unit = piano.width
        let x = piano[trail.pitch].middle
        let energy = glow * (0.2 + 0.8 * trail.force)
        let rise = min(unit * (4 + 2 * random.next()), horizon * 0.78) * (0.65 + 0.4 * trail.force)
        let drift = (random.next() - 0.5) * 3.2
        let curl = (random.next() - 0.5) * 1.4
        let lift = t * (1.65 - 0.65 * t)
        let wind = drift * lift + curl * sin(.pi * t)
        let center = x + wind * unit
        let y = strike - rise * lift
        let width = unit * (1.6 + 1.8 * t)
        let height = unit * (2.2 + 2.6 * t)
        add(
            10, Vec(center - width / 2, y - height / 2, width, height), trail.color,
            energy * (1 - t), t, random.next() * 256)

        // A shared current keeps the sparks together. Stagger their emission,
        // then let individual grains separate, slow down and go out of focus.
        for _ in 0..<(10 + Int(16 * trail.force)) {
            let delay = random.next() * 0.22
            let life = 0.55 + random.next() * 0.45
            let spread = random.next() - 0.5
            let speed = 0.62 + random.next() * 0.9
            let phase = random.next() * 2 * Float.pi
            let glint = random.next() < 0.1
            let focus = random.next()
            let u = (t - delay) / (life - delay)
            guard u > 0, u < 1 else { continue }

            let progress = u * (1.55 - 0.55 * u)
            let sway = 0.18 * sin(phase + u * 5)
            let dx = wind * progress + spread * (0.45 + 2.6 * progress) + sway
            let cx = x + unit * dx
            let cy = strike - rise * speed * progress
            let blur = (1 - focus) * 0.16 + u * 0.08
            let w = max(2.5, unit * (0.13 + blur))
            let h = glint ? unit * (0.85 + speed * 0.7) : w * (1.6 - 0.5 * u)
            let brightness = energy * min(1, u * 14) * (1 - u * u) * (0.42 + focus * 0.84)
            add(
                11, Vec(cx - w / 2, cy - h / 2, w, h), trail.color,
                brightness, -0.5 * spread - 0.15 * wind, focus)
        }
    }
}
