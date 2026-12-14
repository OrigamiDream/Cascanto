import Foundation

enum MuseScore {
    static func decode(_ root: Element, id: UUID, legacyAttacks: Bool = false) throws -> Song {
        guard root.name == "museScore", let score = root["Score"] else { throw ScoreError.invalid }
        let measures = score.all("Staff").map { $0.all("Measure") }
        var staves = [WrittenScore.Staff]()
        var controls = [Change]()
        guard measures.count <= 128 else { throw ScoreError.limit }
        for (part, entry) in score.all("Part").enumerated() {
            let instrument = entry["Instrument"]
            let name = instrument?["longName"]?.text ?? entry["trackName"]?.text ?? ""
            let midi = instrument?["Channel"]
            let raw = midi?["midiChannel"]?.integer ?? -1
            let channel =
                instrument?["useDrumset"]?.integer == 1
                ? 9
                : (0...15).contains(raw) ? UInt8(raw) : ScoreBuilder.channel(part)
            if let program = midi?["program"]?.attributes["value"].flatMap(Int.init), (0...127).contains(program) {
                controls.append(Change(tick: 0, status: 0xc0 | channel, a: UInt8(program), b: 0))
            }
            for (i, staff) in entry.all("Staff").enumerated() {
                guard staves.count < 128 else { throw ScoreError.limit }
                let defaultType = instrument?.all("clef").first { $0.attributes["staff"] == String(i + 1) }
                let type = staff["defaultClef"]?.text ?? defaultType?.text ?? (i == 1 ? "F" : "G")
                let brace = staff.all("bracket").contains {
                    $0.attributes["type"] == "1" && $0.attributes["visible"] != "0"
                }
                staves.append(
                    .init(
                        name: name, part: part, channel: channel, clef: clef(type),
                        abbreviation: instrument?["shortName"]?.text, brace: brace))
            }
        }
        while staves.count < measures.count {
            let i = staves.count
            staves.append(.init(name: "", part: i, channel: ScoreBuilder.channel(i), clef: i == 1 ? .bass : .treble))
        }
        guard staves.count == measures.count else { throw ScoreError.invalid }
        let count = measures.map(\.count).max() ?? 0
        let builder = try ScoreBuilder(staves, measures: count)
        builder.controls = controls
        builder.legacyAttacks = legacyAttacks
        let header = score["Staff"]?["VBox"]?.all("Text") ?? []
        builder.score.subtitle = header.first { $0["style"]?.text.lowercased() == "subtitle" }?["text"]?.text
        builder.score.composer = header.first { $0["style"]?.text.lowercased() == "composer" }?["text"]?.text
        builder.score.title =
            header.first { $0["style"]?.text.lowercased() == "title" }?["text"]?.text
            ?? score.all("metaTag").first { $0.attributes["name"] == "workTitle" }?.text
        var glissandi = Glissandi()
        for i in 0..<count {
            guard measures[0].indices.contains(i) else { throw ScoreError.invalid }
            let length = try measures[0][i].attributes["len"].map(fraction)
            for staff in measures.indices where i < measures[staff].count {
                let measure = measures[staff][i]
                let voices = measure.all("voice")
                for (number, voice) in (voices.isEmpty ? [measure] : voices).enumerated() {
                    try read(voice, staff: staff, number: number, length: length, glissandi: &glissandi, into: builder)
                }
            }
            try builder.finishMeasure(length: length)
        }
        return try builder.song(id)
    }

    private static func clef(_ text: String) -> Clef {
        if text == "G8va" { return .treble8va }
        if text == "G8vb" { return .treble8vb }
        if text == "F8vb" { return .bass8vb }
        if text.hasPrefix("F") { return .bass }
        if text.hasPrefix("C") { return text == "C4" ? .tenor : .alto }
        return text.hasPrefix("PERC") ? .percussion : .treble
    }

    private static func fraction(_ text: String) throws -> Int {
        let parts = text.split(separator: "/")
        guard parts.count == 2, let n = Int(parts[0]), let d = Int(parts[1]), d > 0,
            (-1_000_000...1_000_000).contains(n)
        else { throw ScoreError.invalid }
        let ticks = Int((Double(n * ScoreBuilder.whole) / Double(d)).rounded())
        guard abs(ticks) <= ScoreBuilder.maxBar else { throw ScoreError.limit }
        return ticks
    }

    // Glissandi are attached to individual noteheads. The relative note
    // index is in file order, before chords are sorted for engraving.
    private struct Glissandi {
        struct Location: Hashable {
            let staff: Int, voice: Int, measure: Int, offset: Int, note: Int
        }
        var pending = [Location: (WrittenScore.Glissando.Anchor, Element)]()

        mutating func read(
            _ item: Element, anchor: WrittenScore.Glissando.Anchor, voice: Int, note: Int, into b: ScoreBuilder
        ) throws {
            let bar = b.score.measures.count
            let offset = anchor.tick - b.start
            if let next = item["next"]?["location"], let style = item["Glissando"] {
                let staffDelta = next["staves"]?.integer ?? 0
                let voiceDelta = next["voices"]?.integer ?? 0
                let noteDelta = next["notes"]?.integer ?? 0
                let bars = next["measures"]?.integer ?? 0
                guard (-128...128).contains(staffDelta), (-128...128).contains(voiceDelta),
                    (-128...128).contains(noteDelta), (0...500_000).contains(bars)
                else { return }
                let delta = try next["fractions"].map { try fraction($0.text) } ?? 0
                let key = Location(
                    staff: anchor.staff + staffDelta, voice: voice + voiceDelta, measure: bar + bars,
                    offset: offset + delta, note: note + noteDelta)
                pending[key] = (anchor, style)
            } else if item["prev"] != nil {
                let key = Location(staff: anchor.staff, voice: voice, measure: bar, offset: offset, note: note)
                guard let (start, style) = pending.removeValue(forKey: key), start.tick < anchor.tick else { return }
                b.score.glissandi[start] = .init(
                    end: anchor, whiteKeys: style["glissandoStyle"]?.text == "whitekeys",
                    hidden: style["visible"]?.integer == 0, play: style["play"]?.integer != 0)
            }
        }
    }

    private static func read(
        _ voice: Element, staff: Int, number: Int, length: Int?, glissandi: inout Glissandi, into b: ScoreBuilder
    ) throws {
        var t = b.start
        var ratios = [(normal: Int, actual: Int, label: String?, above: Bool?)]()
        var tupletStart = false
        var lastChord: (staff: Int, index: Int)?
        var beamRun = [(staff: Int, index: Int)]()
        func finishBeam() {
            defer { beamRun.removeAll(keepingCapacity: true) }
            guard let first = beamRun.first, let upper = beamRun.map(\.staff).min(),
                beamRun.contains(where: { $0.staff != upper })
            else { return }
            let chord = b.lines[first.staff].chords[first.index]
            let key = ScoreMarks.CrossBeam(
                staff: staff, voice: number, tick: chord.tick,
                fullTuplet: chord.marks.tupletStart && chord.rhythm.tuplet == beamRun.count)
            for member in beamRun {
                b.lines[member.staff].chords[member.index].marks.crossBeam = key
                b.lines[member.staff].chords[member.index].marks.stemUp = member.staff > upper
            }
        }
        var pendingTremolo: Int?
        var grace = [ScoreMarks.Grace]()
        var beamStart = false
        var rounding = 0.0
        var graceAfter = false
        var fermata: Double?
        var beamDirection: Bool?
        var graceBeams = 1
        for event in voice.children {
            switch event.name {
            case "TimeSig" where event["isCourtesy"]?.integer != 1:
                try b.setMeter(event["sigN"]?.integer, event["sigD"]?.integer)
            case "BarLine":
                if event["subtype"]?.text == "double" { b.lines[staff].doubleBar = true }
            case "KeySig":
                if let key = event["concertKey"]?.integer ?? event["accidental"]?.integer,
                    (-7...7).contains(key)
                {
                    b.lines[staff].fifths = key
                }
            case "Clef":
                if let name = event["concertClefType"]?.text ?? event["subtype"]?.text {
                    b.setClef(clef(name), staff: staff, at: t)
                }
            case "Tempo":
                if let tempo = event["tempo"]?.number {
                    b.tempo(tempo * 60, at: t, visible: event["visible"]?.integer != 0)
                }
                if let label = event["text"] {
                    let words = (label["b"]?.text ?? label.text).prefix { $0.isLetter || $0.isWhitespace || $0 == "." }
                    let phrase = words.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !phrase.isEmpty { b.score.tempoWords[t] = phrase }
                }
            case "Dynamic":
                b.dynamic(
                    event["subtype"]?.text, velocity: event["velocity"]?.integer, staff: staff, at: t,
                    voice: event["voiceAssignment"]?.text == "currentVoiceOnly" ? number : nil,
                    visible: event["visible"]?.integer != 0, play: event["play"]?.integer != 0)
            case "Expression":
                if event["visible"]?.integer != 0, let text = event["text"]?.text, !text.isEmpty {
                    b.lines[staff].expressions.append(Marker(tick: t, name: text))
                }
            case "StaffText", "SystemText", "RehearsalMark":
                if let text = event["text"]?.text { b.markers.append(Marker(tick: t, name: text)) }
            case "Fermata":
                let stretch = event["timeStretch"]?.number ?? 2
                fermata = (1...16).contains(stretch) ? stretch : 2
            case "Beam":
                beamStart = true
                if let direction = event["StemDirection"]?.text { beamDirection = direction == "up" }
            case "location":
                if let amount = event["fractions"]?.text { t += try fraction(amount) }
            case "Spanner": try spanner(event, staff: staff, at: t, into: b)
            case "Tuplet":
                guard let n = event["normalNotes"]?.integer, let a = event["actualNotes"]?.integer,
                    (1...128).contains(n), (1...128).contains(a), ratios.count < 4
                else { throw ScoreError.invalid }
                let direction = event["direction"]?.text
                let label = event["visible"]?.integer == 0 ? "" : event["Number"]?["text"]?.text
                ratios.append((n, a, label, direction == "up" ? true : direction == "down" ? false : nil))
                tupletStart = true
            case "endTuplet":
                if let lastChord { b.lines[lastChord.staff].chords[lastChord.index].marks.tupletEnd = true }
                _ = ratios.popLast()
                if ratios.isEmpty { rounding = 0 }
                tupletStart = false
            case "Chord", "Rest":
                let move = event["staffMove"]?.integer ?? 0
                guard (-128...128).contains(move), b.lines.indices.contains(staff + move) else {
                    throw ScoreError.invalid
                }
                let target = staff + move
                let type = event["durationType"]?.text ?? "quarter"
                let dots = event["dots"]?.integer ?? 0
                guard (0...4).contains(dots) else { throw ScoreError.invalid }
                let tremolo = event["TremoloSingleChord"] ?? event["TremoloTwoChord"] ?? event["Tremolo"]
                let subtype = tremolo?["subtype"]?.text ?? "r32"
                let pair = event["TremoloTwoChord"] != nil || subtype.hasPrefix("c")
                let whole = type == "measure"
                let breve = type == "breve" && !b.legacyAttacks
                let ratio = ratios.reduce(1.0) { $0 * Double($1.normal) / Double($1.actual) }
                var ticks: Int
                if let explicit = event["duration"]?.text {
                    ticks = Int((Double(try fraction(explicit)) * ratio).rounded())
                } else if whole {
                    ticks = length ?? b.nominal
                } else {
                    let den = Rhythm.written(type, dots: dots, tuplet: 0, ticks: ScoreBuilder.ppq).denominator
                    let unit = breve ? Double(ScoreBuilder.whole * 2) : Double(ScoreBuilder.whole) / Double(den)
                    let base = unit * (2 - pow(0.5, Double(dots)))
                    let exact = base * ratio + rounding
                    ticks = Int(exact.rounded())
                    if !ratios.isEmpty && !b.legacyAttacks { rounding = exact - Double(ticks) }
                    if pair || pendingTremolo != nil { ticks /= 2 }
                }
                guard (1...ScoreBuilder.maxBar).contains(ticks) else { throw ScoreError.invalid }
                let rhythm = Rhythm.written(
                    whole ? "whole" : type, dots: dots, tuplet: ratios.last?.actual ?? 0, ticks: ticks)
                var chord = Chord(
                    tick: t, end: t + ticks, rhythm: rhythm, wholeRest: whole,
                    voice: number + (move == 0 ? 0 : 4))
                chord.marks.tupletScale = ratio
                chord.marks.tupletLabel = ratios.last?.label
                chord.marks.tupletAbove = ratios.last?.above
                chord.marks.breve = breve
                chord.marks.sourceStaff = staff
                chord.marks.stemUp = beamDirection
                beamDirection = nil
                for (index, note) in event.all("Note").enumerated() {
                    var h = try head(note, at: t, end: t + ticks, staff: target, builder: b)
                    if event["small"]?.integer == 1 { h.small = true }
                    chord.heads.append(h)
                    for item in note.all("Spanner") where item.attributes["type"] == "Glissando" {
                        try glissandi.read(
                            item, anchor: .init(staff: target, tick: t, pitch: h.pitch), voice: number, note: index,
                            into: b)
                    }
                }
                if event.name == "Chord", chord.rest { throw ScoreError.invalid }
                defer { beamStart = false }
                if let kind = event.children.first(where: {
                    $0.name.hasPrefix("grace") || $0.name == "acciaccatura" || $0.name == "appoggiatura"
                }) {
                    let slur = event.all("Spanner").first { $0.attributes["type"] == "Slur" && $0["next"] != nil }
                    let slash =
                        kind.name == "acciaccatura" || event["Note"]?["Symbol"]?["name"]?.text == "graceNoteSlashStemUp"
                    let groups = b.legacyAttacks ? chord.heads.map { [$0] } : [chord.heads]
                    for heads in groups {
                        grace.append(
                            .init(
                                heads: heads, staff: target, clef: b.lines[target].clef(at: t),
                                beamStart: beamStart || event["BeamMode"]?.text == "begin",
                                slash: slash, slur: slur != nil))
                    }
                    graceBeams = max(1, rhythm.beams)
                    graceAfter = kind.name.hasSuffix("after")
                    continue
                }
                chord.marks.grace = graceAfter ? grace.reversed() : grace
                chord.marks.tupletStart = tupletStart
                tupletStart = false
                chord.marks.graceAfter = graceAfter
                chord.marks.graceBeams = graceBeams
                grace.removeAll()
                graceAfter = false
                if let strokes = pendingTremolo {
                    chord.marks.tremolo = .init(kind: .stop, strokes: strokes)
                    pendingTremolo = nil
                } else if tremolo != nil {
                    let strokes = ["8": 1, "16": 2, "32": 3, "64": 4, "128": 5][String(subtype.dropFirst())] ?? 3
                    chord.marks.tremolo = .init(kind: pair ? .start : .single, strokes: strokes)
                    if pair { pendingTremolo = strokes }
                }
                for item in event.all("Spanner") {
                    try spanner(item, staff: target, at: t, sourceStaff: staff, into: b)
                }
                applyMarks(event, to: &chord.marks)
                if b.startsTrill(staff: target, at: t) { chord.marks.ornament = .trill }
                if let stretch = fermata {
                    chord.marks.articulations.append(.fermata)
                    chord.marks.fermataStretch = stretch
                    fermata = nil
                }
                // Staff moves split a single beamed run over two lines. Keep
                // its source voice and beat together before sorting by staff.
                let beat = b.meter.beat(ScoreBuilder.ppq)
                if let previous = beamRun.last {
                    let prior = b.lines[previous.staff].chords[previous.index]
                    if prior.end != t || (prior.tick - b.start) / beat != (t - b.start) / beat
                        || chord.marks.beam == .begin || chord.marks.beam == .separate
                    {
                        finishBeam()
                    }
                }
                if !chord.rest, rhythm.beams > 0, chord.marks.beam != .separate {
                    beamRun.append((target, b.lines[target].chords.count))
                } else {
                    finishBeam()
                }
                lastChord = (target, b.lines[target].chords.count)
                b.lines[target].chords.append(chord)
                t += ticks
            default: break
            }
            guard t >= b.start, t - b.start <= ScoreBuilder.maxBar else { throw ScoreError.invalid }
            b.furthest = max(b.furthest, t)
        }
        finishBeam()
    }

    private static func head(_ note: Element, at tick: Int, end: Int, staff: Int, builder b: ScoreBuilder) throws
        -> Head
    {
        guard let midi = note["pitch"]?.integer, (0...127).contains(midi) else { throw ScoreError.invalid }
        var pitch = Pitch.spell(midi, key: b.lines[staff].fifths, upper: !b.lines[staff].clef(at: tick).isBass)
        // Tonal pitch classes are arranged in fifths, from F double-flat through B double-sharp.
        if let tpc = note["tpc"]?.integer, (-1...33).contains(tpc) {
            let step = [3, 0, 4, 1, 5, 2, 6][(tpc + 1) % 7]
            let alt = (tpc + 1) / 7 - 2
            let octave = (midi - Pitch.natural[step] - alt) / 12 - 1
            let spelled = Pitch(step: octave * 7 + step, alteration: alt)
            if spelled.midi == midi { pitch = spelled }
        }
        let ties = note.all("Spanner").filter { $0.attributes["type"] == "Tie" }
        let previous = ties.first { $0["prev"] != nil }?["prev"]?["location"]
        let voice = previous?["voices"]?.integer ?? 0
        let move = previous?["staves"]?.integer ?? 0
        guard (-128...128).contains(voice), (-128...128).contains(move) else { throw ScoreError.invalid }
        let sound = midi + b.octave(staff: staff, at: tick) * 12
        guard (0...127).contains(sound) else { throw ScoreError.invalid }
        return Head(
            pitch: pitch, on: tick, off: end,
            incoming: note["endSpanner"] != nil || ties.contains { $0["prev"] != nil },
            outgoing: note["Tie"] != nil || ties.contains { $0["next"] != nil },
            sound: sound, tieVoiceOffset: voice, tieStaffOffset: b.legacyAttacks ? 0 : move,
            small: note["small"]?.integer == 1,
            hidden: note["visible"]?.integer == 0, muted: !b.legacyAttacks && note["play"]?.integer == 0,
            headValue: ["whole": 1, "half": 2, "quarter": 4][note["headType"]?.text ?? ""],
            accidental: note["Accidental"] != nil ? pitch.alteration : nil)
    }

    private static func spanner(
        _ item: Element, staff: Int, at tick: Int, sourceStaff: Int? = nil, into b: ScoreBuilder
    ) throws {
        let begin = item["next"] != nil
        func connect(
            _ kind: WrittenScore.Span.Kind, value: Int = 0, visible: Bool = true, velocityChange: Int = 0,
            play: Bool = true
        ) throws {
            if let location = item["next"]?["location"] {
                let fractions = try location["fractions"].map { try fraction($0.text) } ?? 0
                // MuseScore encodes staff offsets relative to the source voice,
                // even when the starting chord is printed on a different staff.
                let move = location["staves"]?.integer
                guard (-128...128).contains(move ?? 0) else { return }
                let endStaff = move.map { (sourceStaff ?? staff) + $0 } ?? staff
                b.connect(
                    kind, staff: staff, at: tick, value: value, visible: visible,
                    measures: location["measures"]?.integer ?? 0, fractions: fractions,
                    staffMove: endStaff - staff, velocityChange: velocityChange, play: play)
            } else {
                b.span(
                    kind, staff: staff, tick: tick, begin: begin, value: value, visible: visible,
                    velocityChange: velocityChange, play: play)
            }
        }
        switch item.attributes["type"] {
        case "Pedal":
            try connect(.pedal, visible: item["Pedal"]?["visible"]?.integer != 0)
        case "Slur":
            let placement = item["Slur"]?["up"]?.text
            try connect(
                .slur, value: placement == "down" ? -1 : placement == "up" ? 1 : 0,
                visible: item["Slur"]?["visible"]?.integer != 0)
        case "Ottava":
            let type = item["Ottava"]?["subtype"]?.text ?? "8va"
            let octaves = (type.hasPrefix("15") ? 2 : 1) * (type.hasSuffix("b") ? -1 : 1)
            b.span(.octave, staff: staff, tick: tick, begin: begin, value: octaves)
        case "HairPin":
            let hairpin = item["HairPin"]
            let change = hairpin?["veloChange"]?.integer ?? 0
            try connect(
                .hairpin, value: hairpin?["subtype"]?.integer ?? 0, visible: hairpin?["visible"]?.integer != 0,
                velocityChange: min(127, max(-127, change)), play: hairpin?["play"]?.integer != 0)
        case "TextLine": try connect(.textLine, visible: item["TextLine"]?["visible"]?.integer != 0)
        case "Trill": b.span(.trill, staff: staff, tick: tick, begin: begin)
        default: break
        }
    }

    private static func applyMarks(_ event: Element, to marks: inout ScoreMarks) {
        marks.hidden = event["visible"]?.integer == 0
        marks.lyric = event["Lyrics"]?["text"]?.text
        switch event["BeamMode"]?.text.lowercased() {
        case "no": marks.beam = .separate
        case "begin": marks.beam = .begin
        case "mid": marks.beam = .middle
        case "end": marks.beam = .end
        default: break
        }
        if let direction = event["StemDirection"]?.text, direction == "up" || direction == "down" {
            marks.stemUp = direction == "up"
        }
        if let roll = event["Arpeggio"] {
            let type = roll["subtype"]?.text
            marks.roll = type == "2" || type == "down" ? .down : type == "1" || type == "up" ? .up : .plain
            if let stretch = roll["timeStretch"]?.number, (0.05...10).contains(stretch) { marks.rollStretch = stretch }
        }
        for mark in event.all("Ornament") + event.all("Articulation") {
            let type = mark["subtype"]?.text.lowercased() ?? ""
            if type.hasSuffix("below") || type.hasSuffix("above") { marks.below = type.hasSuffix("below") }
            if type.contains("trill") { marks.ornament = type.contains("short") ? .invertedMordent : .trill }
            if type.contains("turn") { marks.ornament = type.contains("inverted") ? .invertedTurn : .turn }
            if type.contains("mordent") {
                marks.ornament = type.contains("shorttrill") || type.contains("inverted") ? .invertedMordent : .mordent
            }
            if type.contains("staccato") { marks.articulations.append(.staccato) }
            if type.contains("staccatissimo") { marks.articulations.append(.staccatissimo) }
            if type.contains("accent") || type.contains("sforzato") {
                marks.articulations.append(.accent)
                marks.playAccent = mark["play"]?.integer != 0
            }
            if type.contains("marcato") { marks.articulations.append(.marcato) }
            if type.contains("tenuto") { marks.articulations.append(.tenuto) }
        }
    }
}
