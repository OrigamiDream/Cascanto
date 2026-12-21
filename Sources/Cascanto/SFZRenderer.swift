import AVFoundation
import Accelerate
import CSfizz
import Synchronization

/// Each synth belongs to a single audio producer. Both live playback and
/// movie export render ahead, off the device callback, so sfizz can finish
/// streaming each block even during a cold load or an accelerated export.
final class SFZSampler {
    let handle: OpaquePointer
    private let applyExpression: Bool
    private var channels = [UnsafeMutablePointer<Float>?](repeating: nil, count: 2)

    private static func instrument(_ file: URL, text: String? = nil) throws -> String {
        var map = try text ?? String(contentsOf: file, encoding: .utf8)
        // SFZ v1 sends do not specify the receiving effects. Supply sfizz's
        // own Fverb and MDA stereo detune (chorus) only for maps without a
        // custom effects section. The original instrument stays unchanged.
        if !map.contains("<effect>") {
            if map.contains("effect1") {
                map += "\n<effect> type=fverb bus=fx1 fx1tomain=100 reverb_input=100 reverb_dry=0 reverb_wet=100\n"
            }
            if map.contains("effect2") {
                map += "\n<control> set_hdcc509=1\n<effect> type=com.mda.Detune bus=fx2 fx2tomain=50 param_offset=508\n"
            }
        }
        return map
    }

    convenience init(file: URL, text: String? = nil, rate: Double = 48000, voices: Int32 = 8) throws {
        try self.init(file: file, map: Self.instrument(file, text: text), rate: rate, voices: voices)
    }

    private init(file: URL, map: String, rate: Double, voices: Int32) throws {
        guard let synth = sfizz_create_synth() else { throw CocoaError(.featureUnsupported) }
        sfizz_set_sample_rate(synth, Float(rate))
        sfizz_set_samples_per_block(synth, Int32(PerformanceAudio.chunk))
        sfizz_set_num_voices(synth, voices)
        sfizz_enable_freewheeling(synth)
        sfizz_set_sample_quality(synth, SFIZZ_PROCESS_FREEWHEELING, 2)

        guard sfizz_load_string(synth, file.path, map), sfizz_get_num_regions(synth) > 0 else {
            sfizz_free(synth)
            throw SFZError("sfizz couldn’t load a playable region in “\(file.lastPathComponent)”.")
        }
        handle = synth
        // Ask about the loaded instrument, including inherited mappings and
        // non-volume uses of CC11. An authored assignment owns the controller.
        applyExpression = !cascanto_sfz_uses_cc(synth, 11)
    }

    deinit { sfizz_free(handle) }

    // Each independent controller stream needs its own sfizz instance.
    // Read the map once and bound simultaneous file opens during a cold start.
    static func load(
        _ count: Int, file: URL, rate: Double, checkCancellation: @Sendable () throws -> Void
    ) throws -> [SFZSampler] {
        guard count > 0 else { return [] }
        let map = try instrument(file)
        final class Slot: Sendable {
            let result = Mutex<Result<SFZSampler, Error>?>(nil)
        }
        let slots = (0..<count).map { _ in Slot() }
        let workers = min(4, count)
        DispatchQueue.concurrentPerform(iterations: workers) { worker in
            for index in stride(from: worker, to: count, by: workers) {
                slots[index].result.withLock { result in
                    result = Result {
                        try checkCancellation()
                        return try SFZSampler(file: file, map: map, rate: rate, voices: 256)
                    }
                }
            }
        }
        return try slots.map { slot in
            let result = slot.result.withLock { $0.take() }
            return try result!.get()
        }
    }

    func render(_ buffer: AVAudioPCMBuffer, offset: Int, count: Int) {
        channels[0] = buffer.floatChannelData![0] + offset
        channels[1] = buffer.floatChannelData![1] + offset
        // Each span begins after its MIDI events. Use the controller target
        // from the first sample, before mixing this part with any other route.
        let level = applyExpression ? cascanto_sfz_cc_value(handle, 11) : 1
        sfizz_render_block(handle, &channels, 2, Int32(count))
        if level != 1 {
            var gain = level * level
            for channel in channels {
                vDSP_vsmul(channel!, 1, &gain, channel!, 1, vDSP_Length(count))
            }
        }
    }
}

/// A sfizz instance has one MIDI input. Routes with identical controller
/// streams can play the same instrument together. Different pedal, wheel or
/// expression streams stay independent, including across MIDI ports.
final class SFZRenderer: PCMRenderer {
    private struct Event: Hashable {
        let frame: Int
        let status, a, b: UInt8

        var order: Int { status == 8 ? 0 : status == 9 ? 2 : 1 }

        func send(to synth: OpaquePointer) {
            let x = Int32(a)
            let y = Int32(b)
            switch status {
            case 8: sfizz_send_note_off(synth, 0, x, y)
            case 9: sfizz_send_note_on(synth, 0, x, y)
            case 10: sfizz_send_poly_aftertouch(synth, 0, x, y)
            case 11: sfizz_send_cc(synth, 0, x, y)
            case 12: sfizz_send_program_change(synth, 0, x)
            case 13: sfizz_send_channel_aftertouch(synth, 0, x)
            case 14: sfizz_send_pitch_wheel(synth, 0, x + 128 * y - 8192)
            default: break
            }
        }
    }

    private final class Part {
        let sampler: SFZSampler
        let events: [Event]
        var next = 0
        init(sampler: SFZSampler, events: [Event]) {
            self.sampler = sampler
            self.events = events.sorted { $0.frame == $1.frame ? $0.order < $1.order : $0.frame < $1.frame }
        }
    }

    private var parts = [Part]()
    private let scratch: AVAudioPCMBuffer
    private var fallback: GeneralMIDIMixer?
    private var frame: Int
    private var tempos: [(frame: Int, bpm: Float)]
    private var nextTempo = 0

    init(
        song: Song, position: Double, format: AVAudioFormat, settings: Settings, file: URL,
        checkCancellation: @Sendable () throws -> Void
    ) throws {
        guard
            let scratch = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(PerformanceAudio.chunk))
        else { throw CocoaError(.featureUnsupported) }
        self.scratch = scratch
        let ensemble = settings.usesGeneralMIDI(for: song)
        guard ensemble || settings.preset == 0 else { throw CocoaError(.fileReadCorruptFile) }
        let instruments =
            ensemble
            ? try SoundFontEnsemble(
                bank: nil, song: song, overrides: settings.channelPrograms) : nil
        let slope = format.sampleRate / settings.rate
        func at(_ time: Double) -> Int { Int(((time - position) * slope).rounded()) }
        // Reconstruct a short history of envelopes, pedal lifts and effects.
        // Earlier held notes and controller state are chased at the first frame.
        let warmup = min(max(0, -at(0)), Int(format.sampleRate))
        frame = -warmup
        tempos = song.map.values.map { (at($0.seconds), Float($0.bpm * settings.rate)) }
        var automation = [Int: [Event]]()
        for c in song.playbackControls {
            if ensemble && c.status >> 4 == 12 { continue }
            automation[c.route, default: []].append(
                Event(frame: at(song.map.seconds(c.tick)), status: c.status >> 4, a: c.a, b: c.b))
        }
        var byControls = [[Event]: Int]()
        var routes = [Int: Int]()
        var events = [[Event]]()
        var needsFallback = false
        let piano = SoundFontProgram.ID.standard(channel: 0)
        for (index, note) in song.notes.enumerated() {
            if index.isMultiple(of: 8192) { try checkCancellation() }
            if at(song.audio.strikes[index].end) <= -warmup { continue }
            if let instruments, instruments.patch(route: note.route, at: note.start) != piano {
                needsFallback = true
                continue
            }
            if routes[note.route] == nil {
                let controls = automation[note.route] ?? []
                if byControls[controls] == nil {
                    byControls[controls] = events.count
                    events.append(controls)
                }
                routes[note.route] = byControls[controls]
            }
            let part = routes[note.route]!
            let on = at(note.start)
            let off = max(on + 1, at(note.end))
            let velocity = UInt8(max(1, min(127, Double(note.velocity) * settings.velocity)))
            events[part].append(Event(frame: on, status: 9, a: UInt8(note.pitch), b: velocity))
            events[part].append(Event(frame: off, status: 8, a: UInt8(note.pitch), b: 0))
        }
        let samplers = try SFZSampler.load(
            events.count, file: file, rate: format.sampleRate, checkCancellation: checkCancellation)
        parts = zip(samplers, events).map(Part.init)
        while frame < 0 {
            try checkCancellation()
            renderSFZ(scratch, count: min(-frame, PerformanceAudio.chunk))
        }
        if needsFallback, let instruments {
            fallback = try GeneralMIDIMixer(
                song: song, position: position, format: format, settings: settings, instruments: instruments)
        }
    }

    func render(_ buffer: AVAudioPCMBuffer) throws {
        fallback?.render(buffer)
        renderSFZ(buffer, count: Int(buffer.frameCapacity))
    }

    private func renderSFZ(_ buffer: AVAudioPCMBuffer, count: Int) {
        let limit = frame + count
        buffer.frameLength = AVAudioFrameCount(count)
        if parts.isEmpty && fallback == nil {
            for ch in 0..<2 { buffer.floatChannelData![ch].update(repeating: 0, count: count) }
        }
        let firstTempo = nextTempo
        while nextTempo < tempos.count && tempos[nextTempo].frame < limit { nextTempo += 1 }
        for (index, part) in parts.enumerated() {
            let synth = part.sampler.handle
            var tempo = firstTempo
            let add = fallback != nil || index > 0
            let output = add ? scratch : buffer
            output.frameLength = AVAudioFrameCount(count)
            // Split at MIDI edges. sfizz updates sustain and key switches
            // synchronously, even for events with a nonzero sample delay.
            var at = frame
            while at < limit {
                while tempo < nextTempo && tempos[tempo].frame <= at {
                    sfizz_send_bpm_tempo(synth, 0, tempos[tempo].bpm)
                    tempo += 1
                }
                while part.next < part.events.count && part.events[part.next].frame <= at {
                    part.events[part.next].send(to: synth)
                    part.next += 1
                }
                var end = limit
                if tempo < nextTempo { end = min(end, tempos[tempo].frame) }
                if part.next < part.events.count { end = min(end, part.events[part.next].frame) }
                part.sampler.render(output, offset: at - frame, count: end - at)
                at = end
            }
            if add && buffer !== scratch {
                for ch in 0..<2 {
                    let dest = buffer.floatChannelData![ch]
                    vDSP_vadd(scratch.floatChannelData![ch], 1, dest, 1, dest, 1, vDSP_Length(count))
                }
            }
        }
        frame = limit
    }
}
