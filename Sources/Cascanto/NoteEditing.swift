import Foundation

/// Imported notes use their index in the stable onset order. Insertions have
/// negative IDs, so crossing another attack never changes the note being edited.
struct NoteEdits: Equatable, Codable, Sendable {
    private(set) var changed = [Int: Note]()
    private(set) var removed = Set<Int>()
    var isEmpty: Bool { changed.isEmpty && removed.isEmpty }
    var nextID: Int { min(0, changed.keys.min() ?? 0) - 1 }

    mutating func put(_ note: Note, in song: Song) {
        removed.remove(note.id)
        var value = note
        value.start = 0
        value.end = 0
        if song.sourceNotes.indices.contains(note.id) {
            let original = song.sourceNotes[note.id]
            if original.tick == note.tick, original.off == note.off, original.pitch == note.pitch {
                changed[note.id] = nil
                return
            }
        }
        changed[note.id] = value
    }

    mutating func delete(_ note: Note) {
        changed[note.id] = nil
        if note.id >= 0 { removed.insert(note.id) }
    }

    func applying(to source: [Note], tracks: Int, end: Int?, map: TempoMap) throws -> [Note] {
        guard removed.allSatisfy(source.indices.contains) else { throw CocoaError(.fileReadCorruptFile) }
        var notes = source
        for id in changed.keys.sorted() {
            var note = changed[id]!
            guard id == note.id, id > Int.min + 1, !removed.contains(id),
                note.tick >= 0, note.tick < note.off, note.off <= (end ?? Int.max / 1024),
                (0..<tracks).contains(note.track), (0...127).contains(note.pitch),
                note.channel < 16, (1...127).contains(note.velocity)
            else { throw CocoaError(.fileReadCorruptFile) }
            note.start = map.seconds(note.tick)
            note.end = map.seconds(note.off)
            if id < 0 {
                notes.append(note)
            } else {
                guard source.indices.contains(id), source[id].track == note.track, source[id].channel == note.channel
                else { throw CocoaError(.fileReadCorruptFile) }
                notes[id] = note
            }
        }
        if !removed.isEmpty { notes.removeAll { removed.contains($0.id) } }
        notes.sort { $0.tick < $1.tick }
        return notes
    }
}

extension Note {
    enum Handle { case body, left, right }

    func adjusted(_ handle: Handle, ticks: Int, semitones: Int = 0, end: Int? = nil) -> Note {
        var n = self
        let limit = end ?? Int.max / 1024
        switch handle {
        case .body:
            let delta = min(limit - off, max(-tick, ticks))
            n.tick += delta
            n.off += delta
            n.pitch = min(127, max(0, pitch + semitones))
        case .left:
            n.tick = min(off - 1, max(0, tick + ticks))
        case .right:
            n.off = max(tick + 1, min(limit, off + ticks))
        }
        return n
    }

    func durationLabel(in song: Song) -> String {
        let beats = Double(off - tick) / Double(song.ppq)
        return beats.formatted(.number.precision(.fractionLength(0...5))) + (beats == 1 ? " beat" : " beats")
    }

    func beat(in song: Song) -> Double {
        let measure = song.measures[song.bar(tick)]
        return 1 + Double(tick - measure.start) / Double(measure.meter.beat(song.ppq))
    }

    var pitchName: String {
        ["C", "C♯", "D", "D♯", "E", "F", "F♯", "G", "G♯", "A", "A♯", "B"][pitch % 12] + String(pitch / 12 - 1)
    }
}

extension Song {
    var editEnd: Int? { written?.measures.last?.end }

    /// A written ornament can produce several piano-roll notes. Transcribe
    /// just the affected staff measures, keeping the rest of the score intact.
    func revisedScore(_ original: WrittenScore, edits: NoteEdits) throws -> WrittenScore {
        var score = original
        var touched = [Int: IndexSet]()
        func include(_ note: Note) {
            touched[note.track, default: []].insert(integersIn: bar(note.tick)...bar(note.off - 1))
        }
        for id in edits.removed { include(sourceNotes[id]) }
        for (id, note) in edits.changed {
            if id >= 0 { include(sourceNotes[id]) }
            include(note)
        }
        let notation = Notation(song: self, options: ScoreOptions())
        for (staff, bars) in touched {
            for i in bars {
                try Task.checkCancellation()
                let line = original.lines[i][staff]
                var chords = notation.staff(i, upper: line.clef != .bass, track: staff, fifths: line.fifths)
                for j in chords.indices { chords[j].marks.clef = line.clef(at: chords[j].tick) }
                score.lines[i][staff].chords = chords
            }
        }
        return score
    }
}
