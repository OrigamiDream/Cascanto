import Foundation
import Testing

@testable import Cascanto

struct SystemLayoutTests {
    @Test func pianoBraceAndLastBarlineHaveMatchingMargins() throws {
        let song = try StandardMIDI().decode(Example.daybreak.file)
        for (width, height) in [(960, 540), (2716, 720)] {
            let key = SystemKey(id: song.id, first: 0, width: width, height: height, options: ScoreOptions(bars: 5))
            let page = try Engraver().render(song: song, key: key)
            func hasInk(_ column: Int) -> Bool {
                (0..<height).contains { page.pixels[4 * ($0 * width + column)] < 200 }
            }
            let left = try #require((0..<width).first(where: hasInk))
            // Between the two staves, the last ink is the barline even on a continuing page.
            let right = try #require((0..<width).last { page.pixels[4 * (height / 2 * width + $0)] < 200 })
            let margin = Double(width) * 0.01
            #expect(abs(Double(left) - margin) < 3)
            #expect(abs(Double(width - 1 - right) - margin) < 3)
            #expect(abs(page.cursor(Double(song.measures[4].end)) * page.scale - (Double(width) - margin)) < 1e-9)
        }
    }

    @Test func staffLinesReachTheEdgeEvenPastTheFinalDoubleBarline() throws {
        let daybreak = try StandardMIDI().decode(Example.daybreak.file)
        let bar = """
            <Measure><voice><Chord><durationType>whole</durationType>
            <Note><pitch>60</pitch></Note></Chord></voice></Measure>
            """
        let xml = "<museScore version=\"4.70\"><Score><Staff>\(bar)\(bar)\(bar)</Staff></Score></museScore>"
        let written = try SongDecoder().decode(SongFile(name: "Staff", data: Data(xml.utf8), format: .mscx))
        for (song, lines) in [(daybreak, 10), (written, 5)] {
            for first in [0, song.measures.count - 2, song.measures.count - 1] {
                let key = SystemKey(id: song.id, first: first, width: 1200, height: 400, options: ScoreOptions(bars: 2))
                let page = try Engraver().render(song: song, key: key)
                func crossings(at x: Int) -> Int {
                    func ink(_ row: Int) -> Bool { page.pixels[4 * (row * key.width + x)] < 200 }
                    return (1..<key.height).filter { ink($0) && !ink($0 - 1) }.count
                }
                #expect(crossings(at: key.width - 1) == lines)
                if first + key.options.bars >= song.measures.count {
                    let final = try #require(song.measures.last)
                    let end = page.cursor(Double(final.end)) * page.scale
                    #expect(crossings(at: Int(end)) == 1)
                    // The remaining space contains only staff lines, with no extra measures.
                    #expect(((Int(end) + 5)..<key.width).allSatisfy { crossings(at: $0) == lines })
                }
            }
        }
    }

    @Test func referenceTurnsKeepOneMeasureInView() throws {
        let song = try TestSongs.score()
        let stage = Stage(width: 1920, height: 1200, divider: 0.52)
        let options = ScoreOptions()
        let starts = (0...31).map { $0 * 5 }
        var current = try #require(stage.key(song: song, tick: 0, options: options))
        for first in starts {
            let t = song.measures[first].start
            let key = try #require(stage.key(song: song, tick: t, options: options))
            #expect(key.first == first && key == current)
            if t > 0 {
                let prior = try #require(stage.key(song: song, tick: t - 1, options: options))
                #expect(prior.first + options.bars - 1 == key.first)
                #expect(prior.next() == key)
            }
            current = current.next()
        }
        let compact = ScoreOptions(bars: 4, skipLead: true)
        #expect(stage.key(song: song, tick: 0, options: compact)?.first == 1)
        #expect(stage.key(song: song, tick: song.measures[4].start, options: compact)?.first == 4)
    }

    @Test func everySystemFitsAndFinalChordKeepsItsGrid() throws {
        let song = try TestSongs.score()
        let stage = Stage(width: 1920, height: 1200, divider: 0.52)
        let options = ScoreOptions()
        let engraver = Engraver()
        var key = try #require(stage.key(song: song, tick: 0, options: options))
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

    @Test func keyCancellationAndNewSignsPrecedeBothDownbeats() throws {
        // Five flats to two sharps, with notes on both sides of the change.
        let notes = [1919, 1920, 3840].flatMap { tick in
            [48, 72].map { Note(tick: tick, off: tick + 1, pitch: $0, track: 0, channel: 0, velocity: 100) }
        }
        let song = try Song(
            id: UUID(), ppq: 480, tracks: 1, notes: notes, tempos: [0: 500000],
            meters: [0: Meter()], keys: [0: -5, 1920: 2, 3840: 2], markers: [], controls: [])
        for showKeys in [true, false] {
            let key = SystemKey(
                id: song.id, first: 0, width: 1920, height: 624,
                options: ScoreOptions(bars: 4, keySignatures: showKeys))
            let page = try Engraver().render(song: song, key: key)
            let axis = page.axis
            let barline = page.cursor(1919) + axis.unitsPerTick + axis.gap - axis.leading
            let downbeat = page.heads.filter { $0.on == 1920 }
            #expect(downbeat.count == 2)
            #expect(downbeat.allSatisfy { $0.x == page.cursor(1920) })
            let extra = page.cursor(1920) - barline - axis.leading
            if showKeys {
                #expect(extra > 7 * 0.98)
            } else {
                #expect(abs(extra) < 1e-9)
            }
            #expect(abs(page.cursor(3840) - page.cursor(3839) - axis.unitsPerTick - axis.gap) < 1e-9)
            let end = page.cursor(song.map.tick(song.duration))
            #expect(abs(end - axis.barline(at: 5760)) < 1e-9)
            // The partial final page keeps the same grid without printing a fourth measure.
            let right = end + 1920 * axis.unitsPerTick + axis.gap
            #expect(abs(right * page.scale - Double(key.width) * 0.99) < 1e-9)
        }
    }

    @Test func signatureInkIsIndependentOfTiesAndWholeMeasureRests() throws {
        func render(_ events: [(Int, Int, Int)]) throws -> SystemImage {
            let notes = events.map {
                Note(tick: $0.0, off: $0.1, pitch: $0.2, track: 0, channel: 0, velocity: 100)
            }
            let song = try Song(
                id: UUID(), ppq: 480, tracks: 1, notes: notes, tempos: [0: 500000],
                meters: [0: Meter(), 1920: Meter(count: 12, unit: 8)],
                keys: [0: 5, 960: -5, 1920: 2], markers: [], controls: [])
            let key = SystemKey(
                id: song.id, first: 0, width: 1600, height: 624, options: ScoreOptions(bars: 2, keySignatures: true))
            return try Engraver().render(song: song, key: key)
        }
        // The bass is silent during the mid-bar change. The treble crosses
        // the combined key and meter change on a tie.
        let page = try render([(1680, 2400, 76), (1920, 2880, 48)])
        let reference = try render([(0, 480, 48), (2880, 3360, 76)])
        #expect(page.anchors.map(\.tick) == [0, 960, 1920, 4800])
        for tick in [960.0, 1920.0] {
            let start = page.cursor(tick - 1) + page.axis.unitsPerTick + page.axis.gap - page.axis.leading
            let end = page.cursor(tick) - page.axis.leading
            #expect(end - start > 10)
            let x0 = Int(ceil((start + 0.2) * page.scale))
            let x1 = Int(floor(end * page.scale))
            let clear = (0..<page.key.height).allSatisfy { row in
                let offset = row * page.key.width
                let columns = (4 * (offset + x0))..<(4 * (offset + x1))
                return page.pixels[columns] == reference.pixels[columns]
            }
            #expect(clear, "Extra ink in signature at tick \(tick)")
        }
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
            let keyJump = page.cursor(476) - page.cursor(475) - delta / 8
            let meterJump = page.cursor(1920) - page.cursor(1919) - delta / 8
            #expect(keyJump > page.axis.gap + 4 * 0.98)
            #expect(meterJump > page.axis.gap + 1.78)
            let positions = (0...419).map { page.cursor(song.map.tick(Double($0) / 120)) }
            for i in 1..<positions.count {
                let jump = i == 60 ? keyJump : i == 240 ? meterJump : 0
                #expect(abs(positions[i] - positions[i - 1] - delta - jump) < 1e-9)
            }
            let attacks = Set(page.heads.map(\.on))
            #expect(notes.allSatisfy { attacks.contains($0.tick) })
            #expect(
                page.heads.allSatisfy {
                    let jumps = ($0.on >= 476 ? keyJump : 0) + ($0.on >= 1920 ? meterJump : 0)
                    return abs($0.x - origin - Double($0.on) / 8 * delta - jumps) < 1e-9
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
