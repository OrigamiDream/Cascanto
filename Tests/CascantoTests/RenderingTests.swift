import CoreGraphics
import Foundation
import ImageIO
import MetalKit
import Testing

@testable import Cascanto

struct RenderingTests {
    @Test func singlePaneFramesFillTheStageAndSkipTheHiddenPane() throws {
        let song = try TestSongs.score()
        let frame = Frame()
        let settings = Settings()
        let note = try #require(song.notes.first)
        let score = Stage(width: 960, height: 540, divider: 1)
        let roll = Stage(width: 960, height: 540, divider: 0)
        let key = try #require(score.key(song: song, tick: note.tick, options: settings.score))
        #expect(key.height == score.height)
        let page = try Engraver().render(song: song, key: key)

        // Even a cached score from the previous frame must leave the top row clear.
        #expect(roll.key(song: song, tick: note.tick, options: settings.score) == nil)
        let view = frame.make(stage: roll, song: song, time: note.start, settings: settings, page: page)
        #expect(view.split == 0)
        #expect(frame.items.first?.rect == Vec(0, 0, 960, view.strike))
        #expect(frame.items.contains { $0.params.x == 6 })
        #expect(frame.animating)

        let paper = frame.make(stage: score, song: song, time: note.start, settings: settings, page: page)
        #expect(paper.split == 540 && paper.strike == 540)
        #expect(frame.items.first?.rect == Vec(0, 0, 960, 540))
        #expect(frame.items.contains { $0.params.x == 2 })
        #expect(frame.items.allSatisfy { $0.params.x <= 2 })
        #expect(!frame.animating)
    }

    @Test func keyHeightTracksTheFullSliderRangeAtAnyWindowWidth() throws {
        let song = try SongDecoder().decode(Example.daybreak.file)
        let frame = Frame()
        var settings = Settings()
        for (width, height) in [(720, 960), (1920, 1080), (3060, 1454)] {
            for divider in [0.0, 0.45] {
                let stage = Stage(width: width, height: height, divider: divider)
                for percent in 10...45 {
                    settings.look.keyHeight = Double(percent) / 100
                    let view = frame.make(stage: stage, song: song, time: 0, settings: settings, page: nil)
                    let white = try #require(frame.items.first { $0.params.x == 6 })
                    let black = try #require(frame.items.first { $0.params.x == 7 })
                    let expected = Float(height * percent) / 100
                    try #require(abs(white.rect.w - expected) < 0.001)
                    #expect(abs(black.rect.w - expected * 0.64) < 0.001)
                    #expect(white.rect.y == view.strike && black.rect.y == view.strike)
                    #expect(abs(view.strike + expected - Float(height)) < 0.001)
                }
            }
        }
    }

    @Test func alignmentAndRanges() {
        let full = PianoLayout(range: .automatic, extent: 0...127, width: 1520)
        #expect(full.pitches == 0...127)
        #expect(full[0].x == 0 && full[127].x + full[127].width == 1520)
        let classic = PianoLayout(range: .automatic, extent: 38...94, width: 1040)
        #expect(classic.pitches == 21...108 && classic.width == 20)
        #expect(classic[22].middle == classic[23].x)
        #expect(PianoLayout(range: .fit, extent: 0...0, width: 1200).pitches == 0...23)
        #expect(PianoLayout(range: .fit, extent: 127...127, width: 1200).pitches.contains(127))
    }

    @Test func blackKeyBarsDrawAboveBothWhiteNeighbors() throws {
        let notes = [63, 62, 61, 60].enumerated().map { index, pitch in
            Note(tick: index * 120, off: 960, pitch: pitch, track: 0, channel: 0, velocity: 90)
        }
        let song = try Song(
            id: UUID(), ppq: 480, tracks: 1, notes: notes, tempos: [0: 500_000],
            meters: [0: Meter()], keys: [0: 0], markers: [], controls: [])
        let stage = Stage(width: 1040, height: 800, divider: 0)
        let settings = Settings()
        let piano = PianoLayout(range: settings.keys, extent: song.extent, width: Float(stage.width))
        let frame = Frame()
        _ = frame.make(stage: stage, song: song, time: 0.5, settings: settings, page: nil)
        let bars = frame.items.filter { $0.params.x == 4 || $0.params.x == 5 }
        let centers = bars.map { $0.rect.x + $0.rect.z / 2 }
        #expect(centers == [62, 60, 63, 61].map { piano[$0].middle })
    }

    @Test func smoothMotionOriginalGatesAndStyleChanges() throws {
        let song = try TestSongs.score()
        let frame = Frame()
        let stage = Stage(width: 1600, height: 980, divider: 0.49)
        var settings = Settings()
        let contact = try #require(song.notes.first?.start)
        func firstBar(_ time: Double) throws -> Instance {
            _ = frame.make(stage: stage, song: song, time: time, settings: settings, page: nil)
            return try #require(frame.items.first { $0.params.x == 4 || $0.params.x == 5 })
        }
        let before = try firstBar(contact - 0.001)
        let at = try firstBar(contact)
        let motion = at.rect.y - before.rect.y
        #expect(motion > 0 && motion < 1)
        #expect(frame.items.filter { $0.params.x == 9 }.count == 19)
        settings.look.edge = Tint(1, 1, 1)
        settings.look.facets = false
        settings.trails = false
        settings.glow = 0
        let white = try firstBar(contact)
        #expect(white.params.x == 5 && white.edge == Vec(repeating: 1))
        #expect(!frame.items.contains { $0.params.x >= 8 })
        settings.fallTime *= 2
        let slower = try firstBar(contact - 0.001)
        #expect(abs(slower.rect.w * 2 - before.rect.w) < 0.01)
    }

    @Test func pauseDrainsEffectsWithoutMovingMusicOrReplayingStrikes() throws {
        let song = try TestSongs.score()
        let frame = Frame()
        let stage = Stage(width: 1200, height: 800, divider: 0.5)
        var settings = Settings()
        settings.look.trailLength = 0.5
        let start = try #require(song.notes.first?.start)
        let key = try #require(stage.key(song: song, tick: song.notes[0].tick, options: settings.score))
        let page = try Engraver().render(song: song, key: key)
        func render(_ position: Double, now: Double, clock: Playhead? = nil) {
            _ = frame.make(
                stage: stage, song: song, time: position, settings: settings, page: page,
                sample: PlaybackSample(now: now, clock: clock))
        }
        func music() -> [Vec] {
            frame.items.filter { $0.params.x < 9 }.flatMap { [$0.rect, $0.color, $0.edge, $0.params] }
        }
        let clock = Playhead(position: start, hostTime: 10, rate: 2)
        let paused = start + 0.125
        render(paused, now: 10.0625, clock: clock)
        let still = music()
        let trail = try #require(frame.items.first { $0.params.x == 10 })
        let flare = try #require(frame.items.first { $0.params.x == 9 })
        #expect(trail.params.z == 0.125)

        render(paused, now: 10.1875)
        let rising = try #require(frame.items.first { $0.params.x == 10 })
        let fading = try #require(frame.items.first { $0.params.x == 9 })
        #expect(frame.animating && music() == still)
        #expect(rising.rect.y < trail.rect.y && rising.params.y < trail.params.y)
        #expect(rising.params.z == 0.375 && fading.params.y < flare.params.y)
        render(paused, now: 10.5)
        #expect(!frame.animating && music() == still)
        #expect(!frame.items.contains { $0.params.x >= 9 })

        // Redrawing a paused view or resuming mid-note must not recreate the chord's trails.
        render(paused, now: 11)
        #expect(!frame.animating)
        let resume = Playhead(position: paused, hostTime: 12, rate: 1)
        render(paused, now: 12, clock: resume)
        #expect(!frame.items.contains { $0.params.x == 10 })
        render(start + 0.25, now: 12.125, clock: resume)
        #expect(frame.items.filter { $0.params.x == 10 }.count == 1)
    }

    @Test func finalStrikeOutlivesTheSongAndClearsEvenIfTheClockIsRemoved() throws {
        let note = Note(tick: 0, off: 125, pitch: 60, track: 0, channel: 0, velocity: 90)
        let song = try Song(
            id: UUID(), ppq: 500, tracks: 1, notes: [note], tempos: [0: 500_000],
            meters: [0: Meter(count: 1, unit: 16)], keys: [0: 0], markers: [], controls: [])
        let stage = Stage(width: 1200, height: 800, divider: 0.5)
        let frame = Frame()
        var settings = Settings()
        settings.look.trailLength = 0.5
        let clock = Playhead(position: 0, hostTime: 8, rate: 0.5)
        func render(_ position: Double, now: Double, clock: Playhead? = nil) {
            _ = frame.make(
                stage: stage, song: song, time: position, settings: settings, page: nil,
                sample: PlaybackSample(now: now, clock: clock))
        }
        render(0, now: 7)
        #expect(!frame.animating)
        render(0.0625, now: 8.125, clock: clock)
        render(song.duration, now: 8.25, clock: clock)
        let end = try #require(frame.items.first { $0.params.x == 10 })
        #expect(end.params.z == 0.5)
        #expect(frame.items.contains { $0.params.x == 9 })
        render(song.duration, now: 8.375)
        let tail = try #require(frame.items.first { $0.params.x == 10 })
        #expect(frame.animating && tail.params.z == 0.75)
        #expect(!frame.items.contains { $0.params.x == 9 })
        render(song.duration, now: 8.5)
        #expect(!frame.animating && !frame.items.contains { $0.params.x >= 9 })
        render(0, now: 9)
        #expect(!frame.animating)
    }

    @Test func particlesVaryPerOnsetAndFollowTheClockAcrossSkippedFrames() throws {
        let notes = [0, 1024].map { Note(tick: $0, off: $0 + 256, pitch: 60, track: 0, channel: 0, velocity: 90) }
        let song = try Song(
            id: UUID(), ppq: 512, tracks: 1, notes: notes, tempos: [0: 500_000],
            meters: [0: Meter()], keys: [0: 0], markers: [], controls: [])
        let stage = Stage(width: 1040, height: 800, divider: 0.5)
        let frame = Frame()
        let clock = Playhead(position: 0, hostTime: 8, rate: 1)
        var settings = Settings()
        settings.look.trailLength = 0.5
        func particles(_ time: Double, live: Bool = true) -> [Vec] {
            _ = frame.make(
                stage: stage, song: song, time: time, settings: settings, page: nil,
                sample: live ? PlaybackSample(now: 8 + time, clock: clock) : nil)
            return frame.items.filter { $0.params.x == 11 }.map(\.rect)
        }
        let first = particles(0.125)
        try #require(first.count > 1)
        #expect(first[0] != first[1])
        #expect(particles(0.1875) != first)
        #expect(particles(1.125) != first)
        #expect(particles(0.125, live: false) == first)
        _ = particles(0.0625)
        #expect(particles(0.125) == first)
        settings.trails = false
        #expect(particles(0.15625).isEmpty)
        #expect(!frame.items.contains { $0.params.x == 10 })
        #expect(frame.items.contains { $0.params.x == 9 })
    }

    @Test func shortStrikeFadesIndependentlyOfHeldKeysWithoutTrails() throws {
        let notes = [
            Note(tick: 0, off: 20, pitch: 60, track: 0, channel: 0, velocity: 90),
            Note(tick: 0, off: 500, pitch: 72, track: 0, channel: 0, velocity: 90),
        ]
        let song = try Song(
            id: UUID(), ppq: 500, tracks: 1, notes: notes, tempos: [0: 500_000],
            meters: [0: Meter()], keys: [0: 0], markers: [], controls: [])
        let frame = Frame()
        var settings = Settings()
        settings.trails = false
        let clock = Playhead(position: 0, hostTime: 8, rate: 1)
        func lights(_ time: Double) -> [Float] {
            _ = frame.make(
                stage: Stage(width: 1040, height: 800, divider: 0.5), song: song, time: time, settings: settings,
                page: nil, sample: PlaybackSample(now: 8 + time, clock: clock))
            return frame.items.filter { $0.params.x == 9 }.map { $0.params.y }
        }
        let attack = lights(0.05)
        let release = lights(0.15)
        try #require(attack.count == 2 && release.count == 2)
        #expect(attack[0] > release[0] && release[0] < release[1])
        #expect(lights(0.25).count == 1)
    }

    @MainActor @Test func bloomLeadsTheBarAndStaysContinuousAlongLongBlackNotes() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let renderer = try MetalStage(device: device)
        let stage = Stage(width: 1040, height: 800, divider: 0.5)
        let (target, pass) = try renderer.renderTarget(for: stage)
        let note = Note(tick: 2100, off: 3600, pitch: 61, track: 0, channel: 0, velocity: 110)
        let song = try Song(
            id: UUID(), ppq: 500, tracks: 1, notes: [note], tempos: [0: 500_000],
            meters: [0: Meter()], keys: [0: 0], markers: [], controls: [])
        var settings = Settings()
        settings.look.guides = false
        settings.fallTime = 2
        let x = Int(PianoLayout(range: settings.keys, extent: song.extent, width: Float(stage.width))[61].middle)
        func render(_ time: Double) throws {
            let command = try #require(
                renderer.draw(stage: stage, song: song, time: time, settings: settings, page: nil, pass: pass))
            command.waitUntilCompleted()
            try #require(command.status == .completed)
        }
        func blue(_ dx: Int, _ y: Int) -> Int {
            var pixel = [UInt8](repeating: 0, count: 4)
            target.getBytes(&pixel, bytesPerRow: 4, from: MTLRegionMake2D(x + dx, y, 1, 1), mipmapLevel: 0)
            return Int(pixel[0])
        }
        // Position the leading edge four pixels above the divider.
        let strike = Double(stage.height) * (1 - settings.look.keyHeight)
        try render(2.1 - (strike - 396) / (strike / settings.fallTime))
        #expect(blue(0, 400) > blue(32, 400) + 10)
        #expect(blue(0, 399) == blue(32, 399))
        try render(2.05)  // The visible bar now spans y = 400...624.
        for y in [420, 520, 600] {
            #expect(blue(6, y) > blue(12, y) && blue(12, y) > blue(32, y))
        }
        settings.glow = 0
        try render(2.05)
        #expect(blue(6, 520) == blue(32, 520))
    }

    @MainActor @Test func wholeNoteHighlightFollowsPrintedInk() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let renderer = try MetalStage(device: device)
        let notes = [65, 71].map { Note(tick: 0, off: 1920, pitch: $0, track: 0, channel: 0, velocity: 100) }
        let song = try Song(
            id: UUID(), ppq: 480, tracks: 1, notes: notes, tempos: [0: 500000],
            meters: [0: Meter()], keys: [0: 0], markers: [], controls: [])
        var settings = Settings()
        settings.score.bars = 2
        // Change only red, leaving green as a check on the original antialiasing.
        settings.highlight = Tint(0.5, 17.0 / 255, 17.0 / 255)
        for width in [640, 1279, 1920] {
            let stage = Stage(width: width, height: width, divider: 0.53)
            let key = try #require(stage.key(song: song, tick: 0, options: settings.score))
            let image = try Engraver().render(song: song, key: key)
            let page = try renderer.upload(image)
            let (target, pass) = try renderer.renderTarget(for: stage)
            let command = try #require(
                renderer.draw(stage: stage, song: song, time: 1, settings: settings, page: page, pass: pass))
            command.waitUntilCompleted()
            try #require(command.status == .completed)
            try #require(image.heads.map(\.value) == [1, 1])
            for head in image.heads {
                let x = Int(head.x * image.scale)
                let y = Int(head.y * image.scale)
                let r = Int(ceil(image.scale))
                let side = 2 * r + 1
                var active = [UInt8](repeating: 0, count: side * side * 4)
                target.getBytes(
                    &active, bytesPerRow: side * 4, from: MTLRegionMake2D(x - r, y - r, side, side), mipmapLevel: 0)
                var maxError = 0
                var tinted = 0
                for row in 0..<side {
                    let start = ((y - r + row) * width + x - r) * 4
                    let paper = Int(image.pixels[start - 2])
                    for col in 0..<side {
                        let i = (row * side + col) * 4
                        let j = start + col * 4
                        maxError = max(maxError, abs(Int(active[i + 1]) - Int(image.pixels[j + 1])))
                        if paper > 240 {
                            // Infer coverage from the inactive glyph on the clear paper.
                            let printed = Int(image.pixels[j + 2])
                            let expected = printed + (paper - printed) * (128 - 17) / (paper - 17)
                            maxError = max(maxError, abs(expected - Int(active[i + 2])))
                            if printed < 80 && active[i + 2] > 120 { tinted += 1 }
                        }
                    }
                }
                #expect(maxError <= 3)
                #expect(tinted > 0)
                let center = (r * side + r) * 4 + 2
                #expect(active[center] == image.pixels[(y * width + x) * 4 + 2])
            }
        }
    }

    @Test func rollPresetCardsShowEachBackgroundAndKeyboardWithoutScorePaper() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else { return }
        let images = try await ProjectPreviewRenderer().rollPresets()
        for style in RollStyle.allCases {
            let image = try #require(images[style])
            #expect(image.width == 2 * image.height)
            let bitmap = NSBitmapImageRep(cgImage: image)
            let top = try #require(bitmap.colorAt(x: image.width / 3, y: 0))
            let background = Appearance.preset(style).background
            #expect(abs(top.redComponent - CGFloat(background.r)) < 0.02)
            #expect(abs(top.greenComponent - CGFloat(background.g)) < 0.02)
            #expect(abs(top.blueComponent - CGFloat(background.b)) < 0.02)
            let key = try #require(bitmap.colorAt(x: image.width / 30, y: image.height * 19 / 20))
            #expect(key.brightnessComponent > 0.8)
        }
    }

    @MainActor @Test func gpuFrameAndBenchmark() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let renderer = try MetalStage(device: device)
        let directory = ProcessInfo.processInfo.environment["CASCANTO_RENDER_AUDIT"].map { URL(fileURLWithPath: $0) }
        let stage = Stage(width: 2440, height: 1452, divider: 0.52)
        let (target, pass) = try renderer.renderTarget(for: stage)
        var scenes = [(Example.daybreak, 0.0, RollStyle.crystal)]
        if directory != nil {
            scenes += [(.daybreak, 6.4, .frost), (.afterglow, -1, .tracks)]
        }
        for (example, time, preset) in scenes {
            let file = example.file
            let name = file.name
            let song = try StandardMIDI().decode(file)
            var settings = Settings()
            settings.chooseStyle(preset)
            var peak = 0
            var start = time
            if time < 0 {
                var right = 0
                for (i, n) in song.notes.enumerated() {
                    while right < song.notes.count && song.notes[right].start < n.start + settings.fallTime {
                        right += 1
                    }
                    if right - i > peak {
                        start = n.start
                        peak = right - i
                    }
                }
            }
            let key = try #require(stage.key(song: song, tick: Int(song.map.tick(start)), options: settings.score))
            let page = try renderer.upload(Engraver().render(song: song, key: key))
            var gpu = [Double]()
            var cpu = [Double]()
            for i in 0..<(directory == nil ? 1 : 100) {
                let t = CACurrentMediaTime()
                let command = try #require(
                    renderer.draw(
                        stage: stage, song: song, time: start + Double(i) / 120,
                        settings: settings, page: page, pass: pass))
                let dt = CACurrentMediaTime() - t
                command.waitUntilCompleted()
                #expect(command.status == .completed)
                if i >= 5 {
                    cpu.append(dt * 1e3)
                    gpu.append((command.gpuEndTime - command.gpuStartTime) * 1e3)
                }
                if i == 0 {
                    var data = Data(count: stage.width * stage.height * 4)
                    data.withUnsafeMutableBytes { bytes in
                        target.getBytes(
                            bytes.baseAddress!, bytesPerRow: stage.width * 4,
                            from: MTLRegionMake2D(0, 0, stage.width, stage.height), mipmapLevel: 0)
                    }
                    #expect(data[0] > 225 && data[stage.width * (stage.split + 3) * 4] < 100)
                    #expect(data[(stage.width * (stage.height - 15) + 3) * 4] > 100)
                    if let directory {
                        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                        var project = Project()
                        project.files = [file]
                        project.settings = settings
                        project.settings.volume = 0
                        try project.encoded().write(
                            to: directory.appendingPathComponent(name + ".cascanto"), options: .atomic)
                        let url = directory.appendingPathComponent("\(name)-\(preset.rawValue).png")
                        let flags =
                            CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
                        let image = CGImage(
                            width: stage.width, height: stage.height, bitsPerComponent: 8, bitsPerPixel: 32,
                            bytesPerRow: stage.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGBitmapInfo(rawValue: flags),
                            provider: CGDataProvider(data: data as CFData)!, decode: nil, shouldInterpolate: false,
                            intent: .defaultIntent)!
                        let destination = CGImageDestinationCreateWithURL(
                            url as CFURL, "public.png" as CFString, 1, nil)!
                        CGImageDestinationAddImage(destination, image, nil)
                        #expect(CGImageDestinationFinalize(destination))
                    }
                }
            }
            if !gpu.isEmpty {
                print(
                    "BENCH \(name) t=\(start) peak=\(peak) CPU p50/p95 ms \(cpu.sorted()[47])/\(cpu.sorted()[90]) GPU p50/p95 ms \(gpu.sorted()[47])/\(gpu.sorted()[90])"
                )
            }
        }
    }
}
