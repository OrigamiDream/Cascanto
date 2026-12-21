import AVFoundation
import Testing

@testable import Cascanto

struct SoundFont3Tests {
    // An original mixed bank with 800 silent PCM frames, then 200 ms of 400 Hz mono
    // Vorbis at 8 kHz. Program 0 loops frames 200..<1400 of the second sample on C4.
    // Other presets transpose this loop by +12 (40), -12 (bank 8/40), and +24 (drums).
    private var fixture: URL { Bundle.module.url(forResource: "Loop", withExtension: "sf3")! }
    private let root = URL.temporaryDirectory.appending(component: UUID().uuidString, directoryHint: .isDirectory)

    @MainActor @Test func importedBankKeepsItsNameAndPlaysAfterReopening() async throws {
        let suite = root.lastPathComponent
        let store = try #require(UserDefaults(suiteName: suite))
        let manager = FileManager.default
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            store.removePersistentDomain(forName: suite)
            try? manager.removeItem(at: root)
        }
        let source = root.appending(component: "Test Loop.SF3")
        try manager.copyItem(at: fixture, to: source)
        let library = root.appending(component: "Banks", directoryHint: .isDirectory)
        let preferences = Preferences(store: store, soundFontDirectory: library)
        let bank = try await preferences.addSoundFont(source)
        #expect(bank == library.appending(component: source.lastPathComponent))
        #expect(manager.contentsEqual(atPath: source.path, andPath: bank.path))
        #expect(try await preferences.addSoundFont(source) == bank)
        var project = Project()
        project.settings.bankChoice = .file(bank)
        let saved = try project.encoded()
        try manager.removeItem(at: source)
        #expect(Preferences(store: store, soundFontDirectory: library).soundFonts == [bank])
        let settings = try Project.read(saved).settings
        #expect(settings.bankChoice == .file(bank))
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let sampler = try PianoSamples(format: format)
        try sampler.load(file: settings.resolvedSoundFont, program: settings.preset)
        let pcm = try sampler.sample(pitch: 60, velocity: 100, frames: 48_000)
        // This entire half-second must come from the relocated loop, well past the sample's end.
        let tail = pcm.left.suffix(24_000)
        #expect((tail.max() ?? 0) > 0.01)
        let cycles = zip(tail, tail.dropFirst()).filter { $0.0 <= 0 && $0.1 > 0 }.count
        #expect((199...201).contains(cycles))
    }

    @Test func nativeCatalogAndPlaybackWorkWithoutConversion() throws {
        let manager = FileManager.default
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let renamed = root.appending(component: "Mislabelled.sf2")
        try manager.copyItem(at: fixture, to: renamed)
        var variation = SoundFontProgram.ID.standard(channel: 0, program: 40)
        variation.lsb = 8
        let expected: Set<SoundFontProgram.ID> = [
            .standard(channel: 0), .standard(channel: 0, program: 40), variation, .standard(channel: 9),
        ]
        for url in [fixture, renamed] {
            let bank = try PolyphoneBank(file: url)
            #expect(Set(bank.programs.map(\.id)) == expected)
            try bank.loadSamples()
            #expect(bank.file == url)
        }
        #expect(try manager.contentsOfDirectory(atPath: root.path) == [renamed.lastPathComponent])
        #expect(manager.contentsEqual(atPath: fixture.path, andPath: renamed.path))
    }

    @Test func damagedSamplesAndOffsetsLeaveNoPartialFiles() async throws {
        let manager = FileManager.default
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let source = root.appending(component: "Broken.sf3")
        let library = SoundFontLibrary(directory: root.appending(component: "Banks"))
        let data = try Data(contentsOf: fixture)
        let sample = try #require(data.range(of: Data("OggS".utf8)))
        let headers = try #require(data.range(of: Data("shdr".utf8)))
        let end = headers.upperBound + 4 + 46 + 24
        let finalPage = try #require(data.range(of: Data("OggS".utf8), options: .backwards))
        for index in [4, sample.lowerBound, sample.upperBound + 16, finalPage.upperBound + 16, end + 3] {
            var damaged = data
            damaged[index] ^= 0xff
            try damaged.write(to: source)
            #expect(throws: (any Error).self) { try PolyphoneBank(file: source).loadSamples() }
            await #expect(throws: (any Error).self) { try await library.importFile(source) }
            #expect(try manager.contentsOfDirectory(atPath: root.path) == [source.lastPathComponent])
        }
    }
}
