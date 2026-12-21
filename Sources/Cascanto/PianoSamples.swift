import AVFoundation
import Foundation

/// Immutable, unlooped stereo PCM of a held key. A playing voice can retain
/// these arrays even after the cache drops its reference.
final class KeySample: Sendable {
    let left: [Float]
    let right: [Float]

    init(left: [Float], right: [Float]) {
        self.left = left
        self.right = right
    }
}

/// Confined to one audio renderer. Only the mixer applies pedal and release.
final class PianoSamples {
    private struct Key: Equatable {
        let pitch: Int
        let velocity: Int
        var index: Int { pitch * 128 + velocity }
    }

    /// Direct MIDI indexing makes both the lookup and the recency update
    /// constant time. Mapping information survives eviction of the larger PCM.
    private struct Slot {
        var sample: KeySample?
        var previous = -1, next = -1
        var silent = false
        var substitute: Key?
    }

    private var synth: PolyphoneSynth?
    private let output: AVAudioPCMBuffer
    private var bank: PolyphoneBank?
    private var patch: SoundFontProgram.ID?
    var isPiano: Bool { (patch?.program ?? 0) < 8 }
    private var slots = [Slot](repeating: Slot(), count: 128 * 128)
    private var oldest = -1, newest = -1
    private var storedFrames = 0
    private static let frameBudget = 128 * 1024 * 1024 / (2 * MemoryLayout<Float>.stride)

    init(format: AVAudioFormat) throws {
        guard format.channelCount == 2, format.commonFormat == .pcmFormatFloat32, !format.isInterleaved,
            let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)
        else { throw CocoaError(.featureUnsupported) }
        self.output = output
    }

    func load(file: URL, program: Int) throws {
        guard (0...127).contains(program) else { throw CocoaError(.fileReadCorruptFile) }
        let patch = SoundFontProgram.ID.standard(channel: 0, program: UInt8(program))
        guard file != bank?.file || patch != self.patch else { return }
        if bank?.file != file {
            synth = nil
            self.patch = nil
            bank = nil
            bank = try PolyphoneBank(file: file)
        }
        guard let bank, bank.programs.contains(where: { $0.id == patch }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let synth = try PolyphoneSynth(bank: bank, rate: output.format.sampleRate, voices: 64)
        synth.select(patch, channel: 0)
        self.synth = synth
        self.patch = patch
        slots = [Slot](repeating: Slot(), count: slots.count)
        storedFrames = 0
        oldest = -1
        newest = -1
    }

    func sample(pitch: Int, velocity: Int, frames: Int) throws -> KeySample {
        guard synth != nil, (0...127).contains(pitch), (1...127).contains(velocity), frames > 0 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let key = Key(pitch: pitch, velocity: velocity)
        let index = key.index
        if let cached = slots[index].sample, cached.left.count >= frames {
            if index != newest {
                unlink(index)
                append(index)
            }
            return cached
        }
        // A one-frame request should not classify a quiet attack as unmapped.
        let length = max(frames, Int(output.frameCapacity))
        let pcm = try resolve(key, frames: length)
        if let old = slots[index].sample {
            unlink(index)
            storedFrames -= old.left.count
        }
        slots[index].sample = pcm
        append(index)
        storedFrames += pcm.left.count
        trim()
        return pcm
    }

    private func trim() {
        while storedFrames > Self.frameBudget && oldest != -1 {
            let victim = oldest
            unlink(victim)
            storedFrames -= slots[victim].sample!.left.count
            slots[victim].sample = nil
        }
    }

    private func unlink(_ index: Int) {
        let a = slots[index].previous
        let b = slots[index].next
        if a == -1 { oldest = b } else { slots[a].next = b }
        if b == -1 { newest = a } else { slots[b].previous = a }
    }

    private func append(_ index: Int) {
        slots[index].previous = newest
        slots[index].next = -1
        if newest == -1 { oldest = index } else { slots[newest].next = index }
        newest = index
    }

    private func resolve(_ key: Key, frames: Int) throws -> KeySample {
        if let source = slots[key.index].substitute,
            let result = try capture(source, as: key, frames: frames)
        {
            return result
        }
        if let result = try capture(key, as: key, frames: frames) { return result }

        // Some banks omit the ends of the MIDI range or the softest layer.
        // Prefer the closest real key, trying a louder layer before moving on.
        for distance in 0...max(key.pitch, 127 - key.pitch) {
            for pitch in stride(from: key.pitch - distance, through: key.pitch + distance, by: max(1, 2 * distance))
            where (0...127).contains(pitch) {
                let source = Key(pitch: pitch, velocity: key.velocity)
                if distance > 0, let pcm = try capture(source, as: key, frames: frames) {
                    slots[key.index].substitute = source
                    return pcm
                }
                if key.velocity < 8 {
                    let louder = Key(pitch: pitch, velocity: 100)
                    if let pcm = try capture(louder, as: key, frames: frames) {
                        slots[key.index].substitute = louder
                        return pcm
                    }
                }
            }
        }
        let silence = [Float](repeating: 0, count: frames)
        return KeySample(left: silence, right: silence)
    }

    private func capture(_ source: Key, as target: Key, frames: Int) throws -> KeySample? {
        guard !slots[source.index].silent else { return nil }
        guard let synth, let channels = output.floatChannelData else { throw CocoaError(.fileReadUnknown) }
        try synth.startKey(pitch: source.pitch, velocity: source.velocity)
        let step = exp2(Double(target.pitch - source.pitch) / 12)
        let ratio = Float(target.velocity) / Float(source.velocity)
        let gain = ratio * ratio
        let needed = source == target ? frames : Int(Double(frames - 1) * step) + 2
        var left = [Float]()
        var right = [Float]()
        left.reserveCapacity(frames)
        right.reserveCapacity(frames)
        var read = 0
        var previous = SIMD2<Float>.zero
        var audible = false
        while read < needed {
            let count = min(Int(output.frameCapacity), needed - read)
            synth.render(channels[0], channels[1], count: count)
            let l = channels[0]
            let r = channels[1]
            if !audible {
                for i in 0..<count where l[i] != 0 || r[i] != 0 {
                    audible = true
                    break
                }
                if !audible && read + count >= frames {
                    slots[source.index].silent = true
                    return nil
                }
            }
            if source == target {
                left.append(contentsOf: UnsafeBufferPointer(start: l, count: count))
                right.append(contentsOf: UnsafeBufferPointer(start: r, count: count))
            } else {
                // Interpolate directly from successive source blocks. A distant
                // key never requires a second, much larger PCM allocation.
                while left.count < frames {
                    let position = Double(left.count) * step
                    let base = Int(position)
                    let i = base - read
                    guard i + 1 < count else { break }
                    let t = Float(position - Double(base))
                    let a = i < 0 ? previous : SIMD2(l[i], r[i])
                    let b = SIMD2(l[i + 1], r[i + 1])
                    let value = (a + (b - a) * t) * gain
                    left.append(value.x)
                    right.append(value.y)
                }
                previous = SIMD2(l[count - 1], r[count - 1])
            }
            read += count
        }
        guard audible else { return nil }
        return KeySample(left: left, right: right)
    }
}
