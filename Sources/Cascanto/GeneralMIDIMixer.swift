import AVFoundation
import AudioToolbox

protocol PCMRenderer: AnyObject {
    func render(_ buffer: AVAudioPCMBuffer) throws
}

extension PianoMixer: PCMRenderer {}

/// One Apple DLS synth per performance. All channels share its sample clock and
/// the existing producer, limiter and device clock. No work runs on the UI thread.
final class GeneralMIDIMixer: PCMRenderer {
    private struct Event {
        let frame: Int
        let status, a, b: UInt8

        // Release a previous note before changing its program or striking it again.
        var order: Int {
            switch status >> 4 {
            case 8: 0
            case 9: 2
            default: 1
            }
        }
    }

    private let synth: AudioUnit
    private var events: [Event] = []
    private var next = 0
    private var frame = 0

    private static func check(_ status: OSStatus) throws {
        if status != noErr { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    private static func makeSynth(format: AVAudioFormat) throws -> AudioUnit {
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_MusicDevice, componentSubType: kAudioUnitSubType_DLSSynth,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &description) else { throw CocoaError(.featureUnsupported) }
        var instance: AudioUnit?
        try check(AudioComponentInstanceNew(component, &instance))
        guard let unit = instance else { throw CocoaError(.featureUnsupported) }
        do {
            try check(
                AudioUnitSetProperty(
                    unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0,
                    format.streamDescription, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)))
            try check(AudioUnitInitialize(unit))
            return unit
        } catch {
            AudioComponentInstanceDispose(unit)
            throw error
        }
    }

    deinit {
        AudioUnitUninitialize(synth)
        AudioComponentInstanceDispose(synth)
    }

    init(song: Song, position: Double, format: AVAudioFormat, settings: Settings) throws {
        synth = try Self.makeSynth(format: format)
        let slope = format.sampleRate / settings.rate
        // A short discarded pre-roll restores attacks and reverb on a seek.
        // Reconstruct earlier channel state in musical order, including the
        // program at which an already sounding note was struck.
        let warmup = min(Int((position * slope).rounded()), Int(format.sampleRate * 0.3))
        let origin = position - Double(warmup) / slope
        func at(_ time: Double) -> Int { Int(((time - position) * slope).rounded()) + warmup }
        for c in song.controls {
            // PianoPerformance already extends release times through pedal-up.
            if c.status >> 4 == 11 && c.a == 64 { continue }
            events.append(Event(frame: at(song.map.seconds(c.tick)), status: c.status, a: c.a, b: c.b))
        }
        func add(_ strike: PianoPerformance.Strike) {
            let start = at(strike.start)
            let end = max(start + 1, at(strike.end))
            guard end > 0 else { return }
            let ch = UInt8(strike.channel)
            let key = UInt8(strike.pitch)
            let force = UInt8(max(1, min(127, (Double(strike.velocity) * settings.velocity).rounded())))
            events.append(Event(frame: start, status: 0x90 | ch, a: key, b: force))
            events.append(Event(frame: end, status: 0x80 | ch, a: key, b: 0))
        }
        for strike in song.audio.held(at: origin) { add(strike) }
        let first = song.audio.strikes.boundary { $0.start >= origin }
        for strike in song.audio.strikes[first...] { add(strike) }
        events.sort { lhs, rhs in
            lhs.frame == rhs.frame ? lhs.order < rhs.order : lhs.frame < rhs.frame
        }
        if warmup > 0 {
            guard let scratch = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512) else {
                throw CocoaError(.featureUnsupported)
            }
            while frame < warmup { try render(scratch, count: min(512, warmup - frame)) }
        }
    }

    func render(_ buffer: AVAudioPCMBuffer) throws {
        try render(buffer, count: Int(buffer.frameCapacity))
    }

    private func render(_ buffer: AVAudioPCMBuffer, count: Int) throws {
        while next < events.count && events[next].frame < frame + count {
            let event = events[next]
            let offset = UInt32(max(0, event.frame - frame))
            try Self.check(
                MusicDeviceMIDIEvent(synth, UInt32(event.status), UInt32(event.a), UInt32(event.b), offset))
            next += 1
        }
        var flags: AudioUnitRenderActionFlags = []
        var stamp = AudioTimeStamp()
        stamp.mFlags = .sampleTimeValid
        stamp.mSampleTime = Double(frame)
        buffer.frameLength = AVAudioFrameCount(count)
        try Self.check(AudioUnitRender(synth, &flags, &stamp, 0, buffer.frameLength, buffer.mutableAudioBufferList))
        frame += count
    }
}

/// Resolve programs at the original attack time, including notes held through
/// a seek. Cascanto mixes the voices so a busy channel cannot steal another's
/// notes, and a program change never changes the sound of a held note.
final class SoundFontEnsemble {
    private typealias Patch = SoundFontProgram.ID
    private let file: URL
    private let format: AVAudioFormat
    private let patches: Set<Patch>
    private var changes = Array(repeating: [(time: Double, patch: Patch)](), count: 16)
    private var samplers = [(patch: Patch, samples: PianoSamples)]()

    init(file: URL, song: Song, format: AVAudioFormat, overrides: [Int: SoundFontProgram.ID]) throws {
        self.format = format
        self.file = try SoundFont3.playableFile(file)
        patches = Set(try SoundFontLibrary.programs(in: self.file).map(\.id))
        let available = patches
        var systemPatches: Set<Patch>?
        func resolve(_ id: Patch, channel: Int) throws -> Patch {
            if id.percussion == (channel == 9), available.contains(id) { return id }
            // SoundFonts expose variations as an LSB. GS files often send that
            // same bank number in CC0, and channel 10 defaults to the drum bank.
            let base = Patch.standard(channel: channel, program: id.program)
            var variation = base
            variation.lsb = id.lsb == 0 && id.msb < 120 ? id.msb : id.lsb
            if available.contains(variation) { return variation }
            if available.contains(base) { return base }
            let system = try systemPatches ?? Set(SoundFontLibrary.programs(in: PianoBank.system.url).map(\.id))
            systemPatches = system
            if system.contains(variation) { return variation }
            return system.contains(base) ? base : .standard(channel: channel)
        }

        var pending = (0..<16).map { Patch.standard(channel: $0) }
        for ch in song.midiChannels {
            changes[ch].append((0, try resolve(overrides[ch] ?? pending[ch], channel: ch)))
        }
        for event in song.controls {
            let ch = Int(event.status & 15)
            guard overrides[ch] == nil, !changes[ch].isEmpty else { continue }
            // Bank Select takes effect only with the next Program Change.
            switch (event.status >> 4, event.a) {
            case (11, 0): pending[ch].msb = event.b
            case (11, 32): pending[ch].lsb = event.b
            case (12, _):
                pending[ch].program = event.a
                let patch = try resolve(pending[ch], channel: ch)
                changes[ch].append((song.map.seconds(event.tick), patch))
            default: break
            }
        }
    }

    func samples(for strike: PianoPerformance.Strike) throws -> PianoSamples {
        let timeline = changes[strike.channel]
        let index = timeline.boundary { $0.time > strike.start } - 1
        let patch = timeline[index].patch
        if let cached = samplers.firstIndex(where: { $0.patch == patch }) {
            let entry = samplers.remove(at: cached)
            samplers.append(entry)
            return entry.samples
        }
        // Keep at most one full ensemble of samplers. Playing voices retain
        // their own PCM even when a new instrument evicts an older one.
        if samplers.count == 16 { samplers.removeFirst() }
        let samples = try PianoSamples(format: format)
        try samples.load(file: patches.contains(patch) ? file : PianoBank.system.url, patch: patch)
        samplers.append((patch, samples))
        for entry in samplers { entry.samples.shareCache(among: samplers.count) }
        return samples
    }
}
