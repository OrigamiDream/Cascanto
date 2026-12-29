import AVFoundation
import AppKit
import Metal
import Testing

@testable import Cascanto

@Suite(.serialized)
struct MovieExportTests {
    private func phrase() throws -> Song {
        try Song(
            id: UUID(), ppq: 500, tracks: 1,
            notes: [
                Note(tick: 250, off: 500, pitch: 60, track: 0, channel: 0, velocity: 90),
                Note(tick: 1100, off: 1500, pitch: 76, track: 0, channel: 0, velocity: 95),
            ], tempos: [0: 500_000], meters: [0: Meter(count: 2)], keys: [0: 0], markers: [], controls: [])
    }

    @Test func zeroMarginsStillAllowTheLastStrikeAndLastReleaseToFade() throws {
        let song = try Song(
            id: UUID(), ppq: 500, tracks: 1,
            notes: [
                Note(tick: 0, off: 1000, pitch: 60, track: 0, channel: 0, velocity: 90),
                Note(tick: 900, off: 950, pitch: 76, track: 0, channel: 0, velocity: 95),
            ], tempos: [0: 500_000], meters: [0: Meter(count: 2)], keys: [0: 0], markers: [], controls: [])
        var settings = Settings()
        settings.rate = 2
        settings.look.trailLength = 1.5
        let video = MovieSettings(fps: 30, leadingMargin: 0, trailingMargin: 0)
        func count() -> Int { MovieExport(song: song, settings: settings, video: video).frameCount }
        // The last attack is at 0.45 s and the held bass key releases at 0.5 s.
        #expect(count() == 60)
        settings.divider = 1
        #expect(count() == 15)
        settings.divider = 0
        #expect(count() == 60)
        settings.trails = false
        #expect(count() == 22)
        settings.glow = 0
        #expect(count() == 15)
    }

    @Test(arguments: AudioChannels.allCases)
    func exportsBothRegionsAndSynchronizedSoundAtPlaybackSpeed(channels: AudioChannels) async throws {
        guard MTLCreateSystemDefaultDevice() != nil else { return }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        var settings = Settings()
        settings.rate = 1.5
        settings.divider = 0.4
        settings.score.bars = 2
        settings.repeatSong = true
        settings.look.background = Tint(0.02, 0.08, 0.35)
        settings.look.trailLength = 1.5
        let video = MovieSettings(
            width: 640, height: 360, fps: 24, audioChannels: channels, leadingMargin: 1.5, trailingMargin: 0.5)
        try await MovieExport(song: phrase(), settings: settings, video: video).write(to: url)
        let asset = AVURLAsset(url: url)
        let movies = try await asset.loadTracks(withMediaType: .video)
        let sounds = try await asset.loadTracks(withMediaType: .audio)
        let track = try #require(movies.first)
        let audio = try #require(sounds.first)
        let duration = try await asset.load(.duration)
        // The last trail ends at 1.5 + 1.1 / 1.5 + 1.5 seconds, after the
        // requested 3⅓ seconds. Frame 90 is the first clear frame.
        #expect(abs(duration.seconds - 91.0 / 24) < 0.002)
        let size = try await track.load(.naturalSize)
        #expect(size == CGSize(width: 640, height: 360))
        let fps = try await track.load(.nominalFrameRate)
        #expect(abs(fps - 24) < 0.001)
        let decoded = try DecodedMovie(asset: asset, track: track, audio: audio)
        var frame = 0
        let piano = PianoLayout(range: settings.keys, extent: 60...76, width: 640)
        while let buffer = decoded.frames.copyNextSampleBuffer() {
            #expect(abs(buffer.presentationTimeStamp.seconds - Double(frame) / 24) < 0.001)
            let image = try #require(buffer.imageBuffer)
            CVPixelBufferLockBaseAddress(image, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
            let base = try #require(CVPixelBufferGetBaseAddress(image)).assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(image)
            // Paper, the customized roll just below the split, and white keys.
            #expect(base[130 * stride + 4] > 220)
            #expect(Int(base[155 * stride + 4]) > Int(base[155 * stride + 6]) + 35)
            #expect(base[350 * stride + 12] > 140)
            // The first key turns purple four frames after the 36-frame lead-in.
            let green = base[350 * stride + Int(piano[60].middle) * 4 + 1]
            #expect((green < 155) == (40..<44).contains(frame))
            // Sparks above the last key are still visible at the requested
            // cutoff and gone by the end of the extended movie.
            if frame == 80 || frame == 90 {
                let x = Int(piano[76].middle)
                var red: UInt8 = 0
                // Stay above the full-height roll's strike line at y = 288.
                for row in 200..<280 {
                    for column in (x - 40)...(x + 40) {
                        red = max(red, base[row * stride + column * 4 + 2])
                    }
                }
                #expect((red > 45) == (frame == 80))
            }
            frame += 1
        }
        #expect(frame == 91)
        let (onset, lastSound) = try decoded.soundTimes(expectedChannels: channels == .mono ? 1 : 2)
        #expect(abs(onset - (video.leadingMargin + 0.25 / settings.rate)) < 0.01)
        #expect(lastSound > 2.55)
    }

    @Test func mutedOpeningTrackLeavesTheOtherTrackOnTimeInTheMovie() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else { return }
        let url = URL.temporaryDirectory.appendingPathComponent("\(UUID()).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let opening: [UInt8] = [0, 0x90, 60, 90, 48, 0x80, 60, 0, 0, 255, 47, 0]
        let later: [UInt8] = [96, 0x90, 76, 95, 48, 0x80, 76, 0, 0, 255, 47, 0]
        var file = SongFile(name: "Tracks", data: Data(smf([opening, later], ppq: 96)))
        file.mutedLines = [0]
        let song = try SongDecoder().decode(file)
        let video = MovieSettings(width: 640, height: 360, fps: 24, leadingMargin: 0, trailingMargin: 0)
        try await MovieExport(song: song, settings: Settings(), video: video).write(to: url)
        let asset = AVURLAsset(url: url)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let audio = try #require(try await asset.loadTracks(withMediaType: .audio).first)
        let decoded = try DecodedMovie(asset: asset, track: track, audio: audio)
        let piano = PianoLayout(range: .piano, extent: 76...76, width: 640)
        var frame = 0
        while let buffer = decoded.frames.copyNextSampleBuffer() {
            defer { frame += 1 }
            guard frame == 3 || frame == 15 else { continue }
            let image = try #require(buffer.imageBuffer)
            CVPixelBufferLockBaseAddress(image, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
            let base = try #require(CVPixelBufferGetBaseAddress(image)).assumingMemoryBound(to: UInt8.self)
            let row = 350 * CVPixelBufferGetBytesPerRow(image)
            // The muted key stays white. The other key lights up on its own beat.
            #expect(base[row + Int(piano[60].middle) * 4 + 1] > 155)
            #expect((base[row + Int(piano[76].middle) * 4 + 1] < 155) == (frame == 15))
        }
        #expect(frame > 15)
        #expect(try abs(decoded.soundTimes(expectedChannels: 2).first - 0.5) < 0.01)
    }

    @Test func movieHidesMutedNotesFromScoreRangeAndEffectsEvenWithoutAudio() throws {
        var song = try Song(
            id: UUID(), ppq: 500, tracks: 2,
            notes: [
                Note(tick: 0, off: 200, pitch: 60, track: 0, channel: 0, velocity: 80),
                Note(tick: 950, off: 1000, pitch: 115, track: 1, channel: 0, velocity: 80),
            ], tempos: [0: 500_000], meters: [0: Meter(count: 2)], keys: [0: 0], markers: [], controls: [])
        var settings = Settings()
        settings.look.trailLength = 1.5
        let video = MovieSettings(fps: 30, includeAudio: false, leadingMargin: 0, trailingMargin: 0)
        func heads(_ song: Song) throws -> [InkHead] {
            let key = SystemKey(id: song.revision, first: 0, width: 1600, height: 580, options: settings.score)
            return try Engraver().render(song: song, key: key).heads
        }
        song.mutedLines = [16]
        let movie = song.forMovie(checkCancellation: {})
        #expect(movie.extent == 60...60 && movie.lastNoteEnd == 0.2)
        #expect(movie.duration == song.duration && movie.revision != song.revision)
        #expect(try heads(movie).count == 1)
        #expect(MovieExport(song: song, settings: settings, video: video).frameCount == 46)
        #expect(MovieExport(song: movie, settings: settings, video: video).frameCount == 46)
        song.mutedLines = [0, 16]
        let empty = song.forMovie(checkCancellation: {})
        #expect(empty.notes.isEmpty && empty.audio.strikes.isEmpty)
        #expect(try heads(empty).isEmpty)
        #expect(MovieExport(song: song, settings: settings, video: video).frameCount == 30)
        #expect(song.notes.count == 2 && song.extent == 60...115)
    }

    @Test func videoOnlySkipsMissingBankAndReplacesDestinationAfterSuccess() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else { return }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let original = Data("original".utf8)
        try original.write(to: url)
        var settings = Settings()
        settings.soundFont = url.appendingPathExtension("sf2")
        settings.divider = 0
        let song = try phrase()
        var video = MovieSettings(width: 360, height: 640, fps: 25, quality: .high)
        await #expect(throws: CocoaError.self) {
            try await MovieExport(song: song, settings: settings, video: video).write(to: url)
        }
        #expect(try Data(contentsOf: url) == original)
        video.includeAudio = false
        try await MovieExport(song: song, settings: settings, video: video).write(to: url)
        let asset = AVURLAsset(url: url)
        let sounds = try await asset.loadTracks(withMediaType: .audio)
        #expect(sounds.isEmpty)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try #require(tracks.first)
        let size = try await track.load(.naturalSize)
        #expect(size == CGSize(width: 360, height: 640))
        let duration = try await asset.load(.duration)
        // Two full 2/4 bars, including the final rest, plus the 1 s and 2 s margins.
        #expect(abs(duration.seconds - 5) < 0.002)
    }

    @Test func cancellingDuringEncodingPreservesDestination() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else { return }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let original = Data("original".utf8)
        try original.write(to: url)
        let song = try SongDecoder().decode(Example.daybreak.file)
        let movie = MovieExport(song: song, settings: Settings(), video: MovieSettings())
        let job = Task {
            try await movie.write(to: url) { progress in
                if progress > 0 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        await #expect(throws: CancellationError.self) { try await job.value }
        #expect(try Data(contentsOf: url) == original)
    }

    @MainActor @Test func playbackAndExportCanLoadTheSameBankTogether() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else { return }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let piano = Piano()
        let rate = piano.engine.outputNode.outputFormat(forBus: 0).sampleRate
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: rate > 0 ? rate : 48_000, channels: 2))
        try piano.engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
        defer { piano.stop() }
        let song = try phrase()
        let video = MovieSettings(width: 640, height: 360, fps: 30)
        var settings = Settings()
        if let path = ProcessInfo.processInfo.environment["CASCANTO_TEST_GM_SOUNDFONT"] {
            settings.instruments = .generalMIDI
            settings.bankChoice = .file(URL(fileURLWithPath: path))
            settings.channelPrograms[0] = .standard(channel: 0, program: 40)
        } else if let path = ProcessInfo.processInfo.environment["CASCANTO_TEST_SOUNDFONT"] {
            settings.bankChoice = .file(URL(fileURLWithPath: path))
        }
        let movie = MovieExport(song: song, settings: settings, video: video)
        async let export: Void = movie.write(to: url)
        _ = try await piano.play(song, at: 0, settings: settings)
        try await export
        #expect(piano.playbackError == nil && piano.bufferedFrames > 0)
        let tracks = try await AVURLAsset(url: url).loadTracks(withMediaType: .audio)
        #expect(tracks.count == 1)
    }

    @MainActor @Test func backgroundExportKeepsTheNativeToolbarButtonAndRestoresItsIcon() async throws {
        _ = NSApplication.shared
        let controller = StudioWindow(window: NSWindow())
        defer { controller.close() }
        let player = Player(output: TestOutput())
        let file = Example.daybreak.file
        player.project.files = [file]
        player.song = try SongDecoder().decode(file)
        controller.installToolbar(player)
        let toolbar = try #require(controller.window?.toolbar)
        let id = NSToolbarItem.Identifier("ExportMovie")
        let url = URL.temporaryDirectory.appending(path: "\(UUID()).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        player.showExport(.mp4)
        player.export.start(to: url, for: player, settings: player.settings)
        player.export.isPresented = false

        // Create an item during export, as when restoring it via Customize Toolbar.
        let button = try #require(
            controller.toolbar(toolbar, itemForItemIdentifier: id, willBeInsertedIntoToolbar: true))
        let action = try #require(button.action)
        let ring = try #require(button.image)
        #expect(button.view == nil && ring.isTemplate && button.toolTip?.contains("progress") == true)
        #expect(controller.validateToolbarItem(button))
        #expect(NSApp.sendAction(action, to: button.target, from: button))
        #expect(player.export.isPresented && player.export.destination == url)
        player.export.isPresented = false
        player.showExport(.midi)
        #expect(player.export.format == .mp4 && player.export.destination == url)
        player.export.cancel()
        await player.export.task?.value
        for _ in 0..<50 where button.image === ring { try await Task.sleep(for: .milliseconds(10)) }
        #expect(player.export.activeProgress == nil && player.export.destination == nil)
        #expect(button.view == nil && button.action == action && button.image !== ring)
        #expect(button.image?.accessibilityDescription == "Export")
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @MainActor @Test func exportDialogValidatesCustomSizesWithoutEditingTheProject() throws {
        let player = Player(output: TestOutput())
        let file = Example.daybreak.file
        player.project.files = [file]
        player.song = try SongDecoder().decode(file)
        player.inspectorTab = .sound
        var edited = false
        player.changed = { _ in edited = true }
        player.showExport()
        #expect(player.export.isPresented && !player.inspector && player.inspectorTab == .sound)
        #expect(player.export.video.audioChannels == .stereo)
        player.export.audioChannels = .mono
        player.export.includeAudio = false
        #expect(!player.export.video.includeAudio)
        player.export.includeAudio = true
        #expect(player.export.video.audioChannels == .mono)
        #expect(player.export.video.leadingMargin == 1 && player.export.video.trailingMargin == 2)
        #expect(player.export.video.fadeBackgroundVideo)
        player.export.fadeBackgroundVideo = false
        #expect(player.export.video.videoFade(startingAt: 1) == nil)
        player.export.fadeBackgroundVideo = true
        player.export.leadingMargin = 1.5
        player.export.trailingMargin = 0
        #expect(player.export.video.leadingMargin == 1.5 && player.export.video.trailingMargin == 0)
        #expect(player.export.video.videoFade(startingAt: 1) == nil)
        #expect(!MovieSettings(leadingMargin: -1).valid)
        #expect(!MovieSettings(trailingMargin: .infinity).valid)
        for size in ExportSession.Resolution.allCases {
            player.export.resolution = size
            #expect(player.export.video.valid)
        }
        player.export.resolution = .custom
        player.export.customHeight = "3840"
        for width in ["", "-1", "abc", "1", "1081", "3840", String(Int.max)] {
            player.export.customWidth = width
            #expect(!player.export.video.valid)
        }
        player.export.customWidth = "2160"
        #expect(player.export.video.valid)
        #expect(!edited)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CASCANTO_MOVIE_AUDIT"] != nil))
    func daybreakMovie() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["CASCANTO_MOVIE_AUDIT"])
        let song = try SongDecoder().decode(Example.daybreak.file)
        try await MovieExport(song: song, settings: Settings(), video: MovieSettings())
            .write(to: URL(fileURLWithPath: path))
    }
}

/// Decode the encoded tracks in both full-song and Shorts export tests.
struct DecodedMovie {
    let frames: AVAssetReaderTrackOutput
    private let reader: AVAssetReader
    private let samples: AVAssetReaderTrackOutput

    init(asset: AVAsset, track: AVAssetTrack, audio: AVAssetTrack) throws {
        reader = try AVAssetReader(asset: asset)
        frames = AVAssetReaderTrackOutput(
            track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        samples = AVAssetReaderTrackOutput(
            track: audio,
            outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ])
        reader.add(frames)
        reader.add(samples)
        try #require(reader.startReading())
    }

    func soundTimes(expectedChannels: Int) throws -> (first: Double, last: Double) {
        var first: Double?
        var last = 0.0
        while let buffer = samples.copyNextSampleBuffer() {
            try buffer.withAudioBufferList { list, _ in
                let channels = Int(list[0].mNumberChannels)
                try #require(channels == expectedChannels)
                let values = UnsafeBufferPointer<Int16>(list[0])
                let start = buffer.presentationTimeStamp.seconds
                if first == nil, let i = values.firstIndex(where: { abs(Int($0)) > 80 }) {
                    first = start + Double(i / channels) / 48_000
                }
                if let i = values.lastIndex(where: { abs(Int($0)) > 80 }) {
                    last = start + Double(i / channels) / 48_000
                }
            }
        }
        try #require(reader.status == .completed)
        return (try #require(first), last)
    }
}
