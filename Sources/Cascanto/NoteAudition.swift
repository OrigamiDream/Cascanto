import AVFoundation

/// Render a short chord off the main thread, independently of the song's
/// playback position, buffered samples and sustain pedal.
actor NoteAudition {
    private let rate: Double
    private let audio: PerformanceAudio

    init(rate: Double) {
        self.rate = rate
        audio = PerformanceAudio(format: AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!)
    }

    static func chord(_ selection: [Note], in song: Song, settings: inout Settings) throws -> Song {
        // A marquee belongs to one lane. Repeated attacks of the same key
        // would pile up at the same instant, so keep its strongest strike.
        guard let route = selection.first?.route else { throw CancellationError() }
        var keys = [Int: Note]()
        for (index, note) in selection.enumerated() {
            if index.isMultiple(of: 8192) { try Task.checkCancellation() }
            if let prior = keys[note.pitch],
                prior.velocity > note.velocity || (prior.velocity == note.velocity && prior.tick <= note.tick)
            {
                continue
            }
            keys[note.pitch] = note
        }
        let ensemble = settings.usesGeneralMIDI(for: song)
        settings.instruments = ensemble ? .generalMIDI : .single
        settings.rate = 1
        var programs = [Int: SoundFontProgram.ID]()
        var ports = [SoundFontProgram.ID: UInt8]()
        let override = settings.channelPrograms[route]
        var pending = SoundFontProgram.ID.standard(channel: route)
        var active = override ?? pending
        var next = 0
        var notes = [Note]()
        for var note in keys.values.sorted(by: { ($0.tick, $0.pitch) < ($1.tick, $1.pitch) }) {
            if ensemble {
                if override == nil {
                    while next < song.controls.count, song.controls[next].tick <= note.tick {
                        let event = song.controls[next]
                        if event.route == route, pending.receive(event) { active = pending }
                        next += 1
                    }
                }
                // Keep different programs independent when a selection spans
                // a program change. There are at most 128 distinct keys.
                if ports[active] == nil { ports[active] = UInt8(ports.count) }
                note.port = ports[active]!
                programs[note.route] = active
            }
            note.tick = 0
            note.off = 320
            notes.append(note)
        }
        settings.channelPrograms = programs
        return try Song(
            id: UUID(), ppq: 500, tracks: song.trackCount, notes: notes, tempos: [0: 500_000],
            meters: [0: Meter()], keys: [0: 0], markers: [], controls: [])
    }

    func render(_ notes: [Note], in song: Song, settings: Settings) throws -> KeySample {
        try Task.checkCancellation()
        var settings = settings
        let chord = try Self.chord(notes, in: song, settings: &settings)
        defer { audio.stop() }
        try audio.prepare(chord, at: 0, settings: settings)
        // Leave room for the instrument's release, then taper any long tails.
        let count = Int(rate * 0.55)
        let fade = Int(rate * 0.08)
        var samples = [[Float](), [Float]()]
        for channel in 0..<2 { samples[channel].reserveCapacity(count) }
        for start in stride(from: 0, to: count, by: PerformanceAudio.chunk) {
            try Task.checkCancellation()
            let block = try audio.nextBlock()
            for channel in 0..<2 {
                samples[channel].append(
                    contentsOf: UnsafeBufferPointer(
                        start: block.floatChannelData![channel], count: min(PerformanceAudio.chunk, count - start)))
            }
        }
        for channel in 0..<2 {
            for i in 0..<fade { samples[channel][count - 1 - i] *= Float(i) / Float(fade) }
        }
        return KeySample(left: samples[0], right: samples[1])
    }
}
