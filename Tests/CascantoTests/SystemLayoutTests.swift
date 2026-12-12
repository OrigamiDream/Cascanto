import Foundation
import Testing

@testable import Cascanto

struct SystemLayoutTests {
    @Test func referenceTurnsKeepOneMeasureInView() throws {
        let song = try TestSongs.score()
        let stage = Stage(width: 1920, height: 1200, divider: 0.52)
        let options = ScoreOptions()
        let starts = (0...31).map { $0 * 5 }
        var current = stage.key(song: song, tick: 0, options: options)
        for first in starts {
            let t = song.measures[first].start
            let key = stage.key(song: song, tick: t, options: options)
            #expect(key.first == first && key == current)
            if t > 0 {
                let prior = stage.key(song: song, tick: t - 1, options: options)
                #expect(prior.first + options.bars - 1 == key.first)
                #expect(prior.next() == key)
            }
            current = current.next()
        }
        let compact = ScoreOptions(bars: 4, skipLead: true)
        #expect(stage.key(song: song, tick: 0, options: compact).first == 1)
        #expect(stage.key(song: song, tick: song.measures[4].start, options: compact).first == 4)
    }

    @Test func everySystemFitsAndFinalChordKeepsItsGrid() throws {
        let song = try TestSongs.score()
        let stage = Stage(width: 1920, height: 1200, divider: 0.52)
        let options = ScoreOptions()
        let engraver = Engraver()
        var key = stage.key(song: song, tick: 0, options: options)
        var pages = 0
        while key.first < song.measures.count {
            let page = try engraver.render(song: song, key: key)
            let width = Double(key.width) / page.scale
            #expect(zip(page.anchors, page.anchors.dropFirst()).allSatisfy { $0.tick < $1.tick && $0.x < $1.x })
            #expect(
                page.heads.allSatisfy {
                    $0.on < $0.off && $0.x > 0 && $0.x < width && $0.y > 0 && $0.y * page.scale < Double(key.height)
                })
            let first = Double(song.measures[key.first].start)
            let step = page.cursor(first + 1) - page.cursor(first)
            let gap = page.axis.gap
            #expect(gap > 0)
            for i in key.first..<min(key.first + options.bars, song.measures.count) {
                let start = Double(song.measures[i].start)
                let stop = Double(song.measures[i].end)
                let startX = page.cursor(start)
                let samples = stride(from: start, to: stop, by: 7.125)
                #expect(samples.allSatisfy { abs(page.cursor($0) - startX - ($0 - start) * step) < 1e-9 })
                if i != key.first {
                    #expect(abs(startX - page.cursor(start - 0.001) - gap - step * 0.001) < 1e-9)
                }
            }
            #expect(page.heads.allSatisfy { abs($0.x - page.cursor(Double($0.on))) < 1e-9 })
            if key.first == 155 {
                let x = page.cursor(Double(song.measures[156].start)) / width
                #expect((0.20...0.28).contains(x))
                #expect(page.anchors.last!.x / width < 0.42)
                var count = 0
                page.visitActive(at: Double(song.measures[156].start)) { _ in count += 1 }
                #expect(count == 88)
            }
            key = key.next()
            pages += 1
        }
        #expect(pages == 32)
    }

    @Test func rhythmAndAccidentalsCannotBendTime() throws {
        // Triplets, a very late attack, a chromatic cluster, two meters,
        // a signature change and a long rest on the same sheet.
        var notes = [Note]()
        for (tick, pitches) in [
            (13, [65]), (173, [66]), (333, [68]), (480, Array(21...108)), (1919, [71]), (3001, [57]),
        ] {
            for pitch in pitches {
                notes.append(Note(tick: tick, off: tick + 100, pitch: pitch, track: 0, channel: 0, velocity: 100))
            }
        }
        let song = try Song(
            id: UUID(), ppq: 480, tracks: 1, notes: notes, tempos: [0: 500000],
            meters: [0: Meter(), 1920: Meter(count: 3, unit: 4)], keys: [0: 0, 476: 4], markers: [], controls: [])
        for grid in [0, 16, 64, 256] {
            let key = SystemKey(
                id: song.id, first: 0, width: 1920, height: 624, options: ScoreOptions(grid: grid, keySignatures: true))
            let page = try Engraver().render(song: song, key: key)
            let origin = page.cursor(0)
            let delta = page.cursor(8) - origin
            let positions = (0...419).map { page.cursor(song.map.tick(Double($0) / 120)) }
            for i in 1..<positions.count {
                let jump = i == 240 ? page.axis.gap : 0
                #expect(abs(positions[i] - positions[i - 1] - delta - jump) < 1e-9)
            }
            let attacks = Set(page.heads.map(\.on))
            #expect(notes.allSatisfy { attacks.contains($0.tick) })
            #expect(
                page.heads.allSatisfy {
                    abs($0.x - origin - Double($0.on) / 8 * delta - ($0.on >= 1920 ? page.axis.gap : 0)) < 1e-9
                })
        }
    }

    @Test func sustainedChordUsesConnectedArcsAcrossTheBar() throws {
        let song = try TestSongs.score()
        let key = SystemKey(id: song.id, first: 140, width: 1920, height: 624, options: ScoreOptions())
        let page = try Engraver().render(song: song, key: key)
        // The arc from 142 to 143 must pass a few pixels before the barline
        // without returning to the head baseline there. This catches two
        // separately drawn, truncated ties that merely touch the same rule.
        let tick = song.measures[142].start
        let head = try #require(page.heads.filter { $0.on == tick }.min { $0.y < $1.y })
        let scale = page.scale
        let row = Int(head.y * scale)
        let x = Int((head.x - page.axis.leading) * scale)
        func hasInk(_ column: Int) -> Bool {
            let start = row - Int(2.3 * scale)
            let end = row - Int(0.55 * scale)
            return (start...end).contains { page.pixels[4 * ($0 * key.width + column)] < 180 }
        }
        let range = (x - Int(0.7 * scale))...(x + Int(0.7 * scale))
        #expect(range.allSatisfy(hasInk))
    }
}
