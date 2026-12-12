import Foundation

/// Original two-part studies. Build the MIDI in memory so each playlist entry
/// gets a fresh ID and saves exactly like a file imported from disk.
enum Example: String, CaseIterable {
    case daybreak = "Daybreak"
    case afterglow = "Afterglow"

    var file: SongFile {
        let melody: [[UInt8]]
        let bass: [UInt8]
        switch self {
        case .daybreak:
            melody = [
                [64, 67, 72, 76, 74, 72, 67, 64], [65, 69, 72, 77, 76, 72, 69, 67],
                [64, 69, 72, 76, 79, 76, 72, 69], [67, 71, 74, 79, 77, 74, 71, 67],
                [69, 72, 76, 81, 79, 76, 72, 69], [65, 69, 72, 77, 76, 74, 72, 69],
                [62, 67, 71, 74, 77, 74, 71, 67], [64, 67, 72, 76, 79, 76, 72, 60],
            ]
            bass = [48, 41, 45, 43, 45, 41, 43, 48]
        case .afterglow:
            melody = [
                [72, 76, 71, 69], [67, 72, 76, 74], [72, 69, 65, 69], [71, 74, 67, 64],
                [69, 72, 76, 79], [77, 76, 72, 69], [71, 67, 64, 68], [69, 76, 72, 69],
            ]
            bass = [45, 48, 41, 43, 45, 41, 40, 45]
        }

        // Format 1, two tracks at 96 ticks per beat. Each bar is 4/4.
        var data = Data("MThd".utf8) + Data([0, 0, 0, 6, 0, 1, 0, 2, 0, 96])
        func track(_ bars: [[UInt8]], channel: UInt8, velocity: UInt8) {
            var events = Data()
            for bar in bars {
                let step = 384 / bar.count
                for (i, pitch) in bar.enumerated() {
                    let force = i.isMultiple(of: 4) ? velocity + 12 : velocity
                    events.append(contentsOf: [0, 0x90 | channel, pitch, force])
                    if step >= 128 { events.append(UInt8(step >> 7) | 0x80) }
                    events.append(contentsOf: [UInt8(step & 127), 0x80 | channel, pitch, 0])
                }
            }
            events.append(contentsOf: [0, 0xff, 0x2f, 0])
            data.append(contentsOf: "MTrk".utf8)
            withUnsafeBytes(of: UInt32(events.count).bigEndian) { data.append(contentsOf: $0) }
            data.append(events)
        }
        track(melody, channel: 0, velocity: 78)
        track(bass.map { [$0, $0 + 7, $0 + 12, $0 + 7] }, channel: 1, velocity: 56)
        return SongFile(name: rawValue, data: data)
    }
}
