import AVFoundation
import Testing
import UniformTypeIdentifiers

@testable import Cascanto

struct MIDIExportTests {
    @Test func importedMIDIKeepsOriginalEventsAndRunningStatus() async throws {
        // SysEx, channel pressure and release velocities aren't part of Song.
        let events: [UInt8] = [
            0, 0xf0, 2, 0x12, 0xf7, 0, 0xd2, 50, 0, 0x92, 60, 80, 10, 64, 90,
            50, 0x82, 60, 45, 10, 64, 35, 0, 0xff, 47, 0,
        ]
        let data = Data(smf([events]))
        let source = SongFile(name: "Original", data: data)
        let song = try SongDecoder().decode(source)
        let url = URL.temporaryDirectory.appending(path: "\(UUID()).mid")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("old".utf8).write(to: url)
        try await MIDIExport(song: song, source: source).write(to: url)
        #expect(try Data(contentsOf: url) == data)
    }

    @Test func musicXMLKeepsTempoChangesPedalsAndTrailingRests() async throws {
        let marker = String(repeating: "練習", count: 25)
        let xml = """
            <score-partwise><part-list><score-part id="A"><part-name>Flute</part-name>
              <midi-instrument><midi-channel>2</midi-channel><midi-program>74</midi-program></midi-instrument>
            </score-part></part-list><part id="A">
              <measure><attributes><divisions>1</divisions><key><fifths>-3</fifths></key>
                <time><beats>3</beats><beat-type>4</beat-type></time></attributes>
                <direction><direction-type><pedal type="start"/></direction-type></direction>
                <note><pitch><step>D</step><octave>4</octave></pitch><duration>1</duration></note>
                <note><rest/><duration>2</duration></note>
                <direction><direction-type><pedal type="stop"/></direction-type></direction>
              </measure>
              <measure><attributes><key><fifths>2</fifths></key>
                <time><beats>6</beats><beat-type>8</beat-type></time></attributes>
                <direction><direction-type><rehearsal>\(marker)</rehearsal></direction-type><sound tempo="75"/></direction>
                <note><pitch><step>C</step><octave>4</octave></pitch><duration>1</duration></note>
                <note><pitch><step>C</step><octave>4</octave></pitch><duration>1</duration></note>
                <note><rest/><duration>1</duration></note>
              </measure>
            </part></score-partwise>
            """
        let source = SongFile(name: "Flute", data: Data(xml.utf8), format: .musicxml)
        let song = try SongDecoder().decode(source)
        let url = URL.temporaryDirectory.appending(path: "\(UUID()).mid")
        defer { try? FileManager.default.removeItem(at: url) }
        try await MIDIExport(song: song, source: source).write(to: url)
        let result = try StandardMIDI().decode(SongFile(url: url))
        let beat = song.ppq
        #expect(result.ppq == beat && result.trackCount == 2)
        #expect(result.map.values.map(\.bpm) == [120, 75])
        #expect(result.map.values.map(\.tick) == [0, 3 * beat])
        #expect(result.keys.map(\.fifths) == [-3, 2])
        #expect(result.measures.map(\.meter) == [Meter(count: 3), Meter(count: 6, unit: 8)])
        #expect(result.markers.first?.tick == 3 * beat && result.markers.first?.name == marker)
        #expect(result.controls.map(\.status) == [0xc1, 0xb1, 0xb1])
        #expect(result.controls.map(\.tick) == [0, 0, 3 * beat])
        #expect(result.controls.map(\.a) == [73, 64, 64])
        #expect(result.controls.map(\.b) == [0, 127, 0])
        #expect(result.notes.map(\.tick) == [0, 3 * beat, 4 * beat])
        #expect(result.notes.map(\.off) == [beat, 4 * beat, 5 * beat])
        #expect(result.notes.allSatisfy { $0.channel == 1 })
        #expect(result.audio.strikes.first?.end == song.map.seconds(3 * beat))

        // Check interoperability and the final rest with an independent MIDI reader.
        let sequencer = AVAudioSequencer()
        try sequencer.load(from: url, options: [])
        let track = try #require(sequencer.tracks.last)
        #expect(track.lengthInBeats == 6)
        #expect(abs(track.lengthInSeconds - song.duration) < 0.001)
    }

    @Test func museScoreKeepsPickupAndRestsLongerThanAMIDIDelta() throws {
        let rests = String(repeating: "<Measure len=\"255/1\"/>", count: 40)
        let xml = """
            <museScore><Score><Staff>
              <Measure len="1/4"/><Measure/>
              \(rests)
              <Measure><voice><Chord><durationType>quarter</durationType>
                <Note><pitch>60</pitch></Note></Chord></voice></Measure>
            </Staff></Score></museScore>
            """
        let source = SongFile(name: "Long rest", data: Data(xml.utf8), format: .mscx)
        let song = try SongDecoder().decode(source)
        let data = try MIDIExport(song: song, source: source).encoded()
        let result = try StandardMIDI().decode(SongFile(name: source.name, data: data))
        let onset = try #require(result.notes.first?.tick)
        #expect(onset > 0x0fff_ffff && onset == song.notes.first?.tick)
        #expect(result.measures.prefix(2).map(\.start) == [0, song.ppq])
    }

    @Test func failureAndCancellationPreserveExistingFile() async throws {
        let xml = "<score-partwise><part><measure><sound tempo=\"1\"/></measure></part></score-partwise>"
        let source = SongFile(name: "Slow", data: Data(xml.utf8), format: .musicxml)
        let export = MIDIExport(song: try SongDecoder().decode(source), source: source)
        let url = URL.temporaryDirectory.appending(path: "\(UUID()).mid")
        defer { try? FileManager.default.removeItem(at: url) }
        let original = Example.daybreak.file
        try original.data.write(to: url)
        await #expect(throws: (any Error).self) { try await export.write(to: url) }
        #expect(try Data(contentsOf: url) == original.data)
        let other = Example.afterglow.file
        let valid = MIDIExport(song: try SongDecoder().decode(other), source: other)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await valid.write(to: url)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try Data(contentsOf: url) == original.data)
    }

    @MainActor @Test func choosingMIDIBypassesVideoValidationWithoutChangingTheProject() throws {
        let player = Player(output: TestOutput())
        let file = Example.daybreak.file
        player.project.files = [file]
        player.song = try SongDecoder().decode(file)
        player.inspector = true
        player.inspectorTab = .score
        var edited = false
        player.changed = { _ in edited = true }
        player.export.resolution = .custom
        player.export.customWidth = "321"
        #expect(player.export.format == .mp4 && !player.export.valid)
        player.showExport(.midi)
        #expect(player.export.isPresented && player.inspector && player.inspectorTab == .score)
        #expect(player.export.format.contentType == .midi && player.export.format.fileExtension == "mid")
        #expect(player.export.valid)
        player.export.isPresented = false
        player.showExport()
        #expect(player.export.isPresented && player.export.format == .midi)
        player.export.isPresented = false
        player.showExport(.mp4)
        #expect(player.export.isPresented)
        #expect(player.export.format.contentType == .mpeg4Movie && !player.export.valid)
        #expect(!edited)
    }
}
