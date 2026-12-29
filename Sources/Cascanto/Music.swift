import Foundation

extension Array {
    /// First index for which the monotone predicate becomes true.
    @inline(__always) func boundary(_ matches: (Element) -> Bool) -> Int {
        var left = 0
        var right = count
        while left < right {
            let m = (left + right) >> 1
            if matches(self[m]) { right = m } else { left = m + 1 }
        }
        return left
    }
}

/// Index for an immutable, onset-sorted array. Leaves hold the latest release
/// in each block. A long sustained note only keeps its own branch alive, even
/// if millions of shorter notes have since finished.
struct IntervalIndex<Time: Comparable & AdditiveArithmetic & Sendable>: Sendable {
    private static var blockSize: Int { 64 }
    private let latest: [Time]

    init<Element>(_ values: [Element], end: (Element) -> Time) {
        let blocks = (values.count + Self.blockSize - 1) / Self.blockSize
        var leaves = 1
        while leaves < blocks { leaves *= 2 }
        var tree = [Time](repeating: .zero, count: leaves * 2)
        for block in 0..<blocks {
            let first = block * Self.blockSize
            let limit = min(values.count, first + Self.blockSize)
            var last = end(values[first])
            for i in (first + 1)..<limit { last = max(last, end(values[i])) }
            tree[leaves + block] = last
        }
        for node in (1..<leaves).reversed() {
            tree[node] = max(tree[2 * node], tree[2 * node + 1])
        }
        latest = tree
    }

    /// Visit intervals [start, end) intersecting the inclusive query in start order.
    func visit<Element>(
        _ values: [Element], from: Time, through: Time,
        start: (Element) -> Time, end: (Element) -> Time, _ body: (Element) -> Void
    ) {
        guard through >= from, latest[1] > from else { return }
        let stop = values.boundary { start($0) > through }
        func walk(_ node: Int, _ first: Int, _ length: Int) {
            guard first < stop, latest[node] > from else { return }
            if length == Self.blockSize {
                for i in first..<min(stop, first + length) where end(values[i]) > from {
                    body(values[i])
                }
            } else {
                walk(node * 2, first, length / 2)
                walk(node * 2 + 1, first + length / 2, length / 2)
            }
        }
        walk(1, 0, latest.count / 2 * Self.blockSize)
    }
}

struct Tempo: Sendable {
    let tick: Int
    let seconds: Double
    let secondsPerTick: Double
    let bpm: Double
}

struct TempoMap: Sendable {
    let values: [Tempo]
    init(_ changes: [Int: Int], ppq: Int) {
        var result = [Tempo]()
        for (tick, micros) in changes.sorted(by: { $0.key < $1.key }) {
            let seconds = result.last.map { $0.seconds + Double(tick - $0.tick) * $0.secondsPerTick } ?? 0
            result.append(
                Tempo(
                    tick: tick, seconds: seconds, secondsPerTick: Double(micros) / 1e6 / Double(ppq),
                    bpm: 60e6 / Double(micros)))
        }
        values = result
    }
    func at(_ tick: Int) -> Tempo { values[max(0, values.boundary { $0.tick > tick } - 1)] }
    func seconds(_ tick: Int) -> Double {
        let p = at(tick)
        return p.seconds + Double(tick - p.tick) * p.secondsPerTick
    }
    func tick(_ seconds: Double) -> Double {
        let p = values[max(0, values.boundary { $0.seconds > seconds } - 1)]
        let delta = (seconds - p.seconds) / p.secondsPerTick
        // A seek to an exact barline must not land one tick early when the
        // caller truncates the inverse conversion to an integer.
        let nearest = delta.rounded()
        let exact = p.seconds + nearest * p.secondsPerTick == seconds
        return Double(p.tick) + (exact ? nearest : delta)
    }
}

struct Meter: Equatable, Sendable {
    var count = 4, unit = 4
    func beat(_ ppq: Int) -> Int {
        max(1, Int((4.0 * Double(ppq) / Double(unit) * (unit >= 8 && count > 3 && count % 3 == 0 ? 3 : 1)).rounded()))
    }
}
struct Measure: Sendable {
    let start: Int, end: Int, meter: Meter
}

/// A port owns a full set of channels. Port zero keeps the original project
/// keys 0...15, so existing instrument overrides retain their meaning.
enum MIDIRoute {
    static let count = 256 * 16
    static func id(port: UInt8, channel: UInt8) -> Int { Int(port) * 16 + Int(channel & 15) }
    static func port(_ id: Int) -> Int { id / 16 }
    static func channel(_ id: Int) -> Int { id % 16 }
    static func percussion(_ id: Int) -> Bool { channel(id) == 9 }

    // Keep the original track/channel lane IDs on port zero. SMF track indices are 16-bit.
    static func line(track: Int, port: UInt8, channel: UInt8) -> Int {
        (Int(port) << 20) | (track << 4) | Int(channel)
    }
}

struct Note: Sendable, Equatable, Codable {
    var tick: Int
    var off: Int
    var pitch: Int
    let track: Int
    let channel: UInt8
    var velocity: UInt8
    var id = 0
    var port: UInt8 = 0
    var route: Int { MIDIRoute.id(port: port, channel: channel) }
    var start = 0.0, end = 0.0
    private enum CodingKeys: CodingKey { case tick, off, pitch, track, channel, velocity, id, port }
}

extension Note {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            tick: try values.decode(Int.self, forKey: .tick), off: try values.decode(Int.self, forKey: .off),
            pitch: try values.decode(Int.self, forKey: .pitch), track: try values.decode(Int.self, forKey: .track),
            channel: try values.decode(UInt8.self, forKey: .channel), velocity: try values.decode(UInt8.self, forKey: .velocity),
            id: try values.decode(Int.self, forKey: .id), port: try values.decodeIfPresent(UInt8.self, forKey: .port) ?? 0)
    }
}

struct Change: Sendable {
    let tick: Int, status: UInt8, a: UInt8, b: UInt8
    var port: UInt8 = 0
    var route: Int { MIDIRoute.id(port: port, channel: status) }

    /// Use breath as an expression fallback only on routes without an authored
    /// CC11 curve. Keep the source messages verbatim for inspection and export.
    static func forPlayback(_ controls: [Change], notes: [Note]) -> [Change] {
        var breath = Set<Int>()
        var expression = Set<Int>()
        for c in controls where c.status >> 4 == 11 {
            if c.a == 2 && c.b > 0 { breath.insert(c.route) }
            if c.a == 11 { expression.insert(c.route) }
        }
        breath.subtract(expression)
        guard !breath.isEmpty else { return controls }

        // Some notation exports duplicate the same dynamics in velocity and
        // CC2. Require repeated matches at different levels before softening
        // the additional gain. Both sequences are in absolute tick order.
        var levels = [Int: UInt8]()
        var counts = [Int: (total: Int, matches: Int, low: UInt8, high: UInt8)]()
        var next = 0
        for note in notes where breath.contains(note.route) {
            while next < controls.count && controls[next].tick <= note.tick {
                let c = controls[next]
                if c.status >> 4 == 11 && c.a == 2 { levels[c.route] = c.b }
                next += 1
            }
            guard let level = levels[note.route] else { continue }
            var stats = counts[note.route] ?? (0, 0, 127, 0)
            stats.total += 1
            if level == note.velocity {
                stats.matches += 1
                stats.low = min(stats.low, level)
                stats.high = max(stats.high, level)
            }
            counts[note.route] = stats
        }
        let mirrored = counts.filter { _, n in n.matches >= 4 && n.matches * 5 >= n.total * 4 && n.low < n.high }
        var playback = controls
        for (i, c) in controls.enumerated() where c.status >> 4 == 11 && c.a == 2 && breath.contains(c.route) {
            // The player squares CC11. Use a gentle square-root amplitude
            // response for duplicated dynamics, preserving silence and full scale.
            let level = mirrored[c.route] == nil ? c.b : UInt8((127 * sqrt(sqrt(Double(c.b) / 127))).rounded())
            playback[i] = Change(tick: c.tick, status: c.status, a: 11, b: level, port: c.port)
        }
        return playback
    }
}
struct KeyChange: Sendable {
    let tick: Int, fifths: Int
}
struct Marker: Sendable {
    let tick: Int, name: String
    var lyricTrack: Int?
}

struct Song: Sendable {
    let id: UUID
    let ppq: Int, trackCount: Int
    var notes: [Note] { audio.notes }
    let map: TempoMap
    let measures: [Measure]
    private(set) var written: WrittenScore?
    private(set) var revision: UUID
    let sourceNotes: [Note]
    private let sourceScore: WrittenScore?
    private let meters: [Int: Meter]
    let trackNames: [Int: String], instrumentNames: [Int: String]
    let keys: [KeyChange]
    private(set) var markers: [Marker]
    private(set) var controls: [Change]
    private(set) var playbackControls: [Change]
    let duration: Double
    var lastNoteEnd: Double { map.seconds(lanes.lazy.map(\.end).max() ?? 0) }
    private(set) var lanes: [Lane]
    private(set) var extent: ClosedRange<Int>
    private(set) var audio: PianoPerformance
    var mutedLines = Set<Int>()
    let usesEnsemble: Bool
    private(set) var midiChannels: [Int]
    private var index: IntervalIndex<Double>

    init(
        id: UUID, ppq: Int, tracks: Int, notes input: [Note], tempos: [Int: Int],
        meters: [Int: Meter], keys: [Int: Int], markers: [Marker], controls: [Change],
        written: WrittenScore? = nil,
        trackNames: [Int: String] = [:], instrumentNames: [Int: String] = [:]
    ) throws {
        let timeline = TempoMap(tempos, ppq: ppq)
        var source = input.sorted { $0.tick < $1.tick }
        for i in source.indices {
            if i.isMultiple(of: 8192) { try Task.checkCancellation() }
            source[i].id = i
            source[i].start = timeline.seconds(source[i].tick)
            source[i].end = timeline.seconds(source[i].off)
        }
        try self.init(
            id: id, ppq: ppq, tracks: tracks, source: source, timeline: timeline, meters: meters,
            keys: keys.map { KeyChange(tick: $0.key, fifths: $0.value) }.sorted { $0.tick < $1.tick },
            markers: markers.sorted { $0.tick < $1.tick }, controls: controls.sorted { $0.tick < $1.tick },
            written: written, trackNames: trackNames, instrumentNames: instrumentNames, edits: nil)
    }

    func applying(_ edits: NoteEdits?) throws -> Song {
        var revised = try Song(
            id: id, ppq: ppq, tracks: trackCount, source: sourceNotes, timeline: map, meters: meters,
            keys: keys, markers: markers, controls: controls, written: sourceScore,
            trackNames: trackNames, instrumentNames: instrumentNames, edits: edits)
        revised.mutedLines = mutedLines
        return revised
    }

    // One editor row per track, port and channel. Keep empty source rows
    // addressable after edits and cache the bounds for export previews.
    struct Lane: Sendable {
        let track: Int, channel: UInt8, port: UInt8
        var id: Int { MIDIRoute.line(track: track, port: port, channel: channel) }
        var route: Int { MIDIRoute.id(port: port, channel: channel) }
        var low = 127, high = 0
        var start = Int.max, end = 0, lastAttack = 0

        mutating func include(_ note: Note) {
            low = min(low, note.pitch)
            high = max(high, note.pitch)
            start = min(start, note.tick)
            lastAttack = note.tick
            end = max(end, note.off)
        }

        static func extent(_ lanes: [Lane]) -> ClosedRange<Int> {
            let low = lanes.lazy.map(\.low).min() ?? 127
            let high = lanes.lazy.map(\.high).max() ?? 0
            return high < low ? 21...108 : low...high
        }
    }

    // A shared channel still needs its pedal and program changes. A shared
    // physical track still needs its name and its remaining channels.
    var fullyMuted: (tracks: Set<Int>, routes: Set<Int>) {
        let muted = lanes.filter { mutedLines.contains($0.id) }
        let kept = lanes.filter { !mutedLines.contains($0.id) }
        return (
            Set(muted.map(\.track)).subtracting(kept.map(\.track)),
            Set(muted.map(\.route)).subtracting(kept.map(\.route))
        )
    }

    // Render the same performance in the score, roll, keyboard and soundtrack.
    // Keep the original timeline and track IDs for clip positions and colors.
    func forMovie(checkCancellation: () throws -> Void) rethrows -> Song {
        guard !mutedLines.isEmpty else { return self }
        var movie = self
        movie.revision = UUID()
        movie.audio = try audiblePerformance(checkCancellation: checkCancellation)
        movie.index = IntervalIndex(movie.notes, end: { $0.end })
        movie.written = try written?.excluding(mutedLines, checkCancellation: checkCancellation)
        let excluded = fullyMuted
        movie.markers.removeAll { $0.lyricTrack.map(excluded.tracks.contains) == true }
        movie.controls.removeAll { excluded.routes.contains($0.route) }
        movie.playbackControls.removeAll { excluded.routes.contains($0.route) }
        movie.midiChannels.removeAll { excluded.routes.contains($0) }
        movie.lanes.removeAll { mutedLines.contains($0.id) }
        movie.extent = Lane.extent(movie.lanes)
        movie.mutedLines = []
        return movie
    }

    private init(
        id: UUID, ppq: Int, tracks: Int, source: [Note], timeline: TempoMap, meters: [Int: Meter],
        keys: [KeyChange], markers: [Marker], controls: [Change], written: WrittenScore?,
        trackNames: [Int: String], instrumentNames: [Int: String], edits: NoteEdits?
    ) throws {
        self.id = id
        self.written = written
        sourceScore = written
        sourceNotes = source
        revision = edits == nil ? id : UUID()
        // Track IDs stay stable when a movie lays out only some of the staves.
        self.trackNames = written.map { score in
            Dictionary(uniqueKeysWithValues: zip(score.staves.indices, score.staves.map(\.name)))
        } ?? trackNames
        self.instrumentNames = instrumentNames
        self.meters = meters
        self.ppq = ppq
        trackCount = tracks
        self.keys = keys
        self.markers = markers
        self.controls = controls
        map = timeline
        let sorted = try edits?.applying(to: source, tracks: tracks, end: written?.measures.last?.end, map: timeline) ?? source
        usesEnsemble =
            controls.contains {
                ($0.status >> 4 == 12 && $0.a != 0)
                    || ($0.status >> 4 == 11 && ($0.a == 0 || $0.a == 32) && $0.b != 0)
            }
            || sorted.contains { $0.channel == 9 }
        playbackControls = Change.forPlayback(self.controls, notes: sorted)
        var rows = [Int: Lane]()
        if let written {
            for (index, staff) in written.staves.enumerated() {
                rows[staff.line(at: index)] = Lane(track: index, channel: staff.channel, port: 0)
            }
        } else if let edits {
            for id in edits.removed {
                let note = source[id]
                rows[note.line] = Lane(track: note.track, channel: note.channel, port: note.port)
            }
        }
        for (i, note) in sorted.enumerated() {
            if i.isMultiple(of: 8192) { try Task.checkCancellation() }
            rows[note.line, default: Lane(track: note.track, channel: note.channel, port: note.port)].include(note)
        }
        if rows.isEmpty { rows[0] = Lane(track: 0, channel: 0, port: 0) }
        lanes = rows.values.sorted { $0.id < $1.id }
        var lastOff = [Int: Int]()
        for lane in lanes where lane.end > 0 {
            lastOff[lane.route] = max(lastOff[lane.route] ?? 0, lane.end)
        }
        midiChannels = lastOff.keys.sorted()
        let lastRelease = lastOff.values.max() ?? 0
        // Preserve the audible tail of a held final chord. Empty track padding
        // or unrelated controller events must not create silent bars.
        var finalTick = max(1, lastRelease)
        var pedalDown = Set<Int>()
        for c in self.controls where c.status >> 4 == 11 && c.a == 64 {
            let ch = c.route
            guard let off = lastOff[ch] else { continue }
            if c.tick <= off {
                if c.b >= 64 { pedalDown.insert(ch) } else { pedalDown.remove(ch) }
            } else if c.b < 64 && pedalDown.remove(ch) != nil {
                finalTick = max(finalTick, c.tick)
            }
        }
        extent = Lane.extent(lanes)
        index = IntervalIndex(sorted, end: { $0.end })
        // Engraved scores have explicit pickup bars, rests and final barlines.
        // An articulation can release the last note well before the score ends.
        finalTick = max(finalTick, written?.measures.last?.end ?? 0)
        let performanceDuration = max(timeline.seconds(finalTick), 0.001)
        var bars = [Measure]()
        let changes = meters.keys.sorted()
        for (i, origin) in changes.enumerated() {
            if origin >= finalTick { break }
            let meter = meters[origin]!
            let next = i + 1 < changes.count ? changes[i + 1] : Int.max
            var at = origin
            var number = 1
            while at < min(finalTick, next) {
                guard bars.count < 500_000 else { throw MIDIError.tooLong }
                if bars.count.isMultiple(of: 8192) { try Task.checkCancellation() }
                // Round relative to the meter event so fractional bar lengths
                // (e.g. 3/8 at odd PPQ) don't accumulate a drift every bar.
                let span = (number * ppq * 4 * meter.count + meter.unit / 2) / meter.unit
                let end = min(max(at + 1, origin + span), next)
                bars.append(Measure(start: at, end: end, meter: meter))
                at = end
                number += 1
            }
        }
        measures = written?.measures ?? bars
        // Play through the rests in the last inferred MIDI bar. Keep the
        // original cutoff for a sustain pedal with no matching pedal-up.
        duration = max(performanceDuration, timeline.seconds(measures.last?.end ?? 0))
        try Task.checkCancellation()
        audio = PianoPerformance(
            notes: sorted, controls: playbackControls, map: timeline, duration: performanceDuration, routes: midiChannels)
        if let written, let edits { self.written = try revisedScore(written, edits: edits) }
    }
    func key(_ tick: Int) -> Int { keys[max(0, keys.boundary { $0.tick > tick } - 1)].fifths }
    func bar(_ tick: Int) -> Int { min(measures.count - 1, measures.boundary { $0.end > tick }) }
    func firstBar(_ options: ScoreOptions) -> Int { options.skipLead ? bar(notes.first?.tick ?? 0) : 0 }

    /// Indexed interval query, including sustains that began before the left edge.
    func visit(from: Double, through: Double, _ visit: (Note) -> Void) {
        index.visit(notes, from: from, through: through, start: { $0.start }, end: { $0.end }, visit)
    }
}
