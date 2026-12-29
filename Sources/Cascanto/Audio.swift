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
    static let chunk = PerformanceAudio.chunk
    static let capacity = 262144
    let rate: Double
    private let samples = UnsafeMutablePointer<Float>.allocate(capacity: capacity * 2)
    private let read = Atomic<Int>(0), written = Atomic<Int>(0)
    private let firstFrame = Atomic<Int>(0)
    // 0 outputs silence, 1 admits a callback, 2 owns the read cursor.
    private let gate = Atomic<Int>(0)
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
    var renderedFrames: Int { read.load(ordering: .acquiring) - firstFrame.load(ordering: .relaxed) }
    var playing: Bool { gate.load(ordering: .acquiring) != 0 }
    func begin() { gate.store(1, ordering: .releasing) }
    func silence() -> Bool { gate.exchange(0, ordering: .acquiringAndReleasing) == 2 }
    func reset() {
        written.store(0, ordering: .relaxed)
        restart(at: 0)
    }

    // Only on the producer queue with the gate closed. The device may
    // have requested audio well beyond the last frame the listener heard.
    func rewind(to frame: Int) -> Bool {
        guard frame >= max(0, written.load(ordering: .relaxed) - Self.capacity),
            frame <= read.load(ordering: .relaxed)
        else { return false }
        restart(at: frame)
        return true
    }
    private func restart(at frame: Int) {
        firstFrame.store(frame, ordering: .relaxed)
        read.store(frame, ordering: .relaxed)
        underruns.store(0, ordering: .relaxed)
        renderOrigin.store(0, ordering: .relaxed)
        firstHostTime.store(0, ordering: .releasing)
    }
    func push(_ buffer: AVAudioPCMBuffer) {
        let start = written.load(ordering: .relaxed)
        let offset = start % Self.capacity
        for ch in 0..<2 {
            let src = buffer.floatChannelData![ch]
            let dst = samples.advanced(by: ch * Self.capacity + offset)
            dst.update(from: src, count: Self.chunk)
        }
        written.store(start + Self.chunk, ordering: .releasing)
    }
    func render(
        _ stamp: AudioTimeStamp, count: Int, into output: UnsafeMutablePointer<AudioBufferList>,
        silence: UnsafeMutablePointer<ObjCBool>
    ) {
        guard gate.compareExchange(expected: 1, desired: 2, ordering: .acquiring).exchanged else {
            silence.pointee = true
            for buffer in UnsafeMutableAudioBufferListPointer(output) {
                buffer.mData?.assumingMemoryBound(to: Float.self).update(repeating: 0, count: count)
            }
            return
        }
        // A pause during this callback must leave the gate closed.
        defer { _ = gate.compareExchange(expected: 2, desired: 1, ordering: .releasing) }
        silence.pointee = false
        let level = volume.load(ordering: .relaxed)
        let first = read.load(ordering: .relaxed)
        let start = firstFrame.load(ordering: .relaxed)
        let host =
            stamp.mFlags.contains(.hostTimeValid) && stamp.mHostTime != 0
            ? AVAudioTime.seconds(forHostTime: stamp.mHostTime) : CACurrentMediaTime()
        renderOrigin.store(host - Double(first - start) / rate, ordering: .releasing)
        if first == start {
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

enum AudioChannels: String, CaseIterable, Sendable {
    case mono = "Mono"
    case stereo = "Stereo"

    var count: Int { self == .mono ? 1 : 2 }
}

/// Apply the same mix and sample-accurate envelope before live buffering and MP4
/// encoding. Silence past the cut even if the device requests another block.
struct AudioEnvelope {
    private let audioChannels: AudioChannels
    private var offset: Int
    private let count: Int
    private var leading: Int, trailing: Int

    init(sampleRate: Double, count: Int, audioChannels: AudioChannels) {
        self.audioChannels = audioChannels
        self.count = count
        offset = 0
        leading = 0
        // Always taper the last 5 ms so a held chord doesn't end with a click.
        trailing = max(1, Int(sampleRate / 200))
    }

    init(clip: ShortsClip, position: Double, sampleRate: Double) {
        self.init(
            sampleRate: sampleRate, count: Int((clip.duration * sampleRate).rounded()),
            audioChannels: clip.audioChannels)
        offset = Int(((position - clip.songStart) / clip.rate * sampleRate).rounded())
        leading = Int((min(clip.audio.fadeIn, clip.duration) * sampleRate).rounded())
        trailing = max(trailing, Int((min(clip.audio.fadeOut, clip.duration) * sampleRate).rounded()))
    }

    mutating func apply(to buffer: AVAudioPCMBuffer, volume: Float = 1) {
        let length = Int(buffer.frameLength)
        defer { offset += length }
        let channels = buffer.floatChannelData!
        // The live output is always stereo. Center both sides of the instrument
        // at equal gain, even in blocks where no fade or volume adjustment is due.
        if audioChannels == .mono {
            for i in 0..<length {
                let sample = (channels[0][i] + channels[1][i]) * 0.5
                channels[0][i] = sample
                channels[1][i] = sample
            }
        }
        guard volume != 1 || offset < leading || offset + length > count - trailing else { return }
        for i in 0..<length {
            let index = offset + i
            let remaining = count - index - 1
            var gain = volume * max(0, min(1, Float(remaining) / Float(trailing)))
            if index < leading && leading > 0 { gain *= max(0, Float(index) / Float(leading)) }
            channels[0][i] *= gain
            channels[1][i] *= gain
        }
    }
}

extension Song {
    // Plan on the audio producer, before a repeated key can damp another
    // track's sustain. Keep the original timeline, routing and controllers.
    func audiblePerformance(checkCancellation: () throws -> Void) rethrows -> PianoPerformance {
        guard !mutedLines.isEmpty else { return audio }
        var audible = [Note]()
        for (index, note) in notes.enumerated() {
            if index.isMultiple(of: 8192) { try checkCancellation() }
            if !mutedLines.contains(note.line) { audible.append(note) }
        }
        return PianoPerformance(
            notes: audible, controls: playbackControls, map: map, duration: audio.duration, routes: midiChannels)
    }
}

/// Each playback or movie gets its own mixer, sample cache and stereo limiter.
/// The returned block stays valid until the next call. Volume is applied by
/// the consumer so live changes also affect audio already in the ring.
final class PerformanceAudio {
    static let chunk = 512
    private var samples: PianoSamples?
    private var catalog: SoundFontCatalog?
    private var mixer: (any PCMRenderer)?
    private var current: AVAudioPCMBuffer, next: AVAudioPCMBuffer
    private var gain: Float = 1, ceiling: Float = 1

    init(format: AVAudioFormat) {
        current = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(Self.chunk))!
        next = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(Self.chunk))!
    }

    func stop() { mixer = nil }

    func prepare(
        _ song: Song, at position: Double, settings: Settings,
        checkCancellation: @Sendable () throws -> Void = { try Task.checkCancellation() }
    ) throws {
        let ensemble = settings.usesGeneralMIDI(for: song)
        let files: [URL]
        switch settings.playbackBank(for: song) {
        case .builtIn(let bank): files = [bank.url]
        case .file: files = settings.soundFontPriority
        }
        if catalog?.files != files {
            samples = nil
            catalog = nil
            catalog = try SoundFontCatalog(files: files, checkCancellation: checkCancellation)
        }
        guard let catalog else { throw CocoaError(.fileReadCorruptFile) }
        let performance = try song.audiblePerformance(checkCancellation: checkCancellation)
        let instruments =
            ensemble
            ? try SoundFontEnsemble(catalog: catalog, song: song, overrides: settings.channelPrograms) : nil
        if let file = catalog.sfzFile, ensemble || settings.preset == 0 {
            samples = nil
            mixer = try SFZRenderer(
                song: song, performance: performance, position: position, format: current.format, settings: settings,
                file: file, instruments: instruments, checkCancellation: checkCancellation)
        } else if let instruments {
            samples = nil
            mixer = try GeneralMIDIMixer(
                song: song, performance: performance, position: position, format: current.format, settings: settings,
                instruments: instruments, checkCancellation: checkCancellation)
        } else {
            guard let program = UInt8(exactly: settings.preset), program < 128 else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let instrument = try catalog.resolve(.standard(channel: 0, program: program), channel: 0)
            guard let index = instrument.bankIndex else { throw CocoaError(.fileReadCorruptFile) }
            let bank = try samples ?? PianoSamples(format: current.format)
            samples = bank
            try bank.load(bank: catalog.banks[index], program: Int(instrument.program.id.program))
            mixer = try PianoMixer(
                performance: performance, position: position, rate: current.format.sampleRate, settings: settings,
                bank: bank)
        }
        ceiling = try render(current)
        gain = ceiling
    }

    private func render(_ buffer: AVAudioPCMBuffer) throws -> Float {
        guard let mixer else { throw CancellationError() }
        try mixer.render(buffer)
        var peak: Float = 0
        for ch in 0..<2 {
            let src = buffer.floatChannelData![ch]
            for i in 0..<Self.chunk { peak = max(peak, abs(src[i])) }
        }
        return peak > 0.96 ? 0.96 / peak : 1
    }

    func nextBlock() throws -> AVAudioPCMBuffer {
        let upcoming = try render(next)
        // A linked stereo envelope anticipates peaks one chunk ahead.
        // Identical gain at each block boundary avoids discontinuities.
        let final = min(ceiling, upcoming, gain + Float(Self.chunk) / (Float(current.format.sampleRate) * 0.18))
        if gain != 1 || final != 1 {
            let step = (final - gain) / Float(Self.chunk)
            for ch in 0..<2 {
                let samples = current.floatChannelData![ch]
                for i in 0..<Self.chunk { samples[i] *= gain + Float(i) * step }
            }
        }
        gain = final
        ceiling = upcoming
        swap(&current, &next)
        return next
    }
}

/// Only the producer queue touches the sample cache and mixer. The queue
/// keeps a reserve for expensive cold chords, including a look-ahead limiter.
private final class Producer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "org.cascanto.pcm", qos: .userInitiated)
    private let audio: PerformanceAudio
    private let stream: PCMStream
    private let generation = Atomic<Int>(0)
    private let failure = Mutex<Error?>(nil)
    var playbackError: Error? { failure.withLockIfAvailable { $0 } ?? nil }
    private let target: Int
    private var buffered:
        (revision: UUID, mutedLines: Set<Int>, position: Double, settings: Settings, clip: ShortsClip?)?
    private var envelope: AudioEnvelope?

    init(stream: PCMStream, format: AVAudioFormat) {
        self.stream = stream
        target = min(PCMStream.capacity - PCMStream.chunk, Int(stream.rate * 1.5))
        audio = PerformanceAudio(format: format)
    }

    func cancel(keepingBuffer: Bool) {
        generation.wrappingAdd(1, ordering: .releasing)
        if !keepingBuffer {
            queue.async {
                self.buffered = nil
                self.audio.stop()
            }
        }
    }

    func prime(_ song: Song, at position: Double, settings: Settings, clip: ShortsClip?) {
        let id = generation.load(ordering: .acquiring)
        queue.async {
            // No playback, refill timer or error alert until the user presses Play.
            // A play arriving during this work joins it on the same serial queue.
            try? self.prepare(song, at: position, settings: settings, clip: clip, id: id)
        }
    }

    @MainActor func start(_ song: Song, at position: Double, settings: Settings, clip: ShortsClip?) async throws {
        let id = generation.load(ordering: .acquiring)
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(
                    with: Result { try self.prepare(song, at: position, settings: settings, clip: clip, id: id) })
            }
        }
    }

    func startRefilling() {
        refill(generation.load(ordering: .acquiring))
    }

    private func reuse(_ song: Song, at position: Double, settings: Settings, clip: ShortsClip?) -> Bool {
        guard let buffered, buffered.clip == clip, buffered.revision == song.revision,
            buffered.mutedLines == song.mutedLines, settings.rendersLike(buffered.settings),
            position >= buffered.position, playbackError == nil
        else { return false }
        let frames = (position - buffered.position) * stream.rate / settings.rate
        return stream.rewind(to: Int(frames.rounded()))
    }

    private func prepare(_ song: Song, at position: Double, settings: Settings, clip: ShortsClip?, id: Int) throws {
        guard id == generation.load(ordering: .acquiring) else { throw CancellationError() }
        if !reuse(song, at: position, settings: settings, clip: clip) {
            buffered = nil
            stream.reset()
            failure.withLock { $0 = nil }
            audio.stop()
            envelope = clip.map { AudioEnvelope(clip: $0, position: position, sampleRate: stream.rate) }
            try audio.prepare(song, at: position, settings: settings) {
                guard id == self.generation.load(ordering: .acquiring) else { throw CancellationError() }
            }
        }
        try fill(to: min(target, Int(stream.rate * 0.65)), id: id)
        guard id == generation.load(ordering: .acquiring) else { throw CancellationError() }
        if buffered == nil { buffered = (song.revision, song.mutedLines, position, settings, clip) }
    }

    private func fill(to count: Int, id: Int) throws {
        while stream.available < count {
            guard id == generation.load(ordering: .acquiring) else { throw CancellationError() }
            let block = try audio.nextBlock()
            envelope?.apply(to: block)
            stream.push(block)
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
    func audition(_ notes: [Note], in song: Song, settings: Settings)
    func stopAudition()
    func prime(_ song: Song, at position: Double, settings: Settings)
    func play(_ song: Song, at position: Double, settings: Settings) async throws -> Playhead
    func pause()
    func stop()
    var clip: ShortsClip? { get set }
    var volume: Float { get set }
    var playbackError: Error? { get }
}

extension PlaybackOutput {
    func prime(_ song: Song, at position: Double, settings: Settings) {}
    func pause() { stop() }
    var playbackError: Error? { nil }
}

extension Settings {
    // Volume is applied at the device, after the buffered PCM.
    func rendersLike(_ other: Settings) -> Bool {
        rate == other.rate && velocity == other.velocity && preset == other.preset
            && selectedBank == other.selectedBank && soundFontPriority == other.soundFontPriority
            && instruments == other.instruments && channelPrograms == other.channelPrograms
    }
}

@MainActor final class Piano: PlaybackOutput {
    // Construct the graph on the setup task and hand it to the main actor
    // fully connected. Only the single wake task starts it off the main actor.
    // Playback and idle shutdown both await that task before taking over.
    private struct Device: @unchecked Sendable {
        let engine: AVAudioEngine
        let source: AVAudioSourceNode
        let preview: AVAudioPlayerNode
    }
    private let device: Device
    var engine: AVAudioEngine { device.engine }
    private let stream: PCMStream
    private let producer: Producer
    private var auditionRenderer: NoteAudition?
    private(set) var auditionTask: Task<Void, Never>?
    private var request = 0
    private var waking: Task<Void, Never>?
    private var idle: Task<Void, Never>?
    private var progress = DeviceProgress(origin: 0)
    private var latency = 0.0, nextLatencyCheck = 0.0
    var clip: ShortsClip?
    var volume: Float {
        get { stream.volume.load(ordering: .relaxed) }
        set {
            let level = max(0, min(1, newValue))
            stream.volume.store(level, ordering: .relaxed)
            if level == 0 { stopAudition() } else { device.preview.volume = level }
        }
    }
    var underruns: Int { stream.underruns.load(ordering: .relaxed) }
    var bufferedFrames: Int { stream.available }
    var renderedFrames: Int { stream.renderedFrames }
    var playbackError: Error? { producer.playbackError }
    /// An offline consumer can run faster than wall time. Drain the same
    /// producer queue explicitly before asking for another block in tests.
    func waitForAudio() throws { try producer.waitForAudio() }

    nonisolated init() {
        let engine = AVAudioEngine()
        let hardware = engine.outputNode.outputFormat(forBus: 0).sampleRate
        let rate = hardware > 0 ? hardware : 48_000
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
        let stream = PCMStream(rate: rate)
        self.stream = stream
        producer = Producer(stream: stream, format: format)
        let source = Self.makeSource(format, stream)
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: format)
        let preview = AVAudioPlayerNode()
        engine.attach(preview)
        engine.connect(preview, to: engine.mainMixerNode, format: format)
        device = Device(engine: engine, source: source, preview: preview)
    }

    private nonisolated static func makeSource(_ format: AVAudioFormat, _ stream: PCMStream) -> AVAudioSourceNode {
        AVAudioSourceNode(format: format) { silence, stamp, count, output in
            stream.render(stamp.pointee, count: Int(count), into: output, silence: silence)
            return noErr
        }
    }

    func audition(_ notes: [Note], in song: Song, settings: Settings) {
        cancelPreview()
        // AVAudioPlayerNode ramps gain changes over the first few frames.
        guard settings.volume > 0, !notes.isEmpty else { return }
        let renderer = auditionRenderer ?? NoteAudition(rate: stream.rate)
        auditionRenderer = renderer
        device.preview.volume = Float(settings.volume)
        // Only extend an existing idle timeout. During playback the transport
        // owns the device, even while its first samples are being prepared.
        let wasIdle = idle != nil
        wakeDevice()
        if wasIdle { releaseWhenIdle() }
        auditionTask = Task { [weak self, waking] in
            guard let samples = try? await renderer.render(notes, in: song, settings: settings) else { return }
            await waking?.value
            guard !Task.isCancelled else { return }
            try? self?.playPreview(samples)
        }
    }

    private func playPreview(_ samples: KeySample) throws {
        let format = device.preview.outputFormat(forBus: 0)
        let count = samples.left.count
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
        buffer.frameLength = buffer.frameCapacity
        buffer.floatChannelData![0].update(from: samples.left, count: count)
        buffer.floatChannelData![1].update(from: samples.right, count: count)
        if !engine.isRunning { try engine.start() }
        device.preview.scheduleBuffer(buffer)
        device.preview.play()
    }

    func stopAudition() {
        cancelPreview()
        auditionRenderer = nil
    }

    private func cancelPreview() {
        guard auditionTask != nil else { return }
        auditionTask?.cancel()
        auditionTask = nil
        device.preview.stop()
    }

    func prime(_ song: Song, at position: Double, settings: Settings) {
        halt(keepingBuffer: false)
        producer.prime(song, at: position, settings: settings, clip: clip)
        wakeDevice()
        releaseWhenIdle()
    }

    // Device startup can block for hundreds of milliseconds. Overlap it
    // with synthesis, then give the device back if the user stays idle.
    private func wakeDevice() {
        idle?.cancel()
        idle = nil
        guard waking == nil, !engine.isInManualRenderingMode, !engine.isRunning else { return }
        waking = Task.detached(priority: .userInitiated) { [device] in
            device.engine.prepare()
            try? device.engine.start()  // Retry and report any device error on Play.
        }
    }

    private func releaseWhenIdle(after delay: Duration = .seconds(10)) {
        idle?.cancel()
        idle = Task { [weak self, waking] in
            await waking?.value
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.waking = nil
            if self.engine.isRunning { self.engine.pause() }
        }
    }

    func pause() {
        halt(keepingBuffer: true)
        releaseWhenIdle()
    }
    func stop() {
        halt(keepingBuffer: false)
        releaseWhenIdle(after: .zero)
    }

    private func halt(keepingBuffer: Bool) {
        cancelPreview()
        request &+= 1
        // Only an in-flight reader must drain before we can reuse the ring.
        if stream.silence() || (waking == nil && engine.isInManualRenderingMode && engine.isRunning) {
            engine.pause()
        }
        producer.cancel(keepingBuffer: keepingBuffer)
    }

    private func elapsed(at host: Double) -> Double {
        let delivered = Double(stream.renderedFrames) / stream.rate
        let origin = stream.renderOrigin.load(ordering: .acquiring)
        if host >= nextLatencyCheck || abs(origin + latency - progress.origin) > 0.015 {
            latency = device.source.outputPresentationLatency
            nextLatencyCheck = host + 0.25
        }
        return progress.update(host: host, presentationOrigin: origin + latency, delivered: delivered)
    }

    func play(_ song: Song, at position: Double, settings: Settings) async throws -> Playhead {
        try Task.checkCancellation()
        if stream.playing { stop() }
        request &+= 1
        let id = request
        wakeDevice()
        do {
            try await producer.start(song, at: position, settings: settings, clip: clip)
            await waking?.value
            guard id == request else { throw CancellationError() }
            waking = nil
            try Task.checkCancellation()
            producer.startRefilling()
            volume = Float(settings.volume)
            if !engine.isRunning {
                engine.prepare()
                try engine.start()
            }
            stream.begin()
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
                    latency = device.source.outputPresentationLatency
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
