import CoreGraphics
import Foundation
import ImageIO
import Metal

/// The Metal device, the compiled shaders and everything shared by every window: pipeline
/// states (cached by configuration), depth states, samplers, and texture uploads.
final class GPU {
    static let shared = GPU()

    let device: MTLDevice
    let queue: MTLCommandQueue
    let library: MTLLibrary

    /// Colour and depth formats of the scene pass (HDR, before bloom and tone mapping).
    static let sceneFormat: MTLPixelFormat = .rgba16Float
    static let depthFormat: MTLPixelFormat = .depth32Float
    /// The window's drawable; the output pass writes sRGB-encoded values into it.
    static let drawableFormat: MTLPixelFormat = .bgra8Unorm

    /// `alpha` is three's NormalBlending, `additive` its AdditiveBlending (source alpha, one), `add` a
    /// plain sum, `premultiplied` one / one-minus-source-alpha.
    enum Blend: String { case opaque, alpha, additive, add, premultiplied }

    let depthWrite: MTLDepthStencilState
    let depthTest: MTLDepthStencilState
    let depthNone: MTLDepthStencilState
    /// Passes at the far plane (the sky, the stars): less-or-equal, no write.
    let depthTestEqual: MTLDepthStencilState

    let repeatSampler: MTLSamplerState
    let clampSampler: MTLSamplerState
    /// Wraps horizontally, clamps vertically (the equirectangular Milky Way).
    let skySampler: MTLSamplerState
    /// Bilinear, no mipmaps, clamped: the post-processing passes and the atmosphere's tables.
    let postSampler: MTLSamplerState
    var lutSampler: MTLSamplerState { postSampler }
    /// Bilinear, no mipmaps, repeating: the wave cascades' displacement.
    let repeatLinearSampler: MTLSamplerState
    /// Nearest, clamped: exact texel reads (the butterfly table, the bakes).
    let nearestSampler: MTLSamplerState
    /// Compares a depth against a shadow map, filtered (lit where the depth is nearer).
    let shadowSampler: MTLSamplerState

    private var pipelines: [String: MTLRenderPipelineState] = [:]
    private var computePipelines: [String: MTLComputePipelineState] = [:]

    private init() {
        let dev = MTLCreateSystemDefaultDevice()!
        device = dev
        queue = dev.makeCommandQueue()!
        do {
            let options = MTLCompileOptions()
            // The atmosphere works at 6,360 km with differences of metres: no fast-math reassociation.
            // (It also keeps the guard pass's NaN test meaning what it says.)
            if #available(macOS 15.0, *) { options.mathMode = .safe } else { options.fastMathEnabled = false }
            library = try device.makeLibrary(source: Shaders.source, options: options)
        } catch {
            fatalError("Trawler: shader compile failed: \(error)")
        }

        func depth(write: Bool, compare: MTLCompareFunction) -> MTLDepthStencilState {
            let d = MTLDepthStencilDescriptor()
            d.isDepthWriteEnabled = write
            d.depthCompareFunction = compare
            return dev.makeDepthStencilState(descriptor: d)!
        }
        depthWrite = depth(write: true, compare: .less)
        depthTest = depth(write: false, compare: .less)
        depthNone = depth(write: false, compare: .always)
        depthTestEqual = depth(write: false, compare: .lessEqual)

        func sampler(_ s: MTLSamplerAddressMode, _ t: MTLSamplerAddressMode, mips: Bool, aniso: Int, nearest: Bool = false) -> MTLSamplerState {
            let d = MTLSamplerDescriptor()
            d.minFilter = nearest ? .nearest : .linear
            d.magFilter = nearest ? .nearest : .linear
            d.mipFilter = mips ? .linear : .notMipmapped
            d.sAddressMode = s
            d.tAddressMode = t
            d.rAddressMode = .clampToEdge
            d.maxAnisotropy = aniso
            return dev.makeSamplerState(descriptor: d)!
        }
        repeatSampler = sampler(.repeat, .repeat, mips: true, aniso: 8)
        clampSampler = sampler(.clampToEdge, .clampToEdge, mips: true, aniso: 8)
        skySampler = sampler(.repeat, .clampToEdge, mips: true, aniso: 8)
        postSampler = sampler(.clampToEdge, .clampToEdge, mips: false, aniso: 1)
        repeatLinearSampler = sampler(.repeat, .repeat, mips: false, aniso: 1)
        nearestSampler = sampler(.clampToEdge, .clampToEdge, mips: false, aniso: 1, nearest: true)
        let sd = MTLSamplerDescriptor()
        sd.minFilter = .linear
        sd.magFilter = .linear
        sd.sAddressMode = .clampToEdge
        sd.tAddressMode = .clampToEdge
        sd.compareFunction = .lessEqual
        shadowSampler = dev.makeSamplerState(descriptor: sd)!
    }

    // MARK: - Pipelines

    /// A render pipeline for the named shader functions. Scene pipelines (`depth: true`) draw into
    /// the HDR target (multisampled in the main pass); post and bake pipelines into `colors` with no depth.
    func pipeline(_ vertex: String, _ fragment: String, blend: Blend = .opaque, samples: Int = 1,
                  color: MTLPixelFormat = GPU.sceneFormat, colors: [MTLPixelFormat]? = nil, depth: Bool = true,
                  alphaToCoverage: Bool = false) -> MTLRenderPipelineState {
        let formats = colors ?? [color]
        let key = "\(vertex)|\(fragment)|\(blend)|\(samples)|\(formats.map(\.rawValue))|\(depth)|\(alphaToCoverage)"
        if let p = pipelines[key] { return p }
        let d = MTLRenderPipelineDescriptor()
        guard let vf = library.makeFunction(name: vertex), let ff = library.makeFunction(name: fragment) else {
            fatalError("Trawler: no shader function \(vertex) / \(fragment)")
        }
        d.vertexFunction = vf
        d.fragmentFunction = ff
        d.rasterSampleCount = samples
        // three's alphaToCoverage: the alpha becomes the fraction of samples covered. Without
        // multisampling it is a plain cut at one half.
        d.isAlphaToCoverageEnabled = alphaToCoverage && samples > 1
        for (i, format) in formats.enumerated() {
            let c = d.colorAttachments[i]!
            c.pixelFormat = format
            switch blend {
            case .opaque:
                c.isBlendingEnabled = false
            case .alpha:
                c.isBlendingEnabled = true
                c.sourceRGBBlendFactor = .sourceAlpha
                c.destinationRGBBlendFactor = .oneMinusSourceAlpha
                c.sourceAlphaBlendFactor = .one
                c.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            case .additive:
                c.isBlendingEnabled = true
                c.sourceRGBBlendFactor = .sourceAlpha
                c.destinationRGBBlendFactor = .one
                c.sourceAlphaBlendFactor = .zero
                c.destinationAlphaBlendFactor = .one
            case .add:
                c.isBlendingEnabled = true
                c.sourceRGBBlendFactor = .one
                c.destinationRGBBlendFactor = .one
                c.sourceAlphaBlendFactor = .zero
                c.destinationAlphaBlendFactor = .one
            case .premultiplied:
                c.isBlendingEnabled = true
                c.sourceRGBBlendFactor = .one
                c.destinationRGBBlendFactor = .oneMinusSourceAlpha
                c.sourceAlphaBlendFactor = .one
                c.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            }
        }
        if depth { d.depthAttachmentPixelFormat = GPU.depthFormat }
        do {
            let p = try device.makeRenderPipelineState(descriptor: d)
            pipelines[key] = p
            return p
        } catch {
            fatalError("Trawler: pipeline \(key) failed: \(error)")
        }
    }

    /// A depth-only pipeline for the lights' shadow passes; `fragment` may discard cut-outs.
    func shadowPipeline(_ vertex: String, fragment: String? = nil) -> MTLRenderPipelineState {
        let key = "shadow|\(vertex)|\(fragment ?? "")"
        if let p = pipelines[key] { return p }
        let d = MTLRenderPipelineDescriptor()
        guard let vf = library.makeFunction(name: vertex) else { fatalError("Trawler: no shader function \(vertex)") }
        d.vertexFunction = vf
        if let fragment, !fragment.isEmpty { d.fragmentFunction = library.makeFunction(name: fragment) }
        d.depthAttachmentPixelFormat = GPU.depthFormat
        do {
            let p = try device.makeRenderPipelineState(descriptor: d)
            pipelines[key] = p
            return p
        } catch {
            fatalError("Trawler: pipeline \(key) failed: \(error)")
        }
    }

    /// A compute pipeline for the named kernel (the wave simulation).
    func computePipeline(_ name: String) -> MTLComputePipelineState {
        let key = "compute|\(name)"
        if let p = computePipelines[key] { return p }
        do {
            guard let f = library.makeFunction(name: name) else { fatalError("Trawler: no kernel \(name)") }
            let p = try device.makeComputePipelineState(function: f)
            computePipelines[key] = p
            return p
        } catch {
            fatalError("Trawler: compute pipeline \(name) failed: \(error)")
        }
    }

    // MARK: - Buffers

    func buffer<T>(_ array: [T]) -> MTLBuffer {
        array.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress ?? UnsafeRawPointer(bitPattern: 16)!, length: max($0.count, 16), options: .storageModeShared)! }
    }

    func buffer(length: Int) -> MTLBuffer {
        device.makeBuffer(length: max(length, 16), options: .storageModeShared)!
    }

    // MARK: - Textures

    /// Upload a colour canvas. Core Graphics stores premultiplied alpha; textures with
    /// transparency are un-premultiplied first, as browsers upload canvases to WebGL.
    func texture(_ canvas: Canvas, srgb: Bool, mipmaps: Bool = true) -> MTLTexture {
        let w = canvas.width, h = canvas.height
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: srgb ? .rgba8Unorm_srgb : .rgba8Unorm,
                                                         width: w, height: h, mipmapped: mipmaps)
        d.usage = .shaderRead
        return unpremultiplied(canvas.data, w * h * 4).withUnsafeBytes { upload(d, $0.baseAddress!, bytesPerRow: w * 4, mipmaps: mipmaps) }
    }

    private func unpremultiplied(_ src: UnsafeMutablePointer<UInt8>, _ count: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        for i in stride(from: 0, to: count, by: 4) {
            let a = src[i + 3]
            if a == 255 || a == 0 {
                bytes[i] = src[i]; bytes[i + 1] = src[i + 1]; bytes[i + 2] = src[i + 2]
            } else {
                let k = 255.0 / Double(a)
                bytes[i] = UInt8(min(255, Double(src[i]) * k))
                bytes[i + 1] = UInt8(min(255, Double(src[i + 1]) * k))
                bytes[i + 2] = UInt8(min(255, Double(src[i + 2]) * k))
            }
            bytes[i + 3] = a
        }
        return bytes
    }

    /// A texture a canvas is redrawn into now and then (the instrument screens): shared storage,
    /// mipmapped, refreshed with `update(_:from:)`.
    func dynamicTexture(width w: Int, height h: Int, srgb: Bool = true, mipmaps: Bool = true) -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: srgb ? .rgba8Unorm_srgb : .rgba8Unorm, width: w, height: h, mipmapped: mipmaps)
        d.usage = .shaderRead
        d.storageMode = .shared
        return device.makeTexture(descriptor: d)!
    }

    /// Copy an opaque canvas into a dynamic texture and rebuild its mipmaps (three's `needsUpdate`).
    func update(_ t: MTLTexture, from canvas: Canvas) {
        t.replace(region: MTLRegionMake2D(0, 0, canvas.width, canvas.height), mipmapLevel: 0, withBytes: canvas.data, bytesPerRow: canvas.width * 4)
        if t.mipmapLevelCount > 1 { generateMipmaps(t, wait: false) }
    }

    /// Upload a grey canvas as a single-channel mask (coverage), mipmapped.
    func mask(_ canvas: Canvas) -> MTLTexture {
        let w = canvas.width, h = canvas.height
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: w, height: h, mipmapped: true)
        d.usage = .shaderRead
        return upload(d, canvas.data, bytesPerRow: w, mipmaps: true)
    }

    /// Copy pixels into a GPU-private texture (laid out for fast sampling, unlike a shared one),
    /// then build its mipmaps.
    private func upload(_ d: MTLTextureDescriptor, _ bytes: UnsafeRawPointer, bytesPerRow: Int, mipmaps: Bool) -> MTLTexture {
        d.storageMode = .private
        let t = device.makeTexture(descriptor: d)!
        let staging = device.makeBuffer(bytes: bytes, length: bytesPerRow * d.height, options: .storageModeShared)!
        let cb = queue.makeCommandBuffer()!
        let blit = cb.makeBlitCommandEncoder()!
        blit.copy(from: staging, sourceOffset: 0, sourceBytesPerRow: bytesPerRow, sourceBytesPerImage: bytesPerRow * d.height,
                  sourceSize: MTLSize(width: d.width, height: d.height, depth: 1), to: t, destinationSlice: 0,
                  destinationLevel: 0, destinationOrigin: MTLOrigin())
        if mipmaps && d.mipmapLevelCount > 1 { blit.generateMipmaps(for: t) }
        blit.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        return t
    }

    /// Upload raw pixels as a data texture (the web version's `DataTexture`, flipY off): row 0 of
    /// `bytes` is texture row 0. `channels` 1 (r8), 2 (rg8) or 4 (rgba8).
    func data(_ bytes: [UInt8], width w: Int, height h: Int, channels: Int = 4, srgb: Bool = false, mipmaps: Bool = true) -> MTLTexture {
        let format: MTLPixelFormat = channels == 1 ? .r8Unorm : channels == 2 ? .rg8Unorm : (srgb ? .rgba8Unorm_srgb : .rgba8Unorm)
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h, mipmapped: mipmaps)
        d.usage = .shaderRead
        return bytes.withUnsafeBytes { upload(d, $0.baseAddress!, bytesPerRow: w * channels, mipmaps: mipmaps) }
    }

    /// Upload floats as a data texture: `channels` 1 (r32Float), 2 (rg32Float) or 4 (rgba32Float).
    func dataFloat(_ values: [Float], width w: Int, height h: Int, channels: Int = 4) -> MTLTexture {
        let format: MTLPixelFormat = channels == 1 ? .r32Float : channels == 2 ? .rg32Float : .rgba32Float
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h, mipmapped: false)
        d.usage = .shaderRead
        return values.withUnsafeBytes { upload(d, $0.baseAddress!, bytesPerRow: w * channels * 4, mipmaps: false) }
    }

    /// A texture our own passes render or compute into.
    func target(_ format: MTLPixelFormat, width w: Int, height h: Int, mipmaps: Bool = false, write: Bool = false, shared: Bool = false) -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: max(1, w), height: max(1, h), mipmapped: mipmaps)
        d.usage = write ? [.renderTarget, .shaderRead, .shaderWrite] : [.renderTarget, .shaderRead]
        d.storageMode = shared ? .shared : .private
        return device.makeTexture(descriptor: d)!
    }

    /// Decode an image file (WebP, JPEG, PNG: whatever ImageIO reads) into RGBA8 with row 0 at the top,
    /// without colour management (a normal map is not a picture).
    static func decode(_ url: URL) -> (bytes: [UInt8], width: Int, height: Int)? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        let w = image.width, h = image.height
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        // Drawn in the image's own colour space when it is RGB, so the stored values come through as
        // they are; anything else (grey, indexed) is converted to sRGB.
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let opaque = image.alphaInfo == .none || image.alphaInfo == .noneSkipLast || image.alphaInfo == .noneSkipFirst
        let ok = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
                                      bitmapInfo: (opaque ? CGImageAlphaInfo.noneSkipLast : CGImageAlphaInfo.premultipliedLast).rawValue)
                ?? CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                             space: CGColorSpace(name: CGColorSpace.sRGB)!,
                             bitmapInfo: (opaque ? CGImageAlphaInfo.noneSkipLast : CGImageAlphaInfo.premultipliedLast).rawValue) else { return false }
            ctx.interpolationQuality = .none
            ctx.setBlendMode(.copy)
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        if opaque {
            for i in stride(from: 3, to: bytes.count, by: 4) { bytes[i] = 255 }
        } else {
            bytes = bytes.withUnsafeMutableBufferPointer { GPU.shared.unpremultiplied($0.baseAddress!, $0.count) }
        }
        return (bytes, w, h)
    }

    /// Load an image file as a mipmapped texture, row 0 at the top (sample at `tv(uv)` for a three.js
    /// texture with flipY, at `uv` for a glTF's).
    func load(_ url: URL, srgb: Bool) -> MTLTexture? {
        guard let image = GPU.decode(url) else { return nil }
        return data(image.bytes, width: image.width, height: image.height, channels: 4, srgb: srgb, mipmaps: true)
    }

    func generateMipmaps(_ t: MTLTexture, wait: Bool = true) {
        guard let cb = queue.makeCommandBuffer(), let blit = cb.makeBlitCommandEncoder() else { return }
        blit.generateMipmaps(for: t)
        blit.endEncoding()
        cb.commit()
        if wait { cb.waitUntilCompleted() }
    }

    /// A 1x1 depth texture cleared to the far plane, bound in place of a shadow map that isn't drawn
    /// (everything reads as lit).
    lazy var blankDepth: MTLTexture = clearedDepth(array: false)
    /// The same as a one-slice array, in place of the house lights' maps.
    lazy var blankDepthArray: MTLTexture = clearedDepth(array: true)

    private func clearedDepth(array: Bool) -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: GPU.depthFormat, width: 1, height: 1, mipmapped: false)
        if array { d.textureType = .type2DArray; d.arrayLength = 1 }
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .private
        let t = device.makeTexture(descriptor: d)!
        let pass = MTLRenderPassDescriptor()
        pass.depthAttachment.texture = t
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .store
        pass.depthAttachment.clearDepth = 1
        let cb = queue.makeCommandBuffer()!
        cb.makeRenderCommandEncoder(descriptor: pass)!.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        return t
    }

    /// A 1x1 transparent black texture, for parts whose real texture isn't ready.
    lazy var blank: MTLTexture = data([0, 0, 0, 0], width: 1, height: 1, mipmaps: false)
    /// A 1x1 white texture.
    lazy var white: MTLTexture = data([255, 255, 255, 255], width: 1, height: 1, mipmaps: false)

    /// A 1x1 black cube map, in place of the chrome's environment.
    lazy var blankCube: MTLTexture = {
        let d = MTLTextureDescriptor.textureCubeDescriptor(pixelFormat: .rgba8Unorm, size: 1, mipmapped: false)
        d.usage = .shaderRead
        let t = device.makeTexture(descriptor: d)!
        var px: [UInt8] = [0, 0, 0, 255]
        for face in 0..<6 {
            t.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, slice: face, withBytes: &px, bytesPerRow: 4, bytesPerImage: 4)
        }
        return t
    }()
}

/// A ring of per-frame buffers, so the CPU can write the next frame while the GPU still reads
/// the previous ones (frames in flight).
final class FrameRing {
    static let count = 3
    private let buffers: [MTLBuffer]

    init(length: Int) {
        buffers = (0..<FrameRing.count).map { _ in GPU.shared.buffer(length: length) }
    }

    subscript(slot: Int) -> MTLBuffer { buffers[slot] }
}

/// Where the files shared with the web version are: in the app bundle's Resources (build.sh copies
/// `trawler/html/assets` there), or - under `swift run`, or with `--assets <dir>` - in the repository.
enum Assets {
    /// The directory that holds `manifest.json`, `materials/`, `models/`, `satellite/` and the moon maps.
    static let root: URL? = {
        let fm = FileManager.default
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--assets"), i + 1 < args.count { return URL(fileURLWithPath: args[i + 1]) }
        if let r = Bundle.main.resourceURL?.appendingPathComponent("assets"), fm.fileExists(atPath: r.appendingPathComponent("manifest.json").path) { return r }
        // Sources/Trawler/GPU.swift -> trawler/html/assets is three levels up and across.
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../html/assets").standardized
        if fm.fileExists(atPath: repo.appendingPathComponent("manifest.json").path) { return repo }
        if let env = ProcessInfo.processInfo.environment["TRAWLER_ASSETS"] { return URL(fileURLWithPath: env) }
        NSLog("Trawler: the assets folder is missing; using stand-ins")
        return nil
    }()

    /// A file named as the manifest names it ("assets/materials/cherry/color.webp") or relative to the folder.
    static func url(_ path: String) -> URL? {
        guard let root else { return nil }
        let rel = path.hasPrefix("assets/") ? String(path.dropFirst(7)) : path
        let u = root.appendingPathComponent(rel)
        return FileManager.default.fileExists(atPath: u.path) ? u : nil
    }

    /// The shared night-sky files: in the bundle's Resources, or in the repository.
    static func sky(_ name: String, _ ext: String, repoPath: String) -> URL? {
        if let u = Bundle.main.url(forResource: name, withExtension: ext) { return u }
        let args = CommandLine.arguments
        var roots: [URL] = [URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../../").standardized]
        if let i = args.firstIndex(of: "--assets"), i + 1 < args.count {
            roots.append(URL(fileURLWithPath: args[i + 1]).appendingPathComponent("../../../").standardized)
        }
        for root in roots {
            let u = root.appendingPathComponent(repoPath)
            if FileManager.default.fileExists(atPath: u.path) { return u }
        }
        return nil
    }
}
