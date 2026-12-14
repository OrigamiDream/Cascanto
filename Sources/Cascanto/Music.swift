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
struct Note: Sendable, Equatable, Codable {
    var tick: Int
    var off: Int
    var pitch: Int
    let track: Int
    let channel: UInt8
    var velocity: UInt8
    var id = 0
    var start = 0.0, end = 0.0
    private enum CodingKeys: CodingKey { case tick, off, pitch, track, channel, velocity, id }
}
struct Change: Sendable {
    let tick: Int, status: UInt8, a: UInt8, b: UInt8
}
struct KeyChange: Sendable {
    let tick: Int, fifths: Int
}
struct Marker: Sendable {
    let tick: Int, name: String
}

struct Song: Sendable {
    let id: UUID
    let ppq: Int, trackCount: Int
    let notes: [Note]
    let map: TempoMap
    let measures: [Measure]
    private(set) var written: WrittenScore?
    let revision: UUID
    let sourceNotes: [Note]
    private let sourceScore: WrittenScore?
    private let meters: [Int: Meter]
    let trackNames: [Int: String], instrumentNames: [Int: String]
    let keys: [KeyChange]
    let markers: [Marker]
    let controls: [Change]
    let duration: Double
    let lastNoteEnd: Double
    let extent: ClosedRange<Int>
    let audio: PianoPerformance
    let usesEnsemble: Bool
    let midiChannels: [Int]
    private let index: IntervalIndex<Double>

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
        try Song(
            id: id, ppq: ppq, tracks: trackCount, source: sourceNotes, timeline: map, meters: meters,
            keys: keys, markers: markers, controls: controls, written: sourceScore,
            trackNames: trackNames, instrumentNames: instrumentNames, edits: edits)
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
        self.trackNames = trackNames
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
        var low = 127
        var high = 0
        var lastOff = [Int](repeating: -1, count: 16)
        for i in sorted.indices {
            if i.isMultiple(of: 8192) { try Task.checkCancellation() }
            low = min(low, sorted[i].pitch)
            high = max(high, sorted[i].pitch)
            let ch = Int(sorted[i].channel)
            lastOff[ch] = max(lastOff[ch], sorted[i].off)
        }
        midiChannels = lastOff.indices.filter { lastOff[$0] >= 0 }
        let lastRelease = max(0, lastOff.max() ?? 0)
        lastNoteEnd = timeline.seconds(lastRelease)
        // Preserve the audible tail of a held final chord. Empty track padding
        // or unrelated controller events must not create silent bars.
        var finalTick = max(1, lastRelease)
        var pedalDown = [Bool](repeating: false, count: 16)
        for c in self.controls where c.status >> 4 == 11 && c.a == 64 {
            let ch = Int(c.status & 15)
            if c.tick <= lastOff[ch] {
                pedalDown[ch] = c.b >= 64
            } else if pedalDown[ch] && c.b < 64 {
                finalTick = max(finalTick, c.tick)
                pedalDown[ch] = false
            }
        }
        extent = high < low ? 21...108 : low...high
        notes = sorted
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
        audio = PianoPerformance(notes: sorted, controls: self.controls, map: timeline, duration: performanceDuration)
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
