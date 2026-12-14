import Foundation

/// Imported notes use their index in the stable onset order. Insertions have
/// negative IDs, so crossing another attack never changes the note being edited.
struct NoteEdits: Equatable, Codable, Sendable {
    // Old score edits address the attack order from before muted notes,
    // extended ties and glissandi were interpreted during import.
    private(set) var scoreVersion: Int? = 2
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
            if original.sameNotation(as: note), original.velocity == note.velocity {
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
        // IDs count down from -1. Append insertions in creation order so a
        // stable sort preserves simultaneous attacks in a pasted passage.
        for id in changed.keys.sorted(by: >) {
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
                // Older project edits had no port field. The source owns the route.
                note.port = source[id].port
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

    func sameNotation(as other: Note) -> Bool {
        tick == other.tick && off == other.off && pitch == other.pitch
    }

    func split(at point: Int, nextID: Int) -> (left: Note, right: Note)? {
        guard tick < point, point < off else { return nil }
        var left = self
        var right = self
        left.off = point
        right.tick = point
        right.id = nextID
        return (left, right)
    }

    func adjusted(_ handle: Handle, ticks: Int, semitones: Int = 0, end: Int? = nil) -> Note {
        [self].adjusted(handle, ticks: ticks, semitones: semitones, end: end)[0]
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

extension Array where Element == Note {
    /// Limit the displacement once for the entire selection so chords keep their
    /// intervals, off-grid attacks keep their spacing, and every gate stays positive.
    func adjusted(_ handle: Note.Handle, ticks: Int, semitones: Int = 0, end: Int? = nil) -> [Note] {
        let limit = end ?? Int.max / 1024
        var delta = ticks
        var transpose = semitones
        for note in self {
            switch handle {
            case .body:
                delta = Swift.min(limit - note.off, Swift.max(-note.tick, delta))
                transpose = Swift.min(127 - note.pitch, Swift.max(-note.pitch, transpose))
            case .left:
                delta = Swift.min(note.off - note.tick - 1, Swift.max(-note.tick, delta))
            case .right:
                delta = Swift.min(limit - note.off, Swift.max(note.tick - note.off + 1, delta))
            }
        }
        return map { note in
            var result = note
            if handle != .right { result.tick += delta }
            if handle != .left { result.off += delta }
            if handle == .body { result.pitch += transpose }
            return result
        }
    }
}

extension Song {
    var editEnd: Int? { written?.measures.last?.end }

    /// Match the local dynamics of surviving imported notes. Each chord has
    /// one vote, regardless of how many keys sound together.
    func nearbyVelocity(at tick: Int, line: Int, excluding id: Int? = nil) -> UInt8? {
        nearbyVelocity(at: tick, line: line, excluding: id, in: notes)
    }

    /// All matches use the same pre-edit performance. Index the originals in
    /// this lane once so a long run of pasted notes never votes for itself.
    func matchingVelocities(for selection: [Note]) -> [Note] {
        guard let first = selection.first else { return [] }
        let candidates = selection.count == 1 ? notes : notes.filter { $0.line == first.line && $0.id >= 0 }
        return selection.map { note in
            var result = note
            result.velocity =
                nearbyVelocity(at: note.tick, line: note.line, excluding: note.id, in: candidates)
                ?? note.velocity
            return result
        }
    }

    private func nearbyVelocity(at tick: Int, line: Int, excluding id: Int?, in notes: [Note]) -> UInt8? {
        var upper = notes.boundary { $0.tick >= tick }
        var lower = upper - 1
        var byTick = [Int: [Int]]()
        var limit = Int.max
        while lower >= 0 || upper < notes.count {
            let before = lower >= 0 ? tick - notes[lower].tick : Int.max
            let after = upper < notes.count ? notes[upper].tick - tick : Int.max
            let distance = min(before, after)
            if distance > limit { break }
            let note = before < after ? notes[lower] : notes[upper]
            if before < after { lower -= 1 } else { upper += 1 }
            guard note.id >= 0, note.id != id, note.line == line else { continue }
            // Search four quarter notes in either direction. Across a longer
            // rest keep just the nearest attack. Finish any ties at the cutoff.
            if byTick.isEmpty { limit = max(ppq * 4, distance) }
            byTick[note.tick, default: []].append(Int(note.velocity))
            if byTick.count == 5 { limit = distance }
        }
        guard !byTick.isEmpty else { return nil }
        func median(_ values: [Int]) -> Int {
            let sorted = values.sorted()
            return (sorted[(sorted.count - 1) / 2] + sorted[sorted.count / 2] + 1) / 2
        }
        return UInt8(median(byTick.values.map(median)))
    }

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
            if id >= 0 {
                if sourceNotes[id].sameNotation(as: note) { continue }
                include(sourceNotes[id])
            }
            include(note)
        }
        guard !touched.isEmpty else { return original }
        let notation = Notation(song: self, options: ScoreOptions())
        for (staff, bars) in touched {
            for i in bars {
                try Task.checkCancellation()
                let line = original.lines[i][staff]
                var chords = notation.staff(i, upper: !line.clef.isBass, track: staff, fifths: line.fifths)
                for j in chords.indices { chords[j].marks.clef = line.clef(at: chords[j].tick) }
                score.lines[i][staff].chords = chords
            }
        }
        return score
    }
}
