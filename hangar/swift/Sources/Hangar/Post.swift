import Metal
import simd

// Hangar — The frame's passes and the post stack at native resolution (post.js, and what three's renderer
// does around it): the lamps' and the sun's shadow maps, a room probe's cube, the slime's mirror, then the
// scene into a half-float target (4x MSAA, Low Power too), ground-contact AO (GTAO, off in Low Power), haze
// in the tall spaces, bloom on the emissives and the slime, then ACES tone mapping. No TAA and no upscaling:
// sharpness over frame rate (the frame rate governor gives instead).
//
//   scene ─► beauty (MSAA, depth resolved) ─► normals from depth ─► GTAO ─► denoise ─► haze + AO + NaN guard
//         ─► bloom ─► output (ACES, sRGB) ─► the window

enum POST {
    static let msaa = 4
    static let bloomStrength: Float = 0.35, bloomRadius: Float = 0.4, bloomThreshold: Float = 0.9
    // World-space AO: a 1 m reach finds the wall-floor creases, steps, props on floors and the door frames.
    // 8 samples and an 8-tap denoise: at 3840x2160 on the Mac (M4) 12/16 cost 23 ms, 8/8 16 ms, with no
    // visible noise at 8/8.
    static let aoRadius: Float = 1.0, aoDistanceExponent: Float = 1, aoThickness: Float = 1, aoScale: Float = 1.5
    static let aoIntensity: Float = 0.75
    // GTAOPass's own defaults for what the web version leaves alone.
    static let aoDistanceFallOff: Float = 1
    static let denoiseLumaPhi: Float = 10, denoiseDepthPhi: Float = 2, denoiseNormalPhi: Float = 3, denoiseRadius: Float = 8
    static let denoiseSamples = 8, denoiseRings = 2.0, denoiseRadiusExponent = 2.0
    static let hazeSigma: Float = 0.018 // per metre of fully hazy air
    static let hazeReach: Float = 36 // m of the view ray marched
    static let hazeColor = V3(0.05, 0.048, 0.044) // linear HDR: lamplit dust, faint against the lit walls
    static let hazeEmergency = V3(0.03, 0.004, 0.003) // the red light in the same dust
}

/// Every live light of a frame, gathered by the scene from the rig, the sky and the slime.
struct SceneLights {
    var ambient = V3.zero
    var sunDir = V3(0, 1, 0)
    var sunColor = V3.zero
    var sunOn = false
    var sunMatrix = matrix_identity_float4x4
    var sunBias: Float = 0
    var sunNormalBias: Float = 0
    var rects: [RectState] = []
    var spots: [SpotState] = []
    /// The slime's glows and the debug lamp: position, range, colour x candela, decay.
    var points: [(position: V3, range: Float, color: V3, decay: Float)] = []
}

/// A view to draw the world from (a cube face, the mirror, the camera).
struct PassView {
    var view: simd_float4x4
    var proj: simd_float4x4
    var position: V3
    var mirrored = false
    var clip = V4.zero
}

final class FrameRenderer {
    private let gpu = GPU.shared
    static let showNaN = CommandLine.arguments.contains("--show-nan")
    /// `--show ao|normals`: a buffer in place of the picture.
    static let showBuffer: Float = {
        guard let i = CommandLine.arguments.firstIndex(of: "--show"), i + 1 < CommandLine.arguments.count else { return 0 }
        return CommandLine.arguments[i + 1] == "ao" ? 1 : CommandLine.arguments[i + 1] == "normals" ? 2 : 0
    }()

    /// `--skip shadows,ao,mirror,beauty`: leave passes out, to see what each costs under `--bench`.
    static let skip: Set<String> = {
        guard let i = CommandLine.arguments.firstIndex(of: "--skip"), i + 1 < CommandLine.arguments.count else { return [] }
        return Set(CommandLine.arguments[i + 1].split(separator: ",").map(String.init))
    }()

    /// Low Power: no ambient occlusion (the scene asks the rig for 2 shadow casters itself).
    var lowPower = false { didSet { if lowPower != oldValue { targets = nil } } }

    private struct Targets {
        let width: Int, height: Int
        let msaa: MTLTexture
        let msaaDepth: MTLTexture
        let scene: MTLTexture
        let depth: MTLTexture
        let normals: MTLTexture?
        let ao: MTLTexture?
        let aoDenoised: MTLTexture?
        let hazed: MTLTexture
        let bright: MTLTexture
        let horizontal: [MTLTexture]
        let vertical: [MTLTexture]
        let bloom: MTLTexture
        var bytes: Int
    }

    private var targets: Targets?
    private(set) var slot = 0
    private static let frameStride = 512
    private static let framesPerSlot = 24
    private let frames = FrameRing(length: FrameRenderer.frameStride * FrameRenderer.framesPerSlot)
    private var frameIndex = 0
    private let lightsRing = FrameRing(length: 392 * 4)
    private let postRing = FrameRing(length: 80 * 4)
    private var lights: MTLBuffer
    private var time = 0.0
    private var sceneTime = 0.0
    private var emergency: Float = 0

    // Shadow maps.
    private let spotShadows: MTLTexture
    /// What each slice of the lamp shadow array was last drawn for (see renderSpotShadows).
    private var spotShadowKeys = [Int?](repeating: nil, count: SHADOW_CASTERS)
    private var sunShadow: MTLTexture?
    private var sunLive = false
    // The area lights' tables, the grime, the AO's noise tiles, the denoiser's taps.
    private let ltc1: MTLTexture
    private let ltc2: MTLTexture
    private let aoNoise: MTLTexture
    private let pdNoise: MTLTexture
    private let pdSamples: MTLBuffer
    private let blankProbes: MTLTexture
    /// The room probes, once the scene has them.
    var probes: ProbeMap?
    // The haze map (hazeplan.planHaze).
    private var hazeMap: MTLTexture?
    private var hazeRect = V4(0, 0, 1, 1)
    // The slime's mirror.
    private var mirrorColor: MTLTexture?
    private var mirrorDepth: MTLTexture?
    private(set) var mirror: MTLTexture?

    private static let kernelSizes = [3, 5, 7, 9, 11]
    private static let weights: [[Float]] = kernelSizes.map { k in
        (0..<k).map { i in 0.39894 * exp(-0.5 * Float(i * i) / Float(k * k)) / Float(k) }
    }

    init() {
        let device = GPU.shared.device
        lights = lightsRing[0]
        let d = MTLTextureDescriptor()
        d.textureType = .type2DArray
        d.pixelFormat = GPU.depthFormat
        d.width = LAMP_SHADOW_SIZE
        d.height = LAMP_SHADOW_SIZE
        d.arrayLength = SHADOW_CASTERS
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .private
        spotShadows = device.makeTexture(descriptor: d)!
        spotShadows.label = "lamp-shadows"

        // three's LTC tables (tools/ltc-tables.mjs): 64 x 64 RGBA float, table 1 then table 2.
        var tables = [Float](repeating: 0, count: 2 * 64 * 64 * 4)
        if let url = Assets.shared.dataURL("ltc.bin"), let data = try? Data(contentsOf: url), data.count == tables.count * 4 {
            tables.withUnsafeMutableBytes { data.copyBytes(to: $0) }
        } else {
            NSLog("Hangar: ltc.bin not found (run hangar/swift/tools/prepare-assets.sh): the strip lights are off")
        }
        ltc1 = GPU.shared.halfTexture(Array(tables[0..<(64 * 64 * 4)]), width: 64, height: 64, channels: 4)
        ltc2 = GPU.shared.halfTexture(Array(tables[(64 * 64 * 4)...]), width: 64, height: 64, channels: 4)

        aoNoise = GPU.shared.data(FrameRenderer.magicSquareNoise(5), width: 5, height: 5, mipmaps: false)
        // GTAOPass.generateNoise: 64 x 64 of simplex noise seeded from Math.random, used only to turn the
        // denoiser's taps per pixel. Any noise does; this one is the same on every launch.
        var noise = [UInt8](repeating: 0, count: 64 * 64 * 4)
        let rng = Rng(0x51ed)
        for i in noise.indices { noise[i] = UInt8(rng.next() * 255) }
        pdNoise = GPU.shared.data(noise, width: 64, height: 64, mipmaps: false)
        // PoissonDenoiseShader's generateDenoiseSamples(8, 2, 2).
        var taps: [V4] = []
        for i in 0..<POST.denoiseSamples {
            let angle = 2 * Double.pi * POST.denoiseRings * Double(i) / Double(POST.denoiseSamples)
            let radius = pow(Double(i) / Double(POST.denoiseSamples - 1), POST.denoiseRadiusExponent)
            taps.append(V4(Float(cos(angle)), Float(sin(angle)), Float(radius), 0))
        }
        pdSamples = GPU.shared.buffer(taps)
        blankProbes = ProbeMap.cubeArray(count: 1, size: 1, mips: 1)
    }

    /// GTAOShader's generateMagicSquareNoise(5): a 5 x 5 tile of directions, each of the 25 angles once.
    private static func magicSquareNoise(_ size: Int) -> [UInt8] {
        let n = size, count = n * n
        var square = [Int](repeating: 0, count: count)
        var i = n / 2, j = n - 1
        var num = 1
        while num <= count {
            if i == -1 && j == n {
                j = n - 2
                i = 0
            } else {
                if j == n { j = 0 }
                if i < 0 { i = n - 1 }
            }
            if square[i * n + j] != 0 {
                j -= 2
                i += 1
                continue
            } else {
                square[i * n + j] = num
                num += 1
            }
            j += 1
            i -= 1
        }
        var data = [UInt8](repeating: 0, count: count * 4)
        for k in 0..<count {
            let angle = 2 * Double.pi * Double(square[k]) / Double(count)
            data[k * 4] = UInt8((cos(angle) * 0.5 + 0.5) * 255)
            data[k * 4 + 1] = UInt8((sin(angle) * 0.5 + 0.5) * 255)
            data[k * 4 + 2] = 127
            data[k * 4 + 3] = 255
        }
        return data
    }

    /// The haze map from hazeplan.planHaze (tallness, floor height per 0.5 m cell).
    func setHazeMap(_ plan: HazeMap) {
        hazeMap = gpu.halfTexture(plan.data, width: plan.w, height: plan.h, channels: 2)
        hazeRect = V4(Float(plan.minX), Float(plan.minZ), Float(1 / plan.sizeX), Float(1 / plan.sizeZ))
    }

    // MARK: - Targets

    private func texture(_ format: MTLPixelFormat, _ w: Int, _ h: Int, samples: Int = 1, memoryless: Bool = false) -> MTLTexture {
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

    private func makeTargets(width w: Int, height h: Int) -> Targets {
        // Bloom levels: half the resolution, then halving again for each of the five blurs.
        var sizes: [(Int, Int)] = []
        var rx = Int((Double(w) / 2).rounded()), ry = Int((Double(h) / 2).rounded())
        for _ in 0..<5 {
            sizes.append((rx, ry))
            rx = Int((Double(rx) / 2).rounded())
            ry = Int((Double(ry) / 2).rounded())
        }
        let ao = !lowPower
        var bytes = w * h * 8 * 2 + w * h * 4 // scene, hazed, depth
        if ao { bytes += w * h * 4 + w * h * 2 * 2 }
        for s in sizes { bytes += s.0 * s.1 * 8 * 2 }
        bytes += sizes[0].0 * sizes[0].1 * 8 * 2
        if !gpu.device.supportsFamily(.apple4) { bytes += w * h * POST.msaa * 12 }
        return Targets(
            width: w, height: h,
            msaa: texture(GPU.sceneFormat, w, h, samples: POST.msaa, memoryless: true),
            msaaDepth: texture(GPU.depthFormat, w, h, samples: POST.msaa, memoryless: true),
            scene: texture(GPU.sceneFormat, w, h),
            depth: texture(GPU.depthFormat, w, h),
            normals: ao ? texture(.rgba8Unorm, w, h) : nil,
            ao: ao ? texture(.r16Float, w, h) : nil,
            aoDenoised: ao ? texture(.r16Float, w, h) : nil,
            hazed: texture(GPU.sceneFormat, w, h),
            bright: texture(GPU.sceneFormat, sizes[0].0, sizes[0].1),
            horizontal: sizes.map { texture(GPU.sceneFormat, $0.0, $0.1) },
            vertical: sizes.map { texture(GPU.sceneFormat, $0.0, $0.1) },
            bloom: texture(GPU.sceneFormat, sizes[0].0, sizes[0].1),
            bytes: bytes)
    }

    /// GPU bytes of the render targets, shadow maps, probes and mirror (for `--stats`).
    var targetBytes: Int {
        var b = targets?.bytes ?? 0
        b += LAMP_SHADOW_SIZE * LAMP_SHADOW_SIZE * 4 * SHADOW_CASTERS
        if let s = sunShadow { b += s.width * s.height * 4 }
        if let m = mirrorColor { b += m.width * m.height * 12 }
        b += probes?.bytes ?? 0
        return b
    }

    // MARK: - A frame

    private var shared: SharedTextures {
        SharedTextures(sunShadow: sunLive ? (sunShadow ?? gpu.blankDepth) : gpu.blankDepth, spotShadows: spotShadows,
                       probes: probes?.array ?? blankProbes, ltc1: ltc1, ltc2: ltc2, macro: Materials.macroTexture())
    }

    /// Start a frame: the lights every pass shares. `time` is the scene's clock, `emergency` eased 0..1.
    func begin(lights L: SceneLights, time: Double, emergency: Float) {
        slot = (slot + 1) % FrameRing.count
        frameIndex = 0
        sceneTime = time
        self.time = time.truncatingRemainder(dividingBy: timeWrap)
        self.emergency = emergency
        lights = lightsRing[slot]
        var u = UniformWriter()
        u.vec(L.ambient)
        u.vec(L.sunDir, L.sunOn ? 1 : 0)
        u.vec(L.sunColor)
        u.matrix(L.sunMatrix)
        u.vec(V4(L.sunNormalBias, L.sunBias, sunLive ? 1 : 0, 0))
        func padded<T>(_ a: [T], _ n: Int, _ blank: T) -> [T] { Array(a.prefix(n)) + [T](repeating: blank, count: max(0, n - a.count)) }
        let rects = padded(L.rects, 6, RectState())
        for r in rects { u.vec(r.color) }
        for r in rects { u.vec(r.position) }
        for r in rects { u.vec(r.halfWidth) }
        for r in rects { u.vec(r.halfHeight) }
        let spots = padded(L.spots, 10, SpotState())
        for s in spots { u.vec(s.position, s.range) }
        for s in spots { u.vec(s.direction, s.coneCos) }
        for s in spots { u.vec(s.color, s.penumbraCos) }
        for s in spots { u.vec(V4(Float(s.shadow), LightRig.shadowBias, LightRig.shadowNormalBias, 0)) }
        var matrices = [simd_float4x4](repeating: matrix_identity_float4x4, count: SHADOW_CASTERS)
        for s in spots where s.shadow >= 0 && s.shadow < SHADOW_CASTERS { matrices[s.shadow] = s.matrix }
        for m in matrices { u.matrix(m) }
        let points = padded(L.points, 4, (position: V3.zero, range: Float(0), color: V3.zero, decay: Float(2)))
        for p in points { u.vec(p.position, p.range) }
        for p in points { u.vec(p.color, p.decay) }
        u.vec(V4(PomSettings.fadeNear, PomSettings.fadeFar, PomSettings.enabled, PomSettings.macroAmount))
        u.vec(V4(Float(PROBE_MIPS - 1), probes == nil ? 0 : 1, 0, 0))
        u.copy(into: lights, expecting: 392)
    }

    /// Write one pass's camera into this frame's ring (or `into`, for passes beyond the ring) and return where.
    private func writeFrame(_ v: PassView, pass: Pass, size: V2, msaa: Bool, into buffer: MTLBuffer? = nil, at index: Int? = nil) -> (MTLBuffer, Int) {
        let buf = buffer ?? frames[slot]
        let i = index ?? frameIndex
        if buffer == nil {
            precondition(frameIndex < FrameRenderer.framesPerSlot, "Hangar: more passes in a frame than the frame ring holds")
            frameIndex += 1
        }
        let viewProj = v.proj * v.view
        var u = UniformWriter()
        u.matrix(viewProj)
        u.matrix(v.view)
        u.matrix(v.proj)
        u.matrix(viewProj.inverse)
        u.vec(v.position, v.mirrored ? -1 : 1)
        let code: Float = pass == .main ? 0 : pass == .probe ? 1 : pass == .mirror ? 2 : 3
        u.vec(V4(Float(time), code, emergency, Float(sceneTime)))
        u.vec(V4(size.x, size.y, size.y / 2 * v.proj.columns.1.y, msaa ? 1 : 0))
        u.vec(v.clip)
        let offset = i * FrameRenderer.frameStride
        u.copy(into: buf, offset: offset, expecting: 80)
        return (buf, offset)
    }

    private func context(_ enc: MTLRenderCommandEncoder, _ frame: (MTLBuffer, Int), _ v: PassView, pass: Pass, samples: Int) -> DrawContext {
        enc.setFrontFacing(.counterClockwise)
        var ctx = DrawContext(encoder: enc, frame: frame.0, frameOffset: frame.1, lights: lights, samples: samples, slot: slot, pass: pass, shared: shared)
        ctx.mirrored = v.mirrored
        ctx.cameraPosition = v.position
        ctx.frustum = Frustum(v.proj * v.view)
        ctx.bindCommon()
        return ctx
    }

    // MARK: - Shadow maps

    /// The shadow-casting lamps' maps: one slice each, drawn from the lamp straight down (three renders the
    /// back faces of front-sided materials into shadow maps; `DrawContext.cull` does the same).
    func renderSpotShadows(_ cb: MTLCommandBuffer, _ world: World, _ spots: [SpotState]) {
        if FrameRenderer.skip.contains("shadows") { return }
        for s in spots where s.shadow >= 0 && s.shadow < SHADOW_CASTERS && s.fixture != nil {
            // The web version redraws every map every frame. A lamp does not move, and what it lights rarely
            // does (a door, the lift, a model arriving), so here a slice is redrawn only when its lamp or
            // anything that casts a shadow within the lamp's range has changed.
            var h = Hasher()
            h.combine(s.fixture)
            for it in world.items where it.visible && it.castShadow && it.material.castShadow && it.layers.visible(in: .shadow) {
                let (c, r) = it.bounds
                if r > 0 && simd_distance(c, s.position) > r + s.range { continue }
                h.combine(ObjectIdentifier(it))
                h.combine(ObjectIdentifier(it.mesh.vertices))
                h.combine(it.material.map.map { ObjectIdentifier($0) })
                h.combine(it.instanceCount)
                h.combine(it.model.columns.0); h.combine(it.model.columns.1); h.combine(it.model.columns.2); h.combine(it.model.columns.3)
            }
            let key = h.finalize()
            if spotShadowKeys[s.shadow] == key { continue }
            spotShadowKeys[s.shadow] = key
            let v = PassView(view: matrix_identity_float4x4, proj: s.matrix, position: s.position)
            let frame = writeFrame(v, pass: .shadow, size: V2(Float(LAMP_SHADOW_SIZE), Float(LAMP_SHADOW_SIZE)), msaa: false)
            let p = MTLRenderPassDescriptor()
            p.depthAttachment.texture = spotShadows
            p.depthAttachment.slice = s.shadow
            p.depthAttachment.loadAction = .clear
            p.depthAttachment.storeAction = .store
            p.depthAttachment.clearDepth = 1
            guard let enc = cb.makeRenderCommandEncoder(descriptor: p) else { continue }
            enc.label = "lamp shadow \(s.shadow)"
            world.draw(context(enc, frame, v, pass: .shadow, samples: 1))
            enc.endEncoding()
        }
    }

    /// The sun's shadow map (static: the scene asks for it again only when something it can see has moved).
    func renderSunShadow(_ cb: MTLCommandBuffer, _ world: World, matrix: simd_float4x4, size: Int, position: V3) {
        if sunShadow?.width != size {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: GPU.depthFormat, width: size, height: size, mipmapped: false)
            d.usage = [.renderTarget, .shaderRead]
            d.storageMode = .private
            sunShadow = gpu.device.makeTexture(descriptor: d)
            sunShadow?.label = "sun-shadow"
        }
        let v = PassView(view: matrix_identity_float4x4, proj: matrix, position: position)
        let frame = writeFrame(v, pass: .shadow, size: V2(Float(size), Float(size)), msaa: false)
        let p = MTLRenderPassDescriptor()
        p.depthAttachment.texture = sunShadow
        p.depthAttachment.loadAction = .clear
        p.depthAttachment.storeAction = .store
        p.depthAttachment.clearDepth = 1
        guard let enc = cb.makeRenderCommandEncoder(descriptor: p) else { return }
        enc.label = "sun shadow"
        world.draw(context(enc, frame, v, pass: .shadow, samples: 1))
        enc.endEncoding()
        sunLive = true
    }

    // MARK: - Room probes

    /// A cube face's camera: Metal's (and OpenGL's) cube layout has s to the right and t down on each face,
    /// which makes every face a mirrored view.
    private static let cubeFaces: [(forward: V3, right: V3, up: V3)] = [
        (V3(1, 0, 0), V3(0, 0, -1), V3(0, 1, 0)), (V3(-1, 0, 0), V3(0, 0, 1), V3(0, 1, 0)),
        (V3(0, 1, 0), V3(1, 0, 0), V3(0, 0, -1)), (V3(0, -1, 0), V3(1, 0, 0), V3(0, 0, 1)),
        (V3(0, 0, 1), V3(1, 0, 0), V3(0, 1, 0)), (V3(0, 0, -1), V3(-1, 0, 0), V3(0, 1, 0)),
    ]

    /// Bake probe `i`: the scene into the capture cube (CubeCamera(0.05, 120)), its mipmaps, then each level
    /// of the probe filtered for its roughness.
    func bakeProbe(_ cb: MTLCommandBuffer, _ world: World, _ map: ProbeMap, _ i: Int) {
        let probe = map.probes[i]
        let at = V3(Float(probe.x), Float(probe.y), Float(probe.z))
        let buffer = gpu.buffer(length: FrameRenderer.frameStride * 6)
        let proj = simd_float4x4(perspectiveFovY: .pi / 2, aspect: 1, near: 0.05, far: 120)
        for (face, basis) in FrameRenderer.cubeFaces.enumerated() {
            let view = simd_float4x4(basisX: basis.right, y: basis.up, z: -basis.forward, position: at).inverse
            let v = PassView(view: view, proj: proj, position: at, mirrored: true)
            let frame = writeFrame(v, pass: .probe, size: V2(Float(PROBE_SIZE), Float(PROBE_SIZE)), msaa: false, into: buffer, at: face)
            let p = MTLRenderPassDescriptor()
            p.colorAttachments[0].texture = map.capture
            p.colorAttachments[0].slice = face
            p.colorAttachments[0].loadAction = .clear
            p.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
            p.colorAttachments[0].storeAction = .store
            p.depthAttachment.texture = map.captureDepth
            p.depthAttachment.loadAction = .clear
            p.depthAttachment.storeAction = .dontCare
            p.depthAttachment.clearDepth = 1
            guard let enc = cb.makeRenderCommandEncoder(descriptor: p) else { continue }
            enc.label = "probe \(i) face \(face)"
            world.draw(context(enc, frame, v, pass: .probe, samples: 1))
            enc.endEncoding()
        }
        if let blit = cb.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: map.capture)
            blit.endEncoding()
        }
        for mip in 0..<PROBE_MIPS {
            for face in 0..<6 {
                let p = MTLRenderPassDescriptor()
                p.colorAttachments[0].texture = map.array
                p.colorAttachments[0].slice = i * 6 + face
                p.colorAttachments[0].level = mip
                p.colorAttachments[0].loadAction = .dontCare
                p.colorAttachments[0].storeAction = .store
                guard let e = cb.makeRenderCommandEncoder(descriptor: p) else { continue }
                e.setRenderPipelineState(gpu.pipeline("postVertex", "probeFilterFragment", color: GPU.sceneFormat, depth: false))
                e.setFragmentSamplerState(gpu.cubeSampler, index: 0)
                e.setFragmentTexture(map.capture, index: 0)
                var params = V4(Float(face), Float(mip) / Float(PROBE_MIPS - 1), Float(PROBE_SIZE), 0)
                e.setFragmentBytes(&params, length: 16, index: 0)
                e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                e.endEncoding()
            }
        }
        map.bakes += 1
    }

    // MARK: - The slime's mirror

    /// The world from the mirrored camera into a target of the given size (the slime's own layer and the
    /// walkway's bars leave themselves out: `Layers.visible`).
    func renderMirror(_ cb: MTLCommandBuffer, _ world: World, _ v: PassView, width: Int, height: Int, scissor: MTLScissorRect? = nil) {
        if mirrorColor?.width != width || mirrorColor?.height != height {
            mirrorColor = texture(GPU.sceneFormat, width, height)
            mirrorDepth = texture(GPU.depthFormat, width, height, memoryless: true)
            mirrorColor?.label = "slime-mirror"
        }
        if FrameRenderer.skip.contains("mirror") { return }
        let frame = writeFrame(v, pass: .mirror, size: V2(Float(width), Float(height)), msaa: false)
        let p = MTLRenderPassDescriptor()
        p.colorAttachments[0].texture = mirrorColor
        p.colorAttachments[0].loadAction = .clear
        p.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        p.colorAttachments[0].storeAction = .store
        p.depthAttachment.texture = mirrorDepth
        p.depthAttachment.loadAction = .clear
        p.depthAttachment.storeAction = .dontCare
        p.depthAttachment.clearDepth = 1
        guard let enc = cb.makeRenderCommandEncoder(descriptor: p) else { return }
        enc.label = "mirror"
        if let scissor, scissor.width > 0, scissor.height > 0, scissor.x + scissor.width <= width, scissor.y + scissor.height <= height {
            enc.setScissorRect(scissor)
        }
        world.draw(context(enc, frame, v, pass: .mirror, samples: 1))
        enc.endEncoding()
        mirror = mirrorColor
    }

    /// No pool to mirror this frame.
    func noMirror() { mirror = nil }

    // MARK: - The scene and the post stack

    /// The main pass (4x MSAA, colour and depth resolved), then AO, haze, bloom and tone mapping into `output`.
    func renderMain(_ cb: MTLCommandBuffer, _ world: World, _ camera: Camera, output: MTLTexture) {
        let w = output.width, h = output.height
        if targets?.width != w || targets?.height != h { targets = makeTargets(width: w, height: h) }
        let t = targets!
        var cam = camera
        cam.aspect = Float(w) / Float(h)
        let v = PassView(view: cam.view, proj: cam.proj, position: cam.position)
        let frame = writeFrame(v, pass: .main, size: V2(Float(w), Float(h)), msaa: true)

        let p = MTLRenderPassDescriptor()
        let c = p.colorAttachments[0]!
        c.texture = t.msaa
        c.resolveTexture = t.scene
        c.storeAction = .multisampleResolve
        c.loadAction = .clear
        c.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1) // space: Mars, the sun and the stars are the sky's
        p.depthAttachment.texture = t.msaaDepth
        p.depthAttachment.resolveTexture = t.depth
        // WebGL resolves a multisampled depth buffer by taking one sample (a blit with NEAREST).
        p.depthAttachment.depthResolveFilter = .sample0
        p.depthAttachment.loadAction = .clear
        p.depthAttachment.storeAction = .multisampleResolve
        p.depthAttachment.clearDepth = 1
        if let enc = cb.makeRenderCommandEncoder(descriptor: p) {
            enc.label = "beauty"
            var ctx = context(enc, frame, v, pass: .main, samples: POST.msaa)
            ctx.mirror = mirror
            if !FrameRenderer.skip.contains("beauty") { world.draw(ctx) }
            enc.endEncoding()
        }

        // What the depth-reading passes share.
        let post = postRing[slot]
        var u = UniformWriter()
        u.matrix(v.proj)
        u.matrix(v.proj.inverse)
        u.matrix(cam.world)
        u.vec(cam.position)
        u.vec(V4(Float(w), Float(h), 1 / Float(w), 1 / Float(h)))
        u.vec(V4(POST.aoRadius, POST.aoDistanceExponent, POST.aoThickness, POST.aoScale))
        u.vec(V4(POST.aoDistanceFallOff, POST.aoIntensity, t.ao == nil ? 0 : 1, 0))
        u.vec(V4(POST.denoiseLumaPhi, POST.denoiseDepthPhi, POST.denoiseNormalPhi, POST.denoiseRadius))
        u.vec(hazeRect)
        u.vec(simd_mix(POST.hazeColor, POST.hazeEmergency, V3(repeating: emergency)), hazeMap == nil ? 0 : 1)
        u.vec(V4(POST.hazeSigma, POST.hazeReach, 0, 0))
        u.copy(into: post, expecting: 80)

        if !FrameRenderer.skip.contains("ao"), let normals = t.normals, let ao = t.ao, let aoDenoised = t.aoDenoised {
            // View-space normals from the resolved depth, once per pixel: handing GTAO a normal texture matters
            // (left to derive normals itself it does so for every one of its denoiser's samples too).
            self.post(cb, into: normals, "normalsFragment", format: .rgba8Unorm) { e in
                e.setFragmentBuffer(post, offset: 0, index: 0)
                e.setFragmentTexture(t.depth, index: 0)
            }
            if !FrameRenderer.skip.contains("gtao") { self.post(cb, into: ao, "gtaoFragment", format: .r16Float) { e in
                e.setFragmentBuffer(post, offset: 0, index: 0)
                e.setFragmentTexture(t.depth, index: 0)
                e.setFragmentTexture(normals, index: 1)
                e.setFragmentTexture(self.aoNoise, index: 2)
                e.setFragmentSamplerState(self.gpu.nearestSampler, index: 0)
                e.setFragmentSamplerState(self.gpu.noiseSampler, index: 1)
            } }
            if !FrameRenderer.skip.contains("denoise") { self.post(cb, into: aoDenoised, "denoiseFragment", format: .r16Float) { e in
                e.setFragmentBuffer(post, offset: 0, index: 0)
                e.setFragmentBuffer(self.pdSamples, offset: 0, index: 1)
                e.setFragmentTexture(t.depth, index: 0)
                e.setFragmentTexture(normals, index: 1)
                e.setFragmentTexture(self.pdNoise, index: 2)
                e.setFragmentTexture(ao, index: 3)
                e.setFragmentSamplerState(self.gpu.nearestSampler, index: 0)
                e.setFragmentSamplerState(self.gpu.noiseSampler, index: 1)
                e.setFragmentSamplerState(self.gpu.postSampler, index: 2)
            } }
        }
        // Beauty x AO, through the haze, NaN-guarded.
        self.post(cb, into: t.hazed, "hazeFragment") { e in
            e.setFragmentBuffer(post, offset: 0, index: 0)
            e.setFragmentTexture(t.depth, index: 0)
            e.setFragmentTexture(t.scene, index: 1)
            e.setFragmentTexture(t.aoDenoised ?? self.gpu.white, index: 2)
            e.setFragmentTexture(self.hazeMap ?? self.gpu.white, index: 3)
        }

        // Bloom (three's UnrealBloomPass): keep what's bright, blur it at five scales, weight the levels together.
        var threshold = V4(POST.bloomThreshold, 0, 0, 0)
        self.post(cb, into: t.bright, "highPassFragment") { e in
            e.setFragmentTexture(t.hazed, index: 0)
            e.setFragmentBytes(&threshold, length: 16, index: 0)
        }
        var input = t.bright
        for i in 0..<5 {
            let target = t.horizontal[i]
            let inv = V2(1 / Float(target.width), 1 / Float(target.height))
            let radius = Float(FrameRenderer.kernelSizes[i])
            var weights = FrameRenderer.weights[i]
            for (dir, src, dst) in [(V2(1, 0), input, t.horizontal[i]), (V2(0, 1), t.horizontal[i], t.vertical[i])] {
                var params = V4(dir.x * inv.x, dir.y * inv.y, radius, 0)
                self.post(cb, into: dst, "blurFragment") { e in
                    e.setFragmentTexture(src, index: 0)
                    e.setFragmentBytes(&params, length: 16, index: 0)
                    e.setFragmentBytes(&weights, length: weights.count * 4, index: 1)
                }
            }
            input = t.vertical[i]
        }
        let factors: [Float] = [1.0, 0.8, 0.6, 0.4, 0.2].map { f in lerp(f, 1.2 - f, POST.bloomRadius) }
        var f0 = V4(factors[0], factors[1], factors[2], factors[3]), f1 = V4(factors[4], POST.bloomStrength, 0, 0)
        self.post(cb, into: t.bloom, "bloomCompositeFragment") { e in
            for i in 0..<5 { e.setFragmentTexture(t.vertical[i], index: i) }
            e.setFragmentBytes(&f0, length: 16, index: 0)
            e.setFragmentBytes(&f1, length: 16, index: 1)
        }

        // Scene + bloom, tone mapped into the window (three's OutputPass: ACES, sRGB).
        let show = FrameRenderer.showBuffer
        self.post(cb, into: output, "outputFragment", format: GPU.drawableFormat) { e in
            e.setFragmentTexture(t.hazed, index: 0)
            e.setFragmentTexture(t.bloom, index: 1)
            e.setFragmentTexture((show > 1.5 ? t.normals : t.aoDenoised) ?? self.gpu.white, index: 2)
            var debug = V4(FrameRenderer.showNaN ? 1 : 0, show, 0, 0)
            e.setFragmentBytes(&debug, length: 16, index: 0)
        }
        // `--show-nan`: the beauty's non-finite pixels (the haze pass zeroes them before the bloom) in magenta.
        if FrameRenderer.showNaN {
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = output
            pass.colorAttachments[0].loadAction = .load
            pass.colorAttachments[0].storeAction = .store
            if let e = cb.makeRenderCommandEncoder(descriptor: pass) {
                e.setRenderPipelineState(gpu.pipeline("postVertex", "nanFragment", blend: .alpha, color: GPU.drawableFormat, depth: false))
                e.setFragmentSamplerState(gpu.nearestSampler, index: 0)
                e.setFragmentTexture(t.scene, index: 0)
                e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                e.endEncoding()
            }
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
        e.label = fragment
        e.setRenderPipelineState(gpu.pipeline("postVertex", fragment, color: format, depth: false))
        e.setFragmentSamplerState(gpu.postSampler, index: 0)
        bind(e)
        e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        e.endEncoding()
    }
}
