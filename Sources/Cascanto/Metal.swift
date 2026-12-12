import MetalKit

struct GPUError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

@MainActor final class MetalStage {
    let device: MTLDevice
    let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let frame = Frame()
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
        pass: MTLRenderPassDescriptor, drawable: CAMetalDrawable? = nil
    ) -> MTLCommandBuffer? {
        guard slots.wait(timeout: .now()) == .success else { return nil }
        var uniforms = frame.make(stage: stage, song: song, time: time, settings: settings, page: page?.image)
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
}
