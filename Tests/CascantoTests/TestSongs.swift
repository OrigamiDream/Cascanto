import Foundation

@testable import Cascanto

/// Deterministic stress cases, independent of the demonstration pieces.
enum TestSongs {
    static func score() throws -> Song {
        var notes = [Note]()
        func chord(_ bar: Int, _ offset: Int, _ length: Int, _ pitches: [Int], track: Int = 0) {
            let tick = bar * 1920 + offset
            for pitch in pitches {
                notes.append(Note(tick: tick, off: tick + length, pitch: pitch, track: track, channel: 0, velocity: 80))
            }
        }
        // A silent bar, contrasting gates, and parallel voices on separate tracks.
        chord(1, 0, 240, Array(60...69))
        chord(1, 0, 480, Array(41...49))
        chord(1, 240, 240, [72])
        chord(1, 480, 240, [74])
        for bar in 2..<113 {
            for i in 0..<4 { chord(bar, i * 480, 480, [36 + i, 60 + i], track: 1) }
            for i in 0..<8 { chord(bar, i * 240, 220, [48 + i], track: 2) }
            let delay = bar.isMultiple(of: 2) ? 13 : 0
            for i in 0..<12 { chord(bar, i * 160 + delay, 144, [72 + i]) }
        }
        chord(113, 0, 480, [37, 39, 42, 63, 66, 70, 82])
        chord(139, 0, 8 * 1920, [48, 52, 67, 72])
        chord(153, 0, 3 * 1920 + 960, Array(21...108))
        return try Song(
            id: UUID(), ppq: 480, tracks: 3, notes: notes, tempos: [0: 500_000],
            meters: [0: Meter()], keys: [0: 0, 113 * 1920: -3], markers: [], controls: [])
    }

    static func dense() throws -> Song {
        var notes = [Note]()
        for tick in stride(from: 0, to: 12_000, by: 10) {
            for pitch in 0..<128 {
                notes.append(Note(
                    tick: tick, off: tick + 8, pitch: pitch, track: 0, channel: 0,
                    velocity: pitch == 72 ? 120 : 12))
            }
        }
        return try Song(
            id: UUID(), ppq: 500, tracks: 1, notes: notes, tempos: [0: 500_000],
            meters: [0: Meter()], keys: [0: 0], markers: [], controls: [])
    }

    static func ensemble() throws -> Song {
        var notes = [Note]()
        for track in 0..<10 {
            // Keep the piano mixer active by skipping the percussion channel.
            let channel = UInt8(track == 9 ? 10 : track)
            func add(_ start: Int, _ duration: Int, _ pitch: Int) {
                notes.append(Note(
                    tick: start, off: start + duration, pitch: pitch, track: track, channel: channel, velocity: 72))
            }
            add(119_800, 450, 48 + track)
            if track < 5 { add(119_950, 200, 70) }
            for i in 0..<120 { add(120_000 + i * 50, 45, 50 + (i + track) % 24) }
        }
        return try Song(
            id: UUID(), ppq: 500, tracks: 10, notes: notes, tempos: [0: 500_000],
            meters: [0: Meter()], keys: [0: 0], markers: [], controls: [])
    }
}
