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
        try sampler.load(bank: PolyphoneBank(file: settings.resolvedSoundFont), program: settings.preset)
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

    @Test func priorityCatalogSharesProgramNamesWithPlaybackAndUsesSystemLast() async throws {
        let files = [PianoBank.jv1080.url, fixture]
        let library = SoundFontLibrary(directory: root)
        let programs = try await library.availablePrograms(files)
        let catalog = try SoundFontCatalog(files: files)
        #expect(Set(programs.map(\.id)).count == programs.count)
        let piano = try catalog.resolve(.standard(channel: 0), channel: 0)
        #expect(piano.bankIndex == 0)
        #expect(programs.first { $0.id == piano.program.id }?.name == piano.program.name)
        let variation = try catalog.resolve(.init(msb: 8, lsb: 0, program: 40), channel: 1)
        #expect(variation.bankIndex == 1 && variation.program.id.lsb == 8)
        #expect(programs.contains { $0.id == variation.program.id })
        let drums = try catalog.resolve(.standard(channel: 9), channel: 9)
        #expect(drums.bankIndex == 1 && drums.program.id.percussion)
        #expect(catalog.banks.count == 2)
        let flute = try catalog.resolve(.standard(channel: 0, program: 73), channel: 0)
        let index = try #require(flute.bankIndex)
        #expect(catalog.banks[index].file == PianoBank.system.url)
        #expect(flute.program.id.program == 73)
        #expect(!programs.contains { $0.id == flute.program.id })
    }

    @Test func laterBanksCanSupplyAnSFZPianoAndAnExactVariation() throws {
        let manager = FileManager.default
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let primary = root.appending(component: "Partial.sf3")
        let piano = root.appending(component: "Keys.sfz")
        try "<region> sample=*sine".write(to: piano, atomically: true, encoding: .utf8)
        var data = try Data(contentsOf: fixture)
        // Move program 0 and the bank-8 variation, keeping base program 40.
        let headers = try #require(data.range(of: Data("phdr".utf8))).upperBound + 4
        data[headers + 20] = 1
        data[headers + 2 * 38 + 22] = 9
        try data.write(to: primary)

        let catalog = try SoundFontCatalog(files: [primary, piano, fixture])
        #expect(catalog.sfzFile == piano)
        #expect(try catalog.resolve(.standard(channel: 0), channel: 0).bankIndex == nil)
        #expect(try catalog.resolve(.standard(channel: 0, program: 40), channel: 0).bankIndex == 0)
        let variation = try catalog.resolve(.init(msb: 0, lsb: 8, program: 40), channel: 0)
        #expect(variation.bankIndex == 1 && variation.program.id.lsb == 8)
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
