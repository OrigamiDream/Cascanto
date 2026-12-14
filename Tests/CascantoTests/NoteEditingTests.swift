import AppKit
import Testing

@testable import Cascanto

struct NoteEditingTests {
    @Test func nearbyVelocityCountsChordsOnceAndStaysOnTheSameTrackAndChannel() throws {
        let events: [UInt8] = [
            1, 0x90, 50, 115, 3, 0x80, 50, 0,
            5, 0x91, 60, 25, 1, 0x81, 60, 0,
            1, 0x90, 60, 94, 0, 0x90, 64, 1, 0, 0x90, 68, 102,
            1, 0x80, 60, 0, 0, 0x80, 64, 0, 0, 0x80, 68, 0,
            0, 255, 47, 0,
        ]
        let other: [UInt8] = [6, 0x90, 40, 12, 2, 0x80, 40, 0, 0, 255, 47, 0]
        let song = try SongDecoder().decode(SongFile(name: "Chords", data: Data(smf([events, other]))))
        // The single note at 115 and the chord with median 94 have equal weight.
        for tick in [0, 6, 9, 11, 12] {
            #expect(song.nearbyVelocity(at: tick, line: 0) == 105)
        }
        #expect(song.nearbyVelocity(at: 11, line: 1) == 25)
        #expect(song.nearbyVelocity(at: 1, line: 16) == 12)
        #expect(song.nearbyVelocity(at: 1, line: 2) == nil)
        #expect(song.nearbyVelocity(at: 1, line: 0, excluding: 0) == 94)
        #expect(song.nearbyVelocity(at: 6, line: 16, excluding: 1) == nil)
    }

    @Test func nearbyVelocityIgnoresInsertedAndDeletedNotesAfterReopening() throws {
        var events = [UInt8]()
        for velocity: UInt8 in [111, 117, 112, 1, 119, 119, 80] {
            events += [90, 0x90, 60, velocity, 10, 0x80, 60, 0]
        }
        events += [0, 255, 47, 0]
        var file = SongFile(name: "Melody", data: Data(smf([events])))
        let original = try SongDecoder().decode(file)
        var edits = NoteEdits()
        edits.delete(original.notes[3])
        for tick in 380...400 {
            let note = Note(tick: tick, off: tick + 1, pitch: 62, track: 0, channel: 0, velocity: 80, id: edits.nextID)
            edits.put(note, in: original)
        }
        file.edits = edits
        let saved = try Project.read(Project(files: [file]).encoded())
        let song = try SongDecoder().decode(saved.files[0])
        // The closest five original starts have velocities 111, 117, 112, 119, 119.
        #expect(song.nearbyVelocity(at: 380, line: 0) == 117)
        #expect(song.nearbyVelocity(at: 380, line: 0, excluding: -1) == 117)
        let added = song.notes.filter { $0.id < 0 }
        let matched = song.matchingVelocities(for: added)
        #expect(matched.first?.velocity == 117)
        #expect(zip(matched, added).allSatisfy { $0.sameNotation(as: $1) && $0.id == $1.id })
        #expect(matched == song.matchingVelocities(for: added.reversed()).reversed())
        for note in original.notes { edits.delete(note) }
        let onlyInsertions = try original.applying(edits)
        #expect(onlyInsertions.nearbyVelocity(at: 380, line: 0) == nil)
    }

    @Test func nearbyVelocityIncludesTiesAndKeepsDistantPhrasesSeparate() throws {
        let attacks: [(Int, UInt8)] = [(70, 10), (80, 20), (90, 30), (110, 90), (120, 100), (130, 110), (600, 55)]
        let notes = attacks.map { tick, velocity in
            Note(tick: tick, off: tick + 1, pitch: 60, track: 0, channel: 0, velocity: velocity)
        }
        let song = try Song(
            id: UUID(), ppq: 96, tracks: 1, notes: notes, tempos: [0: 500000],
            meters: [0: Meter()], keys: [0: 0], markers: [], controls: [])
        #expect(song.nearbyVelocity(at: 100, line: 0) == 60)
        #expect(song.nearbyVelocity(at: 101, line: 0) == 90)
        #expect(song.nearbyVelocity(at: 600, line: 0) == 55)
        #expect(song.nearbyVelocity(at: 1200, line: 0) == 55)
    }

    @MainActor @Test func velocityOnlyEditsSurvivePlaybackSaveAndExportWithoutChangingReleases() throws {
        let events: [UInt8] = [
            7, 0x90, 62, 110, 0, 0x80, 62, 49, 0, 0x90, 64, 112, 29, 0xb0, 123, 0, 0, 255, 47, 0,
        ]
        let file = SongFile(name: "Releases", data: Data(smf([events])))
        let player = Player()
        player.project = Project(files: [file])
        let original = try SongDecoder().decode(file)
        player.song = original
        var edits = original.notes
        edits[0].velocity = 127
        edits[1].velocity = 1
        player.editNotes(edits)
        #expect(player.song?.notes == edits)
        #expect(player.song?.audio.strikes.map(\.velocity) == [127, 1])
        let saved = try Project.read(player.project.encoded()).files[0]
        let song = try SongDecoder().decode(saved)
        #expect(song.notes == edits && saved.data == file.data)
        var expected = events
        expected[3] = 127
        expected[11] = 1
        #expect(try MIDIExport(song: song, source: saved).encoded() == Data(smf([expected])))
        player.editNotes(original.notes)
        #expect(player.current?.edits == nil && player.song?.notes == original.notes)
    }

    @Test func clipboardScalesRelativeTicksAcrossProjectsAndRejectsInvalidData() throws {
        let song = try SongDecoder().decode(Example.daybreak.file)
        let lane = EditorTrack.lanes(song)[1]
        let clip = NoteClip(
            [
                Note(tick: 13, off: 28, pitch: 64, track: 0, channel: 0, velocity: 117),
                Note(tick: 28, off: 29, pitch: 66, track: 0, channel: 0, velocity: 34),
            ], ppq: 480)
        let pasted = try clip.notes(at: 17, in: song, lane: lane, firstID: -7)
        #expect(pasted.map(\.tick) == [17, 20] && pasted.map(\.off) == [20, 21])
        #expect(pasted.map(\.velocity) == [117, 34] && pasted.map(\.id) == [-7, -8])
        #expect(pasted.allSatisfy { $0.track == 1 && $0.channel == 1 })
        let invalid = NoteClip([Note(tick: 0, off: 1, pitch: 128, track: 0, channel: 0, velocity: 0)], ppq: 480)
        #expect(throws: NoteClip.PasteError.self) {
            try invalid.notes(at: 0, in: song, lane: lane, firstID: -1)
        }
        #expect(pasted[1].split(at: 20, nextID: -9) == nil)
    }

    @MainActor @Test func denseOffGridTimingSurvivesEditingSavingAndMIDIExport() throws {
        _ = NSApplication.shared
        // 512 staggered attacks in a single 4/4 bar, with gates of one to five ticks.
        var events = [UInt8]()
        var gap: UInt8 = 1
        for i in 0..<512 {
            let pitch = UInt8(48 + i % 24)
            let duration = UInt8(1 + i % 5)
            events += [gap, 0x90, pitch, UInt8(60 + i % 50), duration, 0x80, pitch, 0]
            gap = 7 - duration
        }
        events += [0, 0xff, 47, 0]
        let file = SongFile(name: "Dense", data: Data(smf([events], ppq: 960)))
        let original = try SongDecoder().decode(file)
        #expect(original.measures.count == 1 && original.notes.count == 512)
        let player = Player()
        player.project = Project(files: [file])
        player.song = original
        player.editing = true
        let tools = EditorTools()
        #expect(tools.grid == 0)
        let canvas = NoteCanvas(player: player, song: original, tools: tools)
        tools.expanded = 0
        let i = 253
        let target = original.notes[i]
        tools.select([target.id])
        for grid in [16, 256, 0] {
            canvas.update(song: original, position: 0, zoom: 4096, grid: grid)
        }
        #expect(player.current?.edits == nil && player.song?.notes == original.notes)
        #expect(try MIDIExport(song: original, source: file).encoded() == file.data)
        canvas.adjustSelection(steps: 1)
        var moved = try #require(player.song?.notes[i])
        #expect(moved.tick == target.tick + 1 && moved.off == target.off + 1)
        canvas.adjustSelection(.right, steps: 1)
        moved = try #require(player.song?.notes[i])
        #expect(moved.tick == target.tick + 1 && moved.off == target.off + 2)
        let saved = try Project.read(player.project.encoded())
        #expect(saved.files[0].data == file.data && saved.files[0].edits?.changed.count == 1)
        let loaded = try SongDecoder().decode(saved.files[0])
        let bytes = try MIDIExport(song: loaded, source: saved.files[0]).encoded()
        let exported = try StandardMIDI().decode(SongFile(name: "Exported", data: bytes))
        var expected = original.notes
        expected[i] = moved
        #expect(loaded.notes == expected)
        #expect(exported.notes == expected)

        // Opting into a grid must not round the existing, off-grid attack.
        canvas.update(song: loaded, position: 0, zoom: 100, grid: 16)
        canvas.adjustSelection(semitones: 1)
        let transposed = try #require(player.song?.notes[i])
        #expect(transposed.tick == moved.tick && transposed.off == moved.off)
        canvas.adjustSelection(steps: 1)
        let stepped = try #require(player.song?.notes.first { $0.id == target.id })
        #expect(stepped.tick == moved.tick + 240 && stepped.off == moved.off + 240)
    }

    @Test func groupEditsRespectTheMostRestrictiveNoteWithoutDistortingIntervals() {
        let notes = [
            Note(tick: 3, off: 7, pitch: 1, track: 1, channel: 1, velocity: 90),
            Note(tick: 17, off: 49, pitch: 125, track: 1, channel: 1, velocity: 111, id: -1),
        ]
        let earlier = notes.adjusted(.body, ticks: -10, semitones: -12)
        #expect(earlier.map(\.tick) == [0, 14] && earlier.map(\.pitch) == [0, 124])
        let later = notes.adjusted(.body, ticks: 10, semitones: 12, end: 50)
        #expect(later.map(\.off) == [8, 50] && later.map(\.pitch) == [3, 127])
        #expect(notes.adjusted(.left, ticks: 100).map(\.tick) == [6, 20])
        #expect(notes.adjusted(.right, ticks: -100).map(\.off) == [4, 46])
        #expect(notes.adjusted(.right, ticks: 100, end: 51).map(\.off) == [9, 51])
        #expect(later.map(\.velocity) == [90, 111] && later.map(\.id) == [0, -1])
    }

    @Test func movingAndResizingRespectBoundariesAndKeepPerformanceData() {
        let n = Note(tick: 20, off: 80, pitch: 123, track: 2, channel: 3, velocity: 100)
        let moved = n.adjusted(.body, ticks: -40, semitones: 12)
        #expect(moved.tick == 0 && moved.off == 60 && moved.pitch == 127)
        #expect(moved.channel == 3 && moved.track == 2 && moved.velocity == 100)
        let last = n.adjusted(.body, ticks: 200, semitones: -140, end: 100)
        #expect(last.tick == 40 && last.off == 100 && last.pitch == 0)
        #expect(n.adjusted(.left, ticks: 90).tick == 79)
        #expect(n.adjusted(.left, ticks: -90).tick == 0)
        #expect(n.adjusted(.right, ticks: -90).off == 21)
        #expect(n.adjusted(.right, ticks: 90, end: 110).off == 110)
    }

    @MainActor @Test func saveReloadUndoAndExportKeepNoteIdentityAcrossReordering() throws {
        let player = Player()
        let file = Example.daybreak.file
        player.project = Project(files: [file, Example.afterglow.file])
        let original = try SongDecoder().decode(file)
        player.song = original
        let first = try #require(original.notes.first)
        let second = try #require(original.notes.first { $0.tick > 0 })
        player.seek(2.0)
        let before = player.project
        player.editNote(first.adjusted(.body, ticks: 100, semitones: 1))
        let moved = try #require(player.song?.notes.first { $0.id == first.id })
        player.editNote(moved.adjusted(.right, ticks: 150))
        player.editNote(second, deleting: true)
        let new = Note(tick: 3100, off: 3600, pitch: 30, track: 1, channel: 1, velocity: 87, id: -1)
        player.editNote(new)
        let after = player.project
        let song = try #require(player.song)
        #expect(song.notes.count == original.notes.count)
        #expect(song.notes.last?.id == -1)
        #expect(song.extent.lowerBound == 30 && song.lastNoteEnd == song.map.seconds(3600))
        #expect(song.duration == song.map.seconds(3840))
        #expect(song.measures.count == 10 && song.audio.strikes.last?.pitch == 30)
        #expect(song.revision != original.revision && song.id == file.id)
        #expect(player.position == 2 && player.project.files[1].edits == nil)
        let saved = try Project.read(after.encoded())
        #expect(saved.files[0].data == file.data)
        let reopened = try SongDecoder().decode(saved.files[0])
        #expect(song.notes == reopened.notes)
        let changed = try #require(reopened.notes.first { $0.id == first.id })
        #expect(changed.tick == 100 && changed.off == first.off + 250 && changed.pitch == first.pitch + 1)
        #expect(!reopened.notes.contains { $0.id == second.id })
        let data = try MIDIExport(song: reopened, source: saved.files[0]).encoded()
        let exported = try SongDecoder().decode(SongFile(name: file.name, data: data))
        #expect(exported.notes.count == song.notes.count && exported.trackCount == 2)
        #expect(exported.notes.contains { $0.tick == 100 && $0.off == changed.off && $0.pitch == changed.pitch })
        #expect(exported.notes.last?.pitch == 30 && exported.notes.last?.channel == 1)
        player.restore(before)
        #expect(player.song?.notes == original.notes && player.song?.revision == original.id)
        #expect(player.position == 2 && player.current?.edits == nil)
        player.restore(after)
        #expect(player.song?.notes == song.notes && player.position == 2)
    }

    @Test func editingOneAttackPreservesOtherReleasesAndSameTickEventOrder() throws {
        // Overlapping unisons, a zero-length attack, and a note ended by CC123.
        let events: [UInt8] = [
            0, 0x90, 60, 80, 0, 0x90, 60, 85, 1, 0x90, 64, 90, 0, 0x80, 64, 35,
            2, 0x80, 60, 48, 0, 0xb0, 64, 127, 2, 0x90, 60, 0,
            1, 0x90, 69, 72, 7, 0xb0, 123, 0, 0, 0xff, 47, 0,
        ]
        var file = SongFile(name: "Unisons", data: Data(smf([events])))
        let song = try SongDecoder().decode(file)
        let attack = try #require(song.notes.first { $0.velocity == 80 })
        var edits = NoteEdits()
        edits.put(attack.adjusted(.body, ticks: 0, semitones: 1), in: song)
        file.edits = edits
        let revised = try SongDecoder().decode(file)
        let bytes = try MIDIExport(song: revised, source: file).encoded()
        var expected = events
        expected[2] = 61
        expected[18] = 61
        #expect(bytes == Data(smf([expected])))
    }

    @Test func channelLanesAndNonNoteEventsSurviveMIDIEditing() throws {
        let events: [UInt8] = [
            0, 255, 3, 4, 76, 101, 97, 100, 0, 0xc2, 40, 0, 0xf0, 2, 0x12, 0xf7,
            0, 0x92, 60, 70, 0, 0x99, 38, 80, 10, 0xd2, 50,
            10, 0x89, 38, 0, 20, 0x82, 60, 0, 0, 255, 47, 0,
        ]
        var file = SongFile(name: "Ensemble", data: Data(smf([events])))
        let original = try SongDecoder().decode(file)
        let lanes = EditorTrack.lanes(original)
        #expect(lanes.map(\.channel) == [2, 9])
        #expect(lanes.map(\.name) == ["Lead", "Lead"])
        #expect(lanes.map(\.instrument) == ["Violin", "Drums"])
        var edits = NoteEdits()
        for n in original.notes { edits.delete(n) }
        file.edits = edits
        let song = try SongDecoder().decode(file)
        #expect(EditorTrack.lanes(song).count == 2 && song.notes.isEmpty)
        let output = try MIDIExport(song: song, source: file).encoded()
        #expect(output.range(of: Data([0xf0, 2, 0x12, 0xf7])) != nil)
        #expect(output.range(of: Data([0xd2, 50])) != nil)
        let exported = try StandardMIDI().decode(SongFile(name: "Edited", data: output))
        #expect(exported.trackNames[0] == "Lead" && exported.notes.isEmpty)
        #expect(exported.controls.first?.a == 40)
    }

    @Test func editedWrittenMeasureKeepsOtherStavesAndMeasures() throws {
        let xml = """
            <score-partwise><part-list><score-part id="P"><part-name>Piano</part-name></score-part></part-list>
            <part id="P"><measure><attributes><divisions>1</divisions><staves>2</staves></attributes>
              <note><pitch><step>C</step><octave>4</octave></pitch><duration>1</duration><staff>1</staff></note>
              <note><pitch><step>E</step><octave>3</octave></pitch><duration>1</duration><staff>2</staff>
              <notations><articulations><accent/></articulations></notations></note>
            </measure><measure><note><pitch><step>F</step><octave>4</octave></pitch><duration>1</duration>
              <lyric><text>song</text></lyric></note></measure></part></score-partwise>
            """
        var file = SongFile(name: "Duet", data: Data(xml.utf8), format: .musicxml)
        let source = try SongDecoder().decode(file)
        var edits = NoteEdits()
        let first = try #require(source.notes.first)
        var softer = try #require(source.notes.first { $0.track == 1 })
        softer.velocity = 32
        edits.put(softer, in: source)
        let quieter = try source.applying(edits)
        #expect(quieter.written?.lines[0][1].chords.first?.marks.articulations.contains(.accent) == true)
        let clip = NoteClip([first], ppq: source.ppq)
        #expect(throws: NoteClip.PasteError.self) {
            try clip.notes(at: source.editEnd! - 1, in: source, lane: EditorTrack.lanes(source)[0], firstID: -1)
        }
        edits.put(first.adjusted(.body, ticks: source.ppq, semitones: -2), in: source)
        file.edits = edits
        let song = try SongDecoder().decode(file)
        let score = try #require(song.written)
        let changed = try #require(score.lines[0][0].chords.first { !$0.rest })
        #expect(changed.heads.first?.pitch.midi == 58 && changed.tick == source.ppq)
        #expect(score.lines[0][1].chords.first?.marks.articulations.contains(.accent) == true)
        #expect(score.lines[1][0].chords.first?.marks.lyric == "song")
        #expect(song.duration == source.duration)
        let page = try #require(
            Stage(width: 1600, height: 900, divider: 1).key(song: song, tick: 0, options: ScoreOptions()))
        let rendered = try Engraver().render(song: song, key: page)
        #expect(!rendered.heads.isEmpty)
    }
}
