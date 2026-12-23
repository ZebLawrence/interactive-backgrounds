import AppKit
import Metal
import QuartzCore
import simd

/// What the scene wants drawn this frame (scene.js: render, and the passes three's renderer runs
/// for it): the cameras of every pass, and the numbers the post chain needs.
struct FramePlan {
    /// The picture's own camera and everything shared (`Frame` in the shaders).
    var main: FrameData
    /// The sun's shadow map: the same frame with the light's matrix, when it is to be redrawn.
    var sunShadow: FrameData?
    /// The house lights' maps to redraw: the slice of the array and its frame.
    var houseSlices: [(slice: Int, frame: FrameData)] = []
    /// One face of the chrome's cube map, when one is due.
    var chrome: (face: Int, frame: FrameData)?
    /// The land's mirror image for the sea, when it is due.
    var reflection: FrameData?
    var exposure: Float = 1
    var night: Float = 0
    /// The contact shadows (post.js: GTAO), which Low Power drops.
    var occlusion = false
}

/// A Metal-backed view that renders the scene only when asked (once per simulation step), so the
/// frame rate is under our control. Each frame: the sea's spectrum and the wake's trail (the scene's
/// own passes), the shadow maps (the sun's over the boat, one of the wheelhouse lights' in turn),
/// one face of the chrome's cube map, the land's mirror image, then the scene into a multisampled
/// HDR target; then the contact shadows, the guard, three.js's UnrealBloomPass (a bright pass and
/// five levels of separable blur), the camera's exposure, ACES tone mapping and sRGB encoding into
/// the window (post.js).
final class RenderView: NSView {
    private let gpu = GPU.shared
    private var metalLayer: CAMetalLayer { layer as! CAMetalLayer }

    /// 4 = 4x MSAA, 1 = none (Low Power).
    var sampleCount = 4 {
        didSet { if sampleCount != oldValue { targets = nil } }
    }

    private struct Targets {
        let width: Int, height: Int
        let msaa: MTLTexture?
        let scene: MTLTexture
        let depthMsaa: MTLTexture?
        /// The picture's depth, resolved: the contact shadows are worked out from it.
        let depth: MTLTexture
        let occlusion: MTLTexture
        let occlusionBlur: MTLTexture
        let bright: MTLTexture
        let horizontal: [MTLTexture]
        let vertical: [MTLTexture]
        let bloom: MTLTexture
    }

    private var targets: Targets?
    private let inFlight = DispatchSemaphore(value: FrameRing.count)
    private var slot = 0
    /// One ring of `Frame` buffers per pass a frame can hold: the picture, the sun's map, eight
    /// house maps, the cube face and the mirror image.
    private let rings = (0..<12).map { _ in FrameRing(length: FrameData.length) }
    private var pendingCapture: ((CGImage?) -> Void)?
    /// `--stats`: log the average GPU time per frame every few seconds.
    static let logStats = CommandLine.arguments.contains("--stats")
    static let showNaN = CommandLine.arguments.contains("--show-nan")
    private var statTime: Double = 0
    /// What the GPU spent on the last finished frame, in milliseconds: the governor's probe.
    private(set) var lastGpuMs: Double?
    private var statFrames = 0

    // The sun's shadow map (sky.js: 2048 over a 38 m box round the boat), the house lights' maps
    // (pilot.js: 1024 each, here the slices of one array), the room's cube map for the chrome
    // (pilot.js: 128 a side, mipmapped) and the land's mirror image (scene.js: 768 x 384).
    private lazy var sunShadow: MTLTexture = depthTexture(2048, 2048)
    private lazy var houseShadows: MTLTexture = makeHouseShadows()
    private lazy var chromeCube: MTLTexture = {
        let d = MTLTextureDescriptor.textureCubeDescriptor(pixelFormat: GPU.sceneFormat, size: 128, mipmapped: true)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .private
        return gpu.device.makeTexture(descriptor: d)!
    }()
    private lazy var chromeDepth: MTLTexture = depthTexture(128, 128)
    private var chromeFaces = 0
    private lazy var reflection: MTLTexture = gpu.target(GPU.sceneFormat, width: 768, height: 384)
    private lazy var reflectionDepth: MTLTexture = depthTexture(768, 384)
    private var sunShadowLive = false

    private func depthTexture(_ w: Int, _ h: Int) -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: GPU.depthFormat, width: w, height: h, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .private
        return gpu.device.makeTexture(descriptor: d)!
    }

    /// Eight 1024-pixel maps, every one cleared to "nothing in the way" so a slice not yet drawn shadows nothing.
    private func makeHouseShadows() -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: GPU.depthFormat, width: 1024, height: 1024, mipmapped: false)
        d.textureType = .type2DArray
        d.arrayLength = 8
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .private
        let t = gpu.device.makeTexture(descriptor: d)!
        if let cb = gpu.queue.makeCommandBuffer() {
            for slice in 0..<8 {
                let p = MTLRenderPassDescriptor()
                p.depthAttachment.texture = t
                p.depthAttachment.slice = slice
                p.depthAttachment.loadAction = .clear
                p.depthAttachment.storeAction = .store
                p.depthAttachment.clearDepth = 1
                cb.makeRenderCommandEncoder(descriptor: p)?.endEncoding()
            }
            cb.commit()
        }
        return t
    }

    private static let kernelSizes = [3, 5, 7, 9, 11]
    private static let weights: [[Float]] = kernelSizes.map { k in
        (0..<k).map { i in 0.39894 * exp(-0.5 * Float(i * i) / Float(k * k)) / Float(k) }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func makeBackingLayer() -> CALayer {
        let l = CAMetalLayer()
        l.device = gpu.device
        l.pixelFormat = GPU.drawableFormat
        l.framebufferOnly = true
        l.isOpaque = true
        l.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        return l
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateDrawableSize()
    }

    /// The governor's render scale (governor.js): the drawable is this fraction of the window's pixels.
    var renderScale: CGFloat = 1 {
        didSet { if renderScale != oldValue { updateDrawableSize() } }
    }

    private func updateDrawableSize() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = CGSize(width: max(1, (bounds.width * scale * renderScale).rounded()),
                                         height: max(1, (bounds.height * scale * renderScale).rounded()))
    }

    /// Read back the next presented frame (used by the `--snapshot` debug flag).
    func captureNextFrame(_ completion: @escaping (CGImage?) -> Void) {
        metalLayer.framebufferOnly = false
        pendingCapture = completion
    }

    // MARK: - Targets

    private func makeTargets(width w: Int, height h: Int) -> Targets {
        func texture(_ format: MTLPixelFormat, _ w: Int, _ h: Int, samples: Int = 1, memoryless: Bool = false) -> MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: max(1, w), height: max(1, h), mipmapped: false)
            // Memoryless (tile memory only) on Apple GPUs; Intel and AMD GPUs need real storage.
            let tileOnly = memoryless && gpu.device.supportsFamily(.apple4)
            d.usage = samples > 1 || tileOnly ? .renderTarget : [.renderTarget, .shaderRead]
            d.storageMode = tileOnly ? .memoryless : .private
            if samples > 1 {
                d.textureType = .type2DMultisample
                d.sampleCount = samples
            }
            return gpu.device.makeTexture(descriptor: d)!
        }
        // Bloom levels: half the resolution, then halving again for each of the five blurs.
        var sizes: [(Int, Int)] = []
        var rx = Int((Double(w) / 2).rounded()), ry = Int((Double(h) / 2).rounded())
        for _ in 0..<5 {
            sizes.append((rx, ry))
            rx = Int((Double(rx) / 2).rounded())
            ry = Int((Double(ry) / 2).rounded())
        }
        let msaa = sampleCount > 1
        return Targets(
            width: w, height: h,
            msaa: msaa ? texture(GPU.sceneFormat, w, h, samples: sampleCount, memoryless: true) : nil,
            scene: texture(GPU.sceneFormat, w, h),
            depthMsaa: msaa ? texture(GPU.depthFormat, w, h, samples: sampleCount, memoryless: true) : nil,
            depth: texture(GPU.depthFormat, w, h),
            // At half the picture's size: a contact shadow is a soft thing, and at full size the pass
            // cost as much as the rest of the wheelhouse together.
            occlusion: texture(.r8Unorm, (w + 1) / 2, (h + 1) / 2),
            occlusionBlur: texture(.r8Unorm, (w + 1) / 2, (h + 1) / 2),
            bright: texture(GPU.sceneFormat, sizes[0].0, sizes[0].1),
            horizontal: sizes.map { texture(GPU.sceneFormat, $0.0, $0.1) },
            vertical: sizes.map { texture(GPU.sceneFormat, $0.0, $0.1) },
            bloom: texture(GPU.sceneFormat, sizes[0].0, sizes[0].1)
        )
    }

    // MARK: - Frame

    func draw(scene: Trawler) {
        let size = metalLayer.drawableSize
        guard size.width > 0, size.height > 0 else { return }
        // Don't run more than `FrameRing.count` frames ahead of the GPU.
        guard inFlight.wait(timeout: .now() + 0.1) == .success else { return }
        guard let drawable = metalLayer.nextDrawable(), let cb = gpu.queue.makeCommandBuffer() else {
            inFlight.signal()
            return
        }
        let w = drawable.texture.width, h = drawable.texture.height
        encode(scene: scene, cb, output: drawable.texture)
        if let capture = pendingCapture {
            pendingCapture = nil
            encodeCapture(cb, drawable.texture, capture)
        }
        cb.addCompletedHandler { [inFlight, weak self] cb in
            inFlight.signal()
            let gpuTime = cb.gpuEndTime - cb.gpuStartTime
            DispatchQueue.main.async {
                guard let self else { return }
                self.lastGpuMs = gpuTime * 1000
                guard RenderView.logStats else { return }
                self.statTime += gpuTime
                self.statFrames += 1
                if self.statFrames == 180 {
                    print(String(format: "GPU %.2f ms/frame at %dx%d", self.statTime / 180 * 1000, w, h))
                    fflush(stdout)
                    self.statTime = 0
                    self.statFrames = 0
                }
            }
        }
        cb.present(drawable)
        cb.commit()
    }

    /// Render without a window (the display may be asleep): step nothing, draw one frame of `scene`
    /// into an offscreen texture and wait for it. Returns the image if `capture`, and the GPU time.
    func renderOffscreen(scene: Trawler, width w: Int, height h: Int, capture: Bool) -> (CGImage?, Double) {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: GPU.drawableFormat, width: w, height: h, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .private
        if offscreen?.width != w || offscreen?.height != h { offscreen = gpu.device.makeTexture(descriptor: d) }
        let out = offscreen!
        let cb = gpu.queue.makeCommandBuffer()!
        encode(scene: scene, cb, output: out)
        var image: CGImage?
        if capture { encodeCapture(cb, out) { image = $0 }; }
        cb.commit()
        cb.waitUntilCompleted()
        if capture {
            // The capture's completion hops to the main queue; let it run.
            let until = Date().addingTimeInterval(2)
            while image == nil && Date() < until { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        }
        return (image, cb.gpuEndTime - cb.gpuStartTime)
    }

    private var offscreen: MTLTexture?

    /// Every pass of a frame, into `output` (the window's drawable or an offscreen texture).
    private func encode(scene: Trawler, _ cb: MTLCommandBuffer, output: MTLTexture) {
        let w = output.width, h = output.height
        if targets?.width != w || targets?.height != h { targets = makeTargets(width: w, height: h) }
        let t = targets!
        slot = (slot + 1) % FrameRing.count
        let plan = scene.plan(width: w, height: h, msaa: sampleCount > 1)
        var ring = 0
        func buffer(_ data: FrameData) -> MTLBuffer {
            let b = rings[ring][slot]
            ring += 1
            data.write(to: b)
            return b
        }

        // The sea's spectrum, her trail on it and the land's height fields come first: everything reads them.
        scene.encodeSimulation(cb)

        func context(_ e: MTLRenderCommandEncoder, _ data: FrameData, _ pass: Pass, samples: Int = 1) -> DrawContext {
            let shadow = pass == .shadow
            var ctx = DrawContext(encoder: e, frame: buffer(data), data: data, samples: samples, slot: slot, pass: pass,
                                  skyLut: scene.sky.skyLut, transLut: scene.sky.transLut,
                                  sunShadow: shadow || !sunShadowLive ? gpu.blankDepth : sunShadow,
                                  houseShadows: shadow ? gpu.blankDepthArray : houseShadows,
                                  reflection: pass == .main || pass == .chrome ? reflection : gpu.blank,
                                  landNear: scene.landNear, landFar: scene.landFar, wakeTrail: scene.wakeTrail,
                                  chromeEnv: pass == .chrome || chromeFaces < 6 ? nil : chromeCube,
                                  frustum: Frustum(data.viewProj))
            ctx.mirrored = pass == .chrome
            return ctx
        }

        /// A depth-only pass into a shadow map.
        func shadowPass(_ map: MTLTexture, slice: Int = 0, _ data: FrameData) {
            let p = MTLRenderPassDescriptor()
            p.depthAttachment.texture = map
            p.depthAttachment.slice = slice
            p.depthAttachment.loadAction = .clear
            p.depthAttachment.storeAction = .store
            p.depthAttachment.clearDepth = 1
            guard let e = cb.makeRenderCommandEncoder(descriptor: p) else { return }
            e.setCullMode(.none)
            scene.draw(context(e, data, .shadow))
            e.endEncoding()
        }
        // The shadow maps the frame needs, drawn once, so every later pass finds them ready.
        if let sun = plan.sunShadow {
            shadowPass(sunShadow, sun)
            sunShadowLive = true
        } else if plan.main.sunDir.w < 0.5 {
            sunShadowLive = false
        }
        for (slice, frame) in plan.houseSlices where slice < 8 { shadowPass(houseShadows, slice: slice, frame) }

        /// A colour pass into `color` (resolving multisampling into `resolve` if given), with `depth`.
        func pass(_ color: MTLTexture, slice: Int = 0, resolve: MTLTexture? = nil, depth: MTLTexture, resolveDepth: MTLTexture? = nil,
                  storeDepth: Bool = false, clear: MTLClearColor, _ body: (MTLRenderCommandEncoder) -> Void) {
            let p = MTLRenderPassDescriptor()
            let c = p.colorAttachments[0]!
            c.texture = color
            c.slice = slice
            if let resolve {
                c.resolveTexture = resolve
                c.storeAction = .multisampleResolve
            } else {
                c.storeAction = .store
            }
            c.loadAction = .clear
            c.clearColor = clear
            p.depthAttachment.texture = depth
            p.depthAttachment.loadAction = .clear
            p.depthAttachment.clearDepth = 1
            if let resolveDepth {
                p.depthAttachment.resolveTexture = resolveDepth
                p.depthAttachment.storeAction = .multisampleResolve
                p.depthAttachment.depthResolveFilter = .sample0
            } else {
                p.depthAttachment.storeAction = storeDepth ? .store : .dontCare
            }
            if let e = cb.makeRenderCommandEncoder(descriptor: p) {
                e.setCullMode(.none)
                body(e)
                e.endEncoding()
            }
        }
        let black = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)

        // One face of the chrome's cube map (pilot.js: renderChromeEnvironment): the whole scene from
        // beside the wheel's hub, without the chrome itself, which cannot read the map it is drawn into.
        if let (face, frame) = plan.chrome {
            pass(chromeCube, slice: face, depth: chromeDepth, clear: black) { e in
                scene.draw(context(e, frame, .chrome))
            }
            if let blit = cb.makeBlitCommandEncoder() {
                blit.generateMipmaps(for: chromeCube)
                blit.endEncoding()
            }
            chromeFaces += 1
        }
        // The land in the water (scene.js: renderReflection): cleared to nothing, so the sea knows
        // where there is no land to reflect.
        if let frame = plan.reflection {
            pass(reflection, depth: reflectionDepth, clear: MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)) { e in
                scene.draw(context(e, frame, .reflection))
            }
        }
        // The picture, multisampled and resolved into an HDR texture.
        let wantDepth = plan.occlusion
        pass(t.msaa ?? t.scene, resolve: t.msaa == nil ? nil : t.scene, depth: t.depthMsaa ?? t.depth,
             resolveDepth: wantDepth && t.depthMsaa != nil ? t.depth : nil, storeDepth: wantDepth && t.depthMsaa == nil, clear: black) { e in
            scene.draw(context(e, plan.main, .main, samples: sampleCount))
        }

        // The contact shadows, from the picture's own depth (post.js: GTAO), then a blur that keeps to its surface.
        if plan.occlusion {
            let ow = Float(t.occlusion.width), oh = Float(t.occlusion.height)
            var p = (plan.main.proj, plan.main.invProj, V4(ow, oh, 0, 0), V4(Float(w), Float(h), 0, 0))
            let length = MemoryLayout<(simd_float4x4, simd_float4x4, V4, V4)>.stride
            post(cb, into: t.occlusion, "occlusionFragment", format: .r8Unorm) { e in
                e.setFragmentSamplerState(gpu.nearestSampler, index: 0)
                e.setFragmentTexture(t.depth, index: 0)
                e.setFragmentBytes(&p, length: length, index: 0)
            }
            for (src, dst, dir) in [(t.occlusion, t.occlusionBlur, V2(1, 0)), (t.occlusionBlur, t.occlusion, V2(0, 1))] {
                p.2 = V4(ow, oh, dir.x, dir.y)
                post(cb, into: dst, "occlusionBlurFragment", format: .r8Unorm) { e in
                    e.setFragmentSamplerState(gpu.nearestSampler, index: 0)
                    e.setFragmentTexture(t.depth, index: 0)
                    e.setFragmentTexture(src, index: 1)
                    e.setFragmentBytes(&p, length: length, index: 0)
                }
            }
        }

        // The guard's ceiling (post.js: setExposure): sixteen times whatever the camera is calling white.
        let ceiling = 16 / max(plan.exposure, 1e-3)
        // Bloom, between its day and night settings (post.js: setNight; night makes the lights glow).
        let night = plan.night
        let strength = lerp(Float(0.30), 0.75, night), radius = lerp(Float(0.34), 0.5, night), threshold = lerp(Float(1.45), 0.35, night)
        // Keep what's bright, blur it at five scales, and weight the levels together.
        var high = V4(threshold, ceiling, 1 / Float(w), 1 / Float(h))
        post(cb, into: t.bright, "guardedHighPassFragment") { e in
            e.setFragmentTexture(t.scene, index: 0)
            e.setFragmentBytes(&high, length: 16, index: 0)
        }
        var input = t.bright
        for i in 0..<5 {
            let target = t.horizontal[i]
            let inv = V2(1 / Float(target.width), 1 / Float(target.height))
            let kernel = Float(RenderView.kernelSizes[i])
            var weights = RenderView.weights[i]
            for (dir, src, dst) in [(V2(1, 0), input, t.horizontal[i]), (V2(0, 1), t.horizontal[i], t.vertical[i])] {
                var params = V4(dir.x * inv.x, dir.y * inv.y, kernel, 0)
                post(cb, into: dst, "blurFragment") { e in
                    e.setFragmentTexture(src, index: 0)
                    e.setFragmentBytes(&params, length: 16, index: 0)
                    e.setFragmentBytes(&weights, length: weights.count * 4, index: 1)
                }
            }
            input = t.vertical[i]
        }
        let factors: [Float] = [1.0, 0.8, 0.6, 0.4, 0.2].map { f in lerp(f, 1.2 - f, radius) }
        var f0 = V4(factors[0], factors[1], factors[2], factors[3]), f1 = V4(factors[4], strength, 0, 0)
        post(cb, into: t.bloom, "bloomCompositeFragment") { e in
            for i in 0..<5 { e.setFragmentTexture(t.vertical[i], index: i) }
            e.setFragmentBytes(&f0, length: 16, index: 0)
            e.setFragmentBytes(&f1, length: 16, index: 1)
        }

        // Scene x occlusion + bloom, exposed and tone mapped into the window.
        post(cb, into: output, "guardedOutputFragment", format: GPU.drawableFormat) { e in
            e.setFragmentTexture(t.scene, index: 0)
            e.setFragmentTexture(t.bloom, index: 1)
            e.setFragmentTexture(plan.occlusion ? t.occlusion : gpu.white, index: 2)
            // `--show-nan`: paint invalid pixels magenta, to find where they come from.
            var p = V4(plan.exposure, ceiling, RenderView.showNaN ? 1 : 0, 0)
            e.setFragmentBytes(&p, length: 16, index: 0)
        }
    }

    /// A full-screen pass drawing `fragment` into `target`.
    private func post(_ cb: MTLCommandBuffer, into target: MTLTexture, _ fragment: String,
                      format: MTLPixelFormat = GPU.sceneFormat, _ bind: (MTLRenderCommandEncoder) -> Void) {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let e = cb.makeRenderCommandEncoder(descriptor: pass) else { return }
        e.setRenderPipelineState(gpu.pipeline("postVertex", fragment, color: format, depth: false))
        e.setFragmentSamplerState(gpu.postSampler, index: 0)
        bind(e)
        e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        e.endEncoding()
    }

    private func encodeCapture(_ cb: MTLCommandBuffer, _ tex: MTLTexture, _ capture: @escaping (CGImage?) -> Void) {
        let w = tex.width, h = tex.height, bytesPerRow = w * 4
        guard let buffer = gpu.device.makeBuffer(length: bytesPerRow * h, options: .storageModeShared),
              let blit = cb.makeBlitCommandEncoder() else { capture(nil); return }
        blit.copy(from: tex, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                  sourceSize: MTLSize(width: w, height: h, depth: 1), to: buffer,
                  destinationOffset: 0, destinationBytesPerRow: bytesPerRow, destinationBytesPerImage: bytesPerRow * h)
        blit.endEncoding()
        cb.addCompletedHandler { _ in
            let data = Data(bytes: buffer.contents(), count: bytesPerRow * h)
            let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info,
                                provider: CGDataProvider(data: data as CFData)!, decode: nil,
                                shouldInterpolate: false, intent: .defaultIntent)
            DispatchQueue.main.async { capture(image) }
        }
    }
}

// MARK: - Shaders

extension Shaders {
    /// The post chain's own passes (post.js). The web version runs the guard as a pass of its own
    /// between the scene and the bloom; here it is a function both of its readers call on what they
    /// read, which is the same arithmetic without a full-screen copy of a half-float target.
    static let extra = """

    // MARK: - Post (post.js): the guard, folded into its two readers, and the contact shadows

    /// post.js: GuardShader. Non-finite channels become zero and the radiance is ceilinged.
    inline float3 guardColor(float3 c, float ceiling) {
        bool3 ok = abs(c) <= float3(3.0e38);
        c = float3(ok.x ? c.x : 0.0, ok.y ? c.y : 0.0, ok.z ? c.z : 0.0);
        float m = max(c.r, max(c.g, c.b));
        c *= m > ceiling ? ceiling / m : 1.0;
        return max(c, float3(0.0));
    }

    /// The bright pass (three's LuminosityHighPassShader) over the guarded scene. The target is half
    /// the scene's size, so a bilinear read is the mean of four texels: taken one at a time here, so
    /// each is guarded before it is averaged. P: x = threshold, y = ceiling, zw = the scene's texel.
    fragment float4 guardedHighPassFragment(PostOut in [[stage_in]], texture2d<float> src [[texture(0)]], sampler s [[sampler(0)]],
                                            constant float4& P [[buffer(0)]]) {
        float2 o = P.zw * 0.5;
        float3 c = guardColor(src.sample(s, in.uv + float2(-o.x, -o.y)).rgb, P.y)
                 + guardColor(src.sample(s, in.uv + float2(o.x, -o.y)).rgb, P.y)
                 + guardColor(src.sample(s, in.uv + float2(-o.x, o.y)).rgb, P.y)
                 + guardColor(src.sample(s, in.uv + float2(o.x, o.y)).rgb, P.y);
        c *= 0.25;
        float v = dot(c, float3(0.299, 0.587, 0.114));
        float a = smoothstep(P.x, P.x + 0.01, v);
        return mix(float4(0.0), float4(c, 1.0), a);
    }

    /// Scene (guarded, under its contact shadows) + bloom, then the camera's exposure, ACES and sRGB:
    /// three's OutputPass. P: x = exposure, y = the guard's ceiling, z = 1 to paint non-finite pixels magenta.
    fragment float4 guardedOutputFragment(PostOut in [[stage_in]], sampler s [[sampler(0)]],
                                          texture2d<float> scene [[texture(0)]], texture2d<float> bloom [[texture(1)]],
                                          texture2d<float> occlusion [[texture(2)]], constant float4& P [[buffer(0)]]) {
        float3 raw = scene.sample(s, in.uv).rgb;
        if (P.z > 0.5 && !all(abs(raw) <= float3(3.0e38))) return float4(1.0, 0.0, 1.0, 1.0);
        float3 c = guardColor(raw * occlusion.sample(s, in.uv).r, P.y);
        float4 b = bloom.sample(s, in.uv);
        c += b.rgb * b.a;
        c = max(c, 0.0) * P.x;
        return float4(linearToSRGB(acesFilmic(c)), 1.0);
    }

    struct OcclusionParams { float4x4 proj; float4x4 invProj; float4 size; float4 full; };

    /// The view-space position behind a pixel, from the picture's depth.
    inline float3 occlusionView(constant OcclusionParams& P, depth2d<float> depth, sampler s, float2 uv) {
        // The position is rebuilt at the centre of the depth texel actually read, not at the point
        // asked for: half a texel of sideways error on a surface seen edge-on (the sea, the sole) is
        // a large error in depth, and it comes out as a weave of false shadow.
        uv = (floor(uv * P.full.xy) + 0.5) / P.full.xy;
        float d = depth.sample(s, uv);
        // The perspective matrix undone by hand (it is ours: Math.swift), which is a divide and two
        // multiplies where the inverse matrix was sixteen.
        float z = -P.proj[3][2] / (d + P.proj[2][2]);
        return float3((uv.x * 2.0 - 1.0) * -z / P.proj[0][0], (1.0 - uv.y * 2.0) * -z / P.proj[1][1], z);
    }

    /// Ground-truth ambient occlusion in screen space, after three's GTAOPass as post.js sets it up:
    /// a world-space radius of 0.30 m, twelve samples (two slices of three steps a side), distance
    /// exponent 1.2, thickness 1, scale 2.4, distance fall-off 1; normals rebuilt from the depth.
    /// For each slice through the view vector the two horizons are found by marching the depth, and
    /// the visible arc is integrated against the projected normal (Jimenez et al. 2016).
    fragment float4 occlusionFragment(PostOut in [[stage_in]], depth2d<float> depth [[texture(0)]], sampler s [[sampler(0)]],
                                      constant OcclusionParams& P [[buffer(0)]]) {
        const float RADIUS = 0.30, EXPONENT = 1.2, THICKNESS = 1.0, SCALE = 2.4, FALLOFF = 1.0;
        const int SLICES = 2, STEPS = 3;
        // A half-size pixel's centre is the corner of four depth texels: step just inside one of them,
        // so the pixel and its neighbours never land on the same texel by rounding.
        float2 uv0 = in.uv + 0.25 / P.full.xy;
        float d0 = depth.sample(s, uv0);
        if (d0 >= 1.0) return float4(1.0);
        float3 p = occlusionView(P, depth, s, uv0);
        // Past a couple of tens of metres a quarter-metre radius is a pixel or two: the sea and the
        // land occlude nothing (post.js), so do not pay for them.
        float range = 1.0 - sstep(14.0, 22.0, -p.z);
        if (range <= 0.0) return float4(1.0);
        float2 px = 1.0 / P.full.xy;
        // The normal from the depth: the shorter of the two differences each way, so an edge does not smear it.
        float3 pr = occlusionView(P, depth, s, uv0 + float2(px.x, 0.0)), pl = occlusionView(P, depth, s, uv0 - float2(px.x, 0.0));
        float3 pd = occlusionView(P, depth, s, uv0 + float2(0.0, px.y)), pu = occlusionView(P, depth, s, uv0 - float2(0.0, px.y));
        float3 dx = abs(pr.z - p.z) < abs(p.z - pl.z) ? pr - p : p - pl;
        float3 dy = abs(pu.z - p.z) < abs(p.z - pd.z) ? pu - p : p - pd;
        float3 n = normalize(cross(dx, dy));
        float3 v = normalize(-p);
        // The radius on the screen, in uv.
        float2 scale = float2(P.proj[0][0], P.proj[1][1]) * 0.5 * RADIUS / max(-p.z, 1e-3);
        float noise = fract(52.9829189 * fract(dot(in.position.xy, float2(0.06711056, 0.00583715))));
        float noise2 = fract(noise * 7.31 + 0.37);
        float ao = 0.0;
        for (int i = 0; i < SLICES; i++) {
            float phi = (float(i) + noise) / float(SLICES) * 3.14159265;
            float2 dir = float2(cos(phi), sin(phi));
            float3 sliceDir = float3(dir, 0.0);
            // The slice's plane, and the normal projected into it.
            float3 axis = normalize(cross(sliceDir, v));
            float3 tangent = cross(v, axis);
            float3 np = n - axis * dot(n, axis);
            float npl = length(np);
            if (npl < 1e-4) continue;
            float gamma = sign(dot(np, tangent)) * acos(clamp(dot(np, v) / npl, -1.0, 1.0));
            float2 horizon = float2(-1.0);
            for (int side = 0; side < 2; side++) {
                float sgn = side == 0 ? -1.0 : 1.0;
                for (int j = 0; j < STEPS; j++) {
                    float f = pow((float(j) + noise2) / float(STEPS), EXPONENT);
                    float2 uv = uv0 + sgn * float2(dir.x, -dir.y) * scale * f;
                    if (uv.x < 0.0 || uv.y < 0.0 || uv.x > 1.0 || uv.y > 1.0) break;
                    float3 q = occlusionView(P, depth, s, uv) - p;
                    float len = length(q);
                    if (len < 1e-5) continue;
                    float c = dot(q / len, v);
                    // Something well behind the surface is a thing in front of it, not a crease in it.
                    c = mix(c, -1.0, clamp((len - RADIUS * THICKNESS) / (RADIUS * FALLOFF), 0.0, 1.0));
                    if (side == 0) horizon.x = max(horizon.x, c); else horizon.y = max(horizon.y, c);
                }
            }
            // Clamp the horizons to the hemisphere about the projected normal, then integrate the arc.
            float h0 = gamma + max(-acos(clamp(horizon.x, -1.0, 1.0)) - gamma, -1.5707963);
            float h1 = gamma + min(acos(clamp(horizon.y, -1.0, 1.0)) - gamma, 1.5707963);
            float sg = sin(gamma), cg = cos(gamma);
            ao += npl * 0.25 * ((cg + 2.0 * h0 * sg - cos(2.0 * h0 - gamma)) + (cg + 2.0 * h1 * sg - cos(2.0 * h1 - gamma)));
        }
        ao = clamp(ao / float(SLICES), 0.0, 1.0);
        return float4(mix(1.0, pow(ao, SCALE), range));
    }

    /// One direction of the occlusion's blur, weighted by depth so a contact shadow stays on its own
    /// surface (the part three's Poisson denoise plays). size.zw = the direction.
    fragment float4 occlusionBlurFragment(PostOut in [[stage_in]], depth2d<float> depth [[texture(0)]],
                                          texture2d<float> ao [[texture(1)]], sampler s [[sampler(0)]],
                                          constant OcclusionParams& P [[buffer(0)]]) {
        float2 px = P.size.zw / P.size.xy;
        float2 inside = 0.25 / P.full.xy;
        float z0 = occlusionView(P, depth, s, in.uv + inside).z;
        float sum = ao.sample(s, in.uv).r, wsum = 1.0;
        for (int i = 1; i <= 3; i++) {
            for (int side = -1; side <= 1; side += 2) {
                float2 uv = in.uv + px * float(i * side);
                float z = occlusionView(P, depth, s, uv + inside).z;
                float w = exp(-0.22 * float(i * i)) * step(abs(z - z0), 0.02 * max(-z0, 0.2) + 0.01);
                sum += ao.sample(s, uv).r * w;
                wsum += w;
            }
        }
        return float4(sum / wsum);
    }
    """
}
