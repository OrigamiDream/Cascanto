import Foundation
import QuartzCore
import Testing

@testable import Cascanto

@MainActor final class TestOutput: PlaybackOutput {
    var clip: ShortsClip?
    var volume: Float = 0
    var auditions = [[Note]]()
    func audition(_ notes: [Note], in song: Song, settings: Settings) { auditions.append(notes) }
    func stopAudition() {}
    var primes = [(revision: UUID, position: Double, settings: Settings)]()
    var starts = [Playhead]()
    var revisions = [UUID]()
    var mutes = [Set<Int>]()
    var stops = 0
    var deviceTime: (@MainActor @Sendable (Double) -> Double)?
    func prime(_ song: Song, at position: Double, settings: Settings) {
        primes.append((song.revision, position, settings))
    }
    func play(_ song: Song, at position: Double, settings: Settings) throws -> Playhead {
        let clock = Playhead(
            position: position, hostTime: CACurrentMediaTime() + 1, rate: settings.rate, deviceTime: deviceTime)
        starts.append(clock)
        revisions.append(song.revision)
        mutes.append(song.mutedLines)
        return clock
    }
    func stop() { stops += 1 }
}

@MainActor struct PlayerTests {
    @Test func trackNamesFollowOnlyTheRenamedLaneWithoutRestartingPlayback() async throws {
        let events: [UInt8] = [
            0, 0xff, 3, 4, 75, 101, 121, 115,
            0, 0x90, 60, 90, 0, 0x91, 64, 80, 96, 0x80, 60, 0, 0, 0x81, 64, 0, 0, 255, 47, 0,
        ]
        let file = SongFile(name: "Duet", data: Data(smf([events], ppq: 96)))
        let song = try SongDecoder().decode(file)
        let lanes = EditorTrack.lanes(song)
        try #require(lanes.map(\.name) == ["Keys", "Keys"])
        let output = TestOutput()
        let player = Player(output: output)
        defer { player.cleanup() }
        player.project = Project(files: [file, Example.daybreak.file])
        player.song = song
        player.play()
        await player.preparing?.value
        var changes = 0
        player.changed = { _ in changes += 1 }
        player.renameTrack(lanes[1], to: "  \n")
        player.renameTrack(lanes[1], to: "  Harmony  ")
        player.renameTrack(lanes[1], to: "Harmony")
        #expect(changes == 1 && player.playing && output.stops == 0)
        let saved = try Project.read(player.project.encoded())
        #expect(saved.version == 4 && saved.files[1].lineNames == nil)
        let reopened = try SongDecoder().decode(saved.files[0])
        #expect(EditorTrack.lanes(reopened).map { $0.displayName(in: saved.files[0]) } == ["Keys", "Harmony"])
        #expect(try MIDIExport(song: reopened, source: saved.files[0]).encoded() == file.data)
        player.renameTrack(lanes[1], to: "Keys")
        #expect(player.current?.lineNames == nil && changes == 2)
        #expect(try Project.read(player.project.encoded()).version == 1)
    }

    @Test func trackMutesFollowTheSongAcrossPlaybackEditsUndoAndReopening() async throws {
        let output = TestOutput()
        output.deviceTime = { _ in 0.25 }
        let player = Player(output: output)
        defer { player.cleanup() }
        let file = Example.daybreak.file
        let original = try SongDecoder().decode(file)
        let first = original.notes[0]
        let second = original.notes[1]
        let project = Project(files: [file, Example.afterglow.file])
        player.project = project
        player.song = original
        player.editing = true
        player.seek(2)
        player.play()
        await player.preparing?.value
        player.toggleMute(first.line)
        await player.preparing?.value
        #expect(output.starts.map(\.position) == [2, 2.25])
        #expect(output.mutes == [[], [first.line]])
        #expect(player.playing && player.duration == original.duration)
        player.pause()
        let muted = player.project
        let saved = try Project.read(muted.encoded())
        #expect(saved.version == 4 && saved.files[1].mutedLines == nil)
        let reopened = try SongDecoder().decode(saved.files[0])
        #expect(reopened.mutedLines == [first.line] && reopened.notes == original.notes)
        let data = try MIDIExport(song: reopened, source: saved.files[0]).encoded()
        let exported = try StandardMIDI().decode(SongFile(name: "Export", data: data))
        let audible = original.notes.filter { $0.line != first.line }
        #expect(exported.notes.map(\.pitch) == audible.map(\.pitch))
        player.audition([first])
        player.audition([second])
        #expect(output.auditions == [[second]])
        player.editNote(first.adjusted(.body, ticks: 0, semitones: 1))
        #expect(player.song?.mutedLines == [first.line])
        player.restore(muted)
        player.restore(project)
        #expect(player.song?.mutedLines == [] && player.song?.notes == original.notes)
        player.restore(muted)
        #expect(player.song?.mutedLines == [first.line] && !player.playing)
        player.showShorts()
        #expect(player.shorts?.song.notes == audible)
        #expect(player.shorts?.player.song?.notes == audible)
        #expect(player.song?.notes == original.notes)
        player.showingShorts = false
        player.toggleMute(first.line)
        #expect(player.current?.mutedLines == nil)
        #expect(try Project.read(player.project.encoded()).version == 1)
    }

    @Test func exportRequiresASongAndPausesPlaybackWithoutMovingThePlayhead() async throws {
        let player = Player(output: TestOutput())
        defer { player.cleanup() }
        player.showExport(.midi)
        #expect(!player.canShowExport && !player.export.isPresented && player.export.format == .mp4)
        let file = Example.daybreak.file
        player.project.files = [file]
        player.song = try SongDecoder().decode(file)
        player.position = 2
        player.play()
        await player.preparing?.value
        #expect(player.playing && player.canShowExport && player.canShowShorts)
        player.showExport()
        #expect(player.export.isPresented && !player.playing && player.position == 2)
        #expect(!player.canShowExport && !player.canShowShorts)
        player.showShorts()
        #expect(player.shorts == nil)
        player.export.isPresented = false
        #expect(player.canShowExport && player.canShowShorts)
    }

    @Test(arguments: [false, true])
    func playbackPreservesTheSilentOpening(autoplay: Bool) async throws {
        // One empty 4/4 measure and one beat before the first note at 120 BPM.
        let track: [UInt8] = [120, 0x90, 60, 80, 24, 0x80, 60, 0, 0, 0xff, 47, 0]
        let file = SongFile(name: "Delayed entry", data: Data(smf([track], ppq: 24)))
        let output = TestOutput()
        let player = Player(output: output)
        defer { player.cleanup() }
        player.project = Project(files: [file])
        player.settings.score.skipLead = true
        player.load(autoplay: autoplay)
        for _ in 0..<500 where player.loading { try await Task.sleep(for: .milliseconds(10)) }
        let song = try #require(player.song)
        #expect(song.notes.first?.start == 2.5)
        #expect(player.position == 0)
        #expect(output.primes.count == (autoplay ? 0 : 1))
        #expect(player.playing == autoplay)
        if !autoplay { player.play() }
        await player.preparing?.value
        let clock = try #require(output.starts.first)
        #expect(clock.position == 0)
        #expect(player.time(clock.hostTime + 1) == 1)
    }

    @Test func idlePreparationFollowsTheNextPlayWithoutStartingTheTransport() async throws {
        let output = TestOutput()
        let player = Player(output: output)
        defer { player.cleanup() }
        player.add([Example.daybreak.file])
        for _ in 0..<500 where player.loading { try await Task.sleep(for: .milliseconds(10)) }
        let song = try #require(player.song)
        #expect(output.primes.map(\.revision) == [song.revision])
        player.settings.volume = 0.25
        player.settings.chooseStyle(.frost)
        player.scrub(true)
        player.seek(2)
        player.seek(3)
        player.settings.rate = 1.25
        #expect(output.primes.count == 1)
        player.scrub(false)
        #expect(output.primes.map(\.position) == [0, 3])
        #expect(output.primes.last?.settings.rate == 1.25)
        player.settings.velocity = 0.5
        #expect(output.primes.last?.settings.velocity == 0.5)
        player.editNote(song.notes[0].adjusted(.body, ticks: 0, semitones: 1))
        #expect(output.primes.last?.revision == player.song?.revision)
        #expect(output.primes.last?.revision != song.revision)
        player.seek(player.duration)
        #expect(output.primes.last?.position == 0)
        #expect(output.starts.isEmpty && !player.playing && player.clock == nil)
    }

    @Test func playbackFollowsTheTempoThroughTheFinalRests() async throws {
        // In 4/4 the last eighth note ends halfway through beat three.
        // The tempo drops from 120 to 60 BPM for the silent fourth beat.
        let track: [UInt8] = [
            48, 0x90, 60, 80, 12, 0x80, 60, 0,
            12, 0xff, 0x51, 3, 0x0f, 0x42, 0x40, 0, 0xff, 47, 0,
        ]
        let file = SongFile(name: "Final rests", data: Data(smf([track], ppq: 24)))
        let song = try StandardMIDI().decode(file)
        let player = Player(output: TestOutput())
        defer { player.cleanup() }
        player.song = song
        player.play()
        await player.preparing?.value
        let clock = try #require(player.clock)
        #expect(song.lastNoteEnd == 1.25)
        #expect(song.audio.strikes.first?.end == 1.25)
        #expect(player.time(clock.hostTime + 2) == 2)
        #expect(player.time(clock.hostTime + 3) == 2.5)
        #expect(song.map.tick(player.duration) == 96)
    }

    @Test func onlyNaturalPlaybackEndStartsTheBackgroundVideoFade() async throws {
        let output = TestOutput()
        let player = Player(output: output)
        defer { player.cleanup() }
        let song = try SongDecoder().decode(Example.daybreak.file)
        player.song = song
        player.settings.scoreStyle = .nocturne
        player.settings.nocturne.video = BackgroundVideo(file: URL(filePath: "/tmp/Background.mov"))
        player.settings.rate = 2
        player.export.trailingMargin = 1.5
        player.seek(song.duration)
        #expect(player.videoFade == nil)

        output.deviceTime = { _ in song.duration / 2 }
        player.play()
        await player.preparing?.value
        let early = try #require(player.endingVideoFade(at: 10, songTime: song.duration + 0.0625))
        #expect(early.start == 9.96875)
        player.settings.repeatSong = true
        #expect(player.endingVideoFade(at: 10, songTime: song.duration) == nil)
        player.settings.repeatSong = false
        for _ in 0..<200 where player.playing { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!player.playing && player.position == song.duration)
        let fade = try #require(player.videoFade)
        #expect(fade.opacity(at: fade.start) == 1)
        #expect(fade.opacity(at: fade.start + 0.75) == 0.5)
        #expect(fade.opacity(at: fade.start + 1.5) == 0)
        #expect(fade.opacity(at: fade.start + 2) == 0)
        player.seek(0)
        #expect(player.videoFade == nil)
        player.export.fadeBackgroundVideo = false
        player.play()
        for _ in 0..<200 where player.playing { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!player.playing && player.videoFade == nil)
    }

    @Test func presentationClockWaitsForTheDeviceAndIgnoresSmallJitter() {
        var progress = DeviceProgress(origin: 10)
        #expect(progress.update(host: 9.9, presentationOrigin: 10, delivered: 0.1) == 0)
        #expect(progress.update(host: 11, presentationOrigin: 10.002, delivered: 1.01) == 1)
        #expect(progress.update(host: 11.25, presentationOrigin: 9.999, delivered: 1.26) == 1.25)
        // The output device stops requesting buffers and resumes 750 ms later.
        #expect(progress.update(host: 12, presentationOrigin: 10, delivered: 1.26) == 1.26)
        #expect(progress.update(host: 12.25, presentationOrigin: 10.75, delivered: 1.51) == 1.5)
        // Additional Bluetooth latency must never move the cursor backwards.
        #expect(progress.update(host: 12.26, presentationOrigin: 10.90, delivered: 1.52) == 1.5)
        #expect(abs(progress.update(host: 12.65, presentationOrigin: 10.90, delivered: 1.91) - 1.75) < 1e-9)
    }

    @Test func transportUsesOneClockAndScrubDoesNotRetriggerEveryEvent() async throws {
        let output = TestOutput()
        let player = Player(output: output)
        player.song = try StandardMIDI().decode(Example.daybreak.file)
        player.play()
        await player.preparing?.value
        let clock = try #require(player.clock)
        #expect(player.time(clock.hostTime + 0.5) == 0.5)
        player.scrub(true)
        player.seek(12)
        player.seek(9)
        player.settings.rate = 0.5
        #expect(!player.playing && output.starts.count == 1)
        player.scrub(false)
        await player.preparing?.value
        #expect(output.starts.count == 2 && output.starts.last?.position == 9)
        let next = try #require(player.clock)
        #expect(player.time(next.hostTime + 0.5) == 9.25)
        player.settings.volume = 0.42
        player.settings.chooseStyle(.frost)
        #expect(output.volume == 0.42 && output.starts.count == 2)
        player.jump(-1)
        #expect(player.position < 9 && player.playing)
        player.seek(.infinity)
        #expect(player.position == player.duration && !player.playing)
        player.toggle()
        #expect(player.position == 0 && player.playing)
        player.cleanup()
        #expect(!player.playing)
    }

    @Test func pauseAndSeekInvalidatePendingStarts() async throws {
        let output = TestOutput()
        let player = Player(output: output)
        player.song = try StandardMIDI().decode(Example.afterglow.file)
        player.play()
        let superseded = try #require(player.preparing)
        player.seek(2)
        player.settings.rate = 1.5
        let paused = try #require(player.preparing)
        player.pause()
        await superseded.value
        await paused.value
        #expect(!player.playing && output.starts.isEmpty && player.clock == nil)
        player.play()
        player.seek(4)
        await player.preparing?.value
        #expect(output.starts.count == 1 && player.clock?.position == 4 && player.clock?.rate == 1.5)
        player.cleanup()
    }

    @Test(arguments: [0.0, 0.25])
    func playingEditReplacesScheduledAudioAndKeepsThePlayhead(elapsed: Double) async throws {
        let output = TestOutput()
        // Control the audio clock independently of how long the main actor takes to resume.
        output.deviceTime = { _ in elapsed }
        let player = Player(output: output)
        defer { player.cleanup() }
        let file = Example.daybreak.file
        player.project = Project(files: [file])
        let song = try SongDecoder().decode(file)
        player.song = song
        player.seek(3)
        player.play()
        await player.preparing?.value
        player.editNote(song.notes[0].adjusted(.body, ticks: 0, semitones: 1))
        await player.preparing?.value
        let edited = try #require(player.song)
        #expect(edited.revision != song.revision && output.revisions == [song.revision, edited.revision])
        #expect(output.stops == 1 && player.playing)
        #expect(output.starts.map(\.position) == [3, 3 + elapsed])
    }

    @Test func newerImportWinsAndRemovalStopsPlayback() async throws {
        let player = Player(output: TestOutput())
        player.add((0..<10).map { Example.allCases[$0 % 2].file })
        #expect(Set(player.project.files.map(\.id)).count == 10)
        player.select(3, autoplay: true)
        player.select(9)
        for _ in 0..<500 where player.loading { try await Task.sleep(for: .milliseconds(10)) }
        #expect(player.song?.id == player.project.files[9].id)
        #expect(player.song?.notes.count == 64 && !player.playing)
        player.play()
        player.remove(9)
        #expect(!player.playing && player.project.selected == 8)
        player.cleanup()
    }
}
