import CoreGraphics
import Foundation
import ImageIO
import Testing

@testable import Cascanto

/// CASCANTO_SCORE_AUDIT="$PWD/.build/pages" swift test -c release --filter PageAuditTests
/// Optional CASCANTO_SCORE_{BARS,FIRST,WIDTH,HEIGHT}. FIRST is a zero-based source
/// measure index. JSON measure numbers are one-based and inclusive. Per-staff
/// summaries describe all visible bars. Times, midiAttacks, and song totals
/// include each measure only once, even when a system previews the next bar.
struct PageAuditTests {
    private struct Summary: Encodable {
        var writtenHeads = 0
        var chords = 0
        var rests = 0
        var accidentals = 0
        var maxVoices = 0
        var rhythms = [String: Int]()

        mutating func record(_ chord: Chord) {
            if chord.rest {
                rests += 1
                return
            }
            chords += 1
            maxVoices = max(maxVoices, chord.voice + 1)
            writtenHeads += chord.heads.count
            for h in chord.heads where h.accidental != nil { accidentals += 1 }
            let r = chord.rhythm
            let label =
                String(r.denominator) + String(repeating: ".", count: r.dots)
                + (r.tuplet > 0 ? "x\(r.tuplet)" : "")
            rhythms[label, default: 0] += 1
        }
    }

    /// Spacing flags are prompts for visual inspection. A dense passage may
    /// intentionally put several heads or independent gates on the same row.
    private struct Page: Encodable {
        let file: String
        let firstMeasure: Int, lastMeasure: Int, playThroughMeasure: Int
        let startTick: Int, endTick: Int, barEndTick: Int
        let startSeconds: Double, endSeconds: Double
        let staffSpacePixels: Double
        let midiAttacks: Int
        let highlightGates: Int
        var treble = Summary()
        var bass = Summary()
        var maxCursorErrorPixels = 0.0
        var maxHeadErrorPixels = 0.0
        var barlineGapPixels = 0.0
        var invertedAnchors = 0
        var clippedHeads = 0
        var invalidGates = 0
        var closeSameRowHeads = 0
        var coincidentCenters = 0

        mutating func inspect(_ image: SystemImage) {
            for (a, b) in zip(image.anchors, image.anchors.dropFirst()) where a.tick >= b.tick || a.x >= b.x {
                invertedAnchors += 1
            }
            let first = Double(startTick)
            let last = Double(barEndTick)
            let origin = image.cursor(first)
            barlineGapPixels = image.axis.gap * image.scale
            let boundaries = image.anchors.dropFirst().dropLast()
            let gaps = boundaries.reduce(0.0) { $0 + $1.jump }
            let velocity = (image.cursor(last) - origin - gaps) / (last - first)
            func expectedX(_ tick: Double) -> Double {
                let crossed = boundaries.prefix(while: { Double($0.tick) <= tick }).reduce(0.0) { $0 + $1.jump }
                return origin + (tick - first) * velocity + crossed
            }
            for tick in stride(from: first, through: last, by: 0.5) {
                maxCursorErrorPixels = max(
                    maxCursorErrorPixels, abs(image.cursor(tick) - expectedX(tick)) * image.scale)
            }
            let width = Double(image.key.width) / image.scale
            let height = Double(image.key.height) / image.scale
            var rows = [Int: Double]()
            for head in image.heads.sorted(by: { $0.x < $1.x }) {
                maxHeadErrorPixels = max(maxHeadErrorPixels, abs(head.x - expectedX(Double(head.on))) * image.scale)
                if head.on >= head.off { invalidGates += 1 }
                if head.x < 0.6 || head.x > width - 0.6 || head.y < 0.5 || head.y > height - 0.5 {
                    clippedHeads += 1
                }
                let row = Int((head.y * 100).rounded())
                if let x = rows[row] {
                    let distance = head.x - x
                    if distance < 0.001 { coincidentCenters += 1 } else if distance < 1.1 { closeSameRowHeads += 1 }
                }
                rows[row] = head.x
            }
        }
    }

    private struct Index: Encodable {
        let title: String
        let width: Int, height: Int, bars: Int, pageStride: Int, first: Int, ppq: Int
        var midiAttacks = 0
        var writtenHeads = 0
        var pages = [Page]()
    }

    private func savePNG(_ image: SystemImage, at url: URL) throws {
        let key = image.key
        let provider = try #require(CGDataProvider(data: image.pixels as CFData))
        let flags = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        let bitmap = try #require(
            CGImage(
                width: key.width, height: key.height, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: key.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: flags), provider: provider, decode: nil,
                shouldInterpolate: false, intent: .defaultIntent))
        let output = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(output, bitmap, nil)
        try #require(CGImageDestinationFinalize(output))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CASCANTO_SCORE_AUDIT"] != nil))
    func exportExample() throws {
        let env = ProcessInfo.processInfo.environment
        func setting(_ name: String, _ defaultValue: Int, _ range: ClosedRange<Int>) throws -> Int {
            guard let raw = env["CASCANTO_SCORE_" + name] else { return defaultValue }
            let value = try #require(Int(raw))
            try #require(range.contains(value))
            return value
        }
        let path = try #require(env["CASCANTO_SCORE_AUDIT"])
        try #require(!path.isEmpty)
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = Example.daybreak.file
        let song = try StandardMIDI().decode(file)
        let first = try setting("FIRST", 0, 0...(song.measures.count - 1))
        let width = try setting("WIDTH", 1920, 320...8192)
        let height = try setting("HEIGHT", 624, 90...4320)
        let bars = try setting("BARS", 6, 1...16)
        let options = ScoreOptions(bars: bars)
        var project = Project()
        project.files = [file]
        if (2...8).contains(bars) {
            project.settings.score = options
            let bytes = try project.encoded()
            let restored = try Project.read(bytes)
            #expect(restored.settings.selectedBank == .jv1080 && restored.settings.preset == 0)
            try bytes.write(to: directory.appendingPathComponent(file.name + ".cascanto"), options: .atomic)
        }
        let notation = Notation(song: song, options: options)
        let renderer = Engraver()
        var index = Index(
            title: file.name, width: width, height: height,
            bars: bars, pageStride: options.pageStride, first: first, ppq: song.ppq)
        for start in stride(from: first, to: song.measures.count, by: options.pageStride) {
            let end = min(start + bars, song.measures.count)
            let playbackEnd = min(start + options.pageStride, song.measures.count)
            let a = song.measures[start].start
            let barEnd = song.measures[end - 1].end
            // The final written bar can extend beyond the last sounding note.
            let b = min(song.measures[playbackEnd - 1].end, Int(song.map.tick(song.duration).rounded()))
            let attacks = song.notes.boundary { $0.tick >= b } - song.notes.boundary { $0.tick >= a }
            let key = SystemKey(id: song.id, first: start, width: width, height: height, options: options)
            let image = try renderer.render(song: song, key: key)
            let filename = String(format: "%03d.png", index.pages.count + 1)
            try savePNG(image, at: directory.appendingPathComponent(filename))
            var entry = Page(
                file: filename, firstMeasure: start + 1, lastMeasure: end, playThroughMeasure: playbackEnd,
                startTick: a, endTick: b, barEndTick: barEnd, startSeconds: song.map.seconds(a),
                endSeconds: song.map.seconds(b), staffSpacePixels: image.scale, midiAttacks: attacks,
                highlightGates: image.heads.count)
            index.midiAttacks += attacks
            for measure in start..<end {
                for upper in [true, false] {
                    for chord in notation.staff(measure, upper: upper) {
                        if upper { entry.treble.record(chord) } else { entry.bass.record(chord) }
                        if measure < playbackEnd { index.writtenHeads += chord.heads.count }
                    }
                }
            }
            entry.inspect(image)
            #expect(entry.maxCursorErrorPixels < 1e-8 && entry.maxHeadErrorPixels < 1e-8)
            index.pages.append(entry)
        }
        let before = song.notes.boundary { $0.tick >= song.measures[first].start }
        #expect(index.midiAttacks == song.notes.count - before)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(index).write(to: directory.appendingPathComponent("index.json"), options: .atomic)
        print("Exported \(index.pages.count) score systems to \(directory.path)")
    }
}
