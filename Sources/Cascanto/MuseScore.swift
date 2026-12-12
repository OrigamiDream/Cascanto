import Foundation

enum MuseScore {
    static func decode(_ root: Element, id: UUID) throws -> Song {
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
        let header = score["Staff"]?["VBox"]?.all("Text") ?? []
        builder.score.composer = header.first { $0["style"]?.text.lowercased() == "composer" }?["text"]?.text
        builder.score.title =
            header.first { $0["style"]?.text.lowercased() == "title" }?["text"]?.text
            ?? score.all("metaTag").first { $0.attributes["name"] == "workTitle" }?.text
        for i in 0..<count {
            guard measures[0].indices.contains(i) else { throw ScoreError.invalid }
            let length = try measures[0][i].attributes["len"].map(fraction)
            for staff in measures.indices where i < measures[staff].count {
                let measure = measures[staff][i]
                let voices = measure.all("voice")
                for (number, voice) in (voices.isEmpty ? [measure] : voices).enumerated() {
                    try read(voice, staff: staff, number: number, length: length, into: builder)
                }
            }
            try builder.finishMeasure(length: length)
        }
        return try builder.song(id)
    }

    private static func clef(_ text: String) -> Clef {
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

    private static func read(_ voice: Element, staff: Int, number: Int, length: Int?, into b: ScoreBuilder) throws {
        var t = b.start
        var ratios = [(normal: Int, actual: Int)]()
        var pendingTremolo: Int?
        var grace = [Head]()
        var graceAfter = false
        var fermata = false
        var graceBeams = 1
        for event in voice.children {
            switch event.name {
            case "TimeSig": try b.setMeter(event["sigN"]?.integer, event["sigD"]?.integer)
            case "KeySig":
                if let key = event["concertKey"]?.integer ?? event["accidental"]?.integer,
                    (-7...7).contains(key)
                {
                    b.lines[staff].fifths = key
                }
            case "Clef":
                if let name = event["concertClefType"]?.text ?? event["subtype"]?.text {
                    b.lines[staff].clef = clef(name)
                }
            case "Tempo":
                if let tempo = event["tempo"]?.number { b.tempo(tempo * 60, at: t) }
            case "Dynamic":
                b.dynamic(
                    event["visible"]?.integer == 0 ? nil : event["subtype"]?.text,
                    velocity: event["velocity"]?.integer, staff: staff, at: t)
            case "StaffText", "SystemText", "RehearsalMark":
                if let text = event["text"]?.text { b.markers.append(Marker(tick: t, name: text)) }
            case "Fermata": fermata = true
            case "location":
                if let amount = event["fractions"]?.text { t += try fraction(amount) }
            case "Spanner": spanner(event, staff: staff, at: t, into: b)
            case "Tuplet":
                guard let n = event["normalNotes"]?.integer, let a = event["actualNotes"]?.integer,
                    (1...128).contains(n), (1...128).contains(a), ratios.count < 4
                else { throw ScoreError.invalid }
                ratios.append((n, a))
            case "endTuplet": _ = ratios.popLast()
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
                var ticks: Int
                if let explicit = event["duration"]?.text {
                    ticks = try fraction(explicit)
                } else if whole {
                    ticks = length ?? b.nominal
                } else {
                    let den = Rhythm.written(type, dots: dots, tuplet: 0, ticks: ScoreBuilder.ppq).denominator
                    let base = Double(ScoreBuilder.whole) / Double(den) * (2 - pow(0.5, Double(dots)))
                    ticks = Int(ratios.reduce(base) { $0 * Double($1.normal) / Double($1.actual) }.rounded())
                    if pair || pendingTremolo != nil { ticks /= 2 }
                }
                guard (1...ScoreBuilder.maxBar).contains(ticks) else { throw ScoreError.invalid }
                let rhythm = Rhythm.written(
                    whole ? "whole" : type, dots: dots, tuplet: ratios.last?.actual ?? 0, ticks: ticks)
                var chord = Chord(
                    tick: t, end: t + ticks, rhythm: rhythm, wholeRest: whole,
                    voice: number + (move == 0 ? 0 : 4))
                for note in event.all("Note") {
                    chord.heads.append(try head(note, at: t, end: t + ticks, staff: target, builder: b))
                }
                if event.name == "Chord", chord.rest { throw ScoreError.invalid }
                if let kind = event.children.first(where: {
                    $0.name.hasPrefix("grace") || $0.name == "acciaccatura" || $0.name == "appoggiatura"
                }) {
                    grace += chord.heads
                    graceBeams = max(1, rhythm.beams)
                    graceAfter = kind.name.hasSuffix("after")
                    continue
                }
                chord.marks.grace = graceAfter ? grace.reversed() : grace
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
                for item in event.all("Spanner") { spanner(item, staff: target, at: t, into: b) }
                applyMarks(event, to: &chord.marks)
                if b.startsTrill(staff: target, at: t) { chord.marks.ornament = .trill }
                if fermata {
                    chord.marks.articulations.append(.fermata)
                    fermata = false
                }
                b.lines[target].chords.append(chord)
                t += ticks
            default: break
            }
            guard t >= b.start, t - b.start <= ScoreBuilder.maxBar else { throw ScoreError.invalid }
            b.furthest = max(b.furthest, t)
        }
    }

    private static func head(_ note: Element, at tick: Int, end: Int, staff: Int, builder b: ScoreBuilder) throws
        -> Head
    {
        guard let midi = note["pitch"]?.integer, (0...127).contains(midi) else { throw ScoreError.invalid }
        var pitch = Pitch.spell(midi, key: b.lines[staff].fifths, upper: b.lines[staff].clef != .bass)
        // Tonal pitch classes are arranged in fifths, from F double-flat through B double-sharp.
        if let tpc = note["tpc"]?.integer, (-1...33).contains(tpc) {
            let step = [3, 0, 4, 1, 5, 2, 6][(tpc + 1) % 7]
            let alt = (tpc + 1) / 7 - 2
            let octave = (midi - Pitch.natural[step] - alt) / 12 - 1
            let spelled = Pitch(step: octave * 7 + step, alteration: alt)
            if spelled.midi == midi { pitch = spelled }
        }
        let ties = note.all("Spanner").filter { $0.attributes["type"] == "Tie" }
        let sound = midi + b.octave(staff: staff, at: tick) * 12
        guard (0...127).contains(sound) else { throw ScoreError.invalid }
        return Head(
            pitch: pitch, on: tick, off: end,
            incoming: note["endSpanner"] != nil || ties.contains { $0["prev"] != nil },
            outgoing: note["Tie"] != nil || ties.contains { $0["next"] != nil },
            sound: sound, accidental: note["Accidental"] != nil ? pitch.alteration : nil)
    }

    private static func spanner(_ item: Element, staff: Int, at tick: Int, into b: ScoreBuilder) {
        let begin = item["next"] != nil
        switch item.attributes["type"] {
        case "Pedal":
            b.span(.pedal, staff: staff, tick: tick, begin: begin, visible: item["Pedal"]?["visible"]?.integer != 0)
        case "Slur": b.span(.slur, staff: staff, tick: tick, begin: begin)
        case "Ottava":
            let type = item["Ottava"]?["subtype"]?.text ?? "8va"
            let octaves = (type.hasPrefix("15") ? 2 : 1) * (type.hasSuffix("b") ? -1 : 1)
            b.span(.octave, staff: staff, tick: tick, begin: begin, value: octaves)
        case "HairPin":
            b.span(.hairpin, staff: staff, tick: tick, begin: begin, value: item["HairPin"]?["subtype"]?.integer ?? 0)
        case "Trill": b.span(.trill, staff: staff, tick: tick, begin: begin)
        default: break
        }
    }

    private static func applyMarks(_ event: Element, to marks: inout ScoreMarks) {
        marks.hidden = event["visible"]?.integer == 0
        marks.lyric = event["Lyrics"]?["text"]?.text
        switch event["BeamMode"]?.text.lowercased() {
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
            if type.contains("accent") || type.contains("sforzato") { marks.articulations.append(.accent) }
            if type.contains("marcato") { marks.articulations.append(.marcato) }
            if type.contains("tenuto") { marks.articulations.append(.tenuto) }
        }
    }
}
