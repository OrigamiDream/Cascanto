import AVFoundation
import Accelerate
import Foundation

/// Control changes are per MIDI channel, even when two tracks strike the
/// same key. Integrating bend here lets a seek resume the right sample phase.
private struct Expression: Sendable {
    var time = 0.0, phase = 0.0, pitch = 1.0
    var volume: Float = 1, expression: Float = 1, pan: Float = 0, soft: Float = 1
    var modulation = 0.0

    func sourceTime(_ seconds: Double) -> Double { phase + (seconds - time) * pitch }

    mutating func apply(_ c: Change, at seconds: Double) {
        phase = sourceTime(seconds)
        time = seconds
        let level = Float(c.b) / 127
        if c.status >> 4 == 14 {
            let wheel = Int(c.a) + 128 * Int(c.b) - 8192
            pitch = exp2(Double(wheel) / (8192 * 6))
        } else {
            switch c.a {
            case 1: modulation = Double(level) * 0.006
            case 7: volume = level * level
            case 10: pan = Float(Int(c.b) - 64) / (c.b > 64 ? 63 : 64)
            case 11: expression = level * level
            case 67: soft = c.b >= 64 ? 0.7 : 1
            default: break
            }
        }
    }
}

/// One immutable strike per source note. A note-off belongs to that strike
/// alone, including exact doubles, overlaps and re-articulations of one pitch.
struct PianoPerformance: Sendable {
    struct Strike: Sendable {
        let start: Double, end: Double
        let pitch: Int, route: Int, velocity: Int
        var channel: Int { MIDIRoute.channel(route) }
        fileprivate let slot: Int
        let layered: Bool
    }
    let strikes: [Strike]
    fileprivate let channels: [[Expression]]
    fileprivate let bends: [Bool]
    private let index: IntervalIndex<Double>

    init(notes: [Note], controls: [Change], map: TempoMap, duration: Double, routes: [Int]) {
        // Only active port/channel pairs need per-block automation and pedal state.
        let slots = Dictionary(uniqueKeysWithValues: routes.enumerated().map { ($1, $0) })
        var automation = Array(repeating: [Expression()], count: routes.count)
        var pedals = Array(repeating: [Double](), count: routes.count)
        for c in controls {
            // A program number can coincide with a CC number, e.g. 7 (volume).
            guard c.status >> 4 == 14 || (c.status >> 4 == 11 && [1, 7, 10, 11, 64, 67].contains(c.a)) else {
                continue
            }
            guard let channel = slots[c.route] else { continue }
            let time = map.seconds(c.tick)
            if c.status >> 4 == 11 && c.a == 64 {
                if (c.b >= 64) == pedals[channel].count.isMultiple(of: 2) { pedals[channel].append(time) }
            } else {
                var state = automation[channel].last!
                state.apply(c, at: time)
                if automation[channel].last!.time == time { automation[channel].removeLast() }
                automation[channel].append(state)
            }
        }
        self.channels = automation
        self.bends = automation.map { $0.contains { $0.pitch != 1 || $0.modulation != 0 } }
        // Repeated strikes damp the previous pedal resonance of that string.
        // They never shorten the MIDI gate of a key that is physically held.
        var next = [Double](repeating: duration, count: routes.count * 128)
        var plan = [Strike]()
        plan.reserveCapacity(notes.count)
        var stop = notes.count
        while stop > 0 {
            var first = stop - 1
            let second = notes[first].start.rounded(.down)
            var variants = Set<Int>()
            repeat {
                let n = notes[first]
                if variants.count <= 384 { variants.insert(n.pitch * 128 + Int(n.velocity)) }
                if first == 0 || notes[first - 1].start < second { break }
                first -= 1
            } while true
            // An exceptional burst can request thousands of distinct timbres
            // per second. Share nearby velocity layers only in those windows.
            // Every attack still gets its own amplitude, phase and release.
            let layered = variants.count > 384
            for i in (first..<stop).reversed() {
                let n = notes[i]
                let ch = slots[n.route]!
                let pedal = pedals[ch]
                let key = ch * 128 + n.pitch
                var end = n.end
                if !pedal.isEmpty {
                    let event = pedal.boundary { $0 > n.end }
                    if !event.isMultiple(of: 2) {
                        let lift = event == pedal.count ? duration : pedal[event]
                        end = max(n.end, min(lift, next[key]))
                    }
                    next[key] = n.start
                }
                plan.append(
                    Strike(
                        start: n.start, end: end, pitch: n.pitch, route: n.route, velocity: Int(n.velocity),
                        slot: ch, layered: layered))
            }
            stop = first
        }
        plan.reverse()
        strikes = plan
        index = IntervalIndex(plan, end: { $0.end })
    }

    func held(at time: Double) -> [Strike] {
        var result = [Strike]()
        index.visit(
            strikes, from: time, through: time, start: { $0.start }, end: { $0.end },
            { note in
                if note.start < time { result.append(note) }
            })
        return result
    }
}

/// The sampler supplies isolated, reusable waveforms. This mixer owns
/// polyphony, so neither the sampler's voice count nor its key-up semantics
/// can discard another track. Everything here runs on the producer queue.
final class PianoMixer {
    private struct Voice {
        let sample: KeySample
        let channel: Int
        let start: Int, release: Int, stop: Int
        let gain: Float
        let tail: [Float]
        let loop, damp: Bool
        var phase: Double
    }
    private let samples: (PianoPerformance.Strike) throws -> PianoSamples
    private let performance: PianoPerformance
    private let position, rate, slope, velocity: Double
    private let release, shortRelease, drumRelease: [Float]
    private var voices = [Voice]()
    private var next: Int
    private var frame = 0
    private var states: [Int]
    private(set) var attacks = 0

    init(
        performance: PianoPerformance, position: Double, rate: Double, settings: Settings,
        samples: @escaping (PianoPerformance.Strike) throws -> PianoSamples
    ) throws {
        self.samples = samples
        self.performance = performance
        states = Array(repeating: 0, count: performance.channels.count)
        self.position = position
        self.rate = rate
        self.velocity = settings.velocity
        self.slope = rate / settings.rate
        // A measured piano release, tapering smoothly to zero. A soft,
        // extremely short tap has a faster damper than a resonating chord.
        func envelope(_ seconds: Double, decay: Double) -> [Float] {
            let frames = Int(rate * seconds)
            return (0..<frames).map { i in
                Float(exp(-decay * Double(i) / rate) * min(1, Double(frames - i) / (rate * 0.025)))
            }
        }
        release = envelope(0.58, decay: 10.45)
        shortRelease = envelope(0.135, decay: 36)
        // Short MIDI gates should still let drum and cymbal samples ring out.
        drumRelease = envelope(1.5, decay: 0)
        next = performance.strikes.boundary { $0.start >= position }
        for i in states.indices {
            states[i] = max(0, performance.channels[i].boundary { $0.time > position } - 1)
        }
        for strike in performance.held(at: position) { try start(strike) }
    }

    private func start(_ strike: PianoPerformance.Strike) throws {
        let start = Int(((strike.start - position) * slope).rounded())
        let off = max(start + 1, Int(((strike.end - position) * slope).rounded()))
        let force = min(127, max(1, Int(Double(strike.velocity) * velocity)))
        let layer = strike.layered ? min(127, max(8, ((force + 8) / 16) * 16)) : force
        let gain = Float(force) / Float(layer)
        let bank = try samples(strike)
        let shortTap = force <= 32 && off - start < Int(rate * 0.1)
        let tail = bank.isPercussion ? drumRelease : (shortTap ? shortRelease : release)
        let channel = performance.channels[strike.slot]
        let bent = performance.bends[strike.slot]
        let length = Double(off - start + tail.count) * (bent ? 1.14 : 1)
        // Round up to reduce cache churn as neighboring note lengths vary.
        let quantum = Int(rate / 8)
        // A bounded recording keeps the first attack of a long chord
        // affordable. Continue the ringing tail until its own release.
        let span = (Int(length) + quantum + 1) / quantum * quantum
        let count = min(Int(rate * 8), span)
        let sample = try bank.sample(pitch: strike.pitch, velocity: layer, frames: count)
        var phase = 0.0
        if start < 0 {
            let prior = channel[max(0, channel.boundary { $0.time > strike.start } - 1)]
            let current = channel[states[strike.slot]]
            phase = max(0, (current.sourceTime(position) - prior.sourceTime(strike.start)) * slope)
        }
        voices.append(
            Voice(
                sample: sample, channel: strike.slot, start: start, release: off, stop: off + tail.count,
                gain: gain * gain, tail: tail, loop: span > count, damp: bank.isPiano, phase: phase))
        attacks += 1
    }

    func render(_ buffer: AVAudioPCMBuffer) throws {
        let count = Int(buffer.frameCapacity)
        buffer.frameLength = buffer.frameCapacity
        let output = buffer.floatChannelData!
        output[0].update(repeating: 0, count: count)
        output[1].update(repeating: 0, count: count)
        let limit = frame + count
        let events = performance.strikes
        while next < events.count && ((events[next].start - position) * slope).rounded() < Double(limit) {
            try start(events[next])
            next += 1
        }
        var i = 0
        while i < voices.count {
            var voice = voices[i]
            let end = min(voice.stop, limit)
            let changes = performance.channels[voice.channel]
            var state = states[voice.channel]
            var at = max(voice.start, frame)
            while at < end {
                var stop = end
                if state + 1 < changes.count {
                    let edge = Int(((changes[state + 1].time - position) * slope).rounded())
                    if edge <= at {
                        state += 1
                        continue
                    }
                    stop = min(stop, edge)
                }
                if at < voice.release { stop = min(stop, voice.release) }
                mix(&voice, changes[state], from: at, count: stop - at, output: output)
                at = stop
            }
            if voice.stop <= limit {
                voices.swapAt(i, voices.count - 1)
                voices.removeLast()
            } else {
                voices[i].phase = voice.phase
                i += 1
            }
        }
        frame = limit
        for ch in states.indices {
            let changes = performance.channels[ch]
            while states[ch] + 1 < changes.count
                && ((changes[states[ch] + 1].time - position) * slope).rounded() <= Double(frame)
            {
                states[ch] += 1
            }
        }
    }

    private func mix(
        _ voice: inout Voice, _ state: Expression, from at: Int, count: Int,
        output: UnsafePointer<UnsafeMutablePointer<Float>>
    ) {
        let l = output[0] + (at - frame)
        let r = output[1] + (at - frame)
        let gain = voice.gain * state.expression * state.volume * state.soft
        var gl = gain * (1 - max(0, state.pan))
        var gr = gain * (1 + min(0, state.pan))
        let first = Int(voice.phase)
        let crossfade = voice.loop ? Int(rate * 0.125) : 0
        let remaining = voice.sample.left.count - first - crossfade
        let tailOffset = at - voice.release
        if state.pitch == 1 && state.modulation == 0 && remaining >= count && voice.phase == Double(first) {
            let n = vDSP_Length(count)
            voice.sample.left.withUnsafeBufferPointer { left in
                voice.sample.right.withUnsafeBufferPointer { right in
                    let a = left.baseAddress! + first
                    let b = right.baseAddress! + first
                    if tailOffset < 0 {
                        vDSP_vsma(a, 1, &gl, l, 1, l, 1, n)
                        vDSP_vsma(b, 1, &gr, r, 1, r, 1, n)
                    } else {
                        voice.tail.withUnsafeBufferPointer { envelope in
                            let e = envelope.baseAddress! + tailOffset
                            if gl == 1 && gr == 1 {
                                vDSP_vma(a, 1, e, 1, l, 1, l, 1, n)
                                vDSP_vma(b, 1, e, 1, r, 1, r, 1, n)
                            } else {
                                for i in 0..<count {
                                    l[i] += a[i] * e[i] * gl
                                    r[i] += b[i] * e[i] * gr
                                }
                            }
                        }
                    }
                }
            }
            voice.phase += Double(count)
        } else {
            // Fractional playback phase is retained across bends and blocks.
            let left = voice.sample.left
            let right = voice.sample.right
            let cycle = Int(rate)
            let overlap = left.count - crossfade
            let decay = exp(-0.46 / rate)
            var damping = exp(-0.46 * max(0, voice.phase - Double(overlap)) / rate)
            for i in 0..<count {
                let raw = Int(voice.phase)
                let f = Float(voice.phase - Double(raw))
                let looping = voice.loop && raw >= overlap
                let j = looping ? overlap - cycle + (raw - overlap) % cycle : raw
                let a = SIMD2(left[j], right[j])
                var value = a + (SIMD2(left[j + 1], right[j + 1]) - a) * f
                if looping {
                    // Crossfade from the end back into the same sustained key.
                    // Absolute phase gives seeking the same cycle as playback.
                    let offset = j - (overlap - cycle)
                    if offset < crossfade {
                        let last = j + cycle
                        let old = SIMD2(left[last], right[last])
                        let after = min(last + 1, left.count - 1)
                        let prior = old + (SIMD2(left[after], right[after]) - old) * f
                        value = prior + (value - prior) * (Float(offset) / Float(crossfade))
                    }
                    // Sustained winds and strings can hold a note for many bars.
                    if voice.damp {
                        value *= Float(damping)
                        damping *= decay
                    }
                }
                let amplitude: Float = tailOffset < 0 ? 1 : voice.tail[tailOffset + i]
                l[i] += value.x * gl * amplitude
                r[i] += value.y * gr * amplitude
                let vibrato =
                    state.modulation == 0 ? 0 : state.modulation * sin(Double(at + i) * 2 * Double.pi * 5 / rate)
                voice.phase += state.pitch + vibrato
            }
        }
    }
}
