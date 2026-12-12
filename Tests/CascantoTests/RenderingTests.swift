import CoreGraphics
import Foundation
import ImageIO
import MetalKit
import Testing

@testable import Cascanto

struct RenderingTests {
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

    private func renderTarget(device: MTLDevice, stage: Stage) throws -> (MTLTexture, MTLRenderPassDescriptor) {
        let tex = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: stage.width, height: stage.height, mipmapped: false)
        tex.storageMode = .shared
        tex.usage = [.renderTarget]
        let target = try #require(device.makeTexture(descriptor: tex))
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        return (target, pass)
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
            let key = stage.key(song: song, tick: 0, options: settings.score)
            let image = try Engraver().render(song: song, key: key)
            let page = try renderer.upload(image)
            let (target, pass) = try renderTarget(device: device, stage: stage)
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

    @MainActor @Test func gpuFrameAndBenchmark() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let renderer = try MetalStage(device: device)
        let directory = ProcessInfo.processInfo.environment["CASCANTO_RENDER_AUDIT"].map { URL(fileURLWithPath: $0) }
        let stage = Stage(width: 2440, height: 1452, divider: 0.52)
        let (target, pass) = try renderTarget(device: device, stage: stage)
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
            let key = stage.key(song: song, tick: Int(song.map.tick(start)), options: settings.score)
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
