import AVFoundation
import AppKit
import Metal
import Testing

@testable import Cascanto

struct BackgroundVideoTests {
    @Test func defaultsPersistenceAndValidation() throws {
        // A default project omits the new optional keys, like older releases.
        var project = try Project.read(Project().encoded())
        #expect(project.settings.scoreStyle == .paper)
        #expect(project.settings.nocturne.video.opacity == 0.5)
        let paper = project.settings.cursor
        let file = URL(filePath: "/tmp/Background.mov")
        let video = BackgroundVideo(file: file, opacity: 0.42, offset: -0.53, sizing: .fit, loop: true)
        project.settings.scoreStyle = .nocturne
        project.settings.nocturne.video = video
        project.settings.nocturne.blur = 0.3
        #expect(try Project.read(project.encoded()).settings.nocturne.video.blur == 0)
        project.settings.nocturne.video.blur = 0.72
        let reopened = try Project.read(project.encoded())
        #expect(reopened.settings == project.settings)
        #expect(reopened.settings.backgroundVideo?.blur == 0.72)
        project.settings.nocturne.video.blur = -0.01
        #expect(throws: CocoaError.self) { try project.settings.validate() }
        project.settings.nocturne.video.blur = 0
        project.settings.scoreStyle = .paper
        #expect(project.settings.backgroundVideo == nil)
        #expect(project.settings.nocturne.video == video)
        #expect(project.settings.cursor == paper)
        project.settings.nocturne.video.opacity = 1.1
        #expect(throws: CocoaError.self) { try project.settings.validate() }
        project.settings.nocturne.video = video
        project.settings.nocturne.video.offset = .infinity
        #expect(throws: CocoaError.self) { try project.settings.validate() }
        project.settings.nocturne.video = BackgroundVideo(file: URL(string: "https://example.com/file.mp4"))
        #expect(throws: CocoaError.self) { try Project.read(project.encoded()) }
    }

    @Test func youTubeLinksIdentifyOneVideo() throws {
        let id = "aB_12-xyZ90"
        for text in [
            "https://www.youtube.com/watch?list=abc&v=\(id)&t=12",
            "https://m.youtube.com/watch?v=\(id)", "https://music.youtube.com/watch?v=\(id)",
            "https://youtu.be/\(id)?si=tracking", "https://YouTube.com/shorts/\(id)",
            "https://www.youtube.com/live/\(id)", "https://www.youtube-nocookie.com/embed/\(id)?start=4",
        ] {
            let url = try VideoImport.link("  " + text + "\n")
            #expect(try YouTubeVideo.id(in: url) == id)
        }
        for text in [
            "http://youtu.be/\(id)", "https://youtube.com/playlist?list=\(id)",
            "https://youtube.com/channel/\(id)", "https://youtube.com/watch?v=\(id)&v=\(id)",
            "https://youtu.be/\(id)/extra", "https://youtu.be/abcdefghij%2F",
            "https://youtube.com/watch?v=\(id)z", "https://user:pass@youtube.com/watch?v=\(id)",
        ] {
            #expect(throws: VideoError.self) { try VideoImport.link(text) }
        }
        let unrelated = try VideoImport.link("https://youtube.com.example.org/watch?v=\(id)")
        #expect(try YouTubeVideo.id(in: unrelated) == nil)
    }

    @Test func embeddedMovieSurvivesHiddenSettingsReplacementAndRemoval() throws {
        let original = EmbeddedVideo(name: "밤하늘.mov", data: Data([1, 2, 3, 4]))
        var project = Project(files: [Example.daybreak.file])
        project.settings.nocturne.video = BackgroundVideo(embedded: original, opacity: 0, sizing: .fit)
        project.settings.nocturne.video.blur = 0.4
        #expect(project.settings.backgroundVideo == nil)
        let saved = try project.encoded()
        let reopened = try Project.read(saved)
        #expect(reopened.version == 2)
        #expect(reopened.settings == project.settings)
        #expect(reopened.files == project.files)
        var replacement = reopened
        let other = EmbeddedVideo(name: original.name, data: Data([4, 3, 2, 1]))
        replacement.settings.nocturne.video.embed(other)
        #expect(try Project.read(replacement.encoded()).settings.nocturne.video.embedded == other)
        #expect(reopened.settings.nocturne.video.embedded == original)
        replacement.settings.nocturne.video = BackgroundVideo()
        let removed = try Project.read(replacement.encoded())
        #expect(removed.version == 1)
        #expect(removed.settings.nocturne.video.source == nil)
    }

    @Test func rejectsInvalidOrAmbiguousAttachments() throws {
        var project = Project()
        for name in ["", "..", "/private/movie.mov", "folder/movie.mov", "clip\0.mp4"] {
            project.settings.nocturne.video.embed(EmbeddedVideo(name: name, data: Data([1])))
            #expect(throws: CocoaError.self) { try Project.read(project.encoded()) }
        }
        project.settings.nocturne.video.embed(EmbeddedVideo(name: "clip.mp4", data: Data()))
        #expect(throws: CocoaError.self) { try Project.read(project.encoded()) }
        let movie = EmbeddedVideo(name: "clip.mp4", data: Data([1]))
        project.settings.nocturne.video = BackgroundVideo(file: URL(filePath: "/tmp/private.mp4"), embedded: movie)
        #expect(throws: CocoaError.self) { try Project.read(project.encoded()) }
    }

    @Test func videoLinksAndOffsets() throws {
        let signed = "https://example.org/stream?id=20&token=abc%3D"
        #expect(try VideoImport.link("  " + signed + "\n").absoluteString == signed)
        for invalid in [
            "file:///private", "https://", "ftp://example.com/a", "https://youtu.be/a",
            "https://www.youtube.com/watch?v=test", "https://user:pass@example.com/file.mov",
        ] {
            #expect(throws: VideoError.self) { try VideoImport.link(invalid) }
        }
        var video = BackgroundVideo(offset: -1)
        #expect(video.time(at: 0.99, duration: 4) == nil)
        #expect(video.time(at: 1, duration: 4) == 0)
        #expect(video.time(at: 5, duration: 4) == nil)
        #expect(video.time(at: 5.5, duration: 4, fadingFrom: 4.5) == Double(4).nextDown)
        #expect(video.time(at: 5.5, duration: 4, fadingFrom: 5.1) == nil)
        video.loop = true
        #expect(video.time(at: 0, duration: 4) == nil)
        #expect(video.time(at: 5, duration: 4) == 0)
        video.offset = 1.25
        #expect(video.time(at: 0, duration: 4) == 1.25)
        #expect(video.time(at: 12.5, duration: 4) == 1.75)
    }

    @Test func movingScoreLeavesRollGeometryAndTimingUntouched() throws {
        let song = try SongDecoder().decode(Example.daybreak.file)
        let frame = Frame()
        for style in ScoreStyle.allCases {
            var settings = Settings()
            settings.scoreStyle = style
            settings.beats = true
            func roll(_ divider: Double) -> [Vec] {
                settings.divider = divider
                let stage = Stage(width: 940, height: 580, divider: divider)
                _ = frame.make(stage: stage, song: song, time: 0.15, settings: settings, page: nil)
                return frame.items.prefix(frame.scoreStart).flatMap { [$0.rect, $0.params, $0.color] }
            }
            let full = roll(0)
            #expect(roll(0.3) == full)
            #expect(roll(0.76) == full)
            #expect(frame.items.contains { $0.params.x == 4 && $0.rect.y < 100 })
        }
    }

    @Test func nocturneReservesRoomBelowThePageWhileResizing() throws {
        let song = try SongDecoder().decode(Example.daybreak.file)
        var settings = Settings()
        settings.scoreStyle = .nocturne
        let frame = Frame()
        let layout = Stage(width: 3060, height: 1454, divider: 648.0 / 1454)
        let key = try #require(layout.key(song: song, tick: 0, options: settings.score, style: .nocturne))
        #expect(key.height == 583)
        let page = try Engraver().render(song: song, key: key)

        // During a drag the view reuses the old page until engraving catches up.
        for divider in [0.12, 0.3, 648.0 / 1454, 0.7, 0.98, 1] {
            let stage = Stage(width: layout.width, height: layout.height, divider: divider)
            let paper = try #require(stage.key(song: song, tick: 0, options: settings.score, style: .paper))
            let night = try #require(stage.key(song: song, tick: 0, options: settings.score, style: .nocturne))
            #expect(paper.height == stage.split)
            #expect(divider == 1 ? night.height == stage.split : night.height < stage.split)
            for blur in [0.0, 0.6, 1.0] {
                settings.nocturne.blur = blur
                _ = frame.make(stage: stage, song: song, time: 0.1, settings: settings, page: page)
                #expect(frame.items[frame.scoreStart].rect.w == Float(night.height))
                #expect(frame.items.last?.rect.w == Float(stage.split))
            }
        }
    }

    @Test func dividerSoftensTheBackdropAndKeepsTheLowestNotationSharp() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let song = try Song(
            id: UUID(), ppq: 500, tracks: 1,
            notes: [Note(tick: 0, off: 3000, pitch: 60, track: 0, channel: 0, velocity: 100)],
            tempos: [0: 500000], meters: [0: Meter()], keys: [0: 0], markers: [], controls: [])
        let stage = Stage(width: 1040, height: 800, divider: 0.5)
        var settings = Settings()
        settings.scoreStyle = .nocturne
        settings.glow = 0
        settings.look.facets = false
        settings.look.guides = false
        settings.look.background = Tint(0, 0, 0)
        let renderer = try MetalStage(device: device)
        let (target, pass) = try renderer.renderTarget(for: stage)
        let x = Int(PianoLayout(range: settings.keys, extent: song.extent, width: 1040)[60].middle)
        func render(_ page: MetalStage.Page?) throws {
            let command = try #require(
                renderer.draw(
                    stage: stage, song: song, time: 0.1,
                    settings: settings, page: page, pass: pass))
            command.waitUntilCompleted()
            try #require(command.status == .completed)
        }
        func blue(_ dx: Int, _ y: Int) -> Int {
            var pixel = [UInt8](repeating: 0, count: 4)
            target.getBytes(&pixel, bytesPerRow: 4, from: MTLRegionMake2D(x + dx, y, 1, 1), mipmapLevel: 0)
            return Int(pixel[0])
        }
        try render(nil)
        #expect(blue(0, 320) > blue(60, 320))
        #expect(blue(0, 320) < blue(0, 400) && blue(0, 400) < blue(0, 460))
        // A sustained bar should brighten continuously through the entire
        // margin, including the rows immediately on either side of the split.
        let column = (340...422).map { blue(0, $0) }
        let changes = zip(column, column.dropFirst()).map { $1 - $0 }
        #expect(changes.allSatisfy { (-1...6).contains($0) })
        // With no bloom, any light outside the bar is actual spatial blur.
        #expect(blue(12, 390) > blue(12, 460) + 4)
        let key = try #require(stage.key(song: song, tick: 0, options: settings.score, style: .nocturne))
        let page = try renderer.upload(Engraver().render(song: song, key: key))
        try render(page)
        var data = [UInt8](repeating: 0, count: stage.width * stage.split * 4)
        target.getBytes(
            &data, bytesPerRow: stage.width * 4, from: MTLRegionMake2D(0, 0, stage.width, stage.split), mipmapLevel: 0)
        var white = 0
        var active = 0
        for i in stride(from: 0, to: data.count, by: 4) {
            if data[i] > 240 && data[i + 1] > 240 && data[i + 2] > 240 { white += 1 }
            if data[i] < 130 && data[i + 1] < 160 && data[i + 2] > 230 { active += 1 }
        }
        #expect(white > 300)
        #expect(active > 5)
        #expect(blue(60, 20) < 5)

        // The playhead fades straight down, without a halo or a tail below the split.
        let cursor = Int(page.image.cursor(song.map.tick(0.1)) * page.image.scale) - x
        let sharp = blue(cursor, 310)
        let middle = blue(cursor, 380)
        let edge = blue(cursor, 396)
        #expect(sharp > 160 && sharp > middle && middle > edge)
        // The cursor's Gaussian is centered halfway down the margin. At
        // one standard deviation on each side the coverage is 84% and 16%.
        #expect(abs(Double(blue(cursor, 373)) / Double(sharp) - 0.84) < 0.04)
        #expect(abs(Double(blue(cursor, 386)) / Double(sharp) - 0.16) < 0.04)
        #expect(blue(cursor + 4, 360) < 5 && blue(cursor - 4, 390) < 5)
        #expect(blue(cursor, 402) == blue(cursor + 60, 402))

        // A stroke touching the final row of the engraving must stay sharp
        // even at maximum blur. No ink should bleed into the reserved margin.
        let stroke = [UInt8](repeating: 16, count: 2 * 16 * 4)
        stroke.withUnsafeBytes {
            page.texture.replace(
                region: MTLRegionMake2D(940, key.height - 16, 2, 16), mipmapLevel: 0,
                withBytes: $0.baseAddress!, bytesPerRow: 8)
        }
        let line = 940 - x
        for blur in [0.6, 1.0, 0.0] {
            settings.nocturne.blur = blur
            try render(page)
            #expect(blue(line, key.height - 1) > 240)
            #expect(blue(line - 1, key.height - 1) < 5)
            #expect(blue(line, key.height) < 5 && blue(line, stage.split - 1) < 5)
        }
        #expect(blue(cursor, 310) == sharp)
        #expect(blue(cursor, 396) >= sharp)
        #expect(blue(cursor + 4, 360) < 5)
        #expect(blue(cursor, 402) == blue(cursor + 60, 402))
    }
}

extension BackgroundVideoTests {
    // A one-second clip with a hard cut halfway through. No network or fixture files.
    private func clip(at url: URL, darkLeftHalf: Bool = false) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 240,
            ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 320, kCVPixelBufferHeightKey as String: 240,
            ])
        writer.add(input)
        try #require(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        let pool = try #require(adaptor.pixelBufferPool)
        for index in 0..<24 {
            while !input.isReadyForMoreMediaData {
                try #require(writer.status == .writing)
                try await Task.sleep(for: .milliseconds(1))
            }
            var buffer: CVPixelBuffer?
            try #require(CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess)
            let pixels = try #require(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            let bytes = try #require(CVPixelBufferGetBaseAddress(pixels))
            bytes.assumingMemoryBound(to: UInt32.self).update(
                repeating: index < 12 ? 0xffff_ffff : 0xff80_8080,
                count: CVPixelBufferGetBytesPerRow(pixels) * 240 / 4)
            if darkLeftHalf {
                for y in 0..<240 {
                    bytes.advanced(by: CVPixelBufferGetBytesPerRow(pixels) * y)
                        .assumingMemoryBound(to: UInt32.self).update(repeating: 0xff00_0000, count: 160)
                }
            }
            CVPixelBufferUnlockBaseAddress(pixels, [])
            try #require(adaptor.append(pixels, withPresentationTime: CMTime(value: Int64(index), timescale: 24)))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: 1, timescale: 1))
        await writer.finishWriting()
        try #require(writer.status == .completed)
    }

    @Test func videoBlurAdjustsOnAPausedFrameIndependentlyOfTheDivider() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let source = URL.temporaryDirectory.appending(component: "\(UUID()).mp4")
        defer { try? FileManager.default.removeItem(at: source) }
        try await clip(at: source, darkLeftHalf: true)
        let reader = try await VideoReader(source: .linked(source), device: device)
        let video = try await reader.frame(at: 0)
        let song = try SongDecoder().decode(Example.daybreak.file)
        let stage = Stage(width: 320, height: 240, divider: 0.5)
        let renderer = try MetalStage(device: device)
        let (target, pass) = try renderer.renderTarget(for: stage)
        var settings = Settings()
        settings.scoreStyle = .nocturne
        settings.nocturne.video = BackgroundVideo(file: source, opacity: 1)
        settings.nocturne.rollOpacity = 0
        settings.nocturne.blur = 0
        func sample(_ amount: Double, frame: VideoFrame) throws -> Int {
            settings.nocturne.video.blur = amount
            let command = try #require(
                renderer.draw(
                    stage: stage, song: song, time: 0, settings: settings, page: nil, pass: pass, video: frame))
            command.waitUntilCompleted()
            try #require(command.status == .completed)
            var pixel = [UInt8](repeating: 0, count: 4)
            target.getBytes(&pixel, bytesPerRow: 4, from: MTLRegionMake2D(157, 40, 1, 1), mipmapLevel: 0)
            return Int(pixel[0])
        }
        let sharp = try sample(0, frame: video)
        let soft = try sample(0.5, frame: video)
        let full = try sample(1, frame: video)
        #expect(sharp < 5 && soft > sharp + 15 && full > soft + 15)
        settings.nocturne.blur = 1
        #expect(try sample(1, frame: video) == full)
        let next = try await reader.frame(at: 0.7)
        #expect(try sample(1, frame: next) < full - 15)
        #expect(try sample(0, frame: video) == sharp)
    }

    @MainActor @Test func embedLinkedMovieAndMoveDocument() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        _ = NSApplication.shared
        _ = TestDocuments()
        let document = CascantoDocument()
        let reopened = CascantoDocument()
        let folder = URL.temporaryDirectory.appending(component: UUID().uuidString, directoryHint: .isDirectory)
        let original = folder.appending(component: "Private")
        let source = original.appending(component: "Night Sky.mp4")
        let saved = original.appending(component: "Before.cascanto")
        let moved = folder.appending(component: "After.cascanto")
        defer {
            document.close()
            reopened.close()
            try? FileManager.default.removeItem(at: folder)
        }
        try FileManager.default.createDirectory(at: original, withIntermediateDirectories: true)
        var legacy = Project(files: [Example.daybreak.file])
        legacy.settings.scoreStyle = .nocturne
        legacy.settings.nocturne.video = BackgroundVideo(
            file: source, opacity: 0.45, offset: -0.25, sizing: .fit, loop: true)
        legacy.settings.nocturne.video.blur = 0.35
        let type = CascantoDocument.typeName
        try document.read(from: PropertyListEncoder().encode(legacy), ofType: type)
        let player = document.player
        #expect(player.settings.nocturne.video.source == .linked(source))

        // A missing original must not block opening, remove the link, or reset adjustments.
        player.videoImport.add(source, to: player)
        await player.videoImport.task?.value
        #expect(player.message != nil && player.settings == legacy.settings)
        player.message = nil
        try await clip(at: source)
        let data = try Data(contentsOf: source)
        player.videoImport.add(source, to: player)
        await player.videoImport.task?.value
        #expect(player.message == nil)
        var expected = legacy.settings
        expected.nocturne.video.embed(EmbeddedVideo(name: source.lastPathComponent, data: data))
        #expect(player.settings == expected)
        try document.data(ofType: type).write(to: saved)
        try FileManager.default.moveItem(at: saved, to: moved)
        try FileManager.default.removeItem(at: original)
        let bytes = try Data(contentsOf: moved)
        #expect(bytes.range(of: Data(original.absoluteString.utf8)) == nil)
        try reopened.read(from: bytes, ofType: type)
        #expect(reopened.player.settings == expected)
        #expect(reopened.player.project.files == legacy.files)
        let video = try #require(reopened.player.settings.backgroundVideo?.source)
        let reader = try await VideoReader(source: video, device: device)
        #expect(try await reader.frame(at: 0.75).covers(0.75))
    }

    @Test(arguments: [(true, false), (false, false), (true, true)])
    func movieFadesMovingVideoOverTheTrailingMargin(enabled: Bool, longTrails: Bool) async throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let source = URL.temporaryDirectory.appending(component: "\(UUID()).mp4")
        let result = URL.temporaryDirectory.appending(component: "\(UUID()).mp4")
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: result)
        }
        try await clip(at: source)
        let song = try Song(
            id: UUID(), ppq: 500, tracks: 1,
            notes: [Note(tick: 0, off: 500, pitch: 60, track: 0, channel: 0, velocity: 100)],
            tempos: [0: 500000], meters: [0: Meter(count: 1)], keys: [0: 0], markers: [], controls: [])
        var settings = Settings()
        settings.divider = 0
        settings.scoreStyle = .nocturne
        settings.nocturne.video = BackgroundVideo(file: source, opacity: 0.6, offset: -0.25, loop: true)
        if !longTrails { settings.nocturne.video.embed(try EmbeddedVideo(contentsOf: source)) }
        settings.look.background = Tint(0.12, 0.2, 0.36)
        settings.look.guides = false
        settings.glow = longTrails ? 1 : 0
        settings.look.trailLength = 1.5
        settings.rate = 2
        let output = MovieSettings(
            width: 320, height: 240, fps: 24, includeAudio: false, leadingMargin: 0.25, trailingMargin: 0.5,
            fadeBackgroundVideo: enabled)
        try await MovieExport(song: song, settings: settings, video: output).write(to: result)
        let reader = try await VideoReader(source: .linked(result), device: device)
        let duration = await reader.duration
        #expect(abs(duration * 24 - (longTrails ? 43 : 24)) < 0.01)

        // Six lead-in frames and six frames of music. During the twelve-frame
        // fade the source cuts to gray at frame 15 and loops to white at 21.
        var samples = [(11, 1.0), (12, 1), (15, 0.84375), (18, 0.5), (21, 0.15625)]
        // When strike effects extend the movie, the fade still ends at frame 24.
        samples += longTrails ? [(24, 0), (30, 0), (42, 0)] : [(23, 0)]
        for (index, fade) in samples {
            let frame = try await reader.frame(at: Double(index) / 24)
            var pixel = [UInt8](repeating: 0, count: 4)
            frame.texture.getBytes(&pixel, bytesPerRow: 4, from: MTLRegionMake2D(300, 4, 1, 1), mipmapLevel: 0)
            let alpha = 0.6 * (enabled ? fade : 1)
            let source = (15..<21).contains(index) ? 128.0 : 255.0
            for (channel, background) in [0.36, 0.2, 0.12].enumerated() {
                let expected = background * 255 * (1 - alpha) + source * alpha
                #expect(abs(Double(pixel[channel]) - expected) < 12)
            }
        }
    }

    @Test func localImportAndSynchronizedMovie() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let source = URL.temporaryDirectory.appending(component: "\(UUID()).mp4")
        let result = URL.temporaryDirectory.appending(component: "\(UUID()).mp4")
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: result)
        }
        try await clip(at: source)
        let movieData = try await VideoImport.prepare(source)
        #expect(try movieData.data == Data(contentsOf: source))
        try FileManager.default.removeItem(at: source)
        var project = Project()
        project.settings.scoreStyle = .nocturne
        project.settings.nocturne.video = BackgroundVideo(embedded: movieData, offset: -0.5, loop: true)
        project.settings.nocturne.video.blur = 0.65
        let saved = try project.encoded()
        #expect(saved.range(of: Data(source.deletingLastPathComponent().path.utf8)) == nil)
        let reopened = try Project.read(saved)
        #expect(reopened.settings.nocturne.video.file == nil)
        #expect(reopened.settings.nocturne.video.embedded == movieData)
        let reader = try await VideoReader(source: #require(reopened.settings.backgroundVideo?.source), device: device)
        for time in [0.0, 0.71, 0.72, 0.99, 0.15, 0.01] {
            let frame = try await reader.frame(at: time)
            #expect(frame.start <= time && frame.end > time)
            #expect(abs(frame.start - floor(time * 24) / 24) < 0.001)
        }
        let song = try Song(
            id: UUID(), ppq: 500, tracks: 1,
            notes: [Note(tick: 0, off: 1900, pitch: 60, track: 0, channel: 0, velocity: 100)],
            tempos: [0: 500000], meters: [0: Meter()], keys: [0: 0], markers: [], controls: [])
        var settings = reopened.settings
        settings.look.guides = false
        settings.glow = 0
        settings.rate = 2
        let output = MovieSettings(
            width: 320, height: 240, fps: 24, includeAudio: false, leadingMargin: 0.25, trailingMargin: 0)
        try await MovieExport(song: song, settings: settings, video: output).write(to: result)
        let asset = AVURLAsset(url: result)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        #expect(audio.isEmpty)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try #require(tracks.first)
        let movie = try AVAssetReader(asset: asset)
        let frames = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
            ])
        movie.add(frames)
        try #require(movie.startReading())
        var frame = 0
        while let sample = frames.copyNextSampleBuffer() {
            let image = try #require(sample.imageBuffer)
            CVPixelBufferLockBaseAddress(image, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
            let base = try #require(CVPixelBufferGetBaseAddress(image)).assumingMemoryBound(to: UInt8.self)
            for row in [4, 160] {
                let i = row * CVPixelBufferGetBytesPerRow(image) + 4 * 300
                // Six frames of margin, six more of video delay at 2×, then
                // white, gray and the loop back to white. Neutral colors avoid
                // differences in SD/HD color matrices after two H.264 encodes.
                let expected = frame < 12 ? 0 : (18..<24).contains(frame) ? 64 : 128
                #expect(abs(Int(base[i + 2]) - expected) < 14)
                #expect(abs(Int(base[i + 1]) - expected) < 14)
            }
            frame += 1
        }
        #expect(frame == 30)
    }
}

private final class VideoLinkProtocol: URLProtocol {
    static let movie = URL.temporaryDirectory.appending(component: "\(UUID()).mp4")
    static let youTubeMovie = URL.temporaryDirectory.appending(component: "\(UUID()).mp4")

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            let url = try #require(request.url)
            var status = 200
            var headers = ["Content-Type": "video/mp4"]
            var data: Data
            if url.path == "/complete" {
                data = try Data(contentsOf: Self.youTubeMovie)
            } else if url.host() == "media.example.org" {
                let movie = try Data(contentsOf: Self.youTubeMovie)
                let range = try #require(request.value(forHTTPHeaderField: "Range"))
                let start = try #require(Int(range.dropFirst(6).prefix(while: { $0.isNumber })))
                let split = movie.count / 2
                try #require(start == 0 || start == split)
                let end = start == 0 ? split : movie.count
                let reported = url.path == "/broken" && start > 0 ? 0 : start
                status = 206
                headers["Content-Range"] = "bytes \(reported)-\(end - 1)/\(movie.count)"
                data = movie.subdata(in: start..<end)
            } else {
                data = try Data(contentsOf: Self.movie)
                if url.path != "/clip.mp4" { headers["Content-Type"] = "text/html" }
            }
            headers["Content-Length"] = String(data.count)
            let response = try #require(
                HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers))
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

extension BackgroundVideoTests {
    @Test func importsFileLinksOnceAndRejectsWebPages() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else { return }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [VideoLinkProtocol.self]
        let session = URLSession(configuration: config)
        let folder = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer {
            session.invalidateAndCancel()
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: VideoLinkProtocol.movie)
        }
        try await clip(at: VideoLinkProtocol.movie)
        let url = try VideoImport.link("https://example.com/clip.mp4?token=temporary")
        let movie = try await VideoImport.prepare(url, session: session, directory: folder)
        #expect(movie.name == "clip.mp4")
        #expect(try movie.data == Data(contentsOf: VideoLinkProtocol.movie))
        let page = try VideoImport.link("https://example.com/watch")
        await #expect(throws: VideoError.self) {
            try await VideoImport.prepare(page, session: session, directory: folder)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        try FileManager.default.removeItem(at: VideoLinkProtocol.movie)
        var project = Project()
        project.settings.nocturne.video.embed(movie)
        let saved = try project.encoded()
        #expect(saved.range(of: Data("token=temporary".utf8)) == nil)
        #expect(try Project.read(saved).settings.nocturne.video.embedded == movie)
    }

    @MainActor @Test func youTubeImportSavesOnlyCompleteMovies() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else { return }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [VideoLinkProtocol.self]
        let session = URLSession(configuration: config)
        let folder = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer {
            session.invalidateAndCancel()
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: VideoLinkProtocol.youTubeMovie)
        }
        try await clip(at: VideoLinkProtocol.youTubeMovie)
        let source = try VideoImport.link("https://youtu.be/aB_12-xyZ90?si=test")
        let stream = try #require(URL(string: "https://media.example.org/stream?temporary=token"))
        let broken = try #require(URL(string: "https://media.example.org/broken"))
        let resolver: @Sendable (String) async throws -> YouTubeVideo = { id in
            #expect(id == "aB_12-xyZ90")
            return YouTubeVideo(url: stream, title: "../Title: Remix")
        }
        var updates = [Double]()
        let movie = try await VideoImport.prepare(
            source, session: session, directory: folder, resolveYouTube: resolver, progress: { updates.append($0) })
        #expect(movie.name == "-Title- Remix.mp4")
        #expect(try movie.data == Data(contentsOf: VideoLinkProtocol.youTubeMovie))
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        var project = Project()
        project.settings.nocturne.video.embed(movie)
        let bytes = try project.encoded()
        #expect(bytes.range(of: Data("temporary=token".utf8)) == nil)
        #expect(try Project.read(bytes).settings.nocturne.video.embedded == movie)
        #expect(updates.count == 2 && updates.last == 1)

        await #expect(throws: VideoError.self) {
            try await VideoImport.prepare(
                source, session: session, directory: folder,
                resolveYouTube: { _ in YouTubeVideo(url: broken, title: nil) })
        }
        let cancelled = Task {
            try await VideoImport.prepare(
                source, session: session, directory: folder, resolveYouTube: resolver,
                progress: { _ in withUnsafeCurrentTask { $0?.cancel() } })
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)

        // Some servers ignore the initial range and return the full movie.
        let complete = try #require(URL(string: "https://media.example.org/complete"))
        let whole = try await VideoImport.prepare(
            source, session: session, directory: folder,
            resolveYouTube: { _ in YouTubeVideo(url: complete, title: nil) })
        #expect(whole.name == "YouTube aB_12-xyZ90.mp4")
        #expect(whole.data == movie.data)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @MainActor @Test func liveSampleFollowsPauseRapidSeeksAndLoop() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let source = URL.temporaryDirectory.appending(component: "\(UUID()).mp4")
        defer { try? FileManager.default.removeItem(at: source) }
        try await clip(at: source)
        let movie = try await VideoImport.prepare(source)
        try FileManager.default.removeItem(at: source)
        let options = BackgroundVideo(embedded: movie, offset: -0.25, loop: true)
        let live = LiveVideo(source: try #require(options.source), device: device)
        func request(_ time: Double, playing: Bool = false) -> VideoFrame? {
            live.frame(at: time, options: options, playing: playing) { error in
                if let error { Issue.record(error) }
            }
        }
        func waitForFrame(_ time: Double, playing: Bool = false) async throws -> VideoFrame {
            let target = try #require(options.time(at: time, duration: 1))
            for _ in 0..<200 {
                if let frame = request(time, playing: playing), frame.covers(target) { return frame }
                try await Task.sleep(for: .milliseconds(5))
            }
            throw VideoError(message: "Timed out waiting for video.")
        }
        _ = request(0.25)
        _ = request(1.15)
        let paused = try await waitForFrame(0.52)
        #expect(request(0.52) === paused)
        #expect(request(0) == nil)
        let last = try await waitForFrame(1.24, playing: true)
        #expect(last.covers(0.99))
        let first = try await waitForFrame(1.25, playing: true)
        #expect(first.start == 0)
        let seek = try await waitForFrame(0.65)
        #expect(seek.covers(0.4))
    }
}

extension BackgroundVideoTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CASCANTO_TEST_YOUTUBE_URL"] != nil))
    func importYouTubeAndExportFromReopenedProject() async throws {
        let text = try #require(ProcessInfo.processInfo.environment["CASCANTO_TEST_YOUTUBE_URL"])
        let source = try VideoImport.link(text)
        _ = try #require(try YouTubeVideo.id(in: source))
        let device = try #require(MTLCreateSystemDefaultDevice())
        let directory = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let movie = try await VideoImport.prepare(source, directory: directory)
        var project = Project()
        project.settings.scoreStyle = .nocturne
        project.settings.nocturne.video.embed(movie)
        let settings = try Project.read(project.encoded()).settings
        let saved = try #require(settings.backgroundVideo?.embedded)
        #expect(saved.name.hasSuffix(".mp4") && saved.data == movie.data)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        let reader = try await VideoReader(source: .embedded(saved), device: device)
        let duration = await reader.duration
        let middle = duration / 2
        #expect(try await reader.frame(at: middle).covers(middle))
        let last = try await reader.frame(at: duration - 0.001)
        #expect(last.covers(duration - 0.001))
        #expect(duration - last.start < 1)
        let song = try Song(
            id: UUID(), ppq: 500, tracks: 1,
            notes: [Note(tick: 0, off: 500, pitch: 60, track: 0, channel: 0, velocity: 100)],
            tempos: [0: 500000], meters: [0: Meter()], keys: [0: 0], markers: [], controls: [])
        let output = MovieSettings(
            width: 320, height: 240, fps: 24, includeAudio: false, leadingMargin: 0, trailingMargin: 0)
        let result = directory.appending(component: "Export.mp4")
        try await MovieExport(song: song, settings: settings, video: output).write(to: result)
        let export = try await VideoReader(source: .linked(result), device: device)
        #expect(try await export.frame(at: 0).covers(0))
    }
}
