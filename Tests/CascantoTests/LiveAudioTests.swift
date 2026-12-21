import AVFoundation
import Foundation
import QuartzCore
import Testing

@testable import Cascanto

/// Run in isolation on a Mac with a working output device. The graph renders
/// normally through the hardware clock while the final mixer remains muted.
@MainActor
struct LiveAudioTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CASCANTO_LIVE_AUDIO_AUDIT"] != nil))
    func idleDeviceDoesNotConsumeMusicAndGoesBackToSleep() async throws {
        let piano = await Task.detached(priority: .userInitiated) { Piano() }.value
        defer { piano.stop() }
        var settings = Settings()
        settings.volume = 0
        let song = try TestSongs.score()
        piano.prime(song, at: 12, settings: settings)
        for _ in 0..<100 where !piano.engine.isRunning { try await Task.sleep(for: .milliseconds(50)) }
        try #require(piano.engine.isRunning)
        try await Task.sleep(for: .milliseconds(100))
        #expect(piano.renderedFrames == 0 && piano.underruns == 0)
        let clock = try await piano.play(song, at: 12, settings: settings)
        try await Task.sleep(for: .milliseconds(500))
        let position = clock.seconds(at: CACurrentMediaTime())
        piano.pause()
        let frames = piano.renderedFrames
        #expect(frames > 0 && position > 12)
        for _ in 0..<120 where piano.engine.isRunning { try await Task.sleep(for: .milliseconds(100)) }
        #expect(!piano.engine.isRunning && piano.renderedFrames == frames && piano.underruns == 0)
        let resumed = try await piano.play(song, at: position, settings: settings)
        #expect(resumed.position == position && piano.underruns == 0)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CASCANTO_LIVE_AUDIO_AUDIT"] != nil))
    func mutedDeviceDrainsBufferedPiano() async throws {
        let piano = Piano()
        defer { piano.stop() }
        var settings = Settings()
        settings.volume = 0
        if let path = ProcessInfo.processInfo.environment["CASCANTO_TEST_GM_SOUNDFONT"] {
            settings.instruments = .generalMIDI
            settings.bankChoice = .file(URL(fileURLWithPath: path))
            for (channel, program) in [1: 40, 2: 73, 3: 56, 4: 48] {
                settings.channelPrograms[channel] = .standard(channel: channel, program: UInt8(program))
            }
        } else if let path = ProcessInfo.processInfo.environment["CASCANTO_TEST_SOUNDFONT"] {
            settings.soundFont = URL(fileURLWithPath: path)
        }
        let rate = piano.engine.outputNode.outputFormat(forBus: 0).sampleRate
        let excerpts = try [
            ("Ensemble", TestSongs.ensemble(), 120.0),
            ("Score", TestSongs.score(), 12.0),
            ("Dense", TestSongs.dense(), 2.0),
        ]
        for (name, song, start) in excerpts {
            let duration = 5.0
            for speed in [1.0, 2.0] {
                settings.rate = speed
                let requested = CACurrentMediaTime()
                let clock = try await piano.play(song, at: start, settings: settings)
                print(
                    "DEVICE startup=\(clock.hostTime-requested)s returned=\(CACurrentMediaTime()-requested)s outputLatency=\(piano.engine.outputNode.presentationLatency)s"
                )
                #expect(piano.volume == 0)
                var minimum = Int.max
                let deadline = clock.hostTime + duration / speed + 5
                while clock.seconds(at: CACurrentMediaTime()) < start + duration {
                    try #require(CACurrentMediaTime() < deadline, "Audio device stopped advancing")
                    try await Task.sleep(for: .milliseconds(20))
                    minimum = min(minimum, piano.bufferedFrames)
                }
                let now = CACurrentMediaTime()
                let elapsed = (clock.seconds(at: now) - start) / speed
                let consumed = Double(piano.renderedFrames) / rate
                print(
                    "DEVICE \(name) @\(speed)× \(rate)Hz consumed=\(consumed)s elapsed=\(elapsed)s wall=\(now-clock.hostTime)s latency=\(piano.engine.outputNode.presentationLatency)s underruns=\(piano.underruns) minBuffer=\(Double(minimum)/rate)s"
                )
                let presented = consumed - piano.engine.outputNode.presentationLatency
                #expect(abs(elapsed - presented) < 0.1)
                #expect(abs(duration / speed - presented) < 0.1)
                #expect(piano.underruns == 0 && minimum > 0)
                #expect(piano.playbackError == nil)
                piano.stop()
            }
        }
    }
}
