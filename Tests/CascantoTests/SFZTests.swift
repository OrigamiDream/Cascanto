import AVFoundation
import Testing

@testable import Cascanto

struct SFZTests {
    private let root = URL.temporaryDirectory.appending(component: UUID().uuidString, directoryHint: .isDirectory)
    private var source: URL { root.appending(path: "Source", directoryHint: .isDirectory) }
    private var library: URL { root.appending(path: "Banks", directoryHint: .isDirectory) }

    private func recording(_ url: URL, frequency: Double = 400) throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 12_000))
        buffer.frameLength = buffer.frameCapacity
        for i in 0..<Int(buffer.frameLength) {
            buffer.floatChannelData![0][i] = 0.5 * Float(sin(2 * .pi * Double(i) * frequency / format.sampleRate))
        }
        try file.write(from: buffer)
    }

    @MainActor @Test func importedInstrumentSharesAssetsAndSurvivesRelocation() async throws {
        let manager = FileManager.default
        let store = try #require(UserDefaults(suiteName: root.lastPathComponent))
        defer {
            store.removePersistentDomain(forName: root.lastPathComponent)
            try? manager.removeItem(at: root)
        }
        let folder = source.appending(path: "Concert", directoryHint: .isDirectory)
        let includes = folder.appending(path: ".Maps", directoryHint: .isDirectory)
        try manager.createDirectory(at: includes, withIntermediateDirectories: true)
        let audio = source.appending(component: "Grand C.wav")
        try recording(audio)
        try #"<region> sample=..\Grand C.wavlokey=C4 hikey=C4 pan=-100"#.write(
            to: includes.appending(component: "Key map.sfext"), atomically: true, encoding: .utf8)
        let map = """
            // Test a shared key map, hidden include directory and paths with spaces.
            <global> tune=-40
            <group> lovel=1 hivel=80 cutoff=500
            #include "Key map.sfext"
            <group> lovel=81 hivel=127 cutoff=12000
            #include ".Maps/Key map.sfext"
            """
        let input = folder.appending(component: "Grand.SFZ")
        try map.write(to: input, atomically: true, encoding: .utf8)
        let preferences = Preferences(store: store, soundFontDirectory: library)
        let first = try await preferences.addSoundFont(input)
        #expect(try await preferences.addSoundFont(input) == first)
        // A library from the earlier preview can still reference a separate
        // include. Re-importing the expanded copy should reuse that preset.
        let expanded = try String(contentsOf: first, encoding: .utf8)
        let include = library.appending(component: "Existing.sfext")
        try expanded.write(to: include, atomically: true, encoding: .utf8)
        try #"#include "Existing.sfext""#.write(to: first, atomically: true, encoding: .utf8)
        #expect(try await preferences.addSoundFont(input) == first)
        try expanded.write(to: first, atomically: true, encoding: .utf8)
        let other = folder.appending(component: "Grand II.sfz")
        try map.write(to: other, atomically: true, encoding: .utf8)
        let second = try await preferences.addSoundFont(other)
        let assets = library.appending(path: "SFZ Assets")
        #expect(try manager.contentsOfDirectory(atPath: assets.path).count == 1)
        try recording(audio, frequency: 700)
        let changed = try await preferences.addSoundFont(input)
        #expect(changed.lastPathComponent == "Grand 2.SFZ")
        try manager.removeItem(at: source)
        let restored = Preferences(store: store, soundFontDirectory: library)
        #expect(restored.soundFonts == [first, second, changed])
        let programs = try await restored.soundFontLibrary.availablePrograms([first])
        #expect(programs.map(\.id) == [.standard(channel: 0)])
        #expect(programs.first?.name == "Grand")
        let portable = try String(contentsOf: first, encoding: .utf8)
        #expect(portable.contains("cutoff=500") && portable.contains("cutoff=12000"))
        #expect(!portable.contains("#include") && !portable.contains(source.path))
        var project = Project()
        project.settings.soundFont = first
        restored.removeSoundFont(first)
        let settings = try Project.read(project.encoded()).settings
        let output = try render(settings, pitch: 60)
        #expect((output.left.max() ?? 0) > 0.1 && peak(output.right) < 0.000001)
        // 400 Hz tuned down 40 cents and resampled from 24 kHz to 48 kHz.
        let cycles = zip(output.left, output.left.dropFirst()).filter { $0 <= 0 && $1 > 0 }.count
        #expect((99...101).contains(cycles))
        var ensemble = settings
        ensemble.instruments = .generalMIDI
        #expect(try render(ensemble, pitch: 60).left == output.left)
        #expect(try render(settings, pitch: 61).left.allSatisfy { $0 == 0 })
    }

    private func render(
        _ settings: Settings, pitch: Int, at time: Double = 0, gate: Int = 1000,
        controls: [Change] = [], extra: [Note] = [], mutedLines: Set<Int> = []
    ) throws
        -> (left: [Float], right: [Float])
    {
        let note = Note(tick: 0, off: gate, pitch: pitch, track: 0, channel: 0, velocity: 127)
        var song = try Song(
            id: UUID(), ppq: 500, tracks: 1, notes: [note] + extra, tempos: [0: 500_000], meters: [0: Meter()],
            keys: [0: 0], markers: [], controls: controls)
        song.mutedLines = mutedLines
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let audio = PerformanceAudio(format: format)
        try audio.prepare(song, at: time, settings: settings)
        var left = [Float]()
        var right = [Float]()
        for _ in 0..<24 {
            let buffer = try audio.nextBlock()
            let channels = try #require(buffer.floatChannelData)
            left.append(contentsOf: UnsafeBufferPointer(start: channels[0], count: Int(buffer.frameLength)))
            right.append(contentsOf: UnsafeBufferPointer(start: channels[1], count: Int(buffer.frameLength)))
        }
        return (left, right)
    }

    private func preset(_ text: String) throws -> Settings {
        var settings = Settings()
        let file = source.appending(component: "Instrument.sfz")
        try text.write(to: file, atomically: true, encoding: .utf8)
        settings.soundFont = file
        return settings
    }

    /// Eight distinguishable frames at half the renderer's sample rate.
    private func steps(markers: Bool = false) throws {
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        var wave = Data()
        func tag(_ name: String) { wave.append(contentsOf: name.utf8) }
        func word(_ value: UInt32) {
            withUnsafeBytes(of: value.littleEndian) { wave.append(contentsOf: $0) }
        }
        tag("RIFF")
        word(markers ? 120 : 52)
        tag("WAVEfmt ")
        for value: UInt32 in [16, 0x10001, 24000, 48000, 0x100002] { word(value) }
        tag("data")
        word(16)
        for step: Int16 in 1...8 {
            withUnsafeBytes(of: (step * 2048).littleEndian) { wave.append(contentsOf: $0) }
        }
        if markers {
            tag("smpl")
            for value: UInt32 in [60, 0, 0, 0, 60, 0, 0, 0, 1, 0, 0, 0, 2, 6, 0, 0] { word(value) }
        }
        try wave.write(to: source.appending(component: "steps.wav"))
    }

    private func peak(_ signal: some Collection<Float>) -> Float {
        signal.reduce(0) { max($0, abs($1)) }
    }

    @Test func loopBoundariesAndCountsUseOriginalFrames() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try steps(markers: true)
        let map = "<region> sample=steps.wav pitch_keycenter=60 "
        let embedded = try render(preset(map), pitch: 72)
        // sfizz applies instrument gain. Normalize the staircase so each
        // original frame is identifiable without assuming a master level.
        let unit = try #require(embedded.left.first)
        try #require(unit > 0.01)
        func levels(_ pcm: [Float], _ n: Int) -> [Int] {
            pcm.prefix(n).map { Int(($0 / unit).rounded()) }
        }
        #expect(levels(embedded.left, 13) == [1, 2, 3, 4, 5, 6, 7, 3, 4, 5, 6, 7, 3])
        let dry = try render(preset(map + "loop_mode=no_loop"), pitch: 72)
        #expect(peak(dry.left.dropFirst(8)) < 0.00001)
        let finite = try render(
            preset(map + "loop_mode=loop_continuous loop_start=1 loop_end=3 loop_count=2 offset=1"), pitch: 72)
        #expect(levels(finite.left, 12) == [2, 3, 4, 2, 3, 4, 2, 3, 4, 5, 6, 7])
        #expect(peak(finite.left.dropFirst(13)) < 0.00001)
        let looped = try preset(map + "loop_mode=loop_continuous loop_start=2 loop_end=6")
        let pitched = try render(looped, pitch: 60)
        #expect(levels(pitched.left, 15).suffix(3) == [7, 5, 3])
        let seek = try render(looped, pitch: 60, at: 0.101)
        #expect(seek.left.prefix(4096).elementsEqual(pitched.left.dropFirst(4848).prefix(4096)))
    }

    @Test func sustainExitsIntoTailWhileContinuousLoopsDuringRelease() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try steps()
        let map = "<group> sample=steps.wav loop_start=2 loop_end=6 ampeg_release=0.1 <region> loop_mode="
        let held = try render(preset(map + "loop_sustain"), pitch: 72, gate: 3)
        let continuous = try render(preset(map + "loop_continuous"), pitch: 72, gate: 3)
        #expect(peak(held.left[120..<144]) > 0.1)
        #expect(peak(held.left.dropFirst(160)) < 0.0001)
        #expect(continuous.left[512] > 0.01)
        #expect(peak(continuous.left.dropFirst(4944)) < 0.0001)
        let twice = try render(preset("<region> sample=steps.wav count=2"), pitch: 72)
        #expect(peak(twice.left[9...12]) > 0.05)
        #expect(peak(twice.left.suffix(1024)) < 0.0001)
    }

    @Test func releaseSamplesRespectKeyUpPedalVelocityAndDecay() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try recording(source.appending(component: "C.wav"))
        let settings = try preset(
            """
            <group> sample=C.wav key=60 lovel=100 loop_mode=one_shot end=2399
            <region> trigger=release_key pan=-100
            <region> trigger=release pan=100 rt_decay=40 rt_dead=on
            """)
        let pedal = [Change(tick: 0, status: 0xb0, a: 64, b: 127), Change(tick: 150, status: 0xb0, a: 64, b: 0)]
        let output = try render(settings, pitch: 60, gate: 50, controls: pedal)
        #expect(peak(output.left.prefix(2400)) < 0.00001)
        #expect(peak(output.left[2400..<2500]) > 0.1)
        #expect(peak(output.left.dropFirst(7400)) < 0.0001)
        #expect(peak(output.right.prefix(7200)) < 0.00001)
        #expect(peak(output.right[7200..<7300]) > 0.05)
        #expect(peak(output.right) < 0.9 * peak(output.left))
        #expect(peak(output.right.dropFirst(12100)) < 0.0001)
        let resumed = try render(settings, pitch: 60, at: 0.175, gate: 50, controls: pedal)
        #expect(resumed.right.prefix(3000).elementsEqual(output.right.dropFirst(8400).prefix(3000)))
        #expect(peak(resumed.left) < 0.00001)
        var quiet = settings
        quiet.velocity = 0.5
        let soft = try render(quiet, pitch: 60, gate: 50, controls: pedal)
        #expect(peak(soft.left + soft.right) < 0.00001)
        let oneShot = try preset("<region> sample=C.wav key=60 loop_mode=one_shot")
        let ringing = try render(oneShot, pitch: 60, gate: 2)
        #expect(ringing.left[4830] > 0.1)
        let chased = try render(oneShot, pitch: 60, at: 0.1, gate: 2)
        #expect(chased.left.prefix(2048).elementsEqual(ringing.left.dropFirst(4800).prefix(2048)))
    }

    @Test func effectsPreserveDrySignalAndReturnIndependentScaledTails() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try steps()
        let map = "<global> effect1=100 <group> sample=steps.wav <region> "
        let dry = try render(preset(map + "effect1=0 effect2=0"), pitch: 72)
        let chorus = try render(preset(map + "effect1=0 effect2=100"), pitch: 72)
        let reverb = try render(preset(map), pitch: 72)
        let both = try render(preset(map + "effect1=50 effect2=25"), pitch: 72)
        #expect(peak(dry.left.dropFirst(8)) < 0.000001)
        #expect(abs(peak(both.left.prefix(128)) - peak(dry.left.prefix(128))) < 0.0001)
        #expect(peak(chorus.left[400..<1100]) > 0.01)
        #expect(peak(chorus.left.dropFirst(1400)) < 0.00001)
        #expect(peak(reverb.left.suffix(4096)) > 0.00001)
        #expect(reverb.left != reverb.right && chorus.left != chorus.right)
        let error = both.left.indices.dropFirst(8).map { i in
            abs(both.left[i] - 0.5 * reverb.left[i] - 0.25 * chorus.left[i])
        }
        #expect(error.max()! < 0.0001)
        let custom = try render(preset(map + "<effect> type=gain bus=fx1 fx1tomain=0"), pitch: 72)
        #expect(peak(custom.left.suffix(4096)) < 0.000001)
    }

    @Test func playbackHonorsRangeOffsetRandomSelectionReleaseAndEndOfWaveform() throws {
        let manager = FileManager.default
        try manager.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        try recording(source.appending(component: "C.wav"))
        let settings = try preset(
            """
            <group> lokey=60 hikey=72 pitch_keycenter=60 loop_mode=no_loop ampeg_release=0.05
            <region> sample=C.wav lorand=0 hirand=0.5 offset=60 pan=-100
            <region> sample=C.wav lorand=0.5 hirand=1 offset=120 pan=100
            """)
        let pcm = try render(settings, pitch: 72)
        #expect(min(peak(pcm.left), peak(pcm.right)) < 0.00001)
        #expect(max(peak(pcm.left), peak(pcm.right)) > 0.2)
        #expect(peak(pcm.left.suffix(300)) + peak(pcm.right.suffix(300)) < 0.00001)
        let released = try render(settings, pitch: 60, gate: 50)
        #expect(peak(released.left + released.right) > 0.2)
        #expect(peak(released.left.suffix(7000)) + peak(released.right.suffix(7000)) < 0.0001)
    }

    @Test func nativeMacrosGeneratorsAndEnvelopesSurviveImport() async throws {
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let map = source.appending(component: "Synth.sfz")
        try """
        #define $osc *sine
        <global> ampeg_attack=0.1
        <region> key=60 sample=$osc
        """.write(to: map, atomically: true, encoding: .utf8)
        var settings = Settings()
        settings.soundFont = try await SoundFontLibrary(directory: library).importFile(map)
        try FileManager.default.removeItem(at: source)
        let wave = try render(settings, pitch: 60)
        let steady = peak(wave.left[6000..<8000])
        #expect(steady > 0.01 && peak(wave.left.prefix(240)) < steady * 0.25)
        #expect(try peak(render(settings, pitch: 61).left) == 0)
    }

    @Test func expressionControlsTheAttackAndTheHeldVoice() throws {
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try recording(source.appending(component: "C.wav"))
        let settings = try preset("<region> sample=C.wav key=60")
        let full = try peak(render(settings, pitch: 60).left)
        try #require(full > 0.01)
        // Expression may fall on the same tick as a high-velocity attack.
        // Even a brief ramp from the default value lets the hammer through.
        let controls = [
            Change(tick: 0, status: 0xb0, a: 11, b: 10),
            Change(tick: 50, status: 0xb0, a: 11, b: 64),
            Change(tick: 100, status: 0xb0, a: 11, b: 127),
            Change(tick: 160, status: 0xb0, a: 11, b: 0),
        ]
        let pcm = try render(settings, pitch: 60, controls: controls).left
        #expect(peak(pcm.prefix(2400)) < full * 0.01)
        #expect(abs(peak(pcm[2400..<4800]) / full - 0.254) < 0.01)
        #expect(abs(peak(pcm[4800..<7680]) / full - 1) < 0.001)
        #expect(peak(pcm.suffix(4096)) < 0.00001)
        let resumed = try render(settings, pitch: 60, at: 0.075, controls: controls).left
        #expect(resumed.prefix(3600).elementsEqual(pcm[3600..<7200]))
    }

    @Test func authoredExpressionMappingsTakePrecedenceAcrossTheInstrument() throws {
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let half = [Change(tick: 0, status: 0xb0, a: 11, b: 64)]
        let zero = [Change(tick: 0, status: 0xb0, a: 11, b: 0)]
        let plain = "<region> sample=*sine key=60"
        let full = try peak(render(preset(plain), pitch: 60).left)
        try #require(full > 0.01)
        // A linear connection must not also receive the quadratic fallback.
        try "<group> amplitude_oncc11=100 amplitude_curvecc11=0 amplitude_smoothcc11=0".write(
            to: source.appending(component: "Dynamics.sfz"), atomically: true, encoding: .utf8)
        let linear = try preset("#include \"Dynamics.sfz\"\n\(plain)")
        let mapped = try render(linear, pitch: 60, controls: half)
        // Authored CCs keep sfizz's own attack ramp.
        #expect(abs(peak(mapped.left.suffix(4096)) / full - 64.0 / 127.0) < 0.01)
        // A controller may select regions or be assigned a non-volume role.
        for assignment in [
            "locc11=0 hicc11=80", "pitch_oncc11=100", "sustain_cc=11", "sostenuto_cc=11",
            "<effect> type=com.mda.Detune bus=fx2 param_offset=10",
        ] {
            let settings = try preset("\(plain) <region> sample=*sine key=61 \(assignment)")
            let output = try render(settings, pitch: 60, controls: zero)
            #expect(abs(peak(output.left) / full - 1) < 0.001, "\(assignment)")
        }
    }

    @Test func expressionRespectsDefaultsResetsAndSeparateChannels() throws {
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = try preset("<control> set_cc11=64\n<region> sample=*sine key=60")
        let normal = try render(settings, pitch: 60).left
        let mute = Change(tick: 0, status: 0xb0, a: 11, b: 0)
        let reset = Change(tick: 100, status: 0xb0, a: 121, b: 0)
        let restored = try render(settings, pitch: 60, controls: [mute, reset]).left
        #expect(peak(restored.prefix(4800)) == 0)
        #expect(abs(peak(restored.suffix(4096)) - peak(normal)) < 0.0001)
        let other = Note(tick: 0, off: 1000, pitch: 60, track: 0, channel: 1, velocity: 127)
        let split = try render(settings, pitch: 60, controls: [mute], extra: [other])
        #expect(split.left == normal)
        let full = Change(tick: 0, status: 0xb0, a: 11, b: 127)
        let maximum = try render(settings, pitch: 60, controls: [full]).left
        #expect(abs(peak(normal) / peak(maximum) - 0.254) < 0.01)
    }

    @Test func muteSFZAndFallbackVoicesIndependently() throws {
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var settings = try preset("<region> key=60 sample=*sine")
        settings.instruments = .generalMIDI
        let other = Note(tick: 0, off: 1000, pitch: 64, track: 0, channel: 1, velocity: 90)
        let program = Change(tick: 0, status: 0xc1, a: 40, b: 0)
        func samples(muting lines: Set<Int>) throws -> [Float] {
            try render(settings, pitch: 60, controls: [program], extra: [other], mutedLines: lines).left
        }
        let first = try samples(muting: [other.line])
        #expect(try first == render(settings, pitch: 60).left)
        #expect(try peak(samples(muting: [0])) > 0.001)
        #expect(try peak(samples(muting: [0, other.line])) == 0)
    }

    @Test func separateControllersAndGeneralMIDIFallback() throws {
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var settings = try preset("<region> key=60 sample=*sine")
        let mute = Change(tick: 0, status: 0xb0, a: 7, b: 0)
        let other = Note(tick: 100, off: 300, pitch: 60, track: 0, channel: 1, velocity: 100)
        let split = try render(settings, pitch: 60, controls: [mute], extra: [other])
        // Allow sfizz to finish its 10 ms smoothing ramp.
        #expect(peak(split.left[3200..<4700]) < 0.0001)
        #expect(peak(split.left.suffix(4096)) > 0.01)
        settings.instruments = .generalMIDI
        let program = Change(tick: 0, status: 0xc1, a: 40, b: 0)
        let mixed = try render(settings, pitch: 61, controls: [program], extra: [other])
        #expect(peak(mixed.left.suffix(4096)) > 0.0001)
    }

    @Test func priorityMixesSFZAndMultipleBanksWithoutDoublingPrograms() throws {
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let piano = try preset("<region> key=60 sample=*sine volume=-10")
        let loop = try #require(Bundle.module.url(forResource: "Loop", withExtension: "sf3"))
        let jv = PianoBank.jv1080.url
        var settings = piano
        settings.soundFontPriority += [jv, loop]
        settings.instruments = .generalMIDI

        // Each bank has program zero. Only the SFZ should sound on channel 1.
        // Channel 2 needs JV's program 1, channel 3 and drums need the SF3.
        let controls = [Change(tick: 0, status: 0xc1, a: 1, b: 0), Change(tick: 0, status: 0xc2, a: 40, b: 0)]
        let notes = [UInt8(1), 2, 9].map {
            Note(tick: 0, off: 1000, pitch: 60, track: 0, channel: $0, velocity: 50)
        }
        let mix = try render(settings, pitch: 60, controls: controls, extra: notes).left
        var expected = try render(piano, pitch: 60).left
        for (index, note) in notes.enumerated() {
            var solo = Settings()
            solo.soundFont = index == 0 ? jv : loop
            solo.instruments = .generalMIDI
            // Mute the helper's channel 1, leaving just one reference voice.
            let mute = Change(tick: 0, status: 0xb0, a: 7, b: 0)
            let part = try render(solo, pitch: 60, controls: [mute] + controls, extra: [note]).left
            #expect(peak(part) > 0.001)
            for i in expected.indices { expected[i] += part[i] }
        }
        #expect(zip(mix, expected).allSatisfy { abs($0 - $1) < 0.0001 })

        var reference = Settings()
        reference.soundFont = loop
        reference.instruments = .generalMIDI
        let first = try render(settings, pitch: 60).left
        settings.soundFontPriority.swapAt(0, 2)
        let reordered = try render(settings, pitch: 60).left
        #expect(reordered != first)
        #expect(try reordered == render(reference, pitch: 60).left)
        settings.soundFontPriority.swapAt(0, 2)
        settings.instruments = .single
        reference.instruments = .single
        settings.preset = 40
        reference.preset = 40
        #expect(try render(settings, pitch: 60).left == render(reference, pitch: 60).left)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CASCANTO_TEST_SFZ_SOURCE"] != nil))
    func originalPianoFolderImportsAndPlays() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["CASCANTO_TEST_SFZ_SOURCE"])
        defer { try? FileManager.default.removeItem(at: root) }
        let bank = SoundFontLibrary(directory: library)
        let files = try await bank.sources(in: URL(fileURLWithPath: path))
        try #require(!files.isEmpty)
        for item in files {
            var settings = Settings()
            settings.soundFont = try await bank.importFile(item.file)
            let rendered = try render(settings, pitch: 60)
            #expect(peak(rendered.left + rendered.right) > 0.01, "\(item.file.lastPathComponent)")
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CASCANTO_TEST_SFZ_DIRECTORY"] != nil))
    func installedPianoPresetsKeepVelocityCoverageAfterRelocationAndRename() throws {
        let folder = try #require(ProcessInfo.processInfo.environment["CASCANTO_TEST_SFZ_DIRECTORY"])
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        let files = try FileManager.default.contentsOfDirectory(
            at: URL(fileURLWithPath: folder), includingPropertiesForKeys: nil
        ).filter { $0.pathExtension.lowercased() == "sfz" }
        try #require(!files.isEmpty)
        func coverage(_ file: URL) throws -> [Bool] {
            var settings = Settings()
            settings.soundFont = file
            return try [16, 40, 64, 80, 95, 105, 112, 127].map { velocity in
                settings.velocity = (Double(velocity) + 0.1) / 127
                let output = try render(settings, pitch: 60)
                let samples = output.left + output.right
                let finite = samples.allSatisfy(\.isFinite)
                #expect(finite, "\(file.lastPathComponent) velocity \(velocity)")
                return peak(samples) > 0.0001
            }
        }
        for file in files {
            let renamed = library.appending(component: "\(UUID().uuidString).sfz")
            try SFZSource(file).libraryCopy(in: library).write(to: renamed)
            // Sparse maps may deliberately leave some velocities silent.
            let original = try coverage(file)
            #expect(original.contains(true), "\(file.lastPathComponent)")
            #expect(try coverage(renamed) == original, "\(file.lastPathComponent)")
        }
    }

    @MainActor @Test func folderImportKeepsHierarchyAndReportsIndividualFailures() async throws {
        let manager = FileManager.default
        let store = try #require(UserDefaults(suiteName: root.lastPathComponent))
        defer {
            store.removePersistentDomain(forName: root.lastPathComponent)
            try? manager.removeItem(at: root)
        }
        let nested = source.appending(path: "Acoustic/Grand", directoryHint: .isDirectory)
        try manager.createDirectory(at: nested, withIntermediateDirectories: true)
        try recording(source.appending(component: "C.wav"))
        let map = "<region> sample=../../C.wav key=60"
        let first = nested.appending(component: "Piano.sfz")
        try map.write(to: first, atomically: true, encoding: .utf8)
        try manager.copyItem(at: PianoBank.jv1080.url, to: source.appending(component: "Electric.SF2"))
        try Data().write(to: nested.appending(component: "Broken.sfz"))
        try Data().write(to: source.appending(component: ".Hidden.sfz"))
        let preferences = Preferences(store: store, soundFontDirectory: library)
        let prior = try await preferences.addSoundFont(first)
        #expect(SoundFontLibrary.accepts(source))
        let result = await preferences.addSoundFonts([source])
        #expect(result.files.count == 2 && result.files.contains(prior))
        #expect(result.selections == [prior])
        #expect(result.failures.count == 1 && result.failures[0].contains("Broken.sfz"))
        #expect(await preferences.addSoundFonts([source]).files == result.files)
        try manager.removeItem(at: source)
        let restored = Preferences(store: store, soundFontDirectory: library)
        #expect(restored.soundFonts.count == 2)
        #expect(restored.soundFontTree.map(\.name) == ["Source"])
        let children = try #require(restored.soundFontTree.first?.children)
        #expect(children.map(\.name) == ["Acoustic", "Electric.SF2"])
        #expect(children[0].children?.first?.name == "Grand")
        let preset = try #require(children[0].children?.first?.children?.first?.file)
        #expect(preset == prior)
        let tree = restored.soundFontTree
        #expect(SoundFontNode.visible(tree, expanded: []).map(\.depth) == [0])
        let expanded = SoundFontNode.visible(tree, expanded: [tree[0].id, children[0].id])
        #expect(expanded.map(\.depth) == [0, 1, 2, 1])
        #expect(expanded.map(\.name) == ["Source", "Acoustic", "Grand", "Electric.SF2"])

        let preview = restored.makePreview()
        preview.settings.bankChoice = .file(preset)
        preview.settings.soundFontPriority.append(result.files[1])
        let reopened = Preferences(store: store, soundFontDirectory: library)
        #expect(reopened.makePreview().settings.bankChoice == .file(prior))
        #expect(reopened.newProject().settings.soundFontPriority == result.files)

        restored.removeSoundFont(prior)
        #expect(restored.soundFontTree.first?.children?.map(\.name) == ["Electric.SF2"])
        #expect(manager.fileExists(atPath: prior.path))
        #expect(restored.soundFontPaths[prior.lastPathComponent] == nil)
    }

    @Test func repeatedSetsOfStyleVariantsUseShortNames() async throws {
        let manager = FileManager.default
        defer { try? manager.removeItem(at: root) }
        for style in ["", " - Studio", " - Live"] {
            for variant in ["", " (Soft)", " (Bright)", " (Bright, Wide)"] {
                let directory = source.appending(path: "Presets/Style" + style, directoryHint: .isDirectory)
                try manager.createDirectory(at: directory, withIntermediateDirectories: true)
                try Data().write(to: directory.appending(component: "Strings" + style + variant + ".sfz"))
            }
        }
        let files = try await SoundFontLibrary(directory: library).sources(in: source)
        #expect(files.count == 12)
        #expect(Set(files.map { $0.path[1] }) == ["Normal", "Studio", "Live"])
        #expect(Set(files.map { $0.path[2] }) == ["Standard", "Soft", "Bright", "Bright, Wide"])
        #expect(files.allSatisfy { $0.path.count == 3 && $0.path[0] == "Source" })
    }

    @Test func filterDefaultsRespectScopeAndExplicitCutoffs() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        func wave(_ map: String) throws -> [Float] {
            try render(preset(map), pitch: 60).left
        }
        let dry = try wave("<region> sample=*sine")
        let filtered = try wave("<region> sample=*sine cutoff=50")
        #expect(peak(dry) > 0.01)
        #expect(peak(filtered.suffix(2048)) < 0.1 * peak(dry))
        #expect(try wave("<group> fil_type=lpf_2p <region> sample=*sine") == dry)
        #expect(try wave("<global> cutoff=50 <master> fil_type=lpf_2p <group> <region> sample=*sine") == filtered)
        #expect(try wave("<group> fil_type=lpf_2p <region> cutoff=50 sample=*sine") == filtered)
        #expect(try wave("<group> fil2_type=lpf_2p <region> cutoff2=50 sample=*sine") == filtered)
        // sfizz's filter can produce a small start-up transient at zero.
        let explicitZero = try wave("<region> sample=*sine fil_type=lpf_2p cutoff=0")
        #expect(peak(explicitZero) < 0.01 * peak(dry))
        let independent = """
            <group> cutoff=50
            <region> key=61 sample=*sine
            <group> fil_type=lpf_2p
            <region> key=60 sample=*sine
            """
        #expect(try wave(independent) == dry)
    }

    @Test func namesAndNeighboringPresetsCannotChangeTheSelectedMap() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let bank = SoundFontLibrary(directory: library)
        let layer = "<group> lovel=80 hivel=127 fil_type=lpf_2p <region> key=60 sample=*sine"
        let selected = source.appending(component: "Brass (Solo).sfz")
        let renamed = source.appending(component: "Unrelated.sfz")
        let neighbor = source.appending(component: "Brass.sfz")
        let map = layer + "\n" + layer
        try map.write(to: selected, atomically: true, encoding: .utf8)
        try map.write(to: renamed, atomically: true, encoding: .utf8)
        let before = try await bank.importFile(selected)
        try (layer + " pan=-30\n<group> lovel=0 hivel=79 <region> key=60 sample=*sine pan=-30 cutoff=900").write(
            to: neighbor, atomically: true, encoding: .utf8)
        #expect(try await bank.importFile(selected) == before)
        let other = try await bank.importFile(renamed)
        let text = try String(contentsOf: before, encoding: .utf8)
        #expect(text == (try String(contentsOf: other, encoding: .utf8)))
        #expect(!text.contains("cutoff=") && !text.contains("pan="))
        for file in [before, other] {
            var settings = Settings()
            settings.soundFont = file
            #expect(try peak(render(settings, pitch: 60).left) > 0.01)
            settings.velocity = 0.5
            #expect(try peak(render(settings, pitch: 60).left) == 0)
        }
    }

    @Test func missingIncludeRequiresAnUnambiguousMatchAndExplicitPathsWin() async throws {
        let manager = FileManager.default
        defer { try? manager.removeItem(at: root) }
        let bank = SoundFontLibrary(directory: library)
        let file = source.appending(component: "Reeds.sfz")
        let name = "Articulation.inc"
        for folder in ["A", "B"] {
            let directory = source.appending(path: folder, directoryHint: .isDirectory)
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            try "<region> sample=*sine key=42".write(
                to: directory.appending(component: name), atomically: true, encoding: .utf8)
        }
        try """
        Wind Ensemble
        <group>
        #include "\(name)"
        """.write(to: file, atomically: true, encoding: .utf8)
        await #expect(throws: SFZError.self) { try await bank.importFile(file) }
        try "<region> sample=*sine key=64".write(
            to: source.appending(component: name), atomically: true, encoding: .utf8)
        let imported = try await bank.importFile(file)
        let text = try String(contentsOf: imported, encoding: .utf8)
        #expect(text.contains("key=64") && !text.contains("key=42"))
    }

    @Test func literalSamplePathTakesPrecedenceOverMissingSeparatorRecovery() async throws {
        let manager = FileManager.default
        defer { try? manager.removeItem(at: root) }
        try manager.createDirectory(at: source, withIntermediateDirectories: true)
        try recording(source.appending(component: "D.wav"))
        try recording(source.appending(component: "D.wavkey=62.wav"), frequency: 700)
        let input = source.appending(component: "Bell.sfz")
        try "<region> sample=D.wavkey=62.wav".write(to: input, atomically: true, encoding: .utf8)
        let imported = try await SoundFontLibrary(directory: library).importFile(input)
        let text = try String(contentsOf: imported, encoding: .utf8)
        #expect(!text.contains("key="))
        var settings = Settings()
        settings.soundFont = imported
        #expect(try peak(render(settings, pitch: 60).left) > 0.01)
    }

    @Test func brokenMapsDoNotRegisterAnInstrument() async throws {
        let manager = FileManager.default
        try manager.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let file = source.appending(component: "Bad.sfz")
        let bank = SoundFontLibrary(directory: library)
        try recording(source.appending(component: "C.wav"))
        try Data([1, 2, 3]).write(to: source.appending(component: "bad-format.wav"))
        for text in [
            "<region> key=42", "<region> sample=missing.wav", "#include \"Bad.sfz\"",
            "<global> volume=2", "#include \"absent.sfz\"", "<region> sample=bad-format.wav",
        ] {
            try text.write(to: file, atomically: true, encoding: .utf8)
            await #expect(throws: (any Error).self) { try await bank.importFile(file) }
            #expect(!manager.fileExists(atPath: library.appending(component: file.lastPathComponent).path))
        }
    }
}
