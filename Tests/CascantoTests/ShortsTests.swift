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
        #expect(ids[index - 3].rawValue == "ExportMovie" && ids.filter { $0.rawValue == "ExportMovie" }.count == 1)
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
        source.export.audioChannels = .mono
        source.export.resolution = .custom
        source.export.customWidth = "1440"
        source.export.customHeight = "1080"
        let document = CascantoDocument()
        defer { document.close() }
        document.displayName = "New arrangement"
        #expect(document.projectName == "New arrangement")
        document.fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("Evening.Study.cascanto")
        source.showShorts(projectName: document.projectName)
        let session = try #require(source.shorts)
        source.showExport(.midi)
        #expect(!source.export.isPresented && source.export.format == .mp4)
        #expect(session.design.title == "Evening.Study")
        #expect(session.clip.fps == 24 && session.clip.songStart == 3)
        #expect(session.audioChannels == .mono && session.player.clip?.audioChannels == .mono)
        session.audioChannels = .stereo
        #expect(session.movie.clip.audioChannels == .stereo && session.player.clip == session.movie.clip)
        #expect(source.export.audioChannels == .mono)
        #expect(session.design.performance == CGSize(width: 1080, height: 810))
        #expect(session.player.song?.revision == source.song?.revision)
        session.design.title = "Edited"
        session.player.clock = Playhead(position: 3, hostTime: CACurrentMediaTime(), rate: 1.5)
        session.setFade(\.video.fadeOut, seconds: 0.48)
        #expect(session.player.clock != nil)
        #expect(session.movie.clip.video.fadeOut == 0.5 && session.movie.clip.audio.fadeOut == 1.5)
        session.player.clock = nil
        session.player.position = 6
        #expect(source.position == 3 && source.current?.name == file.name)
        #expect(source.export.destination == nil && source.clip == nil)
    }

    @MainActor private func shortsSource() throws -> Player {
        let source = Player(output: TestOutput())
        let file = Example.daybreak.file
        source.project.files = [file]
        source.song = try SongDecoder().decode(file)
        return source
    }

    @MainActor @Test func shortsProgressButtonReopensTheOriginalClipAfterAPlaylistChange() async throws {
        _ = NSApplication.shared
        let controller = StudioWindow(window: NSWindow())
        defer { controller.close() }
        let source = try shortsSource()
        defer { source.cleanup() }
        controller.installToolbar(source)
        let toolbar = try #require(controller.window?.toolbar)
        let url = URL.temporaryDirectory.appending(path: "\(UUID()).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        source.showShorts(projectName: "Study")
        let session = try #require(source.shorts)
        session.page = .preview
        session.design.subtitle = "Piano"
        session.export.start(to: url, for: session.player, settings: session.player.settings, short: session.movie)
        let task = try #require(session.export.task)
        source.showingShorts = false
        #expect(!source.hasEditorSheet && source.canShowShorts && source.canShowExport)
        source.showExport(.midi)
        #expect(source.export.isPresented && source.export.activeProgress == nil)
        source.export.isPresented = false
        source.clock = Playhead(position: 1, hostTime: CACurrentMediaTime(), rate: 1)
        source.showShorts()
        #expect(source.playing && source.shorts === session)
        source.showingShorts = false
        source.remove(0)
        #expect(source.current == nil && !task.isCancelled && source.canShowShorts)

        let id = NSToolbarItem.Identifier("Shorts")
        let button = try #require(
            controller.toolbar(toolbar, itemForItemIdentifier: id, willBeInsertedIntoToolbar: true))
        let action = try #require(button.action)
        let ring = try #require(button.image)
        #expect(button.view == nil && ring.isTemplate && button.toolTip?.contains("progress") == true)
        #expect(controller.validateToolbarItem(button))
        #expect(NSApp.sendAction(action, to: button.target, from: button))
        #expect(source.showingShorts && source.shorts === session && session.export.destination == url)
        session.export.cancel()
        await task.value
        for _ in 0..<50 where button.image === ring { try await Task.sleep(for: .milliseconds(10)) }
        #expect(button.view == nil && button.action == action && button.image?.accessibilityDescription == "Shorts")
        #expect(session.export.activeProgress == nil && session.export.destination == nil)
        #expect(source.shorts === session && session.page == .preview && session.design.subtitle == "Piano")
        #expect(!FileManager.default.fileExists(atPath: url.path))
        source.showingShorts = false
        #expect(source.shorts == nil && !source.canShowShorts)
    }

    @MainActor @Test func backgroundShortsFinishesAndReleasesTheEditor() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else { return }
        let source = try shortsSource()
        defer { source.cleanup() }
        source.showShorts()
        let session = try #require(source.shorts)
        var clip = session.clip
        clip.moveEnd(to: clip.start + 12)
        session.select(clip, at: clip.songStart)
        let url = URL.temporaryDirectory.appending(path: "\(UUID()).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        session.export.start(to: url, for: session.player, settings: session.player.settings, short: session.movie)
        let task = try #require(session.export.task)
        source.showingShorts = false
        await task.value
        #expect(source.shorts == nil && source.canShowShorts && source.message == nil)
        let tracks = try await AVURLAsset(url: url).loadTracks(withMediaType: .video)
        let track = try #require(tracks.first)
        let size = try await track.load(.naturalSize)
        #expect(size == CGSize(width: 1080, height: 1920))
        source.showShorts(projectName: "Next clip")
        #expect(source.shorts !== session && source.shorts?.design.title == "Next clip")
    }

    @MainActor @Test func backgroundShortsReportsFailuresToTheDocument() async throws {
        let source = try shortsSource()
        defer { source.cleanup() }
        source.showShorts()
        let session = try #require(source.shorts)
        let url = URL.temporaryDirectory.appending(path: "\(UUID()).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        var invalid = session.player.settings
        invalid.rate = 0
        session.export.start(to: url, for: session.player, settings: invalid, short: session.movie)
        let task = try #require(session.export.task)
        source.showingShorts = false
        await task.value
        #expect(source.shorts == nil && source.message?.contains("Couldn’t export MP4") == true)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @MainActor @Test func closingTheProjectCancelsABackgroundShort() async throws {
        let source = try shortsSource()
        source.showShorts()
        let session = try #require(source.shorts)
        let url = URL.temporaryDirectory.appending(path: "\(UUID()).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        session.export.start(to: url, for: session.player, settings: session.player.settings, short: session.movie)
        let task = try #require(session.export.task)
        source.showingShorts = false
        source.cleanup()
        await task.value
        #expect(task.isCancelled && source.shorts == nil && source.message == nil)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @MainActor @Test func editorStepsTrackVisitsAndKeepEditsWhenGoingBack() throws {
        let file = Example.daybreak.file
        let session = ShortsSession(
            song: try SongDecoder().decode(file), file: file, title: "Study",
            settings: Settings(), position: 1, video: MovieSettings())
        defer { session.cleanup() }

        #expect(session.page == .clipping && session.page.previous == nil)
        #expect(session.visited == [.clipping])
        session.player.position = 2
        session.page = .clipping
        #expect(session.player.position == 2)

        // The step buttons allow skipping a page without marking it complete.
        session.page = .preview
        #expect(session.visited == [.clipping, .preview])
        #expect(session.player.position == session.clip.songStart)
        #expect(session.page.next == nil)
        session.page = try #require(session.page.previous)
        #expect(session.page == .design)
        #expect(session.visited == Set(ShortsSession.Page.allCases))
        session.design.subtitle = "Piano"
        session.setFade(\.video.fadeIn, seconds: 0.5)
        let clip = session.clip
        session.page = try #require(session.page.previous)
        #expect(session.page == .clipping)
        session.page = try #require(session.page.next)
        #expect(session.page == .design)
        session.page = try #require(session.page.next)
        #expect(session.page == .preview)
        #expect(session.visited == Set(ShortsSession.Page.allCases))
        #expect(session.movie.clip == clip && session.design.subtitle == "Piano")
    }

    @Test func fontWeightAppliesToBothCaptionsAndRespectsTheFamily() {
        var design = ShortsDesign(video: MovieSettings(), title: "Title")
        #expect(design.captionFont(size: 60, defaultWeight: .bold) == NSFont.systemFont(ofSize: 60, weight: .bold))
        #expect(design.captionFont(size: 60, defaultWeight: .medium) == NSFont.systemFont(ofSize: 60, weight: .medium))
        design.weight = .light
        #expect(design.captionFont(size: 60, defaultWeight: .bold) == NSFont.systemFont(ofSize: 60, weight: .light))
        design.font = "Helvetica Neue"
        design.weight = .bold
        let face = design.captionFont(size: 52, defaultWeight: .medium)
        #expect(face.familyName == design.font && face.fontDescriptor.symbolicTraits.contains(.bold))
    }

    @Test func independentFadesUseOutputSecondsAndFitShortClips() {
        var clip = ShortsClip(duration: 14, rate: 2, fps: 24, position: 2)
        #expect(clip.audio.fadeIn == 1.5 && clip.audio.fadeOut == 1.5)
        #expect(clip.video.fadeIn == 1.5 && clip.video.fadeOut == 1.5)
        let last = clip.seconds(clip.frameCount - 1)
        #expect(clip.videoOpacity(at: 0) == 0 && clip.videoOpacity(at: last) == 0)
        #expect(clip.videoOpacity(at: 0.75) == 0.5)
        #expect(clip.videoOpacity(at: 1.5) == 1)
        #expect(abs(clip.videoOpacity(at: last - 0.75) - 0.5) < 0.0001)
        clip.video.fadeIn = 0
        #expect(clip.videoOpacity(at: 0) == 1 && clip.videoOpacity(at: last) == 0)
        clip.video.fadeOut = 0
        #expect(clip.videoOpacity(at: last) == 1)
        #expect(clip.audio.fadeIn == 1.5 && clip.audio.fadeOut == 1.5)
        clip.video.fadeIn = 1
        #expect(clip.videoOpacity(at: 0) == 0 && clip.videoOpacity(at: last) == 1)
        clip.video.fadeOut = 1
        clip.moveEnd(to: clip.start + 4)
        #expect(clip.audio.fadeIn == clip.duration && clip.video.fadeOut == clip.duration)
        #expect(clip.videoOpacity(at: 0) == 0 && clip.videoOpacity(at: clip.seconds(3)) == 0)
        #expect(clip.videoOpacity(at: clip.seconds(2)) == 1)
        clip.moveEnd(to: clip.start + 1)
        #expect(clip.videoOpacity(at: 0) == 1)
    }

    @Test func monoPreviewCentersBothSidesAndKeepsCenteredLevels() throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let block = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4))
        block.frameLength = 4
        let samples = try #require(block.floatChannelData)
        let left: [Float] = [1, 0, 0.75, -0.5]
        let right: [Float] = [0, -1, 0.75, 0.5]
        samples[0].update(from: left, count: 4)
        samples[1].update(from: right, count: 4)
        func channel(_ index: Int) -> [Float] {
            Array(UnsafeBufferPointer(start: samples[index], count: 4))
        }

        var clip = ShortsClip(duration: 10, rate: 1, fps: 30)
        var stereo = AudioEnvelope(clip: clip, position: 3, sampleRate: format.sampleRate)
        stereo.apply(to: block)
        #expect(channel(0) == left && channel(1) == right)

        clip.audioChannels = .mono
        var mono = AudioEnvelope(clip: clip, position: 3, sampleRate: format.sampleRate)
        mono.apply(to: block)
        #expect(channel(0) == [0.5, -0.5, 0.75, 0])
        #expect(channel(1) == channel(0))
    }

    @Test func fadesUseClipTimeAfterSeekingAndSilencePastTheCut() throws {
        var clip = ShortsClip(duration: 10, rate: 2, fps: 30, position: 2)
        clip.moveEnd(to: 60)
        clip.audio.fadeIn = 0.25
        clip.audio.fadeOut = 0.5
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

    @Test(arguments: AudioChannels.allCases)
    func portraitExportUsesTheSelectionAndBurnsInBothCaptions(channels: AudioChannels) async throws {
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
        clip.audioChannels = channels
        clip.audio.fadeOut = 0.1
        clip.video.fadeIn = clip.seconds(4)
        clip.video.fadeOut = clip.seconds(4)
        let video = MovieSettings(fps: 24, leadingMargin: 4, trailingMargin: 5)
        var design = ShortsDesign(video: video, title: "Test Title")
        design.subtitle = "Lower caption · 字幕"
        design.weight = .heavy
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
        var count = 0
        while let buffer = decoded.frames.copyNextSampleBuffer() {
            let index = count
            count += 1
            guard [0, 2, 5, 9, 11].contains(index) else { continue }
            let frame = try #require(buffer.imageBuffer)
            CVPixelBufferLockBaseAddress(frame, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
            let base = try #require(CVPixelBufferGetBaseAddress(frame)).assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(frame)
            func brightestCaption(in rows: Range<Int>) -> UInt8 {
                var peak: UInt8 = 0
                for y in rows {
                    for x in 50..<1030 { peak = max(peak, base[y * stride + x * 4 + 1]) }
                }
                return peak
            }
            let top = brightestCaption(in: 200..<450)
            let bottom = brightestCaption(in: 1460..<1750)
            let performance = base[665 * stride + 32]
            #expect(base[100 * stride] < 10 && base[1800 * stride] < 10 && base[650 * stride + 32] < 10)
            switch index {
            case 0, 11:
                #expect(top < 10 && bottom < 10 && performance < 10)
            case 2, 9:
                #expect((105...165).contains(top) && (105...165).contains(bottom))
                #expect((60...110).contains(performance))
            default:
                #expect(top > 220 && bottom > 220 && performance > 130)
            }
        }
        #expect(count == movie.frameCount)
        let onset = try decoded.soundTimes(expectedChannels: channels == .mono ? 1 : 2).first
        #expect(abs(onset - 0.25) < 0.01)
    }
}
