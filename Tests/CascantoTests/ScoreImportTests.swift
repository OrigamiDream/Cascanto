import Foundation
import Testing
import ZIPFoundation

@testable import Cascanto

struct ScoreImportTests {
    private let xml = """
        <?xml version="1.0"?>
        <!DOCTYPE score-partwise PUBLIC "-//Recordare//DTD MusicXML 4.0 Partwise//EN" "http://www.musicxml.org/dtds/partwise.dtd">
        <score-partwise version="4.0">
          <part-list><score-part id="A"><part-name>Piano</part-name></score-part></part-list>
          <part id="A">
            <measure number="1">
              <attributes><divisions>4</divisions><key><fifths>1</fifths></key>
                <time><beats>3</beats><beat-type>4</beat-type></time><staves>2</staves>
              </attributes>
              <direction><direction-type><dynamics><mf/></dynamics></direction-type><sound tempo="96"/></direction>
              <note><pitch><step>E</step><octave>4</octave></pitch><duration>4</duration><type>quarter</type>
                <notations><ornaments><trill-mark/></ornaments><slur type="start"/></notations></note>
              <note><pitch><step>C</step><octave>4</octave></pitch><duration>4</duration><type>quarter</type>
                <notations><arpeggiate direction="down"/></notations></note>
              <note><chord/><pitch><step>G</step><octave>4</octave></pitch><duration>4</duration><type>quarter</type></note>
              <note><pitch><step>A</step><octave>4</octave></pitch><duration>4</duration><type>quarter</type>
                <notations><ornaments><tremolo type="single">3</tremolo></ornaments><slur type="stop"/></notations></note>
              <backup><duration>12</duration></backup>
              <note><pitch><step>G</step><octave>2</octave></pitch><duration>12</duration><tie type="start"/>
                <type>half</type><dot/><staff>2</staff></note>
            </measure>
            <measure number="2">
              <note><rest measure="yes"/><duration>12</duration></note>
              <backup><duration>12</duration></backup>
              <note><pitch><step>G</step><octave>2</octave></pitch><duration>4</duration><tie type="stop"/>
                <type>quarter</type><staff>2</staff></note>
              <note><rest/><duration>8</duration><type>half</type><staff>2</staff></note>
            </measure>
          </part>
        </score-partwise>
        """

    private let mscx = """
        <museScore version="4.70"><Score>
          <Part><Staff/><Staff><defaultClef>F</defaultClef></Staff>
            <Instrument><longName>Piano</longName><Channel><program value="0"/></Channel></Instrument>
          </Part>
          <Staff id="1"><Measure><voice>
            <KeySig><concertKey>1</concertKey></KeySig><TimeSig><sigN>3</sigN><sigD>4</sigD></TimeSig>
            <Tempo><tempo>1.6</tempo></Tempo><Dynamic><subtype>mf</subtype></Dynamic>
            <Chord><durationType>quarter</durationType><Ornament><subtype>ornamentTrill</subtype></Ornament>
              <Spanner type="Slur"><next/></Spanner><Note><pitch>64</pitch><tpc>18</tpc></Note></Chord>
            <Chord><durationType>quarter</durationType><Arpeggio><subtype>2</subtype></Arpeggio>
              <Note><pitch>60</pitch></Note><Note><pitch>67</pitch></Note></Chord>
            <Chord><durationType>quarter</durationType><Note><pitch>69</pitch></Note>
              <Spanner type="Slur"><prev/></Spanner>
              <TremoloSingleChord><subtype>r32</subtype></TremoloSingleChord></Chord>
          </voice></Measure><Measure><voice><Rest><durationType>measure</durationType></Rest></voice></Measure></Staff>
          <Staff id="2"><Measure><voice>
            <Chord><durationType>half</durationType><dots>1</dots>
              <Note><pitch>43</pitch><Spanner type="Tie"><next/></Spanner></Note></Chord>
          </voice></Measure><Measure><voice>
            <Chord><durationType>quarter</durationType>
              <Note><pitch>43</pitch><Spanner type="Tie"><prev/></Spanner></Note></Chord>
            <Rest><durationType>half</durationType></Rest>
          </voice></Measure></Staff>
        </Score></museScore>
        """

    private func archive(_ xml: String, path: String, muse: Bool) throws -> Data {
        let zip = try Archive(accessMode: .create)
        func add(_ name: String, _ text: String) throws {
            let data = Data(text.utf8)
            try zip.addEntry(with: name, type: .file, uncompressedSize: Int64(data.count), compressionMethod: .deflate)
            {
                start, count in data.subdata(in: Int(start)..<(Int(start) + count))
            }
        }
        try add("other.xml", "<unrelated/>")
        try add(path, xml)
        let style = muse ? "<rootfile full-path=\"score_style.mss\"/>" : ""
        try add(
            "META-INF/container.xml",
            """
            <container xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
              <rootfiles>\(style)<rootfile full-path="\(path)"/></rootfiles>
            </container>
            """)
        return try #require(zip.data)
    }

    @Test func mixedPlaylistEmbedsOriginalFilesAndKeepsMIDICompatible() throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let sources = [
            ("song.MID", Example.daybreak.file.data), ("score.musicxml", Data(xml.utf8)),
            ("export.Xml", Data(xml.utf8)), ("compressed.MXL", try archive(xml, path: "parts/score.xml", muse: false)),
            ("study.MSCZ", try archive(mscx, path: "練習.mscx", muse: true)), ("source.mscx", Data(mscx.utf8)),
        ]
        let files = try sources.map { name, data in
            let url = folder.appending(path: name)
            try data.write(to: url)
            #expect(SongFile.recognizes(url))
            let file = try SongFile(url: url)
            try FileManager.default.removeItem(at: url)
            return file
        }
        let project = try Project.read(Project(files: files, selected: 4).encoded())
        #expect(project.files == files)
        #expect(project.selected == 4)
        #expect(try SongDecoder().decode(project.files[0]).written == nil)
        for file in project.files.dropFirst() {
            let song = try SongDecoder().decode(file)
            let score = try #require(song.written)
            #expect(song.id == file.id)
            #expect(song.measures.count == 2)
            #expect(score.staves.map(\.clef) == [.treble, .bass])
            #expect(score.spans.map(\.kind) == [.slur])
            #expect(song.duration == 3.75)
            #expect(song.audio.strikes.count == 19)
            #expect(song.notes.filter { $0.pitch == 43 }.map(\.off) == [song.ppq * 4])
            let treble = song.notes.filter { $0.track == 0 }
            #expect(treble.prefix(8).map(\.pitch) == [64, 66, 64, 66, 64, 66, 64, 66])
            #expect(treble[8].pitch == 67 && treble[9].pitch == 60 && treble[9].tick > treble[8].tick)
            #expect(treble.suffix(8).allSatisfy { $0.pitch == 69 && $0.off - $0.tick == song.ppq / 8 })
            let chords = score.lines[0][0].chords
            #expect(chords.count == 3)
            #expect(chords[0].marks.ornament == .trill)
            #expect(chords[1].marks.roll == .down)
            #expect(chords[2].marks.tremolo?.strokes == 3)
            let key = SystemKey(
                id: song.id, first: 0, width: 1500, height: 540,
                options: ScoreOptions(bars: 2, grid: 16, splitPitch: 84))
            let page = try Engraver().render(song: song, key: key)
            #expect(page.heads.count == 6)
            let chordX = page.cursor(Double(song.ppq))
            #expect(page.heads.filter { $0.x == chordX }.count == 2)
            #expect(page.heads.first!.y != page.heads[1].y)
            #expect(abs(page.cursor(200) - page.cursor(100) - 100 * page.axis.unitsPerTick) < 1e-8)
        }
    }

    @Test func compressedScoresExportPerformedNotesOnSeparateMIDITracks() throws {
        let files = [
            SongFile(name: "MusicXML", data: try archive(xml, path: "score.xml", muse: false), format: .mxl),
            SongFile(name: "MuseScore", data: try archive(mscx, path: "score.mscx", muse: true), format: .mscz),
        ]
        for source in files {
            let song = try SongDecoder().decode(source)
            let data = try MIDIExport(song: song, source: source).encoded()
            let midi = try StandardMIDI().decode(SongFile(name: source.name, data: data))
            #expect(midi.trackCount == 3 && midi.notes.count == 19)
            for staff in 0..<2 {
                let expected = song.notes.filter { $0.track == staff }
                let actual = midi.notes.filter { $0.track == staff + 1 }
                #expect(actual.map(\.pitch) == expected.map(\.pitch))
                #expect(actual.map(\.velocity) == expected.map(\.velocity))
                #expect(actual.map(\.start) == expected.map(\.start))
                #expect(actual.map(\.end) == expected.map(\.end))
            }
        }
    }

    @Test func alternatingTremoloHasTwoPrintedHeadsAndAlternatingHighlights() throws {
        let source = """
            <museScore><Score><Staff><Measure><voice>
              <TimeSig><sigN>3</sigN><sigD>4</sigD></TimeSig>
              <Chord><dots>1</dots><durationType>half</durationType><duration>3/8</duration>
                <Note><pitch>82</pitch></Note><TremoloTwoChord><subtype>c32</subtype></TremoloTwoChord></Chord>
              <Chord><dots>1</dots><durationType>half</durationType><duration>3/8</duration>
                <Note><pitch>94</pitch></Note></Chord>
            </voice></Measure></Staff></Score></museScore>
            """
        let song = try SongDecoder().decode(SongFile(name: "Pair", data: Data(source.utf8), format: .mscx))
        let musicXML = """
            <score-partwise><part><measure>
              <attributes><divisions>2</divisions><time><beats>3</beats><beat-type>4</beat-type></time></attributes>
              <note><pitch><step>B</step><alter>-1</alter><octave>5</octave></pitch>
                <duration>3</duration><type>half</type><dot/>
                <notations><ornaments><tremolo type="start">3</tremolo></ornaments></notations></note>
              <note><pitch><step>B</step><alter>-1</alter><octave>6</octave></pitch>
                <duration>3</duration><type>half</type><dot/>
                <notations><ornaments><tremolo type="stop">3</tremolo></ornaments></notations></note>
            </measure></part></score-partwise>
            """
        let exported = try SongDecoder().decode(SongFile(name: "Pair", data: Data(musicXML.utf8), format: .musicxml))
        #expect(exported.notes.map(\.pitch) == song.notes.map(\.pitch))
        #expect(exported.notes.map(\.tick) == song.notes.map(\.tick))
        #expect(exported.notes.map(\.off) == song.notes.map(\.off))
        let page = try Engraver().render(
            song: song, key: SystemKey(id: song.id, first: 0, width: 1280, height: 420, options: ScoreOptions()))
        #expect(song.notes.count == 24)
        #expect(song.measures[0].end == 3 * song.ppq)
        #expect(page.heads.count == 2 && page.heads.allSatisfy { $0.value == 2 })
        for (i, note) in song.notes.enumerated() {
            var active = [Double]()
            page.visitActive(at: Double(note.tick)) { active.append($0.x) }
            #expect(active == [page.heads[i % 2].x])
            #expect(note.pitch == (i % 2 == 0 ? 82 : 94))
        }
    }

    @Test func independentVoicesShareTheBeatAndKeepGraceNotesOutOfTheMeter() throws {
        let source = """
            <score-partwise><part><measure>
              <attributes><divisions>3</divisions><time><beats>2</beats><beat-type>4</beat-type></time></attributes>
              <note><pitch><step>C</step><octave>4</octave></pitch><duration>6</duration><voice>1</voice><type>half</type></note>
              <backup><duration>6</duration></backup>
              <note><pitch><step>C</step><octave>4</octave></pitch><duration>3</duration><voice>2</voice><type>quarter</type></note>
              <note><pitch><step>D</step><octave>4</octave></pitch><duration>3</duration><voice>2</voice><type>quarter</type></note>
              <note><grace/><pitch><step>E</step><octave>4</octave></pitch><voice>2</voice><type>16th</type></note>
            </measure></part></score-partwise>
            """
        let song = try SongDecoder().decode(SongFile(name: "Voices", data: Data(source.utf8), format: .musicxml))
        let chords = try #require(song.written?.lines[0][0].chords)
        #expect(chords.map(\.voice) == [0, 1, 1])
        #expect(chords[2].marks.graceAfter && chords[2].marks.graceBeams == 2)
        #expect(song.notes.map(\.tick) == [0, 0, song.ppq, song.ppq * 3 / 2])
        #expect(song.measures[0].end == 2 * song.ppq)
        let page = try Engraver().render(
            song: song, key: SystemKey(id: song.id, first: 0, width: 1280, height: 420, options: ScoreOptions()))
        var active = [InkHead]()
        page.visitActive(at: 0) { active.append($0) }
        try #require(active.count == 2)
        #expect(active[0].x != active[1].x && active[0].y == active[1].y)
        #expect(page.heads.last?.x == page.cursor(Double(song.ppq)))
    }

    @Test func pickupAndSilentFinalBarKeepTheirPlaceOnThePlaybackAxis() throws {
        let source = """
            <score-timewise><part-list><score-part id="A"><part-name>Wind</part-name>
            <midi-instrument id="A1"><midi-channel>2</midi-channel><midi-program>74</midi-program></midi-instrument>
            </score-part></part-list>
            <measure number="0" implicit="yes"><part id="A"><attributes><divisions>2</divisions>
            <transpose><chromatic>-2</chromatic></transpose></attributes><note><rest/><duration>1</duration></note></part></measure>
            <measure number="1"><part id="A"><direction><sound tempo="60"/></direction>
            <note><pitch><step>D</step><alter>-1</alter><octave>4</octave></pitch><duration>2</duration>
            <notations><articulations><staccato/></articulations></notations></note></part></measure>
            <measure number="2"><part id="A"><note><rest measure="yes"/><duration>8</duration></note></part></measure>
            </score-timewise>
            """
        let song = try SongDecoder().decode(SongFile(name: "Wind", data: Data(source.utf8), format: .musicxml))
        let note = try #require(song.notes.first)
        #expect(song.usesEnsemble && note.channel == 1 && note.pitch == 59)
        #expect(song.written?.lines[1][0].chords[0].heads.first?.pitch == Pitch(step: 29, alteration: -1))
        #expect(note.start == 0.25 && note.end == 0.75)
        #expect(song.duration == 8.25 && song.measures.count == 3)
        let stage = Stage(width: 1200, height: 700, divider: 0.5)
        let options = ScoreOptions(bars: 3)
        let page = try #require(stage.key(song: song, tick: 0, options: options))
        #expect(page.next() == stage.key(song: song, tick: song.measures[2].start, options: options))
        #expect(song.firstBar(ScoreOptions(skipLead: true)) == 1)
    }

    private func readScore(_ bars: String) throws -> Song {
        let source = "<museScore version=\"4.70\"><Score>\(bars)</Score></museScore>"
        let bytes = try archive(source, path: "study.mscx", muse: true)
        return try SongDecoder().decode(SongFile(name: "Study", data: bytes, format: .mscz))
    }

    private func system(_ song: Song, first: Int = 0, annotate: Bool = true) throws -> SystemImage {
        let options = ScoreOptions(bars: 2, annotate: annotate)
        return try Engraver().render(
            song: song, key: SystemKey(id: song.id, first: first, width: 1400, height: 560, options: options))
    }

    @Test func relativePedalsSurviveOutOfOrderStopsAndRePedalWithoutHangingNotes() throws {
        let song = try readScore(
            """
            <Staff><Measure len="1/4"><voice>
              <Spanner type="Pedal"><Pedal><visible>0</visible></Pedal>
                <next><location><measures>1</measures></location></next></Spanner>
              <Chord><durationType>eighth</durationType><Note><pitch>60</pitch></Note></Chord>
              <Rest><durationType>eighth</durationType></Rest>
            </voice></Measure>
            <Measure><voice>
              <Spanner type="Pedal"><Pedal/><next><location><fractions>1/2</fractions></location></next></Spanner>
              <Spanner type="Pedal"><prev><location><measures>-1</measures></location></prev></Spanner>
              <Chord><durationType>quarter</durationType><Note><pitch>62</pitch></Note></Chord>
              <Rest><durationType>quarter</durationType></Rest>
              <Spanner type="Pedal"><prev><location><fractions>-1/2</fractions></location></prev></Spanner>
              <Spanner type="Pedal"><prev><location><fractions>-1/2</fractions></location></prev></Spanner>
              <Rest><durationType>half</durationType></Rest>
            </voice></Measure></Staff>
            """)
        let spans = try #require(song.written?.spans.filter { $0.kind == .pedal })
        #expect(spans.map(\.hidden) == [true, false])
        #expect(spans.map(\.start) == [0, song.ppq])
        #expect(spans.map(\.end) == [song.ppq, 3 * song.ppq])
        let pedal = song.controls.filter { $0.a == 64 }
        #expect(pedal.map(\.b) == [127, 0, 127, 0])
        #expect(pedal[1].tick < pedal[2].tick)
        try #require(song.audio.strikes.count == 2)
        #expect(abs(song.audio.strikes[0].end - 0.5) < 1e-9)
        #expect(abs(song.audio.strikes[1].end - 1.5) < 1e-9)
        let on = try system(song)
        let off = try system(song, annotate: false)
        // There are no other annotations under this single staff.
        let lower = 1400 * 4 * 340
        #expect(on.pixels.dropFirst(lower) != off.pixels.dropFirst(lower))
    }

    @Test func clefsChangeAtTheirOwnTicksAndSmallHeadsKeepTheirHighlights() throws {
        let song = try readScore(
            """
            <Staff><Measure><voice>
              <Clef><concertClefType>G8va</concertClefType></Clef>
              <Chord><durationType>quarter</durationType><Note><pitch>84</pitch><small>1</small></Note></Chord>
              <Clef><concertClefType>G</concertClefType></Clef>
              <Chord><durationType>quarter</durationType><Note><pitch>72</pitch><headType>half</headType></Note></Chord>
              <Chord><durationType>half</durationType><Note><pitch>72</pitch></Note>
                <Note><visible>0</visible><pitch>76</pitch></Note></Chord>
              <Clef><concertClefType>F</concertClefType></Clef>
            </voice></Measure>
            <Measure><voice><Chord><durationType>whole</durationType><Note><pitch>48</pitch></Note></Chord></voice></Measure>
            </Staff>
            """)
        let score = try #require(song.written)
        #expect(score.lines[0][0].clef == .treble8va)
        #expect(score.lines[0][0].clef(at: song.ppq) == .treble)
        #expect(score.lines[1][0].clef == .bass)
        #expect(song.notes.map(\.pitch) == [84, 72, 72, 76, 48])
        let page = try system(song)
        #expect(page.anchors.map(\.tick) == [0, song.ppq, song.ppq * 4, song.ppq * 8])
        try #require(page.heads.count == 4)
        #expect(page.heads[0].small && page.heads[1].value == 2)
        #expect(page.heads[0].y == page.heads[1].y && page.heads[1].y == page.heads[2].y)
        for head in page.heads {
            #expect(abs(head.x - page.cursor(Double(head.on))) < 1e-7)
            let uv = page.masks.placement(head, scale: page.scale).uv
            #expect(uv.x >= 0 && uv.x + uv.z <= 1.0001)
        }
    }

    @Test func tupletsScaleBothExplicitTremoloDurationsAndStrokes() throws {
        let song = try readScore(
            """
            <Staff><Measure><voice>
              <Rest><durationType>quarter</durationType></Rest>
              <Tuplet><normalNotes>3</normalNotes><actualNotes>2</actualNotes></Tuplet>
              <Chord><durationType>half</durationType><duration>1/4</duration>
                <Note><pitch>48</pitch></Note><TremoloTwoChord><subtype>c64</subtype></TremoloTwoChord></Chord>
              <Chord><durationType>half</durationType><duration>1/4</duration><Note><pitch>60</pitch></Note></Chord>
              <endTuplet/>
            </voice></Measure></Staff>
            """)
        let ppq = song.ppq
        let line = try #require(song.written?.lines[0][0])
        #expect(line.chords[1].marks.tupletStart && line.chords[2].marks.tupletEnd)
        #expect(line.chords[2].tick == ppq * 5 / 2)
        #expect(song.notes.count == 32)
        #expect(song.notes.last?.off == ppq * 4)
        let page = try system(song)
        for (i, note) in song.notes.enumerated() {
            var sounding = [Double]()
            page.visitActive(at: Double(note.tick)) { sounding.append($0.x) }
            #expect(sounding == [page.heads[i % 2].x])
        }
    }

    @Test func wholeNoteTremoloPrintsStrokesBetweenStemlessHeads() throws {
        let part = """
            <Staff><Measure><voice>
              <Chord><durationType>whole</durationType><duration>1/2</duration><Note><pitch>60</pitch></Note>
                <TremoloTwoChord><subtype>c32</subtype></TremoloTwoChord></Chord>
              <Chord><durationType>whole</durationType><duration>1/2</duration><Note><pitch>72</pitch></Note></Chord>
            </voice></Measure></Staff>
            """
        let song = try readScore(part)
        let page = try system(song)
        let plain = try system(
            readScore(
                part.replacingOccurrences(
                    of: "<TremoloTwoChord><subtype>c32</subtype></TremoloTwoChord>", with: "")))
        #expect(page.heads.count == 2 && page.heads.allSatisfy { $0.value == 1 })
        #expect(song.notes.count == 32)
        #expect(page.pixels != plain.pixels)
    }

    @Test func staffMovesPreserveBeamAndSlurEndpoints() throws {
        let song = try readScore(
            """
            <Staff><Measure><voice>
              <Rest><durationType>quarter</durationType><visible>0</visible></Rest>
              <Chord><durationType>quarter</durationType><Note><pitch>79</pitch></Note>
                <Spanner type="Slur"><prev><location><staves>1</staves><fractions>-1/4</fractions></location></prev></Spanner>
              </Chord>
            </voice></Measure></Staff>
            <Staff><Measure><voice>
              <Chord><durationType>eighth</durationType><Note><pitch>48</pitch></Note>
                <Spanner type="Slur"><Slur/><next><location><staves>-1</staves><fractions>1/4</fractions></location></next></Spanner>
              </Chord>
              <Chord><durationType>eighth</durationType><staffMove>-1</staffMove><Note><pitch>67</pitch></Note></Chord>
              <Rest><durationType>half</durationType></Rest>
              <BarLine><subtype>double</subtype></BarLine>
            </voice></Measure></Staff>
            """)
        let score = try #require(song.written)
        let top = try #require(score.lines[0][0].chords.first { $0.tick == song.ppq / 2 })
        let bottom = score.lines[0][1].chords[0]
        #expect(top.marks.crossBeam != nil && top.marks.crossBeam == bottom.marks.crossBeam)
        #expect(top.marks.stemUp == false && bottom.marks.stemUp == true)
        #expect(score.lines[0][1].doubleBar)
        #expect(score.spans.first?.staff == 1 && score.spans.first?.endStaff == 0)
        #expect(try system(song).heads.count == 3)
    }

    @Test func voiceChangingTieAndFermataKeepOneSustainedAttack() throws {
        let song = try readScore(
            """
            <Staff><Measure><voice/><voice><Chord><durationType>whole</durationType>
              <Note><pitch>60</pitch><Spanner type="Tie"><next><location><voices>-1</voices>
                <measures>1</measures></location></next></Spanner></Note></Chord></voice></Measure>
            <Measure><voice><Fermata><timeStretch>3</timeStretch></Fermata>
              <Chord><durationType>quarter</durationType><Note><pitch>60</pitch>
                <Spanner type="Tie"><prev><location><voices>1</voices><measures>-1</measures></location></prev></Spanner>
              </Note></Chord>
            </voice></Measure></Staff>
            """)
        #expect(song.notes.count == 1)
        #expect(song.notes.first?.end == 3.5)
        #expect(song.duration == 5)
    }

    @Test func invalidScoresAreRejected() throws {
        let failures: [(SongFile.Format, String)] = [
            (.musicxml, "<html/>"), (.musicxml, "<score-partwise><part>"),
            (.musicxml, xml.replacingOccurrences(of: "<divisions>4", with: "<divisions>0")),
            (.musicxml, xml.replacingOccurrences(of: "<octave>4", with: "<octave>9223372036854775807")),
            (.mscx, mscx.replacingOccurrences(of: "<pitch>43", with: "<pitch>255")),
            (.mscx, "<museScore><Score/></museScore>"), (.mscz, "PK\u{3}\u{4}invalid"),
        ]
        for (format, text) in failures {
            let file = SongFile(name: "Invalid", data: Data(text.utf8), format: format)
            #expect(throws: ScoreError.self) { try SongDecoder().decode(file) }
        }
    }
}
