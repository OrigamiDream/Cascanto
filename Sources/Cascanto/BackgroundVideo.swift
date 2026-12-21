import AVFoundation
import Metal
import UniformTypeIdentifiers

struct VideoError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Both clocks measure the trailing margin in real seconds, regardless of song speed.
struct VideoFade: Sendable {
    let start: Double
    let duration: Double

    func opacity(at time: Double) -> Double {
        let remaining = max(0, min(1, 1 - (time - start) / duration))
        return remaining * remaining * (3 - 2 * remaining)
    }
}

/// The buffer and Core Video texture remain immutable until the GPU completes.
final class VideoFrame: @unchecked Sendable {
    private let buffer: CVPixelBuffer
    private let surface: CVMetalTexture
    let texture: MTLTexture
    private let transform: CGAffineTransform
    let start: Double
    let end: Double

    func covers(_ time: Double) -> Bool { time >= start && time < end }

    init(buffer: CVPixelBuffer, cache: CVMetalTextureCache, transform: CGAffineTransform, start: Double, end: Double)
        throws
    {
        var surface: CVMetalTexture?
        guard
            CVMetalTextureCacheCreateTextureFromImage(
                nil, cache, buffer, nil, .bgra8Unorm, CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer),
                0, &surface) == kCVReturnSuccess, let surface, let texture = CVMetalTextureGetTexture(surface)
        else { throw VideoError(message: "Couldn’t display the background video.") }
        self.buffer = buffer
        self.surface = surface
        self.texture = texture
        self.transform = transform
        self.start = start
        self.end = end
    }

    /// Map normalized canvas coordinates back through the movie's orientation,
    /// including the rotation metadata on portrait phone recordings.
    func mapping(stage: Stage, sizing: BackgroundVideo.Sizing) -> (Vec, Vec) {
        let size = CGSize(width: texture.width, height: texture.height)
        let rect = CGRect(origin: .zero, size: size).applying(transform)
        let width = CGFloat(stage.width)
        let height = CGFloat(stage.height)
        let x = width / rect.width
        let y = height / rect.height
        let scale = sizing == .fill ? max(x, y) : min(x, y)
        let inverse = transform.inverted()
        let origin = CGPoint(x: rect.midX - width / scale / 2, y: rect.midY - height / scale / 2).applying(inverse)
        let u = Vec(
            Float(inverse.a * width / scale / size.width), Float(inverse.c * height / scale / size.width),
            Float(origin.x / size.width), 0)
        let v = Vec(
            Float(inverse.b * width / scale / size.height), Float(inverse.d * height / scale / size.height),
            Float(origin.y / size.height), 0)
        return (u, v)
    }
}

/// Serve AVFoundation's byte-range requests directly from the project. Neither
/// the original filename nor a temporary file is used as a playback location.
private final class MovieDataLoader: NSObject, AVAssetResourceLoaderDelegate {
    private let movie: EmbeddedVideo
    private let type: UTType?

    init(_ movie: EmbeddedVideo) {
        self.movie = movie
        type = UTType(filenameExtension: (movie.name as NSString).pathExtension, conformingTo: .movie)
    }

    func asset() -> AVURLAsset {
        let url = URL(string: "cascanto-video://local/\(UUID())")!
        let asset = AVURLAsset(
            url: url, options: [AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue])
        asset.resourceLoader.setDelegate(self, queue: DispatchQueue(label: "Cascanto.Video"))
        return asset
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest
    ) -> Bool {
        let data = movie.data
        if let info = request.contentInformationRequest {
            info.contentType = type?.identifier
            info.contentLength = Int64(data.count)
            info.isByteRangeAccessSupported = true
        }
        if let range = request.dataRequest {
            let offset = Int(range.currentOffset)
            guard (0...data.count).contains(offset), range.requestedLength >= 0 else {
                request.finishLoading(with: CocoaError(.fileReadCorruptFile))
                return true
            }
            let remaining = data.count - offset
            let count = range.requestsAllDataToEndOfResource ? remaining : min(remaining, range.requestedLength)
            let start = data.startIndex + offset
            range.respond(with: data[start..<(start + count)])
        }
        request.finishLoading()
        return true
    }
}

/// Decode against song timestamps, without a second playback clock or audio
/// output. Playback and export each own a reader and at most one lookahead.
actor VideoReader {
    // AVAssetResourceLoader holds its delegate weakly.
    private let loader: MovieDataLoader?
    private let asset: AVURLAsset
    private let track: AVAssetTrack
    private let transform: CGAffineTransform
    private let cache: CVMetalTextureCache
    let duration: Double
    private var reader: AVAssetReader?
    private var output: AVAssetReaderTrackOutput?
    private var next: CMSampleBuffer?
    private var current: VideoFrame?

    init(source: BackgroundVideo.Source, device: MTLDevice) async throws {
        let asset: AVURLAsset
        switch source {
        case .linked(let file):
            loader = nil
            asset = AVURLAsset(url: file)
        case .embedded(let movie):
            let loader = MovieDataLoader(movie)
            self.loader = loader
            asset = loader.asset()
        }
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw VideoError(message: "Choose a movie with a video track.")
        }
        let duration = try await asset.load(.duration).seconds
        let transform = try await track.load(.preferredTransform)
        guard duration > 0, duration.isFinite, abs(transform.a * transform.d - transform.b * transform.c) > 0 else {
            throw VideoError(message: "Choose a playable video file with a fixed duration.")
        }
        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(nil, nil, device, nil, &cache) == kCVReturnSuccess, let cache else {
            throw VideoError(message: "Couldn’t prepare the background video.")
        }
        self.asset = asset
        self.track = track
        self.duration = duration
        self.transform = transform
        self.cache = cache
    }

    private func seek(_ time: Double) throws {
        reader?.cancelReading()
        current = nil
        next = nil
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw VideoError(message: "Unsupported video format.") }
        reader.add(output)
        // Start just before a seek so a frame spanning the target isn't lost.
        let start = CMTime(seconds: max(0, time - 0.1), preferredTimescale: 60000)
        reader.timeRange = CMTimeRange(start: start, duration: .positiveInfinity)
        guard reader.startReading() else { throw reader.error ?? VideoError(message: "Couldn’t decode the movie.") }
        self.reader = reader
        self.output = output
        next = output.copyNextSampleBuffer()
    }

    func frame(at time: Double) throws -> VideoFrame {
        if let current, current.covers(time) { return current }
        let sequential = current.map { time >= $0.end && time <= $0.end + 0.5 } ?? false
        if !sequential { try seek(time) }
        guard let output, var sample = next else {
            throw reader?.error ?? VideoError(message: "Couldn’t read a video frame.")
        }
        repeat {
            try Task.checkCancellation()
            next = output.copyNextSampleBuffer()
            guard let next, next.presentationTimeStamp.seconds <= time else { break }
            sample = next
        } while true
        if let error = reader?.error { throw error }
        guard let pixels = sample.imageBuffer else { throw VideoError(message: "Missing video frame.") }
        let frame = try VideoFrame(
            buffer: pixels, cache: cache, transform: transform,
            start: min(time, sample.presentationTimeStamp.seconds), end: next?.presentationTimeStamp.seconds ?? duration
        )
        current = frame
        return frame
    }
}

/// Keep all decoder work off the display link. When several seeks arrive
/// during one read, refresh at the newest position as soon as it finishes.
@MainActor final class LiveVideo {
    private let source: BackgroundVideo.Source
    private let device: MTLDevice
    private var reader: VideoReader?
    private var image: VideoFrame?
    private var upcoming: VideoFrame?
    private var job: Task<Void, Never>?
    private var failed = false

    init(source: BackgroundVideo.Source, device: MTLDevice) {
        self.source = source
        self.device = device
    }

    deinit { job?.cancel() }

    func frame(
        at position: Double, options: BackgroundVideo, playing: Bool, fadingFrom end: Double? = nil,
        refresh: @escaping (Error?) -> Void
    ) -> VideoFrame? {
        guard !failed else { return nil }
        var prefetch: Double?
        var visible: VideoFrame?
        if let reader {
            guard let target = options.time(at: position, duration: reader.duration, fadingFrom: end) else {
                return nil
            }
            if let upcoming, upcoming.covers(target) {
                image = upcoming
                self.upcoming = nil
            }
            if let image, image.covers(target) {
                // Prepare the next sample while this one is still on screen.
                guard playing, upcoming == nil else { return image }
                if image.end < reader.duration {
                    prefetch = image.end
                } else if options.loop {
                    prefetch = 0
                } else {
                    return image
                }
                visible = image
            } else if playing, let image, target >= image.end, target - image.end < 0.1 {
                visible = image
            }
        }
        guard job == nil else { return visible }
        job = Task { [weak self, reader, device, source] in
            do {
                let decoder: VideoReader
                if let reader {
                    decoder = reader
                } else {
                    decoder = try await VideoReader(source: source, device: device)
                }
                try Task.checkCancellation()
                let target = prefetch ?? options.time(at: position, duration: decoder.duration, fadingFrom: end)
                var result: VideoFrame?
                if let target { result = try await decoder.frame(at: target) }
                guard let self, !Task.isCancelled else { return }
                self.reader = decoder
                if prefetch != nil {
                    self.upcoming = result
                } else {
                    self.image = result
                    self.upcoming = nil
                }
                self.job = nil
                refresh(nil)
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.failed = true
                self.job = nil
                refresh(error)
            }
        }
        return visible
    }
}
