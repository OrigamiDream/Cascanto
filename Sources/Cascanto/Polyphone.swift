import CPolyphone
import Foundation

/// The catalog is cheap to inspect. Only playback and import validation
/// request sample data. Each MIDI port shares the same loaded recordings.
final class PolyphoneBank {
    let file: URL
    let programs: [SoundFontProgram]
    fileprivate let handle: OpaquePointer
    private var loaded = false

    init(file: URL) throws {
        guard file.isFileURL, FileManager.default.isReadableFile(atPath: file.path) else {
            throw CocoaError(.fileReadNoSuchFile, userInfo: [NSURLErrorKey: file])
        }
        guard let bank = cp_open(file.path) else { throw CocoaError(.fileReadCorruptFile) }
        var programs = [SoundFontProgram]()
        var seen = Set<SoundFontProgram.ID>()
        for index in 0..<cp_count(bank) {
            var number: Int32 = 0
            var program: Int32 = 0
            guard let name = cp_preset(bank, index, &number, &program),
                (0...128).contains(number), (0...127).contains(program)
            else { continue }
            var id = SoundFontProgram.ID.standard(channel: number == 128 ? 9 : 0, program: UInt8(program))
            if number != 128 { id.lsb = UInt8(number) }
            guard seen.insert(id).inserted else { continue }
            let title = String(cString: name)
            programs.append(SoundFontProgram(id: id, name: title.isEmpty ? "Program \(program)" : title))
        }
        guard !programs.isEmpty else {
            cp_close(bank)
            throw CocoaError(.fileReadCorruptFile)
        }
        self.file = file
        self.programs = programs
        handle = bank
    }

    deinit { cp_close(handle) }

    func loadSamples() throws {
        guard !loaded else { return }
        guard cp_load_samples(handle) else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSURLErrorKey: file])
        }
        loaded = true
    }
}

/// A single MIDI port. Polyphone retains the loaded banks until this synth
/// is destroyed. The PCM producer is the sole owner of the synth's state.
final class PolyphoneSynth {
    private let handle: OpaquePointer

    init(bank: PolyphoneBank, fallback: PolyphoneBank? = nil, rate: Double, voices: Int32) throws {
        try bank.loadSamples()
        try fallback?.loadSamples()
        guard let synth = cp_create(bank.handle, fallback?.handle, UInt32(rate.rounded()), voices) else {
            throw CocoaError(.featureUnsupported)
        }
        handle = synth
    }

    deinit { cp_destroy(handle) }

    func select(_ patch: SoundFontProgram.ID, channel: UInt8, fallback: Bool = false) {
        let number = patch.percussion ? 128 : Int32(patch.lsb)
        cp_select(handle, Int32(channel), fallback, number * 128 + Int32(patch.program))
    }

    func send(_ status: UInt8, _ a: UInt8, _ b: UInt8) {
        cp_midi(handle, status, a, b)
    }

    func startKey(pitch: Int, velocity: Int) throws {
        guard cp_reset_key(handle) else { throw CocoaError(.fileReadUnknown) }
        send(0x90, UInt8(pitch), UInt8(velocity))
    }

    func render(_ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, count: Int) {
        cp_render(handle, left, right, UInt32(count))
    }
}
