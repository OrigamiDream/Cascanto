import Foundation
import Testing

@testable import Cascanto

func smf(_ tracks: [[UInt8]], ppq: Int = 480) -> [UInt8] {
    func bytes(_ value: Int, _ count: Int) -> [UInt8] {
        (0..<count).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }
    }
    var data: [UInt8] = Array("MThd".utf8) + [0, 0, 0, 6, 0, tracks.count == 1 ? 0 : 1]
    data += bytes(tracks.count, 2) + bytes(ppq, 2)
    for track in tracks {
        data += Array("MTrk".utf8) + bytes(track.count, 4) + track
    }
    return data
}

private func decodeSMF(_ data: [UInt8]) throws -> Song {
    let url = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mid")
    try Data(data).write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    return try StandardMIDI().decode(SongFile(url: url))
}

struct MIDITests {
    @Test func portChangesKeepOverlappingKeysAndPedalsIndependent() throws {
        let track: [UInt8] = [
            0, 0xc0, 73, 0, 0xff, 0x21, 1, 2,  // initial setup before the first port tag
            0, 0xb0, 64, 127, 0, 0x90, 60, 91,
            20, 0xff, 0x21, 1, 0, 0, 0xc0, 48, 0, 0x90, 60, 81,
            30, 0xb0, 123, 0,  // release only port zero
            10, 0xff, 0x21, 1, 2, 0, 0x80, 60, 0,
            20, 0xff, 0x21, 1, 0, 0, 0x90, 60, 75, 10, 0x80, 60, 0,
            20, 0xff, 0x21, 1, 2, 0, 0xb0, 64, 0, 0, 0xff, 0x2f, 0,
        ]
        let song = try decodeSMF(smf([track]))
        #expect(song.midiChannels == [0, 32])
        #expect(song.notes.map(\.port) == [2, 0, 0])
        #expect(song.notes.map(\.off) == [60, 50, 90])
        #expect(song.controls.filter { $0.status == 0xc0 }.map(\.route) == [32, 0])
        #expect(song.audio.strikes.map(\.route) == [32, 0, 0])
        #expect(song.audio.strikes.map(\.end) == [110, 50, 90].map(song.map.seconds))
        #expect(song.duration == song.map.seconds(1920))
    }

    @Test func editedNotesKeepTheirPortsAcrossProjectAndMIDIExport() throws {
        let track: [UInt8] = [
            0, 0xff, 0x21, 1, 2, 0, 0xc0, 73, 0, 0x90, 60, 91,
            10, 0xff, 0x21, 1, 0, 0, 0xc0, 48, 0, 0x90, 60, 81,
            10, 0x80, 60, 0, 10, 0xff, 0x21, 1, 2, 0, 0x80, 60, 0, 0, 0xff, 0x2f, 0,
        ]
        var file = SongFile(name: "Ports", data: Data(smf([track])))
        let song = try StandardMIDI().decode(file)
        #expect(song.notes.map(\.off) == [30, 20])
        let lanes = EditorTrack.lanes(song)
        #expect(lanes.map(\.instrument) == ["Strings 1", "Flute"])
        let flute = try #require(lanes.first { $0.port == 2 })
        var edits = NoteEdits()
        edits.put(song.notes[0].adjusted(.body, ticks: 12, semitones: 2), in: song)
        let clip = NoteClip([song.notes[1]], ppq: song.ppq)
        edits.put(try clip.notes(at: 14, in: song, lane: flute, firstID: -1)[0], in: song)
        file.edits = edits
        let saved = try Project.read(Project(files: [file]).encoded()).files[0]
        let edited = try StandardMIDI().decode(saved)
        let data = try MIDIExport(song: edited, source: saved).encoded()
        let again = try decodeSMF(Array(data))
        #expect(again.notes.map(\.route) == [0, 32, 32])
        #expect(again.notes.map(\.pitch) == [60, 62, 60])
        #expect(again.notes.map(\.off) == [20, 42, 24])
    }

    @Test func breathFallbackAndOverridesAreScopedToEachPort() throws {
        let track: [UInt8] = [
            0, 0xb9, 2, 70, 0, 0x99, 38, 90, 30, 0x89, 38, 0, 0, 0xff, 0x2f, 0,
        ]
        let other: [UInt8] = [0, 0xff, 0x21, 1, 3, 0, 0xb9, 11, 103] + track
        let file = SongFile(name: "Ports", data: Data(smf([other, track])))
        let song = try StandardMIDI().decode(file)
        #expect(song.midiChannels == [9, 57])
        #expect(song.controls.map(\.a) == [11, 2, 2])
        #expect(song.playbackControls.filter { $0.a == 11 }.map(\.b) == [103, 70])
        #expect(try MIDIExport(song: song, source: file).encoded() == file.data)
        var project = Project(files: [file])
        project.settings.soundFont = PianoBank.system.url
        project.settings.channelPrograms[9] = .standard(channel: 9)
        project.settings.channelPrograms[57] = .standard(channel: 57, program: 48)
        let read = try Project.read(project.encoded())
        #expect(read.settings.channelPrograms[57]?.percussion == true)
        #expect(read.settings.channelPrograms[9]?.program == 0)
        #expect(read.settings.channelPrograms[57]?.program == 48)
        project.settings.channelPrograms[57] = .standard(channel: 0)
        #expect(throws: CocoaError.self) { try project.settings.validate() }
    }

    @Test func breathMirroringVelocityDoesNotApplyTheSameFadeTwice() throws {
        let levels: [UInt8] = [96, 80, 64, 48]
        let notes = levels.enumerated().map {
            Note(tick: $0, off: $0 + 1, pitch: 60, track: 0, channel: 1, velocity: $1)
        }
        let cc =
            levels.enumerated().map { Change(tick: $0, status: 0xb1, a: 2, b: $1) }
            + [Change(tick: 4, status: 0xb1, a: 2, b: 0)]
        let playback = Change.forPlayback(cc, notes: notes)
        #expect(playback.allSatisfy { $0.a == 11 })
        #expect(playback[3].b > 48 && playback[3].b < playback[0].b)
        #expect(playback.last?.b == 0)
        #expect(cc[3].a == 2 && cc[3].b == 48)
    }

    @Test func bundledFilesRetainEveryAttack() throws {
        let expected: [Example: Int] = [.daybreak: 96, .afterglow: 64]
        for example in Example.allCases {
            let file = example.file
            let song = try StandardMIDI().decode(file)
            #expect(song.id == file.id)
            #expect(song.notes.count == expected[example], "\(file.name)")
            #expect(song.audio.strikes.count == song.notes.count, "\(file.name)")
            #expect(
                zip(song.notes, song.audio.strikes).allSatisfy { note, strike in
                    note.start == strike.start && note.end <= strike.end && note.pitch == strike.pitch
                        && Int(note.velocity) == strike.velocity && Int(note.channel) == strike.channel
                }, "\(file.name)")
            #expect(song.notes.allSatisfy { $0.start < $0.end && $0.end <= song.duration })
            #expect(song.measures.allSatisfy { song.map.tick(song.map.seconds($0.start)) == Double($0.start) })
            #expect(song.measures.count == 8)
            #expect(song.duration == 16)
            #expect(song.trackCount == 2)
            #expect(!song.usesEnsemble)
        }
    }

    @Test func repeatedPitchesRespectTrackChannelAndFIFO() throws {
        let first: [UInt8] = [
            0, 0x90, 60, 80, 5, 0x91, 60, 90, 5, 0x90, 60, 70, 1, 60, 60,
            9, 60, 0, 10, 0xb0, 123, 0, 10, 0x81, 60, 0,
            10, 0x92, 64, 80, 20, 0xff, 47, 0,
        ]
        let second: [UInt8] = [2, 0x90, 60, 100, 40, 0x80, 60, 0, 0, 0xff, 47, 0]
        let notes = try decodeSMF(smf([first, second])).notes
        #expect(notes.map(\.tick) == [0, 2, 5, 10, 11, 50])
        #expect(notes.map(\.off) == [20, 42, 40, 30, 30, 70])
        #expect(notes.map(\.velocity) == [80, 100, 90, 70, 60, 80])
        #expect(notes.map(\.track) == [0, 1, 0, 0, 0, 0])
        #expect(notes.map(\.channel) == [0, 0, 1, 0, 0, 2])
    }

    @Test func metadataOutsideConductorTrackSplitsPartialBar() throws {
        let padding: [UInt8] = [0x86, 0x8d, 0x20, 0xff, 47, 0]
        let events: [UInt8] = [
            0, 0xf0, 2, 0x12, 0xf7, 0, 0xc0, 1, 0, 0x90, 60, 72,
            0x87, 64, 0xff, 0x58, 4, 3, 3, 24, 8, 0, 0xff, 0x59, 2, 253, 1,
            0, 0xff, 0x51, 3, 6, 0x1a, 0x80, 0, 0xff, 6, 2, 65, 66,
            0x85, 80, 0x80, 60, 0, 0, 0xff, 47, 0,
        ]
        let song = try decodeSMF(smf([padding, events]))
        #expect(song.measures.map(\.start) == [0, 960])
        #expect(song.measures.map(\.end) == [960, 1680])
        #expect(song.measures.map(\.meter) == [Meter(), Meter(count: 3, unit: 8)])
        #expect(song.bar(959) == 0 && song.bar(960) == 1 && song.bar(1680) == 1)
        #expect(song.key(959) == 0 && song.key(960) == -3)
        #expect(song.markers.first?.name == "AB")
        #expect(song.map.at(959).bpm == 120 && song.map.at(960).bpm == 150)
        #expect(abs(song.duration - 1.6) < 1e-10)
        #expect(abs(song.map.tick(1.2) - 1200) < 1e-10)
        #expect(song.map.tick(song.map.seconds(1421)) == 1421)
    }

    @Test func fractionalBarLengthsDoNotDrift() throws {
        // 3/8 at 101 PPQ = 151.5 ticks per bar. Four measures end at 606, not 608.
        let track: [UInt8] = [
            0, 0xff, 0x58, 4, 3, 3, 24, 8, 0, 0x90, 60, 90, 0x84, 94, 0x80, 60, 0, 0, 0xff, 47, 0,
        ]
        let song = try decodeSMF(smf([track], ppq: 101))
        #expect(song.measures.map(\.end) == [152, 303, 455, 606])
        #expect(Meter(count: 6, unit: 8).beat(480) == 720)
    }

    @Test func pedalPreservesAudioTailWithoutChangingKeyRelease() throws {
        let track: [UInt8] = [
            0, 0x90, 60, 72, 10, 0xb0, 64, 127, 10, 0x80, 60, 0,
            30, 0xb0, 64, 0, 50, 0xb1, 64, 0, 40, 0xff, 47, 0,
        ]
        let song = try decodeSMF(smf([track]))
        #expect(song.notes.first?.off == 20)
        #expect(song.audio.strikes.first?.end == song.map.seconds(50))
        #expect(song.duration == song.map.seconds(1920))
        var count = 0
        song.visit(from: song.map.seconds(20), through: song.duration) { _ in count += 1 }
        #expect(count == 0)
    }

    @Test func missingPedalUpDoesNotSustainThroughInferredRests() throws {
        let track: [UInt8] = [0, 0xb0, 64, 127, 0, 0x90, 60, 72, 24, 0x80, 60, 0, 0, 0xff, 47, 0]
        let song = try decodeSMF(smf([track], ppq: 24))
        #expect(song.audio.strikes.first?.end == 0.5)
        #expect(song.duration == 2)
    }

    @Test func intervalPruningIsExactAtBoundariesAndAfterSeeking() {
        struct Entry { let on: Int, off: Int }
        var events = [Entry(on: 0, off: 100_000)]
        for i in 0...10_000 { events.append(Entry(on: i / 2, off: i / 2 + 1 + i % 17)) }
        let index = IntervalIndex(events, end: { $0.off })
        for time in [0, 1, 63, 64, 127, 128, 129, 4990, 5001, 85, 500, 500, 100_000] {
            for span in [0, 1, 100] {
                var actual = [Int]()
                index.visit(
                    events, from: time, through: time + span, start: { $0.on }, end: { $0.off },
                    { actual.append($0.off) })
                let expected = events.filter { $0.off > time && $0.on <= time + span }.map(\.off)
                #expect(actual == expected)
            }
        }
    }

    @Test func malformedFilesThrowInsteadOfReadingPastTrackBoundaries() throws {
        let end: [UInt8] = [0, 0xff, 47, 0]
        let good = smf([end])
        let empty = try decodeSMF(good)
        #expect(empty.measures.count == 1 && empty.notes.isEmpty)
        for count in 0..<good.count {
            #expect(throws: MIDIError.self) { try decodeSMF(Array(good.prefix(count))) }
        }
        for track: [UInt8] in [
            [0, 60, 80], [0, 0x90, 128, 20], [0x80, 0x80, 0x80, 0x80, 0],
            [0, 0xff, 0x51, 127], [0, 0xf0, 127], [0, 0xff, 47, 1, 0],
        ] {
            #expect(throws: MIDIError.self) { try decodeSMF(smf([track + end])) }
        }
        #expect(throws: MIDIError.self) { try decodeSMF(smf([[0, 0x90, 60, 80]], ppq: 480)) }
        #expect(throws: MIDIError.self) { try decodeSMF(smf([end], ppq: 0)) }
        #expect(throws: MIDIError.smpte) { try decodeSMF(smf([end], ppq: 0xe728)) }
        var independent = good
        independent[9] = 2
        #expect(throws: MIDIError.format) { try decodeSMF(independent) }
    }

    @Test func independentProjectsPreserveImportedBytesPlaylistAndAppearance() throws {
        var project = Project()
        project.files = Example.allCases.map(\.file)
        project.selected = 1
        var settings = Settings()
        settings.score = ScoreOptions(bars: 4, grid: 64, skipLead: true, splitPitch: 54, annotate: false)
        settings.divider = 0.375
        settings.rate = 1.25
        settings.fallTime = 4.5
        settings.volume = 0.42
        settings.velocity = 1.19
        settings.style = .tracks
        settings.look = Appearance(
            fill: Tint(0.8, 0.1, 0.7), edge: Tint(1, 1, 1), flare: Tint(0, 1, 0),
            background: Tint(0.4, 0.2, 0), edgeWidth: 1.8, trailLength: 1.3,
            keyHeight: 0.32, facets: false, coloredEdges: true)
        settings.keys = .full
        settings.glow = 0.4
        settings.trails = false
        settings.beats = true
        settings.repeatSong = true
        settings.showSummary = false
        settings.soundFont = URL(fileURLWithPath: "/tmp/Grand Piano ♯.sf2")
        settings.preset = 63
        project.settings = settings
        let bytes = try project.encoded()
        project.settings = Settings()
        project.files.removeAll()
        let restored = try Project.read(bytes)
        #expect(restored.selected == 1)
        #expect(restored.settings == settings)
        #expect(restored.settings != project.settings)
        let again = try Project.read(restored.encoded())
        #expect(restored.files == again.files)
        #expect(restored.files.map(\.data) == Example.allCases.map { $0.file.data })
    }

    @Test func builtInBankIsPortableAndBankChangesClearTheProgram() throws {
        var project = Project()
        #expect(project.settings.selectedBank == .jv1080)
        #expect(project.settings.preset == 0)
        project.settings.preset = 5
        let bytes = try project.encoded()
        let raw = try PropertyListSerialization.propertyList(from: bytes, format: nil)
        let dictionary = try #require(raw as? [String: Any])
        let settings = try #require(dictionary["settings"] as? [String: Any])
        #expect(settings["builtInBank"] as? String == "jv1080")
        #expect(settings["soundFont"] == nil)
        let restored = try Project.read(bytes)
        #expect(restored.settings == project.settings)
        #expect(restored.settings.resolvedSoundFont.lastPathComponent == "JV1080_Nice_Piano_m.sf2")
        #expect(FileManager.default.isReadableFile(atPath: restored.settings.resolvedSoundFont.path))

        let external = URL(fileURLWithPath: "/tmp/External Piano.sf2")
        project.settings.soundFont = external
        #expect(project.settings.selectedBank == nil && project.settings.preset == 0)
        #expect(project.settings.resolvedSoundFont == external)
        project.settings.preset = 95
        project.settings.selectBank(.system)
        #expect(project.settings.soundFont == nil && project.settings.preset == 0)
        #expect(project.settings.resolvedSoundFont.lastPathComponent == "gs_instruments.dls")
        project.settings.preset = 4
        project.settings.selectBank(.jv1080)
        #expect(project.settings == Settings())
    }

    @Test func legacyBankSelectionsSurviveReadAndResave() throws {
        let external = URL(fileURLWithPath: "/tmp/Old Piano ♭.sf2")
        for path: URL? in [nil, external] {
            var source = Project()
            if let path { source.settings.soundFont = path }
            source.settings.preset = 43
            let raw = try PropertyListSerialization.propertyList(from: source.encoded(), format: nil)
            var dictionary = try #require(raw as? [String: Any])
            var settings = try #require(dictionary["settings"] as? [String: Any])
            settings.removeValue(forKey: "builtInBank")
            dictionary["settings"] = settings
            let legacy = try PropertyListSerialization.data(fromPropertyList: dictionary, format: .binary, options: 0)
            let restored = try Project.read(legacy)
            #expect(restored.settings.selectedBank == (path == nil ? PianoBank.system : nil))
            #expect(restored.settings.resolvedSoundFont == (path ?? PianoBank.system.url))
            #expect(restored.settings.preset == 43)
            let resaved = try Project.read(restored.encoded())
            #expect(resaved.settings == restored.settings)
        }
    }

    @Test func corruptAndUnsupportedProjectValuesAreRejected() throws {
        let file = Example.daybreak.file
        let invalid: [(inout Project) -> Void] = [
            { $0.version = 99 }, { $0.selected = -1 }, { $0.files = [file, file] },
            { $0.settings.soundFont = URL(string: "https://example.com/piano.sf2") },
            { $0.settings.look.edge.b = 2 }, { $0.settings.divider = .nan },
            { $0.settings.fallTime = 0 }, { $0.settings.score.bars = 0 },
            { $0.settings.preset = 6 },
        ]
        for change in invalid {
            var project = Project()
            change(&project)
            let data = try project.encoded()
            #expect(throws: CocoaError.self) { try Project.read(data) }
        }
    }
}

extension MIDITests {
    @Test func instrumentPlaybackFollowsChannelsAndKeepsOldProjectsSingle() throws {
        let melody: [UInt8] = [
            0, 0xc1, 73, 0, 0xb1, 7, 96, 0, 0x91, 60, 90, 48, 0x81, 60, 0,
            0, 0xc1, 40, 0, 0x91, 67, 80, 48, 0x81, 67, 0, 0, 0xff, 47, 0,
        ]
        let drums: [UInt8] = [0, 0x99, 38, 100, 30, 0x89, 38, 0, 0, 0xff, 47, 0]
        let score = try decodeSMF(smf([melody, drums]))
        let programs = score.controls.filter { $0.status == 0xc1 }
        #expect(programs.map(\.tick) == [0, 48])
        #expect(programs.map(\.a) == [73, 40])
        #expect(Settings().usesGeneralMIDI(for: score))
        #expect(Settings().usesGeneralMIDI(for: try decodeSMF(smf([drums]))))
        let piano = try decodeSMF(smf([[0, 0xc1, 0, 0, 0x91, 60, 90, 48, 0x81, 60, 0, 0, 0xff, 47, 0]]))
        #expect(!Settings().usesGeneralMIDI(for: piano))
        #expect(score.midiChannels == [1, 9])
        #expect(Settings().playbackBank(for: score) == .builtIn(.system))
        #expect(Settings().playbackBank(for: piano) == .builtIn(.jv1080))
        var project = Project()
        project.settings.instruments = .generalMIDI
        let copy = try Project.read(project.encoded())
        #expect(copy.settings.usesGeneralMIDI(for: piano))
        var legacy = try #require(
            PropertyListSerialization.propertyList(from: project.encoded(), format: nil) as? [String: Any])
        var settings = try #require(legacy["settings"] as? [String: Any])
        settings.removeValue(forKey: "instrumentMode")
        legacy["settings"] = settings
        let data = try PropertyListSerialization.data(fromPropertyList: legacy, format: .binary, options: 0)
        let restored = try Project.read(data)
        #expect(!restored.settings.usesGeneralMIDI(for: score))
    }

    @Test func orderedSoundFontsRoundTripAndKeepChannelOverridesWhenReordered() throws {
        let files = ["Keys.sfz", "Orchestra.sf3", "Bass.sf2"].map { URL(filePath: "/tmp/" + $0) }
        var project = Project()
        project.settings.bankChoice = .file(files[0])
        project.settings.channelPrograms[0] = .standard(channel: 0, program: 40)
        let original = try Project.read(project.encoded())
        #expect(original.version == 1 && original.settings.soundFontPriority == [files[0]])
        project.settings.soundFontPriority += files
        #expect(project.settings.soundFontPriority == files)
        #expect(!project.settings.rendersLike(original.settings))
        var saved = try Project.read(project.encoded())
        #expect(saved.version == 3 && saved.settings == project.settings)
        saved.settings.soundFontPriority.swapAt(1, 2)
        #expect(!saved.settings.rendersLike(project.settings))
        saved.settings.soundFontPriority.removeFirst()
        #expect(saved.settings.soundFontPriority == [files[2], files[1]])
        #expect(saved.settings.channelPrograms == original.settings.channelPrograms)
        saved.settings.soundFontPriority.removeLast()
        #expect(try Project.read(saved.encoded()).version == 1)
        saved.settings.soundFontPriority = [files[0], files[1]]
        saved.settings.preset = 40
        saved.settings.soundFontPriority.removeLast()
        #expect(saved.settings.preset == 0)
        saved.settings.selectBank(.system)
        #expect(saved.settings.soundFontPriority.isEmpty && saved.settings.channelPrograms.isEmpty)

        project.settings.soundFontPriority.append(URL(string: "https://example.org/Remote.sf2")!)
        #expect(throws: CocoaError.self) { try Project.read(project.encoded()) }
    }

    @Test func bankSelectionPreservesModeAndChannelPatchesBelongToTheBank() throws {
        let bank = URL(fileURLWithPath: "/tmp/Ensemble.sf3")
        let melody = try decodeSMF(smf([[0, 0x93, 60, 90, 48, 0x83, 60, 0, 0, 0xff, 47, 0]]))
        for mode in InstrumentMode.allCases {
            var project = Project()
            project.settings.instruments = mode
            project.settings.bankChoice = .file(bank)
            #expect(project.settings.instruments == mode)
            #expect(project.settings.playbackBank(for: nil) == .file(bank))
            project.settings.channelPrograms[3] = .init(msb: 121, lsb: 8, program: 40)
            project.settings.channelPrograms[9] = .standard(channel: 9, program: 48)
            project.settings.bankChoice = .file(bank)
            #expect(project.settings.channelPrograms.count == 2)
            let restored = try Project.read(project.encoded())
            #expect(restored.settings == project.settings)
            #expect(restored.settings.usesGeneralMIDI(for: melody) == (mode != .single))
            project.settings.channelPrograms[9] = .standard(channel: 0)
            let invalid = try project.encoded()
            #expect(throws: CocoaError.self) { try Project.read(invalid) }
            project.settings.bankChoice = .builtIn(.system)
            #expect(project.settings.channelPrograms.isEmpty)
        }
    }
}
