import Foundation
import QuartzCore
import Testing

@testable import Cascanto

@MainActor private final class TestOutput: PlaybackOutput {
    var volume: Float = 0
    var starts = [Playhead]()
    var revisions = [UUID]()
    var stops = 0
    func play(_ song: Song, at position: Double, settings: Settings) throws -> Playhead {
        let clock = Playhead(position: position, hostTime: CACurrentMediaTime() + 1, rate: settings.rate)
        starts.append(clock)
        revisions.append(song.revision)
        return clock
    }
    func stop() { stops += 1 }
}

@MainActor struct PlayerTests {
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
        if !autoplay { player.play() }
        await player.preparing?.value
        let clock = try #require(output.starts.first)
        #expect(clock.position == 0)
        #expect(player.time(clock.hostTime + 1) == 1)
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

    @Test func playingEditReplacesScheduledAudioAndKeepsThePlayhead() async throws {
        let output = TestOutput()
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
        #expect(output.stops == 1 && player.playing && output.starts.last?.position == 3)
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
