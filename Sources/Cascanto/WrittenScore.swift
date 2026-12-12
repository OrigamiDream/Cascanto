import Foundation

enum Clef: Sendable {
    case treble, treble8va, treble8vb, bass, alto, tenor, percussion
    var center: Int {
        switch self {
        case .treble, .percussion: 34
        case .treble8va: 41
        case .treble8vb: 27
        case .bass: 22
        case .alto: 28
        case .tenor: 26
        }
    }
}

struct ScoreMarks: Sendable {
    enum Ornament { case trill, turn, invertedTurn, mordent, invertedMordent }
    enum Roll { case plain, up, down }
    enum Articulation: Int {
        case accent = 0xe4a0
        case staccato = 0xe4a2
        case tenuto = 0xe4a4
        case staccatissimo = 0xe4a6
        case marcato = 0xe4ac
        case fermata = 0xe4c0
    }
    enum Beam { case begin, middle, end, separate }
    struct Tremolo {
        enum Kind { case single, start, stop }
        let kind: Kind
        let strokes: Int
    }

    var ornament: Ornament?
    var trillFromAbove = false
    var trillInterval: Int?
    var trillBeats: Int?
    var roll: Roll?
    var rollStretch = 1.0
    var fermataStretch = 2.0
    var tupletScale = 1.0
    var tupletStart = false
    var tupletEnd = false
    struct CrossBeam: Hashable {
        let staff: Int, voice: Int, tick: Int
    }
    var crossBeam: CrossBeam?
    var tremolo: Tremolo?
    var articulations = [Articulation]()
    var stemUp: Bool?
    var clef: Clef?
    var beam: Beam?
    var lyric: String?
    var grace = [Head]()
    var velocity: Int?
    var graceAfter = false
    var graceBeams = 1
    var below: Bool?
    var hidden = false
}

struct WrittenScore: Sendable {
    struct Staff: Sendable {
        let name: String
        let part: Int
        let channel: UInt8
        var clef: Clef
        var abbreviation: String?
        var brace = false
    }
    struct Line: Sendable {
        var clef: Clef
        var doubleBar = false
        var changes: [(tick: Int, clef: Clef)] = []
        func clef(at tick: Int) -> Clef {
            changes.last { $0.tick <= tick }?.clef ?? clef
        }
        var fifths = 0
        var chords = [Chord]()
        var dynamics = [Marker]()
    }
    struct Span: Sendable {
        enum Kind: Hashable { case slur, pedal, octave, hairpin, trill }
        let kind: Kind
        let staff: Int, start: Int, end: Int, value: Int
        var hidden = false
        var endStaff: Int?
    }
    var spans = [Span]()
    var title: String?
    var subtitle: String?
    var composer: String?
    var tempoMarks = Set<Int>()
    var tempoWords = [Int: String]()
    var staffOffsets = [Double]()
    var staves: [Staff]
    var measures = [Measure]()
    var lines = [[Line]]()
}

extension Pitch {
    var midi: Int {
        let letter = (step % 7 + 7) % 7
        return ((step - letter) / 7 + 1) * 12 + Self.natural[letter] + alteration
    }
}

extension Rhythm {
    static func written(_ type: String?, dots: Int, tuplet: Int, ticks: Int) -> Rhythm {
        let names = ["whole", "half", "quarter", "eighth", "16th", "32nd", "64th", "128th", "256th"]
        let value = names.firstIndex(of: type ?? "")
        let nearest =
            value ?? (0...8).min { abs((ScoreBuilder.whole >> $0) - ticks) < abs((ScoreBuilder.whole >> $1) - ticks) }
        return Rhythm(denominator: 1 << (nearest ?? 2), dots: dots, tuplet: tuplet, ticks: Double(ticks))
    }
}

/// Both readers visit a measure at a time. Nothing from the performed note
/// stream feeds back into written durations, rests, voices or bar positions.
final class ScoreBuilder {
    // Integral through 256ths, triplets, quintuplets and septuplets.
    static let ppq = 6720, whole = ppq * 4
    static let maxBar = whole * 256
    var score: WrittenScore
    var lines: [WrittenScore.Line]
    var meter = Meter()
    var nominal: Int { Self.whole * meter.count / meter.unit }
    var start = 0, furthest = 0
    private struct SpanKey: Hashable {
        let kind: WrittenScore.Span.Kind
        let staff: Int, number: Int
    }
    private var open = [SpanKey: (tick: Int, value: Int, visible: Bool)]()
    private struct Endpoint {
        let kind: WrittenScore.Span.Kind, staff: Int, start: Int, value: Int
        let measure: Int, offset: Int, endStaff: Int, hidden: Bool
    }
    private var endpoints = [Endpoint]()
    private var tempos = [0: 500_000]
    private var tempoTicks = [0]
    var markers = [Marker]()
    var controls = [Change]()
    private var notes = [Note]()
    private var holds = [Int: (end: Int, stretch: Double)]()
    private var keys = [0: 0]
    private struct Tie: Hashable { let staff: Int, voice: Int, pitch: Int }
    private var ties = [Tie: Int]()
    private var velocities = [UInt8: Int]()
    private var levels = [UInt8: [(tick: Int, velocity: Int)]]()

    init(_ staves: [WrittenScore.Staff], measures: Int) throws {
        guard !staves.isEmpty, measures > 0 else { throw ScoreError.invalid }
        guard staves.count <= 128, measures <= 500_000, staves.count * measures <= 1_000_000 else {
            throw ScoreError.limit
        }
        score = WrittenScore(staves: staves)
        lines = staves.map { WrittenScore.Line(clef: $0.clef) }
        // Keep the same staff positions across page turns, with extra space
        // between instruments for the lower part’s ledger lines and accents.
        score.staffOffsets = [0]
        for i in staves.indices.dropFirst() {
            let distance = staves[i - 1].part == staves[i].part ? 16.5 : 19.5
            score.staffOffsets.append(score.staffOffsets[i - 1] + distance)
        }
    }

    static func channel(_ part: Int) -> UInt8 { UInt8(part % 15 + (part % 15 >= 9 ? 1 : 0)) }
    func setClef(_ clef: Clef, staff: Int, at tick: Int) {
        if tick == start {
            lines[staff].clef = clef
        } else {
            lines[staff].changes.append((tick, clef))
        }
    }
    func setMeter(_ count: Int?, _ unit: Int?) throws {
        guard let count, let unit, (1...255).contains(count), (1...256).contains(unit) else { throw ScoreError.invalid }
        meter = Meter(count: count, unit: unit)
    }
    func tempo(_ bpm: Double, at tick: Int) {
        if (1...1000).contains(bpm) {
            if tempos[tick] == nil {
                let next = tempoTicks.boundary { $0 > tick }
                tempoTicks.insert(tick, at: next)
            }
            tempos[tick] = Int((60e6 / bpm).rounded())
            score.tempoMarks.insert(tick)
        }
    }
    func dynamic(_ name: String?, velocity: Int?, staff: Int, at tick: Int) {
        let values = [
            "pppp": 20, "ppp": 30, "pp": 40, "p": 50, "mp": 62, "mf": 76,
            "f": 90, "ff": 105, "fff": 118, "ffff": 127, "sfz": 112, "fp": 90,
        ]
        if let name { lines[staff].dynamics.append(Marker(tick: tick, name: name)) }
        if let level = velocity.flatMap({ $0 > 0 ? $0 : nil }) ?? values[name ?? ""] {
            levels[score.staves[staff].channel, default: []].append((tick, min(level, 127)))
        }
    }

    func span(
        _ kind: WrittenScore.Span.Kind, staff: Int, tick: Int, begin: Bool, number: Int = 1,
        value: Int = 0, visible: Bool = true
    ) {
        let key = SpanKey(kind: kind, staff: staff, number: number)
        if begin {
            open[key] = (tick, value, visible)
        } else if let item = open.removeValue(forKey: key), tick > item.tick {
            score.spans.append(
                .init(
                    kind: kind, staff: staff, start: item.tick, end: tick, value: item.value,
                    hidden: !item.visible))
        }
    }

    // MuseScore locations are relative to the starting measure and beat.
    // Resolve them against actual bar lengths once pickups and tuplets are known.
    func connect(
        _ kind: WrittenScore.Span.Kind, staff: Int, at tick: Int, value: Int, visible: Bool,
        measures: Int, fractions: Int, staffMove: Int
    ) {
        guard (0...500_000).contains(measures), (-128...128).contains(staffMove),
            lines.indices.contains(staff + staffMove)
        else { return }
        endpoints.append(
            Endpoint(
                kind: kind, staff: staff, start: tick, value: value,
                measure: score.measures.count + measures, offset: tick - start + fractions,
                endStaff: staff + staffMove, hidden: !visible))
    }

    private func resolveSpans() {
        for item in endpoints where item.measure <= score.measures.count {
            let bar = item.measure == score.measures.count ? start : score.measures[item.measure].start
            let end = min(start, bar + item.offset)
            if end > item.start {
                score.spans.append(
                    .init(
                        kind: item.kind, staff: item.staff, start: item.start, end: end,
                        value: item.value, hidden: item.hidden, endStaff: item.endStaff))
            }
        }
        for (key, item) in open where key.kind == .pedal && start > item.tick {
            score.spans.append(
                .init(
                    kind: .pedal, staff: key.staff, start: item.tick, end: start,
                    value: item.value, hidden: !item.visible))
        }
        // Several staves may share a channel. Overlapping pedals sustain it
        // together, while adjacent pedals must release before re-engaging.
        var events = [(tick: Int, channel: UInt8, delta: Int)]()
        for span in score.spans where span.kind == .pedal {
            let channel = score.staves[span.staff].channel
            events.append((span.start, channel, 1))
            events.append((span.end, channel, -1))
        }
        var down = Array(repeating: 0, count: 16)
        for event in events.sorted(by: { ($0.tick, $0.delta) < ($1.tick, $1.delta) }) {
            let i = Int(event.channel)
            let wasDown = down[i] > 0
            down[i] += event.delta
            if wasDown != (down[i] > 0) {
                // Leave a release at this beat outside the following pedal.
                let tick = event.tick + (wasDown || event.tick == 0 ? 0 : 1)
                controls.append(Change(tick: tick, status: 0xb0 | event.channel, a: 64, b: wasDown ? 0 : 127))
            }
        }
    }

    func startsTrill(staff: Int, at tick: Int) -> Bool {
        open[SpanKey(kind: .trill, staff: staff, number: 1)]?.tick == tick
    }

    func octave(staff: Int, at tick: Int) -> Int {
        let key = SpanKey(kind: .octave, staff: staff, number: 1)
        if let item = open[key], item.tick <= tick { return item.value }
        return 0
    }

    func finishMeasure(length: Int? = nil, pickup: Bool = false) throws {
        try Task.checkCancellation()
        if let length, !(1...Self.maxBar).contains(length) { throw ScoreError.invalid }
        let actual = furthest - start
        let span = max(actual, length ?? (pickup && actual > 0 ? actual : nominal))
        guard (1...Self.maxBar).contains(span) else { throw ScoreError.limit }
        let end = start + span
        if lines[0].fifths != score.lines.last?.first?.fifths { keys[start] = lines[0].fifths }
        for channel in levels.keys { levels[channel]?.sort { $0.tick < $1.tick } }
        for staff in lines.indices {
            lines[staff].changes.sort { $0.tick < $1.tick }
            var current = lines[staff].clef
            lines[staff].changes.removeAll {
                guard $0.clef != current else { return true }
                current = $0.clef
                return false
            }
            let line = lines[staff]
            var chords = line.chords.sorted { $0.tick < $1.tick }
            if chords.isEmpty {
                chords = [
                    Chord(
                        tick: start, end: end,
                        rhythm: .written("whole", dots: 0, tuplet: 0, ticks: span), wholeRest: true)
                ]
            }
            var pairs = [Int: Int]()
            for i in chords.indices {
                chords[i].marks.clef = line.clef(at: chords[i].tick)
                guard chords[i].tick >= start, chords[i].tick < end, chords[i].end <= end else {
                    throw ScoreError.invalid
                }
                if chords[i].marks.articulations.contains(.fermata) {
                    let existing = holds[chords[i].tick]
                    holds[chords[i].tick] = (
                        max(existing?.end ?? 0, chords[i].end),
                        max(existing?.stretch ?? 1, chords[i].marks.fermataStretch)
                    )
                }
                chords[i].heads.sort { $0.pitch.step < $1.pitch.step }
                if let tremolo = chords[i].marks.tremolo {
                    if tremolo.kind == .start { pairs[chords[i].voice] = i }
                    if tremolo.kind == .stop, let j = pairs.removeValue(forKey: chords[i].voice) {
                        let interval = max(
                            1, Int((Double(Self.ppq >> tremolo.strokes) * chords[j].marks.tupletScale).rounded()))
                        let a = chords[j].tick
                        let z = chords[i].end
                        try perform(&chords[j], staff: staff, alternating: (z, interval, a))
                        try perform(&chords[i], staff: staff, alternating: (z, interval, a + interval))
                        continue
                    }
                    if tremolo.kind == .start { continue }
                }
                try perform(&chords[i], staff: staff)
            }
            for i in pairs.values { try perform(&chords[i], staff: staff) }
            Notation.accidentals(&chords, keys: [KeyChange(tick: start, fifths: line.fifths)])
            lines[staff].chords = chords
        }
        for (channel, changes) in levels { velocities[channel] = changes.last?.velocity }
        levels.removeAll(keepingCapacity: true)
        score.measures.append(Measure(start: start, end: end, meter: meter))
        score.lines.append(lines)
        lines = lines.map { WrittenScore.Line(clef: $0.clef(at: end), fifths: $0.fifths) }
        start = end
        furthest = end
    }

    private func perform(_ chord: inout Chord, staff: Int, alternating: (end: Int, interval: Int, start: Int)? = nil)
        throws
    {
        guard !chord.rest else { return }
        let channel = score.staves[staff].channel
        let changes = levels[channel] ?? []
        let index = changes.boundary { $0.tick > chord.tick }
        let level = chord.marks.velocity ?? (index == 0 ? velocities[channel] ?? 80 : changes[index - 1].velocity)
        let marks = chord.marks
        let accented = marks.articulations.contains(.accent) || marks.articulations.contains(.marcato)
        let velocity = UInt8(max(1, min(127, level + (accented ? 20 : 0))))
        let duration = chord.end - chord.tick
        // After-graces divide the second half of their principal note.
        // Short leading graces take a bounded slice of its attack instead.
        // MuseScore leaves room for the written turn at the end of a trill.
        // It is not a second set of performed notes on top of the trill.
        let trillEnding = marks.graceAfter && marks.ornament == .trill
        let grace = trillEnding ? [] : marks.grace
        let share = duration / (2 * max(1, grace.count))
        let graceStep = marks.graceAfter ? share : min(Self.ppq / 12, share)
        let graceLength = trillEnding ? min(duration / 2, Self.ppq / 8 * marks.grace.count) : graceStep * grace.count
        let afterGrace = chord.tick + (marks.graceAfter ? 0 : graceLength)
        let release = chord.end - (marks.graceAfter ? graceLength : 0)
        var rollStep = 0
        if marks.roll != nil && chord.heads.count > 1 {
            let tempoIndex = tempoTicks[tempoTicks.boundary { $0 > chord.tick } - 1]
            let rollTicks = Double(Self.ppq) * 66_667 / Double(tempos[tempoIndex] ?? 500_000) * marks.rollStretch
            rollStep = min(Int(rollTicks.rounded()), (release - afterGrace) * 9 / (10 * (chord.heads.count - 1)))
        }
        func play(_ pitch: Int, _ on: Int, _ off: Int) throws {
            guard (0...127).contains(pitch), off > on else { return }
            guard notes.count < 2_000_000 else { throw ScoreError.limit }
            if notes.count.isMultiple(of: 4096) { try Task.checkCancellation() }
            notes.append(Note(tick: on, off: off, pitch: pitch, track: staff, channel: channel, velocity: velocity))
        }
        for (i, head) in grace.enumerated() {
            let t = (marks.graceAfter ? release : chord.tick) + i * graceStep
            try play(head.sound ?? head.pitch.midi, t, t + graceStep)
        }
        for i in chord.heads.indices {
            let head = chord.heads[i]
            let pitch = head.sound ?? head.pitch.midi
            let tie = Tie(staff: staff, voice: chord.voice, pitch: pitch)
            let rank = marks.roll == .down ? chord.heads.count - 1 - i : i
            let on = afterGrace + rank * rollStep
            var off = release
            if !head.outgoing {
                if marks.articulations.contains(.staccatissimo) {
                    off = on + max(1, (off - on) / 4)
                } else if marks.articulations.contains(.staccato) {
                    off = on + max(1, (off - on) / 2)
                }
            }
            chord.heads[i].on = on
            chord.heads[i].off = off
            if head.incoming {
                var source = Tie(staff: staff, voice: chord.voice + head.tieVoiceOffset, pitch: pitch)
                // MusicXML can change voice at a tie without naming its source.
                // Follow a unique open unison only when it ends on this beat.
                if ties[source] == nil && head.tieVoiceOffset == 0 {
                    let matches = ties.filter {
                        $0.key.staff == staff && $0.key.pitch == pitch && notes[$0.value].off == chord.tick
                    }
                    if matches.count == 1, let match = matches.first { source = match.key }
                }
                if let prior = ties.removeValue(forKey: source), notes[prior].off == chord.tick {
                    notes[prior].off = off
                    if head.outgoing { ties[tie] = prior }
                    continue
                }
            }
            if let alternating {
                let first = alternating.start
                chord.heads[i].on = first
                chord.heads[i].off = alternating.end
                chord.heads[i].alternation = alternating.interval
                for t in stride(from: first, to: alternating.end, by: alternating.interval * 2) {
                    let stop = min(t + alternating.interval, alternating.end)
                    try play(pitch, t, stop)
                }
            } else if let tremolo = marks.tremolo {
                let step = max(1, Self.ppq >> (tremolo.strokes + chord.rhythm.beams))
                for t in stride(from: on, to: off, by: step) { try play(pitch, t, min(t + step, off)) }
            } else if let ornament = marks.ornament, i == chord.heads.count - 1 {
                func neighbor(_ delta: Int) -> Int {
                    let step = head.pitch.step + delta
                    let written = Pitch(step: step, alteration: Pitch.signature(step, lines[staff].fifths))
                    return pitch + written.midi - head.pitch.midi
                }
                let high = marks.trillInterval.map { pitch + $0 } ?? neighbor(1)
                let low = neighbor(-1)
                let pitches: [Int]
                switch ornament {
                case .trill: pitches = marks.trillFromAbove ? [high, pitch] : [pitch, high]
                case .mordent: pitches = [pitch, low, pitch]
                case .invertedMordent: pitches = [pitch, high, pitch]
                case .turn: pitches = [high, pitch, low, pitch]
                case .invertedTurn: pitches = [low, pitch, high, pitch]
                }
                let count = ornament == .trill ? marks.trillBeats ?? max(3, (off - on) * 8 / Self.ppq) : pitches.count
                let spacing = max(1, (off - on) / count)
                let step = ornament == .trill ? spacing : min(Self.ppq / 8, spacing)
                for j in 0..<count where on + j * step < off {
                    try play(
                        pitches[j % pitches.count], on + j * step, j + 1 == count ? off : min(off, on + (j + 1) * step))
                }
            } else {
                try play(pitch, on, off)
                if head.outgoing { ties[tie] = notes.count - 1 }
            }
        }
    }

    func song(_ id: UUID) throws -> Song {
        resolveSpans()
        // One tempo change affects the full ensemble, including sustained ties.
        // Multiple parts can carry a fermata at the very same beat.
        let original = TempoMap(tempos, ppq: Self.ppq)
        for (tick, hold) in holds.sorted(by: { $0.key < $1.key }) {
            let end = hold.end
            tempos[tick] = Int((hold.stretch * 60e6 / original.at(tick).bpm).rounded())
            if tempos[end] == nil { tempos[end] = Int((60e6 / original.at(end).bpm).rounded()) }
        }
        return try Song(
            id: id, ppq: Self.ppq, tracks: score.staves.count, notes: notes, tempos: tempos, meters: [:],
            keys: keys, markers: markers, controls: controls, written: score)
    }
}
