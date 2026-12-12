import Foundation

/// Preserve imported MIDI verbatim, including events the player doesn't interpret.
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
        guard let score = song.written else { return source.data }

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
            tracks[track].events.append((change.tick, bytes))
        }
        for (i, note) in song.notes.enumerated() {
            if i.isMultiple(of: 8192) { try Task.checkCancellation() }
            let pitch = UInt8(note.pitch)
            tracks[note.track].events.append((note.tick, Data([0x90 | note.channel, pitch, note.velocity])))
            tracks[note.track].events.append((note.off, Data([0x80 | note.channel, pitch, 0])))
        }
        for i in tracks.indices { try tracks[i].write(to: &file, end: end) }
        return file
    }

    private func conductorTrack() throws -> Track {
        var track = Track()
        for tempo in song.map.values {
            let micros = Int((60e6 / tempo.bpm).rounded())
            guard (1...0xff_ffff).contains(micros) else { throw EncodingError.tempo }
            var bytes = Data([0xff, 0x51, 3])
            bytes.appendNumber(micros, bytes: 3)
            track.events.append((tempo.tick, bytes))
        }
        var previous: Meter?
        for bar in song.measures {
            let meter = bar.meter
            if meter != previous {
                guard meter.unit.nonzeroBitCount == 1 else { throw EncodingError.meter }
                let count = UInt8(meter.count)
                let exponent = UInt8(meter.unit.trailingZeroBitCount)
                track.events.append((bar.start, Data([0xff, 0x58, 4, count, exponent, 24, 8])))
            }
            // Re-establish the downbeat after a pickup or other short bar.
            previous = bar.end - bar.start == song.ppq * 4 * meter.count / meter.unit ? meter : nil
        }
        for key in song.keys {
            let fifths = UInt8(bitPattern: Int8(key.fifths))
            track.events.append((key.tick, Data([0xff, 0x59, 2, fifths, 0])))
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
        var events: [(tick: Int, bytes: Data)] = []

        mutating func text(_ type: UInt8, _ value: String, at tick: Int) {
            var bytes = Data([0xff, type])
            bytes.appendVariable(value.utf8.count)
            bytes.append(contentsOf: value.utf8)
            events.append((tick, bytes))
        }

        mutating func write(to file: inout Data, end: Int) throws {
            try Task.checkCancellation()
            // Stable sorting keeps controls before notes and, since notes arrive
            // in onset order, a release before a new attack on the same tick.
            events.sort { $0.tick < $1.tick }
            var data = Data()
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
                advance(to: max(0, event.tick))
                data.append(event.bytes)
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
