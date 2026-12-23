import AVFoundation
import Accelerate

protocol PCMRenderer: AnyObject {
    func render(_ buffer: AVAudioPCMBuffer) throws
}

extension PianoMixer: PCMRenderer {}

/// Each port has independent MIDI state. All ports share the loaded banks,
/// and all of them render against the same clock for playback and export.
final class GeneralMIDIMixer: PCMRenderer {
    private struct Event {
        let frame: Int
        let status, a, b: UInt8
        var patch: SoundFontProgram.ID?
        var fallback = false

        var order: Int {
            switch status >> 4 {
            case 8: 0
            case 9: 2
            default: 1
            }
        }
    }

    private final class Port {
        let synth: PolyphoneSynth
        let events: [Event]
        var next = 0

        init(synth: PolyphoneSynth, events: [Event]) {
            self.synth = synth
            self.events = events.sorted { $0.frame == $1.frame ? $0.order < $1.order : $0.frame < $1.frame }
        }

        func render(into output: AVAudioPCMBuffer, frame: Int, count: Int) {
            let samples = output.floatChannelData!
            var offset = 0
            while offset < count {
                while next < events.count, events[next].frame <= frame + offset {
                    let event = events[next]
                    if let patch = event.patch {
                        synth.select(patch, channel: event.status & 15, fallback: event.fallback)
                    }
                    synth.send(event.status, event.a, event.b)
                    next += 1
                }
                let end = next < events.count ? min(count, events[next].frame - frame) : count
                synth.render(samples[0] + offset, samples[1] + offset, count: end - offset)
                offset = end
            }
        }
    }

    private var ports = [Port]()
    private let scratch: AVAudioPCMBuffer
    private var frame = 0

    init(song: Song, position: Double, format: AVAudioFormat, settings: Settings, instruments: SoundFontEnsemble) throws
    {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(PerformanceAudio.chunk))
        else { throw CocoaError(.featureUnsupported) }
        scratch = buffer
        let slope = format.sampleRate / settings.rate
        let warmup = min(max(0, Int((position * slope).rounded())), Int(format.sampleRate * 0.3))
        let origin = position - Double(warmup) / slope
        func at(_ time: Double) -> Int { Int(((time - position) * slope).rounded()) + warmup }
        var events = [Int: [Event]]()
        func add(_ strike: PianoPerformance.Strike) {
            let start = at(strike.start)
            let end = max(start + 1, at(strike.end))
            guard end > 0 else { return }
            let patch = instruments.patch(route: strike.route, at: strike.start)
            let primary = instruments.patches.contains(patch)
            // sfizz already plays program zero when an SFZ bank is selected.
            guard instruments.bank != nil || !primary else { return }
            let channel = UInt8(strike.channel)
            let port = MIDIRoute.port(strike.route)
            let key = UInt8(strike.pitch)
            let velocity = UInt8(max(1, min(127, Double(strike.velocity) * settings.velocity)))
            events[port, default: []].append(
                Event(
                    frame: start, status: 0x90 | channel, a: key, b: velocity,
                    patch: patch, fallback: !primary && instruments.bank != nil))
            events[port, default: []].append(Event(frame: end, status: 0x80 | channel, a: key, b: 0))
        }
        for strike in song.audio.held(at: origin) { add(strike) }
        let first = song.audio.strikes.boundary { $0.start >= origin }
        for strike in song.audio.strikes[first...] { add(strike) }
        for c in song.playbackControls {
            let port = Int(c.port)
            guard events[port] != nil else { continue }
            // Gates include the sustain pedal. Bank and program choices
            // are resolved at each attack, including notes held on a seek.
            if c.status >> 4 == 12 || (c.status >> 4 == 11 && [0, 32, 64].contains(c.a)) { continue }
            events[port]!.append(Event(frame: at(song.map.seconds(c.tick)), status: c.status, a: c.a, b: c.b))
        }
        if let bank = instruments.bank ?? instruments.systemBank {
            for port in events.keys.sorted() {
                try Task.checkCancellation()
                let fallback = instruments.bank == nil ? nil : instruments.systemBank
                let synth = try PolyphoneSynth(bank: bank, fallback: fallback, rate: format.sampleRate, voices: 512)
                ports.append(Port(synth: synth, events: events[port]!))
            }
        }
        while frame < warmup {
            render(scratch, count: min(PerformanceAudio.chunk, warmup - frame))
        }
    }

    func render(_ buffer: AVAudioPCMBuffer) {
        render(buffer, count: Int(buffer.frameCapacity))
    }

    private func render(_ buffer: AVAudioPCMBuffer, count: Int) {
        buffer.frameLength = AVAudioFrameCount(count)
        if ports.isEmpty {
            for ch in 0..<2 { buffer.floatChannelData![ch].update(repeating: 0, count: count) }
        }
        for (i, port) in ports.enumerated() {
            port.render(into: i == 0 ? buffer : scratch, frame: frame, count: count)
            if i > 0 && buffer !== scratch {
                for ch in 0..<2 {
                    let dst = buffer.floatChannelData![ch]
                    vDSP_vadd(scratch.floatChannelData![ch], 1, dst, 1, dst, 1, vDSP_Length(count))
                }
            }
        }
        frame += count
    }
}

extension SoundFontProgram.ID {
    // Bank Select takes effect only with the next Program Change.
    mutating func receive(_ event: Change) -> Bool {
        switch (event.status >> 4, event.a) {
        case (11, 0): msb = event.b
        case (11, 32): lsb = event.b
        case (12, _):
            program = event.a
            return true
        default: break
        }
        return false
    }
}

/// Resolve each patch at the original attack time. Missing programs play
/// through the system DLS file, using the same Polyphone engine.
final class SoundFontEnsemble {
    typealias Patch = SoundFontProgram.ID
    let bank: PolyphoneBank?
    let patches: Set<Patch>
    private(set) var systemBank: PolyphoneBank?
    private var changes = [Int: [(time: Double, patch: Patch)]]()

    init(bank: PolyphoneBank?, song: Song, overrides: [Int: SoundFontProgram.ID]) throws {
        self.bank = bank
        patches = bank.map { Set($0.programs.map(\.id)) } ?? [.standard(channel: 0)]
        let available = patches
        var systemPatches: Set<Patch>?

        func resolve(_ id: Patch, channel: Int) throws -> Patch {
            if id.percussion == MIDIRoute.percussion(channel), available.contains(id) { return id }
            // SoundFonts expose variations as an LSB. GS files often send that
            // same bank number in CC0, and channel 10 defaults to the drum bank.
            let base = Patch.standard(channel: channel, program: id.program)
            var variation = base
            variation.lsb = id.lsb == 0 && id.msb < 120 ? id.msb : id.lsb
            if available.contains(variation) { return variation }
            if available.contains(base) { return base }
            if bank?.file == PianoBank.system.url { return .standard(channel: channel) }
            let system: Set<Patch>
            if let systemPatches {
                system = systemPatches
            } else {
                let fallback = try PolyphoneBank(file: PianoBank.system.url)
                systemBank = fallback
                system = Set(fallback.programs.map(\.id))
                systemPatches = system
            }
            if system.contains(variation) { return variation }
            return system.contains(base) ? base : .standard(channel: channel)
        }

        var pending = [Int: Patch]()
        for ch in song.midiChannels {
            let patch = Patch.standard(channel: ch)
            pending[ch] = patch
            changes[ch] = [(0, try resolve(overrides[ch] ?? patch, channel: ch))]
        }
        for event in song.controls {
            let ch = event.route
            guard overrides[ch] == nil, var patch = pending[ch] else { continue }
            if patch.receive(event) {
                changes[ch, default: []].append((song.map.seconds(event.tick), try resolve(patch, channel: ch)))
            }
            pending[ch] = patch
        }
    }

    func patch(route: Int, at time: Double) -> SoundFontProgram.ID {
        let timeline = changes[route]!
        return timeline[timeline.boundary { $0.time > time } - 1].patch
    }
}
