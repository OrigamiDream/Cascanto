import Foundation
import Testing

@testable import Cascanto

struct ScoreTests {
    private func song(_ values: [(tick: Int, off: Int, pitch: Int)], keys: [Int: Int] = [0: 0], ppq: Int = 480) throws
        -> Song
    {
        let notes = values.map {
            Note(tick: $0.tick, off: $0.off, pitch: $0.pitch, track: 0, channel: 0, velocity: 100)
        }
        return try Song(
            id: UUID(), ppq: ppq, tracks: 1, notes: notes, tempos: [0: 500000],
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
