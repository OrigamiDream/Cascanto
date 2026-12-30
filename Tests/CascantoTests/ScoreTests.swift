import Foundation
import Testing

@testable import Cascanto

struct ScoreTests {
    private typealias Event = (tick: Int, off: Int, pitch: Int)

    private func song(
        _ values: [Event], keys: [Int: Int] = [0: 0], ppq: Int = 480, additionalTracks: [[Event]] = []
    ) throws -> Song {
        let tracks = [values] + additionalTracks
        let notes = tracks.enumerated().flatMap { track, events in
            events.map { Note(tick: $0.tick, off: $0.off, pitch: $0.pitch, track: track, channel: 0, velocity: 100) }
        }
        return try Song(
            id: UUID(), ppq: ppq, tracks: tracks.count, notes: notes, tempos: [0: 500000],
            meters: [0: Meter()], keys: keys, markers: [], controls: [])
    }

    private func page(_ song: Song, _ options: ScoreOptions = ScoreOptions(), first: Int? = nil) throws -> SystemImage {
        let key = SystemKey(
            id: song.id, first: first ?? song.firstBar(options), width: 1600, height: 580, options: options)
        return try Engraver().render(song: song, key: key)
    }

    private func active(_ page: SystemImage, _ tick: Double) -> [InkHead] {
        var items = [InkHead]()
        page.visitActive(at: tick) { items.append($0) }
        return items
    }

    @Test func openingChordsKeepTheirGatesAndPagePositions() throws {
        let midi = try TestSongs.score()
        #expect(midi.notes.count == 21 + 111 * 28 + 7 + 4 + 88)
        #expect(midi.measures.count == 157)
        let options = ScoreOptions(bars: 4, skipLead: true)
        let score = Notation(song: midi, options: options)
        let upper = score.staff(1, upper: true)
        let lower = score.staff(1, upper: false)
        #expect(upper.first?.heads.count == 10)
        #expect(upper.first?.rhythm.denominator == 8)
        #expect(lower.first?.heads.count == 9)
        #expect(lower.first?.rhythm.denominator == 4)
        #expect(upper.first?.heads.first?.off == 2160)
        #expect(lower.first?.heads.first?.off == 2400)
        let opening = try page(midi)
        #expect(opening.key.first == 0)
        #expect(opening.anchors.first?.tick == 0)
        #expect(opening.anchors.last?.tick == 6 * 1920)
        #expect(active(opening, 1919.99).isEmpty)
        #expect(active(opening, 1920).count == 19)
        #expect(active(opening, 2160).count == 10)
        let four = try page(midi, options)
        #expect(four.key.first == 1)
        #expect(four.anchors.first?.tick == 1920)
        #expect(four.anchors.last?.tick == 5 * 1920)
        #expect(four.pixels.count == 1600 * 580 * 4)
        #expect(four.pixels.contains { $0 < 80 })
        for image in [opening, four, try page(midi, first: 96), try page(midi, first: 156)] {
            #expect(zip(image.anchors, image.anchors.dropFirst()).allSatisfy { $0.x < $1.x && $0.tick < $1.tick })
            #expect(image.heads.allSatisfy { $0.on < $0.off && $0.y * image.scale > 0 && $0.y * image.scale < 580 })
        }
    }

    @Test func independentVoicesAndTupletsAcrossTheWholeSong() throws {
        let midi = try TestSongs.score()
        let score = Notation(song: midi, options: ScoreOptions())
        let right = midi.measures.indices.map { score.staff($0, upper: true) }
        let left = midi.measures.indices.map { score.staff($0, upper: false) }
        for hand in [right, left] {
            let events = hand.joined()
            #expect(events.allSatisfy { $0.rhythm.tuplet != 5 })
            #expect(events.allSatisfy { !$0.rest || ($0.rhythm.tuplet == 0 && $0.rhythm.denominator <= 16) })
            for (bar, chords) in hand.enumerated() {
                let span = midi.measures[bar]
                #expect(chords.allSatisfy { span.start <= $0.tick && $0.tick < $0.end && $0.end <= span.end })
            }
        }
        for bar in [23, 24, 25] {
            let quarters = right[bar].filter { $0.rhythm.denominator == 4 }
            let triplets = right[bar].filter { $0.rhythm.tuplet == 3 }
            #expect(quarters.count == 4 && triplets.count == 12)
            #expect(quarters.allSatisfy { $0.end - $0.tick == 480 })
            #expect(triplets.allSatisfy { $0.end - $0.tick == 160 })
            #expect(quarters.first?.voice != triplets.first?.voice)
            #expect(left[bar].filter { $0.end - $0.tick == 240 }.count == 8)
        }
        let displaced = try #require(right[24].first { $0.rhythm.tuplet == 3 })
        #expect(displaced.tick == midi.measures[24].start)
        #expect(displaced.heads.first?.on == displaced.tick + 13)
        for bar in 140...145 {
            let held = try #require(right[bar].first { $0.rhythm.denominator == 1 })
            #expect(held.heads.allSatisfy { $0.incoming && $0.outgoing })
        }
        for bar in 153...156 {
            let held = [right[bar][0], left[bar][0]]
            #expect(held.flatMap(\.heads).count == 88)
            #expect(held.allSatisfy { $0.rhythm.denominator == (bar == 156 ? 2 : 1) })
            #expect(held.flatMap(\.heads).allSatisfy { $0.incoming == (bar > 153) && $0.outgoing == (bar < 156) })
        }
    }

    @Test func aTupletRequiresASequenceOfAttacks() throws {
        var values = [(0, 384, 60), (480, 864, 62)]
        for i in 0..<5 {
            let start = 960 + i * 96
            values.append((start, start + 88, 64 + i))
        }
        let midi = try song(values)
        let notes = Notation(song: midi, options: ScoreOptions()).staff(0, upper: true).filter { !$0.rest }
        #expect(notes.count == 7)
        #expect(notes.prefix(2).allSatisfy { $0.rhythm.denominator == 4 && $0.rhythm.tuplet == 0 })
        #expect(notes.suffix(5).allSatisfy { $0.rhythm.denominator == 16 && $0.rhythm.tuplet == 5 })
        let straight = Notation(song: midi, options: ScoreOptions(grid: 16)).staff(0, upper: true)
        #expect(straight.allSatisfy { $0.rhythm.tuplet == 0 })
    }

    @Test func tripletsAtLowerTickResolution() throws {
        let midi = try song([(0, 28, 60), (32, 60, 62), (64, 92, 64)], ppq: 96)
        let notes = Notation(song: midi, options: ScoreOptions()).staff(0, upper: true).filter { !$0.rest }
        #expect(notes.count == 3)
        #expect(notes.allSatisfy { $0.rhythm.tuplet == 3 && $0.end - $0.tick == 32 })
    }

    // Count distinct strokes in the blank space beyond the outer notes.
    // Sample between attacks, where a flag alone cannot reach.
    private func beamLayers(_ image: SystemImage, at tick: Double, upper: Bool = true) throws -> Int {
        let heads = image.heads.map(\.y)
        let edge = try #require(upper ? heads.min() : heads.max())
        let rows = upper ? 0..<Int((edge - 1) * image.scale) : Int((edge + 1) * image.scale)..<image.key.height
        let x = Int(image.cursor(tick) * image.scale)
        var layers = 0
        var ink = false
        for y in rows {
            let dark = image.pixels[4 * (y * image.key.width + x)] < 128
            if dark && !ink { layers += 1 }
            ink = dark
        }
        return layers
    }

    @Test func detachedShortNotesBeamOverASustainedPartWithoutExtendingHighlights() throws {
        // The extra chord at 480 would otherwise take the short line's voice.
        let midi = try song(
            [(0, 3840, 60), (480, 720, 72)], ppq: 960,
            additionalTracks: [[(0, 15, 96), (480, 495, 96), (960, 990, 96), (1440, 1470, 96)]])
        let image = try page(midi, ScoreOptions(bars: 2, annotate: false))
        #expect(try beamLayers(image, at: 240) == 6)
        #expect(try beamLayers(image, at: 720) == 0)
        #expect(try beamLayers(image, at: 1200) == 5)
        #expect(active(image, 14).count == 2)
        #expect(active(image, 15).count == 1)
        #expect(active(image, 480).count == 3)
        #expect(active(image, 495).count == 2)
    }

    @Test func printedRestsKeyChangesAndDifferentLinesBreakDetachedBeams() throws {
        let run: [Event] = [(0, 15, 96), (480, 495, 96)]
        let options = ScoreOptions(bars: 2, annotate: false)
        let gap = try song(run, ppq: 960)
        let staff = Notation(song: gap, options: options).staff(0, upper: true)
        #expect(staff.contains { $0.rest && $0.end == 480 })
        #expect(try beamLayers(page(gap, options), at: 240) == 0)
        let split = try song([(0, 3840, 60)], ppq: 960, additionalTracks: [[run[0]], [run[1]]])
        #expect(try beamLayers(page(split, options), at: 240) == 0)
        let change = try song([(0, 3840, 60)], keys: [0: 0, 240: 1], ppq: 960, additionalTracks: [run])
        var signed = options
        signed.useKeySignatures = true
        #expect(try beamLayers(page(change, options), at: 240) == 6)
        #expect(try beamLayers(page(change, signed), at: 240) == 0)
    }

    @Test func simultaneousShortAttacksShareAStemButKeepBothReleases() throws {
        let midi = try song(
            [(0, 3840, 60)], ppq: 960,
            additionalTracks: [[(0, 15, 96), (240, 255, 96), (240, 295, 100), (480, 495, 96)]])
        let options = ScoreOptions(bars: 2, annotate: false)
        let staff = Notation(song: midi, options: options).staff(0, upper: true)
        let chord = try #require(staff.first { $0.tick == 240 })
        #expect(chord.heads.map(\.off) == [255, 295])
        #expect(chord.rhythm.beams == 4)
        let image = try page(midi, options)
        #expect(try beamLayers(image, at: 120) == 4)
        #expect(try beamLayers(image, at: 360) == 4)
        #expect(active(image, 255).count == 2)
        #expect(active(image, 295).count == 1)
    }

    @Test(arguments: [true, false])
    func detachedOuterPulsesBeamInPairsInCommonTime(upper: Bool) throws {
        let pitch = upper ? 96 : 24
        let pulses: [Event] = (0..<4).map { ($0 * 960, $0 * 960 + 30, pitch) }
        let midi = try song([(0, 3840, upper ? 60 : 52)], ppq: 960, additionalTracks: [pulses])
        let image = try page(midi, ScoreOptions(bars: 2, annotate: false))
        #expect(try beamLayers(image, at: 480, upper: upper) == 5)
        #expect(try beamLayers(image, at: 1440, upper: upper) == 0)
        #expect(try beamLayers(image, at: 2400, upper: upper) == 5)
    }

    @Test func shortBassBlocksLeaveRestsAndLowRunsBeamUp() throws {
        let pitches = [26, 29, 33, 38, 41, 45, 50, 53, 57]
        var values = [Event]()
        for tick in [0, 480] {
            for pitch in pitches {
                values.append((tick, tick + (pitch.isMultiple(of: 2) ? 120 : 240), pitch))
            }
        }
        for tick in [1440, 1680] {
            for pitch in [24, 31, 36, 43, 48, 55] { values.append((tick, tick + 120, pitch)) }
            values.append((tick + 120, tick + 240, 24))
        }
        let midi = try song(values)
        let left = Notation(song: midi, options: ScoreOptions()).staff(0, upper: false)
        #expect(left.map(\.tick) == [0, 240, 480, 720, 960, 1440, 1560, 1680, 1800])
        #expect(left.filter(\.rest).map(\.tick) == [240, 720, 960])
        #expect(left.prefix(4).allSatisfy { $0.rhythm.denominator == 8 })
        #expect(left.suffix(4).allSatisfy { $0.rhythm.denominator == 16 })
        let image = try page(midi, ScoreOptions(bars: 2))
        func ink(x: Double, y: Double) -> Bool {
            let col = Int(x * image.scale)
            let row = Int(y * image.scale)
            return (-2...2).contains { dx in image.pixels[4 * (row * image.key.width + col + dx)] < 128 }
        }
        let bottom = try #require(image.heads.filter { $0.on == 0 }.map(\.y).max())
        let top = try #require(image.heads.filter { $0.on == 1440 }.map(\.y).min())
        #expect(ink(x: image.cursor(0) - 0.53, y: bottom + 2.5))
        #expect(ink(x: image.cursor(1440) + 0.53, y: top - 2.5))
    }

    @Test func tripletVoiceSurvivesTrackChangesOverlapsAndTheStaffSplit() throws {
        let midi = try song(
            [(0, 141, 65), (0, 480, 62), (480, 960, 62), (960, 1092, 65), (1440, 1572, 62)],
            additionalTracks: [
                [
                    (160, 320, 65), (320, 480, 69), (480, 1892, 74), (640, 1882, 77), (800, 960, 81),
                    (1120, 1400, 65), (1280, 1440, 69), (1600, 1760, 62), (1760, 1920, 57),
                ],
                [(0, 610, 77), (0, 1918, 86)],
                [(0, 192, 89), (240, 480, 91)],
            ])
        let score = Notation(song: midi, options: ScoreOptions())
        let right = score.staff(0, upper: true)
        let run = right.filter { $0.rhythm.tuplet == 3 }
        let last = try #require(score.staff(0, upper: false).last)
        #expect((run + [last]).map(\.tick) == Array(stride(from: 0, to: 1920, by: 160)))
        #expect((run + [last]).allSatisfy { $0.rhythm.denominator == 8 && $0.end == $0.tick + 160 })
        #expect(last.rhythm.tuplet == 3 && Set(run.map(\.voice)).count == 1)
        #expect(right.allSatisfy { $0.rhythm.denominator != 16 })
        #expect(right.filter { $0.rhythm.tuplet == 0 && $0.rhythm.denominator == 8 }.map(\.tick) == [0, 240])
        #expect(right.contains { $0.rhythm.denominator == 1 && $0.heads.first?.off == 1918 })
        let secondBeat = try #require(run.first { $0.tick == 480 })
        #expect(secondBeat.heads.map(\.off) == [1892, 610])
        #expect(secondBeat.heads.map(\.incoming) == [false, true])
        let image = try page(midi)
        let tied = try #require(image.heads.first { $0.on == 480 && $0.off == 610 })
        #expect(tied.value == 8)
        #expect(!active(image, 620).contains { $0.y == tied.y })
        #expect(active(image, 640).contains { $0.y == tied.y })
        let straight = Notation(song: midi, options: ScoreOptions(grid: 16))
        #expect(straight.staff(0, upper: true).allSatisfy { $0.rhythm.tuplet == 0 })
    }

    @Test func aTrueSixteenthStaysSeparateFromAnOverlappingTriplet() throws {
        let midi = try song(
            [(0, 600, 77)], additionalTracks: [[(480, 640, 74), (640, 800, 77), (800, 960, 81)]])
        let staff = Notation(song: midi, options: ScoreOptions()).staff(0, upper: true)
        let tie = try #require(staff.first { $0.heads.contains(where: \.incoming) })
        #expect(tie.tick == 480 && tie.end == 600 && tie.rhythm.denominator == 16)
        #expect(staff.filter { $0.rhythm.tuplet == 3 }.count == 3)
    }

    @Test func simultaneousHandsDoNotBorrowEachOthersSubdivision() throws {
        let midi = try song([(0, 120, 43), (0, 160, 72), (160, 320, 74), (320, 480, 76)])
        let score = Notation(song: midi, options: ScoreOptions())
        let bass = try #require(score.staff(0, upper: false).first)
        #expect(bass.rhythm.denominator == 16 && bass.rhythm.tuplet == 0)
        #expect(score.staff(0, upper: true).filter { $0.rhythm.tuplet == 3 }.count == 3)
    }

    @Test func interleavedSixteenthsDoNotStretchAcrossBassEighths() throws {
        let bass: [Event] = (0..<8).map { ($0 * 240, $0 * 240 + 240, $0.isMultiple(of: 2) ? 31 : 43) }
        let high: [Event] = (0..<4).map { ($0 * 480, $0 * 480 + 384, 55) }
        let offbeats: [Event] = (0..<4).map { ($0 * 240 + 120, $0 * 240 + 240, 57) }
        let midi = try song(bass, additionalTracks: [high, offbeats])
        let staff = Notation(song: midi, options: ScoreOptions()).staff(0, upper: false)
        #expect(staff.filter { $0.rhythm.denominator == 16 }.map(\.tick) == [120, 360, 600, 840])
        #expect(staff.filter { $0.rhythm.denominator == 8 }.map(\.tick) == bass.map(\.tick))
        #expect(staff.filter { $0.rhythm.denominator == 4 }.map(\.tick) == high.map(\.tick))
        #expect(staff.count == 16)
    }

    @Test(arguments: [96, 480, 960])
    func articulatedRunsCanHandOffToAnotherTrackWithoutChangingTheSound(ppq: Int) throws {
        let slot = ppq / 2, gate = ppq / 3
        // The first handoff precedes the pair that establishes this line's articulation.
        let notes = [0, 2, 3].map { ($0 * slot, $0 * slot + gate, 72) }
        let midi = try song(notes, ppq: ppq, additionalTracks: [[(slot, 2 * slot, 67), (4 * slot, 5 * slot, 69)]])
        let staff = Notation(song: midi, options: ScoreOptions()).staff(0, upper: true)
        let run = staff.prefix { $0.tick < 5 * slot }
        #expect(run.count == 5)
        #expect(run.allSatisfy { !$0.rest && $0.rhythm.denominator == 8 && $0.rhythm.dots == 0 })
        #expect(run.flatMap(\.heads).map(\.off) == [gate, 2 * slot, 2 * slot + gate, 3 * slot + gate, 5 * slot])
        let image = try page(midi)
        #expect(active(image, Double(gate - 1)).count == 1)
        #expect(active(image, Double(gate)).isEmpty)
        #expect(active(image, Double(slot)).count == 1)
        let manual = Notation(song: midi, options: ScoreOptions(grid: 32)).staff(0, upper: true)
        #expect(manual.contains { $0.rest && $0.end == slot })
    }

    @Test func articulatedSixteenthChordsKeepTheirIndividualReleases() throws {
        let midi = try song(
            [(0, 95, 40), (0, 98, 44), (120, 215, 42), (120, 218, 46)],
            additionalTracks: [[(240, 360, 48)]])
        let staff = Notation(song: midi, options: ScoreOptions()).staff(0, upper: false)
        #expect(staff[1].tick == 120 && staff[1].end == 240)
        #expect(staff[1].rhythm.denominator == 16 && staff[1].rhythm.dots == 0)
        #expect(staff[1].heads.map(\.off) == [215, 218])
    }

    @Test func crossTrackArticulationRequiresLocalEvidenceAndPreservesExactRests() throws {
        for gate in [120, 121, 180, 210] {
            let midi = try song(
                [(0, gate, 72), (240, 240 + gate, 74)], additionalTracks: [[(480, 720, 69)]])
            let staff = Notation(song: midi, options: ScoreOptions()).staff(0, upper: true)
            #expect(staff.contains { $0.rest && $0.tick == 240 + (gate == 121 ? 120 : gate) && $0.end == 480 })
        }
        let dotted = try song([(0, 45, 74), (60, 105, 72)], additionalTracks: [[(120, 180, 69)]])
        let fine = Notation(song: dotted, options: ScoreOptions()).staff(0, upper: true)
        #expect(fine.contains { $0.rest && $0.tick == 105 && $0.end == 120 })
        let midi = try song(
            [(0, 160, 72), (480, 640, 74), (720, 880, 75)],
            additionalTracks: [[(240, 480, 48), (1080, 1200, 69)]])
        let staff = Notation(song: midi, options: ScoreOptions()).staff(0, upper: true)
        #expect(staff.contains { $0.rest && $0.end == 480 })
        #expect(staff.contains { $0.rest && $0.end == 1080 })
        let isolated = try song([(0, 160, 72)], additionalTracks: [[(240, 480, 67), (480, 640, 69), (720, 880, 71)]])
        let single = Notation(song: isolated, options: ScoreOptions()).staff(0, upper: true)
        #expect(single.contains { $0.rest && $0.end == 240 })
    }

    @Test func threeTracksCanShareATripletWithoutAbsorbingStraightNotes() throws {
        let midi = try song(
            [(0, 144, 38), (0, 144, 42), (480, 960, 38)],
            additionalTracks: [[(160, 304, 40)], [(320, 464, 41)], [(0, 240, 52), (240, 360, 53)], [(0, 120, 48)]])
        let staff = Notation(song: midi, options: ScoreOptions()).staff(0, upper: false)
        let triplet = staff.filter { $0.rhythm.tuplet == 3 }
        #expect(triplet.map(\.tick) == [0, 160, 320])
        #expect(triplet.map(\.end) == [160, 320, 480])
        #expect(triplet.flatMap(\.heads).map(\.off) == [144, 144, 304, 464])
        #expect(Set(triplet.map(\.voice)).count == 1)
        #expect(!staff.contains { $0.rest && $0.tick < 480 })
        #expect(staff.contains { $0.rhythm.tuplet == 0 && $0.tick == 0 && $0.end == 240 })
        #expect(staff.contains { $0.rhythm.tuplet == 0 && $0.tick == 0 && $0.end == 120 })
        let manual = Notation(song: midi, options: ScoreOptions(grid: 32)).staff(0, upper: false)
        #expect(manual.allSatisfy { $0.rhythm.tuplet == 0 })
    }

    @Test func incompleteOrStraightInterleavedAttacksDoNotMakeATriplet() throws {
        for length in [0, 120] {
            let middle: [Event] = length == 0 ? [] : [(160, 160 + length, 67)]
            let midi = try song([(0, 144, 60)], additionalTracks: [middle, [(320, 464, 64)]])
            let staff = Notation(song: midi, options: ScoreOptions()).staff(0, upper: true)
            #expect(staff.allSatisfy { $0.rhythm.tuplet == 0 })
            #expect(staff.contains { $0.rest && $0.end == 320 })
        }
    }

    @Test func tinyReleaseOverlapKeepsItsGateWithoutPrintingATie() throws {
        let midi = try song([(1441, 1921, 60), (1920, 2400, 64)])
        let score = Notation(song: midi, options: ScoreOptions())
        let attack = try #require(score.staff(0, upper: true).last)
        #expect(attack.tick == 1440 && attack.end == 1920)
        #expect(attack.heads.first?.outgoing == false)
        #expect(attack.heads.first?.on == 1441 && attack.heads.first?.off == 1921)
        #expect(score.staff(1, upper: true).flatMap(\.heads).count == 1)
        let image = try page(midi)
        #expect(active(image, 1920).count == 2)
        #expect(active(image, 1921).count == 1)
    }

    @Test func denseSystemRetainsEveryAttackTimeAndSupportsBackwardSeeks() throws {
        let midi = try TestSongs.dense()
        let image = try page(midi)
        let start = midi.measures[0].start
        let end = midi.measures[5].end
        #expect(midi.extent == 0...127)
        let attacks = Set(image.heads.map(\.on))
        #expect(image.heads.count > 90_000)
        #expect(midi.notes.allSatisfy { $0.tick < start || $0.tick >= end || attacks.contains($0.tick) })
        #expect(!image.pixels.prefix(image.key.width * 4).contains { $0 < 80 })
        #expect(!image.pixels.suffix(image.key.width * 4).contains { $0 < 80 })
        for at in [end, end - 1, start, (start + end) / 2, start + 1] {
            let expected = image.heads.filter { $0.on <= at && at < $0.off }
            #expect(active(image, Double(at)).map(\.x) == expected.map(\.x))
        }
    }

    @Test func spellingsAndChanges() throws {
        #expect(Pitch.spell(61, key: -5, upper: true) == Pitch(step: 29, alteration: -1))
        #expect(Pitch.spell(59, key: -7, upper: false) == Pitch(step: 28, alteration: -1))
        #expect(Pitch.spell(65, key: 6, upper: true) == Pitch(step: 30, alteration: 1))
        let midi = try song(
            [
                (0, 240, 66), (480, 720, 66), (720, 960, 65), (960, 1200, 66),
                (1200, 1440, 78), (1920, 2160, 66),
            ], keys: [0: 0, 400: 1])
        let plain = Notation(song: midi, options: ScoreOptions())
        #expect(plain.staff(0, upper: true).flatMap(\.heads).map(\.accidental) == [1, nil, 0, 1, 1])
        #expect(plain.staff(1, upper: true).first?.heads.first?.accidental == 1)
        let options = ScoreOptions(keySignatures: true)
        let notation = Notation(song: midi, options: options)
        #expect(notation.staff(0, upper: true).flatMap(\.heads).map(\.accidental) == [1, nil, 0, 1, nil])
        #expect(notation.staff(1, upper: true).first?.heads.first?.accidental == nil)
        let image = try page(midi, options)
        let before = try #require(active(image, 0).first)
        let after = try #require(active(image, 480).first)
        let change = image.cursor(400)
        #expect(before.x < change && change < after.x)
        let jump = try #require(image.anchors.first { $0.tick == 400 }).jump
        #expect(jump > image.axis.gap)
        #expect(abs((change - jump - before.x) / (after.x - jump - before.x) - 400.0 / 480.0) < 0.000001)
    }

    @Test func onlyPrintedKeyChangesAffectQuantizationAndAccidentalState() throws {
        let midi = try song([(0, 200, 66), (402, 560, 66), (960, 1200, 66)], keys: [0: 0, 400: 1, 650: 0])
        let plain = Notation(song: midi, options: ScoreOptions(grid: 16))
        let signed = Notation(song: midi, options: ScoreOptions(grid: 16, keySignatures: true))
        let hidden = plain.staff(0, upper: true).filter { !$0.rest }
        let visible = signed.staff(0, upper: true).filter { !$0.rest }
        #expect(hidden.map(\.tick) == [0, 360, 960])
        #expect(visible.map(\.tick) == [0, 400, 960])
        #expect(hidden.flatMap(\.heads).map(\.accidental) == [1, nil, nil])
        #expect(visible.flatMap(\.heads).map(\.accidental) == [1, nil, 1])
    }

    @Test func quantizationKeepsSeparateGatesAndCollapsesOnlyDuplicateInk() throws {
        let midi = try song([(1, 11, 60), (1, 11, 60), (26, 38, 60), (27, 50, 64), (1918, 1920, 61)])
        let options = ScoreOptions(grid: 16)
        let chords = Notation(song: midi, options: options).staff(0, upper: true).filter { !$0.rest }
        #expect(chords.map(\.tick) == [0, 1800])
        #expect(chords[0].heads.count == 2)
        let image = try page(midi, options)
        #expect(active(image, 0).isEmpty)
        #expect(active(image, 1).count == 1)
        #expect(active(image, 11).isEmpty)
        #expect(active(image, 26).count == 1)
        #expect(active(image, 30).count == 2)
        #expect(active(image, 38).count == 1)
        #expect(active(image, 50).isEmpty)
        #expect(active(image, 1919).count == 1)
    }

    @Test func tiesAcrossMeasuresMoveTheHighlightExactlyOnce() throws {
        let midi = try song([(1680, 2160, 61), (2400, 2640, 61)])
        let notation = Notation(song: midi, options: ScoreOptions())
        let a = try #require(notation.staff(0, upper: true).flatMap(\.heads).last)
        let b = notation.staff(1, upper: true).flatMap(\.heads)
        #expect(a.accidental == 1 && a.outgoing && a.off == 1920)
        #expect(b[0].incoming && b[0].accidental == nil && b[0].on == 1920)
        #expect(b[1].accidental == 1)
        let image = try page(midi)
        let before = active(image, 1919.9)
        let after = active(image, 1920)
        #expect(before.count == 1 && after.count == 1)
        #expect(before[0].x < after[0].x)
        #expect(abs(after[0].x - image.cursor(1920)) < 0.001)
    }

    @Test func legatoGateGapDoesNotPrintTinyTies() throws {
        let midi = try song([(0, 911, 72), (960, 1415, 74)])
        let first = try #require(Notation(song: midi, options: ScoreOptions()).staff(0, upper: true).first)
        #expect(first.end == 960 && first.rhythm.denominator == 2)
        #expect(first.heads.first?.off == 911)
    }

    @Test func voicesRestsAndTuplets() throws {
        let midi = try song([
            (0, 720, 72), (0, 120, 60), (120, 180, 62),
            (960, 1120, 64), (1120, 1280, 65), (1280, 1440, 66), (1920, 3120, 60),
        ])
        let notation = Notation(song: midi, options: ScoreOptions())
        let chords = notation.staff(0, upper: true).filter { !$0.rest }
        #expect(chords[0].rhythm.dots == 1 && chords[0].rhythm.denominator == 4)
        #expect(chords[0].voice != chords[1].voice)
        #expect(chords[2].rhythm.beams == 3)
        #expect(chords.suffix(3).allSatisfy { $0.rhythm.denominator == 8 && $0.rhythm.tuplet == 3 })
        let tied = notation.staff(1, upper: true).filter { !$0.rest }
        #expect(tied.map { $0.rhythm.denominator } == [2, 8])
        #expect(tied.allSatisfy { $0.rhythm.tuplet == 0 })
        #expect(notation.staff(1, upper: false).first?.wholeRest == true)
    }
}
