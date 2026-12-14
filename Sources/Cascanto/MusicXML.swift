import Foundation

enum MusicXML {
    private struct Part {
        let measures: [Element]
        let staves: Range<Int>
        var divisions = 1.0
        var transpose = 0
        var voices = [String: Int]()

        func ticks(_ value: Double) throws -> Int {
            let result = (value / divisions * Double(ScoreBuilder.ppq)).rounded()
            guard abs(result) <= Double(ScoreBuilder.maxBar) else { throw ScoreError.invalid }
            return Int(result)
        }

        func staff(_ number: Int?) throws -> Int {
            let n = number ?? 1
            guard n > 0, n <= staves.count else { throw ScoreError.invalid }
            return staves.lowerBound + n - 1
        }
    }

    static func decode(_ root: Element, id: UUID) throws -> Song {
        let info = root["part-list"]?.all("score-part") ?? []
        let sources: [(id: String?, measures: [Element])]
        let timewise = root.all("measure")
        switch root.name {
        case "score-partwise":
            sources = root.all("part").map { ($0.attributes["id"], $0.all("measure")) }
        case "score-timewise":
            let first = timewise.first?.all("part") ?? []
            guard first.count <= 128, first.count * timewise.count <= 1_000_000 else { throw ScoreError.limit }
            sources = first.map { entry in
                let key = entry.attributes["id"]
                return (
                    key,
                    timewise.map { measure in
                        measure.children.first { $0.name == "part" && $0.attributes["id"] == key } ?? Element("part")
                    }
                )
            }
        default: throw ScoreError.invalid
        }
        var staves = [WrittenScore.Staff]()
        var parts = [Part]()
        var controls = [Change]()
        for (i, source) in sources.enumerated() {
            let description = info.first { $0.attributes["id"] == source.id }
            let name = description?["part-name"]?.text ?? ""
            let midi = description?["midi-instrument"]
            let raw = midi?["midi-channel"]?.integer ?? 0
            let channel = (1...16).contains(raw) ? UInt8(raw - 1) : ScoreBuilder.channel(i)
            if let program = midi?["midi-program"]?.integer, (1...128).contains(program) {
                controls.append(Change(tick: 0, status: 0xc0 | channel, a: UInt8(program - 1), b: 0))
            }
            let count = source.measures.compactMap { $0["attributes"]?["staves"]?.integer }.max() ?? 1
            guard (1...128).contains(count), staves.count + count <= 128 else { throw ScoreError.invalid }
            parts.append(Part(measures: source.measures, staves: staves.count..<(staves.count + count)))
            for j in 0..<count {
                staves.append(
                    .init(
                        name: name, part: i, channel: channel, clef: j == 1 ? .bass : .treble,
                        abbreviation: description?["part-abbreviation"]?.text))
            }
        }
        let count = sources.map { $0.measures.count }.max() ?? 0
        let builder = try ScoreBuilder(staves, measures: count)
        builder.controls = controls
        builder.score.composer =
            root["identification"]?.all("creator").first { $0.attributes["type"] == "composer" }?.text
        builder.score.title = root["work"]?["work-title"]?.text ?? root["movement-title"]?.text
        for i in 0..<count {
            var pickup = timewise.indices.contains(i) && timewise[i].attributes["implicit"] == "yes"
            for p in parts.indices where parts[p].measures.indices.contains(i) {
                let measure = parts[p].measures[i]
                if measure.attributes["implicit"] == "yes" || measure.attributes["number"] == "0" { pickup = true }
                try read(measure, part: &parts[p], into: builder)
            }
            try builder.finishMeasure(pickup: pickup)
        }
        return try builder.song(id)
    }

    private static func attributes(_ element: Element, at tick: Int, part: inout Part, into b: ScoreBuilder) throws {
        if let divisions = element["divisions"] {
            guard let value = divisions.number, value > 0 else { throw ScoreError.invalid }
            part.divisions = value
        }
        if let time = element["time"], let beats = time["beats"]?.text {
            var count = 0
            for value in beats.split(separator: "+") {
                guard let n = Int(value), (1...255).contains(n) else { throw ScoreError.invalid }
                count += n
            }
            try b.setMeter(count, time["beat-type"]?.integer)
        }
        if let transpose = element["transpose"] {
            let chromatic = transpose["chromatic"]?.integer ?? 0
            let octaves = transpose["octave-change"]?.integer ?? 0
            guard (-127...127).contains(chromatic), (-10...10).contains(octaves) else { throw ScoreError.invalid }
            part.transpose = chromatic + octaves * 12
        }
        for key in element.all("key") {
            guard let fifths = key["fifths"]?.integer, (-7...7).contains(fifths) else { continue }
            if let n = key.attributes["number"].flatMap(Int.init) {
                b.lines[try part.staff(n)].fifths = fifths
            } else {
                for staff in part.staves { b.lines[staff].fifths = fifths }
            }
        }
        for clef in element.all("clef") {
            let staff = try part.staff(clef.attributes["number"].flatMap(Int.init))
            let kind: Clef
            switch clef["sign"]?.text {
            case "G":
                let shift = clef["clef-octave-change"]?.integer
                kind = shift == 1 ? .treble8va : shift == -1 ? .treble8vb : .treble
            case "F": kind = .bass
            case "C": kind = clef["line"]?.integer == 4 ? .tenor : .alto
            case "percussion": kind = .percussion
            default: continue
            }
            b.setClef(kind, staff: staff, at: tick)
        }
    }

    private static func velocity(_ value: String?) -> Int? {
        guard let value, let percent = Double(value), (0...1000).contains(percent) else { return nil }
        return min(127, Int((percent * 0.9).rounded()))
    }

    private static func direction(_ event: Element, at tick: Int, staff: Int, into b: ScoreBuilder) {
        let sound = event.name == "sound" ? event : event["sound"]
        let tempo = sound?.attributes["tempo"].flatMap(Double.init)
        if let tempo { b.tempo(tempo, at: tick) }
        var dynamic: String?
        for type in event.all("direction-type").flatMap(\.children) {
            let action = type.attributes["type"]
            switch type.name {
            case "metronome":
                if tempo == nil, let perMinute = type["per-minute"]?.number {
                    let unit = Rhythm.written(type["beat-unit"]?.text, dots: 0, tuplet: 0, ticks: ScoreBuilder.ppq)
                    b.tempo(perMinute * (type["beat-unit-dot"] == nil ? 4 : 6) / Double(unit.denominator), at: tick)
                }
            case "dynamics": dynamic = type.children.first?.name
            case "words", "rehearsal": b.markers.append(Marker(tick: tick, name: type.text))
            case "pedal":
                if action == "stop" || action == "change" { b.span(.pedal, staff: staff, tick: tick, begin: false) }
                if action == "start" || action == "change" { b.span(.pedal, staff: staff, tick: tick, begin: true) }
            case "octave-shift" where action != "continue":
                let octaves = (type.attributes["size"] == "15" ? 2 : 1) * (action == "up" ? -1 : 1)
                b.span(.octave, staff: staff, tick: tick, begin: action != "stop", value: octaves)
            case "wedge" where action != "continue":
                b.span(
                    .hairpin, staff: staff, tick: tick, begin: action != "stop",
                    number: type.attributes["number"].flatMap(Int.init) ?? 1, value: action == "diminuendo" ? 1 : 0)
            default: break
            }
        }
        b.dynamic(dynamic, velocity: velocity(sound?.attributes["dynamics"]), staff: staff, at: tick)
    }

    private static func read(_ measure: Element, part: inout Part, into b: ScoreBuilder) throws {
        var cursor = b.start
        var onset = b.start
        var grace = [ScoreMarks.Grace]()
        var graceBeams = 1
        var previous: (staff: Int, index: Int)?
        func finishVoice() {
            // Trailing grace notes take time from the release of this voice,
            // even when a backup immediately starts the next voice.
            if !grace.isEmpty, let previous {
                b.lines[previous.staff].chords[previous.index].marks.grace = grace
                b.lines[previous.staff].chords[previous.index].marks.graceAfter = true
                b.lines[previous.staff].chords[previous.index].marks.graceBeams = graceBeams
            }
            grace.removeAll()
            previous = nil
        }
        for event in measure.children {
            switch event.name {
            case "attributes": try attributes(event, at: cursor, part: &part, into: b)
            case "direction", "sound":
                let tick = max(b.start, cursor + (try part.ticks(event["offset"]?.number ?? 0)))
                direction(event, at: tick, staff: try part.staff(event["staff"]?.integer), into: b)
            case "backup", "forward":
                guard let duration = event["duration"]?.number, duration > 0 else { throw ScoreError.invalid }
                cursor += try part.ticks(duration) * (event.name == "backup" ? -1 : 1)
                finishVoice()
            case "note":
                let staff = try part.staff(event["staff"]?.integer)
                let voiceName = event["voice"]?.text ?? "1"
                if part.voices[voiceName] == nil {
                    // Numeric voice IDs retain their stem convention even if
                    // voice two happens to be the first one with notes.
                    if let id = Int(voiceName), (1...1024).contains(id) {
                        part.voices[voiceName] = id - 1
                    } else {
                        part.voices[voiceName] = 1024 + part.voices.count
                    }
                }
                let voice = part.voices[voiceName]!
                let joined = event["chord"] != nil
                let isGrace = event["grace"] != nil
                if !joined { onset = cursor }
                let wholeRest = event["rest"]?.attributes["measure"] == "yes"
                let ticks = try part.ticks(event["duration"]?.number ?? 0)
                let duration = wholeRest && ticks == 0 ? b.nominal : ticks
                guard duration > 0 || isGrace else { throw ScoreError.invalid }
                let end = onset + duration
                let head = try head(
                    event, at: onset, end: end, transpose: part.transpose, octave: b.octave(staff: staff, at: onset))
                if isGrace {
                    if let head { grace.append(.init(heads: [head])) }
                    graceBeams = max(
                        1, Rhythm.written(event["type"]?.text, dots: 0, tuplet: 0, ticks: ScoreBuilder.ppq / 2).beams)
                    continue
                }
                if !joined { cursor = end }
                let index: Int
                if joined, let previous, previous.staff == staff {
                    index = previous.index
                } else {
                    let count = event["time-modification"]?["actual-notes"]?.integer ?? 0
                    let normal = event["time-modification"]?["normal-notes"]?.integer ?? 0
                    // The MusicXML time modification for two-note tremolo
                    // includes the halving of the displayed note values.
                    let paired = event["notations"]?["ornaments"]?["tremolo"]?.attributes["type"]
                    let actual = paired == "start" || paired == "stop" ? count / 2 : count
                    let tuplet = (2...128).contains(actual) && normal != 1 ? actual : 0
                    let rhythm = Rhythm.written(
                        wholeRest ? "whole" : event["type"]?.text,
                        dots: min(4, event.all("dot").count), tuplet: tuplet,
                        ticks: duration)
                    var chord = Chord(tick: onset, end: end, rhythm: rhythm, wholeRest: wholeRest, voice: voice)
                    if tuplet > 0 && (1...128).contains(normal) {
                        chord.marks.tupletScale = Double(normal) / Double(tuplet)
                    }
                    chord.marks.grace = grace
                    chord.marks.graceBeams = graceBeams
                    grace.removeAll()
                    chord.marks.hidden = event.attributes["print-object"] == "no"
                    chord.marks.velocity = velocity(event.attributes["dynamics"])
                    index = b.lines[staff].chords.count
                    b.lines[staff].chords.append(chord)
                    previous = (staff, index)
                }
                if let head { b.lines[staff].chords[index].heads.append(head) }
                var marks = b.lines[staff].chords[index].marks
                applyMarks(event, at: onset, staff: staff, into: b, marks: &marks)
                b.lines[staff].chords[index].marks = marks
            default: break
            }
            guard cursor >= b.start, cursor - b.start <= ScoreBuilder.maxBar else { throw ScoreError.invalid }
            b.furthest = max(b.furthest, cursor)
        }
        finishVoice()
    }

    private static func head(_ note: Element, at tick: Int, end: Int, transpose: Int, octave: Int) throws -> Head? {
        if note["rest"] != nil { return nil }
        guard let pitch = note["pitch"] ?? note["unpitched"],
            let step = pitch["step"]?.text ?? pitch["display-step"]?.text,
            let letter = ["C", "D", "E", "F", "G", "A", "B"].firstIndex(of: step),
            let register = pitch["octave"]?.integer ?? pitch["display-octave"]?.integer,
            (-1...10).contains(register)
        else { throw ScoreError.invalid }
        let alt = pitch["alter"]?.number ?? 0
        guard (-2...2).contains(alt) else { throw ScoreError.invalid }
        let written = Pitch(step: (register - octave) * 7 + letter, alteration: Int(alt.rounded()))
        let midi = written.midi + octave * 12 + transpose
        guard (0...127).contains(midi) else { throw ScoreError.invalid }
        let ties = (note.all("tie") + (note["notations"]?.all("tied") ?? [])).compactMap { $0.attributes["type"] }
        return Head(
            pitch: written, on: tick, off: end, incoming: ties.contains("stop") || ties.contains("continue"),
            outgoing: ties.contains("start") || ties.contains("continue"), sound: midi,
            small: note["type"]?.attributes["size"] == "cue" || note["cue"] != nil,
            hidden: note.attributes["print-object"] == "no",
            headValue: note["notehead"]?.attributes["filled"] == "no" ? 2 : nil,
            accidental: note["accidental"] == nil ? nil : written.alteration)
    }

    private static func applyMarks(
        _ note: Element, at tick: Int, staff: Int, into b: ScoreBuilder, marks: inout ScoreMarks
    ) {
        if let stem = note["stem"]?.text, stem == "up" || stem == "down" { marks.stemUp = stem == "up" }
        if let text = note["lyric"]?["text"]?.text { marks.lyric = text }
        switch note["beam"]?.text {
        case "begin": marks.beam = .begin
        case "continue": marks.beam = .middle
        case "end": marks.beam = .end
        default: break
        }
        for entry in note.all("notations").flatMap(\.children) {
            let action = entry.attributes["type"]
            switch entry.name {
            case "tuplet":
                if action == "start" { marks.tupletStart = true }
                if action == "stop" { marks.tupletEnd = true }
            case "slur" where action == "start" || action == "stop":
                b.span(
                    .slur, staff: staff, tick: tick, begin: action == "start",
                    number: entry.attributes["number"].flatMap(Int.init) ?? 1,
                    value: entry.attributes["placement"] == "below" ? -1 : 1)
            case "fermata": marks.articulations.append(.fermata)
            case "arpeggiate":
                switch entry.attributes["direction"] {
                case "down": marks.roll = .down
                case "up": marks.roll = .up
                default: if marks.roll == nil { marks.roll = .plain }
                }
            case "articulations":
                for item in entry.children {
                    if let place = item.attributes["placement"] { marks.below = place == "below" }
                    switch item.name {
                    case "accent": marks.articulations.append(.accent)
                    case "strong-accent": marks.articulations.append(.marcato)
                    case "staccato": marks.articulations.append(.staccato)
                    case "staccatissimo": marks.articulations.append(.staccatissimo)
                    case "tenuto": marks.articulations.append(.tenuto)
                    default: break
                    }
                }
            case "ornaments":
                for item in entry.children {
                    switch item.name {
                    case "trill-mark":
                        marks.ornament = .trill
                        marks.trillFromAbove = item.attributes["start-note"] == "upper"
                        if let beats = item.attributes["beats"].flatMap(Double.init), (2...1024).contains(beats) {
                            marks.trillBeats = Int(beats.rounded())
                        }
                        marks.trillInterval = ["half": 1, "whole": 2][item.attributes["trill-step"] ?? ""]
                    case "wavy-line":
                        let type = item.attributes["type"]
                        if type != "continue" { b.span(.trill, staff: staff, tick: tick, begin: type == "start") }
                    case "turn", "delayed-turn": marks.ornament = .turn
                    case "inverted-turn", "delayed-inverted-turn": marks.ornament = .invertedTurn
                    case "mordent": marks.ornament = .mordent
                    case "inverted-mordent": marks.ornament = .invertedMordent
                    case "tremolo":
                        let kind = item.attributes["type"]
                        let n = item.integer ?? 0
                        marks.tremolo = .init(
                            kind: kind == "start" ? .start : kind == "stop" ? .stop : .single,
                            strokes: (1...8).contains(n) ? n : 3)
                    default: break
                    }
                }
            default: break
            }
        }
    }
}
