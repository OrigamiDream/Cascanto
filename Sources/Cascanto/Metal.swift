import MetalKit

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

    @discardableResult func draw(
        stage: Stage, song: Song, time: Double, settings: Settings, page: Page?,
        pass: MTLRenderPassDescriptor, drawable: CAMetalDrawable? = nil, sample: PlaybackSample? = nil
    ) -> MTLCommandBuffer? {
        guard slots.wait(timeout: .now()) == .success else { return nil }
        var uniforms = frame.make(
            stage: stage, song: song, time: time, settings: settings, page: page?.image, sample: sample)
        let count = frame.items.count * MemoryLayout<Instance>.stride
        if (buffers[cursor]?.length ?? 0) < count {
            buffers[cursor] = device.makeBuffer(length: max(65536, count * 2), options: .storageModeShared)
        }
        guard let buffer = buffers[cursor], let command = queue.makeCommandBuffer(),
            let enc = command.makeRenderCommandEncoder(descriptor: pass)
        else {
            slots.signal()
            return nil
        }
        cursor = (cursor + 1) % buffers.count
        frame.items.withUnsafeBytes { buffer.contents().copyMemory(from: $0.baseAddress!, byteCount: count) }
        enc.setRenderPipelineState(pipeline)
        enc.setVertexBuffer(buffer, offset: 0, index: 0)
        enc.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
        enc.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
        enc.setFragmentTexture(page?.texture ?? blank, index: 0)
        enc.setFragmentTexture(page?.masks ?? blank, index: 1)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: frame.items.count)
        enc.endEncoding()
        if let drawable { command.present(drawable) }
        command.addCompletedHandler { [slots] _ in slots.signal() }
        command.commit()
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

    func image(for url: URL) throws -> CGImage? {
        try Task.checkCancellation()
        let project = try Project.read(Data(contentsOf: url, options: .mappedIfSafe))
        guard !project.files.isEmpty, let renderer else { return nil }
        let song = try SongDecoder().decode(project.files[project.selected])
        let settings = project.settings
        let stage = Stage(width: 768, height: 432, divider: settings.divider)
        let first = song.notes.first
        let key = stage.key(song: song, tick: first?.tick ?? 0, options: settings.score)
        let page = try renderer.upload(Engraver().render(song: song, key: key))
        try Task.checkCancellation()
        return try renderer.still(stage: stage, song: song, time: first?.start ?? 0, settings: settings, page: page)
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
        let stage = Stage(width: 320, height: 161, divider: 0)
        let roll = CGRect(x: 0, y: stage.split, width: stage.width, height: stage.height - stage.split)
        var images = [RollStyle: CGImage]()
        var settings = Settings()
        settings.keys = .fit
        for style in RollStyle.allCases {
            settings.chooseStyle(style)
            let image = try renderer.still(stage: stage, song: song, time: 0.12, settings: settings, page: nil)
            images[style] = image?.cropping(to: roll)
        }
        return images
    }
}
