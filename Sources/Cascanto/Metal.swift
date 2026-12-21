import MetalKit
import MetalPerformanceShaders

struct GPUError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

// Each screen, preview or movie owns its own stage. Never share its
// mutable frame and buffer ring between actors.
final class MetalStage {
    let device: MTLDevice
    let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let frame = Frame()
    var animating: Bool { frame.animating }
    private var buffers = [MTLBuffer?](repeating: nil, count: 3)
    private var cursor = 0
    private let slots = DispatchSemaphore(value: 3)
    private let blank: MTLTexture
    private var rollLayer: MTLTexture?
    private var scoreEdge: MTLTexture?
    private var scoreBlur = GaussianLayer()
    private var videoBlur = GaussianLayer()
    private weak var blurredFrame: VideoFrame?

    // Keep the original texture intact. The score needs both versions for
    // compositing, and the decoder can return the same video frame repeatedly.
    private struct GaussianLayer {
        private var filter: MPSImageGaussianBlur?
        private(set) var output: MTLTexture?

        mutating func encode(
            _ source: MTLTexture, sigma: Float, on command: MTLCommandBuffer, unchanged: Bool = false
        ) -> Bool {
            if unchanged, filter?.sigma == sigma, output != nil { return true }
            if filter?.sigma != sigma {
                filter = MPSImageGaussianBlur(device: source.device, sigma: sigma)
                filter?.edgeMode = .clamp
            }
            if output?.width != source.width || output?.height != source.height {
                let d = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: source.pixelFormat, width: source.width, height: source.height, mipmapped: false)
                d.usage = [.shaderRead, .shaderWrite]
                d.storageMode = .private
                output = source.device.makeTexture(descriptor: d)
            }
            guard let filter, let output else { return false }
            filter.encode(commandBuffer: command, sourceTexture: source, destinationTexture: output)
            return true
        }
    }

    private struct Backdrop {
        var videoX = Vec.zero
        var videoY = Vec.zero
        var videoOpacity: Float = 0
        var blurRadius: Float = -1
        var rollOpacity: Float = 0
        var rollFade: Float = 1
    }

    struct Page {
        let image: SystemImage
        let texture: MTLTexture
        let masks: MTLTexture
    }

    init(device: MTLDevice) throws {
        self.device = device
        let source = try String(contentsOf: Assets.root.appendingPathComponent("Cascanto.metal"), encoding: .utf8)
        let lib = try device.makeLibrary(source: source, options: nil)
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = lib.makeFunction(name: "trailVertex")
        desc.fragmentFunction = lib.makeFunction(name: "trailFragment")
        let target = desc.colorAttachments[0]!
        target.pixelFormat = .bgra8Unorm
        target.isBlendingEnabled = true
        target.sourceRGBBlendFactor = .one
        target.destinationRGBBlendFactor = .oneMinusSourceAlpha
        target.sourceAlphaBlendFactor = .one
        target.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        pipeline = try device.makeRenderPipelineState(descriptor: desc)
        guard let q = device.makeCommandQueue(),
            let empty = device.makeTexture(
                descriptor: .texture2DDescriptor(
                    pixelFormat: .bgra8Unorm, width: 1, height: 1, mipmapped: false))
        else { throw GPUError(message: "Unable to initialize Metal.") }
        blank = empty
        queue = q
    }

    func upload(_ image: SystemImage) throws -> Page {
        let texture = try upload(image.pixels, width: image.key.width, height: image.key.height, format: .bgra8Unorm)
        let masks = image.masks
        let atlas = try upload(masks.pixels, width: masks.width, height: masks.height, format: .r8Unorm)
        return Page(image: image, texture: texture, masks: atlas)
    }

    func renderTarget(for stage: Stage) throws -> (MTLTexture, MTLRenderPassDescriptor) {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: stage.width, height: stage.height, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .renderTarget
        guard let texture = device.makeTexture(descriptor: descriptor) else {
            throw GPUError(message: "Unable to allocate a render target.")
        }
        return (texture, renderPass(for: texture))
    }

    func renderPass(for texture: MTLTexture) -> MTLRenderPassDescriptor {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        return pass
    }

    private func upload(_ pixels: Data, width: Int, height: Int, format: MTLPixelFormat) throws -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: format, width: width, height: height, mipmapped: false)
        d.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: d) else {
            throw GPUError(message: "Unable to allocate a score texture.")
        }
        pixels.withUnsafeBytes {
            texture.replace(
                region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: $0.baseAddress!,
                bytesPerRow: pixels.count / height)
        }
        return texture
    }

    private func layer(reusing texture: MTLTexture?, width: Int, height: Int, mipmapped: Bool = false) -> MTLTexture? {
        if let texture, texture.width == width && texture.height == height { return texture }
        let d = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: mipmapped)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .private
        return device.makeTexture(descriptor: d)
    }

    @discardableResult func draw(
        stage: Stage, song: Song, time: Double, settings: Settings, page: Page?,
        pass: MTLRenderPassDescriptor, drawable: CAMetalDrawable? = nil, sample: PlaybackSample? = nil,
        video: VideoFrame? = nil
    ) -> MTLCommandBuffer? {
        guard slots.wait(timeout: .now()) == .success else { return nil }
        var uniforms = frame.make(
            stage: stage, song: song, time: time, settings: settings, page: page?.image, sample: sample)
        let count = frame.items.count * MemoryLayout<Instance>.stride
        if (buffers[cursor]?.length ?? 0) < count {
            buffers[cursor] = device.makeBuffer(length: max(65536, count * 2), options: .storageModeShared)
        }
        var submitted = false
        defer { if !submitted { slots.signal() } }
        guard let buffer = buffers[cursor], let command = queue.makeCommandBuffer() else { return nil }
        frame.items.withUnsafeBytes { buffer.contents().copyMemory(from: $0.baseAddress!, byteCount: count) }
        var backdrop = Backdrop()
        func encoder(_ descriptor: MTLRenderPassDescriptor, composite: Bool = false) -> MTLRenderCommandEncoder? {
            guard let enc = command.makeRenderCommandEncoder(descriptor: descriptor) else { return nil }
            enc.setRenderPipelineState(pipeline)
            enc.setVertexBuffer(buffer, offset: 0, index: 0)
            enc.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
            enc.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
            enc.setFragmentBytes(&backdrop, length: MemoryLayout<Backdrop>.stride, index: 2)
            enc.setFragmentTexture(page?.texture ?? blank, index: 0)
            enc.setFragmentTexture(page?.masks ?? blank, index: 1)
            enc.setFragmentTexture(composite ? rollLayer ?? blank : blank, index: 2)
            enc.setFragmentTexture(composite ? videoBlur.output ?? video?.texture ?? blank : blank, index: 3)
            enc.setFragmentTexture(composite ? scoreEdge ?? blank : blank, index: 4)
            enc.setFragmentTexture(composite ? scoreBlur.output ?? blank : blank, index: 5)
            return enc
        }
        func draw(_ range: Range<Int>, on enc: MTLRenderCommandEncoder) {
            guard !range.isEmpty else { return }
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4,
                               instanceCount: range.count, baseInstance: range.lowerBound)
        }

        func drawLayer(_ texture: MTLTexture, range: Range<Int>, offsetY: Int = 0) -> Bool {
            let layerPass = renderPass(for: texture)
            layerPass.colorAttachments[0].loadAction = .clear
            layerPass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
            guard let layer = encoder(layerPass) else { return false }
            layer.setViewport(MTLViewport(
                originX: 0, originY: Double(offsetY), width: Double(stage.width), height: Double(stage.height),
                znear: 0, zfar: 1))
            draw(range, on: layer)
            layer.endEncoding()
            return true
        }

        let playhead = (frame.playheadIndex ?? frame.items.count)..<frame.items.count
        let notation = frame.scoreStart..<playhead.lowerBound
        var sharpHeight = stage.split
        if settings.scoreStyle == .nocturne && stage.split > 0 && stage.split < stage.height {
            rollLayer = layer(reusing: rollLayer, width: stage.width, height: stage.height, mipmapped: true)
            guard let rollLayer, drawLayer(rollLayer, range: 1..<frame.scoreStart) else { return nil }

            // Filter only the lower margin of the notation. Draw the playhead
            // separately so the filter never widens its tip.
            backdrop.blurRadius = uniforms.height * 0.028 * Float(settings.nocturne.blur)
            backdrop.rollOpacity = Float(settings.nocturne.rollOpacity)
            backdrop.rollFade = min(1, (1 - uniforms.split / uniforms.height) / 0.08)
            let band = Int(ceil(min(Double(stage.split) * 0.22, Double(stage.height) * 0.095)))
            if backdrop.blurRadius > 0 && band > 1 && !notation.isEmpty {
                sharpHeight = stage.split - band
                scoreEdge = layer(reusing: scoreEdge, width: stage.width, height: band)
                guard let scoreEdge, drawLayer(scoreEdge, range: notation, offsetY: -sharpHeight),
                    scoreBlur.encode(scoreEdge, sigma: max(0.25, backdrop.blurRadius * 0.25), on: command)
                else { return nil }
            } else {
                scoreEdge = nil
                scoreBlur = GaussianLayer()
            }
            if backdrop.blurRadius > 0 {
                guard let blit = command.makeBlitCommandEncoder() else { return nil }
                blit.generateMipmaps(for: rollLayer)
                blit.endEncoding()
            }
        } else {
            rollLayer = nil
            scoreEdge = nil
            scoreBlur = GaussianLayer()
        }
        let options = settings.backgroundVideo
        if let video, let options {
            (backdrop.videoX, backdrop.videoY) = video.mapping(stage: stage, sizing: options.sizing)
            backdrop.videoOpacity = Float(options.opacity)
        }
        if let video, let options, options.blur > 0 {
            let shortSide = min(video.texture.width, video.texture.height)
            let sigma = max(0.25, Float(shortSide) * 0.025 * Float(options.blur))
            let unchanged = blurredFrame === video
            blurredFrame = nil
            guard videoBlur.encode(video.texture, sigma: sigma, on: command, unchanged: unchanged)
            else { return nil }
        } else {
            videoBlur = GaussianLayer()
        }
        guard let enc = encoder(pass, composite: true) else { return nil }
        if rollLayer != nil {
            draw(0..<1, on: enc)
            if sharpHeight > 0 {
                enc.setScissorRect(MTLScissorRect(x: 0, y: 0, width: stage.width, height: sharpHeight))
                draw(notation, on: enc)
            }
            enc.setScissorRect(MTLScissorRect(x: 0, y: 0, width: stage.width, height: stage.split))
            draw(playhead, on: enc)
        } else {
            draw(frame.items.indices, on: enc)
        }
        enc.endEncoding()
        if let drawable { command.present(drawable) }
        command.addCompletedHandler { [slots, video] _ in
            _ = withExtendedLifetime(video) { slots.signal() }
        }
        submitted = true
        cursor = (cursor + 1) % buffers.count
        command.commit()
        blurredFrame = videoBlur.output == nil ? nil : video
        return command
    }

    fileprivate func still(stage: Stage, song: Song, time: Double, settings: Settings, page: Page?) throws -> CGImage? {
        let (texture, pass) = try renderTarget(for: stage)
        guard let command = draw(stage: stage, song: song, time: time, settings: settings, page: page, pass: pass)
        else { return nil }
        command.waitUntilCompleted()
        guard command.status == .completed,
            let context = CGContext(
                data: nil, width: stage.width, height: stage.height, bitsPerComponent: 8,
                bytesPerRow: stage.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
            let bytes = context.data
        else { return nil }
        texture.getBytes(
            bytes, bytesPerRow: context.bytesPerRow, from: MTLRegionMake2D(0, 0, stage.width, stage.height),
            mipmapLevel: 0)
        return context.makeImage()
    }
}

/// Render one still at a time off the main actor. Only the thumbnails need
/// to outlive the loading task.
actor ProjectPreviewRenderer {
    private lazy var renderer = MTLCreateSystemDefaultDevice().flatMap { try? MetalStage(device: $0) }

    // Slide over the sorted attacks without rescanning dense passages or
    // allocating a timeline for songs with long rests.
    private struct Activity {
        private let notes: [Note]
        let pitches: ClosedRange<Int>
        private var first = 0, limit = 0
        private var lastStart = 0.0
        private var energy = [Int](repeating: 0, count: 128)
        private var total = 0, count = 0

        init(song: Song, settings: Settings) {
            notes = song.notes
            pitches = settings.divider < 1 ? PianoLayout.pitchRange(settings.keys, extent: song.extent) : 0...127
        }

        private mutating func update(_ note: Note, by sign: Int) {
            // Up to 255 points per note for attack, velocity and length.
            // Cap each key so repeated notes don't drown out a wider phrase.
            let length = Int((min(0.25, note.end - note.start) * 256).rounded())
            let old = energy[note.pitch]
            let new = old + sign * (64 + Int(note.velocity) + length)
            energy[note.pitch] = new
            total += min(new, 512) - min(old, 512)
            count += sign
        }

        mutating func score(in span: Range<Double>) throws -> Double {
            while limit < notes.count, notes[limit].start < span.upperBound {
                if limit.isMultiple(of: 8192) { try Task.checkCancellation() }
                let note = notes[limit]
                if pitches.contains(note.pitch) {
                    update(note, by: 1)
                    lastStart = note.start
                }
                limit += 1
            }
            while first < limit {
                if first.isMultiple(of: 8192) { try Task.checkCancellation() }
                let note = notes[first]
                if pitches.contains(note.pitch) {
                    if note.start >= span.lowerBound { break }
                    update(note, by: -1)
                }
                first += 1
            }
            // An entire keyboard struck at once washes out a thumbnail.
            // Let the score peak at a full chord plus a fast run of notes.
            guard count > 0 else { return 0 }
            let duration = lastStart - notes[first].start
            let density = Double(count) / (12 + 100 * duration)
            return Double(total) / (1 + density * density)
        }
    }

    static func highlight(in song: Song, settings: Settings) throws -> Note? {
        guard let first = song.notes.first, let last = song.notes.last else { return nil }
        let horizon = settings.divider < 1 ? settings.fallTime : 1
        var attack = Activity(song: song, settings: settings)
        var upcoming = attack
        var phrase = attack
        var best = first
        var bestScore = 0.0
        var lastTick = -1
        for (index, note) in song.notes.enumerated() {
            if index.isMultiple(of: 8192) { try Task.checkCancellation() }
            guard note.tick != lastTick, attack.pitches.contains(note.pitch) else { continue }
            lastTick = note.tick
            let time = note.start
            // Land on a real chord, with notes about to fall and activity
            // on either side even when the visible roll is very short.
            let strike = try attack.score(in: time..<time.nextUp)
            let visible = try upcoming.score(in: time..<(time + horizon))
            let surrounding = try phrase.score(in: (time - 1)..<(time + 1))
            // Prefer an interior repeat when passages are similarly strong.
            let progress = (time - first.start) / max(1, last.start - first.start)
            let score = (2 * strike + 2 * visible + surrounding) * (1 - 0.2 * abs(progress - 0.5))
            if score > bestScore {
                bestScore = score
                best = note
            }
        }
        return best
    }

    func image(for url: URL) throws -> CGImage? {
        try Task.checkCancellation()
        let project = try Project.read(Data(contentsOf: url, options: .mappedIfSafe))
        guard !project.files.isEmpty, let renderer else { return nil }
        let song = try SongDecoder().decode(project.files[project.selected])
        let settings = project.settings
        let stage = Stage(width: 768, height: 432, divider: settings.divider)
        let highlight = try Self.highlight(in: song, settings: settings)
        let key = stage.key(song: song, tick: highlight?.tick ?? 0, options: settings.score)
        let page = try key.map { try renderer.upload(Engraver().render(song: song, key: $0)) }
        try Task.checkCancellation()
        return try renderer.still(stage: stage, song: song, time: highlight?.start ?? 0, settings: settings, page: page)
    }

    func scorePresets() throws -> [ScoreStyle: CGImage] {
        guard let renderer else { return [:] }
        let song = try SongDecoder().decode(Example.daybreak.file)
        let stage = Stage(width: 400, height: 200, divider: 0.68)
        var settings = Settings()
        settings.score.bars = 2
        settings.score.annotate = false
        settings.keys = .fit
        let time = song.notes.first?.start ?? 0
        guard let key = stage.key(song: song, tick: Int(song.map.tick(time)), options: settings.score) else { return [:] }
        let page = try renderer.upload(Engraver().render(song: song, key: key))
        var images = [ScoreStyle: CGImage]()
        for style in ScoreStyle.allCases {
            settings.scoreStyle = style
            images[style] = try renderer.still(stage: stage, song: song, time: time, settings: settings, page: page)
        }
        return images
    }

    func rollPresets() throws -> [RollStyle: CGImage] {
        guard let renderer else { return [:] }
        // The same two-handed phrase on four tracks shows both color schemes,
        // even before a project has a song.
        func note(_ pitch: Int, _ start: Int, _ end: Int, _ track: Int) -> Note {
            Note(tick: start, off: end, pitch: pitch, track: track, channel: 0, velocity: 86)
        }
        let song = try Song(
            id: UUID(), ppq: 100, tracks: 4,
            notes: [
                note(53, 0, 128, 0), note(64, 0, 92, 2), note(60, 66, 146, 1),
                note(67, 109, 192, 3), note(57, 148, 230, 0), note(62, 186, 265, 2),
                note(50, 216, 328, 0), note(69, 232, 308, 3), note(65, 282, 382, 1),
            ],
            tempos: [0: 500_000], meters: [0: Meter()], keys: [0: 0], markers: [], controls: [])
        let stage = Stage(width: 320, height: 160, divider: 0)
        var images = [RollStyle: CGImage]()
        var settings = Settings()
        settings.keys = .fit
        for style in RollStyle.allCases {
            settings.chooseStyle(style)
            images[style] = try renderer.still(stage: stage, song: song, time: 0.12, settings: settings, page: nil)
        }
        return images
    }
}
