import AVFoundation
import Metal

struct MovieSettings: Sendable {
    enum Quality: String, CaseIterable, Sendable {
        case compact = "Compact"
        case standard = "Standard"
        case high = "High"

        var bitsPerPixel: Double {
            switch self {
            case .compact: 0.06
            case .standard: 0.12
            case .high: 0.2
            }
        }
    }

    static let frameRates = [24, 25, 30, 50, 60]
    static let marginRange = 0.0...5.0
    var width = 1920
    var height = 1080
    var fps = 60
    var quality = Quality.standard
    var includeAudio = true
    var audioChannels = AudioChannels.stereo
    var leadingMargin = 1.0
    var trailingMargin = 2.0
    var fadeBackgroundVideo = true

    func videoFade(startingAt end: Double) -> VideoFade? {
        guard fadeBackgroundVideo, trailingMargin > 0 else { return nil }
        return VideoFade(start: end, duration: trailingMargin)
    }

    var valid: Bool {
        (320...3840).contains(width) && (240...3840).contains(height)
            && width.isMultiple(of: 2) && height.isMultiple(of: 2)
            && width * height <= 3840 * 2160 && Self.frameRates.contains(fps)
            && Self.marginRange.contains(leadingMargin) && Self.marginRange.contains(trailingMargin)
    }

    var bitRate: Int { Int(Double(width * height * fps) * quality.bitsPerPixel) }
}

private struct MovieError: LocalizedError {
    let reason: String
    var errorDescription: String? { reason }
}

/// Immutable at the time of export. Both tracks start at zero and advance by
/// integer frame counts, independently of the window, playback and wall time.
struct MovieExport: Sendable {
    private(set) var song: Song
    let settings: Settings
    let video: MovieSettings
    let short: ShortsMovie?

    init(song: Song, settings: Settings, video: MovieSettings, short: ShortsMovie? = nil) {
        self.song = song
        self.settings = settings
        self.short = short
        if let short {
            self.video = MovieSettings(
                width: ShortsDesign.width, height: ShortsDesign.height, fps: short.clip.fps, quality: video.quality,
                audioChannels: short.clip.audioChannels,
                leadingMargin: 0, trailingMargin: 0, fadeBackgroundVideo: false)
        } else {
            self.video = video
        }
    }

    fileprivate var position: Double { short?.clip.songStart ?? 0 }

    fileprivate func songTime(at timestamp: CMTime) -> Double {
        position + (timestamp - songStart).seconds * settings.rate
    }

    // Use the audio timebase for both tracks, even when the leading margin
    // ends between two video frames (e.g. 1.5 seconds at 25 fps).
    fileprivate var songStart: CMTime {
        CMTime(seconds: video.leadingMargin, preferredTimescale: CMTimeScale(MovieAudio.rate))
    }

    var frameCount: Int {
        if let short { return short.clip.frameCount }
        let fps = Double(video.fps)
        let end = songStart.seconds + song.duration / settings.rate + video.trailingMargin
        let requested = Int(ceil(end * fps))
        let effects = Frame.effectsEnd(song: song, settings: settings)
        guard effects > 0 else { return requested }
        // Include the first clear frame, even with a zero trailing margin.
        return max(requested, Int(ceil((songStart.seconds + effects) * fps)) + 1)
    }

    var duration: Duration { .seconds(time(frameCount).seconds) }

    private func time(_ frame: Int) -> CMTime {
        CMTime(value: Int64(frame), timescale: CMTimeScale(video.fps))
    }

    func write(to destination: URL, progress: @MainActor @Sendable (Double) -> Void = { _ in }) async throws {
        try Task.checkCancellation()
        try settings.validate()
        guard video.valid else { throw MovieError(reason: "Choose a supported resolution, frame rate and margins.") }

        // Encode on the destination volume. Only publish a fully finalized file,
        // even when the user has confirmed replacement of an existing movie.
        let files = FileManager.default
        let directory = try files.url(
            for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true)
        defer { try? files.removeItem(at: directory) }
        let temporary = directory.appendingPathComponent("Movie.mp4")
        let writer = try AVAssetWriter(outputURL: temporary, fileType: .mp4)
        do {
            // Build the filtered indexes once, off the export dialog's update path.
            var movie = self
            movie.song = try song.forMovie(checkCancellation: Task.checkCancellation)
            try await movie.encode(writer, progress: progress)
            try Task.checkCancellation()
            if files.fileExists(atPath: destination.path) {
                _ = try files.replaceItemAt(destination, withItemAt: temporary)
            } else {
                try files.moveItem(at: temporary, to: destination)
            }
        } catch {
            if writer.status == .writing { writer.cancelWriting() }
            throw error
        }
    }

    private func encode(_ writer: AVAssetWriter, progress: @MainActor @Sendable (Double) -> Void) async throws {
        let frames = try MovieFrames(movie: self, writer: writer)
        let background: VideoReader?
        if let source = settings.backgroundVideo?.source {
            background = try await VideoReader(source: source, device: frames.renderer.device)
        } else {
            background = nil
        }
        let count = frameCount
        let samplesPerFrame = MovieAudio.rate / video.fps
        let samples = video.includeAudio ? count * samplesPerFrame : 0
        let audio = video.includeAudio ? try MovieAudio(movie: self, writer: writer, samples: samples) : nil
        guard writer.startWriting() else { throw writer.error ?? MovieError(reason: "Couldn’t start the MP4 encoder.") }
        writer.startSession(atSourceTime: .zero)

        let fade = video.videoFade(startingAt: songStart.seconds + song.duration / settings.rate)
        var frame = 0
        var sample = 0
        var lastUpdate = ContinuousClock.now
        while frame < count || sample < samples {
            try Task.checkCancellation()
            guard writer.status == .writing else {
                throw writer.error ?? MovieError(reason: "The MP4 encoder stopped unexpectedly.")
            }
            // Prefer the earlier timestamp, but keep feeding either input when
            // the other is backpressured. Never skip a frame to catch up.
            let videoReady = frame < count && frames.input.isReadyForMoreMediaData
            let audioReady = sample < samples && audio?.input.isReadyForMoreMediaData == true
            if videoReady && (!audioReady || frame * samplesPerFrame <= sample) {
                let timestamp = time(frame)
                // The last encoded frame starts just before the end of the margin.
                // Show the clean background there and throughout any extra effects tail.
                let opacity = fade.map { frame == count - 1 ? 0 : $0.opacity(at: timestamp.seconds) } ?? 1
                var image: VideoFrame?
                if opacity > 0, let background, let options = settings.backgroundVideo,
                    let target = options.time(
                        at: songTime(at: timestamp), duration: background.duration,
                        fadingFrom: fade == nil ? nil : song.duration)
                {
                    image = try await background.frame(at: target)
                }
                try autoreleasepool {
                    guard try frames.append(at: timestamp, background: image, opacity: opacity) else {
                        throw writer.error ?? MovieError(reason: "Couldn’t encode a video frame.")
                    }
                }
                frame += 1
                if frame == count { frames.input.markAsFinished() }
            } else if audioReady, let audio {
                // End the last silent block exactly at the first music sample.
                let limit = sample < audio.startSample ? audio.startSample : samples
                let length = min(PerformanceAudio.chunk, limit - sample)
                try autoreleasepool {
                    guard try audio.append(at: sample, count: length) else {
                        throw writer.error ?? MovieError(reason: "Couldn’t encode the audio.")
                    }
                }
                sample += length
                if sample == samples { audio.input.markAsFinished() }
            } else {
                try await Task.sleep(for: .milliseconds(2))
            }
            if ContinuousClock.now - lastUpdate >= .milliseconds(100) {
                lastUpdate = .now
                let done = audio == nil ? frame : min(frame, sample / samplesPerFrame)
                await progress(Double(done) / Double(count))
            }
        }
        try Task.checkCancellation()
        writer.endSession(atSourceTime: time(count))
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw writer.error ?? MovieError(reason: "Couldn’t finish writing the movie.")
        }
    }
}

private final class MovieFrames {
    let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let cache: CVMetalTextureCache
    let renderer: MetalStage
    private let stage: Stage
    private let movie: MovieExport
    private var page: MetalStage.Page?
    private let canvas: MTLTexture?
    private let performance: MTLTexture?

    init(movie: MovieExport, writer: AVAssetWriter) throws {
        self.movie = movie
        let video = movie.video
        guard let device = MTLCreateSystemDefaultDevice() else { throw GPUError(message: "Export requires Metal.") }
        renderer = try MetalStage(device: device)
        if let design = movie.short?.design {
            stage = Stage(
                width: Int(design.performance.width), height: Int(design.performance.height),
                divider: movie.settings.divider)
            performance = try renderer.renderTarget(for: stage).0
            guard let pixels = try design.artwork().dataProvider?.data else {
                throw MovieError(reason: "Couldn’t load the Shorts captions.")
            }
            canvas = try renderer.upload(pixels as Data, width: video.width, height: video.height, format: .bgra8Unorm)
        } else {
            stage = Stage(width: video.width, height: video.height, divider: movie.settings.divider)
            performance = nil
            canvas = nil
        }
        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(nil, nil, device, nil, &cache) == kCVReturnSuccess, let cache else {
            throw GPUError(message: "Couldn’t create a Metal texture cache.")
        }
        self.cache = cache
        let options: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: video.width, AVVideoHeightKey: video.height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: video.bitRate,
                AVVideoExpectedSourceFrameRateKey: video.fps,
            ],
        ]
        guard writer.canApply(outputSettings: options, forMediaType: .video) else {
            throw MovieError(reason: "This Mac can’t encode the selected video settings.")
        }
        input = AVAssetWriterInput(mediaType: .video, outputSettings: options)
        adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: video.width, kCVPixelBufferHeightKey as String: video.height,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            ])
        guard writer.canAdd(input) else { throw MovieError(reason: "Couldn’t create the video track.") }
        writer.add(input)
    }

    func append(at timestamp: CMTime, background: VideoFrame?, opacity: Double) throws -> Bool {
        let song = movie.song
        let settings = movie.settings
        let now = (timestamp - movie.songStart).seconds
        let time = movie.songTime(at: timestamp)
        if let key = stage.key(
            song: song, tick: Int(song.map.tick(time)), options: settings.score, style: settings.scoreStyle),
            page?.image.key != key
        {
            page = try renderer.upload(Engraver().render(song: song, key: key))
        }

        // The encoder owns the final surface, including the letterboxes on a Short.
        var pixels: CVPixelBuffer?
        var surface: CVMetalTexture?
        guard let pool = adaptor.pixelBufferPool,
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixels) == kCVReturnSuccess, let pixels,
            CVMetalTextureCacheCreateTextureFromImage(
                nil, cache, pixels, nil, .bgra8Unorm, movie.video.width, movie.video.height, 0, &surface)
                == kCVReturnSuccess,
            let surface, let texture = CVMetalTextureGetTexture(surface)
        else { throw GPUError(message: "Couldn’t allocate a movie frame.") }

        let output: MetalStage.Canvas?
        if let canvas, let short = movie.short {
            output = MetalStage.Canvas(
                artwork: canvas, destination: texture, inset: short.design.inset,
                opacity: short.clip.videoOpacity(at: timestamp.seconds))
        } else {
            output = nil
        }
        let clock = Playhead(position: movie.position, hostTime: 0, rate: settings.rate)
        guard
            let command = renderer.draw(
                stage: stage, song: song, time: time, settings: settings, page: page,
                pass: renderer.renderPass(for: performance ?? texture), sample: PlaybackSample(now: now, clock: clock),
                video: background, videoOpacity: opacity, canvas: output)
        else { throw GPUError(message: "Couldn’t draw a movie frame.") }
        withExtendedLifetime(surface) { command.waitUntilCompleted() }
        guard command.status == .completed else {
            throw command.error ?? GPUError(message: "Metal didn’t finish drawing the movie frame.")
        }
        return adaptor.append(pixels, withPresentationTime: timestamp)
    }
}

private final class MovieAudio {
    static let rate = 48_000
    let input: AVAssetWriterInput
    let startSample: Int
    private let outputFormat: AVAudioFormat
    private let silence: AVAudioPCMBuffer
    private let renderer: PerformanceAudio
    private let volume: Float
    private var envelope: AudioEnvelope

    init(movie: MovieExport, writer: AVAssetWriter, samples: Int) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: Double(Self.rate), channels: 2)!
        let channels = movie.video.audioChannels
        outputFormat = AVAudioFormat(
            standardFormatWithSampleRate: format.sampleRate, channels: AVAudioChannelCount(channels.count))!
        startSample = Int(movie.songStart.value)
        silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(PerformanceAudio.chunk))!
        for channel in 0..<2 {
            silence.floatChannelData![channel].update(repeating: 0, count: PerformanceAudio.chunk)
        }
        renderer = PerformanceAudio(format: format)
        try renderer.prepare(movie.song, at: movie.position, settings: movie.settings)
        if let clip = movie.short?.clip {
            envelope = AudioEnvelope(clip: clip, position: movie.position, sampleRate: format.sampleRate)
        } else {
            envelope = AudioEnvelope(sampleRate: format.sampleRate, count: samples, audioChannels: channels)
        }
        volume = Float(movie.settings.volume)
        input = AVAssetWriterInput(
            mediaType: .audio,
            outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: Self.rate,
                AVNumberOfChannelsKey: channels.count, AVEncoderBitRateKey: 96_000 * channels.count,
            ])
        guard writer.canAdd(input) else { throw MovieError(reason: "Couldn’t create the audio track.") }
        writer.add(input)
    }

    func append(at sample: Int, count: Int) throws -> Bool {
        let block = sample < startSample ? silence : try renderer.nextBlock()
        block.frameLength = AVAudioFrameCount(count)
        envelope.apply(to: block, volume: volume)
        let timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(Self.rate)),
            presentationTimeStamp: CMTime(value: Int64(sample), timescale: CMTimeScale(Self.rate)),
            decodeTimeStamp: .invalid)
        let buffer = try CMSampleBuffer(
            dataBuffer: nil, formatDescription: outputFormat.formatDescription, numSamples: count,
            sampleTimings: [timing], sampleSizes: [])
        if outputFormat.channelCount == 1 {
            // The planar buffers already contain the same mix. Encode just one.
            var mono = AudioBufferList(mNumberBuffers: 1, mBuffers: block.audioBufferList.pointee.mBuffers)
            try buffer.setDataBuffer(fromAudioBufferList: &mono)
        } else {
            try buffer.setDataBuffer(fromAudioBufferList: block.audioBufferList)
        }
        return input.append(buffer)
    }
}
