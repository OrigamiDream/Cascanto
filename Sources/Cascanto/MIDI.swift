import Foundation

enum MIDIError: LocalizedError {
    case invalid, format, smpte, tooLong
    var errorDescription: String? {
        switch self {
        case .invalid: "This MIDI is incomplete or damaged."
        case .format: "Choose a single-sequence Standard MIDI file (type 0 or 1)."
        case .smpte: "This file uses SMPTE timecode. Export it with a musical beat resolution (PPQ)."
        case .tooLong: "This file exceeds the score’s measure limit."
        }
    }
}

protocol SongDecoding: Sendable {
    func decode(_ file: SongFile) throws -> Song
}

struct StandardMIDI: SongDecoding {
    private struct Reader {
        let bytes: [UInt8]
        var index = 0
        var limit: Int

        mutating func byte() throws -> UInt8 {
            guard index < limit else { throw MIDIError.invalid }
            defer { index += 1 }
            return bytes[index]
        }
        mutating func number(_ length: Int) throws -> Int {
            var value = 0
            for _ in 0..<length { value = try (value << 8) | Int(byte()) }
            return value
        }
        mutating func variable() throws -> Int {
            var result = 0
            for _ in 0..<4 {
                let b = try byte()
                result = (result << 7) | Int(b & 127)
                if b < 128 { return result }
            }
            throw MIDIError.invalid
        }
        func end(_ count: Int) throws -> Int {
            guard count <= limit - index else { throw MIDIError.invalid }
            return index + count
        }
    }
    private struct Pending {
        let tick: Int, velocity: UInt8
        let event: Int
        var next = -1
    }
    func decode(_ file: SongFile) throws -> Song {
        guard let song = try read(file, capture: nil) else { throw MIDIError.invalid }
        return try file.applyingChanges(to: song)
    }

    // Export needs the exact event pair behind each note, including overlapping
    // attacks and implicit releases from All Notes Off or the end of a track.
    enum SourceEvent {
        case message(tick: Int, bytes: Data)
        case initialPort(UInt8)
        case pair(tick: Int, attack: Int, release: Int?)
        case end(tick: Int)
    }

    func read(_ file: SongFile, capture: ((Int, SourceEvent) -> Void)?) throws -> Song? {
        try Task.checkCancellation()
        var r = Reader(bytes: Array(file.data), limit: file.data.count)
        guard try r.number(4) == 0x4D54_6864 else { throw MIDIError.invalid }
        let length = try r.number(4)
        guard length >= 6 else { throw MIDIError.invalid }
        let header = try r.end(length)
        let format = try r.number(2)
        let tracks = try r.number(2)
        let ppq = try r.number(2)
        guard format <= 1, tracks > 0, format != 0 || tracks == 1 else { throw MIDIError.format }
        guard ppq < 32768 else { throw MIDIError.smpte }
        guard ppq > 0 else { throw MIDIError.invalid }
        r.index = header
        var tempos = [0: 500000]
        var meters = [0: Meter()]
        var keys = [0: 0]
        var notes = [Note]()
        var controls = [Change]()
        var markers = [Marker]()
        var names = [Int: String](), instruments = [Int: String]()
        for track in 0..<tracks {
            try Task.checkCancellation()
            r.limit = r.bytes.count
            while try r.number(4) != 0x4D54_726B {
                try Task.checkCancellation()
                let size = try r.number(4)
                r.index = try r.end(size)
            }
            let size = try r.number(4)
            r.limit = try r.end(size)
            var tick = 0
            var running: UInt8 = 0
            var port: UInt8 = 0
            var hasPort = false
            let firstControl = controls.count
            // Intrusive queues keep overlapping same-pitch attacks FIFO without removeFirst().
            var active = [Int: (head: Int, tail: Int)]()
            var pool = [Pending]()
            var free = -1
            func finish(_ key: Int, release: Int? = nil) {
                guard let queue = active[key] else { return }
                let index = queue.head
                let attack = pool[index]
                if attack.next < 0 { active.removeValue(forKey: key) } else { active[key] = (attack.next, queue.tail) }
                pool[index].next = free
                free = index
                if let capture {
                    capture(track, .pair(tick: attack.tick, attack: attack.event, release: release))
                    return
                }
                notes.append(
                    Note(
                        tick: attack.tick, off: max(attack.tick + 1, tick),
                        pitch: key % 128, track: track, channel: UInt8(MIDIRoute.channel(key / 128)),
                        velocity: attack.velocity, port: UInt8(MIDIRoute.port(key / 128))))
            }
            var events = 0
            var ended = false
            while r.index < r.limit {
                events += 1
                if events.isMultiple(of: 8192) { try Task.checkCancellation() }
                tick += try r.variable()
                var status = try r.byte()
                if status < 128 {
                    guard running > 0 else { throw MIDIError.invalid }
                    r.index -= 1
                    status = running
                }
                if status == 0xff || status == 0xf0 || status == 0xf7 {
                    running = 0
                    let eventStart = r.index - 1
                    let type = status == 0xff ? try r.byte() : 0xff
                    let count = try r.variable()
                    let end = try r.end(count)
                    if type == 0x2f {
                        guard count == 0 else { throw MIDIError.invalid }
                        capture?(track, .end(tick: tick))
                        ended = true
                        break
                    }
                    if type == 0x21 && count == 1 {
                        port = try r.byte()
                        // Some exporters put the first tick-zero port immediately
                        // after the track's program/volume initialization.
                        if !hasPort && tick == 0 && pool.isEmpty {
                            for i in firstControl..<controls.count { controls[i].port = port }
                            capture?(track, .initialPort(port))
                        }
                        hasPort = true
                    }
                    if let capture {
                        capture(track, .message(tick: tick, bytes: Data(r.bytes[eventStart..<end])))
                        r.index = end
                        continue
                    }
                    switch type {
                    case 0x51 where count == 3:
                        let micros = try r.number(3)
                        if micros > 0 { tempos[tick] = micros }
                    case 0x58 where count >= 2:
                        let top = Int(try r.byte())
                        let exponent = Int(try r.byte())
                        if top > 0, exponent <= 7 { meters[tick] = Meter(count: top, unit: 1 << exponent) }
                    case 0x59 where count >= 2:
                        let fifths = Int(Int8(bitPattern: try r.byte()))
                        if abs(fifths) <= 7 { keys[tick] = fifths }
                    case 3, 4, 5, 6:
                        let data = Data(r.bytes[r.index..<min(end, r.index + 256)])
                        let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .shiftJIS)
                        if let text, !text.isEmpty {
                            if type == 3 {
                                names[track] = text
                            } else if type == 4 {
                                instruments[track] = text
                            } else {
                                markers.append(Marker(tick: tick, name: text, lyricTrack: type == 5 ? track : nil))
                            }
                        }
                    default: break
                    }
                    r.index = end
                    continue
                }
                guard status < 0xf0 else { throw MIDIError.invalid }
                running = status
                let kind = status >> 4
                let a = try r.byte()
                let b = kind == 12 || kind == 13 ? 0 : try r.byte()
                guard a < 128, b < 128 else { throw MIDIError.invalid }
                if let capture {
                    let bytes = kind == 12 || kind == 13 ? Data([status, a]) : Data([status, a, b])
                    capture(track, .message(tick: tick, bytes: bytes))
                }
                let channel = MIDIRoute.id(port: port, channel: status)
                let key = channel * 128 + Int(a)
                if kind == 9 && b > 0 {
                    let index: Int
                    if free >= 0 {
                        index = free
                        free = pool[index].next
                        pool[index] = Pending(tick: tick, velocity: b, event: events - 1)
                    } else {
                        index = pool.count
                        pool.append(Pending(tick: tick, velocity: b, event: events - 1))
                    }
                    if let queue = active[key] {
                        pool[queue.tail].next = index
                        active[key] = (queue.head, index)
                    } else {
                        active[key] = (index, index)
                    }
                } else if kind == 8 || kind == 9 {
                    finish(key, release: events - 1)
                } else if kind == 11 && (a == 120 || a == 123) {
                    for k in channel * 128..<(channel + 1) * 128 { while active[k] != nil { finish(k) } }
                    if capture == nil { controls.append(Change(tick: tick, status: status, a: 64, b: 0, port: port)) }
                } else if capture == nil, (kind == 11 && [0, 1, 2, 7, 10, 11, 32, 64, 67, 91, 93].contains(a))
                    || kind == 12 || kind == 14
                {
                    controls.append(Change(tick: tick, status: status, a: a, b: b, port: port))
                }
            }
            guard ended else { throw MIDIError.invalid }
            for k in active.keys.sorted() { while active[k] != nil { finish(k) } }
            r.index = r.limit
        }
        guard capture == nil else { return nil }
        return try Song(
            id: file.id, ppq: ppq, tracks: tracks, notes: notes, tempos: tempos,
            meters: meters, keys: keys, markers: markers, controls: controls,
            trackNames: names, instrumentNames: instruments)
    }
}
