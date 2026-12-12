import AVFoundation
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

    @Test func exportsBothRegionsAndSynchronizedSoundAtPlaybackSpeed() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else { return }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        var settings = Settings()
        settings.rate = 1.5
        settings.divider = 0.4
        settings.score.bars = 2
        settings.repeatSong = true
        settings.look.background = Tint(0.02, 0.08, 0.35)
        let video = MovieSettings(width: 640, height: 360, fps: 24)
        try await MovieExport(song: phrase(), settings: settings, video: video).write(to: url)
        let asset = AVURLAsset(url: url)
        let movies = try await asset.loadTracks(withMediaType: .video)
        let sounds = try await asset.loadTracks(withMediaType: .audio)
        let track = try #require(movies.first)
        let audio = try #require(sounds.first)
        let duration = try await asset.load(.duration)
        #expect(abs(duration.seconds - 1) < 0.002)
        let size = try await track.load(.naturalSize)
        #expect(size == CGSize(width: 640, height: 360))
        let fps = try await track.load(.nominalFrameRate)
        #expect(abs(fps - 24) < 0.001)
        let reader = try AVAssetReader(asset: asset)
        let frames = AVAssetReaderTrackOutput(
            track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        let samples = AVAssetReaderTrackOutput(
            track: audio,
            outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ])
        reader.add(frames)
        reader.add(samples)
        try #require(reader.startReading())
        var frame = 0
        let piano = PianoLayout(range: settings.keys, extent: 60...76, width: 640)
        while let buffer = frames.copyNextSampleBuffer() {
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
            // The first key turns purple on frame 4 and releases on frame 8.
            let green = base[350 * stride + Int(piano[60].middle) * 4 + 1]
            #expect((green < 155) == (4..<8).contains(frame))
            frame += 1
        }
        #expect(frame == 24)
        var firstSound: Double?
        while let buffer = samples.copyNextSampleBuffer() {
            try buffer.withAudioBufferList { list, _ in
                let values = UnsafeBufferPointer<Int16>(list[0])
                if firstSound == nil, let i = values.firstIndex(where: { abs(Int($0)) > 80 }) {
                    firstSound = buffer.presentationTimeStamp.seconds + Double(i / 2) / 48_000
                }
            }
        }
        try #require(reader.status == .completed)
        let onset = try #require(firstSound)
        #expect(abs(onset - 0.25 / settings.rate) < 0.01)
    }

    @Test func videoOnlySkipsMissingBankAndReplacesDestinationAfterSuccess() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else { return }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let original = Data("original".utf8)
        try original.write(to: url)
        var settings = Settings()
        settings.soundFont = url.appendingPathExtension("sf2")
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
        #expect(abs(duration.seconds - 38.0 / 25) < 0.002)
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
        let movie = MovieExport(song: song, settings: Settings(), video: video)
        async let export: Void = movie.write(to: url)
        _ = try await piano.play(song, at: 0, settings: Settings())
        try await export
        #expect(piano.playbackError == nil && piano.bufferedFrames > 0)
        let tracks = try await AVURLAsset(url: url).loadTracks(withMediaType: .audio)
        #expect(tracks.count == 1)
    }

    @MainActor @Test func inspectorValidatesCustomSizesWithoutEditingTheProject() {
        let player = Player()
        var edited = false
        player.changed = { _ in edited = true }
        player.showExport()
        #expect(player.inspector && player.inspectorTab == .export)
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
