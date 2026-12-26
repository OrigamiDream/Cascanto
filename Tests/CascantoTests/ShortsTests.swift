import AVFoundation
import AppKit
import Metal
import Testing

@testable import Cascanto

@Suite(.serialized)
struct ShortsTests {
    @Test(arguments: MovieSettings.frameRates)
    func handlesRespectOutputTimeAndSongEdges(fps: Int) {
        for rate in [0.25, 1, 1.75, 2] {
            var clip = ShortsClip(duration: 100, rate: rate, fps: fps, position: 10 * rate)
            #expect(clip.duration == 30)
            #expect(clip.songStart == 10 * rate && clip.songEnd == 40 * rate)
            clip.moveStart(to: 4 * fps)
            #expect(clip.end == 34 * fps)
            clip.moveStart(to: 8 * fps)
            #expect(clip.duration == 26)
            clip.moveEnd(to: clip.totalFrames)
            #expect(clip.duration == 30)
            clip.moveEnd(to: -1)
            #expect(clip.frameCount == 1)
            clip.moveStart(to: clip.totalFrames + 1)
            #expect(clip.frameCount == 1 && clip.end == clip.totalFrames)
            clip.moveStart(to: -100)
            #expect(clip.start == 0 && clip.duration == 30)
            clip.slide(to: clip.totalFrames)
            #expect(clip.end == clip.totalFrames && clip.duration == 30)
        }
        let short = ShortsClip(duration: 3, rate: 1.5, fps: fps, position: 3)
        #expect(short.start == 0 && short.duration == 2)
    }

    @MainActor @Test func transportStopsAndRestartsInsideTheClip() async throws {
        let output = TestOutput()
        let player = Player(output: output)
        defer { player.cleanup() }
        player.settings.repeatSong = true
        let song = try SongDecoder().decode(Example.daybreak.file)
        player.song = song
        var clip = ShortsClip(duration: song.duration, rate: 1, fps: 30, position: 2)
        clip.moveEnd(to: 90)
        player.clip = clip
        player.seek(0)
        #expect(player.position == 2)
        output.deviceTime = { _ in 5 }
        player.play()
        await player.preparing?.value
        #expect(output.clip == clip)
        #expect(player.time() == 3)
        for _ in 0..<100 where player.playing { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!player.playing && player.position == 3)
        #expect(output.starts.count == 1)
        player.play()
        await player.preparing?.value
        #expect(output.starts.map(\.position) == [2, 2])
    }

    @MainActor @Test func editorUsesAnIsolatedSnapshotAndSeparateToolbarGroup() throws {
        _ = NSApplication.shared
        let controller = StudioWindow(window: NSWindow())
        defer { controller.close() }
        let source = Player(output: TestOutput())
        defer { source.cleanup() }
        let toolbar = NSToolbar()
        let ids = controller.toolbarDefaultItemIdentifiers(toolbar)
        let index = try #require(ids.firstIndex(of: NSToolbarItem.Identifier("AddMIDI")))
        #expect(ids[index - 1] == .space && ids[index - 2].rawValue == "Shorts")
        let button = try #require(
            controller.toolbar(toolbar, itemForItemIdentifier: ids[index - 2], willBeInsertedIntoToolbar: true))
        #expect(button.image?.isTemplate == true)
        #expect(!controller.validateToolbarItem(button))
        let file = Example.daybreak.file
        source.project.files = [file]
        source.song = try SongDecoder().decode(file)
        source.position = 3
        source.settings.rate = 1.5
        source.export.fps = 24
        source.export.resolution = .custom
        source.export.customWidth = "1440"
        source.export.customHeight = "1080"
        source.showShorts()
        let session = try #require(source.shorts)
        #expect(session.clip.fps == 24 && session.clip.songStart == 3)
        #expect(session.design.performance == CGSize(width: 1080, height: 810))
        #expect(session.player.song?.revision == source.song?.revision)
        session.design.title = "Edited"
        session.player.position = 6
        #expect(source.position == 3 && source.current?.name == file.name)
        #expect(source.export.destination == nil && source.clip == nil)
    }

    @Test func fadesUseClipTimeAfterSeekingAndSilencePastTheCut() throws {
        var clip = ShortsClip(duration: 10, rate: 2, fps: 30, position: 2)
        clip.moveEnd(to: 60)
        clip.fadeIn = 0.25
        clip.fadeOut = 0.5
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let block = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_512))
        block.frameLength = block.frameCapacity
        for channel in 0..<2 { block.floatChannelData![channel].update(repeating: 1, count: Int(block.frameLength)) }
        var envelope = AudioEnvelope(clip: clip, position: clip.songStart, sampleRate: 48_000)
        envelope.apply(to: block)
        for channel in 0..<2 {
            let wave = block.floatChannelData![channel]
            #expect(wave[0] == 0 && wave[6_000] == 0.5 && wave[12_000] == 1)
            #expect(wave[35_999] == 0.5 && wave[47_999] == 0 && wave[48_100] == 0)
        }
        var seek = AudioEnvelope(clip: clip, position: 3.5, sampleRate: 48_000)
        block.floatChannelData![0][0] = 1
        seek.apply(to: block)
        #expect(abs(block.floatChannelData![0][0] - 0.5) < 0.001)
    }

    @Test func portraitExportUsesTheSelectionAndBurnsInBothCaptions() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else { return }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let song = try Song(
            id: UUID(), ppq: 500, tracks: 1,
            notes: [
                Note(tick: 0, off: 100, pitch: 60, track: 0, channel: 0, velocity: 90),
                Note(tick: 1500, off: 1950, pitch: 76, track: 0, channel: 0, velocity: 95),
            ], tempos: [0: 500_000], meters: [0: Meter()], keys: [0: 0], markers: [], controls: [])
        var settings = Settings()
        settings.rate = 2
        settings.divider = 0
        settings.look.background = Tint(0.1, 0.15, 0.65)
        var clip = ShortsClip(duration: song.duration, rate: 2, fps: 24, position: 1)
        clip.fadeOut = 0.1
        let video = MovieSettings(fps: 24, leadingMargin: 4, trailingMargin: 5)
        var design = ShortsDesign(video: video, title: "Test Title")
        design.subtitle = "Lower caption · 字幕"
        let movie = MovieExport(
            song: song, settings: settings, video: video, short: ShortsMovie(clip: clip, design: design))
        #expect(movie.frameCount == 12)
        try await movie.write(to: url)
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        #expect(abs(duration.seconds - 0.5) < 0.002)
        let videos = try await asset.loadTracks(withMediaType: .video)
        let track = try #require(videos.first)
        let size = try await track.load(.naturalSize)
        #expect(size == CGSize(width: 1080, height: 1920))
        let sounds = try await asset.loadTracks(withMediaType: .audio)
        let decoded = try DecodedMovie(asset: asset, track: track, audio: #require(sounds.first))
        let frame = try #require(decoded.frames.copyNextSampleBuffer()?.imageBuffer)
        CVPixelBufferLockBaseAddress(frame, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
        let base = try #require(CVPixelBufferGetBaseAddress(frame)).assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(frame)
        func containsWhite(_ rows: Range<Int>) -> Bool {
            for y in rows {
                for x in 50..<1030 where base[y * stride + x * 4 + 1] > 220 { return true }
            }
            return false
        }
        #expect(containsWhite(200..<450) && containsWhite(1460..<1750))
        #expect(base[100 * stride] < 10 && base[1800 * stride] < 10)
        #expect(base[650 * stride + 32] < 10 && base[665 * stride + 32] > 130)
        var count = 1
        while decoded.frames.copyNextSampleBuffer() != nil { count += 1 }
        #expect(count == movie.frameCount)
        let onset = try decoded.soundTimes().first
        #expect(abs(onset - 0.25) < 0.01)
    }
}
