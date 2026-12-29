import AVFoundation
import Testing

@testable import Cascanto

@Suite("Piano output", .serialized)
@MainActor
struct AudioTests {
    /// All assertions use the same sample cache, mixer and clock as playback.
    /// Manual rendering never routes audio to the user's speakers.
    @MainActor private final class OfflinePiano {
        let piano = Piano()
        let format: AVAudioFormat

        init() throws {
            let rate = piano.engine.outputNode.outputFormat(forBus: 0).sampleRate
            format = try #require(AVAudioFormat(standardFormatWithSampleRate: rate > 0 ? rate : 48_000, channels: 2))
            try piano.engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
        }
        func render(
            _ song: Song, at position: Double = 0, settings: Settings = Settings(),
            seconds: Double = 0.35, signed: Bool = false
        ) async throws -> [Float] {
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512))
            let clock = try await piano.play(song, at: position, settings: settings)
            defer { piano.stop() }
            #expect(clock.seconds(at: clock.hostTime - 0.01) == position)
            #expect(clock.seconds(at: clock.hostTime + 1) == position + settings.rate)
            var samples = [Float]()
            let total = Int((format.sampleRate * seconds).rounded())
            while samples.count < total {
                let frames = AVAudioFrameCount(min(total - samples.count, 512))
                if piano.bufferedFrames < Int(frames) { try piano.waitForAudio() }
                let status = try piano.engine.renderOffline(frames, to: buffer)
                try #require(status == .success && buffer.frameLength == frames)
                let pcm = try #require(buffer.floatChannelData)
                samples.append(contentsOf: UnsafeBufferPointer(start: pcm[0], count: Int(frames)))
            }
            #expect(piano.underruns == 0)
            #expect(piano.renderedFrames == total)
            #expect(piano.playbackError == nil)
            #expect(samples.allSatisfy { $0.isFinite })
            return signed ? samples : samples.map(abs)
        }
    }

    private func song(_ controls: [Change] = []) throws -> Song {
        try Song(
            id: UUID(), ppq: 500, tracks: 1,
            notes: [
                Note(tick: 100, off: 400, pitch: 60, track: 0, channel: 0, velocity: 95),
                Note(tick: 2_100, off: 3_000, pitch: 74, track: 0, channel: 0, velocity: 80),
            ],
            tempos: [0: 500_000], meters: [0: Meter()], keys: [0: 0], markers: [], controls: controls
        )
    }

    @Test func muteUsesTheEditorLineBeforeSharedChannelSustainAndSeek() throws {
        var score = try Song(
            id: UUID(), ppq: 500, tracks: 2,
            notes: [
                Note(tick: 0, off: 100, pitch: 60, track: 1, channel: 0, velocity: 90),
                Note(tick: 200, off: 300, pitch: 60, track: 0, channel: 0, velocity: 80),
                Note(tick: 200, off: 300, pitch: 61, track: 0, channel: 1, velocity: 80),
                Note(tick: 200, off: 300, pitch: 62, track: 0, channel: 0, velocity: 80, port: 1),
            ], tempos: [0: 500_000], meters: [0: Meter()], keys: [0: 0], markers: [],
            controls: [
                Change(tick: 0, status: 0xb0, a: 64, b: 127),
                Change(tick: 600, status: 0xb0, a: 64, b: 0),
            ])
        #expect(score.audio.strikes.first?.end == 0.2)
        score.mutedLines = [score.notes[1].line]
        let performance = try score.audiblePerformance(checkCancellation: {})
        #expect(performance.notes.map(\.id) == [0, 2, 3])
        #expect(performance.held(at: 0.4).map(\.velocity) == [90])
        #expect(performance.strikes.first?.end == 0.6)
    }

    @Test(arguments: [InstrumentMode.single, .generalMIDI])
    func muteSilencesOnlyTheChosenTrackIncludingHeldNotes(_ mode: InstrumentMode) async throws {
        let out = try OfflinePiano()
        var settings = Settings()
        settings.instruments = mode
        let notes = [
            Note(tick: 0, off: 1_000, pitch: 60, track: 0, channel: 0, velocity: 95),
            Note(tick: 0, off: 1_000, pitch: 74, track: 1, channel: 0, velocity: 80),
        ]
        func piece(_ notes: [Note]) throws -> Song {
            try Song(
                id: UUID(), ppq: 500, tracks: 2, notes: notes, tempos: [0: 500_000],
                meters: [0: Meter()], keys: [0: 0], markers: [], controls: [])
        }
        var score = try piece(notes)
        let reference = try await out.render(piece([notes[1]]), at: 0.25, settings: settings)
        score.mutedLines = [notes[0].line]
        let solo = try await out.render(score, at: 0.25, settings: settings)
        #expect((solo.max() ?? 0) > 0.001)
        #expect(solo == reference)
        score.mutedLines.insert(notes[1].line)
        #expect(try await out.render(score, at: 0.25, settings: settings).allSatisfy { $0 == 0 })
    }

    @Test func polyphonePreservesSavedInstrumentIdentifiers() throws {
        let piano = try SoundFontCatalog(files: [PianoBank.jv1080.url]).programs
        #expect(Set(piano.map(\.id)) == Set((0..<6).map { SoundFontProgram.ID(msb: 121, lsb: 0, program: UInt8($0)) }))
        let system = try SoundFontCatalog(files: [PianoBank.system.url]).programs
        let ids = Set(system.map(\.id))
        #expect(ids.count == system.count)
        #expect(ids.contains(SoundFontProgram.ID(msb: 121, lsb: 0, program: 73)))
        #expect(ids.contains(SoundFontProgram.ID(msb: 120, lsb: 0, program: 0)))
        #expect(system.allSatisfy { !$0.name.isEmpty })
    }

    @Test func everyBundledPianoProgramAndSystemBankProduceAudio() async throws {
        let out = try OfflinePiano()
        let score = try song()
        var settings = Settings()
        #expect(settings.selectedBank == .jv1080)
        let programs = try #require(settings.selectedBank?.programs)
        #expect(programs.count == 6)
        for program in programs.indices {
            settings.preset = program
            let samples = try await out.render(score, settings: settings)
            let peak = try #require(samples.max())
            #expect(peak > 0.001, "Silent program \(program) \(programs[program])")
            print("JV1080 program \(program) \(programs[program]) peak \(peak)")
        }
        settings.selectBank(.system)
        #expect(settings.preset == 0)
        let system = try await out.render(score, settings: settings)
        #expect((system.max() ?? 0) > 0.001)
        settings.selectBank(.jv1080)
        let resumed = try await out.render(score, at: 0.25, settings: settings)
        #expect((resumed.max() ?? 0) > 0.001)
    }

    @Test func previewFadesAndStopsInsideAHeldNote() async throws {
        let out = try OfflinePiano()
        let score = try song()
        var clip = ShortsClip(duration: score.duration, rate: 1, fps: 60, position: 0.1)
        clip.moveEnd(to: 18)
        let full = try await out.render(score, at: clip.songStart)
        clip.audio.fadeIn = 0.05
        clip.audio.fadeOut = 0.1
        out.piano.clip = clip
        let preview = try await out.render(score, at: clip.songStart)
        let rate = out.format.sampleRate
        let end = Int(clip.duration * rate)
        let attack = 0..<Int(rate * 0.01)
        let tail = Int(rate * 0.18)..<end
        #expect(full[end...].max()! > 0.001)
        #expect(preview[end...].max() == 0)
        #expect(preview[attack].max()! < full[attack].max()! * 0.25)
        #expect(preview[tail].max()! < full[tail].max()! * 0.25)
        #expect(preview.max()! > 0.001)
    }

    @Test func attackRateVelocityAndInstrumentAfterPause() async throws {
        let out = try OfflinePiano()
        let score = try song()
        let original = try await out.render(score)
        let peak = try #require(original.max())
        #expect(peak > 0.001)
        let attack = try #require(original.firstIndex { $0 > 0.0001 })
        #expect(abs(Double(attack) / out.format.sampleRate - 0.10) < 0.003)
        #expect(!out.piano.engine.isRunning)

        var settings = Settings()
        settings.rate = 2
        let fast = try await out.render(score, settings: settings)
        let earlier = try #require(fast.firstIndex { $0 > 0.0001 })
        #expect(abs(Double(earlier) / out.format.sampleRate - 0.05) < 0.003)
        // A playback restart must retain the selected instrument and its gain.
        #expect(abs((fast.max() ?? 0) - peak) < peak * 0.1)
        settings.velocity = 0.35
        let quiet = try await out.render(score, settings: settings)
        #expect((quiet.max() ?? 0) < peak * 0.55)
        #expect((quiet.max() ?? 0) > 0.0001)
    }

    @Test func seekRestoresHeldKeysPedalAndControllerState() async throws {
        let out = try OfflinePiano()
        let sustained = try song([
            Change(tick: 100, status: 0xb0, a: 64, b: 127),
            Change(tick: 720, status: 0xb0, a: 64, b: 0),
        ])
        let held = try await out.render(sustained, at: 0.25, seconds: 0.1)
        #expect((held.max() ?? 0) > 0.001)
        let pedal = try await out.render(sustained, at: 0.45, seconds: 1.1)
        #expect((pedal.prefix(pedal.count / 5).max() ?? 0) > 0.001)
        #expect((pedal.suffix(pedal.count / 10).max() ?? 0) < 0.0001)
        let silent = try await out.render(sustained, at: 0.80)
        #expect((silent.max() ?? 0) < 0.0001)
        let lowVolume = try song([Change(tick: 0, status: 0xb0, a: 7, b: 5)])
        let reduced = try await out.render(lowVolume, at: 0.25)
        let restored = try await out.render(song(), at: 0.25)
        #expect((restored.max() ?? 0) > (reduced.max() ?? 0) * 10)
    }

    @Test func denseBlackMIDIStaysAudibleThroughTheBurst() async throws {
        let score = try TestSongs.dense()
        let out = try OfflinePiano()
        var settings = Settings()
        settings.volume = 1
        if let path = ProcessInfo.processInfo.environment["CASCANTO_TEST_SOUNDFONT"] {
            settings.soundFont = URL(fileURLWithPath: path)
        }
        // More than 12,000 note-ons per second, including a very soft
        // repeated layer that used to steal every voice of the melody.
        for rate in [1.0, 2.0] {
            settings.rate = rate
            let samples = try await out.render(score, at: 2, settings: settings, seconds: 5 / rate)
            let interval = samples.count / 5
            let peaks = (0..<5).map { i in samples[i * interval..<(i + 1) * interval].max() ?? 0 }
            #expect(peaks.allSatisfy { $0 > 0.02 && $0 <= 0.961 })
            var gap = 0
            var worst = 0
            for sample in samples {
                gap = sample < 0.00001 ? gap + 1 : 0
                worst = max(gap, worst)
            }
            #expect(Double(worst) / out.format.sampleRate < 0.025)
        }
    }

    @Test func everyAttackSurvivesSustainedOverload() throws {
        let opening = try TestSongs.score()
        let start = try #require(opening.notes.first?.start)
        let first = opening.audio.strikes.filter { $0.start == start }
        #expect(Set(first.map(\.pitch)).count == 19)
        var notes = [Note]()
        for tick in stride(from: 0, to: 120, by: 10) {
            for pitch in 0..<128 {
                notes.append(
                    Note(
                        tick: tick, off: tick + 8, pitch: pitch, track: 0, channel: 0,
                        velocity: pitch == 119 ? 127 : 10))
            }
        }
        let song = try Song(
            id: UUID(), ppq: 500, tracks: 1, notes: notes,
            tempos: [0: 500_000], meters: [0: Meter()], keys: [0: 0], markers: [], controls: [])
        let attacks = song.audio.strikes
        #expect(song.notes.count == 1536)
        #expect(attacks.filter { $0.start == 0 }.count == 128)
        #expect(attacks.filter { $0.pitch == 119 }.count == 12)
        #expect(attacks.count == notes.count)
        #expect(
            zip(attacks, song.notes).allSatisfy { $0.pitch == $1.pitch && $0.start == $1.start && $0.end == $1.end })
    }

    @Test func shortClustersCannotStealASustainedMelody() async throws {
        let out = try OfflinePiano()
        let melody = Note(tick: 15, off: 1_215, pitch: 84, track: 0, channel: 0, velocity: 127)
        func score(_ notes: [Note]) throws -> Song {
            try Song(
                id: UUID(), ppq: 500, tracks: 1, notes: notes, tempos: [0: 500_000],
                meters: [0: Meter()], keys: [0: 0], markers: [], controls: [])
        }
        let isolated = try score([melody])
        var notes = [melody]
        for tick in stride(from: 0, to: 1_000, by: 10) {
            for pitch in 0..<128 where pitch != melody.pitch {
                notes.append(Note(tick: tick, off: tick + 8, pitch: pitch, track: 0, channel: 0, velocity: 10))
            }
        }
        let mixed = try score(notes)
        let backing = try score(Array(notes.dropFirst()))
        #expect(mixed.audio.strikes.count == notes.count)
        var settings = Settings()
        for rate in [1.0, 2.0] {
            settings.rate = rate
            let reference = try await out.render(isolated, settings: settings, seconds: 0.45, signed: true)
            let combined = try await out.render(mixed, settings: settings, seconds: 0.45, signed: true)
            let background = try await out.render(backing, settings: settings, seconds: 0.45, signed: true)
            // Subtract the full accompaniment so its energy cannot mask or
            // stand in for the contribution of the sustained melody.
            for start in [0.08, 0.2, 0.35] {
                let first = Int(out.format.sampleRate * start)
                let end = first + Int(out.format.sampleRate * 0.05)
                var energy: Float = 0
                var error: Float = 0
                for i in first..<end {
                    energy += reference[i] * reference[i]
                    let difference = (combined[i] - background[i]) - reference[i]
                    error += difference * difference
                }
                #expect(energy > 0 && error < energy * 0.00001, "Lost melody at \(rate)×, \(start)s")
            }
        }
    }

    @Test func clusteredNotesFollowThePedalAcrossASeek() async throws {
        let notes = [60, 64, 67, 72].map {
            Note(tick: 0, off: 8, pitch: $0, track: 0, channel: 0, velocity: 95)
        }
        let score = try Song(
            id: UUID(), ppq: 500, tracks: 1, notes: notes, tempos: [0: 500_000],
            meters: [0: Meter()], keys: [0: 0], markers: [],
            controls: [Change(tick: 0, status: 0xb0, a: 64, b: 127), Change(tick: 240, status: 0xb0, a: 64, b: 0)])
        let out = try OfflinePiano()
        let pedal = try await out.render(score, at: 0.04, seconds: 1.5)
        #expect((pedal.prefix(pedal.count / 10).max() ?? 0) > 0.001)
        #expect((pedal.suffix(pedal.count / 10).max() ?? 0) < 0.0001)
        let released = try await out.render(score, at: 0.28)
        #expect((released.max() ?? 0) < 0.0001)
    }

    @Test func simultaneousSamplerGatesRemainIndependentOnSeek() throws {
        var notes = [Note(tick: 0, off: 1_000, pitch: 72, track: 0, channel: 0, velocity: 120)]
        for pitch in 69...72 {
            notes.append(Note(tick: 100, off: 108, pitch: pitch, track: 0, channel: 0, velocity: 115))
        }
        let score = try Song(
            id: UUID(), ppq: 500, tracks: 1, notes: notes, tempos: [0: 500_000],
            meters: [0: Meter()], keys: [0: 0], markers: [], controls: [])
        let both = score.audio.held(at: 0.105).filter { $0.pitch == 72 }
        #expect(both.map(\.velocity) == [120, 115])
        let held = score.audio.held(at: 0.15)
        #expect(held.count == 1 && held.first?.velocity == 120)
    }

    @Test func overlappingUnisonsRetireTheirOwnGates() throws {
        let notes = [
            Note(tick: 0, off: 700, pitch: 72, track: 0, channel: 0, velocity: 115),
            Note(tick: 100, off: 120, pitch: 72, track: 1, channel: 0, velocity: 10),
            Note(tick: 300, off: 900, pitch: 72, track: 0, channel: 0, velocity: 118),
        ]
        let song = try Song(
            id: UUID(), ppq: 500, tracks: 2, notes: notes,
            tempos: [0: 500_000], meters: [0: Meter()], keys: [0: 0], markers: [], controls: [])
        #expect(song.audio.strikes.map { Int(($0.start * 1000).rounded()) } == [0, 100, 300])
        #expect(song.audio.strikes.map { Int(($0.end * 1000).rounded()) } == [700, 120, 900])
        #expect(song.audio.held(at: 0.11).map(\.velocity) == [115, 10])
        #expect(song.audio.held(at: 0.5).map(\.velocity) == [115, 118])
        #expect(song.audio.held(at: 0.75).map(\.velocity) == [118])
    }

    private func excerpt(of song: Song, notes: [Note], controls: [Change]) throws -> Song {
        let tempos = Dictionary(
            uniqueKeysWithValues: song.map.values.map {
                ($0.tick, Int(($0.secondsPerTick * Double(song.ppq) * 1e6).rounded()))
            })
        return try Song(
            id: UUID(), ppq: song.ppq, tracks: song.trackCount, notes: notes,
            tempos: tempos, meters: [0: Meter()], keys: [0: 0], markers: [], controls: controls)
    }

    @Test func seekAfterTwoMinutesMatchesTenIndependentChannels() async throws {
        let song = try TestSongs.ensemble()
        let out = try OfflinePiano()
        let channels = Set(song.notes.map(\.channel)).sorted()
        #expect(channels.count == 10)
        #expect(song.audio.strikes.filter { $0.start >= 120 }.count == 1_200)
        #expect(song.audio.held(at: 120).count == 15)
        // Keep the limiter inactive. Channel summation must preserve the
        // waveform even with thousands of simultaneous releases and unisons.
        var settings = Settings()
        settings.volume = 1
        settings.velocity = 0.2
        func play(_ score: Song) async throws -> [Float] {
            try await out.render(score, at: 120, settings: settings, seconds: song.duration - 120, signed: true)
        }
        let mix = try await play(song)
        var reference = [Float](repeating: 0, count: mix.count)
        for channel in channels {
            let track = try excerpt(
                of: song, notes: song.notes.filter { $0.channel == channel },
                controls: song.controls.filter { $0.status & 15 == channel })
            let solo = try await play(track)
            #expect(solo.contains { abs($0) > 0.00001 })
            for i in solo.indices { reference[i] += solo[i] }
        }
        // Check each second separately so loud attacks cannot hide later gaps.
        let second = Int(out.format.sampleRate)
        for first in stride(from: 0, to: mix.count, by: second) {
            var difference = 0.0
            var energy = 0.0
            for i in first..<min(first + second, mix.count) {
                let delta = Double(mix[i] - reference[i])
                difference += delta * delta
                energy += Double(reference[i]) * Double(reference[i])
            }
            #expect(difference <= energy * 1e-10, "Channel mismatch at \(120 + first / second)s")
        }
    }

    @Test func bassSurvivesOtherChannelsAndSeek() async throws {
        let held = Note(tick: 2000, off: 4000, pitch: 35, track: 0, channel: 0, velocity: 110)
        let short = Note(tick: 2000, off: 2100, pitch: 35, track: 0, channel: 1, velocity: 90)
        let out = try OfflinePiano()
        let source = try song()
        let mix = try excerpt(of: source, notes: [held, short], controls: [])
        let solo = try excerpt(of: source, notes: [held], controls: [])
        let at = mix.notes[0].start
        let combined = try await out.render(mix, at: at, seconds: 1.5, signed: true)
        let reference = try await out.render(solo, at: at, seconds: 1.5, signed: true)
        let late = Int(1.26 * out.format.sampleRate)
        let resumed = try await out.render(mix, at: at + 1.26, seconds: 0.15, signed: true)
        #expect(reference[late...].map(abs).max()! > 0.002)
        let maxError = resumed.indices.reduce(Float(0)) {
            max($0, abs(combined[late + $1] - reference[late + $1]), abs(resumed[$1] - reference[late + $1]))
        }
        #expect(maxError < 0.0001)
    }

    @Test func longBassNoteRingsThroughTheLoopAndSeek() async throws {
        let out = try OfflinePiano()
        let score = try Song(
            id: UUID(), ppq: 500, tracks: 1,
            notes: [Note(tick: 0, off: 18_000, pitch: 35, track: 0, channel: 0, velocity: 127)],
            tempos: [0: 500_000], meters: [0: Meter()], keys: [0: 0], markers: [], controls: [])
        let continuous = try await out.render(score, seconds: 17.25, signed: true)
        for instant in [7.85, 16.85] {
            let from = Int((instant * out.format.sampleRate).rounded())
            let resumed = try await out.render(score, at: instant, seconds: 0.25, signed: true)
            let peak = resumed.map(abs).max() ?? 0
            let delta = resumed.indices.reduce(Float(0)) { max($0, abs(resumed[$1] - continuous[from + $1])) }
            #expect(peak > 0 && delta < peak * 0.0001)
        }
    }

    @Test func bundledPianoCoversAllMIDIKeys() throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let bank = try PianoSamples(format: format)
        try bank.load(bank: PolyphoneBank(file: Settings().resolvedSoundFont), program: 0)
        for pitch in 0..<128 {
            let key = try bank.sample(pitch: pitch, velocity: 95, frames: 6_000)
            #expect(key.left.count == 6_000 && key.right.count == 6_000)
            #expect(key.left.contains { abs($0) > 0.00001 }, "Silent MIDI key \(pitch)")
        }
    }

    @Test func aFullChordMatchesTheSumOfItsIsolatedKeys() async throws {
        let out = try OfflinePiano()
        let notes = (21...108).map { Note(tick: 0, off: 500, pitch: $0, track: 0, channel: 0, velocity: 25) }
        func play(_ notes: [Note]) async throws -> [Float] {
            let score = try Song(
                id: UUID(), ppq: 500, tracks: 1, notes: notes, tempos: [0: 500000], meters: [0: Meter()], keys: [0: 0],
                markers: [], controls: [])
            return try await out.render(score, seconds: 0.12, signed: true)
        }
        let chord = try await play(notes)
        var expected = [Float](repeating: 0, count: chord.count)
        for note in notes {
            let solo = try await play([note])
            #expect(solo.contains { abs($0) > 0.00001 })
            for i in solo.indices { expected[i] += solo[i] }
        }
        let error = zip(chord, expected).reduce(Float(0)) { max($0, abs($1.0 - $1.1)) }
        #expect(error < 0.0001)
    }

    @Test func editorAuditionsPlayTogetherWithoutConsumingThePrimedSong() async throws {
        let out = try OfflinePiano()
        let piano = out.piano
        defer { piano.stop() }
        let score = try song()
        var settings = Settings()
        settings.rate = 0.5
        piano.prime(score, at: 0, settings: settings)
        try piano.waitForAudio()
        let buffered = piano.bufferedFrames
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: out.format, frameCapacity: 512))
        func block() throws -> [Float] {
            let status = try piano.engine.renderOffline(512, to: buffer)
            try #require(status == .success && buffer.frameLength == 512)
            return Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: 512))
        }
        func audition(_ notes: [Note]) async throws -> [Float] {
            piano.audition(notes, in: score, settings: settings)
            await piano.auditionTask?.value
            try #require(piano.engine.isRunning)
            return try block() + block() + block()
        }
        let first = try await audition([score.notes[0]])
        let second = try await audition([score.notes[1]])
        let chord = try await audition(score.notes)
        #expect(first.contains { abs($0) > 0.001 } && second.contains { abs($0) > 0.001 })
        let difference = chord.indices.map { abs(chord[$0] - first[$0] - second[$0]) }
        #expect((difference.max() ?? 1) < 0.0001)
        for _ in 0..<Int(out.format.sampleRate * 0.6 / 512) { _ = try block() }
        #expect(try block().allSatisfy { $0 == 0 })
        settings.volume = 0
        let muted = try await audition(score.notes)
        #expect(muted.allSatisfy { $0 == 0 })
        settings.volume = 0.65
        _ = try await audition(score.notes)
        piano.volume = 0
        #expect(try block().allSatisfy { $0 == 0 })
        #expect(piano.bufferedFrames == buffered && piano.renderedFrames == 0)

        _ = try await piano.play(score, at: 0, settings: settings)
        // The song has a silent lead-in. A preview should be audible over it.
        let live = try await audition([score.notes[0]])
        #expect(live.contains { abs($0) > 0.001 })
        #expect(piano.renderedFrames == live.count)
        piano.stopAudition()
        #expect(try block().allSatisfy { $0 == 0 })
        #expect(piano.renderedFrames == live.count + 512 && piano.underruns == 0)
    }

    @Test func leavingTheEditorCancelsPendingAndSoundingPreviews() async throws {
        let out = try OfflinePiano()
        let piano = out.piano
        let player = Player(output: piano)
        defer { player.cleanup() }
        let score = try song()
        player.song = score
        player.editing = true
        player.seek(0.5)
        player.audition(score.notes)
        let pending = try #require(piano.auditionTask)
        player.editing = false
        await pending.value
        #expect(pending.isCancelled && !piano.engine.isRunning)

        player.editing = true
        player.audition([score.notes[0]])
        let first = try #require(piano.auditionTask)
        player.audition([score.notes[1]])
        await piano.auditionTask?.value
        #expect(first.isCancelled && piano.engine.isRunning)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: out.format, frameCapacity: 512))
        player.editing = false
        let status = try piano.engine.renderOffline(512, to: buffer)
        try #require(status == .success && buffer.frameLength == 512)
        #expect(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: 512).allSatisfy { $0 == 0 })
        #expect(player.position == 0.5 && !player.playing && piano.renderedFrames == 0)
    }

    @Test func editorChordUsesTheOriginalProgramsAndBoundsRepeatedKeys() throws {
        let score = try song([
            Change(tick: 100, status: 0xc0, a: 40, b: 0),
            Change(tick: 150, status: 0xb0, a: 32, b: 8),
            Change(tick: 2_100, status: 0xc0, a: 73, b: 0),
        ])
        var settings = Settings()
        var repeated = score.notes[0]
        repeated.velocity = 21
        let chord = try NoteAudition.chord(score.notes + [repeated], in: score, settings: &settings)
        #expect(chord.notes.map(\.pitch) == [60, 74] && chord.notes.map(\.velocity) == [95, 80])
        #expect(chord.notes.allSatisfy { $0.start == 0 && $0.end == 0.32 })
        #expect(settings.instruments == .generalMIDI)
        #expect(settings.channelPrograms[chord.notes[0].route] == .standard(channel: 0, program: 40))
        #expect(settings.channelPrograms[chord.notes[1].route] == SoundFontProgram.ID(msb: 121, lsb: 8, program: 73))
        let override = SoundFontProgram.ID.standard(channel: 0, program: 55)
        settings.channelPrograms = [0: override]
        let forced = try NoteAudition.chord(score.notes, in: score, settings: &settings)
        #expect(forced.midiChannels == [0] && settings.channelPrograms == [0: override])
    }

    @Test func primedSFZStartsOnceAndResumesFromThePresentedFrame() async throws {
        let out = try OfflinePiano()
        let score = try song()
        let file = URL.temporaryDirectory.appending(component: UUID().uuidString + ".sfz")
        defer {
            out.piano.stop()
            try? FileManager.default.removeItem(at: file)
        }
        try "<region> sample=*sine".write(to: file, atomically: true, encoding: .utf8)
        var settings = Settings()
        settings.soundFont = file
        settings.rate = 1.25
        settings.volume = 0
        let start = 0.15
        out.piano.prime(score, at: start, settings: settings)
        try out.piano.waitForAudio()
        #expect(out.piano.bufferedFrames > 0 && out.piano.renderedFrames == 0)
        #expect(!out.piano.engine.isRunning)
        // A second load of the instrument would now fail.
        try FileManager.default.removeItem(at: file)
        settings.volume = 1
        settings.chooseStyle(.frost)
        _ = try await out.piano.play(score, at: start, settings: settings)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: out.format, frameCapacity: 512))
        func block() throws -> [Float] {
            let status = try out.piano.engine.renderOffline(512, to: buffer)
            try #require(status == .success && buffer.frameLength == 512)
            return Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: 512))
        }
        let original = try block() + block() + block()
        #expect(original.contains { abs($0) > 0.001 })
        // The device requested 1536 frames but only 713 were presented.
        // A second pause must continue to use the original render's timeline.
        for frame in [713, 987] {
            out.piano.pause()
            let position = start + Double(frame) * settings.rate / out.format.sampleRate
            _ = try await out.piano.play(score, at: position, settings: settings)
            #expect(out.piano.renderedFrames == 0)
            let resumed = try block()
            #expect(resumed.elementsEqual(original[frame..<(frame + 512)]))
        }
        out.piano.pause()
        settings.rate = 2
        await #expect(throws: CocoaError.self) {
            try await out.piano.play(score, at: start, settings: settings)
        }
        #expect(!out.piano.engine.isRunning)
    }

    @Test func rapidRestartsDiscardEarlierPCMAndRespectVolume() async throws {
        let out = try OfflinePiano()
        let score = try song()
        for _ in 0..<12 {
            let start = Task { try await out.piano.play(score, at: 0.11, settings: Settings()) }
            await Task.yield()
            start.cancel()
            out.piano.stop()
            _ = try? await start.value
            #expect(!out.piano.engine.isRunning)
        }
        let quiet = try await out.render(score, at: 0.6, seconds: 0.2)
        #expect((quiet.max() ?? 0) < 0.0001)
        var settings = Settings()
        settings.volume = 0
        let muted = try await out.render(score, at: 0.2, settings: settings, seconds: 0.15)
        #expect((muted.max() ?? 0) == 0)
        settings.volume = 1
        let audible = try await out.render(score, at: 0.2, settings: settings, seconds: 0.15)
        #expect((audible.max() ?? 0) > 0.001)

        _ = try await out.piano.play(score, at: 0.2, settings: settings)
        defer { out.piano.stop() }
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: out.format, frameCapacity: 512))
        for volume: Float in [1, 0, 1] {
            out.piano.volume = volume
            let status = try out.piano.engine.renderOffline(512, to: buffer)
            try #require(status == .success && buffer.frameLength == 512)
            let samples = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: 512)
            let peak = samples.map(abs).max() ?? 0
            #expect(volume == 0 ? peak == 0 : peak > 0.0001)
        }
        #expect(out.piano.renderedFrames == 1536)
    }

    @Test func longPedalChaseIsBoundedAndChannelSpecific() async throws {
        let notes = (0..<10_000).map { tick in
            Note(tick: tick, off: tick + 1, pitch: 64, track: 0, channel: UInt8(tick % 2), velocity: 80)
        }
        let song = try Song(
            id: UUID(), ppq: 500, tracks: 1, notes: notes, tempos: [0: 500_000],
            meters: [0: Meter()], keys: [0: 0], markers: [],
            controls: [Change(tick: 0, status: 0xb1, a: 64, b: 127)]
        )
        let chased = song.audio.held(at: 9.9985)
        #expect(chased.filter { $0.channel == 1 }.count == 1)
        #expect(chased.filter { $0.channel == 0 }.count == 1)
        #expect(song.audio.strikes.count == 10000)
    }

    @Test func missingBankLeavesPlaybackStopped() async throws {
        let out = try OfflinePiano()
        var settings = Settings()
        settings.soundFont = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".sf2")
        await #expect(throws: CocoaError.self) { try await out.render(song(), settings: settings) }
        #expect(!out.piano.engine.isRunning)
    }

    @Test func projectPlaysFromTheLibraryAfterDeletingTheOriginalSoundFont() async throws {
        let manager = FileManager.default
        let folder = URL.temporaryDirectory.appending(component: UUID().uuidString, directoryHint: .isDirectory)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: folder) }
        let source = folder.appending(component: "My Piano.sf2")
        try manager.copyItem(at: PianoBank.jv1080.url, to: source)
        let library = SoundFontLibrary(
            directory: folder.appending(component: "SoundFonts", directoryHint: .isDirectory))
        var project = Project()
        project.settings.bankChoice = .file(try await library.importFile(source))
        let saved = try project.encoded()
        try manager.removeItem(at: source)

        let reopened = try Project.read(saved)
        let output = try OfflinePiano()
        let samples = try await output.render(song(), settings: reopened.settings)
        #expect((samples.max() ?? 0) > 0.001)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CASCANTO_TEST_SOUNDFONT"] != nil))
    func customSoundFontSurvivesSeek() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["CASCANTO_TEST_SOUNDFONT"])
        let folder = URL.temporaryDirectory.appending(component: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = SoundFontLibrary(directory: folder)
        let out = try OfflinePiano()
        var settings = Settings()
        settings.bankChoice = .file(try await library.importFile(URL(fileURLWithPath: path)))
        let attack = try await out.render(song(), settings: settings)
        let resumed = try await out.render(song(), at: 0.25, settings: settings)
        #expect((attack.max() ?? 0) > 0.0001)
        #expect((resumed.max() ?? 0) > 0.0001)
    }
}

extension AudioTests {
    @Test func sameChannelOnDifferentPortsPlaysBothProgramsAndSeeksIndependently() async throws {
        let bank = try #require(Bundle.module.url(forResource: "Loop", withExtension: "sf3"))
        let out = try OfflinePiano()
        func track(_ port: UInt8, _ program: UInt8) -> [UInt8] {
            [
                0, 0xc0, program, 0, 0xff, 0x21, 1, port, 0, 0x90, 60, 80,
                0x87, 0x40, 0x80, 60, 0, 0, 0xff, 0x2f, 0,
            ]
        }
        let a = track(0, 0)
        let b = track(3, 40)
        func decode(_ tracks: [[UInt8]]) throws -> Song {
            try StandardMIDI().decode(SongFile(name: "Ports", data: Data(smf(tracks))))
        }
        let both = try decode([a, b])
        for soundFont in [nil, bank] {
            var settings = Settings()
            settings.instruments = .generalMIDI
            settings.soundFont = soundFont
            let first = try await out.render(decode([a]), at: 0.15, settings: settings, signed: true)
            let second = try await out.render(decode([b]), at: 0.15, settings: settings, signed: true)
            let combined = try await out.render(both, at: 0.15, settings: settings, signed: true)
            // Independent oscillators can differ in phase. Check that a muted
            // second port never suppresses the first port's held voice.
            let muted = try decode([a, [0, 0xb0, 7, 0] + b])
            let isolated = try await out.render(muted, at: 0.15, settings: settings, signed: true)
            func energy(_ samples: [Float]) -> Float { samples.reduce(0) { $0 + $1 * $1 } }
            #expect(energy(first) > 0.001 && energy(second) > 0.001)
            #expect(energy(isolated) > energy(first) * 0.8)
            #expect(energy(combined) > energy(first) * 0.8)
            if soundFont != nil {
                #expect(first.indices.allSatisfy { abs(combined[$0] - first[$0] - second[$0]) < 0.0001 })
                #expect(first.indices.allSatisfy { abs(isolated[$0] - first[$0]) < 0.0001 })
                settings.channelPrograms[48] = .standard(channel: 48)
                let unison = try await out.render(both, at: 0.15, settings: settings, signed: true)
                #expect(first.indices.allSatisfy { abs(unison[$0] - 2 * first[$0]) < 0.0001 })
            }
        }
    }

    @Test func generalMIDIRetriggersEveryTremoloStroke() async throws {
        let out = try OfflinePiano()
        let count = 16
        let notes = (0..<count).map { index in
            let start = index * 90
            return Note(
                tick: start, off: start + 70, pitch: 77, track: 0, channel: 12,
                velocity: index.isMultiple(of: 2) ? 96 : 80)
        }
        let score = try Song(
            id: UUID(), ppq: 500, tracks: 1, notes: notes, tempos: [0: 500_000],
            meters: [0: Meter()], keys: [0: 0], markers: [],
            controls: [Change(tick: 0, status: 0xcc, a: 48, b: 0)])
        #expect(score.usesEnsemble)
        #expect(score.audio.strikes.count == count)
        let samples = try await out.render(score, seconds: 1.44)
        let rate = out.format.sampleRate
        // Measure audio at the bowing frequency. A sustained string note
        // cannot reproduce the recurring 90 ms envelope of this performance.
        let window = Int((rate * 0.09).rounded())
        var envelope = [Double](repeating: 0, count: window)
        for i in samples.indices.dropFirst(window) {
            envelope[i % window] += Double(samples[i])
        }
        let mean = envelope.reduce(0, +)
        var cosine = 0.0
        var sine = 0.0
        for (i, level) in envelope.enumerated() {
            let phase = Double(i) * 2 * Double.pi / Double(window)
            cosine += level * cos(phase)
            sine += level * sin(phase)
        }
        #expect(mean > 0)
        #expect(hypot(cosine, sine) > mean * 0.025)
    }

    @Test func generalMIDIRendersDistinctInstrumentsAndRestoresProgramsOnSeek() async throws {
        let out = try OfflinePiano()
        func performance(_ program: UInt8, channel: UInt8 = 0) throws -> Song {
            try Song(
                id: UUID(), ppq: 500, tracks: 1,
                notes: [Note(tick: 1000, off: 2300, pitch: 60, track: 0, channel: channel, velocity: 90)],
                tempos: [0: 500_000], meters: [0: Meter()], keys: [0: 0], markers: [],
                controls: [
                    Change(tick: 0, status: 0xc0 | channel, a: 0, b: 0),
                    Change(tick: 400, status: 0xc0 | channel, a: program, b: 0),
                ])
        }
        var gm = Settings()
        gm.instruments = .generalMIDI
        let grand = try await out.render(performance(0), at: 0.95, settings: gm, seconds: 0.65, signed: true)
        let flute = try await out.render(performance(73, channel: 2), at: 0.95, seconds: 0.65, signed: true)
        let kit = try await out.render(performance(0, channel: 9), at: 0.95, seconds: 0.65, signed: true)
        for samples in [grand, flute, kit] {
            #expect(samples.map(abs).max()! > 0.001)
            #expect(samples.prefix(1000).allSatisfy { abs($0) < 0.0001 })
        }
        func difference(_ a: [Float], _ b: [Float]) -> Float {
            zip(a, b).reduce(Float(0)) { $0 + abs($1.0 - $1.1) } / Float(a.count)
        }
        #expect(difference(grand, flute) > 0.002)
        #expect(difference(grand, kit) > 0.002)
        let held = try await out.render(performance(73, channel: 2), at: 1.55)
        #expect(held.max()! > 0.001)
        var single = Settings()
        single.instruments = .single
        let fixed = try await out.render(performance(7), at: 0.95, settings: single)
        #expect(fixed.max()! > 0.001, "Program 7 must not become CC7 volume zero on piano playback")
    }
}

extension AudioTests {
    /// The fixture's programs are tuned an octave apart. Playing the same MIDI note on
    /// three channels must produce all three frequencies in the same rendered block.
    @Test func ensembleBankFollowsProgramChangesDrumsAndChannelOverrides() async throws {
        let bank = try #require(Bundle.module.url(forResource: "Loop", withExtension: "sf3"))
        let out = try OfflinePiano()
        let song = try Song(
            id: UUID(), ppq: 500, tracks: 3,
            notes: [
                Note(tick: 0, off: 600, pitch: 60, track: 0, channel: 0, velocity: 90),
                Note(tick: 0, off: 600, pitch: 60, track: 1, channel: 1, velocity: 90),
                Note(tick: 0, off: 600, pitch: 60, track: 2, channel: 9, velocity: 90),
                Note(tick: 1400, off: 2000, pitch: 60, track: 0, channel: 0, velocity: 90),
                Note(tick: 2800, off: 3600, pitch: 60, track: 0, channel: 0, velocity: 90),
            ], tempos: [0: 500_000], meters: [0: Meter()], keys: [0: 0], markers: [],
            controls: [
                Change(tick: 0, status: 0xc0, a: 40, b: 0),
                Change(tick: 1250, status: 0xc0, a: 73, b: 0),  // missing flute
                Change(tick: 2700, status: 0xb0, a: 32, b: 8),
                Change(tick: 2700, status: 0xc0, a: 40, b: 0),
                Change(tick: 3000, status: 0xc0, a: 0, b: 0),  // doesn't retune the held key
            ])
        func amplitude(_ hz: Double, _ samples: [Float]) -> Double {
            var real = 0.0
            var imaginary = 0.0
            let step = 2 * Double.pi * hz / out.format.sampleRate
            for (i, sample) in samples.enumerated() {
                real += Double(sample) * cos(step * Double(i))
                imaginary += Double(sample) * sin(step * Double(i))
            }
            return hypot(real, imaginary) / Double(samples.count)
        }
        var settings = Settings()
        settings.bankChoice = .file(bank)
        #expect(settings.usesGeneralMIDI(for: song))
        let chord = try await out.render(song, settings: settings, signed: true)
        for hz in [400.0, 800.0, 1600.0] {
            #expect(amplitude(hz, chord) > 0.01, "Missing \(hz) Hz")
        }
        let flute = try await out.render(song, at: 1.4, settings: settings, signed: true)
        var fallback = Settings()
        fallback.selectBank(.system)
        fallback.instruments = .single
        fallback.preset = 73
        let system = try await out.render(song, at: 1.4, settings: fallback, signed: true)
        #expect(flute.map(abs).max()! > 0.01)
        #expect(zip(flute, system).allSatisfy { abs($0 - $1) < 0.0001 })
        let held = try await out.render(song, at: 3.2, settings: settings, signed: true)
        #expect(amplitude(200, held) > 0.01)
        settings.instruments = .generalMIDI
        settings.channelPrograms[0] = .standard(channel: 0)
        let overridden = try await out.render(song, at: 3.2, settings: settings, signed: true)
        #expect(amplitude(400, overridden) > 0.01)
        #expect(amplitude(200, overridden) < 0.001)
        settings.instruments = .single
        let single = try await out.render(song, settings: settings, signed: true)
        #expect(amplitude(400, single) > 0.01)
        #expect(amplitude(800, single) < 0.001)
    }

    @Test func bankSelectWaitsForProgramChangeAndPreservesLongSustains() async throws {
        let bank = try #require(Bundle.module.url(forResource: "Loop", withExtension: "sf3"))
        var settings = Settings()
        settings.bankChoice = .file(bank)
        let out = try OfflinePiano()
        let song = try Song(
            id: UUID(), ppq: 500, tracks: 1,
            notes: [
                Note(tick: 100, off: 600, pitch: 60, track: 0, channel: 0, velocity: 100),
                Note(tick: 1000, off: 26000, pitch: 60, track: 0, channel: 0, velocity: 100),
            ], tempos: [0: 500_000], meters: [0: Meter()], keys: [0: 0], markers: [],
            controls: [
                Change(tick: 0, status: 0xc0, a: 40, b: 0),
                Change(tick: 50, status: 0xb0, a: 0, b: 8),
                Change(tick: 1000, status: 0xc0, a: 40, b: 0),
            ])
        for (time, hz) in [(0.1, 800), (1.0, 200), (24.0, 200)] {
            let audio = try await out.render(song, at: time, settings: settings, seconds: 0.25, signed: true)
            let cycles = zip(audio, audio.dropFirst()).filter { $0.0 <= 0 && $0.1 > 0 }.count
            #expect(abs(cycles - hz / 4) <= 2)
            #expect(audio.map(abs).max()! > 0.01)
        }
    }

    @Test func secondaryBankFollowsEarlierControllersAndHeldProgramsOnSeek() async throws {
        let loop = try #require(Bundle.module.url(forResource: "Loop", withExtension: "sf3"))
        let out = try OfflinePiano()
        let score = try Song(
            id: UUID(), ppq: 500, tracks: 1,
            notes: [
                Note(tick: 0, off: 200, pitch: 60, track: 0, channel: 0, velocity: 75),
                Note(tick: 1000, off: 3000, pitch: 60, track: 0, channel: 0, velocity: 75),
            ], tempos: [0: 500_000], meters: [0: Meter()], keys: [0: 0], markers: [],
            controls: [
                Change(tick: 400, status: 0xb0, a: 7, b: 0),
                Change(tick: 900, status: 0xc0, a: 40, b: 0),
                Change(tick: 1050, status: 0xc0, a: 0, b: 0),
                Change(tick: 1800, status: 0xb0, a: 7, b: 100),
            ])
        var settings = Settings()
        settings.soundFontPriority = [PianoBank.jv1080.url, loop]
        let muted = try await out.render(score, at: 1.4, settings: settings, seconds: 0.2)
        #expect(muted.max()! < 0.0001)
        let resumed = try await out.render(score, at: 2.2, settings: settings, seconds: 0.25, signed: true)
        let cycles = zip(resumed, resumed.dropFirst()).filter { $0.0 <= 0 && $0.1 > 0 }.count
        #expect(abs(cycles - 200) <= 2)  // 800 Hz program 40 on the second bank.
    }

    @Test func unavailableEnsembleBankDoesNotSilentlyPlaySystemSounds() async throws {
        var settings = Settings()
        settings.instruments = .generalMIDI
        settings.bankChoice = .file(URL.temporaryDirectory.appending(component: "\(UUID()).sf3"))
        let out = try OfflinePiano()
        await #expect(throws: (any Error).self) { try await out.render(song(), settings: settings) }
        #expect(!out.piano.engine.isRunning)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CASCANTO_TEST_GM_SOUNDFONT"] != nil))
    func customGeneralMIDIBankPlaysDistinctMelodiesAndDrums() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["CASCANTO_TEST_GM_SOUNDFONT"])
        let url = URL(fileURLWithPath: path)
        let programs = try await Preferences.shared.soundFontLibrary.availablePrograms([url])
        let kits = programs.filter(\.id.percussion).count
        print("General MIDI bank \(url.lastPathComponent) has \(programs.count) presets including \(kits) kits")
        let out = try OfflinePiano()
        var custom = Settings()
        custom.bankChoice = .file(url)
        var prior = [[Float]]()
        for (channel, program) in [(0, 0), (1, 40), (2, 73), (9, 0)] {
            let patch = SoundFontProgram.ID.standard(channel: channel, program: UInt8(program))
            try #require(programs.contains { $0.id == patch })
            let ch = UInt8(channel)
            let score = try Song(
                id: UUID(), ppq: 500, tracks: 1,
                notes: [Note(tick: 1000, off: 2000, pitch: 60, track: 0, channel: ch, velocity: 100)],
                tempos: [0: 500_000], meters: [0: Meter()], keys: [0: 0], markers: [],
                controls: [Change(tick: 0, status: 0xc0 | ch, a: UInt8(program), b: 0)])
            custom.instruments = channel == 0 ? .generalMIDI : .automatic
            let audio = try await out.render(score, at: 0.95, settings: custom, signed: true)
            var system = Settings()
            system.instruments = .generalMIDI
            let reference = try await out.render(score, at: 0.95, settings: system, signed: true)
            #expect(audio.map(abs).max()! > 0.001)
            for other in prior + [reference] {
                let difference = zip(audio, other).reduce(Float(0)) { $0 + abs($1.0 - $1.1) }
                #expect(difference / Float(audio.count) > 0.001)
            }
            prior.append(audio)
        }
    }
}
