import Foundation

struct Pitch: Sendable, Hashable {
    // Diatonic positions, with middle C at 28.
    let step: Int, alteration: Int
    static let natural = [0, 2, 4, 5, 7, 9, 11]
    static let sharps = [3, 0, 4, 1, 5, 2, 6], flats = [6, 2, 5, 1, 4, 0, 3]
    static func signature(_ step: Int, _ key: Int) -> Int {
        let order = key < 0 ? flats : sharps
        return order.prefix(abs(key)).contains((step % 7 + 7) % 7) ? key.signum() : 0
    }
    static func spell(_ midi: Int, key: Int, upper: Bool) -> Self {
        var best = 100
        var pitch = Pitch(step: 0, alteration: 0)
        for octave in (midi / 12 - 2)...(midi / 12) {
            for letter in 0..<7 {
                let alt = midi - (octave + 1) * 12 - natural[letter]
                if abs(alt) > 1 { continue }
                let step = octave * 7 + letter
                let cost = 20 * abs(alt - signature(step, key)) + 2 * abs(alt) + ((upper ? alt < 0 : alt > 0) ? 1 : 0)
                if cost < best {
                    best = cost
                    pitch = Pitch(step: step, alteration: alt)
                }
            }
        }
        return pitch
    }
}

struct Rhythm: Sendable {
    let denominator: Int, dots: Int, tuplet: Int, ticks: Double
    var beams: Int { max(0, denominator.trailingZeroBitCount - 2) }

    // Use only with an established triplet grid. Keep the straight value
    // immediately below it (e.g. 120 ticks versus 160 at 480 PPQ) separate.
    fileprivate func fitsTriplet(_ gate: Int) -> Bool {
        tuplet == 3 && Double(gate) > (ticks * 0.75).rounded() && Double(gate) <= ticks * 1.1
    }

    static func table(_ ppq: Int) -> [Self] {
        var result = [Self]()
        for p in 0...8 {
            for dots in 0...2 {
                for n in dots == 0 ? [0, 3, 5, 7] : [0] {
                    let base = Double(ppq * 4) / Double(1 << p) * (2 - pow(0.5, Double(dots)))
                    let length = n == 0 ? base : base * (n == 3 ? 2 : 4) / Double(n)
                    result.append(Self(denominator: 1 << p, dots: dots, tuplet: n, ticks: length))
                }
            }
        }
        return result
    }
}

extension Note {
    var line: Int { MIDIRoute.line(track: track, port: port, channel: channel) }
}

struct Head: Sendable {
    let pitch: Pitch
    var on: Int, off: Int
    let incoming: Bool, outgoing: Bool
    // A coarse display grid can put independently sounding unisons on one head.
    // Keep gaps between those attacks when tinting the written note.
    var extraGates: [Range<Int>] = []
    var sound: Int?
    var alternation: Int?
    var tieVoiceOffset = 0
    var tieStaffOffset = 0
    var small = false
    var hidden = false
    var muted = false
    var headValue: Int?
    var accidental: Int?
    var column = 0
}
struct Chord: Sendable {
    let tick: Int, end: Int, rhythm: Rhythm
    var heads = [Head]()
    var wholeRest = false
    var accidentalFan = false
    var marks = ScoreMarks()
    var voice = 0
    fileprivate var source = Int.max
    fileprivate(set) var detachedBeam = false

    func canBeam(after previous: Chord) -> Bool {
        rhythm.beams > 0 && previous.rhythm.beams > 0 && (previous.end == tick || detachedBeam)
    }

    init(tick: Int, end: Int, rhythm: Rhythm, wholeRest: Bool = false, voice: Int = 0) {
        self.tick = tick
        self.end = end
        self.rhythm = rhythm
        self.wholeRest = wholeRest
        self.voice = voice
    }

    var rest: Bool { heads.isEmpty }
    var columns: Int { heads.reduce(0) { max($0, $1.accidental == nil ? 0 : $1.column + 1) } }
}

/// Only transcribe the requested system. Dense scores need no per-song glyph graph.
struct Notation {
    let song: Song, options: ScoreOptions
    let rhythms: [Rhythm]
    private let tuplets: [Int: Rhythm]
    init(song: Song, options: ScoreOptions) {
        self.song = song
        self.options = options
        let table = Rhythm.table(song.ppq)
        let binary = table.filter { $0.tuplet == 0 }
        rhythms = binary
        // A rounded tuplet can alternate between two integral spacings.
        // Resolve ambiguous spacings once per system, preferring straight notes.
        var candidates = [Int: Rhythm]()
        for r in table where r.tuplet > 0 && r.ticks >= 4 {
            for gap in Int(r.ticks.rounded(.down))...Int(r.ticks.rounded(.up)) {
                let error = abs(r.ticks - Double(gap))
                if let previous = candidates[gap], abs(previous.ticks - Double(gap)) <= error { continue }
                if binary.contains(where: { abs($0.ticks - Double(gap)) <= error }) { continue }
                candidates[gap] = r
            }
        }
        tuplets = candidates
    }
    private struct Slice: Hashable { let start: Int, end: Int }
    private struct Unison {
        let first: Note
        var end: Int
        var more = [Range<Int>]()

        mutating func include(_ n: Note) {
            if more.isEmpty && n.tick <= end {
                end = max(n.off, end)
            } else if let last = more.last, n.tick <= last.upperBound {
                more[more.count - 1] = last.lowerBound..<max(last.upperBound, n.off)
            } else {
                more.append(n.tick..<n.off)
            }
        }
    }

    private func parts(_ from: Int, _ to: Int, measure: Measure, rest: Bool) -> [Chord] {
        var parts = [Chord]()
        var t = from
        let ppq = song.ppq
        let beat = measure.meter.beat(ppq)
        while t < to {
            let offset = t - measure.start
            let until = rest && offset % beat != 0 ? min(to, t + beat - offset % beat) : to
            let remaining = Double(until - t)
            let grid = Double(ppq) / 64
            let binary = abs(remaining - (remaining / grid).rounded() * grid) <= 0.51
            var match: Rhythm?
            var largest: Rhythm?
            var cost = Double.infinity
            for r in rhythms {
                if rest {
                    if r.dots > 0 && abs(r.ticks - Double(beat)) > 0.51 { continue }
                    let pos = Double(offset) / r.ticks
                    if abs(pos - pos.rounded()) * r.ticks > 0.51 { continue }
                }
                let delta = abs(remaining - r.ticks)
                if r.ticks <= remaining && r.ticks > (largest?.ticks ?? 0) { largest = r }
                if binary && delta > 0.51 { continue }
                let penalty = delta / remaining + Double(r.dots) * 0.05
                if delta / remaining <= 0.13 && penalty < cost {
                    match = r
                    cost = penalty
                }
            }
            let choice = match ?? largest ?? rhythms[rhythms.count - 3]
            let end = match == nil && largest != nil ? min(until, t + max(1, Int(choice.ticks.rounded()))) : until
            parts.append(Chord(tick: t, end: end, rhythm: choice))
            t = end
        }
        return parts
    }

    /// An onset pattern belongs to a track and channel. A simultaneous straight
    /// accompaniment must not break a triplet or turn a short gate into a tuplet.
    private struct Pulse {
        let start: Int
        let end: Int
        let rhythm: Rhythm
        let slot: Int
        var missingStart: Int?
    }

    private func pulses(_ times: [Int], in bar: Measure, across lines: [Int: [Attack]]? = nil) -> [Int: Pulse] {
        guard options.grid == 0, times.count >= 2 else { return [:] }
        var result = [Int: Pulse]()
        for i in 1..<times.count {
            let before = times[i - 1]
            let at = times[i]
            guard let rhythm = tuplets[at - before] else { continue }
            let step = rhythm.ticks
            let slot = Int((Double(before - bar.start) / step).rounded())
            let phase = slot % rhythm.tuplet
            guard phase + 1 < rhythm.tuplet else { continue }
            let origin = slot - phase
            let start = before - Int((Double(phase) * step).rounded())
            let exact = bar.start + Int((Double(origin) * step).rounded())
            guard abs(Double(start - exact)) <= max(1, step / 10) else { continue }
            if lines != nil && (rhythm.tuplet != 3 || start != exact) { continue }
            // Adjacent evenly spaced attacks on the non-binary grid are evidence.
            // Allow the first member of a triplet to be held by another part.
            let first = i - 1 - phase
            let required = lines != nil || (rhythm.tuplet == 3 && rhythm.denominator <= 4)
                ? rhythm.tuplet : rhythm.tuplet - 1
            var members = [(Int, Pulse)]()
            for offset in 0..<rhythm.tuplet {
                let from = exact + Int((Double(offset) * step).rounded())
                let to = exact + Int((Double(offset + 1) * step).rounded())
                guard to <= bar.end else { continue }
                let pulse = Pulse(start: from, end: to, rhythm: rhythm, slot: offset)
                if let lines {
                    // Each slot may be on a separate line with unrelated notes
                    // between them. Require all three exact attacks and gates.
                    guard lines[from]?.contains(where: { $0.fits(pulse) }) == true else { break }
                    members.append((from, pulse))
                } else {
                    let j = first + offset
                    guard times.indices.contains(j), abs(times[j] - from - (start - exact)) <= 1 else { continue }
                    members.append((times[j], pulse))
                }
            }
            if members.count >= required {
                if rhythm.tuplet == 3, members[0].1.slot == 1 {
                    members[0].1.missingStart = exact
                }
                for (raw, pulse) in members where result[raw]?.rhythm.ticks ?? .infinity > step { result[raw] = pulse }
            }
        }
        return result
    }

    private func start(_ tick: Int, in bar: Measure, pulse: Pulse?) -> Int {
        if tick < bar.start { return bar.start }
        var at = tick
        if options.grid > 0 {
            let step = Double(song.ppq * 4) / Double(options.grid)
            let bin = (Double(at - bar.start) / step).rounded()
            let lastBin = max(0, (Double(bar.end - bar.start) / step).rounded(.up) - 1)
            at = min(bar.end - 1, bar.start + Int((min(lastBin, bin) * step).rounded()))
        } else if let pulse {
            at = pulse.start
        } else {
            let step = Double(song.ppq) / 16
            let aligned = bar.start + Int(((Double(tick - bar.start) / step).rounded() * step).rounded())
            if aligned < bar.end && abs(tick - aligned) <= song.ppq / 240 { at = aligned }
        }
        // Never move a displayed attack across a printed key change.
        if options.useKeySignatures && at != tick {
            let key = song.keys.boundary { $0.tick > tick }
            if key > 0 { at = max(at, song.keys[key - 1].tick) }
            if key < song.keys.count { at = min(at, song.keys[key].tick - 1) }
        }
        return at
    }

    /// Slightly overlapping legato exports often release the preceding chord
    /// a tick after the bar. Keep the sound on its original head in that case.
    private func releaseTail(_ n: Note, across tick: Int) -> Bool {
        n.off > tick && n.off - tick <= song.ppq / 64 && tick - n.tick >= song.ppq / 8
    }

    private struct Attack {
        let note: Note
        var pulse: Pulse?
        var end: Int

        func fits(_ slot: Pulse) -> Bool {
            pulse == nil && note.tick == slot.start && slot.rhythm.fitsTriplet(note.off - note.tick)
        }
    }

    /// A long note on a tuplet grid can belong to an independent voice.
    /// Keep the run together only for a short legato overlap or a rolled
    /// chord whose successive notes release together.
    private func followsPulse(_ n: Note, _ p: Pulse, at i: Int, ticks: [Int], onsets: [Int: [Note]]) -> Bool {
        let gate = Double(n.off - n.tick)
        if gate <= p.rhythm.ticks * 1.32 { return true }
        guard onsets[p.start]?.count == 1, p.slot + 1 < p.rhythm.tuplet,
            i + 1 < ticks.count, ticks[i + 1] == p.end, onsets[p.end]?.count == 1, let next = onsets[p.end]?.first,
            abs(n.pitch - next.pitch) <= 12
        else { return false }
        if gate <= 2 * p.rhythm.ticks { return true }
        let tolerance = max(1, song.ppq / 16)
        if abs(n.off - next.off) <= tolerance { return true }
        guard p.slot > 0, i > 0, let prior = onsets[ticks[i - 1]]?.first,
            abs(Double(p.start - ticks[i - 1]) - p.rhythm.ticks) <= 1
        else { return false }
        return abs(n.off - prior.off) <= tolerance
    }

    /// A line that releases a subdivision early can hand its next attack to
    /// another line on the staff. Require a matching example on the original
    /// line in this bar. Never learn from a barline or an exact shorter value.
    private struct GatePattern: Hashable {
        let line: Int, gate: Int, slot: Int

        init(_ note: Note, slot: Int) {
            line = note.line
            gate = note.off - note.tick
            self.slot = slot
        }
    }

    private func isBinaryDuration(_ length: Int) -> Bool {
        let division = Double(song.ppq) / 16
        return abs(Double(length) - (Double(length) / division).rounded() * division) < 0.51
    }

    private func articulated(_ gate: Int, in slot: Int) -> Bool {
        guard gate < slot, gate * 5 >= slot * 3, !isBinaryDuration(gate) else { return false }
        // Dotted values can be finer than the regular 64th-note grid.
        return !rhythms.contains { $0.dots > 0 && abs($0.ticks - Double(gate)) <= 0.51 }
    }

    /// Temporal context is local to each instrument. A quick ornament in one
    /// part must never shorten an accompanying chord in another.
    private func groups(in bar: Measure, upper: Bool, track: Int?) -> [(tick: Int, attacks: [Attack])] {
        var lines = [Int: [Note]]()
        var otherStaff = [Int: [Int]]()
        song.visit(from: song.map.seconds(bar.start), through: song.map.seconds(bar.end)) { n in
            guard n.tick < bar.end, !releaseTail(n, across: bar.start) else { return }
            let line = n.line
            if let track, n.track != track { return }
            if track != nil || (n.pitch >= options.splitPitch) == upper {
                lines[line, default: []].append(n)
            } else if options.grid == 0, n.tick >= bar.start, otherStaff[line]?.last != n.tick {
                otherStaff[line, default: []].append(n.tick)
            }
        }
        let beat = bar.meter.beat(song.ppq)
        var groups = [Int: [Attack]]()
        var pickups = [Int: Pulse]()
        let acrossLines = options.grid == 0 && lines.count > 1
        var patterns = Set<GatePattern>()
        for line in lines.keys.sorted() {
            if Task.isCancelled { return [] }
            let notes = lines[line]!
            var times = [Int]()
            for n in notes where n.tick >= bar.start && n.tick != times.last { times.append(n.tick) }
            var pattern = pulses(times, in: bar)
            // A run can cross the split pitch. Use its other attacks as evidence
            // without letting the opposite hand set the next chord's duration.
            if let other = otherStaff[line], !times.isEmpty, other != times {
                let opposite = Set(other)
                let combined = pulses(opposite.union(times).sorted(), in: bar)
                for time in times where pattern[time] == nil && !opposite.contains(time) {
                    pattern[time] = combined[time]
                }
            }
            var onsets = [Int: [Note]]()
            for n in notes {
                let at = start(n.tick, in: bar, pulse: pattern[n.tick])
                onsets[at, default: []].append(n)
            }
            let ticks = onsets.keys.sorted()
            for (i, at) in ticks.enumerated() {
                if i.isMultiple(of: 128) && Task.isCancelled { return [] }
                let attacks = onsets[at]!
                let next = i + 1 < ticks.count ? ticks[i + 1] : bar.end
                let gate = (attacks.lazy.map(\.off).max() ?? at) - at
                let gap = next - at
                var groupEnd: Int?
                // Short, articulated runs can fill their subdivisions. A half-beat
                // gate before the next beat or a barline leaves a real rest.
                if gate <= beat, gap <= beat, gap * 2 >= gate, gap <= 2 * gate,
                    gate <= beat / 2 || 4 * gate <= 5 * gap,
                    (gap < beat && next != bar.end) || gap * 3 <= gate * 5
                {
                    groupEnd = next
                } else if gate <= beat / 2 && attacks.count > 1 {
                    groupEnd = at + gate
                }
                // A burst of detached 64ths or shorter on one line needs one
                // stem. Keep each head's sounding gate even for unequal releases.
                let shortChord =
                    track == nil && options.grid == 0 && gate <= song.ppq / 16 && 2 * gate < gap
                    && ((i > 0 && at - ticks[i - 1] <= beat) || (next < bar.end && gap <= beat))
                for n in attacks {
                    var pulse = pattern[n.tick]
                    if let p = pulse, !followsPulse(n, p, at: i, ticks: ticks, onsets: onsets) {
                        pulse = nil
                    }
                    let shared = shortChord || (gate <= 2 * (n.off - n.tick) && gate <= beat)
                    let end = notatedEnd(
                        n, at: at, bar: bar, next: next, groupEnd: shared ? groupEnd : nil, pulse: pulse)
                    if let p = pulse, let start = p.missingStart, p.start == at && p.end == end {
                        pickups[start] = Pulse(start: start, end: at, rhythm: p.rhythm, slot: 0)
                    }
                    if acrossLines, pulse == nil, n.tick == at, next < bar.end, end == next,
                        gap <= beat / 2, (at - bar.start).isMultiple(of: gap),
                        song.ppq.isMultiple(of: gap), (song.ppq / gap).nonzeroBitCount == 1,
                        articulated(n.off - at, in: gap)
                    {
                        patterns.insert(GatePattern(n, slot: gap))
                    }
                    groups[at, default: []].append(Attack(note: n, pulse: pulse, end: end))
                }
            }
        }
        let times = groups.keys.sorted()
        var split = acrossLines ? pulses(times, in: bar, across: groups) : [:]
        // If one line already supplies the offbeats, only look for its pickup.
        for (at, pickup) in pickups where groups[at]?.allSatisfy({ $0.pulse == nil }) == true {
            split[at] = pickup
        }
        var result = [(tick: Int, attacks: [Attack])]()
        for (i, at) in times.enumerated() {
            if i.isMultiple(of: 128) && Task.isCancelled { return [] }
            var attacks = groups[at]!.sorted { $0.note.tick < $1.note.tick }
            let next = i + 1 < times.count ? times[i + 1] : bar.end
            let gap = next - at
            if let slot = split[at] {
                for j in attacks.indices where attacks[j].fits(slot) {
                    attacks[j].pulse = slot
                    attacks[j].end = slot.end
                }
            } else if !patterns.isEmpty, next < bar.end, (at - bar.start).isMultiple(of: gap),
                attacks.allSatisfy({ $0.end < next && $0.pulse == nil })
            {
                for j in attacks.indices {
                    let n = attacks[j].note
                    if n.tick == at && patterns.contains(GatePattern(n, slot: gap)) { attacks[j].end = next }
                }
            }
            alignDoublings(&attacks, at: at, next: next, in: bar)
            result.append((at, attacks))
        }
        return result
    }

    /// Infer release padding independently of the sounding gate. MIDI exports
    /// with 80–95% gate times otherwise become isolated 5:4 values or rest tails.
    private func notatedEnd(_ n: Note, at: Int, bar: Measure, next: Int, groupEnd: Int?, pulse: Pulse?) -> Int {
        if n.off > bar.end { return bar.end }
        if let pulse, pulse.start == at { return pulse.end }
        let beat = bar.meter.beat(song.ppq)
        var end = n.off
        if n.tick >= bar.start, let groupEnd {
            end = groupEnd
        }
        if options.grid > 0 {
            let step = Double(song.ppq * 4) / Double(options.grid)
            end = at + max(1, Int((max(1, (Double(end - at) / step).rounded()) * step).rounded()))
        } else if end < bar.end && end != next {
            let length = end - at
            // Prefer exact written values, including composite durations.
            let binary = isBinaryDuration(length)
            if !binary || length >= beat * 4 / 5 {
                for r in rhythms where r.dots == 0 {
                    let value = Int(r.ticks.rounded())
                    let snapped = at + value
                    guard value > 0, snapped <= bar.end, (at - bar.start) % value == 0,
                        abs(length - value) <= min(beat / 5, value / 5), next <= end || snapped <= next
                    else { continue }
                    end = snapped
                    break
                }
                if end == n.off, !binary, length >= beat / 4 {
                    let unit = max(1, beat / 8)
                    end = at + ((length + unit / 2) / unit) * unit
                }
            }
        }
        return min(bar.end, max(at + 1, end))
    }

    /// A note held into a tuplet can release just before its pitch is struck
    /// again. Give the continuation the same stem as the new attacks in that
    /// slot. The head keeps its real release, including any gap before reattack.
    private func joinTupletTies(_ chords: inout [Chord]) {
        var slots = [Int: Int]()
        for i in chords.indices where chords[i].rhythm.tuplet == 3 {
            slots[chords[i].tick] = i
        }
        guard !slots.isEmpty else { return }
        for i in chords.indices where chords[i].rhythm.tuplet == 0 {
            let chord = chords[i]
            guard let j = slots[chord.tick], let k = slots[chords[j].end],
                chords[j].rhythm.denominator == chords[k].rhythm.denominator
            else { continue }
            for h in chord.heads.indices.reversed() {
                let head = chord.heads[h]
                guard head.incoming, !head.outgoing, chords[j].rhythm.fitsTriplet(head.off - chord.tick),
                    !chords[j].heads.contains(where: { $0.pitch == head.pitch }),
                    chords[k].heads.contains(where: { $0.pitch == head.pitch && !$0.incoming })
                else { continue }
                chords[j].heads.append(chords[i].heads.remove(at: h))
            }
        }
        chords.removeAll(where: \.rest)
    }

    /// Different tracks can double one chord, but use different gate lengths.
    /// Only reconcile adjacent attacks that provide a rhythmic anchor. A long
    /// sustained line or an interleaved tuplet keeps its own written duration.
    private func alignDoublings(_ attacks: inout [Attack], at: Int, next: Int, in bar: Measure) {
        guard options.grid == 0 else { return }
        let beat = bar.meter.beat(song.ppq)
        let gap = next - at
        let onBeat = (at - bar.start).isMultiple(of: beat)
        var hasBeat = false
        var shortest = Int.max
        var longest = 0
        for attack in attacks where attack.pulse == nil && attack.note.tick >= bar.start {
            let gate = attack.note.off - at
            shortest = min(shortest, gate)
            longest = max(longest, gate)
            if attack.end == at + beat && gate * 4 >= beat * 3 { hasBeat = true }
        }
        // An intervening attack can reclaim padding added on another line.
        // Shorten only the source that supplied the padded note or chord.
        var padded = Set<Int>()
        if gap <= beat / 2, beat.isMultiple(of: gap), (beat / gap).nonzeroBitCount == 1,
            shortest <= gap, longest <= 2 * gap, longest <= beat / 2
        {
            for a in attacks where a.pulse == nil && a.note.off <= next && a.end > next {
                padded.insert(a.note.line)
            }
        }
        guard !padded.isEmpty || (onBeat && hasBeat) else { return }
        for i in attacks.indices {
            let attack = attacks[i]
            let n = attack.note
            guard n.tick >= bar.start, attack.pulse == nil else { continue }
            if attack.end > next, padded.contains(n.line) {
                attacks[i].end = next
            } else if onBeat, hasBeat, attack.end < at + beat, (attack.end - at) * 4 >= beat * 3 {
                attacks[i].end = at + beat
            }
        }
    }

    func staff(_ index: Int, upper: Bool, track: Int? = nil, fifths: Int? = nil) -> [Chord] {
        let bar = song.measures[index]
        let groups = groups(in: bar, upper: upper, track: track)
        if groups.isEmpty { return [Chord(tick: bar.start, end: bar.end, rhythm: rhythms[0], wholeRest: true)] }
        var result = [Chord]()
        for (i, group) in groups.enumerated() {
            if i.isMultiple(of: 128) && Task.isCancelled { return [] }
            let (at, attacks) = group
            var buckets = [Int: [Int: Unison]]()
            var tuplets = [Int: Rhythm]()
            for attack in attacks {
                let n = attack.note
                let end = attack.end
                if let p = attack.pulse, p.end == end { tuplets[end] = p.rhythm }
                if buckets[end]?[n.pitch] == nil {
                    buckets[end, default: [:]][n.pitch] = Unison(first: n, end: n.off)
                } else {
                    buckets[end]![n.pitch]!.include(n)
                }
            }
            var chords = [Slice: Chord]()
            for (limit, notes) in buckets {
                let fragments =
                    tuplets[limit].map { [Chord(tick: at, end: limit, rhythm: $0)] }
                    ?? parts(at, limit, measure: bar, rest: false)
                for fragment in fragments {
                    let key = Slice(start: fragment.tick, end: fragment.end)
                    let start = fragment.tick == at ? bar.start : fragment.tick
                    let stop = fragment.end == limit ? bar.end : fragment.end
                    for unison in notes.values {
                        let n = unison.first
                        let fifths = fifths ?? (options.useKeySignatures ? song.key(n.tick) : 0)
                        let pitch = Pitch.spell(n.pitch, key: fifths, upper: upper)
                        let on = max(n.tick, start)
                        let tail = releaseTail(n, across: bar.end) && stop == bar.end
                        let off = max(on, tail ? unison.end : min(unison.end, stop))
                        var head = Head(
                            pitch: pitch, on: on, off: off,
                            incoming: n.tick < bar.start || fragment.tick > at,
                            outgoing: (!tail && (unison.more.last?.upperBound ?? unison.end) > bar.end)
                                || fragment.end < limit)
                        for gate in unison.more where gate.lowerBound < stop && gate.upperBound > start {
                            head.extraGates.append(max(start, gate.lowerBound)..<min(stop, gate.upperBound))
                        }
                        chords[key, default: fragment].heads.append(head)
                        chords[key]!.source = min(chords[key]!.source, n.line)
                    }
                }
            }
            result.append(contentsOf: chords.values)
        }
        result.sort { $0.tick == $1.tick ? $0.end > $1.end : $0.tick < $1.tick }
        joinTupletTies(&result)
        var cursor = bar.start
        let beat = bar.meter.beat(song.ppq)
        var rests = [Chord]()
        var previousOnLine = [Int: Int]()
        var continuations = [Int: Int]()
        for (i, chord) in result.enumerated() {
            let at = chord.tick
            if at - cursor > max(1, song.ppq / 64) {
                rests += parts(cursor, at, measure: bar, rest: true)
                previousOnLine.removeAll(keepingCapacity: true)
            }
            cursor = max(cursor, chord.end)
            // A sustained part can fill the space between staccato attacks.
            // Follow the same MIDI line only as far as the next printed rest.
            if track == nil, let j = previousOnLine.updateValue(i, forKey: chord.source) {
                let prior = result[j]
                guard prior.end < at, at - prior.tick <= beat,
                    prior.rhythm.beams > 0, chord.rhythm.beams > 0,
                    prior.rhythm.tuplet == 0, chord.rhythm.tuplet == 0
                else { continue }
                continuations[j] = i
            }
        }
        assignVoices(&result, upper: upper, continuations: continuations)
        let trailing = bar.end - cursor
        if trailing > max(1, song.ppq / 64), trailing * 8 > bar.end - (groups.last?.tick ?? bar.start) {
            rests += parts(cursor, bar.end, measure: bar, rest: true)
        }
        let keys = fifths.map { [KeyChange(tick: bar.start, fifths: $0)] }
        Self.accidentals(&result, keys: keys ?? (options.useKeySignatures ? song.keys : []))
        return (result + rests).sorted { $0.tick < $1.tick }
    }

    private struct Voice {
        var end = 0
        var tuplet = 0
        var source = -1
        var continuation = -1
        var stepTotal = 0
        var count = 0
    }

    /// Continue a beamed line when another voice finishes on the same tick.
    /// Voice parity also controls stem direction in the engraver.
    private func assignVoices(_ chords: inout [Chord], upper: Bool, continuations: [Int: Int]) {
        var voices = [Voice]()
        for i in chords.indices {
            chords[i].heads.sort { ($0.pitch.step, $0.pitch.alteration) < ($1.pitch.step, $1.pitch.alteration) }
            let chord = chords[i]
            var best = -1
            var chosen = voices.count
            for (j, voice) in voices.enumerated() where voice.end <= chord.tick {
                // Reserve a short run's voice if another part arrives first.
                // An exact rhythmic handoff can still use it.
                if voice.continuation > i && voice.end < chord.tick { continue }
                if voice.continuation == i {
                    chosen = j
                    chords[i].detachedBeam = true
                    break
                }
                // Completing a tuplet takes precedence over a track change.
                let continuesTuplet =
                    voice.end == chord.tick && voice.tuplet != 0 && voice.tuplet == chord.rhythm.tuplet
                let weight =
                    (voice.end == chord.tick ? 2 : 0) + (voice.source == chord.source ? 4 : 0)
                    + (voice.tuplet == chord.rhythm.tuplet ? 1 : 0) + (continuesTuplet ? 8 : 0)
                if weight > best {
                    chosen = j
                    best = weight
                }
            }
            if chosen == voices.count { voices.append(Voice()) }
            chords[i].voice = chosen
            voices[chosen].end = chord.end
            voices[chosen].tuplet = chord.rhythm.tuplet
            voices[chosen].source = chord.source
            voices[chosen].continuation = continuations[i] ?? -1
            voices[chosen].stepTotal += chord.heads.first!.pitch.step + chord.heads.last!.pitch.step
            voices[chosen].count += 1
        }
        guard voices.count > 1 else { return }
        let order = voices.indices.sorted { a, b in
            let d = voices[a].stepTotal * voices[b].count - voices[b].stepTotal * voices[a].count
            return upper ? d > 0 : d < 0
        }
        var rank = Array(repeating: 0, count: voices.count)
        for i in order.indices {
            let j = i.isMultiple(of: 2) ? i / 2 : order.count - 1 - i / 2
            rank[order[j]] = i
        }
        for i in chords.indices { chords[i].voice = rank[chords[i].voice] }
    }

    /// A chromatic stack in the recording repeats the black-key signs
    /// on each continuation. Inserting a natural beside every sharp or
    /// flat here would obscure the two diagonals with overlapping signs.
    private static func fan(_ chord: Chord, key: Int) -> [Int] {
        let heads = chord.heads
        guard heads.count >= 12 else { return [] }
        let signs = heads.indices.filter { j in
            let p = heads[j].pitch
            return p.alteration != Pitch.signature(p.step, key)
        }
        return signs.count >= 6 ? signs : []
    }

    static func accidentals(_ chords: inout [Chord], keys: [KeyChange]) {
        var state = [Int: Int]()
        var keyChange = -1
        var i = 0
        while i < chords.count {
            let time = chords[i].tick
            let change = keys.boundary { $0.tick > time } - 1
            let current = change < 0 ? 0 : keys[change].fifths
            if change != keyChange {
                state.removeAll(keepingCapacity: true)
                keyChange = change
            }
            var end = i
            var changes = [Int: Int]()
            var drawn = Set<Pitch>()
            var columns = [Int]()
            while end < chords.count && chords[end].tick == time {
                for h in chords[end].heads where !h.incoming {
                    let p = h.pitch
                    changes[p.step] = (changes[p.step] ?? p.alteration) == p.alteration ? p.alteration : Int.max
                }
                end += 1
            }
            for k in i..<end {
                let signs = fan(chords[k], key: current)
                if !signs.isEmpty {
                    chords[k].accidentalFan = true
                    for (position, j) in signs.enumerated() {
                        let pitch = chords[k].heads[j].pitch
                        guard drawn.insert(pitch).inserted else { continue }
                        chords[k].heads[j].column = min(position, signs.count - position)
                        chords[k].heads[j].accidental = pitch.alteration
                    }
                    continue
                }
                for j in chords[k].heads.indices.reversed() {
                    let h = chords[k].heads[j]
                    let p = h.pitch
                    guard !h.incoming,
                        (state[p.step] ?? Pitch.signature(p.step, current)) != p.alteration
                            || changes[p.step] == Int.max || h.accidental != nil,
                        drawn.insert(p).inserted
                    else { continue }
                    let column = columns.firstIndex { abs($0 - p.step) >= 6 } ?? columns.count
                    if column == columns.count { columns.append(0) }
                    columns[column] = p.step
                    chords[k].heads[j].column = column
                    chords[k].heads[j].accidental = p.alteration
                }
            }
            state.merge(changes) { _, b in b }
            i = end
        }
    }
}
