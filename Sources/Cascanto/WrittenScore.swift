import Foundation

enum Clef: Sendable {
    case treble, treble8va, treble8vb, bass, bass8vb, alto, tenor, percussion
    var isBass: Bool { self == .bass || self == .bass8vb }
    var center: Int {
        switch self {
        case .treble, .percussion: 34
        case .treble8va: 41
        case .treble8vb: 27
        case .bass: 22
        case .bass8vb: 15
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
    var tupletLabel: String?
    var tupletAbove: Bool?
    struct CrossBeam: Hashable {
        let staff: Int, voice: Int, tick: Int
        let fullTuplet: Bool
    }
    var crossBeam: CrossBeam?
    var tremolo: Tremolo?
    var articulations = [Articulation]()
    var stemUp: Bool?
    var clef: Clef?
    var beam: Beam?
    var lyric: String?
    struct Grace {
        var heads: [Head]
        var staff: Int?
        var clef: Clef?
        var beamStart = false
        var slash = false
        var slur = false
    }
    var grace = [Grace]()
    var velocity: Int?
    var sourceStaff: Int?
    var playAccent = true
    var breve = false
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

        func line(at index: Int) -> Int { MIDIRoute.line(track: index, port: 0, channel: channel) }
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
        var expressions = [Marker]()
    }
    struct Span: Sendable {
        enum Kind: Hashable { case slur, pedal, octave, hairpin, trill, textLine }
        let kind: Kind
        var staff: Int
        let start: Int
        var end: Int
        let value: Int
        var hidden = false
        var endStaff: Int?
        var velocityChange: Int = 0
        var play = true
        var crescendo: Bool { value == 0 || value == 2 }
    }
    struct Glissando {
        struct Anchor: Hashable {
            var staff: Int
            let tick: Int, pitch: Pitch
        }
        var end: Anchor
        let whiteKeys: Bool, hidden: Bool, play: Bool
    }
    var glissandi = [Glissando.Anchor: Glissando]()
    var spans = [Span]()
    var title: String?
    var subtitle: String?
    var composer: String?
    var tempoMarks = Set<Int>()
    var tempoWords = [Int: String]()
    // Keep the same positions across pages, with extra space between instruments.
    var staffOffsets: [Double] {
        var offsets = [0.0]
        for i in staves.indices.dropFirst() {
            let distance = staves[i - 1].part == staves[i].part ? 16.5 : 19.5
            offsets.append(offsets[i - 1] + distance)
        }
        return offsets
    }
    var staves: [Staff]
    var measures = [Measure]()
    var lines = [[Line]]()

    func staffIndices(excluding muted: Set<Int>) -> [Int] {
        staves.indices.filter { !muted.contains(staves[$0].line(at: $0)) }
    }

    // A staff can also be referenced by a mark on a different staff. Drop
    // marks with missing endpoints and translate the others to the new layout.
    func excluding(_ muted: Set<Int>, checkCancellation: () throws -> Void) rethrows -> WrittenScore? {
        let kept = staffIndices(excluding: muted)
        guard !kept.isEmpty else { return nil }
        guard kept.count != staves.count else { return self }
        let index = Dictionary(uniqueKeysWithValues: zip(kept, kept.indices))
        var score = self
        score.staves = kept.map { staves[$0] }
        score.lines = try lines.enumerated().map { bar, lines in
            if bar.isMultiple(of: 256) { try checkCancellation() }
            return kept.map { staff in
                var line = lines[staff]
                for i in line.chords.indices where !line.chords[i].marks.grace.isEmpty {
                    line.chords[i].marks.grace = line.chords[i].marks.grace.compactMap { grace in
                        guard let original = grace.staff else { return grace }
                        guard let staff = index[original] else { return nil }
                        var grace = grace
                        grace.staff = staff
                        return grace
                    }
                }
                return line
            }
        }
        score.spans = spans.compactMap { span in
            guard let start = index[span.staff] else { return nil }
            var span = span
            span.staff = start
            if let end = span.endStaff {
                guard let target = index[end] else { return nil }
                span.endStaff = target
            }
            return span
        }
        score.glissandi = [:]
        for (anchor, slide) in glissandi {
            guard let start = index[anchor.staff], let end = index[slide.end.staff] else { continue }
            var anchor = anchor
            var slide = slide
            anchor.staff = start
            slide.end.staff = end
            score.glissandi[anchor] = slide
        }
        return score
    }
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

/// Dynamics are relative to the instrument, even when unrelated parts reuse
/// a MIDI channel. Only the voices with their own markings need a separate curve.
private struct VelocityCurve {
    struct Mark {
        let tick: Int, level: Int
        var release: Int?
    }
    private struct Segment {
        let start: Int, end: Int, from: Int, to: Int
        var transient = false
        func level(at tick: Int) -> Int {
            guard tick < end else { return to }
            return from + (to - from) * (tick - start) / (end - start)
        }
    }
    private var segments = [Segment]()

    init(marks: [Mark], hairpins: [WrittenScore.Span]) {
        let marks = marks.sorted { $0.tick < $1.tick }
        var next = 0
        func addMarks(through tick: Int) {
            while next < marks.count, marks[next].tick <= tick {
                let mark = marks[next]
                // A forceful attack (fp, sfz) settles before the next phrase.
                let end = mark.tick + (mark.release == nil ? 0 : ScoreBuilder.ppq * 5 / 4)
                segments.append(
                    Segment(
                        start: mark.tick, end: end, from: mark.level, to: mark.release ?? mark.level,
                        transient: mark.release != nil))
                next += 1
            }
        }
        var previousEnd = 0
        for span in hairpins {
            // Two staves can repeat the same wedge or overlap at a swell.
            var start = max(span.start, previousEnd)
            guard span.end > start else { continue }
            addMarks(through: start)
            let prior = segments.last
            // A wedge following fp or sfz starts after its short decay. The
            // unmarked destination is relative to the written attack dynamic.
            if let prior, prior.transient, prior.end < span.end {
                start = max(start, prior.end)
                addMarks(through: start)
            }
            let from = segments.last?.level(at: start) ?? 80
            let base = segments.last.flatMap { $0.transient ? $0.from : nil } ?? from
            let direction = span.crescendo ? 1 : -1
            // Without an explicit destination, move one dynamic step.
            let relative =
                span.velocityChange == 0 ? base + direction * 16 : from + direction * abs(span.velocityChange)
            var target = min(127, max(1, relative))
            var end = span.end
            if next < marks.count, marks[next].tick <= end, span.velocityChange == 0,
                (marks[next].level - from) * direction > 0
            {
                end = marks[next].tick
                target = marks[next].level
            }
            segments.append(Segment(start: start, end: end, from: from, to: target))
            previousEnd = end
        }
        addMarks(through: Int.max)
    }

    func level(at tick: Int) -> Int {
        let i = segments.boundary { $0.start > tick }
        return i == 0 ? 80 : segments[i - 1].level(at: tick)
    }
}

/// Both readers visit a measure at a time. Nothing from the performed note
/// stream feeds back into written durations, rests, voices or bar positions.
final class ScoreBuilder {
    // Integral through 256ths, triplets, quintuplets and septuplets.
    static let ppq = 6720, whole = ppq * 4
    static let maxBar = whole * 256
    var legacyAttacks = false
    var score: WrittenScore
    var lines: [WrittenScore.Line]
    var meter = Meter()
    var nominal: Int { Self.whole * meter.count / meter.unit }
    var start = 0, furthest = 0
    private struct SpanKey: Hashable {
        let kind: WrittenScore.Span.Kind
        let staff: Int, number: Int
    }
    private var open = [SpanKey: WrittenScore.Span]()
    private struct Endpoint {
        let span: WrittenScore.Span
        let measure: Int, offset: Int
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
    private struct Voice: Hashable { let staff: Int, number: Int }
    private var levels = [Int: [VelocityCurve.Mark]]()
    private var voiceLevels = [Voice: [VelocityCurve.Mark]]()
    private var curves = [Int: VelocityCurve]()
    private var voiceCurves = [Voice: VelocityCurve]()

    init(_ staves: [WrittenScore.Staff], measures: Int) throws {
        guard !staves.isEmpty, measures > 0 else { throw ScoreError.invalid }
        guard staves.count <= 128, measures <= 500_000, staves.count * measures <= 1_000_000 else {
            throw ScoreError.limit
        }
        score = WrittenScore(staves: staves)
        lines = staves.map { WrittenScore.Line(clef: $0.clef) }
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
    func tempo(_ bpm: Double, at tick: Int, visible: Bool = true) {
        if (1...1000).contains(bpm) {
            if tempos[tick] == nil {
                let next = tempoTicks.boundary { $0 > tick }
                tempoTicks.insert(tick, at: next)
            }
            tempos[tick] = Int((60e6 / bpm).rounded())
            if visible { score.tempoMarks.insert(tick) }
        }
    }
    func dynamic(
        _ name: String?, velocity: Int?, staff: Int, at tick: Int, voice: Int? = nil, visible: Bool = true,
        play: Bool = true
    ) {
        let values = [
            "pppp": 20, "ppp": 30, "pp": 40, "p": 50, "mp": 62, "mf": 76,
            "f": 90, "ff": 105, "fff": 118, "ffff": 127, "fffff": 127, "sfz": 112, "sffz": 126, "fp": 90,
        ]
        if visible, let name { lines[staff].dynamics.append(Marker(tick: tick, name: name)) }
        guard play, let level = velocity.flatMap({ $0 > 0 ? $0 : nil }) ?? values[name ?? ""] else { return }
        var mark = VelocityCurve.Mark(tick: tick, level: min(level, 127))
        if name == "fp" { mark.release = min(mark.level, 49) }
        if name == "sfz" || name == "sffz" { mark.release = max(1, mark.level - 18) }
        if let voice {
            voiceLevels[Voice(staff: staff, number: voice), default: []].append(mark)
        } else {
            levels[score.staves[staff].part, default: []].append(mark)
        }
    }

    private func resolveDynamics() throws {
        let hairpins = score.spans.filter { $0.kind == .hairpin && $0.play }.sorted { $0.start < $1.start }
        let wedges = Dictionary(grouping: hairpins) { score.staves[$0.staff].part }
        for part in Set(levels.keys).union(wedges.keys) {
            curves[part] = VelocityCurve(marks: levels[part] ?? [], hairpins: wedges[part] ?? [])
        }
        // Bound duplicated part-wide events even for scores with many private voices.
        var remaining = 2_000_000
        for (voice, marks) in voiceLevels {
            try Task.checkCancellation()
            let part = score.staves[voice.staff].part
            let common = levels[part] ?? []
            let spans = wedges[part] ?? []
            remaining -= common.count + spans.count
            guard remaining >= 0 else { throw ScoreError.limit }
            voiceCurves[voice] = VelocityCurve(marks: common + marks, hairpins: spans)
        }
    }

    func span(
        _ kind: WrittenScore.Span.Kind, staff: Int, tick: Int, begin: Bool, number: Int = 1,
        value: Int = 0, visible: Bool = true, velocityChange: Int = 0, play: Bool = true
    ) {
        let key = SpanKey(kind: kind, staff: staff, number: number)
        if begin {
            open[key] = .init(
                kind: kind, staff: staff, start: tick, end: tick, value: value,
                hidden: !visible, velocityChange: velocityChange, play: play)
        } else if var item = open.removeValue(forKey: key), tick > item.start {
            item.end = tick
            score.spans.append(item)
        }
    }

    // MuseScore locations are relative to the starting measure and beat.
    // Resolve them against actual bar lengths once pickups and tuplets are known.
    func connect(
        _ kind: WrittenScore.Span.Kind, staff: Int, at tick: Int, value: Int, visible: Bool,
        measures: Int, fractions: Int, staffMove: Int, velocityChange: Int = 0, play: Bool = true
    ) {
        guard (0...500_000).contains(measures), (-128...128).contains(staffMove),
            lines.indices.contains(staff + staffMove)
        else { return }
        endpoints.append(
            Endpoint(
                span: .init(
                    kind: kind, staff: staff, start: tick, end: tick, value: value, hidden: !visible,
                    endStaff: staff + staffMove, velocityChange: velocityChange, play: play),
                measure: score.measures.count + measures, offset: tick - start + fractions))
    }

    private func resolveSpans() {
        for item in endpoints where item.measure <= score.measures.count {
            let bar = item.measure == score.measures.count ? start : score.measures[item.measure].start
            var span = item.span
            span.end = min(start, bar + item.offset)
            if span.end > span.start { score.spans.append(span) }
        }
        for (key, item) in open where key.kind == .pedal && start > item.start {
            var span = item
            span.end = start
            score.spans.append(span)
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
        open[SpanKey(kind: .trill, staff: staff, number: 1)]?.start == tick
    }

    func octave(staff: Int, at tick: Int) -> Int {
        let key = SpanKey(kind: .octave, staff: staff, number: 1)
        if let item = open[key], item.start <= tick { return item.value }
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
            }
            Notation.accidentals(&chords, keys: [KeyChange(tick: start, fifths: line.fifths)])
            lines[staff].chords = chords
        }
        score.measures.append(Measure(start: start, end: end, meter: meter))
        score.lines.append(lines)
        lines = lines.map { WrittenScore.Line(clef: $0.clef(at: end), fifths: $0.fifths) }
        start = end
        furthest = end
    }

    // A hairpin can end several measures later. Perform only after both the
    // relative endpoints and the markings on the other staves are available.
    private func performScore() throws {
        for bar in score.lines.indices {
            try Task.checkCancellation()
            swap(&lines, &score.lines[bar])
            for staff in lines.indices {
                var chords = [Chord]()
                swap(&chords, &lines[staff].chords)
                var pairs = [Int: Int]()
                for i in chords.indices {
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
                lines[staff].chords = chords
            }
            swap(&lines, &score.lines[bar])
        }
    }

    private func perform(_ chord: inout Chord, staff: Int, alternating: (end: Int, interval: Int, start: Int)? = nil)
        throws
    {
        guard !chord.rest else { return }
        let channel = score.staves[staff].channel
        let marks = chord.marks
        let home = marks.sourceStaff ?? staff
        let voice = Voice(staff: home, number: chord.voice - (home == staff ? 0 : 4))
        let muse = marks.sourceStaff != nil && !legacyAttacks
        let tieStaff = muse ? voice.staff : staff
        let tieVoice = muse ? voice.number : chord.voice
        let dynamics = voiceCurves[voice] ?? curves[score.staves[home].part]
        let accented =
            marks.playAccent && (marks.articulations.contains(.accent) || marks.articulations.contains(.marcato))
        let duration = chord.end - chord.tick
        // After-graces divide the second half of their principal note.
        // Short leading graces take a bounded slice of its attack instead.
        // MuseScore leaves room for the written turn at the end of a trill.
        // It is not a second set of performed notes on top of the trill.
        let trillEnding = marks.graceAfter && marks.ornament == .trill
        let grace = trillEnding ? [] : marks.grace
        let share = duration / (2 * max(1, grace.count))
        // A crushed chord tied to the principal anticipates the beat.
        let anticipate =
            muse && !marks.graceAfter && grace.count == 1 && grace[0].slash
            && grace[0].heads.allSatisfy(\.outgoing) && chord.tick >= Self.ppq / 8
        let graceStep = anticipate ? Self.ppq / 8 : marks.graceAfter ? share : min(Self.ppq / 12, share)
        let graceLength = trillEnding ? min(duration / 2, Self.ppq / 8 * marks.grace.count) : graceStep * grace.count
        let afterGrace = chord.tick + (marks.graceAfter || anticipate ? 0 : graceLength)
        let release = chord.end - (marks.graceAfter ? graceLength : 0)
        func microsPerBeat() -> Int {
            let index = tempoTicks.boundary { $0 > chord.tick } - 1
            return tempos[tempoTicks[index]] ?? 500_000
        }
        var rollStep = 0
        if marks.roll != nil && chord.heads.count > 1 {
            let rollTicks = Double(Self.ppq) * 66_667 / Double(microsPerBeat()) * marks.rollStretch
            rollStep = min(Int(rollTicks.rounded()), (release - afterGrace) * 9 / (10 * (chord.heads.count - 1)))
        }
        func play(_ pitch: Int, _ on: Int, _ off: Int) throws {
            guard (0...127).contains(pitch), off > on else { return }
            guard notes.count < 2_000_000 else { throw ScoreError.limit }
            if notes.count.isMultiple(of: 4096) { try Task.checkCancellation() }
            let level = marks.velocity ?? dynamics?.level(at: anticipate ? max(on, chord.tick) : on) ?? 80
            let attack = accented ? (marks.sourceStaff == nil ? level + 20 : level * 6 / 5) : level
            let velocity = UInt8(max(1, min(127, attack)))
            notes.append(Note(tick: on, off: off, pitch: pitch, track: staff, channel: channel, velocity: velocity))
        }
        var graceNotes = [Int: Int]()
        for (i, group) in grace.enumerated() {
            let t = (marks.graceAfter ? release : chord.tick) + i * graceStep - (anticipate ? graceStep : 0)
            for (j, head) in group.heads.enumerated() where !head.muted && graceStep > 0 {
                let pitch = head.sound ?? head.pitch.midi
                try play(pitch, t, t + graceStep)
                chord.marks.grace[i].heads[j].on = t
                chord.marks.grace[i].heads[j].off = t + graceStep
                if muse && (marks.graceAfter || head.outgoing) { graceNotes[pitch] = notes.count - 1 }
            }
        }
        for i in chord.heads.indices {
            let head = chord.heads[i]
            if head.muted {
                chord.heads[i].off = head.on
                continue
            }
            let pitch = head.sound ?? head.pitch.midi
            let tie = Tie(staff: tieStaff, voice: tieVoice, pitch: pitch)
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
                if !marks.graceAfter, let prior = graceNotes[pitch] {
                    notes[prior].off = off
                    if head.outgoing { ties[tie] = prior }
                    continue
                }
                var source = Tie(
                    staff: tieStaff + head.tieStaffOffset, voice: tieVoice + head.tieVoiceOffset, pitch: pitch)
                // MusicXML can change voice at a tie without naming its source.
                // Follow a unique open unison only when it ends on this beat.
                if ties[source] == nil && head.tieVoiceOffset == 0 {
                    let matches = ties.filter {
                        $0.key.staff == tieStaff && $0.key.pitch == pitch && notes[$0.value].off == chord.tick
                    }
                    if matches.count == 1, let match = matches.first { source = match.key }
                }
                // Explicit MuseScore ties can bridge intervening notes in
                // the same voice, or continue after an after-grace passage.
                if let prior = ties.removeValue(forKey: source), notes[prior].off == chord.tick || muse {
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
                let strokes = muse && microsPerBeat() > 1_000_000 ? 16 : 8
                let count =
                    ornament == .trill ? marks.trillBeats ?? max(3, (off - on) * strokes / Self.ppq) : pitches.count
                let spacing = max(1, (off - on) / count)
                let step = ornament == .trill ? spacing : min(Self.ppq / 8, spacing)
                for j in 0..<count where on + j * step < off {
                    try play(
                        pitches[j % pitches.count], on + j * step, j + 1 == count ? off : min(off, on + (j + 1) * step))
                }
            } else if muse, !head.outgoing,
                let slide = score.glissandi[.init(staff: staff, tick: chord.tick, pitch: head.pitch)],
                slide.play, slide.end.tick == chord.end, slide.end.pitch.midi != pitch
            {
                // Leave the written attack in place and sweep into the target.
                // The destination chord supplies its own final attack.
                let target = slide.end.pitch.midi
                let step = (target - pitch).signum()
                let keys = stride(from: pitch + step, to: target, by: step).filter {
                    !slide.whiteKeys || Pitch.natural.contains($0 % 12)
                }
                let window = Self.ppq * 220_000 / microsPerBeat()
                let length = keys.isEmpty ? 0 : min((off - on) / 2, window)
                try play(pitch, on, off - length)
                for (i, key) in keys.enumerated() {
                    let t = off - length + length * i / keys.count
                    try play(key, t, off - length + length * (i + 1) / keys.count)
                }
            } else {
                try play(pitch, on, off)
                if head.outgoing { ties[tie] = graceNotes[pitch] ?? (notes.count - 1) }
            }
        }
    }

    func song(_ id: UUID) throws -> Song {
        resolveSpans()
        try resolveDynamics()
        try performScore()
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
