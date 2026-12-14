import Foundation

/// Preserve untouched MIDI verbatim. Edits replace the note events only.
/// Written scores use the performed notes, before the synth applies sustain or volume.
struct MIDIExport: Sendable {
    let song: Song
    let source: SongFile

    func write(to destination: URL) async throws {
        let data = try encoded()
        try Task.checkCancellation()
        try data.write(to: destination, options: .atomic)
    }

    func encoded() throws -> Data {
        try Task.checkCancellation()
        guard source.id == song.id else { throw MIDIError.invalid }
        guard let score = song.written else { return try editedMIDI() }

        // Format 1 with a conductor track followed by one track per staff.
        var file = Data("MThd".utf8) + Data([0, 0, 0, 6, 0, 1])
        file.appendNumber(score.staves.count + 1, bytes: 2)
        file.appendNumber(song.ppq, bytes: 2)
        let end = score.measures.last?.end ?? 0
        var conductor = try conductorTrack()
        try conductor.write(to: &file, end: end)

        var tracks = Array(repeating: Track(), count: score.staves.count)
        var firstStaff = [UInt8: Int]()
        for (i, staff) in score.staves.enumerated() {
            if firstStaff[staff.channel] == nil { firstStaff[staff.channel] = i }
            if !staff.name.isEmpty { tracks[i].text(0x03, staff.name, at: 0) }
        }
        // A program or pedal change affects every staff sharing its channel.
        for change in song.controls {
            let track = firstStaff[change.status & 15] ?? 0
            var bytes = Data([change.status, change.a])
            if change.status >> 4 != 0xc { bytes.append(change.b) }
            tracks[track].events.append((change.tick, bytes, change.port))
        }
        for (i, note) in song.notes.enumerated() {
            if i.isMultiple(of: 8192) { try Task.checkCancellation() }
            tracks[note.track].add(note)
        }
        for i in tracks.indices { try tracks[i].write(to: &file, end: end) }
        return file
    }

    private func editedMIDI() throws -> Data {
        guard let edits = source.edits, !edits.isEmpty else { return source.data }
        var tracks = Array(repeating: Track(), count: song.trackCount)
        var ends = Array(repeating: 0, count: tracks.count)
        var pairs = [(tick: Int, track: Int, attack: Int, release: Int?)]()
        _ = try StandardMIDI().read(source) { track, event in
            switch event {
            case let .message(tick, bytes): tracks[track].events.append((tick, bytes, nil))
            case let .end(tick): ends[track] = tick
            case let .pair(tick, attack, release): pairs.append((tick, track, attack, release))
            }
        }
        // Same stable onset order as Song. Leave every other event at its
        // original tick and in its original order, even within a chord.
        pairs.sort { $0.tick < $1.tick }
        guard pairs.count == song.sourceNotes.count else { throw MIDIError.invalid }
        for id in edits.removed {
            guard pairs.indices.contains(id) else { throw MIDIError.invalid }
            let pair = pairs[id]
            tracks[pair.track].events[pair.attack].bytes = Data()
            if let release = pair.release { tracks[pair.track].events[release].bytes = Data() }
        }
        for note in song.notes where edits.changed[note.id] != nil {
            if note.id < 0 {
                tracks[note.track].add(note)
                continue
            }
            let pair = pairs[note.id]
            let pitch = UInt8(note.pitch)
            tracks[pair.track].events[pair.attack] = (
                note.tick, Data([0x90 | note.channel, pitch, note.velocity]), note.port)
            // A velocity-only change must leave even a zero-length or implicit
            // release exactly as it was encoded.
            if note.sameNotation(as: song.sourceNotes[note.id]) { continue }
            if let release = pair.release {
                tracks[pair.track].events[release].tick = note.off
                tracks[pair.track].events[release].bytes[1] = pitch
                tracks[pair.track].events[release].port = note.port
            } else {
                tracks[pair.track].events.append((note.off, Data([0x80 | note.channel, pitch, 0]), note.port))
            }
        }
        var file = Data("MThd".utf8) + Data([0, 0, 0, 6]) + source.data[8..<14]
        for i in tracks.indices { try tracks[i].write(to: &file, end: ends[i]) }
        return file
    }

    private func conductorTrack() throws -> Track {
        var track = Track()
        for tempo in song.map.values {
            let micros = Int((60e6 / tempo.bpm).rounded())
            guard (1...0xff_ffff).contains(micros) else { throw EncodingError.tempo }
            var bytes = Data([0xff, 0x51, 3])
            bytes.appendNumber(micros, bytes: 3)
            track.events.append((tempo.tick, bytes, nil))
        }
        var previous: Meter?
        for bar in song.measures {
            let meter = bar.meter
            if meter != previous {
                guard meter.unit.nonzeroBitCount == 1 else { throw EncodingError.meter }
                let count = UInt8(meter.count)
                let exponent = UInt8(meter.unit.trailingZeroBitCount)
                track.events.append((bar.start, Data([0xff, 0x58, 4, count, exponent, 24, 8]), nil))
            }
            // Re-establish the downbeat after a pickup or other short bar.
            previous = bar.end - bar.start == song.ppq * 4 * meter.count / meter.unit ? meter : nil
        }
        for key in song.keys {
            let fifths = UInt8(bitPattern: Int8(key.fifths))
            track.events.append((key.tick, Data([0xff, 0x59, 2, fifths, 0]), nil))
        }
        for marker in song.markers { track.text(0x06, marker.name, at: marker.tick) }
        return track
    }

    private enum EncodingError: LocalizedError {
        case tempo, meter
        var errorDescription: String? {
            switch self {
            case .tempo: "The score contains a tempo too slow for Standard MIDI."
            case .meter: "MIDI time signatures require a power of two for the denominator."
            }
        }
    }

    private struct Track {
        var events: [(tick: Int, bytes: Data, port: UInt8?)] = []

        mutating func add(_ note: Note) {
            let pitch = UInt8(note.pitch)
            events.append((note.tick, Data([0x90 | note.channel, pitch, note.velocity]), note.port))
            events.append((note.off, Data([0x80 | note.channel, pitch, 0]), note.port))
        }

        mutating func text(_ type: UInt8, _ value: String, at tick: Int) {
            var bytes = Data([0xff, type])
            bytes.appendVariable(value.utf8.count)
            bytes.append(contentsOf: value.utf8)
            events.append((tick, bytes, nil))
        }

        mutating func write(to file: inout Data, end: Int) throws {
            try Task.checkCancellation()
            // Preserve the relative order of events on the same tick.
            events.sort { $0.tick < $1.tick }
            var data = Data()
            var port: UInt8 = 0
            var tick = 0
            func advance(to next: Int) {
                // A MIDI delta has at most four bytes. Bridge longer rests
                // with empty text events so the next event stays on its beat.
                while next - tick > 0x0fff_ffff {
                    data.appendVariable(0x0fff_ffff)
                    data.append(contentsOf: [0xff, 0x01, 0])
                    tick += 0x0fff_ffff
                }
                data.appendVariable(next - tick)
                tick = next
            }
            for (i, event) in events.enumerated() {
                if i.isMultiple(of: 8192) { try Task.checkCancellation() }
                guard !event.bytes.isEmpty else { continue }
                advance(to: max(0, event.tick))
                // A moved or inserted note can cross a port change. Restore the
                // original port immediately so subsequent messages keep their route.
                if let target = event.port, target != port {
                    data.append(contentsOf: [0xff, 0x21, 1, target, 0])
                    data.append(event.bytes)
                    data.append(contentsOf: [0, 0xff, 0x21, 1, port])
                } else {
                    if event.bytes.count == 4, event.bytes.starts(with: [0xff, 0x21, 1]) { port = event.bytes[3] }
                    data.append(event.bytes)
                }
            }
            advance(to: max(tick, end))
            data.append(contentsOf: [0xff, 0x2f, 0])
            guard data.count <= UInt32.max else { throw ScoreError.limit }
            file.append(contentsOf: "MTrk".utf8)
            file.appendNumber(data.count, bytes: 4)
            file.append(data)
        }
    }
}

extension Data {
    fileprivate mutating func appendNumber(_ value: Int, bytes: Int) {
        for i in (0..<bytes).reversed() { append(UInt8(truncatingIfNeeded: value >> (8 * i))) }
    }

    fileprivate mutating func appendVariable(_ value: Int) {
        for shift in [21, 14, 7] where value >> shift != 0 {
            append(0x80 | UInt8((value >> shift) & 0x7f))
        }
        append(UInt8(value & 0x7f))
    }
}
