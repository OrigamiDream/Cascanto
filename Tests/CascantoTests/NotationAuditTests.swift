import Foundation
import Testing

@testable import Cascanto

struct NotationAuditTests {
    private struct Endpoint: Hashable {
        let tick: Int
        let upper: Bool
        let pitch: Pitch
    }

    private func midiPitch(_ p: Pitch) -> Int {
        let letter = (p.step % 7 + 7) % 7
        return ((p.step - letter) / 7 + 1) * 12 + [0, 2, 4, 5, 7, 9, 11][letter] + p.alteration
    }

    @Test(arguments: [false, true])
    func everySoundingIntervalAndTieSurvivesTranscription(keySignatures: Bool) throws {
        let midi = try TestSongs.score()
        let score = Notation(song: midi, options: ScoreOptions(keySignatures: keySignatures))
        // Several tracks can sound the same pitch at once. Compare the union
        // of their half-open intervals, including gaps between repeated attacks.
        var expected = [Int: RangeSet<Int>]()
        for n in midi.notes {
            expected[n.pitch, default: RangeSet()].insert(contentsOf: n.tick..<n.off)
        }

        var written = [Int: RangeSet<Int>]()
        var balance = [Endpoint: Int]()
        var ties = 0
        for bar in midi.measures.indices {
            for upper in [true, false] {
                for chord in score.staff(bar, upper: upper) {
                    for head in chord.heads {
                        let pitch = midiPitch(head.pitch)
                        written[pitch, default: RangeSet()].insert(contentsOf: head.on..<head.off)
                        for gate in head.extraGates {
                            written[pitch, default: RangeSet()].insert(contentsOf: gate)
                        }
                        if head.outgoing {
                            ties += 1
                            balance[Endpoint(tick: chord.end, upper: upper, pitch: head.pitch), default: 0] += 1
                        }
                        if head.incoming {
                            balance[Endpoint(tick: chord.tick, upper: upper, pitch: head.pitch), default: 0] -= 1
                        }
                    }
                }
            }
        }
        #expect(expected.count == 88)
        #expect(Set(written.keys) == Set(expected.keys))
        for pitch in expected.keys {
            #expect(written[pitch] == expected[pitch], "MIDI pitch \(pitch)")
        }
        #expect(ties >= 88 * 3)
        let unmatched = balance.filter { $0.value != 0 }
        #expect(unmatched.isEmpty)
    }

    @Test func defaultSpellingContinuesAcrossKeyChanges() throws {
        let midi = try TestSongs.score()
        let score = Notation(song: midi, options: ScoreOptions())
        let start = midi.measures[113].start
        let treble = score.staff(113, upper: true).filter { $0.tick == start }.flatMap(\.heads)
        let bass = score.staff(113, upper: false).filter { $0.tick == start }.flatMap(\.heads)
        #expect(midi.key(start) != 0)
        #expect(treble.map { midiPitch($0.pitch) }.sorted() == [63, 66, 70, 82])
        #expect(treble.allSatisfy { $0.pitch.alteration == 1 && $0.accidental == 1 })
        #expect(bass.allSatisfy { $0.pitch.alteration <= 0 })
        #expect(bass.filter { $0.accidental == -1 }.count == 3)
    }

    @Test func chromaticClusterRepeatsItsAccidentalFanAcrossTies() throws {
        let score = Notation(song: try TestSongs.score(), options: ScoreOptions())
        for bar in 153...156 {
            for upper in [true, false] {
                let chord = try #require(score.staff(bar, upper: upper).first)
                let signs = chord.heads.filter { $0.accidental != nil }
                let count = upper ? 20 : 16
                #expect(signs.count == count)
                #expect(chord.accidentalFan)
                #expect(signs.filter { $0.accidental == (upper ? 1 : -1) }.count == count)
                #expect(signs.map(\.column) == (0..<count).map { min($0, count - $0) })
                #expect(chord.columns == count / 2 + 1)
            }
        }
    }
}
