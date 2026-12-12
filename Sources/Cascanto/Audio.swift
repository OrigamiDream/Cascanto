import AVFoundation
import QuartzCore
import Synchronization

struct Playhead: Sendable {
    let position: Double
    let hostTime: Double
    let rate: Double
    var deviceTime: (@MainActor @Sendable (Double) -> Double)?

    @MainActor func seconds(at host: Double) -> Double {
        position + (deviceTime?(host) ?? max(0, host - hostTime)) * rate
    }
}

/// Interpolate at display refresh rate between audio callbacks. A device
/// interruption can move the host clock forward without consuming any music.
/// Re-anchor to audio after such a gap and never advance past delivered PCM.
struct DeviceProgress {
    var origin: Double
    private(set) var elapsed = 0.0

    mutating func update(host: Double, presentationOrigin: Double, delivered: Double) -> Double {
        // Ignore ordinary callback timestamp jitter. A new route can add
        // latency, in which case the new clock must catch up before advancing.
        if abs(presentationOrigin - origin) > 0.015 { origin = presentationOrigin }
        elapsed = max(elapsed, min(delivered, host - origin))
        return elapsed
    }
}

/// Lock-free, stereo, single-producer/single-consumer ring. The producer
/// writes a complete chunk before publishing its index. The source node
/// never waits for the sampler, allocates, locks, or dispatches work.
private final class PCMStream: @unchecked Sendable {
    static let chunk = 512
    static let capacity = 262144
    let rate: Double
    private let samples = UnsafeMutablePointer<Float>.allocate(capacity: capacity * 2)
    private let read = Atomic<Int>(0), written = Atomic<Int>(0)
    let underruns = Atomic<Int>(0)
    let volume = Atomic<Float>(1)
    private var lastVolume: Float = 1
    // Startup on a sleeping or Bluetooth device can take hundreds of
    // milliseconds. Publish the first real buffer's timestamp exactly once.
    let firstHostTime = Atomic<Double>(0)
    let renderOrigin = Atomic<Double>(0)

    init(rate: Double) { self.rate = rate }
    deinit { samples.deallocate() }
    var available: Int {
        written.load(ordering: .acquiring) - read.load(ordering: .acquiring)
    }
    var renderedFrames: Int { read.load(ordering: .acquiring) }
    func reset() {
        read.store(0, ordering: .relaxed)
        written.store(0, ordering: .relaxed)
        underruns.store(0, ordering: .relaxed)
        renderOrigin.store(0, ordering: .relaxed)
        firstHostTime.store(0, ordering: .releasing)
    }
    func push(_ buffer: AVAudioPCMBuffer, from initial: Float, to final: Float) {
        let start = written.load(ordering: .relaxed)
        let offset = start % Self.capacity
        let step = (final - initial) / Float(Self.chunk)
        for ch in 0..<2 {
            let src = buffer.floatChannelData![ch]
            let dst = samples.advanced(by: ch * Self.capacity + offset)
            if initial == 1 && final == 1 {
                dst.update(from: src, count: Self.chunk)
            } else {
                for i in 0..<Self.chunk { dst[i] = src[i] * (initial + Float(i) * step) }
            }
        }
        written.store(start + Self.chunk, ordering: .releasing)
    }
    func render(_ stamp: AudioTimeStamp, count: Int, into output: UnsafeMutablePointer<AudioBufferList>) {
        let level = volume.load(ordering: .relaxed)
        let first = read.load(ordering: .relaxed)
        let host =
            stamp.mFlags.contains(.hostTimeValid) && stamp.mHostTime != 0
            ? AVAudioTime.seconds(forHostTime: stamp.mHostTime) : CACurrentMediaTime()
        renderOrigin.store(host - Double(first) / rate, ordering: .releasing)
        if first == 0 {
            firstHostTime.store(host, ordering: .releasing)
            lastVolume = level
        }
        if level == 0 { lastVolume = level }
        let frames = max(0, min(count, written.load(ordering: .acquiring) - first))
        let offset = first % Self.capacity
        let contiguous = min(frames, Self.capacity - offset)
        let channels = UnsafeMutableAudioBufferListPointer(output)
        for ch in 0..<channels.count {
            guard let raw = channels[ch].mData else { continue }
            let dst = raw.assumingMemoryBound(to: Float.self)
            let src = samples.advanced(by: (ch % 2) * Self.capacity)
            dst.update(from: src.advanced(by: offset), count: contiguous)
            if frames > contiguous {
                dst.advanced(by: contiguous).update(from: src, count: frames - contiguous)
            }
            // Apply live gain after the pre-rendered audio. A muted restart
            // must not leak the mixer's previous gain into the first block.
            if frames > 0 && (level != 1 || lastVolume != 1) {
                let step = (level - lastVolume) / Float(frames)
                for i in 0..<frames { dst[i] *= lastVolume + Float(i) * step }
            }
            if frames < count {
                dst.advanced(by: frames).update(repeating: 0, count: count - frames)
            }
        }
        lastVolume = level
        if frames < count { underruns.wrappingAdd(1, ordering: .relaxed) }
        // Advance through a missed deadline so audio cannot drift behind the visuals.
        read.store(first + count, ordering: .releasing)
    }
}

/// Only the producer queue touches the sample cache and mixer. The queue
/// keeps a reserve for expensive cold chords, including a look-ahead limiter.
private final class Producer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "org.cascanto.pcm", qos: .userInitiated)
    private var samples: PianoSamples?
    private var mixer: (any PCMRenderer)?
    private let stream: PCMStream
    private var current: AVAudioPCMBuffer, next: AVAudioPCMBuffer
    private var gain: Float = 1, ceiling: Float = 1
    private let generation = Atomic<Int>(0)
    private let failure = Mutex<Error?>(nil)
    var playbackError: Error? { failure.withLockIfAvailable { $0 } ?? nil }
    private let target: Int

    init(stream: PCMStream, format: AVAudioFormat) {
        self.stream = stream
        target = min(PCMStream.capacity - PCMStream.chunk, Int(stream.rate * 1.5))
        current = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(PCMStream.chunk))!
        next = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(PCMStream.chunk))!
    }

    func cancel() {
        generation.wrappingAdd(1, ordering: .releasing)
        queue.async { self.mixer = nil }
    }

    @MainActor func start(_ song: Song, at position: Double, settings: Settings) async throws {
        let id = generation.load(ordering: .acquiring)
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result { try self.prepare(song, at: position, settings: settings, id: id) })
            }
        }
    }

    private func prepare(_ song: Song, at position: Double, settings: Settings, id: Int) throws {
        guard id == generation.load(ordering: .acquiring) else { throw CancellationError() }
        stream.reset()
        failure.withLock { $0 = nil }
        if settings.usesGeneralMIDI(for: song) {
            mixer = try GeneralMIDIMixer(song: song, position: position, format: current.format, settings: settings)
        } else {
            let bank = try samples ?? PianoSamples(format: current.format)
            samples = bank
            try bank.load(file: settings.resolvedSoundFont, program: settings.preset)
            mixer = try PianoMixer(
                bank: bank, performance: song.audio, position: position, rate: stream.rate, settings: settings)
        }
        guard id == generation.load(ordering: .acquiring) else { throw CancellationError() }
        ceiling = try render(current)
        gain = ceiling
        try fill(to: min(target, Int(stream.rate * 0.65)), id: id)
        refill(id)
    }

    private func render(_ buffer: AVAudioPCMBuffer) throws -> Float {
        guard let mixer else { throw CancellationError() }
        try mixer.render(buffer)
        var peak: Float = 0
        for ch in 0..<2 {
            let src = buffer.floatChannelData![ch]
            for i in 0..<PCMStream.chunk { peak = max(peak, abs(src[i])) }
        }
        return peak > 0.96 ? 0.96 / peak : 1
    }

    private func fill(to count: Int, id: Int) throws {
        while stream.available < count {
            guard id == generation.load(ordering: .acquiring) else { throw CancellationError() }
            let upcoming = try render(next)
            // A linked stereo envelope anticipates peaks one chunk ahead.
            // Identical gain at each block boundary avoids discontinuities.
            let final = min(ceiling, upcoming, gain + Float(PCMStream.chunk) / (Float(stream.rate) * 0.18))
            stream.push(current, from: gain, to: final)
            gain = final
            ceiling = upcoming
            swap(&current, &next)
        }
    }

    private func refill(_ id: Int) {
        queue.asyncAfter(deadline: .now() + .milliseconds(15)) { [weak self] in
            guard let self, id == self.generation.load(ordering: .acquiring) else { return }
            do {
                try self.fill(to: self.target, id: id)
                self.refill(id)
            } catch is CancellationError {
                return
            } catch {
                self.failure.withLock { $0 = error }
            }
        }
    }

    func waitForAudio() throws {
        try queue.sync {
            if let error = playbackError { throw error }
            try fill(to: target, id: generation.load(ordering: .acquiring))
        }
    }
}

@MainActor protocol PlaybackOutput: AnyObject {
    func play(_ song: Song, at position: Double, settings: Settings) async throws -> Playhead
    func stop()
    var volume: Float { get set }
    var playbackError: Error? { get }
}

extension PlaybackOutput {
    var playbackError: Error? { nil }
}

@MainActor final class Piano: PlaybackOutput {
    let engine = AVAudioEngine()
    private let stream: PCMStream
    private let producer: Producer
    private let source: AVAudioSourceNode
    private var request = 0
    private var progress = DeviceProgress(origin: 0)
    private var latency = 0.0, nextLatencyCheck = 0.0
    var volume: Float {
        get { stream.volume.load(ordering: .relaxed) }
        set { stream.volume.store(max(0, min(1, newValue)), ordering: .relaxed) }
    }
    var underruns: Int { stream.underruns.load(ordering: .relaxed) }
    var bufferedFrames: Int { stream.available }
    var renderedFrames: Int { stream.renderedFrames }
    var playbackError: Error? { producer.playbackError }
    /// An offline consumer can run faster than wall time. Drain the same
    /// producer queue explicitly before asking for another block in tests.
    func waitForAudio() throws { try producer.waitForAudio() }

    init() {
        let hardware = engine.outputNode.outputFormat(forBus: 0).sampleRate
        let rate = hardware > 0 ? hardware : 48_000
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
        let stream = PCMStream(rate: rate)
        self.stream = stream
        producer = Producer(stream: stream, format: format)
        source = Self.makeSource(format, stream)
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: format)
    }

    private nonisolated static func makeSource(_ format: AVAudioFormat, _ stream: PCMStream) -> AVAudioSourceNode {
        AVAudioSourceNode(format: format) { _, stamp, count, output in
            stream.render(stamp.pointee, count: Int(count), into: output)
            return noErr
        }
    }

    func stop() {
        request &+= 1
        if engine.isRunning { engine.pause() }
        producer.cancel()
    }

    private func elapsed(at host: Double) -> Double {
        let delivered = Double(stream.renderedFrames) / stream.rate
        let origin = stream.renderOrigin.load(ordering: .acquiring)
        if host >= nextLatencyCheck || abs(origin + latency - progress.origin) > 0.015 {
            latency = source.outputPresentationLatency
            nextLatencyCheck = host + 0.25
        }
        return progress.update(host: host, presentationOrigin: origin + latency, delivered: delivered)
    }

    func play(_ song: Song, at position: Double, settings: Settings) async throws -> Playhead {
        try Task.checkCancellation()
        stop()
        let id = request
        try await producer.start(song, at: position, settings: settings)
        guard id == request else { throw CancellationError() }
        if Task.isCancelled {
            stop()
            throw CancellationError()
        }
        volume = Float(settings.volume)
        engine.prepare()
        do {
            try engine.start()
            // A manual render starts when its caller requests the first block.
            if engine.isInManualRenderingMode {
                return Playhead(position: position, hostTime: CACurrentMediaTime(), rate: settings.rate)
            }
            let deadline = CACurrentMediaTime() + 4
            while id == request {
                try Task.checkCancellation()
                let host = stream.firstHostTime.load(ordering: .acquiring)
                if host > 0 {
                    // The source timestamp marks the start of rendering. The
                    // output device can still have audio in transit, especially
                    // over Bluetooth. Sample the current route on each start.
                    latency = source.outputPresentationLatency
                    nextLatencyCheck = host + 0.25
                    progress = DeviceProgress(origin: host + latency)
                    return Playhead(position: position, hostTime: host + latency, rate: settings.rate) {
                        [weak self] now in
                        guard let self, self.request == id else { return 0 }
                        return self.elapsed(at: now)
                    }
                }
                if let error = playbackError { throw error }
                guard engine.isRunning && CACurrentMediaTime() < deadline else {
                    throw CocoaError(.fileReadUnknown)
                }
                try await Task.sleep(for: .milliseconds(2))
            }
            throw CancellationError()
        } catch {
            if id == request { stop() }
            throw error
        }
    }
}
